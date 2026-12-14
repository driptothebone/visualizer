#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import SQLite3

/// Portable, self-contained SQLite snapshots. Import never opens the selected
/// file with SQLite: a bounded no-follow copy is validated in a private folder.
public enum UsageLedgerBackup {
    public static let fileExtension = "visualizerbackup"
    public static let maximumBytes: Int64 = 256 * 1024 * 1024
    private static let marker = "visualizer.usage-ledger.backup.v1"

    public struct Failure: LocalizedError {
        public let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    public static func suggestedFilename(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "Visualizer-usage-\(formatter.string(from: now)).\(fileExtension)"
    }

    public static func download(from root: URL, to destination: URL, machineLabel: String,
                                now: Date = Date()) throws {
        let ledger = root.appendingPathComponent("usage-ledger.db")
        try refuseLinks(ledger)
        try refuseLinks(destination)
        guard !destination.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/") else {
            throw Failure("Save the download outside Visualizer's app-data folder, such as in Downloads.")
        }
        for suffix in ["-wal", "-shm"] { try refuseLinks(URL(fileURLWithPath: ledger.path + suffix)) }
        let temporary = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let snapshot = temporary.appendingPathComponent("snapshot.db")
        try SQLiteSnapshot.copy(from: ledger, to: snapshot)
        try UsageLedgerContentRevision.stripSnapshot(at: snapshot)
        do {
            let db = try Database(snapshot, readOnly: false)
            guard try db.scalar("PRAGMA user_version") == String(UsageLedgerStore.currentSchemaVersion) else {
                throw Failure("This usage history uses an unsupported database version.")
            }
            // #177 C2: the day rollups are derived and rebuilt on any open;
            // a backup carries the facts only, in the reference structure.
            for statement in UsageLedgerRollups.dropStatements { try db.execute(statement) }
            for (key, value) in [
                ("backup.format", marker), ("backup.app", "Visualizer"),
                ("backup.schema", String(UsageLedgerStore.currentSchemaVersion)),
                ("backup.created", ISO8601DateFormatter().string(from: now)),
                ("backup.machine", String(machineLabel.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)))
            ] {
                try db.execute("INSERT OR REPLACE INTO ledger_metadata(key,value) VALUES (?,?)", [key, value])
            }
        }
        // Validate our own output too; a Download must always be importable.
        try validate(snapshot)
        let staged = destination.deletingLastPathComponent().appendingPathComponent(".visualizer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staged) }
        try boundedCopy(snapshot, to: staged)
        try refuseLinks(destination)
        guard rename(staged.path, destination.path) == 0 else {
            throw Failure("Could not save the backup in that folder.")
        }
    }

    /// Returns the number of new or advanced facts. Existing equal/newer facts
    /// win. Revision and observation time must BOTH advance monotonically.
    @discardableResult
    public static func importBackup(_ selected: URL, into root: URL) throws -> Int {
        let temporary = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let snapshot = temporary.appendingPathComponent("incoming.db")
        try boundedCopy(selected, to: snapshot)
        let incomingZone = try validateForImport(snapshot)
        try refuseArchiveLinks(root)
        let ledger = root.appendingPathComponent("usage-ledger.db")
        guard FileManager.default.fileExists(atPath: ledger.path) else {
            throw Failure("Usage history is not ready yet. Let Visualizer finish starting, then try again.")
        }
        let liveZone = try Database(ledger, readOnly: true, immutable: false)
            .scalar("SELECT value FROM ledger_metadata WHERE key=?", [UsageLedgerSchema.accountingZoneKey])
        guard let liveZone, TimeZone(identifier: liveZone) == incomingZone else {
            throw Failure("This backup uses a different accounting time zone; its usage days cannot be merged.")
        }
        // Keep the existing archive/Restore contract, including weekly files.
        _ = try UsageHistoryArchive.backup(at: root)
        let db = try Database(ledger, readOnly: false, maintainWeekly: true)
        try db.execute("PRAGMA foreign_keys=ON")
        try db.execute("ATTACH DATABASE ? AS incoming", [snapshot.absoluteString + "?mode=ro&immutable=1"])
        defer { try? db.execute("DETACH DATABASE incoming") }
        try db.execute("BEGIN IMMEDIATE")
        do {
            let count = try merge(db)
            try db.settleWeekly()
            try db.execute("COMMIT")
            try? UsageHistoryPublication.requestImmediate(fileURL: root.appendingPathComponent(UsageHistoryDocument.fileName))
            return count
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
    }

    private static func merge(_ db: Database) throws -> Int {
        // No imported schema, SQL, cursors, local identity or ingestion receipts
        // are executed/copied. Only these known data tables enter the live DB.
        for table in ["installation", "pricing_snapshot_header", "pricing_snapshot"] {
            try db.execute("INSERT OR IGNORE INTO main.\(table) SELECT * FROM incoming.\(table)")
        }
        let identity = "d.installation_id=s.installation_id AND d.measurement_source=s.measurement_source AND d.source_event_id=s.source_event_id AND d.period_grain=s.period_grain"
        try db.execute("""
            CREATE TEMP TABLE accepted_facts AS SELECT s.fact_id FROM incoming.usage_fact s
            LEFT JOIN main.usage_fact d ON \(identity)
            WHERE d.fact_id IS NULL OR (s.source_revision>d.source_revision AND s.observed_at_ms>=d.observed_at_ms)
            """)
        let count = Int(try db.scalar("SELECT count(*) FROM accepted_facts") ?? "0") ?? 0
        try db.execute("""
            DELETE FROM main.usage_money WHERE fact_id IN (
                SELECT d.fact_id FROM main.usage_fact d JOIN incoming.usage_fact s ON \(identity)
                JOIN accepted_facts a ON a.fact_id=s.fact_id)
            """)
        let columns = try db.columns("usage_fact").filter { $0 != "fact_id" }
        let fields = columns.joined(separator: ",")
        let updates = columns.map { "\($0)=excluded.\($0)" }.joined(separator: ",")
        try db.execute("""
            INSERT INTO main.usage_fact (\(fields)) SELECT \(columns.map { "s.\($0)" }.joined(separator: ","))
            FROM incoming.usage_fact s JOIN accepted_facts a ON a.fact_id=s.fact_id WHERE true
            ON CONFLICT(installation_id,measurement_source,source_event_id,period_grain) DO UPDATE SET \(updates)
            """)
        try db.execute("""
            INSERT INTO main.usage_money(fact_id,kind,amount_micro_usd)
            SELECT d.fact_id,m.kind,m.amount_micro_usd FROM incoming.usage_money m
            JOIN incoming.usage_fact s ON s.fact_id=m.fact_id JOIN accepted_facts a ON a.fact_id=s.fact_id
            JOIN main.usage_fact d ON \(identity)
            """)
        let coverage = try db.columns("coverage_event").filter { $0 != "coverage_id" }.joined(separator: ",")
        try db.execute("INSERT OR IGNORE INTO main.coverage_event (\(coverage)) SELECT \(coverage) FROM incoming.coverage_event")
        try db.execute("""
            INSERT INTO main.subscription_fee SELECT * FROM incoming.subscription_fee WHERE true
            ON CONFLICT(installation_id,provider,billing_period_kind,billing_period_key,provenance)
            DO UPDATE SET amount_micro_usd=excluded.amount_micro_usd, recorded_at_ms=excluded.recorded_at_ms
            WHERE excluded.recorded_at_ms>subscription_fee.recorded_at_ms
            """)
        let keys = try db.columns("usage_hour_key").filter { $0 != "key_id" }
        let keyFields = keys.joined(separator: ",")
        try db.execute("INSERT OR IGNORE INTO main.usage_hour_key (\(keyFields)) SELECT \(keyFields) FROM incoming.usage_hour_key")
        let hourFields = try db.columns("usage_hour").filter { $0 != "key_id" }
        // Hour aggregates have no revision stamp. Preserve an existing hour;
        // adding snapshots or replacing one could double count or regress it.
        try db.execute("""
            INSERT OR IGNORE INTO main.usage_hour (key_id,\(hourFields.joined(separator: ",")))
            SELECT d.key_id,\(hourFields.map { "h.\($0)" }.joined(separator: ",")) FROM incoming.usage_hour h
            JOIN incoming.usage_hour_key s ON s.key_id=h.key_id JOIN main.usage_hour_key d
            ON \(keys.map { "d.\($0)=s.\($0)" }.joined(separator: " AND "))
            """)
        try db.execute("""
            INSERT OR IGNORE INTO main.ledger_metadata SELECT key,value FROM incoming.ledger_metadata
            WHERE key LIKE 'machine_import.label.%' OR key='usage_hour_started_at_ms'
            """)
        try db.execute("""
            INSERT OR IGNORE INTO main.ledger_metadata(key,value)
            SELECT 'machine_import.label.' || value,
                (SELECT value FROM incoming.ledger_metadata WHERE key='backup.machine')
            FROM incoming.ledger_metadata WHERE key='local_installation_id'
            AND value != COALESCE((SELECT value FROM main.ledger_metadata WHERE key='local_installation_id'),'')
            """)
        guard try db.rows("PRAGMA main.foreign_key_check").isEmpty else {
            throw Failure("The backup has usage records with missing references. Nothing was imported.")
        }
        return count
    }

    /// The schema of the previous release's backups (v1.5.38 and every v7
    /// build), which Restore still accepts (#12). Pinned by a test to the
    /// version before `UsageLedgerSchema.version`: the next bump must decide
    /// how its own previous-release backups import.
    static let previousReleaseSchemaVersion = 7

    /// Restore's check. A current backup is validated as before. A previous
    /// release's backup is first validated STRICTLY as that release wrote
    /// it (its own reference schema and metadata, both at v7), then only the
    /// private copy is upgraded with the same steps the store runs, and the
    /// upgraded copy must pass the full current check before anything merges.
    /// Every other version is refused.
    private static func validateForImport(_ url: URL) throws -> TimeZone {
        let previous = previousReleaseSchemaVersion
        if try Database(url, readOnly: true).scalar("PRAGMA user_version") == String(previous) {
            try validate(url, schemaVersion: previous)
            try upgradePrivateCopy(url, from: previous)
        }
        return try validate(url, schemaVersion: UsageLedgerStore.currentSchemaVersion)
    }

    /// Upgrades the validated PRIVATE copy (`incoming.db` in the 0700 temp
    /// folder; never the selected file) from `from` to the current schema.
    /// Same rules as the store's own steps: the v8 `usage_fact` rebuild runs
    /// with `foreign_keys` off, in one transaction, and must keep every fact
    /// and money row, every reference and the integrity check. Any failure
    /// rolls the copy back and refuses the backup; nothing is merged.
    private static func upgradePrivateCopy(_ url: URL, from version: Int) throws {
        let db = try Database(url, readOnly: false, immutable: false)
        try db.execute("PRAGMA foreign_keys=OFF")
        guard try db.scalar("PRAGMA foreign_keys") == "0" else {
            throw Failure("This backup from an earlier Visualizer could not be prepared for import. Nothing was imported.")
        }
        let counts = "SELECT (SELECT count(*) FROM usage_fact) || '|' || (SELECT count(*) FROM usage_money)"
        try db.execute("BEGIN IMMEDIATE")
        do {
            let before = try db.scalar(counts)
            for migration in UsageLedgerSchema.migrations where migration.version > version {
                for statement in migration.statements { try db.execute(statement) }
                if migration.rebuildsFactTable {
                    let schema = try db.rows(UsageLedgerSchema.schemaObjectsQuery).map {
                        UsageLedgerSchema.SchemaObject(type: $0[0], name: $0[1], tableName: $0[2], sql: $0[3].isEmpty ? nil : $0[3])
                    }
                    for statement in try UsageLedgerSchema.factTableRebuildStatements(schema: schema) {
                        try db.execute(statement)
                    }
                }
                for entry in migration.mirroredMetadata {
                    try db.execute("INSERT OR REPLACE INTO ledger_metadata(key,value) VALUES (?,?)", [entry.key, entry.value])
                }
                try db.execute("PRAGMA user_version=\(migration.version)")
            }
            let current = String(UsageLedgerStore.currentSchemaVersion)
            try db.execute("INSERT OR REPLACE INTO ledger_metadata(key,value) VALUES ('backup.schema',?)", [current])
            guard try db.scalar(counts) == before, try db.rows("PRAGMA foreign_key_check").isEmpty,
                  try db.rows("PRAGMA integrity_check") == [["ok"]] else {
                throw Failure("This backup from an earlier Visualizer could not be prepared for import. Nothing was imported.")
            }
            try db.execute("COMMIT")
        } catch {
            try? db.execute("ROLLBACK")
            if error is Failure { throw error }
            throw Failure("This backup from an earlier Visualizer could not be prepared for import. Nothing was imported.")
        }
    }

    @discardableResult
    private static func validate(_ url: URL) throws -> TimeZone {
        try validate(url, schemaVersion: UsageLedgerStore.currentSchemaVersion)
    }

    // An immutable connection can report journal_mode=delete even for a WAL file.
    // Require rollback mode (1) in both SQLite header versions on the private copy.
    private static func hasRollbackJournalHeader(_ url: URL) -> Bool {
        let file = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard file >= 0 else { return false }
        defer { Darwin.close(file) }
        var versions = [UInt8](repeating: 0, count: 2)
        return pread(file, &versions, 2, 18) == 2 && versions == [1, 1]
    }

    /// Checks a backup written at `schemaVersion` against THAT version's
    /// reference schema and metadata. Download only ever checks the current
    /// version; Restore also checks the previous release's (`validateForImport`).
    @discardableResult
    private static func validate(_ url: URL, schemaVersion: Int) throws -> TimeZone {
        let db = try Database(url, readOnly: true)
        let version = String(schemaVersion)
        guard try db.scalar("PRAGMA user_version") == version else {
            throw Failure("This backup uses an unsupported database version. Export a new backup with the current Visualizer.")
        }
        guard hasRollbackJournalHeader(url) else {
            throw Failure("This file is not a complete backup. Use Download backup in Visualizer first.")
        }
        // Compare with our own schema, including constraints and triggers, before
        // querying any data. Reject foreign tables, views and executable schema.
        let reference = try Database(memory: true)
        // v8 (#5) rebuilds usage_fact from the schema it finds, so replay the
        // steps the way the store applies them rather than statement by statement.
        try UsageLedgerSchema.replaySchema(through: schemaVersion, execute: { try reference.execute($0) }, schemaObjects: {
            try reference.rows(UsageLedgerSchema.schemaObjectsQuery).map {
                UsageLedgerSchema.SchemaObject(type: $0[0], name: $0[1], tableName: $0[2], sql: $0[3].isEmpty ? nil : $0[3])
            }
        })
        for sql in UsageLedgerHourly.createStatements { try reference.execute(sql) }
        let schemaQuery = "SELECT type,name,tbl_name,sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY type,name"
        func normalized(_ rows: [[String]]) -> [[String]] {
            rows.map { $0.map { $0.replacingOccurrences(of: "IF NOT EXISTS ", with: "")
                .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") } }
        }
        guard try normalized(db.rows(schemaQuery)) == normalized(reference.rows(schemaQuery)) else {
            throw Failure("This file does not have a supported Visualizer usage-history structure.")
        }
        func metadata(_ key: String) throws -> String? {
            try db.scalar("SELECT value FROM ledger_metadata WHERE key=?", [key])
        }
        guard try metadata("backup.format") == marker, try metadata("backup.app") == "Visualizer",
              try metadata("backup.schema") == version,
              try metadata("schema_version") == version,
              let zoneID = try metadata(UsageLedgerSchema.accountingZoneKey), let zone = TimeZone(identifier: zoneID),
              let created = try metadata("backup.created"), ISO8601DateFormatter().date(from: created) != nil,
              let label = try metadata("backup.machine"), !label.isEmpty, label.count <= 200 else {
            throw Failure("This is not a Visualizer backup. Choose a file made with Download backup.")
        }
        guard try db.rows("PRAGMA integrity_check") == [["ok"]], try db.rows("PRAGMA foreign_key_check").isEmpty else {
            throw Failure("The backup is damaged or incomplete. Download it again from the original Mac.")
        }
        return zone
    }

    private static func privateDirectory() throws -> URL {
        // Foundation deliberately abbreviates the system temp path back to its short alias;
        // realpath keeps the physical path so our own no-link rule still holds.
        guard let resolved = realpath(FileManager.default.temporaryDirectory.path, nil) else {
            throw Failure("Could not locate a private temporary folder.")
        }
        defer { free(resolved) }
        let url = URL(fileURLWithPath: String(cString: resolved))
            .appendingPathComponent("visualizer-backup-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(url.path, 0o700) == 0 else { throw Failure("Could not create a private temporary folder.") }
        return url
    }

    private static func refuseLinks(_ url: URL) throws {
        var item = url
        while item.path != "/" {
            var info = stat()
            if lstat(item.path, &info) == 0 {
                guard info.st_mode & S_IFMT != S_IFLNK else {
                    throw Failure("Symbolic links are not accepted. Choose the original file and folder.")
                }
            } else if errno != ENOENT { throw Failure("Could not read the selected file or folder.") }
            item.deleteLastPathComponent()
        }
    }

    private static func refuseArchiveLinks(_ root: URL) throws {
        try refuseLinks(root)
        // Additive protection while UsageHistoryArchive's separate hardening lands.
        let names = UsageHistoryArchive.fileNames.union(UsageHistoryArchive.directoryNames)
            .union(["usage-ledger.db", "usage-ledger.db-wal", "usage-ledger.db-shm", "backups"])
        for name in names {
            let path = root.appendingPathComponent(name)
            try refuseLinks(path)
            if UsageHistoryArchive.directoryNames.contains(name), FileManager.default.fileExists(atPath: path.path) {
                for file in try FileManager.default.contentsOfDirectory(at: path, includingPropertiesForKeys: nil) {
                    try refuseLinks(file)
                }
            }
        }
    }

    private static func boundedCopy(_ source: URL, to destination: URL) throws {
        try refuseLinks(source)
        let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard input >= 0 else { throw Failure("Could not read this backup. Choose a regular file you can access.") }
        defer { Darwin.close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw Failure("Choose a backup file, not a folder or another kind of item.")
        }
        guard info.st_size > 0, info.st_size <= maximumBytes else {
            throw Failure("The backup is empty or larger than the 256 MB limit.")
        }
        let output = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard output >= 0 else { throw Failure("Could not create the backup copy.") }
        defer { Darwin.close(output) }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var total: Int64 = 0
        while true {
            let count = read(input, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 { if errno == EINTR { continue }; throw Failure("Could not finish reading the backup.") }
            total += Int64(count)
            guard total <= maximumBytes else { throw Failure("The backup exceeds the 256 MB limit.") }
            try buffer.withUnsafeBytes { bytes in
                var offset = 0
                while offset < count {
                    let written = write(output, bytes.baseAddress!.advanced(by: offset), count - offset)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else { throw Failure("Could not save the backup copy. Check free disk space.") }
                    offset += written
                }
            }
        }
        var after = stat()
        guard fstat(input, &after) == 0, total == info.st_size, after.st_size == info.st_size,
              after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else {
            throw Failure("The selected file changed while being copied. Try again.")
        }
    }

    private final class Database {
        private var handle: OpaquePointer?
        private var projectionStore: UsageLedgerStore?
        init(_ url: URL, readOnly: Bool, maintainWeekly: Bool = false, immutable: Bool = true) throws {
            if maintainWeekly {
                let store = try UsageLedgerStore(path: url.path)
                projectionStore = store; handle = try store.requireOpen()
                sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, 1_048_576)
                // One disposable C2 companion plus the validated incoming DB.
                sqlite3_limit(handle, SQLITE_LIMIT_ATTACHED, 2)
            } else {
                try openDatabase(readOnly && immutable ? url.absoluteString + "?mode=ro&immutable=1" : url.path,
                                 flags: readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE)
            }
            try execute("PRAGMA trusted_schema=OFF")
            if readOnly { try execute("PRAGMA query_only=ON") }
        }
        init(memory: Bool) throws { try openDatabase(":memory:", flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) }
        private func openDatabase(_ path: String, flags: Int32) throws {
            guard sqlite3_open_v2(path, &handle, flags | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
                throw Failure("Could not open the usage backup. It may be damaged or inaccessible.")
            }
            sqlite3_busy_timeout(handle, 2_000)
            sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, 1_048_576)
            sqlite3_limit(handle, SQLITE_LIMIT_ATTACHED, 1)
        }
        deinit { if let projectionStore { projectionStore.close() } else { sqlite3_close(handle) } }
        func settleWeekly() throws { try projectionStore?.flushWeeklyMaterialization() }
        func rows(_ sql: String, _ values: [String] = []) throws -> [[String]] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw Failure("Could not read or merge this backup. Its database structure may be damaged.")
            }
            defer { sqlite3_finalize(statement) }
            for (index, value) in values.enumerated() {
                guard sqlite3_bind_text(statement, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else {
                    throw Failure("Could not read the backup metadata.")
                }
            }
            var result: [[String]] = []
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { return result }
                guard code == SQLITE_ROW else {
                    throw Failure(code == SQLITE_BUSY || code == SQLITE_LOCKED
                        ? "Usage history is busy. Try again in a moment."
                        : "The backup is damaged or could not be merged. No usage was imported.")
                }
                guard result.count < 1024 else {
                    throw Failure("The backup contains too many validation errors or unexpected schema entries.")
                }
                result.append((0..<sqlite3_column_count(statement)).map {
                    sqlite3_column_text(statement, $0).map { String(cString: $0) } ?? ""
                })
            }
        }
        func execute(_ sql: String, _ values: [String] = []) throws { _ = try rows(sql, values) }
        func scalar(_ sql: String, _ values: [String] = []) throws -> String? { try rows(sql, values).first?.first }
        func columns(_ table: String) throws -> [String] { try rows("PRAGMA main.table_info(\(table))").map { $0[1] } }
    }
}
