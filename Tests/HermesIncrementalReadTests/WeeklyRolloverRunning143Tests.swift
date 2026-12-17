import Foundation
import XCTest
import ClaudeVisualizerCore

/// #143: when a week ended, its archive and Markdown report kept an entry only
/// for the sessions that had finished. A session still running had none,
/// although its usage was in the week's totals and it was in the week's
/// session count: the past week's projects added up to less than its total,
/// a subprocess child that finished on Sunday while its parent ran on into
/// Monday stood as an entry of its own, and the ledger's fallback to the saved
/// week gave that usage no project. These tests pin the Core rule the Mac's
/// rollover uses (`WeeklyRolloverEntries`) on real transcript reads. The
/// scanner wiring is checked in Tests/RegressionTests. Synthetic data only.
final class WeeklyRolloverRunning143Tests: XCTestCase {
    /// The week that ends, and the next week's start.
    private static let endedWeekStart = utc("2026-09-14T00:00:00Z")
    private static let weekEnd = utc("2026-09-21T00:00:00Z")

    // MARK: The ended week's entries

    func testARunningParentGetsAnEntryWithOnlyTheEndedWeeksUsage() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }

        let entries = WeeklyRolloverEntries.endedWeek(closed: [f.child], running: [f.parent], weekEnd: Self.weekEnd)
        XCTAssertEqual(entries.map(\.id), ["child", "parent"], "the running parent has an entry of its own")
        XCTAssertNil(entries[1].finishedAt, "it was still running")

        let sunday = ConversationParser.parse(from: f.parentPath, weekStart: Self.endedWeekStart, weekEnd: Self.weekEnd,
                                              forceFinalizeOpenTurn: true)
        XCTAssertEqual(f.parent.tokens, sunday.weeklyTokensConsumed)
        XCTAssertGreaterThan(f.parent.tokens, 0)
        XCTAssertGreaterThan(f.parent.activeTime, 0)

        // The row the scanner held at rollover was read from the ended week's
        // start with no end: it already had Monday's usage in it.
        let unbounded = ConversationParser.parse(from: f.parentPath, weekStart: Self.endedWeekStart)
        XCTAssertGreaterThan(unbounded.weeklyTokensConsumed, f.parent.tokens,
                             "the entry stops at the week's end, the open-ended read does not")
    }

    func testAFinishedChildOfAParentThatRanOverTheWeeksEndGoesUnderIt() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }

        // Before #143 the saved week held the finished child only.
        XCTAssertEqual(WeeklySubprocessChildren.folded([f.child]).map(\.id), ["child"],
                       "with no parent entry the child stood alone")

        let entries = WeeklyRolloverEntries.endedWeek(closed: [f.child], running: [f.parent], weekEnd: Self.weekEnd)
        let shown = WeeklySubprocessChildren.folded(entries)
        XCTAssertEqual(shown.map(\.id), ["parent"], "the child is under its parent in the past week")
        XCTAssertEqual(shown[0].displayName, "visualizer")
        XCTAssertEqual(shown[0].tokens, f.parent.tokens + f.child.tokens)
        XCTAssertEqual(WeeklySubprocessChildren.sessionIds(closed: entries, live: []), ["parent"],
                       "one session, as the live week counted it")
    }

    func testTheEntriesAddUpAndNothingIsCountedTwiceInTheNewWeek() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }

        // The ended week's real usage: every response before the boundary.
        let childWeek = ConversationParser.parse(from: f.childPath, weekStart: Self.endedWeekStart, weekEnd: Self.weekEnd,
                                                 forceFinalizeOpenTurn: true)
        let parentWeek = ConversationParser.parse(from: f.parentPath, weekStart: Self.endedWeekStart, weekEnd: Self.weekEnd,
                                                  forceFinalizeOpenTurn: true)
        let entries = WeeklyRolloverEntries.endedWeek(closed: [f.child], running: [f.parent], weekEnd: Self.weekEnd)
        let sum = WeeklySummaryReconciliation.aggregateTotals(of: entries)
        XCTAssertEqual(sum.tokens, childWeek.weeklyTokensConsumed + parentWeek.weeklyTokensConsumed,
                       "the entries add up to the week's total")
        XCTAssertEqual(sum.cost, childWeek.weeklyCostUSD + parentWeek.weeklyCostUSD, accuracy: 1e-12)

        // The parent ends later in the new week: finalize reads it from the
        // new week's start. Its two entries split the transcript exactly.
        let newWeek = ConversationParser.parse(from: f.parentPath, weekStart: Self.weekEnd, forceFinalizeOpenTurn: true)
        let whole = ConversationParser.parse(from: f.parentPath, forceFinalizeOpenTurn: true)
        XCTAssertGreaterThan(newWeek.weeklyTokensConsumed, 0)
        XCTAssertEqual(f.parent.tokens + newWeek.weeklyTokensConsumed, whole.totalTokensConsumed,
                       "each response is in exactly one week")
        XCTAssertEqual(f.parent.cost + newWeek.weeklyCostUSD, whole.estimatedCostUSD, accuracy: 1e-12)
    }

    func testTheLedgersFallbackToTheSavedWeekGivesTheRunningUsageItsProject() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let entries = WeeklyRolloverEntries.endedWeek(closed: [f.child], running: [f.parent], weekEnd: Self.weekEnd)

        let before = try importedProjects(archive(totalsOf: entries, entries: [f.child]))
        XCTAssertEqual(before[""], Int64(f.parent.tokens), "before #143 the running part had no project")

        let after = try importedProjects(archive(totalsOf: entries, entries: entries))
        XCTAssertNil(after[""], "no usage without a project")
        XCTAssertEqual(after["visualizer"], Int64(f.parent.tokens))
        XCTAssertEqual(after["scripts"], Int64(f.child.tokens))
    }

    // MARK: Which running sessions get an entry

    func testAResumedSessionKeepsItsFinishedEntryOnly() {
        let finished = Self.entry("resumed", tokens: 400)
        let running = Self.entry("resumed", tokens: 900, finished: false)
        let entries = WeeklyRolloverEntries.endedWeek(closed: [finished], running: [running], weekEnd: Self.weekEnd)
        XCTAssertEqual(entries, [finished], "its transcript's week is in the finished entry already")
    }

    func testASessionStartedAfterTheWeekEndedGetsNoEntry() {
        let early = Self.entry("early", finished: false)
        let late = Self.entry("late", started: Self.weekEnd.timeIntervalSince(Self.endedWeekStart), finished: false)
        let kept = WeeklyRolloverEntries.keptRunning(closed: [], running: [early, late], weekEnd: Self.weekEnd)
        XCTAssertEqual(kept.map(\.id), ["early"], "a session started on Monday was never part of the ended week")
        XCTAssertEqual(WeeklyRolloverEntries.endedWeek(closed: [], running: [early, late], weekEnd: Self.weekEnd)
                        .map(\.id), ["early"])
    }

    func testEachRunningSessionIsKeptOnceInOrder() {
        let a = Self.entry("a", finished: false), b = Self.entry("b", finished: false)
        XCTAssertEqual(WeeklyRolloverEntries.keptRunning(closed: [], running: [b, a, b], weekEnd: Self.weekEnd)
                        .map(\.id), ["b", "a"])
    }

    func testARunningEntryCarriesTheSameFieldsAsAFinishedOne() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let stats = ConversationParser.parse(from: f.parentPath, weekStart: Self.endedWeekStart, weekEnd: Self.weekEnd,
                                             forceFinalizeOpenTurn: true)
        let agents = ClaudeUsageTotals(tokens: 7, cost: 0.25, cacheCreation: 1, cacheRead: 2, inputTokens: 3)
        let entry = WeeklyRolloverEntries.runningEntry(
            id: "parent", displayName: "visualizer", startedAt: Self.endedWeekStart, stats: stats,
            subagents: agents, workflowSpawned: 2, peakContextUsed: 50, peakContextTotal: 200,
            subprocessParentId: "grandparent")
        XCTAssertEqual(entry.tokens, stats.weeklyTokensConsumed + 7)
        XCTAssertEqual(entry.cost, stats.weeklyCostUSD + 0.25, accuracy: 1e-12)
        XCTAssertEqual(entry.cacheCreation, stats.weeklyCacheCreation + 1)
        XCTAssertEqual(entry.cacheRead, stats.weeklyCacheRead + 2)
        XCTAssertEqual(entry.inputTokens, stats.weeklyInputTokens + 3)
        XCTAssertEqual(entry.subagentsSpawned, stats.weeklySubagentsSpawned + 2)
        XCTAssertEqual(entry.activeTime, stats.weeklyActiveTime)
        XCTAssertEqual(entry.toolCounts, stats.weeklyToolCounts)
        XCTAssertEqual(entry.turnCount, stats.turns.count)
        XCTAssertEqual(entry.peakContextUsed, 50)
        XCTAssertEqual(entry.peakContextTotal, 200)
        XCTAssertEqual(entry.subprocessParentId, "grandparent")
        XCTAssertNil(entry.finishedAt)
    }

    // MARK: Fixture

    private struct Fixture {
        let folder: URL
        let parentPath: String
        let childPath: String
        /// The parent's entry as the rollover builds it: still running.
        let parent: SessionSummary
        /// The child's entry as finalize built it on Sunday.
        let child: SessionSummary
    }

    /// A parent that works on Sunday evening and again on Monday morning, and
    /// a subprocess child it started that finished on Sunday.
    private func fixture() throws -> Fixture {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("weekly-rollover-143-\(UUID().uuidString)", isDirectory: true)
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
            #"{"type":"derived-from","v":1,"sessionId":"child","sessions":[{"type":"claude_code_session","id":"parent","via":"subprocess"}]}"#,
            Self.user("2026-09-20T22:10:00.000Z"),
            Self.assistant("msg_c1", "2026-09-20T22:10:20.000Z", input: 40, write: 0, read: 0, output: 3),
        ], to: childPath)

        let parentStats = ConversationParser.parse(from: parentPath, weekStart: Self.endedWeekStart, weekEnd: Self.weekEnd,
                                                   forceFinalizeOpenTurn: true)
        let parent = WeeklyRolloverEntries.runningEntry(
            id: "parent", displayName: "visualizer", startedAt: Self.utc("2026-09-20T22:00:00Z"), stats: parentStats,
            peakContextUsed: nil, peakContextTotal: nil, subprocessParentId: parentStats.subprocessParentSessionId)
        let childStats = ConversationParser.parse(from: childPath, weekStart: Self.endedWeekStart,
                                                  forceFinalizeOpenTurn: true)
        let child = SessionSummary(
            id: "child", displayName: "scripts", startedAt: Self.utc("2026-09-20T22:10:00Z"),
            finishedAt: Self.utc("2026-09-20T22:11:00Z"),
            tokens: childStats.weeklyTokensConsumed, cost: childStats.weeklyCostUSD,
            activeTime: childStats.weeklyActiveTime, cacheCreation: childStats.weeklyCacheCreation,
            cacheRead: childStats.weeklyCacheRead, inputTokens: childStats.weeklyInputTokens, hookBlocks: 0,
            subagentsSpawned: childStats.weeklySubagentsSpawned, compactions: childStats.weeklyCompactionCount,
            toolCounts: childStats.weeklyToolCounts, turnCount: childStats.turns.count,
            peakContextUsed: nil, peakContextTotal: nil, subprocessParentId: childStats.subprocessParentSessionId)
        XCTAssertEqual(child.subprocessParentId, "parent")
        XCTAssertGreaterThan(child.tokens, 0)
        return Fixture(folder: folder, parentPath: parentPath, childPath: childPath, parent: parent, child: child)
    }

    /// A saved week in the archive's shape, its totals those of `totalsOf`.
    private func archive(totalsOf week: [SessionSummary], entries: [SessionSummary]) throws -> Data {
        let key = AccountingCalendar.weekKey(for: Self.endedWeekStart.addingTimeInterval(3 * 86_400))
        let monday = try XCTUnwrap(AccountingCalendar.mondayStart(forWeekKey: key))
        let totals = WeeklySummaryReconciliation.aggregateTotals(of: week)
        return try JSONSerialization.data(withJSONObject: [
            "weekId": key, "weekStart": monday.timeIntervalSinceReferenceDate,
            "totalTokens": totals.tokens, "totalCost": totals.cost, "totalActiveTime": totals.activeTime,
            "totalCacheRead": totals.cacheRead, "totalCacheCreation": totals.cacheCreation, "totalSessionCount": 1,
            "sessionSummaries": try JSONSerialization.jsonObject(with: JSONEncoder().encode(entries)),
        ] as [String: Any])
    }

    /// Tokens per project in the ledger's weekly fallback ("" = no project).
    private func importedProjects(_ archive: Data) throws -> [String: Int64] {
        let key = AccountingCalendar.weekKey(for: Self.endedWeekStart.addingTimeInterval(3 * 86_400))
        let plan = try UsageLedgerLegacyImport.plan(
            data: archive,
            identity: UsageLedgerLegacySourceIdentity(shape: .weeklySnapshot, lane: .claude, sourceName: "\(key).json"),
            installationID: "visualizer-test-143", importedAtMs: 1,
            options: UsageLedgerLegacyImportOptions(emitDayFacts: false, splitWeekByProject: true))
        return Dictionary(plan.facts.map { ($0.projectID ?? "", $0.counts.totalTokens ?? 0) }, uniquingKeysWith: +)
    }

    private static func entry(_ id: String, tokens: Int = 100, started: TimeInterval = 3_600,
                              finished: Bool = true) -> SessionSummary {
        SessionSummary(
            id: id, displayName: "project", startedAt: endedWeekStart.addingTimeInterval(started),
            finishedAt: finished ? endedWeekStart.addingTimeInterval(started + 600) : nil,
            tokens: tokens, cost: 1, activeTime: 60, cacheCreation: 0, cacheRead: 0, inputTokens: 5,
            hookBlocks: 0, compactions: 0, toolCounts: [:], turnCount: 1, peakContextUsed: nil, peakContextTotal: nil)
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
