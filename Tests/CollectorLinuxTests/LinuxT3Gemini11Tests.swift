@testable import ClaudeVisualizerCore
import Foundation
import SQLite3
@testable import VisualizerCollectorKit
import XCTest

/// Issue #11: T3 Code's Antigravity threads as live session rows, read
/// read-only from T3's own database, and Ended carried from T3 to the Mac's
/// list without ever being counted. Every database and settings file here is
/// a synthetic fixture; no real tool file is opened.
final class LinuxT3Gemini11Tests: XCTestCase {
    private var fixtures: [UsageFixtureHome] = []

    override func tearDown() {
        fixtures.forEach { $0.remove() }
        fixtures = []
        super.tearDown()
    }

    private func home(now: Date = UsageFixtureHome.defaultNow) throws -> UsageFixtureHome {
        let fixture = try UsageFixtureHome(now: now)
        fixtures.append(fixture)
        return fixture
    }

    // MARK: T3 lifecycle

    static let t3Schema = [
        "CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT, deleted_at TEXT)",
        "CREATE TABLE orchestration_v2_projection_messages (message_id TEXT PRIMARY KEY, thread_id TEXT, body TEXT)",
        """
        CREATE TABLE orchestration_v2_projection_runs (run_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
            ordinal INTEGER NOT NULL, provider TEXT NOT NULL, provider_thread_id TEXT, status TEXT NOT NULL,
            requested_at TEXT NOT NULL, completed_at TEXT, payload_json TEXT NOT NULL)
        """,
        "CREATE UNIQUE INDEX orchestration_v2_projection_runs_thread_ordinal_idx ON orchestration_v2_projection_runs(thread_id, ordinal)",
        "CREATE INDEX orchestration_v2_projection_runs_provider_thread_idx ON orchestration_v2_projection_runs(provider_thread_id)",
        "CREATE INDEX orchestration_v2_projection_runs_thread_status_idx ON orchestration_v2_projection_runs(thread_id, status)",
        """
        CREATE TABLE orchestration_v2_projection_provider_sessions (provider_session_id TEXT PRIMARY KEY, thread_id TEXT,
            provider TEXT NOT NULL, status TEXT NOT NULL, model TEXT, updated_at TEXT NOT NULL, payload_json TEXT NOT NULL,
            driver TEXT, provider_instance_id TEXT)
        """,
        "CREATE INDEX orchestration_v2_projection_provider_sessions_thread_idx ON orchestration_v2_projection_provider_sessions(thread_id)",
        "CREATE INDEX orchestration_v2_projection_provider_sessions_instance_status_idx ON orchestration_v2_projection_provider_sessions(provider_instance_id, status)",
        """
        CREATE TABLE orchestration_v2_projection_provider_threads (provider_thread_id TEXT PRIMARY KEY, thread_id TEXT,
            owner_node_id TEXT, provider TEXT NOT NULL, provider_session_id TEXT, status TEXT NOT NULL,
            first_run_ordinal INTEGER, last_run_ordinal INTEGER, updated_at TEXT NOT NULL, payload_json TEXT NOT NULL,
            driver TEXT, provider_instance_id TEXT)
        """,
        "CREATE INDEX orchestration_v2_projection_provider_threads_thread_idx ON orchestration_v2_projection_provider_threads(thread_id)",
        "CREATE INDEX orchestration_v2_projection_provider_threads_session_idx ON orchestration_v2_projection_provider_threads(provider_session_id)",
        "CREATE INDEX orchestration_v2_projection_provider_threads_owner_idx ON orchestration_v2_projection_provider_threads(owner_node_id)",
        "CREATE INDEX orchestration_v2_projection_provider_threads_instance_status_idx ON orchestration_v2_projection_provider_threads(provider_instance_id, status)",
        """
        CREATE TABLE orchestration_v2_projection_runtime_requests (runtime_request_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
            node_id TEXT NOT NULL, provider_turn_id TEXT, kind TEXT NOT NULL, status TEXT NOT NULL, created_at TEXT NOT NULL,
            resolved_at TEXT, payload_json TEXT NOT NULL)
        """,
        "CREATE INDEX orchestration_v2_projection_runtime_requests_thread_status_idx ON orchestration_v2_projection_runtime_requests(thread_id, status)",
    ]

    static func native(_ n: Int) -> String { String(format: "dddddddd-0000-4000-8000-%012d", n) }

    /// A provider thread plus its app thread row (T3 always has one; a
    /// deleted thread keeps it as a tombstone with `deleted_at` set).
    static func providerThread(_ n: Int, status: String = "active", driver: String = "antigravity",
                               instance: String = "antigravity", owner: String? = nil, strength: String = "strong") -> String {
        """
        INSERT INTO orchestration_v2_projection_provider_threads VALUES ('pt\(n)', 't\(n)', \(FixtureDatabases.text(owner)),
            '\(driver)', 'ps\(n)', '\(status)', 1, 2, '2026-11-14T10:00:00Z',
            '{"nativeThreadRef":{"driver":"\(driver)","nativeId":"\(native(n).uppercased())","strength":"\(strength)"}}',
            '\(driver)', '\(instance)');
        INSERT OR IGNORE INTO orchestration_v2_projection_threads VALUES ('t\(n)', NULL, NULL)
        """
    }

    /// A run as T3's run writer stores it: `startedAt` in the payload is
    /// null until the run reaches the provider (always so for `queued`).
    static func run(_ n: Int, ordinal: Int, status: String, model: String = "gemini-4-neon",
                    providerThread: String? = nil, started: Bool? = nil) -> String {
        let startedAt = (started ?? (status != "queued")) ? "\"2026-11-14T10:0\(ordinal):05Z\"" : "null"
        return """
        INSERT INTO orchestration_v2_projection_runs VALUES ('r\(n)-\(ordinal)', 't\(n)', \(ordinal), 'antigravity',
            '\(providerThread ?? "pt\(n)")', '\(status)', '2026-11-14T10:0\(ordinal):00Z', NULL,
            '{"modelSelection":{"model":"\(model)"},"startedAt":\(startedAt)}')
        """
    }

    /// A provider session as T3's session writer stores it: the model only
    /// in `payload_json` (the `model` column is never written).
    static func session(_ n: Int, status: String = "running", updatedAt: String = "2026-11-14T10:00:00Z",
                        model: String? = "gemini-4-carbon") -> String {
        let payload = model.map { #"{"model":"\#($0)"}"# } ?? #"{"model":null}"#
        return """
        INSERT INTO orchestration_v2_projection_provider_sessions VALUES ('ps\(n)', 't\(n)', 'antigravity', '\(status)',
            NULL, '\(updatedAt)', '\(payload)', 'antigravity', 'antigravity')
        """
    }

    private func statev2(_ fixture: UsageFixtureHome, _ rows: [String]) throws -> URL {
        let folder = T3AntigravityInstances.stateDirectory(home: fixture.home)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent("statev2.sqlite")
        try FixtureDatabases.create(file, wal: true, Self.t3Schema + rows)
        return file
    }

    func testLifecycleQueryIsIndexBacked() throws {
        let fixture = try home()
        let file = try statev2(fixture, (1...40).flatMap { n in
            [Self.providerThread(n, instance: n % 2 == 0 ? "antigravity" : "other"), Self.run(n, ordinal: 1, status: "completed"),
             Self.run(n, ordinal: 2, status: "running"), Self.session(n)]
        } + ["ANALYZE"])
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + T3AntigravityLifecycle.query, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, "[\"antigravity\"]", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var plan: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW { plan.append(String(cString: sqlite3_column_text(statement, 3))) }
        let text = plan.joined(separator: "\n")
        XCTAssertTrue(text.contains("SEARCH p USING INDEX orchestration_v2_projection_provider_threads_instance_status_idx"), text)
        XCTAssertTrue(text.contains("orchestration_v2_projection_runs_thread_ordinal_idx"), text)
        XCTAssertTrue(text.contains("SEARCH a USING INDEX orchestration_v2_projection_runs_thread_status_idx"), text)
        XCTAssertTrue(text.contains("SEARCH r USING INDEX sqlite_autoindex_orchestration_v2_projection_runs_1"), text)
        XCTAssertTrue(text.contains("SEARCH d USING INDEX sqlite_autoindex_orchestration_v2_projection_threads_1"), text)
        XCTAssertTrue(text.contains("orchestration_v2_projection_runtime_requests_thread_status_idx"), text)
        XCTAssertTrue(text.contains("SEARCH s USING INDEX sqlite_autoindex_orchestration_v2_projection_provider_sessions_1"), text)
        for line in plan where line.contains("SCAN") {
            XCTAssertTrue(line.contains("json_each"), "only the bound id list is scanned: \(line)")
        }
        XCTAssertFalse(text.contains("messages"), text)
    }

    func testLifecycleStatesFromStatev2WithoutTouchingTheFolder() throws {
        let fixture = try home()
        let file = try statev2(fixture, [
            Self.providerThread(1), Self.run(1, ordinal: 1, status: "completed"), Self.run(1, ordinal: 2, status: "running"), Self.session(1),
            Self.providerThread(2), Self.run(2, ordinal: 1, status: "running"), Self.session(2),
            "INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('q', 't2', 'n', NULL, 'approval', 'pending', 'x', NULL, '{}')",
            Self.providerThread(3, status: "idle"), Self.run(3, ordinal: 1, status: "completed"), Self.session(3, status: "ready"),
            Self.providerThread(4), Self.run(4, ordinal: 1, status: "failed"), Self.session(4),
            Self.providerThread(5, status: "idle"), Self.run(5, ordinal: 1, status: "completed"), Self.session(5, status: "stopped"),
            Self.providerThread(6, status: "idle"), Self.session(6, status: "ready"),
            // Never read: another driver, a remote owner, a weak reference,
            // another instance, a closed thread.
            Self.providerThread(7, driver: "codex"), Self.providerThread(8, owner: "node-b"),
            Self.providerThread(9, strength: "weak"), Self.providerThread(10, instance: "other"),
            Self.providerThread(11, status: "closed"),
        ])
        let folder = file.deletingLastPathComponent()
        let before = FixtureDatabases.folderStamps(folder)
        let threads = try XCTUnwrap(T3AntigravityLifecycle.threads(databaseURL: file, instanceIDs: ["antigravity"]))
        XCTAssertEqual(FixtureDatabases.folderStamps(folder), before)
        XCTAssertEqual(Set(threads.keys), Set((1...6).map(Self.native)))
        XCTAssertEqual((1...6).map { threads[Self.native($0)]?.state },
                       [.working, .waiting, .finished, .failed, .ended, .idle])
        XCTAssertEqual(threads[Self.native(1)]?.model, "gemini-4-neon", "the latest run's model")
        XCTAssertEqual(threads[Self.native(6)]?.model, "gemini-4-carbon", "no run yet: the session's model")

        // With a live writer (WAL and shared memory present) the same answer.
        let writer = try FixtureDatabases.Writer(file)
        defer { writer.close() }
        try writer.execute(["UPDATE orchestration_v2_projection_threads SET title = 'Written while open' WHERE thread_id = 't1'",
                            "UPDATE orchestration_v2_projection_provider_sessions SET status = 'stopped' WHERE provider_session_id = 'ps3'"])
        let live = FixtureDatabases.folderStamps(folder)
        let read = try XCTUnwrap(T3AntigravityLifecycle.threads(databaseURL: file, instanceIDs: ["antigravity"]))
        XCTAssertEqual(read.count, 6)
        XCTAssertEqual(read[Self.native(1)]?.title, "Written while open", "the committed WAL change is read")
        XCTAssertEqual(read[Self.native(3)]?.state, .ended, "a release committed to the WAL is read")
        XCTAssertEqual(Set(FixtureDatabases.folderStamps(folder).keys), Set(live.keys))

        XCTAssertEqual(T3AntigravityLifecycle.threads(databaseURL: folder.appendingPathComponent("absent.sqlite"),
                                                      instanceIDs: ["antigravity"]), [:])
    }

    // MARK: Which run describes a thread (review 1, finding 1)

    /// T3 queues follow-ups (any model, any provider) behind an active run
    /// with the next ordinal. Only the provider thread's own active run, or
    /// else its newest run that reached the provider, describes it.
    func testAQueuedOrCancelledFollowUpNeverHidesOrRelabelsTheRunThatIsWorking() throws {
        let fixture = try home()
        let file = try statev2(fixture, [
            // 1: running, then an Antigravity follow-up queued with another model.
            Self.providerThread(1), Self.run(1, ordinal: 1, status: "running"),
            Self.run(1, ordinal: 2, status: "queued", model: "gemini-4-queued"), Self.session(1),
            // 2: running, then a Codex follow-up queued on the same app thread.
            Self.providerThread(2), Self.run(2, ordinal: 1, status: "running"),
            Self.providerThread(102, driver: "codex"),
            Self.run(2, ordinal: 2, status: "queued", model: "gpt-fixture", providerThread: "pt102"), Self.session(2),
            // 3: running; a follow-up queued and then cancelled before it started.
            Self.providerThread(3), Self.run(3, ordinal: 1, status: "running"),
            Self.run(3, ordinal: 2, status: "cancelled", model: "gemini-4-queued", started: false), Self.session(3),
            // 4: failed; a follow-up cancelled while still queued is not news.
            Self.providerThread(4), Self.run(4, ordinal: 1, status: "failed"),
            Self.run(4, ordinal: 2, status: "cancelled", model: "gemini-4-queued", started: false), Self.session(4),
            // 5: completed; a later run cancelled after it started does count.
            Self.providerThread(5), Self.run(5, ordinal: 1, status: "completed"),
            Self.run(5, ordinal: 2, status: "cancelled", model: "gemini-4-later"), Self.session(5),
            // 6: only a queued run (behind another provider's active run): idle,
            //    with the session's model as T3 stores it (payload, not column).
            Self.providerThread(6, status: "idle"), Self.run(6, ordinal: 1, status: "queued", model: "gemini-4-queued"),
            Self.session(6, status: "ready"),
            // 7: the session's model column alone is never read (T3 never writes it).
            Self.providerThread(7, status: "idle"), Self.session(7, status: "ready", model: nil),
            "UPDATE orchestration_v2_projection_provider_sessions SET model = 'column-only' WHERE provider_session_id = 'ps7'",
            // 8: an active run older than a settled one of the same provider
            //    thread still wins (a waiting run behind a finished steer).
            Self.providerThread(8), Self.run(8, ordinal: 1, status: "waiting"),
            Self.run(8, ordinal: 2, status: "completed", model: "gemini-4-later"), Self.session(8),
        ])
        let threads = try XCTUnwrap(T3AntigravityLifecycle.threads(databaseURL: file, instanceIDs: ["antigravity"]))
        let ids = (1...8).map(Self.native)
        XCTAssertEqual(ids.map { threads[$0]?.state }, [.working, .working, .working, .failed, .finished, .idle, .idle, .waiting])
        XCTAssertEqual(ids.map { threads[$0]?.model },
                       ["gemini-4-neon", "gemini-4-neon", "gemini-4-neon", "gemini-4-neon", "gemini-4-later",
                        "gemini-4-carbon", nil, "gemini-4-neon"])
        XCTAssertEqual(ids.map { threads[$0]?.requestedAt },
                       ["2026-11-14T10:01:00Z", "2026-11-14T10:01:00Z", "2026-11-14T10:01:00Z", "2026-11-14T10:01:00Z",
                        "2026-11-14T10:02:00Z", nil, nil, "2026-11-14T10:01:00Z"])

        // Through the collector: the working row keeps its own model and start.
        let reading = try AntigravityCollector.standard(home: fixture.home).collect(processes: bothProcesses, now: Self.t3Now)
        let rows = Dictionary(uniqueKeysWithValues: reading.sessions.map { ($0.id, $0) })
        for n in 1...3 {
            XCTAssertEqual(rows[Self.native(n)]?.status, "working", "thread \(n)")
            XCTAssertEqual(rows[Self.native(n)]?.model, "gemini-4-neon", "thread \(n)")
            XCTAssertEqual(rows[Self.native(n)]?.timestamps?.currentTaskStartedAt,
                           ISO8601DateFormatter().date(from: "2026-11-14T10:01:05Z"), "thread \(n)")
        }
        XCTAssertEqual(rows[Self.native(6)]?.lifecycle, "idle", "a queued run is not work in progress")
        XCTAssertEqual(rows[Self.native(6)]?.status, "available")
        XCTAssertNil(rows[Self.native(6)]?.timestamps?.currentTaskStartedAt)
    }

    // MARK: The working timer starts when the run starts (issue #23)

    /// A follow-up T3 queued behind a running run keeps its `requested_at`
    /// from the moment it was queued; T3 records `payload_json.startedAt`
    /// only when the run reaches the provider. The working timer counts from
    /// that start, and shows nothing while T3 has not recorded one.
    func testTheWorkingTimerCountsFromTheRunsStartNotFromWhenItWasQueued() throws {
        let fixture = try home()
        let file = try statev2(fixture, [
            // 1: running since 10:01:05, a follow-up queued at 10:02:00.
            Self.providerThread(1), Self.run(1, ordinal: 1, status: "running"),
            Self.run(1, ordinal: 2, status: "queued", model: "gemini-4-later"), Self.session(1),
            // 2: an active run T3 has not started yet (no `startedAt`).
            Self.providerThread(2), Self.run(2, ordinal: 1, status: "starting", started: false), Self.session(2),
            // 3: a start that is not an ISO text is no start.
            Self.providerThread(3), Self.run(3, ordinal: 1, status: "running"), Self.session(3),
            #"UPDATE orchestration_v2_projection_runs SET payload_json = '{"startedAt":5}' WHERE run_id = 'r3-1'"#,
        ])
        let collector = AntigravityCollector.standard(home: fixture.home)
        func rows() throws -> [String: CollectorSession] {
            let reading = try collector.collect(processes: bothProcesses, now: Self.t3Now)
            return Dictionary(uniqueKeysWithValues: reading.sessions.map { ($0.id, $0) })
        }
        let iso = ISO8601DateFormatter()
        var read = try rows()
        XCTAssertEqual(read[Self.native(1)]?.timestamps?.currentTaskStartedAt, iso.date(from: "2026-11-14T10:01:05Z"),
                       "the running run's own start, not its request")
        XCTAssertEqual(read[Self.native(2)]?.status, "working")
        XCTAssertNil(read[Self.native(2)]?.timestamps?.currentTaskStartedAt, "not started yet: no timer")
        XCTAssertEqual(read[Self.native(3)]?.status, "working")
        XCTAssertNil(read[Self.native(3)]?.timestamps?.currentTaskStartedAt, "an unreadable start: no timer")

        // T3 settles the first run; the queued follow-up (requested at
        // 10:02:00) reaches the provider at 10:29:55 and runs.
        let writer = try FixtureDatabases.Writer(file)
        defer { writer.close() }
        try writer.execute([
            "UPDATE orchestration_v2_projection_runs SET status = 'completed', completed_at = '2026-11-14T10:29:50Z' WHERE run_id = 'r1-1'",
            """
            UPDATE orchestration_v2_projection_runs SET status = 'running',
                payload_json = '{"modelSelection":{"model":"gemini-4-later"},"startedAt":"2026-11-14T10:29:55.250Z"}'
             WHERE run_id = 'r1-2'
            """,
        ])
        let threads = try XCTUnwrap(T3AntigravityLifecycle.threads(databaseURL: file, instanceIDs: ["antigravity"]))
        XCTAssertEqual(threads[Self.native(1)]?.state, .working)
        XCTAssertEqual(threads[Self.native(1)]?.requestedAt, "2026-11-14T10:02:00Z", "still when it was queued")
        read = try rows()
        let working = try XCTUnwrap(read[Self.native(1)])
        XCTAssertEqual(working.status, "working")
        XCTAssertEqual(working.model, "gemini-4-later")
        let started = try XCTUnwrap(working.timestamps?.currentTaskStartedAt)
        XCTAssertEqual(started.timeIntervalSince1970, try XCTUnwrap(iso.date(from: "2026-11-14T10:29:55Z")).timeIntervalSince1970 + 0.25,
                       accuracy: 0.001, "five seconds of work, not the 28 minutes since it was queued")
        XCTAssertEqual(working.timestamps?.lastActiveAt, started, "the start is its latest activity")

        // On the Mac, the timer is that start (the wire carries whole seconds).
        let raw = try CollectorState(machineName: "Fixture", generatedAt: Self.t3Now, sessions: [working]).encoded()
        let peer = try XCTUnwrap(PeerState.decode(NetworkStateProjection.encode(raw, keepDisplayNames: false, platform: "linux")).sessions.first)
        XCTAssertEqual(try XCTUnwrap(peer.liveSnapshot.runTimerStart).timeIntervalSince1970, started.timeIntervalSince1970, accuracy: 1)
    }

    // MARK: Deleted threads (review 1, finding 2)

    /// T3's Delete keeps the app thread as a tombstone (`deleted_at` set)
    /// and keeps its provider threads and sessions; runs may be purged. Such
    /// a thread is no row at all, Ended or otherwise.
    func testADeletedT3ThreadIsNeverARowEvenWhenItsSessionWasJustReleased() throws {
        let fixture = try lifecycleFixture([
            // 20: stopped recently, then deleted; its runs already purged.
            Self.providerThread(20, status: "idle"), Self.session(20, status: "stopped", updatedAt: "2026-11-14T10:25:00Z"),
            "UPDATE orchestration_v2_projection_threads SET title = 'Deleted thread', deleted_at = '2026-11-14T10:26:00Z' WHERE thread_id = 't20'",
            // 21: deleted while its runs are still there (before the purge).
            Self.providerThread(21), Self.run(21, ordinal: 1, status: "running"), Self.session(21),
            "UPDATE orchestration_v2_projection_threads SET deleted_at = '2026-11-14T10:27:00Z' WHERE thread_id = 't21'",
            // 22: no app thread row at all: not read (fails closed).
            Self.providerThread(22), Self.run(22, ordinal: 1, status: "running"), Self.session(22),
            "DELETE FROM orchestration_v2_projection_threads WHERE thread_id = 't22'",
        ])
        let file = T3AntigravityInstances.stateDirectory(home: fixture.home).appendingPathComponent("statev2.sqlite")
        let threads = try XCTUnwrap(T3AntigravityLifecycle.threads(databaseURL: file, instanceIDs: ["antigravity"]))
        XCTAssertEqual(Set(threads.keys), Set((1...6).map(Self.native)), "no deleted or orphaned thread is read")

        // End to end: the stopped, not deleted thread 5 is still the one Ended
        // row the Mac lists; the deleted one never reaches it.
        let (raw, reading) = try publishedState(fixture)
        XCTAssertEqual(Set(reading.sessions.map(\.id)), Set((1...6).map(Self.native)))
        let sessions = try PeerState.decode(NetworkStateProjection.encode(raw, keepDisplayNames: false, platform: "linux")).sessions
        let listed = PeerRules.listedSessions(sessions)
        XCTAssertEqual(listed.count, 6)
        XCTAssertEqual(listed.filter(\.isDead).count, 1, "only the stopped thread that still exists is Ended")
        XCTAssertEqual(listed.last?.timestamps?.endedAt, Self.releasedAt)
    }

    // MARK: T3 lifecycle → rows

    private static let t3Now = ISO8601DateFormatter().date(from: "2026-11-14T10:30:00Z")!
    private static let releasedAt = ISO8601DateFormatter().date(from: "2026-11-14T10:20:00Z")!
    private static let collectorProcess = CollectorProcess(pid: 100, executablePath: "/usr/local/bin/visualizer-collector")
    private static let agyProcess = CollectorProcess(pid: 200, executablePath: "/opt/fixture/bin/agy")

    /// Threads 1–6: working, waiting on an approval, completed, failed,
    /// stopped (released at 10:20) and idle; thread 7 is another driver's.
    static let lifecycleRows = [
        providerThread(1), run(1, ordinal: 1, status: "completed"), run(1, ordinal: 2, status: "running"), session(1),
        providerThread(2), run(2, ordinal: 1, status: "running"), session(2),
        "INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('q', 't2', 'n', NULL, 'approval', 'pending', 'x', NULL, '{}')",
        providerThread(3, status: "idle"), run(3, ordinal: 1, status: "completed"), session(3, status: "ready"),
        providerThread(4), run(4, ordinal: 1, status: "failed"), session(4),
        providerThread(5, status: "idle"), run(5, ordinal: 1, status: "completed"),
        session(5, status: "stopped", updatedAt: "2026-11-14T10:20:00Z"),
        providerThread(6, status: "idle"), session(6, status: "ready"),
        providerThread(7, driver: "codex"),
    ]

    private func lifecycleFixture(_ extra: [String] = []) throws -> UsageFixtureHome {
        let fixture = try home()
        _ = try statev2(fixture, Self.lifecycleRows + extra)
        return fixture
    }

    private func settings(_ fixture: UsageFixtureHome, _ json: String) throws -> URL {
        let url = T3AntigravityInstances.stateDirectory(home: fixture.home).appendingPathComponent("settings.json")
        try Data(json.utf8).write(to: url)
        return url
    }

    private var bothProcesses: FixedProcessTable { FixedProcessTable([Self.collectorProcess, Self.agyProcess]) }

    func testT3AntigravityThreadsBecomeRowsWithEveryUnreportedValueUnknown() throws {
        let fixture = try lifecycleFixture([
            "UPDATE orchestration_v2_projection_threads SET title = 'Fixture thread title' WHERE thread_id = 't1'",
            "UPDATE orchestration_v2_projection_threads SET title = 'bad' || char(10) || 'title' WHERE thread_id = 't4'",
        ])
        let collector = AntigravityCollector.standard(home: fixture.home)
        XCTAssertEqual(collector.provider, "antigravity")
        let reading = try collector.collect(processes: bothProcesses, now: Self.t3Now)
        let rows = Dictionary(uniqueKeysWithValues: reading.sessions.map { ($0.id, $0) })
        XCTAssertEqual(Set(rows.keys), Set((1...6).map(Self.native)), "only the Antigravity driver's threads, by agy conversation id")
        XCTAssertEqual((1...6).map { rows[Self.native($0)]?.status },
                       ["working", "available", "available", "available", "dead", "available"])
        XCTAssertEqual((1...6).map { rows[Self.native($0)]?.operationalState },
                       ["working", "free", "free", "free", "dead", "free"])
        XCTAssertEqual((1...6).map { rows[Self.native($0)]?.lifecycle },
                       ["working", "waiting", "finished", "failed", "ended", "idle"])
        let first = try XCTUnwrap(rows[Self.native(1)])
        XCTAssertEqual(first.provider, "antigravity", "the tool, never Google and never T3")
        XCTAssertEqual(first.role, "session")
        XCTAssertEqual(first.model, "gemini-4-neon", "the raw model id until display names land")
        XCTAssertEqual(first.displayName, "Fixture thread title")
        XCTAssertEqual(first.displayNameSource, "t3")
        XCTAssertEqual(first.timestamps?.currentTaskStartedAt, ISO8601DateFormatter().date(from: "2026-11-14T10:02:05Z"),
                       "the run's start, not its request")
        XCTAssertEqual(rows[Self.native(6)]?.model, "gemini-4-carbon")
        XCTAssertNil(rows[Self.native(3)]?.displayName, "no title stored: none shown")
        XCTAssertNil(rows[Self.native(4)]?.displayName, "a title with a control character is not used")
        // T3 releases a session without touching its thread row: the release
        // is the session's own change.
        XCTAssertEqual(rows[Self.native(5)]?.timestamps?.endedAt, Self.releasedAt)
        XCTAssertEqual(rows[Self.native(5)]?.timestamps?.lastActiveAt, Self.releasedAt)
        for row in reading.sessions where row.id != Self.native(5) { XCTAssertNil(row.timestamps?.endedAt) }
        for row in reading.sessions {
            XCTAssertNil(row.backendProvider, "no source reports the backend here")
            XCTAssertNil(row.contextUsed); XCTAssertNil(row.contextLimit); XCTAssertNil(row.contextFraction)
            XCTAssertNil(row.tokens, "statev2 is never a usage source")
            XCTAssertNil(row.costs)
            XCTAssertTrue(row.children.isEmpty)
        }
        XCTAssertNil(reading.rateLimits, "no limits source")
    }

    func testWithoutAnAgyProcessNothingIsPublishedAsWorking() throws {
        let fixture = try lifecycleFixture()
        let collector = AntigravityCollector.standard(home: fixture.home)
        let read = try collector.collect(processes: FixedProcessTable([Self.collectorProcess]), now: Self.t3Now)
        XCTAssertEqual(read.sessions.first { $0.id == Self.native(1) }?.status, "unknown")
        XCTAssertEqual(read.sessions.first { $0.id == Self.native(1) }?.operationalState, "unknown")
        XCTAssertEqual(read.sessions.first { $0.id == Self.native(5) }?.status, "dead", "an ended thread stays ended")
        // An unread process table proves nothing: T3's own state stands.
        let unread = try collector.collect(processes: FixedProcessTable([]), now: Self.t3Now)
        XCTAssertEqual(unread.sessions.first { $0.id == Self.native(1) }?.status, "working")
    }

    func testOldThreadsAbsentT3AndForeignInstancesPublishNothing() throws {
        let fixture = try lifecycleFixture()
        let collector = AntigravityCollector.standard(home: fixture.home)
        let later = Self.t3Now.addingTimeInterval(AntigravityCollector.rosterRecencyWindow + 3_600)
        XCTAssertEqual(try collector.collect(processes: bothProcesses, now: later).sessions, [])

        let empty = try home()
        XCTAssertEqual(try AntigravityCollector.standard(home: empty.home)
            .collect(processes: FixedProcessTable([Self.collectorProcess]), now: Self.t3Now).sessions, [])

        // Settings whose only Antigravity id now names another driver (T3's
        // default instance replaced) read no threads.
        _ = try settings(fixture, #"{"providerInstances":{"antigravity":{"driver":"codex"}}}"#)
        XCTAssertEqual(try collector.collect(processes: bothProcesses, now: Self.t3Now).sessions, [])
    }

    // MARK: Instance list (settings.json, driver field only)

    func testTheInstanceListReadsOnlyEachInstancesDriver() throws {
        let fixture = try home()
        let folder = T3AntigravityInstances.stateDirectory(home: fixture.home)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent("settings.json")
        XCTAssertEqual(T3AntigravityInstances.ids(settingsURL: url), ["antigravity"], "no settings: T3's default instance")

        func ids(_ json: String) throws -> [String]? {
            _ = try settings(fixture, json)
            return T3AntigravityInstances.ids(settingsURL: url)
        }
        XCTAssertEqual(try ids("{}"), ["antigravity"], "no instances saved: the default one")
        XCTAssertEqual(try ids(#"{"theme":"dark"}"#), ["antigravity"])
        // Every key but `driver` is dropped unread, whatever it holds.
        XCTAssertEqual(try ids(#"""
            {"providerInstances":{
              "work":{"driver":"antigravity","displayName":"Work","config":{"anything":["x",1]},"environment":[{"name":"A","value":"fixture"}]},
              "codex":{"driver":"codex"},
              "odd":{"driver":5},
              "flat":"antigravity",
              "none":{}}}
            """#), ["antigravity", "work"], "the default instance plus every entry whose driver is antigravity")
        XCTAssertEqual(try ids(#"{"providerInstances":{"antigravity":{"driver":"antigravity","enabled":false}}}"#), ["antigravity"])
        XCTAssertEqual(try ids(#"{"providerInstances":{"antigravity":{"driver":"codex"},"gem":{"driver":"antigravity"}}}"#), ["gem"],
                       "an entry under the default id with another driver replaces the default instance")
        XCTAssertEqual(try ids(#"{"providerInstances":{"antigravity":{"driver":"codex"}}}"#), [])

        // Anything T3 does not write is unread, never "no instances".
        XCTAssertNil(try ids("not json"))
        XCTAssertNil(try ids("[1,2]"))
        XCTAssertNil(try ids(#"{"providerInstances":["antigravity"]}"#))
        XCTAssertNil(try ids(String(repeating: " ", count: T3AntigravityInstances.maximumBytes) + "{}"), "over the size bound")
        try FileManager.default.removeItem(at: url)
        let target = try settings(fixture, "{}").deletingLastPathComponent().appendingPathComponent("real.json")
        try FileManager.default.moveItem(at: url, to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        XCTAssertNil(T3AntigravityInstances.ids(settingsURL: url), "a link is never followed")
    }

    func testThreadsOfEveryAntigravityInstanceAreReadAndUnreadSettingsNameTheTool() throws {
        let fixture = try lifecycleFixture([
            Self.providerThread(8, instance: "work"), Self.run(8, ordinal: 1, status: "running"), Self.session(8),
        ])
        let collector = AntigravityCollector.standard(home: fixture.home)
        var ids = Set(try collector.collect(processes: bothProcesses, now: Self.t3Now).sessions.map(\.id))
        XCTAssertFalse(ids.contains(Self.native(8)), "an instance T3's settings do not name is not read")

        _ = try settings(fixture, #"{"providerInstances":{"work":{"driver":"antigravity"}}}"#)
        ids = Set(try collector.collect(processes: bothProcesses, now: Self.t3Now).sessions.map(\.id))
        XCTAssertEqual(ids, Set([1, 2, 3, 4, 5, 6, 8].map(Self.native)))

        _ = try settings(fixture, "{")
        XCTAssertThrowsError(try collector.collect(processes: bothProcesses, now: Self.t3Now)) { error in
            XCTAssertEqual(error as? AntigravityCollector.ReadError, .settingsUnreadable)
        }
        // The pass names the tool as unread instead of publishing no rows.
        let state = CollectorState.collect(machineName: "Fixture", now: Self.t3Now, collectors: [collector],
                                           processes: bothProcesses)
        XCTAssertEqual(state.unreadProviders, ["antigravity"])
        XCTAssertTrue(state.sessions.isEmpty)
    }

    // MARK: Ended, end to end: T3 → collector → state.json → wire → the Mac's list

    /// The collector's own `state.json`, as the daemon writes it.
    private func publishedState(_ fixture: UsageFixtureHome, extra: [CollectorSession] = []) throws -> (raw: Data, reading: CollectorReading) {
        let reading = try AntigravityCollector.standard(home: fixture.home).collect(processes: bothProcesses, now: Self.t3Now)
        let raw = try CollectorState(machineName: "Fixture", generatedAt: Self.t3Now, sessions: reading.sessions + extra).encoded()
        return (raw, reading)
    }

    func testAStoppedSessionReachesTheMacListAsEndedAndIsNeverCounted() throws {
        let fixture = try lifecycleFixture()
        let (raw, reading) = try publishedState(fixture)
        XCTAssertEqual(reading.sessions.count, 6)

        // 1. The collector's document keeps the ended row (after the live
        //    ones) and counts only the five live rows.
        let document = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let rows = try XCTUnwrap(document["sessions"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 6)
        XCTAssertEqual(rows.last?["id"] as? String, Self.native(5))
        XCTAssertEqual(rows.last?["status"] as? String, "dead")
        XCTAssertEqual(rows.last?["lifecycle"] as? String, "ended")
        XCTAssertEqual(rows.filter { $0["status"] as? String == "dead" }.count, 1)
        let counts = try XCTUnwrap(document["counts"] as? [String: Int])
        XCTAssertEqual(counts["total"], 5, "the ended row is never in a total")
        XCTAssertEqual(counts["dead"], 0)
        XCTAssertEqual((document["providerCounts"] as? [String: [String: Int]])?["antigravity"]?["total"], 5)

        // 2. The peer wire carries it with its lifecycle, counts unchanged.
        let wire = try NetworkStateProjection.encode(raw, keepDisplayNames: false, platform: "linux")
        let projected = try XCTUnwrap(try JSONSerialization.jsonObject(with: wire) as? [String: Any])
        XCTAssertEqual((projected["counts"] as? [String: Int])?["total"], 5)
        let projectedRows = try XCTUnwrap(projected["sessions"] as? [[String: Any]])
        XCTAssertEqual(projectedRows.count, 6)
        XCTAssertEqual(projectedRows.last?["lifecycle"] as? String, "ended")

        // 3. The Mac decodes it; the section lists it as Ended, last, and no
        //    live consumer or header count sees it.
        let sessions = try PeerState.decode(wire).sessions
        XCTAssertEqual(sessions.count, 6)
        let visible = PeerRules.visibleSessions(sessions)
        let listed = PeerRules.listedSessions(sessions)
        XCTAssertEqual(visible.count, 5, "live consumers (Overview, counts, Blob World) never see it")
        XCTAssertFalse(visible.contains(where: \.isDead))
        XCTAssertEqual(listed.count, 6, "the section lists it")
        XCTAssertEqual(Array(listed.prefix(5)), visible, "live rows first, as before")
        let ended = try XCTUnwrap(listed.last)
        XCTAssertTrue(ended.isDead, "rendered as Ended (PeerSessionsView: isDead → Ended)")
        XCTAssertEqual(ended.lifecycle, .ended)
        XCTAssertEqual(ended.provider, "antigravity")
        XCTAssertEqual(ended.timestamps?.endedAt, Self.releasedAt)
        XCTAssertEqual(PeerRules.operationalAvailability(ended), .unavailable, "never ready or working in a header count")
        XCTAssertNil(PeerRules.lifecycleLabel(ended))
        XCTAssertEqual(PeerRules.sessions(listed, provider: .antigravity).count, 6)
        let ready = listed.filter { PeerRules.operationalAvailability($0) == .available }.count
        let working = listed.filter { PeerRules.operationalAvailability($0) == .working }.count
        XCTAssertEqual(ready + working, 5, "the section header counts only the live rows")
    }

    func testOnlyARowItsToolReportedEndedIsKept() throws {
        let fixture = try lifecycleFixture()
        // Another tool's tombstone and dead rows with any other lifecycle
        // are still left out, as before.
        let others = [
            CollectorSession(id: "claude-dead", provider: "claude", role: "session", status: "dead", children: []),
            { var row = CollectorSession(id: "odd-dead", provider: "antigravity", role: "session", status: "dead", children: [])
              row.lifecycle = "waiting"; return row }(),
            { var row = CollectorSession(id: "odd-ended", provider: "antigravity", role: "session", status: "available", children: [])
              row.lifecycle = "ended"; return row }(),
        ]
        let (raw, _) = try publishedState(fixture, extra: others)
        let document = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let ids = (document["sessions"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        XCTAssertFalse(ids.contains("claude-dead"))
        XCTAssertFalse(ids.contains("odd-dead"))
        XCTAssertTrue(ids.contains("odd-ended"), "a live status is live whatever the lifecycle says")
        XCTAssertEqual(ids.filter { $0 == Self.native(5) }.count, 1)
        XCTAssertEqual((document["counts"] as? [String: Int])?["total"], 6, "five live T3 rows plus the live odd one")

        // The Mac side applies the same rule to whatever arrives.
        func row(_ id: String, _ status: String, _ lifecycle: String?, operational: String? = nil) throws -> PeerSession {
            var object: [String: Any] = ["id": id, "provider": "antigravity", "status": status]
            if let lifecycle { object["lifecycle"] = lifecycle }
            if let operational { object["operationalState"] = operational }
            return try JSONDecoder().decode(PeerSession.self, from: JSONSerialization.data(withJSONObject: object))
        }
        let arriving = [try row("a", "dead", nil), try row("b", "dead", "finished"), try row("c", "dead", "ended"),
                        try row("d", "dead", "ended", operational: "free"), try row("e", "available", "idle")]
        XCTAssertEqual(PeerRules.listedSessions(arriving).map(\.id), ["e", "c"],
                       "only dead+ended, and never one that claims to be free")
    }

    func testEndedRowsOnlyTakeTheRoomTheLiveRowsLeave() {
        let live = Array(0..<10), ended = Array(100..<140)
        var publication = ExternalStateRules.rosterForPublication(live: live, reportedEnded: ended, budget: 12)
        XCTAssertEqual(publication.sessions, live + [100, 101])
        XCTAssertEqual(publication.counted, live, "ended rows are never counted")
        publication = ExternalStateRules.rosterForPublication(live: Array(0..<20), reportedEnded: ended, budget: 12)
        XCTAssertEqual(publication.sessions, Array(0..<12), "live rows first; no room, no ended rows")
        XCTAssertEqual(publication.counted.count, 20)
        publication = ExternalStateRules.rosterForPublication(live: [], reportedEnded: ended)
        XCTAssertEqual(publication.sessions, Array(100..<(100 + DomainTiming.Peer.displayCap)),
                       "at most what the Mac can show")
        XCTAssertLessThanOrEqual(publication.sessions.count, DomainTiming.Peer.publishedSessionBudget)
        XCTAssertEqual(ExternalStateRules.rosterForPublication(live: live, reportedEnded: [Int]()).sessions,
                       ExternalStateRules.rosterForPublication(live: live).sessions, "nothing ended: as before")

        // Newest first on both sides.
        let base = Self.t3Now
        let sessions = (0..<3).map { n -> CollectorSession in
            var row = CollectorSession(id: "e\(n)", provider: "antigravity", role: "session", status: "dead",
                                       timestamps: CollectorTimestamps(lastActiveAt: base, endedAt: base.addingTimeInterval(Double(n) * 60)),
                                       children: [])
            row.lifecycle = "ended"
            return row
        }
        XCTAssertEqual(CollectorState.reportedEnded(sessions).map(\.id), ["e2", "e1", "e0"])
    }

    // MARK: Lifecycle labels on the Mac

    func testAnApprovalPromptAndACompletedRunReadDifferentlyOnTheMac() throws {
        let fixture = try lifecycleFixture()
        let (raw, reading) = try publishedState(fixture)
        let wire = try NetworkStateProjection.encode(raw, keepDisplayNames: false, platform: "linux")
        let decoded = try PeerState.decode(wire).sessions
        // The wire pseudonymizes ids and keeps the order: pair by position.
        let document = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let order = (document["sessions"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        XCTAssertEqual(Set(order), Set(reading.sessions.map(\.id)))
        let rows = Dictionary(uniqueKeysWithValues: zip(order, decoded).map { ($0, $1) })
        let all = (1...6).map(Self.native)
        XCTAssertEqual(all.map { rows[$0]?.lifecycle }, [.working, .waiting, .finished, .failed, .ended, .idle])
        XCTAssertEqual(all.map { rows[$0].flatMap(PeerRules.lifecycleLabel) },
                       [nil, "Waiting for you", "Completed", "Failed", nil, "Idle"])
        XCTAssertEqual(all.map { rows[$0]?.liveSnapshot.availabilityLabel },
                       ["Working", "Waiting for you", "Completed", "Failed", "Ended", "Idle"])
        XCTAssertEqual(all.map { rows[$0]?.status }, ["working", "available", "available", "available", "dead", "available"],
                       "the roster status older readers use is unchanged")

        // Only known values cross the wire; a wrong type decodes as absent.
        let odd = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "generatedAt": "2026-11-14T10:30:00Z",
            "sessions": [["id": "x", "provider": "antigravity", "status": "available", "lifecycle": "bogus"],
                         ["id": "y", "provider": "antigravity", "status": "available", "lifecycle": "waiting"]]])
        let projected = try JSONSerialization.jsonObject(with: NetworkStateProjection.encode(odd, platform: "linux")) as? [String: Any]
        let projectedRows = try XCTUnwrap(projected?["sessions"] as? [[String: Any]])
        XCTAssertEqual(projectedRows.count, 2)
        XCTAssertNil(projectedRows.first?["lifecycle"])
        XCTAssertEqual(projectedRows.last?["lifecycle"] as? String, "waiting")
        let typed = try JSONDecoder().decode(PeerSession.self, from: Data(#"{"id":"z","status":"available","lifecycle":5}"#.utf8))
        XCTAssertNil(typed.lifecycle)
        XCTAssertEqual(typed.liveSnapshot.availabilityLabel, "Available")
        // An unknown or agents-busy status is never turned into a lifecycle claim.
        XCTAssertNil(SessionLifecycle.availabilityLabel(status: "unknown", operationalState: "unknown", lifecycle: .waiting))
        XCTAssertNil(SessionLifecycle.availabilityLabel(status: "available", operationalState: "agentsWorking", lifecycle: .idle))
    }
}
