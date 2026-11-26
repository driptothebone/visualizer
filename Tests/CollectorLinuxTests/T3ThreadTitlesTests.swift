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
