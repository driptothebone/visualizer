@testable import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

final class T3ThreadTitlesTests: XCTestCase {
    private let id = "12345678-1234-4234-8234-123456789012"
    private let otherID = "22345678-1234-4234-8234-123456789012"
    private let threads = "orchestration_v2_projection_threads"
    private let references = "orchestration_v2_projection_provider_threads"

    private func withDatabase(_ body: (URL, URL) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = home.appendingPathComponent(".t3/userdata")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try body(home, folder.appendingPathComponent("statev2.sqlite"))
    }

    private var schema: [String] {
        ["CREATE TABLE \(threads) (thread_id TEXT PRIMARY KEY, title TEXT, deleted_at TEXT)",
         "CREATE TABLE \(references) (thread_id TEXT, owner_node_id TEXT, driver TEXT, payload_json TEXT)"]
    }

    private func ref(_ thread: String, _ native: String, _ driver: String = "claudeAgent",
                     _ strength: String = "strong", owner: String? = nil) -> String {
        """
        INSERT INTO \(references) VALUES ('\(thread)', \(FixtureDatabases.text(owner)), '\(driver)',
            '{"nativeThreadRef":{"driver":"\(driver)","nativeId":"\(native)","strength":"\(strength)"}}')
        """
    }

    private func session(_ id: String, _ provider: String = "claude", role: String = "session") -> CollectorSession {
        CollectorSession(id: id, provider: provider, displayName: "Fallback", role: role, status: "working")
    }

    private struct FixtureCollector: SessionCollector {
        let reading: CollectorReading
        let provider = "claude"
        func collect(processes: ProcessTable, now: Date) throws -> CollectorReading { reading }
    }

    private func collect(_ reading: CollectorReading, titles: T3ThreadTitles) throws -> CollectorReading {
        try T3NamedCollector(base: FixtureCollector(reading: reading), titles: titles)
            .collect(processes: FixedProcessTable([]), now: Date(timeIntervalSince1970: 1))
    }

    func testSharedFixtureMatchesOnlyLiteralProviderRoot() throws {
        try withDatabase { home, db in
            let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Fixtures/t3-thread-titles/matching.sql")
            try FixtureDatabases.create(db, wal: false, [String(contentsOf: fixture, encoding: .utf8)])
            let exact = "12345678-abcd-4234-8234-123456789001"
            let rejected = (2...10).map { session(String(format: "12345678-abcd-4234-8234-123456789%03d", $0)) }
            let input = CollectorReading(sessions: [session(exact), session(exact, "codex"), session(exact, "hermes"),
                session("ses_fixtureAlpha123", "opencode"), session(exact.uppercased()), session(exact, role: "child"),
                session("ses_fixturealpha123", "opencode"), session("ses_pending", "opencode"),
                session("ses_fixtureAlpha123"), session(exact, "cursor"), session(exact, "opencode")] + rejected)
            var expected = input
            expected.sessions[0].displayName = "  Fixture Claude thread  "
            expected.sessions[1].displayName = "Fixture Codex thread"
            expected.sessions[3].displayName = "Fixture OpenCode thread"
            for index in [0, 1, 3] { expected.sessions[index].displayNameSource = "t3" }
            XCTAssertEqual(try collect(input, titles: T3ThreadTitles(home: home)), expected)
        }
    }

    func testExactMatchPreservesOtherFieldsAndRespectsPeerSharing() throws {
        try withDatabase { home, db in
            try FixtureDatabases.create(db, wal: false, schema + [
                "INSERT INTO \(threads) VALUES ('a', 'Desktop preview', NULL), ('b', 'Codex preview', NULL)",
                ref("a", id), ref("a", id), ref("b", id, "codex"),
            ])
            let input = [session(id), session(id, "codex"), session(id, "hermes"),
                         session(otherID), session(id, role: "child")]
            let output = try collect(.init(sessions: input), titles: T3ThreadTitles(home: home))
            var expected = input
            expected[0].displayName = "Desktop preview"
            expected[1].displayName = "Codex preview"
            for index in [0, 1] { expected[index].displayNameSource = "t3" }
            XCTAssertEqual(output.sessions, expected)

            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let raw = try encoder.encode(CollectorState(machineName: "Fixture", generatedAt: Date(), sessions: output.sessions))
            func names(_ enabled: Bool) throws -> [String] {
                let wire = try NetworkStateProjection.encode(raw, keepDisplayNames: enabled)
                let document = try XCTUnwrap(JSONSerialization.jsonObject(with: wire) as? [String: Any])
                return try XCTUnwrap(document["sessions"] as? [[String: Any]]).compactMap { $0["displayName"] as? String }
            }
            XCTAssertTrue(try names(true).contains("Desktop preview"))
            XCTAssertTrue(try names(true).contains("Codex preview"))
            XCTAssertFalse(try names(false).contains("Desktop preview"))
            XCTAssertFalse(try names(false).contains("Codex preview"))
        }
    }

    func testAmbiguousWeakDeletedAndChildReferencesDoNotRename() throws {
        try withDatabase { home, db in
            try FixtureDatabases.create(db, wal: false, schema + [
                "INSERT INTO \(threads) VALUES ('a', 'One', NULL), ('b', 'Two', NULL), ('gone', 'Deleted', 'now')",
                ref("a", id), ref("b", id), ref("a", otherID, "claudeAgent", "weak"),
                ref("b", otherID, owner: "node"), ref("gone", otherID),
                "INSERT INTO \(references) VALUES ('a', NULL, 'codex', 'not JSON')",
            ])
            let input = CollectorReading(sessions: [session(id), session(otherID), session(id, "codex")])
            XCTAssertEqual(try collect(input, titles: T3ThreadTitles(home: home)), input)
        }
    }

    func testUnsafeOrRetiredOpenCodeTitleDoesNotFallBackToProviderCopy() throws {
        try withDatabase { home, db in
            let markerDirectory = home.appendingPathComponent("fixture-repo")
            let native = "ses_fixtureOpenCode"
            let unrelated = "ses_fixtureStandalone"
            let input = CollectorReading(sessions: [session(native, "opencode"), session(unrelated, "opencode")])
            let owner = try FixtureDatabases.Writer(db, create: true)
            defer { owner.close() }
            try owner.execute(schema + [
                "INSERT INTO \(threads) VALUES ('a', '  /opt/acme/private.md  ', NULL)", ref("a", native, "opencode"),
            ])
            let resolver = T3ThreadTitles(home: home, provenanceDirectory: markerDirectory)
            XCTAssertEqual(try collect(input, titles: resolver).sessions.map(\.displayName), ["Session", "Fallback"])
            try owner.execute(["DELETE FROM \(references) WHERE thread_id='a'"])
            let reopened = T3ThreadTitles(home: home, provenanceDirectory: markerDirectory)
            XCTAssertEqual(try collect(input, titles: reopened).sessions.map(\.displayName), ["Session", "Fallback"])
        }
    }

    func testUnreadableT3StoreKeepsUnrelatedOpenCodeTitleAndHidesExplicitMarker() throws {
        try withDatabase { home, db in
            try Data("not a database".utf8).write(to: db)
            var marked = session("ses_fixtureMarked", "opencode")
            marked.displayName = "Unverified copy"
            marked.displayNameSource = "t3"
            let standalone = session("ses_fixtureStandalone", "opencode")
            let output = try collect(.init(sessions: [marked, standalone]), titles: T3ThreadTitles(home: home))
            XCTAssertEqual(output.sessions.map(\.displayName), ["Session", standalone.displayName])
            XCTAssertNil(output.sessions.first?.displayNameSource)
        }
    }

    func testAFinishedDaemonCannotLeaveTitleMarkersInItsSuccessorsFolder() throws {
        try withDatabase { home, db in
            let markerDirectory = home.appendingPathComponent("data")
            let native = "ses_fixtureOpenCode"
            try FixtureDatabases.create(db, wal: false, schema + [
                "INSERT INTO \(threads) VALUES ('a', 'Fixture title', NULL)", ref("a", native, "opencode")
            ])
            let titles = T3ThreadTitles(home: home, provenanceDirectory: markerDirectory)
            let named = T3NamedCollector(base: FakeCollector(provider: "opencode"), titles: titles)
            let daemon = try CollectorDaemon(.init(dataDirectory: markerDirectory, peerPort: 0, collectors: [named],
                                                   processes: FixedProcessTable([]), interfaceAddresses: { [] }))
            try daemon.start()
            daemon.stop()
            // The old reader returns from a database lookup after stop.
            let input = CollectorReading(sessions: [session(native, "opencode")])
            XCTAssertEqual(try collect(input, titles: titles).sessions.first?.displayName, "Fixture title")
            let marker = markerDirectory.appendingPathComponent("t3-opencode-origins.json")
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
            _ = try collect(input, titles: T3ThreadTitles(home: home, provenanceDirectory: markerDirectory))
            XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "the new owner can write normally")
        }
    }

    func testRequestedSessionSetsAreCompleteAcrossBatchesAndProviderPolls() throws {
        try withDatabase { home, db in
            func native(_ i: Int) -> String { String(format: "ses_batch%04d", i) }
            let owner = try FixtureDatabases.Writer(db, create: true)
            defer { owner.close() }
            try owner.execute(["PRAGMA journal_mode=WAL"] + schema + [
                """
                WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<501)
                INSERT INTO \(threads) SELECT printf('batch-%d',i), printf('Title %d',i), NULL FROM n
                """,
                """
                WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<501)
                INSERT INTO \(references) SELECT printf('batch-%d',i), NULL, 'opencode',
                    json_object('nativeThreadRef',json_object('driver','opencode','strength','strong',
                    'nativeId',printf('ses_batch%04d',i))) FROM n
                """,
                // More than the old entire-store cap can be reconnects for
                // just one ID; duplicates must not obscure other bindings.
                """
                WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<4096)
                INSERT INTO \(references) SELECT p.* FROM \(references) p, n WHERE p.thread_id='batch-1'
                """,
                "INSERT INTO \(threads) VALUES ('claude', 'Claude title', NULL), ('retired', 'Retired', 'now')",
                ref("claude", id), ref("retired", native(1), "opencode"),
            ])
            let resolver = T3ThreadTitles(home: home)
            let standalone = session("ses_standalone", "opencode")
            let roster = (1...500).map { session(native($0), "opencode") } + [standalone]
            let expected = (1...500).map { "Title \($0)" } + ["Fallback"]
            let claude = CollectorReading(sessions: [session(id)])
            for _ in 0..<3 {
                XCTAssertEqual(try collect(.init(sessions: roster), titles: resolver).sessions.map(\.displayName), expected)
                XCTAssertEqual(try collect(claude, titles: resolver).sessions.map(\.displayName), ["Claude title"])
            }
            XCTAssertEqual(resolver.queryCount, 2, "unchanged sets stay settled even when providers alternate")
            let new = session(native(501), "opencode")
            XCTAssertEqual(try collect(.init(sessions: [new] + roster.reversed()), titles: resolver)
                .sessions.map(\.displayName), ["Title 501"] + expected.reversed())
            XCTAssertEqual(resolver.queryCount, 3, "a newly displayed ID invalidates an unchanged database")
            XCTAssertEqual(try collect(.init(sessions: roster + [new]), titles: resolver)
                .sessions.map(\.displayName), expected + ["Title 501"])
            XCTAssertEqual(resolver.queryCount, 3, "reordering does not change the lookup set")

            try owner.execute(["UPDATE \(threads) SET deleted_at='now' WHERE thread_id='batch-501'"])
            let warm = try collect(.init(sessions: roster + [new]), titles: resolver)
            XCTAssertEqual(warm.sessions.map(\.displayName), expected + ["Session"])
            XCTAssertNil(warm.sessions.last?.displayNameSource)
            let cold = try collect(.init(sessions: [new, standalone]), titles: T3ThreadTitles(home: home))
            XCTAssertEqual(cold.sessions.map(\.displayName), ["Session", "Fallback"])
        }
    }

    // MARK: Grouped Codex rollouts (#140)

    // T3 keeps only a thread's current native Codex ID: after several runs in
    // one worktree that is the newest rollout, a `codex-session` child of the
    // oldest one, which the grouping keeps as the root.
    private let oldest = "12345678-1234-4234-8234-123456789140"
    private let newest = "12345678-1234-4234-8234-123456789141"
    private let middle = "12345678-1234-4234-8234-123456789142"
    private let shared = "12345678-1234-4234-8234-123456789143"

    private func codexRoot(_ id: String, rollouts: [String], role: String = "codex-session") -> CollectorSession {
        var root = session(id, "codex")
        root.children = rollouts.enumerated().map { index, child in
            CollectorSession(id: child, provider: "codex", displayName: "Rollout \(index + 1)", role: role, status: "available")
        }
        return root
    }

    func testCodexRootTakesTheTitleT3KeepsForItsNewestRollout() throws {
        try withDatabase { home, db in
            try FixtureDatabases.create(db, wal: false, schema + [
                "INSERT INTO \(threads) VALUES ('t3', 'Handed-over T3 thread', NULL)", ref("t3", newest, "codex"),
            ])
            let resolver = T3ThreadTitles(home: home)
            let input = CollectorReading(sessions: [codexRoot(oldest, rollouts: [newest, middle])])
            var expected = input
            expected.sessions[0].displayName = "Handed-over T3 thread"
            expected.sessions[0].displayNameSource = "t3"
            XCTAssertEqual(try collect(input, titles: resolver), expected, "the rollout rows keep their own names")
            XCTAssertEqual(resolver.queryCount, 1, "the rollout IDs go into the same batched lookup")
            XCTAssertEqual(try collect(input, titles: resolver), expected)
            XCTAssertEqual(resolver.queryCount, 1, "unchanged polls do not query")
        }
    }

    func testGroupedRolloutsGiveATitleOnlyWhenTheyAgreeAndTheRootHasNoMatchOfItsOwn() throws {
        try withDatabase { home, db in
            let sameTitle = "12345678-1234-4234-8234-123456789144"
            try FixtureDatabases.create(db, wal: false, schema + [
                """
                INSERT INTO \(threads) VALUES ('a', 'First thread', NULL), ('b', 'Second thread', NULL),
                    ('c', 'First thread', NULL), ('gone', 'Deleted thread', 'now')
                """,
                ref("a", newest, "codex"), ref("b", middle, "codex"), ref("c", sameTitle, "codex"),
                // The same native ID in two threads has no exact title.
                ref("a", shared, "codex"), ref("b", shared, "codex"),
                // A deleted thread is no match of the root's own.
                ref("gone", oldest, "codex"),
                // Claude's grouped children stay out of scope.
                ref("a", middle, "claudeAgent"),
            ])
            var claude = session(oldest)
            claude.children = [CollectorSession(id: middle, provider: "claude", displayName: "Rollout 1",
                                                role: "process", status: "available")]
            let input: [CollectorSession] = [
                codexRoot(oldest, rollouts: [newest, middle]),           // two different titles
                codexRoot(oldest, rollouts: [shared, newest]),           // one rollout has no exact title
                codexRoot(oldest, rollouts: [newest], role: "explorer"), // a spawned agent, not a rollout
                codexRoot(shared, rollouts: [newest]),                   // the root's own match decides
                codexRoot(oldest, rollouts: [newest, sameTitle]),        // two threads, one title
                codexRoot(middle, rollouts: [newest]),                   // its own title beats the rollout's
                claude,
            ]
            let output = try collect(.init(sessions: input), titles: T3ThreadTitles(home: home))
            XCTAssertEqual(output.sessions.map(\.displayName),
                           ["Fallback", "Fallback", "Fallback", "Fallback", "First thread", "Second thread", "Fallback"])
            XCTAssertEqual(output.sessions.map(\.displayNameSource), [nil, nil, nil, nil, "t3", "t3", nil])
            XCTAssertEqual(output.sessions.map(\.children), input.map(\.children))
        }
    }

    func testUnsafeRolloutTitleIsNotShown() throws {
        try withDatabase { home, db in
            try FixtureDatabases.create(db, wal: false, schema + [
                "INSERT INTO \(threads) VALUES ('a', '  /opt/acme/private.md  ', NULL)", ref("a", newest, "codex"),
            ])
            let input = CollectorReading(sessions: [codexRoot(oldest, rollouts: [newest])])
            XCTAssertEqual(try collect(input, titles: T3ThreadTitles(home: home)), input)
        }
    }

    /// The real Codex reader groups two runs in one T3 worktree under the
    /// oldest rollout; T3 knows only the newest one.
    func testCodexReaderRootOfSeveralT3RunsShowsTheT3Title() throws {
        let tools = try ToolHome()
        defer { tools.remove() }
        let executable = try tools.installFakeCodexExecutable()
        func meta(_ id: String, at stamp: String) -> String {
            "{\"timestamp\":\"\(stamp)\",\"type\":\"session_meta\",\"payload\":{\"id\":\"\(id)\",\"cwd\":\"/work/t3-0a1b2c3d\",\"timestamp\":\"\(stamp)\",\"model\":\"gpt-5.5\"}}\n"
        }
        let first = tools.codexRollout("rollout-2026-09-22T09-00-00-\(oldest).jsonl")
        let second = tools.codexRollout("rollout-2026-09-22T10-10-00-\(newest).jsonl")
        try tools.write(meta(oldest, at: "2026-09-22T09:00:00.000Z"), to: first, modified: ToolHome.date("2026-09-22T09:20:00Z"))
        try tools.write(meta(newest, at: "2026-09-22T10:10:00.000Z"), to: second, modified: ToolHome.date("2026-09-22T10:25:00Z"))
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                          openFiles: [5001: [first.path, second.path]])
        let database = tools.home.appendingPathComponent(".t3/userdata/statev2.sqlite")
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FixtureDatabases.create(database, wal: false, schema + [
            "INSERT INTO \(threads) VALUES ('t3', 'Handed-over T3 thread', NULL)", ref("t3", newest, "codex"),
        ])
        let codex = CodexCollector(homeDirectory: tools.home, codexRoot: tools.codexRoot, timeZone: ToolHome.utc)
        let plain = try codex.collect(processes: processes, now: ToolHome.now)
        XCTAssertEqual(plain.sessions.map(\.id), [oldest], "the runs are grouped under the oldest rollout")
        XCTAssertNil(plain.sessions.first?.displayName, "a worktree folder made of a hash is no name (#206)")
        XCTAssertEqual(plain.sessions.first?.children.map(\.id), [newest])
        XCTAssertEqual(plain.sessions.first?.children.map(\.role), ["codex-session"])

        let named = try T3NamedCollector(base: codex, titles: T3ThreadTitles(home: tools.home))
            .collect(processes: processes, now: ToolHome.now)
        XCTAssertEqual(named.sessions.first?.displayName, "Handed-over T3 thread")
        XCTAssertEqual(named.sessions.first?.displayNameSource, "t3")
        XCTAssertEqual(named.sessions.first?.children.map(\.displayName), ["Rollout 1"])
    }

    func testUnchangedPollsReuseResultsAndWALChangesDoNotCreateSidecars() throws {
        try withDatabase { home, db in
            let owner = try FixtureDatabases.Writer(db, create: true)
            try owner.execute(["PRAGMA journal_mode=WAL"] + schema + [
                "INSERT INTO \(threads) VALUES ('a', 'Before rename', NULL)", ref("a", id),
            ])
            let resolver = T3ThreadTitles(home: home)
            let input = CollectorReading(sessions: [session(id)])
            XCTAssertEqual(try collect(input, titles: resolver).sessions.first?.displayName, "Before rename")
            for _ in 0..<20 {
                XCTAssertEqual(try collect(input, titles: resolver).sessions.first?.displayName, "Before rename")
            }
            XCTAssertEqual(resolver.queryCount, 1, "unchanged polls must not query SQLite")
            try owner.execute(["UPDATE \(threads) SET title = 'After rename'"])
            XCTAssertEqual(try collect(input, titles: resolver).sessions.first?.displayName, "After rename")
            XCTAssertEqual(resolver.queryCount, 2, "a WAL-only commit must invalidate the cache")
            owner.close()
            let folder = db.deletingLastPathComponent()
            let stamps = FixtureDatabases.folderStamps(folder)
            XCTAssertEqual(stamps.count, 1)
            XCTAssertEqual(try collect(input, titles: resolver).sessions.first?.displayName, "After rename")
            XCTAssertEqual(resolver.queryCount, 3, "closing the WAL changes the file generation")
            XCTAssertEqual(try collect(input, titles: resolver).sessions.first?.displayName, "After rename")
            XCTAssertEqual(resolver.queryCount, 3, "the database is not reopened on unchanged polls")
            let restarted = T3ThreadTitles(home: home)
            XCTAssertEqual(try collect(input, titles: restarted).sessions.first?.displayName, "After rename")
            XCTAssertEqual(FixtureDatabases.folderStamps(folder), stamps)
        }
    }
}
