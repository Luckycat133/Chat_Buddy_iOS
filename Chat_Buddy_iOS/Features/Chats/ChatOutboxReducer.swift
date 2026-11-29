import Foundation

/// One renderable chat row. Merges server messages with optimistic local
/// outbox rows so the composer never blocks and failures stay visible.
public struct ChatRowModel: Identifiable, Equatable, Sendable {
    public enum Status: String, Equatable, Sendable {
        case delivered
        case queued
        case sending
        case failed
        case conflict
    }

    public let id: String
    public let conversationId: String
    public let senderActorId: String
    public let content: String
    public let createdAt: Date
    public let isFromHuman: Bool
    public let isLocalOnly: Bool
    public let idempotencyKey: String?
    public let status: Status
    public let replyToMessageId: String?

    public init(
        id: String,
        conversationId: String,
        senderActorId: String,
        content: String,
        createdAt: Date,
        isFromHuman: Bool,
        isLocalOnly: Bool,
        idempotencyKey: String?,
        status: Status,
        replyToMessageId: String? = nil,
    ) {
        self.id = id
        self.conversationId = conversationId
        self.senderActorId = senderActorId
        self.content = content
        self.createdAt = createdAt
        self.isFromHuman = isFromHuman
        self.isLocalOnly = isLocalOnly
        self.idempotencyKey = idempotencyKey
        self.status = status
        self.replyToMessageId = replyToMessageId
    }

    public static func fromServer(_ dto: RemoteMessageDTO) -> ChatRowModel {
        ChatRowModel(
            id: dto.id,
            conversationId: dto.conversationId,
            senderActorId: dto.senderActorId,
            content: dto.content,
            createdAt: dto.createdAt,
            isFromHuman: dto.isFromHuman,
            isLocalOnly: false,
            idempotencyKey: dto.clientIdempotencyKey,
            status: dto.status == "failed" ? .failed : .delivered,
            replyToMessageId: dto.replyToMessageId,
        )
    }
}

/// Reducer that merges authoritative server messages with pending local
/// outbox mutations. Rules:
///   - server rows win; an optimistic row disappears once the server
///     message carrying the same `clientIdempotencyKey` arrives
///   - failed/conflict outbox rows stay visible with a retry affordance
///   - ordering is by timestamp then local rows last (stable per burst)
public enum ChatOutboxReducer {
    public static func merge(
        server: [RemoteMessageDTO],
        outbox: [OutboxMutationSnapshot],
        now: Date = Date(),
    ) -> [ChatRowModel] {
        var rows = server.map(ChatRowModel.fromServer)
        let deliveredKeys: Set<String> = outbox.isEmpty ? [] : Set(server.lazy.map(\.clientIdempotencyKey))
        for entry in outbox where !deliveredKeys.contains(entry.idempotencyKey) {
            let status: ChatRowModel.Status
            switch entry.state {
            case .queued: status = .queued
            case .sending: status = .sending
            case .failed: status = .failed
            case .conflict: status = .conflict
            case .accepted: continue
            }
            rows.append(
                ChatRowModel(
                    id: "local-\(entry.idempotencyKey)",
                    conversationId: entry.conversationId,
                    senderActorId: entry.senderActorId ?? "00000000-local",
                    content: entry.content,
                    createdAt: entry.createdAt,
                    isFromHuman: true,
                    isLocalOnly: true,
                    idempotencyKey: entry.idempotencyKey,
                    status: status,
                ),
            )
        }
        rows.sort {
            if $0.createdAt == $1.createdAt {
                // Keep optimistic rows after equal-timestamp server rows.
                return $0.isLocalOnly == false && $1.isLocalOnly == true
            }
            return $0.createdAt < $1.createdAt
        }
        return rows
    }

    /// Server messages that should replace the local pending row.
    public static func reconciled(
        server: [RemoteMessageDTO],
    ) -> [RemoteMessageDTO] {
        var seen = Set<String>()
        return server.filter { dto in
            // Duplicate realtime/replay protection by idempotency key.
            seen.insert(dto.clientIdempotencyKey).inserted && dto.deletedAt == nil
        }
    }
}

/// Lightweight outbox snapshot decoupled from SwiftData models so the
/// reducer and tests do not need a model container.
public struct OutboxMutationSnapshot: Equatable, Sendable {
    public let idempotencyKey: String
    public let conversationId: String
    public let content: String
    public let senderActorId: String?
    public let state: OutboxState
    public let createdAt: Date

    public init(
        idempotencyKey: String,
        conversationId: String,
        content: String,
        senderActorId: String?,
        state: OutboxState,
        createdAt: Date,
    ) {
        self.idempotencyKey = idempotencyKey
        self.conversationId = conversationId
        self.content = content
        self.senderActorId = senderActorId
        self.state = state
        self.createdAt = createdAt
    }
}

/// Mirror of `OutboxStore.State` for pure logic contexts.
public enum OutboxState: String, Equatable, Sendable {
    case queued, sending, accepted, failed, conflict
}
