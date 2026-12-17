import Foundation

// Issue #143: when a week ended, its archive and Markdown report kept an
// entry only for the sessions that had finished. Sessions still running had
// none, although their usage was in the week's totals and they were in its
// session count. The Core rule `WeeklyRolloverEntries` is tested in
// Tests/HermesIncrementalReadTests/WeeklyRolloverRunning143Tests.swift.
// This file checks the app wiring.

private func rollover143Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: weekly rollover running sessions (#143): \(message)\n", stderr)
        exit(1)
    }
}

private func testTheRolloverSavesRunningSessions() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func read(_ path: String) -> String {
        (try? sourceText(contentsOf: root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/" + path),
                         encoding: .utf8)) ?? ""
    }
    let scanner = read("Services/SessionScanner.swift")
    let accumulator = read("Models/WeeklyAccumulator.swift")
    rollover143Expect(!scanner.isEmpty && !accumulator.isEmpty, "the scanner and the accumulator are readable")

    rollover143Expect(accumulator.contains("runningSessionSummaries: [SessionSummary] = []")
                        && accumulator.contains("let entries = WeeklyRolloverEntries.endedWeek(")
                        && accumulator.contains("running: runningSessionSummaries,"),
                      "the ended week's entries are the finished sessions plus the running ones")

    // Claude Code: each running session is read again over the ended week
    // only, with the parent the live list uses, before the week resets.
    rollover143Expect(scanner.contains("guard let entries = await claudeRunningEntriesAtRollover(")
                        && scanner.contains("runningSessionSummaries: runningAtRollover"),
                      "the Claude Code rollover passes the running sessions' entries")
    rollover143Expect(scanner.contains("at: jsonlPath, weekStart: endedWeekStart, weekEnd: weekEnd, forceFinalizeOpenTurn: true")
                        && scanner.contains("sessionDirs: dirs, weekStart: endedWeekStart, weekEnd: weekEnd"),
                      "a running session's entry holds only the ended week's usage")
    rollover143Expect(scanner.contains("subprocessParentId: weeklySubprocessParentOf[session.id] ?? stats.subprocessParentSessionId"),
                      "a running session's entry names the parent the live list uses")
    if let parents = scanner.range(of: "weeklySubprocessParentOf = subprocessParents.reduce"),
       let rollover = scanner.range(of: "guard let entries = await claudeRunningEntriesAtRollover(") {
        rollover143Expect(parents.lowerBound < rollover.lowerBound,
                          "the rollover runs after this scan's parents are known")
    } else {
        rollover143Expect(false, "the parent map and the rollover are both in the scanner")
    }

    // Codex: same entries, and the saved totals are their sum.
    rollover143Expect(scanner.contains("guard let entries = await codexRunningEntriesAtRollover(newSessions, generation: generation)")
                        && scanner.contains("parseFullCodexStats(from: jsonlPath, weekStart: endedWeekStart, weekEnd: weekEnd)")
                        && scanner.contains("runningAtRollover = WeeklyRolloverEntries.keptRunning("),
                      "the Codex rollover passes the running rollouts' entries, read over the ended week only")
    rollover143Expect(scanner.contains("tokens: codexWeeklyAccumulator.closedTokens + runningAtRollover.reduce(0) { $0 + $1.tokens },"),
                      "the Codex week's saved totals are its entries' sum")
}

func runWeeklyRolloverRunning143Tests() {
    testTheRolloverSavesRunningSessions()
    print("Weekly rollover running sessions (#143) checks passed")
}
