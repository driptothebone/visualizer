import Foundation
import XCTest
import ClaudeVisualizerCore

/// #26: the live list puts a Claude Code subprocess child under the session
/// that started it (#15), but once the child exited, weekly history gave it an
/// entry of its own (named after its temporary folder) and the week's session
/// count went up by one per child: one script that started ten children read
/// as 11 sessions. Weekly history now keeps the live list's rule after exit.
/// These tests pin the Core rule the Mac's weekly history, its session count
/// and its weekly report share, and that the weekly archive keeps every
/// session's own entry. Synthetic data only.
final class WeeklySubprocessChildren26Tests: XCTestCase {
    private static let weekStart = Date(timeIntervalSince1970: 1_790_000_000)

    private static func entry(_ id: String, name: String = "project", parent: String? = nil,
                              tokens: Int = 100, cost: Double = 1, started: TimeInterval = 0,
                              peak: Int? = nil) -> SessionSummary {
        SessionSummary(
            id: id, displayName: name, startedAt: weekStart.addingTimeInterval(started),
            finishedAt: weekStart.addingTimeInterval(started + 600),
            tokens: tokens, cost: cost, activeTime: 60, cacheCreation: 10, cacheRead: 20,
            inputTokens: 5, hookBlocks: 0, subagentsSpawned: 1, compactions: 0,
            toolCounts: ["Bash": 1], turnCount: 2, peakContextUsed: peak, peakContextTotal: peak.map { _ in 200_000 },
            subprocessParentId: parent
        )
    }

    private static func run(_ id: String, parent: String? = nil, knownAs: [String] = []) -> SubprocessChildRules.Run {
        SubprocessChildRules.Run(id: id, knownAs: knownAs, parentSessionId: parent)
    }

    private static let tenChildren = (1...10).map {
        entry("child-\($0)", name: "tmp\($0)", parent: "parent", tokens: 135, cost: 0.5, started: Double($0))
    }

    // MARK: Weekly entries

    func testTenFinishedChildrenGoUnderTheirFinishedParent() {
        let parent = Self.entry("parent", name: "visualizer", tokens: 1_000, cost: 4, peak: 90_000)
        let week = [parent] + Self.tenChildren
        let folded = WeeklySubprocessChildren.folded(week)

        XCTAssertEqual(folded.map(\.id), ["parent"], "no tmp entries: the children are under their parent")
        let row = folded[0]
        XCTAssertEqual(row.displayName, "visualizer")
        XCTAssertEqual(row.tokens, 1_000 + 10 * 135, "the children's usage stays in the week, in the parent's entry")
        XCTAssertEqual(row.cost, 4 + 10 * 0.5, accuracy: 0.0001)
        XCTAssertEqual(row.activeTime, 11 * 60, accuracy: 0.001)
        XCTAssertEqual(row.turnCount, 22)
        XCTAssertEqual(row.toolCounts, ["Bash": 11])
        XCTAssertEqual(row.subagentsSpawned, 11)
        XCTAssertEqual(row.peakContextUsed, 90_000, "a child's context is not the parent's")
        XCTAssertEqual(row.startedAt, parent.startedAt)
        XCTAssertEqual(row.finishedAt, parent.finishedAt)

        let total = WeeklySummaryReconciliation.aggregateTotals(of: week)
        let foldedTotal = WeeklySummaryReconciliation.aggregateTotals(of: folded)
        XCTAssertEqual(foldedTotal, total, "folding moves usage, it never adds or drops any")

        XCTAssertEqual(WeeklySubprocessChildren.sessionIds(closed: week, live: []), ["parent"],
                       "one session, not 11")
    }

    func testFinishedChildrenOfARunningParentGoUnderItsLiveEntry() {
        // The weekly view lists running sessions after the finished ones.
        let live = Self.entry("parent", name: "visualizer", tokens: 1_000)
        let folded = WeeklySubprocessChildren.folded(Self.tenChildren + [live])
        XCTAssertEqual(folded.map(\.id), ["parent"])
        XCTAssertEqual(folded[0].tokens, 1_000 + 10 * 135)

        let count = WeeklySubprocessChildren.sessionIds(
            closed: Self.tenChildren, live: [Self.run("parent")])
        XCTAssertEqual(count, ["parent"])
    }

    func testARunningChildCountsUnderItsParentWhetherThatRunsOrHasEnded() {
        // Listed under its running parent: one session, as in the live list.
        XCTAssertEqual(WeeklySubprocessChildren.sessionIds(
            closed: [], live: [Self.run("parent"), Self.run("child-1", parent: "parent")]), ["parent"])

        // Its parent ended earlier this week: still one session, so the count
        // does not drop when the child exits later.
        let parent = Self.entry("parent", name: "visualizer")
        XCTAssertEqual(WeeklySubprocessChildren.sessionIds(
            closed: [parent], live: [Self.run("child-1", parent: "parent")]), ["parent"])
        let runningChild = Self.entry("child-1", name: "tmp1", parent: "parent", tokens: 135)
        XCTAssertEqual(WeeklySubprocessChildren.folded([parent, runningChild]).map(\.id), ["parent"])
    }

    func testAChildWhoseParentIsNotInThisWeekKeepsItsOwnEntry() {
        let orphan = Self.entry("child-1", name: "tmp1", parent: "last-weeks-session", tokens: 135)
        XCTAssertEqual(WeeklySubprocessChildren.folded([orphan]), [orphan])
        XCTAssertEqual(WeeklySubprocessChildren.sessionIds(closed: [orphan], live: []), ["child-1"])
        XCTAssertEqual(WeeklySubprocessChildren.sessionIds(
            closed: [], live: [Self.run("child-1", parent: "last-weeks-session")]), ["child-1"])
    }

    func testSessionsThatShareAFolderAreSeparateSessions() {
        let older = Self.entry("older", name: "visualizer")
        let newer = Self.entry("newer", name: "visualizer", started: 60)
        XCTAssertEqual(WeeklySubprocessChildren.folded([older, newer]), [older, newer],
                       "only a subprocess child folds")
        XCTAssertEqual(WeeklySubprocessChildren.sessionIds(
            closed: [older], live: [Self.run("newer"), Self.run("third")]), ["older", "newer", "third"],
            "each session in the folder counts once, running or finished")
    }

    func testAChildOfAChildGoesUnderTheTopSession() {
        let week = [
            Self.entry("parent"),
            Self.entry("child", parent: "parent"),
            Self.entry("grandchild", parent: "child"),
        ]
        XCTAssertEqual(WeeklySubprocessChildren.folded(week).map(\.id), ["parent"])
        XCTAssertEqual(WeeklySubprocessChildren.folded(week)[0].tokens, 300)
        XCTAssertEqual(WeeklySubprocessChildren.sessionIds(closed: week, live: []), ["parent"])

        // A loop or a session naming itself never hides a session.
        let loop = [Self.entry("a", parent: "b"), Self.entry("b", parent: "a"), Self.entry("c", parent: "c")]
        XCTAssertEqual(WeeklySubprocessChildren.folded(loop).map(\.id), ["a", "b", "c"])
        XCTAssertEqual(WeeklySubprocessChildren.sessionIds(closed: loop, live: []), ["a", "b", "c"])
    }

    func testAParentKnownByAnotherIdAfterClearStillHoldsItsChildren() {
        // The child names the id its parent had before /clear; the running
        // parent's live record still knows it by that id.
        XCTAssertEqual(WeeklySubprocessChildren.sessionIds(
            closed: [Self.entry("child-1", parent: "before-clear")],
            live: [Self.run("after-clear", knownAs: ["before-clear"])]), ["after-clear"])
    }

    // MARK: Showing a week

    func testAChildOfANamelessParentKeepsItsOwnEntry() {
        // The parent ended while the app was closed: its entry has no name and
        // the weekly list does not show it, so it must not take the child away.
        let nameless = Self.entry("parent", name: SessionSummary.missingDisplayName, tokens: 1_000)
        let child = Self.entry("child", name: "tmp1", parent: "parent", tokens: 135)
        let grandchild = Self.entry("grandchild", name: "tmp2", parent: "child", tokens: 35)
        let folded = WeeklySubprocessChildren.folded([nameless, child, grandchild])
        XCTAssertEqual(folded.map(\.id), ["parent", "child"])
        XCTAssertEqual(folded[0].tokens, 1_000)
        XCTAssertEqual(folded[1].tokens, 170, "under its highest named ancestor")
        XCTAssertEqual(WeeklySubprocessChildren.sessionIds(closed: [nameless, child, grandchild], live: []),
                       ["parent"], "still one session")

        // A nameless child goes under its parent, named or not.
        let lost = Self.entry("lost", name: SessionSummary.missingDisplayName, parent: "parent", tokens: 7)
        XCTAssertEqual(WeeklySubprocessChildren.folded([nameless, lost]).map(\.tokens), [1_007])
        let named = Self.entry("parent", name: "visualizer", tokens: 1_000)
        XCTAssertEqual(WeeklySubprocessChildren.folded([named, lost]).map(\.tokens), [1_007])
        // A named child under a nameless one goes to the named session on top.
        let underLost = Self.entry("deep", name: "tmp3", parent: "lost", tokens: 3)
        XCTAssertEqual(WeeklySubprocessChildren.folded([named, lost, underLost]).map(\.tokens), [1_010])
    }

    func testAFinishedChildOfASameFolderSessionGoesUnderTheRowItsParentIsIn() {
        // Two sessions share a folder; only the older one has a row. The newer
        // one's child has finished.
        let older = Self.entry("older", name: "visualizer", tokens: 1_000)
        let child = Self.entry("child", name: "tmp1", parent: "newer", tokens: 135)
        let rows = ["newer": "older"]
        let shown = WeeklySubprocessChildren.folded(
            WeeklySubprocessChildren.relinked([child, older], toRows: rows))
        XCTAssertEqual(shown.map(\.id), ["older"])
        XCTAssertEqual(shown[0].tokens, 1_135)
        XCTAssertEqual(WeeklySubprocessChildren.sessionIds(
            closed: [child], live: [Self.run("older"), Self.run("newer")]), ["older", "newer"],
            "the two sessions still count separately")

        // Once the newer session has an entry of its own, the child stays there.
        let newer = Self.entry("newer", name: "visualizer", started: 60)
        XCTAssertEqual(WeeklySubprocessChildren.relinked([child, older, newer], toRows: rows),
                       [child, older, newer])
        XCTAssertEqual(WeeklySubprocessChildren.relinked([child, older], toRows: [:]), [child, older])
    }

    // MARK: The weekly archive

    func testAnArchivedWeekKeepsEachProjectAndAmountAndStillFoldsWhenShown() throws {
        let parent = Self.entry("parent", name: "visualizer", tokens: 1_000, cost: 4)
        let child = Self.entry("child", name: "scripts", parent: "parent", tokens: 135, cost: 0.5)
        let week = "2026-W40"
        let monday = try XCTUnwrap(AccountingCalendar.mondayStart(forWeekKey: week))
        let entries = try JSONSerialization.jsonObject(with: JSONEncoder().encode([parent, child]))
        let archive = try JSONSerialization.data(withJSONObject: [
            "weekId": week, "weekStart": monday.timeIntervalSinceReferenceDate,
            "totalTokens": 1_135, "totalCost": 4.5, "totalActiveTime": 120.0,
            "totalCacheRead": 40, "totalCacheCreation": 20, "totalSessionCount": 1,
            "sessionSummaries": entries,
        ] as [String: Any])

        let plan = try UsageLedgerLegacyImport.plan(
            data: archive,
            identity: UsageLedgerLegacySourceIdentity(shape: .weeklySnapshot, lane: .claude, sourceName: "\(week).json"),
            installationID: "visualizer-test-26", importedAtMs: 1,
            options: UsageLedgerLegacyImportOptions(emitDayFacts: false, splitWeekByProject: true))
        let tokens = Dictionary(plan.facts.map { ($0.projectID ?? "", $0.counts.totalTokens ?? 0) }, uniquingKeysWith: +)
        XCTAssertEqual(tokens["visualizer"], 1_000)
        XCTAssertEqual(tokens["scripts"], 135, "the child's project and usage survive in the ledger's weekly fallback")

        struct Archived: Decodable { let sessionSummaries: [SessionSummary] }
        let stored = try JSONDecoder().decode(Archived.self, from: archive).sessionSummaries
        XCTAssertEqual(stored.map(\.id), ["parent", "child"], "both ids stay for the importer's overlap check")
        let shown = WeeklySubprocessChildren.folded(stored)
        XCTAssertEqual(shown.map(\.displayName), ["visualizer"])
        XCTAssertEqual(shown[0].tokens, 1_135)
    }

    func testASessionFinishedAndRunningAgainCountsOnce() {
        XCTAssertEqual(WeeklySubprocessChildren.sessionIds(
            closed: [Self.entry("resumed")], live: [Self.run("resumed")]), ["resumed"])
    }

    // MARK: Where the parent comes from

    func testTheFullParseCarriesTheParentTheTranscriptNames() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let child = folder.appendingPathComponent("child.jsonl").path
        try write([
            #"{"type":"derived-from","v":1,"sessionId":"c","sessions":[{"type":"claude_code_session","id":"parent","via":"subprocess"}]}"#,
            Self.userLine, Self.assistantLine,
        ], to: child)
        XCTAssertEqual(ConversationParser.parse(from: child).subprocessParentSessionId, "parent")

        let plain = folder.appendingPathComponent("plain.jsonl").path
        try write([Self.userLine, Self.assistantLine], to: plain)
        XCTAssertNil(ConversationParser.parse(from: plain).subprocessParentSessionId)
    }

    func testTheLaunchReparseFillsInTheParentOfEntriesStoredBefore() {
        // This week's entries were stored without a parent. The launch pass
        // re-parses each finished transcript; it now fills the parent in, and
        // that counts as a change so the week is saved again.
        let stored = Self.entry("child-1", name: "tmp1", tokens: 135)
        let refresh = WeeklySummaryReconciliation.Refresh(
            tokens: 135, cost: 1, activeTime: 60, cacheCreation: 10, cacheRead: 20, inputTokens: 5,
            subagentsSpawned: 1, compactions: 0, toolCounts: ["Bash": 1], turnCount: 2,
            peakContextUsed: nil, peakContextTotal: nil, subprocessParentId: "parent")
        let updated = WeeklySummaryReconciliation.reconciled(stored, with: refresh)
        XCTAssertEqual(updated.subprocessParentId, "parent")
        XCTAssertTrue(WeeklySummaryReconciliation.differsMaterially(updated, from: stored))

        // The row it was listed under when it exited wins over the transcript.
        let recorded = Self.entry("child-1", parent: "listed-row")
        XCTAssertEqual(WeeklySummaryReconciliation.reconciled(recorded, with: refresh).subprocessParentId,
                       "listed-row")
    }

    func testOlderWeeklyFilesStillDecode() throws {
        let entry = Self.entry("child-1", parent: "parent")
        let data = try JSONEncoder().encode(entry)
        XCTAssertEqual(try JSONDecoder().decode(SessionSummary.self, from: data), entry)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "subprocessParentId")
        let old = try JSONDecoder().decode(SessionSummary.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(old.subprocessParentId)
        XCTAssertEqual(old.tokens, entry.tokens)
    }

    // MARK: Fixture helpers

    private static let userLine =
        #"{"type":"user","timestamp":"2026-09-22T10:00:00.000Z","message":{"content":"probe"}}"#
    private static let assistantLine =
        #"{"type":"assistant","timestamp":"2026-09-22T10:00:02.000Z","message":{"id":"msg_1","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"cache_creation_input_tokens":10,"cache_read_input_tokens":20,"output_tokens":5},"content":[{"type":"text","text":"done"}]}}"#

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("weekly-subprocess-children-26-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    private func write(_ lines: [String], to path: String) throws {
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: path))
    }
}
