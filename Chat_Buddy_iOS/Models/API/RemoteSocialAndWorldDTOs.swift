import Foundation

// MARK: - Moments, social graph, memory & world-event DTOs
//
// Split from `RemoteDTOs.swift` so core messaging/auth contracts stay isolated
// from social graph, feed interactions, memories, and world-event projections.

public nonisolated struct RemoteMomentDTO: Codable, Sendable, Equatable {
    public let id: String
    public let actorId: String
    public let socialGraphId: String
    public let content: String
    public let audiencePolicy: String
    public let sourceEventId: String?
    public let createdAt: Date
    public let deletedAt: Date?

    public init(
        id: String,
        actorId: String,
        socialGraphId: String,
        content: String,
        audiencePolicy: String,
        sourceEventId: String?,
        createdAt: Date,
        deletedAt: Date?,
    ) {
        self.id = id
        self.actorId = actorId
        self.socialGraphId = socialGraphId
        self.content = content
        self.audiencePolicy = audiencePolicy
        self.sourceEventId = sourceEventId
        self.createdAt = createdAt
        self.deletedAt = deletedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, actorId, socialGraphId, content, audiencePolicy, sourceEventId, createdAt, deletedAt
    }

    /// Server stores `audiencePolicy` as `{ class, allowedActorIds }` JSONB while
    /// legacy cache fixtures pass a string directly; normalize object `class` first.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        actorId = try container.decode(String.self, forKey: .actorId)
        socialGraphId = try container.decodeIfPresent(String.self, forKey: .socialGraphId) ?? ""
        content = try container.decode(String.self, forKey: .content)
        let rawPolicy = try container.decode(AnyJSON.self, forKey: .audiencePolicy)
        if case .object(let dict) = rawPolicy, case .string(let cls)? = dict["class"] {
            audiencePolicy = cls
        } else {
            audiencePolicy = try rawPolicy.canonicalStringOrJSON()
        }
        sourceEventId = try container.decodeIfPresent(String.self, forKey: .sourceEventId)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        deletedAt = try container.decodeIfPresent(Date.self, forKey: .deletedAt)
    }
}

public nonisolated struct RemoteMomentInteractionDTO: Codable, Sendable, Equatable {
    public let id: String
    public let momentId: String
    public let actorId: String
    public let type: String
    public let content: String?
    public let parentInteractionId: String?
    public let createdAt: Date

    public init(
        id: String,
        momentId: String,
        actorId: String,
        type: String,
        content: String?,
        parentInteractionId: String?,
        createdAt: Date,
    ) {
        self.id = id
        self.momentId = momentId
        self.actorId = actorId
        self.type = type
        self.content = content
        self.parentInteractionId = parentInteractionId
        self.createdAt = createdAt
    }
}

public nonisolated struct RemoteFriendRequestDTO: Codable, Sendable, Equatable {
    public let id: String
    public let senderActorId: String
    public let recipientActorId: String
    public let status: String
    public let note: String?
    public let createdAt: Date

    public init(
        id: String,
        senderActorId: String,
        recipientActorId: String,
        status: String,
        note: String?,
        createdAt: Date,
    ) {
        self.id = id
        self.senderActorId = senderActorId
        self.recipientActorId = recipientActorId
        self.status = status
        self.note = note
        self.createdAt = createdAt
    }
}

public nonisolated struct RemoteRelationshipDTO: Codable, Sendable, Equatable {
    public let id: String
    public let actorAId: String
    public let actorBId: String
    public let state: String
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: String,
        actorAId: String,
        actorBId: String,
        state: String,
        createdAt: Date,
        updatedAt: Date,
    ) {
        self.id = id
        self.actorAId = actorAId
        self.actorBId = actorBId
        self.state = state
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Contract `social.ts` GroupInvitation row.
public nonisolated struct RemoteGroupInvitationDTO: Codable, Sendable, Equatable {
    public let id: String
    public let conversationId: String
    public let inviterActorId: String
    public let inviteeActorId: String
    public let purpose: String?
    public let status: String
    public let createdAt: Date
    public let decidedAt: Date?

    public init(
        id: String,
        conversationId: String,
        inviterActorId: String,
        inviteeActorId: String,
        purpose: String?,
        status: String,
        createdAt: Date,
        decidedAt: Date?,
    ) {
        self.id = id
        self.conversationId = conversationId
        self.inviterActorId = inviterActorId
        self.inviteeActorId = inviteeActorId
        self.purpose = purpose
        self.status = status
        self.createdAt = createdAt
        self.decidedAt = decidedAt
    }
}

public nonisolated struct RemoteMemoryItemDTO: Codable, Sendable, Equatable {
    public let id: String
    public let ownerActorId: String
    public let relationshipId: String?
    public let type: String
    public let objectiveFact: String
    public let subjectiveInterpretation: String
    public let confidence: String
    public let visibilityPolicy: String
    public let sharePolicy: String
    public let createdAt: Date

    public init(
        id: String,
        ownerActorId: String,
        relationshipId: String?,
        type: String,
        objectiveFact: String,
        subjectiveInterpretation: String,
        confidence: String,
        visibilityPolicy: String,
        sharePolicy: String,
        createdAt: Date,
    ) {
        self.id = id
        self.ownerActorId = ownerActorId
        self.relationshipId = relationshipId
        self.type = type
        self.objectiveFact = objectiveFact
        self.subjectiveInterpretation = subjectiveInterpretation
        self.confidence = confidence
        self.visibilityPolicy = visibilityPolicy
        self.sharePolicy = sharePolicy
        self.createdAt = createdAt
    }
}

public nonisolated struct RemoteWorldEventDTO: Codable, Sendable, Equatable {
    public let id: String
    public let socialGraphId: String
    public let type: String
    public let actorId: String
    public let occurredAt: Date
    public let visibilityPolicy: String

    public init(
        id: String,
        socialGraphId: String,
        type: String,
        actorId: String,
        occurredAt: Date,
        visibilityPolicy: String,
    ) {
        self.id = id
        self.socialGraphId = socialGraphId
        self.type = type
        self.actorId = actorId
        self.occurredAt = occurredAt
        self.visibilityPolicy = visibilityPolicy
    }

    private enum CodingKeys: String, CodingKey {
        case id, socialGraphId, type, actorId, occurredAt, visibilityPolicy
    }

    /// Server sync projection stores `visibilityPolicy` as a JSON object while
    /// older fixtures supply a string directly; canonicalize non-strings and
    /// tolerate legacy projections that omitted `socialGraphId`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        socialGraphId = try container.decodeIfPresent(String.self, forKey: .socialGraphId) ?? ""
        type = try container.decode(String.self, forKey: .type)
        actorId = try container.decode(String.self, forKey: .actorId)
        occurredAt = try container.decode(Date.self, forKey: .occurredAt)
        visibilityPolicy = try container
            .decode(AnyJSON.self, forKey: .visibilityPolicy)
            .canonicalStringOrJSON()
    }
}
