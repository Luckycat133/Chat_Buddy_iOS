import Foundation
import SwiftData
import os

/// Delta sync coordinator per skill §"Sync coordinator".
///
/// Row application lives in `EventApplier` (§10) with policy in
/// `ConflictResolver`; this actor owns cursor transport, iterative multi-page
/// catch-up, and atomic outbox/cursor commit per envelope.
public actor SyncCoordinator {
    public static let maxPagesPerSyncPass = 500

    public nonisolated struct ServerEnvelope: Sendable, Codable {
        public let cursor: String
        public let upserts: [SyncUpsert]
        public let tombstones: [SyncTombstone]
        public let serverTime: Date
        public let hasMore: Bool

        public init(
            cursor: String,
            upserts: [SyncUpsert],
            tombstones: [SyncTombstone],
            serverTime: Date,
            hasMore: Bool,
        ) {
            self.cursor = cursor
            self.upserts = upserts
            self.tombstones = tombstones
            self.serverTime = serverTime
            self.hasMore = hasMore
        }
    }

    private let http: HTTPClient
    private let context: ModelContext
    private let cursorStore: SyncCursorStore
    private let outbox: OutboxStore
    private let flushOutbox: @Sendable () async -> Void
    private let lifetime: CloudAccountLifetime?
    private let logger = CloudLogger.sync

    public init(
        http: HTTPClient,
        context: ModelContext,
        cursorStore: SyncCursorStore,
        outbox: OutboxStore,
        flushOutbox: @escaping @Sendable () async -> Void,
        lifetime: CloudAccountLifetime? = nil,
    ) {
        self.http = http
        self.context = context
        self.cursorStore = cursorStore
        self.outbox = outbox
        self.flushOutbox = flushOutbox
        self.lifetime = lifetime
    }

    /// Run an initial sync and flush pending outbox mutations.
    public func initialSync(accountId: String) async throws {
        try await runSync(accountId: accountId)
        try lifetime?.check()
        await flushOutbox()
    }

    /// Run a cursor-based delta sync iteratively across `hasMore` pages without
    /// unbounded async stack recursion. Fails closed if `maxPagesPerSyncPass` is exceeded.
    public func runSync(accountId: String, maxPages: Int = SyncCoordinator.maxPagesPerSyncPass) async throws {
        guard maxPages > 0 else { throw URLError(.cannotParseResponse) }
        for _ in 0..<maxPages {
            try lifetime?.check()
            let currentCursor = await cursor(for: accountId)
            let envelope = try await http.get(
                Endpoints.sync(cursor: currentCursor),
                as: ServerEnvelope.self,
            )
            try await apply(envelope: envelope, accountId: accountId)
            if !envelope.hasMore {
                return
            }
        }
        throw URLError(.cannotParseResponse)
    }

    private func cursor(for accountId: String) async -> String? {
        await MainActor.run {
            self.lifetime.ifActive(fallback: nil) {
                self.cursorStore.readCursor(accountId: accountId)
            }
        }
    }

    /// Applies the envelope, reconciles accepted outbox mutations, and advances
    /// the sync cursor in one atomic `@MainActor` turn so no interleaved main-actor
    /// suspension can split `pendingIdempotencyKeys` from outbox reconciliation.
    private func apply(envelope: ServerEnvelope, accountId: String) async throws {
        try await MainActor.run {
            try self.lifetime.performChecked(in: self.context) { context in
                let pendingEntries = self.outbox.loadUnsettled(accountId: accountId)
                let pendingKeys = Set(pendingEntries.map(\.idempotencyKey))
                let result = try EventApplier.apply(
                    envelope: envelope,
                    in: context,
                    pendingIdempotencyKeys: pendingKeys,
                )
                if !result.reconciledIdempotencyKeys.isEmpty {
                    for entry in pendingEntries where result.reconciledIdempotencyKeys.contains(entry.idempotencyKey) {
                        self.outbox.markAccepted(id: entry.id)
                    }
                }
                self.cursorStore.writeCursor(accountId: accountId, cursor: envelope.cursor)
            }
        }
    }
}

// MARK: - Envelope row types

public nonisolated struct SyncUpsert: Sendable, Codable, Equatable {
    public let table: String
    public let id: String
    public let payload: ServerPayload

    public init(table: String, id: String, payload: ServerPayload) {
        self.table = table
        self.id = id
        self.payload = payload
    }
}

public nonisolated struct SyncTombstone: Sendable, Codable, Equatable {
    public let table: String
    public let id: String
    public let deletedAt: Date

    public init(table: String, id: String, deletedAt: Date) {
        self.table = table
        self.id = id
        self.deletedAt = deletedAt
    }
}

/// Wrapper around the server-side JSON payload for a sync upsert.
public nonisolated struct ServerPayload: Codable, Sendable, Equatable {
    public let data: Data

    public init(from decoder: Decoder) throws {
        self.data = try AnyJSON(from: decoder).canonicalJSONData()
    }

    public init(data: Data) {
        self.data = data
    }

    public func encode(to encoder: Encoder) throws {
        try JSONDecoder().decode(AnyJSON.self, from: data)
            .encode(to: encoder)
    }
}
