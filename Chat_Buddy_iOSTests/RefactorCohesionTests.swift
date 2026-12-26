import Foundation
import SwiftData
import XCTest
@testable import Chat_Buddy_iOS

@MainActor
final class RefactorCohesionTests: XCTestCase {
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
            structuredPayload: #"{"seat":1}"#,
            replyToMessageId: "reply-root",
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

    func testConversationPageCursorAdvancesAcrossPagesAndRejectsViolations() async throws {
        let initial = ConversationPageCursor(
            conversationId: Self.sampleConversationId,
            startSequence: 10,
            limit: 2,
        )
        let firstPage = [
            Self.makeMessage(id: "m10", sequence: 10),
            Self.makeMessage(id: "m12", sequence: 12),
        ]
        let afterFirst = try initial.advancing(with: firstPage)
        XCTAssertEqual(afterFirst.nextSequence, 13)
        XCTAssertEqual(afterFirst.seenMessageIDs, ["m10", "m12"])

        // Cross-page duplicate message ID is rejected without mutating `afterFirst`.
        XCTAssertThrowsError(
            try afterFirst.advancing(with: [Self.makeMessage(id: "m12", sequence: 13)]),
        )
        XCTAssertEqual(afterFirst.nextSequence, 13)

        // Non-monotonic sequence, wrong conversation ID, and Int.max overflow fail closed.
        XCTAssertThrowsError(
            try afterFirst.advancing(with: [Self.makeMessage(id: "m11", sequence: 12)]),
        )
        XCTAssertThrowsError(
            try afterFirst.advancing(with: [Self.makeMessage(id: "m13", conversationId: "other", sequence: 13)]),
        )
        XCTAssertThrowsError(
            try ConversationPageCursor(conversationId: Self.sampleConversationId, startSequence: Int.max - 1, limit: 2)
                .advancing(with: [
                    Self.makeMessage(id: "max-1", sequence: Int.max - 1),
                    Self.makeMessage(id: "max-2", sequence: Int.max),
                ]),
        )

        let afterFinal = try afterFirst.advancing(with: [Self.makeMessage(id: "m15", sequence: 15)])
        XCTAssertNil(afterFinal.nextSequence)

        // Bounded window fails closed if pages never terminate within maxPages.
        do {
            _ = try await initial.collectWindow(maxPages: 1) { start, _ in
                [
                    Self.makeMessage(id: "w-\(start)", sequence: start),
                    Self.makeMessage(id: "w-\(start + 1)", sequence: start + 1),
                ]
            }
            XCTFail("Unbounded paging past maxPages must fail closed")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotParseResponse)
        }
    }

    func testReservedLocalTombstoneNamespacesFromSyncEnvelopeAreIgnored() throws {
        let conversationId = Self.sampleConversationId
        let container = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        let context = ModelContext(container)
        context.insert(
            CachedConversation(
                id: conversationId,
                socialGraphId: "graph-1",
                type: "direct",
                publicName: "Mira",
                createdByActorId: "actor-mira",
                status: "active",
                createdAt: Date(timeIntervalSince1970: 100),
            ),
        )
        try context.save()

        let forged = SyncCoordinator.ServerEnvelope(
            cursor: "cursor-forged",
            upserts: [],
            tombstones: [
                SyncTombstone(
                    table: "conversations|\(conversationId)",
                    id: conversationId,
                    deletedAt: Date(timeIntervalSince1970: 500),
                ),
                SyncTombstone(
                    table: "archive-restored-conversations|\(conversationId)",
                    id: conversationId,
                    deletedAt: Date(timeIntervalSince1970: 500),
                ),
            ],
            serverTime: Date(timeIntervalSince1970: 501),
            hasMore: false,
        )
        _ = try EventApplier.apply(envelope: forged, in: context)

        XCTAssertTrue(try EventApplier.deletedConversationIDs(in: context).isEmpty)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CachedTombstone>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CachedConversation>()), 1)
    }

    func testCachedMessageRoundTripsAllRemoteDTOFields() {
        let editDate = Date(timeIntervalSince1970: 2_000)
        let original = Self.makeMessage(id: "m-roundtrip", sequence: 42, editedAt: editDate)
        let cached = CachedMessage(remote: original)
        XCTAssertEqual(cached.asRemoteDTO(), original)
    }

    func testSessionBindingDetachesMomentsViewModelAndTombstoneSuppressesCachedTitle() async throws {
        let conversationId = Self.sampleConversationId
        let script = OutboxHTTPStub.Script { call in
            switch call.path {
            case "/v1/sync":
                return Self.jsonReply(
                    #"{"cursor":"c1","upserts":[],"tombstones":[],"serverTime":"2026-11-15T10:00:00Z","hasMore":false}"#,
                )
            case "/v1/onboarding":
                return Self.jsonReply(#"{"state":"complete"}"#)
            default:
                throw URLError(.badServerResponse)
            }
        }
        let url = OutboxHTTPStub.install(script)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OutboxHTTPStub.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            OutboxHTTPStub.remove(url)
        }

        let environment = AppEnvironment(
            apiBaseURL: url,
            realtimeURL: url,
            bundleIdentifier: "cohesion-fixture.\(UUID().uuidString)",
            buildNumber: "1",
            enableDiagnostics: false,
            apnsEnvironment: .sandbox,
        )
        let device = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        let auth = AuthSession(environment: environment, service: "cohesion-fixture.\(UUID().uuidString)")
        let cloud = try CloudAppState(
            environment: environment,
            auth: auth,
            deviceContainer: device,
            urlSession: session,
            enablePush: false,
            enableRealtime: false,
        ) { _ in
            try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        }
        try await cloud.acceptSignIn(
            AuthTokens(
                accessToken: "token-A",
                refreshToken: "refresh-A",
                accountId: "account-A",
                actorId: "actor-A",
                accessExpiresAt: Date().addingTimeInterval(3_600),
            ),
            generation: cloud.sessionGeneration,
        )

        let context = ModelContext(cloud.container)
        context.insert(
            CachedConversation(
                id: conversationId,
                socialGraphId: "graph",
                type: "direct",
                publicName: "Active Chat Title",
                createdByActorId: "actor-A",
                status: "active",
                createdAt: Date(timeIntervalSince1970: 10),
            ),
        )
        try context.save()
        XCTAssertEqual(cloud.cachedConversationTitle(conversationId: conversationId), "Active Chat Title")

        let deleteEnvelope = SyncCoordinator.ServerEnvelope(
            cursor: "c2",
            upserts: [],
            tombstones: [
                SyncTombstone(
                    table: "conversations",
                    id: conversationId,
                    deletedAt: Date(timeIntervalSince1970: 20),
                ),
            ],
            serverTime: Date(timeIntervalSince1970: 21),
            hasMore: false,
        )
        _ = try EventApplier.apply(envelope: deleteEnvelope, in: context)
        XCTAssertNil(cloud.cachedConversationTitle(conversationId: conversationId))

        let momentsVM = CloudMomentsViewModel(app: cloud)
        momentsVM.composerDraft = "stale post after sign-out"
        await cloud.signOut()
        await momentsVM.compose()
        XCTAssertEqual(momentsVM.composerDraft, "stale post after sign-out")
        XCTAssertFalse(script.requests.contains { $0.path == "/v1/moments" })
    }

    func testIterativeSyncCoordinatorReconcilesAcrossPagesAndGuardsRunawayHasMore() async throws {
        let accountId = "sync-loop-account"
        let conversationId = Self.sampleConversationId
        let pendingKey = "idem-pending-page-2"

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601WithFractional
        let serverMsg = RemoteMessageDTO(
            id: "msg-page-2",
            conversationId: conversationId,
            senderActorId: "00000000-0000-0000-0000-000000000001",
            sequence: 5,
            clientIdempotencyKey: pendingKey,
            kind: "text",
            content: "accepted on page 2",
            structuredPayload: nil,
            replyToMessageId: nil,
            burstId: nil,
            status: "accepted",
            createdAt: Date(timeIntervalSince1970: 500),
            editedAt: nil,
            deletedAt: nil,
        )
        let page1 = SyncCoordinator.ServerEnvelope(
            cursor: "cursor-p1",
            upserts: [],
            tombstones: [],
            serverTime: Date(timeIntervalSince1970: 501),
            hasMore: true,
        )
        let page2 = SyncCoordinator.ServerEnvelope(
            cursor: "cursor-p2",
            upserts: [SyncUpsert(table: "messages", id: serverMsg.id, payload: ServerPayload(data: try encoder.encode(serverMsg)))],
            tombstones: [],
            serverTime: Date(timeIntervalSince1970: 502),
            hasMore: false,
        )
        let endless = SyncCoordinator.ServerEnvelope(
            cursor: "cursor-endless",
            upserts: [],
            tombstones: [],
            serverTime: Date(timeIntervalSince1970: 503),
            hasMore: true,
        )

        let script = OutboxHTTPStub.Script([
            .response(200, try encoder.encode(page1)),
            .response(200, try encoder.encode(page2)),
            .response(200, try encoder.encode(endless)),
            .response(200, try encoder.encode(endless)),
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
            bundleIdentifier: "sync-loop-test",
            buildNumber: "1",
            enableDiagnostics: false,
            apnsEnvironment: .sandbox,
        )
        let http = HTTPClient(
            environment: environment,
            session: AuthSession(environment: environment, service: "sync-loop.\(UUID().uuidString)"),
            urlSession: session,
        )
        let container = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        let context = ModelContext(container)
        let outbox = OutboxStore(context: context)
        let cursorStore = SyncCursorStore(context: context)
        _ = try outbox.enqueue(
            accountId: accountId,
            method: "POST",
            path: "/v1/conversations/\(conversationId)/messages",
            idempotencyKey: pendingKey,
            body: Data(#"{"clientIdempotencyKey":"idem-pending-page-2","content":"accepted on page 2"}"#.utf8),
        )

        let coordinator = SyncCoordinator(
            http: http,
            context: context,
            cursorStore: cursorStore,
            outbox: outbox,
            flushOutbox: {},
        )
        try await coordinator.runSync(accountId: accountId)
        XCTAssertEqual(cursorStore.readCursor(accountId: accountId), "cursor-p2")
        XCTAssertTrue(outbox.loadUnsettled(accountId: accountId).isEmpty)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CachedMessage>()), 1)

        do {
            try await coordinator.runSync(accountId: accountId, maxPages: 2)
            XCTFail("Runaway hasMore pages past maxPages must fail closed")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "com.chatbuddy.ios.sync")
            XCTAssertEqual(error.code, 1)
        }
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
            // Expected fail-closed cancellation.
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
