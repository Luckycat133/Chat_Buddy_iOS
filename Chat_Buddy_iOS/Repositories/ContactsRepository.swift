import Foundation
import SwiftData

private nonisolated struct ContactsActorListResponse: Codable, Sendable {
    let items: [RemoteActorDTO]
}

private nonisolated struct FriendRequestListResponse: Codable, Sendable {
    let items: [RemoteFriendRequestDTO]
}

private nonisolated struct RelationshipListResponse: Codable, Sendable {
    let items: [RemoteRelationshipDTO]
}

private nonisolated struct SendFriendRequestWireBody: Codable, Sendable {
    let recipientActorId: String
    let note: String?
}

private nonisolated struct SendFriendRequestWireResponse: Codable, Sendable {
    let id: String
    let status: String?
    let deduped: Bool?
}

private nonisolated struct FriendRequestDecisionWireBody: Codable, Sendable {
    let decision: String
}

private nonisolated struct FriendRequestDecisionWireResponse: Codable, Sendable {
    let id: String
    let status: String
}

private nonisolated struct RelationshipDecisionWireBody: Codable, Sendable {
    let action: String
}

private nonisolated struct RelationshipDecisionWireResponse: Codable, Sendable {
    let id: String
    let state: String
}

private nonisolated struct RelationshipPreferenceWireBody: Codable, Sendable {
    let privateRemark: String
}

private nonisolated struct RelationshipPreferenceWireResponse: Codable, Sendable {
    let id: String
}

/// Contacts and requests repository per skill §"Contacts and requests".
///
///   - Cache-first reads of actors / friend requests / relationships.
///   - Actions: send request, accept/decline, delete contact, block.
///   - AI request decisions arrive asynchronously through sync — the UI
///     renders `pending` and later outcomes; nothing is decided locally.
public actor ContactsRepository {
    private let http: HTTPClient
    private let context: ModelContext
    private let lifetime: CloudAccountLifetime?

    public init(http: HTTPClient, context: ModelContext, lifetime: CloudAccountLifetime? = nil) {
        self.http = http
        self.context = context
        self.lifetime = lifetime
    }

    // MARK: Cache projection

    public func cachedProjection(myActorId: String) async -> ContactsProjection {
        await MainActor.run { () -> ContactsProjection in
            self.lifetime.readIfActive(
                in: self.context,
                fallback: ContactsClassifier.project(
                    requests: [], relationships: [], actors: [:], myActorId: myActorId, conversations: [],
                ),
            ) { context in
                let requests = (try? context.fetch(FetchDescriptor<CachedFriendRequest>())) ?? []
                let relationships = (try? context.fetch(FetchDescriptor<CachedRelationship>())) ?? []
                let conversations = (try? context.fetch(FetchDescriptor<CachedConversation>())) ?? []
                let actorBriefs = ConversationCacheQueries.actorBriefsById(in: context)
                let memberCounts = ConversationCacheQueries.activeMemberCounts(in: context)

                return ContactsClassifier.project(
                    requests: requests.map {
                        CachedFriendRequestSnapshot(
                            id: $0.id,
                            senderActorId: $0.senderActorId,
                            recipientActorId: $0.recipientActorId,
                            status: $0.status,
                            note: $0.note,
                            decidedAt: nil,
                        )
                    },
                    relationships: relationships.map {
                        CachedRelationshipSnapshot(
                            id: $0.id,
                            actorAId: $0.actorAId,
                            actorBId: $0.actorBId,
                            state: $0.state,
                            updatedAt: $0.updatedAt,
                        )
                    },
                    actors: actorBriefs,
                    myActorId: myActorId,
                    conversations: conversations.map {
                        CachedConversationSnapshot(
                            id: $0.id,
                            type: $0.type,
                            publicName: $0.publicName,
                            status: $0.status,
                            memberCount: memberCounts[$0.id] ?? 0,
                            deletedAt: nil,
                        )
                    },
                )
            }
        }
    }

    // MARK: Refresh

    public func refresh(myActorId _: String) async throws {
        // The actor list is mandatory: without the server pull the
        // projection is cache-only and newly-created counterparts have no
        // name or role. Request/relationship failures are accumulated but
        // do not prevent the other surfaces from merging.
        let actors = try await http.get(Endpoints.actors, as: ContactsActorListResponse.self)
        try await MainActor.run {
            try self.lifetime.performChecked(in: self.context) { context in
                for dto in actors.items {
                    let existing = try? CachedEntityStore.fetchActor(id: dto.id, in: context)
                    EventApplier.applyActor(dto, existing: existing, preserveMissingGraph: true, in: context)
                }
                try context.save()
            }
        }

        var firstError: Error?
        do {
            let requests = try await http.get(
                Endpoints.friendRequests,
                as: FriendRequestListResponse.self,
            )
            try await MainActor.run {
                try self.lifetime.performChecked(in: self.context) { context in
                    for dto in requests.items {
                        let existing = try? CachedEntityStore.fetchFriendRequest(id: dto.id, in: context)
                        EventApplier.applyFriendRequest(dto, existing: existing, in: context)
                    }
                    try context.save()
                }
            }
        } catch {
            firstError = error
        }
        do {
            let relationships = try await http.get(
                Endpoints.relationships,
                as: RelationshipListResponse.self,
            )
            try await MainActor.run {
                try self.lifetime.performChecked(in: self.context) { context in
                    for dto in relationships.items {
                        let existing = try? CachedEntityStore.fetchRelationship(id: dto.id, in: context)
                        EventApplier.applyRelationship(dto, existing: existing, in: context)
                    }
                    try context.save()
                }
            }
        } catch {
            firstError = firstError ?? error
        }
        if let firstError { throw firstError }
    }

    // MARK: Actions

    /// Send a friend request to a character or human. The recipient
    /// (or the server runtime, for AI) decides later.
    public func sendFriendRequest(toActorId: String, note: String?) async throws -> String {
        let response = try await http.send(
            Endpoints.friendRequests,
            method: "POST",
            body: SendFriendRequestWireBody(recipientActorId: toActorId, note: note),
            as: SendFriendRequestWireResponse.self,
        )
        return response.status ?? "pending"
    }

    /// Accept or decline an inbound request. AI decisions are also
    /// server-side; this call is only for requests addressed to me.
    public func decide(requestId: String, accept: Bool) async throws -> String {
        let response = try await http.send(
            Endpoints.friendRequestDecision(id: requestId),
            method: "POST",
            body: FriendRequestDecisionWireBody(decision: accept ? "accepted" : "declined"),
            as: FriendRequestDecisionWireResponse.self,
        )
        return response.status
    }

    /// Delete contact (preserves history) or block (stops contact).
    /// The UI must explain the difference; the server owns the state.
    public nonisolated enum RelationshipAction: String, Sendable {
        case delete
        case block
        case unblock
    }

    public func mutateRelationship(relationshipId: String, action: RelationshipAction) async throws {
        _ = try await http.send(
            Endpoints.relationshipDecision(id: relationshipId),
            method: "POST",
            body: RelationshipDecisionWireBody(action: action.rawValue),
            as: RelationshipDecisionWireResponse.self,
        )
    }

    /// Set the private remark (only I can see it; the public identity is
    /// fixed per settled product decision 12).
    public func setPrivateRemark(relationshipId: String, remark: String) async throws {
        _ = try await http.send(
            Endpoints.relationshipPreference(id: relationshipId),
            method: "PATCH",
            body: RelationshipPreferenceWireBody(privateRemark: remark),
            as: RelationshipPreferenceWireResponse.self,
        )
    }
}
