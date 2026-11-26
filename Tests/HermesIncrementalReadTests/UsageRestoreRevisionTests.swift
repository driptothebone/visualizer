import Foundation
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore

final class UsageRestoreRevisionTests: XCTestCase {
    typealias F = UsageLiftFoldFixture
    typealias O = UsageRollupOracleTests

    func testRepeatedOldWriterArchiveRestoresInvalidatePublicationAndPeriodKeys() throws {
        let f = try F(seed: 18740, dayCount: 12, bigDayFacts: 4)
        defer { f.remove() }
        let ledger = URL(fileURLWithPath: f.path)
        let root = ledger.deletingLastPathComponent()
        func keys() throws -> (String?, String?) {
            try O.within(f) {
                let s = try f.readOnlyStore(); defer { s.close() }
                return (try s.publicationContentRevision(),
                        try s.completedPeriodKey(period: .day(f.bigDay), measurementSources: F.sources, notes: { [] }))
            }
        }
        let initial = try keys()
        XCTAssertNotNil(initial.0); XCTAssertNotNil(initial.1)
        var seen = Set([try XCTUnwrap(initial.0)])
        for _ in 0..<3 {
            let archive = try UsageHistoryArchive.backup(at: root)
            let saved = archive.appendingPathComponent("usage-ledger.db")
            // Model the released old writer: SQLite backup preserves unknown
            // tables/triggers, unlike today's export-time stripping. The exact
            // released-binary round trip is also exercised by the reviewer probe.
            try FileManager.default.removeItem(at: saved)
            try SQLiteSnapshot.copy(from: ledger, to: saved)
            let prior = try keys()
            XCTAssertTrue(try UsageHistoryArchive.restoreLast(at: root))
            let stripped = try keys()
            XCTAssertNil(stripped.0); XCTAssertNil(stripped.1)
            do { let s = try f.writableStore(); s.close() }
            let next = try keys()
            XCTAssertTrue(seen.insert(try XCTUnwrap(next.0)).inserted)
            XCTAssertNotNil(next.1)
            XCTAssertNotEqual(prior.1, next.1, "scope counters can repeat, incarnation cannot")
            let savedReader = try UsageLedgerStore.openReadOnly(path: saved.path)
            defer { savedReader.close() }
            XCTAssertNil(try savedReader.publicationContentRevision(), "archives never carry the companion incarnation")
        }
    }

    func testPreLedgerArchiveStillInvalidatesRetainedLedgerAdmission() throws {
        let f = try F(seed: 18743, dayCount: 12, bigDayFacts: 4)
        defer { f.remove() }
        let root = URL(fileURLWithPath: f.path).deletingLastPathComponent()
        let archive = try UsageHistoryArchive.backup(at: root)
        try FileManager.default.removeItem(at: archive.appendingPathComponent("usage-ledger.db"))
        XCTAssertTrue(try UsageHistoryArchive.restoreLast(at: root))
        let s = try f.readOnlyStore(); defer { s.close() }
        XCTAssertNil(try s.publicationContentRevision())
        XCTAssertNil(try s.completedPeriodKey(period: .day(f.bigDay), measurementSources: F.sources, notes: { [] }))
    }

    func testSchemaMigrationRotatesEvenAnOtherwiseCoveredIncarnation() throws {
        let f = try F(seed: 18741, dayCount: 12, bigDayFacts: 4)
        defer { f.remove() }
        let old: String
        do {
            let s = try f.writableStore(); defer { s.close() }
            old = try XCTUnwrap(s.publicationContentRevision())
            // Schema 7 only adds its idempotent attribution marker. Replaying
            // it must rotate identity even if table/trigger SQL is unchanged.
            try s.execute("PRAGMA user_version=6")
        }
        let s = try f.writableStore(); defer { s.close() }
        XCTAssertNotEqual(try s.publicationContentRevision()?.split(separator: ":").dropLast(), old.split(separator: ":").dropLast())
    }

    func testReplacedDatabaseAcrossLaunchGetsNewGeneration() throws {
        if let path = ProcessInfo.processInfo.environment["RESTORE_REVISION_CHILD"] {
            // A copied inode is unknown. Tracked writes intentionally retired
            // the old content digest; fail closed, then reinitialize disposable C2.
            do {
                let reader = try UsageLedgerStore.openReadOnly(path: path); defer { reader.close() }
                XCTAssertNil(try reader.publicationContentRevision())
            }
            do { let writer = try UsageLedgerStore(path: path); writer.close() }
            let s = try UsageLedgerStore.openReadOnly(path: path); defer { s.close() }
            let key = try XCTUnwrap(s.publicationContentRevision())
            try Data(key.utf8).write(to: URL(fileURLWithPath: path + ".key"))
            return
        }
        let f = try F(seed: 18742, dayCount: 12, bigDayFacts: 4)
        defer { f.remove() }
        let before: String
        do {
            let s = try f.readOnlyStore(); defer { s.close() }
            before = try XCTUnwrap(s.publicationContentRevision())
        }
        let ledger = URL(fileURLWithPath: f.path)
        let replacement = ledger.deletingLastPathComponent().appendingPathComponent("replacement.db")
        try SQLiteSnapshot.copy(from: ledger, to: replacement)
        try FileManager.default.removeItem(at: ledger)
        try FileManager.default.moveItem(at: replacement, to: ledger)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        #if os(macOS)
        child.arguments = ["-XCTest", "HermesIncrementalReadTests.UsageRestoreRevisionTests/testReplacedDatabaseAcrossLaunchGetsNewGeneration", Bundle(for: Self.self).bundleURL.path]
        #else
        child.arguments = ["HermesIncrementalReadTests.UsageRestoreRevisionTests/testReplacedDatabaseAcrossLaunchGetsNewGeneration"]
        #endif
        var environment = ProcessInfo.processInfo.environment
        environment["RESTORE_REVISION_CHILD"] = f.path
        child.environment = environment
        child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
        try child.run(); child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        let after = try String(contentsOfFile: f.path + ".key", encoding: .utf8)
        XCTAssertNotEqual(before, after, "an identical/replaced file cannot repeat a previous launch's gate key")
        XCTAssertNotEqual(before.split(separator: ":").dropFirst(), after.split(separator: ":").dropFirst(),
                          "unknown copied identity rebuilds C2 rather than reusing a retired digest")
    }
}
