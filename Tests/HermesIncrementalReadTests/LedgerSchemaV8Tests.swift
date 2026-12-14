import Foundation
import SQLite3
import XCTest
@testable import ClaudeVisualizerCore

/// #5, design check 2: ledger v8 rebuilds `usage_fact` so its harness CHECK
/// accepts `antigravity`. Everything here is synthetic: the v7 file is made
/// by stopping the migration chain before v8 and copying a seeded ledger's
/// rows into it, so it has the shape a released v7 build left behind
/// (weekly triggers that name `usage_fact`, hourly tables, a materialized
/// weekly projection, money rows).
final class LedgerSchemaV8Tests: XCTestCase {
    private var root: URL!
    private let agentHarness = UsageHarness(rawValue: "hermes")!

    override func setUpWithError() throws {
        // The physical temp path (realpath): on macOS the temp folder sits
        // behind a symbolic link, and the backup code refuses link ancestors.
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        guard let physical = realpath(base, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(physical) }
        root = URL(fileURLWithPath: String(cString: physical))
            .appendingPathComponent("ledger-v8-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - Fixture

    /// 2026-11-10 12:00 UTC.
    static let instant: Int64 = 1_794_312_000_000

    private func path(_ name: String) -> String { root.appendingPathComponent(name).path }

    private func fact(_ event: String, harness: UsageHarness, source: String, billing: BillingClass,
                      money: [(MoneyKind, Int64)], tokens: Int64, provider: String = "fixture-provider",
                      model: String = "fixture-model", offsetMinutes: Int64 = 0,
                      quality: MeasurementQuality = .exactSourceRecorded) throws -> UsageLedgerFact {
        let at = Self.instant + offsetMinutes * 60_000
        return UsageLedgerFact(
            installationID: "local", measurementSource: source, sourceEventID: event, sourceRevision: 0,
            harness: harness, profileID: harness == agentHarness ? "default" : nil, projectID: harness == agentHarness ? nil : "fixture-project",
            parentSessionID: nil, childSessionID: "session-\(event)", provider: provider, model: model,
            billingClass: billing, quality: quality, periodGrain: .day,
            dayKey: AccountingCalendar.dayKey(forMs: at),
            counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens / 2, outputTokens: tokens - tokens / 2,
                                      apiCallCount: 1, activeMilliseconds: 30_000),
            money: try money.map { UsageLedgerMoneyAmount(kind: $0.0, amount: try MicroUSD($0.1)) },
            sourceAtMs: at, observedAtMs: at)
    }

    private func seedFacts() throws -> [UsageLedgerFact] {
        [
            try fact("h1", harness: agentHarness, source: HermesLedgerMeasurementSource.sessionModelUsage, billing: .meteredAPI,
                     money: [(.actualAPI, 1_250_000)], tokens: 12_000),
            try fact("h2", harness: agentHarness, source: HermesLedgerMeasurementSource.sessionModelUsage, billing: .meteredAPI,
                     money: [(.actualAPI, 40_000), (.estimatedAPI, 41_000)], tokens: 900, offsetMinutes: 5),
            try fact("c1", harness: UsageHarness(rawValue: "claudeCode")!, source: "claude-code.transcript_usage.v1", billing: .subscriptionIncluded,
                     money: [(.subscriptionAPIEquivalent, 2_000_000)], tokens: 30_000, offsetMinutes: 10),
            try fact("x1", harness: .codexCLI, source: CLILedgerMeasurementSource.codexCLI, billing: .meteredAPI,
                     money: [(.estimatedAPI, 333_000)], tokens: 7_000, offsetMinutes: 15),
            try fact("o1", harness: .opencode, source: OpenCodeLedgerMeasurementSource.messageUsage, billing: .unknown,
                     money: [(.sourceReportedUnknown, 77_000)], tokens: 4_400, offsetMinutes: 20),
        ]
    }

    /// A ledger written by this build, with facts, money, the weekly
    /// projection and the hourly tables.
    private func seededLedger(_ name: String) throws -> String {
        let file = path(name)
        let store = try UsageLedgerStore(path: file)
        try store.registerInstallation(installationID: "local", machineID: "fixture-machine", createdAtMs: 0)
        try store.writeMetadata(key: UsageLedgerStore.localInstallationKey, value: "local")
        _ = try store.apply(facts: try seedFacts(), cursor: nil)
        store.close()
        return file
    }

    /// The same rows in a file at v7: the chain stops before v8, the objects
    /// this build creates outside the numbered steps are added from the
    /// seeded file's own SQL, then every table is copied.
    ///
    /// `folder` builds it in place elsewhere (an app-data folder). Never
    /// `copyItem` a WAL-mode file instead: Apple's SQLite keeps the `-wal`
    /// and `-shm` files after close, and on macOS a read-only open of a
    /// WAL-mode file without them fails at its first read.
    private func v7Copy(of source: String, _ name: String, in folder: URL? = nil) throws -> String {
        let file = folder?.appendingPathComponent(name).path ?? path(name)
        XCTAssertThrowsError(try UsageLedgerStore(path: file, migrationFaultInjection: .fail(version: 8)))
        XCTAssertEqual(Self.scalar(file, "PRAGMA user_version"), "7")
        let db = try SQLiteFile(file)
        try db.exec("ATTACH DATABASE '\(source)' AS src")
        let present = Set(try db.rows("SELECT name FROM main.sqlite_master").map { $0[0] ?? "" })
        for row in try db.rows("SELECT name, sql FROM src.sqlite_master WHERE sql IS NOT NULL ORDER BY rowid")
        where !present.contains(row[0] ?? "") {
            XCTAssertFalse(UsageLedgerSchema.namesFactTable(row[1]), "only v8 should differ in usage_fact objects")
            try db.exec(row[1]!)
        }
        let tables = try db.rows("SELECT name FROM src.sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY rowid")
            .map { $0[0]! }
        for table in tables {
            let columns = try db.rows("PRAGMA src.table_info(\(table))").map { "\"\($0[1]!)\"" }.joined(separator: ",")
            try db.exec("DELETE FROM main.\(table)")
            try db.exec("INSERT INTO main.\(table) (\(columns)) SELECT \(columns) FROM src.\(table)")
        }
        // Rows the copy itself marked dirty are not the source's state.
        try db.exec("DELETE FROM main.weekly_dirty")
        try db.exec("INSERT INTO main.weekly_dirty SELECT * FROM src.weekly_dirty")
        try db.exec("UPDATE main.ledger_metadata SET value='7' WHERE key='schema_version'")
        try db.exec("DETACH DATABASE src")
        db.close()
        return file
    }

    /// What the rebuild's test seam reported.
    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String?] = []
        func append(_ value: String?) { lock.lock(); stored.append(value); lock.unlock() }
        var values: [String?] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    // MARK: - Raw SQLite (never the ledger's own connection)

    final class SQLiteFile {
        private var handle: OpaquePointer?
        init(_ path: String, readOnly: Bool = false) throws {
            let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
            guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK else {
                throw UsageLedgerError.invalidArgument("fixture open failed")
            }
        }
        deinit { close() }
        func close() { if let handle { sqlite3_close(handle) }; handle = nil }
        func exec(_ sql: String) throws {
            var message: UnsafeMutablePointer<CChar>?
            guard sqlite3_exec(handle, sql, nil, nil, &message) == SQLITE_OK else {
                let text = message.map { String(cString: $0) } ?? "?"
                sqlite3_free(message)
                throw UsageLedgerError.invalidArgument("fixture SQL failed: \(text)")
            }
        }
        func rows(_ sql: String) throws -> [[String?]] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw UsageLedgerError.invalidArgument("fixture prepare failed: \(String(cString: sqlite3_errmsg(handle)))")
            }
            defer { sqlite3_finalize(statement) }
            var result: [[String?]] = []
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { return result }
                guard code == SQLITE_ROW else { throw UsageLedgerError.invalidArgument("fixture step failed: \(code)") }
                result.append((0..<sqlite3_column_count(statement)).map { column in
                    sqlite3_column_text(statement, column).map { String(cString: $0) }
                })
            }
        }
    }

    static func scalar(_ path: String, _ sql: String) -> String? {
        guard let db = try? SQLiteFile(path, readOnly: true) else { return nil }
        return (try? db.rows(sql))?.first?.first ?? nil
    }

    /// Every table's rows in a stable order, keyed by table name.
    static func tableRows(_ path: String, except: Set<String> = []) throws -> [String: [[String?]]] {
        let db = try SQLiteFile(path, readOnly: true)
        var result: [String: [[String?]]] = [:]
        for table in try db.rows("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'").map({ $0[0]! })
        where !except.contains(table) {
            let rows = try db.rows("SELECT * FROM \"\(table)\"")
            result[table] = rows.sorted { $0.map { $0 ?? "\u{0}" }.lexicographicallyPrecedes($1.map { $0 ?? "\u{0}" }) }
        }
        return result
    }

    /// `sqlite_master` as (type, name, tbl_name, sql), without the root pages.
    static func schema(_ path: String) throws -> Set<[String]> {
        let db = try SQLiteFile(path, readOnly: true)
        return Set(try db.rows("SELECT type, name, tbl_name, coalesce(sql, '') FROM sqlite_master").map { $0.map { $0 ?? "" } })
    }

    private func weeklyTotals(_ store: UsageLedgerStore) throws -> [SessionProvider: LedgerWeeklyTotals.Value] {
        try LedgerWeeklyTotals.read(store: store, weekKey: AccountingCalendar.weekKey(forMs: Self.instant))
    }

    // MARK: - Tests

    /// The fixture really has the v7 shape design check 2 names: the three
    /// `weekly_metadata_*` triggers live on `ledger_metadata` and name
    /// `usage_fact`, and the v7 CHECK refuses the new tool value.
    func testTheV7FixtureHasTheReleasedShape() throws {
        let seven = try v7Copy(of: try seededLedger("seed.db"), "v7.db")
        let triggers = try SQLiteFile(seven, readOnly: true)
            .rows("SELECT name FROM sqlite_master WHERE type='trigger' AND tbl_name='ledger_metadata' AND sql LIKE '%usage_fact%' ORDER BY name")
            .map { $0[0]! }
        XCTAssertEqual(triggers, ["weekly_metadata_delete", "weekly_metadata_insert", "weekly_metadata_update"])
        XCTAssertEqual(Self.scalar(seven, "SELECT value FROM ledger_metadata WHERE key='schema_version'"), "7")
        XCTAssertEqual(Self.scalar(seven, "SELECT count(*) FROM usage_money"), "6")
        XCTAssertNotEqual(Self.scalar(seven, "SELECT count(*) FROM weekly_state"), "0", "the weekly projection is materialized")
        let db = try SQLiteFile(seven)
        XCTAssertThrowsError(try db.exec("UPDATE usage_fact SET harness='antigravity' WHERE fact_id=(SELECT min(fact_id) FROM usage_fact)"),
                             "v7's CHECK refuses the new tool value")
    }

    /// v7 → v8 keeps every row of every table (money, weekly state, hourly,
    /// cursors) byte for byte, keeps the weekly totals, mirrors the version
    /// last and leaves foreign keys on. Afterwards the new tool value is
    /// accepted.
    func testAV7LedgerMigratesKeepingEveryRowAndTheWeeklyState() throws {
        let seed = try seededLedger("seed.db")
        let seven = try v7Copy(of: seed, "v7.db")
        let before = try Self.tableRows(seven)
        let totalsBefore = try {
            let readOnly = try UsageLedgerStore.openReadOnly(path: seven); defer { readOnly.close() }
            return try weeklyTotals(readOnly)
        }()
        XCTAssertEqual(totalsBefore[SessionProvider(rawValue: "hermes")!]?.tokens, 12_900)
        XCTAssertEqual(totalsBefore[.opencode]?.tokens, 4_400)

        let foreignKeys = Seen()
        let migrated = try UsageLedgerStore.$factRebuildEnded.withValue({ foreignKeys.append($0) }) {
            try UsageLedgerStore(path: seven)
        }
        defer { migrated.close() }
        XCTAssertEqual(foreignKeys.values, ["1"], "foreign keys are back on after COMMIT")
        XCTAssertEqual(try migrated.pragmaValue("foreign_keys"), "1")
        XCTAssertEqual(try migrated.schemaVersion(), 8)
        XCTAssertEqual(try migrated.metadataValue(forKey: "schema_version"), "8")
        XCTAssertEqual(try weeklyTotals(migrated), totalsBefore)
        migrated.close()

        var after = try Self.tableRows(seven)
        var expected = before
        // The only stored difference is the version mirror.
        expected["ledger_metadata"] = before["ledger_metadata"]?.map { $0[0] == "schema_version" ? ["schema_version", "8"] : $0 }
            .sorted { $0.map { $0 ?? "" }.lexicographicallyPrecedes($1.map { $0 ?? "" }) }
        XCTAssertEqual(after.removeValue(forKey: "usage_fact"), expected.removeValue(forKey: "usage_fact"), "every fact, every column")
        XCTAssertEqual(after.removeValue(forKey: "usage_money"), expected.removeValue(forKey: "usage_money"), "every money row")
        XCTAssertEqual(after.removeValue(forKey: "weekly_state"), expected.removeValue(forKey: "weekly_state"), "weekly_state untouched")
        XCTAssertEqual(after, expected, "every other table")
        XCTAssertNil(Self.scalar(seven, "SELECT name FROM sqlite_master WHERE name='usage_fact_v8'"))

        let reopened = try UsageLedgerStore(path: seven); defer { reopened.close() }
        let antigravity = try fact("a1", harness: .antigravity, source: AntigravityRoots.t3MeasurementSource,
                                   billing: .unknown, money: [], tokens: 5_000,
                                   provider: "google", model: "gemini-4-neon", offsetMinutes: 25)
        XCTAssertNoThrow(try reopened.apply(facts: [antigravity], cursor: nil))
        XCTAssertEqual(Self.scalar(seven, "SELECT count(*) FROM usage_fact WHERE harness='antigravity'"), "1")
    }

    /// A v7 file migrated to v8 has exactly the `sqlite_master` of a fresh
    /// v1→v8 file: every table, index and trigger, SQL text included.
    func testMigratedSchemaEqualsAFreshV8Schema() throws {
        let seven = try v7Copy(of: try seededLedger("seed.db"), "v7.db")
        let migrated = try UsageLedgerStore(path: seven); migrated.close()
        let fresh = try UsageLedgerStore(path: path("fresh.db")); fresh.close()
        let migratedSchema = try Self.schema(seven), freshSchema = try Self.schema(path("fresh.db"))
        XCTAssertEqual(migratedSchema.subtracting(freshSchema), [], "objects only the migrated file has")
        XCTAssertEqual(freshSchema.subtracting(migratedSchema), [], "objects only the fresh file has")
        // The rebuilt table, its eight indexes, its UNIQUE index and the
        // triggers that name it are all present.
        let factObjects = migratedSchema.filter { $0[2] == "usage_fact" }
        XCTAssertEqual(factObjects.filter { $0[0] == "index" }.count, 9)
        XCTAssertTrue(factObjects.contains { $0[1] == "sqlite_autoindex_usage_fact_1" })
        // weekly_metadata_{insert,update,delete} on ledger_metadata and
        // weekly_usage_fact_{insert,update,delete} on the table itself.
        XCTAssertEqual(migratedSchema.filter { $0[0] == "trigger" && UsageLedgerSchema.namesFactTable($0[3]) }.map { $0[1] }.sorted(),
                       ["weekly_metadata_delete", "weekly_metadata_insert", "weekly_metadata_update",
                        "weekly_usage_fact_delete", "weekly_usage_fact_insert", "weekly_usage_fact_update"])
        XCTAssertTrue(migratedSchema.contains { $0[0] == "table" && $0[1] == "usage_fact" && $0[3].contains("'antigravity'") })
    }

    func testCustomViewsIndexesAndTriggersSurviveIncludingIndirectDependencies() throws {
        let file = try v7Copy(of: try seededLedger("seed.db"), "v7.db")
        let db = try SQLiteFile(file)
        try db.exec("""
            CREATE INDEX extra_idx ON usage_fact(model) WHERE total_tokens > 0;
            CREATE VIEW "extra ""facts" AS SELECT fact_id FROM USAGE_FACT;
            CREATE VIEW extra_second AS SELECT * FROM "extra ""facts";
            CREATE TRIGGER extra_view INSTEAD OF DELETE ON "extra ""facts"
            BEGIN INSERT INTO ledger_metadata VALUES ('test_view', OLD.fact_id); END;
            CREATE TRIGGER extra_meta AFTER INSERT ON ledger_metadata WHEN NEW.key='schema_version'
            BEGIN INSERT INTO ledger_metadata SELECT 'test_count',count(*) FROM usage_fact; END;
            """)
        db.close()
        let before = try Self.schema(file).filter { $0[1].hasPrefix("extra") }
        let store = try UsageLedgerStore(path: file)
        defer { store.close() }
        XCTAssertEqual(try Self.schema(file).filter { $0[1].hasPrefix("extra") }, before)
        XCTAssertEqual(try store.queryText("SELECT count(*) FROM extra_second"), "5")
        XCTAssertEqual(try store.metadataValue(forKey: "test_count"), "5")
        try store.execute("DELETE FROM \"extra \"\"facts\" WHERE fact_id=1")
        XCTAssertEqual(try store.metadataValue(forKey: "test_view"), "1")
    }

    func testBrokenForeignKeyRollsBackTheEntireUpgrade() throws {
        let file = try v7Copy(of: try seededLedger("seed.db"), "v7.db")
        let db = try SQLiteFile(file)
        try db.exec("PRAGMA foreign_keys=OFF; INSERT INTO usage_money VALUES (999, 'actualAPI', 1)")
        db.close()
        let before = try Self.tableRows(file)
        XCTAssertThrowsError(try UsageLedgerStore(path: file)) { error in
            XCTAssertTrue(String(describing: error).contains("broken reference"), "\(error)")
        }
        XCTAssertEqual(Self.scalar(file, "PRAGMA user_version"), "7")
        XCTAssertEqual(try Self.tableRows(file), before)
    }

    /// An injected failure inside the step (after the rebuild ran, before the
    /// version mirror) rolls everything back: still v7, every row kept,
    /// foreign keys on again. The next open migrates.
    func testAFailedRebuildLeavesV7WithEveryRowAndForeignKeysOn() throws {
        let seven = try v7Copy(of: try seededLedger("seed.db"), "v7.db")
        let before = try Self.tableRows(seven)
        let schemaBefore = try Self.schema(seven)
        let foreignKeys = Seen()
        try UsageLedgerStore.$factRebuildEnded.withValue({ foreignKeys.append($0) }) {
            XCTAssertThrowsError(try UsageLedgerStore(path: seven, migrationFaultInjection: .failBeforeCommit(version: 8))) { error in
                guard case UsageLedgerError.migrationFailed(let version, let reason) = error else {
                    return XCTFail("unexpected error \(error)")
                }
                XCTAssertEqual(version, 8)
                XCTAssertTrue(reason.contains(UsageLedgerStore.injectedMigrationFailureReason), reason)
            }
        }
        XCTAssertEqual(foreignKeys.values, ["1"], "foreign keys are back on after ROLLBACK")
        XCTAssertEqual(Self.scalar(seven, "PRAGMA user_version"), "7")
        XCTAssertEqual(try Self.tableRows(seven), before, "every row, money included, is still there")
        XCTAssertEqual(try Self.schema(seven), schemaBefore, "no half-rebuilt table, every trigger back")

        let recovered = try UsageLedgerStore(path: seven); defer { recovered.close() }
        XCTAssertEqual(try recovered.schemaVersion(), 8)
        XCTAssertEqual(Self.scalar(seven, "SELECT count(*) FROM usage_money"), "6")
    }

    /// Control for the foreign-key rule: the same rebuild statements on a
    /// connection that keeps foreign keys ON cascade-delete every money row,
    /// which the tests above would catch.
    func testTheRebuildWithForeignKeysOnWouldLoseTheMoneyRows() throws {
        let seven = try v7Copy(of: try seededLedger("seed.db"), "v7.db")
        let db = try SQLiteFile(seven)
        try db.exec("PRAGMA foreign_keys=ON")
        let schema = try db.rows(UsageLedgerSchema.schemaObjectsQuery).map {
            UsageLedgerSchema.SchemaObject(type: $0[0]!, name: $0[1]!, tableName: $0[2]!, sql: $0[3])
        }
        try db.exec("BEGIN")
        for statement in try UsageLedgerSchema.factTableRebuildStatements(schema: schema) { try db.exec(statement) }
        XCTAssertEqual(try db.rows("SELECT count(*) FROM usage_money").first?.first, "0")
        try db.exec("ROLLBACK")
        XCTAssertEqual(try db.rows("SELECT count(*) FROM usage_money").first?.first, "6")
    }

    /// Every earlier version reaches v8 with its fact and money row intact.
    func testEveryEarlierVersionMigratesToV8() throws {
        for stop in 2...8 {
            let file = path("v\(stop - 1).db")
            XCTAssertThrowsError(try UsageLedgerStore(path: file, migrationFaultInjection: .fail(version: stop)))
            XCTAssertEqual(Self.scalar(file, "PRAGMA user_version"), String(stop - 1))
            let day = AccountingCalendar.dayKey(forMs: Self.instant)
            let db = try SQLiteFile(file)
            try db.exec("INSERT INTO installation VALUES ('local', 'fixture-machine', 0)")
            try db.exec("""
                INSERT INTO usage_fact (fact_id, installation_id, measurement_source, source_event_id, source_revision,
                    content_digest, period_grain, day_key, harness, provider, model, billing_class, quality,
                    total_tokens, source_at_ms, observed_at_ms)
                VALUES (41, 'local', 'fixture-source', 'event-41', 3, 'fixture-digest', 'day', '\(day)', 'hermes',
                    'fixture-provider', 'fixture-model', 'meteredAPI', 'exactSourceRecorded', 1234, \(Self.instant), \(Self.instant))
                """)
            try db.exec("INSERT INTO usage_money VALUES (41, 'actualAPI', 98765)")
            db.close()
            let store = try UsageLedgerStore(path: file)
            XCTAssertEqual(try store.schemaVersion(), 8, "from v\(stop - 1)")
            store.close()
            XCTAssertEqual(Self.scalar(file, "SELECT source_event_id || '|' || source_revision || '|' || content_digest || '|' || total_tokens FROM usage_fact WHERE fact_id=41"),
                           "event-41|3|fixture-digest|1234", "from v\(stop - 1)")
            XCTAssertEqual(Self.scalar(file, "SELECT kind || '|' || amount_micro_usd FROM usage_money WHERE fact_id=41"),
                           "actualAPI|98765", "from v\(stop - 1)")
        }
    }

    /// The v8 CHECK lists exactly this build's tool values, so a new
    /// `UsageHarness` case cannot ship without its own rebuild step.
    func testTheV8CheckListsEveryToolValue() {
        XCTAssertEqual(Set(UsageLedgerSchema.version8Harnesses), Set(UsageHarness.allCases.map(\.rawValue)))
        XCTAssertEqual(UsageLedgerSchema.version, 8)
        XCTAssertEqual(UsageLedgerSchema.migrations.last?.rebuildsFactTable, true)
    }

    // MARK: - Read-only opens of a v7 file by this build

    /// Plan 12's read-only open never migrates: it reads a v7 file as it
    /// is, creates no file next to it and changes no byte. The query
    /// service answers from it (its revision names schema 7).
    func testReadOnlyOpensReadAV7FileUnchanged() throws {
        let seed = try seededLedger("seed.db")
        let seven = try v7Copy(of: seed, "v7.db")
        let digest = { (file: String) -> String in
            UsageLedgerMachineImport.dataDigest((try? Data(contentsOf: URL(fileURLWithPath: file))) ?? Data())
        }
        let bytesBefore = digest(seven)
        let namesBefore = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("v7.db") }.sorted()

        let store = try UsageLedgerStore.openReadOnly(path: seven)
        XCTAssertEqual(try store.schemaVersion(), 7)
        let seeded = try UsageLedgerStore.openReadOnly(path: seed); defer { seeded.close() }
        XCTAssertEqual(try weeklyTotals(store), try weeklyTotals(seeded))

        let day = AccountingCalendar.dayKey(forMs: Self.instant)
        let sources = LedgerWeeklyTotals.measurementSources
        let service = ReadOnlyQueryService(sources: .init(ledger: store, seriesMeasurementSources: sources))
        let caller = ReadOnlyQueryCaller(clientKey: "ledger-v8", isLoopback: true, scopes: ReadOnlyScope.loopbackGrant())
        let split = try ReadOnlyQueryRequestParser.split(target: "/v1/usage/series?grain=day&from=\(day)&to=\(day)&group=harness")
        let request = try ReadOnlyQueryRequestParser.local(path: split.path, parameters: split.parameters)
        let response = service.handle(request, caller: caller, now: Date(timeIntervalSince1970: Double(Self.instant) / 1000))
        XCTAssertEqual(response.status, 200, String(decoding: response.body, as: UTF8.self))
        XCTAssertNil(response.error)
        // Both CLI commands use the control router's parameter translation
        // and the same query service, with no running app or socket here.
        for command in ["series", "usage"] {
            let args: [String: Any] = ["grain": "day", "from": day, "to": day, "source": [HermesLedgerMeasurementSource.sessionModelUsage], "group": ["harness"]]
            let cli = try AppControlQuery.request(for: command, args: args).get()
            let result = service.handle(cli, caller: caller, now: Date(timeIntervalSince1970: Double(Self.instant) / 1000))
            XCTAssertEqual(result.status, 200, String(decoding: result.body, as: UTF8.self))
            let document = try XCTUnwrap(JSONSerialization.jsonObject(with: result.body) as? [String: Any])
            let style = VisualizerCLIRender.Style(now: Date(), timeZone: TimeZone(secondsFromGMT: 0)!)
            let answer = VisualizerCLIRender.human(commandID: command, result: QueryDocumentResult(document: document).json,
                                                  style: style)
            XCTAssertTrue(try XCTUnwrap(answer).contains("hermes"))
        }
        store.close()

        XCTAssertEqual(digest(seven), bytesBefore)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("v7.db") }.sorted(), namesBefore)
        XCTAssertEqual(Self.scalar(seven, "PRAGMA user_version"), "7")
    }

    func testCLIReadsFollowUpgradeAndLaterWritesWithoutRelaunch() throws {
        let seed = try seededLedger("seed.db")
        let file = try v7Copy(of: seed, "early.db")
        let hermes = HermesLedgerMeasurementSource.sessionModelUsage
        let sources = [hermes, AntigravityRoots.t3MeasurementSource]
        let day = AccountingCalendar.dayKey(forMs: Self.instant)
        let now = Date(timeIntervalSince1970: Double(Self.instant) / 1000)
        let usage = try AppControlQuery.request(for: "usage", args: [
            "grain": "day", "from": day, "to": day, "source": [hermes]
        ]).get()
        let series = try AppControlQuery.request(for: "series", args: ["grain": "day", "last": "7"]).get()

        func service() -> ReadOnlyQueryService {
            ReadOnlyQueryService(sources: .init(seriesMeasurementSources: sources), liveLedgerPath: file)
        }
        func check(_ service: ReadOnlyQueryService, facts: Int, tokens: Int, partial: Bool = false) throws {
            func document(_ request: ReadOnlyQueryRequest) throws -> [String: Any] {
                let response = service.handle(request, caller: .loopback(), now: now)
                XCTAssertNil(response.error)
                return try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
            }
            let history = try document(series)
            let windows = AppControlQuery.usageSummaries(seriesDocument: history)
            XCTAssertEqual(windows.today?.totalTokens, tokens)
            XCTAssertEqual(windows.last7Days?.totalTokens, tokens)
            if partial {
                let coverage = history["coverage"] as? [String: Any]
                XCTAssertTrue((coverage?["reasons"] as? [String])?.contains("some_measurements_are_lower_bounds") == true)
                XCTAssertEqual(windows.today?.partial, true)
            }
            let rows = try document(usage)["rows"] as? [[String: Any]]
            XCTAssertEqual(rows?.first?["factCount"] as? Int, facts)
        }

        let early = service()
        try check(early, facts: 2, tokens: 12_900)
        let writer = try UsageLedgerStore(path: file)
        _ = try writer.apply(facts: [fact("a1", harness: .antigravity, source: sources[1],
                                          billing: .unknown, money: [], tokens: 500)], cursor: nil)
        writer.close()
        try check(early, facts: 2, tokens: 13_400)

        let upgraded = service()
        try check(upgraded, facts: 2, tokens: 13_400)
        let later = try UsageLedgerStore(path: file)
        _ = try later.apply(facts: [fact("h3", harness: agentHarness, source: hermes, billing: .meteredAPI,
                                         money: [], tokens: 100, quality: .lowerBound)], cursor: nil)
        later.close()
        for reader in [early, upgraded, service()] {
            try check(reader, facts: 3, tokens: 13_500, partial: true)
        }

        // A failed open must neither return cached data nor poison the next read.
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file)
        for request in [usage, series] {
            XCTAssertEqual(early.handle(request, caller: .loopback(), now: now).error?.code, "ledger_unavailable")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        try check(early, facts: 3, tokens: 13_500, partial: true)
    }

    /// Download writes only the CURRENT schema, so a v7 ledger (not yet
    /// opened by this build) is refused for Download, and is never changed by
    /// the attempt.
    func testTheBackupDownloadRefusesAnUnmigratedV7Ledger() throws {
        let folder = root.appendingPathComponent("app-data", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let seed = try seededLedger("seed.db")
        // Built in place, as a v7 build leaves its ledger (sidecars included).
        let live = try v7Copy(of: seed, "usage-ledger.db", in: folder)
        XCTAssertEqual(live, folder.appendingPathComponent("usage-ledger.db").path)
        let destination = root.appendingPathComponent("download.visualizer-usage")
        XCTAssertThrowsError(try UsageLedgerBackup.download(from: folder, to: destination, machineLabel: "Fixture")) { error in
            XCTAssertTrue("\(error)".contains("unsupported database version"), "\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(Self.scalar(live, "PRAGMA user_version"), "7")

        // Once this build has opened (and so migrated) it, Download works and
        // its own validation accepts the v8 backup.
        let opened = try UsageLedgerStore(path: live); opened.close()
        XCTAssertNoThrow(try UsageLedgerBackup.download(from: folder, to: destination, machineLabel: "Fixture"))
        XCTAssertEqual(Self.scalar(destination.path, "PRAGMA user_version"), "8")

        // Restore accepts a real v7 backup (UsageBackupV7ImportTests, made
        // by the v7 release's writer), but checks it as v7 first: a v8 file
        // whose version number was lowered to 7 does not have the v7
        // structure, so it is refused and nothing is merged.
        let older = root.appendingPathComponent("older.visualizer-usage")
        try FileManager.default.copyItem(at: destination, to: older)
        let file = try SQLiteFile(older.path)
        try file.exec("PRAGMA user_version=7")
        file.close()
        let target = root.appendingPathComponent("restore-target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fresh = try UsageLedgerStore(path: target.appendingPathComponent("usage-ledger.db").path); fresh.close()
        XCTAssertThrowsError(try UsageLedgerBackup.importBackup(older, into: target)) { error in
            XCTAssertTrue("\(error)".contains("does not have a supported Visualizer usage-history structure"), "\(error)")
        }
        XCTAssertEqual(Self.scalar(target.appendingPathComponent("usage-ledger.db").path, "SELECT count(*) FROM usage_fact"), "0")
    }

    // MARK: - Wire

    /// The served document keeps advertising ledger schema 4, so an older
    /// Mac does not refuse it; such a Mac skips only the facts whose tool it
    /// does not know and imports every other one.
    func testAV8DocumentStillSaysSchema4AndOlderReadersSkipOnlyTheNewTool() throws {
        let hermes = try fact("h1", harness: agentHarness, source: HermesLedgerMeasurementSource.sessionModelUsage, billing: .meteredAPI,
                              money: [(.actualAPI, 1_250_000)], tokens: 12_000)
        let codex = try fact("x1", harness: .codexCLI, source: CLILedgerMeasurementSource.codexCLI, billing: .meteredAPI,
                             money: [(.estimatedAPI, 333_000)], tokens: 7_000, offsetMinutes: 15)
        let antigravity = try fact("a1", harness: .antigravity, source: AntigravityRoots.t3MeasurementSource,
                                   billing: .unknown, money: [], tokens: 5_000,
                                   provider: "google", model: "gemini-4-neon", offsetMinutes: 25)
        let body = try PeerUsageExchange.encode(.init(installationID: "remote-install", machineID: "remote-machine", machineName: nil,
                                                      ledgerSchema: UsageLedgerStore.currentSchemaVersion,
                                                      facts: [hermes, codex, antigravity]))
        let json = try PeerUsageExchange.inflateForTesting(body, limit: 1 << 20)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(object["ledgerSchema"] as? Int, 4)

        let current = try PeerUsageExchange.decode(body)
        XCTAssertEqual(current.facts.map(\.harness), [agentHarness, .codexCLI, .antigravity])
        XCTAssertEqual(current.skippedFacts, 0)

        // An older reader knows no `antigravity`: emulate it with a value no
        // build knows.
        let older = String(decoding: json, as: UTF8.self).replacingOccurrences(of: "\"antigravity\"", with: "\"fixture-future-tool\"")
        XCTAssertNotEqual(older, String(decoding: json, as: UTF8.self))
        let olderBody = try PeerUsageExchange.deflateForTesting(Data(older.utf8))
        let lenient = try PeerUsageExchange.decode(olderBody)
        XCTAssertEqual(lenient.facts.map(\.harness), [agentHarness, .codexCLI])
        XCTAssertEqual(lenient.skippedFacts, 1)

        let store = try UsageLedgerStore(path: path("importer.db")); defer { store.close() }
        try store.registerInstallation(installationID: "local", machineID: "fixture-machine", createdAtMs: 0)
        _ = PeerUsageExchange.importDocument(body: olderBody, store: store, localMachineID: "fixture-machine",
                                             nowMs: Self.instant + 3_600_000, machineLabel: "Fixture peer")
        XCTAssertEqual(try store.queryText("SELECT group_concat(harness, ',') FROM (SELECT harness FROM usage_fact ORDER BY harness)"),
                       "codexCLI,hermes")
    }
}
