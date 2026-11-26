import Foundation
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
import VisualizerTestSupport

final class UsageContentRevisionTests: XCTestCase {
    typealias F = UsageLiftFoldFixture
    typealias O = UsageRollupOracleTests

    func testEveryPersistentTableHasExactCoverageAndNoOpDoesNotAdvance() throws {
        let f = try F(seed: 18703, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        try O.buildAll(f)
        let s = try f.writableStore(); defer { s.close() }
        let before = try XCTUnwrap(s.publicationContentRevision())
        let expected = try UsageLedgerContentRevision.statements(s)
        XCTAssertTrue(try UsageLedgerContentRevision.installed(s, expected: expected))
        let tables = try s.withStatement("SELECT (SELECT count(*) FROM main.sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%') + (SELECT count(*) FROM c2.sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%')") { statement in
            _ = try s.stepRow(statement); return s.columnInt64(statement, 0)!
        }
        XCTAssertEqual(expected.count, (Int(tables) - 3) * 3 + 3)
        // Existing fact triggers intentionally dirty day/week revisions even
        // for SQL UPDATE x=x; those are real derived-input changes, not idle.
        try s.execute("UPDATE ledger_metadata SET value=value WHERE key='git_only_project_cutoff_v1'")
        try s.execute("INSERT OR IGNORE INTO installation SELECT installation_id,machine_id,created_at_ms+1 FROM installation")
        XCTAssertEqual(try s.publicationContentRevision(), before)
        try s.withStatement("INSERT OR REPLACE INTO ledger_metadata(key,value) VALUES ('session_attribution_stamp.revision-test','1')") { try s.stepToCompletion($0) }
        XCTAssertEqual(try s.publicationContentRevision(), before, "file scheduling stamps are not report inputs")
    }

    func testRawWritesReplacementAttributionRollupsAndRollbackAdvanceAtomically() throws {
        let f = try F(seed: 18704, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        try O.buildAll(f)
        let s = try f.writableStore(); defer { s.close() }
        func changed(_ sql: String) throws {
            let before = try XCTUnwrap(s.publicationContentRevision())
            try s.execute(sql)
            XCTAssertNotEqual(try s.publicationContentRevision(), before)
        }
        try changed("UPDATE usage_fact SET input_tokens=coalesce(input_tokens,0)+1 WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)")
        try changed("INSERT OR REPLACE INTO ledger_metadata(key,value) VALUES ('git_project.revision-test','repository')")
        try changed("UPDATE installation SET machine_id=machine_id || '-changed'")
        try changed("UPDATE usage_day_state SET built_rev=NULL WHERE built_rev IS NOT NULL")
        try changed("INSERT OR REPLACE INTO rollup_state(key,value) VALUES ('revision-test','changed')")
        try changed("DELETE FROM rollup_state WHERE key='revision-test'")
        let before = try s.publicationContentRevision()
        try s.execute("BEGIN IMMEDIATE")
        try changed("DELETE FROM usage_fact WHERE fact_id=(SELECT max(fact_id) FROM usage_fact)")
        try s.execute("ROLLBACK")
        XCTAssertEqual(try s.publicationContentRevision(), before)
        XCTAssertThrowsError(try s.execute("UPDATE usage_publication_state SET revision=0 WHERE id=1"))
        XCTAssertThrowsError(try s.execute("DELETE FROM usage_publication_state"))
        XCTAssertEqual(try s.publicationContentRevision(), before)
    }

    func testMissingOrAlteredCoverageFailsClosedAndRepairChangesIncarnation() throws {
        let f = try F(seed: 18705, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        let s = try f.writableStore(); defer { s.close() }
        let before = try XCTUnwrap(s.publicationContentRevision())
        try s.execute("DROP TRIGGER publication_revision_usage_fact_update")
        XCTAssertNil(try s.publicationContentRevision())
        try s.execute("UPDATE usage_fact SET input_tokens=coalesce(input_tokens,0)+1")
        try s.ensureContentRevision()
        XCTAssertNotEqual(try s.publicationContentRevision(), before)
        try s.execute("CREATE TABLE future_report_input(value TEXT)")
        XCTAssertNil(try s.publicationContentRevision(), "unknown write path cannot silently reuse")
        try s.ensureContentRevision()
        let covered = try s.publicationContentRevision()
        try s.execute("INSERT INTO future_report_input VALUES ('new')")
        XCTAssertNotEqual(try s.publicationContentRevision(), covered)
        try s.execute("DROP TRIGGER publication_revision_usage_fact_update")
        try s.execute("CREATE TRIGGER publication_revision_usage_fact_update AFTER UPDATE ON usage_fact BEGIN SELECT 1; END")
        XCTAssertNil(try s.publicationContentRevision(), "a name alone is not coverage")
    }

    func testOldLedgerHasNoReusableKeyUntilWriterMigrationAndReopenPreservesIt() throws {
        let f = try F(seed: 18706, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        do {
            let s = try f.writableStore(); defer { s.close() }
            let names = try s.withStatement("SELECT name FROM sqlite_temp_master WHERE type='trigger' AND name LIKE 'publication_revision_%'") { statement -> [String] in
                var result: [String] = []
                while try s.stepRow(statement) { result.append(s.columnText(statement, 0)!) }
                return result
            }
            for name in names { try s.execute("DROP TRIGGER \"\(name)\"") }
            try s.execute("DROP TABLE usage_publication_state")
        }
        do { let reader = try f.readOnlyStore(); defer { reader.close() }; XCTAssertNil(try reader.publicationContentRevision()) }
        let migrated: String
        do { let writer = try f.writableStore(); defer { writer.close() }; migrated = try XCTUnwrap(writer.publicationContentRevision()) }
        do { let writer = try f.writableStore(); defer { writer.close() }; XCTAssertEqual(try writer.publicationContentRevision(), migrated) }
    }

    func testArchiveSnapshotCannotRestoreAReusableOldIncarnation() throws {
        let f = try F(seed: 18707, dayCount: 12, bigDayFacts: 4); defer { f.remove() }
        let source = URL(fileURLWithPath: f.path)
        let root = source.deletingLastPathComponent()
        let old: String
        do { let writer = try f.writableStore(); defer { writer.close() }; old = try XCTUnwrap(writer.publicationContentRevision()) }
        let backup = try UsageHistoryArchive.backup(at: root)
        let saved = backup.appendingPathComponent("usage-ledger.db")
        do { let reader = try UsageLedgerStore.openReadOnly(path: saved.path); defer { reader.close() }; XCTAssertNil(try reader.publicationContentRevision()) }
        XCTAssertTrue(try UsageHistoryArchive.restoreLast(at: root))
        do { let reader = try f.readOnlyStore(); defer { reader.close() }; XCTAssertNil(try reader.publicationContentRevision()) }
        do { let writer = try f.writableStore(); defer { writer.close() }; XCTAssertNotEqual(try writer.publicationContentRevision(), old) }
    }

    func testSettingsIdentityUsesActualAssignmentsGroupsArchivesAndPrices() throws {
        let isolated = IsolatedDefaults("content-revision-settings"); defer { isolated.remove() }
        let d = isolated.defaults
        let before = try UsageReportLedgerSource.publicationSettings(defaults: d)
        d.set("profile=project", forKey: UsageProjectAssignments.defaultsKey)
        let assigned = try UsageReportLedgerSource.publicationSettings(defaults: d)
        XCTAssertNotEqual(before, assigned)
        d.set(try JSONEncoder().encode(["group": ["repo-a", "repo-b"]]), forKey: UsageProjectPreferences.groupsKey)
        XCTAssertNotEqual(assigned, try UsageReportLedgerSource.publicationSettings(defaults: d))
        let grouped = try UsageReportLedgerSource.publicationSettings(defaults: d)
        d.set(Data("price bytes".utf8), forKey: SelfHostedModels.defaultsKey)
        let priced = try UsageReportLedgerSource.publicationSettings(defaults: d)
        XCTAssertNotEqual(grouped, priced)
        d.set("archived", forKey: UsageProfileArchive.defaultsKey)
        XCTAssertNotEqual(priced, try UsageReportLedgerSource.publicationSettings(defaults: d))
    }
}
