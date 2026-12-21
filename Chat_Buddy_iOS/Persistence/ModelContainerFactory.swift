import CryptoKit
import Foundation
import os.log
import SwiftData

/// Owns the `ModelContainer` lifecycle. SwiftData on iOS 17+ uses the
/// CloudKit-incompatible local-only container; the cloud runtime is the
/// authoritative source, so this is a strict local cache.
///
/// Per skill §"Replace local authority with cache":
///   - SwiftData replaces UserDefaults arrays.
///   - Keychain holds session; SwiftData holds cache; UserDefaults holds
///     only small preferences.
public enum ModelContainerFactory {
    static func makeAccountStore(
        namespace: String,
        accountId: String,
        storageRoot: URL? = nil,
    ) throws -> ModelContainer {
        let root: URL
        if let storageRoot {
            root = storageRoot
        } else {
            root = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true,
            ).appendingPathComponent("ChatBuddyAccounts", isDirectory: true)
        }
        let key = SHA256.hash(data: Data("\(namespace)\u{0}\(accountId)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        let directory = root.appendingPathComponent(key, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let storeURL = directory.appendingPathComponent("cache.store")
        let config = ModelConfiguration(
            "AccountCache",
            schema: schema,
            url: storeURL,
            cloudKitDatabase: .none,
        )
        let destination = try ModelContainer(for: schema, configurations: [config])
        if storageRoot == nil {
            let previous = ModelConfiguration("ChatBuddyCloudCache", schema: schema)
            if previous.url.standardizedFileURL != storeURL.standardizedFileURL,
               FileManager.default.fileExists(atPath: previous.url.path) {
                do {
                    let legacy = try ModelContainer(for: schema, configurations: [previous])
                    try migrateLegacyOutbox(accountId: accountId, from: legacy, to: destination)
                } catch {
                    // Preserve destination cache if legacy outbox store cannot be opened or migrated.
                    Logger.app(category: "ModelContainerFactory").warning("Legacy outbox migration skipped: \(error.localizedDescription)")
                }
            }
        }
        return destination
    }

    /// The former store did not record an owner on most cache rows. Its
    /// per-account outbox is the only data that can be migrated safely.
    @MainActor
    static func migrateLegacyOutbox(accountId: String, from legacy: ModelContainer, to destination: ModelContainer) throws {
        let source = ModelContext(legacy)
        let target = ModelContext(destination)
        let descriptor = FetchDescriptor<OutboxMutation>(predicate: #Predicate { $0.accountId == accountId })
        let pending = try source.fetch(descriptor)
        guard !pending.isEmpty else { return }
        let existingRows = try target.fetch(descriptor)
        var existing: [String: OutboxMutation] = [:]
        existing.reserveCapacity(existingRows.count)
        for row in existingRows {
            if let prior = existing[row.id] {
                guard prior.idempotencyKey == row.idempotencyKey, prior.method == row.method,
                      prior.path == row.path, prior.bodyData == row.bodyData
                else { throw CocoaError(.fileWriteFileExists) }
                continue
            }
            existing[row.id] = row
        }
        var skippedConflicts = 0
        var insertedCount = 0
        for row in pending {
            if let saved = existing[row.id] {
                guard saved.idempotencyKey == row.idempotencyKey, saved.method == row.method,
                      saved.path == row.path, saved.bodyData == row.bodyData
                else {
                    skippedConflicts += 1
                    Logger.app(category: "ModelContainerFactory").warning(
                        "Skipping conflicting legacy outbox row id=\(row.id, privacy: .public) for account=\(accountId, privacy: .public)"
                    )
                    continue
                }
                continue
            }
            target.insert(OutboxMutation(
                id: row.id, accountId: row.accountId, idempotencyKey: row.idempotencyKey,
                method: row.method, path: row.path, bodyData: row.bodyData, state: row.state,
                attempts: row.attempts, lastError: row.lastError, createdAt: row.createdAt, updatedAt: row.updatedAt,
            ))
            existing[row.id] = row
            insertedCount += 1
        }
        if insertedCount > 0 || skippedConflicts > 0 {
            try target.save()
        }
        if skippedConflicts == 0 {
            for row in pending { source.delete(row) }
            do {
                try source.save()
            } catch {
                Logger.app(category: "ModelContainerFactory").warning(
                    "Legacy outbox source cleanup failed after destination save: \(error.localizedDescription)"
                )
            }
        } else {
            Logger.app(category: "ModelContainerFactory").warning(
                "Preserving legacy outbox source due to \(skippedConflicts) conflicting row(s) for account=\(accountId, privacy: .public)"
            )
        }
    }

    static func makeDeviceSettings() throws -> ModelContainer {
        let schema = Schema([CachedDeviceSetting.self])
        let config = ModelConfiguration("ChatBuddyDeviceSettings", schema: schema, cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: [config])
    }

    public static func makeInMemory(schema: Schema) throws -> ModelContainer {
        let config = ModelConfiguration(
            "ChatBuddyCloudCacheInMemory-\(UUID().uuidString)",
            schema: schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
        )
        return try ModelContainer(for: schema, configurations: [config])
    }

    /// Single source of truth for the cache schema. New models append here.
    public static let schema = Schema([
        CachedActor.self,
        CachedConversation.self,
        CachedConversationMember.self,
        CachedMessage.self,
        CachedMessageBurst.self,
        CachedMoment.self,
        CachedMomentInteraction.self,
        CachedFriendRequest.self,
        CachedRelationship.self,
        CachedGroupInvitation.self,
        CachedMemoryItem.self,
        CachedWorldEvent.self,
        CachedTombstone.self,
        CachedSyncCursor.self,
        OutboxMutation.self,
        CachedDeviceSetting.self,
    ])
}
