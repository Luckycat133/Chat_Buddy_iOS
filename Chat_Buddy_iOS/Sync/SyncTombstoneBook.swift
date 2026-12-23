import Foundation
import SwiftData

/// Encapsulates `CachedTombstone` key scoping and archive-restore replay
/// fences without altering the persisted SwiftData schema.
///
/// Storage layout invariant:
///   - `CachedTombstone.table` carries `@Attribute(.unique)` in the legacy
///     schema, so per-conversation active tombstones use `conversations|<id>`
///     while still reading legacy `"conversations"` rows.
///   - Verified archive rebuilds retire the active conversation tombstone into
///     `archive-restored-conversations|<id>` so delayed delta replays older
///     than the restore cutoff cannot re-hide the restored chat, whereas an
///     equal or newer deletion timestamp fails closed and applies normally.
enum SyncTombstoneBook {
    static let conversationsTable = "conversations"
    private static let scopedConversationPrefix = "conversations|"
    private static let archiveReplayPrefix = "archive-restored-conversations|"

    /// Local storage namespaces must never be accepted directly as server
    /// tombstone table names in a `/v1/sync` envelope.
    static func isReservedLocalNamespace(_ table: String) -> Bool {
        table.hasPrefix(scopedConversationPrefix) || table.hasPrefix(archiveReplayPrefix)
    }

    /// Evaluate whether an incoming tombstone is superseded by a newer active
    /// deletion or by an archive-restore replay cutoff.
    static func evaluateIncoming(
        table: String,
        rowId: String,
        deletedAt: Date,
        in context: ModelContext,
    ) throws -> (shouldIgnore: Bool, existing: CachedTombstone?) {
        let existing = try findActive(table: table, rowId: rowId, in: context)
        if table == conversationsTable,
           let retired = try findActive(table: archiveReplayKey(rowId), rowId: rowId, in: context),
           deletedAt < retired.deletedAt {
            return (true, existing)
        }
        if let existing, deletedAt < existing.deletedAt {
            return (true, existing)
        }
        return (false, existing)
    }

    static func record(
        table: String,
        rowId: String,
        deletedAt: Date,
        existing: CachedTombstone?,
        in context: ModelContext,
    ) {
        if let existing {
            existing.deletedAt = deletedAt
        } else {
            context.insert(
                CachedTombstone(
                    table: activeTombstoneKey(table, rowId),
                    rowId: rowId,
                    deletedAt: deletedAt,
                ),
            )
        }
    }

    static func hasActive(table: String, rowId: String, in context: ModelContext) throws -> Bool {
        try findActive(table: table, rowId: rowId, in: context) != nil
    }

    static func clearActive(table: String, rowId: String, in context: ModelContext) throws {
        for row in try matchingRows(table: table, rowId: rowId, in: context) {
            context.delete(row)
        }
    }

    static func findActive(table: String, rowId: String, in context: ModelContext) throws -> CachedTombstone? {
        try matchingRows(table: table, rowId: rowId, in: context).max { $0.deletedAt < $1.deletedAt }
    }

    static func conversationDeletedAt(_ id: String, in context: ModelContext) throws -> Date? {
        try findActive(table: conversationsTable, rowId: id, in: context)?.deletedAt
    }

    static func deletedConversationIDs(in context: ModelContext) throws -> Set<String> {
        let rows = try context.fetch(FetchDescriptor<CachedTombstone>())
        return Set(
            rows.filter {
                $0.table == conversationsTable || $0.table == activeTombstoneKey(conversationsTable, $0.rowId)
            }.map(\.rowId),
        )
    }

    /// Retire an active conversation tombstone into the archive-restore replay
    /// fence once all authoritative pages for a receipt-backed rebuild commit.
    static func retireRestoredConversation(
        _ conversationId: String,
        serverDeletionCutoff: Date?,
        currentTombstone: CachedTombstone?,
        in context: ModelContext,
    ) throws {
        guard let cutoff = serverDeletionCutoff ?? currentTombstone?.deletedAt else { return }
        let key = archiveReplayKey(conversationId)
        if let replayFence = try findActive(table: key, rowId: conversationId, in: context) {
            replayFence.deletedAt = max(replayFence.deletedAt, cutoff)
        } else {
            context.insert(CachedTombstone(table: key, rowId: conversationId, deletedAt: cutoff))
        }
        for oldDeletion in try matchingRows(table: conversationsTable, rowId: conversationId, in: context) {
            context.delete(oldDeletion)
        }
    }

    private static func matchingRows(
        table: String,
        rowId: String,
        in context: ModelContext,
    ) throws -> [CachedTombstone] {
        let scopedKey = activeTombstoneKey(table, rowId)
        return try context.fetch(
            FetchDescriptor<CachedTombstone>(predicate: #Predicate {
                ($0.table == table || $0.table == scopedKey) && $0.rowId == rowId
            }),
        )
    }

    private static func activeTombstoneKey(_ table: String, _ rowId: String) -> String {
        table == conversationsTable ? scopedConversationPrefix + rowId : table
    }

    private static func archiveReplayKey(_ conversationId: String) -> String {
        archiveReplayPrefix + conversationId
    }
}
