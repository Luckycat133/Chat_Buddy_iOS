import Foundation
import SwiftData
import Testing
@testable import Chat_Buddy_iOS

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static var handlers: [String: Handler] = [:]
    private static var requestCounts: [String: Int] = [:]

    static func register(host: String, handler: @escaping Handler) {
        lock.lock()
        defer { lock.unlock() }
        handlers[host] = handler
        requestCounts[host] = 0
    }

    static func unregister(host: String) {
        lock.lock()
        defer { lock.unlock() }
        handlers.removeValue(forKey: host)
        requestCounts.removeValue(forKey: host)
    }

    static func count(for host: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return requestCounts[host, default: 0]
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        lock.lock()
        defer { lock.unlock() }
        return handlers[host] != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let handler: Handler?
        Self.lock.lock()
        handler = Self.handlers[host]
        if handler != nil {
            Self.requestCounts[host, default: 0] += 1
        }
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class StubRealtimeSocket: RealtimeSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var cancelCount = 0

    func resume() {}

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        cancelCount += 1
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await Task.sleep(nanoseconds: 5_000_000_000)
        return .string("{}")
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        pongReceiveHandler(nil)
    }

    var currentCancelCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cancelCount
    }
}

@Suite("Sync & App Lifecycle Hardening")
@MainActor
struct SyncLifecycleHardeningTests {
    private func makeStubURLSession(host: String, handler: @escaping StubURLProtocol.Handler) -> URLSession {
        StubURLProtocol.register(host: host, handler: handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    @Test("Push route maps chat, proactive, moment, and contact routes")
    func pushRouteParsing() {
        let chat = PushRoute(info: ["route": "chat", "conversationId": "conv-1"])
        #expect(chat == .chat(conversationId: "conv-1"))

        let proactive = PushRoute(info: [
            "route": "proactive",
            "conversationId": "conv-2",
            "messageId": "msg-9",
        ])
        #expect(proactive == .proactiveMessage(conversationId: "conv-2", messageId: "msg-9"))

        let moment = PushRoute(info: ["route": "moment", "momentId": "mom-4"])
        #expect(moment == .moment(momentId: "mom-4"))

        let request = PushRoute(info: ["route": "friend_request", "requestId": "req-1"])
        #expect(request == .friendRequest(requestId: "req-1"))
    }

    @Test("SyncCoordinator maxPages guard rejects zero")
    func syncCoordinatorZeroMaxPages() async throws {
        let env = AppEnvironment.resolve()
        let auth = AuthSession(environment: env)
        let container = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        let context = ModelContext(container)
        let http = HTTPClient(environment: env, session: auth)
        let coordinator = SyncCoordinator(
            http: http,
            context: context,
            cursorStore: SyncCursorStore(context: context),
            outbox: OutboxStore(context: context),
            flushOutbox: {},
        )
        do {
            try await coordinator.runSync(accountId: "acc-1", maxPages: 0)
            Issue.record("Expected runSync with maxPages 0 to throw")
        } catch {
            #expect(error is URLError)
        }
    }

    @Test("A stale account cannot sync through a switched or signed-out client",
          arguments: [true, false])
    func rejectsStaleSyncAccount(signedIn: Bool) async throws {
        let host = signedIn ? "sync-switch.example.test" : "sync-signed-out.example.test"
        defer { StubURLProtocol.unregister(host: host) }
        let session = makeStubURLSession(host: host) { _ in throw URLError(.badURL) }
        let env = AppEnvironment(
            apiBaseURL: URL(string: "https://\(host)")!,
            realtimeURL: URL(string: "wss://\(host)/v1/realtime")!,
            bundleIdentifier: "com.chatbuddy.ios.tests",
            buildNumber: "1", enableDiagnostics: false, apnsEnvironment: .sandbox,
        )
        let lifetime = CloudAccountLifetime()
        let http = HTTPClient(
            environment: env, session: AuthSession(environment: env),
            urlSession: session, lifetime: lifetime,
            accountId: signedIn ? "new" : nil, ownsURLSession: true,
        )
        let container = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        let context = ModelContext(container)
        let store = SyncCursorStore(context: context)
        try store.commitCursor(accountId: "old", cursor: "old-page")
        let coordinator = SyncCoordinator(
            http: http, context: context, cursorStore: store,
            outbox: OutboxStore(context: context),
            flushOutbox: { Issue.record("Stale sync must not flush the outbox") },
            lifetime: lifetime,
        )
        #expect(http.permitsSync(for: "new") == signedIn)
        do {
            try await coordinator.initialSync(accountId: "old")
            Issue.record("Stale sync must be cancelled")
        } catch is CancellationError {}
        #expect(StubURLProtocol.count(for: host) == 0)
        #expect(try store.readChecked(accountId: "old") == "old-page")
        #expect(try store.readChecked(accountId: "new") == nil)
    }

    @Test("Concurrent SyncCoordinator.runSync calls coalesce safely without racing page writes")
    func concurrentRunSyncCoalesces() async throws {
        let host = "sync-coalesce.example.test"
        defer { StubURLProtocol.unregister(host: host) }

        let gate = DispatchSemaphore(value: 0)
        let firstRequestStarted = DispatchSemaphore(value: 0)
        let counterLock = NSLock()
        var requestNumber = 0

        let session = makeStubURLSession(host: host) { request in
            counterLock.lock()
            requestNumber += 1
            let current = requestNumber
            counterLock.unlock()

            if current == 1 {
                firstRequestStarted.signal()
                _ = gate.wait(timeout: .now() + 2)
            }

            let url = request.url!
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let body = "{\"cursor\":\"cur-\(current)\",\"upserts\":[],\"tombstones\":[],\"serverTime\":\"2026-12-20T00:00:00.000Z\",\"hasMore\":false}".data(using: .utf8)!
            return (response, body)
        }

        let env = AppEnvironment(
            apiBaseURL: URL(string: "https://\(host)")!,
            realtimeURL: URL(string: "wss://\(host)/v1/realtime")!,
            bundleIdentifier: "com.chatbuddy.ios.tests",
            buildNumber: "1",
            enableDiagnostics: false,
            apnsEnvironment: .sandbox,
        )
        let auth = AuthSession(environment: env)
        let container = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        let context = ModelContext(container)
        let http = HTTPClient(
            environment: env,
            session: auth,
            urlSession: session,
            lifetime: nil,
            accountId: nil,
            ownsURLSession: true,
        )
        let cursorStore = SyncCursorStore(context: context)
        let coordinator = SyncCoordinator(
            http: http,
            context: context,
            cursorStore: cursorStore,
            outbox: OutboxStore(context: context),
            flushOutbox: {},
        )

        async let firstSync: Void = coordinator.runSync(accountId: "acc-coalesce")
        // Cursor reads need MainActor. Never block it waiting for the first request.
        let started = await Task.detached {
            firstRequestStarted.wait(timeout: .now() + 3) == .success
        }.value
        try #require(started)
        defer { gate.signal() }
        do {
            try await coordinator.runSync(accountId: "acc-other")
            Issue.record("A different account must not join the active flight")
        } catch is CancellationError {}
        #expect(StubURLProtocol.count(for: host) == 1)
        #expect(try cursorStore.readChecked(accountId: "acc-other") == nil)

        let secondTask = Task {
            try await coordinator.runSync(accountId: "acc-coalesce")
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        gate.signal()

        try await firstSync
        try await secondTask.value

        #expect(StubURLProtocol.count(for: host) == 2)
        #expect(cursorStore.readCursor(accountId: "acc-coalesce") == "cur-2")
    }

    private func makePaginationFixture(
        host: String, responses: [String?: Data],
    ) throws -> (SyncCoordinator, ModelContainer, ModelContext) {
        let session = makeStubURLSession(host: host) { request in
            guard let url = request.url, url.path == "/v1/sync",
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw URLError(.badURL)
            }
            let cursor = components.queryItems?.first { $0.name == "cursor" }?.value
            guard let body = responses[cursor] else { throw URLError(.cannotParseResponse) }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                body,
            )
        }
        let env = AppEnvironment(
            apiBaseURL: URL(string: "https://\(host)")!,
            realtimeURL: URL(string: "wss://\(host)/v1/realtime")!,
            bundleIdentifier: "com.chatbuddy.ios.tests",
            buildNumber: "1",
            enableDiagnostics: false,
            apnsEnvironment: .sandbox,
        )
        let auth = AuthSession(environment: env)
        let container = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        let context = ModelContext(container)
        let http = HTTPClient(environment: env, session: auth, urlSession: session)
        let cursorStore = SyncCursorStore(context: context)
        let coordinator = SyncCoordinator(
            http: http,
            context: context,
            cursorStore: cursorStore,
            outbox: OutboxStore(context: context),
            flushOutbox: {},
        )

        return (coordinator, container, context)
    }

    @Test("Sync forwards old and microsecond cursors unchanged across empty and populated pages")
    func syncForwardsServerCursorTokens() async throws {
        let host = "sync-opaque-cursor.example.test"
        defer { StubURLProtocol.unregister(host: host) }

        let initial = WebSyncCursorFixtures.initial
        let milliseconds = WebSyncCursorFixtures.milliseconds
        let microseconds1 = WebSyncCursorFixtures.microseconds1
        let microseconds2 = WebSyncCursorFixtures.microseconds2
        let event1 = "11111111-1111-4111-8111-111111111111"
        let event2 = "22222222-2222-4222-8222-222222222222"
        let event3 = "33333333-3333-4333-8333-333333333333"
        let responses: [String?: Data] = [
            nil: try WebSyncCursorFixtures.envelope(cursor: initial),
            initial: try WebSyncCursorFixtures.envelope(cursor: milliseconds, eventId: event1, hasMore: true),
            milliseconds: try WebSyncCursorFixtures.envelope(cursor: microseconds1, eventId: event2, hasMore: true),
            microseconds1: try WebSyncCursorFixtures.envelope(cursor: microseconds2, eventId: event3),
            microseconds2: try WebSyncCursorFixtures.envelope(cursor: microseconds2),
        ]
        let (coordinator, container, context) = try makePaginationFixture(host: host, responses: responses)
        let accountId = "opaque-cursor-account"
        let cursorStore = SyncCursorStore(context: context)

        try await coordinator.runSync(accountId: accountId, maxPages: 5)
        #expect(StubURLProtocol.count(for: host) == 1)
        #expect(cursorStore.readCursor(accountId: accountId) == initial)

        try await coordinator.runSync(accountId: accountId, maxPages: 5)
        #expect(StubURLProtocol.count(for: host) == 4)
        #expect(cursorStore.readCursor(accountId: accountId) == microseconds2)
        #expect(SyncCursorStore(context: ModelContext(container)).readCursor(accountId: accountId) == microseconds2)
        // All three payloads have identical millisecond Date values. Distinct
        // event IDs must survive; the precise server cursor drives pagination.
        let events = try context.fetch(FetchDescriptor<CachedWorldEvent>())
        #expect(Set(events.map(\.id)) == Set([event1, event2, event3]))

        try await coordinator.runSync(accountId: accountId, maxPages: 5)
        #expect(StubURLProtocol.count(for: host) == 5)
        #expect(cursorStore.readCursor(accountId: accountId) == microseconds2)
        #expect(try context.fetch(FetchDescriptor<CachedWorldEvent>()).count == 3)
    }

    @Test("Failed cursor save stops pagination and preserves the last committed token", arguments: [true, false])
    func cursorCommitFailure(existing: Bool) async throws {
        let host = existing ? "cursor-update.example.test" : "cursor-insert.example.test"
        defer { StubURLProtocol.unregister(host: host) }
        let body = try WebSyncCursorFixtures.envelope(
            cursor: WebSyncCursorFixtures.microseconds1, hasMore: true,
        )
        let session = makeStubURLSession(host: host) { request in
            guard let url = request.url else { throw URLError(.badURL) }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let env = AppEnvironment(
            apiBaseURL: URL(string: "https://\(host)")!,
            realtimeURL: URL(string: "wss://\(host)/v1/realtime")!,
            bundleIdentifier: "com.chatbuddy.ios.tests",
            buildNumber: "1",
            enableDiagnostics: false,
            apnsEnvironment: .sandbox,
        )
        let container = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        let context = ModelContext(container)
        let original = existing ? WebSyncCursorFixtures.milliseconds : nil
        if let original {
            try SyncCursorStore(context: context).commitCursor(accountId: host, cursor: original)
        }
        let store = SyncCursorStore(context: context) { _ in throw URLError(.cannotWriteToFile) }
        let coordinator = SyncCoordinator(
            http: HTTPClient(environment: env, session: AuthSession(environment: env), urlSession: session),
            context: context,
            cursorStore: store,
            outbox: OutboxStore(context: context),
            flushOutbox: {},
        )
        do {
            try await coordinator.runSync(accountId: host, maxPages: 3)
            Issue.record("A failed cursor commit must stop the sync pass")
        } catch let error as URLError {
            #expect(error.code == .cannotWriteToFile)
        }
        #expect(StubURLProtocol.count(for: host) == 1)
        #expect(try store.readChecked(accountId: host) == original)
        try context.save()
        let fresh = SyncCursorStore(context: ModelContext(container))
        #expect(try fresh.readChecked(accountId: host) == original)
    }

    @Test("Reject a stalled or regressive page before applying it", arguments: [true, false])
    func rejectCursorCycle(stalled: Bool) async throws {
        let host = stalled ? "sync-stall.example.test" : "sync-cycle.example.test"
        defer { StubURLProtocol.unregister(host: host) }
        let first = WebSyncCursorFixtures.initial
        let second = WebSyncCursorFixtures.milliseconds
        let responses: [String?: Data] = [
            nil: try WebSyncCursorFixtures.envelope(cursor: first, hasMore: true),
            first: try WebSyncCursorFixtures.envelope(cursor: second, hasMore: true),
            second: try WebSyncCursorFixtures.envelope(
                cursor: stalled ? second : first,
                eventId: "44444444-4444-4444-8444-444444444444",
                hasMore: stalled,
            ),
        ]
        let (coordinator, container, _) = try makePaginationFixture(host: host, responses: responses)
        let accountId = "opaque-cursor-account"

        do {
            try await coordinator.runSync(accountId: accountId, maxPages: 5)
            Issue.record("Invalid sync page accepted")
        } catch let error as URLError {
            #expect(error.code == .cannotParseResponse)
        }
        #expect(StubURLProtocol.count(for: host) == 3)
        let fresh = ModelContext(container)
        #expect(SyncCursorStore(context: fresh).readCursor(accountId: accountId) == second)
        #expect(try fresh.fetch(FetchDescriptor<CachedWorldEvent>()).isEmpty)
    }

    @Test("HTTPClient rejects invalid scheme/host URLs and bounds oversized error bodies")
    func httpClientInvalidURLAndOversizedErrorBody() async throws {
        let env = AppEnvironment(
            apiBaseURL: URL(string: "file:///tmp/local")!,
            realtimeURL: URL(string: "wss://example.test/v1/realtime")!,
            bundleIdentifier: "com.chatbuddy.ios.tests",
            buildNumber: "1",
            enableDiagnostics: false,
            apnsEnvironment: .sandbox,
        )
        let auth = AuthSession(environment: env)
        let invalidClient = HTTPClient(environment: env, session: auth)

        do {
            let _: SyncCoordinator.ServerEnvelope = try await invalidClient.get(Endpoints.sync(cursor: nil))
            Issue.record("Expected invalid base URL without host to fail")
        } catch let error as APIError {
            #expect(error.status == 500)
        }

        let host = "oversized-error.example.test"
        defer { StubURLProtocol.unregister(host: host) }

        let session = makeStubURLSession(host: host) { request in
            let url = request.url!
            let response = HTTPURLResponse(
                url: url,
                statusCode: 502,
                httpVersion: nil,
                headerFields: ["x-request-id": "req-oversized"],
            )!
            let oversizedPayload = Data(repeating: 0x41, count: 128 * 1024)
            return (response, oversizedPayload)
        }

        let validEnv = AppEnvironment(
            apiBaseURL: URL(string: "https://\(host)")!,
            realtimeURL: URL(string: "wss://\(host)/v1/realtime")!,
            bundleIdentifier: "com.chatbuddy.ios.tests",
            buildNumber: "1",
            enableDiagnostics: false,
            apnsEnvironment: .sandbox,
        )
        let client = HTTPClient(
            environment: validEnv,
            session: AuthSession(environment: validEnv),
            urlSession: session,
            lifetime: nil,
            accountId: nil,
            ownsURLSession: true,
        )

        do {
            let _: SyncCoordinator.ServerEnvelope = try await client.get(Endpoints.sync(cursor: nil))
            Issue.record("Expected 502 oversized error response to throw APIError")
        } catch let error as APIError {
            #expect(error.status == 502)
            #expect(error.requestId == "req-oversized")
        }
    }

    @Test("PushRoute preserves destination identifiers and RealtimeClient.disconnect is idempotent")
    func pushRouteIdentifiersAndIdempotentDisconnect() async {
        let chatRoute = PushRoute(info: ["route": "chat", "conversationId": "conv-42"])
        if case .chat(let conversationId) = chatRoute {
            #expect(conversationId == "conv-42")
        } else {
            Issue.record("Expected chat route")
        }

        let momentRoute = PushRoute(info: ["route": "moment", "momentId": "mom-84"])
        if case .moment(let momentId) = momentRoute {
            #expect(momentId == "mom-84")
        } else {
            Issue.record("Expected moment route")
        }

        let env = AppEnvironment.development
        let socket = StubRealtimeSocket()
        let client = RealtimeClient(
            environment: env,
            accessToken: { "tok-1" },
            makeSocket: { _ in socket },
            sleep: { _ in try await Task.sleep(nanoseconds: 5_000_000_000) },
            onEvent: { _ in },
            onGap: {},
        )

        await client.connect()
        let connectedState = await client.currentState()
        #expect(connectedState == .connected)

        await client.disconnect()
        await client.disconnect()
        let disconnectedState = await client.currentState()
        #expect(disconnectedState == .idle)
        #expect(socket.currentCancelCount == 1)
    }

    @Test("EventApplier skips unknown tables and rejects malformed upsert payloads")
    func eventApplierUnknownTablesAndMalformedPayloads() throws {
        let container = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        let context = ModelContext(container)

        let unknownPayloadData = try JSONEncoder().encode(["hello": "world"])
        let unknownEnvelope = SyncCoordinator.ServerEnvelope(
            cursor: "cur-unknown",
            upserts: [
                SyncUpsert(
                    table: "future_sync_table",
                    id: "row-1",
                    payload: ServerPayload(data: unknownPayloadData),
                ),
            ],
            tombstones: [],
            serverTime: Date(timeIntervalSince1970: 1_700_000_000),
            hasMore: false,
        )
        let result = try EventApplier.apply(envelope: unknownEnvelope, in: context)
        #expect(result.skippedTables == ["future_sync_table"])
        #expect(result.reconciledIdempotencyKeys.isEmpty)

        let malformedPayloadData = try JSONEncoder().encode(["unexpected": 123])
        let malformedEnvelope = SyncCoordinator.ServerEnvelope(
            cursor: "cur-bad",
            upserts: [
                SyncUpsert(
                    table: SyncTable.messages.rawValue,
                    id: "msg-bad",
                    payload: ServerPayload(data: malformedPayloadData),
                ),
            ],
            tombstones: [],
            serverTime: Date(timeIntervalSince1970: 1_700_000_000),
            hasMore: false,
        )
        #expect(throws: (any Error).self) {
            try EventApplier.apply(envelope: malformedEnvelope, in: context)
        }
    }

    @Test("ArchiveReadbackStore retains, verifies, and rejects corrupted readback rows")
    func archiveReadbackStoreLifecycleAndCorruption() throws {
        let container = try ModelContainerFactory.makeInMemory(schema: ModelContainerFactory.schema)
        let context = ModelContext(container)
        let store = ArchiveReadbackStore(context: context)

        let conversationId = UUID().uuidString
        let zeroGroup = PortableBackupMergeService.Counts.Group(insert: 0, skip: 0, conflict: 0)
        let receipt = PortableBackupMergeService.Receipt(
            archiveSha256: String(repeating: "a", count: 64),
            counts: PortableBackupMergeService.Counts(
                conversations: zeroGroup,
                messages: zeroGroup,
                attachments: zeroGroup,
            ),
            affectedConversationIds: [conversationId],
            affectedConversationStarts: [conversationId: 10],
            restoredConversationIds: nil,
            restoredAt: nil,
        )
        try store.retain(receipt)

        let pending = try store.loadPending()
        #expect(pending.count == 1)
        #expect(pending.first?.conversationId == conversationId)
        #expect(pending.first?.start == 10)

        if let window = pending.first {
            let row = try store.verifyUnchanged(window)
            #expect(row.key == ArchiveReadbackStore.keyPrefix + conversationId)

            row.value = "{not-valid-json"
            try context.save()
            #expect(throws: (any Error).self) {
                _ = try store.loadPending()
            }
        }
    }
}
