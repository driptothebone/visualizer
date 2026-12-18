import Foundation
import ClaudeVisualizerCore

// Issue #26: once a Claude Code subprocess child exited, weekly history gave
// it an entry of its own and the week's session count rose by one per child,
// although the live list keeps it under its parent (#15). The Core rule
// `WeeklySubprocessChildren` now decides for the weekly entries shown, the
// session count and the weekly report, while the weekly archive keeps every
// session's own entry; its behaviour is tested in
// Tests/HermesIncrementalReadTests/WeeklySubprocessChildren26Tests.swift.
// This file checks the app wiring.

private func weeklyChildrenExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: weekly subprocess children (#26): \(message)\n", stderr)
        exit(1)
    }
}

private func testTheAppUsesTheWeeklyRule() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func read(_ path: String) -> String {
        (try? sourceText(contentsOf: root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/" + path),
                         encoding: .utf8)) ?? ""
    }
    let scanner = read("Services/SessionScanner.swift")
    let snapshot = read("Models/WeeklySnapshot.swift")
    let accumulator = read("Models/WeeklyAccumulator.swift")
    let detail = read("Views/WeeklyDetailView.swift")
    weeklyChildrenExpect(!scanner.isEmpty && !snapshot.isEmpty && !accumulator.isEmpty && !detail.isEmpty,
                         "the scanner, the weekly snapshot, the accumulator and the weekly detail are readable")

    weeklyChildrenExpect(scanner.contains("subprocessParentId: weeklySubprocessParentOf[id] ?? finalStats.subprocessParentSessionId"),
                         "a finished child's entry records the row it was listed under, else its transcript's parent")
    weeklyChildrenExpect(scanner.contains("subprocessParentId: currentStats.subprocessParentSessionId"),
                         "a child that ended while the app was closed records its parent too")
    weeklyChildrenExpect(scanner.contains("result[entry.key] = subprocessOwners[entry.key] ?? entry.value"),
                         "the parent kept for exit is the row the live list uses")
    weeklyChildrenExpect(scanner.contains("WeeklySubprocessChildren.sessionIds(")
                            && scanner.contains("sessionTotal: weekSessions.count"),
                         "the week's session count comes from the shared rule")
    weeklyChildrenExpect(accumulator.contains("totalSessionCount = sessionTotal ?? max("),
                         "a computed count replaces the never-decreasing one")
    weeklyChildrenExpect(snapshot.contains("subprocessParentId: scanner.weeklySubprocessParentOf[session.id]"),
                         "a running child's entry names its parent")
    weeklyChildrenExpect(snapshot.contains("WeeklySubprocessChildren.relinked(summaries, toRows: scanner.weeklyRowOf)")
                            && scanner.contains("weeklyRowOf = Self.weeklyRows(of: activeSessions, knownAs: subprocessKnownAs)"),
                         "a finished child of a same-folder session goes under the row that session is in")
    weeklyChildrenExpect(snapshot.contains("WeeklySubprocessChildren.folded(sessionSummaries).sorted")
                            && detail.contains("snapshot.sessionsSortedByCost")
                            && detail.contains("!$0.hasNoDisplayName"),
                         "the weekly list folds children, in this week and in archived weeks")
    // #143: both write the ended week's entries, running sessions included.
    weeklyChildrenExpect(accumulator.contains("            sessionSummaries: saved.entries,"),
                         "the weekly archive keeps every session's own entry")
    weeklyChildrenExpect(accumulator.contains("            summaries: WeeklySubprocessChildren.folded(saved.entries)"),
                         "the weekly report folds children")
}

private func testTheRuleFoldsTenChildrenIntoOneSession() {
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    func entry(_ id: String, parent: String?) -> SessionSummary {
        SessionSummary(id: id, displayName: id, startedAt: start, finishedAt: start, tokens: 135, cost: 0.5,
                       activeTime: 10, cacheCreation: 0, cacheRead: 0, inputTokens: 0, hookBlocks: 0,
                       compactions: 0, toolCounts: [:], turnCount: 1, peakContextUsed: nil, peakContextTotal: nil,
                       subprocessParentId: parent)
    }
    let week = [entry("parent", parent: nil)] + (1...10).map { entry("tmp\($0)", parent: "parent") }
    let folded = WeeklySubprocessChildren.folded(week)
    weeklyChildrenExpect(folded.map(\.id) == ["parent"] && folded[0].tokens == 11 * 135,
                         "ten finished children are one entry with all their usage (got \(folded.map(\.id)))")
    weeklyChildrenExpect(WeeklySubprocessChildren.sessionIds(closed: week, live: []).count == 1,
                         "ten finished children and their parent are one session")
}

func runWeeklySubprocessChildren26Tests() {
    testTheAppUsesTheWeeklyRule()
    testTheRuleFoldsTenChildrenIntoOneSession()
    print("Weekly subprocess children (#26) checks passed")
}
