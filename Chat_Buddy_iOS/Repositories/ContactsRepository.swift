import Foundation
import SwiftData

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
                let actors = (try? context.fetch(FetchDescriptor<CachedActor>())) ?? []
                let conversations = (try? context.fetch(FetchDescriptor<CachedConversation>())) ?? []
                let members = (try? context.fetch(FetchDescriptor<CachedConversationMember>())) ?? []

                let actorBriefs = Dictionary(
                    uniqueKeysWithValues: actors.map {
                        (
                            $0.id,
                            ActorBrief(
                                publicName: $0.publicName,
                                isCharacter: RemoteActorType(serverValue: $0.type).isCharacter,
                            ),
                        )
                    },
                )
                let memberCounts = Dictionary(
                    grouping: members.filter { $0.status == "active" },
                    by: { $0.conversationId },
                ).mapValues(\.count)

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
        let actors = try await http.get(Endpoints.actors, as: ActorListResponse.self)
        try await MainActor.run {
            try self.lifetime.performChecked(in: self.context) { context in
                for dto in actors.items {
                    let existing = try? EventApplier.fetchActor(id: dto.id, in: context)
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
                        let existing = try? EventApplier.fetchFriendRequest(id: dto.id, in: context)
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
                        let existing = try? EventApplier.fetchRelationship(id: dto.id, in: context)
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
        struct Body: Codable, Sendable {
            let recipientActorId: String
            let note: String?
        }
        struct Response: Codable, Sendable { let id: String; let status: String }
        let response = try await http.send(
            Endpoints.friendRequests,
            method: "POST",
            body: Body(recipientActorId: toActorId, note: note),
            as: Response.self,
        )
        return response.status
    }

    /// Accept or decline an inbound request. AI decisions are also
    /// server-side; this call is only for requests addressed to me.
    public func decide(requestId: String, accept: Bool) async throws -> String {
        struct Body: Codable, Sendable { let accept: Bool }
        struct Response: Codable, Sendable { let id: String; let status: String }
        let response = try await http.send(
            Endpoints.friendRequestDecision(id: requestId),
            method: "POST",
            body: Body(accept: accept),
            as: Response.self,
        )
        return response.status
    }

    /// Delete contact (preserves history) or block (stops contact).
    /// The UI must explain the difference; the server owns the state.
    public enum RelationshipAction: String, Sendable {
        case delete
        case block
        case unblock
    }

    public func mutateRelationship(relationshipId: String, action: RelationshipAction) async throws {
        struct Body: Codable, Sendable { let action: String }
        struct Response: Codable, Sendable { let id: String; let state: String }
        _ = try await http.send(
            Endpoints.relationshipDecision(id: relationshipId),
            method: "POST",
            body: Body(action: action.rawValue),
            as: Response.self,
        )
    }

    /// Set the private remark (only I can see it; the public identity is
    /// fixed per settled product decision 12).
    public func setPrivateRemark(relationshipId: String, remark: String) async throws {
        struct Body: Codable, Sendable { let privateRemark: String }
        struct Response: Codable, Sendable { let id: String }
        _ = try await http.send(
            Endpoints.relationshipPreference(id: relationshipId),
            method: "PATCH",
            body: Body(privateRemark: remark),
            as: Response.self,
        )
    }

    private struct ActorListResponse: Codable, Sendable {
        let items: [RemoteActorDTO]
    }

    private struct FriendRequestListResponse: Codable, Sendable {
        let items: [RemoteFriendRequestDTO]
    }

    private struct RelationshipListResponse: Codable, Sendable {
        let items: [RemoteRelationshipDTO]
    }
}
