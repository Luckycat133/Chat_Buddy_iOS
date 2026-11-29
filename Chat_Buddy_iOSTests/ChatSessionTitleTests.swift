import XCTest
@testable import Chat_Buddy_iOS

@MainActor
final class ChatSessionTitleTests: XCTestCase {
    func testGroupNameTakesPrecedence() {
        let session = ChatSession(personaIds: ["ai-1", "ai-2"], groupName: "Book Club")
        XCTAssertEqual(session.localizedTitle(language: .zh), "Book Club")
    }

    func testEmptyGroupNameUsesKnownPersonasInOrder() {
        let session = ChatSession(personaIds: ["ai-2", "missing-persona", "ai-1"], groupName: "")
        XCTAssertEqual(session.localizedTitle(language: .en), "Max, Luna")
        XCTAssertEqual(session.localizedTitle(language: .zh), "麦克斯, 露娜")
    }

    func testUnknownPersonaUsesLocalizedFallback() {
        let session = ChatSession(personaId: "missing-persona")
        XCTAssertEqual(session.localizedTitle(language: .en), "Chat")
        XCTAssertEqual(session.localizedTitle(language: .zh), "会话")
    }
}
