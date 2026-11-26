import Foundation
import SQLite3
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore

final class UsageCompanionIdentityTests: XCTestCase {
    typealias F = UsageLiftFoldFixture
    typealias O = UsageRollupOracleTests

    private func raw(_ path: String, _ sql: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [path, sql]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }

    private func key(_ path: String) throws -> String? {
        let s = try UsageLedgerStore.openReadOnly(path: path); defer { s.close() }
        return try s.publicationContentRevision()
    }

    /// The ledger's identity, read the way a store reads it (#206): through a
    /// SQLite connection's own file handle, never a raw descriptor of the
    /// ledger. A raw open+close here would drop the locks of every store this
    /// test process holds. Closing this connection does not: SQLite parks its
    /// descriptor while another connection holds the file.
    static func identity(_ path: String) throws -> String {
        var opened: OpaquePointer?
        guard sqlite3_open_v2(SecureDirectory.sqlitePath(URL(fileURLWithPath: path)), &opened,
                              SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK, let db = opened else {
            sqlite3_close(opened); throw SQLiteSnapshot.Error.open
        }
        defer { sqlite3_close(db) }
        return try UsageLedgerCompanion.fileIdentity(path, db: db, bound: UsageLedgerCompanion.bind(db, path: path))
    }

    private func inode(_ path: String) -> UInt64? {
        var info = stat()
        return lstat(path, &info) == 0 ? UInt64(info.st_ino) : nil
    }

    /// `/usr/bin/sqlite3` as another process: (exit status, stdout + stderr).
    private func foreign(_ path: String, _ sql: String) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [path, sql]
        let output = Pipe(); p.standardOutput = output; p.standardError = output
        try p.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return (p.terminationStatus, text)
    }

    private func committed(_ path: String) throws -> String? {
        var opened: OpaquePointer?
        let cache = UsageLedgerCompanion.url(for: URL(fileURLWithPath: path))
        guard sqlite3_open_v2(cache.path, &opened, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = opened else {
            sqlite3_close(opened); throw SQLiteSnapshot.Error.open
        }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT committed FROM companion_identity WHERE id=1", -1, &st, nil) == SQLITE_OK else { throw SQLiteSnapshot.Error.open }
        defer { sqlite3_finalize(st) }
        guard sqlite3_step(st) == SQLITE_ROW, let text = sqlite3_column_text(st, 0) else { return nil }
        return String(cString: text)
    }

    // MARK: - #206 item A: the store's own identity reads keep its lock

    /// RED on 73be36a: `fileIdentity` opened and closed the ledger itself on
    /// every tracked write, which dropped SQLite's SHARED lock. A foreign
    /// writer's last close then checkpointed and deleted `-wal`/`-shm` under
    /// the live store, and a foreign switch out of WAL succeeded.
    func testTrackedWritesKeepTheStoresLockAgainstForeignWritersAndModeSwitches() throws {
        let f = try F(seed: 206_001, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        try O.buildAll(f)
        let store = try f.writableStore(); defer { store.close() }
        // The open read the identity (companion validation); the write's
        // TEMP trigger reads it again.
        try store.inTransaction {
            try store.execute("UPDATE usage_fact SET provider='aaaa' WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)")
        }
        XCTAssertNoThrow(try store.ledgerFileIdentity(), "control: the identity was read through the store")
        let wal = try XCTUnwrap(inode(f.path + "-wal")), shm = try XCTUnwrap(inode(f.path + "-shm"))
        let write = try foreign(f.path, "UPDATE usage_fact SET provider='bbbb' WHERE fact_id=(SELECT min(fact_id) FROM usage_fact);")
        XCTAssertEqual(write.0, 0, write.1)
        XCTAssertEqual(inode(f.path + "-wal"), wal, "a foreign last close must not checkpoint and delete the live store's WAL")
        XCTAssertEqual(inode(f.path + "-shm"), shm, "nor its wal-index")
        let mode = try foreign(f.path, "PRAGMA journal_mode=DELETE;")
        XCTAssertTrue(mode.1.contains("locked"), "a foreign switch out of WAL is refused while the store is open: \(mode)")
        XCTAssertEqual(try store.pragmaValue("journal_mode")?.lowercased(), "wal")
        // The store still works on the same, intact WAL.
        try store.inTransaction {
            try store.execute("UPDATE usage_fact SET provider='cccc' WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)")
        }
        XCTAssertEqual(inode(f.path + "-wal"), wal)
    }

    // MARK: - #190: the identity is bound to the file the store opened

    /// Control (review correction 3): normal use never leaves WAL, so every
    /// write sequence is acknowledged; the default opener (the Mac's, here
    /// Linux's) answers `HAS_MOVED` with 0 for both the writable and the
    /// read-only open. An unanswered `HAS_MOVED` on a product opener would
    /// silently turn the companion off; this test catches that.
    func testNormalWritesAreAcknowledgedEveryTimeAndTheDefaultOpenerAnswersHasMoved() throws {
        let f = try F(seed: 206_002, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        try O.buildAll(f)
        for round in 0..<4 {
            let store = try f.writableStore()
            XCTAssertNotNil(store.boundLedgerFile, "round \(round): the writable open is bound")
            XCTAssertEqual(UsageLedgerCompanion.hasMoved(try store.requireOpen()), false, "round \(round)")
            try store.inTransaction {
                try store.execute("UPDATE usage_fact SET provider='r\(round)' WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)")
            }
            XCTAssertEqual(try committed(f.path), try Self.identity(f.path), "round \(round): acknowledged after the commit")
            store.close()
            XCTAssertEqual(try committed(f.path), try Self.identity(f.path), "round \(round): and at close")
            XCTAssertNotNil(try key(f.path), "round \(round): the companion stays trusted")
            let reader = try f.readOnlyStore()
            XCTAssertNotNil(reader.boundLedgerFile, "round \(round): the read-only open is bound")
            XCTAssertEqual(UsageLedgerCompanion.hasMoved(try reader.requireOpen()), false)
            reader.close()
        }
        try O.reportsEqualOracle(f, context: "acknowledged writes")
    }

    /// RED on 73be36a: a store forced out of WAL on its own connection still
    /// acknowledged its writes. Out of WAL the connection keeps no lock
    /// between transactions, so its identity proves nothing: never acknowledge.
    func testAStoreForcedOutOfWALNeverAcknowledges() throws {
        let f = try F(seed: 206_003, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        try O.buildAll(f)
        let store = try f.writableStore()
        XCTAssertEqual(try store.queryText("PRAGMA journal_mode=DELETE;")?.lowercased(), "delete")
        try store.inTransaction {
            try store.execute("UPDATE usage_fact SET provider='dddd' WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)")
        }
        XCTAssertThrowsError(try store.acknowledgeableLedgerIdentity())
        XCTAssertNoThrow(try store.ledgerFileIdentity(), "control: nothing moved, the identity itself reads")
        store.close()
        XCTAssertNil(try committed(f.path), "never acknowledged")
        XCTAssertNil(try key(f.path), "fail closed: the companion is not trusted")
        // The next writable open resets only the companion and returns to WAL.
        try O.buildAll(f)
        XCTAssertNotNil(try key(f.path))
        try O.reportsEqualOracle(f, context: "after leaving WAL")
    }

    /// RED on 73be36a: a foreign rename-over replaced the ledger between two
    /// writes, and the close acknowledged the REPLACEMENT's identity, so the
    /// next open trusted a companion built from the other file's writes.
    /// Both in WAL and after the store was forced out of WAL.
    func testARenameOverReplacementIsNeverAcknowledged() throws {
        for (index, leaveWAL) in [false, true].enumerated() {
            for replace in [false, true] {
                let f = try F(seed: UInt64(206_010 + index * 2 + (replace ? 1 : 0)), dayCount: 12, bigDayFacts: 4)
                defer { f.remove() }
                try O.buildAll(f)
                let context = "leaveWAL=\(leaveWAL) replace=\(replace)"
                let store = try f.writableStore()
                if leaveWAL { XCTAssertEqual(try store.queryText("PRAGMA journal_mode=DELETE;")?.lowercased(), "delete") }
                try store.inTransaction {
                    try store.execute("UPDATE usage_fact SET provider='eeee' WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)")
                }
                // The acknowledgement of that first write names the original file.
                let acknowledgedBefore = try committed(f.path)
                if replace {
                    let copy = URL(fileURLWithPath: f.path).deletingLastPathComponent().appendingPathComponent("replacement.db")
                    try SQLiteSnapshot.copy(from: URL(fileURLWithPath: f.path), to: copy)
                    XCTAssertEqual(rename(copy.path, f.path), 0, context)
                    XCTAssertNotEqual(UsageLedgerCompanion.hasMoved(try store.requireOpen()), false,
                                      "\(context): moved (Linux: 1; Apple's SQLite: SQLITE_IOERR_VNODE, no answer)")
                }
                // Apple's SQLite may refuse a write to a renamed file
                // (SQLITE_IOERR_VNODE); either way nothing may be acknowledged.
                let wrote = (try? store.inTransaction {
                    try store.execute("UPDATE usage_fact SET provider='ffff' WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)")
                }) != nil
                store.close()
                if replace || leaveWAL {
                    let after = try committed(f.path)
                    if replace, !wrote, let after {
                        // Apple's SQLite refused the write to the renamed file,
                        // so no trigger cleared the first write's acknowledgement.
                        // It must still name the replaced file, never the
                        // replacement now at the path: the next open sees the
                        // mismatch and fails closed (asserted below).
                        XCTAssertEqual(after, acknowledgedBefore, "\(context): only the pre-rename acknowledgement remains")
                        XCTAssertNotEqual(after, try Self.identity(f.path), "\(context): the replacement is never acknowledged")
                    } else {
                        XCTAssertNil(after, "\(context): never acknowledged")
                    }
                    XCTAssertNil(try key(f.path), "\(context): fail closed")
                } else {
                    XCTAssertNotNil(try key(f.path), "\(context): control, acknowledged")
                }
                try O.buildAll(f)
                XCTAssertNotNil(try key(f.path), context)
                try O.reportsEqualOracle(f, context: context)
            }
        }
    }

    /// An unanswered `HAS_MOVED` or file handle is no proof (#190, #206):
    /// an in-memory connection answers neither, so it binds nothing and
    /// reads no identity, even given a real store's binding. Never a raw open.
    func testAnUnansweredHasMovedOrFileHandleIsNoProof() throws {
        let f = try F(seed: 206_004, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        var opened: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(":memory:", &opened, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        let memory = try XCTUnwrap(opened); defer { sqlite3_close(memory) }
        var moved: Int32 = -1
        XCTAssertNotEqual(sqlite3_file_control(memory, "main", SQLITE_FCNTL_HAS_MOVED, &moved), SQLITE_OK, "control: no answer")
        XCTAssertNil(UsageLedgerCompanion.hasMoved(memory))
        XCTAssertNil(UsageLedgerCompanion.bind(memory, path: f.path), "an unanswered HAS_MOVED binds nothing")
        let store = try f.writableStore(); defer { store.close() }
        let bound = try XCTUnwrap(store.boundLedgerFile)
        XCTAssertThrowsError(try UsageLedgerCompanion.fileIdentity(f.path, db: memory, bound: bound), "no file handle to read")
        XCTAssertThrowsError(try UsageLedgerCompanion.fileIdentity(f.path, db: store.requireOpen(), bound: nil), "unbound")
        XCTAssertEqual(try store.ledgerFileIdentity(), try Self.identity(f.path), "control: the store's own connection reads it")
    }

    /// Review correction 2: `HAS_MOVED` and the file handle answer through the
    /// `SecureDirectory` route every companion, backup and content-revision
    /// open uses (Linux: the `PinnedDirectorySQLite` VFS on `/proc/self/fd`;
    /// macOS: the default VFS on `/.vol`), and a rename is reported.
    func testTheSecureDirectoryOpenerAnswersHasMovedAndReadsTheHeader() throws {
        let f = try F(seed: 206_005, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        let url = URL(fileURLWithPath: f.path)
        let parent = try SecureDirectory(url.deletingLastPathComponent())
        defer { withExtendedLifetime(parent) {} }
        #if os(Linux)
        XCTAssertEqual(SQLiteSnapshot.pinnedVFS, PinnedDirectorySQLite.registeredName)
        #else
        XCTAssertNil(SQLiteSnapshot.pinnedVFS)
        #endif
        var opened: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(try parent.sqlitePath(url.lastPathComponent), &opened,
                                       SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, SQLiteSnapshot.pinnedVFS), SQLITE_OK)
        let db = try XCTUnwrap(opened); defer { sqlite3_close(db) }
        XCTAssertEqual(UsageLedgerCompanion.hasMoved(db), false, "answers 0 in normal use")
        let bound = try XCTUnwrap(UsageLedgerCompanion.bind(db, path: f.path))
        XCTAssertEqual(try UsageLedgerCompanion.fileIdentity(f.path, db: db, bound: bound), try Self.identity(f.path))
        let aside = url.deletingLastPathComponent().appendingPathComponent("aside.db").path
        XCTAssertEqual(rename(f.path, aside), 0)
        defer { _ = rename(aside, f.path) }
        XCTAssertNotEqual(UsageLedgerCompanion.hasMoved(db), false, "a rename is never 'not moved'")
        XCTAssertThrowsError(try UsageLedgerCompanion.fileIdentity(f.path, db: db, bound: bound), "the path no longer names the bound file")
    }

    func testForeignWriterMatrixAndRestoredMtime() throws {
        let cases = [("DELETE", ""), ("WAL", ""), ("WAL", "PASSIVE"), ("WAL", "FULL"),
                     ("WAL", "RESTART"), ("WAL", "TRUNCATE"), ("WAL", "reuse")]
        for (index, mode) in cases.enumerated() {
            for restoreTime in [false, true] {
                let f = try F(seed: UInt64(187600 + index * 2 + (restoreTime ? 1 : 0)), dayCount: 12, bigDayFacts: 4)
                defer { f.remove() }
                try O.buildAll(f)
                // Keep a current writer open in WAL cases, so a foreign child
                // closing does not implicitly checkpoint/remove the WAL.
                var holder: UsageLedgerStore?
                if mode.0 == "WAL" {
                    holder = try f.writableStore()
                    try holder!.inTransaction {
                        try holder!.execute("UPDATE usage_fact SET provider='aaaa' WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)")
                    }
                } else {
                    try raw(f.path, "PRAGMA journal_mode=DELETE")
                    // Mode switches are external changes too; acknowledge by a
                    // same-content copied cache observation only for this setup.
                    let cache = UsageLedgerCompanion.url(for: URL(fileURLWithPath: f.path))
                    let identity = try Self.identity(f.path)
                    var db: OpaquePointer?
                    XCTAssertEqual(sqlite3_open(cache.path, &db), SQLITE_OK)
                    var st: OpaquePointer?
                    XCTAssertEqual(sqlite3_prepare_v2(db, "UPDATE companion_identity SET committed=?", -1, &st, nil), SQLITE_OK)
                    sqlite3_bind_text(st, 1, identity, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    XCTAssertEqual(sqlite3_step(st), SQLITE_DONE)
                    sqlite3_finalize(st); sqlite3_close(db)
                }
                defer { holder?.close() }
                let before = try Self.identity(f.path)
                var stamps: [(String, stat)] = []
                for path in [f.path, f.path + "-wal"] {
                    var info = stat()
                    if lstat(path, &info) == 0 { stamps.append((path, info)) }
                }
                let prefix = mode.1 == "reuse" ? "PRAGMA wal_checkpoint(RESTART);" : ""
                let suffix = !mode.1.isEmpty && mode.1 != "reuse" ? "PRAGMA wal_checkpoint(\(mode.1));" : ""
                try raw(f.path, prefix + "UPDATE usage_fact SET provider=CASE provider WHEN 'aaaa' THEN 'bbbb' ELSE 'aaaa' END WHERE fact_id=(SELECT min(fact_id) FROM usage_fact);" + suffix)
                if restoreTime {
                    for (path, info) in stamps where FileManager.default.fileExists(atPath: path) {
                        #if canImport(Darwin)
                        var times = [info.st_atimespec, info.st_mtimespec]
                        #else
                        var times = [info.st_atim, info.st_mtim]
                        #endif
                        XCTAssertEqual(utimensat(AT_FDCWD, path, &times, 0), 0)
                        var after = stat(); XCTAssertEqual(lstat(path, &after), 0)
                        #if canImport(Darwin)
                        XCTAssertEqual(after.st_mtimespec.tv_sec, info.st_mtimespec.tv_sec)
                        XCTAssertEqual(after.st_mtimespec.tv_nsec, info.st_mtimespec.tv_nsec)
                        #else
                        XCTAssertEqual(after.st_mtim.tv_sec, info.st_mtim.tv_sec)
                        XCTAssertEqual(after.st_mtim.tv_nsec, info.st_mtim.tv_nsec)
                        #endif
                    }
                }
                if mode.0 == "DELETE" || mode.1 == "reuse" {
                    for (path, info) in stamps {
                        var after = stat()
                        XCTAssertEqual(lstat(path, &after), 0)
                        XCTAssertEqual(after.st_size, info.st_size, "same-size rewrite control")
                    }
                }
                XCTAssertNotEqual(try Self.identity(f.path), before, "\(mode), touch=\(restoreTime)")
                XCTAssertNil(try key(f.path))
                // A fresh process proves the first unknown open fingerprints,
                // and subsequent connections do not scan again.
                let child = Process()
                child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
                child.arguments = ["-XCTest", "HermesIncrementalReadTests.UsageCompanionIdentityTests/testUnknownOpenFingerprintsOnceChild", Bundle(for: Self.self).bundleURL.path]
                var env = ProcessInfo.processInfo.environment
                env["VZ_IDENTITY_CHILD"] = f.path; child.environment = env
                let output = Pipe(); child.standardOutput = output; child.standardError = output
                try child.run()
                let diagnostic = output.fileHandleForReading.readDataToEndOfFile()
                child.waitUntilExit()
                XCTAssertEqual(child.terminationStatus, 0, "\(mode), touch=\(restoreTime): " + String(decoding: diagnostic, as: UTF8.self))
                holder?.close(); holder = nil
                try O.buildAll(f)
                XCTAssertNotNil(try key(f.path))
                try O.reportsEqualOracle(f, context: "foreign \(mode), touch=\(restoreTime)")
            }
        }
    }

    func testUnknownOpenFingerprintsOnceChild() throws {
        guard let path = ProcessInfo.processInfo.environment["VZ_IDENTITY_CHILD"] else {
            throw XCTSkip("child-only assertion, exercised by writer matrix")
        }
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        guard let physical = realpath(base, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(physical) }
        XCTAssertTrue(path.hasPrefix(String(cString: physical) + "/vz177c1-"))
        XCTAssertNil(try key(path)); XCTAssertNil(try key(path))
        let counts = UsageLedgerCompanion.verificationCounts(for: path)
        XCTAssertEqual(counts.fingerprints, 1)
        XCTAssertEqual(counts.integrityChecks, 1)
    }

    func testUnchangedConnectionsReuseIntegrityAndNeverRescan() throws {
        let f = try F(seed: 187620, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        try O.buildAll(f)
        let baseline = UsageLedgerCompanion.verificationCounts(for: f.path)
        let builtBefore = try dayStates(f)
        let today = AccountingCalendar.dayKey(for: F.now)
        XCTAssertGreaterThan(builtBefore.filter { $0.day < today && $0.built == $0.rev }.count, 0, "built rollups to keep")
        for _ in 0..<5 {
            let writer = try f.writableStore()
            XCTAssertNotNil(try writer.publicationContentRevision())
            writer.close()
            XCTAssertNotNil(try key(f.path))
        }
        let after = UsageLedgerCompanion.verificationCounts(for: f.path)
        XCTAssertEqual(after.fingerprints, baseline.fingerprints)
        XCTAssertEqual(after.integrityChecks, 1)
        // #206: compare every day's state, not "no day pending". The fixture
        // ledger is written with the wall clock (its rollup flush sees today's
        // date, so the fixture's own today is a closed day there) while
        // `buildAll` never folds the fixture's today. Whether that one day was
        // built therefore depended on how much the setup's 10 ms flush slices
        // got done on this machine, not on these connections.
        XCTAssertEqual(try dayStates(f), builtBefore, "unchanged connections rebuild and dirty nothing")
    }

    private func dayStates(_ f: F) throws -> [DayState] {
        let s = try f.readOnlyStore(); defer { s.close() }
        return try s.withStatement("SELECT day_key, rev, coalesce(built_rev, -1) FROM usage_day_state ORDER BY day_key") { st -> [DayState] in
            var rows: [DayState] = []
            while try s.stepRow(st) {
                rows.append(DayState(day: s.columnText(st, 0) ?? "", rev: s.columnInt64(st, 1) ?? -2, built: s.columnInt64(st, 2) ?? -2))
            }
            return rows
        }
    }

    private struct DayState: Equatable { let day: String; let rev: Int64; let built: Int64 }

    func testObservedIdentityAndDirtyMarkerCommitAndRollbackTogether() throws {
        let f = try F(seed: 187621, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        let s = try f.writableStore(); defer { s.close() }
        let identity = try Self.identity(f.path)
        try s.execute("BEGIN IMMEDIATE")
        try s.execute("UPDATE usage_fact SET provider='zzzz' WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)")
        let observed = try s.withStatement("SELECT observed,committed FROM c2.companion_identity WHERE id=1") { st -> String? in
            XCTAssertTrue(try s.stepRow(st)); XCTAssertNil(s.columnText(st, 1)); return s.columnText(st, 0)
        }
        XCTAssertEqual(observed, identity)
        try s.execute("ROLLBACK")
        XCTAssertNotNil(try key(f.path), "rolled-back invalidation must not escape")
        try s.execute("UPDATE usage_fact SET provider='zzzz' WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)")
        XCTAssertNil(try key(f.path), "unacknowledged commit is fail closed")
        s.close()
        XCTAssertNotNil(try key(f.path))
        let next = try f.writableStore(); defer { next.close() }
        try next.inTransaction {
            try next.execute("UPDATE usage_fact SET provider='yyyy' WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)")
        }
        try next.withStatement("SELECT observed,committed FROM c2.companion_identity WHERE id=1") { st in
            XCTAssertTrue(try next.stepRow(st))
            XCTAssertNotNil(next.columnText(st, 0))
            XCTAssertEqual(next.columnText(st, 1), try Self.identity(f.path))
            XCTAssertNotEqual(next.columnText(st, 0), next.columnText(st, 1),
                              "the post-commit identity does not exist inside the DML transaction")
        }
    }

    func testMissingTempCoverageCannotBeAcknowledgedAsTracked() throws {
        let f = try F(seed: 187622, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        let s = try f.writableStore()
        try s.execute("DROP TRIGGER publication_revision_usage_fact_update")
        try s.execute("UPDATE usage_fact SET provider='zzzz' WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)")
        s.close()
        XCTAssertNil(try key(f.path))
        try O.buildAll(f)
        try O.reportsEqualOracle(f, context: "missing TEMP coverage")
    }
}
