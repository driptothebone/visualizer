import ClaudeVisualizerCore
import Foundation

// s127 — Claude usage counted once per RESPONSE, not once per transcript line.
//
// Claude Code writes one JSONL line per content block of an assistant response
// (thinking, text, each tool_use) and every line repeats `message.usage` for
// the same `message.id`, early lines with a partial `output_tokens`. Summing
// per line can count each response multiple times. These tests lock the shared
// per-response rule (`ClaudeResponseUsage`) in the main and subagent parsers,
// across incremental reads, and in the weekly paths built on them. Fixtures
// are synthetic; nothing here reads real transcripts.

private func s127DedupExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func s127DedupFixture(_ name: String) -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures")
        .appendingPathComponent(name)
    guard let text = try? sourceText(contentsOf: url, encoding: .utf8) else {
        fputs("FAIL: could not read fixture \(name)\n", stderr)
        exit(1)
    }
    return text
}

private func s127DedupSource(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let text = try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8) else {
        fputs("FAIL: could not read source \(relative)\n", stderr)
        exit(1)
    }
    return text
}

private func s127DedupTempDir(_ name: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("s127-dedup-\(name)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func s127DedupWrite(_ text: String, to url: URL) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(text.utf8).write(to: url)
}

private func s127DedupAppend(_ text: String, to url: URL) {
    let handle = try! FileHandle(forWritingTo: url)
    handle.seekToEndOfFile()
    handle.write(Data(text.utf8))
    try? handle.close()
}

private func s127DedupUTC(_ year: Int, _ month: Int, _ day: Int) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar.date(from: DateComponents(year: year, month: month, day: day))!
}

private let s127Opus = ModelPricing.forModel("claude-opus-5-5")

func runS127ClaudeUsageDedupTests() {
    testS127StreamedResponseIsCountedOnceAtItsFinalUsage()
    testS127ResponseSplitAcrossIncrementalReadsAddsOnlyItsGrowth()
    testS127EverySplitPointOfAStreamedTranscriptMatchesTheWholeRead()
    testS127ResponseTrackerIsBoundedAndCountsUnidentifiedLinesAsIs()
    testS127SubagentTranscriptsCountOnceAndScopeToTheWeek()
    testS127SubagentWeeklyUsageCoversTaskAndWorkflowAgents()
    testS127ReconcileRepairsAWeekPersistedWithPerLineCounts()
    testS127WeeklyPathsShareTheRuleAndIncludeSubagents()
}

/// Three lines of msg_A (partial output 1, 1, then 205) and two of msg_B
/// (3, then 50): 301,285 tokens once per response, not 703,330 per line.
private func testS127StreamedResponseIsCountedOnceAtItsFinalUsage() {
    let url = s127DedupTempDir("streamed").appendingPathComponent("s.jsonl")
    s127DedupWrite(s127DedupFixture("claude-streamed-response.jsonl"), to: url)
    let weekStart = s127DedupUTC(2026, 9, 21)
    let stats = ConversationParser.parse(from: url.path, weekStart: weekStart, forceFinalizeOpenTurn: true)

    s127DedupExpect(stats.totalTokensConsumed == 301_285,
                    "a streamed response counts once at its final usage (got \(stats.totalTokensConsumed), per line would be 703,330)")
    s127DedupExpect(stats.totalCacheRead == 300_000 && stats.totalCacheCreation == 1_000 && stats.totalInputTokens == 30,
                    "cache read/write and input count once per response")
    let expectedCost = s127Opus.cost(inputTokens: 10, cacheCreationTokens: 1_000, cacheReadTokens: 100_000, outputTokens: 205)
        + s127Opus.cost(inputTokens: 20, cacheCreationTokens: 0, cacheReadTokens: 200_000, outputTokens: 50)
    s127DedupExpect(abs(stats.estimatedCostUSD - expectedCost) < 1e-9,
                    "cost is each response's final usage once (\(stats.estimatedCostUSD) vs \(expectedCost))")
    s127DedupExpect(stats.weeklyTokensConsumed == 301_285 && abs(stats.weeklyCostUSD - expectedCost) < 1e-9
                    && stats.weeklyCacheRead == 300_000 && stats.weeklyCacheCreation == 1_000 && stats.weeklyInputTokens == 30,
                    "the weekly accumulators follow the same rule")

    // Unchanged by the fix: the context window is the LATEST call's reading,
    // the effort/model tags ride the latest line, tools count per block.
    s127DedupExpect(stats.usage?.contextWindowUsed == 200_020 && stats.usage?.outputTokens == 50,
                    "the context window stays the latest line's own usage, never a sum")
    s127DedupExpect(stats.usage?.model == "claude-opus-5-5" && stats.usage?.effort == "high",
                    "model and effort tags are unaffected")
    s127DedupExpect(stats.toolCounts == ["Bash": 1] && stats.weeklyToolCounts == ["Bash": 1],
                    "one tool_use block is one tool call")
    s127DedupExpect(stats.turns.count == 1 && stats.activeTools.isEmpty,
                    "turn and finality logic are unaffected")
}

/// msg_X's first two lines (output 1) land in one read, its tool_use line
/// (output 400) in the next: the second read adds only the 399 it grew by.
private func testS127ResponseSplitAcrossIncrementalReadsAddsOnlyItsGrowth() {
    let url = s127DedupTempDir("split").appendingPathComponent("s.jsonl")
    s127DedupWrite(s127DedupFixture("claude-split-response-part1.jsonl"), to: url)
    let weekStart = s127DedupUTC(2026, 9, 21)
    let state = IncrementalParserState()
    ConversationParser.parseIncremental(from: url.path, into: state, weekStart: weekStart)
    s127DedupExpect(state.cumulativeTokens == 52_006,
                    "the first read counts msg_X once at its partial usage (got \(state.cumulativeTokens))")

    s127DedupAppend(s127DedupFixture("claude-split-response-part2.jsonl"), to: url)
    ConversationParser.parseIncremental(from: url.path, into: state, weekStart: weekStart)
    // msg_X final 52,405 + req_Y (identified by requestId alone) final 52,097.
    s127DedupExpect(state.cumulativeTokens == 104_502 && state.weeklyTokens == 104_502,
                    "the second read adds only msg_X's growth plus req_Y once (got \(state.cumulativeTokens), per line would be 260,523)")
    s127DedupExpect(state.cumulativeCacheCreation == 2_000 && state.cumulativeCacheRead == 102_000,
                    "cache counters are not re-added by the continuation line")
    let expectedCost = s127Opus.cost(inputTokens: 5, cacheCreationTokens: 2_000, cacheReadTokens: 50_000, outputTokens: 400)
        + s127Opus.cost(inputTokens: 7, cacheCreationTokens: 0, cacheReadTokens: 52_000, outputTokens: 90)
    s127DedupExpect(abs(state.totalCost - expectedCost) < 1e-9, "the growth is priced once")
    s127DedupExpect(state.latestUsage?.outputTokens == 90, "latest usage is still the last line's")

    let whole = ConversationParser.parse(from: url.path, weekStart: weekStart)
    s127DedupExpect(whole.totalTokensConsumed == state.cumulativeTokens,
                    "two incremental reads equal one whole read")
}

/// Cut the streamed fixture at EVERY byte offset (mid-line included): the
/// two-read totals always equal the whole-file totals.
private func testS127EverySplitPointOfAStreamedTranscriptMatchesTheWholeRead() {
    let text = s127DedupFixture("claude-streamed-response.jsonl")
    let bytes = Array(text.utf8)
    let dir = s127DedupTempDir("every-split")
    let weekStart = s127DedupUTC(2026, 9, 21)
    let wholeURL = dir.appendingPathComponent("whole.jsonl")
    s127DedupWrite(text, to: wholeURL)
    let whole = ConversationParser.parse(from: wholeURL.path, weekStart: weekStart)

    var offset = 1
    while offset < bytes.count {
        let url = dir.appendingPathComponent("split-\(offset).jsonl")
        try! Data(bytes[0..<offset]).write(to: url)
        let state = IncrementalParserState()
        ConversationParser.parseIncremental(from: url.path, into: state, weekStart: weekStart)
        let handle = try! FileHandle(forWritingTo: url)
        handle.seekToEndOfFile()
        handle.write(Data(bytes[offset...]))
        try? handle.close()
        ConversationParser.parseIncremental(from: url.path, into: state, weekStart: weekStart)
        s127DedupExpect(state.cumulativeTokens == whole.totalTokensConsumed
                        && state.weeklyTokens == whole.weeklyTokensConsumed
                        && state.cumulativeCacheRead == whole.totalCacheRead
                        && abs(state.totalCost - whole.estimatedCostUSD) < 1e-9,
                        "a read split at byte \(offset) must match the whole read")
        try? FileManager.default.removeItem(at: url)
        offset += 7
    }
}

private func testS127ResponseTrackerIsBoundedAndCountsUnidentifiedLinesAsIs() {
    var tracker = ClaudeResponseUsage.Tracker(capacity: 4)
    let line = ClaudeResponseUsage.Counters(input: 1, cacheWrite: 0, cacheRead: 10, output: 2)
    s127DedupExpect(tracker.record(responseID: nil, observed: line) == line
                    && tracker.record(responseID: nil, observed: line) == line,
                    "a line with no message id or requestId is its own response, counted as-is")
    for index in 0..<10 {
        _ = tracker.record(responseID: "msg_\(index)", observed: line)
    }
    s127DedupExpect(tracker.rememberedCount == 4, "the tracker keeps only its capacity of recent responses")
    s127DedupExpect(tracker.record(responseID: "msg_9", observed: line) == .zero,
                    "a recent response's repeat adds nothing")
    var grown = line
    grown.output = 50
    s127DedupExpect(tracker.record(responseID: "msg_9", observed: grown).output == 48,
                    "a repeat adds only what it grew by")
    s127DedupExpect(tracker.record(responseID: "msg_9", observed: line) == .zero,
                    "a smaller repeat never subtracts")

    let step = ClaudeResponseUsage.Counters.growth(
        from: .init(input: 5, cacheWrite: 10, cacheRead: 100, output: 1, reasoning: nil),
        to: .init(input: 5, cacheWrite: 10, cacheRead: 100, output: 9, reasoning: 4)
    )
    s127DedupExpect(step.delta == .init(input: 0, cacheWrite: 0, cacheRead: 0, output: 8, reasoning: 4)
                    && step.merged.output == 9 && step.merged.reasoning == 4,
                    "growth is per counter, and the merged counters keep each maximum")
    s127DedupExpect(ClaudeResponseUsage.responseIdentity(message: ["id": "msg_1"], entry: ["requestId": "req_1"]) == "msg_1"
                    && ClaudeResponseUsage.responseIdentity(message: [:], entry: ["requestId": "req_1"]) == "req_1"
                    && ClaudeResponseUsage.responseIdentity(message: ["id": ""], entry: [:]) == nil,
                    "the response key is message.id, else requestId")
}

private func testS127SubagentTranscriptsCountOnceAndScopeToTheWeek() {
    let url = s127DedupTempDir("subagent").appendingPathComponent("agent-abc.jsonl")
    s127DedupWrite(s127DedupFixture("claude-subagent-streamed.jsonl"), to: url)
    let sonnet = ModelPricing.forModel("claude-sonnet-5")

    let info = ConversationParser.parseSubagent(from: url.path)
    s127DedupExpect(info?.tokenCount == 41_733,
                    "the Agents panel counts each subagent response once (got \(String(describing: info?.tokenCount)))")

    let week = SubagentParserState()
    ConversationParser.parseSubagentIncremental(
        from: url.path, into: week, weekStart: s127DedupUTC(2026, 9, 21), weekEnd: s127DedupUTC(2026, 9, 28)
    )
    s127DedupExpect(week.weeklyTokens == 40_623 && week.weeklyCacheRead == 40_000
                    && week.weeklyCacheCreation == 500 && week.weeklyInputTokens == 3,
                    "only this week's responses, each once (got \(week.weeklyTokens), per line would be 121,631)")
    s127DedupExpect(abs(week.weeklyCost - sonnet.cost(inputTokens: 3, cacheCreationTokens: 500, cacheReadTokens: 40_000, outputTokens: 120)) < 1e-9,
                    "subagent weekly cost is the final usage once")

    let previous = SubagentParserState()
    ConversationParser.parseSubagentIncremental(
        from: url.path, into: previous, weekStart: s127DedupUTC(2026, 9, 14), weekEnd: s127DedupUTC(2026, 9, 21)
    )
    s127DedupExpect(previous.weeklyTokens == 1_110, "the pre-boundary response belongs to the previous week")

    let unscoped = SubagentParserState()
    ConversationParser.parseSubagentIncremental(from: url.path, into: unscoped)
    s127DedupExpect(unscoped.weeklyTokens == 0 && unscoped.cumulativeTokens == 41_733,
                    "without a week the weekly accumulators stay zero")
}

/// Task agents (`subagents/agent-*.jsonl`) AND Workflow agents
/// (`subagents/workflows/<wfid>/agent-*.jsonl`) belong to the session's week;
/// journals and other files are not transcripts.
private func testS127SubagentWeeklyUsageCoversTaskAndWorkflowAgents() {
    let sessionDir = s127DedupTempDir("tree").appendingPathComponent("sess-1")
    let fixture = s127DedupFixture("claude-subagent-streamed.jsonl")
    s127DedupWrite(fixture, to: sessionDir.appendingPathComponent("subagents/agent-task1.jsonl"))
    s127DedupWrite(fixture, to: sessionDir.appendingPathComponent("subagents/workflows/wf-1/agent-wf1.jsonl"))
    s127DedupWrite(#"{"type":"result","agentId":"wf1"}"# + "\n",
                   to: sessionDir.appendingPathComponent("subagents/workflows/wf-1/journal.jsonl"))

    let paths = ClaudeSubagentTranscripts.paths(sessionDir: sessionDir.path)
    s127DedupExpect(paths.count == 2 && paths.allSatisfy { $0.hasSuffix(".jsonl") && $0.contains("/agent-") },
                    "both agent kinds are found and the journal is not (\(paths))")

    let usage = ClaudeSubagentTranscripts.weeklyUsage(
        sessionDirs: [sessionDir.path, sessionDir.path],
        weekStart: s127DedupUTC(2026, 9, 21)
    )
    s127DedupExpect(usage.tokens == 2 * 40_623 && usage.cacheRead == 2 * 40_000,
                    "each agent file counts once even when its session dir is listed twice (got \(usage.tokens))")
    s127DedupExpect(ClaudeSubagentTranscripts.weeklyUsage(sessionDirs: [sessionDir.path + "-missing"],
                                                          weekStart: s127DedupUTC(2026, 9, 21)) == .zero,
                    "a session with no subagents adds nothing")
}

/// The persisted week (`weekly-stats.json`) was written by the per-line
/// parser. Relaunch reconciles every current-week closed summary from its
/// transcript; with the per-response parser that rewrite IS the repair.
private func testS127ReconcileRepairsAWeekPersistedWithPerLineCounts() {
    let url = s127DedupTempDir("reconcile").appendingPathComponent("sess-1.jsonl")
    s127DedupWrite(s127DedupFixture("claude-streamed-response.jsonl"), to: url)
    let weekStart = s127DedupUTC(2026, 9, 21)
    let inflated = SessionSummary(
        id: "sess-1", displayName: "alpha", startedAt: weekStart, finishedAt: nil,
        tokens: 703_330, cost: 1.0, activeTime: 12,
        cacheCreation: 3_000, cacheRead: 700_000, inputTokens: 70, hookBlocks: 0, compactions: 0,
        toolCounts: ["Bash": 1], turnCount: 1, peakContextUsed: 200_020, peakContextTotal: 1_000_000
    )
    let refreshed = ConversationParser.parse(from: url.path, weekStart: weekStart, forceFinalizeOpenTurn: true)
    let subagents = ClaudeUsageTotals(tokens: 40_623, cost: 0.5, cacheCreation: 500, cacheRead: 40_000, inputTokens: 3)
    let repaired = WeeklySummaryReconciliation.reconciled(
        inflated,
        with: .init(stats: refreshed, subagentUsage: subagents)
    )
    s127DedupExpect(repaired.tokens == 301_285 + 40_623 && repaired.cacheRead == 300_000 + 40_000
                    && repaired.cacheCreation == 1_000 + 500 && repaired.inputTokens == 33,
                    "reconcile replaces per-line totals with per-response main + subagent usage (got \(repaired.tokens))")
    s127DedupExpect(abs(repaired.cost - (refreshed.weeklyCostUSD + 0.5)) < 1e-9, "cost is repaired too")
    s127DedupExpect(WeeklySummaryReconciliation.differsMaterially(repaired, from: inflated),
                    "the repair is a material change, so the accumulator is rewritten")
    let totals = WeeklySummaryReconciliation.aggregateTotals(of: [repaired])
    s127DedupExpect(totals.tokens == repaired.tokens, "closed totals are derived from the repaired rows")
    let untouched = WeeklySummaryReconciliation.reconciled(inflated, with: .init(stats: refreshed))
    s127DedupExpect(untouched.tokens == 301_285, "subagent usage defaults to none")
}

/// Source locks for the wiring the pure tests cannot reach.
private func testS127WeeklyPathsShareTheRuleAndIncludeSubagents() {
    let parser = s127DedupSource("Sources/ClaudeVisualizerCore/ConversationParser.swift")
    s127DedupExpect(parser.components(separatedBy: "responseUsage.record(").count - 1 == 2,
                    "both the main and the subagent parser count usage through the per-response tracker")
    let reader = s127DedupSource("Sources/ClaudeVisualizerCore/JSONLChunkReader.swift")
    s127DedupExpect(parser.components(separatedBy: "JSONLChunkReader.forEachObject(").count - 1 == 2
                    && reader.contains("forEachChunk(handle, maximumBytes: size - state.byteOffset"),
                    "both live Claude parsers read bounded chunks up to the sampled end")

    let ledger = s127DedupSource("Sources/ClaudeVisualizerCore/CLILedgerIngestion.swift")
    s127DedupExpect(ledger.contains("ClaudeResponseUsage.responseIdentity(")
                    && ledger.contains("ClaudeResponseUsage.Counters.growth("),
                    "the usage ledger and the app share one per-response rule")

    let scanner = s127DedupSource("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
    s127DedupExpect(scanner.contains("liveSubagentWeeklyUsage(")
                    && scanner.contains("weeklyTokensConsumed: stats.weeklyTokensConsumed + subagentWeekly.tokens")
                    && scanner.contains("weeklyCostUSD: stats.weeklyCostUSD + subagentWeekly.cost"),
                    "a live session's weekly row includes its subagents' usage")
    s127DedupExpect(scanner.contains("tokens: finalStats.weeklyTokensConsumed + deadSubagentWeekly.tokens"),
                    "a dead session's closed summary includes its subagents' usage")
    s127DedupExpect(scanner.contains("subagentUsage: reconciledSubagentUsage"),
                    "the relaunch reconcile includes subagents' usage (and repairs per-line weeks)")
    s127DedupExpect(scanner.contains("retainLiveSubagentUsage(sessionDirs:"),
                    "the live subagent usage cache is pruned to live sessions")

    let reports = s127DedupSource("visualizer/visualizer/ClaudeVisualizer/Views/UsageReportsView.swift")
    s127DedupExpect(reports.contains("UsageReportsPresentation.coverageNotes(for: model)"),
                    "Usage reports render the ledger coverage notes")
}
