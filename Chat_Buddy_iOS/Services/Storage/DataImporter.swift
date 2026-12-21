import Foundation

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

        if let raw = backup.storageData {
            try validateStorageData(raw, decoder: decoder)
            previousStorageSnapshot = StorageService.shared.captureSnapshot(for: raw.keys)
            count += try StorageService.shared.importAllValidated(raw)
        }

        if let images = backup.momentsImages {
            let restoreResult = try restoreMomentsImages(images)
            count += restoreResult.count
            previousMomentsBackupDir = restoreResult.backupDir
            previousMomentsBackupEntries = restoreResult.backupEntries
        }

        do {
            if let config = backup.apiConfig {
                previousApiConfig = configStore.activeConfig
                configStore.activeConfig = config
                // 如果备份中包含 API 密钥，也保存到 Keychain
                if !config.apiKey.isEmpty {
                    try KeychainService.set(APIConfigStore.activeKeyKey, value: config.apiKey)
                }
                count += 1
            }

            if let profiles = backup.apiProfiles {
                previousProfiles = configStore.profiles
                configStore.profiles = profiles
                // 如果备份中包含 API 密钥，也保存到 Keychain
                for profile in profiles {
                    if !profile.config.apiKey.isEmpty {
                        try KeychainService.set(APIConfigStore.profileKeyKey(profile.id), value: profile.config.apiKey)
                    }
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
        } catch {
            if let previousApiConfig {
                configStore.activeConfig = previousApiConfig
                if !previousApiConfig.apiKey.isEmpty {
                    try? KeychainService.set(APIConfigStore.activeKeyKey, value: previousApiConfig.apiKey)
                }
            }
            if let previousProfiles {
                configStore.profiles = previousProfiles
                for profile in previousProfiles where !profile.config.apiKey.isEmpty {
                    try? KeychainService.set(APIConfigStore.profileKeyKey(profile.id), value: profile.config.apiKey)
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
            }
            if !previousMomentsBackupEntries.isEmpty {
                restoreMomentsBackup(entries: previousMomentsBackupEntries, backupDir: previousMomentsBackupDir)
            }
            throw error
        }

        cleanupMomentsBackup(dir: previousMomentsBackupDir)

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
        try? fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempDir) }

        var stagedTempFiles: [String: URL] = [:]
        var count = 0
        var hasWriteOrMoveFailure = false
        for (filename, data) in images {
            let safeName = URL(fileURLWithPath: filename).lastPathComponent
            guard !safeName.isEmpty, safeName != ".", safeName != ".." else {
                continue
            }
            if filename.contains("/") || filename.contains("\\") || filename == "." || filename == ".." {
                continue
            }
            let dest = directory.appendingPathComponent(safeName)
            if let destValues = try? dest.resourceValues(forKeys: [.isSymbolicLinkKey]),
               destValues.isSymbolicLink == true {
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
                continue
            }
            do {
                try data.write(to: target, options: .atomic)
                stagedTempFiles[safeName] = target
                count += 1
            } catch {
                hasWriteOrMoveFailure = true
            }
        }

        var existingBackupEntries: [String: URL] = [:]
        var backupDir: URL? = nil
        if !stagedTempFiles.isEmpty || images.isEmpty {
            if !hasWriteOrMoveFailure {
                let stagedDir = tempDir.deletingLastPathComponent().appendingPathComponent("_import_prev_\(UUID().uuidString)", isDirectory: true)
                try? fileManager.createDirectory(at: stagedDir, withIntermediateDirectories: true)
                backupDir = stagedDir
                var stagedBackups: [String: URL] = [:]
                let existing = (try? fileManager.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: [.isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )) ?? []
                for file in existing where !file.hasDirectoryPath && !file.lastPathComponent.hasPrefix("_import_tmp") && !file.lastPathComponent.hasPrefix("_import_prev_") {
                    let values = try? file.resourceValues(forKeys: [.isSymbolicLinkKey])
                    if values?.isSymbolicLink == true { continue }
                    let backupURL = stagedDir.appendingPathComponent(file.lastPathComponent)
                    if (try? fileManager.moveItem(at: file, to: backupURL)) != nil {
                        stagedBackups[file.lastPathComponent] = backupURL
                    }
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
                        moveFailed = true
                    }
                }

                if moveFailed {
                    for name in movedNames {
                        try? fileManager.removeItem(at: directory.appendingPathComponent(name))
                    }
                    restoreMomentsBackup(entries: existingBackupEntries, backupDir: backupDir)
                    throw DataImportError(message: "Failed to restore Moments images atomically; rolled back previous images.")
                }
            } else {
                throw DataImportError(message: "Failed to stage Moments images for import.")
            }
        }

        return MomentsRestoreResult(count: count, backupDir: backupDir, backupEntries: existingBackupEntries)
    }

    private static func restoreMomentsBackup(entries: [String: URL], backupDir: URL?) {
        let fileManager = FileManager.default
        let directory = MomentsStore.momentsDirectory()
        for (name, backupURL) in entries {
            let dest = directory.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: dest.path) {
                try? fileManager.moveItem(at: backupURL, to: dest)
            } else {
                try? fileManager.removeItem(at: backupURL)
            }
        }
        cleanupMomentsBackup(dir: backupDir)
    }

    private static func cleanupMomentsBackup(dir: URL?) {
        guard let dir else { return }
        try? FileManager.default.removeItem(at: dir)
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
        let aParts = a.split(separator: ".").compactMap { Int($0) }
        let bParts = b.split(separator: ".").compactMap { Int($0) }
        let maxLen = max(aParts.count, bParts.count)
        for i in 0..<maxLen {
            let aVal = i < aParts.count ? aParts[i] : 0
            let bVal = i < bParts.count ? bParts[i] : 0
            if aVal != bVal { return aVal < bVal ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}
