@testable import ClaudeVisualizerCore
import Foundation
import Glibc
import SQLite3
import XCTest

/// `SQLiteSnapshot.copy` on Linux (#168). `SecureDirectory` reaches a held
/// folder through `/proc/self/fd/<fd>/<name>`; before #168 every SQLite open
/// of such a route failed (`SQLITE_CANTOPEN`), so no portable backup, restore
/// or migration snapshot worked here. These tests use only API that existed
/// before #168, so they also run against an older head, where each one fails.
/// Every refusal is paired with the same copy succeeding without the attack,
/// so a copy that refuses everything cannot pass.
final class LinuxSQLiteSnapshotTests: XCTestCase {
    private var root: URL!
    private var connections: [OpaquePointer] = []

    override func setUpWithError() throws {
        root = try LinuxFixtures.temporaryFolder()
    }

    override func tearDown() {
        for connection in connections { sqlite3_close(connection) }
        connections = []
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - Copy

    func testCopiesALiveWALDatabaseIntoANewSelfContainedFile() throws {
        let source = try folder("source").appendingPathComponent("usage-ledger.db")
        let writer = try open(source)
        try exec(writer, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;"
            + "CREATE TABLE marker(value TEXT); INSERT INTO marker VALUES('committed');")
        // The committed row is only in the live WAL: a copy of the main file
        // alone would lose it.
        XCTAssertGreaterThan(try size(source.path + "-wal"), 0)

        let target = try folder("target").appendingPathComponent("snapshot.db")
        try SQLiteSnapshot.copy(from: source, to: target)

        XCTAssertEqual(try value(target), "committed")
        XCTAssertEqual(try pragma(target, "journal_mode"), "delete", "a moved snapshot must not need a WAL")
        for suffix in ["-wal", "-shm", "-journal"] {
            XCTAssertFalse(exists(target.path + suffix), "snapshot left \(suffix)")
        }
        XCTAssertEqual(try mode(target), 0o600)
        try SQLiteSnapshot.check(target)
        // The source keeps its live WAL and its writer.
        try exec(writer, "INSERT INTO marker VALUES('after');")
        XCTAssertGreaterThan(try size(source.path + "-wal"), 0)
    }

    func testRestoreReplacesWhatAnOpenConnectionSees() throws {
        // The Mac's SecurityAuditTests flow, on Linux.
        let ledger = root.appendingPathComponent("usage-ledger.db")
        let live = try open(ledger)
        try exec(live, "PRAGMA journal_mode=WAL; CREATE TABLE marker(value TEXT); INSERT INTO marker VALUES('saved');")
        _ = try UsageHistoryArchive.backup(at: root)
        try exec(live, "UPDATE marker SET value='changed';")
        XCTAssertTrue(try UsageHistoryArchive.restoreLast(at: root))
        XCTAssertEqual(try value(live), "saved")
        try SQLiteSnapshot.check(ledger)
    }

    func testCopyIntoAnExistingRollbackJournalDestinationKeepsItsOpenConnection() throws {
        let source = try folder("source").appendingPathComponent("source.db")
        try create(source, value: "new", wal: true)
        let target = try folder("target").appendingPathComponent("target.db")
        try create(target, value: "old", wal: false)
        let reader = try open(target)
        XCTAssertEqual(try value(reader), "old")

        try SQLiteSnapshot.copy(from: source, to: target)

        XCTAssertEqual(try value(reader), "new")
        XCTAssertFalse(exists(target.path + "-journal"), "the copy's rollback journal is gone after commit")
        try SQLiteSnapshot.check(target)
    }

    // MARK: - Pinning

    func testDestinationParentSwapAfterPinningWritesIntoTheHeldFolder() throws {
        let source = try folder("source").appendingPathComponent("source.db")
        try create(source, value: "new", wal: true)
        let attack = try folder("attack")
        let bait = attack.appendingPathComponent("restored.db")
        try create(bait, value: "bait", wal: false)
        let held = root.appendingPathComponent("held")
        let moved = root.appendingPathComponent("moved")
        _ = try folder("held")
        let before = try listing(attack)

        try SQLiteSnapshot.copy(from: source, to: held.appendingPathComponent("restored.db"), afterPinning: {
            try FileManager.default.moveItem(at: held, to: moved)
            try FileManager.default.createSymbolicLink(at: held, withDestinationURL: attack)
        })

        XCTAssertEqual(try listing(attack), before, "the replacement folder gained or changed a file")
        XCTAssertEqual(try value(bait), "bait")
        XCTAssertEqual(try value(moved.appendingPathComponent("restored.db")), "new")
        try SQLiteSnapshot.check(moved.appendingPathComponent("restored.db"))
    }

    func testExistingDestinationParentSwapKeepsTheJournalInTheHeldFolder() throws {
        let source = try folder("source").appendingPathComponent("source.db")
        try create(source, value: "new", wal: false)
        let attack = try folder("attack")
        try create(attack.appendingPathComponent("restored.db"), value: "bait", wal: false)
        let held = try folder("held")
        let moved = root.appendingPathComponent("moved")
        try create(held.appendingPathComponent("restored.db"), value: "old", wal: false)
        let before = try listing(attack)

        try SQLiteSnapshot.copy(from: source, to: held.appendingPathComponent("restored.db"), afterPinning: {
            try FileManager.default.moveItem(at: held, to: moved)
            try FileManager.default.createSymbolicLink(at: held, withDestinationURL: attack)
        })

        // The rollback journal the copy wrote and deleted was in the held
        // folder; a journal beside the bait would be a hot journal for it.
        XCTAssertEqual(try listing(attack), before)
        XCTAssertEqual(try value(moved.appendingPathComponent("restored.db")), "new")
    }

    func testSourceParentSwapAfterPinningReadsTheHeldDatabase() throws {
        let held = try folder("held")
        let source = held.appendingPathComponent("source.db")
        let writer = try open(source)
        try exec(writer, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;"
            + "CREATE TABLE marker(value TEXT); INSERT INTO marker VALUES('held');")
        let attack = try folder("attack")
        try create(attack.appendingPathComponent("source.db"), value: "bait", wal: false)
        let moved = root.appendingPathComponent("moved")
        let target = try folder("target").appendingPathComponent("snapshot.db")

        try SQLiteSnapshot.copy(from: source, to: target, afterPinning: {
            try FileManager.default.moveItem(at: held, to: moved)
            try FileManager.default.createSymbolicLink(at: held, withDestinationURL: attack)
        })

        XCTAssertEqual(try value(target), "held", "the snapshot must come from the pinned folder and its live WAL")
    }

    // MARK: - Refusals

    func testRefusesASymlinkedDestinationOrSource() throws {
        let source = try folder("source").appendingPathComponent("source.db")
        try create(source, value: "new", wal: true)
        let victim = try folder("victim").appendingPathComponent("victim.db")
        try create(victim, value: "victim", wal: false)
        let victimBytes = try Data(contentsOf: victim)
        let attack = try folder("attack")
        try SQLiteSnapshot.copy(from: source, to: attack.appendingPathComponent("control.db"))
        XCTAssertEqual(try value(attack.appendingPathComponent("control.db")), "new")

        let link = attack.appendingPathComponent("usage-ledger.db")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: victim)
        XCTAssertThrowsError(try SQLiteSnapshot.copy(from: source, to: link))
        XCTAssertThrowsError(try SQLiteSnapshot.copy(from: link, to: attack.appendingPathComponent("out.db")))
        XCTAssertThrowsError(try SQLiteSnapshot.check(link))
        XCTAssertEqual(try Data(contentsOf: victim), victimBytes)
        XCTAssertFalse(exists(attack.appendingPathComponent("out.db").path))
    }

    func testRefusesASymlinkedSidecar() throws {
        let source = try folder("source").appendingPathComponent("source.db")
        try create(source, value: "new", wal: false)
        let target = try folder("target").appendingPathComponent("target.db")
        try SQLiteSnapshot.copy(from: source, to: target)
        let victim = try folder("victim").appendingPathComponent("victim")
        try Data("victim".utf8).write(to: victim)

        try FileManager.default.createSymbolicLink(atPath: target.path + "-journal", withDestinationPath: victim.path)
        XCTAssertThrowsError(try SQLiteSnapshot.copy(from: source, to: target))
        XCTAssertEqual(try Data(contentsOf: victim), Data("victim".utf8))
    }

    func testRefusesASymlinkedAncestor() throws {
        let source = try folder("source").appendingPathComponent("source.db")
        try create(source, value: "new", wal: true)
        let real = try folder("real")
        try SQLiteSnapshot.copy(from: source, to: real.appendingPathComponent("control.db"))

        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        XCTAssertThrowsError(try SQLiteSnapshot.copy(from: source, to: link.appendingPathComponent("out.db")))
        XCTAssertThrowsError(try SQLiteSnapshot.copy(from: link.appendingPathComponent("control.db"),
                                                     to: real.appendingPathComponent("out.db")))
        XCTAssertFalse(exists(real.appendingPathComponent("out.db").path))
    }

    func testRefusesAGroupWritableAncestor() throws {
        let source = try folder("source").appendingPathComponent("source.db")
        try create(source, value: "new", wal: true)
        let shared = try folder("shared")
        let inner = try folder("shared/inner")
        try SQLiteSnapshot.copy(from: source, to: inner.appendingPathComponent("control.db"))

        // Only this test's own folder is made group-writable.
        XCTAssertEqual(chmod(shared.path, 0o770), 0)
        defer { _ = chmod(shared.path, 0o700) }
        XCTAssertThrowsError(try SecureDirectory(inner))
        XCTAssertThrowsError(try SQLiteSnapshot.copy(from: source, to: inner.appendingPathComponent("out.db")))
        XCTAssertThrowsError(try SQLiteSnapshot.copy(from: inner.appendingPathComponent("control.db"),
                                                     to: root.appendingPathComponent("out.db")))
        XCTAssertFalse(exists(inner.appendingPathComponent("out.db").path))
        XCTAssertFalse(exists(root.appendingPathComponent("out.db").path))
    }

    func testRefusesAHardLinkedSource() throws {
        let source = try folder("source").appendingPathComponent("source.db")
        try create(source, value: "new", wal: false)
        let target = try folder("target")
        try SQLiteSnapshot.copy(from: source, to: target.appendingPathComponent("control.db"))

        try FileManager.default.linkItem(at: source, to: root.appendingPathComponent("second-name.db"))
        XCTAssertThrowsError(try SQLiteSnapshot.copy(from: source, to: target.appendingPathComponent("out.db")))
    }

    func testBusyDestinationIsLeftWhole() throws {
        let source = try folder("source").appendingPathComponent("source.db")
        try create(source, value: "new", wal: false)
        let target = try folder("target").appendingPathComponent("target.db")
        try create(target, value: "old", wal: false)
        let holder = try open(target)
        try exec(holder, "BEGIN IMMEDIATE; UPDATE marker SET value='pending';")

        XCTAssertThrowsError(try SQLiteSnapshot.copy(from: source, to: target))
        try exec(holder, "ROLLBACK;")
        XCTAssertEqual(try value(holder), "old")
        try SQLiteSnapshot.check(target)

        try SQLiteSnapshot.copy(from: source, to: target)
        XCTAssertEqual(try value(holder), "new")
    }

    // MARK: - Helpers

    private func folder(_ relative: String) throws -> URL {
        let url = root.appendingPathComponent(relative, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(chmod(url.path, 0o700), 0)
        return url
    }

    private func open(_ url: URL) throws -> OpaquePointer {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close(handle) }
            throw CocoaError(.fileReadUnknown)
        }
        connections.append(handle)
        return handle
    }

    private func exec(_ handle: OpaquePointer, _ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &message) == SQLITE_OK else {
            let text = message.map { String(cString: $0) } ?? "?"
            sqlite3_free(message)
            XCTFail("fixture SQL failed: \(text)")
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func create(_ url: URL, value: String, wal: Bool) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let handle else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(handle) }
        try exec(handle, "PRAGMA journal_mode=\(wal ? "WAL" : "DELETE"); CREATE TABLE marker(value TEXT);"
            + "INSERT INTO marker VALUES('\(value)');")
    }

    private func value(_ handle: OpaquePointer) throws -> String? {
        try text(handle, "SELECT value FROM marker")
    }

    private func value(_ url: URL) throws -> String? {
        try withReader(url) { try text($0, "SELECT value FROM marker") }
    }

    private func pragma(_ url: URL, _ name: String) throws -> String? {
        try withReader(url) { try text($0, "PRAGMA \(name)") }
    }

    private func withReader<T>(_ url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(handle) }
        return try body(handle)
    }

    private func text(_ handle: OpaquePointer, _ sql: String) throws -> String? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw CocoaError(.fileReadCorruptFile)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let raw = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: raw)
    }

    private func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    private func size(_ path: String) throws -> Int {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw CocoaError(.fileNoSuchFile) }
        return Int(info.st_size)
    }

    private func mode(_ url: URL) throws -> mode_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileNoSuchFile) }
        return info.st_mode & 0o777
    }

    /// Names, sizes, inodes and contents of every entry in `folder`.
    private func listing(_ folder: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            var info = stat()
            let path = folder.appendingPathComponent(name).path
            guard lstat(path, &info) == 0 else { continue }
            let bytes = (try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data()
            result[name] = "\(info.st_ino):\(info.st_size):\(bytes.base64EncodedString())"
        }
        return result
    }
}
