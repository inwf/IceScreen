import XCTest
@testable import IceCore

final class MediaRequestTests: XCTestCase {
    func testCommandProtocolPreservesJSONKeysAndActionNames() throws {
        let pairs: [(String, MediaRequest)] = [
            (#"{"action":"refresh"}"#, .refresh),
            (#"{"id":"a","action":"toggle"}"#, .control(id: "a", action: .toggle)),
            (#"{"id":"a","action":"next"}"#, .control(id: "a", action: .next)),
            (#"{"id":"a","action":"previous"}"#, .control(id: "a", action: .previous)),
            (#"{"id":"a","action":"seek","position":4.25}"#, .control(id: "a", action: .seek(4.25)))
        ]
        for (json, request) in pairs {
            let data = Data(json.utf8)
            XCTAssertEqual(try JSONDecoder().decode(MediaRequest.self, from: data), request)
            let encoded = try JSONEncoder().encode(request)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? NSDictionary,
                           try JSONSerialization.jsonObject(with: encoded) as? NSDictionary)
        }
    }

    func testMalformedMediaCommandsAreRejected() {
        for raw in [#"{"action":"seek","id":"a"}"#, #"{"action":"seek","id":"a","position":-1}"#,
                    #"{"action":"toggle"}"#, #"{"action":"unknown","id":"a"}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(MediaRequest.self, from: Data(raw.utf8)))
        }
        for position: Double in [-1, .nan, .infinity] {
            XCTAssertThrowsError(try JSONEncoder().encode(MediaRequest.control(id: "a", action: .seek(position))))
        }
    }

    func testRedundantPollsAreSilentButChangesAndRefreshAreDelivered() {
        var feed = MediaSnapshotFeed()
        XCTAssertEqual(feed.changes([]), [])
        XCTAssertNil(feed.changes([]))
        var song = MediaSnapshot(id: "b", pid: 5, bundleID: "music", title: "A", duration: 32,
                                 elapsed: 5, timestamp: 10, rate: 0, canSeek: true)
        var other = song
        other.id = "a"
        XCTAssertEqual(feed.changes([song, other]), [other, song])
        for _ in 0..<1_000 {
            song.timestamp += 2
            XCTAssertNil(feed.changes([other, song]))
        }
        song.elapsed = 8
        XCTAssertNotNil(feed.changes([song, other]))
        song.rate = 1
        XCTAssertNotNil(feed.changes([song, other]))
        song.timestamp += 2
        XCTAssertNotNil(feed.changes([song, other]))
        feed.reset()
        XCTAssertNotNil(feed.changes([song, other]))
        XCTAssertEqual(feed.changes([]), [])
    }
}
