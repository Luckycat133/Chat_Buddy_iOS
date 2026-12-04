import Foundation

/// Sequence-cursor state machine for paged conversation message reads and
/// bounded archive-restore readback windows.
///
/// Centralizes page invariants previously split between `CloudChatViewModel`
/// and `ConversationRepository`:
///   - `startSequence >= 0` and `page.count <= limit`
///   - every row belongs to `conversationId`
///   - strictly ascending `sequence` from `startSequence`
///   - no duplicate message IDs within a page or across already-loaded pages
///   - safe `last + 1` progression without `Int.max` overflow
public nonisolated struct ConversationPageCursor: Sendable, Equatable {
    public static let livePageLimit = 50
    public static let restorePageLimit = 200
    public static let maxRestorePages = 50

    public let conversationId: String
    public let limit: Int
    public private(set) var nextSequence: Int?
    public private(set) var seenMessageIDs: Set<String>

    public init(
        conversationId: String,
        startSequence: Int,
        limit: Int = Self.restorePageLimit,
        seenMessageIDs: Set<String> = [],
    ) {
        self.conversationId = conversationId
        self.limit = limit
        self.nextSequence = startSequence
        self.seenMessageIDs = seenMessageIDs
    }

    /// Validate `page` against `explicitStart` (or the current `nextSequence`)
    /// and return the advanced cursor value without mutating `self` on failure.
    public func advancing(
        with page: [RemoteMessageDTO],
        from explicitStart: Int? = nil,
    ) throws -> ConversationPageCursor {
        let start = explicitStart ?? nextSequence
        guard let start, start >= 0, limit > 0, page.count <= limit else {
            throw URLError(.cannotParseResponse)
        }
        var updatedSeen = seenMessageIDs
        var previousSequence = start - 1
        for message in page {
            guard message.conversationId == conversationId,
                  message.sequence > previousSequence,
                  updatedSeen.insert(message.id).inserted else {
                throw URLError(.cannotParseResponse)
            }
            previousSequence = message.sequence
        }

        let following: Int?
        if page.count == limit {
            guard let last = page.last?.sequence, last < Int.max else {
                throw URLError(.cannotParseResponse)
            }
            following = last + 1
        } else {
            following = nil
        }

        var next = self
        next.nextSequence = following
        next.seenMessageIDs = updatedSeen
        return next
    }

    /// Stateless single-page cursor helper for callers validating one slice.
    public static func nextSequence(
        for page: [RemoteMessageDTO],
        conversationId: String,
        start: Int,
        limit: Int,
        seenMessageIDs: Set<String> = [],
    ) throws -> Int? {
        try ConversationPageCursor(
            conversationId: conversationId,
            startSequence: start,
            limit: limit,
            seenMessageIDs: seenMessageIDs,
        )
        .advancing(with: page, from: start)
        .nextSequence
    }

    /// Buffer a complete server message window across at most `maxPages` pages.
    /// Fails closed if the window does not terminate within `maxPages`, so an
    /// incomplete readback never partially clears a conversation tombstone.
    public func collectWindow(
        maxPages: Int = Self.maxRestorePages,
        fetchPage: @Sendable (Int, Int) async throws -> [RemoteMessageDTO],
    ) async throws -> [RemoteMessageDTO] {
        guard maxPages > 0 else { throw URLError(.cannotParseResponse) }
        var cursor = self
        var collected: [RemoteMessageDTO] = []
        for _ in 0..<maxPages {
            guard let pageStart = cursor.nextSequence else {
                return collected
            }
            let page = try await fetchPage(pageStart, cursor.limit)
            cursor = try cursor.advancing(with: page, from: pageStart)
            collected.append(contentsOf: page)
            if cursor.nextSequence == nil {
                return collected
            }
        }
        throw URLError(.cannotParseResponse)
    }
}
