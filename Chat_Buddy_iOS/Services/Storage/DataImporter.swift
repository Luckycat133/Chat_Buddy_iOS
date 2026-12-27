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

    static let logger = Logger.app(category: "DataImporter")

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
            let snapshotKeys = backupSnapshotKeys(for: backup)
            if let raw = backup.storageData {
                try validateStorageData(raw, decoder: decoder)
                previousStorageSnapshot = StorageService.shared.captureSnapshot(for: snapshotKeys)
                count += try StorageService.shared.importAllValidated(raw)
            } else if !snapshotKeys.isEmpty {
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
                do {
                    try syncKeychainValue(config.apiKey, forKey: APIConfigStore.activeKeyKey)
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
                var syncedProfileIDs: [UUID] = []
                do {
                    for profile in profiles {
                        try syncKeychainValue(profile.config.apiKey, forKey: APIConfigStore.profileKeyKey(profile.id))
                        syncedProfileIDs.append(profile.id)
                    }
                } catch {
                    let previousByID = Dictionary(uniqueKeysWithValues: (previousProfiles ?? []).map { ($0.id, $0) })
                    var innerRollbackErrors: [String] = []
                    for profileID in syncedProfileIDs.reversed() {
                        do {
                            try syncKeychainValue(previousByID[profileID]?.config.apiKey ?? "", forKey: APIConfigStore.profileKeyKey(profileID))
                        } catch {
                            let msg = "profile \(profileID) inner Keychain rollback failed: \(error.localizedDescription)"
                            logger.error("\(msg, privacy: .public)")
                            innerRollbackErrors.append(msg)
                        }
                    }
                    if !innerRollbackErrors.isEmpty {
                        throw DataImportError(
                            message: "Profile Keychain sync failed (\(error.localizedDescription)); rollback errors: \(innerRollbackErrors.joined(separator: "; "))."
                        )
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
                    try syncKeychainValue(previousApiConfig.apiKey, forKey: APIConfigStore.activeKeyKey)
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
                        try syncKeychainValue(profile.config.apiKey, forKey: APIConfigStore.profileKeyKey(profile.id))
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
                for store in stores {
                    store.reloadFromStorage()
                }
                throw DataImportError(
                    message: "Import failed (\(error.localizedDescription)); rollback also encountered errors: \(rollbackErrors.joined(separator: "; "))."
                )
            }
            for store in stores {
                store.reloadFromStorage()
            }
            throw error
        }

        if importSucceeded {
            cleanupMomentsBackup(dir: previousMomentsBackupDir)
        }

        for store in stores {
            store.reloadFromStorage()
        }

        return count
    }
}
