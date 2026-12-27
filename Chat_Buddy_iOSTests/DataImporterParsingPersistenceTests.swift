import Foundation
import XCTest
@testable import Chat_Buddy_iOS

@MainActor
final class DataImporterParsingPersistenceTests: XCTestCase {
    private func makeBackup(
        version: String,
        storageData: [String: Data]? = nil,
        momentsImages: [String: Data]? = nil,
        apiConfig: APIConfig? = nil,
        apiProfiles: [APIProfile]? = nil,
        settings: [String: String]? = nil
    ) throws -> AppBackup {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let dict: [String: Any] = [
            "version": version,
            "exportDate": "2023-11-14T22:13:20Z",
            "storageData": storageData?.mapValues { $0.base64EncodedString() } ?? NSNull(),
            "momentsImages": momentsImages?.mapValues { $0.base64EncodedString() } ?? NSNull(),
            "settings": settings ?? NSNull()
        ]
        let data = try JSONSerialization.data(withJSONObject: dict)
        return try decoder.decode(AppBackup.self, from: data)
    }

    func testVersionComparisonAndCompatibility() throws {
        XCTAssertTrue(DataImporter.isVersion("0.0.9", olderThan: DataImporter.minimumSupportedVersion))
        XCTAssertTrue(DataImporter.isVersion("99.0.0", newerThan: AppConstants.appVersion))
        XCTAssertEqual(DataImporter.compareVersions("1.2.0-beta+1", "1.2.0"), .orderedSame)

        let missing = try makeBackup(version: "")
        if case .incompatibleVersion = DataImporter.checkCompatibility(missing) {
        } else {
            XCTFail("Expected incompatibleVersion for empty backup version")
        }

        let tooOld = try makeBackup(version: "0.0.1")
        if case .incompatibleVersion = DataImporter.checkCompatibility(tooOld) {
        } else {
            XCTFail("Expected incompatibleVersion for version below minimumSupportedVersion")
        }

        let newer = try makeBackup(version: "99.0.0")
        if case .newerVersion = DataImporter.checkCompatibility(newer) {
        } else {
            XCTFail("Expected newerVersion for version newer than current app version")
        }
    }

    func testBackupSnapshotKeysAndValidateStorageData() throws {
        let backup = try makeBackup(
            version: AppConstants.appVersion,
            storageData: ["stickers": Data("[]".utf8)],
            momentsImages: ["photo.png": Data([0x89, 0x50])]
        )
        let keys = DataImporter.backupSnapshotKeys(for: backup)
        XCTAssertEqual(keys, Set(["stickers", "moments"]))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        try DataImporter.validateStorageData(["stickers": Data("[]".utf8)], decoder: decoder)

        XCTAssertThrowsError(
            try DataImporter.validateStorageData(["disallowed.key": Data("{}".utf8)], decoder: decoder)
        )

        let oversized = Data(repeating: 0x41, count: StorageService.maxImportItemBytes + 1)
        XCTAssertThrowsError(
            try DataImporter.validateStorageData(["stickers": oversized], decoder: decoder)
        )
    }

    func testRestoreMomentsImagesRejectsTraversalAndRestoresBackup() throws {
        let fileManager = FileManager.default
        let dir = MomentsStore.momentsDirectory()
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)

        let existingName = "existing_test_\(UUID().uuidString).png"
        let existingURL = dir.appendingPathComponent(existingName)
        try Data("old-bytes".utf8).write(to: existingURL)
        defer { try? fileManager.removeItem(at: existingURL) }

        XCTAssertThrowsError(
            try DataImporter.restoreMomentsImages(["../evil.png": Data("bad".utf8)])
        )

        let replacementName = "new_test_\(UUID().uuidString).png"
        let replacementURL = dir.appendingPathComponent(replacementName)
        defer { try? fileManager.removeItem(at: replacementURL) }

        let result = try DataImporter.restoreMomentsImages([replacementName: Data("new-bytes".utf8)])
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(try Data(contentsOf: replacementURL), Data("new-bytes".utf8))

        try DataImporter.restoreMomentsBackup(entries: result.backupEntries, backupDir: result.backupDir)
        XCTAssertEqual(try Data(contentsOf: existingURL), Data("old-bytes".utf8))
    }
}
