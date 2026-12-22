#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import SQLite3
import ClaudeVisualizerCore

/// #195 on the Mac: a Claude Code or Codex day row whose transcript is gone
/// moves to its repository only through T3 Code's own exact link (the
/// session's id, of the same tool, strongly linked to one T3 thread whose
/// worktree folder has the row's name and belongs to one project whose
/// checkout resolves through Git now); a sub-agent with no link of its own,
/// through its parent's. A repair that already finished gets one more pass
/// over such rows, once. #195 reviews: the folder must also be shown to be
/// the repository's (Git registers it, its name carries T3 Code's
/// fingerprint, here through `/private/var`, or the repository holds the
/// checkpoint of the run T3 Code's scope in that folder was last written
/// for), and the session to have run there (a fingerprint-shaped name);
/// a folder name alone never shows a repository. T3 Code's state is synthetic, in this
/// test's own home folder; public API only. The Linux side is
/// `Tests/CollectorLinuxTests/LinuxT3SessionLinkTests.swift`.
func runT3SessionLink195MacTests() {
    func check(_ value: Bool, _ message: String) {
        if !value { fputs("FAIL #195: \(message)\n", stderr); exit(1) }
    }
    let fm = FileManager.default
    // Outside any repository and outside the folders labelled `tmp`.
    let work = URL(fileURLWithPath: "/var/tmp/visualizer-195-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: work) }
    let linksKey = "cli_project_repair.t3links.v1"
    let installation = "mac-195-install"
    do {
        try fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let repo = work.appendingPathComponent("app-195", isDirectory: true)
        try fm.createDirectory(at: repo.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: repo.appendingPathComponent(".git/HEAD"))
        let plain = work.appendingPathComponent("plain-checkout", isDirectory: true)
        try fm.createDirectory(at: plain, withIntermediateDirectories: true)
        /// `name`, ending in `-` and 16 hex digits of its own hash unless it
        /// already does: the shape of T3 Code's fingerprint, not a real one.
        func label(_ name: String) -> String {
            let bytes = Array(name.utf8)
            if bytes.count > 17, bytes[bytes.count - 17] == UInt8(ascii: "-"),
               bytes.suffix(16).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) { return name }
            return name + "-" + SHA256.hash(data: Data(name.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        }
        // T3 Code's layout: `<worktrees>/<base name of the project folder>/<leaf>`.
        func worktree(_ name: String, under project: String = "app-195") -> String {
            work.appendingPathComponent("t3/worktrees/\(project)/\(label(name))").path
        }
        func place(_ folder: String) -> String { folder.hasPrefix("/") ? folder : worktree(folder) }
        func realPath(_ path: String) -> String {
            guard let resolved = realpath(path, nil) else { return path }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        /// T3 Code's leaf (`GitVcsDriverCore.createWorktree`): the branch (`/`
        /// as `-`, at most 23 UTF-8 bytes), `-`, 16 hex digits of
        /// SHA-256(real Git common dir, NUL, branch). Written apart from the code.
        func fingerprinted(_ repository: URL, branch: String) -> String {
            var prefix = ""
            for character in branch.replacingOccurrences(of: "/", with: "-").unicodeScalars {
                guard (prefix + String(character)).utf8.count <= 23 else { break }
                prefix += String(character)
            }
            let common = realPath(repository.appendingPathComponent(".git").path)
            let hex = SHA256.hash(data: Data((common + "\u{0}" + branch).utf8)).map { String(format: "%02x", $0) }.joined()
            return prefix + "-" + hex.prefix(16)
        }

        func run(_ db: OpaquePointer, _ text: String) -> [String?] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, text, -1, &statement, nil) == SQLITE_OK, let statement else {
                check(false, "sql: \(String(cString: sqlite3_errmsg(db)))"); return []
            }
            defer { sqlite3_finalize(statement) }
            var rows: [String?] = []
            while sqlite3_step(statement) == SQLITE_ROW { rows.append(sqlite3_column_text(statement, 0).map { String(cString: $0) }) }
            return rows
        }
        func sql(_ path: String, _ text: String) -> [String?] {
            var db: OpaquePointer?
            guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else { check(false, "open \(path)"); return [] }
            defer { sqlite3_close(db) }
            return run(db, text)
        }

        /// One ledger with its own home: rows recorded the way an earlier
        /// build did (the folder existed, outside Git), then the folders and
        /// transcripts deleted, and the repair marked finished by #176's build.
        struct Scene { let home: URL; let ledger: String; let store: UsageLedgerStore; let importer: CLILedgerImporter }
        func scene(_ name: String, claude: [(session: String, folder: String)], codex: [(thread: String, folder: String)],
                   claudeChildren: [(agent: String, parent: String, folder: String)] = [],
                   codexChildren: [(thread: String, parent: String, folder: String)] = [],
                   finished: Bool = true) throws -> Scene {
            let home = work.appendingPathComponent("home-\(name)", isDirectory: true)
            try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let claudeRoot = home.appendingPathComponent("claude/projects/-project", isDirectory: true)
            let codexRoot = home.appendingPathComponent("codex/sessions", isDirectory: true)
            try fm.createDirectory(at: claudeRoot, withIntermediateDirectories: true)
            try fm.createDirectory(at: codexRoot.appendingPathComponent("2026/12/01"), withIntermediateDirectories: true)
            let ledger = home.appendingPathComponent("usage-ledger.db").path
            let store = try UsageLedgerStore(path: ledger)
            _ = try store.adoptLocalInstallation(proposedInstallationID: installation, machineID: "mac-195", createdAtMs: 1)
            var configuration = CLILedgerImporter.Configuration(claudeProjectsRoot: claudeRoot.deletingLastPathComponent(),
                                                                codexSessionsRoot: codexRoot, installationID: installation)
            configuration.projectRepairByteBudget = 0
            let importer = CLILedgerImporter(configuration: configuration)
            func json(_ object: [String: Any]) throws -> String {
                String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
            }
            var files: [URL] = []
            for (session, folder) in claude {
                try fm.createDirectory(atPath: place(folder), withIntermediateDirectories: true)
                let file = claudeRoot.appendingPathComponent("\(session).jsonl")
                try Data((try json(["type": "assistant", "timestamp": "2026-12-01T10:00:00.000Z", "cwd": place(folder),
                                    "requestId": "req-\(session)", "message": ["id": "msg-\(session)", "model": "claude-sonnet-4-5",
                                    "usage": ["input_tokens": 10, "output_tokens": 5]]]) + "\n").utf8).write(to: file)
                files.append(file)
            }
            for (agent, parent, folder) in claudeChildren {
                try fm.createDirectory(atPath: place(folder), withIntermediateDirectories: true)
                let directory = claudeRoot.appendingPathComponent("\(parent)/subagents", isDirectory: true)
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                let file = directory.appendingPathComponent("agent-\(agent).jsonl")
                try Data((try json(["type": "assistant", "timestamp": "2026-12-01T10:00:00.000Z", "cwd": place(folder),
                                    "requestId": "req-\(agent)", "message": ["id": "msg-\(agent)", "model": "claude-sonnet-4-5",
                                    "usage": ["input_tokens": 10, "output_tokens": 5]]]) + "\n").utf8).write(to: file)
                files.append(file)
            }
            let threads = codex.map { ($0.thread, $0.folder, String?.none) } + codexChildren.map { ($0.thread, $0.folder, Optional($0.parent)) }
            for (thread, folder, parent) in threads {
                try fm.createDirectory(atPath: place(folder), withIntermediateDirectories: true)
                let file = codexRoot.appendingPathComponent("2026/12/01/rollout-2026-12-01T10-00-00-\(thread).jsonl")
                let lines = [
                    try json(["timestamp": "2026-12-01T10:00:00.000Z", "type": "session_meta",
                              "payload": ["id": thread, "cwd": place(folder), "model": "gpt-5"]
                                  .merging(parent.map { ["parent_thread_id": $0] } ?? [:]) { $1 }]),
                    try json(["timestamp": "2026-12-01T10:00:01.000Z", "type": "turn_context",
                              "payload": ["cwd": place(folder), "model": "gpt-5"]]),
                    try json(["timestamp": "2026-12-01T10:00:02.000Z", "type": "event_msg",
                              "payload": ["type": "token_count", "info": ["total_token_usage": [
                                  "input_tokens": 100, "output_tokens": 1, "total_tokens": 101]]]]),
                ]
                try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
                files.append(file)
            }
            _ = importer.runRound(store: store, nowMs: 1_800_000_000_000)
            for file in files { try fm.removeItem(at: file) }
            try? fm.removeItem(at: work.appendingPathComponent("t3/worktrees"))
            let end = sql(ledger, "SELECT coalesce(max(fact_id), 0) FROM usage_fact;").first ?? nil
            if finished { _ = sql(ledger, """
                INSERT OR REPLACE INTO ledger_metadata (key, value) VALUES ('cli_project_repair.v1',
                '{"done":true,"end":\(end ?? "0"),"windowStart":\(end ?? "0"),"t3FromStart":true,"totals":{"rowsMoved":0,"rowsLeft":{},"sessionsChecked":0,"bytesRead":0}}');
                """) }
            return Scene(home: home, ledger: ledger, store: store, importer: importer)
        }

        /// T3 Code's state, reduced to what the readers use. Each thread has
        /// one root checkpoint scope (`<id>-0`), last written for run
        /// `run-<run>`, with ready checkpoints (ordinal → run).
        struct T3Thread {
            var id: String, project: String, worktree: String
            var branch: String? = nil
            /// Whether it has that scope, in its worktree.
            var scoped = true
            var run = 1
            var checkpoints = [1: 1]
            /// The repository whose Git folder holds the ref of the scope's own run's checkpoint.
            var checkpointIn: URL? = nil
        }
        /// T3 Code's checkpoint ref (`CheckpointService.scopeRef`): K is base64url
        /// (no padding) of the ASCII first 32 hex digits of SHA-256(scope id).
        func checkpointRef(_ scope: String, ordinal: Int = 1) -> String {
            let hex = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32)
            let key = Data(hex.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            return "refs/t3/orchestration-v2/checkpoints/\(key)/ordinal/\(ordinal)"
        }
        /// Git itself, isolated from the machine's and user's configuration.
        @discardableResult
        func git(_ arguments: [String], in directory: URL) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["git", "-c", "user.name=visualizer-tests", "-c", "user.email=tests@example.invalid",
                                 "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main"] + arguments
            process.currentDirectoryURL = directory
            process.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
                                   "HOME": work.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "LC_ALL": "C"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus != 0 { throw NSError(domain: "git " + (arguments.first ?? ""), code: Int(process.terminationStatus)) }
            return String(decoding: data, as: UTF8.self)
        }
        func writeT3(_ home: URL, projects: [(String, String)], threads: [(id: String, project: String, worktree: String, deleted: Bool)],
                     more: [T3Thread] = [], checkpointIn: URL? = nil,
                     links: [(thread: String, driver: String, native: String, strength: String)]) {
            let file = home.appendingPathComponent(".t3/userdata/statev2.sqlite")
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: file)
            var db: OpaquePointer?
            guard sqlite3_open(file.path, &db) == SQLITE_OK, let db else { check(false, "T3 fixture"); return }
            defer { sqlite3_close(db) }
            var text = """
                CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, project_id TEXT NOT NULL,
                    title TEXT NOT NULL, archived_at TEXT, deleted_at TEXT, payload_json TEXT NOT NULL);
                CREATE INDEX orchestration_v2_projection_threads_worktree_path_idx ON orchestration_v2_projection_threads(
                    CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.worktreePath') END);
                CREATE TABLE projection_projects (project_id TEXT PRIMARY KEY, title TEXT NOT NULL, workspace_root TEXT NOT NULL, deleted_at TEXT);
                CREATE TABLE orchestration_v2_projection_provider_threads (provider_thread_id TEXT PRIMARY KEY, thread_id TEXT,
                    owner_node_id TEXT, provider TEXT NOT NULL, provider_session_id TEXT, status TEXT NOT NULL,
                    updated_at TEXT NOT NULL, payload_json TEXT NOT NULL, driver TEXT, provider_instance_id TEXT);
                CREATE INDEX orchestration_v2_projection_provider_threads_thread_idx ON orchestration_v2_projection_provider_threads(thread_id);
                CREATE INDEX orchestration_v2_projection_provider_threads_owner_idx ON orchestration_v2_projection_provider_threads(owner_node_id);
                CREATE TABLE orchestration_v2_projection_checkpoint_scopes (scope_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
                    run_id TEXT, node_id TEXT NOT NULL, kind TEXT NOT NULL, payload_json TEXT NOT NULL);
                CREATE INDEX orchestration_v2_projection_checkpoint_scopes_thread_idx ON orchestration_v2_projection_checkpoint_scopes(thread_id);
                CREATE TABLE orchestration_v2_projection_checkpoints (checkpoint_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
                    scope_id TEXT NOT NULL, run_id TEXT, node_id TEXT NOT NULL, ordinal_within_scope INTEGER NOT NULL,
                    app_run_ordinal INTEGER, status TEXT NOT NULL, captured_at TEXT NOT NULL, payload_json TEXT NOT NULL);
                CREATE UNIQUE INDEX orchestration_v2_projection_checkpoints_scope_ordinal_idx ON orchestration_v2_projection_checkpoints(scope_id, ordinal_within_scope);
                """
            for (id, checkout) in projects { text += "INSERT INTO projection_projects VALUES ('\(id)', 'secret', '\(checkout)', NULL);" }
            for thread in threads.map({ T3Thread(id: $0.id, project: $0.project, worktree: $0.worktree, checkpointIn: checkpointIn) }) + more {
                let deleted = threads.contains { $0.id == thread.id && $0.deleted } ? "'2026-12-02T00:00:00Z'" : "NULL"
                let branch = thread.branch.map { ",\"branch\":\"\($0)\"" } ?? ""
                text += "INSERT INTO orchestration_v2_projection_threads VALUES ('\(thread.id)', '\(thread.project)', 'secret', \(deleted), \(deleted), '{\"worktreePath\":\"\(thread.worktree)\"\(branch)}');"
                guard thread.scoped else { continue }
                let scope = "\(thread.id)-0"
                text += "INSERT INTO orchestration_v2_projection_checkpoint_scopes VALUES ('\(scope)', '\(thread.id)', 'run-\(thread.run)', 'node', 'root_run', '{\"cwd\":\"\(thread.worktree)\",\"runId\":\"run-\(thread.run)\"}');"
                for (ordinal, run) in thread.checkpoints.sorted(by: { $0.key < $1.key }) {
                    text += "INSERT INTO orchestration_v2_projection_checkpoints VALUES ('\(scope)-\(ordinal)', '\(thread.id)', '\(scope)', 'run-\(run)', 'node', \(ordinal), \(ordinal), 'ready', '2026-12-01T10:00:00Z', '{}');"
                }
                guard let repository = thread.checkpointIn,
                      let own = thread.checkpoints.first(where: { $0.value == thread.run })?.key else { continue }
                let ref = repository.appendingPathComponent(".git/" + checkpointRef(scope, ordinal: own))
                try? fm.createDirectory(at: ref.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data((String(repeating: "a", count: 40) + "\n").utf8).write(to: ref)
            }
            for (index, link) in links.enumerated() {
                text += "INSERT INTO orchestration_v2_projection_provider_threads VALUES ('pt-\(index)', '\(link.thread)', NULL, '\(link.driver)', NULL, 'stopped', '2026-12-01T10:00:00Z', '{\"nativeThreadRef\":{\"driver\":\"\(link.driver)\",\"nativeId\":\"\(link.native)\",\"strength\":\"\(link.strength)\"}}', '\(link.driver)', '\(link.driver)');"
            }
            check(sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK, "T3 fixture: \(String(cString: sqlite3_errmsg(db)))")
        }
        func resolver(_ home: URL) -> UsageProjectResolver {
            UsageProjectResolver(searchBoundary: nil, homeDirectory: home, terminalHomes: [], temporaryRoots: [],
                                 skippedRoots: [], t3Worktrees: T3WorktreeProjects(home: home))
        }
        func projects(_ scene: Scene, _ session: String) -> [String?] {
            sql(scene.ledger, "SELECT project_id FROM usage_fact WHERE child_session_id = '\(session)' ORDER BY project_id;")
        }
        func id(_ n: Int) -> String { String(format: "c1950000-0000-4000-8000-%012d", n) }

        // A finished repair: each case once, with an exact link where it holds.
        let main = try scene("main", claude: [(id(1), "wt-linked"), (id(2), "wt-nolink"), (id(3), "wt-weak"),
                                              (id(4), "wt-othertool"), (id(5), "wt-twothreads"), (id(6), "wt-renamed"),
                                              (id(7), "wt-plain")],
                             codex: [(id(8), "wt-codex")],
                             claudeChildren: [("a195child", id(9), "wt-child"), ("a195childown", id(9), "wt-child")],
                             codexChildren: [(id(10), id(12), "wt-codexchild")])
        defer { main.store.close() }
        check(projects(main, id(1)) == [label("wt-linked")], "recorded under the folder's name first")
        let columns = sql(main.ledger, "SELECT group_concat('quote(' || name || ')', ' || '','' || ') FROM pragma_table_info('usage_fact') WHERE name != 'project_id';").first!!
        let dump = "SELECT group_concat(row, '|') FROM (SELECT \(columns) AS row FROM usage_fact ORDER BY fact_id);"
        let before = sql(main.ledger, dump)
        writeT3(main.home, projects: [("p-app", repo.path), ("p-plain", plain.path)],
                threads: [("t-1", "p-app", worktree("wt-linked"), true), ("t-3", "p-app", worktree("wt-weak"), false),
                          ("t-4", "p-app", worktree("wt-othertool"), false),
                          ("t-5a", "p-app", worktree("wt-twothreads"), false), ("t-5b", "p-app", worktree("wt-twothreads"), false),
                          ("t-6", "p-app", worktree("wt-other-name"), false), ("t-7", "p-plain", worktree("wt-plain"), false),
                          ("t-8", "p-app", worktree("wt-codex"), false),
                          ("t-9", "p-app", worktree("wt-child"), false), ("t-9own", "p-app", worktree("wt-elsewhere"), false),
                          ("t-12", "p-app", worktree("wt-codexchild"), false)],
                checkpointIn: repo,
                links: [("t-1", "claudeAgent", id(1), "strong"), ("t-3", "claudeAgent", id(3), "weak"),
                        ("t-4", "codex", id(4), "strong"), ("t-5a", "claudeAgent", id(5), "strong"),
                        ("t-5b", "claudeAgent", id(5), "strong"), ("t-6", "claudeAgent", id(6), "strong"),
                        ("t-7", "claudeAgent", id(7), "strong"), ("t-8", "codex", id(8), "strong"),
                        // Sub-agents: decided by the parent's link, unless their own link decides.
                        ("t-9", "claudeAgent", id(9), "strong"), ("t-9own", "claudeAgent", "a195childown", "strong"),
                        ("t-12", "codex", id(12), "strong")])
        check(!CLILedgerProjectRepair.isDone(store: main.store), "a finished repair has one more pass to do")
        let mainResolver = resolver(main.home)
        var calls = 0
        let cancelled = try CLILedgerProjectRepair.run(store: main.store, files: main.importer.discover(), installationID: installation,
                                                       resolver: mainResolver, isCancelled: { calls += 1; return calls > 1 })
        check(cancelled.cancelled && projects(main, id(1)) == [label("wt-linked")], "a cancelled round commits nothing")
        check(try main.store.metadataValue(forKey: linksKey) == nil, "a cancelled round records nothing")
        let outcome = try CLILedgerProjectRepair.run(store: main.store, files: main.importer.discover(), installationID: installation,
                                                     resolver: mainResolver)
        check(outcome.finished && outcome.bytesRead == 0, "the pass finishes in one round and reads no transcript")
        check(projects(main, id(1)) == ["app-195"], "an exact link to a deleted thread moves the Claude Code row")
        check(projects(main, id(8)) == ["app-195"], "an exact link moves the Codex row")
        check(projects(main, "a195child") == ["app-195"], "a Claude Code sub-agent moves by its parent's link")
        check(projects(main, id(10)) == ["app-195"], "a Codex child moves by its parent's link")
        check(projects(main, "a195childown") == [label("wt-child")], "a sub-agent's own link decides, even when it fails")
        for (n, folder) in [(2, "wt-nolink"), (3, "wt-weak"), (4, "wt-othertool"), (5, "wt-twothreads"), (6, "wt-renamed"), (7, "wt-plain")] {
            check(projects(main, id(n)) == [label(folder)], "\(folder) stays")
        }
        check(sql(main.ledger, dump) == before, "only the project label changes")
        check(CLILedgerProjectRepair.isDone(store: main.store), "the pass records that it is done")
        let again = try CLILedgerProjectRepair.run(store: main.store, files: main.importer.discover(), installationID: installation,
                                                   resolver: resolver(main.home))
        check(again.finished && again.sessionsChecked == 0 && again.rowsMoved == 0, "never a second pass")
        let saved = try main.store.metadataValue(forKey: linksKey) ?? ""
        for secret in ["secret", "p-app", "t-1", work.path] { check(!saved.contains(secret), "no T3 Code detail in the ledger: \(secret)") }

        // An unreadable T3 Code database: the pass waits; readable at the next start, it runs.
        let waiting = try scene("waiting", claude: [(id(11), "wt-wait")], codex: [])
        defer { waiting.store.close() }
        let database = waiting.home.appendingPathComponent(".t3/userdata/statev2.sqlite")
        try fm.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a database".utf8).write(to: database)
        let waitResolver = resolver(waiting.home)
        for _ in 0..<3 {
            let round = try CLILedgerProjectRepair.run(store: waiting.store, files: waiting.importer.discover(),
                                                       installationID: installation, resolver: waitResolver)
            check(!round.finished && round.rowsMoved == 0, "an unreadable database: the pass waits")
        }
        check(try waiting.store.metadataValue(forKey: linksKey) == nil, "nothing recorded while waiting")
        writeT3(waiting.home, projects: [("p-app", repo.path)], threads: [("t-1", "p-app", worktree("wt-wait"), false)], checkpointIn: repo,
                links: [("t-1", "claudeAgent", id(11), "strong")])
        let resumed = try CLILedgerProjectRepair.run(store: waiting.store, files: waiting.importer.discover(),
                                                     installationID: installation, resolver: resolver(waiting.home))
        check(resumed.finished && projects(waiting, id(11)) == ["app-195"], "readable again, the pass runs")

        // No T3 Code database: nothing more in this app start; the pass tries
        // again at the next starts (as the T3 Code walk does) and is not done yet.
        let none = try scene("none", claude: [(id(21), "wt-none")], codex: [])
        defer { none.store.close() }
        let noneResolver = resolver(none.home)
        for _ in 0..<3 {
            let round = try CLILedgerProjectRepair.run(store: none.store, files: none.importer.discover(),
                                                       installationID: installation, resolver: noneResolver)
            check(round.finished && round.sessionsChecked == 0, "no T3 Code database: nothing more in this start")
        }
        check(!CLILedgerProjectRepair.isDone(store: none.store), "no T3 Code database: tried again at the next start")
        check((try none.store.metadataValue(forKey: linksKey) ?? "").contains("\"absentStarts\":1"), "one start counted")
        check(projects(none, id(21)) == [label("wt-none")], "no T3 Code database: the row stays")

        // #195 review. A subfolder project whose folder carries T3 Code's
        // fingerprint moves (the common dir's real path); the rest stay.
        let other = work.appendingPathComponent("other-195", isDirectory: true)
        try fm.createDirectory(at: other.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: other.appendingPathComponent(".git/HEAD"))
        let web = repo.appendingPathComponent("packages/web", isDirectory: true)
        try fm.createDirectory(at: web, withIntermediateDirectories: true)
        let primedRepo = work.appendingPathComponent("primed-195", isDirectory: true)
        try fm.createDirectory(at: primedRepo.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: primedRepo.appendingPathComponent(".git/HEAD"))
        let leaf = fingerprinted(repo, branch: "feature/mac-review")
        // The thread of `p/wt-moved` (plain name) moved to `q/wt-moved` in another project and ran there.
        let ranIn = work.appendingPathComponent("p/wt-moved").path
        let review = try scene("review", claude: [(id(31), worktree(leaf, under: "web")), (id(32), "wt-pointed"),
                                                  (id(33), ranIn), (id(34), worktree("wt-primed", under: "primed-195"))],
                               codex: [])
        defer { review.store.close() }
        try fm.removeItem(atPath: ranIn)
        let moved = other.appendingPathComponent("q/wt-moved", isDirectory: true)
        try fm.createDirectory(at: moved, withIntermediateDirectories: true)
        writeT3(review.home, projects: [("p-web", web.path), ("p-pointed", other.path), ("p-other", other.path), ("p-primed", primedRepo.path)],
                threads: [],
                more: [T3Thread(id: "t-31", project: "p-web", worktree: worktree(leaf, under: "web"), branch: "feature/mac-review", scoped: false),
                       // The project now points at another repository.
                       T3Thread(id: "t-32", project: "p-pointed", worktree: worktree("wt-pointed")),
                       // Its scope names the folder it moved to: plain names show nothing.
                       T3Thread(id: "t-33", project: "p-other", worktree: moved.path, run: 2, checkpoints: [1: 1, 2: 2],
                                checkpointIn: other),
                       T3Thread(id: "t-34", project: "p-primed", worktree: worktree("wt-primed", under: "primed-195"), checkpointIn: primedRepo)],
                links: [("t-31", "claudeAgent", id(31), "strong"), ("t-32", "claudeAgent", id(32), "strong"),
                        ("t-33", "claudeAgent", id(33), "strong"), ("t-34", "claudeAgent", id(34), "strong")])
        let reviewResolver = resolver(review.home)
        // A live lookup keeps its answer; the checkout is deleted after it.
        check(reviewResolver.projectID(forSessionDirectory: worktree("wt-primed", under: "primed-195")) == "primed-195", "a live lookup answers")
        try fm.removeItem(at: primedRepo)
        var reviewed = false
        for _ in 0..<4 where !reviewed {
            reviewed = try CLILedgerProjectRepair.run(store: review.store, files: review.importer.discover(),
                                                      installationID: installation, resolver: reviewResolver).finished
        }
        check(reviewed, "the review pass finishes")
        check(projects(review, id(31)) == ["app-195"], "a subfolder project moves by the fingerprint")
        check(projects(review, id(32)) == [label("wt-pointed")], "a project pointed at another repository: the row stays")
        check(projects(review, id(33)) == ["wt-moved"], "a thread moved between same-named plain folders: the row stays")
        check(projects(review, id(34)) == [label("wt-primed")], "a checkout deleted after a live lookup: the row stays")
        let reviewState = try review.store.metadataValue(forKey: linksKey) ?? ""
        for reason in ["\"t3RepositoryUnproven\":1", "\"t3FolderUnproven\":1", "\"t3CheckoutGone\":1"] {
            check(reviewState.contains(reason), "counted: \(reason)")
        }

        // #195 review 2, with real Git: a project at `monorepo/component` whose
        // worktree (under `worktrees/component`, as T3 Code names it) was
        // checkpointed and removed, then the monorepo moved. Recovered to an
        // unrelated repository named `component`: the row stays. Recovered to
        // the moved monorepo's `component`: its checkpoint moved too, the row moves.
        let monorepo = work.appendingPathComponent("monorepo", isDirectory: true)
        try fm.createDirectory(at: monorepo.appendingPathComponent("component"), withIntermediateDirectories: true)
        try Data("tracked\n".utf8).write(to: monorepo.appendingPathComponent("component/README"))
        try git(["init", "-q"], in: monorepo)
        try git(["add", "."], in: monorepo)
        try git(["commit", "-q", "-m", "start"], in: monorepo)
        let folders = ["t3code/unrelated-195", "t3code/recovered-195"].map { worktree(fingerprinted(monorepo, branch: $0), under: "component") }
        let unrelatedScene = try scene("unrelated", claude: [(id(51), folders[0])], codex: [])
        defer { unrelatedScene.store.close() }
        let recoveredScene = try scene("recovered", claude: [(id(52), folders[1])], codex: [])
        defer { recoveredScene.store.close() }
        for (folder, branch) in zip(folders, ["t3code/unrelated-195", "t3code/recovered-195"]) {
            try fm.createDirectory(at: URL(fileURLWithPath: folder).deletingLastPathComponent(), withIntermediateDirectories: true)
            try git(["worktree", "add", "-q", "-b", branch, folder], in: monorepo)
            try git(["update-ref", checkpointRef("t-1-0"), "HEAD"], in: URL(fileURLWithPath: folder))
            try git(["worktree", "remove", "--force", folder], in: monorepo)
        }
        try fm.createDirectory(at: work.appendingPathComponent("moved"), withIntermediateDirectories: true)
        let movedMonorepo = work.appendingPathComponent("moved/monorepo", isDirectory: true)
        try fm.moveItem(at: monorepo, to: movedMonorepo)
        let unrelated = work.appendingPathComponent("unrelated/component", isDirectory: true)
        try fm.createDirectory(at: unrelated, withIntermediateDirectories: true)
        try git(["init", "-q"], in: unrelated)
        for (scene, checkout, folder, session) in [(unrelatedScene, unrelated, folders[0], id(51)),
                                                   (recoveredScene, movedMonorepo.appendingPathComponent("component"), folders[1], id(52))] {
            writeT3(scene.home, projects: [("p-component", checkout.path)], threads: [("t-1", "p-component", folder, true)],
                    links: [("t-1", "claudeAgent", session, "strong")])
            let sceneResolver = resolver(scene.home)
            var finished = false
            for _ in 0..<4 where !finished {
                finished = try CLILedgerProjectRepair.run(store: scene.store, files: scene.importer.discover(),
                                                          installationID: installation, resolver: sceneResolver).finished
            }
            check(finished, "the pass finishes")
        }
        check(projects(unrelatedScene, id(51)) == [URL(fileURLWithPath: folders[0]).lastPathComponent],
              "a project recovered to an unrelated repository named like the folder's parent: the row stays")
        check((try unrelatedScene.store.metadataValue(forKey: linksKey) ?? "").contains("\"t3RepositoryUnproven\":1"), "counted")
        check(projects(recoveredScene, id(52)) == ["monorepo"], "a project recovered to the moved repository: its checkpoint moves the row")

        // #195 review 3, with real Git: a thread ran in checkout B (its
        // checkpoint, ordinal 1, in B), then T3 Code moved it to a worktree of
        // repository A, where it ran (ordinal 2, in A); T3 Code rewrote the
        // thread's scope for that run. Worktree and transcript gone. Recovered
        // to B, which still holds the older ordinal: the row stays. Recovered
        // to A, moved elsewhere: the run's own checkpoint moves the row.
        func gitRepository(_ name: String) throws -> URL {
            let folder = work.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("tracked\n".utf8).write(to: folder.appendingPathComponent("README"))
            try git(["init", "-q"], in: folder)
            try git(["add", "."], in: folder)
            try git(["commit", "-q", "-m", "start"], in: folder)
            return folder
        }
        let repoA = try gitRepository("repo-a"), repoB = try gitRepository("repo-b")
        let branchA = "t3code/moved-195"
        let ranInA = worktree(fingerprinted(repoA, branch: branchA), under: "repo-a")
        let toB = try scene("to-b", claude: [(id(61), ranInA)], codex: [])
        defer { toB.store.close() }
        let toA = try scene("to-a", claude: [(id(62), ranInA)], codex: [])
        defer { toA.store.close() }
        try git(["update-ref", checkpointRef("t-1-0", ordinal: 1), "HEAD"], in: repoB)
        try fm.createDirectory(at: URL(fileURLWithPath: ranInA).deletingLastPathComponent(), withIntermediateDirectories: true)
        try git(["worktree", "add", "-q", "-b", branchA, ranInA], in: repoA)
        for ordinal in [1, 2] { try git(["update-ref", checkpointRef("t-1-0", ordinal: ordinal), "HEAD"], in: URL(fileURLWithPath: ranInA)) }
        try git(["worktree", "remove", "--force", ranInA], in: repoA)
        let movedA = work.appendingPathComponent("moved-a/repo-a", isDirectory: true)
        try fm.createDirectory(at: movedA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: repoA, to: movedA)
        for (scene, checkout, session) in [(toB, repoB, id(61)), (toA, movedA, id(62))] {
            writeT3(scene.home, projects: [("p-1", checkout.path)], threads: [],
                    more: [T3Thread(id: "t-1", project: "p-1", worktree: ranInA, branch: branchA, run: 2, checkpoints: [1: 1, 2: 2])],
                    links: [("t-1", "claudeAgent", session, "strong")])
            let sceneResolver = resolver(scene.home)
            var finished = false
            for _ in 0..<4 where !finished {
                finished = try CLILedgerProjectRepair.run(store: scene.store, files: scene.importer.discover(),
                                                          installationID: installation, resolver: sceneResolver).finished
            }
            check(finished, "the pass finishes")
        }
        check(projects(toB, id(61)) == [URL(fileURLWithPath: ranInA).lastPathComponent],
              "a thread moved from B to a worktree of A, its project recovered to B: the row stays")
        check((try toB.store.metadataValue(forKey: linksKey) ?? "").contains("\"t3RepositoryUnproven\":1"), "counted")
        check(projects(toA, id(62)) == ["repo-a"], "recovered to A, moved: the run's own checkpoint moves the row")

        // A repair this build starts with no T3 Code database: its walk ends,
        // and the session links are looked at again at the next starts.
        let fresh = try scene("fresh", claude: [(id(41), "wt-fresh")], codex: [], finished: false)
        defer { fresh.store.close() }
        let freshResolver = resolver(fresh.home)
        for _ in 0..<3 {
            _ = try CLILedgerProjectRepair.run(store: fresh.store, files: fresh.importer.discover(),
                                               installationID: installation, resolver: freshResolver)
        }
        check((try fresh.store.metadataValue(forKey: "cli_project_repair.v1") ?? "").contains("\"linksMissed\":true"),
              "the walk records that it missed the links")
        check(!CLILedgerProjectRepair.isDone(store: fresh.store), "a fresh repair with no T3 Code database looks again at the next start")
        check((try fresh.store.metadataValue(forKey: linksKey) ?? "").contains("\"absentStarts\":1"), "one start counted")
    } catch {
        check(false, "fixture: \(error)")
    }
    print("#195 T3 Code session-link repair checks passed")
}
