import Foundation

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

    /// Whether the app should re-enter the Mira conversation instead of
    /// going straight to Chats. This is the "forkable breakpoint" resume:
    /// leaving mid-onboarding keeps server state, and the next launch
    /// resumes the same conversation.
    public static func shouldResumeOnboarding(_ state: ServerState) -> Bool {
        switch state {
        case .notStarted, .inProgress, .unknown:
            return true
        case .complete:
            return false
        }
    }

    /// Server-owned onboarding states accepted by
    /// `POST /v1/onboarding/advance`. `complete` must never be posted by
    /// the client; unknown future states are left for a newer client.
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
