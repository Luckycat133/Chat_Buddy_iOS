import Foundation
import SwiftData
import os

/// Applies an ordered delta-sync envelope to the SwiftData cache in one
/// transaction per skill §"Sync coordinator" + IOS_IMPLEMENTATION §10:
///   - upsert by server id (idempotent — re-apply is a no-op)
///   - apply tombstones: delete the row AND record the tombstone
///   - unknown tables are skipped (forward compatible)
///   - pending outbox mutations are preserved (ConflictResolver)
///   - never replaces the whole local store from a stale snapshot
public enum EventApplier {
    public struct ApplyResult: Sendable, Equatable {
        public let reconciledIdempotencyKeys: Set<String>
        public let skippedTables: Set<String>
    }

    typealias ArchiveRestoreFence = ConversationRestoreFence

    private static let logger = CloudLogger.sync

    public static func apply(
        envelope: SyncCoordinator.ServerEnvelope,
        in context: ModelContext,
        pendingIdempotencyKeys: Set<String> = [],
    ) throws -> ApplyResult {
        var reconciled: Set<String> = []
        var skipped: Set<String> = []

        for upsert in envelope.upserts {
            guard let table = SyncTable(rawValue: upsert.table) else {
                skipped.insert(upsert.table)
                continue
            }
            if let reconciledKey = try applyUpsert(
                upsert,
                table: table,
                in: context,
                pendingIdempotencyKeys: pendingIdempotencyKeys,
            ) {
                reconciled.insert(reconciledKey)
            }
        }

        for tomb in envelope.tombstones {
            try applyTombstone(
                table: tomb.table,
                rowId: tomb.id,
                deletedAt: tomb.deletedAt,
                in: context,
                pendingIdempotencyKeys: pendingIdempotencyKeys,
            )
        }

        try context.save()
        return ApplyResult(reconciledIdempotencyKeys: reconciled, skippedTables: skipped)
    }

    // MARK: - Table routing

    private static func applyUpsert(
        _ upsert: SyncUpsert,
        table: SyncTable,
        in context: ModelContext,
        pendingIdempotencyKeys: Set<String>,
    ) throws -> String? {
        switch table {
        case .actors:
            let dto = try decode(RemoteActorDTO.self, upsert: upsert)
            applyActor(dto, existing: try CachedEntityStore.fetchActor(id: upsert.id, in: context), in: context)
            return nil
        case .conversations:
            let dto = try decode(RemoteConversationDTO.self, upsert: upsert)
            try applyConversation(dto, in: context)
            return nil
        case .conversationMembers:
            let dto = try decode(RemoteConversationMemberDTO.self, upsert: upsert)
            CachedEntityStore.upsertModel(
                existing: try CachedEntityStore.fetchMember(
                    conversationId: dto.conversationId,
                    actorId: dto.actorId,
                    in: context,
                ),
                make: { CachedConversationMember(remote: dto) },
                update: { $0.applySyncUpsert(dto) },
                in: context,
            )
            return nil
        case .messages:
            let dto = try decode(RemoteMessageDTO.self, upsert: upsert)
            let decision = ConflictResolver.resolveUpsert(
                messageClientIdempotencyKey: dto.clientIdempotencyKey,
                pendingIdempotencyKeys: pendingIdempotencyKeys,
            )
            applyMessage(dto, existing: try CachedEntityStore.fetchMessage(id: upsert.id, in: context), in: context)
            if case .applyServerAndReconcileOutbox(let key) = decision {
                return key
            }
            return nil
        case .messageBursts:
            let dto = try decode(RemoteMessageBurstDTO.self, upsert: upsert)
            CachedEntityStore.upsertModel(
                existing: try CachedEntityStore.fetchMessageBurst(id: upsert.id, in: context),
                make: { CachedMessageBurst(remote: dto) },
                update: { $0.apply(remote: dto) },
                in: context,
            )
            return nil
        case .moments:
            let dto = try decode(RemoteMomentDTO.self, upsert: upsert)
            CachedEntityStore.upsertModel(
                existing: try CachedEntityStore.fetchMoment(id: upsert.id, in: context),
                make: { CachedMoment(remote: dto) },
                update: { $0.apply(remote: dto) },
                in: context,
            )
            return nil
        case .momentInteractions:
            let dto = try decode(RemoteMomentInteractionDTO.self, upsert: upsert)
            CachedEntityStore.upsertModel(
                existing: try CachedEntityStore.fetchMomentInteraction(id: upsert.id, in: context),
                make: { CachedMomentInteraction(remote: dto) },
                update: { $0.apply(remote: dto) },
                in: context,
            )
            return nil
        case .friendRequests:
            let dto = try decode(RemoteFriendRequestDTO.self, upsert: upsert)
            applyFriendRequest(
                dto,
                existing: try CachedEntityStore.fetchFriendRequest(id: upsert.id, in: context),
                in: context,
            )
            return nil
        case .relationships:
            let dto = try decode(RemoteRelationshipDTO.self, upsert: upsert)
            applyRelationship(
                dto,
                existing: try CachedEntityStore.fetchRelationship(id: upsert.id, in: context),
                in: context,
            )
            return nil
        case .groupInvitations:
            let dto = try decode(RemoteGroupInvitationDTO.self, upsert: upsert)
            CachedEntityStore.upsertModel(
                existing: try CachedEntityStore.fetchGroupInvitation(id: upsert.id, in: context),
                make: { CachedGroupInvitation(remote: dto) },
                update: { $0.apply(remote: dto) },
                in: context,
            )
            return nil
        case .memoryItems:
            let dto = try decode(RemoteMemoryItemDTO.self, upsert: upsert)
            CachedEntityStore.upsertModel(
                existing: try CachedEntityStore.fetchMemoryItem(id: upsert.id, in: context),
                make: { CachedMemoryItem(remote: dto) },
                update: { $0.apply(remote: dto) },
                in: context,
            )
            return nil
        case .worldEvents:
            let dto = try decode(RemoteWorldEventDTO.self, upsert: upsert)
            CachedEntityStore.upsertModel(
                existing: try CachedEntityStore.fetchWorldEvent(id: upsert.id, in: context),
                make: { CachedWorldEvent(remote: dto) },
                update: { $0.apply(remote: dto) },
                in: context,
            )
            return nil
        }
    }

    // MARK: - Tombstones

    private static func applyTombstone(
        table: String,
        rowId: String,
        deletedAt: Date,
        in context: ModelContext,
        pendingIdempotencyKeys: Set<String>,
    ) throws {
        guard !SyncTombstoneBook.isReservedLocalNamespace(table) else { return }
        let evaluation = try SyncTombstoneBook.evaluateIncoming(
            table: table,
            rowId: rowId,
            deletedAt: deletedAt,
            in: context,
        )
        guard !evaluation.shouldIgnore else { return }

        var hasPendingMutation = false
        if table == SyncTable.messages.rawValue,
           let existing = try CachedEntityStore.fetchMessage(id: rowId, in: context),
           pendingIdempotencyKeys.contains(existing.clientIdempotencyKey) {
            hasPendingMutation = true
        }
        let decision = ConflictResolver.resolveTombstone(hasPendingLocalMutation: hasPendingMutation)
        if case .deleteRow = decision, let knownTable = SyncTable(rawValue: table) {
            try CachedEntityStore.deleteRow(table: knownTable, rowId: rowId, in: context)
        }

        SyncTombstoneBook.record(
            table: table,
            rowId: rowId,
            deletedAt: deletedAt,
            existing: evaluation.existing,
            in: context,
        )
    }

    // MARK: - Shared entity helpers

    static func applyActor(
        _ dto: RemoteActorDTO,
        existing: CachedActor?,
        preserveMissingGraph: Bool = false,
        in context: ModelContext,
    ) {
        CachedEntityStore.upsertModel(
            existing: existing,
            make: { CachedActor(remote: dto) },
            update: { $0.apply(remote: dto, preserveMissingGraph: preserveMissingGraph) },
            in: context,
        )
    }

    static func applyFriendRequest(
        _ dto: RemoteFriendRequestDTO,
        existing: CachedFriendRequest?,
        in context: ModelContext,
    ) {
        CachedEntityStore.upsertModel(
            existing: existing,
            make: { CachedFriendRequest(remote: dto) },
            update: { $0.apply(remote: dto) },
            in: context,
        )
    }

    static func applyRelationship(
        _ dto: RemoteRelationshipDTO,
        existing: CachedRelationship?,
        in context: ModelContext,
    ) {
        CachedEntityStore.upsertModel(
            existing: existing,
            make: { CachedRelationship(remote: dto) },
            update: { $0.apply(remote: dto) },
            in: context,
        )
    }

    private static func applyConversation(_ dto: RemoteConversationDTO, in context: ModelContext) throws {
        CachedEntityStore.upsertModel(
            existing: try CachedEntityStore.fetchConversation(id: dto.id, in: context),
            make: { CachedConversation(remote: dto) },
            update: { $0.apply(remote: dto) },
            in: context,
        )
    }

    private static func applyMessage(_ dto: RemoteMessageDTO, existing: CachedMessage?, in context: ModelContext) {
        CachedEntityStore.upsertModel(
            existing: existing,
            make: { CachedMessage(remote: dto) },
            update: { $0.apply(remote: dto) },
            in: context,
        )
    }

    // MARK: - Onboarding hydration & archive forwarding

    public static func hydrateOnboardingRows(
        conversation: RemoteConversationDTO?,
        messages: [RemoteMessageDTO],
        members: [RemoteConversationMemberDTO],
        in context: ModelContext,
    ) throws {
        if let conversation,
           try !SyncTombstoneBook.hasActive(
               table: SyncTombstoneBook.conversationsTable,
               rowId: conversation.id,
               in: context,
           ) {
            try applyConversation(conversation, in: context)
        }
        for dto in messages where dto.deletedAt == nil {
            if try SyncTombstoneBook.hasActive(table: SyncTable.messages.rawValue, rowId: dto.id, in: context) {
                continue
            }
            applyMessage(dto, existing: try CachedEntityStore.fetchMessage(id: dto.id, in: context), in: context)
        }
        for dto in members {
            try CachedEntityStore.upsertOrAdvanceMemberReadCursor(dto, in: context)
        }
        try context.save()
    }

    static func archiveRestoreFence(conversationId: String, in context: ModelContext) throws -> ArchiveRestoreFence {
        try ArchiveMergeApplier.captureFence(conversationId: conversationId, in: context)
    }

    static func deletedConversationIDs(in context: ModelContext) throws -> Set<String> {
        try SyncTombstoneBook.deletedConversationIDs(in: context)
    }

    static func cacheArchiveMergeRows(
        conversationId: String,
        summary: ConversationRepository.ConversationListItem?,
        messages: [RemoteMessageDTO],
        myActorId: String,
        in context: ModelContext,
        restoration: ArchiveRestoreFence? = nil,
        serverDeletionCutoff: Date? = nil,
        completedReadback: CachedDeviceSetting? = nil,
    ) throws {
        try ArchiveMergeApplier.applyWindow(
            conversationId: conversationId,
            summary: summary,
            messages: messages,
            myActorId: myActorId,
            in: context,
            restoration: restoration,
            serverDeletionCutoff: serverDeletionCutoff,
            completedReadback: completedReadback,
        )
    }

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601WithFractional
        return d
    }()

    private static func decode<T: Decodable>(_ type: T.Type, upsert: SyncUpsert) throws -> T {
        do {
            return try decoder.decode(T.self, from: upsert.payload.data)
        } catch {
            logger.error(
                "sync payload decode failed for table \(upsert.table, privacy: .public): \(String(describing: error), privacy: .public)",
            )
            throw error
        }
    }
}
