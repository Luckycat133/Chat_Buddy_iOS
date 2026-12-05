import Foundation
import SwiftData
import XCTest
@testable import Chat_Buddy_iOS

@MainActor
final class WebContractParityTests: XCTestCase {
    override func tearDown() async throws {
        ContractParityURLProtocol.reset()
        try await super.tearDown()
    }

    func testAPIErrorEnvelopeDecodesSnakeCaseRequestIdAndMediaCodes() throws {
        let raw = Data(
            #"""
            {"error":{"code":"MEDIA_FAILURE","message":"tts provider failed","request_id":"req-99","details":{"capability":"tts"}}}
            """#.utf8,
        )
        let envelope = try JSONDecoder().decode(APIErrorEnvelope.self, from: raw)
        XCTAssertEqual(envelope.error.code, .mediaFailure)
        XCTAssertEqual(envelope.error.requestId, "req-99")

        let retryable = APIError(
            code: envelope.error.code,
            message: envelope.error.message,
            status: 502,
            requestId: envelope.error.requestId,
            details: envelope.error.details,
        )
        XCTAssertTrue(retryable.isRetryable)

        let notConfigured = APIErrorCode(rawValue: "MEDIA_NOT_CONFIGURED")
        XCTAssertEqual(notConfigured, .mediaNotConfigured)
    }

    func testWorldEventAndMomentDTOsNormalizeServerJSONPayloads() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601WithFractional

        let legacyEvent = Data(
            #"""
            {"id":"11111111-1111-4111-8111-111111111111","type":"message_sent","actorId":"22222222-2222-4222-8222-222222222222","occurredAt":"2026-12-05T00:00:00.000Z","visibilityPolicy":{"participants":["22222222-2222-4222-8222-222222222222"]}}
            """#.utf8,
        )
        let eventDTO = try decoder.decode(RemoteWorldEventDTO.self, from: legacyEvent)
        XCTAssertEqual(eventDTO.socialGraphId, "")
        XCTAssertTrue(eventDTO.visibilityPolicy.contains("participants"))

        let serverMoment = Data(
            #"""
            {"id":"33333333-3333-4333-8333-333333333333","actorId":"22222222-2222-4222-8222-222222222222","socialGraphId":"44444444-4444-4444-8444-444444444444","content":"Sunset walk","audiencePolicy":{"class":"familiar","allowedActorIds":[]},"sourceEventId":null,"createdAt":"2026-12-05T00:01:00.000Z","deletedAt":null}
            """#.utf8,
        )
        let momentDTO = try decoder.decode(RemoteMomentDTO.self, from: serverMoment)
        XCTAssertEqual(momentDTO.audiencePolicy, "familiar")
    }

    func testMomentsContactsAndConversationsMatchFastifyWireShapes() async throws {
        let container = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        let context = ModelContext(container)
        let outbox = OutboxStore(context: context)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ContractParityURLProtocol.self]
        let urlSession = URLSession(configuration: configuration)
        defer { urlSession.invalidateAndCancel() }

        let environment = AppEnvironment(
            apiBaseURL: URL(string: "https://parity.invalid")!,
            realtimeURL: URL(string: "wss://parity.invalid/v1/realtime")!,
            bundleIdentifier: "contract-parity-tests",
            buildNumber: "1",
            enableDiagnostics: false,
            apnsEnvironment: .sandbox,
        )
        let http = HTTPClient(
            environment: environment,
            session: AuthSession(environment: environment, service: "parity.\(UUID().uuidString)"),
            urlSession: urlSession,
        )

        ContractParityURLProtocol.replies["/v1/moments:GET"] = #"""
        {"items":[{"moment":{"id":"m-1","actorId":"a-1","content":"River breeze","mediaAssets":[{"assetId":"asset-1"}],"audiencePolicy":{"class":"public_within_graph","allowedActorIds":[]},"createdAt":"2026-12-05T01:00:00.000Z"},"reactionCount":3,"commentCount":1,"viewerInteractions":[{"id":"i-1","actorId":"a-1","type":"comment","content":"Nice!","createdAt":"2026-12-05T01:02:00.000Z"}]}],"nextCursor":null}
        """#
        ContractParityURLProtocol.replies["/v1/moments:POST"] = #"""
        {"moment":{"id":"m-composed"}}
        """#
        ContractParityURLProtocol.replies["/v1/moments/m-1/interactions:POST"] = #"""
        {"interaction":{"id":"i-created","type":"reaction","content":null},"duplicate":false}
        """#
        ContractParityURLProtocol.replies["/v1/friend-requests:POST"] = #"""
        {"id":"fr-1","deduped":false}
        """#
        ContractParityURLProtocol.replies["/v1/friend-requests/fr-1/decision:POST"] = #"""
        {"id":"fr-1","status":"accepted"}
        """#
        ContractParityURLProtocol.replies["/v1/conversations:POST"] = #"""
        {"id":"conv-group-1"}
        """#
        ContractParityURLProtocol.replies["/v1/invitations/inv-1/decision:POST"] = #"""
        {"id":"inv-1","status":"declined","idempotent":false,"conversationId":"conv-group-1"}
        """#

        let moments = MomentsRepository(http: http, context: context)
        let page = try await moments.list()
        XCTAssertEqual(page.items.count, 1)
        XCTAssertEqual(page.items.first?.audiencePolicy, "public_within_graph")
        XCTAssertEqual(page.items.first?.reactions.first?.count, 3)
        XCTAssertEqual(page.items.first?.comments.first?.content, "Nice!")

        let composedId = try await moments.compose(
            content: "With photo",
            audienceClass: "familiar",
            mediaAssetIds: ["asset-9"],
        )
        XCTAssertEqual(composedId, "m-composed")
        let composeJSON = try XCTUnwrap(ContractParityURLProtocol.capturedBodies["/v1/moments:POST"])
        XCTAssertTrue(composeJSON.contains(#""mediaAssets":[{"assetId":"asset-9"}]"#))

        let interactionId = try await moments.interact(momentId: "m-1", type: "reaction")
        XCTAssertEqual(interactionId, "i-created")
        let interactJSON = try XCTUnwrap(ContractParityURLProtocol.capturedBodies["/v1/moments/m-1/interactions:POST"])
        XCTAssertTrue(interactJSON.contains("clientIdempotencyKey"))

        let contacts = ContactsRepository(http: http, context: context)
        let reqStatus = try await contacts.sendFriendRequest(toActorId: "a-2", note: "Hi")
        XCTAssertEqual(reqStatus, "pending")

        let decidedStatus = try await contacts.decide(requestId: "fr-1", accept: true)
        XCTAssertEqual(decidedStatus, "accepted")
        let frDecideJSON = try XCTUnwrap(ContractParityURLProtocol.capturedBodies["/v1/friend-requests/fr-1/decision:POST"])
        XCTAssertTrue(frDecideJSON.contains(#""decision":"accepted""#))

        let conversations = ConversationRepository(http: http, context: context, outbox: outbox)
        let group = try await conversations.createGroup(
            name: "Study Club",
            purpose: "Weekly reading",
            inviteeActorIds: ["11111111-1111-4111-8111-111111111111"],
        )
        XCTAssertEqual(group.conversationId, "conv-group-1")
        XCTAssertEqual(group.status, "pending")
        let groupJSON = try XCTUnwrap(ContractParityURLProtocol.capturedBodies["/v1/conversations:POST"])
        XCTAssertTrue(groupJSON.contains(#""inviteeActorIds":["11111111-1111-4111-8111-111111111111"]"#))

        let invDecision = try await conversations.decideInvitation(id: "inv-1", accept: false)
        XCTAssertEqual(invDecision, "declined")
        let invDecideJSON = try XCTUnwrap(ContractParityURLProtocol.capturedBodies["/v1/invitations/inv-1/decision:POST"])
        XCTAssertTrue(invDecideJSON.contains(#""decision":"declined""#))
    }
}

private nonisolated final class ContractParityURLProtocol: URLProtocol {
    nonisolated(unsafe) static var replies: [String: String] = [:]
    nonisolated(unsafe) static var capturedBodies: [String: String] = [:]

    nonisolated static func reset() {
        replies = [:]
        capturedBodies = [:]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let method = request.httpMethod ?? "GET"
        let key = "\(path):\(method)"
        if let body = request.httpBody ?? Self.readStream(request.httpBodyStream) {
            Self.capturedBodies[key] = String(decoding: body, as: UTF8.self)
        }
        let payload = Self.replies[key] ?? "{ }"
        let statusCode = method == "POST" && (path == "/v1/moments" || path == "/v1/conversations" || path == "/v1/friend-requests") ? 201 : 200
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"],
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readStream(_ stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
