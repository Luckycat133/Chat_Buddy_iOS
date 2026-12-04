import Foundation
import XCTest
@testable import Chat_Buddy_iOS

nonisolated final class JSONPayloadTests: XCTestCase {
    @MainActor
    func testRealtimeAndSyncPayloadsPreserveAllJSONKinds() throws {
        let fixtures = [
            #"{"message":{"id":"message-1","sequence":42},"ok":true,"tags":["x",null,2]}"#,
            #"[1,"value",false,null,{"nested":[true]}]"#,
            #""text""#,
            "42",
            "true",
            "null",
            "{}",
            "[]",
        ]
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        for fixture in fixtures {
            let bytes = Data(fixture.utf8)
            let expected = try decoder.decode(AnyJSON.self, from: bytes)
            let realtime = try decoder.decode(AnyCodableJSON.self, from: bytes)
            XCTAssertEqual(try decoder.decode(AnyJSON.self, from: Data(realtime.raw.utf8)), expected)
            XCTAssertEqual(try decoder.decode(AnyJSON.self, from: encoder.encode(realtime)), expected)
            let sync = try decoder.decode(ServerPayload.self, from: bytes)
            XCTAssertEqual(try decoder.decode(AnyJSON.self, from: sync.data), expected)
            XCTAssertEqual(try decoder.decode(AnyJSON.self, from: encoder.encode(sync)), expected)
        }
    }

    @MainActor
    func testCanonicalStringHelpersPreserveRawStringsAndSortObjectKeys() throws {
        XCTAssertNil(try AnyJSON.null.optionalCanonicalStringOrJSON())
        XCTAssertEqual(try AnyJSON.null.canonicalStringOrJSON(), "null")
        XCTAssertEqual(try AnyJSON.string(#"{"raw":1}"#).optionalCanonicalStringOrJSON(), #"{"raw":1}"#)
        let object = AnyJSON.object(["z": .number(1), "a": .bool(true)])
        XCTAssertEqual(try object.canonicalStringOrJSON(), #"{"a":true,"z":1}"#)
        XCTAssertEqual(try object.optionalCanonicalStringOrJSON(), #"{"a":true,"z":1}"#)
    }
}
