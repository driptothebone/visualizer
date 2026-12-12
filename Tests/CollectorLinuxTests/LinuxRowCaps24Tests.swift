@testable import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

/// Issue #24: neither row cap on the way from T3 to the Mac's Antigravity
/// section may hide a recent row. T3's query limit takes the newest threads
/// first, and the peer display cap applies per tool lane, after the provider
/// filter. Every database here is a synthetic fixture; no real tool file is
/// opened.
final class LinuxRowCaps24Tests: XCTestCase {
    private typealias T3 = LinuxT3Gemini11Tests
    private var fixtures: [UsageFixtureHome] = []

    override func tearDown() {
        fixtures.forEach { $0.remove() }
        fixtures = []
        super.tearDown()
    }

    // Spelled by raw value: the release privacy scan reads a leading-dot
    // tool name as a profile folder.
    private static let toolClaude = SessionProvider(rawValue: "claude")!
    private static let toolCodex = SessionProvider(rawValue: "codex")!
    private static let toolHermes = SessionProvider(rawValue: "hermes")!
    private static let now = ISO8601DateFormatter().date(from: "2026-11-14T10:30:00Z")!
    private static let processes = FixedProcessTable([
        CollectorProcess(pid: 100, executablePath: "/usr/local/bin/visualizer-collector"),
        CollectorProcess(pid: 200, executablePath: "/opt/fixture/bin/agy"),
    ])

    private func statev2(_ rows: [String]) throws -> UsageFixtureHome {
        let fixture = try UsageFixtureHome(now: Self.now)
        fixtures.append(fixture)
        let folder = T3AntigravityInstances.stateDirectory(home: fixture.home)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FixtureDatabases.create(folder.appendingPathComponent("statev2.sqlite"), wal: true, T3.t3Schema + rows)
        return fixture
    }

    /// `count` Antigravity threads T3 last touched six weeks ago, all still
    /// `active` (T3 never moves a provider thread out of it on release), with
    /// their app threads. They are written first, so the thread index meets
    /// them before any newer thread.
    private static func oldThreads(_ count: Int) -> [String] {
        let numbers = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(count))"
        return [
            """
            \(numbers) INSERT INTO orchestration_v2_projection_provider_threads
                SELECT 'old' || i, 'old' || i, NULL, 'antigravity', NULL, 'active', 1, 1, '2026-10-01T10:00:00Z',
                       '{"nativeThreadRef":{"driver":"antigravity","nativeId":"'
                           || printf('cccccccc-0000-4000-8000-%012d', i) || '","strength":"strong"}}',
                       'antigravity', 'antigravity'
                  FROM n
            """,
            "\(numbers) INSERT INTO orchestration_v2_projection_threads SELECT 'old' || i, NULL, NULL FROM n",
        ]
    }

    /// A thread T3 last changed six weeks ago itself, recent only through
    /// its run or its session.
    private static func staleThread(_ n: Int) -> String {
        T3.providerThread(n) + ";\nUPDATE orchestration_v2_projection_provider_threads SET updated_at = '2026-10-01T10:00:00Z' WHERE provider_thread_id = 'pt\(n)'"
    }

    /// Four recent threads, written after the old ones, each recent through
    /// another moment the collector's window reads.
    private static let recentThreads = [
        // 1. The thread row itself changed at 10:00.
        T3.providerThread(1), T3.session(1, status: "ready"),
        // 2. Its session was released (stopped) at 10:20.
        staleThread(2), T3.session(2, status: "stopped", updatedAt: "2026-11-14T10:20:00Z"),
        // 3. Its run, requested six weeks ago, completed at 10:15.
        staleThread(3), T3.session(3, status: "ready", updatedAt: "2026-10-01T10:00:00Z"),
        """
        INSERT INTO orchestration_v2_projection_runs VALUES ('r3-1', 't3', 1, 'antigravity', 'pt3', 'completed',
            '2026-10-01T10:00:00Z', '2026-11-14T10:15:00.250Z', '{"modelSelection":{"model":"gemini-4-neon"},"startedAt":"2026-10-01T10:00:05Z"}')
        """,
        // 4. Its run was requested at 10:01 and is running.
        staleThread(4), T3.session(4, updatedAt: "2026-10-01T10:00:00Z"), T3.run(4, ordinal: 1, status: "running"),
    ]

    func testRecentThreadsWinOverOldOnesAtTheQueryLimit() throws {
        let fixture = try statev2(Self.oldThreads(2_000) + Self.recentThreads)
        let state = T3AntigravityInstances.stateDirectory(home: fixture.home)
        let threads = try XCTUnwrap(T3AntigravityLifecycle.threads(
            databaseURL: state.appendingPathComponent("statev2.sqlite"), instanceIDs: ["antigravity"]))
        XCTAssertEqual(threads.count, 2_000, "the limit still holds")
        for n in 1...4 { XCTAssertNotNil(threads[T3.native(n)], "recent thread \(n) is read") }

        let reading = try AntigravityCollector.standard(home: fixture.home).collect(processes: Self.processes, now: Self.now)
        XCTAssertEqual(Set(reading.sessions.map(\.id)), Set((1...4).map(T3.native)),
                       "every recent thread is a row; no old one is")
        let rows = Dictionary(uniqueKeysWithValues: reading.sessions.map { ($0.id, $0) })
        XCTAssertEqual(rows[T3.native(2)]?.lifecycle, "ended")
        XCTAssertEqual(rows[T3.native(3)]?.lifecycle, "finished")
        XCTAssertEqual(rows[T3.native(4)]?.status, "working")
    }

    func testBeyondTheLimitTheNewestThreadsAreKept() throws {
        // 2,003 threads, each changed one second after the previous one and
        // written oldest first: the three oldest are the ones past the limit.
        let rows = [
            """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2003)
            INSERT INTO orchestration_v2_projection_provider_threads
                SELECT 'pt' || i, 't' || i, NULL, 'antigravity', NULL, 'active', 1, 1,
                       strftime('%Y-%m-%dT%H:%M:%SZ', '2026-11-14T09:00:00Z', '+' || i || ' seconds'),
                       '{"nativeThreadRef":{"driver":"antigravity","nativeId":"'
                           || printf('dddddddd-0000-4000-8000-%012d', i) || '","strength":"strong"}}',
                       'antigravity', 'antigravity'
                  FROM n ORDER BY i
            """,
            "INSERT INTO orchestration_v2_projection_threads SELECT thread_id, NULL, NULL FROM orchestration_v2_projection_provider_threads",
        ]
        let fixture = try statev2(rows)
        let state = T3AntigravityInstances.stateDirectory(home: fixture.home)
        let threads = try XCTUnwrap(T3AntigravityLifecycle.threads(
            databaseURL: state.appendingPathComponent("statev2.sqlite"), instanceIDs: ["antigravity"]))
        XCTAssertEqual(Set(threads.keys), Set((4...2003).map(T3.native)))
    }

    // MARK: The peer display cap, per section

    private static func live(_ id: String, provider: String, at date: Date) -> CollectorSession {
        CollectorSession(id: id, provider: provider, role: "session", status: "available",
                         operationalState: "free", model: "fixture-model",
                         timestamps: CollectorTimestamps(lastActiveAt: date), children: [])
    }

    /// The Mac's decoded rows for a collector's `state.json`.
    private func received(_ sessions: [CollectorSession]) throws -> [PeerSession] {
        let raw = try CollectorState(machineName: "Fixture", generatedAt: Self.now, sessions: sessions).encoded()
        let wire = try NetworkStateProjection.encode(raw, keepDisplayNames: false, platform: "linux")
        return try PeerState.decode(wire).sessions
    }

    func testLiveSectionsCapEachToolWhileCombinedConsumersKeepTheirOwnLimits() throws {
        let cap = DomainTiming.Peer.displayCap
        let tools = ["claude", "codex", "hermes", "opencode"]
        for busy in tools {
            // Send oldest first so taking a prefix before sorting would drop the newest row.
            let recent = (0...cap).map {
                Self.live("busy-\($0)", provider: busy, at: Self.now.addingTimeInterval(Double($0)))
            }
            let older = tools.filter { $0 != busy }.map {
                Self.live("older-\($0)", provider: $0, at: Self.now.addingTimeInterval(-60))
            }
            let ended = (tools + ["antigravity"]).map { tool in
                var row = CollectorSession(id: "ended-\(tool)", provider: tool, role: "session", status: "dead")
                row.lifecycle = "ended"
                return row
            }
            let rows = try received(older + recent + ended)
            XCTAssertEqual(rows.filter(\.isDead).count, ended.count)
            let newest = recent.dropFirst().reversed().map(\.timestamps?.lastActiveAt)
            for tool in tools {
                let provider = try XCTUnwrap(SessionProvider(rawValue: tool))
                let section = PeerRules.visibleSessions(rows, provider: provider)
                XCTAssertEqual(section.count, tool == busy ? cap : 1, "\(tool) with \(busy) busy")
                XCTAssertTrue(section.allSatisfy { $0.provider == tool && !$0.isDead })
                if tool == busy { XCTAssertEqual(section.map(\.timestamps?.lastActiveAt), newest) }
            }
            let listed = PeerRules.sessions(PeerRules.listedSessions(rows), provider: .antigravity)
            XCTAssertEqual(listed.map(\.lifecycle), [.ended])

            let combined = PeerRules.visibleSessions(rows)
            XCTAssertEqual(combined.map(\.timestamps?.lastActiveAt), newest)
            XCTAssertTrue(combined.allSatisfy { $0.provider == busy })
            XCTAssertEqual(PeerBlobFeed.sessions(from: PeerState(sessions: rows)).map(\.id),
                           combined.map { PeerBlobFeed.idPrefix + $0.id })
            XCTAssertEqual(AppControlSessions.peerSessionsForCLI(rows, includeEnded: false).count, recent.count + older.count)
        }
    }

    func testLiveSectionsKeepLegacyRoutingObservedStateAndSnapshotWideDeduplication() {
        let rows = [
            PeerSession(id: "legacy", status: "working"),
            PeerSession(id: "legacy", provider: "codex", status: "working"),
            PeerSession(id: "future", provider: "new-tool", status: "working"),
            PeerSession(id: "empty", provider: "hermes", status: "unknown"),
            PeerSession(id: "real", provider: " HERMES ", status: "unknown", model: "fixture"),
        ]
        XCTAssertEqual(PeerRules.visibleSessions(rows, provider: Self.toolClaude).map(\.id), ["legacy"])
        XCTAssertTrue(PeerRules.visibleSessions(rows, provider: Self.toolCodex).isEmpty)
        XCTAssertEqual(PeerRules.visibleSessions(rows, provider: Self.toolHermes).map(\.id), ["real"])
    }

    func testOtherToolsLiveRowsNeverUseUpTheAntigravitySectionsRoom() throws {
        let fixture = try statev2(T3.lifecycleRows)
        let antigravity = try AntigravityCollector.standard(home: fixture.home).collect(processes: Self.processes, now: Self.now)
        XCTAssertEqual(antigravity.sessions.count, 6, "five live T3 threads and one ended")
        // 24 newer live rows of other tools on the same machine.
        let others = (0..<DomainTiming.Peer.displayCap).map { n in
            Self.live("other-\(n)", provider: n.isMultiple(of: 2) ? "claude" : "codex", at: Self.now)
        }
        let sessions = try received(others + antigravity.sessions)
        XCTAssertEqual(sessions.count, 30, "the wire carries every row")

        let section = PeerRules.sessions(PeerRules.listedSessions(sessions), provider: .antigravity)
        XCTAssertEqual(section.count, 6, "the Antigravity section lists all its rows")
        XCTAssertEqual(section.filter(\.isDead).count, 1, "the ended thread is listed")
        XCTAssertEqual(section.last?.lifecycle, .ended, "Ended after the live rows")
        // The other sections keep their own rows, and live consumers are unchanged.
        XCTAssertEqual(PeerRules.sessions(PeerRules.listedSessions(sessions), provider: Self.toolClaude).count, 12)
        XCTAssertEqual(PeerRules.sessions(PeerRules.listedSessions(sessions), provider: Self.toolCodex).count, 12)
        XCTAssertEqual(PeerRules.visibleSessions(sessions).count, DomainTiming.Peer.displayCap)
        XCTAssertFalse(PeerRules.visibleSessions(sessions).contains(where: \.isDead))
    }

    func testTheCapStillHoldsInEachSection() throws {
        let base = Self.now
        func ended(_ n: Int) -> CollectorSession {
            var row = CollectorSession(id: "ended-\(n)", provider: "antigravity", role: "session", status: "dead",
                                       timestamps: CollectorTimestamps(lastActiveAt: base, endedAt: base.addingTimeInterval(Double(-n))),
                                       children: [])
            row.lifecycle = "ended"
            return row
        }
        let cap = DomainTiming.Peer.displayCap
        let claude = (0..<30).map { Self.live("c\($0)", provider: "claude", at: base.addingTimeInterval(Double($0))) }
        let fewLive = (0..<(cap - 4)).map { Self.live("a\($0)", provider: "antigravity", at: base.addingTimeInterval(Double(-$0))) }
        var sessions = try received(claude + fewLive + (0..<10).map(ended))
        var listed = PeerRules.listedSessions(sessions)
        XCTAssertEqual(Set(listed.map(\.id)).count, listed.count, "ids stay unique")
        XCTAssertEqual(PeerRules.sessions(listed, provider: Self.toolClaude).count, cap, "a lane holds at most the cap")
        var section = PeerRules.sessions(listed, provider: .antigravity)
        XCTAssertEqual(section.count, cap, "live rows, then ended ones in the room the cap leaves")
        XCTAssertEqual(section.filter(\.isDead).count, 4)
        XCTAssertEqual(Array(section.prefix(cap - 4)), PeerRules.visibleSessions(PeerRules.sessions(sessions, provider: .antigravity)),
                       "live rows first, newest first")

        // A section full of live rows has no room for an ended one.
        let manyLive = (0..<(cap + 6)).map { Self.live("a\($0)", provider: "antigravity", at: base.addingTimeInterval(Double(-$0))) }
        sessions = try received(Array(claude.prefix(10)) + manyLive + (0..<3).map(ended))
        XCTAssertEqual(sessions.filter(\.isDead).count, 3, "the wire carries the ended rows")
        listed = PeerRules.listedSessions(sessions)
        section = PeerRules.sessions(listed, provider: .antigravity)
        XCTAssertEqual(section.count, cap)
        XCTAssertFalse(section.contains(where: \.isDead))
        XCTAssertEqual(PeerRules.sessions(listed, provider: Self.toolClaude).count, 10)
    }

    func testRowsWithoutAProviderStayInTheClaudeLaneAndUnknownToolsAreLeftOut() throws {
        func row(_ id: String, _ provider: String?) throws -> PeerSession {
            var object: [String: Any] = ["id": id, "status": "available", "operationalState": "free",
                                         "model": "fixture-model"]
            if let provider { object["provider"] = provider }
            return try JSONDecoder().decode(PeerSession.self, from: JSONSerialization.data(withJSONObject: object))
        }
        let sessions = [try row("legacy", nil), try row("unknown", "some-new-tool"), try row("hermes", "hermes"),
                        try row("legacy", "antigravity"), try row("spaced", " Antigravity "), try row("blank", "")]
        let listed = PeerRules.listedSessions(sessions)
        XCTAssertEqual(Set(PeerRules.sessions(listed, provider: Self.toolClaude).map(\.id)), ["legacy", "blank"],
                       "a row without a provider is still a Claude row, as on older peers")
        XCTAssertEqual(PeerRules.sessions(listed, provider: Self.toolHermes).map(\.id), ["hermes"])
        XCTAssertEqual(PeerRules.sessions(listed, provider: .antigravity).map(\.id), ["spaced"])
        XCTAssertEqual(sessions.map { PeerRules.lane(of: $0) }, [Self.toolClaude, nil, Self.toolHermes, .antigravity, .antigravity, Self.toolClaude])
        XCTAssertFalse(listed.contains { $0.id == "unknown" }, "no section shows an unknown tool")
        XCTAssertEqual(listed.filter { $0.id == "legacy" }.count, 1, "a repeated id is listed once")
    }

    /// The lane rule the cap groups by is exactly the filter every section
    /// reads through: each row is in its lane's section and in no other.
    func testTheLaneRuleAgreesWithEverySectionsFilter() throws {
        let tools = ["claude", "codex", "hermes", "opencode", "antigravity"]
        let declared: [String?] = [nil, "", "  ", "some-new-tool", "google", "t3"]
            + tools + tools.map { " \($0.uppercased()) " }
        let rows = try declared.enumerated().map { index, provider -> PeerSession in
            var object: [String: Any] = ["id": "row-\(index)", "status": "available"]
            if let provider { object["provider"] = provider }
            return try JSONDecoder().decode(PeerSession.self, from: JSONSerialization.data(withJSONObject: object))
        }
        let lanes = tools.map { SessionProvider(rawValue: $0)! }
        for row in rows {
            let sections = lanes.filter { !PeerRules.sessions([row], provider: $0).isEmpty }
            XCTAssertLessThanOrEqual(sections.count, 1, "\(row.provider ?? "nil")")
            XCTAssertEqual(PeerRules.lane(of: row), sections.first, "\(row.provider ?? "nil")")
        }
    }
}
