import Foundation
import os
import XCTest
@testable import Chat_Buddy_iOS

private nonisolated final class RealtimeStubSocket: RealtimeSocket, @unchecked Sendable {
    struct State {
        var receives = 0
        var cancels = 0
        var receiver: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?
        var pinger: (@Sendable (Error?) -> Void)?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    let holdCancellation: Bool
    init(holdCancellation: Bool = false) { self.holdCancellation = holdCancellation }
    var receiveCount: Int { state.withLock { $0.receives } }
    var cancelCount: Int { state.withLock { $0.cancels } }
    var hasPing: Bool { state.withLock { $0.pinger != nil } }
    func resume() {}
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let receiver = state.withLock { state in
            state.cancels += 1
            if holdCancellation { return nil as CheckedContinuation<URLSessionWebSocketTask.Message, Error>? }
            defer { state.receiver = nil }
            return state.receiver
        }
        receiver?.resume(throwing: URLError(.cancelled))
    }
    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withCheckedThrowingContinuation { continuation in
            state.withLock { state in
                state.receives += 1
                state.receiver = continuation
            }
        }
    }
    func failReceive() {
        let receiver = state.withLock { state in
            defer { state.receiver = nil }
            return state.receiver
        }
        receiver?.resume(throwing: URLError(.networkConnectionLost))
    }
    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        state.withLock { $0.pinger = pongReceiveHandler }
    }
    func failPing() {
        let pinger = state.withLock { state in
            defer { state.pinger = nil }
            return state.pinger
        }
        pinger?(URLError(.networkConnectionLost))
    }
}

private nonisolated final class RealtimeSocketFactory: @unchecked Sendable {
    private let sockets = OSAllocatedUnfairLock(initialState: [RealtimeStubSocket]())
    let holdCancellation: Bool
    init(holdCancellation: Bool = false) { self.holdCancellation = holdCancellation }
    var all: [RealtimeStubSocket] { sockets.withLock { $0 } }
    func make(_ request: URLRequest) -> any RealtimeSocket {
        let socket = RealtimeStubSocket(holdCancellation: holdCancellation)
        sockets.withLock { $0.append(socket) }
        return socket
    }
}

private actor RealtimeSleepGate {
    private var pending: [UUID: (TimeInterval, CheckedContinuation<Void, Error>)] = [:]
    func sleep(_ seconds: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = (seconds, continuation)
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }
    private func cancel(_ id: UUID) { pending.removeValue(forKey: id)?.1.resume(throwing: CancellationError()) }
    func has(_ seconds: TimeInterval) -> Bool { pending.values.contains { $0.0 == seconds } }
    func release(_ seconds: TimeInterval) {
        guard let id = pending.first(where: { $0.value.0 == seconds })?.key else { return }
        pending.removeValue(forKey: id)?.1.resume()
    }
}

private actor RealtimeTokenGate {
    private var waiter: CheckedContinuation<String?, Never>?
    var waiting: Bool { waiter != nil }
    func get() async -> String? { await withCheckedContinuation { waiter = $0 } }
    func release() { waiter?.resume(returning: "fixture-token"); waiter = nil }
}

@MainActor
private func waitForRealtime(_ check: () async -> Bool) async throws {
    for _ in 0..<1000 {
        if await check() { return }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
    throw URLError(.timedOut)
}

nonisolated final class RealtimeClientLifecycleTests: XCTestCase {
    @MainActor
    func testHeartbeatFailureReconnectsAndRepeatedFailuresBackOff() async throws {
            let sockets = RealtimeSocketFactory(), sleeper = RealtimeSleepGate()
            let client = RealtimeClient(environment: .development, accessToken: { "fixture-token" }, makeSocket: sockets.make, sleep: sleeper.sleep, onEvent: { _ in }, onGap: {})
            await client.connect()
            try await waitForRealtime { let sleeping = await sleeper.has(30); return sockets.all.count == 1 && sockets.all[0].receiveCount == 1 && sleeping }
            await sleeper.release(30)
            try await waitForRealtime { sockets.all[0].hasPing }
            sockets.all[0].failPing()
            try await waitForRealtime { await sleeper.has(1) }
            await sleeper.release(1)
            try await waitForRealtime { sockets.all.count == 2 && sockets.all[1].receiveCount == 1 }
            sockets.all[1].failReceive()
            try await waitForRealtime { await sleeper.has(2) }
            await sleeper.release(2)
            try await waitForRealtime { sockets.all.count == 3 && sockets.all[2].receiveCount == 1 }
            await client.pause()
    }

    @MainActor
    func testLateReceiveAndPingDoNotInvalidateResumedSocket() async throws {
            let sockets = RealtimeSocketFactory(holdCancellation: true), sleeper = RealtimeSleepGate()
            let client = RealtimeClient(environment: .development, accessToken: { "fixture-token" }, makeSocket: sockets.make, sleep: sleeper.sleep, onEvent: { _ in }, onGap: {})
            await client.connect()
            try await waitForRealtime { let sleeping = await sleeper.has(30); return sockets.all.count == 1 && sockets.all[0].receiveCount == 1 && sleeping }
            await sleeper.release(30)
            try await waitForRealtime { sockets.all[0].hasPing }
            await client.pause()
            await client.resume()
            try await waitForRealtime { sockets.all.count == 2 && sockets.all[1].receiveCount == 1 }
            sockets.all[0].failReceive(); sockets.all[0].failPing()
            // Ensure both stale continuations have a chance to resume.
            for _ in 0..<50 { await Task.yield() }
            let current = await client.currentState()
            XCTAssertEqual(current, .connected)
            XCTAssertEqual(sockets.all.count, 2)
            XCTAssertEqual(sockets.all[1].cancelCount, 0)
            await client.pause(); sockets.all[1].failReceive()
    }

    @MainActor
    func testDisconnectInvalidatesPendingTokenLookup() async throws {
            let sockets = RealtimeSocketFactory(), sleeper = RealtimeSleepGate(), token = RealtimeTokenGate()
            let client = RealtimeClient(environment: .development, accessToken: token.get, makeSocket: sockets.make, sleep: sleeper.sleep, onEvent: { _ in }, onGap: {})
            let opening = Task { await client.connect() }
            try await waitForRealtime { await token.waiting }
            await client.disconnect(); await token.release(); await opening.value
            XCTAssertTrue(sockets.all.isEmpty)
    }

    @MainActor
    func testMalformedEnvelopeTriggersGapSync() async throws {
        var gapCount = 0
        let client = RealtimeClient(
            environment: .development,
            accessToken: { "fixture-token" },
            makeSocket: { _ in RealtimeStubSocket() },
            sleep: { _ in },
            onEvent: { _ in },
            onGap: { gapCount += 1 },
        )
        await client.handle(data: Data("not-json".utf8))
        XCTAssertEqual(gapCount, 1)
    }
}
