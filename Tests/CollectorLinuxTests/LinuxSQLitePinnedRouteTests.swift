@testable import ClaudeVisualizerCore
import Foundation
import Glibc
import SQLite3
import XCTest

/// The pinned-directory SQLite VFS (#168): why the default VFS cannot open a
/// `/proc/self/fd` route, what the pinned VFS accepts, and that every file
/// SQLite opens through it (database, journal, WAL, shm) stays in the held
/// folder after that folder's name is swapped for a link.
final class LinuxSQLitePinnedRouteTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = try LinuxFixtures.temporaryFolder()
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// The cause: the default unix VFS walks `/proc/self` and
    /// `/proc/self/fd/<fd>` as symlinks. Under NOFOLLOW that is
    /// `SQLITE_CANTOPEN_SYMLINK`; without it SQLite keeps the folder's textual
    /// path, not the pin.
    func testDefaultVFSCannotKeepTheRoute() throws {
        let folder = try makeFolder("held")
        let held = try SecureDirectory(folder)
        let route = try held.sqlitePath("probe.db")

        var refused: OpaquePointer?
        let rc = sqlite3_open_v2(route, &refused, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, nil)
        XCTAssertEqual(rc, SQLITE_CANTOPEN)
        XCTAssertEqual(sqlite3_extended_errcode(refused), SQLITE_CANTOPEN | (6 << 8), "SQLITE_CANTOPEN_SYMLINK")
        sqlite3_close(refused)

        var followed: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(route, &followed, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        defer { sqlite3_close(followed) }
        let name = String(cString: sqlite3_db_filename(followed, "main"))
        XCTAssertFalse(name.hasPrefix("/proc/"), "the default VFS resolves the route to a textual path")
        XCTAssertTrue(name.hasSuffix("/held/probe.db"))
        withExtendedLifetime(held) {}
    }

    func testRouteRulesAcceptOnlyAHeldFolderAndOnePlainName() throws {
        let folder = try makeFolder("held")
        let held = try SecureDirectory(folder)
        let fd = held.descriptor
        try Data("x".utf8).write(to: folder.appendingPathComponent("file"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.db"),
                                                   withDestinationURL: folder.appendingPathComponent("file"))
        let plain = Glibc.open(folder.appendingPathComponent("file").path, O_RDONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(plain, 0)
        defer { Glibc.close(plain) }

        XCTAssertNotNil(PinnedDirectorySQLite.route("/proc/self/fd/\(fd)/new.db"), "a missing name may be created")
        XCTAssertNotNil(PinnedDirectorySQLite.route("/proc/self/fd/\(fd)/file"))
        XCTAssertEqual(PinnedDirectorySQLite.route(try held.sqlitePath("x.db"))?.name, "x.db")
        for refused in [
            folder.appendingPathComponent("new.db").path,     // a textual path
            "/proc/self/fd/\(fd)/link.db",                      // a symlink name
            "/proc/self/fd/\(fd)/../escape.db",
            "/proc/self/fd/\(fd)/a/b.db",
            "/proc/self/fd/\(fd)/",
            "/proc/self/fd/\(fd)/.",
            "/proc/self/fd/\(fd)",
            "/proc/self/fd/0\(fd)/new.db",
            "/proc/self/fd/+\(fd)/new.db",
            "/proc/self/fd//new.db",
            "/proc/self/fd/\(plain)/new.db",                    // not a directory
            "/proc/self/fd/987654321/new.db",                   // not open
            "/proc/\(getpid())/fd/\(fd)/new.db",
            "/dev/fd/\(fd)/new.db",
        ] {
            XCTAssertNil(PinnedDirectorySQLite.route(refused), refused)
        }
        withExtendedLifetime(held) {}
    }

    func testPinnedVFSRefusesEverythingButARoute() throws {
        let vfs = try XCTUnwrap(SQLiteSnapshot.pinnedVFS)
        let folder = try makeFolder("held")
        let victim = folder.appendingPathComponent("victim.db")
        try Data().write(to: victim)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.db"), withDestinationURL: victim)
        let held = try SecureDirectory(folder)
        for path in [folder.appendingPathComponent("plain.db").path, "relative.db",
                     try held.sqlitePath("link.db"), "/proc/self/fd/\(held.descriptor)/../plain.db"] {
            var handle: OpaquePointer?
            XCTAssertNotEqual(sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, vfs),
                              SQLITE_OK, path)
            sqlite3_close(handle)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("plain.db").path))
        XCTAssertEqual(try Data(contentsOf: victim), Data())
        withExtendedLifetime(held) {}
    }

    /// Rollback and WAL safety: the journal, WAL and shm a connection opens
    /// after the swap are created beside the held database, never in the
    /// folder that now has the old name, and a rollback restores the held one.
    func testJournalWALAndShmStayInTheHeldFolderAfterASwap() throws {
        let vfs = try XCTUnwrap(SQLiteSnapshot.pinnedVFS)
        let folder = try makeFolder("held")
        let moved = root.appendingPathComponent("moved")
        let attack = try makeFolder("attack")
        let held = try SecureDirectory(folder)
        let route = try held.sqlitePath("pinned.db")

        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(route, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, vfs), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        XCTAssertEqual(String(cString: sqlite3_db_filename(db, "main")), route, "the VFS keeps the route as written")
        try exec(db, "PRAGMA journal_mode=DELETE; CREATE TABLE marker(value TEXT); INSERT INTO marker VALUES('kept');")

        try FileManager.default.moveItem(at: folder, to: moved)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: attack)

        try exec(db, "BEGIN; UPDATE marker SET value='discarded';")
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.appendingPathComponent("pinned.db-journal").path),
                      "the open transaction's rollback journal is beside the held database")
        try exec(db, "ROLLBACK;")
        XCTAssertEqual(try text(db, "SELECT value FROM marker"), "kept")

        XCTAssertEqual(try text(db, "PRAGMA journal_mode=WAL"), "wal")
        try exec(db, "PRAGMA wal_autocheckpoint=0; INSERT INTO marker VALUES('wal');")
        for suffix in ["-wal", "-shm"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: moved.appendingPathComponent("pinned.db" + suffix).path), suffix)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: attack.path), [],
                       "nothing was created in the folder that took the old name")
        // A second connection by the held folder's real path sees the WAL row.
        var reader: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(moved.appendingPathComponent("pinned.db").path, &reader, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(reader) }
        XCTAssertEqual(try text(try XCTUnwrap(reader), "SELECT count(*) FROM marker"), "2")
        withExtendedLifetime(held) {}
    }

    func testSymlinkPlacedAfterThePreflightIsNotFollowed() throws {
        let vfs = try XCTUnwrap(SQLiteSnapshot.pinnedVFS)
        let folder = try makeFolder("held")
        let victim = try makeFolder("victim").appendingPathComponent("victim.db")
        try Data("victim".utf8).write(to: victim)
        let held = try SecureDirectory(folder)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(try held.sqlitePath("late.db"), &handle,
                                       SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, vfs), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        try exec(db, "PRAGMA journal_mode=DELETE; CREATE TABLE t(x); INSERT INTO t VALUES(1);")
        // The journal name turns into a link after the database is open: the
        // unix VFS's O_NOFOLLOW open refuses it, so the write fails and the
        // link's target is never opened.
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("late.db-journal"), withDestinationURL: victim)
        XCTAssertNotEqual(sqlite3_exec(db, "INSERT INTO t VALUES(2);", nil, nil, nil), SQLITE_OK,
                          "a journal that is a link is never opened")
        XCTAssertEqual(try Data(contentsOf: victim), Data("victim".utf8))
        // The main database's own name: a link placed there is refused too.
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("other.db"), withDestinationURL: victim)
        var other: OpaquePointer?
        XCTAssertNotEqual(sqlite3_open_v2(try held.sqlitePath("other.db"), &other,
                                          SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, vfs), SQLITE_OK)
        sqlite3_close(other)
        XCTAssertEqual(try Data(contentsOf: victim), Data("victim".utf8))
        withExtendedLifetime(held) {}
    }

    // MARK: - Helpers

    private func makeFolder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(chmod(url.path, 0o700), 0)
        return url
    }

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &message) == SQLITE_OK else {
            let text = message.map { String(cString: $0) } ?? "?"
            sqlite3_free(message)
            XCTFail("SQL failed: \(text)")
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func text(_ db: OpaquePointer, _ sql: String) throws -> String? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw CocoaError(.fileReadCorruptFile)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let raw = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: raw)
    }
}
