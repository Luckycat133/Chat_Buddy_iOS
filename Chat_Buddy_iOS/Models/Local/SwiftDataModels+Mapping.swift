import Foundation
import SwiftData

// MARK: - RemoteDTO Mapping, Hydration & Sync Upsert Extensions

extension CachedActor {
    convenience init(remote dto: RemoteActorDTO) {
        self.init(
            id: dto.id,
            socialGraphId: dto.socialGraphId,
            type: dto.type,
            publicName: dto.publicName,
            avatarAssetId: dto.avatarAssetId,
            templateId: dto.templateId,
            status: dto.status,
            updatedAt: Date(),
        )
    }

    func apply(remote dto: RemoteActorDTO, preserveMissingGraph: Bool = false) {
        if !preserveMissingGraph || !dto.socialGraphId.isEmpty {
            socialGraphId = dto.socialGraphId
        }
        type = dto.type
        publicName = dto.publicName
        avatarAssetId = dto.avatarAssetId
        templateId = dto.templateId
        status = dto.status
        updatedAt = Date()
    }
}

extension CachedConversation {
    convenience init(remote dto: RemoteConversationDTO) {
        self.init(
            id: dto.id,
            socialGraphId: dto.socialGraphId,
            type: dto.type,
            publicName: dto.publicName,
            createdByActorId: dto.createdByActorId,
            status: dto.status,
            createdAt: dto.createdAt,
        )
    }

    /// Updates mutable server fields while preserving the original `createdAt`
    /// so REST placeholder hydration never overwrites an authoritative timestamp.
    func apply(remote dto: RemoteConversationDTO) {
        socialGraphId = dto.socialGraphId
        type = dto.type
        publicName = dto.publicName
        createdByActorId = dto.createdByActorId
        status = dto.status
    }
}

extension CachedConversationMember {
    convenience init(remote dto: RemoteConversationMemberDTO) {
        self.init(
            conversationId: dto.conversationId,
            actorId: dto.actorId,
            status: dto.status,
            role: dto.role,
            invitedByActorId: dto.invitedByActorId,
            joinedAt: dto.joinedAt,
            leftAt: dto.leftAt,
            lastReadSequence: dto.lastReadSequence ?? 0,
        )
    }

    func applySyncUpsert(_ dto: RemoteConversationMemberDTO) {
        status = dto.status
        role = dto.role
        invitedByActorId = dto.invitedByActorId
        joinedAt = dto.joinedAt
        leftAt = dto.leftAt
        lastReadSequence = dto.lastReadSequence ?? lastReadSequence
    }

    func advanceReadCursorIfAhead(_ candidate: Int?, status updatedStatus: String) {
        if let candidate, candidate > lastReadSequence {
            lastReadSequence = candidate
        }
        status = updatedStatus
    }
}

extension CachedMessage {
    convenience init(remote dto: RemoteMessageDTO) {
        self.init(
            id: dto.id,
            conversationId: dto.conversationId,
            senderActorId: dto.senderActorId,
            sequence: dto.sequence,
            clientIdempotencyKey: dto.clientIdempotencyKey,
            kind: dto.kind,
            content: dto.content,
            structuredPayload: dto.structuredPayload,
            replyToMessageId: dto.replyToMessageId,
            burstId: dto.burstId,
            status: dto.status,
            createdAt: dto.createdAt,
            editedAt: dto.editedAt,
            deletedAt: dto.deletedAt,
        )
    }

    func apply(remote dto: RemoteMessageDTO) {
        conversationId = dto.conversationId
        senderActorId = dto.senderActorId
        sequence = dto.sequence
        kind = dto.kind
        content = dto.content
        structuredPayload = dto.structuredPayload
        replyToMessageId = dto.replyToMessageId
        burstId = dto.burstId
        status = dto.status
        editedAt = dto.editedAt
        deletedAt = dto.deletedAt
    }

    func asRemoteDTO() -> RemoteMessageDTO {
        RemoteMessageDTO(
            id: id,
            conversationId: conversationId,
            senderActorId: senderActorId,
            sequence: sequence,
            clientIdempotencyKey: clientIdempotencyKey,
            kind: kind,
            content: content,
            structuredPayload: structuredPayload,
            replyToMessageId: replyToMessageId,
            burstId: burstId,
            status: status,
            createdAt: createdAt,
            editedAt: editedAt,
            deletedAt: deletedAt,
        )
    }
}

extension CachedMessageBurst {
    convenience init(remote dto: RemoteMessageBurstDTO) {
        self.init(
            id: dto.id,
            conversationId: dto.conversationId,
            senderActorId: dto.senderActorId,
            firstMessageSequence: dto.firstMessageSequence,
            lastMessageSequence: dto.lastMessageSequence,
            closedReason: dto.closedReason,
            openedAt: dto.openedAt,
            closedAt: dto.closedAt,
        )
    }

    func apply(remote dto: RemoteMessageBurstDTO) {
        lastMessageSequence = dto.lastMessageSequence
        closedReason = dto.closedReason
        closedAt = dto.closedAt
    }
}

extension CachedMoment {
    convenience init(remote dto: RemoteMomentDTO) {
        self.init(
            id: dto.id,
            actorId: dto.actorId,
            socialGraphId: dto.socialGraphId,
            content: dto.content,
            audiencePolicy: dto.audiencePolicy,
            sourceEventId: dto.sourceEventId,
            createdAt: dto.createdAt,
            deletedAt: dto.deletedAt,
        )
    }

    func apply(remote dto: RemoteMomentDTO) {
        actorId = dto.actorId
        content = dto.content
        audiencePolicy = dto.audiencePolicy
        sourceEventId = dto.sourceEventId
        deletedAt = dto.deletedAt
    }
}

extension CachedMomentInteraction {
    convenience init(remote dto: RemoteMomentInteractionDTO) {
        self.init(
            id: dto.id,
            momentId: dto.momentId,
            actorId: dto.actorId,
            type: dto.type,
            content: dto.content,
            parentInteractionId: dto.parentInteractionId,
            createdAt: dto.createdAt,
        )
    }

    func apply(remote dto: RemoteMomentInteractionDTO) {
        type = dto.type
        content = dto.content
        parentInteractionId = dto.parentInteractionId
    }
}

extension CachedFriendRequest {
    convenience init(remote dto: RemoteFriendRequestDTO) {
        self.init(
            id: dto.id,
            senderActorId: dto.senderActorId,
            recipientActorId: dto.recipientActorId,
            status: dto.status,
            note: dto.note,
            createdAt: dto.createdAt,
        )
    }

    func apply(remote dto: RemoteFriendRequestDTO) {
        status = dto.status
        note = dto.note
    }
}

extension CachedRelationship {
    convenience init(remote dto: RemoteRelationshipDTO) {
        self.init(
            id: dto.id,
            actorAId: dto.actorAId,
            actorBId: dto.actorBId,
            state: dto.state,
            createdAt: dto.createdAt,
            updatedAt: dto.updatedAt,
        )
    }

    func apply(remote dto: RemoteRelationshipDTO) {
        state = dto.state
        updatedAt = dto.updatedAt
    }
}

extension CachedGroupInvitation {
    convenience init(remote dto: RemoteGroupInvitationDTO) {
        self.init(
            id: dto.id,
            conversationId: dto.conversationId,
            inviterActorId: dto.inviterActorId,
            inviteeActorId: dto.inviteeActorId,
            purpose: dto.purpose ?? "",
            status: dto.status,
            createdAt: dto.createdAt,
            decidedAt: dto.decidedAt,
        )
    }

    func apply(remote dto: RemoteGroupInvitationDTO) {
        purpose = dto.purpose ?? ""
        status = dto.status
        decidedAt = dto.decidedAt
    }
}

extension CachedMemoryItem {
    convenience init(remote dto: RemoteMemoryItemDTO) {
        self.init(
            id: dto.id,
            ownerActorId: dto.ownerActorId,
            relationshipId: dto.relationshipId,
            type: dto.type,
            objectiveFact: dto.objectiveFact,
            subjectiveInterpretation: dto.subjectiveInterpretation,
            confidence: dto.confidence,
            visibilityPolicy: dto.visibilityPolicy,
            sharePolicy: dto.sharePolicy,
            createdAt: dto.createdAt,
        )
    }

    func apply(remote dto: RemoteMemoryItemDTO) {
        objectiveFact = dto.objectiveFact
        subjectiveInterpretation = dto.subjectiveInterpretation
        confidence = dto.confidence
        visibilityPolicy = dto.visibilityPolicy
        sharePolicy = dto.sharePolicy
    }
}

extension CachedWorldEvent {
    convenience init(remote dto: RemoteWorldEventDTO) {
        self.init(
            id: dto.id,
            socialGraphId: dto.socialGraphId,
            type: dto.type,
            actorId: dto.actorId,
            occurredAt: dto.occurredAt,
            visibilityPolicy: dto.visibilityPolicy,
            deletedAt: nil,
        )
    }

    func apply(remote dto: RemoteWorldEventDTO) {
        type = dto.type
        actorId = dto.actorId
        occurredAt = dto.occurredAt
        visibilityPolicy = dto.visibilityPolicy
    }
}
