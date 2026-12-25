@_spi(LedgerOracle) import ClaudeVisualizerCore
import Foundation
import SQLite3

// s127 — Claude Code / Codex CLI usage-ledger lanes, the legacy weekly archive
// wiring, and the "a week is its days OR its weekly total, never both" rule.
// Every test writes synthetic transcripts into its own temporary directory;
// nothing here reads real transcripts or touches a live ledger.

private func s127Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private let s127Installation = "s127-installation"

private func s127TempDirectory(_ name: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("s127-\(name)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func s127Line(_ object: [String: Any]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    return String(decoding: data, as: UTF8.self) + "\n"
}

private func s127Write(_ lines: [[String: Any]], to url: URL, append: Bool = false) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let text = lines.map(s127Line).joined()
    if append, let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(Data(text.utf8))
        try? handle.close()
    } else {
        try! Data(text.utf8).write(to: url)
    }
}

private nonisolated(unsafe) var s127StorePaths: [ObjectIdentifier: String] = [:]

private func s127Store(_ directory: URL, name: String = "ledger.sqlite", repositories: [String] = []) -> UsageLedgerStore {
    let path = directory.appendingPathComponent(name).path
    let store = try! UsageLedgerStore(path: path)
    try! store.registerInstallation(installationID: s127Installation, machineID: "s127-machine", createdAtMs: 1)
    // #205: a name is a project once a repository is recorded under it.
    try! store.recordRepositoriesForTesting(repositories)
    s127StorePaths[ObjectIdentifier(store)] = path
    return store
}

private extension UsageLedgerStore {
    /// The path this test file opened the store at (the store keeps it private).
    var databasePathForTests: String { s127StorePaths[ObjectIdentifier(self)] ?? "" }
}

private func s127Importer(
    claude: URL?,
    codex: URL?,
    budget: Int64 = 32 * 1024 * 1024,
    chunk: Int = JSONLChunkReader.defaultChunkBytes
) -> CLILedgerImporter {
    var configuration = CLILedgerImporter.Configuration(
        claudeProjectsRoot: claude,
        codexSessionsRoot: codex,
        installationID: s127Installation,
        roundByteBudget: budget
    )
    configuration.readChunkBytes = chunk
    return CLILedgerImporter(configuration: configuration)
}

/// Runs rounds until the importer reports no backlog (bounded).
@discardableResult
private func s127Drain(_ importer: CLILedgerImporter, _ store: UsageLedgerStore) -> CLILedgerRoundOutcome {
    var total = CLILedgerRoundOutcome()
    var last = CLILedgerRoundOutcome()
    for _ in 0..<10_000 {
        let outcome = importer.runRound(store: store, nowMs: 1_800_000_000_000)
        last = outcome
        total.filesCommitted += outcome.filesCommitted
        total.factsWritten += outcome.factsWritten
        total.bytesConsumed += outcome.bytesConsumed
        total.failedFiles += outcome.failedFiles
        total.rebaselinedFiles += outcome.rebaselinedFiles
        total.eventsCoveredByWeeklyTotal += outcome.eventsCoveredByWeeklyTotal
        if !outcome.hasBacklog { return total }
    }
    s127Expect(false, "an importer drain must finish (last round: \(last))")
    return total
}

private struct S127Row: Equatable {
    var day: String?
    var model: String?
    var project: String?
    var child: String?
    var totals: UsageLedgerCounts
    var money: Int64
}

private func s127Rows(
    _ store: UsageLedgerStore,
    source: String,
    from: String = "2026-01-01",
    to: String = "2026-12-31"
) -> [S127Row] {
    let result = try! store.query(
        UsageLedgerFilter(grain: .day, periodFrom: from, periodTo: to, measurementSources: [source]),
        grouping: [.day, .model, .project, .childSession],
        limit: 5_000
    )
    return result.aggregates.map {
        S127Row(
            day: $0.groupKey[0], model: $0.groupKey[1], project: $0.groupKey[2], child: $0.groupKey[3],
            totals: $0.counters, money: $0.money.subscriptionAPIEquivalent.value
        )
    }
}

private func s127MicroUSD(_ dollars: Double) -> Int64 { Int64((dollars * 1_000_000).rounded()) }

// MARK: - Claude Code fixtures

private func s127ClaudeAssistant(
    id: String?,
    model: String = "claude-opus-5-5",
    at timestamp: String,
    input: Int, cacheWrite: Int, cacheRead: Int, output: Int,
    thinking: Int? = nil,
    content: [[String: Any]] = [["type": "text", "text": "ok"]],
    cwd: String = "/Users/someone/code/alpha"
) -> [String: Any] {
    var usage: [String: Any] = [
        "input_tokens": input, "cache_creation_input_tokens": cacheWrite,
        "cache_read_input_tokens": cacheRead, "output_tokens": output,
    ]
    if let thinking { usage["output_tokens_details"] = ["thinking_tokens": thinking] }
    var message: [String: Any] = ["model": model, "role": "assistant", "type": "message", "usage": usage, "content": content]
    if let id { message["id"] = id }
    return ["type": "assistant", "timestamp": timestamp, "cwd": cwd, "message": message, "sessionId": "sess-1"]
}

private func s127ClaudeSessionLines() -> [[String: Any]] {
    [
        ["type": "user", "timestamp": "2026-09-21T07:59:00.000Z", "cwd": "/Users/someone/code/alpha",
         "message": ["role": "user", "content": "hello"]],
        // One response streamed as two lines: the first repeats a PARTIAL
        // output count, the last carries the final one.
        s127ClaudeAssistant(id: "msg_A", at: "2026-09-21T08:00:00.000Z",
                            input: 10, cacheWrite: 1000, cacheRead: 100_000, output: 5,
                            content: [["type": "thinking", "thinking": ""]]),
        s127ClaudeAssistant(id: "msg_A", at: "2026-09-21T08:00:01.000Z",
                            input: 10, cacheWrite: 1000, cacheRead: 100_000, output: 205, thinking: 100,
                            content: [["type": "tool_use", "id": "t1", "name": "Bash", "input": ["command": "ls"]]]),
        ["type": "user", "timestamp": "2026-09-21T08:00:30.000Z", "cwd": "/Users/someone/code/alpha",
         "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t1", "content": "x"]]]],
        s127ClaudeAssistant(id: "msg_B", at: "2026-09-21T08:01:00.000Z",
                            input: 20, cacheWrite: 0, cacheRead: 200_000, output: 50),
        ["type": "system", "subtype": "turn_duration", "durationMs": 90_000,
         "timestamp": "2026-09-21T08:01:30.000Z", "cwd": "/Users/someone/code/alpha"],
        // Claude Code's synthetic placeholder is not an API call.
        s127ClaudeAssistant(id: "msg_S", model: "<synthetic>", at: "2026-09-21T08:02:00.000Z",
                            input: 0, cacheWrite: 0, cacheRead: 0, output: 0),
        s127ClaudeAssistant(id: "msg_C", model: "claude-sonnet-5", at: "2026-09-22T10:00:00.000Z",
                            input: 1, cacheWrite: 0, cacheRead: 0, output: 1),
    ]
}

// MARK: - Claude Code

func testS127ClaudeTranscriptsDedupeStreamedResponsesAndAccrueAcrossReads() {
    let root = s127TempDirectory("claude")
    let projects = root.appendingPathComponent("projects")
    let session = projects.appendingPathComponent("-Users-someone-code-alpha/sess-1.jsonl")
    s127Write(s127ClaudeSessionLines(), to: session)
    s127Write([
        s127ClaudeAssistant(id: "msg_X", at: "2026-09-21T09:00:00.000Z",
                            input: 3, cacheWrite: 0, cacheRead: 7, output: 2),
    ], to: projects.appendingPathComponent("-Users-someone-code-alpha/sess-1/subagents/agent-abc123.jsonl"))
    let store = s127Store(root)
    defer { store.close() }
    let importer = s127Importer(claude: projects, codex: nil)
    let first = s127Drain(importer, store)
    s127Expect(first.filesCommitted == 2 && first.failedFiles == 0, "both Claude files commit (\(first))")

    var rows = s127Rows(store, source: CLILedgerMeasurementSource.claudeCode)
    let opus = rows.first { $0.day == "2026-09-21" && $0.model == "claude-opus-5-5" && $0.child == "sess-1" }
    s127Expect(opus != nil, "the opus day fact exists (\(rows))")
    // msg_A counted ONCE at its final output (205), plus msg_B.
    s127Expect(opus?.totals.inputTokens == 30 && opus?.totals.cacheWriteTokens == 1000
               && opus?.totals.cacheReadTokens == 300_000 && opus?.totals.outputTokens == 255,
               "a streamed response is counted once, at its final usage (\(String(describing: opus)))")
    s127Expect(opus?.totals.totalTokens == 301_285, "the total is input + cache write + cache read + output")
    s127Expect(opus?.totals.apiCallCount == 2, "two API responses, not four lines")
    s127Expect(opus?.totals.toolCallCount == 1, "one tool_use block")
    s127Expect(opus?.totals.activeMilliseconds == 90_000, "turn_duration becomes active time")
    s127Expect(opus?.totals.reasoningTokens == 100, "thinking tokens are kept as diagnostics")
    s127Expect(opus?.project == UsageProjectAssignments.noProjectPrefix,
               "the unverified Claude folder groups under No project")
    // $4 input, $5 cache write, $0.20 cache read, $20 output per MTok.
    s127Expect(opus?.money == 120 + 5_000 + 60_000 + 5_100, "the API equivalent uses the pinned registry rates")
    let appCost = ModelPricing.forModel("claude-opus-5-5")
        .cost(inputTokens: 10, cacheCreationTokens: 1000, cacheReadTokens: 100_000, outputTokens: 205)
        + ModelPricing.forModel("claude-opus-5-5")
        .cost(inputTokens: 20, cacheCreationTokens: 0, cacheReadTokens: 200_000, outputTokens: 50)
    s127Expect(opus?.money == s127MicroUSD(appCost), "the ledger equivalent reconciles with the app's cost function")

    let agent = rows.first { $0.child == "abc123" }
    s127Expect(agent?.totals.totalTokens == 12, "a subagent transcript is its own session fact")
    let agentFacts = try! store.query(
        UsageLedgerFilter(grain: .day, periodFrom: "2026-09-21", periodTo: "2026-09-21",
                          measurementSources: [CLILedgerMeasurementSource.claudeCode], childSessionID: "abc123"),
        grouping: [.parentSession], limit: 10
    )
    s127Expect(agentFacts.aggregates.first?.groupKey.first == "sess-1", "a subagent's parent is its session")
    s127Expect(!rows.contains { $0.model == "<synthetic>" }, "the synthetic placeholder is never a fact")

    // Append: the last response grows (a later streamed line) and a new one
    // arrives. Only the growth and the new response are added.
    s127Write([
        s127ClaudeAssistant(id: "msg_C", model: "claude-sonnet-5", at: "2026-09-22T10:00:01.000Z",
                            input: 1, cacheWrite: 0, cacheRead: 0, output: 11),
        s127ClaudeAssistant(id: "msg_D", at: "2026-09-22T11:00:00.000Z",
                            input: 5, cacheWrite: 0, cacheRead: 0, output: 5),
    ], to: session, append: true)
    let second = s127Drain(importer, store)
    s127Expect(second.filesCommitted == 1, "only the appended file is read again (\(second))")
    rows = s127Rows(store, source: CLILedgerMeasurementSource.claudeCode)
    let sonnet = rows.first { $0.model == "claude-sonnet-5" }
    s127Expect(sonnet?.totals.outputTokens == 11 && sonnet?.totals.apiCallCount == 1,
               "a response split across two reads is still counted once at its final usage (\(String(describing: sonnet)))")
    let opusDay2 = rows.first { $0.day == "2026-09-22" && $0.model == "claude-opus-5-5" }
    s127Expect(opusDay2?.totals.totalTokens == 10, "the new response lands on its own day")
    s127Expect(rows.first { $0.day == "2026-09-21" && $0.child == "sess-1" }?.totals.totalTokens == 301_285,
               "an earlier day is untouched by the later read")

    // Idle and relaunch: nothing is written twice.
    let idle = importer.runRound(store: store, nowMs: 1_800_000_000_000)
    s127Expect(idle.filesChanged == 0 && idle.filesCommitted == 0, "an idle round reads and writes nothing")
    let relaunched = s127Importer(claude: projects, codex: nil)
    let afterRelaunch = s127Drain(relaunched, store)
    s127Expect(afterRelaunch.filesCommitted == 0 && afterRelaunch.factsWritten == 0,
               "a relaunch (cold cursor cache) re-counts nothing (\(afterRelaunch))")
    s127Expect(s127Rows(store, source: CLILedgerMeasurementSource.claudeCode) == rows, "and every fact is unchanged")
}

// MARK: - Codex CLI

private let s127CodexThread = "01a0cd71-305c-7010-8c9e-94fa3ad70008"
private let s127CodexParent = "01a0aaaa-305c-7010-8c9e-94fa3ad70001"

private func s127CodexLines() -> [[String: Any]] {
    func tokens(_ at: String, input: Int, cached: Int, output: Int, reasoning: Int) -> [String: Any] {
        ["timestamp": at, "type": "event_msg", "payload": [
            "type": "token_count",
            "info": ["total_token_usage": [
                "input_tokens": input, "cached_input_tokens": cached, "output_tokens": output,
                "reasoning_output_tokens": reasoning, "total_tokens": input + output,
            ]],
        ]]
    }
    return [
        ["timestamp": "2026-09-21T08:00:00.000Z", "type": "session_meta", "payload": [
            "id": s127CodexThread, "parent_thread_id": s127CodexParent,
            "cwd": "/Users/someone/code/beta", "base_instructions": "SENTINEL-INSTRUCTIONS",
        ]],
        ["timestamp": "2026-09-21T08:00:01.000Z", "type": "turn_context", "payload": [
            "model": "gpt-6-sol", "cwd": "/Users/someone/code/beta",
        ]],
        tokens("2026-09-21T08:00:10.000Z", input: 1000, cached: 400, output: 100, reasoning: 30),
        // Codex repeats a token_count with unchanged totals: no new usage.
        tokens("2026-09-21T08:00:11.000Z", input: 1000, cached: 400, output: 100, reasoning: 30),
        ["timestamp": "2026-09-21T08:00:12.000Z", "type": "response_item", "payload": [
            "type": "function_call", "name": "shell", "arguments": "{}",
        ]],
        ["timestamp": "2026-09-21T08:00:13.000Z", "type": "response_item", "payload": [
            "type": "function_call_output", "output": "the output of \"type\":\"function_call\" text",
        ]],
        ["timestamp": "2026-09-21T08:00:14.000Z", "type": "response_item", "payload": [
            "type": "custom_tool_call", "name": "apply_patch", "input": "x",
        ]],
        ["timestamp": "2026-09-21T08:00:15.000Z", "type": "response_item", "payload": [
            "type": "custom_tool_call_output", "output": "y",
        ]],
        // One call above the 272K long-context threshold: 300 000 new input.
        tokens("2026-09-21T08:00:20.000Z", input: 301_000, cached: 400, output: 200, reasoning: 30),
        ["timestamp": "2026-09-21T08:00:30.000Z", "type": "event_msg", "payload": [
            "type": "task_complete", "duration_ms": 5_000,
        ]],
    ]
}

private func s127CodexRollout(_ root: URL) -> URL {
    root.appendingPathComponent("2026/09/21/rollout-2026-09-21T10-00-00-\(s127CodexThread).jsonl")
}

func testS127CodexRolloutsCountCumulativeDeltasLongContextAndParents() {
    let root = s127TempDirectory("codex")
    let sessions = root.appendingPathComponent("sessions")
    s127Write(s127CodexLines(), to: s127CodexRollout(sessions))
    let store = s127Store(root)
    defer { store.close() }
    let outcome = s127Drain(s127Importer(claude: nil, codex: sessions), store)
    s127Expect(outcome.filesCommitted == 1, "the rollout commits (\(outcome))")
    let rows = s127Rows(store, source: CLILedgerMeasurementSource.codexCLI)
    s127Expect(rows.count == 1, "one (day, model, project) fact (\(rows))")
    let fact = rows.first
    s127Expect(fact?.model == "gpt-6-sol" && fact?.child == s127CodexThread,
               "the fact carries the turn's model and thread id")
    s127Expect(fact?.project == UsageProjectAssignments.noProjectPrefix,
               "the unverified Codex folder groups under No project")
    s127Expect(fact?.totals.inputTokens == 300_600 && fact?.totals.cacheReadTokens == 400
               && fact?.totals.outputTokens == 200 && fact?.totals.totalTokens == 301_200,
               "cumulative totals become deltas; cached input is split out of input (\(String(describing: fact)))")
    s127Expect(fact?.totals.cacheWriteTokens == nil, "Codex reports no cache writes: unavailable, not zero")
    s127Expect(fact?.totals.apiCallCount == 2, "an unchanged repeated token_count is not a call")
    s127Expect(fact?.totals.toolCallCount == 2, "function_call + custom_tool_call; their outputs are not calls")
    s127Expect(fact?.totals.activeMilliseconds == 5_000, "task_complete duration becomes active time")
    s127Expect(fact?.totals.reasoningTokens == 30, "reasoning is a diagnostic")
    // Normal call: 600 × $2 + 400 × $0.20 + 100 × $10; long call: 300 000 × $2 × 2 + 100 × $10 × 1.5.
    s127Expect(fact?.money == 1_200 + 80 + 1_000 + 1_200_000 + 1_500,
               "the >272K call is priced at the published multipliers (\(String(describing: fact?.money)))")
    let appCost = CodexModelPricing.forModel("gpt-6-sol").cost(inputTokens: 1000, cachedInputTokens: 400, outputTokens: 100)
        + CodexModelPricing.forModel("gpt-6-sol").cost(inputTokens: 300_000, cachedInputTokens: 0, outputTokens: 100)
    s127Expect(fact?.money == s127MicroUSD(appCost), "the ledger equivalent reconciles with CodexModelPricing")
    let parent = try! store.query(
        UsageLedgerFilter(grain: .day, periodFrom: "2026-09-21", periodTo: "2026-09-21",
                          measurementSources: [CLILedgerMeasurementSource.codexCLI]),
        grouping: [.parentSession, .billingClass, .provider, .harness], limit: 10
    ).aggregates.first
    s127Expect(parent?.groupKey == [s127CodexParent, "subscriptionIncluded", "openai", "codexCLI"],
               "a subagent rollout names its parent thread; the usage is subscription-included (\(String(describing: parent?.groupKey)))")

    // A rollout Codex moves to another day directory keeps its position.
    let moved = sessions.appendingPathComponent("2026/09/22/" + s127CodexRollout(sessions).lastPathComponent)
    try! FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! FileManager.default.moveItem(at: s127CodexRollout(sessions), to: moved)
    let afterMove = s127Drain(s127Importer(claude: nil, codex: sessions), store)
    s127Expect(afterMove.factsWritten == 0, "a moved rollout is not counted twice (\(afterMove))")
    s127Expect(s127Rows(store, source: CLILedgerMeasurementSource.codexCLI) == rows, "its facts are unchanged")
}

// MARK: - Budgets, resumes, rewrites

func testS127TinyBudgetsResumeMidFileWithoutLossOrDoubleCount() {
    let root = s127TempDirectory("budget")
    let projects = root.appendingPathComponent("projects")
    let sessions = root.appendingPathComponent("sessions")
    s127Write(s127ClaudeSessionLines(), to: projects.appendingPathComponent("-p/sess-1.jsonl"))
    s127Write(s127CodexLines(), to: s127CodexRollout(sessions))

    let whole = s127Store(root, name: "whole.sqlite")
    defer { whole.close() }
    s127Drain(s127Importer(claude: projects, codex: sessions), whole)

    // 97-byte reads and a 150-byte round budget: every response's lines, and
    // most single lines, are split across reads and rounds.
    let sliced = s127Store(root, name: "sliced.sqlite")
    defer { sliced.close() }
    let importer = s127Importer(claude: projects, codex: sessions, budget: 150, chunk: 97)
    let outcome = s127Drain(importer, sliced)
    s127Expect(outcome.filesCommitted > 4, "the small budget really forced many resumed reads (\(outcome))")
    for source in CLILedgerMeasurementSource.all {
        s127Expect(s127Rows(sliced, source: source) == s127Rows(whole, source: source),
                   "resumed reads produce exactly the one-shot facts for \(source)")
    }
}

func testS127RewrittenTranscriptRebaselinesWithoutRecounting() {
    let root = s127TempDirectory("rewrite")
    let projects = root.appendingPathComponent("projects")
    let session = projects.appendingPathComponent("-p/sess-1.jsonl")
    s127Write(s127ClaudeSessionLines(), to: session)
    let store = s127Store(root)
    defer { store.close() }
    let importer = s127Importer(claude: projects, codex: nil)
    s127Drain(importer, store)
    let before = s127Rows(store, source: CLILedgerMeasurementSource.claudeCode)

    // The file is replaced by a SHORTER one: its old lines were counted.
    s127Write([s127ClaudeAssistant(id: "msg_A", at: "2026-09-21T08:00:00.000Z",
                                   input: 10, cacheWrite: 1000, cacheRead: 100_000, output: 5)], to: session)
    let rewritten = s127Drain(importer, store)
    s127Expect(rewritten.rebaselinedFiles == 1 && rewritten.factsWritten == 0,
               "a shrunken file is rebaselined for context only (\(rewritten))")
    s127Expect(s127Rows(store, source: CLILedgerMeasurementSource.claudeCode) == before, "nothing is re-counted")

    s127Write([s127ClaudeAssistant(id: "msg_N", at: "2026-09-21T12:00:00.000Z",
                                   input: 1, cacheWrite: 0, cacheRead: 0, output: 1)], to: session, append: true)
    s127Drain(importer, store)
    let after = s127Rows(store, source: CLILedgerMeasurementSource.claudeCode)
        .first { $0.day == "2026-09-21" && $0.model == "claude-opus-5-5" }
    s127Expect(after?.totals.totalTokens == 301_287, "lines appended after the rebaseline count normally")
}

// MARK: - Week composition

private func s127Fact(
    source: String,
    event: String,
    harness: UsageHarness,
    day: String? = nil,
    week: String? = nil,
    tokens: Int64
) -> UsageLedgerFact {
    let at: Date = day.flatMap(AccountingCalendar.date(fromDayKey:))
        ?? week.flatMap(AccountingCalendar.mondayStart(forWeekKey:))!
    return UsageLedgerFact(
        installationID: s127Installation,
        measurementSource: source,
        sourceEventID: event,
        sourceRevision: 0,
        harness: harness,
        provider: "p",
        model: "m",
        billingClass: .subscriptionIncluded,
        quality: day == nil ? .estimated : .exactSourceRecorded,
        periodGrain: day == nil ? .week : .day,
        dayKey: day,
        weekKey: week,
        counts: UsageLedgerCounts(totalTokens: tokens),
        sourceAtMs: Int64(at.timeIntervalSince1970 * 1000),
        observedAtMs: 1
    )
}

private let s127AllSources = CLILedgerMeasurementSource.all + UsageLedgerLegacyLane.allCases.map(\.measurementSource)

private func s127Composed(_ store: UsageLedgerStore, _ period: UsageReportPeriod) -> [String: Int64] {
    let model = try! UsageReportLedgerSource(ledgerPath: store.databasePathForTests, measurementSources: s127AllSources)
        .readModel(scope: .local(installation: "s127"), period: period, now: Date(timeIntervalSince1970: 1_900_000_000))
    var result: [String: Int64] = [:]
    for row in model.sections.first(where: { $0.dimension == .harness })?.rows ?? [] {
        result[row.label] = Int64(row.totals.totalTokens)
    }
    return result
}

func testS127WeekReadsUseDayFactsOrWeeklyTotalNeverBoth() {
    let root = s127TempDirectory("compose")
    let store = s127Store(root)
    defer { store.close() }
    let legacyClaude = UsageLedgerLegacyLane.claude.measurementSource
    let legacyCodex = UsageLedgerLegacyLane.codex.measurementSource
    let claude = CLILedgerMeasurementSource.claudeCode
    let codex = CLILedgerMeasurementSource.codexCLI
    _ = try! store.apply(facts: [
        // W34: Claude has only a weekly total; Codex has both (days win).
        s127Fact(source: legacyClaude, event: "w34c", harness: .claudeCode, week: "2026-W34", tokens: 1000),
        s127Fact(source: legacyCodex, event: "w34x", harness: .codexCLI, week: "2026-W34", tokens: 999),
        s127Fact(source: codex, event: "d18x", harness: .codexCLI, day: "2026-08-18", tokens: 70),
        // W35: Claude has both — only its day facts count.
        s127Fact(source: legacyClaude, event: "w35c", harness: .claudeCode, week: "2026-W35", tokens: 5000),
        s127Fact(source: claude, event: "d26c", harness: .claudeCode, day: "2026-08-26", tokens: 300),
        // W36 starts Monday 2026-08-31: its weekly total belongs to AUGUST.
        s127Fact(source: legacyClaude, event: "w36c", harness: .claudeCode, week: "2026-W36", tokens: 40),
        // W27 starts Monday 2026-06-29: June, not July.
        s127Fact(source: legacyClaude, event: "w27c", harness: .claudeCode, week: "2026-W27", tokens: 7),
    ], cursors: [])

    s127Expect(s127Composed(store, try! .week("2026-W34")) == ["claudeCode": 1000, "codexCLI": 70],
               "W34: Claude from its weekly total, Codex from its days only")
    s127Expect(s127Composed(store, try! .week("2026-W35")) == ["claudeCode": 300],
               "W35: the day facts win and the weekly total is not added")
    s127Expect(s127Composed(store, try! UsageReportPeriod(grain: .month, key: "2026-08"))
               == ["claudeCode": 1000 + 300 + 40, "codexCLI": 70],
               "a month takes the weekly totals of the weeks that START in it")
    s127Expect(s127Composed(store, try! UsageReportPeriod(grain: .month, key: "2026-06")) == ["claudeCode": 7],
               "a straddling week belongs to the month of its Monday")
    s127Expect(s127Composed(store, try! UsageReportPeriod(grain: .month, key: "2026-07")).isEmpty,
               "and never to the next month too")
    s127Expect(s127Composed(store, try! UsageReportPeriod(grain: .day, key: "2026-08-20")).isEmpty,
               "a day report never shows a weekly total")

    // The read-only API's week read: day facts keyed by their ISO week.
    let weeks = UsageLedgerWeekComposition.weeks(from: "2026-W34", to: "2026-W36")!
    let filter = UsageLedgerWeekComposition.filter(
        weeks: weeks, base: UsageLedgerFilter(grain: .week, measurementSources: s127AllSources)
    )!
    let byWeek = try! store.query(filter, grouping: [.week, .harness], limit: 100).aggregates
        .reduce(into: [String: Int64]()) { $0["\($1.groupKey[0] ?? "-")/\($1.groupKey[1] ?? "-")"] = $1.counters.totalTokens }
    s127Expect(byWeek == ["2026-W34/claudeCode": 1000, "2026-W34/codexCLI": 70,
                          "2026-W35/claudeCode": 300, "2026-W36/claudeCode": 40],
               "a composed week read groups day facts under their week (\(byWeek))")
    s127Expect(UsageLedgerWeekComposition.weeks(from: "2026-W01", to: "2027-W30") == nil,
               "a composed read is bounded by the week-range cap")
    let plain = try! store.query(
        UsageLedgerFilter(grain: .day, periodFrom: "2026-08-17", periodTo: "2026-08-30", measurementSources: s127AllSources),
        grouping: [], limit: 1
    )
    s127Expect(plain.aggregates.first?.counters.totalTokens == 370, "a plain day read is unchanged: day facts only")
}

// MARK: - Legacy weekly archive

private func s127WeeklySnapshot(week: String, totals: [String: Any], summaries: [[String: Any]]) -> Data {
    let monday = AccountingCalendar.mondayStart(forWeekKey: week)!
    var object = totals
    object["weekId"] = week
    object["weekStart"] = monday.timeIntervalSinceReferenceDate
    object["sessionSummaries"] = summaries
    return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

private func s127Summary(_ name: String, week: String, tokens: Int, cost: Double, cacheRead: Int = 0) -> [String: Any] {
    let start = AccountingCalendar.mondayStart(forWeekKey: week)!.addingTimeInterval(3600)
    return [
        "id": UUID().uuidString, "displayName": name,
        "startedAt": start.timeIntervalSinceReferenceDate,
        "finishedAt": start.addingTimeInterval(600).timeIntervalSinceReferenceDate,
        "tokens": tokens, "cost": cost, "activeTime": 10.0, "cacheCreation": 0, "cacheRead": cacheRead,
        "inputTokens": 1, "hookBlocks": 0, "compactions": 0, "toolCounts": ["Bash": 1], "turnCount": 1,
    ]
}

func testS127LegacyArchiveImportsWeekOnlySplitByProjectAndIsIdempotent() {
    let root = s127TempDirectory("legacy")
    let claudeArchive = root.appendingPathComponent("weekly-reports")
    let codexArchive = root.appendingPathComponent("codex-weekly-reports")
    try! FileManager.default.createDirectory(at: claudeArchive, withIntermediateDirectories: true)
    try! FileManager.default.createDirectory(at: codexArchive, withIntermediateDirectories: true)
    try! s127WeeklySnapshot(week: "2026-W30", totals: [
        "totalTokens": 400, "totalCost": 5.0, "totalActiveTime": 30.0, "totalCacheRead": 0,
        "totalCacheCreation": 0, "toolCountsAggregate": ["Bash": 3],
    ], summaries: [
        s127Summary("alpha", week: "2026-W30", tokens: 100, cost: 1.0),
        s127Summary("beta", week: "2026-W30", tokens: 200, cost: 2.5),
    ]).write(to: claudeArchive.appendingPathComponent("2026-W30.json"))
    // An idle week: the app archives zeros for every week.
    try! s127WeeklySnapshot(week: "2026-W31", totals: [
        "totalTokens": 0, "totalCost": 0.0, "totalActiveTime": 0.0,
    ], summaries: []).write(to: claudeArchive.appendingPathComponent("2026-W31.json"))
    // Parts that exceed their whole (cached input): no project split.
    try! s127WeeklySnapshot(week: "2026-W30", totals: [
        "totalTokens": 900, "totalCost": 1.0, "totalActiveTime": 10.0, "totalCacheRead": 0,
    ], summaries: [s127Summary("gamma", week: "2026-W30", tokens: 900, cost: 1.0, cacheRead: 50)])
        .write(to: codexArchive.appendingPathComponent("2026-W30.json"))
    try! Data("not a week".utf8).write(to: claudeArchive.appendingPathComponent("notes.json"))

    let store = s127Store(root, repositories: ["alpha", "beta", "gamma"])
    defer { store.close() }
    let claude = CLILedgerLegacyWeeks.importArchive(
        directory: claudeArchive, lane: .claudeCode, installationID: s127Installation, store: store, importedAtMs: 10
    )
    let codex = CLILedgerLegacyWeeks.importArchive(
        directory: codexArchive, lane: .codexCLI, installationID: s127Installation, store: store, importedAtMs: 10
    )
    s127Expect(claude.imported == 2 && claude.failed.isEmpty, "both week files import; other files are ignored (\(claude))")
    s127Expect(claude.weeksWithUsage == ["2026-W30"], "an all-zero week is not a week with usage")
    s127Expect(codex.imported == 1 && codex.weeksWithUsage == ["2026-W30"], "the Codex archive imports (\(codex))")

    let source = UsageLedgerLegacyLane.claude.measurementSource
    s127Expect((try? store.ledgerFactCount(installationID: s127Installation, measurementSource: source, periodGrain: .day)) == 0,
               "the archive wiring writes no day facts")
    let weeks = try! store.query(
        UsageLedgerFilter(grain: .week, periodFrom: "2026-W30", periodTo: "2026-W31", measurementSources: [source]),
        grouping: [.project, .quality, .provider], limit: 20
    ).aggregates
    let byProject = weeks.reduce(into: [String: Int64]()) { $0[$1.groupKey[0] ?? ""] = $1.counters.totalTokens }
    // Archived 100 / 200 / 100 tokens, CORRECTED for the old per-line
    // overcount (input ÷ 1.9116, output ÷ 2.4342, a remainder's input+output
    // ÷ 2.4325): 1 + 41, 1 + 82, 41.
    s127Expect(weeks.count == 3 && byProject == ["alpha": 42, "beta": 83, UsageProjectAssignments.noProjectPrefix: 41],
               "the corrected week keeps both named summaries and puts the remainder in No project (\(byProject))")
    s127Expect(weeks.allSatisfy { $0.groupKey[1] == MeasurementQuality.estimated.rawValue && $0.groupKey[2] == "anthropic" },
               "Claude weekly totals are labelled estimated (the app counted every streamed line)")
    let money = weeks.reduce(Int64(0)) { $0 + $1.money.subscriptionAPIEquivalent.value }
    let scaled = [1_000_000.0, 2_500_000, 1_500_000].reduce(Int64(0)) { $0 + Int64(($1 / 2.0443).rounded()) }
    s127Expect(money == scaled,
               "costs matching no price level are scaled by the measured cost ratio, per part (\(money) vs \(scaled))")

    let codexWeeks = try! store.query(
        UsageLedgerFilter(grain: .week, periodFrom: "2026-W30", periodTo: "2026-W30",
                          measurementSources: [UsageLedgerLegacyLane.codex.measurementSource]),
        grouping: [.project, .quality], limit: 20
    ).aggregates
    s127Expect(codexWeeks.count == 1
               && codexWeeks.first?.groupKey == [UsageProjectAssignments.noProjectPrefix, MeasurementQuality.reconstructed.rawValue]
               && codexWeeks.first?.counters.totalTokens == 900,
               "an inconsistent week stays one unsplit reconstructed fact (\(codexWeeks))")

    let again = CLILedgerLegacyWeeks.importArchive(
        directory: claudeArchive, lane: .claudeCode, installationID: s127Installation, store: store, importedAtMs: 20
    )
    s127Expect(again.imported == 0 && again.unchanged == 2, "an unchanged archive imports nothing twice (\(again))")
}

func testS127CoverageLeavesPreTranscriptWeeksToTheirWeeklyTotal() {
    let coverage = CLILedgerCoverage(completeFromDayKey: "2026-08-23", legacyWeekKeys: ["2026-W34", "2026-W35"])
    s127Expect(coverage.isRepresentedByWeeklyTotal(dayKey: "2026-08-20"), "a day before complete coverage uses its week total")
    s127Expect(coverage.isRepresentedByWeeklyTotal(dayKey: "2026-08-23"),
               "so does a covered day inside a week that STARTED before coverage (no partial weeks)")
    s127Expect(!coverage.isRepresentedByWeeklyTotal(dayKey: "2026-08-24"), "a fully covered week keeps its days")
    s127Expect(!coverage.isRepresentedByWeeklyTotal(dayKey: "2026-08-10"), "a week with no weekly total keeps its days")
    s127Expect(CLILedgerCoverage.completeFromDayKey(oldestModifiedMs: nil) == nil, "no transcripts, no cutoff")

    // End to end: an old transcript day inside a week with a weekly total is
    // left to that total; a later day is imported.
    let root = s127TempDirectory("coverage")
    let projects = root.appendingPathComponent("projects")
    let old = projects.appendingPathComponent("-p/old.jsonl")
    s127Write([
        s127ClaudeAssistant(id: "m1", at: "2026-08-18T10:00:00.000Z", input: 5, cacheWrite: 0, cacheRead: 0, output: 5),
        s127ClaudeAssistant(id: "m2", at: "2026-08-26T10:00:00.000Z", input: 7, cacheWrite: 0, cacheRead: 0, output: 7),
    ], to: old)
    // Its last write sets the transcript cutoff: 2026-08-20 → complete from 08-21.
    let cutoff = AccountingCalendar.date(fromDayKey: "2026-08-20")!.addingTimeInterval(3600)
    try! FileManager.default.setAttributes([.modificationDate: cutoff], ofItemAtPath: old.path)
    let store = s127Store(root)
    defer { store.close() }
    let importer = s127Importer(claude: projects, codex: nil)
    importer.legacyWeekKeys = [.claudeCode: ["2026-W34"]]
    let outcome = s127Drain(importer, store)
    s127Expect(outcome.eventsCoveredByWeeklyTotal == 1, "the W34 response is left to the weekly total (\(outcome))")
    let rows = s127Rows(store, source: CLILedgerMeasurementSource.claudeCode)
    s127Expect(rows.map(\.day) == ["2026-08-26"], "only the W35 day is a fact (\(rows))")
}

/// #143 review 2: a recent setup (the only transcript was last written on the
/// ended week's Sunday). Sunday's first response was read before visualizer
/// quit; a second one was written while it was closed; on Monday the rollover
/// saved the week's archive before the importer ran. The week already has a
/// day fact, so reports read it from its days: its archive must not leave the
/// second response unread. Returns (archive outcome, the week's report total).
private func s143MondayRelaunch(useOldGate: Bool) -> (CLILedgerLegacyWeeks.Outcome, Int64?) {
    let root = s127TempDirectory("s143-relaunch")
    let projects = root.appendingPathComponent("projects")
    let session = projects.appendingPathComponent("-p/open.jsonl")
    let sunday = "2026-09-20"
    let sundayNoon = AccountingCalendar.date(fromDayKey: sunday)!.addingTimeInterval(12 * 3600)
    s127Write([s127ClaudeAssistant(id: "m1", at: "2026-09-20T12:00:00.000Z", input: 50, cacheWrite: 0, cacheRead: 0, output: 50)],
              to: session)
    try! FileManager.default.setAttributes([.modificationDate: sundayNoon], ofItemAtPath: session.path)
    let store = s127Store(root, repositories: ["alpha", "beta", "gamma"])
    defer { store.close() }
    s127Drain(s127Importer(claude: projects, codex: nil), store)

    // Visualizer is closed: the session answers again, still on Sunday.
    s127Write([s127ClaudeAssistant(id: "m2", at: "2026-09-20T13:00:00.000Z", input: 250, cacheWrite: 0, cacheRead: 0, output: 250)],
              to: session, append: true)
    try! FileManager.default.setAttributes([.modificationDate: sundayNoon.addingTimeInterval(3600)], ofItemAtPath: session.path)
    // Monday relaunch: the rollover saved the week, entries and totals 600.
    let archive = root.appendingPathComponent("weekly-reports")
    try! FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
    try! s127WeeklySnapshot(week: "2026-W38", totals: [
        "totalTokens": 600, "totalCost": 1.0, "totalActiveTime": 60.0, "totalCacheRead": 0, "totalCacheCreation": 0,
    ], summaries: [s127Summary("alpha", week: "2026-W38", tokens: 600, cost: 1.0)])
        .write(to: archive.appendingPathComponent("2026-W38.json"))
    let outcome = CLILedgerLegacyWeeks.importArchive(
        directory: archive, lane: .claudeCode, installationID: s127Installation, store: store, importedAtMs: 10
    )
    let importer = s127Importer(claude: projects, codex: nil)
    importer.legacyWeekKeys = [.claudeCode: useOldGate ? outcome.weeksWithUsage : outcome.weeksStandingInForTranscripts]
    s127Drain(importer, store)
    return (outcome, s127Composed(store, try! .week("2026-W38"))["claudeCode"])
}

func testS143ASavedWeekDoesNotHideTranscriptUsageOfAWeekWithDayFacts() {
    let (outcome, reported) = s143MondayRelaunch(useOldGate: false)
    s127Expect(outcome.weeksWithUsage == ["2026-W38"], "the saved week carries usage (\(outcome))")
    s127Expect(outcome.weeksStandingInForTranscripts.isEmpty,
               "a week that already has a day fact does not stand in for its transcripts (\(outcome))")
    s127Expect(reported == 600, "the report counts both Sunday responses from their days (\(String(describing: reported)))")

    // The previous gate (every week with usage) left the second response
    // unread for good: the report kept the first day fact only.
    let (_, oldReported) = s143MondayRelaunch(useOldGate: true)
    s127Expect(oldReported == 100, "the scenario reproduces the review's loss under the old gate (\(String(describing: oldReported)))")

    // A week with no day fact still stands in for its transcripts.
    let root = s127TempDirectory("s143-no-days")
    let archive = root.appendingPathComponent("weekly-reports")
    try! FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
    try! s127WeeklySnapshot(week: "2026-W30", totals: ["totalTokens": 400, "totalCost": 1.0, "totalActiveTime": 1.0],
                            summaries: []).write(to: archive.appendingPathComponent("2026-W30.json"))
    let store = s127Store(root, repositories: ["alpha", "beta", "gamma"])
    defer { store.close() }
    let fresh = CLILedgerLegacyWeeks.importArchive(
        directory: archive, lane: .claudeCode, installationID: s127Installation, store: store, importedAtMs: 10
    )
    s127Expect(fresh.weeksStandingInForTranscripts == ["2026-W30"], "a week with no day fact stands in (\(fresh))")
}

/// #143 review 3: a week saved by this build (marked
/// `writtenAlongsideTranscriptLedger`) with `marker` as the key's JSON value
/// (nil leaves the key out, as every older archive does).
private func s143SavedWeek(_ week: String, tokens: Int, marker: Any?) -> Data {
    var totals: [String: Any] = [
        "totalTokens": tokens, "totalCost": 1.0, "totalActiveTime": 60.0, "totalCacheRead": 0, "totalCacheCreation": 0,
    ]
    if let marker { totals[CLILedgerLegacyWeeks.transcriptLedgerMarkerKey] = marker }
    return s127WeeklySnapshot(week: week, totals: totals,
                              summaries: [s127Summary("alpha", week: week, tokens: tokens, cost: 1.0)])
}

private struct S143Replay {
    var outcome: CLILedgerLegacyWeeks.Outcome
    var reported: Int64?
    var relaunchReported: Int64?
    var relaunchFacts: Int
}

/// #143 review 3's replay: a recent Claude Code setup whose ledger has no day
/// fact for the ended week yet. One Sunday session in the main projects root
/// (100 tokens) and one in another supported profile home (500), both last
/// written that Sunday. On Monday the rollover saved the week (100 tokens:
/// visualizer saw only the main session) BEFORE the first ledger round.
private func s143ReviewThreeReplay(marker: Any?, transcripts: Bool = true) -> S143Replay {
    let root = s127TempDirectory("s143-review3")
    let projects = root.appendingPathComponent("projects")
    let profile = root.appendingPathComponent("profile-home/projects")
    let sunday = AccountingCalendar.date(fromDayKey: "2026-09-20")!
    if transcripts {
        let main = projects.appendingPathComponent("-p/open.jsonl")
        s127Write([s127ClaudeAssistant(id: "m1", at: "2026-09-20T12:00:00.000Z", input: 50, cacheWrite: 0, cacheRead: 0, output: 50)],
                  to: main)
        try! FileManager.default.setAttributes([.modificationDate: sunday.addingTimeInterval(12 * 3600)], ofItemAtPath: main.path)
        let other = profile.appendingPathComponent("-q/other.jsonl")
        s127Write([s127ClaudeAssistant(id: "p1", at: "2026-09-20T15:00:00.000Z", input: 250, cacheWrite: 0, cacheRead: 0,
                                       output: 250, cwd: "/Users/someone/code/beta")], to: other)
        try! FileManager.default.setAttributes([.modificationDate: sunday.addingTimeInterval(15 * 3600)], ofItemAtPath: other.path)
    }
    let archive = root.appendingPathComponent("weekly-reports")
    try! FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
    try! s143SavedWeek("2026-W38", tokens: 100, marker: marker).write(to: archive.appendingPathComponent("2026-W38.json"))

    let store = s127Store(root, repositories: ["alpha", "beta", "gamma"])
    defer { store.close() }
    func launch(importedAtMs: Int64) -> CLILedgerLegacyWeeks.Outcome {
        // The app's order: the archive first, then the transcript rounds.
        let outcome = CLILedgerLegacyWeeks.importArchive(
            directory: archive, lane: .claudeCode, installationID: s127Installation, store: store, importedAtMs: importedAtMs
        )
        let importer = s127Importer(claude: projects, codex: nil)
        importer.configuration.additionalClaudeProjectsRoots = [profile]
        importer.legacyWeekKeys = [.claudeCode: outcome.weeksStandingInForTranscripts]
        s127Drain(importer, store)
        return outcome
    }
    let outcome = launch(importedAtMs: 10)
    let reported = s127Composed(store, try! .week("2026-W38"))["claudeCode"]
    // A relaunch: a second importer instance, the archive imported again.
    let relaunch = launch(importedAtMs: 20)
    let facts = (try? store.ledgerFactCount(installationID: s127Installation,
                                            measurementSource: CLILedgerMeasurementSource.claudeCode, periodGrain: .day)) ?? -1
    s127Expect(relaunch.imported == 0 && relaunch.unchanged == 1, "an unchanged saved week imports nothing twice (\(relaunch))")
    return S143Replay(outcome: outcome, reported: reported,
                      relaunchReported: s127Composed(store, try! .week("2026-W38"))["claudeCode"], relaunchFacts: facts)
}

func testS143AWeekSavedAlongsideTheLedgerNeverStandsInForTranscripts() {
    let marked = s143ReviewThreeReplay(marker: true)
    s127Expect(marked.outcome.weeksWithUsage == ["2026-W38"] && marked.outcome.weeksStandingInForTranscripts.isEmpty,
               "a week saved alongside the ledger never stands in, even with no day fact (\(marked.outcome))")
    s127Expect(marked.reported == 600,
               "both Sunday transcripts, in both roots, are read and reported (\(String(describing: marked.reported)))")
    s127Expect(marked.relaunchReported == 600 && marked.relaunchFacts == 2,
               "a relaunch changes nothing (\(String(describing: marked.relaunchReported)), \(marked.relaunchFacts) day facts)")

    // The same replay with an archive that is not marked (any older build's)
    // keeps today's rule: the week stands in, both transcripts are skipped,
    // and the report shows the archive corrected for the per-line overcount.
    let unmarked = s143ReviewThreeReplay(marker: nil)
    s127Expect(unmarked.outcome.weeksStandingInForTranscripts == ["2026-W38"],
               "an unmarked archive still stands in for a week with no day fact (\(unmarked.outcome))")
    s127Expect(unmarked.reported == 42 && unmarked.relaunchReported == 42 && unmarked.relaunchFacts == 0,
               "the unmarked replay reproduces review 3's loss: gated and corrected (\(String(describing: unmarked.reported)))")
    // Only a JSON `true` marks an archive.
    for value in [false, "true", 1, NSNull()] as [Any] {
        let other = s143ReviewThreeReplay(marker: value)
        s127Expect(other.outcome.weeksStandingInForTranscripts == ["2026-W38"] && other.reported == 42,
                   "a marker of \(value) is read as unmarked (\(other.outcome), \(String(describing: other.reported)))")
    }
}

func testS143AWeekSavedAlongsideTheLedgerIsAnUncorrectedFallback() {
    // Only a top-level JSON boolean `true` marks an archive.
    let base = s143SavedWeek("2026-W38", tokens: 100, marker: nil)
    s127Expect(!CLILedgerLegacyWeeks.isWrittenAlongsideTranscriptLedger(base)
               && CLILedgerLegacyWeeks.isWrittenAlongsideTranscriptLedger(s143SavedWeek("2026-W38", tokens: 100, marker: true))
               && !CLILedgerLegacyWeeks.isWrittenAlongsideTranscriptLedger(s143SavedWeek("2026-W38", tokens: 100, marker: false))
               && !CLILedgerLegacyWeeks.isWrittenAlongsideTranscriptLedger(s143SavedWeek("2026-W38", tokens: 100, marker: 1))
               && !CLILedgerLegacyWeeks.isWrittenAlongsideTranscriptLedger(s143SavedWeek("2026-W38", tokens: 100, marker: "true"))
               && !CLILedgerLegacyWeeks.isWrittenAlongsideTranscriptLedger(s143SavedWeek("2026-W38", tokens: 100, marker: ["x": true]))
               && !CLILedgerLegacyWeeks.isWrittenAlongsideTranscriptLedger(Data("{\"writtenAlongsideTranscriptLedger\": tru".utf8))
               && !CLILedgerLegacyWeeks.isWrittenAlongsideTranscriptLedger(Data("[true]".utf8)),
               "missing, false, numeric, string, nested and malformed markers all mean unmarked")
    s127Expect(CLILedgerLegacyWeeks.options(for: .claudeCode, archive: base) == CLILedgerLegacyWeeks.options(for: .claudeCode),
               "an unmarked archive keeps today's options")

    // A marked week with no transcripts on disk: the report falls back to the
    // archive's full, uncorrected total, labelled reconstructed (measured once
    // per response, not approximate).
    let replay = s143ReviewThreeReplay(marker: true, transcripts: false)
    s127Expect(replay.reported == 100 && replay.relaunchReported == 100,
               "the report shows the saved week's full total (\(String(describing: replay.reported)))")
    let root = s127TempDirectory("s143-fallback")
    let archive = root.appendingPathComponent("weekly-reports")
    let codexArchive = root.appendingPathComponent("codex-weekly-reports")
    try! FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
    try! FileManager.default.createDirectory(at: codexArchive, withIntermediateDirectories: true)
    try! s143SavedWeek("2026-W38", tokens: 100, marker: true).write(to: archive.appendingPathComponent("2026-W38.json"))
    try! s143SavedWeek("2026-W38", tokens: 300, marker: true).write(to: codexArchive.appendingPathComponent("2026-W38.json"))
    let store = s127Store(root)
    defer { store.close() }
    let claude = CLILedgerLegacyWeeks.importArchive(directory: archive, lane: .claudeCode, installationID: s127Installation,
                                                    store: store, importedAtMs: 10)
    let codex = CLILedgerLegacyWeeks.importArchive(directory: codexArchive, lane: .codexCLI, installationID: s127Installation,
                                                   store: store, importedAtMs: 10)
    s127Expect(claude.imported == 1 && codex.imported == 1 && claude.weeksStandingInForTranscripts.isEmpty
               && codex.weeksStandingInForTranscripts.isEmpty,
               "both lanes import a marked week as a fallback that never stands in (\(claude), \(codex))")
    let weeks = try! store.query(
        UsageLedgerFilter(grain: .week, periodFrom: "2026-W38", periodTo: "2026-W38",
                          measurementSources: UsageLedgerLegacyLane.allCases.map(\.measurementSource)),
        grouping: [.harness, .quality], limit: 20
    ).aggregates.reduce(into: [String: Int64]()) { $0["\($1.groupKey[0] ?? "-")/\($1.groupKey[1] ?? "-")"] = $1.counters.totalTokens }
    s127Expect(weeks == ["claudeCode/reconstructed": 100, "codexCLI/reconstructed": 300],
               "marked weeks are uncorrected and reconstructed in both lanes (\(weeks))")
    let model = try! UsageReportLedgerSource(ledgerPath: store.databasePathForTests, measurementSources: s127AllSources)
        .readModel(scope: .local(installation: "s127"), period: try! .week("2026-W38"), now: Date(timeIntervalSince1970: 1_900_000_000))
    s127Expect(model.qualityWarnings.contains("weekly_total_only:claudeCode:2026-W38")
               && !model.qualityWarnings.contains { $0.hasPrefix("approximate_weekly_total:") },
               "the report says weekly total only, never approximate (\(model.qualityWarnings))")
    s127Expect(!UsageReportsPresentation.coverageNotes(for: model).contains { $0.contains("over-counted") },
               "and never says the week was corrected (\(UsageReportsPresentation.coverageNotes(for: model)))")

    // Another Mac's dropped folder: its marked week is not corrected either;
    // its unmarked week still is.
    let local = s127TempDirectory("s143-machine")
    let folder = local.appendingPathComponent(UsageLedgerMachineImport.importDirectoryName).appendingPathComponent("travel")
    try! FileManager.default.createDirectory(at: folder.appendingPathComponent("weekly-reports"), withIntermediateDirectories: true)
    try! s143SavedWeek("2026-W38", tokens: 100, marker: true)
        .write(to: folder.appendingPathComponent("weekly-reports/2026-W38.json"))
    try! s143SavedWeek("2026-W30", tokens: 100, marker: nil)
        .write(to: folder.appendingPathComponent("weekly-reports/2026-W30.json"))
    let localStore = s127Store(local)
    defer { localStore.close() }
    let outcomes = UsageLedgerMachineImport.importDroppedFolders(
        importRoot: local.appendingPathComponent(UsageLedgerMachineImport.importDirectoryName), store: localStore,
        localArchiveRoot: nil, localMachineID: "s127-machine", nowMs: 1_000
    )
    guard case .imported? = outcomes.first?.result, let installation = outcomes.first?.installationID else {
        s127Expect(false, "the dropped folder imports (\(outcomes))")
        return
    }
    let other = try! localStore.query(
        UsageLedgerFilter(grain: .week, periodFrom: "2026-W30", periodTo: "2026-W38",
                          measurementSources: [UsageLedgerLegacyLane.claude.measurementSource], installationID: installation),
        grouping: [.week, .quality], limit: 20
    ).aggregates.reduce(into: [String: Int64]()) { $0["\($1.groupKey[0] ?? "-")/\($1.groupKey[1] ?? "-")"] = $1.counters.totalTokens }
    s127Expect(other == ["2026-W38/reconstructed": 100, "2026-W30/estimated": 42],
               "another Mac's marked week is uncorrected; its older week is still corrected (\(other))")
}

func testS143TheAppMarksTheWeeksItSaves() {
    func source(_ relative: String) -> String {
        let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(relative)
        return (try? sourceText(contentsOf: url, encoding: .utf8)) ?? ""
    }
    let models = "visualizer/visualizer/ClaudeVisualizer/Models/"
    let snapshot = source(models + "WeeklySnapshot.swift")
    let accumulator = source(models + "WeeklyAccumulator.swift")
    let scanner = source("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
    let key = CLILedgerLegacyWeeks.transcriptLedgerMarkerKey
    // The Swift property is the archive key (default `Codable`), optional so
    // every older archive decodes exactly as before.
    s127Expect(snapshot.contains("var \(key): Bool? = nil") && !snapshot.contains("case \(key) ="),
               "WeeklySnapshot carries the marker as an optional field named like the key Core reads")
    if let writer = accumulator.range(of: "private func writeWeeklyArchive(") {
        let body = String(accumulator[writer.lowerBound...].prefix(2_500))
        s127Expect(body.contains("\(key): true"), "the rollover's archive writer marks the week it saves")
    } else {
        s127Expect(false, "the archive writer is in WeeklyAccumulator")
    }
    s127Expect(scanner.contains("\(key): snapshot.\(key)"), "the Codex archive backfill keeps the marker when it rewrites a week")
    s127Expect(snapshot.components(separatedBy: "\(key): \(key)").count - 1 == 2,
               "the archive views rebuilt for OpenCode and Hermes keep it too")
}

func testS127ReportNotesNameWeeklyOnlyWeeks() {
    let root = s127TempDirectory("notes")
    let store = s127Store(root)
    defer { store.close() }
    // A measured (not corrected) weekly total: the plain weekly-only note.
    var weekly = s127Fact(source: UsageLedgerLegacyLane.claude.measurementSource, event: "w34", harness: .claudeCode,
                          week: "2026-W34", tokens: 1000)
    weekly.quality = .reconstructed
    _ = try! store.apply(facts: [
        weekly,
        s127Fact(source: CLILedgerMeasurementSource.claudeCode, event: "d25", harness: .claudeCode,
                 day: "2026-08-25", tokens: 5),
    ], cursors: [])
    func model(_ period: UsageReportPeriod) -> UsageReportReadModel {
        try! UsageReportLedgerSource(ledgerPath: store.databasePathForTests, measurementSources: s127AllSources)
            .readModel(scope: .local(installation: "s127"), period: period, now: Date(timeIntervalSince1970: 1_900_000_000))
    }
    let week = model(try! .week("2026-W34"))
    s127Expect(week.qualityWarnings.contains("weekly_total_only:claudeCode:2026-W34")
               && week.qualityWarnings.contains("daily_detail_from:claudeCode:2026-08-25"),
               "a week report names the weekly-only week and where daily detail starts (\(week.qualityWarnings))")
    s127Expect(UsageReportsPresentation.coverageNotes(for: week)
               == ["Claude Code: weekly totals only for 2026-W34 (daily detail starts 2026-08-25)."],
               "the note is plain language (\(UsageReportsPresentation.coverageNotes(for: week)))")
    let day = model(try! UsageReportPeriod(grain: .day, key: "2026-08-19"))
    s127Expect(day.overall.factCount == 0, "a day inside a weekly-only week shows no invented daily share")
    s127Expect(UsageReportsPresentation.coverageNotes(for: day).first?.hasPrefix(
        "Claude Code: no daily detail for this day; its usage is inside the 2026-W34 weekly total") == true,
               "and says why (\(UsageReportsPresentation.coverageNotes(for: day)))")
    s127Expect(model(try! .week("2026-W35")).qualityWarnings.isEmpty, "a week with daily detail carries no note")
}

// MARK: - Privacy and schema

private func s127TextColumns(_ path: String, table: String) -> [String] {
    var database: OpaquePointer?
    guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else { return [] }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "SELECT * FROM \(table);", -1, &statement, nil) == SQLITE_OK,
          let statement else { return [] }
    defer { sqlite3_finalize(statement) }
    var values: [String] = []
    while sqlite3_step(statement) == SQLITE_ROW {
        for index in 0..<sqlite3_column_count(statement) where sqlite3_column_type(statement, index) == SQLITE_TEXT {
            values.append(String(cString: sqlite3_column_text(statement, index)))
        }
    }
    return values
}

func testS127LedgerFactsAndCursorsCarryNoPathsOrPrompts() {
    let root = s127TempDirectory("privacy")
    let projects = root.appendingPathComponent("projects")
    let sessions = root.appendingPathComponent("sessions")
    let secretCwd = "/Users/sentinel-user/sentinel-parent/alpha"
    s127Write([
        ["type": "user", "timestamp": "2026-09-21T07:59:00.000Z", "cwd": secretCwd,
         "message": ["role": "user", "content": "SENTINEL-PROMPT-TEXT"]],
        s127ClaudeAssistant(id: "msg_A", at: "2026-09-21T08:00:00.000Z", input: 1, cacheWrite: 0, cacheRead: 0,
                            output: 1, content: [["type": "text", "text": "SENTINEL-RESPONSE-TEXT"]], cwd: secretCwd),
    ], to: projects.appendingPathComponent("-Users-sentinel-user-sentinel-parent-alpha/sess-1.jsonl"))
    s127Write(s127CodexLines(), to: s127CodexRollout(sessions))
    let store = s127Store(root)
    s127Drain(s127Importer(claude: projects, codex: sessions), store)
    let path = store.databasePathForTests
    store.close()
    let text = (s127TextColumns(path, table: "usage_fact") + s127TextColumns(path, table: "source_cursor"))
        .joined(separator: "\n")
    for forbidden in ["sentinel-user", "sentinel-parent", "SENTINEL-PROMPT", "SENTINEL-RESPONSE",
                      "SENTINEL-INSTRUCTIONS", "/Users/", "projects", ".jsonl", "rollout-2026"] {
        s127Expect(!text.contains(forbidden), "no fact or cursor retains \(forbidden)")
    }
    s127Expect(text.contains("alpha") && text.contains("beta"),
               "the ledger retains both folder basenames as repair hints without their paths")
}

func testS127TranscriptCursorPositionRoundTripsAndCounterLanesAreUnchanged() {
    let root = s127TempDirectory("cursor")
    let store = s127Store(root)
    defer { store.close() }
    s127Expect((try? store.schemaVersion()) == UsageLedgerStore.currentSchemaVersion, "the v4 migration is applied")
    let position = UsageLedgerTranscriptPosition(
        byteOffset: 120, sourceSizeBytes: 130, sourceModifiedMs: 99,
        carryIdentity: "m0123", carryModel: "claude-opus-5-5", carryLabel: "alpha", carryAtMs: 42
    )
    let update = UsageLedgerCursorUpdate(
        adapterID: CLILedgerLane.claudeCode.adapterID, cursorID: "cc-test", sourceRevision: 0,
        basis: UsageLedgerCursorBasis(inputTokens: 1), observedAtMs: 5, transcript: position
    )
    _ = try! store.apply(facts: [], cursors: [update])
    let record = try! store.cursor(adapterID: CLILedgerLane.claudeCode.adapterID, cursorID: "cc-test")
    s127Expect(record?.transcript == position && record?.contentDigest == update.contentDigest,
               "a transcript position round-trips through the cursor row")
    var moved = update
    moved.transcript?.byteOffset = 121
    s127Expect(moved.contentDigest != update.contentDigest, "the digest covers the position")
    do {
        _ = try store.apply(facts: [], cursors: [moved])
        s127Expect(false, "a different position at the same revision must conflict")
    } catch {}
    let counterLane = UsageLedgerCursorUpdate(
        adapterID: "hermes-state-db-v1", cursorID: "k", sourceRevision: 0,
        basis: UsageLedgerCursorBasis(totalTokens: 5), observedAtMs: 1
    )
    s127Expect(counterLane.contentDigest == counterLane.basis.contentDigest,
               "a counter lane's cursor digest is exactly its pre-v4 basis digest")
    _ = try! store.apply(facts: [], cursors: [counterLane])
    s127Expect(try! store.cursor(adapterID: "hermes-state-db-v1", cursorID: "k")?.transcript == nil,
               "a counter lane stores no position")
    let overlong = UsageLedgerTranscriptPosition(
        byteOffset: 0, sourceSizeBytes: 0, sourceModifiedMs: 0,
        carryIdentity: String(repeating: "x", count: 65)
    )
    s127Expect((try? overlong.validate()) == nil, "the carried identity is bounded to 64 characters")
    s127Expect(PathFormatting.projectLabel(fromWorkingDirectory: "/private/tmp/jobbot_claude_x1") == "tmp"
               && PathFormatting.projectLabel(fromWorkingDirectory: "/Users/a/code/visualizer/") == "visualizer"
               && PathFormatting.projectLabel(fromWorkingDirectory: "/") == nil,
               "project labels are basenames, temp dirs collapse to one label")
}

func testS127AppWiresTheLaneOffTheScanPathsAndIntoEveryAllowlist() {
    func source(_ relative: String) -> String {
        let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(relative)
        return (try? sourceText(contentsOf: url, encoding: .utf8)) ?? ""
    }
    let app = "visualizer/visualizer/ClaudeVisualizer/Services/"
    let scanner = source(app + "SessionScanner.swift")
    let service = source(app + "CLILedgerIngestionService.swift")
    s127Expect(scanner.contains("startCLILedgerLane()") && scanner.contains("await service.stop()"),
               "the scanner starts and stops the CLI lane with polling")
    s127Expect(!scanner.contains("CLILedgerImporter"), "the scanner never runs an import round itself")
    s127Expect(service.contains("actor CLILedgerIngestionService") && service.contains("CLILedgerTiming.roundByteBudget")
               && service.contains("CLILedgerLegacyWeeks.importArchive"),
               "the lane runs on its own actor, bounded per round, and imports the weekly archive")
    for file in ["UsageReportCoordinator.swift"] {
        s127Expect(source(app + file).contains("CLILedgerMeasurementSource.all"),
                   "\(file) lets reports read the CLI lanes")
    }
    let core = source("Sources/ClaudeVisualizerCore/CLILedgerIngestion.swift")
    s127Expect(core.contains("JSONLChunkReader.forEachChunk") && !core.contains("readDataToEndOfFile"),
               "transcripts are read in bounded chunks, never whole")
}

// MARK: - Corrected Claude archive (owner decision, s127)

private func s127PricedSummary(
    _ name: String, week: String, input: Int, cacheWrite: Int, cacheRead: Int, output: Int, level: Double
) -> [String: Any] {
    let start = AccountingCalendar.mondayStart(forWeekKey: week)!.addingTimeInterval(7200)
    let cost = level * (Double(input) + 1.25 * Double(cacheWrite) + 0.1 * Double(cacheRead) + 5 * Double(output)) / 1e6
    return [
        "id": UUID().uuidString, "displayName": name,
        "startedAt": start.timeIntervalSinceReferenceDate,
        "finishedAt": start.addingTimeInterval(600).timeIntervalSinceReferenceDate,
        "tokens": input + cacheWrite + cacheRead + output, "cost": cost, "activeTime": 60.0,
        "cacheCreation": cacheWrite, "cacheRead": cacheRead, "inputTokens": input,
        "hookBlocks": 0, "compactions": 0, "toolCounts": ["Bash": 2], "turnCount": 1,
    ]
}

/// W33 (10–16 Aug 2026): Opus 5 was already in use, priced by the old
/// registry's generic `opus` $15 level.
private func s127ArchiveW33() -> Data {
    let summaries = [
        s127PricedSummary("alpha", week: "2026-W33", input: 1000, cacheWrite: 100_000, cacheRead: 1_000_000, output: 20_000, level: 15),
        s127PricedSummary("beta", week: "2026-W33", input: 500, cacheWrite: 50_000, cacheRead: 400_000, output: 8_000, level: 10),
        // A model switch mid-session: its price level matches no single rate.
        s127PricedSummary("gamma", week: "2026-W33", input: 100, cacheWrite: 10_000, cacheRead: 90_000, output: 1_000, level: 7),
    ]
    let tokens = summaries.reduce(0) { $0 + ($1["tokens"] as! Int) }
    let cost = summaries.reduce(0.0) { $0 + ($1["cost"] as! Double) }
    return s127WeeklySnapshot(week: "2026-W33", totals: [
        "totalTokens": tokens, "totalCost": cost, "totalActiveTime": 180.0,
        "totalCacheRead": 1_490_000, "totalCacheCreation": 160_000, "toolCountsAggregate": ["Bash": 6],
    ], summaries: summaries)
}

func testS127ClaudeArchiveCorrectionScalesTokensAndRepricesByImpliedModel() {
    let c = UsageLedgerLegacyCorrection.claudeArchiveOvercountV2
    s127Expect(c.version == "claude-archive-overcount-v2", "the correction is versioned")
    let alpha = c.correct(input: 1000, cacheWrite: 100_000, cacheRead: 1_000_000, total: 1_121_000,
                          costMicro: s127MicroUSD(15 * (1000 + 125_000 + 100_000 + 100_000) / 1e6), weekKey: "2026-W33")
    s127Expect(alpha.input == 523 && alpha.cacheWrite == 41_237 && alpha.cacheRead == 531_096 && alpha.output == 8_216,
               "each token kind is divided by its measured overcount (\(alpha))")
    s127Expect(alpha.total == 523 + 41_237 + 531_096 + 8_216, "the corrected total is the corrected kinds")
    s127Expect(alpha.method == .repriced(model: "claude-opus-5"),
               "the generic-opus $15 level in a week after 2026-08-09 is Opus 5 (\(alpha.method))")
    let opus5 = ModelPricing.forModel("claude-opus-5")
        .cost(inputTokens: 523, cacheCreationTokens: 41_237, cacheReadTokens: 531_096, outputTokens: 8_216)
    s127Expect(alpha.costMicro == s127MicroUSD(opus5), "and is re-priced at today's Opus 5 rate ($5/$25)")

    let before = c.correct(input: 1000, cacheWrite: 100_000, cacheRead: 1_000_000, total: 1_121_000,
                           costMicro: s127MicroUSD(15 * 325_000 / 1e6), weekKey: "2026-W26")
    s127Expect(before.method == .repriced(model: "claude-opus-4-1"),
               "with every Opus in use already listed, $15 was Opus 4/4.1's own rate")
    let fable = c.correct(input: 500, cacheWrite: 50_000, cacheRead: 400_000, total: 458_500,
                          costMicro: s127MicroUSD(10 * (500 + 62_500 + 40_000 + 40_000) / 1e6), weekKey: "2026-W33")
    s127Expect(fable.method == .repriced(model: "claude-fable-5"), "the $10 level is Fable 5")
    let mixed = c.correct(input: 100, cacheWrite: 10_000, cacheRead: 90_000, total: 101_100,
                          costMicro: 700_000, weekKey: "2026-W33")
    s127Expect(mixed.method == .scaled && mixed.costMicro == Int64((700_000 / 2.0443).rounded()),
               "a cost matching no single price level is scaled by the measured cost ratio")
    let early = c.correct(input: 10, cacheWrite: 0, cacheRead: 0, total: 20, costMicro: 3 * 60, weekKey: "2026-W24")
    s127Expect(early.method == .scaled, "$3 before the Fable fix week is ambiguous (Sonnet or mis-priced Fable)")
    let whole = c.correctWhole(total: 2_000, cacheWrite: 500, cacheRead: 1_000, costMicro: 20_443)
    s127Expect(whole.total == 206 + 531 + 206 && whole.costMicro == 10_000,
               "a weekly remainder corrects cache kinds, input+output together, and cost by ratio (\(whole))")
}

func testS127CorrectedArchiveImportSupersedesTheUncorrectedFacts() {
    let root = s127TempDirectory("corrected")
    let store = s127Store(root, repositories: ["alpha", "beta", "gamma"])
    defer { store.close() }
    let data = s127ArchiveW33()
    let identity = UsageLedgerLegacySourceIdentity(shape: .weeklySnapshot, lane: .claude, sourceName: "2026-W33.json")
    var uncorrected = CLILedgerLegacyWeeks.options(for: .claudeCode)
    uncorrected.correction = nil
    let old = try! UsageLedgerLegacyImport.plan(data: data, identity: identity, installationID: s127Installation,
                                                importedAtMs: 1, options: uncorrected)
    _ = try! store.importLegacyPlan(old, importedAtMs: 1)
    let corrected = try! UsageLedgerLegacyImport.plan(data: data, identity: identity, installationID: s127Installation,
                                                      importedAtMs: 2, options: CLILedgerLegacyWeeks.options(for: .claudeCode))
    s127Expect(corrected.contentDigest != old.contentDigest, "the correction version changes the import digest")
    let outcome = try! store.importLegacyPlan(corrected, importedAtMs: 2)
    s127Expect(outcome == .imported(sequence: 2, supersededDigest: old.contentDigest, factCount: corrected.facts.count),
               "the corrected import supersedes the uncorrected one (\(outcome))")
    s127Expect((try! store.importLegacyPlan(corrected, importedAtMs: 3)) == .unchanged(sequence: 2), "and is then a no-op")

    let source = UsageLedgerLegacyLane.claude.measurementSource
    let rows = try! store.query(
        UsageLedgerFilter(grain: .week, periodFrom: "2026-W33", periodTo: "2026-W33", measurementSources: [source]),
        grouping: [.project, .quality], limit: 20
    ).aggregates
    let total = rows.reduce(Int64(0)) { $0 + ($1.counters.totalTokens ?? 0) }
    let expected = corrected.facts.reduce(Int64(0)) { $0 + ($1.counts.totalTokens ?? 0) }
    let raw = old.facts.reduce(Int64(0)) { $0 + ($1.counts.totalTokens ?? 0) }
    s127Expect(total == expected && total < raw / 3 * 2, "only the corrected facts remain (\(total) vs raw \(raw))")
    s127Expect(rows.allSatisfy { $0.groupKey[1] == MeasurementQuality.estimated.rawValue }, "corrected weeks stay estimated")
    let alpha = rows.first { $0.groupKey[0] == "alpha" }
    s127Expect(alpha?.counters.outputTokens == 8_216 && alpha?.counters.inputTokens == 523,
               "a project fact carries its corrected token kinds (\(String(describing: alpha?.counters)))")
    let money = rows.reduce(Int64(0)) { $0 + $1.money.subscriptionAPIEquivalent.value }
    let oldMoney = old.facts.reduce(Int64(0)) { $0 + ($1.money.first?.amount.value ?? 0) }
    s127Expect(money < oldMoney / 3, "Opus 5 re-pricing and the overcount correction cut the week's cost (\(money) vs \(oldMoney))")
}

func testS127ApproximateWeeksAreLabelledInReportsAndHistory() {
    let root = s127TempDirectory("approximate")
    let archiveDir = root.appendingPathComponent("weekly-reports")
    try! FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
    try! s127ArchiveW33().write(to: archiveDir.appendingPathComponent("2026-W33.json"))
    let store = s127Store(root, repositories: ["alpha", "beta", "gamma"])
    defer { store.close() }
    _ = CLILedgerLegacyWeeks.importArchive(directory: archiveDir, lane: .claudeCode, installationID: s127Installation,
                                           store: store, importedAtMs: 1)
    var codexWeek = s127Fact(source: UsageLedgerLegacyLane.codex.measurementSource, event: "x33", harness: .codexCLI,
                             week: "2026-W33", tokens: 9)
    codexWeek.quality = .reconstructed
    _ = try! store.apply(facts: [
        s127Fact(source: CLILedgerMeasurementSource.claudeCode, event: "d25", harness: .claudeCode,
                 day: "2026-08-25", tokens: 5),
        codexWeek,
    ], cursors: [])
    func model(_ period: UsageReportPeriod) -> UsageReportReadModel {
        try! UsageReportLedgerSource(ledgerPath: store.databasePathForTests, measurementSources: s127AllSources)
            .readModel(scope: .local(installation: "s127"), period: period, now: Date(timeIntervalSince1970: 1_900_000_000))
    }
    let week = model(try! .week("2026-W33"))
    s127Expect(week.qualityWarnings.contains("approximate_weekly_total:claudeCode:2026-W33")
               && !week.qualityWarnings.contains("approximate_weekly_total:codexCLI:2026-W33"),
               "only the corrected Claude week is marked approximate (\(week.qualityWarnings))")
    let notes = UsageReportsPresentation.coverageNotes(for: week)
    s127Expect(notes.contains("Claude Code before 25 Aug: approximate — corrected from weekly summaries that over-counted "
                              + "(2026-W33; weekly totals only)."),
               "the note says approximate and why (\(notes))")
    let day = model(try! UsageReportPeriod(grain: .day, key: "2026-08-12"))
    s127Expect(UsageReportsPresentation.coverageNotes(for: day).contains { $0.contains("which is approximate") },
               "a day inside a corrected week says its weekly total is approximate")

    guard let built = try? UsageHistoryDocument.build(store: store, measurementSources: s127AllSources,
                                                      localMachineID: nil, now: Date(timeIntervalSince1970: 1_790_000_000)),
          let weeks = built.document["weeks"] as? [[String: Any]],
          let w33 = weeks.first(where: { $0["week"] as? String == "2026-W33" }),
          let approximate = w33["approximate"] as? [String: [Int64]],
          let dimensions = built.document["dimensions"] as? [String: Any],
          let tool = dimensions["tool"] as? [String: Any],
          let series = tool["series"] as? [[String: Any]],
          let coverage = built.document["coverage"] as? [String: Any],
          let reasons = coverage["reasons"] as? [String] else {
        s127Expect(false, "the history document carries the corrected week")
        return
    }
    let claudePosition = series.firstIndex { ($0["key"] as? String) == UsageHarness.claudeCode.rawValue }.map(Int64.init)
    s127Expect(claudePosition != nil && approximate["tool"] == [claudePosition!],
               "only Claude Code's weekly part is flagged approximate (\(approximate), \(series))")
    s127Expect(reasons.contains("some_weekly_totals_are_approximate"), "the history coverage names approximate totals")
}

// MARK: - Round 4: hourly table (owner: "within a month what are the hours you were using it the most")

/// Claude Code and Codex CLI transcripts record their usage by hour as well:
/// the hours of each day add up EXACTLY to the day facts (counts and money),
/// a response whose lines straddle an hour stays in the hour it began (the
/// instant that set its day), small reads and appended lines change nothing,
/// and an idle round adds nothing.
func testRound4TranscriptHoursAddUpToTheDayFacts() {
    let root = s127TempDirectory("round4-hours")
    defer { try? FileManager.default.removeItem(at: root) }
    let projects = root.appendingPathComponent("projects")
    let sessions = root.appendingPathComponent("sessions")
    let session = projects.appendingPathComponent("-Users-someone-code-alpha/sess-1.jsonl")
    s127Write(s127ClaudeSessionLines() + [
        // One response streamed across an hour boundary (15:59:59Z → 16:00:05Z).
        s127ClaudeAssistant(id: "msg_H", at: "2026-09-21T15:59:59.000Z", input: 4, cacheWrite: 0, cacheRead: 10, output: 5),
        s127ClaudeAssistant(id: "msg_H", at: "2026-09-21T16:00:05.000Z", input: 4, cacheWrite: 0, cacheRead: 10, output: 300),
        // 23:59 and 00:30 New York: two different days.
        s127ClaudeAssistant(id: "msg_N1", at: "2026-09-22T03:59:00.000Z", input: 7, cacheWrite: 1, cacheRead: 70, output: 9),
        s127ClaudeAssistant(id: "msg_N2", at: "2026-09-22T04:30:00.000Z", input: 8, cacheWrite: 2, cacheRead: 80, output: 11),
    ], to: session)
    s127Write(s127CodexLines(), to: s127CodexRollout(sessions))
    let store = s127Store(root)
    defer { store.close() }
    let sources = CLILedgerMeasurementSource.all
    // A tiny byte budget: every file is read in many small rounds.
    let importer = s127Importer(claude: projects, codex: sessions, budget: 512, chunk: 256)
    s127Drain(importer, store)
    round4ExpectHoursEqualDays(store, sources: sources, from: "2026-09-20", to: "2026-09-23", "first drain")

    let sixteen = Int64(ISO8601DateFormatter().date(from: "2026-09-21T16:00:00Z")!.timeIntervalSince1970) / 3600
    let straddle = (try? store.hourRows(fromUtcHour: sixteen - 1, toUtcHour: sixteen,
                                        measurementSources: [CLILedgerMeasurementSource.claudeCode]))?.rows ?? []
    s127Expect(straddle.map(\.utcHour) == [sixteen - 1] && straddle.first?.figures.output == 300,
               "a response straddling an hour stays in the hour it began (\(straddle.map(\.utcHour)))")

    s127Write([
        s127ClaudeAssistant(id: "msg_L", at: "2026-09-22T06:00:00.000Z", input: 50, cacheWrite: 5, cacheRead: 500, output: 40),
    ], to: session, append: true)
    s127Drain(importer, store)
    round4ExpectHoursEqualDays(store, sources: sources, from: "2026-09-20", to: "2026-09-23", "after appended lines")
    let settled = round4HourSums(store, sources: sources, from: "2026-09-20", to: "2026-09-23")
    s127Drain(importer, store)
    s127Expect(round4HourSums(store, sources: sources, from: "2026-09-20", to: "2026-09-23") == settled,
               "an idle round adds nothing to the hours")
}
