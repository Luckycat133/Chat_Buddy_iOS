import Foundation

/// Type-erased JSON value that encodes as *real* JSON.
///
/// Shared by structured request bodies, realtime payloads and sync row
/// payloads so all three paths preserve nested JSON values consistently.
public nonisolated enum AnyJSON: Codable, Sendable, Equatable, Hashable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([AnyJSON])
    case object([String: AnyJSON])

    /// Lossy conversion from arbitrary values (JSONSerialization-compatible
    /// shapes plus scalars). Unrecognized values degrade to their string
    /// description instead of throwing.
    public static func from(_ value: Any) -> AnyJSON {
        switch value {
        case let v as Bool:
            return .bool(v) // Bool before Int: Bool bridges to NSNumber
        case let v as Int:
            return .number(Double(v))
        case let v as Double:
            return .number(v)
        case let v as String:
            return .string(v)
        case let v as [Any]:
            return .array(v.map(from))
        case let v as [String: Any]:
            return .object(v.mapValues(from))
        default:
            return .string(String(describing: value))
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let v = try? container.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? container.decode(Double.self) {
            self = .number(v)
        } else if let v = try? container.decode(String.self) {
            self = .string(v)
        } else if let v = try? container.decode([AnyJSON].self) {
            self = .array(v)
        } else if let v = try? container.decode([String: AnyJSON].self) {
            self = .object(v)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "unsupported JSON value",
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let v):
            try container.encode(v)
        case .number(let v):
            try container.encode(v)
        case .string(let v):
            try container.encode(v)
        case .array(let v):
            try container.encode(v)
        case .object(let v):
            try container.encode(v)
        }
    }

    /// Deterministically encoded UTF-8 JSON bytes with sorted object keys.
    public func canonicalJSONData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// Deterministically encoded JSON text (including quoted strings and `null`).
    public func canonicalJSONString() throws -> String {
        String(decoding: try canonicalJSONData(), as: UTF8.self)
    }

    /// Returns scalar strings verbatim and canonicalizes non-string JSON values
    /// (objects, arrays, numbers, booleans, null) to sorted-key JSON text.
    public func canonicalStringOrJSON() throws -> String {
        switch self {
        case .string(let text):
            return text
        default:
            return try canonicalJSONString()
        }
    }

    /// Maps JSON `null` to `nil`, scalar strings verbatim, and structured
    /// values to canonical JSON text for nullable string-backed cache columns.
    public func optionalCanonicalStringOrJSON() throws -> String? {
        if case .null = self { return nil }
        return try canonicalStringOrJSON()
    }
}
