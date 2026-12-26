import Foundation
import XCTest
@testable import Chat_Buddy_iOS

@MainActor
final class DataImporterMomentsSafetyTests: XCTestCase {
    private var originalMomentsData: Data?
    private var createdImageURLs: [URL] = []

    override func setUp() {
        super.setUp()
        originalMomentsData = UserDefaults.standard.data(forKey: "chat-buddy:moments")
        createdImageURLs = []
    }

    override func tearDown() {
        for url in createdImageURLs {
            try? FileManager.default.removeItem(at: url)
        }
        if let originalMomentsData {
            UserDefaults.standard.set(originalMomentsData, forKey: "chat-buddy:moments")
        } else {
            UserDefaults.standard.removeObject(forKey: "chat-buddy:moments")
        }
        super.tearDown()
    }

    func testMomentsStoreRejectsTraversalAndSymlinkOnDelete() throws {
        let dir = MomentsStore.momentsDirectory()
        let outsideFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-outside-\(UUID().uuidString).jpg")
        let outsideData = Data("outside-sentinel".utf8)
        try outsideData.write(to: outsideFile)
        defer { try? FileManager.default.removeItem(at: outsideFile) }

        MomentsStore.deleteImage("../\(outsideFile.lastPathComponent)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideFile.path))

        let symlinkURL = dir.appendingPathComponent("moments-symlink-\(UUID().uuidString).jpg")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideFile)
        createdImageURLs.append(symlinkURL)

        MomentsStore.deleteImage(symlinkURL.lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideFile.path))
    }

    func testRestoreMomentsImagesCleansTempDirAndSkipsSymlinkedEntries() throws {
        let dir = MomentsStore.momentsDirectory()
        let fm = FileManager.default

        let existingURL = dir.appendingPathComponent("existing-\(UUID().uuidString).jpg")
        try Data("old-image".utf8).write(to: existingURL)
        createdImageURLs.append(existingURL)

        let outsideTarget = fm.temporaryDirectory
            .appendingPathComponent("restore-target-\(UUID().uuidString).jpg")
        try Data("sentinel".utf8).write(to: outsideTarget)
        defer { try? fm.removeItem(at: outsideTarget) }

        let existingTmpDirs = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("_import_tmp_") }
        for d in existingTmpDirs { try? fm.removeItem(at: d) }
        let preSymlink = dir.appendingPathComponent("linked.jpg")
        try? fm.removeItem(at: preSymlink)
        try fm.createSymbolicLink(at: preSymlink, withDestinationURL: outsideTarget)
        createdImageURLs.append(preSymlink)

        let backup = AppBackup(
            version: AppConstants.appVersion,
            exportDate: Date(),
            storageData: nil,
            momentsImages: [
                "../evil.jpg": Data("traversal".utf8),
                "linked.jpg": Data("overwrite-attempt".utf8),
                "valid.jpg": Data("new-image".utf8),
            ],
            apiConfig: nil,
            apiProfiles: nil,
            settings: nil
        )
        let payload = try JSONEncoder.iso8601Sorted.encode(backup)
        let configStore = APIConfigStore()
        let localization = LocalizationManager()
        let themeManager = ThemeManager()
        let accentColorManager = AccentColorManager()
        let appState = AppState()

        XCTAssertThrowsError(
            try DataImporter.importBackup(
                from: payload,
                configStore: configStore,
                localization: localization,
                themeManager: themeManager,
                accentColorManager: accentColorManager,
                appState: appState,
                stores: []
            )
        )
        // `restoreMomentsImages` uses a unique `_import_tmp_<UUID>` staging directory;
        // verify no `_import_tmp` staging artifacts remain after import completes.
        let remainingTmp = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("_import_tmp") }
        XCTAssertTrue(remainingTmp.isEmpty, "_import_tmp* should be removed after import")
        XCTAssertTrue(fm.fileExists(atPath: outsideTarget.path))
        XCTAssertEqual(try Data(contentsOf: outsideTarget), Data("sentinel".utf8))

        let restoredLinked = dir.appendingPathComponent("linked.jpg")
        createdImageURLs.append(restoredLinked)
        let restoredValid = dir.appendingPathComponent("valid.jpg")
        createdImageURLs.append(restoredValid)
        XCTAssertFalse(fm.fileExists(atPath: restoredValid.path))
        XCTAssertTrue(fm.fileExists(atPath: existingURL.path))
    }

    func testAllowedImportKeysDigestIsDeterministicAndNonEmpty() {
        let allowed = StorageService.allowedImportKeys
        XCTAssertFalse(allowed.isEmpty)
        XCTAssertTrue(allowed.contains("moments"))
        XCTAssertTrue(allowed.contains("chatSessions"))

        let sortedKeys = allowed.sorted()
        let digestA = sortedKeys.joined(separator: "|").data(using: .utf8)!
        let digestB = allowed.sorted().joined(separator: "|").data(using: .utf8)!
        XCTAssertFalse(digestA.isEmpty)
        XCTAssertEqual(digestA, digestB)
    }

    func testLegacyImporterDeterministicWrapperParsing() throws {
        let suiteName = "test-legacy-wrapper.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        defer { suite.removePersistentDomain(forName: suiteName) }

        let wrapper: [String: Any] = [
            "sessions": [
                ["id": "s1", "messages": [["text": "a"], ["text": "b"]]],
                ["id": "s2", "history": [["text": "c"]]],
            ]
        ]
        suite.set(try JSONSerialization.data(withJSONObject: wrapper), forKey: "chat-buddy:chatSessions")

        let importer = LegacyImporter(defaults: suite)
        let first = importer.snapshot()
        let second = importer.snapshot()

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.conversations, 2)
        XCTAssertEqual(first.messages, 3)
    }

    func testLegacyImporterIgnoresCorruptJSON() {
        let suiteName = "test-legacy-corrupt.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        defer { suite.removePersistentDomain(forName: suiteName) }

        suite.set(Data("not-json".utf8), forKey: "chat-buddy:chatSessions")
        suite.set(Data("{broken".utf8), forKey: "chat-buddy:moments")

        let importer = LegacyImporter(defaults: suite)
        let snap = importer.snapshot()
        XCTAssertEqual(snap.conversations, 0)
        XCTAssertEqual(snap.messages, 0)
        XCTAssertEqual(snap.moments, 0)
        XCTAssertTrue(importer.hasLegacyData)
    }
}
