import Foundation
import SQLite3
import XCTest
@testable import ClaudeVisualizerCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// #199: the shared read handle is bound to the caller's REQUESTED path. The
/// scope resolves that path to its canonical path C, opens C, and before every
/// statement and after the step's last one checks: the requested path still
/// resolves to C, SQLite's `SQLITE_FCNTL_HAS_MOVED` is 0, and stat(C) names
/// the recorded device and inode. Anything else drops the step's results and
/// redoes the step per query.
///
/// Here the profile folder is a symlink (`links/profile -> A`) that is
/// atomically retargeted to B (a new link renamed over it). SQLite keeps
/// reporting `HAS_MOVED == 0` for A, because A is still where it was; only
/// the requested path moved. The fixtures are closed rollback-journal files.
/// The two retarget tests use only API that also existed at 642cf6e, so they
/// can run there unchanged.
final class HermesRequestedPathIdentity199Tests: XCTestCase {
    typealias StockFixture = HermesChangeKeyRound5Tests.StockFixture
    typealias View = HermesSharedSessionCursor.View

    private func plainFixture(sessions: Int, extraSession: String? = nil) throws -> StockFixture {
        let f = try StockFixture(sessions: sessions)
        if let extraSession {
            try f.sql("INSERT INTO sessions(id,title,started_at,last_activity_at) VALUES('\(extraSession)','x',\(f.now.timeIntervalSince1970),\(f.now.timeIntervalSince1970));")
        }
        try f.closeAsPlainRollbackDatabase()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.root.path), ["state.db"])
        return f
    }

    private func count(_ url: URL) -> Int? {
        ReadOnlySQLiteQuery.query(databaseURL: url, sql: "SELECT COUNT(*) AS n FROM sessions;")
            .flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [[String: Any]] }
            .flatMap { ($0.first?["n"] as? NSNumber)?.intValue }
    }

    /// `root/profile` is a symlink to a fixture folder; the requested path is
    /// `root/profile/state.db`.
    final class Links {
        let root: URL
        var profile: URL { root.appendingPathComponent("profile") }
        var requested: URL { profile.appendingPathComponent("state.db") }

        init(target: URL) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("vz199-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            XCTAssertEqual(symlink(target.path, profile.path), 0)
        }

        /// Atomic retarget: a new link renamed over the old one.
        func retarget(to target: URL) {
            let next = root.appendingPathComponent("next")
            XCTAssertEqual(symlink(target.path, next.path), 0)
            XCTAssertEqual(rename(next.path, profile.path), 0)
        }

        deinit { try? FileManager.default.removeItem(at: root) }
    }

    /// After the cursor acknowledged B: an unchanged retry 120 s later does
    /// what the per-query path does (nothing pending, no prepare, nothing
    /// opened), and a commit to B is then read as exactly that one session,
    /// which only holds when the cursor's baseline is B's rows.
    private func assertSettledOnB(_ shared: HermesSharedSessionCursor, url: URL, b: StockFixture, at now: Date,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let prepares = shared.prepareCount
        let (later, opens) = ReadOnlySQLiteQuery.withConnection(databaseURL: url) { connection -> (View?, Int) in
            let view = shared.view(for: .display, databaseURL: url, now: now.addingTimeInterval(120))
            if let view { shared.acknowledge(view) }
            return (view, connection.opens)
        }
        XCTAssertEqual(later?.changedIDs, [], "nothing left pending", file: file, line: line)
        XCTAssertEqual(shared.prepareCount, prepares, "an unchanged retry prepares nothing, as per query", file: file, line: line)
        XCTAssertEqual(opens, 0, "and opens nothing", file: file, line: line)
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(b.url.path, &writer), SQLITE_OK, file: file, line: line)
        defer { sqlite3_close(writer) }
        XCTAssertEqual(sqlite3_exec(writer, "INSERT INTO messages(session_id,role,content,timestamp) VALUES('other','user','late',\(b.now.timeIntervalSince1970 + 5));", nil, nil, nil), SQLITE_OK, file: file, line: line)
        let changed = ReadOnlySQLiteQuery.withConnection(databaseURL: url) { _ in
            shared.view(for: .display, databaseURL: url, now: now.addingTimeInterval(123))
        }
        XCTAssertEqual(changed?.changedIDs, ["other"], "the baseline is B's rows, not A's", file: file, line: line)
    }

    func testAnAtomicSymlinkRetargetBetweenScopedStatementsReadsAndAcknowledgesTheNewTarget() throws {
        let a = try plainFixture(sessions: 12)
        let b = try plainFixture(sessions: 2, extraSession: "other")
        let links = try Links(target: a.root)
        let url = links.requested
        let shared = HermesSharedSessionCursor()
        // Round 1 on A.
        let first = try XCTUnwrap(ReadOnlySQLiteQuery.withConnection(databaseURL: url) { _ -> View? in
            let view = shared.view(for: .display, databaseURL: url, now: a.now)
            if let view { shared.acknowledge(view) }
            return view
        })
        XCTAssertTrue(first.changedIDs.contains("s11"))
        // Round 2: one statement on A's handle, then the profile link moves to B.
        var runs = 0
        var scopedSecond: Int?
        let (second, view) = ReadOnlySQLiteQuery.withConnection(databaseURL: url) { _ -> (Int?, View?) in
            runs += 1
            XCTAssertNotNil(count(url))
            if runs == 1 { links.retarget(to: b.root) }
            let answer = count(url)
            if runs == 1 { scopedSecond = answer }
            let view = shared.view(for: .display, databaseURL: url, now: a.now.addingTimeInterval(3))
            if let view { shared.acknowledge(view) }
            return (answer, view)
        }
        XCTAssertEqual(scopedSecond, 3, "the second statement reads B, never A's handle")
        XCTAssertEqual(second, 3)
        let acknowledged = try XCTUnwrap(view)
        XCTAssertTrue(acknowledged.changedIDs.contains("other"), "B's session is acknowledged")
        XCTAssertTrue(acknowledged.fullReconcile, "another file is a full pass")
        XCTAssertEqual(acknowledged.sourceGeneration, SourceFileStamp.databaseGeneration(url), "B's stamp, with B's rows")
        XCTAssertTrue(shared.isSettled(.display, at: a.now.addingTimeInterval(3)))
        assertSettledOnB(shared, url: url, b: b, at: a.now.addingTimeInterval(3))
        withExtendedLifetime((a, links)) {}
    }

    func testARetargetAfterTheStepsLastStatementIsNotAcknowledgedAsTheOldFile() throws {
        let a = try plainFixture(sessions: 12)
        let b = try plainFixture(sessions: 2, extraSession: "other")
        let links = try Links(target: a.root)
        let url = links.requested
        let shared = HermesSharedSessionCursor()
        var runs = 0
        var firstRun: (answer: Int?, settled: Bool)?
        let (answer, view) = ReadOnlySQLiteQuery.withConnection(databaseURL: url) { _ -> (Int?, View?) in
            runs += 1
            let view = shared.view(for: .display, databaseURL: url, now: a.now)
            let answer = count(url) // the step's last statement
            if runs == 1 { links.retarget(to: b.root) }
            if let view { shared.acknowledge(view) }
            if runs == 1 { firstRun = (answer, shared.isSettled(.display, at: a.now)) }
            return (answer, view)
        }
        let scoped = try XCTUnwrap(firstRun)
        XCTAssertEqual(scoped.answer, 12, "read on A, before the retarget")
        XCTAssertFalse(scoped.settled, "A's rows are not acknowledged once the requested path names B")
        XCTAssertEqual(runs, 2, "the step is redone per query")
        XCTAssertEqual(answer, 3, "the step's result is B's")
        let acknowledged = try XCTUnwrap(view)
        XCTAssertTrue(acknowledged.changedIDs.contains("other"))
        XCTAssertEqual(acknowledged.sourceGeneration, SourceFileStamp.databaseGeneration(url))
        XCTAssertTrue(shared.isSettled(.display, at: a.now))
        assertSettledOnB(shared, url: url, b: b, at: a.now)
        withExtendedLifetime((a, links)) {}
    }

    func testASymlinkedProfileKeepsOneHandleWhileItsTargetStays() throws {
        let a = try plainFixture(sessions: 7)
        let links = try Links(target: a.root)
        let url = links.requested
        ReadOnlySQLiteQuery.withConnection(databaseURL: url) { connection in
            for _ in 0..<3 { XCTAssertEqual(count(url), 7) }
            XCTAssertEqual(connection.opens, 1)
            XCTAssertEqual(connection.statements, 3)
            XCTAssertFalse(connection.wasRefused)
        }
        withExtendedLifetime((a, links)) {}
    }

    func testAHandleWhoseIdentitySQLiteCannotReportIsNeverUsed() throws {
        // An in-memory handle has no file: SQLITE_FCNTL_HAS_MOVED is not
        // answered, so the identity is unknown and the handle is refused.
        let a = try plainFixture(sessions: 12)
        var scoped: (answer: Int?, statements: Int, refused: Bool)?
        let answer = ReadOnlySQLiteQuery.withConnection(databaseURL: a.url) { connection -> Int? in
            if !connection.isRedo {
                connection.opener = { _, handle in
                    sqlite3_open_v2(":memory:", &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK
                }
            }
            let answer = count(a.url)
            if !connection.isRedo { scoped = (answer, connection.statements, connection.wasRefused) }
            return answer
        }
        let run = try XCTUnwrap(scoped)
        XCTAssertEqual(run.answer, 12, "the per-query read of the real file")
        XCTAssertEqual(run.statements, 0, "no statement ran on the unprovable handle")
        XCTAssertTrue(run.refused)
        XCTAssertEqual(answer, 12)
    }
}
