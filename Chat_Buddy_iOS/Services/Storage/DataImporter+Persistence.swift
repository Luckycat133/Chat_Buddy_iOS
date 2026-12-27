import Foundation
import os.log

extension DataImporter {
    struct MomentsRestoreResult {
        let count: Int
        let backupDir: URL?
        let backupEntries: [String: URL]
    }

    static func syncKeychainValue(_ value: String, forKey key: String) throws {
        if !value.isEmpty {
            try KeychainService.set(key, value: value)
        } else {
            try KeychainService.delete(key)
        }
    }

    static func restoreMomentsImages(_ images: [String: Data]) throws -> MomentsRestoreResult {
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
                        } catch {            logger.error("Failed to clean up partially moved Moments image \(name): \(error.localizedDescription)")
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

    static func restoreMomentsBackup(entries: [String: URL], backupDir: URL?) throws {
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

    static func cleanupMomentsBackup(dir: URL?) {
        guard let dir else { return }
        do {
            try FileManager.default.removeItem(at: dir)
        } catch {
            logger.warning("Failed to clean up Moments backup directory \(dir.lastPathComponent): \(error.localizedDescription)")
        }
    }
}
