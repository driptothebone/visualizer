import Foundation
import SQLite3
import XCTest
@testable import ClaudeVisualizerCore

/// #12, review 1: a backup saved with **Download backup** by the previous
/// release (ledger schema v7) must still import once this build's ledger is
/// v8. `Fixtures/usage-backup/v7-release.visualizerbackup` was written by the
/// v1.5.38 release's OWN Download code from synthetic usage
/// (`make-v7-release-backup.sh` + `v7-release-writer.swift`). It is not a v8
/// file with its version number changed.
///
/// A v7 file is checked strictly as v7 (reference schema and metadata), then
/// only the private copy is upgraded and checked again as v8 before the
/// unchanged merge runs. Anything else stays refused.
final class UsageBackupV7ImportTests: XCTestCase {
    private typealias SQLiteFile = LedgerSchemaV8Tests.SQLiteFile
    private var root: URL!

    /// The installation and label the fixture's writer used.
    private let fixtureInstallation = "fx7"

    override func setUpWithError() throws {
        // The physical temp path: the backup code refuses link ancestors
        // (macOS's temp folder sits behind one).
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        guard let physical = realpath(base, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(physical) }
        root = URL(fileURLWithPath: String(cString: physical))
            .appendingPathComponent("backup-v7-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/usage-backup/v7-release.visualizerbackup")

    /// A copy of the release-written fixture, optionally edited with raw
    /// SQLite (a tampered file a user could be handed).
    private func fixtureCopy(_ name: String, edit: ((SQLiteFile) throws -> Void)? = nil) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(contentsOf: Self.fixture).write(to: url)
        if let edit {
            let db = try SQLiteFile(url.path)
            try edit(db)
            db.close()
        }
        return url
    }

    private func scalar(_ url: URL, _ sql: String) -> String? { LedgerSchemaV8Tests.scalar(url.path, sql) }

    /// Runs `body` with a fresh app-data folder holding this build's (v8)
    /// ledger, in the fixture's accounting zone, with its own local
    /// installation.
    private func withTarget(_ body: (URL) throws -> Void) throws {
        let probe = try fixtureCopy("zone-probe.visualizerbackup")
        let zoneID = try XCTUnwrap(scalar(probe, "SELECT value FROM ledger_metadata WHERE key='accounting_zone'"))
        let zone = try XCTUnwrap(TimeZone(identifier: zoneID))
        try AccountingCalendar.$isolatedConfiguration.withValue(.init(machineZone: zone)) {
            let folder = root.appendingPathComponent("app-data-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let store = try UsageLedgerStore(path: folder.appendingPathComponent("usage-ledger.db").path)
            try store.registerInstallation(installationID: "local", machineID: "fixture-machine", createdAtMs: 0)
            try store.writeMetadata(key: UsageLedgerStore.localInstallationKey, value: "local")
            store.close()
            try body(folder)
        }
    }

    private func ledger(_ folder: URL) -> URL { folder.appendingPathComponent("usage-ledger.db") }

    // MARK: - Tests

    /// The fixture is what the previous release wrote: schema 7 everywhere,
    /// and its fact table still has the v7 tool list (no `antigravity`).
    func testTheFixtureIsAV7BackupFromTheReleaseWriter() throws {
        let probe = try fixtureCopy("probe.visualizerbackup")
        XCTAssertEqual(scalar(probe, "PRAGMA user_version"), "7")
        XCTAssertEqual(scalar(probe, "PRAGMA journal_mode"), "delete")
        XCTAssertEqual(scalar(probe, "SELECT value FROM ledger_metadata WHERE key='schema_version'"), "7")
        XCTAssertEqual(scalar(probe, "SELECT value FROM ledger_metadata WHERE key='backup.schema'"), "7")
        XCTAssertEqual(scalar(probe, "SELECT value FROM ledger_metadata WHERE key='backup.format'"),
                       "visualizer.usage-ledger.backup.v1")
        let table = try XCTUnwrap(scalar(probe, "SELECT sql FROM sqlite_master WHERE type='table' AND name='usage_fact'"))
        XCTAssertFalse(table.contains("antigravity"), table)
        XCTAssertEqual(scalar(probe, "SELECT count(*) FROM usage_fact"), "5")
    }

    /// Review 1, finding 1: the untouched v7 backup imports into the v8
    /// ledger with every fact, money row and hour, under the label it was
    /// saved with. The selected file is never changed; a second import adds
    /// nothing. Fails on b3ea0f4, which refuses every version but 8.
    func testABackupSavedByThePreviousReleaseImportsIntoTheV8Ledger() throws {
        let backup = try fixtureCopy("saved-by-v7.visualizerbackup")
        let original = try Data(contentsOf: backup)
        try withTarget { folder in
            XCTAssertEqual(try UsageLedgerBackup.importBackup(backup, into: folder), 5)
            XCTAssertEqual(try Data(contentsOf: backup), original, "the selected file must not change")
            for suffix in ["-journal", "-wal", "-shm"] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path + suffix), suffix)
            }

            let live = ledger(folder)
            XCTAssertEqual(scalar(live, "PRAGMA user_version"), String(UsageLedgerStore.currentSchemaVersion))
            let ours = "installation_id='\(fixtureInstallation)'"
            XCTAssertEqual(scalar(live, """
                SELECT group_concat(source_event_id || ':' || harness || ':' || total_tokens, ',')
                FROM (SELECT * FROM usage_fact WHERE \(ours) ORDER BY source_event_id)
                """),
                "fixture-c1:claudeCode:30000,fixture-h1:hermes:12000,fixture-h2:hermes:900,fixture-o1:opencode:4400,fixture-x1:codexCLI:7000")
            XCTAssertEqual(scalar(live, """
                SELECT count(*) || '|' || sum(m.amount_micro_usd) FROM usage_money m
                JOIN usage_fact f ON f.fact_id=m.fact_id WHERE f.\(ours)
                """), "6|3741000")
            XCTAssertEqual(scalar(live, """
                SELECT count(*) FROM usage_hour h JOIN usage_hour_key k ON k.key_id=h.key_id WHERE k.\(ours)
                """), "5")
            XCTAssertEqual(scalar(live, "SELECT value FROM ledger_metadata WHERE key='machine_import.label.\(fixtureInstallation)'"),
                           "Fixture v7 machine")
            XCTAssertEqual(scalar(live, "PRAGMA integrity_check"), "ok")

            // The upgraded ledger still opens with this build, and the same
            // file imported again adds nothing.
            let reopened = try UsageLedgerStore(path: live.path); reopened.close()
            XCTAssertEqual(try UsageLedgerBackup.importBackup(backup, into: folder), 0)
            XCTAssertEqual(scalar(live, "SELECT count(*) FROM usage_fact WHERE \(ours)"), "5")
        }
    }

    func testWALBackupsAreRefusedBeforeUpgradeOrMerge() throws {
        let previous = try fixtureCopy("previous.visualizerbackup")
        let current = root.appendingPathComponent("current.visualizerbackup")
        try withTarget { source in
            XCTAssertEqual(try UsageLedgerBackup.importBackup(previous, into: source), 5)
            try UsageLedgerBackup.download(from: source, to: current, machineLabel: "Fixture")
        }

        for backup in [previous, current] {
            let name = backup.lastPathComponent
            let copy = root.appendingPathComponent("copy-" + name)
            try FileManager.default.copyItem(at: backup, to: copy)
            let db = try SQLiteFile(copy.path)
            try db.exec("PRAGMA journal_mode=WAL")
            db.close()

            // Supply only the main file, even on systems that retain WAL sidecars.
            let bytes = try Data(contentsOf: copy)
            XCTAssertEqual(Array(bytes[18...19]), [2, 2], name)
            let selected = root.appendingPathComponent("wal-" + name)
            try bytes.write(to: selected)
            try withTarget { folder in
                XCTAssertThrowsError(try UsageLedgerBackup.importBackup(selected, into: folder), name) { error in
                    XCTAssertEqual(error.localizedDescription,
                                   "This file is not a complete backup. Use Download backup in Visualizer first.", name)
                }
                XCTAssertEqual(try Data(contentsOf: selected), bytes, name)
                XCTAssertEqual(scalar(ledger(folder), "SELECT count(*) FROM usage_fact"), "0", name)
                XCTAssertEqual(try UsageLedgerBackup.importBackup(backup, into: folder), 5, name)
            }
        }
    }

    /// The design's refusals: a file that says v7 is checked as v7 BEFORE
    /// any upgrade, so foreign schema, disagreeing metadata or a
    /// broken reference is refused with its own reason and nothing merges.
    /// Versions other than 7 and 8 stay refused as before.
    func testATamperedOrOtherVersionBackupIsRefusedAndNothingIsImported() throws {
        let structure = "does not have a supported Visualizer usage-history structure"
        let notBackup = "This is not a Visualizer backup"
        let cases: [(name: String, reason: String, edit: (SQLiteFile) throws -> Void)] = [
            ("extra trigger", structure, {
                try $0.exec("CREATE TRIGGER fixture_extra AFTER INSERT ON usage_fact BEGIN SELECT 1; END")
            }),
            ("extra view", structure, { try $0.exec("CREATE VIEW fixture_extra AS SELECT 1") }),
            ("extra table", structure, { try $0.exec("CREATE TABLE fixture_extra (x)") }),
            ("v7 number, v8 tool list", structure, { db in
                // The v8 rebuild applied but the numbers left at 7: not what
                // a v7 build wrote.
                let schema = try db.rows(UsageLedgerSchema.schemaObjectsQuery).map {
                    UsageLedgerSchema.SchemaObject(type: $0[0] ?? "", name: $0[1] ?? "", tableName: $0[2] ?? "", sql: $0[3])
                }
                try db.exec("PRAGMA foreign_keys=OFF")
                for statement in try UsageLedgerSchema.factTableRebuildStatements(schema: schema) { try db.exec(statement) }
            }),
            ("metadata says 8", notBackup, {
                try $0.exec("UPDATE ledger_metadata SET value='8' WHERE key='schema_version'")
            }),
            ("backup.schema says 8", notBackup, {
                try $0.exec("UPDATE ledger_metadata SET value='8' WHERE key='backup.schema'")
            }),
            ("not a backup", notBackup, { try $0.exec("DELETE FROM ledger_metadata WHERE key='backup.format'") }),
            ("broken reference", "damaged or incomplete", { db in
                try db.exec("PRAGMA foreign_keys=OFF")
                try db.exec("INSERT INTO usage_money(fact_id, kind, amount_micro_usd) VALUES (999999, 'actualAPI', 1)")
            }),
            ("version 6", "unsupported database version", { try $0.exec("PRAGMA user_version=6") }),
            ("version 9", "unsupported database version", { try $0.exec("PRAGMA user_version=9") }),
        ]
        try withTarget { folder in
            for (index, item) in cases.enumerated() {
                let backup = try fixtureCopy("tampered-\(index).visualizerbackup", edit: item.edit)
                let original = try Data(contentsOf: backup)
                XCTAssertThrowsError(try UsageLedgerBackup.importBackup(backup, into: folder), item.name) { error in
                    XCTAssertTrue(error.localizedDescription.contains(item.reason),
                                  "\(item.name): \(error.localizedDescription)")
                }
                XCTAssertEqual(try Data(contentsOf: backup), original, item.name)
                XCTAssertEqual(scalar(ledger(folder), "SELECT count(*) FROM usage_fact"), "0", item.name)
                XCTAssertEqual(scalar(ledger(folder), "PRAGMA user_version"),
                               String(UsageLedgerStore.currentSchemaVersion), item.name)
            }
        }
    }

    /// The accepted older version is the one right before the current
    /// schema. A later bump fails here, so it has to decide (and test) how
    /// its own previous release's backups import.
    func testThePreviousReleaseVersionIsTheOneBeforeTheCurrentSchema() {
        XCTAssertEqual(UsageLedgerBackup.previousReleaseSchemaVersion, UsageLedgerSchema.version - 1)
        XCTAssertEqual(UsageLedgerStore.currentSchemaVersion, UsageLedgerSchema.version)
    }
}
