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
///
/// Extracted from `SyncCoordinator` so the applier is independently
/// testable and SyncCoordinator only owns transport + cursor movement.
nonisolated struct ConversationRestoreFence: Sendable, Equatable {
    let observedDeletion: Date?
    let preexistingMessageIDs: Set<String>

    /// Verifies that no equal-or-newer conversation deletion has superseded
    /// the deletion boundary authorized before readback started.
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

public enum EventApplier {

    public struct ApplyResult: Sendable, Equatable {
        /// Client idempotency keys of applied message upserts that matched
        /// pending outbox mutations — the caller reconciles those outbox
        /// rows to `accepted` (idempotency-key reconciliation, §10).
        public let reconciledIdempotencyKeys: Set<String>
        /// Tables that arrived in the envelope but have no client mapping.
        public let skippedTables: Set<String>
    }

    private enum SyncTable: String {
        case actors
        case conversations
        case conversationMembers = "conversation_members"
        case messages
        case messageBursts = "message_bursts"
        case moments
        case momentInteractions = "moment_interactions"
        case friendRequests = "friend_requests"
        case relationships
        case groupInvitations = "group_invitations"
        case memoryItems = "memory_items"
        case worldEvents = "world_events"
    }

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
            applyActor(dto, existing: try fetchActor(id: upsert.id, in: context), in: context)
            return nil
        case .conversations:
            try applyConversation(decode(RemoteConversationDTO.self, upsert: upsert), in: context)
            return nil
        case .conversationMembers:
            try applyConversationMember(decode(RemoteConversationMemberDTO.self, upsert: upsert), in: context)
            return nil
        case .messages:
            let dto = try decode(RemoteMessageDTO.self, upsert: upsert)
            let decision = ConflictResolver.resolveUpsert(
                messageClientIdempotencyKey: dto.clientIdempotencyKey,
                pendingIdempotencyKeys: pendingIdempotencyKeys,
            )
            applyMessage(dto, existing: try fetchMessage(id: upsert.id, in: context), in: context)
            if case .applyServerAndReconcileOutbox(let key) = decision {
                return key
            }
            return nil
        case .messageBursts:
            let dto = try decode(RemoteMessageBurstDTO.self, upsert: upsert)
            upsertModel(
                existing: try fetchMessageBurst(id: upsert.id, in: context),
                make: { CachedMessageBurst(remote: dto) },
                update: { $0.apply(remote: dto) },
                in: context,
            )
            return nil
        case .moments:
            let dto = try decode(RemoteMomentDTO.self, upsert: upsert)
            upsertModel(
                existing: try fetchMoment(id: upsert.id, in: context),
                make: { CachedMoment(remote: dto) },
                update: { $0.apply(remote: dto) },
                in: context,
            )
            return nil
        case .momentInteractions:
            let dto = try decode(RemoteMomentInteractionDTO.self, upsert: upsert)
            upsertModel(
                existing: try fetchMomentInteraction(id: upsert.id, in: context),
                make: { CachedMomentInteraction(remote: dto) },
                update: { $0.apply(remote: dto) },
                in: context,
            )
            return nil
        case .friendRequests:
            let dto = try decode(RemoteFriendRequestDTO.self, upsert: upsert)
            applyFriendRequest(dto, existing: try fetchFriendRequest(id: upsert.id, in: context), in: context)
            return nil
        case .relationships:
            let dto = try decode(RemoteRelationshipDTO.self, upsert: upsert)
            applyRelationship(dto, existing: try fetchRelationship(id: upsert.id, in: context), in: context)
            return nil
        case .groupInvitations:
            let dto = try decode(RemoteGroupInvitationDTO.self, upsert: upsert)
            upsertModel(
                existing: try fetchGroupInvitation(id: upsert.id, in: context),
                make: { CachedGroupInvitation(remote: dto) },
                update: { $0.apply(remote: dto) },
                in: context,
            )
            return nil
        case .memoryItems:
            let dto = try decode(RemoteMemoryItemDTO.self, upsert: upsert)
            upsertModel(
                existing: try fetchMemoryItem(id: upsert.id, in: context),
                make: { CachedMemoryItem(remote: dto) },
                update: { $0.apply(remote: dto) },
                in: context,
            )
            return nil
        case .worldEvents:
            let dto = try decode(RemoteWorldEventDTO.self, upsert: upsert)
            upsertModel(
                existing: try fetchWorldEvent(id: upsert.id, in: context),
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
           let existing = try fetchMessage(id: rowId, in: context),
           pendingIdempotencyKeys.contains(existing.clientIdempotencyKey) {
            hasPendingMutation = true
        }
        let decision = ConflictResolver.resolveTombstone(hasPendingLocalMutation: hasPendingMutation)
        if case .deleteRow = decision, let knownTable = SyncTable(rawValue: table) {
            try deleteRow(table: knownTable, rowId: rowId, in: context)
        }

        // Record the tombstone either way: it proves we observed the
        // server's deletion and prevents a stale upsert from resurrecting
        // the row on a later replayed envelope.
        SyncTombstoneBook.record(
            table: table,
            rowId: rowId,
            deletedAt: deletedAt,
            existing: evaluation.existing,
            in: context,
        )
    }

    private static func deleteRow(table: SyncTable, rowId: String, in context: ModelContext) throws {
        switch table {
        case .actors:
            if let row = try fetchActor(id: rowId, in: context) { context.delete(row) }
        case .conversations:
            if let row = try fetchConversation(id: rowId, in: context) { context.delete(row) }
        case .conversationMembers:
            // Members are keyed by (conversationId, actorId); the tombstone
            // id is the composite "conversationId|actorId".
            let parts = rowId.split(separator: "|", maxSplits: 1).map(String.init)
            if parts.count == 2,
               let row = try fetchMember(conversationId: parts[0], actorId: parts[1], in: context) {
                context.delete(row)
            }
        case .messages:
            if let row = try fetchMessage(id: rowId, in: context) { context.delete(row) }
        case .messageBursts:
            if let row = try fetchMessageBurst(id: rowId, in: context) { context.delete(row) }
        case .moments:
            if let row = try fetchMoment(id: rowId, in: context) { context.delete(row) }
        case .momentInteractions:
            if let row = try fetchMomentInteraction(id: rowId, in: context) { context.delete(row) }
        case .friendRequests:
            if let row = try fetchFriendRequest(id: rowId, in: context) { context.delete(row) }
        case .relationships:
            if let row = try fetchRelationship(id: rowId, in: context) { context.delete(row) }
        case .groupInvitations:
            if let row = try fetchGroupInvitation(id: rowId, in: context) { context.delete(row) }
        case .memoryItems:
            if let row = try fetchMemoryItem(id: rowId, in: context) { context.delete(row) }
        case .worldEvents:
            if let row = try fetchWorldEvent(id: rowId, in: context) { context.delete(row) }
        }
    }

    // MARK: - Shared row application

    private static func upsertModel<Model: PersistentModel>(
        existing: Model?,
        make: @MainActor () -> Model,
        update: @MainActor (Model) -> Void,
        in context: ModelContext,
    ) {
        if let existing {
            update(existing)
        } else {
            context.insert(make())
        }
    }

    static func applyActor(
        _ dto: RemoteActorDTO,
        existing: CachedActor?,
        preserveMissingGraph: Bool = false,
        in context: ModelContext,
    ) {
        upsertModel(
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
        upsertModel(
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
        upsertModel(
            existing: existing,
            make: { CachedRelationship(remote: dto) },
            update: { $0.apply(remote: dto) },
            in: context,
        )
    }

    private static func applyConversation(_ dto: RemoteConversationDTO, in context: ModelContext) throws {
        upsertModel(
            existing: try fetchConversation(id: dto.id, in: context),
            make: { CachedConversation(remote: dto) },
            update: { $0.apply(remote: dto) },
            in: context,
        )
    }

    private static func applyConversationMember(_ dto: RemoteConversationMemberDTO, in context: ModelContext) throws {
        upsertModel(
            existing: try fetchMember(conversationId: dto.conversationId, actorId: dto.actorId, in: context),
            make: { CachedConversationMember(remote: dto) },
            update: { $0.applySyncUpsert(dto) },
            in: context,
        )
    }

    private static func applyMessage(_ dto: RemoteMessageDTO, existing: CachedMessage?, in context: ModelContext) {
        upsertModel(
            existing: existing,
            make: { CachedMessage(remote: dto) },
            update: { $0.apply(remote: dto) },
            in: context,
        )
    }

    // MARK: - Onboarding hydration (REST rows enter the sync flow)

    /// Apply REST-fetched onboarding rows through the same upsert path a
    /// `/v1/sync` envelope uses:
    ///   - idempotent by server id
    ///   - tombstoned rows are never resurrected
    ///   - a locally-advanced read cursor is never regressed
    ///   - pending outbox mutations are untouched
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
            applyMessage(dto, existing: try fetchMessage(id: dto.id, in: context), in: context)
        }
        for dto in members {
            if let existing = try fetchMember(conversationId: dto.conversationId, actorId: dto.actorId, in: context) {
                existing.advanceReadCursorIfAhead(dto.lastReadSequence, status: dto.status)
            } else {
                context.insert(CachedConversationMember(remote: dto))
            }
        }
        try context.save()
    }

    // MARK: - Archive merge & restoration fences

    typealias ArchiveRestoreFence = ConversationRestoreFence

    static func archiveRestoreFence(conversationId: String, in context: ModelContext) throws -> ArchiveRestoreFence {
        let prior = try cachedMessages(conversationId: conversationId, in: context)
        return ArchiveRestoreFence(
            observedDeletion: try conversationDeletedAt(conversationId, in: context),
            preexistingMessageIDs: Set(prior.map(\.id)),
        )
    }

    static func conversationDeletedAt(_ id: String, in context: ModelContext) throws -> Date? {
        try SyncTombstoneBook.conversationDeletedAt(id, in: context)
    }

    static func deletedConversationIDs(in context: ModelContext) throws -> Set<String> {
        try SyncTombstoneBook.deletedConversationIDs(in: context)
    }

    private static func cachedMessages(conversationId: String, in context: ModelContext) throws -> [CachedMessage] {
        try context.fetch(FetchDescriptor<CachedMessage>(predicate: #Predicate { $0.conversationId == conversationId }))
    }

    /// A receipt-authorized rebuild can retire only the precise old conversation
    /// tombstone observed before its authoritative reads. A newer deletion or a
    /// failed/incomplete read cannot be overwritten by delayed pages.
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
                if let existing = try fetchMessage(id: dto.id, in: context),
                   existing.conversationId != conversationId {
                    throw URLError(.cannotParseResponse)
                }
            }
            let activeIDs = Set(messages.lazy.filter { $0.deletedAt == nil }.map(\.id))
            // The archive flow does not mutate the outbox. An obsolete cache
            // row must not shadow its still-pending outbox counterpart.
            for row in try cachedMessages(conversationId: conversationId, in: context)
                where restoration.preexistingMessageIDs.contains(row.id) && !activeIDs.contains(row.id) {
                context.delete(row)
            }
        } else if tombstone != nil {
            if completedReadback != nil { throw URLError(.cannotParseResponse) }
            return
        }

        if let summary, summary.id == conversationId, try fetchConversation(id: conversationId, in: context) == nil {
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
        // A rebuilt thread has a new authoritative read cursor. For an
        // additive merge in an existing chat, leave the local member alone.
        if let summary, summary.id == conversationId, let readThrough = summary.lastReadSequence {
            if let member = try fetchMember(conversationId: conversationId, actorId: myActorId, in: context) {
                if restoration != nil {
                    member.lastReadSequence = readThrough
                    member.status = "active"
                }
            } else {
                context.insert(
                    CachedConversationMember(
                        remote: .activeMember(
                            conversationId: conversationId,
                            actorId: myActorId,
                            lastReadSequence: readThrough,
                        ),
                    ),
                )
            }
        }

        for dto in messages where dto.conversationId == conversationId && dto.deletedAt == nil {
            if try SyncTombstoneBook.hasActive(table: SyncTable.messages.rawValue, rowId: dto.id, in: context) {
                continue
            }
            let present = try fetchMessage(id: dto.id, in: context)
            if let present {
                guard restoration?.preexistingMessageIDs.contains(present.id) == true,
                      present.deletedAt == nil,
                      present.editedAt.map({ $0 <= (dto.editedAt ?? .distantPast) }) ?? true else {
                    continue
                }
            }
            applyMessage(dto, existing: present, in: context)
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

    // MARK: - Fetch helpers

    static func fetchActor(id: String, in context: ModelContext) throws -> CachedActor? {
        try context.fetch(FetchDescriptor<CachedActor>(predicate: #Predicate { $0.id == id })).first
    }

    static func fetchConversation(id: String, in context: ModelContext) throws -> CachedConversation? {
        try context.fetch(FetchDescriptor<CachedConversation>(predicate: #Predicate { $0.id == id })).first
    }

    private static func fetchMessage(id: String, in context: ModelContext) throws -> CachedMessage? {
        try context.fetch(FetchDescriptor<CachedMessage>(predicate: #Predicate { $0.id == id })).first
    }

    private static func fetchMessageBurst(id: String, in context: ModelContext) throws -> CachedMessageBurst? {
        try context.fetch(FetchDescriptor<CachedMessageBurst>(predicate: #Predicate { $0.id == id })).first
    }

    private static func fetchMoment(id: String, in context: ModelContext) throws -> CachedMoment? {
        try context.fetch(FetchDescriptor<CachedMoment>(predicate: #Predicate { $0.id == id })).first
    }

    private static func fetchMomentInteraction(id: String, in context: ModelContext) throws -> CachedMomentInteraction? {
        try context.fetch(FetchDescriptor<CachedMomentInteraction>(predicate: #Predicate { $0.id == id })).first
    }

    static func fetchFriendRequest(id: String, in context: ModelContext) throws -> CachedFriendRequest? {
        try context.fetch(FetchDescriptor<CachedFriendRequest>(predicate: #Predicate { $0.id == id })).first
    }

    static func fetchRelationship(id: String, in context: ModelContext) throws -> CachedRelationship? {
        try context.fetch(FetchDescriptor<CachedRelationship>(predicate: #Predicate { $0.id == id })).first
    }

    private static func fetchGroupInvitation(id: String, in context: ModelContext) throws -> CachedGroupInvitation? {
        try context.fetch(FetchDescriptor<CachedGroupInvitation>(predicate: #Predicate { $0.id == id })).first
    }

    private static func fetchMemoryItem(id: String, in context: ModelContext) throws -> CachedMemoryItem? {
        try context.fetch(FetchDescriptor<CachedMemoryItem>(predicate: #Predicate { $0.id == id })).first
    }

    private static func fetchWorldEvent(id: String, in context: ModelContext) throws -> CachedWorldEvent? {
        try context.fetch(FetchDescriptor<CachedWorldEvent>(predicate: #Predicate { $0.id == id })).first
    }

    private static func fetchMember(conversationId: String, actorId: String, in context: ModelContext) throws -> CachedConversationMember? {
        try context.fetch(
            FetchDescriptor<CachedConversationMember>(predicate: #Predicate {
                $0.conversationId == conversationId && $0.actorId == actorId
            }),
        ).first
    }

    private static func decode<T: Decodable>(_ type: T.Type, upsert: SyncUpsert) throws -> T {
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601WithFractional
            return try decoder.decode(T.self, from: upsert.payload.data)
        } catch {
            logger.error(
                "sync payload decode failed for table \(upsert.table, privacy: .public): \(String(describing: error), privacy: .public)",
            )
            throw error
        }
    }
}
