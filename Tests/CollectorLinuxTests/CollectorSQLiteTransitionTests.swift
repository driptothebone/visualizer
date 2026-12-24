import ClaudeVisualizerCore
import Foundation
import SQLite3
@testable import VisualizerCollectorKit
import XCTest

/// P4: the tool may close its database, or change its journal mode, at any
/// moment, including between the collector's layout check and its open. Every
/// test here makes that happen at an exact point (the `afterClassification`
/// and `afterPin` seams) and then proves the tool's folder holds exactly what
/// the tool left: no new `-wal`/`-shm`/`-journal`, no changed byte.
final class CollectorSQLiteTransitionTests: XCTestCase {
    private var folder: URL!
    private var database: URL { folder.appendingPathComponent("opencode.db") }

    override func setUpWithError() throws {
        folder = try LinuxFixtures.temporaryFolder()
    }

    override func tearDownWithError() throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private static let schema = [
        """
        CREATE TABLE session (
            id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, directory TEXT NOT NULL, title TEXT NOT NULL,
            agent TEXT, model TEXT, cost REAL, tokens_input INTEGER, tokens_output INTEGER,
            tokens_reasoning INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER,
            time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, time_archived INTEGER
        );
        """,
        "INSERT INTO session VALUES ('s-main', 'p', NULL, '/fixture', 'Main', 'build', NULL, 0, 1, 1, 0, 0, 0, 1794000000000, 1794000060000, NULL);",
    ]
    private static let walOnlyRow =
        "INSERT INTO session VALUES ('s-wal', 'p', NULL, '/fixture', 'WAL only', 'build', NULL, 0, 1, 1, 0, 0, 0, 1794000000000, 1794000120000, NULL);"

    private var sidecars: [String] { ["-wal", "-shm", "-journal"].map { database.path + $0 } }

    private func sidecarNames() -> Set<String> {
        Set(sidecars.filter { FileManager.default.fileExists(atPath: $0) }.map { String($0.dropFirst(database.path.count)) })
    }

    /// A folder's stamps for comparing before and after a read by the Core
    /// reader, which opens the path itself: like every WAL reader it records
    /// its read mark in the `-shm`, so that file's content is not compared,
    /// only that it is there. The database and the WAL are compared byte for byte.
    private func stable(_ stamps: [String: FixtureDatabases.Stamp]) -> [String: String] {
        stamps.mapValues { $0.description }.reduce(into: [:]) { result, entry in
            result[entry.key] = entry.key.hasSuffix("-shm") ? "present" : entry.value
        }
    }

    private func sessionIDs(_ path: String) -> [String]? {
        let outcome = OpenCodeSessionReader.readSessions(databasePath: path)
        return outcome.wasReadable ? outcome.rows.map(\.id).sorted() : nil
    }

    // MARK: - The premise

    /// Why the seams matter: SQLite's own read-only open of a cleanly closed
    /// WAL database leaves `-wal` and `-shm` behind (this is what the Core
    /// reader does with a path). Done on a scratch copy.
    func testStockReadOnlyOpenOfACleanWALDatabaseCreatesSidecars() throws {
        try FixtureDatabases.create(database, wal: true, Self.schema)
        XCTAssertEqual(sidecarNames(), [])
        XCTAssertEqual(sessionIDs(database.path), ["s-main"])
        XCTAssertEqual(sidecarNames(), ["-wal", "-shm"])
    }

    // MARK: - The tool closes the database after the layout check

    func testToolClosingAfterClassificationCreatesNothing_pathReader() throws {
        try FixtureDatabases.create(database, wal: true, Self.schema)
        let writer = try FixtureDatabases.Writer(database)
        try writer.execute([Self.walOnlyRow])
        XCTAssertEqual(sidecarNames(), ["-wal", "-shm"], "classified as a live WAL database")

        var afterTheToolClosed: [String: FixtureDatabases.Stamp] = [:]
        let read = CollectorSQLite.withReadablePath(databaseURL: database, afterClassification: {
            writer.close()   // the tool exits: its last close checkpoints and deletes the sidecars
            afterTheToolClosed = FixtureDatabases.folderStamps(self.folder)
        }, sessionIDs)

        XCTAssertEqual(afterTheToolClosed.count, 1, "the tool's close left the main file only")
        XCTAssertEqual(read?.value, ["s-main", "s-wal"], "the row that lived in the WAL is read from the checkpointed file")
        XCTAssertEqual(read?.access, .privateSnapshot, "re-classified as closed, so read from a private copy")
        XCTAssertEqual(FixtureDatabases.folderStamps(folder), afterTheToolClosed, "no sidecar created, no byte changed")
    }

    func testToolClosingAfterClassificationCreatesNothing_connectionReader() throws {
        try FixtureDatabases.create(database, wal: true, Self.schema)
        let writer = try FixtureDatabases.Writer(database)
        try writer.execute([Self.walOnlyRow])

        var afterTheToolClosed: [String: FixtureDatabases.Stamp] = [:]
        let read = CollectorSQLite.readReportingAccess(databaseURL: database, afterClassification: {
            writer.close()
            afterTheToolClosed = FixtureDatabases.folderStamps(self.folder)
        }) { connection in
            connection.integer("SELECT count(*) FROM session")
        }
        XCTAssertEqual(read?.value, 2)
        XCTAssertEqual(read?.access, .privateSnapshot)
        XCTAssertEqual(FixtureDatabases.folderStamps(folder), afterTheToolClosed)
        XCTAssertEqual(afterTheToolClosed.count, 1)
    }

    // MARK: - The tool closes the database after the read has begun

    func testBlockedDatabaseOnlyExcludesItsAliasesAndTheMirror() throws {
        let first = database
        let other = folder.appendingPathComponent("state.db")
        let alias = folder.appendingPathComponent("second-name.db")
        try FixtureDatabases.create(first, wal: false, Self.schema)
        try FixtureDatabases.create(other, wal: false, Self.schema)
        try FileManager.default.linkItem(at: first, to: alias)
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let reader = DispatchSemaphore(value: 0)
        let aliasStarted = DispatchSemaphore(value: 0)
        let aliasDone = DispatchSemaphore(value: 0)
        let otherDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let pinned = CollectorSQLite.withReadablePath(databaseURL: first, afterPin: {
                held.signal()
                XCTAssertEqual(release.wait(timeout: .now() + 8), .success)
            }) { _ in true }
            XCTAssertEqual(pinned?.value, true)
            reader.signal()
        }
        XCTAssertEqual(held.wait(timeout: .now() + 3), .success)
        DispatchQueue.global().async {
            aliasStarted.signal()
            XCTAssertEqual(CollectorSQLite.read(databaseURL: alias) { _ in true }, true)
            aliasDone.signal()
        }
        DispatchQueue.global().async {
            XCTAssertEqual(CollectorSQLite.read(databaseURL: other) { _ in true }, true)
            otherDone.signal()
        }
        XCTAssertEqual(aliasStarted.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(otherDone.wait(timeout: .now() + 2), .success, "an unrelated reader can finish")
        XCTAssertEqual(aliasDone.wait(timeout: .now() + 0.1), .timedOut)
        let access = CollectorSQLite.databaseAccess
        let acquired = access.beginMirror(isCancelled: { true })
        if acquired { access.endMirror() }
        XCTAssertFalse(acquired, "a ledger waiting for a reader can be cancelled at shutdown")
        release.signal()
        XCTAssertEqual(reader.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(aliasDone.wait(timeout: .now() + 3), .success)
    }

    /// The reader is pinned by then: the tool's close cannot checkpoint and
    /// delete the sidecars under it, so the in-place read still finds them.
    func testToolClosingAfterThePinCannotTakeTheSidecarsAway() throws {
        try FixtureDatabases.create(database, wal: true, Self.schema)
        let writer = try FixtureDatabases.Writer(database)
        try writer.execute([Self.walOnlyRow])

        var afterTheToolClosed: [String: FixtureDatabases.Stamp] = [:]
        let read = CollectorSQLite.withReadablePath(databaseURL: database, afterPin: {
            writer.close()
            afterTheToolClosed = FixtureDatabases.folderStamps(self.folder)
        }, sessionIDs)

        XCTAssertEqual(read?.access, .inPlace)
        XCTAssertEqual(read?.value, ["s-main", "s-wal"])
        XCTAssertEqual(Set(afterTheToolClosed.keys), ["opencode.db", "opencode.db-wal", "opencode.db-shm"],
                       "the pinned database was not finished off by the tool's close")
        XCTAssertEqual(stable(FixtureDatabases.folderStamps(folder)), stable(afterTheToolClosed), "the read changed nothing")
    }

    // MARK: - The journal mode changes after the layout check

    /// Classified as a rollback-journal database, switched to WAL and closed
    /// cleanly before the open: a read-only open would now create `-wal`/`-shm`.
    func testSwitchToWALAfterClassificationCreatesNothing() throws {
        try FixtureDatabases.create(database, wal: false, Self.schema)
        XCTAssertEqual(sidecarNames(), [])

        var afterTheSwitch: [String: FixtureDatabases.Stamp] = [:]
        let read = CollectorSQLite.withReadablePath(databaseURL: database, afterClassification: {
            do {
                let tool = try FixtureDatabases.Writer(self.database)
                try tool.execute(["PRAGMA journal_mode=WAL;"])
                tool.close()
            } catch { XCTFail("the fixture tool could not switch the journal mode") }
            afterTheSwitch = FixtureDatabases.folderStamps(self.folder)
        }, sessionIDs)

        XCTAssertEqual(afterTheSwitch.count, 1, "a cleanly closed WAL database again")
        XCTAssertEqual(read?.value, ["s-main"])
        XCTAssertEqual(read?.access, .privateSnapshot)
        XCTAssertEqual(FixtureDatabases.folderStamps(folder), afterTheSwitch)
    }

    /// Classified as a live WAL database, switched back to a rollback journal
    /// (its sidecars go with the switch): still read, in place, creating nothing.
    func testSwitchToRollbackJournalAfterClassificationCreatesNothing() throws {
        try FixtureDatabases.create(database, wal: true, Self.schema)
        let writer = try FixtureDatabases.Writer(database)
        defer { writer.close() }
        try writer.execute([Self.walOnlyRow])

        var afterTheSwitch: [String: FixtureDatabases.Stamp] = [:]
        let read = CollectorSQLite.withReadablePath(databaseURL: database, afterClassification: {
            try? writer.execute(["PRAGMA journal_mode=DELETE;"])
            afterTheSwitch = FixtureDatabases.folderStamps(self.folder)
        }, sessionIDs)

        XCTAssertEqual(Set(afterTheSwitch.keys), ["opencode.db"], "the switch removed the sidecars")
        XCTAssertEqual(read?.value, ["s-main", "s-wal"])
        XCTAssertEqual(FixtureDatabases.folderStamps(folder), afterTheSwitch)
    }

    // MARK: - The owner is another process
    //
    // SQLite and POSIX locks only bind a different process, so these are the
    // tests that show what a real tool's close does. They need `python3`.

    private func externalOwner(_ extra: [String] = []) throws -> (owner: ExternalSQLiteOwner, scripts: URL) {
        try FixtureDatabases.create(database, wal: true, Self.schema)
        let scripts = try LinuxFixtures.temporaryFolder()
        let owner = try ExternalSQLiteOwner(database: database, statements: [Self.walOnlyRow] + extra, scriptFolder: scripts)
        return (owner, scripts)
    }

    func testExternalToolClosingAfterClassificationCreatesNothing() throws {
        let (owner, scripts) = try externalOwner()
        defer { try? FileManager.default.removeItem(at: scripts) }
        XCTAssertEqual(sidecarNames(), ["-wal", "-shm"], "classified as a live WAL database")

        var afterTheToolClosed: [String: FixtureDatabases.Stamp] = [:]
        let read = CollectorSQLite.withReadablePath(databaseURL: database, afterClassification: {
            XCTAssertTrue(owner.close(), "the tool exits")
            afterTheToolClosed = FixtureDatabases.folderStamps(self.folder)
        }, sessionIDs)
        XCTAssertEqual(afterTheToolClosed.count, 1, "its last close checkpointed and removed the sidecars")
        XCTAssertEqual(read?.value, ["s-main", "s-wal"])
        XCTAssertEqual(read?.access, .privateSnapshot)
        XCTAssertEqual(FixtureDatabases.folderStamps(folder), afterTheToolClosed)
    }

    /// While the collector's read transaction is open, the other process's
    /// close cannot take the database's lock to finish: the sidecars stay.
    func testExternalToolClosingAfterThePinCannotTakeTheSidecarsAway() throws {
        let (owner, scripts) = try externalOwner()
        defer { owner.terminate(); try? FileManager.default.removeItem(at: scripts) }

        var afterTheToolClosed: [String: FixtureDatabases.Stamp] = [:]
        let read = CollectorSQLite.withReadablePath(databaseURL: database, afterPin: {
            _ = owner.close()
            afterTheToolClosed = FixtureDatabases.folderStamps(self.folder)
        }, sessionIDs)
        XCTAssertEqual(read?.access, .inPlace)
        XCTAssertEqual(read?.value, ["s-main", "s-wal"])
        XCTAssertEqual(Set(afterTheToolClosed.keys), ["opencode.db", "opencode.db-wal", "opencode.db-shm"])
        XCTAssertEqual(stable(FixtureDatabases.folderStamps(folder)), stable(afterTheToolClosed))
    }

    /// A live tool and a stationary read: the WAL's row is read, and not one
    /// file, the `-shm` included, is touched.
    func testExternalLiveToolIsReadWithoutTouchingAnyFile() throws {
        let (owner, scripts) = try externalOwner()
        defer { owner.terminate(); try? FileManager.default.removeItem(at: scripts) }
        let before = FixtureDatabases.folderStamps(folder)
        let read = CollectorSQLite.readReportingAccess(databaseURL: database) { connection in
            connection.integer("SELECT count(*) FROM session")
        }
        XCTAssertEqual(read?.value, 2, "the row only the WAL holds")
        XCTAssertEqual(read?.access, .inPlace)
        XCTAssertEqual(FixtureDatabases.folderStamps(folder), before)
    }

    // MARK: - Controls (nothing changes underneath)

    func testStationaryCleanWALIsReadFromASnapshot() throws {
        try FixtureDatabases.create(database, wal: true, Self.schema)
        let before = FixtureDatabases.folderStamps(folder)
        let read = CollectorSQLite.withReadablePath(databaseURL: database, sessionIDs)
        XCTAssertEqual(read?.value, ["s-main"])
        XCTAssertEqual(read?.access, .privateSnapshot)
        XCTAssertEqual(FixtureDatabases.folderStamps(folder), before)
    }

    func testStationaryLiveWALIsReadInPlace() throws {
        try FixtureDatabases.create(database, wal: true, Self.schema)
        let writer = try FixtureDatabases.Writer(database)
        defer { writer.close() }
        try writer.execute([Self.walOnlyRow])
        let before = FixtureDatabases.folderStamps(folder)
        let read = CollectorSQLite.withReadablePath(databaseURL: database, sessionIDs)
        XCTAssertEqual(read?.value, ["s-main", "s-wal"])
        XCTAssertEqual(read?.access, .inPlace)
        XCTAssertEqual(stable(FixtureDatabases.folderStamps(folder)), stable(before))
    }

    /// The Connection reader against an owner in this same process. (SQLite
    /// shares one `-shm` mapping between connections of a process, so the
    /// `-shm` content is not compared here; the separate-process test above
    /// compares every file.)
    func testStationaryLiveWALConnectionReadLeavesTheDatabaseAndWALUntouched() throws {
        try FixtureDatabases.create(database, wal: true, Self.schema)
        let writer = try FixtureDatabases.Writer(database)
        defer { writer.close() }
        try writer.execute([Self.walOnlyRow])
        let before = FixtureDatabases.folderStamps(folder)
        let read = CollectorSQLite.readReportingAccess(databaseURL: database) { connection in
            connection.integer("SELECT count(*) FROM session")
        }
        XCTAssertEqual(read?.value, 2, "the WAL's row is read")
        XCTAssertEqual(read?.access, .inPlace)
        XCTAssertEqual(stable(FixtureDatabases.folderStamps(folder)), stable(before))
    }

    func testStationaryRollbackJournalIsReadInPlace() throws {
        try FixtureDatabases.create(database, wal: false, Self.schema)
        let before = FixtureDatabases.folderStamps(folder)
        let read = CollectorSQLite.withReadablePath(databaseURL: database, sessionIDs)
        XCTAssertEqual(read?.value, ["s-main"])
        XCTAssertEqual(read?.access, .inPlace)
        XCTAssertEqual(FixtureDatabases.folderStamps(folder), before)
    }
}
