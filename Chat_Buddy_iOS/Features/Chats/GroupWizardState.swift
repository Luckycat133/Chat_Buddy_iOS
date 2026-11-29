import Foundation

/// Six-step group wizard state per skill §13:
/// 1 name/purpose → 2 select actors → 3 review → 4 send proposal →
/// 5 pending decisions → 6 open group.
public struct GroupWizardState: Equatable, Sendable {
    public enum Step: Int, Equatable, Sendable, CaseIterable {
        case name = 1
        case select = 2
        case review = 3
        case send = 4
        case pending = 5
        case open = 6
    }

    public var step: Step
    public var name: String
    public var purpose: String
    public var selectedActorIds: Set<String>
    public var sentConversationId: String?
    public var proposalError: String?

    public init(
        step: Step = .name,
        name: String = "",
        purpose: String = "",
        selectedActorIds: Set<String> = [],
        sentConversationId: String? = nil,
        proposalError: String? = nil,
    ) {
        self.step = step
        self.name = name
        self.purpose = purpose
        self.selectedActorIds = selectedActorIds
        self.sentConversationId = sentConversationId
        self.proposalError = proposalError
    }

    public var canProceedFromName: Bool { true } // name is optional per skill

    public var canSendProposal: Bool {
        !selectedActorIds.isEmpty
    }

    public func next() -> GroupWizardState {
        var copy = self
        switch step {
        case .name: copy.step = .select
        case .select: copy.step = .review
        case .review: copy.step = .send
        case .send, .pending, .open: break
        }
        return copy
    }

    public func back() -> GroupWizardState {
        var copy = self
        switch step {
        case .select: copy.step = .name
        case .review: copy.step = .select
        case .send: copy.step = .review
        case .name, .pending, .open: break
        }
        return copy
    }
}

/// Natural invitation status line — never exposes model decision metadata.
public enum InvitationStatusCopy {
    public static func key(forStatus status: String) -> String {
        switch status {
        case "accepted": return "cloud_group_invite_accepted"
        case "declined": return "cloud_group_invite_declined"
        case "pending", "invited": return "cloud_group_invite_pending"
        case "left": return "cloud_group_invite_left"
        default: return "cloud_group_invite_pending"
        }
    }
}
