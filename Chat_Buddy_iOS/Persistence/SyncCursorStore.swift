import Foundation
import SwiftData

/// Cursor store backed by SwiftData. The cloud cursor is opaque
/// base64url-encoded `{ "eventId": "uuid", "occurredAt": "iso" }` produced
/// by the server.
@MainActor
public final class SyncCursorStore {
    private let context: ModelContext
    /// Non-isolated teardown on purpose — see `LegacyImporter.nonisolated deinit`
    /// for the full story: with `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` a
    /// `@MainActor` class gets an *isolated* deinit, and releasing such an
    /// instance from a non-main thread makes Swift run the deinit through a
    /// task on the actor's executor, which freed the instance twice
    /// ("malloc: pointer being freed was not allocated", CI runs 40057054236 /
    /// 40059118662). The teardown only releases the SwiftData context, which
    /// does not need the main actor.
    nonisolated deinit {}



    private let persist: @MainActor (ModelContext) throws -> Void

    public convenience init(context: ModelContext) {
        self.init(context: context, persist: { try $0.save() })
    }

    init(context: ModelContext, persist: @escaping @MainActor (ModelContext) throws -> Void) {
        self.context = context
        self.persist = persist
    }

    private func row(accountId: String) throws -> CachedSyncCursor? {
        let descriptor = FetchDescriptor<CachedSyncCursor>(
            predicate: #Predicate { $0.accountId == accountId },
        )
        return try context.fetch(descriptor).first
    }

    // Keep the nonthrowing API for legacy callers. Sync must distinguish
    // a missing row (initial sync) from an unreadable cursor.
    public func readCursor(accountId: String) -> String? {
        try? readChecked(accountId: accountId)
    }

    func readChecked(accountId: String) throws -> String? {
        try row(accountId: accountId)?.cursor
    }

    public func writeCursor(accountId: String, cursor: String) {
        try? commitCursor(accountId: accountId, cursor: cursor)
    }

    func commitCursor(accountId: String, cursor: String) throws {
        // Restore only the cursor on failure. Rolling back the shared context
        // could discard unrelated edits or outbox work.
        if let existing = try row(accountId: accountId) {
            let previous = (existing.cursor, existing.updatedAt)
            existing.cursor = cursor
            existing.updatedAt = Date()
            do {
                try persist(context)
            } catch {
                existing.cursor = previous.0
                existing.updatedAt = previous.1
                throw error
            }
        } else {
            let inserted = CachedSyncCursor(accountId: accountId, cursor: cursor, updatedAt: Date())
            context.insert(inserted)
            do {
                try persist(context)
            } catch {
                context.delete(inserted)
                throw error
            }
        }
    }

    public func clearCursor(accountId: String) {
        let descriptor = FetchDescriptor<CachedSyncCursor>(
            predicate: #Predicate { $0.accountId == accountId },
        )
        if let existing = try? context.fetch(descriptor).first {
            context.delete(existing)
            try? context.save()
        }
    }
}