import Foundation

/// The five request/relationship surfaces required by skill §12:
/// inbound requests, outbound requests, accepted contacts, declined,
/// blocked. Delete ≠ block ≠ account deletion copy lives in the view;
/// this projection only classifies.
public struct ContactsProjection: Equatable, Sendable {
    public struct Entry: Identifiable, Equatable, Sendable {
        public let id: String
        public let actorId: String
        public let actorName: String
        public let isCharacter: Bool
        public let note: String?
        public let decidedAt: Date?

        public init(
            id: String,
            actorId: String,
            actorName: String,
            isCharacter: Bool,
            note: String?,
            decidedAt: Date?,
        ) {
            self.id = id
            self.actorId = actorId
            self.actorName = actorName
            self.isCharacter = isCharacter
            self.note = note
            self.decidedAt = decidedAt
        }
    }

    public let inbound: [Entry]
    public let outbound: [Entry]
    public let acceptedHumans: [Entry]
    public let acceptedCharacters: [Entry]
    public let declined: [Entry]
    public let blocked: [Entry]
    public let groups: [GroupEntry]

    public struct GroupEntry: Identifiable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let memberCount: Int
        public let status: String

        public init(id: String, name: String, memberCount: Int, status: String) {
            self.id = id
            self.name = name
            self.memberCount = memberCount
            self.status = status
        }
    }

    public init(
        inbound: [Entry],
        outbound: [Entry],
        acceptedHumans: [Entry],
        acceptedCharacters: [Entry],
        declined: [Entry],
        blocked: [Entry],
        groups: [GroupEntry],
    ) {
        self.inbound = inbound
        self.outbound = outbound
        self.acceptedHumans = acceptedHumans
        self.acceptedCharacters = acceptedCharacters
        self.declined = declined
        self.blocked = blocked
        self.groups = groups
    }
}

public enum ContactsClassifier {
    /// Build the five-state projection from cached server rows.
    /// - Parameters:
    ///   - requests: friend requests involving me (either direction).
    ///   - relationships: relationship rows involving me.
    ///   - actors: actor name/type lookups by id.
    ///   - myActorId: the signed-in human's actor id.
    public static func project(
        requests: [CachedFriendRequestSnapshot],
        relationships: [CachedRelationshipSnapshot],
        actors: [String: ActorBrief],
        myActorId: String,
        conversations: [CachedConversationSnapshot],
    ) -> ContactsProjection {
        var inbound: [ContactsProjection.Entry] = []
        var outbound: [ContactsProjection.Entry] = []
        var declined: [ContactsProjection.Entry] = []

        for request in requests {
            // Only requests that involve me belong in Contacts. If the cache
            // ever holds a request between two other actors it must not show
            // up as an inbound/outbound entry of mine.
            guard request.senderActorId == myActorId || request.recipientActorId == myActorId else {
                continue
            }
            let counterpart = request.senderActorId == myActorId
                ? request.recipientActorId
                : request.senderActorId
            let actor = actors[counterpart]
            let entry = ContactsProjection.Entry(
                id: request.id,
                actorId: counterpart,
                actorName: actor?.publicName ?? counterpart,
                isCharacter: actor?.isCharacter ?? false,
                note: request.note,
                decidedAt: request.decidedAt,
            )
            switch request.status {
            case "pending":
                if request.senderActorId == myActorId {
                    outbound.append(entry)
                } else {
                    inbound.append(entry)
                }
            case "declined", "expired":
                declined.append(entry)
            default:
                break
            }
        }

        var acceptedHumans: [ContactsProjection.Entry] = []
        var acceptedCharacters: [ContactsProjection.Entry] = []
        var blocked: [ContactsProjection.Entry] = []
        for relationship in relationships {
            let counterpart = relationship.actorAId == myActorId
                ? relationship.actorBId
                : relationship.actorAId
            let actor = actors[counterpart]
            let entry = ContactsProjection.Entry(
                id: relationship.id,
                actorId: counterpart,
                actorName: actor?.publicName ?? counterpart,
                isCharacter: actor?.isCharacter ?? false,
                note: nil,
                decidedAt: relationship.updatedAt,
            )
            switch relationship.state {
            case "accepted":
                // Role filter after a full `/v1/actors` pull (the server
                // can carry many non-friend human rows): only a known
                // human or character counterpart renders as a friend.
                // Counterparts with no cached role are never displayed.
                switch actor?.isCharacter {
                case .some(true):
                    acceptedCharacters.append(entry)
                case .some(false):
                    acceptedHumans.append(entry)
                case .none:
                    break
                }
            case "blocked":
                // Blocked always stays visible regardless of role: the
                // safety surface must remain actionable.
                blocked.append(entry)
            default:
                break
            }
        }

        let groups = conversations
            .filter { $0.type == "group" && $0.deletedAt == nil }
            .map {
                ContactsProjection.GroupEntry(
                    id: $0.id,
                    name: $0.publicName ?? "",
                    memberCount: $0.memberCount,
                    status: $0.status,
                )
            }
            .sorted { $0.name < $1.name }

        return ContactsProjection(
            inbound: inbound,
            outbound: outbound,
            acceptedHumans: acceptedHumans,
            acceptedCharacters: acceptedCharacters,
            declined: declined,
            blocked: blocked,
            groups: groups,
        )
    }
}

public struct ActorBrief: Equatable, Sendable {
    public let publicName: String
    public let isCharacter: Bool

    public init(publicName: String, isCharacter: Bool) {
        self.publicName = publicName
        self.isCharacter = isCharacter
    }
}

public struct CachedFriendRequestSnapshot: Equatable, Sendable {
    public let id: String
    public let senderActorId: String
    public let recipientActorId: String
    public let status: String
    public let note: String?
    public let decidedAt: Date?

    public init(
        id: String,
        senderActorId: String,
        recipientActorId: String,
        status: String,
        note: String?,
        decidedAt: Date?,
    ) {
        self.id = id
        self.senderActorId = senderActorId
        self.recipientActorId = recipientActorId
        self.status = status
        self.note = note
        self.decidedAt = decidedAt
    }
}

public struct CachedRelationshipSnapshot: Equatable, Sendable {
    public let id: String
    public let actorAId: String
    public let actorBId: String
    public let state: String
    public let updatedAt: Date

    public init(id: String, actorAId: String, actorBId: String, state: String, updatedAt: Date) {
        self.id = id
        self.actorAId = actorAId
        self.actorBId = actorBId
        self.state = state
        self.updatedAt = updatedAt
    }
}

public struct CachedConversationSnapshot: Equatable, Sendable {
    public let id: String
    public let type: String
    public let publicName: String?
    public let status: String
    public let memberCount: Int
    public let deletedAt: Date?

    public init(
        id: String,
        type: String,
        publicName: String?,
        status: String,
        memberCount: Int,
        deletedAt: Date?,
    ) {
        self.id = id
        self.type = type
        self.publicName = publicName
        self.status = status
        self.memberCount = memberCount
        self.deletedAt = deletedAt
    }
}
