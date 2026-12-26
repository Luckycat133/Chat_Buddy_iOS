import Foundation

private nonisolated struct OutboxAcceptedMessageResponse: Codable, Sendable {
    let id: String
    let sequence: Int
}

/// `@MainActor` durable message-send queue coordinator bridging `OutboxStore`
/// and `HTTPClient` behind `CloudAccountLifetime` checks.
@MainActor
enum ConversationOutboxTransport {
    private static func requiredAccountId(
        from accountIdProvider: @Sendable () async -> String?,
    ) async throws -> String {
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

    static func enqueueMessage(
        http _: HTTPClient,
        outbox: OutboxStore,
        accountIdProvider: @Sendable () async -> String?,
        lifetime: CloudAccountLifetime?,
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
        let accountId = try await requiredAccountId(from: accountIdProvider)
        let endpoint = Endpoints.sendMessage(
            conversationId: conversationId,
            idempotencyKey: idempotencyKey,
        )
        try lifetime.performIfActive {
            _ = try outbox.enqueue(
                accountId: accountId,
                method: "POST",
                path: endpoint.path,
                idempotencyKey: idempotencyKey,
                body: body,
            )
        }
        return idempotencyKey
    }

    static func sendMessage(
        http: HTTPClient,
        outbox: OutboxStore,
        accountIdProvider: @Sendable () async -> String?,
        lifetime: CloudAccountLifetime?,
        conversationId: String,
        content: String,
        replyToMessageId: String? = nil,
    ) async throws -> ConversationRepository.SendResult {
        let idempotencyKey = try await enqueueMessage(
            http: http,
            outbox: outbox,
            accountIdProvider: accountIdProvider,
            lifetime: lifetime,
            conversationId: conversationId,
            content: content,
            replyToMessageId: replyToMessageId,
        )
        return try await flushOne(
            http: http,
            outbox: outbox,
            accountIdProvider: accountIdProvider,
            lifetime: lifetime,
            idempotencyKey: idempotencyKey,
        )
    }

    static func flushOutbox(
        http: HTTPClient,
        outbox: OutboxStore,
        accountIdProvider: @Sendable () async -> String?,
        lifetime: CloudAccountLifetime?,
    ) async throws -> [ConversationRepository.SendResult] {
        guard let accountId = await accountIdProvider() else { return [] }
        let pending = lifetime.ifActive(fallback: []) {
            outbox.loadPending(accountId: accountId)
        }
        var results: [ConversationRepository.SendResult] = []
        for entry in pending {
            let result = try await flushOne(
                http: http,
                outbox: outbox,
                lifetime: lifetime,
                accountId: accountId,
                idempotencyKey: entry.idempotencyKey,
            )
            results.append(result)
        }
        return results
    }

    static func flushOne(
        http: HTTPClient,
        outbox: OutboxStore,
        accountIdProvider: @Sendable () async -> String?,
        lifetime: CloudAccountLifetime?,
        idempotencyKey: String,
    ) async throws -> ConversationRepository.SendResult {
        let accountId = try await requiredAccountId(from: accountIdProvider)
        return try await flushOne(
            http: http,
            outbox: outbox,
            lifetime: lifetime,
            accountId: accountId,
            idempotencyKey: idempotencyKey,
        )
    }

    private static func flushOne(
        http: HTTPClient,
        outbox: OutboxStore,
        lifetime: CloudAccountLifetime?,
        accountId: String,
        idempotencyKey: String,
    ) async throws -> ConversationRepository.SendResult {
        try lifetime?.check()
        let entry = lifetime.ifActive(fallback: nil) {
            outbox.loadPending(accountId: accountId).first { $0.idempotencyKey == idempotencyKey }
        }
        guard let entry else {
            return ConversationRepository.SendResult(
                accepted: false,
                conflict: false,
                messageId: nil,
                sequence: nil,
            )
        }
        try lifetime.performIfActive {
            try outbox.markSending(id: entry.id)
        }
        do {
            let endpoint = Endpoints.sendMessage(
                conversationId: Endpoints.conversationId(fromMessagePath: entry.path),
                idempotencyKey: entry.idempotencyKey,
            )
            let response = try await http.sendJSON(
                endpoint,
                method: entry.method,
                body: entry.bodyData,
                as: OutboxAcceptedMessageResponse.self,
            )
            try lifetime.performIfActive {
                try outbox.markAccepted(id: entry.id)
            }
            return ConversationRepository.SendResult(
                accepted: true,
                conflict: false,
                messageId: response.id,
                sequence: response.sequence,
            )
        } catch let error as APIError where error.isConflict {
            try lifetime.performIfActive {
                try outbox.markConflict(id: entry.id)
            }
            return ConversationRepository.SendResult(
                accepted: false,
                conflict: true,
                messageId: nil,
                sequence: nil,
            )
        } catch {
            if lifetime.isScopeActive {
                try? outbox.markFailed(id: entry.id, error: String(describing: error))
            }
            throw error
        }
    }
}
