import Foundation
import SwiftData
import os

private nonisolated struct ConversationListWireItem: Codable, Sendable {
    let id: String
    let type: String
    let publicName: String?
    let unreadCount: Int?
    let lastReadSequence: Int?
    let lastMessagePreview: String?
    let createdAt: Date
}

private nonisolated struct ConversationListWireResponse: Codable, Sendable {
    let items: [ConversationListWireItem]
}

private nonisolated struct MessageListWireResponse: Codable, Sendable {
    let items: [RemoteMessageDTO]
}

private nonisolated struct CreateGroupWireBody: Codable, Sendable {
    let type: String
    let publicName: String?
    let purpose: String?
    let inviteeActorIds: [String]
}

private nonisolated struct CreateGroupWireResponse: Codable, Sendable {
    let id: String
    let status: String?
}

private nonisolated struct InviteActorWireBody: Codable, Sendable {
    let inviteeActorId: String
}

private nonisolated struct InviteActorWireResponse: Codable, Sendable {
    let id: String
}

private nonisolated struct InvitationDecisionWireBody: Codable, Sendable {
    let decision: String
}

private nonisolated struct InvitationDecisionWireResponse: Codable, Sendable {
    let id: String
    let status: String
}

private nonisolated struct CloseBurstWireResponse: Codable, Sendable {
    let closed: String?
}

/// Conversation and message repository per skill §"Chat UI" + §"Make
/// offline behavior explicit".
///
/// Coordinates REST endpoints while delegating:
///   - local SwiftData reads & cursor progression to `ConversationCacheQueries`
///   - durable outbox queuing & replay to `ConversationOutboxTransport`
///   - archive-merge receipt persistence & window paging to `ArchiveReadbackStore` / `ArchiveMergeReconciler`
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
        accountIdProvider: @escaping @Sendable () async -> String? = { nil },
        lifetime: CloudAccountLifetime? = nil,
    ) {
        self.http = http
        self.context = context
        self.outbox = outbox
        self.accountIdProvider = accountIdProvider
        self.lifetime = lifetime
    }

    public nonisolated struct ConversationListItem: Sendable, Equatable, Identifiable {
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
            lastReadSequence: Int? = nil,
            lastMessagePreview: String?,
            lastActivityAt: Date?,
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

    public nonisolated struct CreateGroupResult: Sendable, Equatable {
        public let conversationId: String
        public let status: String
    }

    public nonisolated struct InvitationRow: Sendable, Equatable, Identifiable {
        public let id: String
        public let conversationId: String
        public let inviteeActorId: String
        public let inviteeName: String
        public let status: String
    }

    public nonisolated struct SendResult: Sendable, Equatable {
        public let accepted: Bool
        public let conflict: Bool
        public let messageId: String?
        public let sequence: Int?
    }

    // MARK: - REST reads & group lifecycle

    public func listConversations() async throws -> [ConversationListItem] {
        try await listConversations(endpoint: Endpoints.conversations)
    }

    func listConversations(endpoint: APIEndpoint) async throws -> [ConversationListItem] {
        try lifetime?.check()
        let response = try await http.get(endpoint, as: ConversationListWireResponse.self)
        try lifetime?.check()
        return response.items.map {
            ConversationListItem(
                id: $0.id,
                type: $0.type,
                publicName: $0.publicName,
                unreadCount: $0.unreadCount ?? 0,
                lastReadSequence: $0.lastReadSequence,
                lastMessagePreview: $0.lastMessagePreview,
                lastActivityAt: $0.createdAt,
            )
        }
    }

    public func listMessages(
        conversationId: String,
        cursor: Int? = nil,
        limit: Int = ConversationPageCursor.livePageLimit,
    ) async throws -> [RemoteMessageDTO] {
        try lifetime?.check()
        let response = try await http.get(
            Endpoints.messages(conversationId: conversationId, cursor: cursor, limit: limit),
            as: MessageListWireResponse.self,
        )
        try lifetime?.check()
        return response.items
    }

    public func createGroup(
        name: String?,
        purpose: String?,
        inviteeActorIds: [String] = [],
    ) async throws -> CreateGroupResult {
        try lifetime?.check()
        let response = try await http.send(
            Endpoints.conversations,
            method: "POST",
            body: CreateGroupWireBody(
                type: "group",
                publicName: name,
                purpose: purpose,
                inviteeActorIds: inviteeActorIds,
            ),
            as: CreateGroupWireResponse.self,
        )
        try lifetime?.check()
        return CreateGroupResult(conversationId: response.id, status: response.status ?? "pending")
    }

    public func invite(conversationId: String, inviteeActorId: String) async throws -> String {
        try lifetime?.check()
        let response = try await http.send(
            Endpoints.groupInvitations(conversationId: conversationId),
            method: "POST",
            body: InviteActorWireBody(inviteeActorId: inviteeActorId),
            as: InviteActorWireResponse.self,
        )
        try lifetime?.check()
        return response.id
    }

    public func decideInvitation(id: String, accept: Bool) async throws -> String {
        try lifetime?.check()
        let response = try await http.send(
            Endpoints.invitationDecision(id: id),
            method: "POST",
            body: InvitationDecisionWireBody(decision: accept ? "accepted" : "declined"),
            as: InvitationDecisionWireResponse.self,
        )
        try lifetime?.check()
        return response.status
    }

    public func closeBurst(conversationId: String) async throws {
        try lifetime?.check()
        _ = try await http.send(
            Endpoints.closeBurst(conversationId: conversationId),
            method: "POST",
            body: Optional<EmptyBody>.none,
            as: CloseBurstWireResponse.self,
        )
        try lifetime?.check()
    }

    // MARK: - Archive merge readback & reconciliation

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
                try ArchiveMergeApplier.prepareFences(
                    restoredConversationIds: restored,
                    retainedWindow: retainedWindow,
                    in: context,
                )
            }
        }
        let windows = try await ArchiveMergeReconciler.collectVerifiedWindows(
            repository: self,
            conversationIds: conversationIds,
            starts: starts,
            restored: restored,
            fences: fences,
            lifetime: lifetime,
        )
        for window in windows {
            try await MainActor.run {
                try self.lifetime.performChecked(in: self.context) { context in
                    let retainedRow = try retainedWindow.map {
                        try ArchiveReadbackStore(context: context).verifyUnchanged($0)
                    }
                    try ArchiveMergeApplier.applyWindow(
                        conversationId: window.conversationId,
                        summary: window.summary,
                        messages: window.messages,
                        myActorId: myActorId,
                        in: context,
                        restoration: window.fence,
                        serverDeletionCutoff: retainedWindow?.serverDeletionCutoff,
                        completedReadback: retainedRow,
                    )
                }
            }
        }
    }

    // MARK: - Cache-first reads & onboarding hydration

    public func cachedConversationList(myActorId: String? = nil) async -> [ConversationListItem] {
        await MainActor.run {
            self.lifetime.readIfActive(in: self.context, fallback: []) { context in
                ConversationCacheQueries(context: context).conversationList(myActorId: myActorId)
            }
        }
    }

    public func cachedMessages(conversationId: String) async -> [RemoteMessageDTO] {
        await MainActor.run {
            self.lifetime.readIfActive(in: self.context, fallback: []) { context in
                ConversationCacheQueries(context: context).messages(conversationId: conversationId)
            }
        }
    }

    public func markReadLocally(conversationId: String, myActorId: String) async {
        await MainActor.run {
            self.lifetime.readIfActive(in: self.context, fallback: ()) { context in
                ConversationCacheQueries(context: context).markReadLocally(
                    conversationId: conversationId,
                    myActorId: myActorId,
                )
            }
        }
    }

    public func cachedInvitations(conversationId: String) async -> [InvitationRow] {
        await MainActor.run {
            self.lifetime.readIfActive(in: self.context, fallback: []) { context in
                ConversationCacheQueries(context: context).invitations(conversationId: conversationId)
            }
        }
    }

    public func cachedConversation(id: String) async -> CachedConversationSnapshot? {
        await MainActor.run {
            self.lifetime.readIfActive(in: self.context, fallback: nil) { context in
                ConversationCacheQueries(context: context).conversationSnapshot(id: id)
            }
        }
    }

    static func readThroughSequence(
        maxMessageSequence: Int,
        serverUnreadCount: Int,
        serverCursor: Int? = nil,
    ) -> Int {
        if let serverCursor { return max(0, serverCursor) }
        return max(0, maxMessageSequence - max(0, serverUnreadCount))
    }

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

    // MARK: - Durable outbox messaging

    public func enqueueMessage(
        conversationId: String,
        content: String,
        replyToMessageId: String? = nil,
    ) async throws -> String {
        try await ConversationOutboxTransport.enqueueMessage(
            http: http,
            outbox: outbox,
            accountIdProvider: accountIdProvider,
            lifetime: lifetime,
            conversationId: conversationId,
            content: content,
            replyToMessageId: replyToMessageId,
        )
    }

    public func sendMessage(
        conversationId: String,
        content: String,
        replyToMessageId: String? = nil,
    ) async throws -> SendResult {
        try await ConversationOutboxTransport.sendMessage(
            http: http,
            outbox: outbox,
            accountIdProvider: accountIdProvider,
            lifetime: lifetime,
            conversationId: conversationId,
            content: content,
            replyToMessageId: replyToMessageId,
        )
    }

    public func flushOutbox() async throws -> [SendResult] {
        try await ConversationOutboxTransport.flushOutbox(
            http: http,
            outbox: outbox,
            accountIdProvider: accountIdProvider,
            lifetime: lifetime,
        )
    }

    public func flushOne(idempotencyKey: String) async throws -> SendResult {
        try await ConversationOutboxTransport.flushOne(
            http: http,
            outbox: outbox,
            accountIdProvider: accountIdProvider,
            lifetime: lifetime,
            idempotencyKey: idempotencyKey,
        )
    }
}
