import Foundation
import SQLite3
import XCTest
@testable import ClaudeVisualizerCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// #162: the shared read handle checks the file's identity before each
/// statement, but the identity can be lost WHILE the statement runs. On
/// macOS that is how a file moved away and back behaves: Apple's SQLite
/// invalidates the renamed file's descriptor from an asynchronous vnode
/// event, which can land after the check and fail the statement. That failed
/// statement used to come back as the query's answer (nil: "no data")
/// instead of a read of the file the path names.
///
/// The race is simulated without timing: an authorizer on the shared handle
/// runs inside the statement, after the identity check. When armed, it puts
/// another file at the path (a new inode, so the identity is lost on every
/// system) and fails that statement, as the invalidated descriptor does.
final class HermesSharedHandleFailedStatementTests: XCTestCase {
    typealias StockFixture = HermesChangeKeyRound5Tests.StockFixture

    /// A stock fixture turned into one closed plain rollback-journal file.
    private func plainFixture(sessions: Int) throws -> StockFixture {
        let f = try StockFixture(sessions: sessions)
        try f.closeAsPlainRollbackDatabase()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.root.path), ["state.db"])
        return f
    }

    private func count(_ url: URL) -> Int? {
        ReadOnlySQLiteQuery.query(databaseURL: url, sql: "SELECT COUNT(*) AS n FROM sessions;")
            .flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [[String: Any]] }
            .flatMap { ($0.first?["n"] as? NSNumber)?.intValue }
    }

    /// Armed once: the next statement prepared on the shared handle first
    /// runs `during` (inside the statement, after the identity check), then
    /// fails.
    final class FailingStatement {
        var armed = false
        var fired = 0
        var during: () -> Void = {}
    }

    /// Installs the failing authorizer on the shared handle when it opens.
    private func install(_ failing: FailingStatement, on connection: ReadOnlySQLiteQuery.Connection) {
        let real = connection.opener
        connection.opener = { path, handle in
            guard real(path, &handle), let db = handle else { return false }
            sqlite3_set_authorizer(db, { context, _, _, _, _, _ in
                guard let context else { return SQLITE_OK }
                let failing = Unmanaged<FailingStatement>.fromOpaque(context).takeUnretainedValue()
                guard failing.armed else { return SQLITE_OK }
                failing.armed = false
                failing.fired += 1
                failing.during()
                return SQLITE_DENY
            }, Unmanaged.passUnretained(failing).toOpaque())
            return true
        }
    }

    func testAStatementThatFailsBecauseTheFileWasReplacedReadsThePathAgain() throws {
        let a = try plainFixture(sessions: 5)
        let b = try plainFixture(sessions: 3)
        let failing = FailingStatement()
        failing.during = { XCTAssertEqual(rename(b.url.path, a.url.path), 0) }
        var scoped: (first: Int?, second: Int?, refused: Bool, opens: Int, statements: Int)?
        let (first, second, redo) = withExtendedLifetime((a, b, failing)) {
            ReadOnlySQLiteQuery.withConnection(databaseURL: a.url) { connection in
                if !connection.isRedo { install(failing, on: connection) }
                let first = count(a.url)
                if !connection.isRedo { failing.armed = true }
                let second = count(a.url)
                if !connection.isRedo {
                    scoped = (first, second, connection.wasRefused, connection.opens, connection.statements)
                }
                return (first, second, connection.isRedo)
            }
        }
        XCTAssertEqual(failing.fired, 1)
        let run = try XCTUnwrap(scoped)
        XCTAssertEqual(run.first, 5, "the shared handle read the file the path named")
        XCTAssertEqual(run.second, 3, "the failed statement is no answer: the path is read again, now naming the new file")
        XCTAssertTrue(run.refused, "the handle that lost its file is refused")
        XCTAssertEqual(run.opens, 1)
        XCTAssertEqual(run.statements, 2, "the second statement ran on the shared handle and failed there")
        XCTAssertTrue(redo, "the step whose handle was refused runs again per query")
        XCTAssertEqual(first, 3)
        XCTAssertEqual(second, 3)
    }

    func testAStatementThatFailsOnAProvenHandleStaysAFailure() throws {
        // Nothing moved: the failure is the database's answer, as before.
        let a = try plainFixture(sessions: 5)
        let failing = FailingStatement()
        var opens = -1, refused = true, redone = false
        let (first, second) = withExtendedLifetime((a, failing)) {
            ReadOnlySQLiteQuery.withConnection(databaseURL: a.url) { connection -> (Int?, Int?) in
                if connection.isRedo { redone = true }
                if !connection.isRedo { install(failing, on: connection) }
                let first = count(a.url)
                failing.armed = !connection.isRedo
                let second = count(a.url)
                opens = connection.opens
                refused = connection.wasRefused
                return (first, second)
            }
        }
        XCTAssertEqual(failing.fired, 1)
        XCTAssertEqual(first, 5)
        XCTAssertNil(second, "a failure on a handle that still proves its file is not read again")
        XCTAssertEqual(opens, 1)
        XCTAssertFalse(refused)
        XCTAssertFalse(redone)
    }
}
