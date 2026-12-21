import Foundation
@testable import HerdrKit
import Testing

/// `JSONValue.parse` must equal decoding through the `Decodable` conformance, which it replaces for speed.
@Suite struct JSONValueTests {
    private func decoded(_ json: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    }

    @Test(arguments: [
        "true", "false", "null", "0", "-1", "1.0", "1.5", "-0.25", "1e3", "2.5e-3", "1E400",
        "9223372036854775807", "-9223372036854775808", "9223372036854775808", "18446744073709551616",
        "9007199254740993", "1.7976931348623157e308", "0.1", #""text""#, #""1""#, #""true""#, #""é\n😀""#,
        "[]", "{}", "[1, true, 1.5, null, \"a\", [0], {\"k\": false}]",
        #"{"id":1873245873465873465,"ratio":0.5,"ok":true,"none":null,"nested":{"list":[1,2.0,"x"]}}"#,
    ])
    func parseEqualsDecodable(_ json: String) throws {
        let parsed = try? JSONValue.parse(Data(json.utf8))
        #expect(parsed == (try? decoded(json)), "\(json)")
    }

    @Test func keepsIntegersAndBooleansApart() throws {
        #expect(try JSONValue.parse(Data("[1, true, 0, false, 1.0]".utf8)) == [.int(1), .bool(true), .int(0), .bool(false), .int(1)])
        #expect(try JSONValue.parse(Data("9223372036854775807".utf8)) == .int(Int.max))
    }

    @Test func rejectsInvalidJSON() {
        #expect(throws: (any Error).self) { try JSONValue.parse(Data("{".utf8)) }
        #expect(throws: (any Error).self) { try JSONValue.parse(Data("not json".utf8)) }
    }
}
