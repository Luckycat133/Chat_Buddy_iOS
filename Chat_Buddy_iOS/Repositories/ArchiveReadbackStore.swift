import Foundation
import SwiftData

/// Account-cache record of a confirmed server archive merge write.
/// Contains no archive body, preview token, credentials, or message text.
nonisolated struct ArchiveReadbackWindow: Codable, Sendable, Equatable {
    let conversationId: String
    let start: Int
    let rebuilt: Bool
    let observedDeletion: Date?
    let serverDeletionCutoff: Date?
    let id: UUID
}

/// Persists and validates pending archive-merge readback receipts in the
/// per-account SwiftData `CachedDeviceSetting` table so interrupted readbacks
/// remain retryable across app restarts without re-submitting merge commits.
struct ArchiveReadbackStore {
    static let keyPrefix = "cloud.archive-readback:"

    private enum WindowCodec {
        nonisolated static func encode(_ window: ArchiveReadbackWindow) throws -> Data {
            let encoder = JSONEncoder()
            return try encoder.encode(window)
        }

        nonisolated static func decode(from data: Data) throws -> ArchiveReadbackWindow {
            let decoder = JSONDecoder()
            return try decoder.decode(ArchiveReadbackWindow.self, from: data)
        }
    }

    let context: ModelContext

    func retain(_ receipt: PortableBackupMergeService.Receipt) throws {
        let restored = Set(receipt.restoredConversationIds ?? [])
        for id in receipt.affectedConversationIds {
            guard let start = receipt.affectedConversationStarts[id], start >= 0,
                  UUID(uuidString: id) != nil else {
                throw URLError(.cannotParseResponse)
            }
            let key = Self.storageKey(for: id)
            let saved = try fetchSetting(forKey: key)
            let prior = try saved.map { try decodeWindow(from: $0) }
            let rebuilt = restored.contains(id)
            let observedDeletion = rebuilt
                ? try SyncTombstoneBook.conversationDeletedAt(id, in: context)
                : prior?.observedDeletion
            let cutoff = rebuilt ? receipt.restoredAt : prior?.serverDeletionCutoff
            guard !rebuilt || cutoff != nil else {
                throw URLError(.cannotParseResponse)
            }
            let window = ArchiveReadbackWindow(
                conversationId: id,
                start: min(start, prior?.start ?? start),
                rebuilt: rebuilt || prior?.rebuilt == true,
                observedDeletion: observedDeletion,
                serverDeletionCutoff: cutoff,
                id: UUID(),
            )
            let value = String(decoding: try JSONEncoder().encode(window), as: UTF8.self)
            let now = Date()
            if let saved {
                saved.value = value
                saved.updatedAt = now
            } else {
                context.insert(CachedDeviceSetting(key: key, value: value, updatedAt: now))
            }
        }
        try context.save()
    }

    func loadPending() throws -> [ArchiveReadbackWindow] {
        let rows = try context.fetch(FetchDescriptor<CachedDeviceSetting>())
        return try rows
            .filter { $0.key.hasPrefix(Self.keyPrefix) }
            .map { row in
                let item = try decodeWindow(from: row)
                guard UUID(uuidString: item.conversationId) != nil,
                      item.start >= 0,
                      Self.storageKey(for: item.conversationId) == row.key else {
                    throw URLError(.cannotParseResponse)
                }
                return item
            }
            .sorted { $0.conversationId < $1.conversationId }
    }

    /// Confirms the exact `ArchiveReadbackWindow` that authorized a readback
    /// is still untouched before retiring tombstones and deleting the receipt.
    func verifyUnchanged(_ expected: ArchiveReadbackWindow) throws -> CachedDeviceSetting {
        let key = Self.storageKey(for: expected.conversationId)
        guard let row = try fetchSetting(forKey: key),
              try decodeWindow(from: row) == expected else {
            throw CancellationError()
        }
        return row
    }

    private static func storageKey(for conversationId: String) -> String {
        keyPrefix + conversationId
    }

    private func fetchSetting(forKey key: String) throws -> CachedDeviceSetting? {
        try context.fetch(
            FetchDescriptor<CachedDeviceSetting>(predicate: #Predicate { $0.key == key }),
        ).first
    }

    private func decodeWindow(from row: CachedDeviceSetting) throws -> ArchiveReadbackWindow {
        try JSONDecoder().decode(ArchiveReadbackWindow.self, from: Data(row.value.utf8))
    }
}
