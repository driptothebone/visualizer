import ClaudeVisualizerCore
import Foundation
import VisualizerTestSupport
@testable import VisualizerCollectorKit
import XCTest

/// P4, Hermes: fixture `state.db` files built here give golden rows through the
/// P1 contract (docs/LINUX-COLLECTOR-PLAN.md). Every test has its own
/// temporary Hermes home; nothing reads a real one.
final class HermesCollectorTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-11-12T08:00:00Z")!
    private var fixture: HermesFixture { HermesFixture(now: now) }
    private var folder: URL!
    private var root: URL { folder.appendingPathComponent("hermes-home", isDirectory: true) }

    override func setUpWithError() throws {
        folder = try LinuxFixtures.temporaryFolder()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("profiles"),
                                                withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// A process table that can be read: this process, plus `extra`.
    private func processes(_ extra: [CollectorProcess] = []) -> FixedProcessTable {
        FixedProcessTable([CollectorProcess(pid: ProcessInfo.processInfo.processIdentifier, executablePath: "/usr/bin/fixture-collector")] + extra)
    }

    private func collect(_ table: ProcessTable? = nil) throws -> CollectorReading {
        try HermesCollector(root: root, machineID: "linux-fixture").collect(processes: table ?? processes(), now: now)
    }

    private func json(_ row: CollectorSession) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any])
    }

    /// The row's Hermes conversation block, as the document carries it.
    private func scope(_ row: CollectorSession) throws -> HermesConversationMetadata? {
        guard let block = try json(row)["hermesConversation"] else { return nil }
        return try JSONDecoder().decode(HermesConversationMetadata.self,
                                        from: JSONSerialization.data(withJSONObject: block))
    }

    // MARK: - Golden rows

    /// One working conversation of two segments and a finished agent, one idle
    /// conversation that recorded no model or backend, and one empty
    /// conversation.
    private var alphaSessions: [HermesFixture.Session] {
        [
            .init(id: "a-root", startedAgo: 3_600, endedAgo: 1_800, endReason: "compression", lastActivityAgo: 1_800,
                  model: "fixture-model-alpha", billingProvider: "fixture-backend-beta",
                  billingBaseURL: "https://openrouter.ai/api/v1", input: 1_000, output: 200, messages: 4),
            .init(id: "a-cont", title: "Fixture chat", startedAgo: 1_790, lastActivityAgo: 20, activity: "executing tool: terminal",
                  parent: "a-root", model: "fixture-model-alpha", billingProvider: "fixture-backend-beta",
                  billingBaseURL: "https://openrouter.ai/api/v1", input: 500, output: 100, cacheRead: 50,
                  cost: 0.12346, messages: 4),
            .init(id: "a-agent", source: "subagent", startedAgo: 600, endedAgo: 300, lastActivityAgo: 300,
                  parent: "a-cont", model: "fixture-model-delta", billingProvider: "fixture-backend-epsilon",
                  input: 300, messages: 2),
            .init(id: "b-root", startedAgo: 1_200, lastActivityAgo: 600, input: 10, cost: 0, messages: 2),
            .init(id: "c-empty", startedAgo: 100, lastActivityAgo: 100),
        ]
    }

    func testGoldenRowsGroupConversationsAndKeepUnknownsAbsent() throws {
        try fixture.profile("alpha", root: root, sessions: alphaSessions,
                            routing: [(key: "agent:alpha:cli:fixture", session: "a-cont", promptTokens: 42_000)])
        let reading = try collect()
        XCTAssertNil(reading.rateLimits, "Hermes writes no subscription limits for the collector to read")
        XCTAssertEqual(reading.sessions.count, 2, "two conversations; the empty one is excluded")

        // Grouping: two segments are one conversation, numbered by the
        // conversation's start; the agent is its child, not a row.
        let working = try XCTUnwrap(reading.sessions.first { $0.displayName == "Alpha 1" })
        let idle = try XCTUnwrap(reading.sessions.first { $0.displayName == "Alpha 2" })
        XCTAssertEqual(working.id, HermesConversationRules.presentationID(
            machineID: "linux-fixture", profileName: "alpha", rootID: "a-root", segmentID: "a-cont"))
        XCTAssertEqual(try scope(working), HermesConversationMetadata.make(
            machineID: "linux-fixture", profileName: "alpha", profileLabel: "Alpha", kind: .conversation, ordinal: 1,
            title: "Fixture chat"))
        XCTAssertEqual(try scope(idle)?.ordinal, 2)
        // A conversation without a title is labelled as the Mac labels it.
        XCTAssertEqual(try scope(idle)?.title, "cli")

        XCTAssertEqual(working.provider, "hermes")
        XCTAssertEqual(working.role, "session")
        XCTAssertEqual(working.status, "working")
        XCTAssertEqual(working.operationalState, "working")
        XCTAssertEqual(working.model, "fixture-model-alpha")
        XCTAssertEqual(working.backendProvider, "fixture-backend-beta")
        XCTAssertEqual(working.route, "OpenRouter")
        XCTAssertEqual(working.contextUsed, 42_000)
        XCTAssertNil(working.contextLimit, "no known window for a fixture model")
        // Both segments and the agent: 1000+200 + 500+100+50 + 300.
        XCTAssertEqual(working.tokens, CollectorTokens(total: 2_150))
        XCTAssertEqual(working.costs, CollectorCosts(totalUSD: 0.1235))
        XCTAssertEqual(working.timestamps?.startedAt, now.addingTimeInterval(-1_790))
        XCTAssertEqual(working.timestamps?.lastActiveAt, now.addingTimeInterval(-20))
        XCTAssertEqual(working.timestamps?.sourceObservedAt, now)

        let agent = try XCTUnwrap(working.children.first)
        XCTAssertEqual(working.children.count, 1)
        XCTAssertEqual(agent.role, "agent")
        XCTAssertEqual(agent.status, "dead")
        XCTAssertEqual(agent.model, "fixture-model-delta")
        XCTAssertEqual(agent.backendProvider, "fixture-backend-epsilon")
        XCTAssertEqual(agent.tokens?.total, 300)
        XCTAssertEqual(agent.timestamps?.endedAt, now.addingTimeInterval(-300))

        // The idle conversation recorded no model, backend or price: they are
        // absent from the document, not empty strings or zero.
        XCTAssertEqual(idle.status, "available")
        XCTAssertEqual(idle.operationalState, "free")
        let idleJSON = try json(idle)
        for key in ["model", "backendProvider", "route", "costs", "contextUsed", "contextLimit", "contextFraction"] {
            XCTAssertNil(idleJSON[key], "\(key) was not recorded, so it is absent")
        }
        XCTAssertEqual(idle.tokens?.total, 10)
    }

    /// The document the Mac reads: through the projection and `PeerState`.
    func testGoldenRowsSurviveTheMacPath() throws {
        try fixture.profile("alpha", root: root, sessions: alphaSessions)
        let state = CollectorState.collect(machineName: "linux-fixture", now: now,
                                           collectors: [HermesCollector(root: root, machineID: "linux-fixture")],
                                           processes: processes())
        XCTAssertEqual(state.unreadProviders, [])
        let document = try LinuxFixtures.jsonObject(try state.encoded())
        XCTAssertEqual(document["counts"] as? [String: Int], ["total": 2, "active": 1, "available": 1, "dead": 0])
        let rows = try XCTUnwrap(document["sessions"] as? [[String: Any]])
        let known = try XCTUnwrap(rows.first { $0["status"] as? String == "working" })
        let values = [document["machineName"], known["provider"], known["model"], known["backendProvider"]]
            .compactMap { $0 as? String }
        XCTAssertEqual(Set(values).count, 4, "machine, tool, model and backend are four separate values")
        XCTAssertNotNil(known["hermesConversation"])

        let decoded = try PeerState.decode(try NetworkStateProjection.encode(try state.encoded()))
        XCTAssertEqual(decoded.sessions.count, 2)
        XCTAssertEqual(Set(decoded.sessions.map(\.provider)), ["hermes"])
        XCTAssertEqual(Set(decoded.sessions.compactMap(\.model)), ["fixture-model-alpha"])
    }

    // MARK: - Model and backend come only from what the session recorded

    func testServedRouteGivesModelAndBackend() throws {
        try fixture.profile("gamma", root: root, sessions: [
            .init(id: "g-root", startedAgo: 900, lastActivityAgo: 60, input: 40, messages: 2),
        ], usage: [.init(session: "g-root", model: "fixture-model-usage", provider: "fixture-backend-usage",
                         baseURL: "https://api.deepseek.com/v1")])
        let row = try XCTUnwrap(try collect().sessions.first)
        XCTAssertEqual(row.model, "fixture-model-usage")
        XCTAssertEqual(row.backendProvider, "fixture-backend-usage")
        XCTAssertEqual(row.route, "DeepSeek API")
    }

    func testMissingBackendIsNeverCopiedFromToolOrModel() throws {
        // A model id that looks like `provider/model`, and no backend recorded
        // anywhere (no billing column, no model_config, no usage row).
        try fixture.profile("delta", root: root, sessions: [
            .init(id: "d-root", startedAgo: 900, lastActivityAgo: 60, model: "fixture-backend-guess/fixture-model",
                  input: 40, messages: 2),
        ])
        let row = try XCTUnwrap(try collect().sessions.first)
        XCTAssertEqual(row.model, "fixture-backend-guess/fixture-model")
        XCTAssertNil(row.backendProvider, "not the tool, not split out of the model")
        XCTAssertNil(row.route)
        XCTAssertNil(try json(row)["backendProvider"])
    }

    func testUnknownModelIsAbsent() throws {
        try fixture.profile("echo", root: root, sessions: [
            .init(id: "e-root", startedAgo: 900, lastActivityAgo: 60, billingProvider: "fixture-backend-only",
                  input: 40, messages: 2),
        ], routing: [(key: "agent:echo:cli:x", session: "e-root", promptTokens: 9_000)])
        let row = try XCTUnwrap(try collect().sessions.first)
        XCTAssertNil(row.model)
        XCTAssertNil(try json(row)["model"])
        XCTAssertEqual(row.backendProvider, "fixture-backend-only")
        XCTAssertNil(row.contextUsed, "a context reading needs a model, as on the Mac")
    }

    // MARK: - Liveness

    // The machine booted 40 days before `now`; its clock runs at 100 ticks a
    // second. A fixture gateway started 123,456.78 s after that boot.
    private var boot: Date { now.addingTimeInterval(-40 * 86_400) }
    private var bootReference: HermesCollector.BootReference { .init(bootTime: boot, ticksPerSecond: 100) }
    private let gatewayTicks = 12_345_678
    private var gatewayStart: Date { boot.addingTimeInterval(Double(gatewayTicks) / 100) }

    private func collect(_ table: ProcessTable, boot reference: HermesCollector.BootReference?) throws -> CollectorReading {
        try HermesCollector(root: root, machineID: "linux-fixture", bootReference: { reference })
            .collect(processes: table, now: now)
    }

    /// A quiet routed chat in profile `kilo`: only a running gateway keeps it
    /// in play. Writes the profile's `gateway.lock` with `startTime` and
    /// `home` (the profile's own home by default).
    private func routedChat(lockStartTime startTime: Int, home: String? = nil, pid: Int32 = 4242) throws {
        let profileHome = root.appendingPathComponent("profiles/kilo", isDirectory: true)
        if !FileManager.default.fileExists(atPath: profileHome.appendingPathComponent("state.db").path) {
            try fixture.profile("kilo", root: root, sessions: [
                .init(id: "k-chat", source: "telegram", startedAgo: 7_200, lastActivityAgo: 5_000, input: 20, messages: 2),
            ], routing: [(key: "agent:kilo:telegram:fixture", session: "k-chat", promptTokens: nil)])
        }
        let lock = "{\"kind\": \"hermes-gateway\", \"pid\": \(pid), \"start_time\": \(startTime), \"hermes_home\": \"\(home ?? profileHome.path)\"}"
        try Data(lock.utf8).write(to: profileHome.appendingPathComponent("gateway.lock"))
    }

    /// Stock Linux Hermes writes `start_time` as `/proc/<pid>/stat` field 22:
    /// clock ticks since boot.
    func testLinuxGatewayLockProvesARunningGatewayForARoutedChat() throws {
        try routedChat(lockStartTime: gatewayTicks)
        let gateway = CollectorProcess(pid: 4242, startedAt: gatewayStart, executablePath: "/usr/bin/python3.12")
        let live = try XCTUnwrap(try collect(processes([gateway]), boot: bootReference).sessions.first)
        XCTAssertEqual(live.status, "available")
        XCTAssertEqual(try collect(processes([gateway]), boot: bootReference).sessions.count, 1)
    }

    func testAdmissionSurvivesUnrelatedWALCommitDuringIdentify() throws {
        try admissionDuringIdentify(lateFirstReplies: false)
    }

    /// A loaded runner can answer after the scan's identify deadline. That
    /// scan never read the reply, so its row proves nothing about the commit
    /// made during identify; the check repeats it. Here the first reply of
    /// every step comes too late.
    func testAdmissionCheckRepeatsAScanThatMissedTheIdentifyReply() throws {
        try admissionDuringIdentify(lateFirstReplies: true)
    }

    private func admissionDuringIdentify(lateFirstReplies: Bool) throws {
        let home = root.appendingPathComponent("profiles/kilo")
        try fixture.profile("kilo", root: root, sessions: [
            .init(id: "k-chat", source: "telegram", startedAgo: 7_200, lastActivityAgo: 5_000, input: 20, messages: 2),
            .init(id: "k-other-chat", source: "telegram", startedAgo: 7_200, lastActivityAgo: 5_000, input: 20, messages: 2),
        ], routing: [(key: "agent:kilo:telegram:fixture", session: "k-chat", promptTokens: nil)])
        let peer = try HermesIdentifyFixture(home: root, instanceID: "fixture-owner", epoch: 99, served: [root, home])
        defer { peer.stop() }
        try routedChat(lockStartTime: peer.startTime, pid: peer.pid)
        let db = home.appendingPathComponent("state.db")
        let writer = try FixtureDatabases.Writer(db)
        defer { writer.close() }
        try writer.execute(["""
            PRAGMA journal_mode=WAL;
            ALTER TABLE sessions ADD runtime_generation INTEGER NOT NULL DEFAULT 0;
            CREATE TABLE runtime_epoch(singleton INTEGER PRIMARY KEY, epoch INTEGER, instance_id TEXT);
            INSERT INTO runtime_epoch VALUES (1, 9, 'fixture-owner');
            CREATE TABLE session_admissions(target_session_id TEXT, status TEXT, owner_epoch INTEGER, generation INTEGER);
            INSERT INTO session_admissions VALUES ('k-chat','started',9,0);
            CREATE TABLE session_turn_leases(conversation_id TEXT PRIMARY KEY, holder TEXT, acquired_at REAL, expires_at REAL);
            UPDATE sessions SET last_activity_description='' WHERE id='k-chat';
            """])
        let gateway = CollectorProcess(pid: peer.pid, startedAt: bootReference.bootTime.addingTimeInterval(Double(peer.startTime) / 100),
                                       executablePath: "/usr/bin/python3.12")
        let table = processes([gateway])
        var answered = peer.replies.count
        /// One scan whose identify reply the collector read, with the
        /// fixture's account of that reply. Every scan here makes exactly
        /// one identify request. `arm` runs before each attempt.
        func status(arm: (_ retry: Bool) throws -> Void = { _ in }) throws -> (state: String?, reply: HermesIdentifyFixture.Reply) {
            var attempts = 0
            while true {
                attempts += 1
                if lateFirstReplies && attempts == 1 {
                    // Well past the collector's reply deadline.
                    try peer.delayNextReplies(1, by: 0.4)
                }
                try arm(attempts > 1)
                let rows = try collect(table, boot: bootReference).sessions
                answered += 1
                let reply = try peer.reply(answered)
                if reply.delivered {
                    if lateFirstReplies {
                        XCTAssertGreaterThan(attempts, 1, "a reply after the deadline was read")
                    }
                    return (try XCTUnwrap(rows.first).operationalState, reply)
                }
                guard attempts < 5 else {
                    throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "every identify reply came too late"])
                }
            }
        }
        XCTAssertEqual(try status().state, "working")
        let unrelated = try status { _ in
            try peer.commitBeforeNextReply(database: db,
                sql: "UPDATE sessions SET input_tokens=input_tokens+10,last_activity_at=last_activity_at+1 WHERE id='k-other-chat'")
        }
        XCTAssertTrue(unrelated.reply.committed)
        XCTAssertEqual(unrelated.state, "working", "another session's commit must not interrupt Working")
        XCTAssertEqual(try status().state, "working")
        let settled = try status { retry in
            // A missed attempt has already settled the turn: start it again.
            if retry { try peer.commitNow(database: db, sql: "UPDATE session_admissions SET status='started'") }
            try peer.commitBeforeNextReply(database: db, sql: "UPDATE session_admissions SET status='terminal'")
        }
        XCTAssertTrue(settled.reply.committed)
        XCTAssertEqual(settled.state, "free", "a real settlement during identify must still clear Working")
        XCTAssertEqual(peer.replies.count, answered, "one identify request per scan")
    }

    func testGatewayAdmissionStaysWorkingAcrossApprovalAndLeaseRelease() throws {
        let home = root.appendingPathComponent("profiles/kilo")
        // The launch store's epoch is not this secondary store's epoch.
        let peer = try HermesIdentifyFixture(home: root, instanceID: "fixture-owner", epoch: 99, served: [root, home])
        defer { peer.stop() }
        try routedChat(lockStartTime: peer.startTime, pid: peer.pid)
        let db = root.appendingPathComponent("profiles/kilo/state.db")
        let writer = try FixtureDatabases.Writer(db)
        defer { writer.close() }
        let at = now.timeIntervalSince1970
        try writer.execute(["""
            ALTER TABLE sessions ADD runtime_generation INTEGER NOT NULL DEFAULT 0;
            UPDATE sessions SET runtime_generation=4 WHERE id='k-chat';
            CREATE TABLE runtime_epoch(singleton INTEGER PRIMARY KEY, epoch INTEGER, instance_id TEXT);
            INSERT INTO runtime_epoch VALUES (1, 7, 'fixture-owner');
            CREATE TABLE session_admissions(target_session_id TEXT, status TEXT, owner_epoch INTEGER, generation INTEGER);
            INSERT INTO session_admissions VALUES ('k-chat','started',7,4);
            CREATE TABLE session_turn_leases(conversation_id TEXT PRIMARY KEY, holder TEXT, acquired_at REAL, expires_at REAL);
            INSERT INTO session_turn_leases VALUES ('k-chat','fixture-holder',\(at-400),\(at+240));
            UPDATE sessions SET last_activity_description='waiting for user approval (10s elapsed)' WHERE id='k-chat';
            """])
        let gateway = CollectorProcess(pid: peer.pid, startedAt: bootReference.bootTime.addingTimeInterval(Double(peer.startTime) / 100),
                                       executablePath: "/usr/bin/python3.12")
        let table = processes([gateway])
        func row() throws -> CollectorSession { try XCTUnwrap(try collect(table, boot: bootReference).sessions.first) }
        XCTAssertEqual(try row().operationalState, "working")
        try writer.execute(["DELETE FROM session_turn_leases;", "UPDATE sessions SET last_activity_description='';"])
        XCTAssertEqual(try row().operationalState, "working", "approval and lease release are not turn settlement")
        try peer.publish(epoch: 99, served: [root])
        XCTAssertEqual(try row().operationalState, "free", "a live process must be serving this store")
        try peer.publish(epoch: 99, served: [root, home])
        try writer.execute(["UPDATE runtime_epoch SET instance_id='other-owner';"])
        XCTAssertEqual(try row().operationalState, "free", "the DB cannot vouch for a different owner's epoch")
        try writer.execute(["UPDATE runtime_epoch SET instance_id=X'0102';"])
        XCTAssertEqual(try row().operationalState, "free", "an unreadable optional query cannot drop the row")
        try writer.execute(["UPDATE runtime_epoch SET instance_id='fixture-owner';"])
        XCTAssertEqual(try row().operationalState, "working")
        XCTAssertEqual(try collect(processes(), boot: bootReference).sessions, [], "cannot trust an orphaned admission")
        try writer.execute(["UPDATE session_admissions SET status='terminal';"])
        XCTAssertEqual(try row().operationalState, "free")
        try writer.execute(["UPDATE session_admissions SET status='started',generation=3;"])
        XCTAssertEqual(try row().operationalState, "free", "a stale generation cannot wake another turn")
    }

    func testReviewParkedProfileCannotBorrowReplacementGatewayProcess() throws {
        try routedChat(lockStartTime: gatewayTicks)
        let writer = try FixtureDatabases.Writer(root.appendingPathComponent("profiles/kilo/state.db"))
        defer { writer.close() }
        try writer.execute(["""
            ALTER TABLE sessions ADD runtime_generation INTEGER NOT NULL DEFAULT 6;
            UPDATE sessions SET last_activity_description='';
            CREATE TABLE runtime_epoch(singleton INTEGER PRIMARY KEY, epoch INTEGER, instance_id TEXT);
            INSERT INTO runtime_epoch VALUES (1, 9, 'dead-owner');
            CREATE TABLE session_admissions(target_session_id TEXT, status TEXT, owner_epoch INTEGER, generation INTEGER);
            INSERT INTO session_admissions VALUES ('k-chat','started',9,6);
            """])
        XCTAssertEqual(try collect(processes(), boot: bootReference).sessions, [])
        // A failed store open leaves the replacement's live PID/start in the lock,
        // but cannot advance the old DB epoch or claim service of this profile.
        try routedChat(lockStartTime: gatewayTicks + 10_000)
        let replacement = CollectorProcess(pid: 4242, startedAt: gatewayStart.addingTimeInterval(100),
                                           executablePath: "/usr/bin/python3.12")
        let reference = bootReference
        let reading = try HermesCollector(root: root, machineID: "linux-fixture", bootReference: { reference })
            .collect(processes: processes([replacement]), now: now.addingTimeInterval(10_000))
        XCTAssertEqual(reading.sessions.first?.operationalState, "free")
    }

    func testReviewInterruptedRuntimeTableMigrationPreservesBothProfiles() throws {
        try fixture.profile("alpha", root: root, sessions: alphaSessions)
        try routedChat(lockStartTime: gatewayTicks)
        let writer = try FixtureDatabases.Writer(root.appendingPathComponent("profiles/kilo/state.db"))
        defer { writer.close() }
        // Stock SCHEMA_SQL creates both tables before reconciling sessions.runtime_generation.
        try writer.execute(["""
            CREATE TABLE runtime_epoch(singleton INTEGER PRIMARY KEY CHECK (singleton=1),epoch INTEGER NOT NULL CHECK (epoch>0),instance_id TEXT NOT NULL);
            CREATE TABLE session_admissions(seq INTEGER PRIMARY KEY AUTOINCREMENT,admission_id TEXT NOT NULL UNIQUE,request_id TEXT NOT NULL,principal_id TEXT NOT NULL,target_session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE RESTRICT,lineage_json TEXT NOT NULL,payload_json TEXT NOT NULL,payload_digest TEXT NOT NULL,intent TEXT NOT NULL CHECK (intent IN ('queue','steer','redirect')),status TEXT NOT NULL CHECK (status IN ('queued','started','unknown','terminal')),outcome TEXT,owner_epoch INTEGER,generation INTEGER,UNIQUE(principal_id,target_session_id,request_id),CHECK(status!='started' OR (owner_epoch IS NOT NULL AND generation IS NOT NULL)));
            CREATE INDEX session_admissions_pending ON session_admissions(target_session_id,status,seq);
            """])
        let gateway = CollectorProcess(pid: 4242, startedAt: gatewayStart, executablePath: "/usr/bin/python3.12")
        let rows = try collect(processes([gateway]), boot: bootReference).sessions
        let profiles = try rows.map { (label: try scope($0)?.profileLabel, state: $0.operationalState) }
        XCTAssertEqual(Set(profiles.compactMap(\.label)), ["Alpha", "Kilo"])
        XCTAssertEqual(profiles.first { $0.label == "Kilo" }?.state, "free")
    }

    /// The same live gateway, a lock shaped as the Mac's Hermes writes it
    /// (epoch hundredths): not this machine's start unit, so not proof.
    func testMacShapedLockDoesNotProveALinuxGateway() throws {
        try routedChat(lockStartTime: Int(gatewayStart.timeIntervalSince1970 * 100))
        let gateway = CollectorProcess(pid: 4242, startedAt: gatewayStart, executablePath: "/usr/bin/python3.12")
        XCTAssertEqual(try collect(processes([gateway]), boot: bootReference).sessions, [])
    }

    /// PID reuse: the pid now belongs to a later process (one second or more
    /// after the recorded start), whatever it is.
    func testReusedPidIsNotTheLockedGateway() throws {
        try routedChat(lockStartTime: gatewayTicks)
        for later in [1.5, 30, 86_400] {
            let reused = CollectorProcess(pid: 4242, startedAt: gatewayStart.addingTimeInterval(later),
                                          executablePath: "/usr/bin/python3.12")
            XCTAssertEqual(try collect(processes([reused]), boot: bootReference).sessions, [], "\(later) s later")
        }
        let earlier = CollectorProcess(pid: 4242, startedAt: gatewayStart.addingTimeInterval(-30),
                                       executablePath: "/usr/bin/python3.12")
        XCTAssertEqual(try collect(processes([earlier]), boot: bootReference).sessions, [])
        // Within a second of the recorded start is the same process.
        let same = CollectorProcess(pid: 4242, startedAt: gatewayStart.addingTimeInterval(0.4),
                                    executablePath: "/usr/bin/python3.12")
        XCTAssertEqual(try collect(processes([same]), boot: bootReference).sessions.count, 1)
    }

    func testLockedPidThatIsNotAPythonGatewayIsNotProof() throws {
        try routedChat(lockStartTime: gatewayTicks)
        let other = CollectorProcess(pid: 4242, startedAt: gatewayStart, executablePath: "/usr/bin/fixture-shell")
        XCTAssertEqual(try collect(processes([other]), boot: bootReference).sessions, [])
        let unreadableExecutable = CollectorProcess(pid: 4242, startedAt: gatewayStart, executablePath: nil)
        XCTAssertEqual(try collect(processes([unreadableExecutable]), boot: bootReference).sessions, [])
    }

    func testLockNamingAnotherHomeOrAnUnknownStartIsNotProof() throws {
        try routedChat(lockStartTime: gatewayTicks, home: root.appendingPathComponent("profiles/other").path)
        let gateway = CollectorProcess(pid: 4242, startedAt: gatewayStart, executablePath: "/usr/bin/python3.12")
        XCTAssertEqual(try collect(processes([gateway]), boot: bootReference).sessions, [])

        try routedChat(lockStartTime: gatewayTicks)
        let unknownStart = CollectorProcess(pid: 4242, startedAt: nil, executablePath: "/usr/bin/python3.12")
        XCTAssertEqual(try collect(processes([unknownStart]), boot: bootReference).sessions, [])
        // Without a boot time the ticks cannot be placed: nothing is proved.
        XCTAssertEqual(try collect(processes([gateway]), boot: nil).sessions, [])
    }

    /// Other tick rates (`CLK_TCK`) are measured at their own rate.
    func testTicksAreMeasuredAtTheMachinesClockRate() throws {
        try routedChat(lockStartTime: 24_691_356)   // 123,456.78 s at 200 ticks a second
        let gateway = CollectorProcess(pid: 4242, startedAt: gatewayStart, executablePath: "/usr/bin/python3.12")
        let at200 = HermesCollector.BootReference(bootTime: boot, ticksPerSecond: 200)
        XCTAssertEqual(try collect(processes([gateway]), boot: at200).sessions.count, 1)
    }

    /// `host_start_time` of a background command is the same ticks since boot:
    /// the live process is confirmed by that, not by epoch hundredths.
    func testBackgroundCommandIsConfirmedByLinuxStartTicks() throws {
        let collector = HermesCollector(root: root, machineID: "linux-fixture", bootReference: { self.bootReference })
        func write(hostStart: Int?) throws {
            let start = hostStart.map { ", \"host_start_time\": \($0)" } ?? ""
            let json = "[{\"session_id\": \"proc_fixture1\", \"pid\": 5151, \"command\": \"sleep 600\", \"owner_task_id\": \"owner-1\"\(start)}]"
            try Data(json.utf8).write(to: root.appendingPathComponent("processes.json"))
        }
        let live = CollectorProcess(pid: 5151, startedAt: gatewayStart, executablePath: "/usr/bin/sleep")
        let table = processes([live])

        try write(hostStart: gatewayTicks)
        XCTAssertEqual(collector.liveBackgroundProcesses([], processes: table).map(\.id), ["proc_fixture1"])
        // A recycled pid (a different start) is not the command Hermes started.
        try write(hostStart: gatewayTicks - 3_000)
        XCTAssertEqual(collector.liveBackgroundProcesses([], processes: table).map(\.id), [])
        // Epoch hundredths are not this machine's unit.
        try write(hostStart: Int(gatewayStart.timeIntervalSince1970 * 100))
        XCTAssertEqual(collector.liveBackgroundProcesses([], processes: table).map(\.id), [])
        // Without a boot time no entry can be confirmed.
        let blind = HermesCollector(root: root, machineID: "linux-fixture", bootReference: { nil })
        try write(hostStart: gatewayTicks)
        XCTAssertEqual(blind.liveBackgroundProcesses([], processes: table).map(\.id), [])
    }

    /// #42 review 1: a conversation busy only with a background command reads
    /// `agentsWorking` for its badge. This machine sends the shell count so
    /// the Mac can tell that from agent work, and the Mac counts no task.
    func testABackgroundCommandSendsItsCountAndIsNoActiveTaskOnTheMac() throws {
        try routedChat(lockStartTime: gatewayTicks)
        let gateway = CollectorProcess(pid: 4242, startedAt: gatewayStart, executablePath: "/usr/bin/python3.12")
        let command = CollectorProcess(pid: 5151, startedAt: gatewayStart, executablePath: "/usr/bin/sleep")
        let entries = "[{\"session_id\": \"proc_fixture1\", \"pid\": 5151, \"command\": \"sleep 600\", "
            + "\"owner_task_id\": \"k-chat\", \"host_start_time\": \(gatewayTicks)}]"
        try Data(entries.utf8).write(to: root.appendingPathComponent("processes.json"))
        let collector = HermesCollector(root: root, machineID: "linux-fixture", bootReference: { self.bootReference })

        func read(_ table: ProcessTable) throws -> (row: CollectorSession, peer: PeerSession) {
            let state = CollectorState.collect(machineName: "linux-fixture", now: now,
                                               collectors: [collector], processes: table)
            let row = try XCTUnwrap(state.sessions.first)
            let peer = try PeerState.decode(try NetworkStateProjection.encode(try state.encoded()))
            return (row, try XCTUnwrap(peer.sessions.first))
        }
        let busy = try read(processes([gateway, command]))
        XCTAssertEqual(busy.row.status, "available")
        XCTAssertEqual(busy.row.operationalState, "agentsWorking", "the badge")
        XCTAssertEqual(busy.row.shellCount, 1)
        XCTAssertEqual(busy.row.monitorCount, 0)
        XCTAssertEqual(busy.peer.operationalState, "agentsWorking")
        XCTAssertEqual(busy.peer.shellCount, 1)
        XCTAssertEqual(busy.peer.monitorCount, 0)
        XCTAssertFalse(PeerRules.hasActiveWork(busy.peer), "background work alone is no Active Tasks entry")
        XCTAssertNil(busy.peer.runTimerStart)

        // The process table confirms that the command ended.
        let done = try read(processes([gateway]))
        XCTAssertEqual(done.row.operationalState, "free")
        XCTAssertEqual(done.row.shellCount, 0)
        XCTAssertEqual(done.row.monitorCount, 0)
        XCTAssertEqual(try json(done.row)["shellCount"] as? Int, 0)
        XCTAssertEqual(done.peer.shellCount, 0)
        XCTAssertEqual(done.peer.monitorCount, 0)
        XCTAssertFalse(PeerRules.hasActiveWork(done.peer))
    }

    func testSystemBootReferenceReadsTheRunningMachine() throws {
        let reference = try XCTUnwrap(HermesCollector.systemBootReference())
        XCTAssertLessThan(reference.bootTime, Date())
        XCTAssertGreaterThan(reference.ticksPerSecond, 0)
    }

    func testUnreadableProcessTableMakesStatusUnknown() throws {
        try fixture.profile("alpha", root: root, sessions: alphaSessions)
        let rows = try collect(FixedProcessTable([])).sessions
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows.compactMap(\.status)), ["unknown"])
        XCTAssertEqual(Set(rows.compactMap(\.operationalState)), ["unknown"])
        XCTAssertTrue(rows.allSatisfy { $0.shellCount == nil && $0.monitorCount == nil })
        XCTAssertTrue(rows.allSatisfy { $0.timestamps?.currentTaskStartedAt == nil })
    }

    // MARK: - Failure stays unknown

    func testUnreadableTrackedProfileMakesTheWholePassUnknown() throws {
        try fixture.profile("alpha", root: root, sessions: alphaSessions)
        let broken = root.appendingPathComponent("profiles/broken", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 4_096).write(to: broken.appendingPathComponent("state.db"))
        try FixtureDatabases.touch(broken.appendingPathComponent("state.db"), now.addingTimeInterval(-30))

        XCTAssertThrowsError(try collect()) { error in
            XCTAssertEqual(error as? HermesCollector.ReadError, .profileUnreadable)
        }
        let state = CollectorState.collect(machineName: "linux-fixture", now: now,
                                           collectors: [HermesCollector(root: root, machineID: "linux-fixture")],
                                           processes: processes())
        XCTAssertEqual(state.unreadProviders, ["hermes"])
        XCTAssertTrue(state.sessions.isEmpty)
    }

    func testProfileOutsideTheRosterIsNotRead() throws {
        try fixture.profile("alpha", root: root, sessions: alphaSessions)
        // An old, unreadable profile with no gateway: not tracked, never opened.
        let old = root.appendingPathComponent("profiles/old", isDirectory: true)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 4_096).write(to: old.appendingPathComponent("state.db"))
        try FixtureDatabases.touch(old.appendingPathComponent("state.db"), now.addingTimeInterval(-3 * 86_400))
        XCTAssertEqual(try collect().sessions.count, 2)
    }

    func testNoHermesHomeIsAKnownEmptyReading() throws {
        let reading = try HermesCollector(root: folder.appendingPathComponent("absent"), machineID: "linux-fixture")
            .collect(processes: processes(), now: now)
        XCTAssertEqual(reading.sessions, [])
    }

    func testDefaultRootFollowsTheMacsResolution() {
        let home = URL(fileURLWithPath: "/fixture-home")
        XCTAssertEqual(HermesCollector.defaultRoot(environment: [:], home: home).path,
                       "/fixture-home/" + "." + "hermes")
        XCTAssertEqual(HermesCollector.defaultRoot(environment: ["HERMES_HOME": "/fixture-hermes"], home: home).path,
                       "/fixture-hermes")
        XCTAssertEqual(HermesCollector.defaultRoot(environment: ["HERMES_HOME": "relative"], home: home).path,
                       "/fixture-home/" + "." + "hermes")
    }

    // MARK: - The source database and its WAL are untouched

    /// A cleanly closed WAL database: opening it in place, even read-only,
    /// would create `-wal` and `-shm` in Hermes' folder. It is read from a
    /// private snapshot instead, and the folder is byte-for-byte unchanged.
    func testCleanWALDatabaseIsReadFromASnapshotAndLeftUntouched() throws {
        let database = try fixture.profile("alpha", root: root, sessions: alphaSessions)
        let profileFolder = database.deletingLastPathComponent()
        let before = FixtureDatabases.folderStamps(profileFolder)
        XCTAssertEqual(Set(before.keys), ["state.db"], "the fixture starts with no sidecars")

        XCTAssertEqual(try collect().sessions.count, 2)
        XCTAssertEqual(CollectorSQLite.readReportingAccess(databaseURL: database) { _ in true }?.access, .privateSnapshot)

        XCTAssertEqual(FixtureDatabases.folderStamps(profileFolder), before)
    }

    /// Hermes running: its writer holds the WAL, which carries a session the
    /// main file does not have yet. The read sees it, in place, and leaves the
    /// database and the WAL byte-for-byte as they were.
    func testLiveWALIsReadInPlaceAndNotChanged() throws {
        let database = try fixture.profile("alpha", root: root, sessions: alphaSessions)
        let writer = try FixtureDatabases.Writer(database)
        defer { writer.close() }
        try writer.execute(fixture.statements(sessions: [
            .init(id: "w-live", startedAgo: 300, lastActivityAgo: 30, model: "fixture-model-wal", input: 5, messages: 2),
        ]).filter { !$0.contains("CREATE TABLE") })
        let wal = URL(fileURLWithPath: database.path + "-wal")
        let mainBefore = try XCTUnwrap(FixtureDatabases.Stamp(database))
        let walBefore = try XCTUnwrap(FixtureDatabases.Stamp(wal))
        XCTAssertGreaterThan(walBefore.size, 0, "the new session lives in the WAL only")
        let namesBefore = Set(FixtureDatabases.folderStamps(database.deletingLastPathComponent()).keys)

        let rows = try collect().sessions
        XCTAssertTrue(rows.contains { $0.model == "fixture-model-wal" }, "the WAL's rows are read")
        XCTAssertEqual(CollectorSQLite.readReportingAccess(databaseURL: database) { _ in true }?.access, .inPlace)

        XCTAssertEqual(FixtureDatabases.Stamp(database), mainBefore)
        XCTAssertEqual(FixtureDatabases.Stamp(wal), walBefore)
        XCTAssertEqual(Set(FixtureDatabases.folderStamps(database.deletingLastPathComponent()).keys), namesBefore)
    }

    func testRollbackJournalDatabaseIsReadInPlaceAndLeftUntouched() throws {
        let database = try fixture.profile("alpha", root: root, wal: false, sessions: alphaSessions)
        let before = FixtureDatabases.folderStamps(database.deletingLastPathComponent())
        XCTAssertEqual(try collect().sessions.count, 2)
        XCTAssertEqual(CollectorSQLite.readReportingAccess(databaseURL: database) { _ in true }?.access, .inPlace)
        XCTAssertEqual(FixtureDatabases.folderStamps(database.deletingLastPathComponent()), before)
    }

    func testOnlyReadOnlyStatementsRun() throws {
        let database = try fixture.profile("alpha", root: root, sessions: alphaSessions)
        let wrote = CollectorSQLite.read(databaseURL: database) { connection in
            connection.json("DELETE FROM sessions;")
        }
        XCTAssertNil(wrote, "a writing statement is refused before it runs")
        XCTAssertEqual(try collect().sessions.count, 2)
    }
}
