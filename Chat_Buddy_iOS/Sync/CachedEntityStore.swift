import Foundation
import SwiftData

/// Canonical sync table registry shared across `EventApplier`,
/// `CachedEntityStore`, and `ArchiveMergeApplier`.
nonisolated enum SyncTable: String, Sendable {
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

/// Centralized `@MainActor` SwiftData row lookup, upsert, deletion, and
/// actor-scoped `lastReadSequence` cursor mutations.
///
/// Keeping all `#Predicate` lookups and member cursor rules here eliminates
/// duplicated fetch boilerplate across `EventApplier`, `ArchiveMergeApplier`,
/// and repository cache projections while keeping `ModelContext` strictly on
/// the main actor.
enum CachedEntityStore {
    static func upsertModel<Model: PersistentModel>(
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

    // MARK: - Typed lookups

    static func fetchActor(id: String, in context: ModelContext) throws -> CachedActor? {
        try context.fetch(FetchDescriptor<CachedActor>(predicate: #Predicate { $0.id == id })).first
    }

    static func fetchConversation(id: String, in context: ModelContext) throws -> CachedConversation? {
        try context.fetch(FetchDescriptor<CachedConversation>(predicate: #Predicate { $0.id == id })).first
    }

    static func fetchMessage(id: String, in context: ModelContext) throws -> CachedMessage? {
        try context.fetch(FetchDescriptor<CachedMessage>(predicate: #Predicate { $0.id == id })).first
    }

    static func fetchMessages(conversationId: String, in context: ModelContext) throws -> [CachedMessage] {
        try context.fetch(
            FetchDescriptor<CachedMessage>(predicate: #Predicate { $0.conversationId == conversationId }),
        )
    }

    static func fetchMessageBurst(id: String, in context: ModelContext) throws -> CachedMessageBurst? {
        try context.fetch(FetchDescriptor<CachedMessageBurst>(predicate: #Predicate { $0.id == id })).first
    }

    static func fetchMoment(id: String, in context: ModelContext) throws -> CachedMoment? {
        try context.fetch(FetchDescriptor<CachedMoment>(predicate: #Predicate { $0.id == id })).first
    }

    static func fetchMomentInteraction(id: String, in context: ModelContext) throws -> CachedMomentInteraction? {
        try context.fetch(FetchDescriptor<CachedMomentInteraction>(predicate: #Predicate { $0.id == id })).first
    }

    static func fetchFriendRequest(id: String, in context: ModelContext) throws -> CachedFriendRequest? {
        try context.fetch(FetchDescriptor<CachedFriendRequest>(predicate: #Predicate { $0.id == id })).first
    }

    static func fetchRelationship(id: String, in context: ModelContext) throws -> CachedRelationship? {
        try context.fetch(FetchDescriptor<CachedRelationship>(predicate: #Predicate { $0.id == id })).first
    }

    static func fetchGroupInvitation(id: String, in context: ModelContext) throws -> CachedGroupInvitation? {
        try context.fetch(FetchDescriptor<CachedGroupInvitation>(predicate: #Predicate { $0.id == id })).first
    }

    static func fetchMemoryItem(id: String, in context: ModelContext) throws -> CachedMemoryItem? {
        try context.fetch(FetchDescriptor<CachedMemoryItem>(predicate: #Predicate { $0.id == id })).first
    }

    static func fetchWorldEvent(id: String, in context: ModelContext) throws -> CachedWorldEvent? {
        try context.fetch(FetchDescriptor<CachedWorldEvent>(predicate: #Predicate { $0.id == id })).first
    }

    static func fetchMember(
        conversationId: String,
        actorId: String,
        in context: ModelContext,
    ) throws -> CachedConversationMember? {
        try context.fetch(
            FetchDescriptor<CachedConversationMember>(predicate: #Predicate {
                $0.conversationId == conversationId && $0.actorId == actorId
            }),
        ).first
    }

    // MARK: - Row deletion

    static func deleteRow(table: SyncTable, rowId: String, in context: ModelContext) throws {
        switch table {
        case .actors:
            if let row = try fetchActor(id: rowId, in: context) { context.delete(row) }
        case .conversations:
            if let row = try fetchConversation(id: rowId, in: context) { context.delete(row) }
        case .conversationMembers:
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

    // MARK: - Actor-scoped read cursor progression

    /// Onboarding hydration advances `lastReadSequence` monotonically so a
    /// locally marked-read cursor is never regressed by a lagging REST badge.
    static func upsertOrAdvanceMemberReadCursor(
        _ dto: RemoteConversationMemberDTO,
        in context: ModelContext,
    ) throws {
        if let existing = try fetchMember(conversationId: dto.conversationId, actorId: dto.actorId, in: context) {
            existing.advanceReadCursorIfAhead(dto.lastReadSequence, status: dto.status)
        } else {
            context.insert(CachedConversationMember(remote: dto))
        }
    }

    /// Archive merge sets the authoritative server read cursor on rebuilt
    /// threads while leaving existing active memberships untouched on additive merges.
    static func upsertOrSetMemberReadCursor(
        conversationId: String,
        actorId: String,
        readThrough: Int,
        authoritativeRestore: Bool,
        in context: ModelContext,
    ) throws {
        if let existing = try fetchMember(conversationId: conversationId, actorId: actorId, in: context) {
            if authoritativeRestore {
                existing.lastReadSequence = readThrough
                existing.status = "active"
            }
        } else {
            context.insert(
                CachedConversationMember(
                    remote: .activeMember(
                        conversationId: conversationId,
                        actorId: actorId,
                        lastReadSequence: readThrough,
                    ),
                ),
            )
        }
    }

    /// Presentation-only local mark-read: advances only `actorId`'s membership
    /// rows up to the newest live message sequence in `conversationId`.
    static func advanceReadCursorToLatestMessage(
        conversationId: String,
        actorId: String,
        in context: ModelContext,
    ) {
        let members = (try? context.fetch(
            FetchDescriptor<CachedConversationMember>(
                predicate: #Predicate { $0.conversationId == conversationId && $0.actorId == actorId },
            ),
        )) ?? []
        let latest = (try? context.fetch(
            FetchDescriptor<CachedMessage>(
                predicate: #Predicate { $0.conversationId == conversationId && $0.deletedAt == nil },
                sortBy: [SortDescriptor(\.sequence, order: .reverse)],
            ),
        ))?.first?.sequence
        guard let latest, latest > 0 else { return }
        var changed = false
        for member in members where member.lastReadSequence < latest {
            member.lastReadSequence = latest
            changed = true
        }
        if changed {
            try? context.save()
        }
    }
}
