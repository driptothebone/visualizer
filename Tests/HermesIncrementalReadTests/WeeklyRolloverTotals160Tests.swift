import Foundation
import XCTest
@_spi(LedgerOracle) import ClaudeVisualizerCore

/// #160: at rollover the Claude Code lane saved the usage ledger's weekly
/// totals as the ended week's. The full-scan timer moves the ledger to the
/// new week just before the scan that rolls the week over, so those totals
/// were empty (the published totals are cleared) or the new week's first
/// minutes. #143 made the saved totals the sum of the saved week's own
/// entries (`WeeklyRolloverEntries.savedWeek`); these tests pin that for the
/// two ledger states #160 names, and what the ledger's fallback does with a
/// week an older build saved wrong. The app wiring (no ledger totals at the
/// Claude Code rollover, "last week" = the saved total) is checked in
/// Tests/RegressionTests/WeeklyRolloverRunning143Tests.swift. Synthetic data
/// only; every store and folder is temporary.
final class WeeklyRolloverTotals160Tests: XCTestCase {
    private static let endedWeekStart = utc("2026-09-14T00:00:00Z")
    private static let weekEnd = utc("2026-09-21T00:00:00Z")
    private static let installation = "visualizer-test-160"

    // MARK: The ledger has already moved to the new week

    /// What the released lane saved, for each ledger state at the rollover
    /// scan, beside what the ended week really used and what is saved now.
    func testTheSavedWeekIsTheEndedWeeksOwnWhateverWeekTheLedgerShows() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }

        // The ended week's real usage: every response before Monday 00:00,
        // in every transcript of the week.
        let endedWeek = [f.childPath, f.parentPath].reduce(0) { sum, path in
            sum + ConversationParser.parse(from: path, weekStart: Self.endedWeekStart, weekEnd: Self.weekEnd,
                                           forceFinalizeOpenTurn: true).weeklyTokensConsumed
        }
        // The two values the ledger's weekly totals can hold at that scan.
        let cleared = 0
        let newWeeksFirstMinutes = ConversationParser.parse(from: f.parentPath, weekStart: Self.weekEnd,
                                                            forceFinalizeOpenTurn: true).weeklyTokensConsumed
        XCTAssertGreaterThan(newWeeksFirstMinutes, 0)
        for ledger in [cleared, newWeeksFirstMinutes] {
            XCTAssertNotEqual(ledger, endedWeek, "the released lane saved the wrong week's total")
        }

        let saved = WeeklyRolloverEntries.savedWeek(closed: [f.child], running: [f.parent], weekEnd: Self.weekEnd,
                                                    hookBlocks: 0)
        XCTAssertEqual(saved.tokens, endedWeek, "the saved week holds the ended week's own tokens")
        XCTAssertEqual(saved.tokens, f.child.tokens + f.parent.tokens)
        XCTAssertEqual(saved.activeTime, f.child.activeTime + f.parent.activeTime, accuracy: 1e-9)
        XCTAssertEqual(saved.cost, f.child.cost + f.parent.cost, accuracy: 1e-12)
        XCTAssertGreaterThan(saved.activeTime, 0)
    }

    /// The bytes the fixed rollover writes go through the ledger's fallback
    /// importer whole: each project keeps its tokens, nothing is left without
    /// a project, and the week is a fallback only (it never stands in for its
    /// transcripts).
    func testAWeekSavedByTheFixedRolloverPassesTheLedgersImport() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let saved = WeeklyRolloverEntries.savedWeek(closed: [f.child], running: [f.parent], weekEnd: Self.weekEnd,
                                                    hookBlocks: 0)
        let outcome = try importWeek(archive(tokens: saved.tokens, activeTime: saved.activeTime, cost: saved.cost,
                                             entries: saved.entries, marked: true), folder: f.folder)
        XCTAssertEqual(outcome.outcome.imported, 1)
        XCTAssertEqual(outcome.outcome.failed, [])
        XCTAssertEqual(outcome.outcome.weeksWithUsage, [Self.weekKey])
        XCTAssertEqual(outcome.outcome.weeksStandingInForTranscripts, [], "a fallback, never in place of transcripts")
        XCTAssertEqual(outcome.projects, ["scripts": Int64(f.child.tokens), "visualizer": Int64(f.parent.tokens)])
    }

    // MARK: Weeks an older build saved

    /// A week the released lane saved while the ledger was cleared: its
    /// finished entry is larger than its stored total of 0. The fallback
    /// rejects the whole file, so nothing is imported for that week and it
    /// never stands in for its transcripts. The week stays unavailable in the
    /// fallback; no total is made up for it. The file is not changed.
    func testAnOlderBuildsWeekSavedWithTheClearedTotalsIsRejectedNotGuessed() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let bytes = try archive(tokens: 0, activeTime: 0, cost: 0, entries: [f.child], marked: false)
        let result = try importWeek(bytes, folder: f.folder)
        XCTAssertEqual(result.outcome.imported, 0)
        XCTAssertEqual(result.outcome.failed, ["\(Self.weekKey).json"])
        XCTAssertEqual(result.outcome.weeksWithUsage, [])
        XCTAssertEqual(result.outcome.weeksStandingInForTranscripts, [])
        XCTAssertEqual(result.projects, [:], "no week fact at all, not a zero")
        XCTAssertEqual(try Data(contentsOf: result.file), bytes, "the saved file is read only")
    }

    // MARK: Fixture

    private static var weekKey: String {
        AccountingCalendar.weekKey(for: endedWeekStart.addingTimeInterval(3 * 86_400))
    }

    private struct Fixture {
        let folder: URL
        let parentPath: String
        let childPath: String
        /// Still running at the week's end, read over the ended week only.
        let parent: SessionSummary
        /// Finished on Sunday.
        let child: SessionSummary
    }

    /// A session that works on Sunday evening and on Monday morning, and one
    /// in another project that finished on Sunday.
    private func fixture() throws -> Fixture {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("weekly-rollover-160-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let parentPath = folder.appendingPathComponent("parent.jsonl").path
        try write([
            Self.user("2026-09-20T22:00:00.000Z"),
            Self.assistant("msg_p1", "2026-09-20T22:00:30.000Z", input: 100, write: 10, read: 20, output: 5),
            Self.user("2026-09-21T08:00:00.000Z"),
            Self.assistant("msg_p2", "2026-09-21T08:00:40.000Z", input: 300, write: 0, read: 50, output: 12),
        ], to: parentPath)
        let childPath = folder.appendingPathComponent("child.jsonl").path
        try write([
            Self.user("2026-09-20T21:10:00.000Z"),
            Self.assistant("msg_c1", "2026-09-20T21:10:20.000Z", input: 40, write: 0, read: 0, output: 3),
        ], to: childPath)

        let parentStats = ConversationParser.parse(from: parentPath, weekStart: Self.endedWeekStart,
                                                   weekEnd: Self.weekEnd, forceFinalizeOpenTurn: true)
        let parent = WeeklyRolloverEntries.runningEntry(
            id: "parent", displayName: "visualizer", startedAt: Self.utc("2026-09-20T22:00:00Z"), stats: parentStats,
            peakContextUsed: nil, peakContextTotal: nil)
        let childStats = ConversationParser.parse(from: childPath, weekStart: Self.endedWeekStart,
                                                  forceFinalizeOpenTurn: true)
        var child = WeeklyRolloverEntries.runningEntry(
            id: "child", displayName: "scripts", startedAt: Self.utc("2026-09-20T21:10:00Z"), stats: childStats,
            peakContextUsed: nil, peakContextTotal: nil)
        child.finishedAt = Self.utc("2026-09-20T21:11:00Z")
        XCTAssertGreaterThan(parent.tokens, 0)
        XCTAssertGreaterThan(child.tokens, 0)
        return Fixture(folder: folder, parentPath: parentPath, childPath: childPath, parent: parent, child: child)
    }

    /// A saved week in the app's archive shape. `marked` is what the fixed
    /// rollover writes (`writtenAlongsideTranscriptLedger`); older builds
    /// wrote no marker.
    private func archive(tokens: Int, activeTime: TimeInterval, cost: Double, entries: [SessionSummary],
                         marked: Bool) throws -> Data {
        let monday = try XCTUnwrap(AccountingCalendar.mondayStart(forWeekKey: Self.weekKey))
        let totals = WeeklySummaryReconciliation.aggregateTotals(of: entries)
        var object: [String: Any] = [
            "weekId": Self.weekKey, "weekStart": monday.timeIntervalSinceReferenceDate,
            "totalTokens": tokens, "totalActiveTime": activeTime, "totalCost": cost,
            "totalSessionCount": entries.count, "peakConcurrentSessions": 1, "totalHookBlocks": 0,
            "totalSubagentsSpawned": totals.subagentsSpawned, "totalCacheCreation": totals.cacheCreation,
            "totalCacheRead": totals.cacheRead, "totalCompactions": totals.compactions,
            "toolCountsAggregate": totals.toolCounts,
            "sessionSummaries": try JSONSerialization.jsonObject(with: JSONEncoder().encode(entries)),
        ]
        if marked { object[CLILedgerLegacyWeeks.transcriptLedgerMarkerKey] = true }
        return try JSONSerialization.data(withJSONObject: object)
    }

    /// Imports one saved Claude Code week through the ledger's archive import
    /// into a temporary store; returns the outcome and tokens per project
    /// ("" = no project).
    private func importWeek(_ bytes: Data, folder: URL) throws
        -> (outcome: CLILedgerLegacyWeeks.Outcome, projects: [String: Int64], file: URL) {
        let archiveFolder = folder.appendingPathComponent("weekly-reports", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveFolder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = archiveFolder.appendingPathComponent("\(Self.weekKey).json")
        try bytes.write(to: file)
        let store = try UsageLedgerStore(path: folder.appendingPathComponent("usage-ledger.db").path)
        defer { store.close() }
        try store.registerInstallation(installationID: Self.installation, machineID: "visualizer-test-160-machine",
                                       createdAtMs: 1)
        // #205: the week's two folders are repositories found on disk; a
        // saved week's folder name alone is no project.
        try store.recordRepositoriesForTesting(["scripts", "visualizer"])
        let outcome = CLILedgerLegacyWeeks.importArchive(
            directory: archiveFolder, lane: .claudeCode, installationID: Self.installation, store: store,
            importedAtMs: 1)
        let weeks = try store.query(
            UsageLedgerFilter(grain: .week, periodFrom: Self.weekKey, periodTo: Self.weekKey,
                              measurementSources: [UsageLedgerLegacyLane.claude.measurementSource]),
            grouping: [.project], limit: 20
        ).aggregates
        let projects = weeks.reduce(into: [String: Int64]()) {
            $0[$1.groupKey[0] ?? "", default: 0] += $1.counters.totalTokens ?? 0
        }
        return (outcome, projects, file)
    }

    private static func user(_ timestamp: String) -> String {
        #"{"type":"user","timestamp":"\#(timestamp)","message":{"content":"probe"}}"#
    }

    private static func assistant(_ id: String, _ timestamp: String, input: Int, write: Int, read: Int,
                                  output: Int) -> String {
        #"{"type":"assistant","timestamp":"\#(timestamp)","message":{"id":"\#(id)","model":"claude-sonnet-4-6","usage":{"input_tokens":\#(input),"cache_creation_input_tokens":\#(write),"cache_read_input_tokens":\#(read),"output_tokens":\#(output)},"content":[{"type":"text","text":"done"}]}}"#
    }

    private static func utc(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    private func write(_ lines: [String], to path: String) throws {
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: path))
    }
}
