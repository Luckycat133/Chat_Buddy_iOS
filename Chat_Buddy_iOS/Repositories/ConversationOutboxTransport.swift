import Foundation

private nonisolated struct OutboxAcceptedMessageResponse: Codable, Sendable {
    let id: String
    let sequence: Int
}

/// Durable message-send queue coordinator bridging `OutboxStore` and `HTTPClient`.
///
/// Pure `Sendable` value type: holds no SwiftData context reference directly and
/// performs all `OutboxStore` state transitions on `@MainActor` behind
/// `CloudAccountLifetime` checks.
nonisolated struct ConversationOutboxTransport: Sendable {
    let http: HTTPClient
    let outbox: OutboxStore
    let accountIdProvider: @Sendable () async -> String?
    let lifetime: CloudAccountLifetime?

    func requiredAccountId() async throws -> String {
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

    func enqueueMessage(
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
        let outbox = self.outbox
        let lifetime = self.lifetime
        try await MainActor.run {
            try lifetime.performIfActive {
                try outbox.enqueue(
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

    func sendMessage(
        conversationId: String,
        content: String,
        replyToMessageId: String? = nil,
    ) async throws -> ConversationRepository.SendResult {
        let idempotencyKey = try await enqueueMessage(
            conversationId: conversationId,
            content: content,
            replyToMessageId: replyToMessageId,
        )
        return try await flushOne(idempotencyKey: idempotencyKey)
    }

    func flushOutbox() async throws -> [ConversationRepository.SendResult] {
        guard let accountId = await accountIdProvider() else { return [] }
        let outbox = self.outbox
        let lifetime = self.lifetime
        let pending = await MainActor.run { () -> [OutboxStore.Mutation] in
            lifetime.ifActive(fallback: []) {
                outbox.loadPending(accountId: accountId)
            }
        }
        var results: [ConversationRepository.SendResult] = []
        for entry in pending {
            let result = try await flushOne(
                accountId: accountId,
                idempotencyKey: entry.idempotencyKey,
            )
            results.append(result)
        }
        return results
    }

    func flushOne(idempotencyKey: String) async throws -> ConversationRepository.SendResult {
        let accountId = try await requiredAccountId()
        return try await flushOne(accountId: accountId, idempotencyKey: idempotencyKey)
    }

    private func flushOne(
        accountId: String,
        idempotencyKey: String,
    ) async throws -> ConversationRepository.SendResult {
        try lifetime?.check()
        let outbox = self.outbox
        let lifetime = self.lifetime
        let entry = await MainActor.run { () -> OutboxStore.Mutation? in
            lifetime.ifActive(fallback: nil) {
                outbox.loadPending(accountId: accountId).first { $0.idempotencyKey == idempotencyKey }
            }
        }
        guard let entry else {
            return ConversationRepository.SendResult(
                accepted: false,
                conflict: false,
                messageId: nil,
                sequence: nil,
            )
        }
        try await MainActor.run {
            try lifetime.performIfActive {
                outbox.markSending(id: entry.id)
            }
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
            try await MainActor.run {
                try lifetime.performIfActive {
                    outbox.markAccepted(id: entry.id)
                }
            }
            return ConversationRepository.SendResult(
                accepted: true,
                conflict: false,
                messageId: response.id,
                sequence: response.sequence,
            )
        } catch let error as APIError where error.isConflict {
            try await MainActor.run {
                try lifetime.performIfActive {
                    outbox.markConflict(id: entry.id)
                }
            }
            return ConversationRepository.SendResult(
                accepted: false,
                conflict: true,
                messageId: nil,
                sequence: nil,
            )
        } catch {
            await MainActor.run {
                guard lifetime.isScopeActive else { return }
                outbox.markFailed(id: entry.id, error: String(describing: error))
            }
            throw error
        }
    }
}
