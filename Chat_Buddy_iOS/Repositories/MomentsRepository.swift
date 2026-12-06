import Foundation
import SwiftData

/// Wire DTO for one moments page. Supports both the Fastify `/v1/moments`
/// feed envelope (`{ moment, reactionCount, commentCount, viewerInteractions }`)
/// and flat test fixtures.
nonisolated struct MomentsPageResponse: Codable, Sendable {
    let items: [MomentPageDTO]
    let nextCursor: String?
}

nonisolated struct MomentPageDTO: Codable, Sendable {
    let id: String
    let actorId: String
    let content: String
    let audiencePolicy: String
    let createdAt: Date
    let mediaAssets: [MomentAssetDTO]?
    let interactions: [MomentInteractionDTO]?
    let reactionCount: Int?
    let commentCount: Int?

    private nonisolated struct NestedMomentRow: Codable, Sendable {
        let id: String
        let actorId: String
        let content: String
        let audiencePolicy: AnyJSON
        let createdAt: Date
        let mediaAssets: [MomentAssetDTO]?
    }

    private enum CodingKeys: String, CodingKey {
        case moment
        case reactionCount
        case commentCount
        case viewerInteractions
        case id
        case actorId
        case content
        case audiencePolicy
        case createdAt
        case mediaAssets
        case interactions
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.moment) {
            let nested = try container.decode(NestedMomentRow.self, forKey: .moment)
            id = nested.id
            actorId = nested.actorId
            content = nested.content
            audiencePolicy = try Self.normalizeAudiencePolicy(nested.audiencePolicy)
            createdAt = nested.createdAt
            mediaAssets = nested.mediaAssets
            interactions = try container.decodeIfPresent([MomentInteractionDTO].self, forKey: .viewerInteractions)
            reactionCount = try container.decodeIfPresent(Int.self, forKey: .reactionCount)
            commentCount = try container.decodeIfPresent(Int.self, forKey: .commentCount)
        } else {
            id = try container.decode(String.self, forKey: .id)
            actorId = try container.decode(String.self, forKey: .actorId)
            content = try container.decode(String.self, forKey: .content)
            let rawPolicy = try container.decode(AnyJSON.self, forKey: .audiencePolicy)
            audiencePolicy = try Self.normalizeAudiencePolicy(rawPolicy)
            createdAt = try container.decode(Date.self, forKey: .createdAt)
            mediaAssets = try container.decodeIfPresent([MomentAssetDTO].self, forKey: .mediaAssets)
            interactions = try container.decodeIfPresent([MomentInteractionDTO].self, forKey: .interactions)
            reactionCount = try container.decodeIfPresent(Int.self, forKey: .reactionCount)
            commentCount = try container.decodeIfPresent(Int.self, forKey: .commentCount)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(actorId, forKey: .actorId)
        try container.encode(content, forKey: .content)
        try container.encode(audiencePolicy, forKey: .audiencePolicy)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(mediaAssets, forKey: .mediaAssets)
        try container.encodeIfPresent(interactions, forKey: .interactions)
        try container.encodeIfPresent(reactionCount, forKey: .reactionCount)
        try container.encodeIfPresent(commentCount, forKey: .commentCount)
    }

    private static func normalizeAudiencePolicy(_ raw: AnyJSON) throws -> String {
        if case .object(let dict) = raw, case .string(let cls)? = dict["class"] {
            return cls
        }
        return try raw.canonicalStringOrJSON()
    }
}

nonisolated struct MomentAssetDTO: Codable, Sendable {
    let assetId: String
}

nonisolated struct MomentInteractionDTO: Codable, Sendable {
    let id: String
    let actorId: String
    let type: String
    let content: String?
    let createdAt: Date
}

private nonisolated struct InteractMomentWireBody: Codable, Sendable {
    let type: String
    let content: String?
    let parentInteractionId: String?
    let clientIdempotencyKey: String
}

private nonisolated struct InteractMomentNestedRow: Codable, Sendable {
    let id: String
    let type: String?
    let content: String?
}

private nonisolated struct InteractMomentWireResponse: Decodable, Sendable {
    let id: String

    private enum CodingKeys: String, CodingKey {
        case interaction
        case id
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.interaction) {
            let nested = try container.decode(InteractMomentNestedRow.self, forKey: .interaction)
            id = nested.id
        } else {
            id = try container.decode(String.self, forKey: .id)
        }
    }
}

private nonisolated struct DeleteMomentWireResponse: Codable, Sendable {
    let ok: Bool?
    let id: String?
}

private nonisolated struct ComposeMomentWireBody: Codable, Sendable {
    let content: String
    let audiencePolicy: AnyJSON
    let mediaAssets: [MomentAssetDTO]
    let sourceEventId: String?
}

private nonisolated struct ComposeMomentNestedRow: Codable, Sendable {
    let id: String
}

private nonisolated struct ComposeMomentWireResponse: Decodable, Sendable {
    let id: String

    private enum CodingKeys: String, CodingKey {
        case moment
        case id
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.moment) {
            let nested = try container.decode(ComposeMomentNestedRow.self, forKey: .moment)
            id = nested.id
        } else {
            id = try container.decode(String.self, forKey: .id)
        }
    }
}

/// Moments repository per skill §"Moments".
///
///   - Cursor pagination + cache-first render (feed reads SwiftData, the
///     network refresh upserts into the same cache).
///   - Interactions (`view | reaction | comment | reply`) POST to
///     `/v1/moments/{id}/interactions` and upsert locally.
///   - View events are real `type: "view"` interactions after meaningful
///     display — knowledge is granted on actual view, not existence.
///   - Optimistic reactions/comments reconcile by server response; failed
///     drafts remain visible for retry.
///   - AI posts render identically to other familiar contacts.
public actor MomentsRepository {
    private let http: HTTPClient
    private let context: ModelContext
    private let lifetime: CloudAccountLifetime?

    public init(http: HTTPClient, context: ModelContext, lifetime: CloudAccountLifetime? = nil) {
        self.http = http
        self.context = context
        self.lifetime = lifetime
    }

    public nonisolated struct MomentItem: Sendable, Equatable, Identifiable {
        public let id: String
        public let actorId: String
        public let actorName: String
        public let isCharacter: Bool
        public let content: String
        public let audiencePolicy: String
        public let createdAt: Date
        public let mediaAssets: [String]
        public let reactions: [ReactionSummary]
        public let comments: [CommentRow]

        public nonisolated struct ReactionSummary: Sendable, Equatable {
            public let kind: String
            public let count: Int
            public let includesMe: Bool
        }

        public nonisolated struct CommentRow: Sendable, Equatable, Identifiable {
            public let id: String
            public let actorName: String
            public let content: String
            public let createdAt: Date
        }
    }

    public nonisolated struct FeedPage: Sendable, Equatable {
        public let items: [MomentItem]
        public let nextCursor: String?
    }

    // MARK: Feed

    /// Fetch one feed page from the server, upsert into cache, and resolve
    /// actor display projections in a single main-actor pass.
    public func list(cursor: String? = nil, limit: Int = 20) async throws -> FeedPage {
        let response = try await http.get(
            Endpoints.moments(cursor: cursor, limit: limit),
            as: MomentsPageResponse.self,
        )
        let actorIndex = try await MainActor.run { () -> [String: ActorBrief] in
            try self.lifetime.performChecked(in: self.context) { context in
                for dto in response.items {
                    Self.upsertMoment(dto, in: context)
                }
                try? context.save()
                return ConversationCacheQueries.actorBriefsById(in: context)
            }
        }
        let items = response.items.map { dto -> MomentItem in
            let interactions = dto.interactions ?? []
            let comments: [MomentItem.CommentRow] = interactions
                .filter { $0.type == "comment" || $0.type == "reply" }
                .map {
                    MomentItem.CommentRow(
                        id: $0.id,
                        actorName: actorIndex[$0.actorId]?.publicName ?? $0.actorId,
                        content: $0.content ?? "",
                        createdAt: $0.createdAt,
                    )
                }
            let reactions = Dictionary(
                grouping: interactions.filter { $0.type == "reaction" },
                by: { $0.actorId },
            )
            let actor = actorIndex[dto.actorId]
            let resolvedReactionCount = max(reactions.count, dto.reactionCount ?? 0)
            return MomentItem(
                id: dto.id,
                actorId: dto.actorId,
                actorName: actor?.publicName ?? dto.actorId,
                isCharacter: actor?.isCharacter ?? false,
                content: dto.content,
                audiencePolicy: dto.audiencePolicy,
                createdAt: dto.createdAt,
                mediaAssets: (dto.mediaAssets ?? []).map(\.assetId),
                reactions: [
                    MomentItem.ReactionSummary(
                        kind: "reaction",
                        count: resolvedReactionCount,
                        includesMe: reactions.values.contains {
                            $0.contains { RemoteActorIdentity.isHumanReactionActorId($0.actorId) }
                        },
                    ),
                ],
                comments: comments,
            )
        }
        return FeedPage(items: items, nextCursor: response.nextCursor)
    }

    /// Cache-first feed read: render what we have, no network.
    public func cachedFeed() async -> [MomentItem] {
        await MainActor.run { () -> [MomentItem] in
            self.lifetime.readIfActive(in: self.context, fallback: []) { context in
                let moments = (try? context.fetch(
                    FetchDescriptor<CachedMoment>(
                        sortBy: [SortDescriptor(\.createdAt, order: .reverse)],
                    ),
                )) ?? []
                let interactions = (try? context.fetch(FetchDescriptor<CachedMomentInteraction>())) ?? []
                let interactionsByMoment = Dictionary(grouping: interactions, by: \.momentId)
                let actorIndex = ConversationCacheQueries.actorBriefsById(in: context)
                return moments.compactMap { moment in
                    guard moment.deletedAt == nil else { return nil }
                    let mine = interactionsByMoment[moment.id] ?? []
                    let comments = mine
                        .filter { $0.type == "comment" || $0.type == "reply" }
                        .map {
                            MomentItem.CommentRow(
                                id: $0.id,
                                actorName: actorIndex[$0.actorId]?.publicName ?? $0.actorId,
                                content: $0.content ?? "",
                                createdAt: $0.createdAt,
                            )
                        }
                    let reactionRows = mine.filter { $0.type == "reaction" }
                    let actor = actorIndex[moment.actorId]
                    return MomentItem(
                        id: moment.id,
                        actorId: moment.actorId,
                        actorName: actor?.publicName ?? moment.actorId,
                        isCharacter: actor?.isCharacter ?? false,
                        content: moment.content,
                        audiencePolicy: moment.audiencePolicy,
                        createdAt: moment.createdAt,
                        mediaAssets: [],
                        reactions: [
                            MomentItem.ReactionSummary(
                                kind: "reaction",
                                count: reactionRows.count,
                                includesMe: reactionRows.contains {
                                    RemoteActorIdentity.isHumanReactionActorId($0.actorId)
                                },
                            ),
                        ],
                        comments: comments,
                    )
                }
            }
        }
    }

    // MARK: Interactions

    /// Post a view/reaction/comment and cache the authoritative result.
    public func interact(
        momentId: String,
        type: String,
        content: String? = nil,
    ) async throws -> String {
        let response = try await http.send(
            Endpoints.momentInteraction(id: momentId),
            method: "POST",
            body: InteractMomentWireBody(
                type: type,
                content: content,
                parentInteractionId: nil,
                clientIdempotencyKey: UUID().uuidString,
            ),
            as: InteractMomentWireResponse.self,
        )
        if let me = await myActorId() {
            try await MainActor.run {
                try self.lifetime.performChecked(in: self.context) { context in
                    Self.upsertInteraction(
                        CachedMomentInteraction(
                            id: response.id,
                            momentId: momentId,
                            actorId: me,
                            type: type,
                            content: content,
                            parentInteractionId: nil,
                            createdAt: Date(),
                        ),
                        in: context,
                    )
                    try? context.save()
                }
            }
        }
        return response.id
    }

    /// Real view event after meaningful display (debounced by caller).
    public func markViewed(momentId: String) async {
        _ = try? await interact(momentId: momentId, type: "view")
    }

    /// Delete own post.
    public func delete(momentId: String) async throws {
        _ = try await http.send(
            Endpoints.momentDelete(id: momentId),
            method: "DELETE",
            body: Optional<EmptyBody>.none,
            as: DeleteMomentWireResponse.self,
        )
        try await MainActor.run {
            try self.lifetime.performChecked(in: self.context) { context in
                let rows = (try? context.fetch(
                    FetchDescriptor<CachedMoment>(predicate: #Predicate { $0.id == momentId }),
                )) ?? []
                for row in rows { row.deletedAt = Date() }
                try? context.save()
            }
        }
    }

    // MARK: Compose

    /// Post a moment. `mediaAssetIds` reference assets uploaded via the
    /// media service (signed URL), not raw image bytes.
    public func compose(
        content: String,
        audienceClass: String,
        mediaAssetIds: [String] = [],
        sourceEventId: String? = nil,
    ) async throws -> String {
        let body = ComposeMomentWireBody(
            content: content,
            audiencePolicy: .object([
                "class": .string(audienceClass),
                "allowedActorIds": .array([]),
            ]),
            mediaAssets: mediaAssetIds.map { MomentAssetDTO(assetId: $0) },
            sourceEventId: sourceEventId,
        )
        let response = try await http.send(
            Endpoints.moments(),
            method: "POST",
            body: body,
            as: ComposeMomentWireResponse.self,
        )
        return response.id
    }

    // MARK: Private

    private func myActorId() async -> String? {
        nil // actor id comes from AuthSession at the view-model layer
    }

    @MainActor
    private static func upsertMoment(_ dto: MomentPageDTO, in context: ModelContext) {
        let existing = try? CachedEntityStore.fetchMoment(id: dto.id, in: context)
        if let existing {
            existing.content = dto.content
            existing.audiencePolicy = dto.audiencePolicy
        } else {
            context.insert(
                CachedMoment(
                    id: dto.id,
                    actorId: dto.actorId,
                    socialGraphId: "",
                    content: dto.content,
                    audiencePolicy: dto.audiencePolicy,
                    sourceEventId: nil,
                    createdAt: dto.createdAt,
                    deletedAt: nil,
                ),
            )
        }
    }

    @MainActor
    private static func upsertInteraction(_ row: CachedMomentInteraction, in context: ModelContext) {
        if (try? CachedEntityStore.fetchMomentInteraction(id: row.id, in: context)) == nil {
            context.insert(row)
        }
    }
}
