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

    private static let logger = Logger(subsystem: "com.chatbuddy.ios", category: "StorageService")

    /// Reusable encoder/decoder templates — call `makeEncoder()` / `makeDecoder()`
    /// so each call gets an isolated instance (JSON coders are not thread-safe).
    private static func makeEncoder() -> JSONEncoder { JSONEncoder() }
    private static func makeDecoder() -> JSONDecoder { JSONDecoder() }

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
        let generation: UInt64
        let task: Task<Void, Never>
    }

    private let defaults: UserDefaults
    private let prefix = "chat-buddy:"
    private let asyncTasksLock = NSLock()
    private var asyncGeneration: UInt64 = 0
    private var pendingAsyncTasks: [String: PendingAsyncTask] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func get<T: Codable>(_ key: String, default defaultValue: T) -> T {
        let fullKey = prefixedKey(key)
        guard let data = defaults.data(forKey: fullKey) else { return defaultValue }
        do {
            return try Self.makeDecoder().decode(T.self, from: data)
        } catch {
            Self.logger.error("Error decoding key \"\(key)\": \(error.localizedDescription)")
            return defaultValue
        }
    }

    func get<T: Codable>(_ key: String) -> T? {
        let fullKey = prefixedKey(key)
        guard let data = defaults.data(forKey: fullKey) else { return nil }
        do {
            return try Self.makeDecoder().decode(T.self, from: data)
        } catch {
            Self.logger.error("Error decoding key \"\(key)\": \(error.localizedDescription)")
            return nil
        }
    }

    @discardableResult
    func set<T: Codable>(_ key: String, value: T) -> Bool {
        let fullKey = prefixedKey(key)
        do {
            let data = try Self.makeEncoder().encode(value)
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
        let generation = asyncTasksLock.withLock {
            asyncGeneration &+= 1
            return asyncGeneration
        }
        let task = Task.detached(priority: .utility) { [weak self] in
            defer {
                self?.removePendingAsyncTask(forKey: fullKey, id: taskID)
            }
            await withTaskCancellationHandler {
                do {
                    try Task.checkCancellation()
                    guard let self, self.isAsyncGenerationCurrent(generation, forKey: fullKey, id: taskID) else {
                        Self.logger.debug("setAsync skipped stale generation for key \"\(key)\"")
                        return
                    }
                    let data = try Self.makeEncoder().encode(value)
                    try Task.checkCancellation()
                    guard self.isAsyncGenerationCurrent(generation, forKey: fullKey, id: taskID) else {
                        Self.logger.debug("setAsync dropped stale write before commit for key \"\(key)\"")
                        return
                    }
                    let keyName = fullKey
                    let payload = data
                    let box = defaultsBox
                    await MainActor.run {
                        guard self.isAsyncGenerationCurrent(generation, forKey: keyName, id: taskID) else {
                            return
                        }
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
        pendingAsyncTasks[fullKey] = PendingAsyncTask(id: taskID, generation: generation, task: task)
        asyncTasksLock.unlock()
        previous?.task.cancel()
    }

    func remove(_ key: String) {
        let fullKey = prefixedKey(key)
        cancelPendingAsyncTask(forKey: fullKey)
        defaults.removeObject(forKey: fullKey)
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
        cancelAllPendingAsyncTasks()
        let allKeys = defaults.dictionaryRepresentation().keys
        for key in allKeys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }

    func captureSnapshot(for keys: some Sequence<String>) -> [String: Data?] {
        var snapshot: [String: Data?] = [:]
        for key in keys {
            let fullKey = prefixedKey(key)
            snapshot[fullKey] = defaults.data(forKey: fullKey)
        }
        return snapshot
    }

    func restoreSnapshot(_ snapshot: [String: Data?]) {
        for (fullKey, previousData) in snapshot {
            cancelPendingAsyncTask(forKey: fullKey)
            if let previousData {
                defaults.set(previousData, forKey: fullKey)
            } else {
                defaults.removeObject(forKey: fullKey)
            }
        }
    }

    func snapshotKeysMismatching(_ snapshot: [String: Data?]) -> [String] {
        snapshot.compactMap { fullKey, expectedData in
            defaults.data(forKey: fullKey) == expectedData ? nil : fullKey
        }
    }

    func exportAll() -> [String: Data] {
        drainPendingAsyncWrites()
        return exportAllSnapshot()
    }

    /// Async export path that awaits in-flight `setAsync` writes before taking
    /// the `UserDefaults` snapshot so main-thread callers do not drop pending writes.
    func exportAllAsync(timeoutNanoseconds: UInt64 = 5_000_000_000) async -> [String: Data] {
        await drainPendingAsyncWritesAsync(timeoutNanoseconds: timeoutNanoseconds)
        return exportAllSnapshot()
    }

    private func exportAllSnapshot() -> [String: Data] {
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

    private func drainPendingAsyncWritesAsync(timeoutNanoseconds: UInt64) async {
        let initialPending = asyncTasksLock.withLock { Array(pendingAsyncTasks.values) }
        guard !initialPending.isEmpty else { return }

        let waitTask = Task {
            for entry in initialPending {
                _ = await entry.task.result
            }
        }
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            waitTask.cancel()
        }
        _ = await waitTask.result
        timeoutTask.cancel()

        let remainingCount = asyncTasksLock.withLock { pendingAsyncTasks.count }
        if remainingCount > 0 {
            Self.logger.warning("exportAllAsync timed out waiting for \(remainingCount) pending async write(s); exporting current persisted state")
            cancelAllPendingAsyncTasks()
        }
    }

    private func drainPendingAsyncWrites() {
        let initialPending = asyncTasksLock.withLock { Array(pendingAsyncTasks.values) }
        guard !initialPending.isEmpty else { return }

        if Thread.isMainThread {
            // Do not pump RunLoop.current on the main thread during exportAll().
            // Cancel in-flight tasks so stale writes cannot race with the snapshot,
            // and export currently persisted state.
            let remainingCount = asyncTasksLock.withLock { pendingAsyncTasks.count }
            Self.logger.debug("exportAll called on main thread with \(remainingCount) pending async write(s); cancelling without blocking main run loop")
            cancelAllPendingAsyncTasks()
        } else {
            let group = DispatchGroup()
            for entry in initialPending {
                group.enter()
                Task {
                    _ = await entry.task.result
                    group.leave()
                }
            }
            let waitResult = group.wait(timeout: .now() + 5)
            if waitResult == .timedOut {
                let remainingCount = asyncTasksLock.withLock { pendingAsyncTasks.count }
                Self.logger.warning("exportAll timed out waiting for \(remainingCount) pending async write(s); exporting current persisted state")
                cancelAllPendingAsyncTasks()
            }
        }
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
        for key in data.keys {
            cancelPendingAsyncTask(forKey: prefixedKey(key))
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
        for fullKey in writtenKeys {
            let shortKey = String(fullKey.dropFirst(prefix.count))
            let expected = data[shortKey]
            let persisted = defaults.data(forKey: fullKey)
            if persisted == nil || persisted != expected {
                let rollbackFailures = rollbackSnapshot(previousSnapshot)
                if !rollbackFailures.isEmpty {
                    Self.logger.error("Rollback verification failed for keys: \(rollbackFailures.joined(separator: ", "), privacy: .public)")
                    throw ImportValidationError.persistenceVerificationFailed(key: "rollback:\(rollbackFailures.joined(separator: ","))")
                }
                throw ImportValidationError.persistenceVerificationFailed(key: shortKey)
            }
        }
        return data.count
    }

    @discardableResult
    private func rollbackSnapshot(_ snapshot: [(fullKey: String, previousData: Data?)]) -> [String] {
        var rollbackFailures: [String] = []
        for entry in snapshot {
            cancelPendingAsyncTask(forKey: entry.fullKey)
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
        return rollbackFailures
    }

    private func isAsyncGenerationCurrent(_ generation: UInt64, forKey key: String, id: UUID) -> Bool {
        asyncTasksLock.withLock {
            guard let entry = pendingAsyncTasks[key] else { return false }
            return entry.id == id && entry.generation == generation
        }
    }

    private func cancelPendingAsyncTask(forKey key: String) {
        let task = asyncTasksLock.withLock {
            asyncGeneration &+= 1
            return pendingAsyncTasks.removeValue(forKey: key)?.task
        }
        task?.cancel()
    }

    private func cancelAllPendingAsyncTasks() {
        let tasks: [PendingAsyncTask] = asyncTasksLock.withLock {
            asyncGeneration &+= 1
            let values = Array(pendingAsyncTasks.values)
            pendingAsyncTasks.removeAll()
            return values
        }
        for entry in tasks {
            entry.task.cancel()
        }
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

/// Bridges `UserDefaults` into `setAsync`'s detached encoder task; the actual
/// `UserDefaults.set(_:forKey:)` write is always dispatched back to `MainActor`.
private struct UnsafeSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
