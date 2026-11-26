import Foundation
import SQLite3
import XCTest
@testable import ClaudeVisualizerCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// #150 round 6 pass 3: the shared read handle is bound to the file SQLite
/// actually opened (its own descriptor, `SQLITE_FCNTL_HAS_MOVED`), not to two
/// pathname stats around the open. An A, B, A replacement around the open
/// leaves both stats on A while the handle reads B; every later statement
/// then answers from B, and the shared cursor acknowledges B's rows as A's.
/// The fixtures are closed rollback-journal databases (single plain files).
final class HermesOpenedFileIdentityPass3Tests: XCTestCase {
    typealias StockFixture = HermesChangeKeyRound5Tests.StockFixture

    /// A stock fixture turned into one closed plain rollback-journal file.
    private func plainFixture(sessions: Int, extraSession: String? = nil) throws -> StockFixture {
        let f = try StockFixture(sessions: sessions)
        if let extraSession {
            try f.sql("INSERT INTO sessions(id,title,started_at,last_activity_at) VALUES('\(extraSession)','x',\(f.now.timeIntervalSince1970),\(f.now.timeIntervalSince1970));")
        }
        try f.closeAsPlainRollbackDatabase()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.root.path), ["state.db"])
        return f
    }

    private func count(_ url: URL, _ sql: String = "SELECT COUNT(*) AS n FROM sessions;") -> Int? {
        ReadOnlySQLiteQuery.query(databaseURL: url, sql: sql)
            .flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [[String: Any]] }
            .flatMap { ($0.first?["n"] as? NSNumber)?.intValue }
    }

    /// Makes the first `swaps` opens of the connection an A, B, A replacement:
    /// B is put at the path, the real open runs (and opens B), then A is put
    /// back before the open returns. Both pathname stats around the open name A.
    private func interposeABA(_ connection: ReadOnlySQLiteQuery.Connection, a: StockFixture, b: StockFixture,
                              swaps: Int = 1) -> Box {
        let box = Box()
        let real = connection.opener
        let stash = a.root.appendingPathComponent("a-stash.db")
        let bStash = b.root.appendingPathComponent("b-stash.db")
        connection.opener = { path, handle in
            guard box.swapped < swaps else { return real(path, &handle) }
            box.swapped += 1
            XCTAssertEqual(rename(path, stash.path), 0)
            XCTAssertEqual(rename(b.url.path, path), 0)
            let opened = real(path, &handle)
            XCTAssertEqual(rename(path, bStash.path), 0)
            XCTAssertEqual(rename(stash.path, path), 0)
            XCTAssertEqual(rename(bStash.path, b.url.path), 0)
            return opened
        }
        return box
    }

    final class Box { var swapped = 0 }

    func testAnABAReplacementAroundTheOpenIsNotKeptAsTheSharedHandle() throws {
        let a = try plainFixture(sessions: 12)
        let b = try plainFixture(sessions: 2, extraSession: "other")
        var scoped: (first: Int?, second: Int?, refused: Bool, opens: Int, statements: Int)?
        let (first, second, redo) = ReadOnlySQLiteQuery.withConnection(databaseURL: a.url) { connection in
            if !connection.isRedo { _ = interposeABA(connection, a: a, b: b) }
            let first = count(a.url)
            let second = count(a.url)
            if !connection.isRedo {
                scoped = (first, second, connection.wasRefused, connection.opens, connection.statements)
            }
            return (first, second, connection.isRedo)
        }
        let run = try XCTUnwrap(scoped)
        XCTAssertEqual(run.first, 12, "A's rows: the handle that opened B is refused before its first statement")
        XCTAssertEqual(run.second, 12, "the shared handle never answers from B afterwards")
        XCTAssertTrue(run.refused)
        XCTAssertEqual(run.opens, 1, "the one open is not retried")
        XCTAssertEqual(run.statements, 0, "no statement ever ran on the handle that opened B")
        XCTAssertTrue(redo, "the step is redone on the per-query path")
        XCTAssertEqual(first, 12)
        XCTAssertEqual(second, 12)
    }

    func testAnOpenThatKeepsRacingFallsBackToThePerQueryRead() throws {
        let a = try plainFixture(sessions: 12)
        let b = try plainFixture(sessions: 2, extraSession: "other")
        var scopedOpens = -1
        let answer = ReadOnlySQLiteQuery.withConnection(databaseURL: a.url) { connection -> Int? in
            if !connection.isRedo { _ = interposeABA(connection, a: a, b: b, swaps: 10) }
            let answer = count(a.url)
            if !connection.isRedo { scopedOpens = connection.opens }
            return answer
        }
        XCTAssertEqual(answer, 12, "today's per-query read of the file the path names")
        XCTAssertEqual(scopedOpens, 1, "one refused open, no retry loop: the rest of the step reads per query")
    }

    func testTheSharedCursorNeverAcknowledgesTheOtherFileAndStaysSettled() throws {
        let a = try plainFixture(sessions: 12)
        let b = try plainFixture(sessions: 2, extraSession: "other")
        let shared = HermesSharedSessionCursor()
        var view: HermesSharedSessionCursor.View?
        ReadOnlySQLiteQuery.withConnection(databaseURL: a.url) { connection in
            _ = interposeABA(connection, a: a, b: b)
            view = shared.view(for: .display, databaseURL: a.url, now: a.now, trackedIDs: [])
            if let view { shared.acknowledge(view) }
        }
        let first = try XCTUnwrap(view)
        XCTAssertTrue(first.changedIDs.contains("s11"), "A's sessions are read")
        XCTAssertFalse(first.changedIDs.contains("other"), "nothing from B is acknowledged as A's")
        // An unchanged retry later does no work and stays on A.
        let prepares = shared.prepareCount
        for offset in [3.0, 60.0, 120.0] {
            let opens = ReadOnlySQLiteQuery.withConnection(databaseURL: a.url) { connection -> Int in
                if let again = shared.view(for: .display, databaseURL: a.url, now: a.now.addingTimeInterval(offset),
                                           trackedIDs: first.changedIDs) {
                    shared.acknowledge(again)
                }
                return connection.opens
            }
            XCTAssertEqual(shared.prepareCount, prepares, "offset \(offset)")
            XCTAssertEqual(opens, 0, "a settled round does not open the database, offset \(offset)")
        }
        XCTAssertEqual(count(a.url), 12)
        // A real commit to A is still seen in the next round.
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(a.url.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        XCTAssertEqual(sqlite3_exec(writer, "INSERT INTO messages(session_id,role,content,timestamp) VALUES('s3','user','late',\(a.now.timeIntervalSince1970 + 5));", nil, nil, nil), SQLITE_OK)
        let changed = ReadOnlySQLiteQuery.withConnection(databaseURL: a.url) { _ in
            shared.view(for: .display, databaseURL: a.url, now: a.now.addingTimeInterval(125), trackedIDs: first.changedIDs)
        }
        XCTAssertEqual(changed?.changedIDs, ["s3"])
    }

    func testTheSameFileMovedAwayAndBackKeepsItsHandle() throws {
        // The same inode back at the path is the same file: no needless reopen.
        let a = try plainFixture(sessions: 5)
        let stash = a.root.appendingPathComponent("away.db")
        ReadOnlySQLiteQuery.withConnection(databaseURL: a.url) { connection in
            XCTAssertEqual(count(a.url), 5)
            XCTAssertEqual(rename(a.url.path, stash.path), 0)
            XCTAssertEqual(rename(stash.path, a.url.path), 0)
            XCTAssertEqual(count(a.url), 5)
            #if os(macOS)
            // Apple's SQLite answers SQLITE_FCNTL_HAS_MOVED with
            // SQLITE_IOERR_VNODE once the opened file was renamed, even when it
            // comes back: no proof, so the handle is refused and the step runs
            // again per query (correct rows, one extra read on a rare event).
            if connection.isRedo {
                XCTAssertEqual(connection.opens, 0, "the redo never opens a shared handle")
            } else {
                XCTAssertEqual(connection.opens, 1)
            }
            #else
            XCTAssertEqual(connection.opens, 1)
            XCTAssertFalse(connection.wasRefused)
            XCTAssertFalse(connection.isRedo)
            #endif
        }
    }
}
