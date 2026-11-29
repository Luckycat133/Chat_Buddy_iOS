import Foundation

/// Audience badge mapping per skill §15: visible audience indicator.
public enum AudienceBadge {
    public static func key(forClass policyClass: String?) -> String {
        switch policyClass {
        case "public_within_graph": return "cloud_moments_audience_public"
        case "restricted": return "cloud_moments_audience_private"
        default: return "cloud_moments_audience_familiar"
        }
    }

    public static func symbol(forClass policyClass: String?) -> String {
        switch policyClass {
        case "public_within_graph": return "globe"
        case "restricted": return "lock"
        default: return "person.2"
        }
    }
}

/// Pending interaction rows for optimistic reaction/comment rendering.
public struct MomentPendingInteraction: Identifiable, Equatable, Sendable {
    public let id: String
    public let momentId: String
    public let type: String
    public let content: String?
    public let state: OutboxState

    public init(id: String, momentId: String, type: String, content: String?, state: OutboxState) {
        self.id = id
        self.momentId = momentId
        self.type = type
        self.content = content
        self.state = state
    }
}
