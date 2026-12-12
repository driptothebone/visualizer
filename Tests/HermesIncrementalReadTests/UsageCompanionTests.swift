import Foundation
import SQLite3
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore

final class UsageCompanionTests: XCTestCase {
    typealias F = UsageLiftFoldFixture
    typealias O = UsageRollupOracleTests

    private func untracked(_ path: String, _ sql: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func key(_ f: F) throws -> String? {
        let s = try f.readOnlyStore(); defer { s.close() }
        return try s.publicationContentRevision()
    }

    func testMainSchemaIsExactlyTheReleasedSchemaAndTempTriggersAreNotPortable() throws {
        let f = try F(seed: 18750, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        let s = try f.writableStore(); defer { s.close() }
        let actual = try s.withStatement("SELECT sql FROM main.sqlite_master WHERE sql IS NOT NULL ORDER BY type,name") { st -> Set<String> in
            var result: Set<String> = []
            while try s.stepRow(st) { result.insert(s.columnText(st, 0)!) }; return result
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK); defer { sqlite3_close(db) }
        // v8 (#12) rebuilds usage_fact from the schema it finds: replay the
        // steps as the store applies them.
        try UsageLedgerSchema.replaySchema(execute: { sql in
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
        }, schemaObjects: {
            var rows: [UsageLedgerSchema.SchemaObject] = []
            var query: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, UsageLedgerSchema.schemaObjectsQuery, -1, &query, nil), SQLITE_OK)
            defer { sqlite3_finalize(query) }
            func text(_ column: Int32) -> String? { sqlite3_column_text(query, column).map { String(cString: $0) } }
            while sqlite3_step(query) == SQLITE_ROW {
                rows.append(.init(type: text(0) ?? "", name: text(1) ?? "", tableName: text(2) ?? "", sql: text(3)))
            }
            return rows
        })
        for sql in UsageLedgerHourly.createStatements {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        var st: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL", -1, &st, nil), SQLITE_OK)
        defer { sqlite3_finalize(st) }
        var expected: Set<String> = []
        while sqlite3_step(st) == SQLITE_ROW { expected.insert(String(cString: sqlite3_column_text(st, 0))) }
        XCTAssertEqual(actual, expected)
        XCTAssertEqual(try s.schemaVersion(), 8)
        let companion = UsageLedgerCompanion.url(for: URL(fileURLWithPath: f.path))
        XCTAssertEqual(UsageLedgerStore.posixMode(companion.path), 0o600)
        XCTAssertNotNil(try s.publicationContentRevision())
    }

    func testRollbackWriterEqualTotalEditFailsClosedThenReupgradeEqualsFullRecompute() throws {
        let f = try F(seed: 18751, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        try O.buildAll(f)
        let before = try XCTUnwrap(key(f))
        // Same row count, total, max revision and timestamps. Only the exact
        // typed stream can detect this permutation of the input values.
        try untracked(f.path, "UPDATE usage_fact SET provider=CASE provider WHEN 'xai' THEN 'openai' ELSE 'xai' END WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)")
        XCTAssertNil(try key(f))
        try O.within(f, budget: .standard) {
            let writer = try f.writableStore(); defer { writer.close() }
            _ = try writer.maintainRollups(now: F.now)
        }
        XCTAssertNotEqual(try key(f), before)
        try O.reportsEqualOracle(f, context: "first bounded reupgrade cycle after untracked rollback writer")
    }

    func testMissingAndCorruptCompanionsNeverAuthorizeKeysAndRebuild() throws {
        for corrupt in [false, true] {
            let f = try F(seed: corrupt ? 18753 : 18752, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
            try O.buildAll(f)
            let before = try XCTUnwrap(key(f))
            let url = UsageLedgerCompanion.url(for: URL(fileURLWithPath: f.path))
            if corrupt { try Data("not a SQLite file".utf8).write(to: url) }
            else { try FileManager.default.removeItem(at: url) }
            XCTAssertNil(try key(f))
            let writer = try f.writableStore()
            XCTAssertNotEqual(try writer.publicationContentRevision(), before)
            writer.close()
            try O.reportsEqualOracle(f, context: "missing/corrupt companion")
        }
    }

    func testCrashSealAndConcurrentUntrackedWriterFailClosed() throws {
        let f = try F(seed: 18754, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        try O.buildAll(f)
        let s = try f.writableStore()
        try s.execute("UPDATE usage_fact SET input_tokens=coalesce(input_tokens,0)+1 WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)")
        XCTAssertNil(try key(f), "a dirty, unsealed companion is never admitted by another reader")
        s.close()
        XCTAssertNotNil(try key(f))
        let reader = try f.readOnlyStore(); defer { reader.close() }
        try untracked(f.path, "UPDATE usage_fact SET input_tokens=coalesce(input_tokens,0)+1 WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)")
        XCTAssertNil(try reader.publicationContentRevision(), "data_version closes the already-open reader too")
        XCTAssertFalse(reader.rollupsReadable())
        try O.buildAll(f)
        try O.reportsEqualOracle(f, context: "concurrent untracked writer")
    }

    func testEarlierDevelopmentMainObjectsAreRemovedAndCompanionRotates() throws {
        let f = try F(seed: 18756, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        let before = try XCTUnwrap(key(f))
        try untracked(f.path, """
            CREATE TABLE rollup_state(key TEXT PRIMARY KEY,value TEXT);
            CREATE TABLE usage_day_cell(legacy TEXT);
            CREATE TABLE usage_publication_state(id INTEGER PRIMARY KEY,identity TEXT,revision INTEGER);
            CREATE INDEX usage_fact_attribution_session ON usage_fact(installation_id,profile_id,child_session_id);
            CREATE TRIGGER rollup_fact_insert AFTER INSERT ON usage_fact BEGIN SELECT 1; END;
            CREATE TRIGGER publication_revision_usage_fact_insert AFTER INSERT ON usage_fact BEGIN SELECT 1; END;
            """)
        let s = try f.writableStore(); defer { s.close() }
        let count = try s.withStatement("SELECT count(*) FROM main.sqlite_master WHERE name IN ('rollup_state','usage_day_cell','usage_publication_state','usage_fact_attribution_session','rollup_fact_insert','publication_revision_usage_fact_insert')") { st in
            _ = try s.stepRow(st); return s.columnInt64(st, 0)
        }
        XCTAssertEqual(count, 0)
        XCTAssertNotEqual(try s.publicationContentRevision(), before)
    }

    func testValidButWrongCompanionCannotAuthorizeDifferentLedgerContent() throws {
        let a = try F(seed: 18757, dayCount: 12, bigDayFacts: 4); defer { a.remove() }
        let b = try F(seed: 18758, dayCount: 12, bigDayFacts: 4); defer { b.remove() }
        let old = try XCTUnwrap(key(a))
        let target = UsageLedgerCompanion.url(for: URL(fileURLWithPath: a.path))
        try FileManager.default.removeItem(at: target)
        try FileManager.default.copyItem(at: UsageLedgerCompanion.url(for: URL(fileURLWithPath: b.path)), to: target)
        XCTAssertNil(try key(a))
        try O.buildAll(a)
        XCTAssertNotEqual(try key(a), old)
        try O.reportsEqualOracle(a, context: "wrong companion")
    }

    func testCorruptCompanionCannotPreventArchiveRestore() throws {
        let f = try F(seed: 18759, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        _ = try UsageHistoryArchive.backup(at: f.root)
        try Data("corrupt disposable cache".utf8).write(to: UsageLedgerCompanion.url(for: URL(fileURLWithPath: f.path)))
        XCTAssertTrue(try UsageHistoryArchive.restoreLast(at: f.root))
        XCTAssertNil(try key(f))
        let s = try f.writableStore(); defer { s.close() }
        XCTAssertNotNil(try s.publicationContentRevision(), "isolated fresh in-memory companion")
    }

    func testOpenFingerprintDoesNotHoldAWriterReservation() throws {
        let f = try F(seed: 18760, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        final class Probe: @unchecked Sendable { var attempts = 0; var status: Int32 = -1 }
        let probe = Probe(), path = f.root.appendingPathComponent("fingerprint-copy.db").path
        try SQLiteSnapshot.copy(from: URL(fileURLWithPath: f.path), to: URL(fileURLWithPath: path))
        try SQLiteSnapshot.copy(from: UsageLedgerCompanion.url(for: URL(fileURLWithPath: f.path)),
                                to: UsageLedgerCompanion.url(for: URL(fileURLWithPath: path)))
        let cache = UsageLedgerCompanion.url(for: URL(fileURLWithPath: path)).path.replacingOccurrences(of: "'", with: "''")
        try UsageLedgerRollupControl.$phaseTiming.withValue({ label, _ in
            guard label == "open-fingerprint" else { return }
            var db: OpaquePointer?
            guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { return }
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 50)
            probe.attempts += 1
            probe.status = sqlite3_exec(db, "ATTACH DATABASE '\(cache)' AS cache; BEGIN IMMEDIATE; UPDATE cache.companion_seal SET digest=NULL WHERE id=1; COMMIT;", nil, nil, nil)
        }) {
            let writer = try UsageLedgerStore(path: path); writer.close()
        }
        XCTAssertEqual(probe.attempts, 1)
        XCTAssertEqual(probe.status, SQLITE_OK, "fingerprinting holds neither a writer reservation nor a long companion read lock")
    }

    func testActualReleasedDownloaderRoundTripsAfterThisHeadWrites() throws {
        guard let executable = ProcessInfo.processInfo.environment["VZ_RELEASED_DOWNLOADER"] else {
            throw XCTSkip("set VZ_RELEASED_DOWNLOADER to the probe linked against actual f091cb38 Core objects")
        }
        let f = try F(seed: 18755, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        try O.write(f) { try $0.writeMetadata(key: "machine_import.label.round5", value: "Regression") }
        let child = Process(); child.executableURL = URL(fileURLWithPath: executable); child.arguments = [f.root.path]
        let pipe = Pipe(); child.standardOutput = pipe; child.standardError = pipe
        try child.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        XCTAssertTrue(String(decoding: output, as: UTF8.self).contains("old portable download=true import=true added=0"))
        try O.buildAll(f)
        try O.reportsEqualOracle(f, context: "actual released Download/import, reupgrade")
    }
}
