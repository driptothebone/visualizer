import Foundation
import SQLite3
import ClaudeVisualizerCore

private func p144SQL(_ path: String, _ sql: String) throws -> [[String?]] {
    var db: OpaquePointer?
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else { throw NSError(domain: "p144.open", code: 1) }
    defer { sqlite3_close(db) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
        throw NSError(domain: "SQL: " + sql + ": " + String(cString: sqlite3_errmsg(db)), code: 2)
    }
    defer { sqlite3_finalize(statement) }
    var rows: [[String?]] = []
    while sqlite3_step(statement) == SQLITE_ROW {
        rows.append((0..<sqlite3_column_count(statement)).map { sqlite3_column_text(statement, $0).map { String(cString: $0) } })
    }
    return rows
}

private func p144SQLCreate(_ path: String, _ statements: [String]) throws {
    var db: OpaquePointer?
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db else { throw NSError(domain: "p144.create", code: 1) }
    defer { sqlite3_close(db) }
    for sql in statements { guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw NSError(domain: "p144.exec", code: 2) } }
}

/// 1.4.4: Hermes project attribution (real Git cwd, else owner assignment,
/// else "<Profile> — no project"), non-project folders, readable session names.
func runProject144Tests() {
    var assertions = 0
    func check(_ value: Bool, _ message: String) {
        assertions += 1
        if !value { fputs("FAIL 1.4.4: \(message)\n", stderr); exit(1) }
    }
    do {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/p144-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // A1 / B — folders.
        let home = root.appendingPathComponent("home")
        let agentHome = home.appendingPathComponent("Agents/beta - app development")
        let profileHome = home.appendingPathComponent(".hermes/profiles/beta/home")
        let repo = home.appendingPathComponent("projects/gamma")
        let worktree = home.appendingPathComponent("projects/worktrees/gamma-task")
        let plain = home.appendingPathComponent("Documents/notes")
        let nested = agentHome.appendingPathComponent("tool-repo")
        for dir in [agentHome, profileHome, repo.appendingPathComponent(".git/worktrees/task"), worktree, plain, nested.appendingPathComponent(".git")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try "gitdir: \(repo.path)/.git/worktrees/task\n".write(to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try "../..\n".write(to: repo.appendingPathComponent(".git/worktrees/task/commondir"), atomically: true, encoding: .utf8)
        let resolver = UsageProjectResolver(searchBoundary: home, homeDirectory: home, terminalHomes: [agentHome.path])
        check(resolver.hermesProjectID(forWorkingDirectory: repo.path) == "gamma", "Hermes inside a Git repo gets that project")
        check(resolver.hermesProjectID(forWorkingDirectory: worktree.path) == "gamma", "Hermes worktree folds into its repository")
        check(resolver.hermesProjectID(forWorkingDirectory: home.path) == nil, "user home is never a project")
        check(resolver.hermesProjectID(forWorkingDirectory: agentHome.path) == nil, "profile terminal.cwd home is never a project")
        check(resolver.hermesProjectID(forWorkingDirectory: profileHome.path) == nil, "profile home under ~/.hermes is never a project")
        check(resolver.hermesProjectID(forWorkingDirectory: "/private/tmp/x") == nil, "temporary folders are never a project")
        check(resolver.hermesProjectID(forWorkingDirectory: plain.path) == nil, "Hermes never uses a non-Git folder name")
        check(resolver.hermesProjectID(forWorkingDirectory: nested.path) == "tool-repo", "a real repository below an agent home still counts")
        check(resolver.projectID(forWorkingDirectory: home.appendingPathComponent(".hermes/profiles").path) == nil, "CLI session in ~/.hermes/profiles is not a project")
        check(resolver.projectID(forWorkingDirectory: home.appendingPathComponent(".claude/x").path) == nil, "CLI tool config folders are not projects")
        check(resolver.projectID(forWorkingDirectory: plain.path) == nil, "ordinary non-Git CLI folder is not a project")
        check(UsageProjectResolver.terminalWorkingDirectory(config: "model: x\nterminal:\n  backend: local\n  cwd: \"~/Agents/alpha\"  # home\nother:\n  cwd: /nope\n", home: home)
              == home.appendingPathComponent("Agents/alpha").path, "reads only terminal.cwd")

        // A2 / A3 — query-time assignment.
        // #205: a name is a project once Git confirmed a repository under it,
        // so the repository the "visualizer" row below stands for is on disk.
        let named = home.appendingPathComponent("projects/visualizer")
        try fm.createDirectory(at: named.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "[remote \"origin\"]\n\turl = https://forge.example/acme/visualizer.git\n".write(to: named.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
        check(UsageProjectResolver.shared.projectID(forWorkingDirectory: named.path) == "visualizer", "the fixture repository is read")
        let path = root.appendingPathComponent("ledger.db").path
        let store = try UsageLedgerStore(path: path)
        try store.registerInstallation(installationID: "local", machineID: "local-machine", createdAtMs: 0)
        let day = "2026-10-26"
        let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
        func fact(_ id: String, _ harness: UsageHarness, profile: String?, project: String?, tokens: Int64, source: String) -> UsageLedgerFact {
            .init(installationID: "local", measurementSource: source, sourceEventID: id, sourceRevision: 0,
                  harness: harness, profileID: profile, projectID: project, parentSessionID: nil, childSessionID: id,
                  provider: "anthropic", model: "claude-opus-5-5", billingClass: .subscriptionIncluded,
                  quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                  counts: .init(totalTokens: tokens, inputTokens: tokens, outputTokens: 0), sourceAtMs: ms, observedAtMs: ms)
        }
        let hermesSource = "hermes.session_model_usage.v1"
        _ = try store.apply(facts: [
            fact("h1", .hermes, profile: "beta", project: nil, tokens: 100, source: hermesSource),
            fact("h2", .hermes, profile: "beta", project: "visualizer", tokens: 10, source: hermesSource),
            fact("h3", .hermes, profile: "alpha", project: nil, tokens: 7, source: hermesSource),
            fact("c1", .codexCLI, profile: nil, project: nil, tokens: 3, source: CLILedgerMeasurementSource.codexCLI),
        ])
        func projects(_ assignments: [String: String]) throws -> [String: Int64] {
            var filter = UsageLedgerFilter(grain: .day, periodFrom: day, periodTo: day, measurementSources: [hermesSource, CLILedgerMeasurementSource.codexCLI])
            filter.projectAssignments = assignments
            let result = try store.query(filter, grouping: [.project], limit: 20)
            return Dictionary(result.aggregates.map { ($0.groupKey[0] ?? "<nil>", $0.counters.totalTokens ?? 0) }, uniquingKeysWith: +)
        }
        let assigned = try projects(["beta": "gamma"])
        check(assigned == ["gamma": 100, "visualizer": 10, "no-project:": 10], "a repository beats an assignment and unassigned tools share one row: \(assigned)")
        let changed = try projects(["beta": "voice-hub", "alpha": "visualizer"])
        check(changed == ["voice-hub": 100, "visualizer": 17, "no-project:": 3], "changing assignments re-attributes history: \(changed)")
        check(try projects([:]).values.reduce(0, +) == 120 && changed.values.reduce(0, +) == 120, "assignments never change totals")
        var filtered = UsageLedgerFilter(grain: .day, periodFrom: day, periodTo: day, measurementSources: [hermesSource], projectID: "gamma")
        filtered.projectAssignments = ["beta": "GAMMA"]
        check(try store.query(filtered, grouping: [], limit: 5).aggregates.first?.counters.totalTokens == 100, "project filter honours assignments case-insensitively")
        check(UsageProjectAssignments.projectLabel("no-project:alpha") == "No project", "unassigned profiles share one project row")
        check(UsageProjectAssignments.projectLabel(nil) == "Unknown project", "non-Hermes unknown label")
        check(UsageProjectAssignments.projectLabel("other mac project") == "Other machine project", "generic peer project keeps its capitals (#138 wording; the stored key is unchanged)")
        check(UsageProjectAssignments.parse("beta=gamma,gamma-fixer=gamma") == ["beta": "gamma", "gamma-fixer": "gamma"], "assignment text parses")
        check(UsageProjectAssignments.parse("beta=/Users/x") == nil && UsageProjectAssignments.parse("beta=a,beta=b") == nil, "unsafe or duplicate assignments refused")
        store.close()

        // B — v6 migration clears non-project labels, keeps verified Git names, no token change.
        let legacyPath = root.appendingPathComponent("v5.db").path
        let legacy = try UsageLedgerStore(path: legacyPath)
        try legacy.registerInstallation(installationID: "local", machineID: "local-machine", createdAtMs: 0)
        _ = try legacy.apply(facts: [
            fact("m1", .claudeCode, profile: nil, project: "profiles", tokens: 5, source: CLILedgerMeasurementSource.claudeCode),
            fact("m2", .claudeCode, profile: nil, project: "gamma", tokens: 6, source: CLILedgerMeasurementSource.claudeCode),
            fact("m3", .codexCLI, profile: nil, project: "tmp", tokens: 7, source: CLILedgerMeasurementSource.codexCLI),
            fact("m4", .hermes, profile: "p144-missing-profile", project: "notes", tokens: 8, source: hermesSource),
        ])
        legacy.close()
        UsageProjectResolver.shared.registerGitProject("gamma")
        _ = try p144SQL(legacyPath, "PRAGMA user_version = 5;")
        _ = try p144SQL(legacyPath, "UPDATE ledger_metadata SET value = '5' WHERE key = 'schema_version';")
        let before = try p144SQL(legacyPath, "SELECT harness, COUNT(*), SUM(total_tokens) FROM usage_fact GROUP BY harness ORDER BY harness;")
        let migrated = try UsageLedgerStore(path: legacyPath)
        migrated.close()
        let after = try p144SQL(legacyPath, "SELECT harness, COUNT(*), SUM(total_tokens) FROM usage_fact GROUP BY harness ORDER BY harness;")
        check(before == after, "v6 keeps every fact and token")
        let labels = try p144SQL(legacyPath, "SELECT source_event_id, project_id FROM usage_fact ORDER BY source_event_id;")
        check(labels == [["m1", nil], ["m2", "gamma"], ["m3", nil], ["m4", nil]], "v6 clears profiles/tmp and unproven Hermes projects, keeps gamma: \(labels)")
        check(try p144SQL(legacyPath, "PRAGMA user_version;") == [[String(UsageLedgerStore.currentSchemaVersion)]], "schema advances to current after the v6 cleanup")

        // C — readable session names.
        let peer = "pu2-" + String(repeating: "a", count: 64)
        let date = ISO8601DateFormatter().date(from: "2026-10-26T11:00:00Z")!
        let utc = TimeZone(identifier: "UTC")!
        let untitled = UsageReportDashboard.fallbackSessionLabel(pseudonym: "s-123", profile: nil, harness: "codexCLI", startedAt: date, project: "visualizer", timeZone: utc)
        check(untitled.title == "visualizer · Mon 26 Oct" && untitled.subtitle == nil, "untitled session reads project · day: \(untitled.title)")
        let noProject = UsageReportDashboard.fallbackSessionLabel(pseudonym: "s-123", profile: nil, harness: "codexCLI", startedAt: date, timeZone: utc)
        check(noProject.title == "Codex CLI session · Mon 26 Oct", "untitled without project reads tool · day")
        let peerLabel = UsageReportDashboard.fallbackSessionLabel(pseudonym: peer, profile: nil, harness: "claudeCode", startedAt: date, timeZone: utc)
        check(peerLabel.title == "Other machine · Claude Code session " + peer.dropFirst(4).prefix(8) + " · Mon 26 Oct", "peer session reads Other Mac · tool plus compact stable code")
        for label in [untitled, noProject, peerLabel] {
            check(!label.title.contains("#") && !(label.subtitle ?? "").contains("#"), "no short codes in session labels")
        }
        let titled = UsageReportDashboard.sessionLabel(.init(rawID: "x", tool: "Codex CLI", group: nil, title: nil, startedAt: date, isDelegated: false, project: "gamma"), timeZone: utc)
        check(titled.title == "gamma · Mon 26 Oct 11:00" && !titled.title.contains("#"), "directory session without title reads project · start time: \(titled.title)")

        // C — tool-recorded titles only.
        let metaHome = root.appendingPathComponent("meta-home")
        let claudeDir = metaHome.appendingPathComponent(".claude/projects/-x")
        let codexDir = metaHome.appendingPathComponent(".codex/sessions/2026/10/26")
        try fm.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: codexDir, withIntermediateDirectories: true)
        try ([
            #"{"type":"user","message":{"content":"SECRET PROMPT"},"timestamp":"2026-10-26T10:00:00Z","cwd":"/nowhere/p144"}"#,
            #"{"type":"ai-title","aiTitle":"Generated title","sessionId":"claude-1"}"#,
            #"{"type":"custom-title","customTitle":"Gamma landing page","sessionId":"claude-1"}"#,
        ].joined(separator: "\n") + "\n").write(to: claudeDir.appendingPathComponent("claude-1.jsonl"), atomically: true, encoding: .utf8)
        try (#"{"type":"user","message":{"content":"ONLY PROMPT"},"timestamp":"2026-10-26T10:00:00Z"}"# + "\n" + #"{"type":"ai-title","aiTitle":"Release prep","sessionId":"claude-2"}"# + "\n")
            .write(to: claudeDir.appendingPathComponent("claude-2.jsonl"), atomically: true, encoding: .utf8)
        try (#"{"type":"user","message":{"content":"NO TITLE PROMPT"},"timestamp":"2026-10-26T10:00:00Z"}"# + "\n")
            .write(to: claudeDir.appendingPathComponent("claude-3.jsonl"), atomically: true, encoding: .utf8)
        try (#"{"type":"session_meta","timestamp":"2026-10-26T09:00:00Z","payload":{"id":"codex-1","timestamp":"2026-10-26T09:00:00Z"}}"# + "\n")
            .write(to: codexDir.appendingPathComponent("rollout-codex-1.jsonl"), atomically: true, encoding: .utf8)
        try (#"{"id":"codex-1","thread_name":"Fix provider merge","updated_at":"2026-10-26T09:10:00Z"}"# + "\n")
            .write(to: metaHome.appendingPathComponent(".codex/session_index.jsonl"), atomically: true, encoding: .utf8)
        let hermesDB = metaHome.appendingPathComponent(".hermes/profiles/beta")
        try fm.createDirectory(at: hermesDB, withIntermediateDirectories: true)
        _ = try? p144SQLCreate(hermesDB.appendingPathComponent("state.db").path, [
            "CREATE TABLE sessions (id TEXT PRIMARY KEY, title TEXT, started_at REAL, parent_session_id TEXT, system_prompt TEXT);",
            "INSERT INTO sessions VALUES ('h-1', 'Landing page review', 1793000000, NULL, 'SECRET SYSTEM');",
            "INSERT INTO sessions VALUES ('h-2', NULL, 1793000100, 'h-1', 'SECRET SYSTEM');",
        ])
        let entries = Dictionary(UsageSessionMetadata(home: metaHome, minimumInterval: 0).directory().map { ($0.rawID, $0) }, uniquingKeysWith: { a, _ in a })
        check(entries["claude-1"]?.title == "Gamma landing page", "custom title wins")
        check(entries["claude-2"]?.title == "Release prep", "generated title used when no custom title")
        check(entries["claude-3"]?.title == nil, "prompt text is never a title")
        check(entries["codex-1"]?.title == "Fix provider merge" && entries["codex-1"]?.startedAt != nil, "Codex thread_name and start time")
        check(!entries.values.contains { ($0.title ?? "").contains("PROMPT") }, "no prompt text crosses")
        check(entries["h-1"]?.title == "Landing page review" && entries["h-1"]?.group == "beta", "Hermes title and profile")
        check(entries["h-2"]?.title == nil && entries["h-2"]?.isDelegated == true, "untitled delegated Hermes session")
        check(UsageReportDashboard.sessionLabel(entries["h-2"]!, timeZone: utc).title.hasPrefix("Beta delegated task · "), "untitled Hermes reads by profile")
        let hermesFallback = UsageReportDashboard.fallbackSessionLabel(pseudonym: "x", profile: "beta", harness: "hermes", startedAt: date, timeZone: utc)
        check(hermesFallback.title == "Beta session · Mon 26 Oct", "Hermes fallback reads profile · day: \(hermesFallback.title)")

        // Same key from two billing classes is one row.
        func repRow(_ key: String, _ tokens: Int) -> UsageReportRow {
            var totals = UsageReportTotals.zero; totals.totalTokens = tokens
            return UsageReportRow(dimension: .project, key: key, label: key, totals: totals, measurementSources: ["a"])
        }
        let mergedRows = UsageReportReadModelAssembler.mergedRowsForTesting([repRow("gamma", 5), repRow("alpha", 7), repRow("gamma", 4)])
        check(mergedRows.map(\.key) == ["gamma", "alpha"] && mergedRows.map(\.totals.totalTokens) == [9, 7], "one row per key across billing classes")

        // 1.4.5: a large usage document is served whole, not cut at the
        // 2-second connection deadline by an on-request projection.
        do {
            let peerRoot = root.appendingPathComponent("peer-serve")
            try fm.createDirectory(at: peerRoot, withIntermediateDirectories: true)
            let big = try UsageLedgerStore(path: peerRoot.appendingPathComponent("big.db").path)
            _ = try big.adoptLocalInstallation(proposedInstallationID: "local", machineID: "local-machine", createdAtMs: 1)
            var many: [UsageLedgerFact] = []
            for index in 0..<20_000 {
                many.append(fact("big-\(index)", .hermes, profile: "beta", project: "gamma", tokens: Int64(index + 1), source: hermesSource))
            }
            _ = try big.apply(facts: many)
            let document = try PeerUsageExchange.document(store: big, machineName: "Big Mac", shareNames: true)
            big.close()
            let usagePath = peerRoot.appendingPathComponent("peer-usage.bin")
            try PeerUsageExchange.encode(document).write(to: usagePath)
            let statePath = peerRoot.appendingPathComponent("state.json")
            try Data("{}".utf8).write(to: statePath)
            let keys = AccessKeyStore(directory: peerRoot.appendingPathComponent("keys", isDirectory: true))
            let server = PeerStateHTTPServer(port: 0, statePath: statePath, usageFactsPath: usagePath, keyStore: keys,
                                             accessLog: ServerAccessLog(url: peerRoot.appendingPathComponent("access.log")), interfaceAddresses: { [] },
                                             ownerQueue: DispatchQueue(label: "p145.owner"))
            var started = false
            server.start(network: .init(), onReady: { started = true }, onFailure: { _ in })
            defer { server.stop() }
            check(started && server.waitForPreparedUsageFacts(timeout: 60), "the usage document is prepared off the request path")
            let url = URL(string: "http://127.0.0.1:\(server.boundPort ?? 0)\(PeerUsageExchange.route)")!
            let began = Date()
            var received: (Int, Data)?
            let done = DispatchSemaphore(value: 0)
            URLSession(configuration: .ephemeral).dataTask(with: url) { data, response, _ in
                received = ((response as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data()); done.signal()
            }.resume()
            _ = done.wait(timeout: .now() + 10)
            let elapsed = Date().timeIntervalSince(began)
            let decoded = received.flatMap { try? PeerUsageExchange.decode($0.1) }
            check(received?.0 == 200 && decoded?.facts.count == 20_000, "a 20,000-fact document arrives whole (got \(String(describing: received?.0)), \(decoded?.facts.count ?? -1) facts)")
            check(elapsed < 1.5, "serving the prepared document is fast (\(elapsed)s)")
        }

        print("1.4.4 projects and session names: \(assertions) assertions passed; 0 failed")
    } catch { fputs("FAIL 1.4.4: \(error)\n", stderr); exit(1) }
}
