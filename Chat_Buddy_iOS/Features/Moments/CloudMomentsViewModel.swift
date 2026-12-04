import Foundation
import Combine
import SwiftUI
import os

/// Cloud-backed moments view model per skill §"Moments":
///   - Cursor pagination (`load`, `loadMore`) with cache-first render.
///   - Real view events after meaningful display (debounced per moment).
///   - Optimistic reaction/comment rows reconciled against the server;
///     failures stay visible for retry.
///   - Compose with optional media (compressed + signed-URL upload with
///     progress) and audience selection.
@MainActor
public final class CloudMomentsViewModel: ObservableObject {
    @Published public private(set) var moments: [MomentsRepository.MomentItem] = []
    @Published public var composerDraft: String = ""
    @Published public private(set) var composing = false
    @Published public private(set) var error: String?
    @Published public private(set) var isLoadingMore = false
    @Published public private(set) var canLoadMore = true
    @Published public private(set) var uploadProgress: Double?
    @Published public private(set) var pendingInteractions: [MomentPendingInteraction] = []
    /// Audience for the next post. Values match the server policy class.
    @Published public var audienceClass: String = "familiar"
    @Published public private(set) var pendingMediaAssetIds: [String] = []

    private var sessionBinding = CloudSessionBinding()
    private var app: CloudAppState? { sessionBinding.app }
    private var nextCursor: String?
    private var viewedMomentIds = Set<String>()
    private let logger = CloudLogger.cache
    /// Non-isolated teardown on purpose — see `LegacyImporter.nonisolated deinit`.
    /// Under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` this type gets an isolated
    /// deinit, so releasing it off the main actor frees the instance twice.
    nonisolated deinit {}

    public init(app: CloudAppState? = nil) {
        if let app { bind(app: app) }
    }

    /// Bind the live `CloudAppState` once the SwiftUI environment is wired.
    public func bind(app: CloudAppState) {
        sessionBinding.bindIfNeeded(app)
    }

    // MARK: Feed

    /// Cache-first load: render cached rows immediately, then refresh the
    /// first page from the network.
    public func load() async {
        guard let app = app else { return }
        let repository = app.moments
        let cached = await repository.cachedFeed()
        guard self.app != nil else { return }
        moments = cached
        do {
            let page = try await repository.list(cursor: nil)
            guard self.app != nil else { return }
            merge(page.items)
            nextCursor = page.nextCursor
            canLoadMore = page.nextCursor != nil
            error = nil
        } catch {
            guard self.app != nil else { return }
            // Cached rows remain visible; surface the refresh failure.
            self.error = String(describing: error)
        }
    }

    public func loadMore() async {
        guard let app, canLoadMore, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await app.moments.list(cursor: nextCursor)
            guard self.app != nil else { return }
            merge(page.items)
            nextCursor = page.nextCursor
            canLoadMore = page.nextCursor != nil
        } catch {
            logger.notice("moments loadMore failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func merge(_ page: [MomentsRepository.MomentItem]) {
        var merged = Dictionary(uniqueKeysWithValues: moments.map { ($0.id, $0) })
        for item in page { merged[item.id] = item }
        moments = merged.values.sorted { $0.createdAt > $1.createdAt }
    }

    // MARK: View events (real, debounced per moment per session)

    public func reportVisible(_ momentId: String) async {
        guard let app, !viewedMomentIds.contains(momentId) else { return }
        viewedMomentIds.insert(momentId)
        await app.moments.markViewed(momentId: momentId)
    }

    // MARK: Optimistic reactions/comments

    public func react(to momentId: String, kind: String = "reaction") async {
        guard let app else { return }
        let localId = "pending-\(UUID().uuidString)"
        appendPending(MomentPendingInteraction(
            id: localId, momentId: momentId, type: kind, content: nil, state: .sending,
        ))
        do {
            _ = try await app.moments.interact(momentId: momentId, type: kind)
            resolvePending(localId: localId)
            await load()
        } catch {
            markPendingFailed(localId: localId)
            self.error = String(describing: error)
        }
    }

    public func comment(to momentId: String, content: String) async {
        guard let app else { return }
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let localId = "pending-\(UUID().uuidString)"
        appendPending(MomentPendingInteraction(
            id: localId, momentId: momentId, type: "comment", content: text, state: .sending,
        ))
        do {
            _ = try await app.moments.interact(momentId: momentId, type: "comment", content: text)
            resolvePending(localId: localId)
            await load()
        } catch {
            markPendingFailed(localId: localId)
            self.error = String(describing: error)
        }
    }

    /// Retry a failed optimistic interaction.
    public func retryPending(_ pending: MomentPendingInteraction) async {
        if pending.type == "comment", let content = pending.content {
            await comment(to: pending.momentId, content: content)
        } else {
            await react(to: pending.momentId, kind: pending.type)
        }
        pendingInteractions.removeAll { $0.id == pending.id }
    }

    private func appendPending(_ pending: MomentPendingInteraction) {
        pendingInteractions.append(pending)
    }

    private func resolvePending(localId: String) {
        pendingInteractions.removeAll { $0.id == localId }
    }

    private func markPendingFailed(localId: String) {
        if let idx = pendingInteractions.firstIndex(where: { $0.id == localId }) {
            pendingInteractions[idx] = MomentPendingInteraction(
                id: pendingInteractions[idx].id,
                momentId: pendingInteractions[idx].momentId,
                type: pendingInteractions[idx].type,
                content: pendingInteractions[idx].content,
                state: .failed,
            )
        }
    }

    public func failedPending(for momentId: String) -> [MomentPendingInteraction] {
        pendingInteractions.filter { $0.momentId == momentId && $0.state == .failed }
    }

    // MARK: Compose

    public func compose() async {
        guard let app = app else { return }
        let text = composerDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        composing = true
        defer { composing = false }
        do {
            _ = try await app.moments.compose(
                content: text,
                audienceClass: audienceClass,
                mediaAssetIds: pendingMediaAssetIds,
            )
            guard self.app != nil else { return }
            composerDraft = ""
            pendingMediaAssetIds = []
            uploadProgress = nil
            error = nil
            await load()
        } catch {
            guard self.app != nil else { return }
            self.error = String(describing: error)
        }
    }

    /// Upload picked media and remember the resulting asset ids. Progress
    /// publishes 0...1 while running, nil when idle.
    public func attachMedia(_ data: Data) async {
        guard let app else { return }
        uploading = true
        uploadProgress = 0.0
        defer {
            uploading = false
        }
        do {
            let service = MediaUploadService(http: app.http)
            let result = try await service.upload(data) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard self?.app != nil else { return }
                    self?.uploadProgress = fraction
                }
            }
            guard self.app != nil else { return }
            pendingMediaAssetIds.append(result.assetId)
            uploadProgress = nil
        } catch {
            uploadProgress = nil
            guard self.app != nil else { return }
            self.error = String(describing: error)
        }
    }

    private var uploading = false

    public var isUploading: Bool { uploading }
}
