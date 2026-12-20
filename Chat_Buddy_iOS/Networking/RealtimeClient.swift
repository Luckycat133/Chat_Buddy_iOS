import Foundation
import os

// Keep transport and timing injectable so reconnect races can be exercised
// without a server, real credentials, or wall-clock heartbeat delays.
nonisolated protocol RealtimeSocket: AnyObject, Sendable {
    func resume()
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    func receive() async throws -> URLSessionWebSocketTask.Message
    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void)
}

extension URLSessionWebSocketTask: RealtimeSocket {}

/// Authenticated WebSocket client for the cloud realtime channel.
///
/// Per DOMAIN_ARCHITECTURE §12 + skill §"Realtime client":
///   - heartbeat
///   - reconnect with bounded backoff
///   - resume from last event ID
///   - detect event gap → trigger delta sync
///   - deduplicate by event id
///   - expose connection state
///   - pause/reconnect on app lifecycle changes
///   - No event may be applied twice.
public actor RealtimeClient {
    public enum State: String, Sendable, Equatable {
        case idle
        case connecting
        case connected
        case backoff
        case failed
    }

    public struct RealtimeEvent: Sendable, Equatable, Codable {
        public let channel: String
        public let id: String
        public let createdAt: Date
        public let payload: AnyCodableJSON
    }

    private let environment: AppEnvironment
    private let accessToken: @Sendable () async -> String?
    private let makeSocket: @Sendable (URLRequest) -> any RealtimeSocket
    private let invalidateSocketSession: (@Sendable () -> Void)?
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var generation: UInt64 = 0
    private var eventHandler: @Sendable (RealtimeEvent) async -> Void
    private var syncTrigger: @Sendable () async -> Void
    private let logger = CloudLogger.realtime

    /// Bounded dedup + ordering control per §9 — no event is applied twice.
    private var sequencer = RealtimeSequencer()

    private var task: (any RealtimeSocket)?
    private var backoff: TimeInterval = 0.5
    private let maxBackoff: TimeInterval = 30
    private var stateValue: State = .idle
    private var explicitPause: Bool = false
    private var continuation: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    /// Client-initiated heartbeat; detects half-open connections the
    /// receive loop would otherwise sit on forever.
    private var heartbeat: Task<Void, Never>?
    private static let heartbeatInterval: TimeInterval = 30

    public init(
        environment: AppEnvironment,
        session: AuthSession,
        onEvent: @escaping @Sendable (RealtimeEvent) async -> Void,
        onGap: @escaping @Sendable () async -> Void,
    ) {
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = false
        let socketSession = URLSession(configuration: configuration)
        self.init(
            environment: environment,
            accessToken: { await session.currentAccessToken() },
            makeSocket: { socketSession.webSocketTask(with: $0) },
            invalidateSocketSession: { socketSession.invalidateAndCancel() },
            sleep: { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
            onEvent: onEvent,
            onGap: onGap,
        )
    }

    init(
        environment: AppEnvironment,
        accessToken: @escaping @Sendable () async -> String?,
        makeSocket: @escaping @Sendable (URLRequest) -> any RealtimeSocket,
        invalidateSocketSession: (@Sendable () -> Void)? = nil,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void,
        onEvent: @escaping @Sendable (RealtimeEvent) async -> Void,
        onGap: @escaping @Sendable () async -> Void,
    ) {
        self.environment = environment
        self.accessToken = accessToken
        self.makeSocket = makeSocket
        self.invalidateSocketSession = invalidateSocketSession
        self.sleep = sleep
        self.eventHandler = onEvent
        self.syncTrigger = onGap
    }

    /// Replace the event/gap handlers after init. Needed because the
    /// owning app state cannot capture `self` inside its own initializer.
    public func setHandlers(
        onEvent: @escaping @Sendable (RealtimeEvent) async -> Void,
        onGap: @escaping @Sendable () async -> Void,
    ) {
        self.eventHandler = onEvent
        self.syncTrigger = onGap
    }

    public func currentState() async -> State { stateValue }

    /// Open the WebSocket. Caller invokes again on app foreground.
    public func connect() async {
        guard !explicitPause, !Task.isCancelled, task == nil else { return }
        let requestedGeneration = generation
        let token = await accessToken()
        guard generation == requestedGeneration, !explicitPause, !Task.isCancelled, task == nil else { return }
        guard let token else {
            logger.notice("realtime connect skipped: no token")
            stateValue = .idle
            return
        }
        stateValue = .connecting

        var request = URLRequest(url: environment.realtimeURL)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "authorization")
        request.setValue(environment.bundleIdentifier, forHTTPHeaderField: "x-client")
        if let last = sequencer.lastEventId {
            request.setValue(last, forHTTPHeaderField: "last-event-id")
        }
        let socket = makeSocket(request)
        generation &+= 1
        let connectionGeneration = generation
        task = socket
        socket.resume()
        stateValue = .connected
        continuation = Task { [weak self] in
            await self?.receiveLoop(socket: socket, generation: connectionGeneration)
        }
        heartbeat = Task { [weak self] in
            await self?.heartbeatLoop(socket: socket, generation: connectionGeneration)
        }
    }

    /// Pause without disconnecting (e.g., app background).
    public func pause() async {
        explicitPause = true
        closeConnection()
    }

    /// Resume after pause (app foreground).
    public func resume() async {
        explicitPause = false
        await connect()
    }

    /// Hard disconnect, clear state, and tear down any owned socket session.
    public func disconnect() async {
        closeConnection(invalidateSession: true)
    }

    private func closeConnection(invalidateSession: Bool = false) {
        generation &+= 1
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        continuation?.cancel()
        continuation = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        heartbeat?.cancel()
        heartbeat = nil
        if invalidateSession {
            invalidateSocketSession?()
        }
        stateValue = .idle
    }

    /// Mark the last successfully applied event id for resume.
    public func markApplied(eventId: String) {
        sequencer.seed(lastEventId: eventId)
    }

    /// Client-side heartbeat: sendPing on an interval. A failed ping means
    /// the connection is dead; cancel the socket so the receive loop's
    /// error path runs the bounded-backoff reconnect.
    private func isCurrent(_ socket: any RealtimeSocket, generation: UInt64) -> Bool {
        self.generation == generation && task === socket
    }

    private func heartbeatLoop(socket: any RealtimeSocket, generation: UInt64) async {
        while !Task.isCancelled {
            do {
                try await sleep(Self.heartbeatInterval)
                try Task.checkCancellation()
            } catch { return }
            guard isCurrent(socket, generation: generation) else { return }
            let failed = await withCheckedContinuation { continuation in
                socket.sendPing { error in
                    continuation.resume(returning: error != nil)
                }
            }
            guard isCurrent(socket, generation: generation), !Task.isCancelled else { return }
            if failed {
                logger.notice("realtime heartbeat failed; reconnecting")
                // Cancel the socket, not the receiving Task: that Task owns
                // the backoff and reconnect after receive reports the error.
                socket.cancel(with: .goingAway, reason: nil)
                return
            }
        }
    }

    private func receiveLoop(socket: any RealtimeSocket, generation: UInt64) async {
        while !Task.isCancelled {
            do {
                let message = try await socket.receive()
                guard isCurrent(socket, generation: generation), !Task.isCancelled else { return }
                // A successful receive proves this connection is healthy.
                // Creating a WebSocket task alone must not reset backoff.
                backoff = 0.5
                switch message {
                case .data(let data):
                    await handle(data: data)
                case .string(let text):
                    if let data = text.data(using: .utf8) {
                        await handle(data: data)
                    }
                @unknown default:
                    logger.notice("unknown websocket message case")
                }
            } catch {
                guard isCurrent(socket, generation: generation), !Task.isCancelled else { return }
                logger.notice("realtime receive error: \(String(describing: error), privacy: .public)")
                stateValue = .backoff
                task = nil
                socket.cancel(with: .goingAway, reason: nil)
                heartbeat?.cancel()
                heartbeat = nil
                let delay = min(backoff * 2, maxBackoff)
                backoff = max(delay, 0.5)
                reconnectTask?.cancel()
                reconnectTask = Task { [weak self] in
                    do {
                        try await self?.sleep(delay)
                        try Task.checkCancellation()
                    } catch { return }
                    await self?.completeReconnect(expectedGeneration: generation)
                }
                return
            }
        }
    }

    private func completeReconnect(expectedGeneration: UInt64) async {
        reconnectTask = nil
        guard generation == expectedGeneration, !explicitPause, !Task.isCancelled else { return }
        await connect()
    }

    func handle(data: Data) async {
        guard let envelope = try? JSONDecoder.iso8601WithFractional.decode(RealtimeEnvelope.self, from: data) else {
            logger.error("realtime decode failed")
            await syncTrigger()
            return
        }
        switch envelope {
        case .event(let event):
            // Ordered admission: duplicates and stale replays are dropped
            // here so the applier never sees an event twice (§9).
            let verdict = sequencer.admit(event.id)
            guard verdict == .deliver else {
                logger.notice("realtime event dropped: \(verdict == .duplicate ? "duplicate" : "stale", privacy: .public)")
                return
            }
            await eventHandler(event)
        case .gap:
            await syncTrigger()
        case .ping:
            task?.sendPing { _ in }
        }
    }
}

nonisolated private enum RealtimeEnvelope: Decodable {
    case event(RealtimeClient.RealtimeEvent)
    case gap
    case ping

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "gap":
            self = .gap
        case "ping":
            self = .ping
        default:
            let event = try RealtimeClient.RealtimeEvent(
                channel: container.decode(String.self, forKey: .channel),
                id: container.decode(String.self, forKey: .id),
                createdAt: container.decode(Date.self, forKey: .createdAt),
                payload: container.decode(AnyCodableJSON.self, forKey: .payload),
            )
            self = .event(event)
        }
    }

    private enum CodingKeys: String, CodingKey { case type, channel, id, createdAt, payload }
}

/// JSON value wrapper used by realtime payloads. The server publishes
/// opaque JSON; the iOS client does not attempt to decode the contents
/// unless a dedicated repository handles that channel.
///
/// Concurrency invariant: `AnyCodableJSON` is immutable (`let raw: String`) and
/// `nonisolated Sendable`. Encoding instantiates a fresh `JSONDecoder` per call
/// rather than sharing a static `JSONDecoder` across actor/task boundaries.
public nonisolated struct AnyCodableJSON: Codable, Sendable, Equatable {
    public let raw: String

    public init(from decoder: Decoder) throws {
        self.raw = try AnyJSON(from: decoder).canonicalJSONString()
    }

    public func encode(to encoder: Encoder) throws {
        let decoder = JSONDecoder()
        try decoder.decode(AnyJSON.self, from: Data(raw.utf8))
            .encode(to: encoder)
    }
}

extension JSONDecoder {
    nonisolated fileprivate static let iso8601WithFractional: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601WithFractional
        return d
    }()
}
