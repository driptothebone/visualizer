import Foundation
import SQLite3

/// Exact, durable publication admission. SQL triggers cover every persistent
/// table, including raw/older writers and derived rebuilds; no aggregate of
/// facts is an identity. Missing/changed triggers or schema fail closed.
enum UsageLedgerContentRevision {
    // A dedicated metadata relation avoids recursively invoking attribution
    // triggers on every rollup-row bump of the counter.
    static let stateTable = "usage_publication_state"
    static let createState = "CREATE TABLE usage_publication_state(id INTEGER PRIMARY KEY CHECK(id=1), identity TEXT NOT NULL, revision INTEGER NOT NULL CHECK(typeof(revision)='integer' AND revision>=0))"
    static let prefix = "publication_revision_"
    // Admission keys are never portable across launches. A database replaced
    // while the app is stopped (including an old-writer archive or downgrade)
    // cannot resurrect an identity used by the previous process.
    static let processGeneration = UUID().uuidString

    /// A snapshot can later replace a whole database without firing row
    /// triggers. Never export its reusable incarnation: restore is fail-closed
    /// until the next writer installs a fresh identity. Normally applied to a
    /// private staging snapshot; a pre-ledger restore also invalidates the live
    /// ledger atomically, without changing any facts or rollups.
    static func stripSnapshot(at url: URL) throws {
        let parent = try SecureDirectory(url.deletingLastPathComponent())
        defer { withExtendedLifetime(parent) {} }
        guard try parent.regular(url.lastPathComponent) else { throw SQLiteSnapshot.Error.open }
        var opened: OpaquePointer?
        guard sqlite3_open_v2(try parent.sqlitePath(url.lastPathComponent), &opened,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, SQLiteSnapshot.pinnedVFS) == SQLITE_OK, let db = opened else {
            if let opened { sqlite3_close(opened) }; throw SQLiteSnapshot.Error.open
        }
        defer { sqlite3_close(db) }
        var probe: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='ledger_metadata'", -1, &probe, nil) == SQLITE_OK, let probe else { throw SQLiteSnapshot.Error.copy }
        let probeResult = sqlite3_step(probe)
        sqlite3_finalize(probe)
        if probeResult == SQLITE_DONE { return } // Older/non-ledger archive fixture.
        guard probeResult == SQLITE_ROW else { throw SQLiteSnapshot.Error.copy }
        func execute(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw SQLiteSnapshot.Error.copy }
        }
        try execute("BEGIN IMMEDIATE")
        do {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='trigger' AND name LIKE 'publication_revision_%'", -1, &statement, nil) == SQLITE_OK, let statement else { throw SQLiteSnapshot.Error.copy }
            var names: [String] = []
            var code = sqlite3_step(statement)
            while code == SQLITE_ROW {
                if let text = sqlite3_column_text(statement, 0) { names.append(String(cString: text)) }
                code = sqlite3_step(statement)
            }
            sqlite3_finalize(statement)
            guard code == SQLITE_DONE else { throw SQLiteSnapshot.Error.copy }
            for name in names { try execute("DROP TRIGGER \"\(name.replacingOccurrences(of: "\"", with: "\"\""))\"") }
            try execute("DROP TABLE IF EXISTS usage_publication_state")
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK"); throw error
        }
    }

    static func statements(_ store: UsageLedgerStore) throws -> [String] {
        let tables = try store.withStatement("SELECT 'main.' || name FROM main.sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' UNION ALL SELECT 'c2.' || name FROM c2.sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT IN ('usage_publication_state','companion_seal','companion_identity') ORDER BY 1") { statement -> [String] in
            var result: [String] = []
            while try store.stepRow(statement) { if let name = store.columnText(statement, 0) { result.append(name) } }
            return result
        }
        func quote(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        let bump = """
        UPDATE usage_publication_state SET revision=revision+1 WHERE id=1 AND typeof(revision)='integer' AND revision>=0 AND revision<9223372036854775807;
        SELECT CASE WHEN changes()!=1 THEN RAISE(ABORT,'publication revision unavailable') END;
        """
        var result: [String] = [
            "CREATE TEMP TRIGGER publication_revision_state_guard_insert BEFORE INSERT ON c2.usage_publication_state WHEN EXISTS(SELECT 1 FROM usage_publication_state) BEGIN SELECT RAISE(ABORT,'publication identity is reserved'); END",
            "CREATE TEMP TRIGGER publication_revision_state_guard_update BEFORE UPDATE ON c2.usage_publication_state WHEN OLD.id IS NOT NEW.id OR OLD.identity IS NOT NEW.identity OR typeof(NEW.revision)!='integer' OR OLD.revision>=9223372036854775807 OR NEW.revision!=OLD.revision+1 BEGIN SELECT RAISE(ABORT,'publication revision must advance'); END",
            "CREATE TEMP TRIGGER publication_revision_state_guard_delete BEFORE DELETE ON c2.usage_publication_state BEGIN SELECT RAISE(ABORT,'publication identity is reserved'); END"
        ]
        for table in tables {
            let columns = try store.withStatement("PRAGMA \(table.hasPrefix("main.") ? "main" : "c2").table_info(\(quote(String(table.split(separator: ".").last!))))") { statement -> [String] in
                var result: [String] = []
                while try store.stepRow(statement) { if let name = store.columnText(statement, 1) { result.append(name) } }
                return result
            }
            guard !columns.isEmpty else { throw UsageLedgerError.invalidArgument("publication schema unavailable") }
            func relevant(_ row: String) -> String {
                table == "main.ledger_metadata"
                    ? "\(row).key NOT LIKE 'session_attribution_stamp.%'"
                    : "1"
            }
            let changed = columns.map { "OLD.\(quote($0)) IS NOT NEW.\(quote($0))" }.joined(separator: " OR ")
            // AFTER INSERT observes successful OR REPLACE too, without relying
            // on its implicit DELETE firing. Ignored conflicts are not changes.
            let body = bump + (table.hasPrefix("main.") ? " UPDATE companion_identity SET observed=ledger_file_identity(),committed=NULL WHERE id=1 AND EXISTS(SELECT 1 FROM companion_seal WHERE digest IS NOT NULL); UPDATE companion_seal SET digest=NULL WHERE id=1;" : "")
            result.append("CREATE TEMP TRIGGER \(quote(prefix + String(table.split(separator: ".").last!) + "_insert")) AFTER INSERT ON \(table) WHEN \(relevant("NEW")) BEGIN \(body) END")
            result.append("CREATE TEMP TRIGGER \(quote(prefix + String(table.split(separator: ".").last!) + "_update")) AFTER UPDATE ON \(table) WHEN ((\(relevant("OLD"))) OR (\(relevant("NEW")))) AND (\(changed)) BEGIN \(body) END")
            result.append("CREATE TEMP TRIGGER \(quote(prefix + String(table.split(separator: ".").last!) + "_delete")) AFTER DELETE ON \(table) WHEN \(relevant("OLD")) BEGIN \(body) END")
        }
        return result
    }

    static func installed(_ store: UsageLedgerStore, expected: [String]) throws -> Bool {
        let actual = try store.withStatement("SELECT sql FROM sqlite_temp_master WHERE type='trigger' AND name LIKE 'publication_revision_%' ORDER BY name") { statement -> Set<String> in
            var result: Set<String> = []
            while try store.stepRow(statement) { if let sql = store.columnText(statement, 0) { result.insert(sql) } }
            return result
        }
        let schema = try store.withStatement("SELECT sql FROM c2.sqlite_master WHERE type='table' AND name='usage_publication_state'") { statement -> String? in
            try store.stepRow(statement) ? store.columnText(statement, 0) : nil
        }
        return schema == createState && actual == Set(expected.map { $0.replacingOccurrences(of: "CREATE TEMP TRIGGER", with: "CREATE TRIGGER") })
    }
}

extension UsageLedgerStore {
    func ensureContentRevision(force: Bool = false, connectionOpen: Bool = false) throws {
        if !force, connectionOpen,
           (try? withStatement("SELECT identity FROM c2.usage_publication_state WHERE id=1 AND typeof(revision)='integer' AND revision>=0") { st in
               try stepRow(st) ? columnText(st, 0).flatMap(UUID.init(uuidString:)) : nil
           }) != nil {
            for sql in try UsageLedgerContentRevision.statements(self) { try execute(sql) }
            return
        }
        if !force, (try? publicationContentRevision()) != nil { return }
        try inTransaction {
            // A gap in coverage might have missed writes: change the incarnation,
            // never authorize reuse under the old counter after repairing it.
            let names = try withStatement("SELECT name FROM sqlite_temp_master WHERE type='trigger' AND name LIKE 'publication_revision_%'") { statement -> [String] in
                var result: [String] = []
                while try stepRow(statement) { if let name = columnText(statement, 0) { result.append(name) } }
                return result
            }
            for name in names { try execute("DROP TRIGGER \"\(name.replacingOccurrences(of: "\"", with: "\"\""))\"") }
            try execute("DROP TABLE IF EXISTS c2.usage_publication_state")
            try execute(UsageLedgerContentRevision.createState.replacingOccurrences(of: "CREATE TABLE ", with: "CREATE TABLE c2."))
            try withStatement("INSERT INTO usage_publication_state VALUES (1,?,0)") { statement in
                try bind(statement, 1, UUID().uuidString); try stepToCompletion(statement)
            }
            for sql in try UsageLedgerContentRevision.statements(self) { try execute(sql) }
        }
    }

    /// nil means an old ledger, an untracked schema/write path, damaged metadata,
    /// or an unverifiable snapshot: publication must rebuild, never reuse.
    public func publicationContentRevision() throws -> String? {
        let ownsSnapshot = isAutocommitting
        if ownsSnapshot { try withStatement("BEGIN DEFERRED") { try stepToCompletion($0) } }
        defer { if ownsSnapshot { try? withStatement("ROLLBACK") { try stepToCompletion($0) } } }
        guard companionIsCurrent() else { return nil }
        let expected = try UsageLedgerContentRevision.statements(self)
        guard try UsageLedgerContentRevision.installed(self, expected: expected) else { return nil }
        return try withStatement("SELECT identity,revision FROM usage_publication_state WHERE id=1 AND typeof(revision)='integer' AND revision>=0") { statement in
            guard try stepRow(statement), let identity = columnText(statement, 0), UUID(uuidString: identity) != nil,
                  let revision = columnInt64(statement, 1) else { return nil }
            return UsageLedgerContentRevision.processGeneration + ":" + identity + ":" + String(revision)
        }
    }
}

extension UsageReportLedgerSource {
    /// Actual settings bytes, not a count/sum or delimiter-ambiguous list.
    public static func publicationSettings(defaults: UserDefaults = .standard) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let values: [Data] = [
            try encoder.encode(UsageProjectAssignments.load(defaults: defaults)),
            try encoder.encode(UsageProjectPreferences(defaults: defaults).groups.mapValues { $0.sorted() }),
            try encoder.encode(UsageProfileArchive.load(defaults: defaults).sorted()),
            try encoder.encode(defaults.data(forKey: SelfHostedModels.defaultsKey)),
            try encoder.encode(defaults.string(forKey: SelfHostedModels.defaultsKey)),
            try encoder.encode(UsageProjectResolver.shared.gitProjectNames),
            // #200: only what can change a report; a walk's times would
            // recompute every report, filter and peer payload for nothing.
            try encoder.encode(UsageProjectResolver.shared.recordedRepositories.mapValues(\.reportFields))
        ]
        return try encoder.encode(values)
    }
}
