import XCTest
@testable import Chat_Buddy_iOS

final class CloudClientTests: XCTestCase {
    func testAPIErrorCodeMapsUnknownServerCodeToOther() {
        XCTAssertEqual(APIErrorCode(rawValue: "NEW_CODE_FROM_SERVER"), .other)
        XCTAssertEqual(APIErrorCode(rawValue: "UNAUTHORIZED"), .unauthorized)
        XCTAssertEqual(APIErrorCode(rawValue: "MODEL_FAILURE"), .modelFailure)
    }

    func testAPIErrorConflictAndAuthFlags() {
        let conflict = APIError(code: .conflict, message: "x", status: 409, requestId: nil, details: nil)
        XCTAssertTrue(conflict.isConflict)
        XCTAssertFalse(conflict.isAuthFailure)

        let unauthorized = APIError(code: .unauthorized, message: "x", status: 401, requestId: nil, details: nil)
        XCTAssertTrue(unauthorized.isAuthFailure)
        XCTAssertFalse(unauthorized.isRetryable)
    }

    func testAPIErrorRetryableForModelAndInternalFailures() {
        let internal_ = APIError(code: .internal_, message: "x", status: 500, requestId: nil, details: nil)
        XCTAssertTrue(internal_.isRetryable)
        let validation = APIError(code: .validationFailed, message: "x", status: 422, requestId: nil, details: nil)
        XCTAssertFalse(validation.isRetryable)
    }

    func testEndpointsConstructStablePaths() {
        XCTAssertEqual(Endpoints.devSignIn(displayName: "Mia").path, "/v1/auth/dev-signin")
        XCTAssertEqual(Endpoints.actors.path, "/v1/actors")
        XCTAssertEqual(Endpoints.actor(id: "abc").path, "/v1/actors/abc")
        XCTAssertEqual(Endpoints.messages(conversationId: "c1", cursor: 5, limit: 50).path, "/v1/conversations/c1/messages")
        XCTAssertEqual(
            Endpoints.messages(conversationId: "c1", cursor: nil, limit: 25).path,
            "/v1/conversations/c1/messages",
        )
        XCTAssertEqual(Endpoints.friendRequestDecision(id: "r1").path, "/v1/friend-requests/r1/decision")
        XCTAssertEqual(Endpoints.invitationDecision(id: "i1").path, "/v1/invitations/i1/decision")
        XCTAssertEqual(Endpoints.accountExport.path, "/v1/account/export")
        XCTAssertTrue(Endpoints.sendMessage(conversationId: "c1", idempotencyKey: "k").requiresAuth)
    }

    func testAppEnvironmentResolvesDefaults() {
        let env = AppEnvironment.resolve()
        XCTAssertFalse(env.apiBaseURL.absoluteString.isEmpty)
        XCTAssertFalse(env.realtimeURL.absoluteString.isEmpty)
    }

    func testEmptyResponseEquatableAndSendable() {
        let first = EmptyResponse()
        let second = EmptyResponse()
        XCTAssertEqual(first, second)
        let sendable: any Sendable = first
        XCTAssertTrue(sendable is EmptyResponse)
    }

    func testHTTPClientDecodesEmptyResponseOn204AndEmptyBody() async throws {
        let sessionId = UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ClientStubURLProtocol.self]
        config.httpAdditionalHeaders = [ClientStubURLProtocol.sessionHeader: sessionId]
        let session = URLSession(configuration: config)

        ClientStubURLProtocol.registerHandler(for: sessionId) { request in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(
                url: url,
                statusCode: 204,
                httpVersion: "HTTP/1.1",
                headerFields: ["x-request-id": "req-empty-204"]
            )!
            return (Data(), response)
        }
        defer { ClientStubURLProtocol.unregisterHandler(for: sessionId) }

        let environment = AppEnvironment.resolve()
        let auth = AuthSession(environment: environment)
        let client = HTTPClient(environment: environment, session: auth, urlSession: session)
        let decoded: EmptyResponse = try await client.get(Endpoints.actors, as: EmptyResponse.self)
        XCTAssertEqual(decoded, EmptyResponse())
    }

    func testHTTPClientDecodesEmptyResponseOn200WithEmptyBody() async throws {
        let sessionId = UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ClientStubURLProtocol.self]
        config.httpAdditionalHeaders = [ClientStubURLProtocol.sessionHeader: sessionId]
        let session = URLSession(configuration: config)

        ClientStubURLProtocol.registerHandler(for: sessionId) { request in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["x-request-id": "req-empty-200"]
            )!
            return (Data(), response)
        }
        defer { ClientStubURLProtocol.unregisterHandler(for: sessionId) }

        let environment = AppEnvironment.resolve()
        let auth = AuthSession(environment: environment)
        let client = HTTPClient(environment: environment, session: auth, urlSession: session)
        let decoded: EmptyResponse = try await client.get(Endpoints.actors, as: EmptyResponse.self)
        XCTAssertEqual(decoded, EmptyResponse())
    }
}

private final class ClientStubURLProtocol: URLProtocol {
    static let sessionHeader = "X-Stub-Session-ID"

    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var handlers: [String: (URLRequest) throws -> (Data, URLResponse)] = [:]
    }

    private static let registry = Registry()

    static func registerHandler(
        for sessionId: String,
        handler: @escaping (URLRequest) throws -> (Data, URLResponse)
    ) {
        registry.lock.lock()
        defer { registry.lock.unlock() }
        registry.handlers[sessionId] = handler
    }

    static func unregisterHandler(for sessionId: String) {
        registry.lock.lock()
        defer { registry.lock.unlock() }
        registry.handlers.removeValue(forKey: sessionId)
    }

    private static func lookupHandler(for request: URLRequest) -> ((URLRequest) throws -> (Data, URLResponse))? {
        guard let sessionId = request.value(forHTTPHeaderField: sessionHeader) else { return nil }
        registry.lock.lock()
        defer { registry.lock.unlock() }
        return registry.handlers[sessionId]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.lookupHandler(for: request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (data, response) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}