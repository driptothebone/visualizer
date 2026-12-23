@testable import ClaudeVisualizerCore
import Crypto
import Foundation
import SQLite3
import XCTest

/// #176: usage from a Git worktree that has since been deleted is filed under
/// its repository when T3 Code's own records name that exact folder as a
/// worktree of a project whose checkout still resolves through Git.
///
/// T3 Code's state is synthetic, built in this test's own home folder with
/// only the tables and index the reader uses. Repositories and session folders
/// live under `/var/tmp` (outside any repository, and not labelled `tmp`).
final class LinuxT3WorktreeProjectTests: XCTestCase {
    /// The test's home: the ledger, transcripts and T3 Code's state.
    private var root: URL!
    /// Repositories and (deleted) worktree folders.
    private var work: URL!
    private var sharedT3: T3WorktreeProjects!

    override func setUpWithError() throws {
        root = try LinuxFixtures.temporaryFolder()
        work = URL(fileURLWithPath: "/var/tmp/visualizer-176-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        // Ingestion uses the shared resolver: point it at this test's T3 Code.
        sharedT3 = UsageProjectResolver.shared.t3Worktrees
        UsageProjectResolver.shared.t3Worktrees = T3WorktreeProjects(home: root)
        CLILedgerProjectRepair.forgetAbsentChecks()
    }

    override func tearDown() {
        if let sharedT3 { UsageProjectResolver.shared.t3Worktrees = sharedT3 }
        if let root { try? FileManager.default.removeItem(at: root) }
        if let work { try? FileManager.default.removeItem(at: work) }
        root = nil
        work = nil
    }

    // MARK: Fixtures

    @discardableResult
    private func makeRepository(_ name: String) throws -> URL {
        let repo = work.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: repo.appendingPathComponent(".git/HEAD"))
        return repo
    }

    private var t3Database: URL { root.appendingPathComponent(".t3/userdata/statev2.sqlite") }

    /// T3 Code's state: projects (id → checkout) and threads (project id,
    /// worktree folder), each with its root checkpoint scope in its folder,
    /// last written for run `run-1`, whose checkpoint at ordinal 1 is ready.
    /// Only what the reader uses, plus a title it must not read.
    /// `checkpointIn`: the repository (by project) whose Git folder holds the
    /// ref of that checkpoint, as T3 Code writes it where the run ran. Folder
    /// names end in T3 Code's fingerprint shape (`-1950c0ffee195195`), not a
    /// real fingerprint.
    private func writeT3State(projects: [(id: String, checkout: String)], threads: [(project: String, worktree: String?)],
                              checkpointIn: [String: URL] = [:]) throws {
        try FileManager.default.createDirectory(at: t3Database.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: t3Database)
        var db: OpaquePointer?
        guard sqlite3_open(t3Database.path, &db) == SQLITE_OK, let db else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(db) }
        var sql = """
            CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, project_id TEXT NOT NULL,
                title TEXT NOT NULL, deleted_at TEXT, payload_json TEXT NOT NULL);
            CREATE INDEX orchestration_v2_projection_threads_worktree_path_idx ON orchestration_v2_projection_threads(
                CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.worktreePath') END);
            CREATE TABLE projection_projects (project_id TEXT PRIMARY KEY, title TEXT NOT NULL,
                workspace_root TEXT NOT NULL, deleted_at TEXT);
            CREATE TABLE orchestration_v2_projection_checkpoint_scopes (scope_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
                run_id TEXT, node_id TEXT NOT NULL, kind TEXT NOT NULL, payload_json TEXT NOT NULL);
            CREATE INDEX orchestration_v2_projection_checkpoint_scopes_thread_idx ON orchestration_v2_projection_checkpoint_scopes(thread_id);
            CREATE TABLE orchestration_v2_projection_checkpoints (checkpoint_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
                scope_id TEXT NOT NULL, run_id TEXT, node_id TEXT NOT NULL, ordinal_within_scope INTEGER NOT NULL,
                app_run_ordinal INTEGER, status TEXT NOT NULL, captured_at TEXT NOT NULL, payload_json TEXT NOT NULL);
            CREATE UNIQUE INDEX orchestration_v2_projection_checkpoints_scope_ordinal_idx ON orchestration_v2_projection_checkpoints(scope_id, ordinal_within_scope);
            CREATE TABLE orchestration_v2_projection_runs (run_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
                ordinal INTEGER NOT NULL, provider TEXT NOT NULL, provider_thread_id TEXT, status TEXT NOT NULL,
                requested_at TEXT NOT NULL, completed_at TEXT, payload_json TEXT NOT NULL);
            CREATE UNIQUE INDEX orchestration_v2_projection_runs_thread_ordinal_idx ON orchestration_v2_projection_runs(thread_id, ordinal);
            """
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }
        for project in projects {
            sql += "INSERT INTO projection_projects VALUES (\(quoted(project.id)), 'secret project title', \(quoted(project.checkout)), NULL);"
        }
        for (index, thread) in threads.enumerated() {
            var payload: [String: Any] = ["projectId": thread.project, "title": "secret thread title"]
            if let worktree = thread.worktree { payload["worktreePath"] = worktree }
            let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
            sql += "INSERT INTO orchestration_v2_projection_threads VALUES ('thread-\(index)', \(quoted(thread.project)), 'secret thread title', NULL, \(quoted(json)));"
            guard let worktree = thread.worktree else { continue }
            let scope = "thread-\(index)-scope"
            let run = "thread-\(index)-run-1"
            sql += "INSERT INTO orchestration_v2_projection_checkpoint_scopes VALUES ('\(scope)', 'thread-\(index)', '\(run)', 'node', 'root_run', \(quoted("{\"cwd\":\"\(worktree)\",\"runId\":\"\(run)\"}")));"
            sql += "INSERT INTO orchestration_v2_projection_checkpoints VALUES ('\(scope)-1', 'thread-\(index)', '\(scope)', '\(run)', 'node', 1, 1, 'ready', '2026-12-01T10:00:50Z', '{}');"
            sql += "INSERT INTO orchestration_v2_projection_runs VALUES ('thread-\(index)-run-1', 'thread-\(index)', 1, 'claudeAgent', NULL, 'completed', '2026-12-01T10:00:00Z', NULL, '{}');"
            guard let repository = checkpointIn[thread.project] else { continue }
            // T3 Code's ref key: base64url (no padding) of the ASCII first 32
            // hex digits of SHA-256(scope id); written apart from the code it checks.
            let hex = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32)
            let key = Data(hex.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            // The run's baseline (0), written as it starts, and checkpoint (1),
            // committed as it is captured.
            for (ordinal, time) in [(0, Self.requested + 10), (1, Self.requested + 50)] {
                let ref = repository.appendingPathComponent(".git/refs/t3/orchestration-v2/checkpoints/\(key)/ordinal/\(ordinal)")
                try FileManager.default.createDirectory(at: ref.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data((try looseCommit(at: time, in: repository) + "\n").utf8).write(to: ref)
            }
        }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: String(cString: sqlite3_errmsg(db)), code: 1)
        }
    }

    /// When each fixture run is requested: 2026-12-01T10:00:00Z.
    private static let requested: Int64 = 1_796_119_200

    /// A commit object written loose, as Git writes one (zlib, here in
    /// stored blocks), with committer time `time`; its SHA-1 id.
    private func looseCommit(at time: Int64, in repository: URL) throws -> String {
        let body = "tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904\nauthor t <t@example.invalid> \(time) +0000\n"
            + "committer t <t@example.invalid> \(time) +0000\n\ncheckpoint\n"
        let object = Data("commit \(body.utf8.count)\u{0}".utf8) + Data(body.utf8)
        let id = Insecure.SHA1.hash(data: object).map { String(format: "%02x", $0) }.joined()
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in object { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
        var stream = Data([0x78, 0x01, 0x01, UInt8(object.count & 0xff), UInt8(object.count >> 8),
                           UInt8(~object.count & 0xff), UInt8((~object.count >> 8) & 0xff)])
        stream += object
        let adler = b << 16 | a
        stream += Data([UInt8(adler >> 24), UInt8((adler >> 16) & 0xff), UInt8((adler >> 8) & 0xff), UInt8(adler & 0xff)])
        let file = repository.appendingPathComponent(".git/objects/\(id.prefix(2))/\(id.dropFirst(2))")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try stream.write(to: file)
        return id
    }

    private func resolver(clock: (() -> TimeInterval)? = nil) -> (UsageProjectResolver, T3WorktreeProjects) {
        let t3 = T3WorktreeProjects(home: root)
        if let clock { t3.clock = clock }
        let resolver = UsageProjectResolver(searchBoundary: nil, homeDirectory: root, terminalHomes: [], temporaryRoots: [],
                                            skippedRoots: [], t3Worktrees: t3)
        return (resolver, t3)
    }

    /// #185: a T3 Code project whose checkout is the home folder, or a plain
    /// folder under it, with home itself under Git. T3 Code made the worktree
    /// from the home repository, so a deleted one still belongs to it; the
    /// checkout folder itself still has no project.
    func testADeletedWorktreeOfTheHomeRepositoryBelongsToIt() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        let plain = root.appendingPathComponent("setup", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        let gone = root.path + "/worktrees/home-feature-1950c0ffee195195", second = root.path + "/worktrees/setup-feature-1950c0ffee195195"
        let projects = [(id: "p1", checkout: root.path), (id: "p2", checkout: plain.path)]
        let threads: [(project: String, worktree: String?)] = [("p1", gone), ("p2", second), ("p1", nil)]
        try writeT3State(projects: projects, threads: threads)
        for path in [gone, second] {
            XCTAssertNil(self.resolver().0.projectID(forSessionDirectory: path), "nothing in home's repository shows it (#195)")
        }
        // T3 Code's checkpoints are in the home repository, where the sessions ran.
        try writeT3State(projects: projects, threads: threads, checkpointIn: ["p1": root, "p2": root])
        let (resolver, _) = resolver()
        for path in [gone, second] {
            XCTAssertEqual(resolver.projectID(forSessionDirectory: path), root.lastPathComponent, path)
        }
        for path in [root.path, plain.path, root.path + "/worktrees/unnamed"] {
            XCTAssertNil(resolver.projectID(forSessionDirectory: path), path)
        }
        XCTAssertTrue(resolver.recordedRepositories.isEmpty, "nothing is recorded for the checkout")
        // Created while home is under Git, asked only after its `.git` is gone.
        let started = self.resolver().0
        try FileManager.default.removeItem(at: root.appendingPathComponent(".git"))
        XCTAssertNil(started.projectID(forSessionDirectory: gone), "Git as it is now decides, not as it was at start")
        XCTAssertNil(self.resolver().0.projectID(forSessionDirectory: gone), "home is no longer under Git")
    }

    // MARK: Ledger fixtures

    private let installation = "linux-176-install"
    private let day = "2026-12-01"

    private func claudeLine(cwd: String, id: String, at time: String = "10:00:00") -> String {
        let object: [String: Any] = [
            "type": "assistant", "timestamp": "\(day)T\(time).000Z", "cwd": cwd, "requestId": "req-\(id)",
            "message": ["id": "msg-\(id)", "model": "claude-sonnet-4-5", "usage": ["input_tokens": 10, "output_tokens": 5]],
        ]
        return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private func codexLines(thread: String, cwd: String) -> [String] {
        func line(_ type: String, _ payload: [String: Any], _ time: String) -> String {
            let object: [String: Any] = ["timestamp": "\(day)T\(time).000Z", "type": type, "payload": payload]
            return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        }
        return [
            line("session_meta", ["id": thread, "cwd": cwd, "model": "gpt-5"], "10:00:00"),
            line("turn_context", ["cwd": cwd, "model": "gpt-5"], "10:00:01"),
            line("event_msg", ["type": "token_count", "info": ["total_token_usage": [
                "input_tokens": 100, "output_tokens": 1, "total_tokens": 101]]], "10:00:02"),
        ]
    }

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
        _ = try store.adoptLocalInstallation(proposedInstallationID: installation, machineID: "linux-176", createdAtMs: 1)
        let importer = CLILedgerImporter(configuration: .init(claudeProjectsRoot: claude, codexSessionsRoot: codex,
                                                              installationID: installation))
        return Ledger(store: store, importer: importer, claude: claude, codex: codex, path: path)
    }

    private func writeClaude(_ ledger: Ledger, session: String, cwd: String) throws {
        let folder = ledger.claude.appendingPathComponent("-project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data((claudeLine(cwd: cwd, id: session) + "\n").utf8).write(to: folder.appendingPathComponent("\(session).jsonl"))
    }

    private func writeCodex(_ ledger: Ledger, thread: String, cwd: String) throws {
        let folder = ledger.codex.appendingPathComponent("2026/12/01", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data((codexLines(thread: thread, cwd: cwd).joined(separator: "\n") + "\n").utf8)
            .write(to: folder.appendingPathComponent("rollout-2026-12-01T10-00-00-\(thread).jsonl"))
    }

    /// Ingests every transcript as a build without T3 Code's records did
    /// (repair off, no T3 Code state yet): gone folders keep their base name.
    private func ingestWithoutT3(_ ledger: Ledger) {
        var off = ledger.importer.configuration
        off.projectRepairByteBudget = 0
        ledger.importer.configuration = off
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_000_000)
    }

    private func projects(_ ledger: Ledger, session: String) throws -> [String?] {
        try sql(ledger.path, "SELECT project_id FROM usage_fact WHERE child_session_id = '\(session)' ORDER BY project_id;")
    }

    private func sql(_ path: String, _ text: String) throws -> [String?] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db else { throw CocoaError(.fileReadUnknown) }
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

    private func state(_ ledger: Ledger, _ key: String) throws -> [String: Any]? {
        guard let value = try ledger.store.metadataValue(forKey: key) else { return nil }
        return try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any]
    }

    private func totals(_ ledger: Ledger, _ key: String) throws -> [String: Any] {
        try XCTUnwrap(try state(ledger, key)?["totals"] as? [String: Any])
    }

    /// A worktree scene: `app` (checkout present), `lost` (checkout deleted),
    /// a folder T3 Code records for two projects, and one it does not record.
    private struct Scene {
        let repo: URL
        let other: URL
        let lostCheckout: String
        let named: String
        let codexNamed: String
        let unnamed: String
        let checkoutGone: String
        let reused: String
        let sameNameElsewhere: String
    }

    private func makeScene() throws -> Scene {
        let repo = try makeRepository("app-\(UUID().uuidString.prefix(8))")
        let other = try makeRepository("other-\(UUID().uuidString.prefix(8))")
        let lost = work.appendingPathComponent("lost-checkout").path // never created
        // T3 Code's layout: `<worktrees>/<base name of the project folder>/<leaf>`.
        let worktrees = work.appendingPathComponent("t3/worktrees/\(repo.lastPathComponent)", isDirectory: true)
        let scene = Scene(repo: repo, other: other, lostCheckout: lost,
                          named: worktrees.appendingPathComponent("wt-named-1950c0ffee195195").path,
                          codexNamed: worktrees.appendingPathComponent("wt-codex-1950c0ffee195195").path,
                          unnamed: worktrees.appendingPathComponent("wt-unnamed-1950c0ffee195195").path,
                          checkoutGone: worktrees.appendingPathComponent("wt-lost-1950c0ffee195195").path,
                          reused: worktrees.appendingPathComponent("wt-reused-1950c0ffee195195").path,
                          // Same base name as a named folder, in another place: not recorded.
                          sameNameElsewhere: work.appendingPathComponent("elsewhere/wt-named-1950c0ffee195195").path)
        try writeSceneT3(scene)
        return scene
    }

    private func writeSceneT3(_ scene: Scene) throws {
        try writeT3State(
            projects: [("p-app", scene.repo.path), ("p-other", scene.other.path), ("p-lost", scene.lostCheckout)],
            threads: [("p-app", scene.named), ("p-app", scene.named), ("p-app", scene.codexNamed + "/"),
                      ("p-lost", scene.checkoutGone),
                      ("p-app", scene.reused), ("p-other", scene.reused),
                      ("p-app", nil)],
            checkpointIn: ["p-app": scene.repo])
    }

    // MARK: The lookup

    func testT3RecordsAnswerOnlyForTheExactFolderTheyName() throws {
        let scene = try makeScene()
        var now: TimeInterval = 1_000
        let (resolver, t3) = resolver(clock: { now })
        let snapshot = resolver.t3Snapshot()
        XCTAssertEqual(snapshot.availability, .read)
        XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: scene.named, in: snapshot), .repository(scene.repo.lastPathComponent))
        XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: scene.named + "/", in: snapshot), .repository(scene.repo.lastPathComponent))
        XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: scene.codexNamed, in: snapshot), .repository(scene.repo.lastPathComponent),
                       "a recorded trailing slash names the same folder")
        XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: scene.unnamed, in: snapshot), .notNamed)
        XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: scene.sameNameElsewhere, in: snapshot), .notNamed,
                       "the same base name in another place is not the folder T3 Code named")
        XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: scene.named.uppercased(), in: snapshot), .notNamed)
        XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: scene.checkoutGone, in: snapshot), .checkoutGone)
        XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: scene.reused, in: snapshot), .reusedPath)
        // A checkout that exists but is no longer in Git does not count, even
        // for a resolver that remembers its repository: cached in this process,
        // or refilled from the ledger's recorded identities as every ledger
        // open does (the production shared resolver is always refilled).
        let repo = scene.repo.lastPathComponent
        XCTAssertEqual(resolver.projectID(forWorkingDirectory: scene.repo.path), repo)
        let (refilled, _) = self.resolver()
        refilled.restoreRecordedRepositories(resolver.recordedRepositories)
        try FileManager.default.removeItem(at: scene.repo.appendingPathComponent(".git"))
        XCTAssertEqual(refilled.projectID(forWorkingDirectory: scene.repo.path), repo, "the refilled resolver remembers it")
        XCTAssertEqual(refilled.t3WorktreeAnswer(forGoneDirectory: scene.named, in: refilled.t3Snapshot()), .checkoutGone)
        now += T3WorktreeProjects.refreshInterval
        let next = resolver.t3Snapshot()
        XCTAssertEqual(resolver.projectID(forWorkingDirectory: scene.repo.path), repo, "this resolver remembers it too")
        XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: scene.named, in: next), .checkoutGone)
        // A checkout deleted entirely.
        try FileManager.default.removeItem(at: scene.repo)
        now += T3WorktreeProjects.refreshInterval
        XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: scene.named, in: resolver.t3Snapshot()), .checkoutGone)
        XCTAssertEqual(t3.readCount, 3)
    }

    /// #195 review: T3 Code's checkout is today's. A project pointed at another
    /// repository, or at a subfolder of one named like the old repository,
    /// does not show where an earlier worktree folder belonged.
    func testAFolderItsCheckoutsRepositoryDoesNotShowIsNotEstablished() throws {
        let scene = try makeScene()
        let subfolder = scene.other.appendingPathComponent(scene.repo.lastPathComponent, isDirectory: true)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
        for checkout in [scene.other.path, subfolder.path] {
            try writeT3State(projects: [("p-app", checkout)], threads: [("p-app", scene.named)])
            let (resolver, _) = resolver()
            XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: scene.named, in: resolver.t3Snapshot()), .notEstablished)
            XCTAssertNil(resolver.projectID(forSessionDirectory: scene.named), "new usage keeps the folder's name too")
        }
    }

    /// #195: each folder's threads, runs and checkpoints are read through
    /// T3's indexes: the threads through the worktree-path index, their runs
    /// through the unique thread and ordinal index, their scopes through the
    /// thread index, each scope's checkpoint through the unique scope and
    /// ordinal index, never a table scan; a database without the runs or
    /// checkpoints table still reads, without that evidence.
    func testWorktreeRecordsAndCheckpointsAreReadThroughT3sIndexes() throws {
        let scene = try makeScene()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(t3Database.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "ANALYZE", nil, nil, nil), SQLITE_OK)
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + T3WorktreeProjects.queryWithEvidence, -1, &statement, nil), SQLITE_OK)
        var plan: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW { plan.append(String(cString: sqlite3_column_text(statement, 3))) }
        sqlite3_finalize(statement)
        let text = plan.joined(separator: "\n")
        XCTAssertTrue(text.contains("USING INDEX orchestration_v2_projection_threads_worktree_path_idx"), text)
        XCTAssertTrue(text.contains("SEARCH s USING INDEX orchestration_v2_projection_checkpoint_scopes_thread_idx"), text)
        XCTAssertFalse(plan.contains { $0.hasPrefix("SCAN th") && !$0.contains("USING INDEX") }, text)
        XCTAssertTrue(text.contains("SEARCH k USING INDEX orchestration_v2_projection_checkpoints_scope_ordinal_idx (scope_id=?"), text)
        XCTAssertTrue(plan.contains { $0.hasPrefix("SEARCH r USING") && $0.hasSuffix("INDEX orchestration_v2_projection_runs_thread_ordinal_idx (thread_id=?)") }, text)
        XCTAssertFalse(plan.contains { $0.hasPrefix("SCAN s") || $0.hasPrefix("SCAN k") || $0.hasPrefix("SCAN r") }, text)
        XCTAssertFalse(text.contains("AUTOMATIC"), text)
        let (resolver, _) = resolver()
        XCTAssertEqual(resolver.t3Snapshot().record(forFolder: scene.named)?.threads,
                       (0..<2).map { index -> T3WorktreeProjects.Thread in
                           let run = "thread-\(index)-run-1"
                           return .init(id: "thread-\(index)", runs: [.init(ordinal: 1, id: run, requestedAt: Self.requested * 1000)],
                                        overCap: false,
                                        root: .init(scope: "thread-\(index)-scope", ordinal: 1,
                                                    captured: [1: .init(run: run, capturedAt: (Self.requested + 50) * 1000)]))
                       },
                       "both threads in that folder")
        XCTAssertEqual(resolver.t3WorktreeAnswer(forGoneDirectory: scene.named, in: resolver.t3Snapshot()),
                       .repository(scene.repo.lastPathComponent))
        for table in ["orchestration_v2_projection_runs", "orchestration_v2_projection_checkpoints"] {
            XCTAssertEqual(sqlite3_exec(db, "DROP TABLE \(table)", nil, nil, nil), SQLITE_OK)
            let (without, _) = self.resolver()
            let snapshot = without.t3Snapshot()
            XCTAssertEqual(snapshot.availability, .read)
            XCTAssertNotNil(snapshot.record(forFolder: scene.named))
            XCTAssertNil(snapshot.record(forFolder: scene.named)?.threads, table)
            XCTAssertEqual(without.t3WorktreeAnswer(forGoneDirectory: scene.named, in: snapshot), .notEstablished,
                           "without T3 Code's checkpoints, the parent's name alone proves nothing")
        }
        sqlite3_close(db)
    }

    /// A session folder's answer is kept per raw path: repeated transcript
    /// lines cost one disk check and one T3 Code lookup, not one each.
    func testASessionFolderIsCheckedOnceAndOnlyAGoneFolderAsksT3() throws {
        let scene = try makeScene()
        let (resolver, t3) = resolver()
        for _ in 0..<5 {
            XCTAssertEqual(resolver.projectID(forSessionDirectory: scene.named), scene.repo.lastPathComponent)
        }
        XCTAssertEqual(resolver.sessionFolderChecks, 1)
        XCTAssertEqual(resolver.sessionT3Lookups, 1)
        XCTAssertEqual(t3.readCount, 1)
        // A folder that exists but is outside Git never asks T3 Code.
        let plain = work.appendingPathComponent("plain-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        let (other, otherT3) = self.resolver()
        for _ in 0..<3 { XCTAssertNil(other.projectID(forSessionDirectory: plain.path)) }
        XCTAssertEqual(other.sessionFolderChecks, 1)
        XCTAssertEqual(other.sessionT3Lookups, 0)
        XCTAssertEqual(otherT3.readCount, 0)
    }

    /// Read at most once per refresh interval (monotonic), however often asked;
    /// a missing database is `absent` and costs no read at all.
    func testT3RecordsAreReadOncePerIntervalAndAMissingDatabaseIsAbsent() throws {
        var now: TimeInterval = 1_000
        let (resolver, t3) = resolver(clock: { now })
        XCTAssertEqual(resolver.t3Snapshot().availability, .absent)
        XCTAssertEqual(t3.readCount, 0)
        _ = try makeScene()
        for _ in 0..<5 { XCTAssertEqual(resolver.t3Snapshot().availability, .absent, "cached until the interval passes") }
        now += T3WorktreeProjects.refreshInterval
        for _ in 0..<5 { XCTAssertEqual(resolver.t3Snapshot().availability, .read) }
        XCTAssertEqual(t3.readCount, 1)
    }

    // MARK: New usage

    /// A Claude Code and a Codex session in deleted worktrees T3 Code names
    /// are recorded under the repository; one it does not name, one whose
    /// project checkout is gone and a reused path keep the folder's name.
    func testNewUsageFromADeletedWorktreeT3NamesIsRecordedUnderItsRepository() throws {
        let scene = try makeScene()
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let named = "c1760000-0000-4000-8000-000000000001"
        let codex = "c1760000-0000-4000-8000-000000000002"
        let unnamed = "c1760000-0000-4000-8000-000000000003"
        let lost = "c1760000-0000-4000-8000-000000000004"
        let reused = "c1760000-0000-4000-8000-000000000005"
        let elsewhere = "c1760000-0000-4000-8000-000000000006"
        try writeClaude(ledger, session: named, cwd: scene.named)
        try writeCodex(ledger, thread: codex, cwd: scene.codexNamed)
        try writeClaude(ledger, session: unnamed, cwd: scene.unnamed)
        try writeClaude(ledger, session: lost, cwd: scene.checkoutGone)
        try writeClaude(ledger, session: reused, cwd: scene.reused)
        try writeClaude(ledger, session: elsewhere, cwd: scene.sameNameElsewhere)
        _ = ledger.importer.runRound(store: ledger.store, nowMs: 1_800_000_000_000)
        let repo = scene.repo.lastPathComponent
        XCTAssertEqual(try projects(ledger, session: named), [repo])
        XCTAssertEqual(try projects(ledger, session: codex), [repo])
        XCTAssertEqual(try projects(ledger, session: unnamed), ["wt-unnamed-1950c0ffee195195"])
        XCTAssertEqual(try projects(ledger, session: lost), ["wt-lost-1950c0ffee195195"])
        XCTAssertEqual(try projects(ledger, session: reused), ["wt-reused-1950c0ffee195195"])
        XCTAssertEqual(try projects(ledger, session: elsewhere), ["wt-named-1950c0ffee195195"])
        // Nothing from T3 Code's state but the repository name reaches the ledger.
        let dump = try sql(ledger.path, "SELECT group_concat(coalesce(project_id,'') || coalesce(profile_id,''), '|') FROM usage_fact;").first!!
            + (try sql(ledger.path, "SELECT group_concat(key || '=' || value, '|') FROM ledger_metadata;").first ?? "")!
        for secret in ["secret", "p-app", "thread-", scene.named, "/t3/worktrees"] {
            XCTAssertFalse(dump.contains(secret), secret)
        }
    }

    // MARK: Existing rows

    /// Rows recorded under a deleted worktree's folder name move to the
    /// repository T3 Code names, matched by the session's own recorded folder;
    /// the rest stay, each with its reason; imported rows are never touched.
    func testRepairMovesRowsOfADeletedWorktreeT3Names() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let named = "c1760000-0000-4000-8000-000000000011"
        let codex = "c1760000-0000-4000-8000-000000000012"
        let unnamed = "c1760000-0000-4000-8000-000000000013"
        let lost = "c1760000-0000-4000-8000-000000000014"
        let reused = "c1760000-0000-4000-8000-000000000015"
        let elsewhere = "c1760000-0000-4000-8000-000000000016"
        let scene = try makeScene()
        // An older build: no T3 Code records were consulted.
        try FileManager.default.removeItem(at: t3Database)
        UsageProjectResolver.shared.t3Worktrees = T3WorktreeProjects(home: root)
        try writeClaude(ledger, session: named, cwd: scene.named)
        try writeCodex(ledger, thread: codex, cwd: scene.codexNamed)
        try writeClaude(ledger, session: unnamed, cwd: scene.unnamed)
        try writeClaude(ledger, session: lost, cwd: scene.checkoutGone)
        try writeClaude(ledger, session: reused, cwd: scene.reused)
        try writeClaude(ledger, session: elsewhere, cwd: scene.sameNameElsewhere)
        ingestWithoutT3(ledger)
        XCTAssertEqual(try projects(ledger, session: named), ["wt-named-1950c0ffee195195"])
        XCTAssertEqual(try projects(ledger, session: codex), ["wt-codex-1950c0ffee195195"])
        // The same session's rows as another machine's, and as a `peer-` copy.
        _ = try sql(ledger.path, "INSERT INTO installation (installation_id, machine_id, created_at_ms) SELECT 'other-machine', machine_id || '-other', created_at_ms FROM installation LIMIT 1;")
        let columns = try sql(ledger.path, "SELECT group_concat(name, ',') FROM pragma_table_info('usage_fact') WHERE name != 'fact_id';").first!!
        _ = try sql(ledger.path, "INSERT INTO usage_fact (\(columns)) SELECT \(columns.replacingOccurrences(of: "installation_id", with: "'other-machine'")) FROM usage_fact WHERE child_session_id = '\(named)';")
        _ = try sql(ledger.path, "INSERT INTO usage_fact (\(columns)) SELECT \(columns.replacingOccurrences(of: "source_event_id", with: "'peer-' || source_event_id")) FROM usage_fact WHERE child_session_id = '\(named)' AND installation_id = '\(installation)';")

        try writeSceneT3(scene)
        let (resolver, t3) = resolver()
        var outcome = CLILedgerProjectRepair.Outcome()
        for _ in 0..<5 where !outcome.finished {
            outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                     installationID: installation, resolver: resolver)
        }
        XCTAssertTrue(outcome.finished)
        XCTAssertTrue(CLILedgerProjectRepair.isDone(store: ledger.store))
        let repo = scene.repo.lastPathComponent
        XCTAssertEqual(try projects(ledger, session: named), ["wt-named-1950c0ffee195195", "wt-named-1950c0ffee195195", repo].sorted { ($0 ?? "") < ($1 ?? "") },
                       "only this machine's own row moves")
        XCTAssertEqual(try sql(ledger.path, "SELECT project_id FROM usage_fact WHERE child_session_id = '\(named)' AND (installation_id != '\(installation)' OR source_event_id LIKE 'peer-%');"),
                       ["wt-named-1950c0ffee195195", "wt-named-1950c0ffee195195"])
        XCTAssertEqual(try projects(ledger, session: codex), [repo])
        XCTAssertEqual(try projects(ledger, session: unnamed), ["wt-unnamed-1950c0ffee195195"])
        XCTAssertEqual(try projects(ledger, session: lost), ["wt-lost-1950c0ffee195195"])
        XCTAssertEqual(try projects(ledger, session: reused), ["wt-reused-1950c0ffee195195"])
        XCTAssertEqual(try projects(ledger, session: elsewhere), ["wt-named-1950c0ffee195195"], "same name, different folder")
        // A fresh walk consulted T3 Code from its first round: no second walk.
        XCTAssertNil(try state(ledger, CLILedgerProjectRepair.t3ProgressKey))
        let counts = try totals(ledger, CLILedgerProjectRepair.progressKey)
        XCTAssertEqual(counts["rowsMoved"] as? Int, 2)
        XCTAssertEqual(counts["rowsMovedByT3"] as? Int, 2)
        let left = try XCTUnwrap(counts["rowsLeft"] as? [String: Int])
        XCTAssertEqual(left["folderGone"], 2, "the unnamed folder, and the same name elsewhere")
        XCTAssertEqual(left["t3CheckoutGone"], 1)
        XCTAssertEqual(left["t3ReusedPath"], 1)
        XCTAssertEqual(t3.readCount, 1, "read once for the round that needed it")
    }

    /// #200: a T3 Code worktree folder made again at the same path after the
    /// sessions (on disk now, its Git files newer than them) does not show
    /// their repository by itself. T3 Code's checkpoints of every run in it
    /// do, also for a session in a folder inside it: new usage and the repair
    /// both. A folder T3 Code does not record stays, counted.
    func testAWorktreeT3MadeAgainAfterTheSessionsMovesByItsCheckpoints() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let scene = try makeScene()
        let inner = scene.named + "/apps/web"
        for folder in [scene.named, scene.unnamed] {
            let leaf = URL(fileURLWithPath: folder).lastPathComponent
            let admin = scene.repo.appendingPathComponent(".git/worktrees/\(leaf)", isDirectory: true)
            try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
            try Data("../..\n".utf8).write(to: admin.appendingPathComponent("commondir"))
            try Data((folder + "/.git\n").utf8).write(to: admin.appendingPathComponent("gitdir"))
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try Data("gitdir: \(admin.path)\n".utf8).write(to: URL(fileURLWithPath: folder).appendingPathComponent(".git"))
        }
        try FileManager.default.createDirectory(atPath: inner, withIntermediateDirectories: true)
        let named = "c2000000-0000-4000-8000-000000000001"
        let insideNamed = "c2000000-0000-4000-8000-000000000002"
        let unnamed = "c2000000-0000-4000-8000-000000000003"
        let live = "c2000000-0000-4000-8000-000000000004"
        // New usage read with T3 Code's records: the repository.
        try writeClaude(ledger, session: live, cwd: scene.named)
        ingestWithoutT3(ledger)
        XCTAssertEqual(try projects(ledger, session: live), [scene.repo.lastPathComponent])
        // An older build, without them: the folder names.
        try FileManager.default.removeItem(at: t3Database)
        UsageProjectResolver.shared.t3Worktrees = T3WorktreeProjects(home: root)
        try writeClaude(ledger, session: named, cwd: scene.named)
        try writeClaude(ledger, session: insideNamed, cwd: inner)
        try writeClaude(ledger, session: unnamed, cwd: scene.unnamed)
        ingestWithoutT3(ledger)
        XCTAssertEqual(try projects(ledger, session: named), ["wt-named-1950c0ffee195195"])
        XCTAssertEqual(try projects(ledger, session: insideNamed), ["web"])
        try writeSceneT3(scene)
        let (resolver, _) = resolver()
        _ = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                           installationID: installation, resolver: resolver)
        let repo = scene.repo.lastPathComponent
        XCTAssertEqual(try projects(ledger, session: named), [repo])
        XCTAssertEqual(try projects(ledger, session: insideNamed), [repo])
        XCTAssertEqual(try projects(ledger, session: unnamed), ["wt-unnamed-1950c0ffee195195"])
        let counts = try totals(ledger, CLILedgerProjectRepair.progressKey)
        XCTAssertEqual(counts["rowsMovedByT3"] as? Int, 2)
        XCTAssertEqual((counts["rowsLeft"] as? [String: Int])?["worktreeNewer"], 1)
    }

    /// #195 review: the repair decides with the checkout on disk now, never
    /// with the answer a live lookup kept for the same T3 Code read; and a
    /// folder whose checkout points at another repository stays, counted.
    func testTheRepairChecksTheCheckoutOnDiskNotAKeptAnswer() throws {
        let scene = try makeScene()
        try FileManager.default.removeItem(at: t3Database)
        UsageProjectResolver.shared.t3Worktrees = T3WorktreeProjects(home: root)
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let named = "c1760000-0000-4000-8000-000000000051"
        let moved = "c1760000-0000-4000-8000-000000000052"
        try writeClaude(ledger, session: named, cwd: scene.named)
        try writeClaude(ledger, session: moved, cwd: scene.codexNamed)
        ingestWithoutT3(ledger)
        // The folder T3 Code made for the second session now belongs to a
        // project pointed at another repository.
        try writeT3State(projects: [("p-app", scene.repo.path), ("p-moved", scene.other.path)],
                         threads: [("p-app", scene.named), ("p-moved", scene.codexNamed)],
                         checkpointIn: ["p-app": scene.repo])
        let now: TimeInterval = 1_000
        let (resolver, t3) = resolver(clock: { now })
        // New usage from that folder: the live lookup answers, and keeps it.
        XCTAssertEqual(resolver.projectID(forSessionDirectory: scene.named), scene.repo.lastPathComponent)
        try FileManager.default.removeItem(at: scene.repo)
        var outcome = CLILedgerProjectRepair.Outcome()
        for _ in 0..<5 where !outcome.finished {
            outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                     installationID: installation, resolver: resolver)
        }
        XCTAssertTrue(outcome.finished)
        XCTAssertEqual(t3.readCount, 1, "the same T3 read: only the kept answer is skipped")
        XCTAssertEqual(try projects(ledger, session: named), ["wt-named-1950c0ffee195195"])
        XCTAssertEqual(try projects(ledger, session: moved), ["wt-codex-1950c0ffee195195"])
        let left = try XCTUnwrap(try totals(ledger, CLILedgerProjectRepair.progressKey)["rowsLeft"] as? [String: Int])
        XCTAssertEqual(left["t3CheckoutGone"], 1)
        XCTAssertEqual(left["t3RepositoryUnproven"], 1)
    }

    /// A repair begun by an earlier build (no T3 Code records) is followed by
    /// one T3 Code walk, which reads only sessions under a folder name T3
    /// Code records and moves what the exact folder proves.
    func testARepairFinishedWithoutT3RecordsGetsOneT3Walk() throws {
        let scene = try makeScene()
        try FileManager.default.removeItem(at: t3Database)
        UsageProjectResolver.shared.t3Worktrees = T3WorktreeProjects(home: root)
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let named = "c1760000-0000-4000-8000-000000000021"
        let unrelated = "c1760000-0000-4000-8000-000000000022"
        try writeClaude(ledger, session: named, cwd: scene.named)
        try writeClaude(ledger, session: unrelated, cwd: work.appendingPathComponent("gone/plain-folder").path)
        ingestWithoutT3(ledger)
        // What the earlier build saved when it finished (no #176 fields).
        let end = try sql(ledger.path, "SELECT max(fact_id) FROM usage_fact;").first!!
        try ledger.store.writeMetadata(key: CLILedgerProjectRepair.progressKey,
                                       value: "{\"done\":true,\"end\":\(end),\"windowStart\":\(end),\"totals\":{\"rowsMoved\":0,\"rowsLeft\":{\"folderGone\":2},\"sessionsChecked\":2,\"bytesRead\":1}}")
        XCTAssertFalse(CLILedgerProjectRepair.isDone(store: ledger.store))
        try writeSceneT3(scene)
        let (resolver, _) = resolver()
        let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                     installationID: installation, resolver: resolver)
        XCTAssertTrue(outcome.finished)
        XCTAssertEqual(outcome.rowsMoved, 1)
        XCTAssertEqual(outcome.sessionsChecked, 1, "only the session under a name T3 Code records")
        XCTAssertEqual(try projects(ledger, session: named), [scene.repo.lastPathComponent])
        XCTAssertEqual(try projects(ledger, session: unrelated), ["plain-folder"])
        XCTAssertTrue(CLILedgerProjectRepair.isDone(store: ledger.store))
        let again = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                   installationID: installation, resolver: resolver)
        XCTAssertTrue(again.finished)
        XCTAssertEqual(again.sessionsChecked, 0)
        XCTAssertEqual(again.bytesRead, 0)
    }

    /// With no T3 Code database at all, the T3 Code walk is done at once.
    /// With no T3 Code database, the T3 Code walk does nothing more in this
    /// app start, tries again at the next, and gives up after three starts.
    func testAMissingT3DatabaseIsRetriedAtTheNextStartsThenGivenUp() throws {
        let ledger = try openLedger()
        defer { ledger.store.close() }
        try writeOldBuildFinishedRepair(ledger)
        let (resolver, t3) = resolver()
        func start() throws -> CLILedgerProjectRepair.Outcome {
            CLILedgerProjectRepair.forgetAbsentChecks()
            return try CLILedgerProjectRepair.run(store: ledger.store, files: [], installationID: installation, resolver: resolver)
        }
        for count in 1...2 {
            XCTAssertTrue(try start().finished)
            for _ in 0..<3 {
                _ = try CLILedgerProjectRepair.run(store: ledger.store, files: [], installationID: installation, resolver: resolver)
            }
            XCTAssertEqual(try state(ledger, CLILedgerProjectRepair.t3ProgressKey)?["absentStarts"] as? Int, count, "once per start")
            XCTAssertFalse(CLILedgerProjectRepair.isDone(store: ledger.store))
        }
        _ = try start()
        XCTAssertTrue(CLILedgerProjectRepair.isDone(store: ledger.store))
        XCTAssertEqual(t3.readCount, 0)
    }

    /// A T3 Code database missing at one start but there at the next: the
    /// T3 Code walk runs then.
    func testAT3DatabaseThatAppearsLaterIsStillWalked() throws {
        let scene = try makeScene()
        try FileManager.default.removeItem(at: t3Database)
        UsageProjectResolver.shared.t3Worktrees = T3WorktreeProjects(home: root)
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let named = "c1760000-0000-4000-8000-000000000041"
        try writeClaude(ledger, session: named, cwd: scene.named)
        ingestWithoutT3(ledger)
        try writeOldBuildFinishedRepair(ledger)
        var now: TimeInterval = 100
        let (resolver, _) = resolver(clock: { now })
        CLILedgerProjectRepair.forgetAbsentChecks()
        _ = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(), installationID: installation, resolver: resolver)
        XCTAssertFalse(CLILedgerProjectRepair.isDone(store: ledger.store))
        try writeSceneT3(scene)
        now += T3WorktreeProjects.refreshInterval
        CLILedgerProjectRepair.forgetAbsentChecks()
        let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(), installationID: installation, resolver: resolver)
        XCTAssertTrue(outcome.finished)
        XCTAssertEqual(outcome.rowsMoved, 1)
        XCTAssertEqual(try projects(ledger, session: named), [scene.repo.lastPathComponent])
        XCTAssertTrue(CLILedgerProjectRepair.isDone(store: ledger.store))
    }

    /// What #182's build saved when its walk finished (no #176 fields).
    private func writeOldBuildFinishedRepair(_ ledger: Ledger) throws {
        let end = try sql(ledger.path, "SELECT coalesce(max(fact_id), 0) FROM usage_fact;").first!!
        try ledger.store.writeMetadata(key: CLILedgerProjectRepair.progressKey,
                                       value: "{\"done\":true,\"end\":\(end),\"windowStart\":\(end),\"totals\":{\"rowsMoved\":0,\"rowsLeft\":{},\"sessionsChecked\":0,\"bytesRead\":0}}")
    }

    /// An unreadable T3 Code database is a quiet "not available": the row
    /// stays, no error, no read until the rest has passed, and the T3 Code
    /// walk moves it once the records can be read.
    func testAnUnreadableT3DatabaseWaitsQuietlyAndResumes() throws {
        let scene = try makeScene()
        try FileManager.default.removeItem(at: t3Database)
        UsageProjectResolver.shared.t3Worktrees = T3WorktreeProjects(home: root)
        let ledger = try openLedger()
        defer { ledger.store.close() }
        let named = "c1760000-0000-4000-8000-000000000031"
        try writeClaude(ledger, session: named, cwd: scene.named)
        ingestWithoutT3(ledger)
        try Data("not a database, just bytes".utf8).write(to: t3Database)
        var now: TimeInterval = 5_000
        let (resolver, t3) = resolver(clock: { now })
        XCTAssertEqual(resolver.projectID(forSessionDirectory: scene.named), nil)
        for _ in 0..<4 {
            let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                         installationID: installation, resolver: resolver)
            XCTAssertFalse(outcome.finished)
            XCTAssertEqual(outcome.rowsMoved, 0)
        }
        XCTAssertEqual(try projects(ledger, session: named), ["wt-named-1950c0ffee195195"])
        XCTAssertEqual(t3.readCount, 1, "one read attempt per rest, however many rounds")
        XCTAssertEqual(try state(ledger, CLILedgerProjectRepair.progressKey)?["t3Missed"] as? Bool, true)
        XCTAssertFalse(CLILedgerProjectRepair.isDone(store: ledger.store))

        try writeSceneT3(scene)
        now += T3WorktreeProjects.refreshInterval
        let outcome = try CLILedgerProjectRepair.run(store: ledger.store, files: ledger.importer.discover(),
                                                     installationID: installation, resolver: resolver)
        XCTAssertTrue(outcome.finished)
        XCTAssertEqual(outcome.rowsMoved, 1)
        XCTAssertEqual(try projects(ledger, session: named), [scene.repo.lastPathComponent])
        XCTAssertEqual(t3.readCount, 2)
        let counts = try totals(ledger, CLILedgerProjectRepair.t3ProgressKey)
        XCTAssertEqual(counts["rowsMovedByT3"] as? Int, 1)
    }
}
