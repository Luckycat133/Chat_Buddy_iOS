import XCTest
@testable import Chat_Buddy_iOS

final class Round3BehavioralTests: XCTestCase {
    // MARK: - HTTPClient EmptyResponse handling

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
        config.protocolClasses = [StubURLProtocol.self]
        config.httpAdditionalHeaders = [StubURLProtocol.sessionHeader: sessionId]
        let session = URLSession(configuration: config)

        StubURLProtocol.registerHandler(for: sessionId) { request in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(
                url: url,
                statusCode: 204,
                httpVersion: "HTTP/1.1",
                headerFields: ["x-request-id": "req-empty-204"]
            )!
            return (Data(), response)
        }
        defer { StubURLProtocol.unregisterHandler(for: sessionId) }

        let environment = AppEnvironment.resolve()
        let auth = AuthSession(environment: environment)
        let client = HTTPClient(environment: environment, session: auth, urlSession: session)
        let decoded: EmptyResponse = try await client.get(Endpoints.actors, as: EmptyResponse.self)
        XCTAssertEqual(decoded, EmptyResponse())
    }

    func testHTTPClientDecodesEmptyResponseOn200WithEmptyBody() async throws {
        let sessionId = UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        config.httpAdditionalHeaders = [StubURLProtocol.sessionHeader: sessionId]
        let session = URLSession(configuration: config)

        StubURLProtocol.registerHandler(for: sessionId) { request in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["x-request-id": "req-empty-200"]
            )!
            return (Data(), response)
        }
        defer { StubURLProtocol.unregisterHandler(for: sessionId) }

        let environment = AppEnvironment.resolve()
        let auth = AuthSession(environment: environment)
        let client = HTTPClient(environment: environment, session: auth, urlSession: session)
        let decoded: EmptyResponse = try await client.get(Endpoints.actors, as: EmptyResponse.self)
        XCTAssertEqual(decoded, EmptyResponse())
    }

    // MARK: - ToolExecutorService URL/size guards & parsing

    func testToolExecutorServiceEmptyQueryReturnsGuardMessage() async throws {
        let executor = ToolExecutorService()
        let output = try await WebSearchTool().execute(arguments: "   \n  ")
        XCTAssertEqual(output, "No query provided.")
        _ = executor
    }

    func testToolExecutorServiceRejectsOversizedResponse() async throws {
        let sessionId = UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        config.httpAdditionalHeaders = [StubURLProtocol.sessionHeader: sessionId]
        let session = URLSession(configuration: config)

        StubURLProtocol.registerHandler(for: sessionId) { request in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "2097152"]
            )!
            return (Data(repeating: 0x7B, count: 16), response)
        }
        defer { StubURLProtocol.unregisterHandler(for: sessionId) }

        let tool = WebSearchTool(session: session)
        let result = try await tool.execute(arguments: "swift concurrency")
        XCTAssertEqual(result, "Search response exceeded size limit.")
    }

    func testToolExecutorServiceProcessResponseHandlesUnknownTool() async {
        let executor = ToolExecutorService()
        let (cleaned, executions) = await executor.processResponse("Before [TOOL: nonexistent_tool]arg[/TOOL] after")
        XCTAssertEqual(executions.count, 1)
        XCTAssertTrue(executions[0].isError)
        XCTAssertEqual(executions[0].toolName, "nonexistent_tool")
        XCTAssertTrue(cleaned.contains("Unknown tool: nonexistent_tool"))
    }

    // MARK: - LegacyImporter deterministic wrapper parsing

    func testLegacyImporterDeterministicWrapperParsing() throws {
        let suiteName = "test-legacy-wrapper.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        defer { suite.removePersistentDomain(forName: suiteName) }

        let wrapper: [String: Any] = [
            "sessions": [
                ["id": "s1", "messages": [["text": "a"], ["text": "b"]]],
                ["id": "s2", "history": [["text": "c"]]],
            ]
        ]
        suite.set(try JSONSerialization.data(withJSONObject: wrapper), forKey: "chat-buddy:chatSessions")

        let importer = LegacyImporter(defaults: suite)
        let first = importer.snapshot()
        let second = importer.snapshot()

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.conversations, 2)
        XCTAssertEqual(first.messages, 3)
    }

    func testLegacyImporterIgnoresCorruptJSON() {
        let suiteName = "test-legacy-corrupt.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        defer { suite.removePersistentDomain(forName: suiteName) }

        suite.set(Data("not-json".utf8), forKey: "chat-buddy:chatSessions")
        suite.set(Data("{broken".utf8), forKey: "chat-buddy:moments")

        let importer = LegacyImporter(defaults: suite)
        let snap = importer.snapshot()
        XCTAssertEqual(snap.conversations, 0)
        XCTAssertEqual(snap.messages, 0)
        XCTAssertEqual(snap.moments, 0)
        XCTAssertTrue(importer.hasLegacyData)
    }

    // MARK: - CloudAppState lifecycle helpers

    @MainActor
    func testCloudAppStateGenerationAndStageTransitions() throws {
        let container = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        let app = try CloudAppState(container: container)

        XCTAssertTrue(app.isCurrentGeneration(app.sessionGeneration))
        XCTAssertFalse(app.isCurrentGeneration(UUID()))

        app.transition(to: CloudAppState.BootStage.offline)
        XCTAssertEqual(app.stage, CloudAppState.BootStage.offline)

        app.transition(to: CloudAppState.BootStage.ready)
        XCTAssertEqual(app.stage, CloudAppState.BootStage.ready)
    }
}

private final class StubURLProtocol: URLProtocol {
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
