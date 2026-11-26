import ClaudeVisualizerCore
import CryptoKit
import Foundation

// s128 — another Mac's history supplement (`UsageLedgerMachineHistory`): the
// files that Mac's own ledger never held (Claude Code's stats cache, archived
// Codex rollouts, surviving transcripts, Claude desktop agent-mode
// transcripts), dropped as `import/<name>/history/` and imported under that
// Mac's installation without ever double counting what its machine import or
// live sync already brings. Plus the v3 archive correction. Everything here is
// synthetic, shaped like the real files.

private func s128hExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func s128hTempDir(_ name: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("s128-machine-history-\(name)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let s128hLocalInstallation = "visualizer-test-s128h-local"
private let s128hLocalMachine = "mac-test-s128h-local"
private let s128hRemoteInstallation = "visualizer-test-s128h-laptop"
private let s128hRemoteMachine = "mac-test-s128h-laptop"
private let s128hSources: [String] = HermesLedgerMeasurementSource.all + OpenCodeLedgerMeasurementSource.all
    + CLILedgerMeasurementSource.all + MachineHistoryMeasurementSource.all
    + UsageLedgerLegacyLane.allCases.map(\.measurementSource)
private let s128hCodexNew = "019d592e-bbc2-7440-8ea2-8bc09ef39c00"
private let s128hCodexSeen = "01a04c78-ec5f-7af3-8da1-eff8ee4a7e00"

// MARK: Fixtures

private func s128hLine(_ object: [String: Any]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    return String(decoding: data, as: UTF8.self) + "\n"
}

private func s128hWrite(_ lines: [[String: Any]], to url: URL) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(lines.map(s128hLine).joined().utf8).write(to: url)
}

private func s128hAssistant(_ id: String, at: String, input: Int, cacheWrite: Int, cacheRead: Int, output: Int,
                            session: String, model: String = "claude-opus-4-6") -> [String: Any] {
    [
        "type": "assistant", "timestamp": at, "cwd": "/Users/someone/code/voice", "sessionId": session,
        "message": [
            "id": id, "model": model, "role": "assistant", "type": "message",
            "content": [["type": "text", "text": "ok"]],
            "usage": ["input_tokens": input, "cache_creation_input_tokens": cacheWrite,
                      "cache_read_input_tokens": cacheRead, "output_tokens": output],
        ],
    ]
}

/// One response streamed as two lines (partial then final output): counted once.
private func s128hResponse(_ id: String, at: String, session: String, output: Int = 100) -> [[String: Any]] {
    [
        s128hAssistant(id, at: at, input: 10, cacheWrite: 1_000, cacheRead: 50_000, output: 5, session: session),
        s128hAssistant(id, at: at, input: 10, cacheWrite: 1_000, cacheRead: 50_000, output: output, session: session),
    ]
}

private func s128hCodexRollout(thread: String, days: [(String, Int)]) -> [[String: Any]] {
    var lines: [[String: Any]] = [
        ["timestamp": "\(days[0].0)T08:00:00.000Z", "type": "session_meta",
         "payload": ["id": thread, "cwd": "/Users/someone/code/beta"]],
        ["timestamp": "\(days[0].0)T08:00:01.000Z", "type": "turn_context",
         "payload": ["model": "gpt-6-sol", "cwd": "/Users/someone/code/beta"]],
    ]
    var cumulative = 0
    for (day, input) in days {
        cumulative += input
        lines.append(["timestamp": "\(day)T09:00:00.000Z", "type": "event_msg", "payload": [
            "type": "token_count",
            "info": ["total_token_usage": [
                "input_tokens": cumulative, "cached_input_tokens": 0, "output_tokens": 10,
                "reasoning_output_tokens": 0, "total_tokens": cumulative + 10,
            ]],
        ]])
    }
    return lines
}

/// Claude Code's stats cache as the old builds wrote it: daily input+output
/// per model, lifetime kinds per model.
private func s128hStatsCache(opusDays: [String: Int] = ["2026-02-27": 1_000, "2026-03-10": 3_000, "2026-03-24": 6_000],
                             opusInput: Int = 2_000, opusOutput: Int = 8_000, extra: [String: Any] = [:]) -> Data {
    var daily: [String: [String: Int]] = [:]
    for (day, value) in opusDays { daily[day, default: [:]]["claude-opus-4-6"] = value }
    daily["2026-03-10", default: [:]]["claude-haiku-4-5"] = 500
    var object: [String: Any] = [
        "version": 3, "lastComputedDate": "2026-05-18", "firstSessionDate": "2026-03-06T09:00:00.000Z",
        "dailyActivity": [["date": "2026-03-10", "messageCount": 40, "sessionCount": 2, "toolCallCount": 9]],
        "dailyModelTokens": daily.keys.sorted().map { ["date": $0, "tokensByModel": daily[$0]!] },
        "modelUsage": [
            "claude-opus-4-6": ["inputTokens": opusInput, "outputTokens": opusOutput, "cacheReadInputTokens": 1_000_000,
                                "cacheCreationInputTokens": 50_000, "webSearchRequests": 0, "costUSD": 0],
            "claude-haiku-4-5": ["inputTokens": 100, "outputTokens": 400, "cacheReadInputTokens": 20_000,
                                 "cacheCreationInputTokens": 0, "webSearchRequests": 0, "costUSD": 0],
        ],
        "totalSessions": 3, "totalMessages": 40,
    ]
    for (key, value) in extra { object[key] = value }
    return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

private func s128hFact(_ installation: String, source: String = CLILedgerMeasurementSource.claudeCode,
                       harness: UsageHarness = .claudeCode, event: String, day: String? = nil, week: String? = nil,
                       tokens: Int64, session: String? = nil) -> UsageLedgerFact {
    let start: Date = day.flatMap { AccountingCalendar.date(fromDayKey: $0) }
        ?? AccountingCalendar.mondayStart(forWeekKey: week!)!
    return UsageLedgerFact(
        installationID: installation, measurementSource: source, sourceEventID: event, sourceRevision: 0,
        harness: harness, profileID: "demo", childSessionID: session,
        provider: harness == .codexCLI ? "openai" : "anthropic", model: "test-model",
        billingClass: .subscriptionIncluded, quality: week == nil ? .exactSourceRecorded : .estimated,
        periodGrain: week == nil ? .day : .week, dayKey: day, weekKey: week,
        counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: week == nil ? tokens : nil),
        sourceAtMs: Int64(start.timeIntervalSince1970 * 1000), observedAtMs: Int64(start.timeIntervalSince1970 * 1000)
    )
}

/// The laptop's own ledger facts (what its machine import / live sync brings).
private func s128hLaptopFacts(extra: [UsageLedgerFact] = []) -> [UsageLedgerFact] {
    let legacy = UsageLedgerLegacyLane.claude.measurementSource
    return [
        // Weeks read from their weekly total (no day facts there).
        s128hFact(s128hRemoteInstallation, source: legacy, event: "legacy-v1:ns:w13", week: "2026-W13", tokens: 900_000),
        s128hFact(s128hRemoteInstallation, source: legacy, event: "legacy-v1:ns:w31", week: "2026-W31", tokens: 800_000),
        // W38 is read from its days.
        s128hFact(s128hRemoteInstallation, event: "cli-day-v1-seen", day: "2026-09-18", tokens: 5_000, session: "sess-seen"),
        s128hFact(s128hRemoteInstallation, event: "cli-day-v1-new-19", day: "2026-09-19", tokens: 7_000, session: "sess-new"),
        s128hFact(s128hRemoteInstallation, source: CLILedgerMeasurementSource.codexCLI, harness: .codexCLI,
                  event: "cli-day-v1-codex-seen", day: "2026-08-29", tokens: 300, session: s128hCodexSeen),
    ] + extra
}

private func s128hMakeLaptopFolder(_ folder: URL, facts: [UsageLedgerFact] = s128hLaptopFacts()) {
    try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try! JSONSerialization.data(withJSONObject: ["machineName": "Laptop", "schemaVersion": 1, "sessions": []])
        .write(to: folder.appendingPathComponent("state.json"))
    let ledger = try! UsageLedgerStore(path: folder.appendingPathComponent("usage-ledger.db").path)
    defer { ledger.close() }
    _ = try! ledger.adoptLocalInstallation(
        proposedInstallationID: s128hRemoteInstallation, machineID: s128hRemoteMachine, createdAtMs: 1
    )
    _ = try! ledger.apply(facts: facts, cursors: [])
}

private func s128hMakeHistory(_ history: URL) {
    try! FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
    try! s128hStatsCache().write(to: history.appendingPathComponent("stats-cache.json"))
    // Codex: one rollout its ledger never read, one it did.
    s128hWrite(s128hCodexRollout(thread: s128hCodexNew, days: [("2026-04-04", 1_000), ("2026-04-06", 500)]),
               to: history.appendingPathComponent("codex-archived_sessions/rollout-2026-04-04T17-48-48-\(s128hCodexNew).jsonl"))
    s128hWrite(s128hCodexRollout(thread: s128hCodexSeen, days: [("2026-08-29", 300)]),
               to: history.appendingPathComponent("codex-archived_sessions/rollout-2026-08-29T09-43-08-\(s128hCodexSeen).jsonl"))
    // Claude transcripts: a session-day that ledger holds, a new one, and a
    // day of a week read from its weekly total.
    let projects = history.appendingPathComponent("claude-projects/-Users-someone-code-voice")
    s128hWrite(s128hResponse("msg_seen", at: "2026-09-18T10:00:00.000Z", session: "sess-seen"),
               to: projects.appendingPathComponent("sess-seen.jsonl"))
    s128hWrite(s128hResponse("msg_new_1", at: "2026-09-18T10:00:00.000Z", session: "sess-new")
               + s128hResponse("msg_new_2", at: "2026-09-18T11:00:00.000Z", session: "sess-new", output: 300)
               + s128hResponse("msg_old", at: "2026-08-02T11:22:00.000Z", session: "sess-new"),
               to: projects.appendingPathComponent("sess-new.jsonl"))
    // Claude desktop agent mode: nested like local-agent-mode-sessions, with
    // an audit log whose totals repeat the transcript (never read).
    let local = history.appendingPathComponent("claude-desktop-agent-mode/org/user/local_abc")
    let agentProject = local.appendingPathComponent(".claude/projects/-sessions-focused-vibrant-noether")
    s128hWrite(s128hResponse("msg_desk_1", at: "2026-02-25T10:00:00.000Z", session: "desk-1"),
               to: agentProject.appendingPathComponent("desk-1.jsonl"))
    s128hWrite(s128hResponse("msg_desk_c", at: "2026-02-25T10:30:00.000Z", session: "desk-1", output: 40),
               to: agentProject.appendingPathComponent("desk-1/subagents/agent-acompact-41e4.jsonl"))
    s128hWrite([["type": "result", "total_cost_usd": 9.99,
                 "usage": ["input_tokens": 999_999, "output_tokens": 999_999]]],
               to: local.appendingPathComponent("audit.jsonl"))
}

private func s128hLocalStore(_ root: URL) -> UsageLedgerStore {
    let store = try! UsageLedgerStore(path: root.appendingPathComponent("usage-ledger.db").path)
    _ = try! store.adoptLocalInstallation(
        proposedInstallationID: s128hLocalInstallation, machineID: s128hLocalMachine, createdAtMs: 1
    )
    return store
}

private func s128hImport(_ root: URL, _ store: UsageLedgerStore, now: Int64 = 1_000) -> [UsageLedgerMachineImport.FolderOutcome] {
    UsageLedgerMachineImport.importDroppedFolders(
        importRoot: root.appendingPathComponent("import"), store: store, localArchiveRoot: nil,
        localMachineID: s128hLocalMachine, nowMs: now
    )
}

private func s128hHistoryFacts(_ store: UsageLedgerStore) -> [UsageLedgerFact] {
    (try! store.dayFacts(measurementSources: s128hSources, eventIDPrefix: UsageLedgerMachineHistory.eventIDPrefix))
        .sorted { $0.sourceEventID < $1.sourceEventID }
}

private func s128hWeekTokens(_ store: UsageLedgerStore, _ week: String, source: [String] = s128hSources) -> Int64 {
    let span = UsageLedgerWeekSpan(weekKey: week)!
    let base = UsageLedgerFilter(grain: .day, periodFrom: span.firstDayKey, periodTo: span.lastDayKey,
                                 measurementSources: source, installationID: s128hRemoteInstallation)
    let filter = UsageLedgerWeekComposition.filter(weeks: [span], base: base)!
    return (try? store.query(filter, grouping: [], limit: 1))?.aggregates.first?.counters.totalTokens ?? 0
}

private func s128hDivide(_ value: Double, _ factor: Double) -> Int64 { Int64((value / factor).rounded()) }

// MARK: Tests

func runS128MachineHistoryTests() {
    testS128StatsCacheIsPerLineInputOutputCorrectedWithAllocatedCache()
    testS128StatsCacheOfAnotherShapeIsRefused()
    testS128HistoryImportsEachSourceWithoutDoubleCounting()
    testS128HistorySurvivesTheLiveSyncAndYieldsToIt()
    testS128HistoryReceiptReplacesAndMayReturnToAnEarlierSet()
    testS128UnsplitArchiveWeeksUseTheirSessionsMix()
    testS128HistorySourcesReachEveryReportAllowlist()
    testIssue4LiveSyncFirstThenHistoryFolderCountsOnce()
}

private func testS128StatsCacheIsPerLineInputOutputCorrectedWithAllocatedCache() {
    guard case .success(let cache) = UsageLedgerMachineHistory.StatsCache.parse(s128hStatsCache()) else {
        return s128hExpect(false, "the old stats-cache shape parses")
    }
    let facts = try! cache.facts(installationID: s128hRemoteInstallation)
    let c = UsageLedgerLegacyCorrection.current
    let opus = facts.first { $0.dayKey == "2026-03-10" && $0.model == "claude-opus-4-6" }!
    // 03-10 is 3 000 of opus' 10 000 in+out: 30 % of every lifetime kind,
    // each divided by its per-line factor.
    s128hExpect(opus.counts.inputTokens == s128hDivide(600, c.input), "input share corrected (\(opus.counts.inputTokens ?? -1))")
    s128hExpect(opus.counts.outputTokens == s128hDivide(2_400, c.output), "output share corrected")
    s128hExpect(opus.counts.cacheReadTokens == s128hDivide(300_000, c.cacheRead),
                "the lifetime cache read is allocated, not dropped (\(opus.counts.cacheReadTokens ?? -1))")
    s128hExpect(opus.counts.cacheWriteTokens == s128hDivide(15_000, c.cacheWrite), "cache write allocated")
    s128hExpect(opus.quality == .lowerBound && opus.measurementSource == MachineHistoryMeasurementSource.claudeStatsCache
                && opus.harness == .claudeCode && opus.billingClass == .subscriptionIncluded,
                "a lower-bound Claude Code subscription day")
    s128hExpect(opus.money.first?.kind == .subscriptionAPIEquivalent && (opus.money.first?.amount.value ?? 0) > 0,
                "priced at today's rate for its model")
    let early = facts.first { $0.dayKey == "2026-02-27" }!
    s128hExpect(early.quality == .lowerBound && facts.allSatisfy { $0.quality == .lowerBound }, "every stats-cache day is a lower bound")
    s128hExpect(facts.contains { $0.dayKey == "2026-03-10" && $0.model == "claude-haiku-4-5" }, "every model has its own fact")
}

private func testS128StatsCacheOfAnotherShapeIsRefused() {
    // Daily figures that are not the lifetime input+output: not this shape.
    if case .success = UsageLedgerMachineHistory.StatsCache.parse(s128hStatsCache(opusInput: 1_000)) {
        s128hExpect(false, "daily totals that disagree with the lifetime in+out are refused")
    }
    // A newer build's daily figures (all kinds per call day) are a different measurement.
    if case .success = UsageLedgerMachineHistory.StatsCache.parse(s128hStatsCache(extra: ["dailyModelTokensVersion": 5])) {
        s128hExpect(false, "the newer daily format is refused")
    }
    if case .success = UsageLedgerMachineHistory.StatsCache.parse(s128hStatsCache(extra: ["version": 5])) {
        s128hExpect(false, "an unknown cache version is refused")
    }
}

private func testS128HistoryImportsEachSourceWithoutDoubleCounting() {
    let root = s128hTempDir("import")
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("import/laptop")
    s128hMakeLaptopFolder(folder)
    s128hMakeHistory(folder.appendingPathComponent("history"))
    let store = s128hLocalStore(root)
    defer { store.close() }

    let outcomes = s128hImport(root, store)
    s128hExpect(outcomes.count == 1, "one machine folder")
    guard case .imported(_, let machineCount) = outcomes[0].result, machineCount == 5 else {
        return s128hExpect(false, "the laptop's ledger is imported as before (\(outcomes[0].result))")
    }
    guard case .imported(1, _, let summary)? = outcomes[0].history else {
        return s128hExpect(false, "the history is imported with its own receipt (\(String(describing: outcomes[0].history)))")
    }
    let facts = s128hHistoryFacts(store)
    s128hExpect(facts.allSatisfy { $0.installationID == s128hRemoteInstallation }, "under the laptop's installation")

    // Stats cache: W09 + W11 kept, W13 (read from its weekly total) not.
    let stats = facts.filter { $0.measurementSource == MachineHistoryMeasurementSource.claudeStatsCache }
    s128hExpect(Set(stats.compactMap(\.dayKey)) == ["2026-02-27", "2026-03-10"],
                "stats-cache days only where no weekly total stands (\(stats.compactMap(\.dayKey)))")
    s128hExpect(summary.dropped["week_read_from_its_weekly_total", default: 0] >= 2,
                "the W13 stats day and the 08-02 transcript day yield to their weekly totals")
    s128hExpect(s128hWeekTokens(store, "2026-W13") == 900_000,
                "W13 still reads its weekly total, and only it")

    // Codex: the rollout its ledger never read, per day; the other dropped whole.
    let codex = facts.filter { $0.measurementSource == CLILedgerMeasurementSource.codexCLI }
    s128hExpect(Set(codex.compactMap(\.childSessionID)) == [s128hCodexNew], "only the rollout the ledger never had")
    s128hExpect(Set(codex.compactMap(\.dayKey)) == ["2026-04-04", "2026-04-06"], "per call day")
    s128hExpect(codex.allSatisfy { $0.quality == .exactSourceRecorded }, "read from its per-call records")
    s128hExpect(summary.dropped["codex_thread_already_imported"] == 1, "the known thread is dropped whole")

    // Claude transcripts: the new session-day, counted once per response.
    let claude = facts.filter { $0.measurementSource == CLILedgerMeasurementSource.claudeCode }
    s128hExpect(claude.count == 1 && claude[0].childSessionID == "sess-new" && claude[0].dayKey == "2026-09-18",
                "only the session-day the ledger lacks (\(claude.map { "\($0.childSessionID ?? "-")@\($0.dayKey ?? "-")" }))")
    s128hExpect(claude[0].counts.outputTokens == 400 && claude[0].counts.apiCallCount == 2,
                "two streamed responses counted once each (\(claude[0].counts.outputTokens ?? -1))")
    s128hExpect(summary.dropped["session_day_already_imported"] == 1, "the session-day it holds is dropped")

    // Desktop agent mode: its own source and label, the audit log unread.
    let desk = facts.filter { $0.measurementSource == MachineHistoryMeasurementSource.claudeDesktopAgentMode }
    s128hExpect(desk.count == 2 && desk.allSatisfy { $0.harness == .claudeCode
        && $0.profileID == nil && $0.projectID == UsageLedgerMachineHistory.desktopAgentModeProjectLabel && $0.dayKey == "2026-02-25" },
                "main + compaction agent, labelled desktop agent mode")
    let deskTokens = desk.reduce(Int64(0)) { $0 + ($1.counts.totalTokens ?? 0) }
    s128hExpect(deskTokens == (10 + 1_000 + 50_000 + 100) + (10 + 1_000 + 50_000 + 40),
                "the transcripts only; audit.jsonl's repeated totals are not read (\(deskTokens))")

    // W09 composes the stats-cache day and the agent-mode day; W38 its days.
    let w09 = s128hWeekTokens(store, "2026-W09")
    s128hExpect(w09 == stats.filter { $0.dayKey == "2026-02-27" }.reduce(0) { $0 + ($1.counts.totalTokens ?? 0) } + deskTokens,
                "W09 = stats-cache + desktop days")
    s128hExpect(s128hWeekTokens(store, "2026-W38") == 5_000 + 7_000 + (claude[0].counts.totalTokens ?? 0),
                "W38 = the laptop's days + the one new session-day")

    // Unchanged inputs: not even re-read.
    let again = s128hImport(root, store, now: 2_000)
    s128hExpect(again[0].result == .unchanged && again[0].history == .unchanged, "a re-launch is a no-op")
    s128hExpect(s128hHistoryFacts(store).count == facts.count, "nothing added")
}

private func testS128HistorySurvivesTheLiveSyncAndYieldsToIt() {
    let root = s128hTempDir("live")
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("import/laptop")
    s128hMakeLaptopFolder(folder)
    s128hMakeHistory(folder.appendingPathComponent("history"))
    let store = s128hLocalStore(root)
    defer { store.close() }
    _ = s128hImport(root, store)
    let historyBefore = s128hHistoryFacts(store)

    // The laptop comes online: its ledger now also holds sess-new on 09-18
    // and the archived rollout's thread on 04-10.
    let laptopRoot = s128hTempDir("laptop-live")
    defer { try? FileManager.default.removeItem(at: laptopRoot) }
    let laptop = try! UsageLedgerStore(path: laptopRoot.appendingPathComponent("ledger.db").path)
    defer { laptop.close() }
    _ = try! laptop.adoptLocalInstallation(
        proposedInstallationID: s128hRemoteInstallation, machineID: s128hRemoteMachine, createdAtMs: 1
    )
    _ = try! laptop.apply(facts: s128hLaptopFacts(extra: [
        s128hFact(s128hRemoteInstallation, event: "cli-day-v1-new-18", day: "2026-09-18", tokens: 9_999, session: "sess-new"),
        s128hFact(s128hRemoteInstallation, source: CLILedgerMeasurementSource.codexCLI, harness: .codexCLI,
                  event: "cli-day-v1-codex-new", day: "2026-04-10", tokens: 77, session: s128hCodexNew),
    ]), cursors: [])
    let body = try! PeerUsageExchange.encode(try! PeerUsageExchange.document(store: laptop, machineName: "Laptop"))
    let result = PeerUsageExchange.importDocument(body: body, store: store, localMachineID: s128hLocalMachine, nowMs: 3_000)
    guard case .imported = result else { return s128hExpect(false, "the live document imports over the history (\(result))") }
    s128hExpect(s128hHistoryFacts(store) == historyBefore, "the live import neither deletes nor supersedes the history")
    let codexLive = (try! store.dayFacts(
        measurementSources: [CLILedgerMeasurementSource.codexCLI], eventIDPrefix: UsageLedgerMachineImport.eventIDPrefix
    )).filter { $0.childSessionID == s128hCodexNew || $0.childSessionID == PeerUsageExchange.pseudonym("session", s128hCodexNew) }
    s128hExpect(codexLive.count == 1, "a thread in the history is not mistaken for this Mac's own session")

    // Next launch: the dropped folder yields to the live link, the history
    // re-plans and yields the session-day and thread the laptop now carries.
    let outcomes = s128hImport(root, store, now: 4_000)
    s128hExpect(outcomes[0].result == .skipped("live_peer_sync"), "the dropped folder yields to the live sync")
    guard case .imported(2, _, let summary)? = outcomes[0].history else {
        return s128hExpect(false, "the history re-plans under the live facts (\(String(describing: outcomes[0].history)))")
    }
    let after = s128hHistoryFacts(store)
    s128hExpect(!after.contains { $0.childSessionID == "sess-new" } && !after.contains { $0.childSessionID == s128hCodexNew },
                "what the laptop's ledger now holds leaves the history (no double count)")
    s128hExpect(summary.dropped["codex_thread_already_imported"] == 3, "both rollouts (three day facts) are now the ledger's")
    s128hExpect(s128hWeekTokens(store, "2026-W38") == 5_000 + 9_999 + 7_000, "W38 counts sess-new's day once")
    s128hExpect(after.contains { $0.measurementSource == MachineHistoryMeasurementSource.claudeStatsCache },
                "the stats-cache days stay")
    let document = try! PeerUsageExchange.document(store: store, machineName: nil)
    s128hExpect(!document.facts.contains { UsageLedgerMachineImport.isImportedEventID($0.sourceEventID) },
                "this Mac never publishes another Mac's history")
}

private func testS128HistoryReceiptReplacesAndMayReturnToAnEarlierSet() {
    let root = s128hTempDir("receipt")
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("import/laptop")
    s128hMakeLaptopFolder(folder)
    let history = folder.appendingPathComponent("history")
    try! FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
    let statsURL = history.appendingPathComponent("stats-cache.json")
    let first = s128hStatsCache()
    try! first.write(to: statsURL)
    let store = s128hLocalStore(root)
    defer { store.close() }
    _ = s128hImport(root, store)
    let firstSet = s128hHistoryFacts(store)

    // A changed file replaces the set (never adds to it).
    try! s128hStatsCache(opusDays: ["2026-03-10": 4_000, "2026-03-11": 6_000]).write(to: statsURL)
    let second = s128hImport(root, store, now: 2_000)
    guard case .imported(2, _, _)? = second[0].history else { return s128hExpect(false, "a changed file supersedes") }
    let secondDays = Set(s128hHistoryFacts(store).filter { $0.model == "claude-opus-4-6" }.compactMap(\.dayKey))
    s128hExpect(secondDays == ["2026-03-10", "2026-03-11"], "the old days are gone (\(secondDays))")

    // Back to the first file: the earlier digest returns without a receipt clash.
    try! first.write(to: statsURL)
    let third = s128hImport(root, store, now: 3_000)
    guard case .imported(3, _, _)? = third[0].history else {
        return s128hExpect(false, "a digest may come back (\(String(describing: third[0].history)))")
    }
    s128hExpect(s128hHistoryFacts(store) == firstSet, "the first set is back, exactly")

    // An emptied history clears its facts.
    try! FileManager.default.removeItem(at: statsURL)
    let fourth = s128hImport(root, store, now: 4_000)
    guard case .imported(4, 0, _)? = fourth[0].history else { return s128hExpect(false, "an empty history clears the set") }
    s128hExpect(s128hHistoryFacts(store).isEmpty, "no history facts remain")
}

private func testS128UnsplitArchiveWeeksUseTheirSessionsMix() {
    // The oldest archives: the week's own cache fields are ~0 while its
    // sessions carry the cache read.
    let week = "2026-W15"
    let monday = AccountingCalendar.mondayStart(forWeekKey: week)!
    func summary(_ id: String, tokens: Int, cacheRead: Int, cacheWrite: Int) -> [String: Any] {
        let start = monday.addingTimeInterval(3_600)
        return ["id": id, "displayName": "voice", "startedAt": start.timeIntervalSinceReferenceDate,
                "finishedAt": start.addingTimeInterval(600).timeIntervalSinceReferenceDate,
                "tokens": tokens, "cost": 10.0, "activeTime": 10.0, "cacheCreation": cacheWrite, "cacheRead": cacheRead,
                "hookBlocks": 0, "compactions": 0, "toolCounts": ["Bash": 1], "turnCount": 1]
    }
    let object: [String: Any] = [
        "weekId": week, "weekStart": monday.timeIntervalSinceReferenceDate,
        "totalTokens": 2_000_000, "totalCost": 25.0, "totalActiveTime": 20.0,
        "totalCacheRead": 1_000, "totalCacheCreation": 0,
        "sessionSummaries": [summary("a", tokens: 1_000_000, cacheRead: 980_000, cacheWrite: 10_000),
                             summary("b", tokens: 500_000, cacheRead: 490_000, cacheWrite: 5_000)],
    ]
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    let identity = UsageLedgerLegacySourceIdentity(shape: .weeklySnapshot, lane: .claude, sourceName: "\(week).json")
    func weekFact(_ correction: UsageLedgerLegacyCorrection) -> UsageLedgerFact {
        var options = CLILedgerLegacyWeeks.options(for: .claudeCode)
        options.correction = correction
        let plan = try! UsageLedgerLegacyImport.plan(
            data: data, identity: identity, installationID: "visualizer-test-s128h-v3", importedAtMs: 1, options: options
        )
        s128hExpect(plan.facts.count == 1, "the week stays one unsplit fact (\(plan.facts.count))")
        return plan.facts[0]
    }
    let v2 = weekFact(.claudeArchiveOvercountV2)
    let v3 = weekFact(.current)
    let c = UsageLedgerLegacyCorrection.current
    // Sessions: raw 1.5M tokens → corrected per session by kind.
    func corrected(_ tokens: Double, _ read: Double, _ write: Double) -> Double {
        (tokens - read - write) / c.inputPlusOutput + read / c.cacheRead + write / c.cacheWrite
    }
    let parts = corrected(1_000_000, 980_000, 10_000).rounded() + corrected(500_000, 490_000, 5_000).rounded()
    let expected = Int64((parts * 2_000_000 / 1_500_000).rounded())
    s128hExpect(abs((v3.counts.totalTokens ?? 0) - expected) <= 2,
                "v3 corrects by the sessions' own ratio (\(v3.counts.totalTokens ?? -1) vs \(expected))")
    s128hExpect((v2.counts.totalTokens ?? 0) < (v3.counts.totalTokens ?? 0) * 8 / 10,
                "v2 had treated the cache read as input+output (~30 % low)")
    let read = Int64(((980_000 / c.cacheRead).rounded() + (490_000 / c.cacheRead).rounded()) * 2_000_000 / 1_500_000)
    s128hExpect(abs((v3.counts.cacheReadTokens ?? 0) - read) <= 2, "the cache read is stated from the sessions")
    s128hExpect(v2.money == v3.money, "costs are unchanged (they already followed the sessions)")
    s128hExpect(UsageLedgerLegacyCorrection.current.version == "claude-archive-overcount-v3",
                "a new version, so every corrected import is superseded, never added to")

    // A split week (consistent fields) is untouched by v3.
    var consistent = object
    consistent["totalCacheRead"] = 1_470_000
    consistent["totalCacheCreation"] = 15_000
    consistent["totalTokens"] = 1_500_000
    consistent["totalCost"] = 20.0
    let split = try! JSONSerialization.data(withJSONObject: consistent, options: [.sortedKeys])
    func tokens(_ correction: UsageLedgerLegacyCorrection) -> Int64 {
        var options = CLILedgerLegacyWeeks.options(for: .claudeCode)
        options.correction = correction
        return (try! UsageLedgerLegacyImport.plan(
            data: split, identity: identity, installationID: "visualizer-test-s128h-v3", importedAtMs: 1, options: options
        )).facts.reduce(0) { $0 + ($1.counts.totalTokens ?? 0) }
    }
    s128hExpect(tokens(.claudeArchiveOvercountV2) == tokens(.current), "a consistent week corrects exactly as before")
}

private func testS128HistorySourcesReachEveryReportAllowlist() {
    func source(_ relative: String) -> String {
        let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(relative)
        return (try? sourceText(contentsOf: url, encoding: .utf8)) ?? ""
    }
    let app = "visualizer/visualizer/ClaudeVisualizer/Services/"
    for file in ["UsageReportCoordinator.swift"] {
        s128hExpect(source(app + file).contains("MachineHistoryMeasurementSource.all"),
                    "\(file) lets reports read the history sources")
    }
    s128hExpect(source(app + "CLILedgerIngestionService.swift").contains("UsageLedgerMachineImport.importDroppedFolders"),
                "the dropped-folder pass (which runs the history) stays wired")
    s128hExpect(s128hSources.count <= UsageLedgerQueryLimits.maximumMeasurementSources, "within the allowlist bound")
}

/// Issue #4: the other Mac's live usage arrives BEFORE its history folder is
/// dropped (the order every other test here reverses). Whatever the order, a
/// session-day either Mac's data carries is counted once.
private func testIssue4LiveSyncFirstThenHistoryFolderCountsOnce() {
    let root = s128hTempDir("live-first")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = s128hLocalStore(root)
    defer { store.close() }

    let laptopRoot = s128hTempDir("live-first-laptop")
    defer { try? FileManager.default.removeItem(at: laptopRoot) }
    let laptop = try! UsageLedgerStore(path: laptopRoot.appendingPathComponent("ledger.db").path)
    defer { laptop.close() }
    _ = try! laptop.adoptLocalInstallation(
        proposedInstallationID: s128hRemoteInstallation, machineID: s128hRemoteMachine, createdAtMs: 1
    )
    _ = try! laptop.apply(facts: s128hLaptopFacts(extra: [
        s128hFact(s128hRemoteInstallation, event: "cli-day-v1-new-18", day: "2026-09-18", tokens: 9_999, session: "sess-new"),
    ]), cursors: [])
    let body = try! PeerUsageExchange.encode(try! PeerUsageExchange.document(store: laptop, machineName: "Laptop"))
    let result = PeerUsageExchange.importDocument(body: body, store: store, localMachineID: s128hLocalMachine, nowMs: 2_000)
    guard case .imported = result else { return s128hExpect(false, "the live document imports first (\(result))") }

    func w38() -> Int64 {
        let span = UsageLedgerWeekSpan(weekKey: "2026-W38")!
        let base = UsageLedgerFilter(grain: .day, periodFrom: span.firstDayKey, periodTo: span.lastDayKey,
                                     measurementSources: s128hSources)
        let filter = UsageLedgerWeekComposition.filter(weeks: [span], base: base)!
        return (try? store.query(filter, grouping: [], limit: 1))?.aggregates.first?.counters.totalTokens ?? 0
    }
    let liveOnly = w38()
    s128hExpect(liveOnly == 5_000 + 9_999 + 7_000, "the live sync alone counts W38 once (\(liveOnly))")

    // Later the owner drops that Mac's folder with its history.
    let folder = root.appendingPathComponent("import/laptop")
    s128hMakeLaptopFolder(folder)
    s128hMakeHistory(folder.appendingPathComponent("history"))
    let outcomes = s128hImport(root, store, now: 3_000)
    s128hExpect(outcomes.first?.result == .skipped("live_peer_sync"), "the folder yields to the live sync (\(outcomes))")
    s128hExpect(w38() == liveOnly, "the history adds nothing the live sync already counted (\(w38()) vs \(liveOnly))")

    // And the next live fetch neither doubles nor strands the earlier import.
    let again = PeerUsageExchange.importDocument(body: body, store: store, localMachineID: s128hLocalMachine, nowMs: 4_000)
    _ = again
    s128hExpect(w38() == liveOnly, "a later live fetch keeps W38 counted once (\(w38()) vs \(liveOnly))")
    let names = (try? UsageLedgerMachineImport.importedMachineNames(store: store)) ?? [:]
    s128hExpect(names.count == 1, "the other Mac is one machine in reports, not two (\(names.count))")
    s128hExpect(!s128hHistoryFacts(store).isEmpty, "what only the history holds is still imported")
}
