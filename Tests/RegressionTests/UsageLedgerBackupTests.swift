import Foundation
import SQLite3
import ClaudeVisualizerCore

func runUsageLedgerBackupTests() {
    func check(_ value: Bool, _ message: String) throws {
        if !value { throw NSError(domain: "Backup test: \(message)", code: 1) }
    }
    func sql(_ path: URL, _ query: String) throws -> String {
        var db: OpaquePointer?
        guard sqlite3_open(path.path, &db) == SQLITE_OK else { throw NSError(domain: "open fixture", code: 1) }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
            throw NSError(domain: String(cString: sqlite3_errmsg(db)), code: 2)
        }
        defer { sqlite3_finalize(statement) }
        let status = sqlite3_step(statement)
        guard status == SQLITE_DONE || status == SQLITE_ROW else { throw NSError(domain: String(cString: sqlite3_errmsg(db)), code: 3) }
        return status == SQLITE_ROW ? sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "" : ""
    }
    let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("backup-tests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    do {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let ordering = root.appendingPathComponent("ordering")
        try FileManager.default.createDirectory(at: ordering, withIntermediateDirectories: true)
        _ = try UsageHistoryArchive.backup(at: ordering, now: Date(timeIntervalSince1970: 2_000_000_000))
        let latest = try UsageHistoryArchive.backup(at: ordering, now: Date(timeIntervalSince1970: 1_000_000_000))
        try check(try UsageHistoryArchive.lastBackup(at: ordering)?.path == latest.path, "latest backup follows creation, not filename order")
        let source = root.appendingPathComponent("source")
        let live = root.appendingPathComponent("live")
        let sourceDB = source.appendingPathComponent("usage-ledger.db")
        let liveDB = live.appendingPathComponent("usage-ledger.db")
        let sourceStore = try UsageLedgerStore(path: sourceDB.path)
        let liveStore = try UsageLedgerStore(path: liveDB.path)
        defer { sourceStore.close(); liveStore.close() }
        try sourceStore.registerInstallation(installationID: "source", machineID: "other-mac", createdAtMs: 1)
        try liveStore.registerInstallation(installationID: "local", machineID: "this-mac", createdAtMs: 1)
        try liveStore.registerInstallation(installationID: "source", machineID: "other-mac", createdAtMs: 1)
        _ = try sql(sourceDB, "INSERT INTO ledger_metadata VALUES ('local_installation_id','source')")
        _ = try sql(liveDB, "INSERT INTO ledger_metadata VALUES ('local_installation_id','local')")
        func fact(_ db: URL, _ event: String, _ revision: Int, _ amount: Int, _ observed: Int = 100) throws {
            _ = try sql(db, """
                INSERT INTO usage_fact(installation_id,measurement_source,source_event_id,source_revision,content_digest,
                period_grain,day_key,harness,provider,model,billing_class,quality,total_tokens,source_at_ms,observed_at_ms)
                VALUES('source','probe','\(event)',\(revision),'digest-\(amount)','day','2026-10-01','claudeCode',
                'anthropic','test','meteredAPI','exactSourceRecorded',\(amount),100,\(observed))
                """)
        }
        try fact(sourceDB, "new", 1, 10)
        try fact(sourceDB, "existing", 1, 20)
        try fact(liveDB, "existing", 2, 30)
        _ = try sql(sourceDB, "INSERT INTO usage_money SELECT fact_id,'actualAPI',123 FROM usage_fact")
        _ = try sql(liveDB, "INSERT INTO usage_money SELECT fact_id,'actualAPI',456 FROM usage_fact")
        _ = try sql(sourceDB, "INSERT INTO usage_hour_key VALUES(1,'source','probe','claudeCode','anthropic','test','meteredAPI')")
        _ = try sql(sourceDB, "INSERT INTO usage_hour(hour,key_id,total_tokens) VALUES(500,1,10)")
        _ = try sql(liveDB, "INSERT INTO usage_hour_key VALUES(1,'local','probe','claudeCode','anthropic','test','meteredAPI')")
        _ = try sql(liveDB, "INSERT INTO usage_hour(hour,key_id,total_tokens) VALUES(500,1,99)")
        _ = try sql(sourceDB, "INSERT INTO coverage_event VALUES(1,'source','probe','adapter','cursor','unattributed_crossed_day','2026-10-01',10,100,'coverage')")
        _ = try sql(sourceDB, "INSERT INTO subscription_fee VALUES('source','anthropic','month','2026-10',100,'test',100)")
        // Keep writer connections open: Download must capture committed WAL pages.
        let backup = root.appendingPathComponent("portable.visualizerbackup")
        try UsageLedgerBackup.download(from: source, to: backup, machineLabel: "Other Mac")
        try check(try sql(backup, "SELECT count(*) FROM usage_fact") == "2", "WAL snapshot includes both facts")
        try check(try sql(backup, "PRAGMA journal_mode") == "delete", "portable file needs no WAL")
        try check(try sql(backup, "SELECT value FROM ledger_metadata WHERE key='backup.machine'") == "Other Mac", "machine label")
        try check(try UsageLedgerBackup.importBackup(backup, into: live) == 1, "merge adds one, keeps newer")
        try check(try sql(liveDB, "SELECT sum(total_tokens) FROM usage_fact") == "40", "preserves newer tokens")
        try check(try sql(liveDB, "SELECT sum(amount_micro_usd) FROM usage_money") == "579", "money uses remapped fact IDs")
        try check(try sql(liveDB, "SELECT value FROM ledger_metadata WHERE key='local_installation_id'") == "local", "local identity preserved")
        try check(try sql(liveDB, "SELECT value FROM ledger_metadata WHERE key='machine_import.label.source'") == "Other Mac", "imported machine label")
        try check(try UsageHistoryArchive.backupCount(at: live) == 1, "automatic undo backup")
        try check(try UsageHistoryArchive.restoreLast(at: live), "restore import")
        try check(try sql(liveDB, "SELECT sum(total_tokens) FROM usage_fact") == "30", "undo restores pre-import ledger")
        // Restore itself saves the state being replaced, even within one second.
        try check(try UsageHistoryArchive.restoreLast(at: live), "undo the restore")
        try check(try sql(liveDB, "SELECT sum(total_tokens) FROM usage_fact") == "40", "rapid restore selects newest actual backup")
        try check(try UsageLedgerBackup.importBackup(backup, into: live) == 0, "re-import idempotency")
        try check(try sql(liveDB, "SELECT count(*) FROM usage_fact") == "2", "no duplicates")
        try check(try sql(liveDB, "SELECT sum(total_tokens) FROM usage_hour") == "109", "hour keys remapped and no duplicate hours")
        try check(try sql(liveDB, "SELECT count(*) FROM coverage_event") == "1", "coverage imported once")
        try check(try sql(liveDB, "SELECT count(*) FROM subscription_fee") == "1", "fees imported once")
        _ = try sql(sourceDB, "UPDATE usage_fact SET source_revision=3,observed_at_ms=101,total_tokens=50 WHERE source_event_id='existing'")
        let newer = root.appendingPathComponent("newer.visualizerbackup")
        try UsageLedgerBackup.download(from: source, to: newer, machineLabel: "Other Mac")
        try check(try UsageLedgerBackup.importBackup(newer, into: live) == 1, "newer revision advances existing fact")
        try check(try sql(liveDB, "SELECT sum(total_tokens) FROM usage_fact") == "60", "advanced tokens")
        try check(try UsageLedgerBackup.importBackup(backup, into: live) == 0, "old backup cannot roll back data")

        let before = try sql(liveDB, "SELECT group_concat(content_digest) FROM usage_fact")
        let backupCount = try UsageHistoryArchive.backupCount(at: live)
        func rejected(_ url: URL, _ label: String) throws {
            var reason: String?
            do { _ = try UsageLedgerBackup.importBackup(url, into: live) }
            catch { reason = error.localizedDescription }
            try check(reason != nil && !(reason?.isEmpty ?? true), "\(label) rejected with reason")
            try check(try sql(liveDB, "SELECT group_concat(content_digest) FROM usage_fact") == before, "\(label) leaves live facts untouched")
            try check(try UsageHistoryArchive.backupCount(at: live) == backupCount, "\(label) rejected before backup/live write")
        }
        let badVersion = root.appendingPathComponent("future.db")
        try FileManager.default.copyItem(at: backup, to: badVersion)
        _ = try sql(badVersion, "PRAGMA user_version=999")
        try rejected(badVersion, "unsupported schema")
        let wrongSchema = root.appendingPathComponent("foreign.db")
        try FileManager.default.copyItem(at: backup, to: wrongSchema)
        _ = try sql(wrongSchema, "CREATE VIEW unexpected AS SELECT * FROM usage_fact")
        try rejected(wrongSchema, "foreign schema")
        let noMarker = root.appendingPathComponent("unmarked.db")
        try FileManager.default.copyItem(at: backup, to: noMarker)
        _ = try sql(noMarker, "DELETE FROM ledger_metadata WHERE key='backup.format'")
        try rejected(noMarker, "unmarked SQLite")
        let corrupt = root.appendingPathComponent("corrupt.db")
        try Data("not a database".utf8).write(to: corrupt)
        try rejected(corrupt, "corrupt file")
        let link = root.appendingPathComponent("link.db")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: backup)
        try rejected(link, "symlink")
        let folderLink = root.appendingPathComponent("linked-folder")
        try FileManager.default.createSymbolicLink(at: folderLink, withDestinationURL: source)
        try rejected(folderLink.appendingPathComponent("usage-ledger.db"), "parent symlink")
        let huge = root.appendingPathComponent("huge.db")
        FileManager.default.createFile(atPath: huge.path, contents: nil)
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: UInt64(UsageLedgerBackup.maximumBytes + 1))
        try handle.close()
        try rejected(huge, "oversize sparse file")
        try rejected(source, "directory")
        let empty = root.appendingPathComponent("empty.db")
        try Data().write(to: empty)
        try rejected(empty, "empty file")
        let brokenReferences = root.appendingPathComponent("broken-references.db")
        try FileManager.default.copyItem(at: backup, to: brokenReferences)
        _ = try sql(brokenReferences, "UPDATE usage_fact SET installation_id='missing'")
        try rejected(brokenReferences, "foreign key corruption")
        let brokenPages = root.appendingPathComponent("broken-pages.db")
        try FileManager.default.copyItem(at: backup, to: brokenPages)
        let damaged = try FileHandle(forWritingTo: brokenPages)
        try damaged.truncate(atOffset: 8192)
        try damaged.close()
        try rejected(brokenPages, "truncated SQLite pages")
        var exportRejected = false
        do { try UsageLedgerBackup.download(from: source, to: link, machineLabel: "Other Mac") }
        catch { exportRejected = true }
        try check(exportRejected, "export cannot follow destination symlink")
        exportRejected = false
        do { try UsageLedgerBackup.download(from: source, to: sourceDB, machineLabel: "Other Mac") }
        catch { exportRejected = true }
        try check(exportRejected, "export cannot replace live ledger")

        // Force a failure after fact insertion to prove that all tables roll back.
        try fact(sourceDB, "atomic", 1, 70)
        _ = try sql(sourceDB, "INSERT INTO usage_money SELECT fact_id,'actualAPI',123 FROM usage_fact WHERE source_event_id='atomic'")
        let atomic = root.appendingPathComponent("atomic.visualizerbackup")
        try UsageLedgerBackup.download(from: source, to: atomic, machineLabel: "Other Mac")
        _ = try sql(liveDB, "CREATE TRIGGER fail_import BEFORE INSERT ON usage_money BEGIN SELECT RAISE(ABORT,'test failure'); END")
        var mergeFailed = false
        do { _ = try UsageLedgerBackup.importBackup(atomic, into: live) }
        catch { mergeFailed = true }
        _ = try sql(liveDB, "DROP TRIGGER fail_import")
        try check(mergeFailed, "injected merge failure")
        try check(try sql(liveDB, "SELECT count(*) FROM usage_fact") == "2", "transaction rollback removes partial fact insert")
        try check(try sql(liveDB, "SELECT sum(total_tokens) FROM usage_fact") == "60", "transaction rollback preserves original facts")
        print("Usage backup checks passed: WAL export, metadata, merge, money/hour remap, newer wins, undo, idempotency, coverage, fees, atomic rollback; schema, marker, corrupt, symlink, parent symlink, size, directory and empty rejection")
    } catch {
        fputs("FAIL: usage backup: \(error)\n", stderr)
        exit(1)
    }
}
