import ClaudeVisualizerCore
import Foundation
import XCTest

/// #137: `ClaudeSessionRecordRules`, shared by the Mac scanner and the Linux
/// collector. Only a read that caught a rewrite in progress falls back to
/// the last good record, and only while that record's process is alive.
final class LinuxTornRecordRulesTests: XCTestCase {
    private struct Record: Equatable {
        let pid: Int
        let status: String?
    }

    private static func record(_ json: [String: Any]) -> Record? {
        guard let pid = json["pid"] as? Int else { return nil }
        return Record(pid: pid, status: json["status"] as? String)
    }

    private static let complete = Data(#"{"pid":7137,"status":"busy","sessionId":"alpha"}"#.utf8)

    private func classify(_ data: Data?) -> String {
        switch ClaudeSessionRecordRules.read(data, record: Self.record) {
        case .record: return "record"
        case .unfinished: return "unfinished"
        case .invalid: return "invalid"
        case .missing: return "missing"
        }
    }

    func testReadClassifiesWhatAScanCanFind() {
        XCTAssertEqual(classify(Self.complete), "record")
        XCTAssertEqual(classify(Data()), "unfinished", "truncated, nothing written yet")
        XCTAssertEqual(classify(Self.complete.prefix(20)), "unfinished", "part of the new JSON written")
        XCTAssertEqual(classify(Self.complete.dropLast()), "unfinished", "all but the closing brace")
        XCTAssertEqual(classify(Data(#"{"status":"busy"}"#.utf8)), "invalid", "complete, without a pid")
        XCTAssertEqual(classify(Data("[1]".utf8)), "invalid", "complete, not an object")
        XCTAssertEqual(classify(nil), "missing")
    }

    func testOnlyAnUnfinishedReadOfALiveProcessIsHeldOver() {
        let lastGood = Record(pid: 7137, status: "idle")
        let live: (Record) -> Bool = { _ in true }
        let ended: (Record) -> Bool = { _ in false }
        func usable(_ data: Data?, lastGood: Record?, isAlive: (Record) -> Bool) -> Record? {
            ClaudeSessionRecordRules.usableRecord(ClaudeSessionRecordRules.read(data, record: Self.record),
                                                  lastGood: lastGood, isAlive: isAlive)
        }

        XCTAssertEqual(usable(Self.complete, lastGood: lastGood, isAlive: ended), Record(pid: 7137, status: "busy"),
                       "a complete record is used as read (liveness is the caller's next check)")
        XCTAssertEqual(usable(Data(), lastGood: lastGood, isAlive: live), lastGood)
        XCTAssertEqual(usable(Self.complete.prefix(20), lastGood: lastGood, isAlive: live), lastGood)
        XCTAssertNil(usable(Data(), lastGood: lastGood, isAlive: ended), "the process is gone: the session ended")
        XCTAssertNil(usable(Data(), lastGood: nil, isAlive: live), "no complete record yet: wait for the next scan")
        XCTAssertNil(usable(nil, lastGood: lastGood, isAlive: live), "a removed record is not held over")
        XCTAssertNil(usable(Data("[]".utf8), lastGood: lastGood, isAlive: live), "a complete non-record is not held over")

        XCTAssertTrue(ClaudeSessionRecordRules.isComplete(ClaudeSessionRecordRules.read(Self.complete, record: Self.record)))
        XCTAssertFalse(ClaudeSessionRecordRules.isComplete(ClaudeSessionRecordRules.read(Data(), record: Self.record)))
    }
}
