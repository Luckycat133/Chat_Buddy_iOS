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
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotParseResponse)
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
}
