import Foundation

/// `/v1/onboarding` response payload (server-authoritative state machine).
public nonisolated struct OnboardingStatePayload: Codable, Sendable, Equatable {
    public let state: String
    public let step: Int?
    public let awaitingUser: Bool?
    public let conversationId: String?
    public let facts: [String: String]?

    enum CodingKeys: String, CodingKey {
        case state, step, facts, conversationId
        case awaitingUser = "awaiting_user"
    }

    public init(
        state: String,
        step: Int? = nil,
        awaitingUser: Bool? = nil,
        conversationId: String? = nil,
        facts: [String: String]? = nil,
    ) {
        self.state = state
        self.step = step
        self.awaitingUser = awaitingUser
        self.conversationId = conversationId
        self.facts = facts
    }
}

/// Server-driven onboarding state machine. The UI never decides when
/// onboarding is complete — it follows `/v1/onboarding` state.
public enum OnboardingGate {
    public enum ServerState: Equatable, Sendable {
        case notStarted
        case inProgress(step: Int?, awaitingUser: Bool)
        case complete
        case unknown

        public static func parse(_ raw: String, step: Int?, awaitingUser: Bool?) -> ServerState {
            switch raw {
            case "complete", "completed":
                return .complete
            case "in_progress", "active":
                return .inProgress(step: step, awaitingUser: awaitingUser ?? false)
            case "not_started", "pending":
                return .notStarted
            default:
                return .unknown
            }
        }
    }

    public static func parse(_ payload: OnboardingStatePayload) -> ServerState {
        ServerState.parse(payload.state, step: payload.step, awaitingUser: payload.awaitingUser)
    }

    public static func shouldResumeOnboarding(_ payload: OnboardingStatePayload) -> Bool {
        shouldResumeOnboarding(parse(payload))
    }

    /// Whether the app should re-enter the Mira conversation instead of
    /// going straight to Chats.
    public static func shouldResumeOnboarding(_ state: ServerState) -> Bool {
        switch state {
        case .notStarted, .inProgress, .unknown:
            return true
        case .complete:
            return false
        }
    }

    /// Server-owned onboarding states accepted by `POST /v1/onboarding/advance`.
    public static func advanceTarget(serverValue: String) -> String? {
        switch serverValue {
        case "not_started":
            return "welcome"
        case "welcome", "learn_name", "learn_need", "learn_quiet_hours",
             "learn_social_preference", "learn_open_thread",
             "recommend_characters", "friend_requests", "propose_group",
             "introduce_moments":
            return serverValue
        default:
            return nil
        }
    }
}
