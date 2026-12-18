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

    // The saved week is its entries (finished, running and resumed), and all
    // its totals are their sum (review 1, findings 1 and 2).
    rollover143Expect(accumulator.contains("mutating func rollOverIfNeeded(runningSessionSummaries: [SessionSummary])")
                        && accumulator.contains("let saved = WeeklyRolloverEntries.savedWeek(")
                        && accumulator.contains("running: runningSessionSummaries,"),
                      "the ended week saves the finished sessions' and the running sessions' entries")
    for field in ["totalTokens: saved.tokens,", "totalActiveTime: saved.activeTime,", "totalCost: saved.cost,",
                  "totalCacheCreation: saved.secondary.cacheCreation,", "totalCacheRead: saved.secondary.cacheRead,",
                  "toolCountsAggregate: saved.secondary.toolCounts,", "sessionSummaries: saved.entries,"] {
        rollover143Expect(accumulator.contains(field), "the archive writes `\(field)`")
    }
    rollover143Expect(accumulator.contains("previousWeekTokens = saved.tokens"),
                      "last week's comparison is the saved week's own total")

    // Claude Code: each running session is read again over the ended week
    // only, with the parent the live list uses, before the week resets. The
    // ledger's totals (maybe the new week's already) are not saved.
    rollover143Expect(scanner.contains("guard let entries = await claudeRunningEntriesAtRollover(")
                        && scanner.contains("updateWeekly(\\.weeklyAccumulator) { $0.rollOverIfNeeded(runningSessionSummaries: entries) }"),
                      "the Claude Code rollover saves the entries and their totals")
    rollover143Expect(!scanner.contains("currentTotalTokens: currentTotals.tokens,\n                currentTotalActiveTime: currentTotals.activeTime,\n                currentTotalCost: currentTotals.cost,\n                runningSessionSummaries")
                        && !scanner.contains("(tokens: weeklyTokens, activeTime: weeklyActiveTime, cost: weeklyCost)"),
                      "no lane saves other totals beside its running entries")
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

    // Codex: same entries and totals.
    rollover143Expect(scanner.contains("guard let entries = await codexRunningEntriesAtRollover(newSessions, generation: generation)")
                        && scanner.contains("parseFullCodexStats(from: jsonlPath, weekStart: endedWeekStart, weekEnd: weekEnd)")
                        && scanner.contains("updateWeekly(\\.codexWeeklyAccumulator) { $0.rollOverIfNeeded(runningSessionSummaries: entries) }"),
                      "the Codex rollover saves the running rollouts' entries, read over the ended week only")

    // A session that finished and was resumed is read again too (review 1,
    // finding 3): its fresh read replaces its finished entry.
    rollover143Expect(!scanner.contains("for session in sessions where !weeklyAccumulator.closedSessionIds.contains(session.id)")
                        && !scanner.contains("for session in sessions where !codexWeeklyAccumulator.closedSessionIds.contains(session.id)"),
                      "neither lane leaves out a resumed session at rollover")
}

func runWeeklyRolloverRunning143Tests() {
    testTheRolloverSavesRunningSessions()
    print("Weekly rollover running sessions (#143) checks passed")
}
