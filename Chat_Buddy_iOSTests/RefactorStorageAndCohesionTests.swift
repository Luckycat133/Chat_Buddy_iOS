import Foundation
import SwiftData
import XCTest
@testable import Chat_Buddy_iOS

@MainActor
final class RefactorStorageAndCohesionTests: XCTestCase {
    nonisolated private static let sampleConversationId = "11111111-1111-4111-8111-111111111111"

    nonisolated private static func makeMessage(
        id: String,
        conversationId: String = sampleConversationId,
        sequence: Int,
        editedAt: Date? = nil,
    ) -> RemoteMessageDTO {
        RemoteMessageDTO(
            id: id,
            conversationId: conversationId,
            senderActorId: "00000000-0000-0000-0000-000000000001",
            sequence: sequence,
            clientIdempotencyKey: "idem-\(id)",
            kind: "text",
            content: "msg-\(sequence)",
            structuredPayload: #"{"seat":1}"#,            replyToMessageId: "reply-root",
            burstId: "burst-1",
            status: "accepted",
            createdAt: Date(timeIntervalSince1970: Double(1_000) + Double(sequence)),
            editedAt: editedAt,
            deletedAt: nil,
        )
    }

    nonisolated private static func jsonReply(_ text: String, status: Int = 200) -> OutboxHTTPStub.Reply {
        .response(status, Data(text.utf8))
    }

    func testOnboardingPayloadAndConcurrentInMemoryContainersStayIsolated() throws {
        let incomplete = OnboardingStatePayload(state: "in_progress", step: 2, awaitingUser: true)
        let completed = OnboardingStatePayload(state: "complete")
        XCTAssertTrue(OnboardingGate.shouldResumeOnboarding(incomplete))
        XCTAssertFalse(OnboardingGate.shouldResumeOnboarding(completed))
        XCTAssertEqual(OnboardingGate.parse(completed), .complete)

        let first = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        let second = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        let firstCtx = ModelContext(first)
        let secondCtx = ModelContext(second)
        firstCtx.insert(CachedMessage(remote: Self.makeMessage(id: "isolated-1", sequence: 8)))
        try firstCtx.save()
        XCTAssertEqual(try firstCtx.fetchCount(FetchDescriptor<CachedMessage>()), 1)
        XCTAssertEqual(try secondCtx.fetchCount(FetchDescriptor<CachedMessage>()), 0)

        firstCtx.insert(
            CachedConversation(
                id: Self.sampleConversationId,
                socialGraphId: "graph-q",
                type: "direct",
                publicName: "Fallback Name",
                createdByActorId: "actor-mira",
                status: "active",
                createdAt: Date(timeIntervalSince1970: 10),
            ),
        )
        firstCtx.insert(
            CachedActor(
                id: "actor-mira",
                socialGraphId: "graph-q",
                type: "character",
                publicName: "Mira",
                avatarAssetId: nil,
                templateId: nil,
                status: "active",
                updatedAt: Date(timeIntervalSince1970: 10),
            ),
        )
        firstCtx.insert(
            CachedConversationMember(
                remote: RemoteConversationMemberDTO(
                    id: "member-me",
                    conversationId: Self.sampleConversationId,
                    actorId: "actor-me",
                    status: "active",
                    role: "member",
                    invitedByActorId: nil,
                    joinedAt: nil,
                    leftAt: nil,
                    lastReadSequence: 0,
                ),
            ),
        )
        try firstCtx.save()

        let queries = ConversationCacheQueries(context: firstCtx)
        let beforeRead = queries.conversationList(myActorId: "actor-me")
        XCTAssertEqual(beforeRead.first?.unreadCount, 1)
        queries.markReadLocally(conversationId: Self.sampleConversationId, myActorId: "actor-me")
        let afterRead = queries.conversationList(myActorId: "actor-me")
        XCTAssertEqual(afterRead.first?.unreadCount, 0)
    }

    func testOutboxTransportRespectsAccountLifetimeFence() async throws {
        let script = OutboxHTTPStub.Script([
            Self.jsonReply(#"{"id":"srv-accepted","sequence":11}"#),
        ])
        let url = OutboxHTTPStub.install(script)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OutboxHTTPStub.self]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            OutboxHTTPStub.remove(url)
        }

        let environment = AppEnvironment(
            apiBaseURL: url,
            realtimeURL: url,
            bundleIdentifier: "outbox-fence-test",
            buildNumber: "1",
            enableDiagnostics: false,
            apnsEnvironment: .sandbox,
        )
        let http = HTTPClient(
            environment: environment,
            session: AuthSession(environment: environment, service: "outbox-fence.\(UUID().uuidString)"),
            urlSession: session,
        )
        let container = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        let context = ModelContext(container)
        let outbox = OutboxStore(context: context)
        let lifetime = CloudAccountLifetime()

        let sent = try await ConversationOutboxTransport.sendMessage(
            http: http,
            outbox: outbox,
            accountIdProvider: { "acct-fence" },
            lifetime: lifetime,
            conversationId: Self.sampleConversationId,
            content: "hello transport",
        )
        XCTAssertTrue(sent.accepted)
        XCTAssertEqual(sent.messageId, "srv-accepted")
        XCTAssertEqual(sent.sequence, 11)

        lifetime.end()
        do {
            _ = try await ConversationOutboxTransport.enqueueMessage(
                http: http,
                outbox: outbox,
                accountIdProvider: { "acct-fence" },
                lifetime: lifetime,
                conversationId: Self.sampleConversationId,
                content: "blocked after end",
            )
            XCTFail("Ended lifetime must reject new outbox mutations")
        } catch is CancellationError {
        }
        XCTAssertEqual(script.requests.count, 1)
    }

    // MARK: LegacyImporter snapshot & eraseLegacyKeys edge cases

    func testLegacyImporterSnapshotCountsMessagesAndHasLegacyData() throws {
        let suiteName = "test-legacy-snapshot.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        defer { suite.removePersistentDomain(forName: suiteName) }

        let importer = LegacyImporter(defaults: suite)
        XCTAssertEqual(importer.snapshot(), LegacyImporter.LegacySnapshot(conversations: 0, messages: 0, moments: 0, memories: 0, contacts: 0))
        XCTAssertFalse(importer.hasLegacyData)

        let sessions: [[String: Any]] = [
            ["id": "s1", "messages": [["text": "hi"], ["text": "there"]]],
            ["id": "s2", "entries": [["text": "note"]]],
        ]
        suite.set(try JSONSerialization.data(withJSONObject: sessions), forKey: "chat-buddy:chatSessions")
        suite.set(try JSONSerialization.data(withJSONObject: [["id": "m1"]]), forKey: "chat-buddy:moments")
        suite.set(try JSONSerialization.data(withJSONObject: [["id": "mem1"], ["id": "mem2"]]), forKey: "chat-buddy:memories")
        suite.set(try JSONSerialization.data(withJSONObject: ["g1": ["a"]]), forKey: "chat-buddy:friends.groups")

        let snap = importer.snapshot()
        XCTAssertEqual(snap.conversations, 2)
        XCTAssertEqual(snap.messages, 3)
        XCTAssertEqual(snap.moments, 1)
        XCTAssertEqual(snap.memories, 2)
        XCTAssertEqual(snap.contacts, 1)
        XCTAssertTrue(importer.hasLegacyData)
    }

    func testLegacyImporterEraseLegacyKeysPreservesCredentialsAndProtectedPrefixes() throws {
        let suiteName = "test-legacy-erase.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        defer { suite.removePersistentDomain(forName: suiteName) }

        suite.set(Data("sessions".utf8), forKey: "chat-buddy:chatSessions")
        suite.set(Data("moments".utf8), forKey: "chat-buddy:moments")
        suite.set(Data("memories".utf8), forKey: "chat-buddy:memories")
        suite.set(Data("groups".utf8), forKey: "chat-buddy:friends.groups")
        suite.set(Data("meta".utf8), forKey: "chat-buddy:friends.meta")
        suite.set("old-chat", forKey: "chatStore.cache")
        suite.set("old-mem", forKey: "memoryStore.items")
        suite.set(Data("secret-cfg".utf8), forKey: "chat-buddy:apiConfig")
        suite.set(Data("secret-profiles".utf8), forKey: "chat-buddy:apiProfiles")
        suite.set("secret-key", forKey: "chatStore.apiKey")

        let importer = LegacyImporter(defaults: suite)
        importer.eraseLegacyKeys()

        XCTAssertNil(suite.data(forKey: "chat-buddy:chatSessions"))
        XCTAssertNil(suite.data(forKey: "chat-buddy:moments"))
        XCTAssertNil(suite.data(forKey: "chat-buddy:memories"))
        XCTAssertNil(suite.data(forKey: "chat-buddy:friends.groups"))
        XCTAssertNil(suite.data(forKey: "chat-buddy:friends.meta"))
        XCTAssertNil(suite.string(forKey: "chatStore.cache"))
        XCTAssertNil(suite.string(forKey: "memoryStore.items"))

        XCTAssertEqual(suite.data(forKey: "chat-buddy:apiConfig"), Data("secret-cfg".utf8))
        XCTAssertEqual(suite.data(forKey: "chat-buddy:apiProfiles"), Data("secret-profiles".utf8))
        XCTAssertEqual(suite.string(forKey: "chatStore.apiKey"), "secret-key")
    }

    func testExtractedExtensionFilesMaintainCohesionInvariants() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let expectedExtensions = [
            "Chat_Buddy_iOS/Extensions/UserDefaults+Keys.swift",
            "Chat_Buddy_iOS/Extensions/Date+Helpers.swift",
            "Chat_Buddy_iOS/Extensions/View+ChatNavigation.swift",
            "Chat_Buddy_iOS/Extensions/View+GlassEffect.swift",
            "Chat_Buddy_iOS/Extensions/Color+Extensions.swift",
            "Chat_Buddy_iOS/Localization/String+Interpolation.swift",
            "Chat_Buddy_iOS/Models/Local/SwiftDataModels+Mapping.swift",
            "Chat_Buddy_iOS/Features/Contacts/ContactsView+Sections.swift",
            "Chat_Buddy_iOS/Features/Chats/ChatView+Sections.swift",
        ]

        for relativePath in expectedExtensions {
            let fileURL = repoRoot.appendingPathComponent(relativePath)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: fileURL.path),
                "Missing extracted extension file: \(relativePath)",
            )
            let contents = try String(contentsOf: fileURL, encoding: .utf8)
            XCTAssertFalse(
                contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "Extracted extension file is empty: \(relativePath)",
            )
        }
    }
}
