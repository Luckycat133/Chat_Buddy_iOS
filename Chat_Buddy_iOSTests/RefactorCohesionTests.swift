import Foundation
import SwiftData
import XCTest
@testable import Chat_Buddy_iOS

private nonisolated let cohesionSampleConversationId = "11111111-1111-4111-8111-111111111111"

private nonisolated func makeCohesionMessage(
    id: String,
    conversationId: String = cohesionSampleConversationId,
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
        createdAt: Date(timeIntervalSince1970: Double(1_000 + sequence)),
        editedAt: editedAt,
        deletedAt: nil,
    )
}

private nonisolated func cohesionJSONReply(_ text: String, status: Int = 200) -> OutboxHTTPStub.Reply {
    .response(status, Data(text.utf8))
}

@MainActor
final class RefactorCohesionTests: XCTestCase {
    func testConversationPageCursorAdvancesAcrossPagesAndRejectsViolations() async throws {
        let initial = ConversationPageCursor(
            conversationId: cohesionSampleConversationId,
            startSequence: 10,
            limit: 2,
        )
        let firstPage = [
            makeCohesionMessage(id: "m10", sequence: 10),
            makeCohesionMessage(id: "m12", sequence: 12),
        ]
        let afterFirst = try initial.advancing(with: firstPage)
        XCTAssertEqual(afterFirst.nextSequence, 13)
        XCTAssertEqual(afterFirst.seenMessageIDs, ["m10", "m12"])

        // Cross-page duplicate message ID is rejected without mutating `afterFirst`.
        XCTAssertThrowsError(
            try afterFirst.advancing(with: [makeCohesionMessage(id: "m12", sequence: 13)]),
        )
        XCTAssertEqual(afterFirst.nextSequence, 13)

        // Non-monotonic sequence, wrong conversation ID, and Int.max overflow fail closed.
        XCTAssertThrowsError(
            try afterFirst.advancing(with: [makeCohesionMessage(id: "m11", sequence: 12)]),
        )
        XCTAssertThrowsError(
            try afterFirst.advancing(with: [makeCohesionMessage(id: "m13", conversationId: "other", sequence: 13)]),
        )
        XCTAssertThrowsError(
            try ConversationPageCursor(conversationId: cohesionSampleConversationId, startSequence: Int.max - 1, limit: 2)
                .advancing(with: [
                    makeCohesionMessage(id: "max-1", sequence: Int.max - 1),
                    makeCohesionMessage(id: "max-2", sequence: Int.max),
                ]),
        )

        let afterFinal = try afterFirst.advancing(with: [makeCohesionMessage(id: "m15", sequence: 15)])
        XCTAssertNil(afterFinal.nextSequence)

        // Bounded window fails closed if pages never terminate within maxPages.
        do {
            _ = try await initial.collectWindow(maxPages: 1) { start, _ in
                [
                    makeCohesionMessage(id: "w-\(start)", sequence: start),
                    makeCohesionMessage(id: "w-\(start + 1)", sequence: start + 1),
                ]
            }
            XCTFail("Unbounded paging past maxPages must fail closed")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotParseResponse)
        }
    }

    func testReservedLocalTombstoneNamespacesFromSyncEnvelopeAreIgnored() throws {
        let conversationId = cohesionSampleConversationId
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
        let original = makeCohesionMessage(id: "m-roundtrip", sequence: 42, editedAt: editDate)
        let cached = CachedMessage(remote: original)
        XCTAssertEqual(cached.asRemoteDTO(), original)
    }

    func testSessionBindingDetachesMomentsViewModelAndTombstoneSuppressesCachedTitle() async throws {
        let conversationId = cohesionSampleConversationId
        let script = OutboxHTTPStub.Script { call in
            switch call.path {
            case "/v1/sync":
                return cohesionJSONReply(
                    #"{"cursor":"c1","upserts":[],"tombstones":[],"serverTime":"2026-11-15T10:00:00Z","hasMore":false}"#,
                )
            case "/v1/onboarding":
                return cohesionJSONReply(#"{"state":"complete"}"#)
            default:
                throw URLError(.badServerResponse)
            }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = OutboxHTTPStub.install(script)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OutboxHTTPStub.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            OutboxHTTPStub.remove(url)
            try? FileManager.default.removeItem(at: root)
        }

        let environment = AppEnvironment(
            apiBaseURL: url,
            realtimeURL: url,
            bundleIdentifier: root.lastPathComponent,
            buildNumber: "1",
            enableDiagnostics: false,
            apnsEnvironment: .sandbox,
        )
        let deviceConfig = ModelConfiguration(
            schema: ModelContainerFactory.schema,
            url: root.appendingPathComponent("device.store"),
            cloudKitDatabase: .none,
        )
        let device = try ModelContainer(for: ModelContainerFactory.schema, configurations: [deviceConfig])
        let auth = AuthSession(environment: environment, service: "cohesion-fixture.\(UUID().uuidString)")
        let cloud = try CloudAppState(
            environment: environment,
            auth: auth,
            deviceContainer: device,
            urlSession: session,
            enablePush: false,
            enableRealtime: false,
        ) { accountId in
            try ModelContainerFactory.makeAccountStore(
                namespace: environment.bundleIdentifier,
                accountId: accountId,
                storageRoot: root,
            )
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
}
