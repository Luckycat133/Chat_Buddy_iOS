import Foundation
import SwiftData
import os

/// Conversation and message repository per skill §"Chat UI" + §"Make
/// offline behavior explicit".
///
///   - Server is authoritative for sequence numbers and burst closure.
///   - Client sends individual messages immediately with stable
///     idempotency keys.
///   - Server collapses same-burst messages into one `MessageBurst`; the
///     UI may render them as separate rows but must NOT make AI decisions
///     locally.
///   - On re-entry, the client replays any unsent mutations from the
///     outbox; the server deduplicates by `(conversation_id,
///     client_idempotency_key)`.
public actor ConversationRepository {
    typealias ArchiveReadback = ArchiveReadbackWindow

    private let http: HTTPClient
    private let context: ModelContext
    private let outbox: OutboxStore
    private let accountIdProvider: @Sendable () async -> String?
    private let lifetime: CloudAccountLifetime?
    private let logger = CloudLogger.sync

    public init(
        http: HTTPClient,
        context: ModelContext,
        outbox: OutboxStore,
        accountIdProvider: @escaping @Sendable () async -> String?,
        lifetime: CloudAccountLifetime? = nil,
    ) {
        self.http = http
        self.context = context
        self.outbox = outbox
        self.accountIdProvider = accountIdProvider
        self.lifetime = lifetime
    }

    /// Identifiable so SwiftUI `List`/`ForEach` can render rows directly.
    public struct ConversationListItem: Sendable, Equatable, Identifiable {
        public let id: String
        public let type: String
        public let publicName: String?
        public let unreadCount: Int
        public let lastReadSequence: Int?
        public let lastMessagePreview: String?
        public let lastActivityAt: Date?

        public init(
            id: String,
            type: String,
            publicName: String?,
            unreadCount: Int,
            lastMessagePreview: String?,
            lastActivityAt: Date?,
            lastReadSequence: Int? = nil,
        ) {
            self.id = id
            self.type = type
            self.publicName = publicName
            self.unreadCount = unreadCount
            self.lastReadSequence = lastReadSequence
            self.lastMessagePreview = lastMessagePreview
            self.lastActivityAt = lastActivityAt
        }
    }

    public func listConversations() async throws -> [ConversationListItem] {
        try await listConversations(endpoint: Endpoints.conversations)
    }

    private func listConversations(endpoint: APIEndpoint) async throws -> [ConversationListItem] {
        struct Response: Codable, Sendable { let items: [Item] }
        struct Item: Codable, Sendable {
            let id: String
            let type: String
            let publicName: String?
            let unreadCount: Int?
            let lastReadSequence: Int?
            let lastMessagePreview: String?
            let createdAt: Date
        }
        let response = try await http.get(endpoint, as: Response.self)
        return response.items.map {
            ConversationListItem(
                id: $0.id,
                type: $0.type,
                publicName: $0.publicName,
                unreadCount: $0.unreadCount ?? 0,
                lastMessagePreview: $0.lastMessagePreview,
                lastActivityAt: $0.createdAt,
                lastReadSequence: $0.lastReadSequence,
            )
        }
    }

    public func listMessages(
        conversationId: String,
        cursor: Int? = nil,
        limit: Int = ConversationPageCursor.livePageLimit,
    ) async throws -> [RemoteMessageDTO] {
        struct Response: Codable, Sendable { let items: [RemoteMessageDTO] }
        let response = try await http.get(
            Endpoints.messages(conversationId: conversationId, cursor: cursor, limit: limit),
            as: Response.self,
        )
        return response.items
    }

    // MARK: Archive merge readback & reconciliation

    func retainArchiveReadback(_ receipt: PortableBackupMergeService.Receipt) async throws {
        guard await accountIdProvider() != nil else { throw CancellationError() }
        try await MainActor.run {
            try self.lifetime.performChecked(in: self.context) { context in
                try ArchiveReadbackStore(context: context).retain(receipt)
            }
        }
    }

    func pendingArchiveReadback() async throws -> [ArchiveReadback] {
        guard await accountIdProvider() != nil else { throw CancellationError() }
        return try await MainActor.run {
            try self.lifetime.performChecked(in: self.context) { context in
                try ArchiveReadbackStore(context: context).loadPending()
            }
        }
    }

    func reconcileRetainedArchiveReadback(myActorId: String) async throws {
        let pending = try await pendingArchiveReadback()
        var firstError: (any Error)?
        for window in pending {
            do {
                try await refreshArchiveMerge(
                    conversationIds: [window.conversationId],
                    starts: [window.conversationId: window.start],
                    myActorId: myActorId,
                    restoredConversationIds: window.rebuilt ? [window.conversationId] : [],
                    retainedWindow: window,
                )
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    /// The merge route has already committed. Refresh only its declared
    /// timelines via the authoritative read endpoint; don't send or queue.
    func refreshArchiveMerge(
        conversationIds: [String],
        starts: [String: Int],
        myActorId: String,
        restoredConversationIds: [String] = [],
        retainedWindow: ArchiveReadback? = nil,
    ) async throws {
        try lifetime?.check()
        let restored = Set(restoredConversationIds)
        guard restored.isSubset(of: Set(conversationIds)) else {
            throw URLError(.cannotParseResponse)
        }
        let fences = try await MainActor.run {
            try self.lifetime.performChecked(in: self.context) { context in
                try restored.reduce(into: [String: EventApplier.ArchiveRestoreFence]()) { result, id in
                    let fence = try EventApplier.archiveRestoreFence(conversationId: id, in: context)
                    if let retainedWindow {
                        try EventApplier.ArchiveRestoreFence.validateDeletionBoundary(
                            currentDeletion: fence.observedDeletion,
                            expectedObservedDeletion: retainedWindow.observedDeletion,
                            serverDeletionCutoff: retainedWindow.serverDeletionCutoff,
                        )
                    }
                    result[id] = fence
                }
            }
        }

        var summaries: [ConversationListItem] = []
        if restored.count < conversationIds.count {
            summaries = try await listConversations()
        }
        if !restored.isEmpty {
            guard restored.count <= 100, restored.allSatisfy({ UUID(uuidString: $0) != nil }) else {
                throw URLError(.cannotParseResponse)
            }
            let rebuilt = try await listConversations(
                endpoint: Endpoints.conversations(archiveRecoveryIDs: Array(restored)),
            )
            guard Set(rebuilt.map(\.id)) == restored, rebuilt.count == restored.count else {
                throw URLError(.cannotParseResponse)
            }
            summaries.removeAll { restored.contains($0.id) }
            summaries.append(contentsOf: rebuilt)
        }

        for id in conversationIds {
            guard let firstSequence = starts[id] else { throw URLError(.cannotParseResponse) }
            let summary = summaries.first { $0.id == id }
            let fence = fences[id]
            if fence != nil, summary.map({ RemoteConversationType(serverValue: $0.type).isDirect }) != true {
                throw URLError(.cannotParseResponse)
            }

            let cursor = ConversationPageCursor(
                conversationId: id,
                startSequence: firstSequence,
                limit: ConversationPageCursor.restorePageLimit,
            )
            // Buffer the bounded server window before clearing the old
            // tombstone. A failed later page must not reveal half a restore.
            let lifetime = self.lifetime
            let checkedRows = try await cursor.collectWindow { pageStart, pageLimit in
                try lifetime?.check()
                return try await self.listMessages(
                    conversationId: id,
                    cursor: pageStart,
                    limit: pageLimit,
                )
            }
            try await MainActor.run {
                try self.lifetime.performChecked(in: self.context) { context in
                    let retainedRow = try retainedWindow.map {
                        try ArchiveReadbackStore(context: context).verifyUnchanged($0)
                    }
                    try EventApplier.cacheArchiveMergeRows(
                        conversationId: id,
                        summary: summary,
                        messages: checkedRows,
                        myActorId: myActorId,
                        in: context,
                        restoration: fence,
                        serverDeletionCutoff: retainedWindow?.serverDeletionCutoff,
                        completedReadback: retainedRow,
                    )
                }
            }
        }
    }

    // MARK: Cache-first reads (offline rendering)

    private struct CachedConversationActivity {
        var latest: CachedMessage?
        var unreadCount = 0

        mutating func include(_ message: CachedMessage, readThrough: Int) {
            // The last fetched row wins ties, as in a stable sequence sort.
            if message.sequence > readThrough { unreadCount += 1 }
            if let latest, latest.sequence > message.sequence { return }
            latest = message
        }
    }

    /// Render the chats list from the SwiftData cache without any network
    /// call. Delta sync (runSync) refreshes the same rows.
    public func cachedConversationList(myActorId: String? = nil) async -> [ConversationListItem] {
        await MainActor.run { () -> [ConversationListItem] in
            self.lifetime.readIfActive(in: self.context, fallback: []) { context in
                guard let tombstoneSet = try? EventApplier.deletedConversationIDs(in: context) else { return [] }
                let conversations = (try? context.fetch(
                    FetchDescriptor<CachedConversation>(
                        sortBy: [SortDescriptor(\.createdAt, order: .reverse)],
                    ),
                )) ?? []
                let messages = (try? context.fetch(FetchDescriptor<CachedMessage>())) ?? []
                let members = (try? context.fetch(FetchDescriptor<CachedConversationMember>())) ?? []
                let actors = (try? context.fetch(FetchDescriptor<CachedActor>())) ?? []
                let actorNames = Dictionary(uniqueKeysWithValues: actors.map { ($0.id, $0.publicName) })

                let myMemberships = Dictionary(
                    members.lazy.filter { $0.actorId == myActorId }.map { ($0.conversationId, $0) },
                    uniquingKeysWith: { first, _ in first },
                )
                var activity: [String: CachedConversationActivity] = [:]
                for message in messages where message.deletedAt == nil {
                    let readThrough = myMemberships[message.conversationId]?.lastReadSequence ?? 0
                    activity[message.conversationId, default: .init()].include(message, readThrough: readThrough)
                }

                var items: [ConversationListItem] = []
                for conversation in conversations where !tombstoneSet.contains(conversation.id) {
                    let summary = activity[conversation.id]
                    let last = summary?.latest
                    let myMember = myMemberships[conversation.id]
                    let kind = RemoteConversationType(serverValue: conversation.type)
                    // A successfully rebuilt, server-listed private direct may
                    // legitimately be empty. Never surface unowned empty chats.
                    guard last != nil || (kind.isDirect && myMember?.status == "active") else { continue }
                    let title: String?
                    switch kind {
                    case .group:
                        title = conversation.publicName
                    case .hiddenAiDirect:
                        continue // never cached, never listed
                    case .direct, .unknown:
                        title = last.flatMap { actorNames[$0.senderActorId] } ?? conversation.publicName
                    }
                    items.append(
                        ConversationListItem(
                            id: conversation.id,
                            type: conversation.type,
                            publicName: title,
                            unreadCount: summary?.unreadCount ?? 0,
                            lastMessagePreview: last?.content,
                            lastActivityAt: last?.createdAt ?? conversation.createdAt,
                        ),
                    )
                }
                return items
            }
        }
    }

    /// Cached messages for a conversation, oldest first, tombstoned rows
    /// removed. Renders instantly; network refresh replaces content.
    public func cachedMessages(conversationId: String) async -> [RemoteMessageDTO] {
        await MainActor.run { () -> [RemoteMessageDTO] in
            self.lifetime.readIfActive(in: self.context, fallback: []) { context in
                // A deleted conversation may still have old message cache rows.
                // Do not use them as a fallback before an authorized rebuild.
                do {
                    guard try EventApplier.conversationDeletedAt(conversationId, in: context) == nil else {
                        return []
                    }
                } catch {
                    return []
                }
                let rows = (try? context.fetch(
                    FetchDescriptor<CachedMessage>(
                        predicate: #Predicate { $0.conversationId == conversationId },
                        sortBy: [SortDescriptor(\.sequence)],
                    ),
                )) ?? []
                return rows.lazy.filter { $0.deletedAt == nil }.map { $0.asRemoteDTO() }
            }
        }
    }

    /// Local mark-read: advance the member's lastReadSequence so the
    /// unread badge clears. Server truth still comes from sync; this is
    /// presentation-only state.
    public func markReadLocally(conversationId: String, myActorId: String) async {
        await MainActor.run {
            self.lifetime.readIfActive(in: self.context, fallback: ()) { context in
                let members = (try? context.fetch(
                    FetchDescriptor<CachedConversationMember>(
                        predicate: #Predicate { $0.conversationId == conversationId && $0.actorId == myActorId },
                    ),
                )) ?? []
                let latest = (try? context.fetch(
                    FetchDescriptor<CachedMessage>(
                        predicate: #Predicate { $0.conversationId == conversationId && $0.deletedAt == nil },
                        sortBy: [SortDescriptor(\.sequence, order: .reverse)],
                    ),
                ))?.first?.sequence
                guard let latest, latest > 0 else { return }
                for member in members where member.lastReadSequence < latest {
                    member.lastReadSequence = latest
                }
                try? context.save()
            }
        }
    }

    // MARK: Onboarding hydration (sync-flow entry)

    /// Cache-side read cursor mirroring the server's unread badge: the
    /// member row anchors unread computation in `cachedConversationList`,
    /// so `serverUnreadCount` messages after the last read one are kept.
    /// Static + pure for unit testing.
    static func readThroughSequence(maxMessageSequence: Int, serverUnreadCount: Int, serverCursor: Int? = nil) -> Int {
        if let serverCursor { return max(0, serverCursor) }
        return max(0, maxMessageSequence - max(0, serverUnreadCount))
    }

    /// Persist the onboarding conversation into the sync-backed cache
    /// from the REST reads the onboarding flow already performs.
    public func hydrateOnboardingConversation(
        summary: ConversationListItem,
        messages: [RemoteMessageDTO],
        myActorId: String,
    ) async {
        let live = messages.filter { $0.deletedAt == nil }
        let member = RemoteConversationMemberDTO.activeMember(
            conversationId: summary.id,
            actorId: myActorId,
            lastReadSequence: Self.readThroughSequence(
                maxMessageSequence: live.map(\.sequence).max() ?? 0,
                serverUnreadCount: summary.unreadCount,
                serverCursor: summary.lastReadSequence,
            ),
        )
        let conversation = RemoteConversationDTO.restPlaceholder(
            id: summary.id,
            type: summary.type,
            publicName: summary.publicName,
            createdAt: live.map(\.createdAt).min() ?? Date(),
        )
        do {
            try await MainActor.run {
                try self.lifetime.performChecked(in: self.context) { context in
                    try EventApplier.hydrateOnboardingRows(
                        conversation: conversation,
                        messages: messages,
                        members: [member],
                        in: context,
                    )
                }
            }
        } catch {
            logger.notice(
                "onboarding cache hydration failed: \(String(describing: error), privacy: .public)",
            )
        }
    }

    // MARK: Group creation (skill §13)

    /// Create the group conversation shell. The group is not active until
    /// every invited actor confirms via `/v1/invitations/{id}/decision`.
    public struct CreateGroupResult: Sendable, Equatable {
        public let conversationId: String
        public let status: String
    }

    public func createGroup(
        name: String?,
        purpose: String?,
    ) async throws -> CreateGroupResult {
        struct Body: Codable, Sendable {
            let type: String
            let publicName: String?
            let purpose: String?
        }
        struct Response: Codable, Sendable {
            let id: String
            let status: String
        }
        let response = try await http.send(
            Endpoints.conversations,
            method: "POST",
            body: Body(type: "group", publicName: name, purpose: purpose),
            as: Response.self,
        )
        return CreateGroupResult(conversationId: response.id, status: response.status)
    }

    /// Invite one actor. Every invitee (human or AI) confirms.
    public func invite(conversationId: String, inviteeActorId: String) async throws -> String {
        struct Body: Codable, Sendable { let inviteeActorId: String }
        struct Response: Codable, Sendable { let id: String }
        let response = try await http.send(
            Endpoints.groupInvitations(conversationId: conversationId),
            method: "POST",
            body: Body(inviteeActorId: inviteeActorId),
            as: Response.self,
        )
        return response.id
    }

    /// Accept or decline a group invitation addressed to me.
    public func decideInvitation(id: String, accept: Bool) async throws -> String {
        struct Body: Codable, Sendable { let accept: Bool }
        struct Response: Codable, Sendable { let id: String; let status: String }
        let response = try await http.send(
            Endpoints.invitationDecision(id: id),
            method: "POST",
            body: Body(accept: accept),
            as: Response.self,
        )
        return response.status
    }

    /// Cached group invitations for the pending-decisions step.
    public struct InvitationRow: Sendable, Equatable, Identifiable {
        public let id: String
        public let conversationId: String
        public let inviteeActorId: String
        public let inviteeName: String
        public let status: String
    }

    public func cachedInvitations(conversationId: String) async -> [InvitationRow] {
        await MainActor.run { () -> [InvitationRow] in
            self.lifetime.readIfActive(in: self.context, fallback: []) { context in
                let invitations = (try? context.fetch(
                    FetchDescriptor<CachedGroupInvitation>(
                        predicate: #Predicate { $0.conversationId == conversationId },
                    ),
                )) ?? []
                let actors = (try? context.fetch(FetchDescriptor<CachedActor>())) ?? []
                let names = Dictionary(uniqueKeysWithValues: actors.map { ($0.id, $0.publicName) })
                return invitations.map {
                    InvitationRow(
                        id: $0.id,
                        conversationId: $0.conversationId,
                        inviteeActorId: $0.inviteeActorId,
                        inviteeName: names[$0.inviteeActorId] ?? $0.inviteeActorId,
                        status: $0.status,
                    )
                }
            }
        }
    }

    /// Cached conversation row (for wizard step 6 / open group check).
    public func cachedConversation(id: String) async -> CachedConversationSnapshot? {
        await MainActor.run { () -> CachedConversationSnapshot? in
            self.lifetime.readIfActive(in: self.context, fallback: nil) { context in
                guard let row = try? EventApplier.fetchConversation(id: id, in: context) else {
                    return nil
                }
                let members = (try? context.fetch(
                    FetchDescriptor<CachedConversationMember>(
                        predicate: #Predicate { $0.conversationId == id },
                    ),
                )) ?? []
                return CachedConversationSnapshot(
                    id: row.id,
                    type: row.type,
                    publicName: row.publicName,
                    status: row.status,
                    memberCount: members.filter { $0.status == "active" }.count,
                    deletedAt: nil,
                )
            }
        }
    }

    public struct SendResult: Sendable, Equatable {
        public let accepted: Bool
        public let conflict: Bool
        public let messageId: String?
        public let sequence: Int?
    }

    /// Enqueue only: persist the outbox row so the optimistic bubble
    /// renders as `queued` while the network round-trip happens. The
    /// caller then flushes by idempotency key.
    public func enqueueMessage(
        conversationId: String,
        content: String,
        replyToMessageId: String? = nil,
    ) async throws -> String {
        let idempotencyKey = UUID().uuidString
        let payload = OutboxMessagePayload(
            clientIdempotencyKey: idempotencyKey,
            content: content,
            replyToMessageId: replyToMessageId,
        )
        let body = try JSONEncoder().encode(payload)
        let accountId = try await requiredAccountId()
        let endpoint = Endpoints.sendMessage(
            conversationId: conversationId,
            idempotencyKey: idempotencyKey,
        )
        try await MainActor.run {
            try self.lifetime.performChecked(in: self.context) { _ in
                try self.outbox.enqueue(
                    accountId: accountId,
                    method: "POST",
                    path: endpoint.path,
                    idempotencyKey: idempotencyKey,
                    body: body,
                )
            }
        }
        return idempotencyKey
    }

    /// Send a message. Always writes the outbox row first so an immediate
    /// `accepted` failure does not lose the user's text. The OutboxStore
    /// persists across launches.
    public func sendMessage(
        conversationId: String,
        content: String,
        replyToMessageId: String? = nil,
    ) async throws -> SendResult {
        let idempotencyKey = try await enqueueMessage(
            conversationId: conversationId,
            content: content,
            replyToMessageId: replyToMessageId,
        )
        return try await flushOne(idempotencyKey: idempotencyKey)
    }

    public func flushOutbox() async throws -> [SendResult] {
        guard let accountId = await accountIdProvider() else { return [] }
        let pending = await MainActor.run {
            lifetime.readIfActive(in: context, fallback: []) { _ in
                outbox.loadPending(accountId: accountId)
            }
        }
        var results: [SendResult] = []
        for entry in pending {
            let result = try await flushOne(
                accountId: accountId,
                idempotencyKey: entry.idempotencyKey,
            )
            results.append(result)
        }
        return results
    }

    public func closeBurst(conversationId: String) async throws {
        struct Empty: Codable {}
        struct Response: Codable, Sendable { let closed: String? }
        _ = try await http.send(
            Endpoints.closeBurst(conversationId: conversationId),
            method: "POST",
            body: Optional<Empty>.none,
            as: Response.self,
        )
    }

    /// Flush one pending outbox mutation by idempotency key (retry path).
    public func flushOne(idempotencyKey: String) async throws -> SendResult {
        let accountId = try await requiredAccountId()
        return try await flushOne(accountId: accountId, idempotencyKey: idempotencyKey)
    }

    private func requiredAccountId() async throws -> String {
        guard let accountId = await accountIdProvider() else {
            throw APIError(
                code: .unauthorized,
                message: "missing account id",
                status: 401,
                requestId: nil,
                details: nil,
            )
        }
        return accountId
    }

    private func flushOne(accountId: String, idempotencyKey: String) async throws -> SendResult {
        try lifetime?.check()
        let entry = await MainActor.run { () -> OutboxStore.Mutation? in
            self.lifetime.readIfActive(in: self.context, fallback: nil) { _ in
                self.outbox.loadPending(accountId: accountId).first { $0.idempotencyKey == idempotencyKey }
            }
        }
        guard let entry else {
            return SendResult(accepted: false, conflict: false, messageId: nil, sequence: nil)
        }
        try await MainActor.run {
            try self.lifetime.performChecked(in: self.context) { _ in
                self.outbox.markSending(id: entry.id)
            }
        }
        do {
            struct Response: Codable, Sendable {
                let id: String
                let sequence: Int
            }
            let endpoint = Endpoints.sendMessage(
                conversationId: Endpoints.conversationId(fromMessagePath: entry.path),
                idempotencyKey: entry.idempotencyKey,
            )
            let response = try await http.sendJSON(
                endpoint,
                method: entry.method,
                body: entry.bodyData,
                as: Response.self,
            )
            try await MainActor.run {
                try self.lifetime.performChecked(in: self.context) { _ in
                    self.outbox.markAccepted(id: entry.id)
                }
            }
            return SendResult(
                accepted: true,
                conflict: false,
                messageId: response.id,
                sequence: response.sequence,
            )
        } catch let error as APIError where error.isConflict {
            try await MainActor.run {
                try self.lifetime.performChecked(in: self.context) { _ in
                    self.outbox.markConflict(id: entry.id)
                }
            }
            return SendResult(accepted: false, conflict: true, messageId: nil, sequence: nil)
        } catch {
            await MainActor.run {
                guard self.lifetime.isScopeActive else { return }
                self.outbox.markFailed(id: entry.id, error: String(describing: error))
            }
            throw error
        }
    }
}
