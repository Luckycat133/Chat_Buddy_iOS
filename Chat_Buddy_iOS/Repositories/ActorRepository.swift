import Foundation
import SwiftData
import os

private nonisolated struct ActorsListWireResponse: Codable, Sendable {
    let items: [RemoteActorDTO]
}

private nonisolated struct ActorDetailWireResponse: Codable, Sendable {
    let actor: RemoteActorDTO
}

/// Repository actor that:
///   - Reads from SwiftData cache for offline rendering.
///   - Falls back to network fetch on miss; updates cache.
///   - Surfaces APIError unchanged so views can branch on stable codes.
///
/// Per skill §"API models and contract discipline":
///   - DTOs are decoded but not used as long-lived SwiftUI state.
///   - Mapping to cached models happens here.
public actor ActorRepository {
    private let http: HTTPClient
    private let context: ModelContext
    private let lifetime: CloudAccountLifetime?
    private let logger = CloudLogger.auth

    public init(http: HTTPClient, context: ModelContext, lifetime: CloudAccountLifetime? = nil) {
        self.http = http
        self.context = context
        self.lifetime = lifetime
    }

    public func listActors() async throws -> [CachedActor] {
        // Cache-first: render immediately, refresh in background.
        let lifetime = self.lifetime
        let context = self.context
        let cached = try await MainActor.run { () -> [CachedActor] in
            try lifetime.performChecked(in: context) { ctx in
                (try? ctx.fetch(FetchDescriptor<CachedActor>(
                    sortBy: [SortDescriptor(\.publicName)],
                ))) ?? []
            }
        }
        do {
            let remote = try await http.get(Endpoints.actors, as: ActorsListWireResponse.self)
            try await MainActor.run { () throws in
                try lifetime.performChecked(in: context) { ctx in
                    for dto in remote.items {
                        let existing = try? CachedEntityStore.fetchActor(id: dto.id, in: ctx)
                        EventApplier.applyActor(dto, existing: existing, in: ctx)
                    }
                    try? ctx.save()
                }
            }
        } catch let error as APIError where error.code == .unauthorized {
            // Auth lost mid-session; surface so AppState can re-route.
            throw error
        } catch {
            logger.notice("actor list refresh failed: \(String(describing: error), privacy: .public)")
        }
        try lifetime?.check()
        return cached
    }

    public func fetchActor(id: String) async throws -> CachedActor {
        let lifetime = self.lifetime
        let context = self.context
        let cached = try await MainActor.run { () -> CachedActor? in
            try lifetime.performChecked(in: context) { ctx in
                try? CachedEntityStore.fetchActor(id: id, in: ctx)
            }
        }
        if let actor = cached {
            // Refresh in background; return cache for snappy UI.
            Task { [weak self] in
                guard let self else { return }
                _ = try? await self.refresh(actorId: id)
            }
            return actor
        }
        return try await refresh(actorId: id)
    }

    private func refresh(actorId: String) async throws -> CachedActor {
        let dto = try await http.get(
            Endpoints.actor(id: actorId),
            as: ActorDetailWireResponse.self,
        )
        let lifetime = self.lifetime
        let context = self.context
        try await MainActor.run { () throws in
            try lifetime.performChecked(in: context) { ctx in
                let existing = try? CachedEntityStore.fetchActor(id: dto.actor.id, in: ctx)
                EventApplier.applyActor(dto.actor, existing: existing, in: ctx)
                try? ctx.save()
            }
        }
        return CachedActor(remote: dto.actor)
    }
}
