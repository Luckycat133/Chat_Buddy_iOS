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
    private struct Flight {
        let accountId: String
        let task: Task<Void, Error>
    }
    private var activeSync: Flight?
    private var pendingFollowUpSync = false
    private var syncGeneration: UInt64 = 0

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
    /// unbounded async stack recursion. Coalesces overlapping calls into a
    /// single-flight pass plus at most one follow-up pass. Fails closed if
    /// `maxPagesPerSyncPass` is exceeded.
    public func runSync(accountId: String, maxPages: Int = SyncCoordinator.maxPagesPerSyncPass) async throws {
        guard maxPages > 0 else { throw URLError(.cannotParseResponse) }
        try lifetime?.check()
        guard http.permitsSync(for: accountId) else { throw CancellationError() }
        if let existing = activeSync, !existing.task.isCancelled {
            guard existing.accountId == accountId else { throw CancellationError() }
            pendingFollowUpSync = true
            try await existing.task.value
            return
        }
        syncGeneration &+= 1
        let generation = syncGeneration
        let task = Task<Void, Error> { [weak self] in
            guard let self else { return }
            try await self.runSyncLoop(accountId: accountId, maxPages: maxPages, generation: generation)
        }
        activeSync = Flight(accountId: accountId, task: task)
        defer {
            if syncGeneration == generation, activeSync?.task == task {
                activeSync = nil
                pendingFollowUpSync = false
            }
        }
        try await task.value
    }

    private func runSyncLoop(accountId: String, maxPages: Int, generation: UInt64) async throws {
        var remainingFollowUps = 1
        var isFirstPass = true
        while isFirstPass || (remainingFollowUps > 0 && shouldRunFollowUp(generation: generation)) {
            if !isFirstPass {
                remainingFollowUps -= 1
                clearPendingFollowUp()
            }
            isFirstPass = false
            try await performSyncPass(accountId: accountId, maxPages: maxPages)
        }
    }

    private func shouldRunFollowUp(generation: UInt64) -> Bool {
        pendingFollowUpSync && !Task.isCancelled && syncGeneration == generation && !(lifetime?.isActive == false)
    }

    private func clearPendingFollowUp() {
        pendingFollowUpSync = false
    }

    private func performSyncPass(accountId: String, maxPages: Int) async throws {
        var requestedCursors = Set<String>()
        var pagesFetched = 0
        var completedAllPages = false
        while pagesFetched < maxPages {
            try lifetime?.check()
            try Task.checkCancellation()
            let currentCursor = try await cursor(for: accountId)
            try Task.checkCancellation()
            let envelope = try await http.get(
                Endpoints.sync(cursor: currentCursor),
                as: ServerEnvelope.self,
            )
            try lifetime?.check()
            try Task.checkCancellation()
            // Only detect cycles within this pass; opaque tokens cannot be ordered.
            // A terminal echo may replay an idempotent outbox acknowledgement.
            if let currentCursor { requestedCursors.insert(currentCursor) }
            let terminalEcho = !envelope.hasMore && envelope.cursor == currentCursor
            guard !envelope.cursor.isEmpty,
                  terminalEcho || !requestedCursors.contains(envelope.cursor) else {
                throw URLError(.cannotParseResponse)
            }
            try await apply(envelope: envelope, accountId: accountId)
            pagesFetched += 1
            if !envelope.hasMore {
                completedAllPages = true
                break
            }
        }
        if !completedAllPages {
            throw NSError(
                domain: "com.chatbuddy.ios.sync",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Sync exceeded maximum page limit (\(maxPages))."]
            )
        }
    }

    private func cursor(for accountId: String) async throws -> String? {
        try await MainActor.run {
            try self.lifetime.performIfActive {
                try self.cursorStore.readChecked(accountId: accountId)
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
                        try self.outbox.markAccepted(id: entry.id)
                    }
                }
                try self.cursorStore.commitCursor(accountId: accountId, cursor: envelope.cursor)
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
