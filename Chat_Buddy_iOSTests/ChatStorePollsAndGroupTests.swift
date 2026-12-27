import XCTest
@testable import Chat_Buddy_iOS

@MainActor
final class ChatStorePollsAndGroupTests: XCTestCase {

    private var mockDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        mockDefaults = UserDefaults(suiteName: #function)!
        mockDefaults.removeObject(forKey: "chat-buddy:chatSessions")
    }

    override func tearDown() {
        mockDefaults.removeObject(forKey: "chat-buddy:chatSessions")
        mockDefaults.removePersistentDomain(forName: #function)
        super.tearDown()
    }

    func testSearchMessages() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        store.appendMessage(ChatMessage(role: .user, content: "Hello world"), to: session.id)
        store.appendMessage(ChatMessage(role: .assistant, content: "Hi there"), to: session.id)
        let results = store.searchMessages(query: "hello", in: session.id)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.content, "Hello world")
    }

    func testSearchMessagesCaseInsensitive() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        store.appendMessage(ChatMessage(role: .user, content: "HELLO WORLD"), to: session.id)
        let results = store.searchMessages(query: "hello", in: session.id)
        XCTAssertEqual(results.count, 1)
    }

    func testSearchMessagesEmptyQuery() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        store.appendMessage(ChatMessage(role: .user, content: "Hello"), to: session.id)
        let results = store.searchMessages(query: "", in: session.id)
        XCTAssertTrue(results.isEmpty)
    }

    func testSearchMessagesSessionNotFound() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let results = store.searchMessages(query: "hello", in: "nonexistent")
        XCTAssertTrue(results.isEmpty)
    }

    func testSearchMessagesSystemMessagesExcluded() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        store.appendMessage(ChatMessage(role: .system, content: "System hello"), to: session.id)
        store.appendMessage(ChatMessage(role: .user, content: "User hello"), to: session.id)
        let results = store.searchMessages(query: "hello", in: session.id)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.role, .user)
    }

    // MARK: - Polls

    func testCreatePoll() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        let poll = store.createPoll(
            in: session.id,
            question: "Favorite color?",
            options: ["Red", "Blue", "Green"]
        )
        XCTAssertNotNil(poll)
        XCTAssertEqual(poll?.question, "Favorite color?")
        XCTAssertEqual(poll?.options.count, 3)
    }

    func testCreatePollMinimumOptions() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        let poll = store.createPoll(in: session.id, question: "Yes or No?", options: ["Yes", "No"])
        XCTAssertNotNil(poll)
        XCTAssertEqual(poll?.options.count, 2)
    }

    func testCreatePollTooFewOptions() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        let poll = store.createPoll(in: session.id, question: "Which?", options: ["Only One"])
        XCTAssertNil(poll)
    }

    func testCreatePollEmptyQuestion() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        let poll = store.createPoll(in: session.id, question: "   ", options: ["A", "B"])
        XCTAssertNil(poll)
    }

    func testCreatePollTrimsOptions() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        let poll = store.createPoll(
            in: session.id,
            question: "Which?",
            options: ["  Red  ", " Blue ", "Green"]
        )
        XCTAssertEqual(poll?.options.map { $0.text }, ["Red", "Blue", "Green"])
    }

    func testVotePollSingleSelection() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        let poll = store.createPoll(in: session.id, question: "Yes or No?", options: ["Yes", "No"])!
        let optionId = poll.options[0].id
        let success = store.votePoll(in: session.id, pollId: poll.id, optionId: optionId)
        XCTAssertTrue(success)
        let updated = store.session(id: session.id)!.polls[0]
        XCTAssertTrue(updated.options[0].voterIds.contains("user-me"))
    }

    func testVotePollMultipleSelection() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        let poll = store.createPoll(
            in: session.id,
            question: "Which colors?",
            options: ["Red", "Blue", "Green"],
            allowsMultipleSelection: true
        )!
        store.votePoll(in: session.id, pollId: poll.id, optionId: poll.options[0].id)
        store.votePoll(in: session.id, pollId: poll.id, optionId: poll.options[2].id)
        let updated = store.session(id: session.id)!.polls[0]
        XCTAssertEqual(updated.options.filter { $0.voterIds.contains("user-me") }.count, 2)
    }

    func testVotePollSingleDeselectsPrevious() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        let poll = store.createPoll(
            in: session.id,
            question: "Yes or No?",
            options: ["Yes", "No"]
        )!
        store.votePoll(in: session.id, pollId: poll.id, optionId: poll.options[0].id)
        store.votePoll(in: session.id, pollId: poll.id, optionId: poll.options[1].id)
        let updated = store.session(id: session.id)!.polls[0]
        XCTAssertFalse(updated.options[0].voterIds.contains("user-me"))
        XCTAssertTrue(updated.options[1].voterIds.contains("user-me"))
    }

    func testVotePollSessionNotFound() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let success = store.votePoll(in: "ghost", pollId: "poll", optionId: "option")
        XCTAssertFalse(success)
    }

    // MARK: - Group Management

    func testAddMembers() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.createGroupSession(personaIds: ["alice", "bob"])
        store.addMembers(sessionId: session.id, personaIds: ["charlie"])
        let updated = store.session(id: session.id)!
        XCTAssertTrue(updated.personaIds.contains("charlie"))
    }

    func testUpdateGroupName() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.createGroupSession(personaIds: ["alice", "bob"])
        store.updateGroupName(id: session.id, name: "New Name")
        XCTAssertEqual(store.session(id: session.id)?.groupName, "New Name")
    }

    func testUpdateGroupNameTrimsWhitespace() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.createGroupSession(personaIds: ["alice", "bob"])
        store.updateGroupName(id: session.id, name: "  Trimmed  ")
        XCTAssertEqual(store.session(id: session.id)?.groupName, "Trimmed")
    }

    func testUpdateMuted() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        XCTAssertFalse(session.isMuted)
        store.updateMuted(sessionId: session.id, isMuted: true)
        XCTAssertTrue(store.session(id: session.id)!.isMuted)
    }

    func testUpdateNickname() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        store.updateNickname(sessionId: session.id, participantId: "persona-1", nickname: "Buddy")
        XCTAssertEqual(store.session(id: session.id)!.nicknames["persona-1"], "Buddy")
    }

    func testUpdateNicknameRemovesEmpty() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        store.updateNickname(sessionId: session.id, participantId: "persona-1", nickname: nil)
        store.updateNickname(sessionId: session.id, participantId: "persona-1", nickname: "   ")
        XCTAssertNil(store.session(id: session.id)!.nicknames["persona-1"])
    }

    func testUpdateAdminOnly() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.createGroupSession(personaIds: ["alice", "bob"])
        XCTAssertFalse(session.adminOnly)
        store.updateAdminOnly(sessionId: session.id, adminOnly: true)
        XCTAssertTrue(store.session(id: session.id)!.adminOnly)
    }

    func testExistingGroupSession() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let first = store.createGroupSession(personaIds: ["alice", "bob"])
        let found = store.existingGroupSession(for: ["bob", "alice"])
        XCTAssertEqual(found?.id, first.id)
    }

    func testExistingGroupSessionNotFound() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        _ = store.createGroupSession(personaIds: ["alice", "bob"])
        let found = store.existingGroupSession(for: ["charlie"])
        XCTAssertNil(found)
    }

    // MARK: - Pin / Unpin

    func testPinSession() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        store.pinSession(id: session.id)
        XCTAssertTrue(store.session(id: session.id)!.isPinned)
        XCTAssertEqual(store.sessions.first?.id, session.id)
    }

    func testUnpinSession() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let session = store.getOrCreateSession(for: "persona-1")
        store.pinSession(id: session.id)
        store.unpinSession(id: session.id)
        XCTAssertFalse(store.session(id: session.id)!.isPinned)
    }

    func testPinnedSessionsStayFirst() {
        let storage = StorageService(defaults: mockDefaults)
        let store = TestableChatStore(storage: storage)
        let s1 = store.getOrCreateSession(for: "persona-1")
        let s2 = store.getOrCreateSession(for: "persona-2")
        store.pinSession(id: s1.id)
        store.pinSession(id: s2.id)
        XCTAssertEqual(store.sessions[0].id, s1.id)
        XCTAssertEqual(store.sessions[1].id, s2.id)
    }
}

