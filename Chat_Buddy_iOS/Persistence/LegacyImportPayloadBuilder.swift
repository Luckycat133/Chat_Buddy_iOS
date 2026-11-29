import Foundation

/// Builds the one-time normalized legacy import batch. Per skill §17:
/// never uploads stored API credentials, never uploads hidden AI
/// transcripts — only user-visible history.
public enum LegacyImportPayloadBuilder {
    /// UserDefaults keys that must never appear in an import payload.
    public static let credentialKeyMarkers = [
        "apiConfig",
        "apiProfiles",
        "apiKey",
        "provider",
        " baseURL", // defensive: never serialize base URLs either
    ]

    public struct Batch: Equatable, Sendable {
        public let conversations: [[String: String]]
        public let moments: [[String: String]]
        public let memories: [[String: String]]
        public let contacts: [[String: String]]

        public var isEmpty: Bool {
            conversations.isEmpty && moments.isEmpty && memories.isEmpty && contacts.isEmpty
        }
    }

    /// Decode legacy `chat-buddy:` JSON payloads into the normalized batch.
    /// Entries whose keys look like credential storage are dropped.
    public static func build(
        chatSessionsData: Data?,
        momentsData: Data?,
        memoriesData: Data?,
        contactsData: Data?,
    ) -> Batch {
        Batch(
            conversations: sanitized(rows(chatSessionsData)),
            moments: sanitized(rows(momentsData)),
            memories: sanitized(rows(memoriesData)),
            contacts: sanitized(rows(contactsData)),
        )
    }

    /// Extract dictionary rows from a legacy JSON payload. Legacy storage
    /// persisted either a bare array of codables or a wrapper object whose
    /// member is an array; both shapes collapse into dict rows.
    static func rows(_ data: Data?) -> [[String: String]] {
        guard let data else { return [] }
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return [] }
        if let array = object as? [[String: Any]] {
            return array.compactMap(Self.row)
        }
        if let wrapper = object as? [String: Any] {
            for value in wrapper.values {
                if let array = value as? [[String: Any]] {
                    return array.compactMap(Self.row)
                }
            }
            if let single = Self.row(wrapper) { return [single] }
        }
        return []
    }

    private static func row(_ object: Any) -> [String: String]? {
        guard let dict = object as? [String: Any] else { return nil }
        var result: [String: String] = [:]
        for (key, value) in dict {
            switch value {
            case let v as String: result[key] = v
            case let v as NSNumber: result[key] = v.stringValue
            case let v as Bool: result[key] = v ? "true" : "false"
            case is NSNull: break
            default: result[key] = "\(value)"
            }
        }
        return result
    }

    /// Drop any row containing a credential-looking key.
    public static func sanitized(
        _ rows: [[String: String]],
    ) -> [[String: String]] {
        rows.filter { row in
            !row.keys.contains { key in
                credentialKeyMarkers.contains { marker in
                    key.lowercased().contains(marker.lowercased())
                }
            }
        }
    }
}
