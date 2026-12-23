@testable import ClaudeVisualizerCore
import Crypto
import Foundation
#if canImport(Glibc)
import Glibc
#endif
import SQLite3
import XCTest

/// #195: a Claude Code or Codex day row whose transcript is gone moves to its
/// repository only through T3 Code's own exact link: the session's id, of
/// the same tool, strongly linked to one T3 thread, whose worktree folder has
/// the row's name and belongs to one project whose checkout resolves through
/// Git now. #195 reviews: the folder must also be shown to be that
/// repository's, and the session to have run there. A folder's name or path
/// never shows a repository (another repository at the same path gets the
/// same folder, and Git there registers it): only T3 Code's checkpoints in
/// the repository do, of every run of every thread with a run naming the
/// folder, and of each one's start; the folder's name must have T3 Code's
/// fingerprint shape, and the session's own thread must be one of them.
/// Review 5: each ref must have been written when its own run was captured
/// (its commit time against the run's capture and the next run's request),
/// read from the repository's files without a Git process.
///
/// T3 Code's state is synthetic, built in this test's own home folder with
/// only the tables and indexes the readers use. Repositories and (deleted)
/// worktree folders live under `/var/tmp` (outside any repository).
final class LinuxT3SessionLinkTests: XCTestCase {
    private var root: URL!
    private var work: URL!
    private var sharedT3: T3WorktreeProjects!

    override func setUpWithError() throws {
        root = try LinuxFixtures.temporaryFolder()
        work = URL(fileURLWithPath: "/var/tmp/visualizer-195-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        // Ingestion uses the shared resolver: give it a home with no T3 Code,
        // so rows are recorded under the folder's name as an earlier build did.
        sharedT3 = UsageProjectResolver.shared.t3Worktrees
        UsageProjectResolver.shared.t3Worktrees = T3WorktreeProjects(home: work.appendingPathComponent("no-t3-home"))
        CLILedgerProjectRepair.forgetAbsentChecks()
    }

    override func tearDown() {
        if let sharedT3 { UsageProjectResolver.shared.t3Worktrees = sharedT3 }
        if let root { try? FileManager.default.removeItem(at: root) }
        if let work { try? FileManager.default.removeItem(at: work) }
        root = nil
        work = nil
    }

    // MARK: T3 Code's state

    private var t3Database: URL { root.appendingPathComponent(".t3/userdata/statev2.sqlite") }

    private struct Thread {
        var id: String
        var project: String
        var worktree: String?
        var deleted = false
        var branch: String? = nil
        /// The thread's checkpoint scopes (`<id>-scope-<index>`); nil: one root
        /// scope in its worktree, last written for run `run-1`, whose
        /// checkpoint at ordinal 1 is ready.
        var scopes: [Scope]? = nil
        /// The repository whose Git folder holds the first scope's refs of
        /// all the thread's runs and of 0, its first run's baseline (where
        /// they all ran); nil: none.
        var checkpointIn: URL? = nil
        /// Its runs' ordinals (`run-<n>`); nil: 1 up to the first scope's own
        /// run's, or none without a scope or a run.
        var runs: [Int]? = nil
        /// Ordinals whose run was requested at another time than
        /// `requestedAt(_:)` (milliseconds since 1970).
        var requested: [Int: Int64] = [:]
        /// Ordinals whose ref (in `checkpointIn`) was committed at another time
        /// than `checkpointTime(_:first:)`; a nil value: no ref.
        var refTimes: [Int: Int64?] = [:]
    }

    /// A checkpoint scope as T3 Code keeps it, with its checkpoints.
    private struct Scope {
        /// nil: the thread's worktree.
        var cwd: String? = nil
        var kind = "root_run"
        /// The run the scope was last written for.
        var run: String? = "run-1"
        var repositoryPath: String? = nil
        var checkpoints = [Checkpoint(ordinal: 1, run: "run-1")]
    }

    private struct Checkpoint {
        var ordinal: Int
        /// `run-<n>`: the thread's run of that ordinal.
        var run: String?
        var status = "ready"
        /// nil: the ordinal (a run's own checkpoint); a baseline has none.
        var appRunOrdinal: Int? = nil
        var baseline = false
        /// nil: `capturedAt(_:)` of the ordinal (milliseconds since 1970).
        var capturedAt: Int64? = nil
    }

    /// T3 Code's order of events, in these fixtures: run n is requested at
    /// 10:00 plus n × 100 s, starts at once, and its checkpoint is captured
    /// 50 s later and committed in the same second; the first run's baseline
    /// (ref 0) is written 10 s after that run is requested.
    private static let day: Int64 = 1_796_119_200   // 2026-12-01T10:00:00Z
    private func requestedAt(_ ordinal: Int) -> Int64 { Self.day + Int64(ordinal) * 100 }
    private func capturedAt(_ ordinal: Int) -> Int64 { requestedAt(ordinal) + 50 }
    private func checkpointTime(_ ordinal: Int, first: Int = 1) -> Int64 {
        ordinal == 0 ? requestedAt(first) + 10 : capturedAt(ordinal)
    }
    /// T3 Code's time stamps (`DateTime.formatIso`), UTC with milliseconds.
    private func iso(milliseconds: Int64) -> String {
        var time = time_t(milliseconds / 1000)
        var parts = tm()
        gmtime_r(&time, &parts)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ", Int(parts.tm_year) + 1900, Int(parts.tm_mon) + 1,
                      Int(parts.tm_mday), Int(parts.tm_hour), Int(parts.tm_min), Int(parts.tm_sec), Int(milliseconds % 1000))
    }

    /// How a T3 database keeps checkpoints and runs: as T3 Code does, or not.
    private enum Scopes { case full, noTable, noColumn, noIndex, noCheckpoints, noCheckpointIndex, noRuns, noRunIndex }

    /// The ordinals of a thread's runs (see `Thread.runs`).
    private func runOrdinals(_ thread: Thread) -> [Int] {
        if let runs = thread.runs { return runs }
        guard thread.worktree != nil, let run = (thread.scopes ?? [Scope()]).first?.run, run.hasPrefix("run-"),
              let last = Int(run.dropFirst(4)), last >= 1 else { return [] }
        return Array(1...last)
    }

    private struct Link {
        var thread: String
        var driver: String
        var nativeID: String
        var strength = "strong"
        var owner: String?
    }

    /// T3 Code's state as its migrations create it, reduced to the columns and
    /// indexes the readers use, plus titles they must not read.
    private func writeT3(projects: [(id: String, checkout: String)], threads: [Thread], links: [Link],
                         ownerIndex: Bool = true, scopes: Scopes = .full) throws {
        try FileManager.default.createDirectory(at: t3Database.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: t3Database)
        var db: OpaquePointer?
        guard sqlite3_open(t3Database.path, &db) == SQLITE_OK, let db else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(db) }
        func quoted(_ text: String?) -> String {
            text.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" } ?? "NULL"
        }
        var sql = """
            CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, project_id TEXT NOT NULL,
                title TEXT NOT NULL, archived_at TEXT, deleted_at TEXT, payload_json TEXT NOT NULL);
            CREATE INDEX orchestration_v2_projection_threads_worktree_path_idx ON orchestration_v2_projection_threads(
                CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.worktreePath') END);
            CREATE TABLE projection_projects (project_id TEXT PRIMARY KEY, title TEXT NOT NULL,
                workspace_root TEXT NOT NULL, deleted_at TEXT);
            CREATE TABLE orchestration_v2_projection_provider_threads (provider_thread_id TEXT PRIMARY KEY, thread_id TEXT,
                owner_node_id TEXT, provider TEXT NOT NULL, provider_session_id TEXT, status TEXT NOT NULL,
                updated_at TEXT NOT NULL, payload_json TEXT NOT NULL, driver TEXT, provider_instance_id TEXT);
            CREATE INDEX orchestration_v2_projection_provider_threads_thread_idx ON orchestration_v2_projection_provider_threads(thread_id);
            CREATE INDEX orchestration_v2_projection_provider_threads_session_idx ON orchestration_v2_projection_provider_threads(provider_session_id);
            """
        if ownerIndex {
            sql += "CREATE INDEX orchestration_v2_projection_provider_threads_owner_idx ON orchestration_v2_projection_provider_threads(owner_node_id);"
        }
        if scopes != .noTable {
            sql += """
                CREATE TABLE orchestration_v2_projection_checkpoint_scopes (scope_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
                    run_id TEXT, node_id TEXT NOT NULL, kind TEXT NOT NULL\(scopes == .noColumn ? "" : ", payload_json TEXT NOT NULL"));
                """
            if scopes != .noIndex {
                sql += "CREATE INDEX orchestration_v2_projection_checkpoint_scopes_thread_idx ON orchestration_v2_projection_checkpoint_scopes(thread_id);"
            }
        }
        if scopes != .noCheckpoints {
            sql += """
                CREATE TABLE orchestration_v2_projection_checkpoints (checkpoint_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
                    scope_id TEXT NOT NULL, run_id TEXT, node_id TEXT NOT NULL, ordinal_within_scope INTEGER NOT NULL,
                    app_run_ordinal INTEGER, status TEXT NOT NULL, captured_at TEXT NOT NULL, payload_json TEXT NOT NULL);
                CREATE INDEX orchestration_v2_projection_checkpoints_thread_idx ON orchestration_v2_projection_checkpoints(thread_id);
                """
            if scopes != .noCheckpointIndex {
                sql += "CREATE UNIQUE INDEX orchestration_v2_projection_checkpoints_scope_ordinal_idx ON orchestration_v2_projection_checkpoints(scope_id, ordinal_within_scope);"
            }
        }
        if scopes != .noRuns {
            sql += """
                CREATE TABLE orchestration_v2_projection_runs (run_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
                    ordinal INTEGER NOT NULL, provider TEXT NOT NULL, provider_thread_id TEXT, status TEXT NOT NULL,
                    requested_at TEXT NOT NULL, completed_at TEXT, payload_json TEXT NOT NULL);
                CREATE INDEX orchestration_v2_projection_runs_thread_status_idx ON orchestration_v2_projection_runs(thread_id, status);
                """
            if scopes != .noRunIndex {
                sql += "CREATE UNIQUE INDEX orchestration_v2_projection_runs_thread_ordinal_idx ON orchestration_v2_projection_runs(thread_id, ordinal);"
            }
        }
        for project in projects {
            sql += "INSERT INTO projection_projects VALUES (\(quoted(project.id)), 'secret project title', \(quoted(project.checkout)), NULL);"
        }
        for thread in threads {
            var payload: [String: Any] = ["projectId": thread.project, "title": "secret thread title"]
            if let worktree = thread.worktree { payload["worktreePath"] = worktree }
            if let branch = thread.branch { payload["branch"] = branch }
            let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
            let deleted = thread.deleted ? "'2026-12-02T00:00:00Z'" : "NULL"
            sql += "INSERT INTO orchestration_v2_projection_threads VALUES (\(quoted(thread.id)), \(quoted(thread.project)), 'secret thread title', \(deleted), \(deleted), \(quoted(json)));"
            let runs = runOrdinals(thread)
            if scopes != .noRuns {
                for ordinal in runs {
                    let requested = iso(milliseconds: thread.requested[ordinal] ?? requestedAt(ordinal) * 1000)
                    sql += "INSERT INTO orchestration_v2_projection_runs VALUES (\(quoted("\(thread.id)-run-\(ordinal)")), \(quoted(thread.id)), \(ordinal), 'claudeAgent', NULL, 'completed', '\(requested)', NULL, '{}');"
                }
            }
            if let repository = thread.checkpointIn {
                for ordinal in [0] + runs {
                    let time = thread.refTimes[ordinal] ?? checkpointTime(ordinal, first: runs.first ?? 1)
                    if let time { try writeCheckpoint(scope: "\(thread.id)-scope-0", ordinal: ordinal, at: time, in: repository) }
                }
            }
            // Fixture run names (`run-<n>`) are the thread's own runs.
            func run(_ name: String?) -> String? { name.map { $0.hasPrefix("run-") ? "\(thread.id)-\($0)" : $0 } }
            for (index, scope) in (thread.scopes ?? (thread.worktree == nil ? [] : [Scope()])).enumerated() {
                let id = "\(thread.id)-scope-\(index)"
                if scopes != .noTable {
                    var payload: [String: Any] = ["id": id, "threadId": thread.id, "kind": scope.kind]
                    if let cwd = scope.cwd ?? thread.worktree { payload["cwd"] = cwd }
                    if let run = run(scope.run) { payload["runId"] = run }
                    if let repositoryPath = scope.repositoryPath { payload["repositoryPath"] = repositoryPath }
                    let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
                    sql += "INSERT INTO orchestration_v2_projection_checkpoint_scopes VALUES (\(quoted(id)), \(quoted(thread.id)), \(quoted(run(scope.run))), 'node', \(quoted(scope.kind))\(scopes == .noColumn ? "" : ", " + quoted(json)));"
                }
                guard scopes != .noCheckpoints else { continue }
                for checkpoint in scope.checkpoints {
                    let app = checkpoint.baseline ? "NULL" : String(checkpoint.appRunOrdinal ?? checkpoint.ordinal)
                    let captured = iso(milliseconds: checkpoint.capturedAt ?? capturedAt(checkpoint.ordinal) * 1000)
                    sql += "INSERT INTO orchestration_v2_projection_checkpoints VALUES (\(quoted("\(id)-cp-\(checkpoint.ordinal)")), \(quoted(thread.id)), \(quoted(id)), \(quoted(run(checkpoint.run))), 'node', \(checkpoint.ordinal), \(app), \(quoted(checkpoint.status)), '\(captured)', '{}');"
                }
            }
        }
        for (index, link) in links.enumerated() {
            let payload = "{\"nativeThreadRef\":{\"driver\":\"\(link.driver)\",\"nativeId\":\"\(link.nativeID)\",\"strength\":\"\(link.strength)\"}}"
            sql += "INSERT INTO orchestration_v2_projection_provider_threads VALUES ('pt-\(index)', \(quoted(link.thread)), \(quoted(link.owner)), '\(link.driver)', 'ps-\(index)', 'stopped', '2026-12-01T10:00:00Z', \(quoted(payload)), '\(link.driver)', '\(link.driver)');"
        }
        guard sqlite3_exec(db, "BEGIN;" + sql + "COMMIT;", nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: String(cString: sqlite3_errmsg(db)), code: 1)
        }
    }

    /// T3 Code's checkpoint ref key of a scope (`CheckpointService.scopeRef`):
    /// base64url, no padding, of the ASCII first 32 hex digits of SHA-256(scope id).
    /// Written here on its own, apart from the code it checks.
    private func checkpointKey(_ scope: String) -> String {
        let hex = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32)
        return Data(hex.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func checkpointRef(_ scope: String, ordinal: Int = 1) -> String {
        "refs/t3/orchestration-v2/checkpoints/\(checkpointKey(scope))/ordinal/\(ordinal)"
    }

    /// A loose checkpoint ref, as Git writes it, in a repository's Git
    /// folder: a commit of the empty tree, committed at `time`.
    private func writeCheckpoint(scope: String, ordinal: Int = 1, at time: Int64? = nil, in repository: URL) throws {
        let commit = try checkpointCommit(at: time ?? checkpointTime(ordinal), in: repository)
        let file = repository.appendingPathComponent(".git/" + checkpointRef(scope, ordinal: ordinal))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((commit + "\n").utf8).write(to: file)
    }

    /// A checkpoint ref through `git update-ref`, in the repository of
    /// `directory` (a checkout or one of its worktrees), committed at `time`
    /// (default: the ordinal's capture, or the first run's baseline for 0).
    private func checkpoint(_ scope: String, ordinal: Int, first: Int = 1, at time: Int64? = nil, in directory: URL) throws {
        let commit = try checkpointCommit(at: time ?? checkpointTime(ordinal, first: first), in: directory)
        try git(["update-ref", checkpointRef(scope, ordinal: ordinal), commit], in: directory)
    }

    /// A commit of the empty tree, as T3 Code's checkpoint commits are
    /// commits, with committer time `time`.
    private func checkpointCommit(at time: Int64, in directory: URL) throws -> String {
        let tree = try git(["mktree"], in: directory)
        let date = "\(time) +0000"
        return try git(["commit-tree", tree, "-m", "checkpoint"], in: directory,
                       environment: ["GIT_COMMITTER_DATE": date, "GIT_AUTHOR_DATE": date])
    }

    /// Git itself, isolated from the machine's and user's configuration.
    @discardableResult
    private func git(_ arguments: [String], in directory: URL, environment: [String: String] = [:]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-c", "user.name=visualizer-tests", "-c", "user.email=tests@example.invalid",
                             "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main"] + arguments
        process.currentDirectoryURL = directory
        process.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
                               "HOME": work.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "LC_ALL": "C"]
            .merging(environment) { $1 }
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "git " + (arguments.first ?? ""), code: Int(process.terminationStatus))
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A real Git repository with one commit and a tracked subfolder `component`.
    private func makeGitRepository(at folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("component"), withIntermediateDirectories: true)
        try Data("tracked\n".utf8).write(to: folder.appendingPathComponent("component/README"))
        try git(["init", "-q"], in: folder)
        try git(["add", "."], in: folder)
        try git(["commit", "-q", "-m", "start"], in: folder)
        return folder
    }

    @discardableResult
    private func makeRepository(_ name: String) throws -> URL {
        let repo = work.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q"], in: repo)
        return repo
    }

    /// T3 Code's layout: `<worktrees>/<base name of the project folder>/<leaf>`,
    /// the leaf shaped like T3 Code's fingerprint (`label`): a name that is
    /// not this repository's fingerprint, so only other evidence proves it.
    private func worktree(_ name: String, under project: String = "app-195") -> String {
        plainWorktree(label(name), under: project)
    }

    /// The same folder with exactly `name` as its leaf.
    private func plainWorktree(_ name: String, under project: String = "app-195") -> String {
        work.appendingPathComponent("t3/worktrees/\(project)/\(name)").path
    }

    /// `name`, with `-` and 16 hex digits of its own hash unless it already
    /// ends that way: the shape of T3 Code's fingerprint, not a real one.
    private func label(_ name: String) -> String {
        let bytes = Array(name.utf8)
        if bytes.count > 17, bytes[bytes.count - 17] == UInt8(ascii: "-"),
           bytes.suffix(16).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) { return name }
        return name + "-" + SHA256.hash(data: Data(name.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The leaf T3 Code gives a worktree it creates (`GitVcsDriverCore.createWorktree`):
    /// the branch (`/` as `-`, at most 23 UTF-8 bytes), `-`, and the first 16
    /// hex digits of SHA-256(real Git common dir, NUL, branch). Written here
    /// on its own, apart from the code it checks.
    private func fingerprinted(_ repo: URL, branch: String) -> String {
        var prefix = ""
        for character in branch.replacingOccurrences(of: "/", with: "-").unicodeScalars {
            guard (prefix + String(character)).utf8.count <= 23 else { break }
            prefix += String(character)
        }
        let common = realPath(repo.appendingPathComponent(".git").path)
        let hex = SHA256.hash(data: Data((common + "\u{0}" + branch).utf8)).map { String(format: "%02x", $0) }.joined()
        return prefix + "-" + hex.prefix(16)
    }

    private func resolver(clock: (() -> TimeInterval)? = nil) -> (UsageProjectResolver, T3WorktreeProjects) {
        let t3 = T3WorktreeProjects(home: root)
        if let clock { t3.clock = clock }
        return (UsageProjectResolver(searchBoundary: nil, homeDirectory: root, terminalHomes: [], temporaryRoots: [],
                                     skippedRoots: [], t3Worktrees: t3), t3)
    }

    // MARK: The ledger

    private let installation = "linux-195-install"

    private struct Ledger {
        let store: UsageLedgerStore
        let importer: CLILedgerImporter
        let claude: URL
        let codex: URL
        let path: String
    }

    private func openLedger() throws -> Ledger {
        let claude = root.appendingPathComponent("claude/projects", isDirectory: true)
        let codex = root.appendingPathComponent("codex/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("usage-ledger.db").path
        let store = try UsageLedgerStore(path: path)
        _ = try store.adoptLocalInstallation(proposedInstallationID: installation, machineID: "linux-195", createdAtMs: 1)
        var configuration = CLILedgerImporter.Configuration(claudeProjectsRoot: claude, codexSessionsRoot: codex,
                                                            installationID: installation)
        configuration.projectRepairByteBudget = 0
        return Ledger(store: store, importer: CLILedgerImporter(configuration: configuration),
                      claude: claude, codex: codex, path: path)
    }

    private func line(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    /// Records a Claude Code session's usage (one line per folder, all on one
    /// day) the way an earlier build did, then deletes its transcript.
    private func claudeRows(_ ledger: Ledger, session: String, cwds: [String], parent: String? = nil) throws {
        // A sub-agent's transcript lives under its parent session's folder.
        let folder = parent.map { ledger.claude.appendingPathComponent("-project/\($0)/subagents", isDirectory: true) }
            ?? ledger.claude.appendingPathComponent("-project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lines = cwds.enumerated().map { index, cwd in
            line(["type": "assistant", "timestamp": "2026-12-01T10:0\(index):00.000Z", "cwd": cwd,
                  "requestId": "req-\(session)-\(index)",
                  "message": ["id": "msg-\(session)-\(index)", "model": "claude-sonnet-4-5",
                              "usage": ["input_tokens": 10 + index, "output_tokens": 5]]])
        }
        let file = folder.appendingPathComponent(parent == nil ? "\(session).jsonl" : "agent-\(session).jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_000_000)
        try FileManager.default.removeItem(at: file)
    }

    private func codexRows(_ ledger: Ledger, thread: String, cwd: String, parent: String? = nil) throws {
        func entry(_ type: String, _ payload: [String: Any], _ time: String) -> String {
            line(["timestamp": "2026-12-01T\(time).000Z", "type": type, "payload": payload])
        }
        let folder = ledger.codex.appendingPathComponent("2026/12/01", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rollout-2026-12-01T10-00-00-\(thread).jsonl")
        try Data(([
            entry("session_meta", ["id": thread, "cwd": cwd, "model": "gpt-5"]
                .merging(parent.map { ["parent_thread_id": $0] } ?? [:]) { $1 }, "10:00:00"),
            entry("turn_context", ["cwd": cwd, "model": "gpt-5"], "10:00:01"),
            entry("event_msg", ["type": "token_count", "info": ["total_token_usage": [
                "input_tokens": 100, "output_tokens": 1, "total_tokens": 101]]], "10:00:02"),
        ].joined(separator: "\n") + "\n").utf8).write(to: file)
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_000_000)
        try FileManager.default.removeItem(at: file)
    }

    private func sql(_ path: String, _ text: String) throws -> [String?] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, text, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw NSError(domain: String(cString: sqlite3_errmsg(db)), code: 1)
        }
        defer { sqlite3_finalize(statement) }
        var rows: [String?] = []
        while sqlite3_step(statement) == SQLITE_ROW { rows.append(sqlite3_column_text(statement, 0).map { String(cString: $0) }) }
        return rows
    }

    private func projects(_ ledger: Ledger, _ session: String) throws -> [String?] {
        try sql(ledger.path, "SELECT project_id FROM usage_fact WHERE child_session_id = '\(session)' ORDER BY project_id;")
    }

    private func state(_ ledger: Ledger, _ key: String) throws -> [String: Any]? {
        guard let value = try ledger.store.metadataValue(forKey: key) else { return nil }
        return try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any]
    }

    private func left(_ ledger: Ledger, _ key: String) throws -> [String: Int] {
        let totals = try XCTUnwrap(try state(ledger, key)?["totals"] as? [String: Any])
        return totals["rowsLeft"] as? [String: Int] ?? [:]
    }

    /// What a build with #176 saved when its walk finished: T3 Code's
    /// worktree records consulted from the start, session links never.
    private func writeFinishedRepair(_ ledger: Ledger) throws {
        let end = try sql(ledger.path, "SELECT coalesce(max(fact_id), 0) FROM usage_fact;").first!!
        try ledger.store.writeMetadata(key: CLILedgerProjectRepair.progressKey, value: """
            {"done":true,"end":\(end),"windowStart":\(end),"t3FromStart":true,\
            "totals":{"rowsMoved":0,"rowsLeft":{"noTranscript":1},"sessionsChecked":1,"bytesRead":0}}
            """)
    }

    @discardableResult
    private func repair(_ ledger: Ledger, _ resolver: UsageProjectResolver, rounds: Int = 6,
                        windowRows: Int64 = CLILedgerProjectRepair.defaultWindowRows) throws -> [CLILedgerProjectRepair.Outcome] {
        var outcomes: [CLILedgerProjectRepair.Outcome] = []
        for _ in 0..<rounds {
            let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                         installationID: installation, windowRows: windowRows, resolver: resolver)
            outcomes.append(outcome)
            if outcome.finished { break }
        }
        return outcomes
    }

    private let claudeID = "c1950000-0000-4000-8000-000000000001"
    private let codexID = "c1950000-0000-4000-8000-000000000002"

    // MARK: Moves

    /// The main case: a finished repair, rows with no transcript, an exact
    /// link (the Claude Code thread deleted in T3 Code) → both rows move.
    func testAFinishedRepairMovesRowsWithNoTranscriptByTheExactSessionLink() throws {
        let repo = try makeRepository("app-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-claude")])
        try codexRows(ledger, thread: codexID, cwd: worktree("wt-codex"))
        XCTAssertEqual(try projects(ledger, claudeID), [label("wt-claude")])
        XCTAssertEqual(try projects(ledger, codexID), [label("wt-codex")])
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-claude", project: "p-app", worktree: worktree("wt-claude"), deleted: true, checkpointIn: repo),
                              Thread(id: "t-codex", project: "p-app", worktree: worktree("wt-codex"), checkpointIn: repo)],
                    links: [Link(thread: "t-claude", driver: "claudeAgent", nativeID: claudeID),
                            Link(thread: "t-claude", driver: "claudeAgent", nativeID: claudeID),
                            Link(thread: "t-codex", driver: "codex", nativeID: codexID)])
        let (resolver, _) = resolver()
        let outcomes = try repair(ledger, resolver)
        XCTAssertEqual(outcomes.last?.finished, true)
        XCTAssertTrue(CLILedgerProjectRepair.isDone(store: ledger.store))
        XCTAssertEqual(try projects(ledger, claudeID), ["app-195"])
        XCTAssertEqual(try projects(ledger, codexID), ["app-195"])
    }

    /// Each case that must leave the row, with its counted reason.
    func testRowsStayUnlessTheWholeLinkHolds() throws {
        let repo = try makeRepository("app-195")
        let other = try makeRepository("other-195")
        let plain = work.appendingPathComponent("plain-checkout", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let ids = (1...9).map { String(format: "c1950000-0000-4000-8000-%012d", 100 + $0) }
        let cases: [(id: String, folder: String)] = [
            (ids[0], "wt-nolink"), (ids[1], "wt-twothreads"), (ids[2], "wt-twoprojects"), (ids[3], "wt-renamed"),
            (ids[4], "wt-gone"), (ids[5], "wt-plain"), (ids[6], "wt-weak"), (ids[7], "wt-othertool"), (ids[8], "wt-remote"),
        ]
        for item in cases { try claudeRows(ledger, session: item.id, cwds: [worktree(item.folder)]) }
        try writeFinishedRepair(ledger)
        try writeT3(
            projects: [("p-app", repo.path), ("p-other", other.path),
                       ("p-gone", work.appendingPathComponent("never-created").path), ("p-plain", plain.path)],
            threads: [Thread(id: "t-a", project: "p-app", worktree: worktree("wt-twothreads"), checkpointIn: repo),
                      Thread(id: "t-b", project: "p-app", worktree: worktree("wt-twothreads"), checkpointIn: repo),
                      Thread(id: "t-c", project: "p-app", worktree: worktree("wt-twoprojects"), checkpointIn: repo),
                      Thread(id: "t-d", project: "p-other", worktree: worktree("wt-twoprojects")),
                      Thread(id: "t-e", project: "p-app", worktree: worktree("wt-other-name"), checkpointIn: repo),
                      Thread(id: "t-f", project: "p-gone", worktree: worktree("wt-gone")),
                      Thread(id: "t-g", project: "p-plain", worktree: worktree("wt-plain")),
                      Thread(id: "t-h", project: "p-app", worktree: worktree("wt-weak"), checkpointIn: repo),
                      Thread(id: "t-i", project: "p-app", worktree: worktree("wt-othertool"), checkpointIn: repo),
                      Thread(id: "t-j", project: "p-app", worktree: worktree("wt-remote"), checkpointIn: repo)],
            links: [Link(thread: "t-a", driver: "claudeAgent", nativeID: ids[1]),
                    Link(thread: "t-b", driver: "claudeAgent", nativeID: ids[1]),
                    Link(thread: "t-c", driver: "claudeAgent", nativeID: ids[2]),
                    Link(thread: "t-e", driver: "claudeAgent", nativeID: ids[3]),
                    Link(thread: "t-f", driver: "claudeAgent", nativeID: ids[4]),
                    Link(thread: "t-g", driver: "claudeAgent", nativeID: ids[5]),
                    Link(thread: "t-h", driver: "claudeAgent", nativeID: ids[6], strength: "weak"),
                    // Codex's session with the very same id is not this Claude Code session.
                    Link(thread: "t-i", driver: "codex", nativeID: ids[7]),
                    // A provider thread a sub-agent node owns (not a session link).
                    Link(thread: "t-j", driver: "claudeAgent", nativeID: ids[8], owner: "node-elsewhere")])
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        for item in cases { XCTAssertEqual(try projects(ledger, item.id), [label(item.folder)], item.folder) }
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), [
            "noTranscript": 4, // no link, a weak link, another tool's id, an owned provider thread
            "t3ManyThreads": 1, "t3ReusedPath": 1, "t3OtherFolder": 1,
            "t3CheckoutGone": 2, // a checkout that is gone, and one outside Git
        ])
        XCTAssertTrue(CLILedgerProjectRepair.isDone(store: ledger.store))
    }

    /// One session with rows under two names: each is decided on its own.
    func testEachLabelOfASessionIsDecidedOnItsOwn() throws {
        let repo = try makeRepository("app-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-linked"), work.appendingPathComponent("elsewhere/side").path])
        XCTAssertEqual(try projects(ledger, claudeID), ["side", label("wt-linked")])
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-linked"), checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
        let (resolver, _) = resolver()
        try repair(ledger, resolver)
        XCTAssertEqual(try projects(ledger, claudeID), ["app-195", "side"])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3OtherFolder": 1])
    }

    /// Only the project label changes: every other column of every row,
    /// tokens, money and revisions included, is the same byte for byte.
    func testOnlyTheProjectLabelChanges() throws {
        let repo = try makeRepository("app-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-claude"), worktree("wt-claude")])
        try codexRows(ledger, thread: codexID, cwd: worktree("wt-codex"))
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-claude"), checkpointIn: repo),
                              Thread(id: "t-2", project: "p-app", worktree: worktree("wt-codex"), checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID),
                            Link(thread: "t-2", driver: "codex", nativeID: codexID)])
        let columns = try sql(ledger.path, "SELECT group_concat(name, ',') FROM pragma_table_info('usage_fact') WHERE name != 'project_id';").first!!
        let dump = "SELECT group_concat(quote_row, '|') FROM (SELECT \(columns.split(separator: ",").map { "quote(\($0))" }.joined(separator: " || ',' || ")) AS quote_row FROM usage_fact ORDER BY fact_id);"
        let before = try sql(ledger.path, dump)
        let (resolver, _) = resolver()
        try repair(ledger, resolver)
        XCTAssertEqual(try sql(ledger.path, "SELECT count(*) FROM usage_fact WHERE project_id = 'app-195';"), ["2"])
        XCTAssertEqual(try sql(ledger.path, "SELECT count(*) FROM usage_fact WHERE project_id != 'app-195';"), ["0"])
        XCTAssertEqual(try sql(ledger.path, dump), before)
        // Nothing from T3 Code's state but the repository name reaches the ledger.
        let text = try sql(ledger.path, "SELECT group_concat(key || '=' || value, '|') FROM ledger_metadata;").first!! +
            (try sql(ledger.path, "SELECT group_concat(project_id, '|') FROM usage_fact;").first!!)
        for secret in ["secret", "p-app", "t-1", "pt-", "/t3/worktrees", work.path] {
            XCTAssertFalse(text.contains(secret), secret)
        }
    }

    // MARK: Which walk does the work

    /// A repair this build starts consults the links in its own walk: the
    /// row moves there, and no further pass runs.
    func testAFreshRepairUsesTheLinksInItsOwnWalk() throws {
        let repo = try makeRepository("app-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-claude")])
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-claude"), checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
        let (resolver, t3) = resolver()
        let outcomes = try repair(ledger, resolver)
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes.last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), ["app-195"])
        XCTAssertNil(try state(ledger, CLILedgerProjectRepair.linksProgressKey), "no second pass")
        XCTAssertEqual(try state(ledger, CLILedgerProjectRepair.progressKey)?["linksFrom"] as? Int, 0)
        let totals = try XCTUnwrap(try state(ledger, CLILedgerProjectRepair.progressKey)?["totals"] as? [String: Any])
        XCTAssertEqual(totals["rowsMovedBySessionLink"] as? Int, 1)
        XCTAssertEqual(t3.sessionLinks.readCount, 1)
        XCTAssertTrue(CLILedgerProjectRepair.isDone(store: ledger.store))
    }

    /// A repair an earlier build left half way: this build finishes it with
    /// the links, and the extra pass covers only the rows it had already done.
    func testAHalfWayRepairPassesOnlyOverWhatItHadDone() throws {
        let repo = try makeRepository("app-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let early = "c1950000-0000-4000-8000-000000000301"
        let late = "c1950000-0000-4000-8000-000000000302"
        try claudeRows(ledger, session: early, cwds: [worktree("wt-early")])
        let middle = try sql(ledger.path, "SELECT max(fact_id) FROM usage_fact;").first!!
        try claudeRows(ledger, session: late, cwds: [worktree("wt-late")])
        let end = try sql(ledger.path, "SELECT max(fact_id) FROM usage_fact;").first!!
        // Saved by the earlier build after its first window.
        try ledger.store.writeMetadata(key: CLILedgerProjectRepair.progressKey, value: """
            {"done":false,"end":\(end),"windowStart":\(middle),"t3FromStart":true,\
            "totals":{"rowsMoved":0,"rowsLeft":{"noTranscript":1},"sessionsChecked":1,"bytesRead":0}}
            """)
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-early"), checkpointIn: repo),
                              Thread(id: "t-2", project: "p-app", worktree: worktree("wt-late"), checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: early),
                            Link(thread: "t-2", driver: "claudeAgent", nativeID: late)])
        let (resolver, _) = resolver()
        let outcomes = try repair(ledger, resolver, windowRows: 1)
        XCTAssertEqual(outcomes.last?.finished, true)
        XCTAssertEqual(try projects(ledger, early), ["app-195"])
        XCTAssertEqual(try projects(ledger, late), ["app-195"])
        XCTAssertEqual(try state(ledger, CLILedgerProjectRepair.progressKey)?["linksFrom"] as? Int, Int(middle))
        let first = try XCTUnwrap(try state(ledger, CLILedgerProjectRepair.progressKey)?["totals"] as? [String: Any])
        let pass = try XCTUnwrap(try state(ledger, CLILedgerProjectRepair.linksProgressKey))
        XCTAssertEqual(first["rowsMovedBySessionLink"] as? Int, 1, "the rest of the walk moved the late row")
        XCTAssertEqual(pass["end"] as? Int, Int(middle), "the pass stops where the walk began using the links")
        XCTAssertEqual((pass["totals"] as? [String: Any])?["sessionsChecked"] as? Int, 1, "the early session only")
    }

    /// A finished repair gets exactly one more pass, which reads only
    /// sessions with no transcript, records that it is done, and never runs again.
    func testAFinishedRepairGetsExactlyOneMorePass() throws {
        let repo = try makeRepository("app-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-claude")])
        // A session whose transcript is still there is not this pass's business.
        let kept = "c1950000-0000-4000-8000-000000000401"
        let folder = ledger.claude.appendingPathComponent("-project", isDirectory: true)
        try Data((line(["type": "assistant", "timestamp": "2026-12-01T11:00:00.000Z", "cwd": worktree("wt-kept"),
                        "requestId": "req-kept", "message": ["id": "msg-kept", "model": "claude-sonnet-4-5",
                        "usage": ["input_tokens": 1, "output_tokens": 1]]]) + "\n").utf8)
            .write(to: folder.appendingPathComponent("\(kept).jsonl"))
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_000_000)
        try writeFinishedRepair(ledger)
        XCTAssertFalse(CLILedgerProjectRepair.isDone(store: ledger.store))
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-claude"), checkpointIn: repo),
                              Thread(id: "t-2", project: "p-app", worktree: worktree("wt-kept"), checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID),
                            Link(thread: "t-2", driver: "claudeAgent", nativeID: kept)])
        var now: TimeInterval = 1_000
        let (resolver, t3) = resolver(clock: { now })
        let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                     installationID: installation, resolver: resolver)
        XCTAssertTrue(outcome.finished)
        XCTAssertEqual(outcome.rowsMoved, 1)
        XCTAssertEqual(outcome.sessionsChecked, 1)
        XCTAssertEqual(outcome.bytesRead, 0, "no transcript is read")
        XCTAssertEqual(try projects(ledger, claudeID), ["app-195"])
        XCTAssertEqual(try projects(ledger, kept), [label("wt-kept")], "its transcript decides, in the walks only")
        XCTAssertEqual(try state(ledger, CLILedgerProjectRepair.linksProgressKey)?["done"] as? Bool, true)
        XCTAssertTrue(CLILedgerProjectRepair.isDone(store: ledger.store))
        now += T3WorktreeProjects.refreshInterval * 2
        for _ in 0..<3 {
            let again = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                       installationID: installation, resolver: resolver)
            XCTAssertTrue(again.finished)
            XCTAssertEqual(again.sessionsChecked, 0)
            XCTAssertEqual(again.rowsMoved, 0)
        }
        XCTAssertEqual(t3.sessionLinks.readCount, 1, "never read again")
    }

    /// A cancelled round commits nothing; the next round does the work.
    func testACancelledRoundCommitsNothing() throws {
        let repo = try makeRepository("app-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-claude")])
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-claude"), checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
        let (resolver, _) = resolver()
        var calls = 0
        let cancelled = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                       installationID: installation, resolver: resolver,
                                                       isCancelled: { calls += 1; return calls > 1 })
        XCTAssertTrue(cancelled.cancelled)
        XCTAssertGreaterThan(calls, 1)
        XCTAssertEqual(try projects(ledger, claudeID), [label("wt-claude")])
        XCTAssertNil(try state(ledger, CLILedgerProjectRepair.linksProgressKey))
        let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                     installationID: installation, resolver: resolver)
        XCTAssertTrue(outcome.finished)
        XCTAssertEqual(try projects(ledger, claudeID), ["app-195"])
    }

    // MARK: T3 Code's database

    /// An unreadable database: the pass waits quietly, one read attempt per
    /// rest however many rounds, then moves the row once it can be read.
    func testAnUnreadableDatabaseWaitsThenThePassRuns() throws {
        let repo = try makeRepository("app-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-claude")])
        try writeFinishedRepair(ledger)
        try FileManager.default.createDirectory(at: t3Database.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a database, just bytes".utf8).write(to: t3Database)
        var now: TimeInterval = 5_000
        let (resolver, t3) = resolver(clock: { now })
        for _ in 0..<4 {
            let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                         installationID: installation, resolver: resolver)
            XCTAssertFalse(outcome.finished)
            XCTAssertEqual(outcome.rowsMoved, 0)
        }
        XCTAssertEqual(try projects(ledger, claudeID), [label("wt-claude")])
        XCTAssertEqual(t3.sessionLinks.readCount, 1)
        XCTAssertNil(try state(ledger, CLILedgerProjectRepair.linksProgressKey))
        XCTAssertFalse(CLILedgerProjectRepair.isDone(store: ledger.store))

        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-claude"), checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
        now += T3WorktreeProjects.refreshInterval
        let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                     installationID: installation, resolver: resolver)
        XCTAssertTrue(outcome.finished)
        XCTAssertEqual(try projects(ledger, claudeID), ["app-195"])
        XCTAssertEqual(t3.sessionLinks.readCount, 2)
    }

    /// Another T3 layout (the owner index is missing): not available, never scanned.
    func testAnotherLayoutIsNotAvailable() throws {
        let repo = try makeRepository("app-195")
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-claude"), checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)], ownerIndex: false)
        XCTAssertEqual(T3SessionLinks(home: root).snapshot().availability, .unreadable)
    }

    /// No T3 Code database: like the T3 Code walk, the pass does nothing more
    /// in this app start, tries again at the next, and gives up after three.
    func testAMissingDatabaseIsRetriedAtTheNextStartsThenGivenUp() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-claude")])
        try writeFinishedRepair(ledger)
        let (resolver, t3) = resolver()
        func start() throws -> CLILedgerProjectRepair.Outcome {
            CLILedgerProjectRepair.forgetAbsentChecks()
            return try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                  installationID: installation, resolver: resolver)
        }
        for count in 1...2 {
            XCTAssertTrue(try start().finished, "nothing more in this start")
            for _ in 0..<3 {
                let round = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                           installationID: installation, resolver: resolver)
                XCTAssertEqual(round.sessionsChecked, 0)
            }
            XCTAssertEqual(try state(ledger, CLILedgerProjectRepair.linksProgressKey)?["absentStarts"] as? Int, count, "once per start")
            XCTAssertFalse(CLILedgerProjectRepair.isDone(store: ledger.store))
        }
        _ = try start()
        XCTAssertEqual(try state(ledger, CLILedgerProjectRepair.linksProgressKey)?["done"] as? Bool, true)
        XCTAssertTrue(CLILedgerProjectRepair.isDone(store: ledger.store))
        XCTAssertEqual(try projects(ledger, claudeID), [label("wt-claude")])
        XCTAssertEqual(t3.sessionLinks.readCount, 0)
        XCTAssertEqual(t3.readCount, 0)
    }

    /// A database missing at one start and there at the next: the pass runs then.
    func testADatabaseThatAppearsAtTheNextStartIsStillUsed() throws {
        let repo = try makeRepository("app-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-claude")])
        try writeFinishedRepair(ledger)
        var now: TimeInterval = 100
        let (resolver, _) = resolver(clock: { now })
        CLILedgerProjectRepair.forgetAbsentChecks()
        _ = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(), installationID: installation, resolver: resolver)
        XCTAssertFalse(CLILedgerProjectRepair.isDone(store: ledger.store))
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-claude"), checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
        now += T3WorktreeProjects.refreshInterval
        CLILedgerProjectRepair.forgetAbsentChecks()
        let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(), installationID: installation, resolver: resolver)
        XCTAssertTrue(outcome.finished)
        XCTAssertEqual(try projects(ledger, claudeID), ["app-195"])
        XCTAssertTrue(CLILedgerProjectRepair.isDone(store: ledger.store))
    }

    // MARK: Sub-agents

    /// A sub-agent with no link of its own is decided by its parent's link,
    /// one level, same tool, every rule unchanged; an own link always decides.
    func testSubAgentRowsAreDecidedByTheirParentsLink() throws {
        let repo = try makeRepository("app-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        func parent(_ n: Int) -> String { String(format: "c1950000-0000-4000-8000-%012d", 500 + n) }
        // Claude Code sub-agents (agent ids) and Codex children (thread ids).
        let moves = "a195move"
        let renamed = "a195renamed"
        let twoThreads = "a195two"
        let ownFails = "a195own"
        let otherTool = "a195othertool"
        let codexChild = "c1950000-0000-4000-8000-000000000601"
        try claudeRows(ledger, session: moves, cwds: [worktree("wt-p1")], parent: parent(1))
        try claudeRows(ledger, session: renamed, cwds: [worktree("wt-p2")], parent: parent(2))
        try claudeRows(ledger, session: twoThreads, cwds: [worktree("wt-p3")], parent: parent(3))
        try claudeRows(ledger, session: ownFails, cwds: [worktree("wt-p4")], parent: parent(4))
        try claudeRows(ledger, session: otherTool, cwds: [worktree("wt-p5")], parent: parent(5))
        try codexRows(ledger, thread: codexChild, cwd: worktree("wt-p6"), parent: parent(6))
        XCTAssertEqual(try sql(ledger.path, "SELECT parent_session_id FROM usage_fact WHERE child_session_id = '\(codexChild)';"), [parent(6)])
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-p1"), checkpointIn: repo),
                              Thread(id: "t-2", project: "p-app", worktree: worktree("wt-p2-other"), checkpointIn: repo),
                              Thread(id: "t-3a", project: "p-app", worktree: worktree("wt-p3"), checkpointIn: repo),
                              Thread(id: "t-3b", project: "p-app", worktree: worktree("wt-p3"), checkpointIn: repo),
                              Thread(id: "t-4", project: "p-app", worktree: worktree("wt-p4"), checkpointIn: repo),
                              Thread(id: "t-4own", project: "p-app", worktree: worktree("wt-elsewhere"), checkpointIn: repo),
                              Thread(id: "t-5", project: "p-app", worktree: worktree("wt-p5"), checkpointIn: repo),
                              Thread(id: "t-6", project: "p-app", worktree: worktree("wt-p6"), checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: parent(1)),
                            Link(thread: "t-2", driver: "claudeAgent", nativeID: parent(2)),
                            Link(thread: "t-3a", driver: "claudeAgent", nativeID: parent(3)),
                            Link(thread: "t-3b", driver: "claudeAgent", nativeID: parent(3)),
                            // The parent would move it, but the session's own link fails a rule.
                            Link(thread: "t-4", driver: "claudeAgent", nativeID: parent(4)),
                            Link(thread: "t-4own", driver: "claudeAgent", nativeID: ownFails),
                            // Only Codex has a session with the parent's id.
                            Link(thread: "t-5", driver: "codex", nativeID: parent(5)),
                            Link(thread: "t-6", driver: "codex", nativeID: parent(6))])
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, moves), ["app-195"], "moved by the parent's link")
        XCTAssertEqual(try projects(ledger, codexChild), ["app-195"], "a Codex child moved by its parent's link")
        XCTAssertEqual(try projects(ledger, renamed), [label("wt-p2")], "the parent's worktree has another name")
        XCTAssertEqual(try projects(ledger, twoThreads), [label("wt-p3")], "the parent is linked to two threads")
        XCTAssertEqual(try projects(ledger, ownFails), [label("wt-p4")], "an own link decides, even when it fails")
        XCTAssertEqual(try projects(ledger, otherTool), [label("wt-p5")], "the parent's id belongs to another tool")
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey),
                       ["t3OtherFolder": 2, "t3ManyThreads": 1, "noTranscript": 1])
        let totals = try XCTUnwrap(try state(ledger, CLILedgerProjectRepair.linksProgressKey)?["totals"] as? [String: Any])
        XCTAssertEqual(totals["rowsMovedBySessionLink"] as? Int, 2)
    }

    /// One session's rows with two parents: each parent's rows on their own;
    /// rows with no parent and no own link stay.
    func testRowsWithDifferentParentsAreDecidedApart() throws {
        let repo = try makeRepository("app-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let first = "c1950000-0000-4000-8000-000000000701"
        let second = "c1950000-0000-4000-8000-000000000702"
        let agent = "a195shared"
        try claudeRows(ledger, session: agent, cwds: [worktree("wt-shared")], parent: first)
        // The same session's rows again under another parent, and with none.
        let columns = try sql(ledger.path, "SELECT group_concat(name, ',') FROM pragma_table_info('usage_fact') WHERE name != 'fact_id';").first!!
        for (parent, tag) in [("'\(second)'", "second-"), ("NULL", "none-")] {
            let copied = columns.replacingOccurrences(of: "parent_session_id", with: parent)
                .replacingOccurrences(of: "source_event_id", with: "'\(tag)' || source_event_id")
            _ = try sql(ledger.path, "INSERT INTO usage_fact (\(columns)) SELECT \(copied) FROM usage_fact WHERE child_session_id = '\(agent)' AND parent_session_id = '\(first)';")
        }
        XCTAssertEqual(try projects(ledger, agent), [label("wt-shared"), label("wt-shared"), label("wt-shared")])
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-shared"), checkpointIn: repo),
                              Thread(id: "t-2", project: "p-app", worktree: worktree("wt-not-shared"), checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: first),
                            Link(thread: "t-2", driver: "claudeAgent", nativeID: second)])
        let (resolver, _) = resolver()
        try repair(ledger, resolver)
        XCTAssertEqual(try sql(ledger.path, "SELECT coalesce(parent_session_id, '-') || '=' || project_id FROM usage_fact WHERE child_session_id = '\(agent)' ORDER BY 1;"),
                       ["-=\(label("wt-shared"))", "\(first)=app-195", "\(second)=\(label("wt-shared"))"])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["noTranscript": 1, "t3OtherFolder": 1])
    }

    /// The links are read through T3 Code's own indexes: the provider-thread
    /// owner index and each thread's primary key, never a table scan.
    func testTheLinkQueryUsesT3sIndexes() throws {
        let repo = try makeRepository("app-195")
        try writeT3(projects: [("p-app", repo.path)],
                    threads: (0..<30).map { Thread(id: "t-\($0)", project: "p-app", worktree: worktree("wt-\($0)"), checkpointIn: repo) },
                    links: (0..<30).map { Link(thread: "t-\($0)", driver: $0 % 2 == 0 ? "claudeAgent" : "codex",
                                               nativeID: String(format: "c1950000-0000-4000-8000-%012d", $0)) })
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(t3Database.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "ANALYZE", nil, nil, nil), SQLITE_OK)
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + T3SessionLinks.query, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var plan: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW { plan.append(String(cString: sqlite3_column_text(statement, 3))) }
        let text = plan.joined(separator: "\n")
        XCTAssertTrue(text.contains("SEARCH p USING INDEX orchestration_v2_projection_provider_threads_owner_idx"), text)
        XCTAssertTrue(text.contains("SEARCH t USING INDEX sqlite_autoindex_orchestration_v2_projection_threads_1"), text)
        XCTAssertFalse(plan.contains { $0.hasPrefix("SCAN") }, text)
        let snapshot = T3SessionLinks(home: root).snapshot()
        XCTAssertEqual(snapshot.availability, .read)
        XCTAssertEqual(snapshot.link(harness: "claudeCode", sessionID: String(format: "c1950000-0000-4000-8000-%012d", 0))?.worktree,
                       worktree("wt-0"))
        XCTAssertNil(snapshot.link(harness: "codexCLI", sessionID: String(format: "c1950000-0000-4000-8000-%012d", 0)))
        XCTAssertEqual(snapshot.link(harness: "codexCLI", sessionID: String(format: "c1950000-0000-4000-8000-%012d", 1))?.threads, 1)
    }

    // MARK: #195 review: the folder must be shown to be the repository's

    /// The project was pointed at another repository after the worktree was
    /// made: T3 Code's checkout no longer says where the folder belonged.
    func testAProjectPointedAtAnotherRepositoryLeavesTheRow() throws {
        let repo = try makeRepository("app-195")
        let other = try makeRepository("other-195")
        let leaf = fingerprinted(repo, branch: "feature/review")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree(leaf)])
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-app", other.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree(leaf), branch: "feature/review", checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), [leaf])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 1])
    }

    /// The same, the project now a subfolder named like the old repository
    /// inside another one: a folder name is not the repository's name.
    func testAProjectPointedAtASameNamedSubfolderOfAnotherRepositoryLeavesTheRow() throws {
        let other = try makeRepository("other-195")
        let subfolder = other.appendingPathComponent("app-195", isDirectory: true)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-claude")])
        try codexRows(ledger, thread: codexID, cwd: worktree("wt-codex"))
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-app", subfolder.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-claude"), branch: "wt-claude"),
                              Thread(id: "t-2", project: "p-app", worktree: worktree("wt-codex"), branch: "wt-codex")],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID),
                            Link(thread: "t-2", driver: "codex", nativeID: codexID)])
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), [label("wt-claude")])
        XCTAssertEqual(try projects(ledger, codexID), [label("wt-codex")])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 2])
    }

    /// #195 review 3, the link's sibling: a thread ran in `p/foo` (a worktree
    /// of repository B), then T3 Code moved it to `q/foo` (a worktree of A)
    /// and it ran there. T3 Code rewrote its scope for that run, so the scope
    /// names `q/foo`, but the session ran in `p/foo`. With plain names nothing
    /// shows where it ran: the row stays, and the checkpoint in A does not
    /// prove a plain-named folder either.
    func testAThreadMovedBetweenSameNamedPlainFoldersLeavesTheRow() throws {
        let a = try makeGitRepository(at: work.appendingPathComponent("repo-a", isDirectory: true))
        let b = try makeGitRepository(at: work.appendingPathComponent("repo-b", isDirectory: true))
        let first = work.appendingPathComponent("p/foo").path, second = work.appendingPathComponent("q/foo").path
        for folder in [first, second] {
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: folder).deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        }
        try git(["worktree", "add", "-q", "-b", "work-b", first], in: b)
        try checkpoint("t-1-scope-0", ordinal: 1, in: URL(fileURLWithPath: first))
        try git(["worktree", "add", "-q", "-b", "work-a", second], in: a)
        try checkpoint("t-1-scope-0", ordinal: 1, in: URL(fileURLWithPath: second))
        try checkpoint("t-1-scope-0", ordinal: 2, in: URL(fileURLWithPath: second))
        try git(["worktree", "remove", "--force", first], in: b)
        try git(["worktree", "remove", "--force", second], in: a)
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [first])
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-a", a.path)],
                    threads: [Thread(id: "t-1", project: "p-a", worktree: second, branch: "work-a",
                                     scopes: [Scope(run: "run-2", checkpoints: [Checkpoint(ordinal: 1, run: "run-1"),
                                                                                Checkpoint(ordinal: 2, run: "run-2")])])],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
        let (resolver, t3) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), ["foo"])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3FolderUnproven": 1])
        let snapshot = t3.snapshot()
        XCTAssertEqual(snapshot.record(forFolder: second)?.threads?.map { $0.root?.scope }, ["t-1-scope-0"])
        XCTAssertEqual(snapshot.record(forFolder: second)?.threads?.map { $0.root?.ordinal }, [2])
        XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: second, in: snapshot, durable: true), .notEstablished,
                       "the run's own checkpoint is in A, but the name is plain")
    }

    /// A checkout deleted after a live lookup kept its answer: the repair
    /// walks the disk when it decides, never the kept answer.
    func testACheckoutDeletedAfterALookupIsCheckedOnDisk() throws {
        let repo = try makeRepository("app-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-claude")])
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-claude"), checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
        let now: TimeInterval = 1_000
        let (resolver, t3) = resolver(clock: { now })
        // A live lookup (new usage from that folder) answers, and keeps it.
        XCTAssertEqual(resolver.projectID(forSessionDirectory: worktree("wt-claude")), "app-195")
        try FileManager.default.removeItem(at: repo)
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(t3.readCount, 1, "the same T3 read: only the kept answer is skipped")
        XCTAssertEqual(try projects(ledger, claudeID), [label("wt-claude")])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3CheckoutGone": 1])
    }

    /// A repair this build starts with no T3 Code database: the session links
    /// are looked at again at the next start, and used when T3 Code is there.
    func testAFreshRepairWithNoDatabaseLooksAgainAtTheNextStart() throws {
        let repo = try makeRepository("app-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-claude")])
        var now: TimeInterval = 100
        let (resolver, _) = resolver(clock: { now })
        CLILedgerProjectRepair.forgetAbsentChecks()
        for _ in 0..<4 {
            _ = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(), installationID: installation, resolver: resolver)
        }
        XCTAssertEqual(try state(ledger, CLILedgerProjectRepair.progressKey)?["done"] as? Bool, true)
        XCTAssertEqual(try state(ledger, CLILedgerProjectRepair.progressKey)?["linksMissed"] as? Bool, true)
        XCTAssertFalse(CLILedgerProjectRepair.isDone(store: ledger.store))
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-claude"), checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
        now += T3WorktreeProjects.refreshInterval
        CLILedgerProjectRepair.forgetAbsentChecks()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), ["app-195"])
        XCTAssertTrue(CLILedgerProjectRepair.isDone(store: ledger.store))
    }

    /// A machine that never has T3 Code: a fresh repair still finishes, and
    /// goes quiet after the usual three starts.
    func testAFreshRepairOnAMachineWithoutT3CodeFinishesAndGoesQuiet() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-claude")])
        let (resolver, t3) = resolver()
        for _ in 0..<3 {
            CLILedgerProjectRepair.forgetAbsentChecks()
            for _ in 0..<3 {
                _ = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                   installationID: installation, resolver: resolver)
            }
        }
        XCTAssertTrue(CLILedgerProjectRepair.isDone(store: ledger.store))
        XCTAssertEqual(try state(ledger, CLILedgerProjectRepair.linksProgressKey)?["absentStarts"] as? Int, 3)
        CLILedgerProjectRepair.forgetAbsentChecks()
        let quiet = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                   installationID: installation, resolver: resolver)
        XCTAssertTrue(quiet.finished)
        XCTAssertEqual(quiet.sessionsChecked, 0)
        XCTAssertEqual(try projects(ledger, claudeID), [label("wt-claude")])
        XCTAssertEqual(t3.sessionLinks.readCount, 0)
        XCTAssertEqual(t3.readCount, 0)
    }

    // MARK: #195 review 2: a folder name proves nothing; T3 Code's checkpoints do

    /// The reviewer's setting, with real Git: a T3 project at the tracked
    /// subfolder `component` of `monorepo`. T3 Code made a worktree for a
    /// session (under `worktrees/component`, as it names it), checkpointed
    /// it in the monorepo, and the worktree and its transcript are gone.
    private func monorepoSession(_ ledger: Ledger) throws -> (monorepo: URL, folder: String, branch: String) {
        let monorepo = try makeGitRepository(at: work.appendingPathComponent("monorepo", isDirectory: true))
        let branch = "t3code/review-195"
        let folder = worktree(fingerprinted(monorepo, branch: branch), under: "component")
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: folder).deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try git(["worktree", "add", "-q", "-b", branch, folder], in: monorepo)
        // T3 Code's refs of the thread's scope in that folder ("t-1-scope-0"):
        // its first run's baseline (0) and checkpoint (1).
        for ordinal in [0, 1] {
            try checkpoint("t-1-scope-0", ordinal: ordinal, in: URL(fileURLWithPath: folder))
        }
        try git(["worktree", "remove", "--force", folder], in: monorepo)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
        try claudeRows(ledger, session: claudeID, cwds: [folder])
        XCTAssertEqual(try projects(ledger, claudeID), [URL(fileURLWithPath: folder).lastPathComponent])
        try writeFinishedRepair(ledger)
        return (monorepo, folder, branch)
    }

    private func pointProject(at checkout: URL, _ session: (monorepo: URL, folder: String, branch: String)) throws {
        try writeT3(projects: [("p-component", checkout.path)],
                    threads: [Thread(id: "t-1", project: "p-component", worktree: session.folder, deleted: true,
                                     branch: session.branch)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
    }

    /// The reviewer's case: the monorepo moved, and the project recovered to
    /// an unrelated repository whose root is named `component`. The row stays.
    func testAProjectRecoveredToAnUnrelatedSameNamedRepositoryLeavesTheRow() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let session = try monorepoSession(ledger)
        let label = URL(fileURLWithPath: session.folder).lastPathComponent
        let moved = work.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: session.monorepo, to: moved.appendingPathComponent("monorepo"))
        let unrelated = work.appendingPathComponent("unrelated/component", isDirectory: true)
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
        try git(["init", "-q"], in: unrelated)
        try pointProject(at: unrelated, session)
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), [label])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 1])
    }

    /// Review 2, follow-up 1: the project recovered to the moved monorepo's
    /// `component`. Its checkpoint moved with it: the row moves to `monorepo`.
    func testAProjectRecoveredToTheMovedRepositoryMovesTheRow() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let session = try monorepoSession(ledger)
        let moved = work.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        let monorepo = moved.appendingPathComponent("monorepo", isDirectory: true)
        try FileManager.default.moveItem(at: session.monorepo, to: monorepo)
        try pointProject(at: monorepo.appendingPathComponent("component"), session)
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), ["monorepo"])
    }

    /// The control: the project unchanged at `monorepo/component`.
    func testAnUnchangedSubfolderProjectMovesTheRow() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let session = try monorepoSession(ledger)
        try pointProject(at: session.monorepo.appendingPathComponent("component"), session)
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), ["monorepo"])
    }

    /// T3 Code's checkpoint proves the folder, as a loose ref or packed
    /// (`git pack-refs --all`). A checkpoint of a scope in another folder does
    /// not count, and a folder whose parent is merely named like the
    /// repository, with no checkpoint, stays. (Folder names have T3 Code's
    /// fingerprint shape, not this repository's fingerprint.)
    func testACheckpointLooseOrPackedProvesTheFolderAndANameDoesNot() throws {
        let repo = try makeGitRepository(at: work.appendingPathComponent("app-git", isDirectory: true))
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let ids = (1...4).map { String(format: "c1950000-0000-4000-8000-%012d", 1000 + $0) }
        let folders = [worktree("wt-packed", under: "app-git"), worktree("wt-loose", under: "app-git"),
                       worktree("wt-elsewhere-0123456789abcdef", under: "app-git"), worktree("wt-nameonly", under: "app-git")]
        for (id, folder) in zip(ids, folders) { try claudeRows(ledger, session: id, cwds: [folder]) }
        try writeFinishedRepair(ledger)
        for ordinal in [0, 1] { try checkpoint("t-1-scope-0", ordinal: ordinal, in: repo) }
        try git(["pack-refs", "--all"], in: repo)
        for ordinal in [0, 7] { try checkpoint("t-2-scope-0", ordinal: ordinal, first: 7, in: repo) }
        // The third thread's only scope ran in another folder; that one is checkpointed.
        try checkpoint("t-3-scope-0", ordinal: 1, in: repo)
        let packed = try String(contentsOf: repo.appendingPathComponent(".git/packed-refs"), encoding: .utf8)
        XCTAssertTrue(packed.contains(checkpointRef("t-1-scope-0")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git/" + checkpointRef("t-1-scope-0")).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git/" + checkpointRef("t-2-scope-0", ordinal: 7)).path))
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: folders[0]),
                              Thread(id: "t-2", project: "p-app", worktree: folders[1],
                                     scopes: [Scope(run: "run-7", checkpoints: [Checkpoint(ordinal: 7, run: "run-7")])], runs: [7]),
                              Thread(id: "t-3", project: "p-app", worktree: folders[2],
                                     scopes: [Scope(cwd: worktree("wt-other", under: "app-git"))]),
                              Thread(id: "t-4", project: "p-app", worktree: folders[3])],
                    links: zip(["t-1", "t-2", "t-3", "t-4"], ids).map { Link(thread: $0, driver: "claudeAgent", nativeID: $1) })
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, ids[0]), ["app-git"], "a packed checkpoint")
        XCTAssertEqual(try projects(ledger, ids[1]), ["app-git"], "a loose checkpoint")
        XCTAssertEqual(try projects(ledger, ids[2]), ["wt-elsewhere-0123456789abcdef"], "a checkpoint of another folder")
        XCTAssertEqual(try projects(ledger, ids[3]), [label("wt-nameonly")], "a parent named like the repository")
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 2])
    }

    // MARK: #195 review 3: only the checkpoint of the scope's own run counts

    /// Review 3's setting, with real Git: thread `t-1` ran in a worktree of
    /// repository A, its runs 1 and 2. With `fromB`, its first run ran in
    /// checkout B instead (that run's baseline 0 and checkpoint 1 in B), then
    /// T3 Code moved it to the worktree, where run 2 wrote its baseline (1)
    /// and its checkpoint (2) into A. T3 Code rewrote the thread's one root
    /// scope for that run. The worktree and the transcript are gone.
    private func movedThreadSession(_ ledger: Ledger, fromB: Bool) throws -> (a: URL, b: URL, folder: String, branch: String) {
        let a = try makeGitRepository(at: work.appendingPathComponent("repo-a", isDirectory: true))
        let b = try makeGitRepository(at: work.appendingPathComponent("repo-b", isDirectory: true))
        if fromB {
            for ordinal in [0, 1] { try checkpoint("t-1-scope-0", ordinal: ordinal, in: b) }
        }
        let branch = "t3code/moved-195"
        let folder = worktree(fingerprinted(a, branch: branch), under: "repo-a")
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: folder).deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try git(["worktree", "add", "-q", "-b", branch, folder], in: a)
        for ordinal in fromB ? [1, 2] : [0, 1, 2] {
            try checkpoint("t-1-scope-0", ordinal: ordinal, in: URL(fileURLWithPath: folder))
        }
        try git(["worktree", "remove", "--force", folder], in: a)
        try claudeRows(ledger, session: claudeID, cwds: [folder])
        try writeFinishedRepair(ledger)
        return (a, b, folder, branch)
    }

    /// T3 Code's state after that: the project at `checkout`, the scope
    /// last written for run 2 in the worktree, both runs' checkpoints ready.
    private func pointMovedThread(at checkout: URL, _ session: (a: URL, b: URL, folder: String, branch: String)) throws {
        try writeT3(projects: [("p-1", checkout.path)],
                    threads: [Thread(id: "t-1", project: "p-1", worktree: session.folder, branch: session.branch,
                                     scopes: [Scope(run: "run-2", checkpoints: [Checkpoint(ordinal: 1, run: "run-1"),
                                                                                Checkpoint(ordinal: 2, run: "run-2")])])],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
    }

    /// The reviewer's case: the project recovered to B, which still holds
    /// the scope's older checkpoint. The row stays.
    func testAThreadMovedFromBToAWorktreeOfALeavesTheRowWhenTheProjectIsB() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let session = try movedThreadSession(ledger, fromB: true)
        try pointMovedThread(at: session.b, session)
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), [URL(fileURLWithPath: session.folder).lastPathComponent])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 1])
    }

    /// #195 review 4: the project at A does not move it either. A holds
    /// every run's ordinal, the first only as run 2's baseline: without the
    /// thread's start (0), which is in B, a thread that ran in two
    /// repositories proves neither.
    func testAThreadMovedFromBToAWorktreeOfALeavesTheRowWhenTheProjectIsA() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let session = try movedThreadSession(ledger, fromB: true)
        try pointMovedThread(at: session.a, session)
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), [URL(fileURLWithPath: session.folder).lastPathComponent])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 1])
    }

    /// The control: the thread ran only in the worktree of A. The project at
    /// A moves the row to A.
    func testAThreadThatRanOnlyInAWorktreeOfAMovesTheRow() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let session = try movedThreadSession(ledger, fromB: false)
        try pointMovedThread(at: session.a, session)
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), ["repo-a"])
    }

    /// The control with A moved elsewhere: its refs moved with it.
    func testAThreadThatRanOnlyInAWorktreeOfAMovesTheRowWhenAMoved() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let session = try movedThreadSession(ledger, fromB: false)
        let moved = work.appendingPathComponent("moved/repo-a", isDirectory: true)
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: session.a, to: moved)
        try pointMovedThread(at: moved, session)
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), ["repo-a"])
    }

    /// The baseline case: the thread moved on from a worktree of A to
    /// checkout B, so B holds A's last ordinal as the next run's baseline, and
    /// that run's checkpoint. T3 Code rewrote the scope for B's folder: nothing
    /// is proven for A's folder through B.
    func testABaselineInTheNextRepositoryProvesNothingForTheEarlierFolder() throws {
        let a = try makeGitRepository(at: work.appendingPathComponent("repo-a", isDirectory: true))
        let b = try makeGitRepository(at: work.appendingPathComponent("repo-b", isDirectory: true))
        let branch = "t3code/earlier-195"
        let folder = worktree(fingerprinted(a, branch: branch), under: "repo-a")
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: folder).deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try git(["worktree", "add", "-q", "-b", branch, folder], in: a)
        try checkpoint("t-1-scope-0", ordinal: 1, in: URL(fileURLWithPath: folder))
        try git(["worktree", "remove", "--force", folder], in: a)
        for ordinal in [1, 2] { try checkpoint("t-1-scope-0", ordinal: ordinal, in: b) }
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [folder])
        try writeFinishedRepair(ledger)
        // The thread's record still names A's folder; the scope is B's now.
        try writeT3(projects: [("p-1", b.path)],
                    threads: [Thread(id: "t-1", project: "p-1", worktree: folder, branch: "renamed/later",
                                     scopes: [Scope(cwd: b.path, run: "run-2",
                                                    checkpoints: [Checkpoint(ordinal: 1, run: "run-1"),
                                                                  Checkpoint(ordinal: 2, run: "run-2")])])],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
        let (resolver, t3) = resolver()
        XCTAssertEqual(t3.snapshot().record(forFolder: folder)?.threads?.map(\.root), [nil])
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), [URL(fileURLWithPath: folder).lastPathComponent])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 1])
    }

    /// The scope's own run has no ready checkpoint (none recorded, stale after
    /// a rollback, failed, another run's, a baseline), while the repository
    /// holds the scope's older ordinal and even that ordinal's ref: the rows
    /// stay. The control, with the run's ready checkpoint, moves.
    func testWithoutTheReadyCheckpointOfTheScopesOwnRunTheRowStays() throws {
        let repo = try makeRepository("app-195")
        let cases: [(name: String, latest: Checkpoint?)] = [
            ("wt-none", nil),
            ("wt-stale", Checkpoint(ordinal: 2, run: "run-2", status: "stale")),
            ("wt-failed", Checkpoint(ordinal: 2, run: "run-2", status: "error")),
            ("wt-other-run", Checkpoint(ordinal: 2, run: "run-9")),
            ("wt-baseline", Checkpoint(ordinal: 2, run: nil, baseline: true)),
            ("wt-app-ordinal", Checkpoint(ordinal: 2, run: "run-2", appRunOrdinal: 3)),
            ("wt-control", Checkpoint(ordinal: 2, run: "run-2")),
        ]
        let ids = cases.indices.map { String(format: "c1950000-0000-4000-8000-%012d", 1100 + $0) }
        let ledger = try openLedger()
        defer { ledger.store.close() }
        for (id, item) in zip(ids, cases) { try claudeRows(ledger, session: id, cwds: [worktree(item.name)]) }
        try writeFinishedRepair(ledger)
        var threads: [Thread] = []
        for (index, item) in cases.enumerated() {
            let thread = "t-\(index)"
            for ordinal in [0, 1, 2] { try writeCheckpoint(scope: "\(thread)-scope-0", ordinal: ordinal, in: repo) }
            threads.append(Thread(id: thread, project: "p-app", worktree: worktree(item.name),
                                  scopes: [Scope(run: "run-2", checkpoints: [Checkpoint(ordinal: 1, run: "run-1")]
                                                                            + (item.latest.map { [$0] } ?? []))]))
        }
        try writeT3(projects: [("p-app", repo.path)], threads: threads,
                    links: zip(threads, ids).map { Link(thread: $0.id, driver: "claudeAgent", nativeID: $1) })
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        for (id, item) in zip(ids, cases) {
            XCTAssertEqual(try projects(ledger, id), [item.name == "wt-control" ? "app-195" : label(item.name)], item.name)
        }
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": cases.count - 1])
    }

    /// A scope that is not a thread's root run scope proves nothing: a
    /// repository scope (`$.repositoryPath`, whose run id stays its first
    /// run's while its folder changes), another kind, one with no run.
    func testOnlyARootRunScopeCounts() throws {
        let repo = try makeRepository("app-195")
        let cases: [(name: String, scope: Scope)] = [
            ("wt-repository-path", Scope(repositoryPath: "/elsewhere/app-195")),
            ("wt-manual", Scope(kind: "manual")),
            ("wt-no-run", Scope(run: nil, checkpoints: [Checkpoint(ordinal: 1, run: nil)])),
            ("wt-control", Scope()),
        ]
        let ids = cases.indices.map { String(format: "c1950000-0000-4000-8000-%012d", 1200 + $0) }
        let ledger = try openLedger()
        defer { ledger.store.close() }
        for (id, item) in zip(ids, cases) { try claudeRows(ledger, session: id, cwds: [worktree(item.name)]) }
        try writeFinishedRepair(ledger)
        let threads = cases.enumerated().map { index, item in
            Thread(id: "t-\(index)", project: "p-app", worktree: worktree(item.name), scopes: [item.scope])
        }
        for thread in threads {
            for ordinal in [0, 1] { try writeCheckpoint(scope: "\(thread.id)-scope-0", ordinal: ordinal, in: repo) }
        }
        try writeT3(projects: [("p-app", repo.path)], threads: threads,
                    links: zip(threads, ids).map { Link(thread: $0.id, driver: "claudeAgent", nativeID: $1) })
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        for (id, item) in zip(ids, cases) {
            XCTAssertEqual(try projects(ledger, id), [item.name == "wt-control" ? "app-195" : label(item.name)], item.name)
        }
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": cases.count - 1])
    }

    // MARK: #195 review: what still moves

    /// A branch renamed after T3 Code made the folder: the fingerprint no
    /// longer matches a recorded branch, but T3 Code's checkpoint of the
    /// session in that folder is still in the repository.
    func testARenamedBranchStillMoves() throws {
        let repo = try makeRepository("app-195")
        let leaf = fingerprinted(repo, branch: "first-name")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree(leaf)])
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree(leaf), branch: "renamed/later", checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), ["app-195"])
    }

    /// A project that is a subfolder of its repository: T3 Code names the
    /// folder's parent after the subfolder; its checkpoints show the
    /// repository. #195 review 4: the folder's very fingerprint of this
    /// repository and branch, with no checkpoint, proves nothing.
    func testASubfolderProjectMovesByItsCheckpointsNotByTheFingerprint() throws {
        let repo = try makeRepository("app-195")
        let web = repo.appendingPathComponent("packages/web", isDirectory: true)
        try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
        let branch = "a-long-branch/name-cut-at-twenty-three-bytes"
        let leaf = fingerprinted(repo, branch: branch)
        let bare = fingerprinted(repo, branch: "fingerprint-only")
        XCTAssertTrue(leaf.hasPrefix("a-long-branch-name-cut-"), leaf)
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let fingerprintOnly = "c1950000-0000-4000-8000-000000000901"
        try claudeRows(ledger, session: claudeID, cwds: [worktree(leaf, under: "web")])
        try claudeRows(ledger, session: fingerprintOnly, cwds: [worktree(bare, under: "web")])
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-web", web.path)],
                    threads: [Thread(id: "t-1", project: "p-web", worktree: worktree(leaf, under: "web"), branch: branch,
                                     checkpointIn: repo),
                              Thread(id: "t-2", project: "p-web", worktree: worktree(bare, under: "web"), branch: "fingerprint-only")],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID),
                            Link(thread: "t-2", driver: "claudeAgent", nativeID: fingerprintOnly)])
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), ["app-195"])
        XCTAssertEqual(try projects(ledger, fingerprintOnly), [bare], "its fingerprint, no checkpoint")
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 1])
    }

    /// A project whose checkout is itself a linked Git worktree: its common
    /// dir is the main repository's, which holds the checkpoints. #195 review
    /// 4: a folder Git registers as a worktree, with no checkpoint, stays.
    func testACheckoutThatIsALinkedWorktreeMovesByItsCheckpointsNotByGitsList() throws {
        let repo = try makeRepository("app-195")
        let linked = work.appendingPathComponent("app-195-side", isDirectory: true)
        let admin = repo.appendingPathComponent(".git/worktrees/app-195-side", isDirectory: true)
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        try Data("gitdir: \(admin.path)\n".utf8).write(to: linked.appendingPathComponent(".git"))
        try Data("../..\n".utf8).write(to: admin.appendingPathComponent("commondir"))
        try Data("\(linked.path)/.git\n".utf8).write(to: admin.appendingPathComponent("gitdir"))
        // A folder T3 Code made from it, and one Git registers (no checkpoint).
        let leaf = fingerprinted(repo, branch: "side-work")
        let registered = worktree("wt-registered", under: "app-195-side")
        let registration = repo.appendingPathComponent(".git/worktrees/wt-registered", isDirectory: true)
        try FileManager.default.createDirectory(at: registration, withIntermediateDirectories: true)
        try Data("\(registered)/.git\n".utf8).write(to: registration.appendingPathComponent("gitdir"))
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree(leaf, under: "app-195-side")])
        try codexRows(ledger, thread: codexID, cwd: registered)
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-side", linked.path)],
                    threads: [Thread(id: "t-1", project: "p-side", worktree: worktree(leaf, under: "app-195-side"), branch: "side-work",
                                     checkpointIn: repo),
                              Thread(id: "t-2", project: "p-side", worktree: registered, branch: "other-branch")],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID),
                            Link(thread: "t-2", driver: "codex", nativeID: codexID)])
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), ["app-195"])
        XCTAssertEqual(try projects(ledger, codexID), [label("wt-registered")], "registered by Git, no checkpoint")
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 1])
    }

    /// `folder` seen in Git while it existed, as a linked worktree of
    /// `repo`: `resolver` keeps its saved record of that exact folder.
    private func recordWhileItExisted(_ folder: String, in repo: URL, _ resolver: UsageProjectResolver) throws {
        let url = URL(fileURLWithPath: folder)
        let entry = repo.appendingPathComponent(".git/worktrees/" + url.lastPathComponent)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: true)
        try Data("gitdir: \(entry.path)\n".utf8).write(to: url.appendingPathComponent(".git"))
        try Data("../..\n".utf8).write(to: entry.appendingPathComponent("commondir"))
        XCTAssertEqual(resolver.projectID(forWorkingDirectory: folder), repo.lastPathComponent)
        try FileManager.default.removeItem(at: url)
        XCTAssertEqual(resolver.recordedRepository(forFolder: folder), repo.lastPathComponent)
    }

    /// Review 4: visualizer's own saved record of the exact folder only
    /// vetoes. It is kept by path, and a repository put at the old
    /// checkout's path later gets the same folder, so T3 Code's proof for
    /// the session's own thread always decides: a record that agrees, or
    /// none, lets the row move; a record naming another repository leaves
    /// it; a record without T3 Code's proof moves nothing.
    func testTheSavedRecordOfTheFolderOnlyVetoes() throws {
        let repo = try makeRepository("app-195")
        let other = try makeRepository("other-195")
        let sessions = (1...4).map { String(format: "c1950000-0000-4000-8000-%012d", 1400 + $0) }
        let folders = ["wt-agrees", "wt-disagrees", "wt-unproven", "wt-unrecorded"].map { worktree($0) }
        let ledger = try openLedger()
        defer { ledger.store.close() }
        for (session, folder) in zip(sessions, folders) { try claudeRows(ledger, session: session, cwds: [folder]) }
        try writeFinishedRepair(ledger)
        let (resolver, _) = resolver()
        try recordWhileItExisted(folders[0], in: repo, resolver)
        try recordWhileItExisted(folders[1], in: other, resolver)
        try recordWhileItExisted(folders[2], in: repo, resolver)
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: folders[0], checkpointIn: repo),
                              Thread(id: "t-2", project: "p-app", worktree: folders[1], checkpointIn: repo),
                              Thread(id: "t-3", project: "p-app", worktree: folders[2]),
                              Thread(id: "t-4", project: "p-app", worktree: folders[3], checkpointIn: repo)],
                    links: zip(["t-1", "t-2", "t-3", "t-4"], sessions).map { Link(thread: $0, driver: "claudeAgent", nativeID: $1) })
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, sessions[0]), ["app-195"], "record agrees")
        XCTAssertEqual(try projects(ledger, sessions[1]), [label("wt-disagrees")], "record names another repository")
        XCTAssertEqual(try projects(ledger, sessions[2]), [label("wt-unproven")], "record without T3 Code's proof")
        XCTAssertEqual(try projects(ledger, sessions[3]), ["app-195"], "no record, T3 Code's proof")
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey),
                       ["t3RecordedElsewhere": 1, "t3RepositoryUnproven": 1])
    }

    /// A saved record alone moves nothing even when T3 Code's project now
    /// points elsewhere: T3 Code's proof is for that checkout, and it fails.
    func testASavedRecordWithoutT3ProofMovesNothing() throws {
        let repo = try makeRepository("app-195")
        let other = try makeRepository("other-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-claude")])
        try writeFinishedRepair(ledger)
        let (resolver, _) = resolver()
        try recordWhileItExisted(worktree("wt-claude"), in: repo, resolver)
        try writeT3(projects: [("p-app", other.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-claude"), checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), [label("wt-claude")])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 1])
    }

    /// #185 with #195: home is itself under Git, and an older build recorded
    /// home's repository for a plain folder and for a T3 Code worktree folder
    /// that had no `.git` left. Those records do not decide the repair: T3
    /// Code's evidence does, and without any the row stays.
    func testARecordInheritedFromATrackedHomeDoesNotDecide() throws {
        let repo = try makeRepository("app-195")
        let home = work.appendingPathComponent("homes/alex", isDirectory: true)
        let proven = home.appendingPathComponent("worktrees/" + label("wt-proven"))
        let unproven = home.appendingPathComponent("worktrees/" + label("wt-unproven"))
        let second = "c1950000-0000-4000-8000-000000000185"
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [proven.path])
        try claudeRows(ledger, session: second, cwds: [unproven.path])
        try writeFinishedRepair(ledger)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        // An older build's walk went on into home: a resolver with another home does the same.
        let older = UsageProjectResolver(homeDirectory: work, terminalHomes: [], temporaryRoots: [], skippedRoots: [],
                                         t3Worktrees: T3WorktreeProjects(home: work))
        for folder in [proven, unproven] {
            XCTAssertEqual(older.projectID(forWorkingDirectory: folder.path), "alex")
        }
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: proven.path, checkpointIn: repo),
                              Thread(id: "t-2", project: "p-app", worktree: unproven.path)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID),
                            Link(thread: "t-2", driver: "claudeAgent", nativeID: second)])
        let resolver = UsageProjectResolver(homeDirectory: home, terminalHomes: [], temporaryRoots: [], skippedRoots: [],
                                            t3Worktrees: T3WorktreeProjects(home: root))
        resolver.restoreRecordedRepositories(older.recordedRepositories)
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), ["app-195"])
        XCTAssertEqual(try projects(ledger, second), [label("wt-unproven")])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 1])
    }

    /// A T3 database without checkpoint scopes, their payload column, their
    /// thread index, the checkpoints, their scope and ordinal index, the runs
    /// or their thread and ordinal index: that evidence is missing, no failure
    /// and no scan. Nothing else proves a folder: a folder with this
    /// repository's fingerprint stays, like one with checkpoints.
    private func checkWithoutCheckpoints(_ layout: Scopes) throws {
        let repo = try makeRepository("app-195")
        let leaf = fingerprinted(repo, branch: "main-work")
        let other = "c1950000-0000-4000-8000-000000000990"
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree(leaf)])
        try claudeRows(ledger, session: other, cwds: [worktree("wt-checkpointed")])
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree(leaf), branch: "main-work", checkpointIn: repo),
                              Thread(id: "t-2", project: "p-app", worktree: worktree("wt-checkpointed"), checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID),
                            Link(thread: "t-2", driver: "claudeAgent", nativeID: other)], scopes: layout)
        let t3 = T3WorktreeProjects(home: root)
        XCTAssertEqual(t3.snapshot().availability, .read)
        XCTAssertNotNil(t3.snapshot().record(forFolder: worktree("wt-checkpointed")))
        XCTAssertNil(t3.snapshot().record(forFolder: worktree("wt-checkpointed"))?.threads)
        XCTAssertEqual(T3SessionLinks(home: root).snapshot().availability, .read)
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), [leaf])
        XCTAssertEqual(try projects(ledger, other), [label("wt-checkpointed")])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 2])
    }

    func testADatabaseWithoutTheCheckpointTableOnlyLacksThatEvidence() throws { try checkWithoutCheckpoints(.noTable) }
    func testADatabaseWithoutTheCheckpointColumnOnlyLacksThatEvidence() throws { try checkWithoutCheckpoints(.noColumn) }
    func testADatabaseWithoutTheCheckpointIndexOnlyLacksThatEvidence() throws { try checkWithoutCheckpoints(.noIndex) }
    func testADatabaseWithoutTheCheckpointsOnlyLacksThatEvidence() throws { try checkWithoutCheckpoints(.noCheckpoints) }
    func testADatabaseWithoutTheCheckpointOrdinalIndexOnlyLacksThatEvidence() throws { try checkWithoutCheckpoints(.noCheckpointIndex) }
    func testADatabaseWithoutTheRunsOnlyLacksThatEvidence() throws { try checkWithoutCheckpoints(.noRuns) }
    func testADatabaseWithoutTheRunOrdinalIndexOnlyLacksThatEvidence() throws { try checkWithoutCheckpoints(.noRunIndex) }

    // MARK: #195 review 4: only T3 Code's checkpoints in the repository prove a folder

    /// The review's setting, with real Git: the T3 project at the tracked
    /// subfolder `component` of `monorepo`, thread `t-1` ran once in a
    /// worktree T3 Code made (`monorepoSession`). The worktree was removed,
    /// the monorepo archived under another name, and another repository
    /// cloned at its old path: the same Git folder path, so T3 Code's
    /// fingerprint of the thread's branch names the very same folder.
    private func replacedCheckout(_ ledger: Ledger) throws -> (session: (monorepo: URL, folder: String, branch: String), archived: URL) {
        let session = try monorepoSession(ledger)
        let archived = work.appendingPathComponent("archive/monorepo-old", isDirectory: true)
        try FileManager.default.createDirectory(at: archived.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: session.monorepo, to: archived)
        let source = work.appendingPathComponent("other-source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("other\n".utf8).write(to: source.appendingPathComponent("README"))
        try git(["init", "-q"], in: source)
        try git(["add", "."], in: source)
        try git(["commit", "-q", "-m", "other"], in: source)
        try git(["clone", "-q", source.path, session.monorepo.path], in: work)
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.monorepo.appendingPathComponent("component").path))
        XCTAssertEqual(fingerprinted(session.monorepo, branch: session.branch), URL(fileURLWithPath: session.folder).lastPathComponent,
                       "the replacement's fingerprint of that branch is the same folder")
        return (session, archived)
    }

    /// The review's case: the project pointed at the replacement (T3 Code's
    /// "Change project folder"). It holds none of the thread's refs: the row
    /// stays, and the live lookup names nothing either.
    func testACheckoutReplacedByAnotherRepositoryAtItsPathLeavesTheRow() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let (session, _) = try replacedCheckout(ledger)
        try pointProject(at: session.monorepo, session)
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), [URL(fileURLWithPath: session.folder).lastPathComponent])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 1])
        let (live, _) = self.resolver()
        XCTAssertNil(live.projectID(forSessionDirectory: session.folder), "nor does new usage from that folder")
    }

    /// The same, after T3 Code made the same branch, and so the very same
    /// folder, in the replacement for a new thread `t-2`, which ran there
    /// (Git there registered the folder). The new thread's checkpoints do not
    /// vouch for the old thread's usage: the folder is not proven, and both
    /// rows stay.
    func testANewThreadInTheReplacementDoesNotVouchForTheOldThread() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let (session, _) = try replacedCheckout(ledger)
        let second = "c1950000-0000-4000-8000-000000001301"
        try git(["worktree", "add", "-q", "-b", session.branch, session.folder], in: session.monorepo)
        for ordinal in [0, 1] {
            try checkpoint("t-2-scope-0", ordinal: ordinal, in: URL(fileURLWithPath: session.folder))
        }
        XCTAssertTrue(try git(["worktree", "list", "--porcelain"], in: session.monorepo).contains(session.folder))
        try claudeRows(ledger, session: second, cwds: [session.folder])
        try FileManager.default.removeItem(atPath: session.folder)
        try writeT3(projects: [("p-component", session.monorepo.path)],
                    threads: [Thread(id: "t-1", project: "p-component", worktree: session.folder, deleted: true, branch: session.branch),
                              Thread(id: "t-2", project: "p-component", worktree: session.folder, branch: session.branch)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID),
                            Link(thread: "t-2", driver: "claudeAgent", nativeID: second)])
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        let leaf = URL(fileURLWithPath: session.folder).lastPathComponent
        XCTAssertEqual(try projects(ledger, claudeID), [leaf])
        XCTAssertEqual(try projects(ledger, second), [leaf])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 2])
    }

    /// The review's case once visualizer already recorded the replacement
    /// under the old folder's path: T3 Code made the same folder in the
    /// replacement for a new thread, visualizer saw it there while it
    /// existed, and T3 Code's storage cleanup later deleted that thread with
    /// its refs. The record names the replacement; the old thread's refs are
    /// not there, so nothing proves the folder and the row stays.
    func testTheReplacementAlreadyRecordedUnderTheOldFolderLeavesTheRow() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let (session, _) = try replacedCheckout(ledger)
        try git(["worktree", "add", "-q", "-b", session.branch, session.folder], in: session.monorepo)
        let (resolver, _) = resolver()
        XCTAssertEqual(resolver.projectID(forWorkingDirectory: session.folder), session.monorepo.lastPathComponent)
        try git(["worktree", "remove", "--force", session.folder], in: session.monorepo)
        XCTAssertEqual(resolver.recordedRepository(forFolder: session.folder), session.monorepo.lastPathComponent)
        try pointProject(at: session.monorepo, session)
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), [URL(fileURLWithPath: session.folder).lastPathComponent])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 1])
    }

    /// The same thread continued in the replacement, in the same folder: its
    /// second run wrote its baseline (1) and its checkpoint (2) there. The
    /// replacement then holds every run's ordinal, but not the thread's start
    /// (0): it does not carry the first run along. The archived original
    /// lacks the second run: pointed there, the row stays too.
    func testTheSameThreadContinuedInTheReplacementLeavesTheRow() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let (session, archived) = try replacedCheckout(ledger)
        try git(["worktree", "add", "-q", "-b", session.branch, session.folder], in: session.monorepo)
        for ordinal in [1, 2] {
            try checkpoint("t-1-scope-0", ordinal: ordinal, in: URL(fileURLWithPath: session.folder))
        }
        try git(["worktree", "remove", "--force", session.folder], in: session.monorepo)
        for checkout in [session.monorepo, archived.appendingPathComponent("component")] {
            try writeT3(projects: [("p-component", checkout.path)],
                        threads: [Thread(id: "t-1", project: "p-component", worktree: session.folder, branch: session.branch,
                                         scopes: [Scope(run: "run-2", checkpoints: [Checkpoint(ordinal: 1, run: "run-1"),
                                                                                    Checkpoint(ordinal: 2, run: "run-2")])])],
                        links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
            let (resolver, t3) = resolver()
            XCTAssertEqual(t3.snapshot().record(forFolder: session.folder)?.threads?.first?.runs.map(\.ordinal), [1, 2])
            XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: session.folder, in: t3.snapshot(), durable: true),
                           .notEstablished, checkout.path)
        }
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), [URL(fileURLWithPath: session.folder).lastPathComponent])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 1])
    }

    /// The archived original at its new location still recovers: its refs
    /// moved with it.
    func testTheArchivedOriginalStillRecovers() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let (session, archived) = try replacedCheckout(ledger)
        try pointProject(at: archived.appendingPathComponent("component"), session)
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), ["monorepo-old"])
    }

    /// The shape of T3 Code's fingerprint, with its numbered form (`-2`,
    /// `-3`, ... when the folder was taken). The shape alone proves nothing.
    func testTheFingerprintShapeTakesTheNumberedForm() {
        for leaf in ["main-0123456789abcdef", "main-0123456789abcdef-2", "main-0123456789abcdef-10",
                     "a-0123456789abcdef-123456789"] {
            XCTAssertTrue(T3WorktreeEvidence.hasFingerprintShape(leaf), leaf)
        }
        for leaf in ["main", "wt-plain-2", "main-0123456789abcdef-1", "main-0123456789abcdef-0", "main-0123456789abcdef-02",
                     "main-0123456789abcdef-1234567890", "main-0123456789ABCDEF", "main-0123456789abcde-2",
                     "-0123456789abcdef-2", "0123456789abcdef-2", "main-0123456789abcdef-2-3", "main-0123456789abcdef-"] {
            XCTAssertFalse(T3WorktreeEvidence.hasFingerprintShape(leaf), leaf)
        }
    }

    /// A numbered folder (T3 Code found its folder taken) recovers by its
    /// checkpoints; a plain numbered name does not.
    func testANumberedFolderRecovers() throws {
        let repo = try makeRepository("app-195")
        let numbered = plainWorktree(label("wt-numbered") + "-2")
        let plain = plainWorktree("wt-numbered-2")
        let other = "c1950000-0000-4000-8000-000000001401"
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [numbered])
        try claudeRows(ledger, session: other, cwds: [plain])
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: numbered, checkpointIn: repo),
                              Thread(id: "t-2", project: "p-app", worktree: plain, checkpointIn: repo)],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID),
                            Link(thread: "t-2", driver: "claudeAgent", nativeID: other)])
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), ["app-195"])
        XCTAssertEqual(try projects(ledger, other), ["wt-numbered-2"])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3FolderUnproven": 1])
    }

    /// Two threads in one folder: every one with a run must hold all its
    /// refs. One missing a ref (none at all, or one run's) leaves the folder
    /// unproven, even for the thread that holds them all.
    func testTwoThreadsInOneFolderWhereOneLacksARefLeaveTheRow() throws {
        let repo = try makeRepository("app-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let ids = (1...2).map { String(format: "c1950000-0000-4000-8000-%012d", 1500 + $0) }
        try claudeRows(ledger, session: ids[0], cwds: [worktree("wt-none")])
        try claudeRows(ledger, session: ids[1], cwds: [worktree("wt-gap")])
        try writeFinishedRepair(ledger)
        for ordinal in [0, 1, 3] { try writeCheckpoint(scope: "t-4-scope-0", ordinal: ordinal, in: repo) }
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-none"), checkpointIn: repo),
                              Thread(id: "t-2", project: "p-app", worktree: worktree("wt-none")),
                              Thread(id: "t-3", project: "p-app", worktree: worktree("wt-gap"), checkpointIn: repo),
                              Thread(id: "t-4", project: "p-app", worktree: worktree("wt-gap"),
                                     scopes: [Scope(run: "run-3", checkpoints: [Checkpoint(ordinal: 3, run: "run-3")])])],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: ids[0]),
                            Link(thread: "t-3", driver: "claudeAgent", nativeID: ids[1])])
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, ids[0]), [label("wt-none")], "the other thread has no ref")
        XCTAssertEqual(try projects(ledger, ids[1]), [label("wt-gap")], "the other thread lacks one run's ref")
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 2])
    }

    /// A thread with no run is left out: the folder is proven by the thread
    /// that ran. But a session linked to the thread with no run is not
    /// shown to have run there: its row stays.
    func testAThreadWithoutRunsIsLeftOutButIsNotProvenItself() throws {
        let repo = try makeRepository("app-195")
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let idle = "c1950000-0000-4000-8000-000000001601"
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-shared")])
        try claudeRows(ledger, session: idle, cwds: [worktree("wt-shared")])
        try writeFinishedRepair(ledger)
        try writeT3(projects: [("p-app", repo.path)],
                    threads: [Thread(id: "t-1", project: "p-app", worktree: worktree("wt-shared"), checkpointIn: repo),
                              Thread(id: "t-2", project: "p-app", worktree: worktree("wt-shared"), scopes: [], runs: [])],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID),
                            Link(thread: "t-2", driver: "claudeAgent", nativeID: idle)])
        let (resolver, t3) = resolver()
        XCTAssertEqual(t3.snapshot().record(forFolder: worktree("wt-shared"))?.threads?.map { $0.runs.map(\.ordinal) }, [[1], []])
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), ["app-195"])
        XCTAssertEqual(try projects(ledger, idle), [label("wt-shared")])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3FolderUnproven": 1])
    }

    /// A packed-refs file listing these refs, as `git pack-refs` writes it.
    /// `packed-refs` naming each ref's commit.
    private func writePackedRefs(_ refs: [(ref: String, commit: String)], in repository: URL) throws {
        let lines = ["# pack-refs with: peeled fully-peeled sorted "]
            + refs.sorted { $0.ref < $1.ref }.map { $0.commit + " " + $0.ref }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: repository.appendingPathComponent(".git/packed-refs"))
    }

    /// A commit object of the empty tree with committer time `time`, written
    /// loose as Git writes one (zlib, here in stored blocks), without a Git
    /// process (thousands of refs); its SHA-1 id.
    private func looseCommit(at time: Int64, in repository: URL) throws -> String {
        let body = "tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904\nauthor t <t@example.invalid> \(time) +0000\n"
            + "committer t <t@example.invalid> \(time) +0000\n\ncheckpoint\n"
        let object = Data("commit \(body.utf8.count)\u{0}".utf8) + Data(body.utf8)
        let id = Insecure.SHA1.hash(data: object).map { String(format: "%02x", $0) }.joined()
        let file = repository.appendingPathComponent(".git/objects/\(id.prefix(2))/\(id.dropFirst(2))")
        if FileManager.default.fileExists(atPath: file.path) { return id }
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in object { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
        var stream = Data([0x78, 0x01, 0x01, UInt8(object.count & 0xff), UInt8(object.count >> 8),
                           UInt8(~object.count & 0xff), UInt8((~object.count >> 8) & 0xff)])
        stream += object
        let adler = b << 16 | a
        stream += Data([UInt8(adler >> 24), UInt8((adler >> 16) & 0xff), UInt8((adler >> 8) & 0xff), UInt8(adler & 0xff)])
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try stream.write(to: file)
        return id
    }

    /// Over a cap is not proven, never "the rest is fine": more runs in one
    /// thread than `T3WorktreeProjects.maximumRuns`, more threads in one
    /// folder than `T3WorktreeEvidence.maximumThreads`, more refs to look for
    /// than `T3WorktreeEvidence.maximumRefs`, each with every ref there. At
    /// the run cap itself, it is proven.
    func testOverACapIsNotProven() throws {
        let repo = try makeRepository("app-195")
        let runCap = T3WorktreeProjects.maximumRuns
        let perThread = T3WorktreeEvidence.maximumRefs / 5 + 1
        var threads: [Thread] = []
        var refs: [(ref: String, commit: String)] = []
        var commits: [Int: String] = [:]
        func add(_ id: String, folder: String, runs: Int) throws {
            threads.append(Thread(id: id, project: "p-app", worktree: worktree(folder),
                                  scopes: [Scope(run: "run-\(runs)", checkpoints: (1...runs).map { Checkpoint(ordinal: $0, run: "run-\($0)") })]))
            for ordinal in 0...runs {
                if commits[ordinal] == nil { commits[ordinal] = try looseCommit(at: checkpointTime(ordinal), in: repo) }
                refs.append((checkpointRef("\(id)-scope-0", ordinal: ordinal), commits[ordinal]!))
            }
        }
        try add("t-at-cap", folder: "wt-at-cap", runs: runCap)
        try add("t-over-cap", folder: "wt-over-cap", runs: runCap + 1)
        for index in 0...T3WorktreeEvidence.maximumThreads { try add("t-many-\(index)", folder: "wt-many", runs: 1) }
        for index in 0..<5 { try add("t-refs-\(index)", folder: "wt-refs", runs: perThread) }
        try writePackedRefs(refs, in: repo)
        try writeT3(projects: [("p-app", repo.path)], threads: threads, links: [])
        let (resolver, t3) = resolver()
        let snapshot = t3.snapshot()
        XCTAssertEqual(snapshot.record(forFolder: worktree("wt-over-cap"))?.threads?.first?.overCap, true)
        XCTAssertEqual(snapshot.record(forFolder: worktree("wt-many"))?.threads?.count, T3WorktreeEvidence.maximumThreads + 1)
        XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: worktree("wt-at-cap"), in: snapshot, durable: true), .repository("app-195"))
        for folder in ["wt-over-cap", "wt-many", "wt-refs"] {
            XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: worktree(folder), in: snapshot, durable: true), .notEstablished, folder)
        }
    }

    // MARK: #195 review 5: each ref written when its own run was captured

    /// A fresh repository named `app-195` (in a folder of its own).
    private func freshRepository() throws -> URL {
        let repo = work.appendingPathComponent("scene-\(UUID().uuidString.prefix(8))/app-195", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q"], in: repo)
        return repo
    }

    /// T3 Code's answer for thread `t-1` alone in the gone folder `wt-timed`,
    /// its project's checkout being `repo`.
    private func answer(_ thread: Thread, in repo: URL) throws -> UsageProjectResolver.T3WorktreeAnswer {
        var thread = thread
        thread.id = "t-1"
        thread.project = "p-app"
        thread.worktree = worktree("wt-timed")
        try writeT3(projects: [("p-app", repo.path)], threads: [thread], links: [])
        let (resolver, t3) = resolver()
        return resolver.t3WorktreeAnswer(forGoneDirectory: worktree("wt-timed"), in: t3.snapshot(), durable: true, thread: "t-1")
    }

    /// Thread `t-1` with runs 1 to `runs`, each one's own checkpoint ready.
    private func timedThread(runs: Int, requested: [Int: Int64] = [:], captured: [Int: Int64] = [:],
                             checkpointIn repo: URL? = nil, refTimes: [Int: Int64?] = [:]) -> Thread {
        Thread(id: "t-1", project: "p-app", worktree: nil,
               scopes: [Scope(run: "run-\(runs)", checkpoints: (1...runs).map {
                   Checkpoint(ordinal: $0, run: "run-\($0)", capturedAt: captured[$0])
               })],
               checkpointIn: repo, runs: Array(1...runs), requested: requested, refTimes: refTimes)
    }

    /// Review 5: a thread ran in A, then in B, then in A again, all in
    /// folders of the same name. T3 Code's real order: run 3 is requested,
    /// and while it is starting (before its `startedAt`) it writes the
    /// missing ref 2 into A as its baseline, then is captured. A then holds
    /// a ref of every run and of 0, but ref 2 was written after run 3 was
    /// requested: it is a baseline, not run 2's own checkpoint, and the row
    /// stays. The same without the return to A, and B, are not proven
    /// either; the thread that ran only in A is.
    func testARunInAnotherRepositoryBetweenTwoRunsHereLeavesTheRow() throws {
        let a = try makeGitRepository(at: work.appendingPathComponent("a/app-195", isDirectory: true))
        let b = try makeGitRepository(at: work.appendingPathComponent("b/app-195", isDirectory: true))
        let scope = "t-1-scope-0"
        // Run 1 in A: its baseline (0) as it starts, its checkpoint (1).
        try checkpoint(scope, ordinal: 0, in: a)
        try checkpoint(scope, ordinal: 1, in: a)
        // Run 2 in B: the previous ordinal as its baseline there, then its checkpoint.
        try checkpoint(scope, ordinal: 1, at: requestedAt(2) + 5, in: b)
        try checkpoint(scope, ordinal: 2, in: b)
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try claudeRows(ledger, session: claudeID, cwds: [worktree("wt-timed")])
        try writeFinishedRepair(ledger)
        XCTAssertEqual(try answer(timedThread(runs: 2), in: a), .notEstablished, "A to B: A lacks run 2")
        // Run 3 back in A: the baseline 2, after run 3 was requested and
        // before it started (startedAt would be 20 s after the request).
        try checkpoint(scope, ordinal: 2, at: requestedAt(3) + 5, in: a)
        try checkpoint(scope, ordinal: 3, in: a)
        XCTAssertEqual(try answer(timedThread(runs: 3), in: a), .notEstablished, "ref 2 in A is run 3's baseline")
        XCTAssertEqual(try answer(timedThread(runs: 3), in: b), .notEstablished, "B lacks runs 1 and 3")
        // The same order with every run in A: proven.
        let only = try freshRepository()
        XCTAssertEqual(try answer(timedThread(runs: 3, checkpointIn: only), in: only), .repository("app-195"))
        // End to end: the session's row stays.
        try writeT3(projects: [("p-app", a.path)],
                    threads: [{ var thread = timedThread(runs: 3); thread.worktree = worktree("wt-timed"); return thread }()],
                    links: [Link(thread: "t-1", driver: "claudeAgent", nativeID: claudeID)])
        let (resolver, _) = resolver()
        XCTAssertEqual(try repair(ledger, resolver).last?.finished, true)
        XCTAssertEqual(try projects(ledger, claudeID), [label("wt-timed")])
        XCTAssertEqual(try left(ledger, CLILedgerProjectRepair.linksProgressKey), ["t3RepositoryUnproven": 1])
    }

    /// A run without its own ready checkpoint (a baseline T3 Code
    /// materialized at its ordinal, a stale one, or none at all) is not
    /// proven, even with every ref present at a fitting time.
    func testARunWithoutItsOwnReadyCheckpointIsNotProven() throws {
        let repo = try freshRepository()
        XCTAssertEqual(try answer(timedThread(runs: 3, checkpointIn: repo), in: repo), .repository("app-195"))
        let own = (1...3).map { Checkpoint(ordinal: $0, run: "run-\($0)") }
        let variants: [(String, Checkpoint?)] = [
            ("a materialized baseline", Checkpoint(ordinal: 2, run: nil, baseline: true)),
            ("a baseline of another run", Checkpoint(ordinal: 2, run: "run-3", baseline: true)),
            ("another run's checkpoint", Checkpoint(ordinal: 2, run: "run-3")),
            ("a stale checkpoint", Checkpoint(ordinal: 2, run: "run-2", status: "stale")),
            ("none", nil),
        ]
        for (name, second) in variants {
            var thread = timedThread(runs: 3, checkpointIn: try freshRepository())
            thread.scopes = [Scope(run: "run-3", checkpoints: [own[0]] + (second.map { [$0] } ?? []) + [own[2]])]
            let repo = thread.checkpointIn!
            XCTAssertEqual(try answer(thread, in: repo), .notEstablished, name)
        }
    }

    /// Ref 0 is the first run's baseline: committed between that run's
    /// request and its capture (both included), in whole seconds.
    func testRefZeroIsWrittenBetweenTheFirstRunsRequestAndCapture() throws {
        for (time, proven) in [(requestedAt(1) - 1, false), (requestedAt(1), true), (capturedAt(1), true), (capturedAt(1) + 1, false)] {
            let repo = try freshRepository()
            XCTAssertEqual(try answer(timedThread(runs: 2, checkpointIn: repo, refTimes: [0: time]), in: repo),
                           proven ? .repository("app-195") : .notEstablished, "ref 0 at \(time - requestedAt(1)) s")
        }
        // A capture 900 ms into its second: the ref may be committed in that second.
        let repo = try freshRepository()
        XCTAssertEqual(try answer(timedThread(runs: 1, captured: [1: capturedAt(1) * 1000 + 900], checkpointIn: repo,
                                              refTimes: [0: capturedAt(1)]), in: repo), .repository("app-195"))
    }

    /// The last run's ref needs only to be committed at or after its
    /// capture (nothing writes it later as a baseline); every other run's
    /// before the next run's request.
    func testTheLastRunNeedsOnlyItsCaptureAndTheOthersAreBeforeTheNextRequest() throws {
        let cases: [(String, [Int: Int64?], Bool)] = [
            ("the last ref a day later", [3: capturedAt(3) + 86_400], true),
            ("the last ref a second before its capture", [3: capturedAt(3) - 1], false),
            ("a middle ref a second before its capture", [2: capturedAt(2) - 1], false),
            ("a middle ref a second before the next request", [2: requestedAt(3) - 1], true),
            ("a middle ref at the next request", [2: requestedAt(3)], false),
            ("a middle ref missing", [2: nil], false),
            ("the last ref missing", [3: nil], false),
            ("ref 0 missing", [0: nil], false),
        ]
        for (name, times, proven) in cases {
            let repo = try freshRepository()
            XCTAssertEqual(try answer(timedThread(runs: 3, checkpointIn: repo, refTimes: times), in: repo),
                           proven ? .repository("app-195") : .notEstablished, name)
        }
    }

    /// The one-second allowance: a ref committed in the second after its
    /// capture counts only when the next run was requested before that
    /// capture (queued: the folder could not change meanwhile). Two seconds
    /// later is refused, and so is a next run requested after the capture,
    /// even in the same second as the commit. (Accepted as theoretical: a
    /// queued run, the folder removed, the project pointed at another
    /// checkout and the folder recreated from it, all within that second.)
    func testTheOneSecondAllowanceIsOnlyForAQueuedNextRun() throws {
        let c = capturedAt(1)
        let queued = (c - 30) * 1000   // run 2 requested while run 1 ran
        let cases: [(String, [Int: Int64], Int64, Bool)] = [
            ("queued, committed in the capture's second", [2: queued], c, true),
            ("queued, committed one second later", [2: queued], c + 1, true),
            ("queued, committed two seconds later", [2: queued], c + 2, false),
            ("requested 500 ms after the capture, committed in that second", [2: c * 1000 + 500], c, false),
            ("requested in the next second, committed in the capture's second", [2: (c + 1) * 1000], c, true),
            ("requested in the next second, committed then", [2: (c + 1) * 1000], c + 1, false),
            ("requested in the same millisecond as the capture", [2: c * 1000], c + 1, true),
        ]
        for (name, requested, time, proven) in cases {
            let repo = try freshRepository()
            XCTAssertEqual(try answer(timedThread(runs: 2, requested: requested, checkpointIn: repo, refTimes: [1: time]), in: repo),
                           proven ? .repository("app-195") : .notEstablished, name)
        }
    }

    /// T3 Code can skip an ordinal (a queued run moves past newer ones when
    /// it starts): the next run is the next existing ordinal.
    func testASkippedOrdinalIsNotAGap() throws {
        let repo = try freshRepository()
        var thread = timedThread(runs: 3, checkpointIn: repo)
        thread.runs = [1, 3]
        thread.scopes = [Scope(run: "run-3", checkpoints: [Checkpoint(ordinal: 1, run: "run-1"), Checkpoint(ordinal: 3, run: "run-3")])]
        XCTAssertEqual(try answer(thread, in: repo), .repository("app-195"))
    }

    /// The same repository read three ways: refs and objects loose, after
    /// `git pack-refs --all`, and after `git gc` (commits in a pack, some
    /// stored as deltas, offset deltas or, repacked so, ref deltas).
    func testLooseAndPackedRefsAndObjectsAllProve() throws {
        let repo = try makeGitRepository(at: work.appendingPathComponent("packed/app-195", isDirectory: true))
        // Long, shared messages, so that Git stores later commits as deltas.
        let message = String(repeating: "checkpoint of the worktree state as T3 Code keeps it\n", count: 40)
        let thread = timedThread(runs: 6)
        for ordinal in 0...6 {
            let time = checkpointTime(ordinal)
            let tree = try git(["mktree"], in: repo)
            let commit = try git(["commit-tree", tree, "-m", message + "\(ordinal)"], in: repo,
                                 environment: ["GIT_COMMITTER_DATE": "\(time) +0000", "GIT_AUTHOR_DATE": "\(time) +0000"])
            try git(["update-ref", checkpointRef("t-1-scope-0", ordinal: ordinal), commit], in: repo)
        }
        XCTAssertEqual(try answer(thread, in: repo), .repository("app-195"), "loose")
        try git(["pack-refs", "--all"], in: repo)
        XCTAssertEqual(try answer(thread, in: repo), .repository("app-195"), "packed refs")
        try git(["gc", "-q", "--aggressive", "--prune=now"], in: repo)
        XCTAssertTrue(try deltaCommits(in: repo) > 0, "some commits are stored as deltas")
        XCTAssertEqual(try answer(thread, in: repo), .repository("app-195"), "after gc")
        try git(["-c", "repack.useDeltaBaseOffset=false", "repack", "-a", "-d", "-f", "-q", "--depth=50", "--window=50"], in: repo)
        XCTAssertTrue(try deltaCommits(in: repo) > 0)
        XCTAssertEqual(try answer(thread, in: repo), .repository("app-195"), "ref deltas")
        try checkReaderAgreesWithGit(in: repo)
    }

    /// How many commits in the repository's packs are stored as deltas.
    private func deltaCommits(in repo: URL) throws -> Int {
        let packs = try FileManager.default.contentsOfDirectory(atPath: repo.appendingPathComponent(".git/objects/pack").path)
        var count = 0
        for index in packs where index.hasSuffix(".idx") {
            let listing = try git(["verify-pack", "-v", ".git/objects/pack/" + index], in: repo)
            count += listing.split(separator: "\n").filter {
                let fields = $0.split(separator: " ", omittingEmptySubsequences: true)
                return fields.count >= 7 && fields[1] == "commit"
            }.count
        }
        return count
    }

    /// The native reader gives Git's committer time for every commit.
    private func checkReaderAgreesWithGit(in repo: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let reader = GitCommitTime.Reader(commonDirectory: realPath(repo.appendingPathComponent(".git").path))
        let listing = try git(["log", "--all", "--format=%H %ct"], in: repo)
        var checked = 0
        for row in listing.split(separator: "\n") {
            let fields = row.split(separator: " ")
            XCTAssertEqual(reader.committerTime(String(fields[0])), Int64(fields[1]), String(fields[0]), file: file, line: line)
            checked += 1
        }
        XCTAssertGreaterThan(checked, 1, file: file, line: line)
    }

    /// Objects found through `objects/info/alternates` count; without it the
    /// same refs name commits that cannot be read, and are not proven.
    func testCommitsInAnAlternateObjectFolderAreRead() throws {
        let shared = try freshRepository()
        let repo = try freshRepository()
        for ordinal in 0...2 {
            let commit = try checkpointCommit(at: checkpointTime(ordinal), in: shared)
            try git(["update-ref", "--no-deref", checkpointRef("t-1-scope-0", ordinal: ordinal), commit], in: shared)
            let file = repo.appendingPathComponent(".git/" + checkpointRef("t-1-scope-0", ordinal: ordinal))
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((commit + "\n").utf8).write(to: file)
        }
        XCTAssertEqual(try answer(timedThread(runs: 2), in: repo), .notEstablished, "the commits are elsewhere")
        let alternates = repo.appendingPathComponent(".git/objects/info/alternates")
        try FileManager.default.createDirectory(at: alternates.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((shared.appendingPathComponent(".git/objects").path + "\n").utf8).write(to: alternates)
        XCTAssertEqual(try answer(timedThread(runs: 2), in: repo), .repository("app-195"), "through alternates")
    }

    /// Damaged repository files are missing evidence, never a crash: a
    /// truncated or corrupt loose object, an object that is not a commit, a
    /// truncated pack, a corrupt pack index.
    func testDamagedObjectsArePassedOverAsMissingEvidence() throws {
        func scene(_ damage: (URL, String) throws -> Void) throws -> UsageProjectResolver.T3WorktreeAnswer {
            let repo = try freshRepository()
            let thread = timedThread(runs: 1, checkpointIn: repo)
            XCTAssertEqual(try answer(thread, in: repo), .repository("app-195"))
            let commit = try String(contentsOf: repo.appendingPathComponent(".git/" + checkpointRef("t-1-scope-0", ordinal: 1)),
                                    encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            try damage(repo, commit)
            var unchanged = thread
            unchanged.checkpointIn = nil   // the same records, without writing the refs again
            return try answer(unchanged, in: repo)
        }
        func object(_ repo: URL, _ id: String) -> URL { repo.appendingPathComponent(".git/objects/\(id.prefix(2))/\(id.dropFirst(2))") }
        func rewrite(_ file: URL, _ change: (inout Data) -> Void) throws {
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            var data = try Data(contentsOf: file)
            change(&data)
            try data.write(to: file)
        }
        XCTAssertEqual(try scene { repo, id in try rewrite(object(repo, id)) { $0 = $0.prefix($0.count / 2) } }, .notEstablished, "truncated")
        XCTAssertEqual(try scene { repo, id in try rewrite(object(repo, id)) { $0[$0.count / 2] ^= 0xff } }, .notEstablished, "corrupt")
        XCTAssertEqual(try scene { repo, _ in
            let blob = try git(["hash-object", "-w", "--stdin"], in: repo)
            let file = repo.appendingPathComponent(".git/" + checkpointRef("t-1-scope-0", ordinal: 1))
            try Data((blob + "\n").utf8).write(to: file)
        }, .notEstablished, "not a commit")
        for (name, change) in [("truncated pack", { (pack: inout Data, _: inout Data) in pack = pack.prefix(pack.count / 2) }),
                               ("corrupt index", { (_: inout Data, index: inout Data) in index.replaceSubrange(8..<1032, with: Data(count: 1024)) }),
                               ("corrupt pack", { (pack: inout Data, _: inout Data) in for i in 12..<min(pack.count - 20, 400) { pack[i] ^= 0x55 } })] {
            XCTAssertEqual(try scene { repo, _ in
                try git(["gc", "-q", "--prune=now"], in: repo)
                let folder = repo.appendingPathComponent(".git/objects/pack")
                let base = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: folder.path).first { $0.hasSuffix(".pack") }?.dropLast(5))
                let packFile = folder.appendingPathComponent(base + ".pack"), indexFile = folder.appendingPathComponent(base + ".idx")
                for file in [packFile, indexFile] { try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
                var pack = try Data(contentsOf: packFile), index = try Data(contentsOf: indexFile)
                change(&pack, &index)
                try pack.write(to: packFile)
                try index.write(to: indexFile)
            }, .notEstablished, name)
        }
    }

    /// A SHA-256 repository (when this Git supports one) is read the same way.
    func testASHA256RepositoryIsRead() throws {
        let repo = work.appendingPathComponent("sha256/app-195", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        guard (try? git(["init", "-q", "--object-format=sha256"], in: repo)) != nil else {
            throw XCTSkip("this Git has no SHA-256 repositories")
        }
        let thread = timedThread(runs: 2, checkpointIn: repo)
        XCTAssertEqual(try answer(thread, in: repo), .repository("app-195"), "loose")
        let ref = try String(contentsOf: repo.appendingPathComponent(".git/" + checkpointRef("t-1-scope-0", ordinal: 1)), encoding: .utf8)
        XCTAssertEqual(ref.trimmingCharacters(in: .whitespacesAndNewlines).count, 64)
        try git(["gc", "-q", "--prune=now"], in: repo)
        var packed = thread
        packed.checkpointIn = nil
        XCTAssertEqual(try answer(packed, in: repo), .repository("app-195"), "packed")
        try checkReaderAgreesWithGit(in: repo)
    }
}
