import Foundation
import ClaudeVisualizerCore

// Session 127 — the per-tool weekly views.
//
// (1) OpenCode's week was built from the live ROSTER (sessions touched in the
//     last five minutes while an `opencode` process runs), so a closed week read
//     "0 tokens · Projects (0) · 0 tool calls", and the Monday rollover archived
//     the NEW week's empty first scan beside the old week's last cached-input
//     snapshot. `OpenCodeWeeklyReader` re-reads the whole week from the durable
//     store instead.
// (2) Hermes weekly rows hard-coded `turnCount: 0` (909M tokens, "0 turns").
//     Turns are now a per-week LEVEL counted from the profile database by
//     `(session, timestamp)`, classified by the one Swift classifier.

private func s127Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func s127Source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

/// Builds a throwaway SQLite fixture with the system CLI. Only the READER under
/// test ever opens the result.
private func s127TempDatabase(_ sql: String, name: String) -> String {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("s127-\(name)-\(UUID().uuidString).db")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [url.path]
    let stdin = Pipe()
    let output = Pipe()
    process.standardInput = stdin
    process.standardOutput = output
    process.standardError = output
    do { try process.run() } catch {
        fputs("FAIL: could not run sqlite3 for the s127 fixture: \(error)\n", stderr)
        exit(1)
    }
    stdin.fileHandleForWriting.write(Data(sql.utf8))
    try? stdin.fileHandleForWriting.close()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        let text = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        fputs("FAIL: s127 fixture build failed: \(text)\n", stderr)
        exit(1)
    }
    return url.path
}

private func s127SQLiteJSON(_ path: String, _ sql: String) -> Data? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = ["-readonly", "-json", path, sql]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = Pipe()
    do { try process.run() } catch { return nil }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return process.terminationStatus == 0 ? data : nil
}

private func s127Quote(_ value: String) -> String {
    "'\(value.replacingOccurrences(of: "'", with: "''"))'"
}

// MARK: - OpenCode

private let s127OpenCodeDDL = """
CREATE TABLE session (
  id text PRIMARY KEY, project_id text NOT NULL, parent_id text, slug text NOT NULL,
  directory text NOT NULL, title text NOT NULL, version text NOT NULL,
  cost real DEFAULT 0 NOT NULL, tokens_input integer DEFAULT 0 NOT NULL,
  tokens_output integer DEFAULT 0 NOT NULL, tokens_reasoning integer DEFAULT 0 NOT NULL,
  tokens_cache_read integer DEFAULT 0 NOT NULL, tokens_cache_write integer DEFAULT 0 NOT NULL,
  agent text, model text, time_created integer NOT NULL, time_updated integer NOT NULL,
  time_archived integer
);
CREATE TABLE message (
  id text PRIMARY KEY, session_id text NOT NULL, time_created integer NOT NULL,
  time_updated integer NOT NULL, data text NOT NULL
);
CREATE INDEX message_session_time_created_id_idx ON message (session_id, time_created, id);
CREATE TABLE part (
  id text PRIMARY KEY, message_id text NOT NULL, session_id text NOT NULL,
  time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL
);
CREATE INDEX part_session_idx ON part (session_id);
"""

private func testS127OpenCodeWeekIsReadWholeFromTheStore() {
    let weekStart = AccountingCalendar.mondayStart(forWeekKey: "2026-W38")!
    let weekEnd = AccountingCalendar.startOfNextWeek(forWeekKey: "2026-W38")!
    let startMs = Int64(weekStart.timeIntervalSince1970 * 1_000)
    let hour: Int64 = 3_600_000
    var statements: [String] = [s127OpenCodeDDL]
    func session(_ id: String, parent: String? = nil, directory: String, title: String, updated: Int64) {
        statements.append("""
        INSERT INTO session (id, project_id, parent_id, slug, directory, title, version, time_created, time_updated)
        VALUES (\(s127Quote(id)), 'p', \(parent.map(s127Quote) ?? "NULL"), \(s127Quote(id)), \(s127Quote(directory)),
                \(s127Quote(title)), '1.18.30', \(startMs - 48 * hour), \(updated));
        """)
    }
    func message(_ id: String, _ sessionID: String, at: Int64, _ data: String) {
        statements.append("INSERT INTO message VALUES (\(s127Quote(id)), \(s127Quote(sessionID)), \(at), \(at), \(s127Quote(data)));")
    }
    func part(_ id: String, _ messageID: String, _ sessionID: String, at: Int64, _ data: String) {
        statements.append("INSERT INTO part VALUES (\(s127Quote(id)), \(s127Quote(messageID)), \(s127Quote(sessionID)), \(at), \(at), \(s127Quote(data)));")
    }
    func assistant(input: Int, output: Int, read: Int, write: Int = 0, cost: Double = 0, created: Int64, completed: Int64?, model: String = "glm-5.3") -> String {
        let time = completed.map { "{\"created\":\(created),\"completed\":\($0)}" } ?? "{\"created\":\(created)}"
        return """
        {"role":"assistant","cost":\(cost),"tokens":{"total":0,"input":\(input),"output":\(output),"reasoning":3,"cache":{"read":\(read),"write":\(write)}},"modelID":"\(model)","providerID":"zai-coding-plan","time":\(time)}
        """
    }
    let user = "{\"role\":\"user\",\"agent\":\"build\"}"

    // A CLOSED root that the live roster would never publish, with a child.
    session("ses_root", directory: "/Users/x/projects/demo-parent", title: "Deploy", updated: startMs + 30 * hour)
    session("ses_child", parent: "ses_root", directory: "/Users/x/projects/demo-parent", title: "explore", updated: startMs + 3 * hour)
    // A second root in the same project, plus one in another directory.
    session("ses_two", directory: "/Users/x/projects/demo-parent", title: "Pull", updated: startMs + 50 * hour)
    session("ses_other", directory: "/Users/x", title: "Hello", updated: startMs + 60 * hour)
    // Opened and left empty: not a session with usage.
    session("ses_empty", directory: "/private/tmp/probe", title: "New session", updated: startMs + 61 * hour)

    let t = startMs + 2 * hour
    message("m_u1", "ses_root", at: t, user)
    message("m_a1", "ses_root", at: t + 1_000, assistant(input: 100, output: 50, read: 1_000, cost: 0.25, created: t + 1_000, completed: t + 61_000))
    part("p1", "m_a1", "ses_root", at: t + 2_000, "{\"type\":\"tool\",\"tool\":\"bash\",\"state\":{\"status\":\"completed\"}}")
    part("p2", "m_a1", "ses_root", at: t + 3_000, "{\"type\":\"tool\",\"tool\":\"read\"}")
    part("p3", "m_a1", "ses_root", at: t + 4_000, "{\"type\":\"step-finish\"}")
    part("p4", "m_a1", "ses_root", at: t + 5_000, "not json at all")
    // `/compact`: its user message is not a turn; it is a compaction.
    message("m_u2", "ses_root", at: t + 100_000, user)
    part("p5", "m_u2", "ses_root", at: t + 100_000, "{\"type\":\"compaction\",\"auto\":false}")
    message("m_a2", "ses_root", at: t + 110_000, assistant(input: 10, output: 5, read: 200, created: t + 110_000, completed: t + 130_000))
    // The child: its user message is the delegation prompt, not a turn.
    message("m_cu", "ses_child", at: t + 20_000, user)
    message("m_ca", "ses_child", at: t + 21_000, assistant(input: 7, output: 3, read: 70, cost: 0.01, created: t + 21_000, completed: t + 31_000, model: "deepseek-flash"))
    part("p6", "m_ca", "ses_child", at: t + 22_000, "{\"type\":\"tool\",\"tool\":\"grep\"}")
    // Second root.
    message("m_t1", "ses_two", at: t + 40 * hour, user)
    message("m_t2", "ses_two", at: t + 40 * hour + 1_000, assistant(input: 20, output: 10, read: 300, created: t + 40 * hour + 1_000, completed: nil))
    // Other project.
    message("m_o1", "ses_other", at: t + 50 * hour, user)
    message("m_o2", "ses_other", at: t + 50 * hour + 1_000, assistant(input: 1, output: 1, read: 0, created: t + 50 * hour + 1_000, completed: t + 50 * hour + 5_000))
    // Outside the window on both sides: never counted.
    message("m_before", "ses_root", at: startMs - 1, assistant(input: 999_999, output: 1, read: 1, created: startMs - 10, completed: startMs - 1))
    message("m_after", "ses_two", at: Int64(weekEnd.timeIntervalSince1970 * 1_000), assistant(input: 888_888, output: 1, read: 1, created: 0, completed: 1))
    message("m_empty", "ses_empty", at: t + 60 * hour, user)

    let path = s127TempDatabase(statements.joined(separator: "\n"), name: "opencode")
    guard let week = OpenCodeWeeklyReader.read(databasePath: path, weekStart: weekStart, weekEnd: weekEnd) else {
        fputs("FAIL: the s127 OpenCode week must be readable\n", stderr)
        exit(1)
    }
    s127Expect(week.isExact, "a fully read window is exact")
    s127Expect(week.tokens == (100 + 50 + 1_000) + (10 + 5 + 200) + (7 + 3 + 70) + (20 + 10 + 300) + (1 + 1),
               "the week sums EVERY session's messages in the window, children included (got \(week.tokens))")
    s127Expect(week.cacheReadTokens == 1_570, "cached input is the window's cache reads (got \(week.cacheReadTokens))")
    s127Expect(abs(week.costUSD - 0.26) < 0.000_001, "reported cost sums the window (got \(week.costUSD))")
    s127Expect(week.toolCounts == ["bash": 1, "read": 1, "grep": 1],
               "tool calls are the window's tool parts; a malformed part never aborts the read (got \(week.toolCounts))")
    s127Expect(week.compactions == 1, "a /compact is a compaction")
    s127Expect(week.childSessions == 1, "the child session is a delegation of its root")
    s127Expect(abs(week.activeSeconds - (60 + 20 + 10 + 4)) < 0.001,
               "active time is each finished assistant message's own span (got \(week.activeSeconds))")
    s127Expect(week.sessionsWithUsage == 3, "an opened-and-empty session is not a session with usage")

    guard let root = week.sessions.first(where: { $0.rootID == "ses_root" }) else {
        fputs("FAIL: the closed root must be in the week\n", stderr)
        exit(1)
    }
    s127Expect(root.turns == 1, "the compaction message and the child's prompt are not turns (got \(root.turns))")
    s127Expect(root.tokens == 1_150 + 215 + 80, "the child's usage folds into its root")
    s127Expect(root.modelTokens == ["zai-coding-plan/glm-5.3": 1_365, "zai-coding-plan/deepseek-flash": 80],
               "tokens are split per provider/model (got \(root.modelTokens))")
    s127Expect(root.projectName == "demo-parent", "the project is the directory's last component")
    s127Expect(!week.sessions.contains { $0.rootID == "ses_child" }, "a child is never its own row")

    let summaries = week.summaries
    s127Expect(summaries.count == 3 && !summaries.contains { $0.id == "ses_empty" },
               "one summary per root that used something")
    s127Expect(summaries.filter { $0.displayName == "demo-parent" }.count == 2,
               "two roots in one directory are one project, merged by the weekly browser")
    s127Expect(summaries.reduce(0) { $0 + $1.turnCount } == 3, "turns reach the summaries")
    s127Expect(summaries.first { $0.id == "ses_root" }?.inputTokens == 117,
               "inputTokens stays the lane's UNCACHED input")

    // Unreadable is nil (the caller keeps what it had), never an exact zero.
    s127Expect(OpenCodeWeeklyReader.read(
        databasePath: "/tmp/does-not-exist-s127/opencode.db", weekStart: weekStart, weekEnd: weekEnd
    ) == nil, "an absent database is unreadable, not an empty week")
    // An overflowing window reports what it read and says it is a lower bound.
    let capped = OpenCodeWeeklyReader.read(
        databasePath: path, weekStart: weekStart, weekEnd: weekEnd,
        limits: OpenCodeWeeklyReader.Limits(maximumMessageRowsPerSession: 2)
    )
    s127Expect(capped?.isExact == false, "a capped window is not exact")
    try? FileManager.default.removeItem(atPath: path)
}

private func testS127OpenCodeWeeklyLaneIsWiredToTheWholeWeek() {
    let scanner = s127Source("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
    let scanService = s127Source("visualizer/visualizer/ClaudeVisualizer/Services/OpenCodeProviderScanService.swift")
    let snapshot = s127Source("visualizer/visualizer/ClaudeVisualizer/Models/WeeklySnapshot.swift")
    let loader = s127Source("visualizer/visualizer/ClaudeVisualizer/Services/WeeklyArchiveLoader.swift")
    let detail = s127Source("visualizer/visualizer/ClaudeVisualizer/Views/WeeklyDetailView.swift")

    s127Expect(scanService.contains("week: OpenCodeWeeklyReader.read("),
               "each fresh database generation reads the whole calendar week")
    s127Expect(scanner.contains("await opencodeProviderScanner.readWeek(weekStart: finishedWeekStart)")
                && scanner.contains("opencodeWeeklyAccumulator.replaceClosedSessionSummaries(finished.summaries)"),
               "rollover archives the week that ENDED, re-read from the store, not the new week's first scan")
    s127Expect(scanner.contains("ledgerWeeklyTotals[.opencode]?.tokens"),
               "the native weekly headline reads the durable ledger, never a live-roster fallback")
    s127Expect(scanner.contains("+ (opencodeWeek.map { [$0.isExact] } ?? [])"),
               "the whole-week read's own authority gates the exported weekly aggregate")
    s127Expect(scanner.contains("toolCounts: week.toolCounts"),
               "the lane's tool counts are the week's tool parts, no longer a hard-coded empty map")
    s127Expect(snapshot.contains("if provider == .opencode, let week = scanner.opencodeWeek"),
               "the live browser lists the week's sessions, not the roster")
    s127Expect(loader.contains("WeeklySnapshot.fromArchive") && loader.contains("replacingOpenCodeFacts(with: week)"),
               "an archived OpenCode week is re-derived from the durable store at load time")
    s127Expect(detail.contains("WeeklyArchiveLoader.load(from: week.url, provider: provider)"),
               "the browser loads archives through the provider-aware loader")
    s127Expect(detail.contains("provider == .hermes || provider == .opencode"),
               "OpenCode's summary row shows tool calls like Hermes (no hook source)")
}

// MARK: - Hermes

private func testS127HermesSyntheticMarkersSeenInRealDatabases() {
    let synthetic = [
        "[IMPORTANT: 3 background processes completed for this session. Treat t",
        "[IMPORTANT: 10 background processes completed",
        "[IMPORTANT: 2 background subagent runs finished",
        "[OUT-OF-BAND USER MESSAGE — a direct message from the user, delivered mid-turn",
        "[STILL IN PROGRESS — this is the assistant's earlier work",
        "[Note: model was just switched from x to y]",
        "[System note: A new message has arrived",
        "[IMPORTANT: Background process proc_1 completed",
    ]
    for content in synthetic {
        s127Expect(HermesSessionRules.isSyntheticUserMessage(content: content, displayKind: nil),
                   "runtime scaffolding is not a human turn: \(content)")
    }
    let human = [
        "[Replying to: \"I would not add plans\"] ok go",
        "[The user sent an image~ Here's what it shows]",
        "[IMPORTANT: The user has invoked the skill x]",
        "[IMPORTANT: 3 things to check before merging]",
        "plan 3! 🛫💯",
    ]
    for content in human {
        s127Expect(!HermesSessionRules.isSyntheticUserMessage(content: content, displayKind: nil),
                   "a real human message stays a turn: \(content)")
    }
}

private func testS127HermesWeekTurnsCountDistinctRealMessages() {
    // sqlite3 prints NOTHING for zero rows.
    s127Expect(HermesSessionRules.weekTurnCount(fromSQLiteJSON: Data()) == 0, "no rows is zero turns")
    s127Expect(HermesSessionRules.weekTurnCount(fromSQLiteJSON: Data("{nope".utf8)) == nil,
               "undecodable output is unreadable, not zero")

    // Hermes re-inserts history on compaction with the ORIGINAL timestamp, and
    // the copies disagree on display_kind.
    let rows = """
    [{"sessionID":"s1","timestamp":100.5,"content":"hey bud","displayKind":null},
     {"sessionID":"s1","timestamp":100.5,"content":"hey bud","displayKind":null},
     {"sessionID":"s1","timestamp":200.0,"content":"[IMPORTANT: 3 background processes completed","displayKind":null},
     {"sessionID":"s1","timestamp":300.0,"content":"[ASYNC DELEGATION BATCH COMPLETE — d]","displayKind":"internal_notification"},
     {"sessionID":"s1","timestamp":300.0,"content":"[ASYNC DELEGATION BATCH COMPLETE — d]","displayKind":null},
     {"sessionID":"s1","timestamp":400.0,"content":"steer this way","displayKind":"steer"},
     {"sessionID":"s1","timestamp":400.0,"content":"steer this way","displayKind":null},
     {"sessionID":"s2","timestamp":100.5,"content":"same instant, other session","displayKind":null},
     {"sessionID":"s2","timestamp":500.0,"content":"   ","displayKind":null}]
    """
    s127Expect(HermesSessionRules.weekTurnCount(fromSQLiteJSON: Data(rows.utf8)) == 2,
               "a turn is a (session, timestamp) none of whose copies is synthetic")

    // End to end against the real query shape: subagent prompts and messages
    // outside the week are not turns.
    let weekStart = Date(timeIntervalSince1970: 1_789_941_600)
    let weekEnd = weekStart.addingTimeInterval(7 * 86_400)
    let w = weekStart.timeIntervalSince1970
    let sql = """
    CREATE TABLE sessions (id TEXT PRIMARY KEY, source TEXT NOT NULL, parent_session_id TEXT, started_at REAL NOT NULL);
    CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, role TEXT NOT NULL,
                           content TEXT, timestamp REAL NOT NULL, display_kind TEXT, compacted INTEGER, active INTEGER);
    INSERT INTO sessions VALUES ('tg1', 'telegram', NULL, \(w - 86_400));
    INSERT INTO sessions VALUES ('tg2', 'telegram', 'tg1', \(w + 3_600));
    INSERT INTO sessions VALUES ('sub', 'subagent', 'tg2', \(w + 7_200));
    INSERT INTO sessions VALUES ('cron', 'cron', NULL, \(w + 9_000));
    INSERT INTO messages (session_id, role, content, timestamp, display_kind, compacted, active) VALUES
      ('tg1', 'user', 'last week', \(w - 10), NULL, 0, 1),
      ('tg1', 'user', 'across the boundary', \(w + 10), NULL, 1, 0),
      ('tg1', 'user', 'across the boundary', \(w + 10), NULL, 0, 1),
      ('tg1', 'assistant', 'reply', \(w + 11), NULL, 0, 1),
      ('tg2', 'user', 'where are we at?', \(w + 3_700), NULL, 0, 1),
      ('tg2', 'user', '[CONTEXT COMPACTION — REFERENCE ONLY] x', \(w + 3_800), NULL, 0, 1),
      ('sub', 'user', 'Implement the plan', \(w + 7_300), NULL, 0, 1),
      ('cron', 'user', 'nightly digest', \(w + 9_100), NULL, 0, 1),
      ('tg2', 'user', 'next week', \(weekEnd.timeIntervalSince1970 + 5), NULL, 0, 1);
    """
    let path = s127TempDatabase(sql, name: "hermes")
    let query = HermesSessionRules.weekTurnCandidatesQuery(weekStart: weekStart, weekEnd: weekEnd)
    let count = s127SQLiteJSON(path, query).flatMap { HermesSessionRules.weekTurnCount(fromSQLiteJSON: $0) }
    s127Expect(count == 3, "3 real turns this week: boundary copy counted once, cron counted, subagent prompt not (got \(String(describing: count)))")
    try? FileManager.default.removeItem(atPath: path)
}

private func testS127HermesLedgerCarriesTurnsIntoTheWeeklyRow() {
    let weekStart = Date(timeIntervalSince1970: 1_789_941_600)
    let now = weekStart.addingTimeInterval(3 * 86_400)
    var ledger = HermesWeeklyLedger(weekStart: weekStart)
    let counters = HermesWeeklyLedger.Counters(inputTokens: 1_000, outputTokens: 100, cacheReadTokens: 9_000)
    ledger.fold(
        observations: [HermesWeeklyLedger.RecordObservation(
            profileName: "c001", profileDisplayName: "C001", sessionID: "s1", model: "deepseek-flash",
            startedAt: weekStart.addingTimeInterval(60), isDelegation: false, counters: counters
        )],
        activeProfiles: [],
        turnLevels: [
            HermesWeeklyLedger.TurnLevel(profileName: "c001", profileDisplayName: "C001", weekStart: weekStart, count: 51),
            // A reading taken against LAST week (a scan straddling the rollover).
            HermesWeeklyLedger.TurnLevel(profileName: "p01", profileDisplayName: "P01",
                                         weekStart: weekStart.addingTimeInterval(-7 * 86_400), count: 162),
        ],
        now: now
    )
    s127Expect(ledger.profiles["c001"]?.turns == 51, "the week's turn level lands on the profile bucket")
    s127Expect(ledger.profiles["p01"] == nil, "a turn level for another week is dropped")

    // A later, smaller reading (a capped or partial read) never shrinks the week.
    ledger.fold(
        observations: [],
        activeProfiles: [],
        turnLevels: [HermesWeeklyLedger.TurnLevel(profileName: "c001", profileDisplayName: "C001", weekStart: weekStart, count: 40)],
        now: now.addingTimeInterval(60)
    )
    s127Expect(ledger.profiles["c001"]?.turns == 51, "turns are monotonic within the week")

    guard let week = ledger.profiles["c001"] else { return }
    let summary = SessionSummary(hermesProfile: "c001", week: week, weekStart: weekStart)
    s127Expect(summary.turnCount == 51, "the weekly row reports real turns, not a hard-coded 0")
    s127Expect(summary.tokensPerTurn == week.tokens / 51, "per-turn figures follow")

    // Persisted ledgers from before s127 carry no `turns` key and must decode.
    let legacy = """
    {"weekStart":811634400,"baselines":{},"profiles":{"c001":{"displayName":"C001","tokens":5,"inputTokens":1,
    "cacheReadTokens":1,"cacheWriteTokens":0,"estimatedCostUSD":0,"toolCalls":0,"apiCalls":0,"compactions":0,
    "activeSeconds":0,"delegations":0,"toolCounts":{},"modelTokens":{}}}}
    """
    let decoded = try? JSONDecoder().decode(HermesWeeklyLedger.self, from: Data(legacy.utf8))
    s127Expect(decoded != nil && decoded?.profiles["c001"]?.turns == nil, "a pre-s127 ledger still decodes")

    let scanService = s127Source("visualizer/visualizer/ClaudeVisualizer/Services/HermesProviderScanService.swift")
    let scanner = s127Source("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
    let loader = s127Source("visualizer/visualizer/ClaudeVisualizer/Services/WeeklyArchiveLoader.swift")
    s127Expect(scanService.contains("HermesSessionRules.weekTurnCandidatesQuery(weekStart: weekStart, weekEnd: weekEnd)"),
               "the scan service counts turns with the shared query")
    s127Expect(scanner.contains("turnLevels: inputs.turnLevels"), "the scanner folds the turn levels")
    s127Expect(loader.contains("archived.fillingHermesTurns(turns)"),
               "archived Hermes weeks (all saved with 0 turns) are filled from the databases at load time")
}

func runS127WeeklyViewFixTests() {
    testS127OpenCodeWeekIsReadWholeFromTheStore()
    testS127OpenCodeWeeklyLaneIsWiredToTheWholeWeek()
    testS127HermesSyntheticMarkersSeenInRealDatabases()
    testS127HermesWeekTurnsCountDistinctRealMessages()
    testS127HermesLedgerCarriesTurnsIntoTheWeeklyRow()
}
