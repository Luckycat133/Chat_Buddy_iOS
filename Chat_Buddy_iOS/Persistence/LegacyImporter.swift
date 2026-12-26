import Foundation

/// One-shot importer for the legacy UserDefaults arrays used by the
/// pre-cloud `ChatStore`, `MomentsStore`, and `CharacterMemory`.
///
/// Per skill §"Replace local authority with cache":
///   - detect
///   - preview counts
///   - map persona IDs to template IDs
///   - upload normalized import batch via `/v1/account/import`
///   - show result
///   - mark migration complete
///
/// Per skill §"Never upload":
///   - do not upload stored API credentials
///   - never upload hidden AI transcripts
///   - the importer only forwards user-visible history.
public final class LegacyImporter {
    public struct LegacySnapshot: Sendable, Equatable {
        public let conversations: Int
        public let messages: Int
        public let moments: Int
        public let memories: Int
        public let contacts: Int
    }

    private let defaults: UserDefaults

    /// Non-isolated teardown on purpose.
    ///
    /// The project runs with `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, so
    /// this type's deinit would otherwise be an *isolated* deinit: Swift
    /// defers it onto the main actor's executor, and releasing the instance
    /// from an async test frame then freed it twice
    /// ("malloc: pointer being freed was not allocated", CI run 40057054236).
    /// The type only reads `UserDefaults`, so there is nothing that needs the
    /// main actor at teardown time.
    nonisolated deinit {}

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Read-only inventory of legacy storage. Used to render the
    /// "Import previous data?" UI before any destructive action.
    ///
    /// The legacy runtime persists through `StorageService`, which stores
    /// JSON `Data` under `chat-buddy:`-prefixed keys ("chatSessions",
    /// "moments", "memories", "friends.groups"). The former keys here
    /// ("chatStore.conversations.count" etc.) were written by nothing in
    /// the whole project, so `hasLegacyData` was always false.
    public func snapshot() -> LegacySnapshot {
        let sessionStats = countSessionsAndMessages("chat-buddy:chatSessions")
        return LegacySnapshot(
            conversations: sessionStats.conversations,
            messages: sessionStats.messages,
            moments: countElements("chat-buddy:moments"),
            memories: countElements("chat-buddy:memories"),
            contacts: countElements("chat-buddy:friends.groups"),
        )
    }

    private struct SessionStats {
        let conversations: Int
        let messages: Int
    }

    /// Parse `chat-buddy:chatSessions` once to compute both conversation and
    /// embedded message counts without redundant JSON decoding.
    private func countSessionsAndMessages(_ key: String) -> SessionStats {
        guard let data = defaults.data(forKey: key),
              let object = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return SessionStats(conversations: 0, messages: 0)
        }

        let sessions: [[String: Any]]
        if let array = object as? [[String: Any]] {
            sessions = array
        } else if let wrapper = object as? [String: Any] {
            let wrapperKeys = ["sessions", "conversations", "items", "data"]
            if let prioritized = wrapperKeys.lazy.compactMap({ wrapper[$0] as? [[String: Any]] }).first {
                sessions = prioritized
            } else if let fallbackKey = wrapper.keys.sorted().first(where: { wrapper[$0] is [[String: Any]] }),
                      let embedded = wrapper[fallbackKey] as? [[String: Any]] {
                sessions = embedded
            } else {
                return SessionStats(conversations: wrapper.count, messages: 0)
            }
        } else if let array = object as? [Any] {
            return SessionStats(conversations: array.count, messages: 0)
        } else {
            return SessionStats(conversations: 0, messages: 0)
        }

        let messageKeys = ["messages", "items", "entries", "history"]
        var messageCount = 0
        for session in sessions {
            for candidateKey in messageKeys {
                if let list = session[candidateKey] as? [Any] {
                    messageCount += list.count
                    break
                }
            }
        }
        return SessionStats(conversations: sessions.count, messages: messageCount)
    }

    /// Count top-level array/dictionary elements of a JSON payload stored
    /// in UserDefaults. Avoids coupling the importer to legacy Codable types.
    private func countElements(_ key: String) -> Int {
        guard let data = defaults.data(forKey: key) else { return 0 }
        let object = try? JSONSerialization.jsonObject(with: data, options: [])
        if let array = object as? [Any] { return array.count }
        if let dict = object as? [String: Any] { return dict.count }
        return 0
    }

    /// True when there is anything worth importing.
    public var hasLegacyData: Bool {
        if defaults.data(forKey: "chat-buddy:chatSessions") != nil
            || defaults.data(forKey: "chat-buddy:moments") != nil
            || defaults.data(forKey: "chat-buddy:memories") != nil
            || defaults.data(forKey: "chat-buddy:friends.groups") != nil {
            return true
        }
        let snap = snapshot()
        return snap.conversations + snap.messages + snap.moments + snap.memories + snap.contacts > 0
    }

    /// Read the raw legacy payloads for import. Returns only the four
    /// user-visible history keys; API credential keys are deliberately
    /// never read here.
    public func readLegacyPayloads() -> (
        chatSessions: Data?, moments: Data?, memories: Data?, contacts: Data?,
    ) {
        (
            defaults.data(forKey: "chat-buddy:chatSessions"),
            defaults.data(forKey: "chat-buddy:moments"),
            defaults.data(forKey: "chat-buddy:memories"),
            defaults.data(forKey: "chat-buddy:friends.groups"),
        )
    }

    /// Build the normalized upload batch. Structurally excludes
    /// credentials via `LegacyImportPayloadBuilder.sanitized`.
    public func buildImportBatch() -> LegacyImportPayloadBuilder.Batch {
        let payloads = readLegacyPayloads()
        return LegacyImportPayloadBuilder.build(
            chatSessionsData: payloads.chatSessions,
            momentsData: payloads.moments,
            memoriesData: payloads.memories,
            contactsData: payloads.contacts,
        )
    }

    /// Erase legacy keys after a successful import or an explicit "skip".
    ///
    /// CONTRACT: call this ONLY after the import flow has completed
    /// successfully (or the user explicitly declined import).
    /// The legacy keys are the import source; deleting them first loses
    /// user history forever. (signOut must NOT call this — see
    /// `CloudAppState.signOut`.) API credentials (apiConfig/apiProfiles)
    /// are intentionally preserved: never uploaded, never auto-deleted.
    public func eraseLegacyKeys() {
        let legacyKeys = [
            "chat-buddy:chatSessions",
            "chat-buddy:moments",
            "chat-buddy:memories",
            "chat-buddy:friends.groups",
            "chat-buddy:friends.meta",
        ]
        for key in legacyKeys {
            defaults.removeObject(forKey: key)
        }
        // Older ad-hoc prefixes, kept for backward safety while preserving API credentials.
        let legacyPrefixes = [
            "chatStore.",
            "momentsStore.",
            "memoryStore.",
            "contactsStore.",
        ]
        let protectedMarkers = ["apiconfig", "apiprofiles", "apikey"]
        let mirror = defaults.dictionaryRepresentation()
        for key in mirror.keys {
            let lower = key.lowercased()
            if protectedMarkers.contains(where: { lower.contains($0) }) {
                continue
            }
            if legacyPrefixes.contains(where: { key.hasPrefix($0) }) {
                defaults.removeObject(forKey: key)
            }
        }
    }
}