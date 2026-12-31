import Foundation
import XCTest
@testable import Chat_Buddy_iOS

/// Literal cursor strings emitted by Chat_Buddy's server/services/sync-cursor.ts.
/// Do not implement a second codec here: iOS must treat these as opaque strings.
enum WebSyncCursorFixtures {
    // {eventId: 00000000-0000-0000-0000-000000000000, occurredAt: 0001-01-01T00:00:00.000Z}
    static let initial = "eyJldmVudElkIjoiMDAwMDAwMDAtMDAwMC0wMDAwLTAwMDAtMDAwMDAwMDAwMDAwIiwib2NjdXJyZWRBdCI6IjAwMDEtMDEtMDFUMDA6MDA6MDAuMDAwWiJ9"
    // {eventId: 11111111-1111-4111-8111-111111111111, occurredAt: 2026-12-31T01:02:03.123Z}
    static let milliseconds = "eyJldmVudElkIjoiMTExMTExMTEtMTExMS00MTExLTgxMTEtMTExMTExMTExMTExIiwib2NjdXJyZWRBdCI6IjIwMjYtMTItMzFUMDE6MDI6MDMuMTIzWiJ9"
    // Distinct PostgreSQL sort keys within the same JavaScript millisecond.
    // {eventId: 22222222-2222-4222-8222-222222222222, occurredAt: 2026-12-31T01:02:03.123001Z}
    static let microseconds1 = "eyJldmVudElkIjoiMjIyMjIyMjItMjIyMi00MjIyLTgyMjItMjIyMjIyMjIyMjIyIiwib2NjdXJyZWRBdCI6IjIwMjYtMTItMzFUMDE6MDI6MDMuMTIzMDAxWiJ9"
    // {eventId: 33333333-3333-4333-8333-333333333333, occurredAt: 2026-12-31T01:02:03.123002Z}
    static let microseconds2 = "eyJldmVudElkIjoiMzMzMzMzMzMtMzMzMy00MzMzLTgzMzMtMzMzMzMzMzMzMzMzIiwib2NjdXJyZWRBdCI6IjIwMjYtMTItMzFUMDE6MDI6MDMuMTIzMDAyWiJ9"

    static func envelope(cursor: String, eventId: String? = nil, hasMore: Bool = false) throws -> Data {
        // Web keeps event payload timestamps at millisecond precision; only
        // the opaque pagination cursor carries the exact timestamp.
        let upserts: [[String: Any]] = eventId.map { id in
            [[
                "table": "world_events",
                "id": id,
                "payload": [
                    "id": id, "socialGraphId": "graph-1",
                    "type": "message_sent", "actorId": "actor-1",
                    "occurredAt": "2026-12-31T01:02:03.123Z",
                    "visibilityPolicy": ["conversation": ["conv-1"]],
                ],
            ]]
        } ?? []
        let envelope: [String: Any] = [
            "cursor": cursor,
            "upserts": upserts,
            "tombstones": [Any](),
            "serverTime": "2026-12-31T01:02:04.000Z",
            "hasMore": hasMore,
        ]
        return try JSONSerialization.data(withJSONObject: envelope)
    }
}

/// Exercise the production DTO and endpoint rather than a mirrored codec.
@MainActor
final class SyncCursorCodecTests: XCTestCase {
    func testServerTokensStayOpaqueAcrossEnvelopeAndEndpoint() throws {
        let tokens = [
            WebSyncCursorFixtures.initial, WebSyncCursorFixtures.milliseconds,
            WebSyncCursorFixtures.microseconds1, WebSyncCursorFixtures.microseconds2,
        ]
        for token in tokens {
            let envelope = try JSONDecoder.iso8601WithFractional.decode(
                SyncCoordinator.ServerEnvelope.self,
                from: WebSyncCursorFixtures.envelope(cursor: token),
            )
            XCTAssertEqual(envelope.cursor, token)
            let endpoint = Endpoints.sync(cursor: envelope.cursor)
            XCTAssertEqual(endpoint.path, "/v1/sync")
            XCTAssertEqual(endpoint.query["cursor"], token)
        }
    }

    func testNoLowerBoundOmitsCursorQuery() {
        XCTAssertNil(Endpoints.sync(cursor: nil).query["cursor"])
    }
}
