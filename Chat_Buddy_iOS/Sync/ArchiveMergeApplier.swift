import Foundation
import SwiftData

/// Captures the pre-readback deletion timestamp and cached message IDs so a
/// concurrent or newer conversation deletion fails closed before retiring tombstones.
nonisolated struct ConversationRestoreFence: Sendable, Equatable {
    let observedDeletion: Date?
    let preexistingMessageIDs: Set<String>

    static func validateDeletionBoundary(
        currentDeletion: Date?,
        expectedObservedDeletion: Date?,
        serverDeletionCutoff: Date?,
    ) throws {
        if let serverDeletionCutoff {
            if let currentDeletion, currentDeletion >= serverDeletionCutoff {
                throw URLError(.cannotParseResponse)
            }
        } else if currentDeletion != expectedObservedDeletion {
            throw URLError(.cannotParseResponse)
        }
    }

    func validate(currentDeletion: Date?, serverDeletionCutoff: Date?) throws {
        try Self.validateDeletionBoundary(
            currentDeletion: currentDeletion,
            expectedObservedDeletion: observedDeletion,
            serverDeletionCutoff: serverDeletionCutoff,
        )
    }
}

/// Applies verified archive-merge message windows and retires restored
/// conversation tombstones in a single `@MainActor` SwiftData transaction.
enum ArchiveMergeApplier {
    static func captureFence(
        conversationId: String,
        in context: ModelContext,
    ) throws -> ConversationRestoreFence {
        let prior = try CachedEntityStore.fetchMessages(conversationId: conversationId, in: context)
        return ConversationRestoreFence(
            observedDeletion: try SyncTombstoneBook.conversationDeletedAt(conversationId, in: context),
            preexistingMessageIDs: Set(prior.map(\.id)),
        )
    }

    static func prepareFences(
        restoredConversationIds: Set<String>,
        retainedWindow: ArchiveReadbackWindow?,
        in context: ModelContext,
    ) throws -> [String: ConversationRestoreFence] {
        try restoredConversationIds.reduce(into: [String: ConversationRestoreFence]()) { result, id in
            let fence = try captureFence(conversationId: id, in: context)
            if let retainedWindow {
                try ConversationRestoreFence.validateDeletionBoundary(
                    currentDeletion: fence.observedDeletion,
                    expectedObservedDeletion: retainedWindow.observedDeletion,
                    serverDeletionCutoff: retainedWindow.serverDeletionCutoff,
                )
            }
            result[id] = fence
        }
    }

    static func applyWindow(
        conversationId: String,
        summary: ConversationRepository.ConversationListItem?,
        messages: [RemoteMessageDTO],
        myActorId: String,
        in context: ModelContext,
        restoration: ConversationRestoreFence? = nil,
        serverDeletionCutoff: Date? = nil,
        completedReadback: CachedDeviceSetting? = nil,
    ) throws {
        let tombstone = try SyncTombstoneBook.findActive(
            table: SyncTombstoneBook.conversationsTable,
            rowId: conversationId,
            in: context,
        )
        if let restoration {
            guard let summary,
                  summary.id == conversationId,
                  RemoteConversationType(serverValue: summary.type).isDirect,
                  let cursor = summary.lastReadSequence,
                  cursor >= 0 else {
                throw URLError(.cannotParseResponse)
            }
            try restoration.validate(
                currentDeletion: tombstone?.deletedAt,
                serverDeletionCutoff: serverDeletionCutoff,
            )
            for dto in messages {
                if let existing = try CachedEntityStore.fetchMessage(id: dto.id, in: context),
                   existing.conversationId != conversationId {
                    throw URLError(.cannotParseResponse)
                }
            }
            let activeIDs = Set(messages.lazy.filter { $0.deletedAt == nil }.map(\.id))
            // Purge obsolete pre-existing cache rows absent from the rebuilt
            // server window while leaving pending outbox mutations untouched.
            for row in try CachedEntityStore.fetchMessages(conversationId: conversationId, in: context)
                where restoration.preexistingMessageIDs.contains(row.id) && !activeIDs.contains(row.id) {
                context.delete(row)
            }
        } else if tombstone != nil {
            if completedReadback != nil { throw URLError(.cannotParseResponse) }
            return
        }

        if let summary,
           summary.id == conversationId,
           try CachedEntityStore.fetchConversation(id: conversationId, in: context) == nil {
            context.insert(
                CachedConversation(
                    remote: .restPlaceholder(
                        id: conversationId,
                        type: summary.type,
                        publicName: summary.publicName,
                        createdAt: summary.lastActivityAt ?? Date(),
                    ),
                ),
            )
        }

        if let summary, summary.id == conversationId, let readThrough = summary.lastReadSequence {
            try CachedEntityStore.upsertOrSetMemberReadCursor(
                conversationId: conversationId,
                actorId: myActorId,
                readThrough: readThrough,
                authoritativeRestore: restoration != nil,
                in: context,
            )
        }

        for dto in messages where dto.conversationId == conversationId && dto.deletedAt == nil {
            if try SyncTombstoneBook.hasActive(table: SyncTable.messages.rawValue, rowId: dto.id, in: context) {
                continue
            }
            let present = try CachedEntityStore.fetchMessage(id: dto.id, in: context)
            if let present {
                guard restoration?.preexistingMessageIDs.contains(present.id) == true,
                      present.deletedAt == nil,
                      present.editedAt.map({ $0 <= (dto.editedAt ?? .distantPast) }) ?? true else {
                    continue
                }
            }
            CachedEntityStore.upsertModel(
                existing: present,
                make: { CachedMessage(remote: dto) },
                update: { $0.apply(remote: dto) },
                in: context,
            )
        }

        if restoration != nil {
            try SyncTombstoneBook.retireRestoredConversation(
                conversationId,
                serverDeletionCutoff: serverDeletionCutoff,
                currentTombstone: tombstone,
                in: context,
            )
        }
        if let completedReadback { context.delete(completedReadback) }
        try context.save()
    }
}
