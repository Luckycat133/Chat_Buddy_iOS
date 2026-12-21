import Foundation
import os.log

enum ImportCompatibility {
    case fullyCompatible
    case newerVersion(warning: String)
    case incompatibleVersion(error: String)
}

struct DataImportError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    static let missingVersion = DataImportError(message: "Backup file is missing a version identifier and cannot be safely imported.")
    static func incompatible(_ version: String, _ minSupported: String) -> DataImportError {
        DataImportError(message: "Backup version \(version) is older than the minimum supported version (\(minSupported)). Please update your backup or contact support.")
    }
}

protocol StoreReloading {
    func reloadFromStorage()
}

struct DataImporter {
    static let minimumSupportedVersion = "0.1.0"

    private static let logger = Logger.app(category: "DataImporter")

    private static let backupDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    @discardableResult
    static func importBackup(
        from data: Data,
        configStore: APIConfigStore,
        localization: LocalizationManager,
        themeManager: ThemeManager,
        accentColorManager: AccentColorManager,
        appState: AppState,
        stores: [any StoreReloading]
    ) throws -> Int {
        let decoder = backupDecoder
        let backup = try decoder.decode(AppBackup.self, from: data)

        let compat = checkCompatibility(backup)
        switch compat {
        case .incompatibleVersion(let error):
            throw DataImportError(message: error)
        case .newerVersion, .fullyCompatible:
            break
        }

        var count = 0

        var previousStorageSnapshot: [String: Data?]? = nil
        var previousMomentsBackupDir: URL? = nil
        var previousMomentsBackupEntries: [String: URL] = [:]
        var previousApiConfig: APIConfig? = nil
        var previousProfiles: [APIProfile]? = nil
        var previousSettings: (
            uiLanguage: AppLanguage,
            aiLanguage: AILanguage,
            themeMode: ThemeMode,
            oledEnabled: Bool,
            animationIntensity: AnimationIntensity,
            hasCompletedOnboarding: Bool
        )? = nil

        var importSucceeded = false
        do {
            if let raw = backup.storageData {
                try validateStorageData(raw, decoder: decoder)
                var snapshotKeys = Set(raw.keys)
                if backup.momentsImages != nil {
                    snapshotKeys.insert("moments")
                }
                if backup.apiConfig != nil {
                    snapshotKeys.insert("apiConfig")
                }
                if backup.apiProfiles != nil {
                    snapshotKeys.insert("apiProfiles")
                }
                previousStorageSnapshot = StorageService.shared.captureSnapshot(for: snapshotKeys)
                count += try StorageService.shared.importAllValidated(raw)
            } else if backup.momentsImages != nil || backup.apiConfig != nil || backup.apiProfiles != nil {
                var snapshotKeys = Set<String>()
                if backup.momentsImages != nil { snapshotKeys.insert("moments") }
                if backup.apiConfig != nil { snapshotKeys.insert("apiConfig") }
                if backup.apiProfiles != nil { snapshotKeys.insert("apiProfiles") }
                previousStorageSnapshot = StorageService.shared.captureSnapshot(for: snapshotKeys)
            }

            if let images = backup.momentsImages {
                let restoreResult = try restoreMomentsImages(images)
                count += restoreResult.count
                previousMomentsBackupDir = restoreResult.backupDir
                previousMomentsBackupEntries = restoreResult.backupEntries
            }

            if let config = backup.apiConfig {
                previousApiConfig = configStore.activeConfig
                configStore.activeConfig = config
                // Sync Keychain state for active API key (including clearing when empty),
                // restoring configStore.activeConfig if Keychain sync fails.
                do {
                    if !config.apiKey.isEmpty {
                        try KeychainService.set(APIConfigStore.activeKeyKey, value: config.apiKey)
                    } else {
                        try KeychainService.delete(APIConfigStore.activeKeyKey)
                    }
                } catch {
                    if let previousApiConfig {
                        configStore.activeConfig = previousApiConfig
                    }
                    previousApiConfig = nil
                    throw error
                }
                count += 1
            }

            if let profiles = backup.apiProfiles {
                previousProfiles = configStore.profiles
                configStore.profiles = profiles
                // Sync Keychain state for profile API keys (including clearing when empty),
                // tracking updated keys so a mid-loop failure can roll back only touched keys.
                var syncedProfileIDs: [UUID] = []
                do {
                    for profile in profiles {
                        if !profile.config.apiKey.isEmpty {
                            try KeychainService.set(APIConfigStore.profileKeyKey(profile.id), value: profile.config.apiKey)
                        } else {
                            try KeychainService.delete(APIConfigStore.profileKeyKey(profile.id))
                        }
                        syncedProfileIDs.append(profile.id)
                    }
                } catch {
                    let previousByID = Dictionary(uniqueKeysWithValues: (previousProfiles ?? []).map { ($0.id, $0) })
                    for profileID in syncedProfileIDs.reversed() {
                        if let prev = previousByID[profileID] {
                            if !prev.config.apiKey.isEmpty {
                                try? KeychainService.set(APIConfigStore.profileKeyKey(profileID), value: prev.config.apiKey)
                            } else {
                                try? KeychainService.delete(APIConfigStore.profileKeyKey(profileID))
                            }
                        } else {
                            try? KeychainService.delete(APIConfigStore.profileKeyKey(profileID))
                        }
                    }
                    throw error
                }
                count += profiles.count
            }

            if let settings = backup.settings {
                previousSettings = (
                    uiLanguage: localization.uiLanguage,
                    aiLanguage: localization.aiLanguage,
                    themeMode: themeManager.mode,
                    oledEnabled: themeManager.oledEnabled,
                    animationIntensity: themeManager.animationIntensity,
                    hasCompletedOnboarding: appState.hasCompletedOnboarding
                )
                if let lang = settings["uiLanguage"], let appLang = AppLanguage(rawValue: lang) {
                    localization.uiLanguage = appLang
                    count += 1
                }
                if let aiLang = settings["aiLanguage"], let al = AILanguage(rawValue: aiLang) {
                    localization.aiLanguage = al
                    count += 1
                }
                if let mode = settings["themeMode"], let tm = ThemeMode(rawValue: mode) {
                    themeManager.mode = tm
                    count += 1
                }
                if let oled = settings["oledEnabled"] {
                    themeManager.oledEnabled = oled == "true"
                    count += 1
                }
                if let anim = settings["animationIntensity"], let ai = AnimationIntensity(rawValue: anim) {
                    themeManager.animationIntensity = ai
                    count += 1
                }
                if let completed = settings["hasCompletedOnboarding"] {
                    appState.hasCompletedOnboarding = (completed == "true")
                    count += 1
                }
            }
            importSucceeded = true
        } catch {
            var rollbackErrors: [String] = []
            if let previousApiConfig {
                configStore.activeConfig = previousApiConfig
                do {
                    if !previousApiConfig.apiKey.isEmpty {
                        try KeychainService.set(APIConfigStore.activeKeyKey, value: previousApiConfig.apiKey)
                    } else {
                        try KeychainService.delete(APIConfigStore.activeKeyKey)
                    }
                } catch {
                    let msg = "active Keychain restore failed: \(error.localizedDescription)"
                    logger.error("\(msg, privacy: .public)")
                    rollbackErrors.append(msg)
                }
            }
            if let previousProfiles {
                configStore.profiles = previousProfiles
                let previousIDs = Set(previousProfiles.map(\.id))
                if let importedProfiles = backup.apiProfiles {
                    for importedProfile in importedProfiles where !previousIDs.contains(importedProfile.id) {
                        do {
                            try KeychainService.delete(APIConfigStore.profileKeyKey(importedProfile.id))
                        } catch {
                            let msg = "imported profile \(importedProfile.id) Keychain cleanup failed: \(error.localizedDescription)"
                            logger.error("\(msg, privacy: .public)")
                            rollbackErrors.append(msg)
                        }
                    }
                }
                for profile in previousProfiles {
                    do {
                        if !profile.config.apiKey.isEmpty {
                            try KeychainService.set(APIConfigStore.profileKeyKey(profile.id), value: profile.config.apiKey)
                        } else {
                            try KeychainService.delete(APIConfigStore.profileKeyKey(profile.id))
                        }
                    } catch {
                        let msg = "profile \(profile.id) Keychain restore failed: \(error.localizedDescription)"
                        logger.error("\(msg, privacy: .public)")
                        rollbackErrors.append(msg)
                    }
                }
            }
            if let previousSettings {
                localization.uiLanguage = previousSettings.uiLanguage
                localization.aiLanguage = previousSettings.aiLanguage
                themeManager.mode = previousSettings.themeMode
                themeManager.oledEnabled = previousSettings.oledEnabled
                themeManager.animationIntensity = previousSettings.animationIntensity
                appState.hasCompletedOnboarding = previousSettings.hasCompletedOnboarding
            }
            if let previousStorageSnapshot {
                StorageService.shared.restoreSnapshot(previousStorageSnapshot)
                let remainingMismatch = StorageService.shared.snapshotKeysMismatching(previousStorageSnapshot)
                if !remainingMismatch.isEmpty {
                    let msg = "Storage snapshot restore mismatch for keys: \(remainingMismatch.sorted().joined(separator: ", "))"
                    logger.error("\(msg, privacy: .public)")
                    rollbackErrors.append(msg)
                }
            }
            if !previousMomentsBackupEntries.isEmpty {
                do {
                    try restoreMomentsBackup(entries: previousMomentsBackupEntries, backupDir: previousMomentsBackupDir)
                } catch {
                    let msg = "Moments backup restore failed: \(error.localizedDescription)"
                    logger.error("\(msg, privacy: .public)")
                    rollbackErrors.append(msg)
                }
            }
            if !rollbackErrors.isEmpty {
                throw DataImportError(
                    message: "Import failed (\(error.localizedDescription)); rollback also encountered errors: \(rollbackErrors.joined(separator: "; "))."
                )
            }
            throw error
        }

        if importSucceeded {
            cleanupMomentsBackup(dir: previousMomentsBackupDir)
        }

        for store in stores {
            store.reloadFromStorage()
        }
        // Note: `CustomPersonaStore` is included in `stores`, so its
        // `reloadFromStorage()` refreshes the in-memory custom personas.
        // `PersonaStore` is now stateless (delegates to
        // `customPersonasProvider` → `CustomPersonaStore.shared.customPersonas`),
        // so no separate cache invalidation is needed here.

        return count
    }

    private static func validateStorageData(_ data: [String: Data], decoder: JSONDecoder) throws {
        for (key, blob) in data {
            guard StorageService.allowedImportKeys.contains(key) else {
                throw StorageService.ImportValidationError.keyNotAllowed(key)
            }
            guard blob.count <= StorageService.maxImportItemBytes else {
                throw StorageService.ImportValidationError.payloadTooLarge(
                    key: key,
                    size: blob.count,
                    max: StorageService.maxImportItemBytes
                )
            }
            switch key {
            case "apiConfig":
                _ = try decoder.decode(APIConfig.self, from: blob)
            case "apiProfiles":
                _ = try decoder.decode([APIProfile].self, from: blob)
            case "chatSessions":
                _ = try decoder.decode([ChatSession].self, from: blob)
            case "memories":
                _ = try decoder.decode(MemoriesData.self, from: blob)
            case "moments":
                _ = try decoder.decode(MomentsData.self, from: blob)
            case "personas.custom":
                _ = try decoder.decode([Persona].self, from: blob)
            case "stickers":
                _ = try JSONSerialization.jsonObject(with: blob)
            case "ragIndex":
                _ = try JSONSerialization.jsonObject(with: blob)
            case "greetingCooldowns":
                _ = try JSONSerialization.jsonObject(with: blob)
            case "social", "backgrounds", "bookmarks", "drafts", "userProfile", "accentColor", "intimacy",
                 "friends.groups", "friends.meta", "knowledgeBase", "knowledgeGraph.custom":
                _ = try JSONSerialization.jsonObject(with: blob)
            default:
                break
            }
        }
    }

    private struct MomentsRestoreResult {
        let count: Int
        let backupDir: URL?
        let backupEntries: [String: URL]
    }

    private static func restoreMomentsImages(_ images: [String: Data]) throws -> MomentsRestoreResult {
        let fileManager = FileManager.default
        let directory = MomentsStore.momentsDirectory()

        let tempDir = directory.appendingPathComponent("_import_tmp_\(UUID().uuidString)")
        do {
            try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            logger.error("Failed to create Moments temp dir: \(error.localizedDescription)")
            throw DataImportError(message: "Failed to stage Moments images for import: \(error.localizedDescription)")
        }
        defer {
            do {
                try fileManager.removeItem(at: tempDir)
            } catch {
                logger.warning("Failed to remove Moments temp dir \(tempDir.lastPathComponent): \(error.localizedDescription)")
            }
        }

        var stagedTempFiles: [String: URL] = [:]
        var rejectedEntries: [String] = []
        var count = 0
        var hasWriteOrMoveFailure = false
        for (filename, data) in images {
            let safeName = URL(fileURLWithPath: filename).lastPathComponent
            guard !safeName.isEmpty, safeName != ".", safeName != ".." else {
                rejectedEntries.append("\(filename): invalid filename")
                continue
            }
            if filename.contains("/") || filename.contains("\\") || filename == "." || filename == ".." {
                rejectedEntries.append("\(filename): path traversal rejected")
                continue
            }
            let dest = directory.appendingPathComponent(safeName)
            if let destValues = try? dest.resourceValues(forKeys: [.isSymbolicLinkKey]),
               destValues.isSymbolicLink == true {
                rejectedEntries.append("\(safeName): destination is symlink")
                continue
            }
            let target = tempDir.appendingPathComponent(safeName)
            var isSymlink = false
            if let values = try? target.resourceValues(forKeys: [.isSymbolicLinkKey]),
               values.isSymbolicLink == true {
                isSymlink = true
            } else if let attrs = try? fileManager.attributesOfItem(atPath: target.path),
                      (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
                isSymlink = true
            }
            if isSymlink {
                rejectedEntries.append("\(safeName): staging target is symlink")
                continue
            }
            do {
                try data.write(to: target, options: .atomic)
                stagedTempFiles[safeName] = target
                count += 1
            } catch {
                logger.error("Failed to stage Moments image \(safeName): \(error.localizedDescription)")
                hasWriteOrMoveFailure = true
            }
        }
        if !rejectedEntries.isEmpty {
            let summary = rejectedEntries.sorted().joined(separator: "; ")
            logger.warning("Rejected Moments backup entries: \(summary, privacy: .public)")
            throw DataImportError(message: "Rejected invalid or symlinked Moments backup entries: \(summary)")
        }

        var existingBackupEntries: [String: URL] = [:]
        var backupDir: URL? = nil
        if !stagedTempFiles.isEmpty {
            if !hasWriteOrMoveFailure {
                let stagedDir = tempDir.deletingLastPathComponent().appendingPathComponent("_import_prev_\(UUID().uuidString)", isDirectory: true)
                do {
                    try fileManager.createDirectory(at: stagedDir, withIntermediateDirectories: true)
                } catch {
                    logger.error("Failed to create Moments backup dir: \(error.localizedDescription)")
                    throw DataImportError(message: "Failed to back up existing Moments images: \(error.localizedDescription)")
                }
                backupDir = stagedDir
                var stagedBackups: [String: URL] = [:]
                let existing: [URL]
                do {
                    existing = try fileManager.contentsOfDirectory(
                        at: directory,
                        includingPropertiesForKeys: [.isSymbolicLinkKey],
                        options: [.skipsHiddenFiles]
                    )
                } catch {
                    logger.error("Failed to list existing Moments images: \(error.localizedDescription)")
                    cleanupMomentsBackup(dir: stagedDir)
                    throw DataImportError(message: "Failed to inspect existing Moments images: \(error.localizedDescription)")
                }
                let candidateFiles = existing.filter {
                    !$0.hasDirectoryPath
                    && !$0.lastPathComponent.hasPrefix("_import_tmp")
                    && !$0.lastPathComponent.hasPrefix("_import_prev_")
                    && ((try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true)
                }
                var backupErrors: [String] = []
                for file in candidateFiles {
                    let backupURL = stagedDir.appendingPathComponent(file.lastPathComponent)
                    do {
                        try fileManager.moveItem(at: file, to: backupURL)
                        stagedBackups[file.lastPathComponent] = backupURL
                    } catch {
                        logger.error("Failed to back up Moments image \(file.lastPathComponent): \(error.localizedDescription)")
                        backupErrors.append("\(file.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                if !backupErrors.isEmpty {
                    for (name, backupURL) in stagedBackups {
                        let dest = directory.appendingPathComponent(name)
                        do {
                            try fileManager.moveItem(at: backupURL, to: dest)
                        } catch {
                            logger.error("Failed to revert Moments backup entry \(name): \(error.localizedDescription)")
                        }
                    }
                    cleanupMomentsBackup(dir: stagedDir)
                    throw DataImportError(message: "Failed to back up Moments images: \(backupErrors.joined(separator: "; "))")
                }
                existingBackupEntries = stagedBackups

                var movedNames = Set<String>()
                var moveFailed = false
                for (name, tempFile) in stagedTempFiles {
                    let dest = directory.appendingPathComponent(name)
                    do {
                        if fileManager.fileExists(atPath: dest.path) {
                            try fileManager.removeItem(at: dest)
                        }
                        try fileManager.moveItem(at: tempFile, to: dest)
                        movedNames.insert(name)
                    } catch {
                        logger.error("Failed to move Moments image \(name) into place: \(error.localizedDescription)")
                        moveFailed = true
                    }
                }

                if moveFailed {
                    for name in movedNames {
                        do {
                            try fileManager.removeItem(at: directory.appendingPathComponent(name))
                        } catch {
                            logger.error("Failed to clean up partially moved Moments image \(name): \(error.localizedDescription)")
                        }
                    }
                    var rollbackNote = ""
                    do {
                        try restoreMomentsBackup(entries: existingBackupEntries, backupDir: backupDir)
                    } catch {
                        logger.error("Failed to restore Moments backup after move failure: \(error.localizedDescription)")
                        rollbackNote = " Rollback also failed: \(error.localizedDescription)."
                    }
                    throw DataImportError(message: "Failed to restore Moments images atomically; rolled back previous images.\(rollbackNote)")
                }
            } else {
                throw DataImportError(message: "Failed to stage Moments images for import (\(count) staged, writeOrMoveFailure=\(hasWriteOrMoveFailure)).")
            }
        }

        return MomentsRestoreResult(count: count, backupDir: backupDir, backupEntries: existingBackupEntries)
    }

    private static func restoreMomentsBackup(entries: [String: URL], backupDir: URL?) throws {
        let fileManager = FileManager.default
        let directory = MomentsStore.momentsDirectory()
        var failures: [String] = []
        for (name, backupURL) in entries {
            let dest = directory.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: dest.path) {
                do {
                    try fileManager.moveItem(at: backupURL, to: dest)
                } catch {
                    logger.error("Failed to restore Moments backup \(name): \(error.localizedDescription)")
                    failures.append("\(name): \(error.localizedDescription)")
                }
            } else {
                do {
                    try fileManager.removeItem(at: dest)
                    try fileManager.moveItem(at: backupURL, to: dest)
                } catch {
                    logger.error("Failed to replace conflicting Moments file during backup restore \(name): \(error.localizedDescription)")
                    failures.append("\(name): \(error.localizedDescription)")
                }
            }
        }
        cleanupMomentsBackup(dir: backupDir)
        if !failures.isEmpty {
            throw DataImportError(message: "Moments backup restore failed for: \(failures.joined(separator: "; "))")
        }
    }

    private static func cleanupMomentsBackup(dir: URL?) {
        guard let dir else { return }
        do {
            try FileManager.default.removeItem(at: dir)
        } catch {
            logger.warning("Failed to clean up Moments backup directory \(dir.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private static func checkCompatibility(_ backup: AppBackup) -> ImportCompatibility {
        let version = backup.version

        guard !version.isEmpty else {
            return .incompatibleVersion(error: DataImportError.missingVersion.message)
        }

        let current = AppConstants.appVersion

        if version == current {
            return .fullyCompatible
        }

        if isVersion(version, olderThan: minimumSupportedVersion) {
            return .incompatibleVersion(
                error: DataImportError.incompatible(version, minimumSupportedVersion).message
            )
        }

        if isVersion(version, newerThan: current) {
            return .newerVersion(
                warning: "Backup was created with v\(version) which is newer than this app (v\(current)). Some data may not display correctly."
            )
        }

        return .fullyCompatible
    }

    private static func isVersion(_ version: String, olderThan minimum: String) -> Bool {
        compareVersions(version, minimum) == .orderedAscending
    }

    private static func isVersion(_ version: String, newerThan current: String) -> Bool {
        compareVersions(version, current) == .orderedDescending
    }

    private static func compareVersions(_ a: String, _ b: String) -> ComparisonResult {
        func parseComponents(_ version: String) -> [Int] {
            let core = version.split(separator: "-", maxSplits: 1).first.map(String.init) ?? version
            let cleanCore = core.split(separator: "+", maxSplits: 1).first.map(String.init) ?? core
            return cleanCore.split(separator: ".").map { part in
                let digits = part.prefix(while: { $0.isNumber })
                return Int(digits) ?? 0
            }
        }
        let aParts = parseComponents(a)
        let bParts = parseComponents(b)
        let maxLen = max(aParts.count, bParts.count)
        for i in 0..<maxLen {
            let aVal = i < aParts.count ? aParts[i] : 0
            let bVal = i < bParts.count ? bParts[i] : 0
            if aVal != bVal { return aVal < bVal ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}
