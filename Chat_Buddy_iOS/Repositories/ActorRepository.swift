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
        let cached = try await MainActor.run { () -> [CachedActor] in
            try self.lifetime.performChecked(in: self.context) { context in
                (try? context.fetch(FetchDescriptor<CachedActor>(
                    sortBy: [SortDescriptor(\.publicName)],
                ))) ?? []
            }
        }
        do {
            let remote = try await http.get(Endpoints.actors, as: ActorsListWireResponse.self)
            try await MainActor.run {
                try self.lifetime.performChecked(in: self.context) { context in
                    for dto in remote.items {
                        let existing = try? CachedEntityStore.fetchActor(id: dto.id, in: context)
                        EventApplier.applyActor(dto, existing: existing, in: context)
                    }
                    try? context.save()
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
        let cached = try await MainActor.run { () -> CachedActor? in
            try self.lifetime.performChecked(in: self.context) { context in
                try? CachedEntityStore.fetchActor(id: id, in: context)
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
        try await MainActor.run {
            try self.lifetime.performChecked(in: self.context) { context in
                let existing = try? CachedEntityStore.fetchActor(id: dto.actor.id, in: context)
                EventApplier.applyActor(dto.actor, existing: existing, in: context)
                try? context.save()
            }
        }
        return CachedActor(remote: dto.actor)
    }
}
