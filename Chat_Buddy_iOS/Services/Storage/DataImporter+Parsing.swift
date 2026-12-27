import Foundation

extension DataImporter {
    static func checkCompatibility(_ backup: AppBackup) -> ImportCompatibility {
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

    static func isVersion(_ version: String, olderThan minimum: String) -> Bool {
        compareVersions(version, minimum) == .orderedAscending
    }

    static func isVersion(_ version: String, newerThan current: String) -> Bool {
        compareVersions(version, current) == .orderedDescending
    }

    static func compareVersions(_ a: String, _ b: String) -> ComparisonResult {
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

    static func backupSnapshotKeys(for backup: AppBackup) -> Set<String> {
        var keys = Set(backup.storageData?.keys.map { $0 } ?? [])
        if backup.momentsImages != nil { keys.insert("moments") }
        if backup.apiConfig != nil { keys.insert("apiConfig") }
        if backup.apiProfiles != nil { keys.insert("apiProfiles") }
        return keys
    }

    static func validateStorageData(_ data: [String: Data], decoder: JSONDecoder) throws {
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
}
