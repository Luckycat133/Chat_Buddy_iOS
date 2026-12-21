import Foundation
import os.log

/// Persistence wrapper around `UserDefaults`.
///
/// `nonisolated`: this is a pure data wrapper with no UI state, so it must not
/// inherit the project's `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`. Being
/// MainActor-isolated had two consequences:
/// ① its static `encoder`/`decoder`/`logger` could not be referenced from the
///    `Sendable` closure inside `setAsync` (the compiler warned about it), and
/// ② the deinit of an instance released off the main actor was rescheduled onto
///    the actor's executor (`swift_task_deinitOnExecutorImpl`), which is the
///    frame the CI crash report pointed at.
nonisolated final class StorageService {
    static let shared = StorageService()

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.chatbuddy.ios", category: "StorageService")

    /// Fresh instance per call — JSON coders are not thread-safe, and this one
    /// is reached from the main thread, from `setAsync`'s detached task and from
    /// the APIClient actor's executor.
    private static var encoder: JSONEncoder { JSONEncoder() }
    private static var decoder: JSONDecoder { JSONDecoder() }

    enum ImportValidationError: LocalizedError {
        case keyNotAllowed(String)
        case payloadTooLarge(key: String, size: Int, max: Int)
        case totalPayloadTooLarge(size: Int, max: Int)
        case persistenceVerificationFailed(key: String)

        var errorDescription: String? {
            switch self {
            case .keyNotAllowed(let key):
                return "Import contains unsupported storage key: \(key)"
            case .payloadTooLarge(let key, let size, let max):
                return "Import payload for key \(key) is too large (\(size) bytes, max \(max))."
            case .totalPayloadTooLarge(let size, let max):
                return "Import payload is too large (\(size) bytes, max \(max))."
            case .persistenceVerificationFailed(let key):
                return "Failed to verify persisted import data for key: \(key)"
            }
        }
    }

    static let allowedImportKeys: Set<String> = [
        "accentColor",
        "apiConfig",
        "apiProfiles",
        "backgrounds",
        "bookmarks",
        "chatSessions",
        "drafts",
        "friends.groups",
        "friends.meta",
        "greetingCooldowns",
        "intimacy",
        "knowledgeBase",
        "knowledgeGraph.custom",
        "memories",
        "moments",
        "personas.custom",
        "ragIndex",
        "social",
        "stickers",
        "userProfile",
    ]

    static let maxImportItemBytes = 2 * 1024 * 1024
    static let maxImportTotalBytes = 20 * 1024 * 1024

    private struct PendingAsyncTask {
        let id: UUID
        let task: Task<Void, Never>
    }

    private let defaults: UserDefaults
    private let prefix = "chat-buddy:"
    private let asyncTasksLock = NSLock()
    private var pendingAsyncTasks: [String: PendingAsyncTask] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func get<T: Codable>(_ key: String, default defaultValue: T) -> T {
        let fullKey = prefixedKey(key)
        guard let data = defaults.data(forKey: fullKey) else { return defaultValue }
        do {
            return try Self.decoder.decode(T.self, from: data)
        } catch {
            Self.logger.error("Error decoding key \"\(key)\": \(error.localizedDescription)")
            return defaultValue
        }
    }

    func get<T: Codable>(_ key: String) -> T? {
        let fullKey = prefixedKey(key)
        guard let data = defaults.data(forKey: fullKey) else { return nil }
        do {
            return try Self.decoder.decode(T.self, from: data)
        } catch {
            Self.logger.error("Error decoding key \"\(key)\": \(error.localizedDescription)")
            return nil
        }
    }

    @discardableResult
    func set<T: Codable>(_ key: String, value: T) -> Bool {
        let fullKey = prefixedKey(key)
        do {
            let data = try Self.encoder.encode(value)
            defaults.set(data, forKey: fullKey)
            return true
        } catch {
            Self.logger.error("Error encoding key \"\(key)\": \(error.localizedDescription)")
            return false
        }
    }

    /// Asynchronous save — encodes off the main thread for large payloads,
    /// coalescing/cancelling prior in-flight writes for the same key.
    func setAsync<T: Codable>(_ key: String, value: T) {
        let fullKey = prefixedKey(key)
        let defaultsBox = UnsafeSendableBox(defaults)
        let taskID = UUID()
        let task = Task.detached(priority: .utility) { [weak self] in
            defer {
                self?.removePendingAsyncTask(forKey: fullKey, id: taskID)
            }
            await withTaskCancellationHandler {
                do {
                    let data = try Self.encoder.encode(value)
                    try Task.checkCancellation()
                    let keyName = fullKey
                    let payload = data
                    let box = defaultsBox
                    await MainActor.run {
                        box.value.set(payload, forKey: keyName)
                    }
                } catch is CancellationError {
                    Self.logger.debug("setAsync cancelled for key \"\(key)\"")
                } catch {
                    Self.logger.error("Error encoding key \"\(key)\" async: \(error.localizedDescription)")
                }
            } onCancel: {
                Self.logger.debug("setAsync cancelled for key \"\(key)\"")
            }
        }
        asyncTasksLock.lock()
        let previous = pendingAsyncTasks[fullKey]
        pendingAsyncTasks[fullKey] = PendingAsyncTask(id: taskID, task: task)
        asyncTasksLock.unlock()
        previous?.task.cancel()
    }

    func remove(_ key: String) {
        defaults.removeObject(forKey: prefixedKey(key))
    }

    /// One-time storage key migration.
    ///
    /// Copies the raw persisted payload from `legacyFullKey` (which must already include
    /// the full `"chat-buddy:"` prefix as previously stored) to the canonical prefixed
    /// form of `newKey`, then deletes the legacy key.
    ///
    /// Idempotent: a no-op when the legacy key is absent, so it is safe to call on every
    /// load. Used to migrate legacy double-prefixed keys such as `chat-buddy:chat-buddy-stickers`
    /// to the canonical `chat-buddy:stickers`.
    @discardableResult
    func migrate(legacyFullKey: String, to newKey: String) -> Bool {
        guard let data = defaults.data(forKey: legacyFullKey) else { return false }
        defaults.set(data, forKey: prefixedKey(newKey))
        defaults.removeObject(forKey: legacyFullKey)
        Self.logger.info("Migrated storage from \"\(legacyFullKey, privacy: .public)\" to \"\(newKey, privacy: .public)\"")
        return true
    }

    func clear() {
        let allKeys = defaults.dictionaryRepresentation().keys
        for key in allKeys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }

    func exportAll() -> [String: Data] {
        var result: [String: Data] = [:]
        let allKeys = defaults.dictionaryRepresentation().keys
        for key in allKeys where key.hasPrefix(prefix) {
            if let data = defaults.data(forKey: key) {
                let shortKey = String(key.dropFirst(prefix.count))
                result[shortKey] = data
            }
        }
        return result
    }

    func importAll(_ data: [String: Data]) -> Int {
        do {
            return try importAllValidated(data)
        } catch {
            Self.logger.error("Import rejected: \(error.localizedDescription)")
            return 0
        }
    }

    @discardableResult
    func importAllValidated(_ data: [String: Data]) throws -> Int {
        // Preflight the complete batch before changing any existing key.
        var totalBytes = 0
        for (key, value) in data {
            guard Self.allowedImportKeys.contains(key) else {
                throw ImportValidationError.keyNotAllowed(key)
            }
            guard value.count <= Self.maxImportItemBytes else {
                throw ImportValidationError.payloadTooLarge(
                    key: key,
                    size: value.count,
                    max: Self.maxImportItemBytes
                )
            }
            totalBytes += value.count
            guard totalBytes <= Self.maxImportTotalBytes else {
                throw ImportValidationError.totalPayloadTooLarge(
                    size: totalBytes,
                    max: Self.maxImportTotalBytes
                )
            }
        }
        // Snapshot previous values before mutating so a failure can roll back.
        var previousSnapshot: [(fullKey: String, previousData: Data?)] = []
        previousSnapshot.reserveCapacity(data.count)
        var writtenKeys: [String] = []
        writtenKeys.reserveCapacity(data.count)
        for (key, value) in data {
            let fullKey = prefixedKey(key)
            previousSnapshot.append((fullKey, defaults.data(forKey: fullKey)))
            defaults.set(value, forKey: fullKey)
            writtenKeys.append(fullKey)
        }
        // Verify persistence round-trip for every written key; roll back on mismatch.
        for (index, fullKey) in writtenKeys.enumerated() {
            let expected = data[String(fullKey.dropFirst(prefix.count))]
            let persisted = defaults.data(forKey: fullKey)
            if persisted == nil || persisted != expected {
                var rollbackFailures: [String] = []
                for entry in previousSnapshot {
                    if let prev = entry.previousData {
                        defaults.set(prev, forKey: entry.fullKey)
                        if defaults.data(forKey: entry.fullKey) != prev {
                            rollbackFailures.append(entry.fullKey)
                        }
                    } else {
                        defaults.removeObject(forKey: entry.fullKey)
                        if defaults.data(forKey: entry.fullKey) != nil {
                            rollbackFailures.append(entry.fullKey)
                        }
                    }
                }
                if !rollbackFailures.isEmpty {
                    Self.logger.error("Rollback verification failed for keys: \(rollbackFailures.joined(separator: ", "), privacy: .public)")
                }
                _ = index
                throw ImportValidationError.persistenceVerificationFailed(key: fullKey)
            }
        }
        return data.count
    }

    private func removePendingAsyncTask(forKey key: String, id: UUID) {
        asyncTasksLock.withLock {
            if pendingAsyncTasks[key]?.id == id {
                pendingAsyncTasks.removeValue(forKey: key)
            }
        }
    }

    private func prefixedKey(_ key: String) -> String {
        key.hasPrefix(prefix) ? key : "\(prefix)\(key)"
    }
}

private struct UnsafeSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
