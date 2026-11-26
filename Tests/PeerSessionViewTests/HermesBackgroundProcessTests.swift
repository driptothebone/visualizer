import Foundation
import XCTest
import ClaudeVisualizerCore

/// Hermes background commands become Blob World robots (1.5.8).
final class HermesBackgroundProcessTests: XCTestCase {
    private func file(_ entries: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: entries)
    }

    private let base: [String: Any] = [
        "session_id": "proc_aaaa00000001", "command": "swift test --filter Foo",
        "pid": 4242, "pid_scope": "host", "host_start_time": 170000000000,
        "started_at": 1_700_000_000.5, "owner_task_id": "20260101_100001_aaaa0001",
        "parent_session_id": "20260101_100001_aaaa0001", "wsl_chain": false,
    ]

    func testDecodeKeepsProgramLabelNotCommand() throws {
        let entries = try XCTUnwrap(HermesBackgroundProcessRules.decode(file([base])))
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].label, "swift test")
        XCTAssertEqual(entries[0].pid, 4242)
        XCTAssertEqual(entries[0].ownerSessionIDs, ["20260101_100001_aaaa0001"])
        XCTAssertFalse(entries[0].label.contains("Foo"), "arguments never reach the label")
    }

    func testDecodeSkipsForeignScopesAndMalformedEntries() throws {
        var container = base; container["pid_scope"] = "container"; container["session_id"] = "proc_b"
        var wsl = base; wsl["wsl_chain"] = true; wsl["session_id"] = "proc_c"
        var noOwner = base; noOwner["owner_task_id"] = ""; noOwner["parent_session_id"] = NSNull(); noOwner["session_id"] = "proc_d"
        var badID = base; badID["session_id"] = "not-a-proc"
        var badPid = base; badPid["pid"] = 1; badPid["session_id"] = "proc_e"
        let entries = try XCTUnwrap(HermesBackgroundProcessRules.decode(file([container, wsl, noOwner, badID, badPid, base])))
        XCTAssertEqual(entries.map(\.id), ["proc_aaaa00000001"])
        XCTAssertNil(HermesBackgroundProcessRules.decode(Data("nope".utf8)))
        XCTAssertEqual(HermesBackgroundProcessRules.decode(Data("[]".utf8)), [])
    }

    func testDuplicateEntriesAcrossProfilesMakeOneRobot() throws {
        let entries = try XCTUnwrap(HermesBackgroundProcessRules.decode(file([base])))
        XCTAssertEqual(HermesBackgroundProcessRules.merged([entries, entries]).count, 1)
    }

    func testRecycledPidIsRejected() throws {
        let entry = try XCTUnwrap(HermesBackgroundProcessRules.decode(file([base]))?.first)
        XCTAssertTrue(HermesBackgroundProcessRules.isSameProcess(entry: entry, liveStartCentiseconds: 170000000003))
        XCTAssertFalse(HermesBackgroundProcessRules.isSameProcess(entry: entry, liveStartCentiseconds: 170000009999),
                       "a different process now owns the pid")
        XCTAssertFalse(HermesBackgroundProcessRules.isSameProcess(entry: entry, liveStartCentiseconds: nil),
                       "a dead pid is never a robot")
    }

    func testTasksAttachOnlyToOwningConversation() throws {
        var other = base; other["session_id"] = "proc_ffff"; other["owner_task_id"] = "20260101_999999_zzzz"
        other["parent_session_id"] = "20260101_999999_zzzz"
        let entries = try XCTUnwrap(HermesBackgroundProcessRules.decode(file([base, other])))
        let mine = HermesBackgroundProcessRules.tasks(for: ["20260101_100001_aaaa0001", "child"], entries: entries)
        XCTAssertEqual(mine.map(\.id), ["proc_aaaa00000001"])
        XCTAssertEqual(mine.first?.kind, "shell")
        XCTAssertEqual(mine.first?.processState, .running)
        XCTAssertTrue(HermesBackgroundProcessRules.tasks(for: ["unrelated"], entries: entries).isEmpty)
    }
}
