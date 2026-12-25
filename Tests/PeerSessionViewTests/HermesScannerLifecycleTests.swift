import Foundation
import Darwin
import SQLite3
import XCTest
import ClaudeVisualizerCore
import VisualizerTestSupport
@testable import ClaudeVisualizer

/// Drives the actual scanner actor, SQL reader, materializer and exporter against
/// disposable metadata only. Process observations and prompt persistence are the
/// only substituted owners; no real provider process/database/defaults are read.
final class HermesScannerLifecycleTests: XCTestCase {
    private final class Processes: @unchecked Sendable {
        let lock = NSLock()
        var value: Set<String>? = ["fixture"]
        var first = true
        var entered: DispatchSemaphore?
        var release: DispatchSemaphore?
        func set(_ value: Set<String>?) {
            lock.lock(); self.value = value; lock.unlock()
        }
        func read(_ known: Set<String>) -> Set<String>? {
            lock.lock()
            let block = first; first = false
            let result = value
            lock.unlock()
            if block, let entered, let release {
                entered.signal()
                _ = release.wait(timeout: .now() + 10)
            }
            return result.map { $0.intersection(known) }
        }
    }

    private struct Fixture {
        let root: URL
        let profile: URL
        var db: URL { profile.appendingPathComponent("state.db") }
        var config: URL { profile.appendingPathComponent("config.yaml") }
        var samples: URL { root.appendingPathComponent("isolated-prompt-samples.json") }
        func execute(_ sql: String) throws {
            var handle: OpaquePointer?
            XCTAssertEqual(sqlite3_open(db.path, &handle), SQLITE_OK)
            defer { sqlite3_close(handle) }
            var error: UnsafeMutablePointer<CChar>?
            let result = sqlite3_exec(handle, sql, nil, nil, &error)
            let text = error.map { String(cString: $0) } ?? "SQLite error"
            sqlite3_free(error)
            guard result == SQLITE_OK else { throw NSError(domain: text, code: Int(result)) }
        }
        func scanner(processes: Processes, failAdmissionQuery: Bool = false) -> HermesProviderScanService {
            HermesProviderScanService(profileDiscoveryURL: root.appendingPathComponent("profiles"),
                gatewayProfileReader: { processes.read($0) }, promptSampleStorageURL: samples,
                recordQuery: { url, sql in
                    guard !failAdmissionQuery || !sql.contains("FROM session_admissions a") else { return nil }
                    return ReadOnlySQLiteQuery.query(databaseURL: url, sql: sql)
                })
        }

        func lockGateway(_ peer: HermesIdentifyFixture, startOffset: Int = 0) throws {
            let lock: [String: Any] = ["kind": "hermes-gateway", "pid": peer.pid,
                "start_time": peer.startTime + startOffset, "hermes_home": profile.path]
            try JSONSerialization.data(withJSONObject: lock).write(to: profile.appendingPathComponent("gateway.lock"))
        }
    }

    private func fixture(now: Date, count: Int = 3) throws -> Fixture {
        let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
        let root = scratch.appendingPathComponent("scanner-lifecycle-" + UUID().uuidString)
        let fixture = Fixture(root: root, profile: root.appendingPathComponent("profiles/fixture"))
        try FileManager.default.createDirectory(at: fixture.profile, withIntermediateDirectories: true)
        try "model:\n  default: fixture-model\n  provider: openai\n  context_length: 8192\n".write(to: fixture.config, atomically: true, encoding: .utf8)
        // Derive columns from the real query rather than freezing a test copy.
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: repo.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Services/HermesProviderScanService.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private static let sessionMetadataSelection ="))
        let end = try XCTUnwrap(source.range(of: "private static let sessionMetadataQuery", range: start.upperBound..<source.endIndex))
        let metadata = String(source[start.upperBound..<end.lowerBound])
        let expression = try NSRegularExpression(pattern: #"\bs\.([a-z_]+)"#)
        let columns = Set(expression.matches(in: metadata, range: NSRange(metadata.startIndex..., in: metadata)).map {
            String(metadata[Range($0.range(at: 1), in: metadata)!])
        }).union(["archived", "end_reason"])
        try fixture.execute("CREATE TABLE sessions (" + columns.sorted().map { "\"\($0)\"" }.joined(separator: ",") + "); CREATE TABLE gateway_routing(entry_json TEXT); CREATE TABLE messages(id INTEGER, session_id TEXT, role TEXT, content TEXT, timestamp REAL, tool_name TEXT, tool_calls TEXT, compacted INTEGER DEFAULT 0, active INTEGER DEFAULT 1, display_kind TEXT);")
        for index in 1...count {
            let at = now.timeIntervalSince1970
            try fixture.execute("INSERT INTO sessions(id,profile_name,source,title,started_at,last_activity_at,last_activity_description,model,input_tokens,output_tokens,cache_read_tokens,cache_write_tokens,api_call_count,archived) VALUES ('root-\(index)','fixture','telegram','Same title',\(at-20),\(at-1),'executing tool: Read','model-\(index)',\(index*100),10,0,0,1,0); INSERT INTO gateway_routing VALUES ('{\"session_id\":\"root-\(index)\",\"last_prompt_tokens\":\(index*1000)}');")
        }
        return fixture
    }

    private func addTurnLeases(_ f: Fixture, now: Date, parent: Bool) throws {
        let at = now.timeIntervalSince1970
        try f.execute("CREATE TABLE session_turn_leases(conversation_id TEXT PRIMARY KEY, holder TEXT NOT NULL, acquired_at REAL NOT NULL, expires_at REAL NOT NULL); INSERT INTO sessions(id,profile_name,source,parent_session_id,started_at,last_activity_at,last_activity_description,input_tokens,archived) VALUES ('child','fixture','subagent','root-1',\(at-10),\(at-1),'receiving stream response',1,0); INSERT INTO session_turn_leases VALUES ('child','pid=123:turn=child:platform=subagent',\(at-10),\(at+300));")
        if parent {
            try f.execute("INSERT INTO session_turn_leases VALUES ('root-1','pid=123:turn=root-1:platform=telegram',\(at-20),\(at+300));")
        }
    }

    @MainActor
    private func assertTurnState(_ snapshots: [HermesProviderScanService.Snapshot], parentWorking: Bool, fixture f: Fixture) throws {
        let sessions = HermesProviderScanService.materialize(snapshots, machineID: "fixture-machine")
        let session = try XCTUnwrap(sessions.first)
        XCTAssertEqual(session.currentTaskIsActive, parentWorking, "the parent's own turn owns native Working")
        XCTAssertEqual(session.subagents.first?.isActive, true, "children retain their own state")
        let target = f.root.appendingPathComponent("state.json")
        let blob = f.root.appendingPathComponent("blob.json")
        ExternalStateExporter(outputURL: target, blobWorldOutputURL: blob).export(
            claudeSessions: [], codexSessions: [], hermesSessions: sessions, claudeRateLimits: nil, codexRateLimits: nil,
            claudeWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0), codexWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0))
        let bytes = try Data(contentsOf: target)
        XCTAssertEqual(try namedExport(from: target), try Data(contentsOf: blob), "the named web and Blob World views share native state")
        let state = try PeerState.decode(NetworkStateProjection.encode(bytes))
        let remote = try XCTUnwrap(state.sessions.first)
        XCTAssertEqual(remote.status, parentWorking ? "working" : "available")
        XCTAssertEqual(remote.operationalState, parentWorking ? "working" : "agentsWorking")
        XCTAssertEqual(remote.children?.first?.status, "working")
        XCTAssertEqual(PeerRules.operationalAvailability(remote), parentWorking ? .working : .available)
        if let directory = ProcessInfo.processInfo.environment["VISUALIZER_HERMES_TURN_FIXTURES"] {
            let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!).standardizedFileURL
            let output = URL(fileURLWithPath: directory).standardizedFileURL
            XCTAssertTrue(output.path.hasPrefix(scratch.path + "/"))
            if output.path.hasPrefix(scratch.path + "/") {
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                try bytes.write(to: output.appendingPathComponent(parentWorking ? "working.json" : "idle.json"), options: .atomic)
            }
        }
    }

    @MainActor
    func testParentTurnLeaseSurvivesChildHeartbeatOverwrite() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addTurnLeases(f, now: now, parent: true)
        try f.execute("UPDATE sessions SET last_activity_description='delegate_task: subagent receiving stream response (iteration 14/300)' WHERE id='root-1';")
        let snapshots = await f.scanner(processes: Processes()).scan(now: now)
        try assertTurnState(snapshots, parentWorking: true, fixture: f)
    }

    @MainActor
    func testOnlyChildLeaseCannotWakeIdleParentFromLateActivityLabels() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addTurnLeases(f, now: now, parent: false)
        let scanner = f.scanner(processes: Processes())
        // Includes the sampled heartbeat wordings plus a late ordinary label:
        // no child/background activity is authority for a parent's live turn.
        for label in ["", "delegate_task: subagent running terminal (iteration 5/300)",
                      "delegate_task: subagent waiting for non-streaming API response (iteration 22/300)",
                      "API call #9 completed", "tool completed: delegate_task (0.1s)"] {
            try f.execute("UPDATE sessions SET last_activity_description='\(label)' WHERE id='root-1';")
            try assertTurnState(await scanner.scan(now: now), parentWorking: false, fixture: f)
        }
    }

    private func walAdmission(_ f: Fixture) throws -> HermesIdentifyFixture {
        try f.execute("""
            PRAGMA journal_mode=WAL;
            ALTER TABLE sessions ADD runtime_generation INTEGER NOT NULL DEFAULT 0;
            CREATE TABLE runtime_epoch(singleton INTEGER PRIMARY KEY, epoch INTEGER, instance_id TEXT);
            INSERT INTO runtime_epoch VALUES (1, 9, 'fixture-owner');
            CREATE TABLE session_admissions(target_session_id TEXT, status TEXT, owner_epoch INTEGER, generation INTEGER);
            INSERT INTO session_admissions VALUES ('root-1','started',9,0);
            CREATE TABLE session_turn_leases(conversation_id TEXT PRIMARY KEY, holder TEXT, acquired_at REAL, expires_at REAL);
            UPDATE sessions SET last_activity_description='' WHERE id='root-1';
            """)
        let peer = try HermesIdentifyFixture(home: f.profile, instanceID: "fixture-owner", epoch: 9, served: [f.profile])
        do { try f.lockGateway(peer) } catch { peer.stop(); throw error }
        return peer
    }

    func testAdmissionSurvivesUnrelatedWALCommitDuringIdentify() async throws {
        try await admissionDuringIdentify(lateFirstReplies: false)
    }

    /// A loaded runner can answer after the scanner's identify deadline. That
    /// scan never read the reply, so its row proves nothing about the commit
    /// made during identify; the check repeats it. Here the first reply of
    /// every step comes too late.
    func testAdmissionCheckRepeatsAScanThatMissedTheIdentifyReply() async throws {
        try await admissionDuringIdentify(lateFirstReplies: true)
    }

    private func admissionDuringIdentify(lateFirstReplies: Bool) async throws {
        let now = Date()
        let f = try fixture(now: now, count: 2)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let peer = try walAdmission(f)
        defer { peer.stop() }
        // Hold the WAL open while the disposable peer writes on its own connection.
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(f.db.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        XCTAssertEqual(sqlite3_exec(writer, "SELECT COUNT(*) FROM sessions", nil, nil, nil), SQLITE_OK)
        let scanner = f.scanner(processes: Processes())
        var answered = peer.replies.count
        /// One scan whose identify reply the scanner read, with the fixture's
        /// account of that reply. Every scan here makes exactly one identify
        /// request. `arm` runs before each attempt.
        func status(_ seconds: Double, arm: (_ retry: Bool) async throws -> Void = { _ in })
            async throws -> (state: HermesSessionRules.ProfileStatus?, reply: HermesIdentifyFixture.Reply) {
            var attempts = 0
            while true {
                attempts += 1
                if lateFirstReplies && attempts == 1 {
                    // Well past the scanner's reply deadline.
                    try peer.delayNextReplies(1, by: 0.4)
                }
                try await arm(attempts > 1)
                let state = await scanner.scan(now: now.addingTimeInterval(seconds))
                    .first { $0.row.sessionID == "root-1" }?.row.status
                answered += 1
                let reply = try peer.reply(answered)
                if reply.delivered {
                    if lateFirstReplies {
                        XCTAssertGreaterThan(attempts, 1, "a reply after the deadline was read")
                    }
                    return (state, reply)
                }
                guard attempts < 5 else {
                    throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "every identify reply came too late"])
                }
            }
        }
        let before = try await status(0)
        XCTAssertEqual(before.state, .working)
        let unrelated = "UPDATE sessions SET input_tokens=input_tokens+10,last_activity_at=last_activity_at+1 WHERE id='root-2'"
        // Force a full scan, then make the WAL move again during its identify.
        // After a fixture commit, write from another process: a writer in this
        // process can be writing to a WAL that is gone.
        let overlap = try await status(1) { retry in
            if retry { try peer.commitNow(database: f.db, sql: unrelated) } else { try f.execute(unrelated) }
            try peer.commitBeforeNextReply(database: f.db, sql: unrelated)
        }
        XCTAssertTrue(overlap.reply.committed)
        XCTAssertEqual(overlap.state, .working, "another session's commit must not interrupt Working")
        let after = try await status(2)
        XCTAssertEqual(after.state, .working)
        let cachedOverlap = try await status(3) { retry in
            // A missed attempt rebuilt the scan: warm the fast path again.
            if retry {
                let warm = try await status(3)
                XCTAssertEqual(warm.state, .working)
            }
            try peer.commitBeforeNextReply(database: f.db, sql: unrelated)
        }
        XCTAssertTrue(cachedOverlap.reply.committed)
        XCTAssertEqual(cachedOverlap.state, .working, "a write during the fast-path owner check must also preserve Working")
        let warm = try await status(4)
        XCTAssertEqual(warm.state, .working)
        let settled = try await status(5) { retry in
            // A missed attempt has already settled the turn: start it again,
            // which also forces a full scan.
            if retry {
                try peer.commitNow(database: f.db, sql: "UPDATE session_admissions SET status='started'")
            } else {
                try f.execute(unrelated)
            }
            try peer.commitBeforeNextReply(database: f.db, sql: "UPDATE session_admissions SET status='terminal'")
        }
        XCTAssertTrue(settled.reply.committed)
        XCTAssertEqual(settled.state, .idle, "a real settlement during identify must still clear Working")
        XCTAssertEqual(peer.replies.count, answered, "one identify request per scan")
    }

    func testQuietAdmissionKeepsUnchangedPollFastPath() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 130)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let peer = try walAdmission(f)
        defer { peer.stop() }
        let scanner = f.scanner(processes: Processes())
        let first = await scanner.scanGeneration(now: now, processTable: [])
        XCTAssertEqual(first.snapshots.first { $0.row.sessionID == "root-1" }?.row.status, .working)
        let before = await scanner.workCounts
        var revisions = Set([first.revision])
        for i in 1...20 {
            let poll = await scanner.scanGeneration(now: now.addingTimeInterval(Double(i)), processTable: [])
            revisions.insert(poll.revision)
            XCTAssertEqual(poll.snapshots.first { $0.row.sessionID == "root-1" }?.row.status, .working)
        }
        let after = await scanner.workCounts
        XCTAssertEqual(revisions, [first.revision])
        XCTAssertEqual(after.generations - before.generations, 0, "20 quiet polls must rebuild zero times")
        XCTAssertEqual(after.recordReads - before.recordReads, 0)
        // A live owner can withdraw service without a database or lock write.
        try peer.publish(epoch: 9, served: [])
        let withdrawn = await scanner.scanGeneration(now: now.addingTimeInterval(21), processTable: [])
        XCTAssertEqual(withdrawn.snapshots.first { $0.row.sessionID == "root-1" }?.row.status, .idle)
        XCTAssertNotEqual(withdrawn.revision, first.revision)
        try peer.publish(epoch: 9, served: [f.profile])
        let restored = await scanner.scanGeneration(now: now.addingTimeInterval(22), processTable: [])
        XCTAssertEqual(restored.snapshots.first { $0.row.sessionID == "root-1" }?.row.status, .working)
        XCTAssertNotEqual(restored.revision, withdrawn.revision)
        try f.execute("UPDATE session_admissions SET status='terminal'")
        let settled = await scanner.scanGeneration(now: now.addingTimeInterval(23), processTable: [])
        XCTAssertEqual(settled.snapshots.first { $0.row.sessionID == "root-1" }?.row.status, .idle)
        XCTAssertNotEqual(settled.revision, restored.revision)
    }

    @MainActor
    func testGatewayAdmissionStaysWorkingAcrossApprovalAndLeaseRelease() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addTurnLeases(f, now: now, parent: true)
        let peer = try HermesIdentifyFixture(home: f.profile, instanceID: "fixture-owner", epoch: 9, served: [f.profile])
        defer { peer.stop() }
        try f.lockGateway(peer)
        try f.execute("""
            ALTER TABLE sessions ADD runtime_generation INTEGER NOT NULL DEFAULT 0;
            UPDATE sessions SET runtime_generation=6 WHERE id='root-1';
            CREATE TABLE runtime_epoch(singleton INTEGER PRIMARY KEY, epoch INTEGER, instance_id TEXT);
            INSERT INTO runtime_epoch VALUES (1, 9, 'fixture-owner');
            CREATE TABLE session_admissions(target_session_id TEXT, status TEXT, owner_epoch INTEGER, generation INTEGER);
            INSERT INTO session_admissions VALUES ('root-1','started',9,6);
            UPDATE sessions SET last_activity_description='waiting for user approval (10s elapsed)' WHERE id='root-1';
            """)
        let processes = Processes()
        let scanner = f.scanner(processes: processes)
        try assertTurnState(await scanner.scan(now: now), parentWorking: true, fixture: f)
        // Approval resolution and helper lease release are not gateway settlement.
        // The activity detail can clear while the durable admission is still started.
        try f.execute("DELETE FROM session_turn_leases WHERE conversation_id='root-1'; UPDATE sessions SET last_activity_description='' WHERE id='root-1';")
        try assertTurnState(await scanner.scan(now: now.addingTimeInterval(1)), parentWorking: true, fixture: f)
        // No message write / activity timestamp advance on settlement is required.
        try f.execute("UPDATE session_admissions SET status='terminal';")
        try assertTurnState(await scanner.scan(now: now.addingTimeInterval(2)), parentWorking: false, fixture: f)
        for statement in ["UPDATE session_admissions SET status='queued'", "UPDATE session_admissions SET status='unknown'", "UPDATE session_admissions SET status='started',owner_epoch=8", "UPDATE session_admissions SET owner_epoch=9,generation=5"] {
            try f.execute(statement + ";")
            try assertTurnState(await scanner.scan(now: now.addingTimeInterval(3)), parentWorking: false, fixture: f)
        }
        try f.execute("UPDATE session_admissions SET generation=6;")
        try assertTurnState(await scanner.scan(now: now.addingTimeInterval(4)), parentWorking: true, fixture: f)
        // No DB or lock changes: ownership is checked even on a warm scan.
        try peer.publish(epoch: 10, served: [f.profile])
        try assertTurnState(await scanner.scan(now: now.addingTimeInterval(5)), parentWorking: false, fixture: f)
        try peer.publish(epoch: 9, served: [])
        try assertTurnState(await scanner.scan(now: now.addingTimeInterval(6)), parentWorking: false, fixture: f)
        try peer.publish(epoch: 9, served: [f.profile])
        try assertTurnState(await scanner.scan(now: now.addingTimeInterval(7)), parentWorking: true, fixture: f)
        let optionalReadFailed = await f.scanner(processes: processes, failAdmissionQuery: true).scan(now: now.addingTimeInterval(7))
        try assertTurnState(optionalReadFailed, parentWorking: false, fixture: f)
        XCTAssertEqual(optionalReadFailed.first?.hasAuthoritativeOperationalStatus, true)
        try f.lockGateway(peer, startOffset: -1000)
        try assertTurnState(await scanner.scan(now: now.addingTimeInterval(8)), parentWorking: false, fixture: f)
        try FileManager.default.removeItem(at: f.profile.appendingPathComponent("gateway.lock"))
        processes.set([])
        let stopped = await scanner.scan(now: now.addingTimeInterval(9))
        XCTAssertEqual(stopped.first?.row.status, .offline, "a dead gateway's last admission must not advertise work")
    }

    func testReviewInterruptedRuntimeTableMigrationPreservesLegacyRow() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let peer = try HermesIdentifyFixture(home: f.profile, instanceID: "fixture-owner", epoch: 1, served: [f.profile])
        defer { peer.stop() }
        try f.lockGateway(peer)
        let scanner = f.scanner(processes: Processes())
        let legacy = await scanner.scan(now: now)
        XCTAssertEqual(legacy.first?.row.status, .working)
        // This is the committed schema between the Hermes SCHEMA_SQL script
        // creating the tables and _reconcile_columns adding runtime_generation.
        try f.execute("""
            CREATE TABLE runtime_epoch(singleton INTEGER PRIMARY KEY CHECK (singleton=1),epoch INTEGER NOT NULL CHECK (epoch>0),instance_id TEXT NOT NULL);
            CREATE TABLE session_admissions(seq INTEGER PRIMARY KEY AUTOINCREMENT,admission_id TEXT NOT NULL UNIQUE,request_id TEXT NOT NULL,principal_id TEXT NOT NULL,target_session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE RESTRICT,lineage_json TEXT NOT NULL,payload_json TEXT NOT NULL,payload_digest TEXT NOT NULL,intent TEXT NOT NULL CHECK (intent IN ('queue','steer','redirect')),status TEXT NOT NULL CHECK (status IN ('queued','started','unknown','terminal')),outcome TEXT,owner_epoch INTEGER,generation INTEGER,UNIQUE(principal_id,target_session_id,request_id),CHECK(status!='started' OR (owner_epoch IS NOT NULL AND generation IS NOT NULL)));
            CREATE INDEX session_admissions_pending ON session_admissions(target_session_id,status,seq);
            """)
        let warm = await scanner.scan(now: now.addingTimeInterval(181))
        XCTAssertEqual(warm.first?.row.status, .idle)
        XCTAssertEqual(warm.first?.hasAuthoritativeOperationalStatus, true)
        let cold = await f.scanner(processes: Processes()).scan(now: now)
        XCTAssertEqual(cold.first?.row.status, .working)
        try f.execute("""
            ALTER TABLE sessions ADD COLUMN runtime_generation INTEGER NOT NULL DEFAULT 0;
            INSERT INTO runtime_epoch VALUES (1,1,'fixture-owner');
            INSERT INTO session_admissions (admission_id,request_id,principal_id,target_session_id,lineage_json,payload_json,payload_digest,intent,status,owner_epoch,generation)
                 VALUES ('admit','request','principal','root-1','{}','{}','fixture','queue','started',1,0);
            """)
        let recovered = await scanner.scan(now: now.addingTimeInterval(182))
        XCTAssertEqual(recovered.first?.row.sessionID, "root-1")
        XCTAssertEqual(recovered.first?.row.status, .working)
    }

    func testReviewParkedProfileCannotBorrowReplacementGatewayProcess() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.execute("""
            ALTER TABLE sessions ADD runtime_generation INTEGER NOT NULL DEFAULT 0;
            UPDATE sessions SET runtime_generation=6,last_activity_description='' WHERE id='root-1';
            CREATE TABLE runtime_epoch(singleton INTEGER PRIMARY KEY, epoch INTEGER, instance_id TEXT);
            INSERT INTO runtime_epoch VALUES (1, 9, 'dead-owner');
            CREATE TABLE session_admissions(target_session_id TEXT, status TEXT, owner_epoch INTEGER, generation INTEGER);
            INSERT INTO session_admissions VALUES ('root-1','started',9,6);
            CREATE TABLE session_turn_leases(conversation_id TEXT PRIMARY KEY, holder TEXT, acquired_at REAL, expires_at REAL);
            """)
        let processes = Processes()
        processes.set([])
        let scanner = f.scanner(processes: processes)
        let dead = await scanner.scan(now: now)
        XCTAssertEqual(dead.first?.row.status, .offline)
        // The shared replacement's identify reply excludes the parked home.
        let replacement = try HermesIdentifyFixture(home: f.root, instanceID: "replacement", epoch: 1, served: [f.root])
        defer { replacement.stop() }
        try f.lockGateway(replacement)
        let parked = await scanner.scan(now: now.addingTimeInterval(10_000))
        XCTAssertNotEqual(parked.first?.row.status, .working, "a live replacement process cannot prove the dead owner's admission")
    }

    @MainActor
    func testTurnLeaseExpiryReleaseAndMissingTableFallback() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addTurnLeases(f, now: now, parent: true)
        let scanner = f.scanner(processes: Processes())
        let active = await scanner.scan(now: now)
        XCTAssertEqual(active.first?.row.status, .working)
        try f.execute("UPDATE session_turn_leases SET expires_at=\(now.timeIntervalSince1970) WHERE conversation_id='root-1';")
        let expired = await scanner.scan(now: now)
        XCTAssertEqual(expired.first?.row.status, .idle, "expired leases never advertise work")
        try f.execute("DELETE FROM session_turn_leases WHERE conversation_id='root-1';")
        let released = await scanner.scan(now: now)
        XCTAssertEqual(released.first?.row.status, .idle, "release is visible even with a recent non-heartbeat label")
        try f.execute("DROP TABLE session_turn_leases;")
        let legacy = await scanner.scan(now: now)
        XCTAssertEqual(legacy.first?.row.status, .working, "older stock Hermes retains activity-based fallback")
        try f.execute("UPDATE sessions SET last_activity_description='delegate_task: subagent 2 working' WHERE id='root-1';")
        let legacyChildOnly = await scanner.scan(now: now)
        XCTAssertEqual(legacyChildOnly.first?.row.status, .idle)
    }

    @MainActor
    func testTurnLeaseFollowsCompressionButNeverDelegationOrReset() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addTurnLeases(f, now: now, parent: true)
        let at = now.timeIntervalSince1970
        try f.execute("UPDATE sessions SET ended_at=\(at-2),end_reason='compression' WHERE id='root-1'; INSERT INTO sessions(id,profile_name,source,parent_session_id,started_at,last_activity_at,last_activity_description,input_tokens,archived) VALUES ('continued','fixture','telegram','root-1',\(at-1),\(at),'delegate_task: subagent 1 working',1,0); UPDATE gateway_routing SET entry_json='{\"session_id\":\"continued\"}';")
        let scanner = f.scanner(processes: Processes())
        let continued = await scanner.scan(now: now)
        XCTAssertEqual(continued.first?.row.status, .working, "lease key is the compression ancestor, not the current segment")
        try f.execute("UPDATE sessions SET end_reason='session_reset' WHERE id='root-1';")
        let reset = await scanner.scan(now: now)
        XCTAssertEqual(reset.first?.row.status, .idle, "reset cannot borrow a predecessor's lease")
    }

    @MainActor
    func testEmptyRoutedConversationIsNeverPublishedButMessageOnlyConversationIs() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.execute("UPDATE sessions SET input_tokens=0, output_tokens=0, api_call_count=0; UPDATE gateway_routing SET entry_json='{\"session_id\":\"root-1\"}';")
        let scanner = f.scanner(processes: Processes())
        let empty = await scanner.scanGeneration(now: now)
        XCTAssertTrue(empty.snapshots.isEmpty, "routing and activity without messages/tokens are not a conversation")
        XCTAssertEqual(empty.accounting.count, 1, "hiding rows never suppresses accounting")
        try f.execute("INSERT INTO messages(id,session_id,role,timestamp) VALUES (1,'root-1','user',\(now.timeIntervalSince1970));")
        let populated = await scanner.scan(now: now.addingTimeInterval(1))
        XCTAssertEqual(populated.count, 1, "one message is sufficient even before token telemetry")
    }

    @MainActor
    func testUnroutedWorkerAvailableForExactlyOneHour() async throws {
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.execute("DELETE FROM gateway_routing; UPDATE sessions SET source='cli',last_activity_description='',last_activity_at=\(now.timeIntervalSince1970-3600);")
        let scanner = f.scanner(processes: Processes())
        let available = await scanner.scan(now: now)
        XCTAssertEqual(available.count, 1)
        XCTAssertEqual(available.first?.row.status, .idle)
        let expired = await scanner.scan(now: now.addingTimeInterval(1))
        XCTAssertTrue(expired.isEmpty)
        XCTAssertEqual(HermesSessionRules.defaultActiveWindow, 180)
    }

    @MainActor
    func testChatResetOrderingNeverPublishesTwoRows() async throws {
        let now = Date()
        for ended in [false, true] {
            for route in ["root-1", "reset"] {
                let f = try fixture(now: now, count: 1)
                defer { try? FileManager.default.removeItem(at: f.root) }
                // A truncated older lineage was the real flash shape: both rows unresolved.
                try f.execute("UPDATE sessions SET parent_session_id='missing-history'; INSERT INTO sessions(id,profile_name,source,parent_session_id,started_at,last_activity_at,input_tokens,archived) VALUES ('reset','fixture','telegram','root-1',\(now.timeIntervalSince1970),\(now.timeIntervalSince1970),1,0); UPDATE gateway_routing SET entry_json='{\"session_id\":\"\(route)\"}';")
                if ended { try f.execute("UPDATE sessions SET ended_at=\(now.timeIntervalSince1970),end_reason='session_reset' WHERE id='root-1';") }
                let rows = await f.scanner(processes: Processes()).scan(now: now)
                XCTAssertEqual(rows.count, 1, "route=\(route), ended=\(ended)")
                if route == "reset" || ended { XCTAssertEqual(rows.first?.row.sessionID, "reset") }
            }
        }
    }

    @MainActor
    func testResetDetailsExcludeProfileHistoryAndRetainAllProvenAgents() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 2)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.execute("UPDATE sessions SET ended_at=\(now.timeIntervalSince1970-1),end_reason='session_reset',cache_read_tokens=9999 WHERE id='root-1'; UPDATE sessions SET cache_read_tokens=7777 WHERE id='root-2'; INSERT INTO sessions(id,profile_name,source,parent_session_id,started_at,last_activity_at,input_tokens,cache_read_tokens,archived) VALUES ('current','fixture','telegram','root-1',\(now.timeIntervalSince1970),\(now.timeIntervalSince1970),1,3,0); DELETE FROM gateway_routing; INSERT INTO gateway_routing VALUES ('{\"session_id\":\"current\"}'); INSERT INTO messages(id,session_id,role,timestamp,tool_name) VALUES (1,'root-1','tool',1,'OldTool'),(2,'current','tool',2,'CurrentTool');")
        for index in 1...30 {
            try f.execute("INSERT INTO sessions(id,profile_name,source,parent_session_id,started_at,ended_at,last_activity_at,input_tokens,cache_read_tokens,tool_call_count,archived) VALUES ('agent-\(index)','fixture','subagent','current',\(now.timeIntervalSince1970-Double(100-index)),\(now.timeIntervalSince1970-1),\(now.timeIntervalSince1970-1),1,2,1,0);")
        }
        try f.execute("INSERT INTO sessions(id,profile_name,source,parent_session_id,started_at,ended_at,input_tokens,archived) VALUES ('old-agent','fixture','subagent','root-1',1,2,1,0);")
        // More than the metadata history limit: the conversation's older agents
        // must come from its ancestry-scoped descendant sweep, not profile recency.
        for index in 1...120 {
            try f.execute("INSERT INTO sessions(id,profile_name,source,started_at,ended_at,last_activity_at,archived) VALUES ('unrelated-\(index)','fixture','cli',\(now.timeIntervalSince1970),\(now.timeIntervalSince1970),\(now.timeIntervalSince1970),0);")
        }
        let rows = await f.scanner(processes: Processes()).scan(now: now)
        let materialized = HermesProviderScanService.materialize(rows, machineID: "fixture-machine")
        let current = try XCTUnwrap(materialized.first { $0.hermesConversationTitle == "telegram" })
        XCTAssertEqual(current.subagents.count, 30, "no silent 24-agent history cap")
        XCTAssertEqual(current.subagents.first?.id, "agent-30", "newest first")
        XCTAssertFalse(current.subagents.contains { $0.id == "old-agent" })
        XCTAssertEqual(current.totalCacheRead, 63, "current chain and its descendants only")
        XCTAssertEqual(current.toolCounts, ["CurrentTool": 1])
        XCTAssertEqual(current.authoritativeToolCallCount, 31)
    }

    @MainActor
    func testEmptyResetCannotBorrowOldChatContextOrEmitARecentEvent() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.execute("INSERT INTO sessions(id,profile_name,source,parent_session_id,started_at,last_activity_at,archived) VALUES ('empty-reset','fixture','telegram','root-1',\(now.timeIntervalSince1970),\(now.timeIntervalSince1970),0); UPDATE gateway_routing SET entry_json='{\"session_id\":\"empty-reset\"}';")
        let rows = await f.scanner(processes: Processes()).scan(now: now)
        XCTAssertTrue(rows.isEmpty, "the routed new empty chat cannot borrow its predecessor's tokens")
        let sessions = HermesProviderScanService.materialize(rows, machineID: "fixture-machine")
        var store = RecentSessionEventStore()
        store.reconcile(previous: [:], current: sessions.map {
            .init(id: $0.id, provider: "hermes", displayName: $0.displayName, isActive: $0.hasActiveWork, availableSince: $0.lastEntryDate)
        }, provider: "hermes", now: now)
        XCTAssertTrue(store.events.isEmpty)
        let output = f.root.appendingPathComponent("state.json")
        ExternalStateExporter(outputURL: output, blobWorldOutputURL: f.root.appendingPathComponent("blob.json")).export(
            claudeSessions: [], codexSessions: [], hermesSessions: sessions, claudeRateLimits: nil, codexRateLimits: nil,
            claudeWeekly: .init(tokens: 0,costUSD: 0,activeSeconds: 0), codexWeekly: .init(tokens: 0,costUSD: 0,activeSeconds: 0))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? [String: Any])
        XCTAssertEqual((payload["sessions"] as? [[String: Any]])?.count, 0)
    }

    @MainActor
    func testOldMixedCaseProfileKeepsAccountingWithNoGatewayOrLiveRows() async throws {
        let now = Date()
        let f = try fixture(now: now.addingTimeInterval(-8 * 86400), count: 2)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let moved = f.root.appendingPathComponent("profiles/MixedCase")
        try FileManager.default.moveItem(at: f.profile, to: moved)
        let copy = Fixture(root: f.root, profile: moved)
        try copy.execute("UPDATE sessions SET ended_at=started_at+10, last_activity_description='', profile_name='MixedCase'; DELETE FROM gateway_routing;")
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-8 * 86400)], ofItemAtPath: copy.db.path)
        let processes = Processes(); processes.set([])
        let generation = await copy.scanner(processes: processes).scanGeneration(now: now)
        XCTAssertEqual(generation.snapshots.count, 0)
        XCTAssertEqual(generation.accounting.map(\.profileName), ["MixedCase"])
        XCTAssertEqual(generation.accounting.first?.records.count, 2)
        XCTAssertNotNil(generation.accounting.first?.ledgerSweep)
    }

    @MainActor
    func testTenProfilesPublishOnlyThreeLiveConversationsWithoutDroppingAccounting() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let profiles = f.root.appendingPathComponent("profiles")
        var names: Set<String> = ["fixture"]
        for index in 2...10 {
            let name = "fixture-\(index)"
            names.insert(name)
            let directory = profiles.appendingPathComponent(name)
            try FileManager.default.copyItem(at: f.profile, to: directory)
            let copy = Fixture(root: f.root, profile: directory)
            try copy.execute("UPDATE sessions SET profile_name='\(name)', last_activity_description='';")
            if index >= 4 {
                try copy.execute("DELETE FROM gateway_routing; UPDATE sessions SET ended_at=\(now.timeIntervalSince1970-3600), last_activity_at=\(now.timeIntervalSince1970-3601);")
            }
            if index == 9 { try Data("not SQLite".utf8).write(to: copy.db) }
            if index == 10 { try FileManager.default.removeItem(at: copy.db) }
        }
        let processes = Processes()
        processes.set(names) // Even a running gateway cannot manufacture a row.
        let scanner = f.scanner(processes: processes)
        let generation = await scanner.scanGeneration(now: now)
        XCTAssertEqual(generation.snapshots.count, 3)
        XCTAssertEqual(Set(generation.snapshots.map(\.profileName)), ["fixture", "fixture-2", "fixture-3"])
        XCTAssertEqual(generation.accounting.count, 10)
        let inputs = HermesProviderScanService.weeklyLedgerInputs(generation.snapshots, accounting: generation.accounting)
        XCTAssertEqual(inputs.observations.count, 8, "closed profiles still contribute usage observations")
        XCTAssertEqual(inputs.activeProfiles, ["fixture"])
        XCTAssertTrue(generation.accounting.filter { (4...8).map { "fixture-\($0)" }.contains($0.profileName) }
            .allSatisfy { $0.ledgerSweep != nil }, "display filtering must not suppress dedicated ledger sweeps")
        let sessions = HermesProviderScanService.materialize(generation.snapshots, machineID: "fixture-machine")
        XCTAssertEqual(sessions.count, 3)
        let nativeWorking = sessions.filter { $0.isAlive && $0.currentTaskIsActive && $0.hasAuthoritativeOperationalStatus }.count
        let nativeReady = sessions.filter(\.isAvailableForInput).filter(\.hasAuthoritativeOperationalStatus).count
        XCTAssertEqual(nativeWorking, 1)
        XCTAssertEqual(nativeReady, 2, "idle live conversations stay visible even with no engaged/context filter")
        let output = f.root.appendingPathComponent("state.json")
        let blob = f.root.appendingPathComponent("blob.json")
        ExternalStateExporter(outputURL: output, blobWorldOutputURL: blob).export(
            claudeSessions: [], codexSessions: [], hermesSessions: sessions, claudeRateLimits: nil, codexRateLimits: nil,
            claudeWeekly: .init(tokens: 0,costUSD: 0,activeSeconds: 0), codexWeekly: .init(tokens: 0,costUSD: 0,activeSeconds: 0))
        let bytes = try Data(contentsOf: output)
        XCTAssertEqual(try namedExport(from: output), try Data(contentsOf: blob))
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let counts = try XCTUnwrap((envelope["providerCounts"] as? [String: [String: Int]])?["hermes"])
        XCTAssertEqual(counts["total"], 3)
        XCTAssertEqual(counts["active"], nativeWorking)
        XCTAssertEqual(counts["available"], nativeReady)
        let raw = try XCTUnwrap(envelope["sessions"] as? [[String: Any]])
        XCTAssertEqual(raw.count, 3)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let peer = try raw.map { try decoder.decode(PeerSession.self, from: JSONSerialization.data(withJSONObject: $0)) }
        XCTAssertEqual(PeerRules.visibleSessions(peer).count, 3)
        let peerReady = peer.filter { PeerRules.operationalAvailability($0) == .available }.count
        let peerWorking = peer.filter { PeerRules.operationalAvailability($0) == .working }.count
        XCTAssertEqual(peerReady, nativeReady)
        XCTAssertEqual(peerWorking, nativeWorking)
        XCTAssertEqual(SessionAvailabilityRules.providerSummary(ready: nativeReady, working: nativeWorking), "2 ready · 1 working")
        XCTAssertEqual(SessionAvailabilityRules.providerSummary(ready: nativeReady + peerReady, working: nativeWorking + peerWorking),
                       "4 ready · 2 working", "local and remote live rows use the same heading split")
        XCTAssertEqual(PeerBlobFeed.sessions(from: PeerState(machineName: "Fixture Mac", sessions: peer)).count, 3)
        if let path = ProcessInfo.processInfo.environment["VISUALIZER_HERMES_LIVE_PROFILES_FIXTURE"] {
            let destination = URL(fileURLWithPath: path).standardizedFileURL
            let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? "").standardizedFileURL
            XCTAssertTrue(destination.path.hasPrefix(scratch.path + "/"))
            if destination.path.hasPrefix(scratch.path + "/") {
                try NetworkStateProjection.encode(bytes).write(to: destination, options: .atomic)
            }
        }
        // Read failure after a zero-row success must not erase usage history.
        let closed = profiles.appendingPathComponent("fixture-4/state.db")
        try Data("unreadable".utf8).write(to: closed)
        let next = await scanner.scanGeneration(now: now.addingTimeInterval(1))
        XCTAssertEqual(next.snapshots.count, 3)
        XCTAssertEqual(HermesProviderScanService.weeklyLedgerInputs(next.snapshots, accounting: next.accounting).observations.count, 8)
    }

    @MainActor
    func testActualActorRetainsExpiresAndRecoversAtomicGeneration() async throws {
        let now = Date()
        let f = try fixture(now: now)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let processes = Processes()
        let scanner = f.scanner(processes: processes)
        let fresh = await scanner.scan(now: now)
        XCTAssertEqual(fresh.count, 3)
        XCTAssertTrue(fresh.allSatisfy { $0.sourceObservedAt == now && $0.settings.model == "fixture-model" })
        let original = HermesProviderScanService.materialize(fresh, machineID: "fixture-machine")
        XCTAssertEqual(Set(original.compactMap { $0.usage?.contextWindowUsed }), [1000,2000,3000])
        // A config failure cannot mix newer DB rows into the last-good config.
        try "model:\n  context_length: invalid\n".write(to: f.config, atomically: true, encoding: .utf8)
        try f.execute("UPDATE sessions SET model='new-model', title='Changed'; UPDATE gateway_routing SET entry_json=replace(entry_json,'1000','9000');")
        let retained = await scanner.scan(now: now.addingTimeInterval(10))
        XCTAssertEqual(retained.map(\.row), fresh.map(\.row))
        XCTAssertTrue(retained.allSatisfy { $0.sourceObservedAt == now && $0.weekTurns == nil })
        let expired = await scanner.scan(now: now.addingTimeInterval(DomainTiming.Hermes.retainedSourceStaleAfter + 1))
        XCTAssertTrue(expired.allSatisfy { !$0.hasAuthoritativeOperationalStatus && $0.sourceObservedAt == now })
        let expiredSessions = HermesProviderScanService.materialize(expired, machineID: "fixture-machine")
        XCTAssertTrue(expiredSessions.allSatisfy { !$0.hasActiveWork && !$0.hasPendingToolCall && !$0.isAlive })
        // Readable config recovers all roots coherently, without changing keys.
        try "model:\n  default: recovered-config\n  provider: openai\n".write(to: f.config, atomically: true, encoding: .utf8)
        let recoveredAt = now.addingTimeInterval(190)
        let recovered = await scanner.scan(now: recoveredAt)
        XCTAssertEqual(recovered.count, 3)
        XCTAssertTrue(recovered.allSatisfy { $0.sourceObservedAt == recoveredAt && $0.settings.model == "recovered-config" && $0.row.model == "new-model" })
        XCTAssertEqual(Set(original.map(\.id)), Set(HermesProviderScanService.materialize(recovered, machineID: "fixture-machine").map(\.id)))
        // Corrupt telemetry is a distinct failure; unchanged settings cannot
        // promote an unreadable DB to a new observation.
        try Data("not SQLite".utf8).write(to: f.db)
        let failedRead = await scanner.scan(now: recoveredAt.addingTimeInterval(1))
        XCTAssertEqual(failedRead.map(\.row), recovered.map(\.row))
        XCTAssertTrue(failedRead.allSatisfy { $0.sourceObservedAt == recoveredAt && $0.weekTurns == nil })
    }

    @MainActor
    func testTenRootsRestartContinuationAndChildLifecycleReachRealExport() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 10)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let processes = Processes()
        let scanner = f.scanner(processes: processes)
        let first = await scanner.scan(now: now)
        let sessions = HermesProviderScanService.materialize(first, machineID: "fixture-machine")
        XCTAssertEqual(sessions.count, 10)
        XCTAssertEqual(Set(sessions.map(\.cwd)).count, 1, "same source directory never merges roots")
        XCTAssertEqual(Set(sessions.compactMap { $0.usage?.contextWindowUsed }).count, 10)
        let at = now.timeIntervalSince1970
        try f.execute("UPDATE sessions SET ended_at=\(at), title='Old root' WHERE id='root-1'; INSERT INTO sessions(id,profile_name,source,title,parent_session_id,started_at,last_activity_at,model,archived) VALUES ('continued','fixture','telegram','New title','root-1',\(at+1),\(at+2),'continued-model',0); INSERT INTO sessions(id,profile_name,source,parent_session_id,started_at,last_activity_at,last_activity_description,archived) VALUES ('child','fixture','subagent','root-2',\(at),\(at),'executing tool: Read',0);")
        try f.execute("UPDATE sessions SET input_tokens=1 WHERE id='continued'; UPDATE gateway_routing SET entry_json='{\"session_id\":\"continued\"}' WHERE json_extract(entry_json,'$.session_id')='root-1';")
        let next = await scanner.scan(now: now.addingTimeInterval(3))
        let nextSessions = HermesProviderScanService.materialize(next, machineID: "fixture-machine")
        XCTAssertEqual(Set(sessions.map(\.id)), Set(nextSessions.map(\.id)))
        XCTAssertEqual(nextSessions.filter { !$0.subagents.isEmpty }.count, 1)
        XCTAssertTrue(nextSessions.contains { $0.resolvedModel == "continued-model" })
        try f.execute("UPDATE sessions SET ended_at=\(at+4) WHERE id='child';")
        let completed = await scanner.scan(now: now.addingTimeInterval(5))
        let completedSessions = HermesProviderScanService.materialize(completed, machineID: "fixture-machine")
        XCTAssertFalse(completedSessions.flatMap(\.subagents).contains { $0.isActive })
        let restarted = f.scanner(processes: processes)
        let restartSnapshots = await restarted.scan(now: now.addingTimeInterval(6))
        XCTAssertEqual(Set(completedSessions.map(\.id)), Set(HermesProviderScanService.materialize(restartSnapshots, machineID: "fixture-machine").map(\.id)))
        let output = f.root.appendingPathComponent("state.json")
        let blob = f.root.appendingPathComponent("blob.json")
        ExternalStateExporter(outputURL: output, blobWorldOutputURL: blob).export(
            claudeSessions: [], codexSessions: [], hermesSessions: completedSessions, claudeRateLimits: nil, codexRateLimits: nil,
            claudeWeekly: .init(tokens: 0,costUSD: 0,activeSeconds: 0), codexWeekly: .init(tokens: 0,costUSD: 0,activeSeconds: 0))
        let bytes = try Data(contentsOf: output)
        XCTAssertEqual(try namedExport(from: output), try Data(contentsOf: blob))
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let rows = try XCTUnwrap(envelope["sessions"] as? [[String: Any]])
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let peer = try rows.map { try decoder.decode(PeerSession.self, from: JSONSerialization.data(withJSONObject: $0)) }
        XCTAssertEqual(Set(peer.map(\.id)), Set(completedSessions.map(\.id)))
        XCTAssertEqual(PeerRules.visibleSessions(peer).count, 10)
        if let fixturePath = ProcessInfo.processInfo.environment["VISUALIZER_HERMES_WIRE_FIXTURE"] {
            let destination = URL(fileURLWithPath: fixturePath).standardizedFileURL
            let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? "").standardizedFileURL
            XCTAssertTrue(destination.path.hasPrefix(scratch.path + "/"))
            guard destination.path.hasPrefix(scratch.path + "/") else { return }
            // The downstream browser/Blob check consumes the real actor →
            // materializer → exporter → private network projection, not a
            // separately invented JavaScript scene.
            try NetworkStateProjection.encode(bytes).write(to: destination, options: .atomic)
        }
    }

    @MainActor
    func testPromptCounterReadingActuallyPersistsAcrossActorRestart() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.execute("DELETE FROM gateway_routing;")
        let processes = Processes()
        let scanner = f.scanner(processes: processes)
        _ = await scanner.scan(now: now)
        try f.execute("UPDATE sessions SET input_tokens=300, api_call_count=2;")
        let step = await scanner.scan(now: now.addingTimeInterval(1))
        XCTAssertEqual(step.first?.row.contextWindowUsed, 200)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.samples.path))
        let mode = try FileManager.default.attributesOfItem(atPath: f.samples.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        let restarted = f.scanner(processes: processes)
        let restored = await restarted.scan(now: now.addingTimeInterval(2))
        XCTAssertEqual(restored.first?.row.contextWindowUsed, 200,
                       "unchanged multi-call totals must recover the persisted last prompt, not cumulative input")
    }

    @MainActor
    func testGatewayObservationFailureExpiryExitAndReappearance() async throws {
        let now = Date()
        let f = try fixture(now: now)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let processes = Processes()
        let scanner = f.scanner(processes: processes)
        let first = await scanner.scan(now: now)
        let ids = Set(HermesProviderScanService.materialize(first, machineID: "fixture-machine").map(\.id))
        processes.set(nil)
        let unavailable = await scanner.scan(now: now.addingTimeInterval(181))
        XCTAssertTrue(unavailable.allSatisfy { !$0.hasAuthoritativeOperationalStatus })
        let unavailableSessions = HermesProviderScanService.materialize(unavailable, machineID: "fixture-machine")
        XCTAssertTrue(unavailableSessions.allSatisfy { !$0.hasActiveWork && !$0.hasPendingToolCall && !$0.isAlive })
        XCTAssertEqual(Set(unavailableSessions.compactMap { $0.usage?.contextWindowUsed }), [1000,2000,3000])
        processes.set([])
        let exited = await scanner.scan(now: now.addingTimeInterval(182))
        XCTAssertTrue(HermesProviderScanService.materialize(exited, machineID: "fixture-machine").allSatisfy { !$0.isAlive && !$0.hasActiveWork })
        processes.set(["fixture"])
        let resumed = await scanner.scan(now: now.addingTimeInterval(183))
        XCTAssertEqual(Set(HermesProviderScanService.materialize(resumed, machineID: "fixture-machine").map(\.id)), ids)
        XCTAssertTrue(resumed.allSatisfy { $0.hasAuthoritativeOperationalStatus })
    }

    func testCachedGenerationRefreshesRetentionButNotLedgerReadOrigin() async throws {
        let now = Date()
        let f = try fixture(now: now)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let scanner = f.scanner(processes: Processes())
        let first = await scanner.scanGeneration(now: now, processTable: [])
        XCTAssertEqual(first.accounting.first?.ledgerSweep?.origin, .fresh)
        let checkedAt = now.addingTimeInterval(20)
        let checked = await scanner.scanGeneration(now: checkedAt, processTable: [])
        XCTAssertEqual(checked.revision, first.revision)
        XCTAssertEqual(checked.accounting.first?.ledgerSweep?.origin, .retainedLastGood)
        try "model: [invalid".write(to: f.config, atomically: true, encoding: .utf8)
        let retained = await scanner.scanGeneration(now: checkedAt.addingTimeInterval(1), processTable: [])
        XCTAssertEqual(retained.snapshots.map(\.sourceObservedAt), checked.snapshots.map(\.sourceObservedAt),
                       "last-good retention starts at the latest verified unchanged round, not cache creation")
    }

    func testCachedClockBoundariesMatchFreshScansIncludingLeaseExpiryAndRollover() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try addTurnLeases(f, now: now, parent: true)
        let processes = Processes()
        let scanner = f.scanner(processes: processes)
        _ = await scanner.scanGeneration(now: now, processTable: [])
        let expiry = now.addingTimeInterval(300)
        let nextWeek = WeeklyCalendar.mondayWeekStart(containing: now.addingTimeInterval(8 * 86_400))
        for at in [now.addingTimeInterval(20), expiry.addingTimeInterval(-0.001), expiry,
                   expiry.addingTimeInterval(0.001), nextWeek, now] {
            let cached = await scanner.scanGeneration(now: at, processTable: [])
            let fresh = await f.scanner(processes: processes).scanGeneration(now: at, processTable: [])
            XCTAssertEqual(cached.snapshots.map(\.row), fresh.snapshots.map(\.row), "clock boundary at \(at)")
        }
    }

    /// #235: a model Visualizer has no table entry for (gpt-6.2-sol on the
    /// Codex route) showed "Context 100% full" against a generic 200K. The
    /// window comes from Hermes' own resolved value, else stays unknown.
    @MainActor
    func testContextWindowIsHermesResolvedValueNeverAGenericGuess() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let codex = "https://chatgpt.com/backend-api/codex"
        try "model:\n  default: gpt-6.2-sol\n  provider: openai-codex\n  base_url: \(codex)\n".write(to: f.config, atomically: true, encoding: .utf8)
        try f.execute("UPDATE sessions SET model='gpt-6.2-sol', billing_provider='openai-codex', billing_base_url='\(codex)'; UPDATE gateway_routing SET entry_json='{\"session_id\":\"root-1\",\"last_prompt_tokens\":218039}';")
        let scanner = f.scanner(processes: Processes())

        let unknownScan = await scanner.scan(now: now)
        let unknown = try XCTUnwrap(HermesProviderScanService.materialize(unknownScan, machineID: "fixture-machine").first)
        XCTAssertEqual(unknown.usage?.contextWindowUsed, 218_039)
        XCTAssertNil(unknown.usage?.contextUsageFraction, "unknown window: no percentage (was 100% of a guessed 200K)")
        XCTAssertNotEqual(unknown.healthPhase, .critical, "no Critical alert from a guessed window")

        // Hermes' file, as it writes it: canonical key, a stale slashed row, provenance section.
        try "context_lengths:\n  gpt-6.2-sol@\(codex): 500000\n  gpt-6.2-sol@\(codex)/: 272000\nbedrock_confirmed_v1: {}\n"
            .write(to: f.profile.appendingPathComponent("context_length_cache.yaml"), atomically: true, encoding: .utf8)
        let knownScan = await scanner.scan(now: now.addingTimeInterval(1))
        let known = try XCTUnwrap(HermesProviderScanService.materialize(knownScan, machineID: "fixture-machine").first)
        XCTAssertEqual(known.usage?.contextWindowLimit, 500_000, "the window Hermes resolved for this model on this route")
        XCTAssertEqual(known.usage?.contextUsageFraction ?? -1, 218_039.0 / 500_000.0, accuracy: 1e-9)
        XCTAssertNotEqual(known.healthPhase, .critical)

        // The profile's own declaration still wins, as in Hermes.
        try "model:\n  default: gpt-6.2-sol\n  provider: openai-codex\n  base_url: \(codex)\n  context_length: 400000\n".write(to: f.config, atomically: true, encoding: .utf8)
        let declaredScan = await scanner.scan(now: now.addingTimeInterval(2))
        let declared = try XCTUnwrap(HermesProviderScanService.materialize(declaredScan, machineID: "fixture-machine").first)
        XCTAssertEqual(declared.usage?.contextWindowLimit, 400_000)
    }

    @MainActor
    func testUnchangedRoundsDoNoDerivedWorkAndOnlyChangedSourcesAreRead() async throws {
        let now = Date()
        let f = try fixture(now: now)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let processes = Processes()
        let scanner = f.scanner(processes: processes)
        let first = await scanner.scanGeneration(now: now, processTable: [])
        let initial = await scanner.workCounts
        XCTAssertEqual(initial.configParses, 1)
        XCTAssertEqual(initial.recordReads, 1)
        let began = ProcessInfo.processInfo.systemUptime
        for round in 1...20 {
            let next = await scanner.scanGeneration(now: now.addingTimeInterval(Double(round)), processTable: [])
            XCTAssertEqual(next.revision, first.revision)
            XCTAssertEqual(next.snapshots.map(\.row), first.snapshots.map(\.row))
        }
        let unchanged = await scanner.workCounts
        XCTAssertEqual(unchanged, initial, "20 unchanged rounds: zero extra DB reads, config parses, process-file reads or derived generations")
        print("scan-150 unchanged20 wallMs=\((ProcessInfo.processInfo.systemUptime-began)*1000) counts=\(unchanged)")

        try "model:\n  default: edited\n  provider: openai\n  context_length: 65536\n".write(to: f.config, atomically: true, encoding: .utf8)
        let edited = await scanner.scanGeneration(now: now.addingTimeInterval(21), processTable: [])
        let afterEdit = await scanner.workCounts
        XCTAssertEqual(afterEdit.configParses, initial.configParses + 1)
        XCTAssertEqual(afterEdit.recordReads, initial.recordReads)
        XCTAssertEqual(edited.revision, first.revision + 1)
        XCTAssertTrue(edited.snapshots.allSatisfy { $0.settings.model == "edited" && $0.settings.contextWindowLimit == 65536 })

        try f.execute("UPDATE sessions SET title='new turn', input_tokens=9001 WHERE id='root-1';")
        let turn = await scanner.scanGeneration(now: now.addingTimeInterval(22), processTable: [])
        let afterTurn = await scanner.workCounts
        XCTAssertEqual(afterTurn.configParses, afterEdit.configParses)
        XCTAssertEqual(afterTurn.recordReads, afterEdit.recordReads + 1)
        XCTAssertEqual(turn.revision, edited.revision + 1)
        XCTAssertTrue(turn.snapshots.contains { $0.row.title == "new turn" })
        let published = HermesProviderScanService.materialize(turn.snapshots, machineID: "fixture")
        XCTAssertTrue(published.contains { $0.hermesConversationTitle == "new turn" })
        let stable = await scanner.scanGeneration(now: now.addingTimeInterval(23), processTable: [])
        XCTAssertEqual(stable.revision, turn.revision)
        let stableCounts = await scanner.workCounts
        XCTAssertEqual(stableCounts, afterTurn)
    }

    @MainActor
    func testProcessExitStartAndClockExpiryInvalidateWithoutRereadingSources() async throws {
        let now = Date()
        let f = try fixture(now: now)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.execute("UPDATE sessions SET source='telegram';")
        let processes = Processes()
        let scanner = f.scanner(processes: processes)
        let first = await scanner.scanGeneration(now: now, processTable: [])
        let initial = await scanner.workCounts
        processes.set([])
        let exited = await scanner.scanGeneration(now: now.addingTimeInterval(1), processTable: [])
        XCTAssertEqual(exited.revision, first.revision + 1)
        let independent = await f.scanner(processes: processes).scanGeneration(now: now.addingTimeInterval(1), processTable: [])
        XCTAssertEqual(exited.snapshots.map(\.row), independent.snapshots.map(\.row),
                       "process exit has the same verdict as a fresh uncached scan (a durable live turn is independent evidence)")
        processes.set(["fixture"])
        let started = await scanner.scanGeneration(now: now.addingTimeInterval(2), processTable: [])
        XCTAssertEqual(started.revision, exited.revision + 1)
        XCTAssertTrue(HermesProviderScanService.materialize(started.snapshots, machineID: "fixture").contains { $0.hasActiveWork })
        let expired = await scanner.scanGeneration(now: now.addingTimeInterval(181), processTable: [])
        XCTAssertNotEqual(expired.revision, started.revision)
        XCTAssertTrue(HermesProviderScanService.materialize(expired.snapshots, machineID: "fixture").allSatisfy { !$0.hasActiveWork })
        let final = await scanner.workCounts
        XCTAssertEqual(final.recordReads, initial.recordReads)
        XCTAssertEqual(final.configParses, initial.configParses)
    }

    func testTransientReadFailureRetriesOnUnchangedStampWithBoundedBackoff() async throws {
        final class Probe: @unchecked Sendable {
            let lock = NSLock()
            var failures = 2
            var calls = 0
            func query(_ url: URL, _ sql: String) -> String? {
                lock.lock(); calls += 1
                let fail = failures > 0
                if fail { failures -= 1 }
                lock.unlock()
                return fail ? nil : ReadOnlySQLiteQuery.query(databaseURL: url, sql: sql)
            }
            func count() -> Int { lock.lock(); defer { lock.unlock() }; return calls }
        }
        let now = Date(), probe = Probe()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let scanner = HermesProviderScanService(profileDiscoveryURL: f.root.appendingPathComponent("profiles"),
            gatewayProfileReader: { $0.intersection(["fixture"]) }, promptSampleStorageURL: f.samples,
            recordQuery: { probe.query($0, $1) })
        let failed = await scanner.scanGeneration(now: now)
        XCTAssertEqual(probe.count(), 1)
        let deferred = await scanner.scanGeneration(now: now.addingTimeInterval(0.5))
        XCTAssertEqual(probe.count(), 1, "one-second initial backoff")
        XCTAssertNotEqual(failed.revision, deferred.revision, "a failed source is never cache-complete")
        _ = await scanner.scanGeneration(now: now.addingTimeInterval(1))
        XCTAssertEqual(probe.count(), 2)
        _ = await scanner.scanGeneration(now: now.addingTimeInterval(2))
        XCTAssertEqual(probe.count(), 2, "second failure backs off for two seconds")
        let recovered = await scanner.scanGeneration(now: now.addingTimeInterval(3))
        XCTAssertEqual(recovered.snapshots.count, 1)
        let calls = probe.count()
        let settled = await scanner.scanGeneration(now: now.addingTimeInterval(3.5))
        XCTAssertEqual(settled.revision, recovered.revision)
        XCTAssertEqual(probe.count(), calls)
    }

    func testWorkingRoundsHydrateOnlyTheChangedSession() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 20)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let scanner = f.scanner(processes: Processes())
        _ = await scanner.scan(now: now)
        let before = await scanner.workCounts
        var childrenBefore = rusage(), childrenAfter = rusage()
        getrusage(RUSAGE_CHILDREN, &childrenBefore)
        for round in 1...20 {
            let at = now.timeIntervalSince1970 + Double(round)
            try f.execute("UPDATE sessions SET input_tokens=input_tokens+10,last_activity_at=\(at) WHERE id='root-1'; INSERT INTO messages(id,session_id,role,content,timestamp) VALUES(\(round),'root-1','user','turn',\(at));")
            let snapshots = await scanner.scan(now: now.addingTimeInterval(Double(round)))
            XCTAssertTrue(snapshots.contains { $0.records.contains { $0.id == "root-1" } })
        }
        let after = await scanner.workCounts
        getrusage(RUSAGE_CHILDREN, &childrenAfter)
        XCTAssertEqual(childrenAfter.ru_utime.tv_sec, childrenBefore.ru_utime.tv_sec)
        XCTAssertEqual(childrenAfter.ru_utime.tv_usec, childrenBefore.ru_utime.tv_usec)
        XCTAssertEqual(childrenAfter.ru_stime.tv_sec, childrenBefore.ru_stime.tv_sec)
        XCTAssertEqual(childrenAfter.ru_stime.tv_usec, childrenBefore.ru_stime.tv_usec)
        XCTAssertEqual(after.metadataRows - before.metadataRows, 20, "one changed metadata row per round, not all 20 sessions")
        XCTAssertEqual(after.detailRows - before.detailRows, 20, "only that session's message detail is parsed")
    }

    // #150 review 1: incremental weekly counts remove the whole-week throttle;
    // the turn is visible immediately, and an owed reconcile settles without writes.
    func testIncrementalWeeklyTurnRefreshPublishesImmediatelyAndSettles() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let scanner = f.scanner(processes: Processes())
        let first = await scanner.scanGeneration(now: now, processTable: [])
        XCTAssertEqual(first.accounting.first?.weekTurns?.count, 0)
        try f.execute("INSERT INTO messages(id,session_id,role,content,timestamp) VALUES (1,'root-1','user','a real prompt',\(now.timeIntervalSince1970));")
        let throttled = await scanner.scanGeneration(now: now.addingTimeInterval(3), processTable: [])
        XCTAssertEqual(throttled.accounting.first?.weekTurns?.count, 1, "incremental session counts publish immediately, without the old whole-week throttle")
        // Nothing writes again: the refresh is owed purely by the clock.
        let due = await scanner.scanGeneration(now: now.addingTimeInterval(61), processTable: [])
        XCTAssertEqual(due.accounting.first?.weekTurns?.count, 1, "the deferred turn is published once the throttle expires")
        XCTAssertNotEqual(due.revision, throttled.revision)
        let settled = await scanner.scanGeneration(now: now.addingTimeInterval(62), processTable: [])
        XCTAssertEqual(settled.revision, due.revision, "after the refresh the generation settles again")
    }

    // #150 round 3 pass 1: a weekly-only failure must recover and settle
    // without further writes. A malformed archived message makes only the
    // weekly decode unavailable, without changing production reader seams.
    // Round 5: display and weekly now share one cursor per profile (one prepare
    // per generation, separate acknowledgements), so they have ONE reconcile
    // clock; the display's full reconcile at t=60 is also weekly's.
    func testDesynchronizedWeeklyCursorReconcilesWithoutFurtherWrites() async throws {
        let now = Date(timeIntervalSince1970: 1_794_700_000)
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let at = now.timeIntervalSince1970
        try f.execute("DELETE FROM gateway_routing; UPDATE sessions SET source='cli',last_activity_description='',last_activity_at=\(at-600); INSERT INTO sessions(id,source,started_at,ended_at,archived) VALUES ('history','cli',\(at-1000),\(at-500),1); INSERT INTO messages(id,session_id,role,content,timestamp,display_kind) VALUES (1,'history','user','first',\(at-900),NULL),(2,'history','user','second',\(at-800),NULL),(3,'history','user','unavailable',\(at-700),X'00');")
        let scanner = f.scanner(processes: Processes())
        let failed = await scanner.scanGeneration(now: now, processTable: [])
        XCTAssertNil(failed.accounting.first?.weekTurns, "weekly-only decode failure")
        XCTAssertEqual(failed.snapshots.count, 1, "display cursor succeeds at t=0")
        try f.execute("UPDATE messages SET role='assistant' WHERE id=3;")
        let recovered = await scanner.scanGeneration(now: now.addingTimeInterval(3), processTable: [])
        XCTAssertEqual(recovered.accounting.first?.weekTurns?.count, 2)
        try f.execute("DELETE FROM messages WHERE id=1;")
        _ = await scanner.scanGeneration(now: now.addingTimeInterval(6), processTable: [])
        let displayDue = await scanner.scanGeneration(now: now.addingTimeInterval(60), processTable: [])
        // Round 5: weekly shares the display's cursor. The display's 60 s full
        // reconcile is also weekly's, so the deletion is counted here (1), not
        // left stale at 2 until a separate weekly clock fires.
        XCTAssertEqual(displayDue.accounting.first?.weekTurns?.count, 1)
        let week = WeeklyCalendar.mondayWeekStart(containing: now)
        let end = WeeklyCalendar.mondayWeekStart(containing: week.addingTimeInterval(8*86400))
        XCTAssertEqual(HermesProviderScanService.weekTurnCount(databaseURL: f.db, weekStart: week, weekEnd: end), 1)
        var previous: HermesProviderScanService.Generation?
        for second in [63.0, 66, 120, 180] {
            let result = await scanner.scanGeneration(now: now.addingTimeInterval(second), processTable: [])
            XCTAssertEqual(result.accounting.first?.weekTurns?.count, 1, "owed weekly reconciliation at t=\(second)")
            if second == 66, let previous { XCTAssertEqual(result.revision, previous.revision, "settled unchanged input still gates work") }
            previous = result
        }
    }

    private func quietVisibleMutation(_ mutation: String, archivedInitially: Bool = false) async throws {
        let now = Date(timeIntervalSince1970: 1_794_700_000)
        let f = try fixture(now: now, count: 2)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.execute("DELETE FROM gateway_routing; UPDATE sessions SET source='cli',last_activity_description=''; UPDATE sessions SET started_at=\(now.timeIntervalSince1970-1000),last_activity_at=\(now.timeIntervalSince1970-600),archived=\(archivedInitially ? 1 : 0) WHERE id='root-1';")
        let scanner = f.scanner(processes: Processes())
        _ = await scanner.scanGeneration(now: now, processTable: [])
        // The hot row advances while the quiet row's clock stays unchanged.
        try f.execute("UPDATE sessions SET last_activity_at=\(now.timeIntervalSince1970+2),input_tokens=input_tokens+1 WHERE id='root-2'; \(mutation)")
        let before = await scanner.workCounts
        let incremental = await scanner.scanGeneration(now: now.addingTimeInterval(3), processTable: [])
        let fresh = await f.scanner(processes: Processes()).scanGeneration(now: now.addingTimeInterval(3), processTable: [])
        XCTAssertEqual(incremental.snapshots.map(\.row), fresh.snapshots.map(\.row), "quiet visible metadata must publish on the next scan")
        let after = await scanner.workCounts
        XCTAssertLessThanOrEqual(after.metadataRows-before.metadataRows, 2, "no unchanged history hydration")
    }

    func testQuietPlusHotRenamePublishesOnNextScan() async throws {
        try await quietVisibleMutation("UPDATE sessions SET title='quiet renamed' WHERE id='root-1';")
    }

    func testQuietPlusHotArchivePublishesOnNextScan() async throws {
        try await quietVisibleMutation("UPDATE sessions SET archived=1 WHERE id='root-1';")
    }

    func testQuietPlusHotUnarchivePublishesOnNextScan() async throws {
        try await quietVisibleMutation("UPDATE sessions SET archived=0 WHERE id='root-1';", archivedInitially: true)
    }

    func testQuietVisibleNonMaxSessionDeletionPublishesOnNextScan() async throws {
        try await quietVisibleMutation("DELETE FROM sessions WHERE id='root-1';")
    }

    // #150 review 2: an incomplete ledger sweep keeps its origin and is retried
    // on the next round; it is never relabelled retainedLastGood nor cached.
    func testIncompleteLedgerSweepKeepsItsOriginAndRetriesWhileStampsAreUnchanged() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        // More archived=0 sessions than the sweep's row cap: a `.partial` sweep.
        try f.execute("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<\(HermesLedgerSweepCaps.default.maximumSessionRows + 100)) INSERT INTO sessions(id,profile_name,source,started_at,archived) SELECT 'bulk-'||i,'fixture','cli',\(now.timeIntervalSince1970 - 100),0 FROM n;")
        let scanner = f.scanner(processes: Processes())
        let first = await scanner.scanGeneration(now: now, processTable: [])
        XCTAssertEqual(first.accounting.first?.ledgerSweep?.origin, .partial)
        let second = await scanner.scanGeneration(now: now.addingTimeInterval(1), processTable: [])
        XCTAssertEqual(second.accounting.first?.ledgerSweep?.origin, .partial,
                       "a failed sweep is retried, not relabelled retainedLastGood by a cache hit")
        let counts = await scanner.workCounts
        XCTAssertEqual(counts.generations, 2, "the incomplete generation is never cache-complete")
    }

    // #150 review 2: a failed legacy routing read is not a complete empty source.
    func testFailedLegacyRoutingReadIsRetriedAndNeverCacheComplete() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        try f.execute("DROP TABLE gateway_routing;")
        let scanner = f.scanner(processes: Processes())
        let first = await scanner.scanGeneration(now: now, processTable: [])
        let second = await scanner.scanGeneration(now: now.addingTimeInterval(1), processTable: [])
        XCTAssertNotEqual(second.revision, first.revision, "an unchanged round retries the failed routing read")
        try f.execute("CREATE TABLE gateway_routing(entry_json TEXT);")
        let recovered = await scanner.scanGeneration(now: now.addingTimeInterval(2), processTable: [])
        let settled = await scanner.scanGeneration(now: now.addingTimeInterval(3), processTable: [])
        XCTAssertNotEqual(recovered.revision, second.revision)
        XCTAssertEqual(settled.revision, recovered.revision, "once the read succeeds the generation settles")
    }

    // #150 review 7: an unchanged gateway.lock is parsed once, a changed one again.
    func testGatewayLockIsParsedOncePerChangeNotOncePerRound() async throws {
        let now = Date()
        let f = try fixture(now: now, count: 1)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let lock = f.profile.appendingPathComponent("gateway.lock")
        func write(pid: Int) throws {
            let json = "{\"kind\":\"hermes-gateway\",\"pid\":\(pid),\"start_time\":1234567,\"hermes_home\":\"\(f.profile.path)\"}"
            try Data(json.utf8).write(to: lock)
        }
        try write(pid: Int(getpid()))
        let scanner = f.scanner(processes: Processes())
        for round in 0..<10 {
            _ = await scanner.scanGeneration(now: now.addingTimeInterval(Double(round)), processTable: [])
        }
        let unchanged = await scanner.workCounts
        XCTAssertEqual(unchanged.lockParses, 1, "ten unchanged rounds parse the lock once")
        try write(pid: Int(getpid()) + 1)
        _ = await scanner.scanGeneration(now: now.addingTimeInterval(10), processTable: [])
        _ = await scanner.scanGeneration(now: now.addingTimeInterval(11), processTable: [])
        let changed = await scanner.workCounts
        XCTAssertEqual(changed.lockParses, 2, "a changed lock is parsed exactly once more")
    }

    func testQueuedCancellationAndOverlappingScansCannotPublishMixedGeneration() async throws {
        let now = Date()
        let f = try fixture(now: now)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let processes = Processes()
        processes.entered = DispatchSemaphore(value: 0)
        processes.release = DispatchSemaphore(value: 0)
        let scanner = f.scanner(processes: processes)
        let first = Task { await scanner.scan(now: now) }
        XCTAssertEqual(processes.entered?.wait(timeout: .now() + 5), .success)
        let cancelled = Task { await scanner.scan(now: now.addingTimeInterval(1)) }
        cancelled.cancel()
        processes.release?.signal()
        let published = await first.value
        let rejected = await cancelled.value
        XCTAssertEqual(published.count, 3)
        XCTAssertTrue(rejected.isEmpty)
        let latest = await scanner.scan(now: now.addingTimeInterval(2))
        XCTAssertTrue(latest.allSatisfy { $0.sourceObservedAt == now.addingTimeInterval(2) })
    }
}
