import Foundation

/// Verified server window collected for one archive-merged conversation before
/// any local SwiftData tombstones or cache rows are mutated.
nonisolated struct VerifiedArchiveConversationWindow: Sendable {
    let conversationId: String
    let summary: ConversationRepository.ConversationListItem?
    let fence: ConversationRestoreFence?
    let messages: [RemoteMessageDTO]
}

/// Pure `Sendable` network-window collector for confirmed archive merges.
/// Buffers all recovery summaries and bounded message pages before handing
/// verified payloads back to `@MainActor` `ArchiveMergeApplier`.
nonisolated enum ArchiveMergeReconciler {
    static let maxRecoveryConversations = 100

    static func collectVerifiedWindows(
        conversationIds: [String],
        starts: [String: Int],
        restored: Set<String>,
        fences: [String: ConversationRestoreFence],
        lifetime: CloudAccountLifetime?,
        fetchSummaries: @Sendable (APIEndpoint) async throws -> [ConversationRepository.ConversationListItem],
        fetchMessages: @Sendable (String, Int, Int) async throws -> [RemoteMessageDTO],
    ) async throws -> [VerifiedArchiveConversationWindow] {
        try lifetime?.check()
        var summaries: [ConversationRepository.ConversationListItem] = []
        if restored.count < conversationIds.count {
            summaries = try await fetchSummaries(Endpoints.conversations)
        }
        if !restored.isEmpty {
            guard restored.count <= maxRecoveryConversations,
                  restored.allSatisfy({ UUID(uuidString: $0) != nil }) else {
                throw URLError(.cannotParseResponse)
            }
            let rebuilt = try await fetchSummaries(
                Endpoints.conversations(archiveRecoveryIDs: Array(restored)),
            )
            guard Set(rebuilt.map(\.id)) == restored, rebuilt.count == restored.count else {
                throw URLError(.cannotParseResponse)
            }
            summaries.removeAll { restored.contains($0.id) }
            summaries.append(contentsOf: rebuilt)
        }

        var verified: [VerifiedArchiveConversationWindow] = []
        verified.reserveCapacity(conversationIds.count)
        for id in conversationIds {
            guard let firstSequence = starts[id] else {
                throw URLError(.cannotParseResponse)
            }
            let summary = summaries.first { $0.id == id }
            let fence = fences[id]
            if fence != nil, summary.map({ RemoteConversationType(serverValue: $0.type).isDirect }) != true {
                throw URLError(.cannotParseResponse)
            }
            let cursor = ConversationPageCursor(
                conversationId: id,
                startSequence: firstSequence,
                limit: ConversationPageCursor.restorePageLimit,
            )
            let rows = try await cursor.collectWindow { pageStart, pageLimit in
                try lifetime?.check()
                return try await fetchMessages(id, pageStart, pageLimit)
            }
            verified.append(
                VerifiedArchiveConversationWindow(
                    conversationId: id,
                    summary: summary,
                    fence: fence,
                    messages: rows,
                ),
            )
        }
        return verified
    }
}
