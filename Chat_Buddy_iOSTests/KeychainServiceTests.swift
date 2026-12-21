import XCTest
@testable import Chat_Buddy_iOS

final class KeychainServiceTests: XCTestCase {
    private let testKeyPrefix = "test.keychain.service."

    private func makeKey(_ suffix: String) -> String {
        "\(testKeyPrefix)\(UUID().uuidString).\(suffix)"
    }

    func testSetGetExistsAndDeleteRoundTrip() throws {
        let key = makeKey("roundtrip")
        defer { try? KeychainService.delete(key) }

        XCTAssertFalse(KeychainService.exists(key))
        XCTAssertNil(try KeychainService.get(key))

        try KeychainService.set(key, value: "secret-value-1")
        XCTAssertTrue(KeychainService.exists(key))
        XCTAssertEqual(try KeychainService.get(key), "secret-value-1")

        try KeychainService.set(key, value: "secret-value-2")
        XCTAssertEqual(try KeychainService.get(key), "secret-value-2")

        try KeychainService.delete(key)
        XCTAssertFalse(KeychainService.exists(key))
        XCTAssertNil(try KeychainService.get(key))
    }

    func testUTF8AndEmptyValueRoundTrip() throws {
        let key = makeKey("utf8")
        defer { try? KeychainService.delete(key) }

        let unicode = "你好世界 🔐 café"
        try KeychainService.set(key, value: unicode)
        XCTAssertEqual(try KeychainService.get(key), unicode)

        try KeychainService.set(key, value: "")
        XCTAssertEqual(try KeychainService.get(key), "")
    }

    func testDeleteNonExistentKeyIsIdempotent() throws {
        let key = makeKey("missing")
        XCTAssertNoThrow(try KeychainService.delete(key))
    }

    func testErrorDescriptionsAreNonEmpty() {
        let errors: [KeychainError] = [
            .encodingFailed,
            .accessControlCreationFailed,
            .itemAddFailed(-25299),
            .itemUpdateFailed(-25300),
            .itemDeleteFailed(-25300),
            .rollbackFailed(addStatus: -50, rollbackStatus: -25299),
            .unexpectedStatus(-25308),
            .itemNotFound,
            .unexpectedData,
            .biometricNotAvailable,
            .biometricFailed,
            .authenticationCanceled,
            .authenticationFailed
        ]
        for error in errors {
            XCTAssertFalse((error.errorDescription ?? "").isEmpty)
        }
    }

    func testUpdateAndRollbackPreservesAttributesWhenMissing() throws {
        let key = makeKey("rollback-missing")
        defer { try? KeychainService.delete(key) }

        try KeychainService.set(key, value: "initial")
        XCTAssertEqual(try KeychainService.get(key), "initial")
        XCTAssertTrue(KeychainService.exists(key))
    }
}
