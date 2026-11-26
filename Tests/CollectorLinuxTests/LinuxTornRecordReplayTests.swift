import ClaudeVisualizerCore
import Foundation
import VisualizerCollectorKit
import XCTest

/// #137: Blob World showed a live Claude session leave and come back, again
/// and again. Claude Code rewrites `sessions/<pid>.json` in place on every
/// status change (truncate, then write); a scan that read the file in
/// between found it empty or cut off and dropped the session for that scan.
/// These replays drive the real Claude reader through such scans: the same
/// live session must be one continuous row (one blob), with no remove/add
/// pair, and a session that really ended must still leave.
final class LinuxTornRecordReplayTests: XCTestCase {
    private static let sessionId = "a1b2c3d4-0000-4000-8000-000000000137"
    private static let pid: Int32 = 7137

    private var home: ToolHome!
    private var folder: String!

    override func setUpWithError() throws {
        home = try ToolHome()
        folder = try home.makeWorkFolder("gamma-project")
        try home.copy("claude/beta-unknown-model.jsonl",
                      to: home.transcript(cwd: folder, sessionId: Self.sessionId))
    }

    override func tearDown() {
        home?.remove()
        home = nil
    }

    private var record: URL { home.toolRoot.appendingPathComponent("sessions/\(Self.pid).json") }

    private var liveProcess: FixedProcessTable {
        FixedProcessTable([CollectorProcess(pid: Self.pid, parentPID: 100, startedAt: ToolHome.date("2026-09-22T09:59:59Z"))])
    }

    /// What one scan finds in the record file.
    private enum Scan: CustomStringConvertible {
        /// Claude Code finished writing this status.
        case complete(String)
        /// Truncated, the new JSON not written yet.
        case empty
        /// Part of the new JSON written.
        case cutOff

        var description: String {
            switch self {
            case .complete(let status): return "complete \(status)"
            case .empty: return "empty"
            case .cutOff: return "cut off"
            }
        }
    }

    private func writeComplete(status: String) throws {
        try home.writeClaudeSession(pid: Self.pid, sessionId: Self.sessionId, cwd: folder,
                                    startedAt: "2026-09-22T10:00:00Z", status: status,
                                    updatedAt: "2026-09-22T10:00:10Z")
    }

    private func put(_ scan: Scan) throws {
        switch scan {
        case .complete(let status):
            try writeComplete(status: status)
        case .empty:
            try home.write("", to: record)
        case .cutOff:
            try writeComplete(status: "busy")
            let whole = try Data(contentsOf: record)
            try home.write(String(decoding: whole.prefix(whole.count / 2), as: UTF8.self), to: record)
        }
    }

    /// Runs `scans` through one reader (the daemon keeps one) and returns
    /// the root ids of each scan.
    private func replay(_ scans: [Scan], processes: (Int) -> ProcessTable) throws -> [Set<String>] {
        let reader = ClaudeCodeCollector(claudeRoot: home.toolRoot, timeZone: ToolHome.utc)
        return try scans.enumerated().map { index, scan in
            try put(scan)
            let reading = try reader.collect(processes: processes(index),
                                             now: ToolHome.now.addingTimeInterval(TimeInterval(3 * index)))
            return Set(reading.sessions.map(\.id))
        }
    }

    private static func removeAddPairs(_ rosters: [Set<String>]) -> (removed: Int, added: Int) {
        zip(rosters, rosters.dropFirst()).reduce(into: (removed: 0, added: 0)) { total, pair in
            total.removed += pair.0.subtracting(pair.1).count
            total.added += pair.1.subtracting(pair.0).count
        }
    }

    func testLiveSessionStaysOneContinuousRootWhileItsRecordIsRewritten() throws {
        // The Mac's trace: the root left for 1-5 polls, in working and in
        // available, many times in five minutes.
        let scans: [Scan] = [.complete("idle"), .empty, .complete("busy"), .cutOff, .cutOff,
                             .complete("busy"), .empty, .complete("idle"), .cutOff, .empty,
                             .empty, .complete("idle")]
        let rosters = try replay(scans) { _ in self.liveProcess }
        for (index, ids) in rosters.enumerated() {
            XCTAssertEqual(ids, [Self.sessionId], "scan \(index) (\(scans[index])): the live session is a root")
        }
        let churn = Self.removeAddPairs(rosters)
        XCTAssertEqual(churn.removed, 0, "no scan removes the live session's blob")
        XCTAssertEqual(churn.added, 0, "no scan adds it again")
    }

    func testHeldOverRecordKeepsTheLastStatus() throws {
        let reader = ClaudeCodeCollector(claudeRoot: home.toolRoot, timeZone: ToolHome.utc)
        try put(.complete("busy"))
        let first = try XCTUnwrap(reader.collect(processes: liveProcess, now: ToolHome.now).sessions.first)
        try put(.empty)
        let held = try XCTUnwrap(reader.collect(processes: liveProcess, now: ToolHome.now.addingTimeInterval(3)).sessions.first)
        XCTAssertEqual(held.id, first.id)
        XCTAssertEqual(held.status, first.status, "the scan in between keeps what the last complete record said")
    }

    func testEndedSessionStillLeaves() throws {
        // The process is gone: an unfinished record is not held over.
        let gone = try replay([.complete("busy"), .empty]) { index in
            index == 0 ? self.liveProcess : FixedProcessTable([])
        }
        XCTAssertEqual(gone, [[Self.sessionId], []])

        // A pid that a newer process now holds is not the session either.
        let reused = try replay([.complete("busy"), .cutOff]) { index in
            index == 0 ? self.liveProcess
                : FixedProcessTable([CollectorProcess(pid: Self.pid, parentPID: 1, startedAt: ToolHome.now)])
        }
        XCTAssertEqual(reused, [[Self.sessionId], []])
    }

    func testRemovedOrUnusableRecordIsNotHeldOver() throws {
        let reader = ClaudeCodeCollector(claudeRoot: home.toolRoot, timeZone: ToolHome.utc)
        try put(.complete("idle"))
        XCTAssertEqual(try reader.collect(processes: liveProcess, now: ToolHome.now).sessions.map(\.id), [Self.sessionId])
        // Claude Code deletes its record when it exits.
        try FileManager.default.removeItem(at: record)
        XCTAssertEqual(try reader.collect(processes: liveProcess, now: ToolHome.now).sessions, [],
                       "a removed record is a session that ended")

        try put(.complete("idle"))
        XCTAssertEqual(try reader.collect(processes: liveProcess, now: ToolHome.now).sessions.map(\.id), [Self.sessionId])
        // A complete document that is not a record is not a write in progress.
        try home.write("{\"pid\":\(Self.pid)}", to: record)
        XCTAssertEqual(try reader.collect(processes: liveProcess, now: ToolHome.now).sessions, [],
                       "a complete record without its fields is refused, as before")
        try home.write("[]", to: record)
        XCTAssertEqual(try reader.collect(processes: liveProcess, now: ToolHome.now).sessions, [])
    }

    func testFirstReadMidRewriteWaitsForTheNextScan() throws {
        let rosters = try replay([.cutOff, .empty, .complete("busy")]) { _ in self.liveProcess }
        XCTAssertEqual(rosters, [[], [], [Self.sessionId]],
                       "with no complete record yet there is nothing to show; the session appears once")
    }
}

private extension ToolHome {
    /// The fixture tool root and transcript path, named without the dot form
    /// the release privacy scan reserves for real profile folders.
    var toolRoot: URL { claudeRoot }

    func transcript(cwd: String, sessionId: String) -> URL {
        claudeTranscript(cwd: cwd, sessionId: sessionId)
    }
}
