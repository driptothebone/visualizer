import Foundation
import SQLite3
import XCTest
@testable import ClaudeVisualizerCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// #150 round 6: one read-only connection per profile scan step, and the
/// cursor's column/table catalogue read once per schema generation.
/// Fixtures are the round 5 stock schema subset (with and without Hermes'
/// `messages_transcript_revision_update` trigger and revision column).
final class HermesConnectionScopeRound6Tests: XCTestCase {
    typealias StockFixture = HermesChangeKeyRound5Tests.StockFixture

    private func rows(_ json: String?) -> [[String: Any]]? {
        json.flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [[String: Any]] }
    }

    private func count(_ url: URL, _ sql: String = "SELECT COUNT(*) AS n FROM sessions;") -> Int? {
        (rows(ReadOnlySQLiteQuery.query(databaseURL: url, sql: sql))?.first?["n"] as? NSNumber)?.intValue
    }

    /// Open descriptors of this process that name `path` (the database file).
    private func descriptors(naming path: String) -> Int {
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        var found = 0
        #if os(Linux)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")) ?? []
        for name in names {
            if let link = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/" + name),
               link == target { found += 1 }
        }
        #else
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        for fd in 0..<getdtablesize() where fcntl(fd, F_GETPATH, &buffer) != -1 {
            if URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path == target { found += 1 }
        }
        #endif
        return found
    }

    // MARK: - The connection scope

    func testOneConnectionServesEveryQueryOnItsDatabaseOnly() throws {
        let f = try StockFixture(sessions: 12)
        let other = try StockFixture(sessions: 3)
        let unscoped = [count(f.url), count(f.url, "SELECT COUNT(*) AS n FROM messages;"), count(other.url)]
        let (scoped, opens, statements) = ReadOnlySQLiteQuery.withConnection(databaseURL: f.url) { connection in
            ([count(f.url), count(f.url, "SELECT COUNT(*) AS n FROM messages;"), count(other.url)],
             connection.opens, connection.statements)
        }
        XCTAssertEqual(scoped, unscoped)
        XCTAssertEqual(scoped, [12, 72, 3])
        XCTAssertEqual(opens, 1, "one open for both statements on this database")
        XCTAssertEqual(statements, 2, "the other database keeps its own per-query path")
        withExtendedLifetime(other) {}
    }

    func testAnUnusedScopeOpensNothing() throws {
        let f = try StockFixture(sessions: 3)
        let opens = ReadOnlySQLiteQuery.withConnection(databaseURL: f.url) { $0.opens }
        XCTAssertEqual(opens, 0, "the connection is opened by the first query, never in advance")
    }

    func testEachStatementSeesEveryCommitMadeBeforeIt() throws {
        let f = try StockFixture(sessions: 4)
        try ReadOnlySQLiteQuery.withConnection(databaseURL: f.url) { connection in
            XCTAssertEqual(count(f.url), 4)
            try f.sql("INSERT INTO sessions(id,title,started_at) VALUES('late','late',1);")
            XCTAssertEqual(count(f.url), 5, "no snapshot is held between statements")
            try f.sql("DELETE FROM sessions WHERE id='s3';")
            XCTAssertEqual(count(f.url), 4)
            XCTAssertEqual(connection.opens, 1)
            XCTAssertEqual(connection.statements, 3)
        }
    }

    func testTheConnectionClosesWithTheScope() throws {
        // A closed rollback-journal database: nothing else holds it, so a
        // closed connection really releases its descriptor. (With a live WAL
        // writer in the same process, SQLite parks a closed descriptor for
        // reuse because of POSIX lock semantics; see the next test.)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vz150r6-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE sessions(id TEXT); INSERT INTO sessions VALUES('a'),('b');", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        XCTAssertEqual(descriptors(naming: url.path), 0)
        ReadOnlySQLiteQuery.withConnection(databaseURL: url) { connection in
            XCTAssertEqual(count(url), 2)
            XCTAssertEqual(count(url), 2)
            XCTAssertEqual(descriptors(naming: url.path), 1, "the scope holds one connection between statements")
            XCTAssertEqual(connection.opens, 1)
        }
        XCTAssertEqual(descriptors(naming: url.path), 0, "and closes it when the scope ends")
        XCTAssertEqual(count(url), 2, "outside the scope the per-query path is used again")
        XCTAssertEqual(descriptors(naming: url.path), 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["state.db"],
                       "no journal or WAL file is created by a read")
    }

    func testRepeatedScopesOnALiveWALDatabaseDoNotAccumulateDescriptors() throws {
        let f = try StockFixture(sessions: 3)
        XCTAssertEqual(count(f.url), 3) // the per-query path, as before this change
        let baseline = descriptors(naming: f.url.path)
        for round in 0..<20 {
            try f.sql("UPDATE sessions SET input_tokens=input_tokens+1 WHERE id='s1';")
            ReadOnlySQLiteQuery.withConnection(databaseURL: f.url) { _ in
                XCTAssertEqual(count(f.url), 3)
                XCTAssertEqual(count(f.url, "SELECT COUNT(*) AS n FROM messages;"), 18)
            }
            XCTAssertEqual(descriptors(naming: f.url.path), baseline, "round \(round)")
        }
    }

    func testAnUnopenableDatabaseKeepsThePerQueryPathAndItsAnswer() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vz150r6-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = root.appendingPathComponent("state.db")
        let unscoped = ReadOnlySQLiteQuery.query(databaseURL: missing, sql: "SELECT 1 AS n;")
        let (scoped, opens) = ReadOnlySQLiteQuery.withConnection(databaseURL: missing) { connection in
            (ReadOnlySQLiteQuery.query(databaseURL: missing, sql: "SELECT 1 AS n;"), connection.opens)
        }
        XCTAssertNil(unscoped)
        XCTAssertNil(scoped, "same answer as the per-query path")
        XCTAssertEqual(opens, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path), "a read never creates the database")
    }

    // MARK: - Scan rounds: unchanged rounds read nothing, every change is seen next round

    /// One Mac-shaped scan step for a profile: the shared cursor's display
    /// view, then the weekly count, each inside its own connection scope.
    private struct Round {
        let changedIDs: Set<String>?
        let fullReconcile: Bool
        let opens: Int
        let statements: Int
        let prepared: Bool
    }

    /// The ids the display currently shows, passed back as `trackedIDs` the
    /// way the Mac scan passes its last records (a row that leaves the
    /// candidate selection, e.g. an archived session, is then reported).
    private final class Harness {
        let shared = HermesSharedSessionCursor()
        lazy var weekly = HermesIncrementalWeekTurns(cursor: shared)
        var tracked: Set<String> = []
    }

    private func scanRound(_ harness: Harness, _ f: StockFixture, at offset: Double) -> Round {
        let shared = harness.shared, weekly = harness.weekly
        let now = f.now.addingTimeInterval(offset)
        let start = WeeklyCalendar.mondayWeekStart(containing: now)
        let end = WeeklyCalendar.mondayWeekStart(containing: start.addingTimeInterval(8 * 86_400))
        let prepares = shared.prepareCount
        var view: HermesSharedSessionCursor.View?
        var opens = 0, statements = 0
        ReadOnlySQLiteQuery.withConnection(databaseURL: f.url) { connection in
            view = shared.view(for: .display, databaseURL: f.url, now: now, trackedIDs: harness.tracked)
            if let view {
                shared.acknowledge(view)
                harness.tracked.formUnion(view.changedIDs)
            }
            opens += connection.opens; statements += connection.statements
        }
        ReadOnlySQLiteQuery.withConnection(databaseURL: f.url) { connection in
            _ = weekly.read(databaseURL: f.url, weekStart: start, weekEnd: end, now: now)
            opens += connection.opens; statements += connection.statements
        }
        let prepared = shared.prepareCount > prepares
        return Round(changedIDs: prepared ? view?.changedIDs : [], fullReconcile: view?.fullReconcile ?? false,
                     opens: opens, statements: statements, prepared: prepared)
    }

    func testUnchangedRoundsOpenNothingAndReadNoSession() throws {
        for trigger in [true, false] {
            let f = try StockFixture(sessions: 30, trigger: trigger)
            let harness = Harness()
            let first = scanRound(harness, f, at: 0)
            XCTAssertTrue(first.prepared)
            XCTAssertEqual(first.opens, 2, "one connection per scan step, not one per query (trigger \(trigger))")
            XCTAssertGreaterThan(first.statements, 5)
            for offset in stride(from: 3.0, through: 57.0, by: 3) {
                let quiet = scanRound(harness, f, at: offset)
                XCTAssertFalse(quiet.prepared, "offset \(offset)")
                XCTAssertEqual(quiet.opens, 0, "an unchanged database is not even opened, offset \(offset)")
                XCTAssertEqual(quiet.statements, 0)
            }
            XCTAssertEqual(harness.shared.schemaReadCount, 1)
        }
    }

    private func assertSeenNextRound(_ mutation: String, expect ids: Set<String>, trigger: Bool,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
        let f = try StockFixture(sessions: 12, trigger: trigger)
        let harness = Harness()
        let shared = harness.shared
        _ = scanRound(harness, f, at: 0)
        let quiet = scanRound(harness, f, at: 3)
        XCTAssertEqual(quiet.opens, 0, file: file, line: line)
        try f.sql(mutation)
        let changed = scanRound(harness, f, at: 6)
        XCTAssertTrue(changed.prepared, mutation, file: file, line: line)
        XCTAssertFalse(changed.fullReconcile, mutation, file: file, line: line)
        XCTAssertEqual(changed.changedIDs, ids, "\(mutation) (trigger \(trigger))", file: file, line: line)
        XCTAssertEqual(changed.opens, 2, file: file, line: line)
        XCTAssertEqual(shared.schemaReadCount, 1, "a data change never re-reads the catalogue", file: file, line: line)
        let after = scanRound(harness, f, at: 9)
        XCTAssertEqual(after.opens, 0, "settled again", file: file, line: line)
    }

    func testEveryKindOfChangeIsSeenInTheNextScopedRound() throws {
        let now = Date().timeIntervalSince1970
        // trigger false: a profile without Hermes' revision trigger (fail-closed path).
        for trigger in [true, false] {
            // Append (historical timestamp, no clock change).
            try assertSeenNextRound("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s7','user','late',1);",
                                    expect: ["s7"], trigger: trigger)
            // In-place rewrite of an existing row.
            try assertSeenNextRound("UPDATE messages SET content='rewritten' WHERE id=(SELECT MIN(id) FROM messages WHERE session_id='s4');",
                                    expect: ["s4"], trigger: trigger)
            // Delete of a non-newest row.
            try assertSeenNextRound("DELETE FROM messages WHERE id=(SELECT MIN(id) FROM messages WHERE session_id='s3');",
                                    expect: ["s3"], trigger: trigger)
            // Message archive (Hermes' _ARCHIVE_ACTIVE_SQL) and a session archive.
            try assertSeenNextRound("UPDATE messages SET active = 0, compacted = 1 WHERE session_id = 's2' AND active = 1;",
                                    expect: ["s2"], trigger: trigger)
            try assertSeenNextRound("UPDATE sessions SET archived = 1 WHERE id = 's5';",
                                    expect: ["s5"], trigger: trigger)
            // A new session with its first message.
            try assertSeenNextRound("INSERT INTO sessions(id,title,started_at,last_activity_at) VALUES('fresh','new',\(now),\(now)); INSERT INTO messages(session_id,role,content,timestamp) VALUES('fresh','user','hello',\(now));",
                                    expect: ["fresh"], trigger: trigger)
        }
    }

    // MARK: - A replaced database file is never read through an old handle

    /// Atomically replaces `target` with a different database: a fresh stock
    /// fixture (2 sessions plus `replaced`), checkpointed and closed so it is
    /// one plain file, renamed over the path the way a restore or an atomic
    /// rewrite does. The old file's sidecars are removed so they cannot be
    /// applied to the new file.
    private func replaceDatabase(_ target: URL) throws {
        let replacement = try StockFixture(sessions: 2)
        try replacement.sql("INSERT INTO sessions(id,title,started_at,last_activity_at) VALUES('replaced','r',\(replacement.now.timeIntervalSince1970),\(replacement.now.timeIntervalSince1970));")
        try replacement.closeAsPlainRollbackDatabase()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: replacement.root.path), ["state.db"],
                       "the replacement is one plain file")
        for sidecar in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: target.path + sidecar) }
        XCTAssertEqual(rename(replacement.url.path, target.path), 0)
    }

    func testAReplacedDatabaseIsNeverReadThroughTheOldHandle() throws {
        // #199: a replacement refuses the shared handle; the rest of the step
        // reads per query and the step is then redone per query.
        let f = try StockFixture(sessions: 12)
        var scoped: (before: Int?, after: Int?, again: Int?, opens: Int, statements: Int, refused: Bool)?
        let redoAnswer = try ReadOnlySQLiteQuery.withConnection(databaseURL: f.url) { connection -> Int? in
            guard !connection.isRedo else { return count(f.url) }
            let before = count(f.url)
            XCTAssertEqual(connection.opens, 1)
            try replaceDatabase(f.url)
            let after = count(f.url)
            let again = count(f.url)
            scoped = (before, after, again, connection.opens, connection.statements, connection.wasRefused)
            return nil
        }
        let run = try XCTUnwrap(scoped)
        XCTAssertEqual(run.before, 12)
        XCTAssertEqual(run.after, 3, "the replacement's rows, not the old inode's")
        XCTAssertEqual(run.again, 3)
        XCTAssertTrue(run.refused)
        XCTAssertEqual(run.opens, 1, "the handle is never reopened inside a refused step")
        XCTAssertEqual(run.statements, 1, "only the statement before the replacement ran on the handle")
        XCTAssertEqual(redoAnswer, 3, "the redone step reads the replacement per query")
    }

    func testARemovedDatabaseIsNotReadThroughTheOldHandle() throws {
        let f = try StockFixture(sessions: 5)
        ReadOnlySQLiteQuery.withConnection(databaseURL: f.url) { connection in
            guard !connection.isRedo else {
                XCTAssertNil(count(f.url), "the redone step finds nothing either")
                return
            }
            XCTAssertEqual(count(f.url), 5)
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: f.url.path + suffix) }
            XCTAssertNil(count(f.url), "the path names nothing: no answer, never the unlinked file's rows")
            XCTAssertEqual(connection.opens, 1)
            XCTAssertTrue(connection.wasRefused)
        }
    }

    func testReplacementBetweenAScopedQueryAndPrepareIsReadAndStaysSettled() throws {
        let f = try StockFixture(sessions: 12)
        let harness = Harness()
        let shared = harness.shared
        var view: HermesSharedSessionCursor.View?
        try ReadOnlySQLiteQuery.withConnection(databaseURL: f.url) { connection in
            view = nil
            if !connection.isRedo {
                // An earlier scoped read opens the handle on the old file.
                XCTAssertEqual(count(f.url), 12)
                try replaceDatabase(f.url)
            }
            // The first read of a replacement that has no sidecars yet creates
            // them, which moves the stamp mid-prepare: the cursor then answers
            // nil (fail closed) and the next call settles on the new file.
            for _ in 0..<3 where view == nil {
                view = shared.view(for: .display, databaseURL: f.url, now: f.now, trackedIDs: [])
            }
            if let view { shared.acknowledge(view) }
        }
        let first = try XCTUnwrap(view)
        XCTAssertTrue(first.changedIDs.contains("replaced"), "the replacement's session is read at once")
        XCTAssertFalse(first.changedIDs.contains("s11"), "nothing from the old inode is committed under the new stamp")
        XCTAssertEqual(first.changedIDs, ["s0", "s1", "replaced"])
        // The weekly consumer takes its own first look at the replacement.
        let weekly = scanRound(harness, f, at: 1)
        XCTAssertFalse(weekly.prepared)
        // An unchanged retry later stays settled, on the replacement's data.
        for offset in [3.0, 60.0, 120.0] {
            let quiet = scanRound(harness, f, at: offset)
            XCTAssertFalse(quiet.prepared, "offset \(offset)")
            XCTAssertEqual(quiet.opens, 0, "an unchanged replacement is not opened, offset \(offset)")
        }
        XCTAssertEqual(count(f.url), 3)
        // A later commit to the replacement is still seen next round.
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(f.url.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        XCTAssertEqual(sqlite3_exec(writer, "INSERT INTO messages(session_id,role,content,timestamp) VALUES('replaced','user','after',\(f.now.timeIntervalSince1970 + 5));", nil, nil, nil), SQLITE_OK)
        let changed = scanRound(harness, f, at: 125)
        XCTAssertTrue(changed.prepared)
        XCTAssertEqual(changed.changedIDs, ["replaced"])
        XCTAssertEqual(scanRound(harness, f, at: 128).opens, 0)
    }

    // MARK: - Catalogue read once per schema generation

    func testTheCatalogueIsReadAgainExactlyWhenTheSchemaChanges() throws {
        let f = try StockFixture(sessions: 8)
        let cursor = HermesSessionReadCursor()
        func round(_ offset: Double) throws -> HermesSessionReadCursor.Batch {
            let batch = try XCTUnwrap(cursor.prepare(databaseURL: f.url, now: f.now.addingTimeInterval(offset)))
            cursor.commit(batch)
            return batch
        }
        _ = try round(0)
        for step in 1...5 {
            try f.sql("UPDATE sessions SET input_tokens=input_tokens+1 WHERE id='s1';")
            XCTAssertEqual(try round(Double(step)).changedIDs, ["s1"])
        }
        XCTAssertEqual(cursor.schemaReadCount, 1)
        // A new stock column: SQLite bumps schema_version, so the column list is
        // read again and the column becomes part of the signature at once.
        try f.sql("ALTER TABLE sessions ADD COLUMN runtime_revision INTEGER NOT NULL DEFAULT 0;")
        let altered = try round(6)
        XCTAssertTrue(altered.fullReconcile, "a schema change is a full pass")
        XCTAssertEqual(cursor.schemaReadCount, 2)
        try f.sql("UPDATE sessions SET runtime_revision = 7 WHERE id='s6';")
        XCTAssertEqual(try round(7).changedIDs, ["s6"], "the new column is read, not a stale column list")
        // Dropping the trigger moves the generation too: fail closed, as before.
        try f.sql("DROP TRIGGER messages_transcript_revision_update;")
        let dropped = try round(8)
        XCTAssertFalse(dropped.usesChangeKey)
        XCTAssertEqual(cursor.schemaReadCount, 3)
    }

    func testTheSharedConnectionCutsStatementsPerChangedRound() throws {
        // Counts statements on the shared connection for one changed round,
        // before and after the catalogue is cached, for the PR's evidence.
        let f = try StockFixture(sessions: 20)
        let harness = Harness()
        let first = scanRound(harness, f, at: 0)
        try f.sql("INSERT INTO messages(session_id,role,content,timestamp) VALUES('s0','assistant','turn',\(f.now.timeIntervalSince1970 + 2));")
        let changed = scanRound(harness, f, at: 3)
        XCTAssertEqual(changed.changedIDs, ["s0"])
        XCTAssertEqual(changed.opens, 2)
        XCTAssertLessThan(changed.statements, first.statements, "the catalogue queries are not repeated")
        print("HERMES-ROUND6-STATEMENTS first=\(first.statements) changed=\(changed.statements) opens=\(changed.opens)")
    }
}
