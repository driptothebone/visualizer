import Foundation
import SQLite3
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// #177 C2: persistent day rollups.
///
/// A closed day's facts are lifted with C1's single lift definition
/// (`UsageLedgerLift`), resolved into projects exactly as a project query
/// resolves them (`UsageLedgerQueryEngine.projectCTEs`) and folded into
/// pre-summed rows (`Table`). A read folds those rows for its clean days plus
/// a live lift of everything else: today, dirty or unbuilt days, week facts,
/// and the facts of rows whose settings dependencies moved since they were
/// built. The live part and the rows share one projection
/// (`liveProjection`), so the two can never disagree about a value.
///
/// Writer side: plain-SQL triggers (no `vis_*` function, so an older build,
/// the backup merge's raw connection or `sqlite3` can still write) bump the
/// revision of every day and week an input can change, in the writer's own
/// transaction. `UsageLedgerStore.inTransaction` then rebuilds a bounded
/// number of dirty closed days before COMMIT (`flushRollups`), and the
/// ingestion lanes call `maintainRollups()` once per round for the rest.
///
/// Settings (project assignments and groups, self-hosted names and rates) are
/// not revisions: every row carries the dependency it was built with
/// (`proj_dep`, `sh_dep`), a read compares it with the CURRENT settings before
/// it trusts the row, and a stale row is excluded and its facts are lifted
/// live until the writer rebuilds exactly that profile's or model's rows.
///
/// Every table lives in Visualizer's own ledger, outside the numbered
/// migrations (`user_version` and the peer exchange stay unchanged).
enum UsageLedgerRollups {
    /// Bump with ANY change to the lift, the project resolution, the row
    /// projection, a table's columns or a trigger: a new format drops every
    /// row and recreates the triggers (an open in the current format only
    /// checks they exist, `rollupsInPlace`).
    // v3 versions allocation-page continuations as well as cleanup/discovery.
    // No older writer may interpret a partial projection as a complete fact.
    // v6 adds Usage reports' per-fact API price (`rpr`, `rpe`, `rpu`, #30).
    // v7 splits metered estimates and equivalents by price source (#63).
    // v8 keeps recorded zero authoritative in the report price columns (#79).
    // v9 includes nominal API-price estimates and token coverage.
    // v10 excludes CLI folder hints and combines unassigned usage across tools (#205).
    // v11 applies verified checkout aliases to local and shared usage (#205).
    // v12 replaces partial early Codex prices with whole-day estimates (#207).
    // v13 corrects misidentified flat-rate models across CLI peers (#207).
    // v14 refreshes peer usage when Git confirms or withdraws a project (#205).
    // v15 holds every fact, another machine's included, to verified names (#205).
    static let liftVersion = 15

    static var format: String { "schema\(UsageLedgerSchema.version)|lift\(liftVersion)|\(AccountingCalendar.identifier)" }

    /// The global inputs of every priced day: the price table and the owner
    /// history mapping (both fixed for a process), plus the format.
    private static let epochInputs: String = {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let mapping = (try? encoder.encode(OwnerHistoryMapping.current)).map { String(decoding: $0, as: UTF8.self) } ?? "none"
        return PricingProvenance.current.snapshotID + "\u{1f}" + mapping + "\u{1f}"
    }()
    private static let epochs: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 32
        return cache
    }()

    static var epoch: String {
        let format = format
        if let cached = epochs.object(forKey: format as NSString) { return cached as String }
        let value = CLILedgerText.sha256Hex(epochInputs + format)
        epochs.setObject(value as NSString, forKey: format as NSString)
        return value
    }

    static let counters = ["total_tokens", "input_tokens", "cache_read_tokens", "cache_write_tokens", "output_tokens",
                           "reasoning_tokens", "api_call_count", "tool_call_count", "active_milliseconds"]
    static let qualities: [MeasurementQuality] = [.exactSourceRecorded, .reconstructed, .estimated, .lowerBound, .unavailable]

    /// The summable measures of one fold row, in column order.
    /// Built from typed parts: one long `+` chain of literals and closures
    /// exceeds the macOS compiler's type-check time limit.
    static let measureColumns: [String] = {
        let counterColumns: [String] = counters.flatMap { ["s_\($0)", "c_\($0)"] }
        let moneyColumns: [String] = UsageLedgerLift.moneyKinds.flatMap { ["mo_\($0.rawValue)", "mf_\($0.rawValue)"] }
        let gapColumns: [String] = UsagePricingResolution.Gap.allCases.map { "g_\($0.rawValue)" }
        let pricingColumns: [String] = ["up", "npt", "ap", "ppu", "ppue", "ctx", "unk", "rpr", "rpe", "rpu", "ape", "apu", "rpt"]
        let priceSourceColumns: [String] = ["tool_estimate", "visualizer_estimate", "visualizer_equivalent", "unattributed_equivalent"]
        var columns: [String] = ["n"]
        columns.append(contentsOf: counterColumns)
        columns.append(contentsOf: ["t_min", "t_max"])
        columns.append(contentsOf: moneyColumns)
        columns.append(contentsOf: gapColumns)
        columns.append(contentsOf: pricingColumns)
        columns.append(contentsOf: priceSourceColumns)
        return columns
    }()

    /// The key columns every fold row offers the engine's predicates and
    /// groupings, in column order.
    static let rowKeyColumns = ["period_grain", "day_key", "week_key", "installation_id", "measurement_source", "harness",
                                "profile_id", "provider", "lift_model", "billing_class", "quality", "parent_session_id",
                                "child_session_id", "attributed_project", "allocated_repository", "mixed", "hour_key"]

    /// One persisted fold of a day's lifted facts. All share the measures;
    /// the keys decide which query shapes a table can answer.
    enum Table: String, CaseIterable {
        case cell = "usage_day_cell"
        case session = "usage_day_session"
        case alloc = "usage_day_alloc"
        case allocSession = "usage_day_alloc_session"
        case hour = "usage_day_hour"

        var sessions: Bool { self == .session || self == .allocSession }
        var allocates: Bool { self == .alloc || self == .allocSession }
        var hours: Bool { self == .hour }

        /// The grouping keys of a row. `primary_row` marks the one row per
        /// fact a query WITHOUT projects reads (a project query sees one row
        /// per matching attribution / assignment row, as the engine does).
        var keyColumns: [String] {
            var columns = ["day_key", "installation_id", "measurement_source", "harness", "profile_id", "provider", "lift_model",
                           "billing_class", "quality"]
            if sessions { columns += ["parent_session_id", "child_session_id"] }
            if hours { columns.append("hour_key") }
            columns.append("attributed_project")
            columns.append(allocates ? "allocated_repository" : "primary_row")
            return columns + ["mixed", "sh_key", "sh_model", "sh_dep", "proj_dep"]
        }

        static let integerKeys: Set<String> = ["primary_row", "mixed"]

        var createStatements: [String] {
            let keys = keyColumns.map { "\($0) \(Self.integerKeys.contains($0) ? "INTEGER" : "TEXT")" }
            let measures = UsageLedgerRollups.measureColumns.map { "\($0) INTEGER" }
            return [
                "CREATE TABLE IF NOT EXISTS c2.\(rawValue)(\((keys + measures).joined(separator: ", ")))",
                "CREATE INDEX IF NOT EXISTS c2.\(rawValue)_day ON \(rawValue)(day_key)",
                "CREATE INDEX IF NOT EXISTS c2.\(rawValue)_self_hosted ON \(rawValue)(sh_key) WHERE sh_key IS NOT NULL",
            ]
        }

        /// The row in the engine's fold shape (`rowKeyColumns` + measures).
        var rowProjection: String {
            let keys = UsageLedgerRollups.rowKeyColumns.map { column -> String in
                switch column {
                case "period_grain": return "'day' period_grain"
                case "week_key": return "NULL week_key"
                case "parent_session_id", "child_session_id": return sessions ? "r.\(column)" : "NULL \(column)"
                case "allocated_repository": return allocates ? "r.allocated_repository" : "NULL allocated_repository"
                case "hour_key": return hours ? "r.hour_key" : "NULL hour_key"
                default: return "r.\(column)"
                }
            }
            return (keys + UsageLedgerRollups.measureColumns.map { "r.\($0)" }).joined(separator: ", ")
        }
    }

    /// One fact row of a lift (or of the project relation over it) in the
    /// fold shape: the single definition both the persisted rows and a
    /// read's live part are built from. `allocates`: the row is one
    /// allocation share of its fact (`usage_input` of an allocating query).
    static func liveProjection(projects: Bool, allocates: Bool) -> String {
        func allocated(_ value: String) -> String {
            guard allocates else { return value }
            return "(\(value) / f.allocation_n + CASE WHEN f.allocation_ordinal < (\(value) % f.allocation_n) THEN 1 ELSE 0 END)"
        }
        var parts: [String] = []
        for column in rowKeyColumns {
            switch column {
            case "lift_model": parts.append("f.lift_model")
            case "attributed_project": parts.append(projects ? "f.attributed_project" : "NULL attributed_project")
            case "allocated_repository": parts.append(allocates ? "lower(f.allocated_repository) allocated_repository" : "NULL allocated_repository")
            case "mixed": parts.append(projects ? "CASE WHEN f.resolved_repo IS NULL AND json_array_length(f.eligible) > 1 THEN 1 ELSE 0 END mixed" : "NULL mixed")
            case "hour_key": parts.append("\(UsageLedgerGrouping.hour.sqlExpression) hour_key")
            default: parts.append("f.\(column)")
            }
        }
        parts.append("1 n")
        for counter in counters {
            parts.append("\(allocated("f." + counter)) s_\(counter)")
            parts.append("CASE WHEN f.\(counter) IS NOT NULL THEN 1 ELSE 0 END c_\(counter)")
        }
        parts += ["f.source_at_ms t_min", "f.source_at_ms t_max"]
        for kind in UsageLedgerLift.moneyKinds {
            let money = UsageLedgerLift.moneyColumn(kind)
            parts.append("\(allocated("COALESCE(\(money), 0)")) mo_\(kind.rawValue)")
            parts.append("CASE WHEN \(money) IS NOT NULL THEN 1 ELSE 0 END mf_\(kind.rawValue)")
        }
        for gap in UsagePricingResolution.Gap.allCases {
            parts.append("CASE WHEN \(UsageLedgerLift.Value.gap.column) = '\(gap.rawValue)' THEN 1 ELSE 0 END g_\(gap.rawValue)")
        }
        typealias V = UsageLedgerLift.Value
        parts += [
            "\(V.userPrice.column) up", "\(allocated(V.noPriceTokens.column)) npt", "\(allocated(V.apiPrice.column)) ap",
            "\(allocated(V.payPerUse.column)) ppu", "\(allocated(V.payPerUseEstimated.column)) ppue",
            "\(V.contextTier.column) ctx", "\(V.unknownPrice.column) unk",
            "\(allocated(V.reportRecorded.column)) rpr", "\(allocated(V.reportEstimated.column)) rpe",
            "\(allocated(V.reportReported.column)) rpu",
            "\(allocated(V.apiEstimated.column)) ape", "\(allocated(V.apiUnpriced.column)) apu",
            "\(allocated(V.reportUnpriced.column)) rpt",
            "\(allocated(V.toolEstimate.column)) tool_estimate",
            "\(allocated(V.visualizerEstimate.column)) visualizer_estimate",
            "\(allocated(V.visualizerEquivalent.column)) visualizer_equivalent",
            "\(allocated(V.unattributedEquivalent.column)) unattributed_equivalent",
        ]
        return parts.joined(separator: ", ")
    }

    // MARK: Dependencies

    /// The route key of a self-hosted fact `f` (its `sh_key`).
    static let routeKeySQL = "vis_self_hosted_key(f.installation_id, coalesce(f.profile_id,''), coalesce(f.child_session_id,''), f.model)"

    /// Everything a self-hosted fact's lifted values read beyond the fact
    /// and the epoch: the recorded route host and the complete current
    /// configuration for (host, model), `none` when absent.
    static func selfHostedDependencySQL(host: String, model: String) -> String {
        "json_array(\(host), \(model), vis_rollup_self_hosted(\(host), \(model)))"
    }

    /// What a Hermes profile's project resolution reads from the settings:
    /// every assignment row the engine's join matches for it, each with its
    /// group's members (or none). Binds the assignments JSON, then the
    /// groups JSON, exactly as the engine binds them.
    static func projectDependencySQL(profile: String) -> String {
        "(SELECT json_group_array(json_array(x.project, x.members)) FROM (SELECT pa.value project, pg.value members FROM json_each(?) pa "
            + "LEFT JOIN json_each(?) pg ON lower(pg.key) = lower(pa.value) WHERE lower(pa.key) = lower(\(profile)) ORDER BY 1, 2) x)"
    }

    static func register(on database: OpaquePointer, defaults: UserDefaults) throws {
        let hourResult = sqlite3_create_function_v2(database, "vis_accounting_hour", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, arguments in
            guard let context, let input = arguments?[0], sqlite3_value_type(input) != SQLITE_NULL,
                  let key = UsageHistoryHours.hourKey(at: Date(timeIntervalSince1970: Double(sqlite3_value_int64(input)) / 1000)) else {
                sqlite3_result_null(context)
                return
            }
            key.withCString { sqlite3_result_text(context, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        }, nil, nil, nil)
        guard hourResult == SQLITE_OK else { throw UsageLedgerError.invalidArgument("cannot register accounting hour function") }
        let result = sqlite3_create_function_v2(database, "vis_rollup_self_hosted", 2, SQLITE_UTF8, Unmanaged.passRetained(defaults).toOpaque(), { context, _, args in
            guard let args else { return }
            func text(_ value: OpaquePointer?) -> String { sqlite3_value_text(value).map { String(cString: $0) } ?? "" }
            let defaults = Unmanaged<UserDefaults>.fromOpaque(sqlite3_user_data(context)).takeUnretainedValue()
            var value = "none"
            if let configuration = SelfHostedModels.configuration(host: text(args[0]), model: text(args[1]), defaults: defaults) {
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                value = (try? encoder.encode(configuration)).map { String(decoding: $0, as: UTF8.self) } ?? "unreadable"
            }
            value.withCString { sqlite3_result_text(context, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        }, nil, nil, { pointer in if let pointer { Unmanaged<UserDefaults>.fromOpaque(pointer).release() } })
        guard result == SQLITE_OK else { throw UsageLedgerError.invalidArgument("could not register rollup functions") }
    }

    // MARK: Triggers (plain SQL)

    static let localSQL = "(SELECT value FROM ledger_metadata WHERE key = 'local_installation_id')"
    static let contentSQL = "UPDATE rollup_state SET value = CAST(value AS INTEGER) + 1 WHERE key = 'content_rev';"

    /// Bumps the day or week of the fact row `row` (NEW or OLD).
    static func bumpFact(_ row: String, local: Bool = true) -> String {
        let own = local ? "CASE WHEN \(row).installation_id = \(localSQL) THEN 1 ELSE 0 END" : "0"
        return "INSERT INTO usage_day_state(day_key, rev, local_rev) SELECT \(row).day_key, 1, \(own) WHERE \(row).period_grain = 'day' "
            + "ON CONFLICT(day_key) DO UPDATE SET rev = rev + 1, local_rev = local_rev + excluded.local_rev; "
            + "INSERT INTO usage_week_state(week_key, rev, local_rev) SELECT \(row).week_key, 1, \(own) WHERE \(row).period_grain = 'week' "
            + "ON CONFLICT(week_key) DO UPDATE SET rev = rev + 1, local_rev = local_rev + excluded.local_rev;"
    }

    /// Bumps the days and weeks of every fact `whereSQL` selects from
    /// `usage_fact f` for a local report recalculation only.
    static func bumpFacts(where whereSQL: String) -> String {
        "INSERT INTO usage_day_state(day_key, rev, local_rev) SELECT DISTINCT f.day_key, 1, 0 FROM usage_fact f WHERE f.period_grain = 'day' AND (\(whereSQL)) "
            + "ON CONFLICT(day_key) DO UPDATE SET rev = rev + 1; "
            + "INSERT INTO usage_week_state(week_key, rev, local_rev) SELECT DISTINCT f.week_key, 1, 0 FROM usage_fact f WHERE f.period_grain = 'week' AND (\(whereSQL)) "
            + "ON CONFLICT(week_key) DO UPDATE SET rev = rev + 1;"
    }

    /// The facts a session attribution value `value` (JSON) names.
    static func attributionFacts(_ value: String) -> String {
        "f.installation_id = json_extract(\(value),'$.installationID') AND f.profile_id = json_extract(\(value),'$.profileID') AND f.child_session_id = json_extract(\(value),'$.sessionID')"
    }

    /// The facts whose resolved repository a `git_verified.*` value names.
    static func gitProjectFacts(_ value: String) -> String {
        "lower(f.project_id) = lower(\(value))"
    }

    static let triggerNames: [String] = ["insert", "update", "delete"].flatMap { ["rollup_fact_\($0)", "rollup_money_\($0)"] }
        + ["rollup_metadata_before_insert", "rollup_metadata_update", "rollup_metadata_delete",
           "rollup_installation_insert", "rollup_installation_update", "rollup_installation_delete",
           "rollup_fee_insert", "rollup_fee_update", "rollup_fee_delete",
           "rollup_attribution_insert", "rollup_attribution_update", "rollup_attribution_delete"]

    static var triggerStatements: [String] {
        var out: [String] = []
        out.append("CREATE TEMP TRIGGER IF NOT EXISTS rollup_fact_insert AFTER INSERT ON main.usage_fact BEGIN \(bumpFact("NEW")) \(contentSQL) END")
        out.append("CREATE TEMP TRIGGER IF NOT EXISTS rollup_fact_update AFTER UPDATE ON main.usage_fact BEGIN \(bumpFact("OLD")) \(bumpFact("NEW")) \(contentSQL) END")
        out.append("CREATE TEMP TRIGGER IF NOT EXISTS rollup_fact_delete AFTER DELETE ON main.usage_fact BEGIN \(bumpFact("OLD")) \(contentSQL) END")
        for (operation, row) in [("insert", "NEW"), ("update", "NEW"), ("delete", "OLD")] {
            var body = ""
            for candidate in operation == "update" ? ["OLD", "NEW"] : [row] {
                let own = "CASE WHEN f.installation_id = \(localSQL) THEN 1 ELSE 0 END"
                body += "INSERT INTO usage_day_state(day_key, rev, local_rev) SELECT f.day_key, 1, \(own) FROM usage_fact f WHERE f.fact_id = \(candidate).fact_id AND f.period_grain = 'day' "
                    + "ON CONFLICT(day_key) DO UPDATE SET rev = rev + 1, local_rev = local_rev + excluded.local_rev; "
                    + "INSERT INTO usage_week_state(week_key, rev, local_rev) SELECT f.week_key, 1, \(own) FROM usage_fact f WHERE f.fact_id = \(candidate).fact_id AND f.period_grain = 'week' "
                    + "ON CONFLICT(week_key) DO UPDATE SET rev = rev + 1, local_rev = local_rev + excluded.local_rev; "
            }
            out.append("CREATE TEMP TRIGGER IF NOT EXISTS rollup_money_\(operation) AFTER \(operation.uppercased()) ON main.usage_money BEGIN \(body)\(contentSQL) END")
        }
        // Metadata: `INSERT OR REPLACE` fires no UPDATE or DELETE trigger, so
        // the replaced value is read in a BEFORE INSERT trigger.
        func dependent(_ key: String, _ value: String) -> String {
            bumpFactsIf("\(key) LIKE 'session_attribution.%'", attributionFacts(value))
                + bumpFactsIf("\(key) LIKE '\(GitProjectNames.verifiedPrefix)%'", gitProjectFacts(value), affectsPeer: true)
                + bumpFactsIf("\(key) LIKE '\(UsageLedgerMachineImport.namesMetadataPrefix)%'",
                              "f.installation_id = substr(\(key), \(UsageLedgerMachineImport.namesMetadataPrefix.count + 1))")
                + bumpFactsIf("\(key) LIKE 'git_alias.%'", "lower(f.project_id) = substr(\(key), 11) OR lower(f.project_id) = lower(\(value)) OR (f.harness = 'hermes' AND f.project_id IS NULL)")
                + bumpFactsIf("\(key) = 'git_only_project_cutoff_v1'", "1", affectsPeer: true)
                + "UPDATE rollup_state SET value = CAST(value AS INTEGER) + 1 WHERE key = 'sh_rev' AND \(key) LIKE 'self_hosted_%'; "
        }
        let relevant = "(KEY LIKE 'session_attribution.%' OR KEY LIKE 'git_project.%' OR KEY LIKE '\(GitProjectNames.verifiedPrefix)%' OR KEY LIKE 'git_alias.%' OR KEY = 'git_only_project_cutoff_v1' OR KEY LIKE 'self_hosted_%' OR KEY LIKE 't3_launcher.%' OR KEY LIKE 'machine_import.%')"
        let existing = "(SELECT m.value FROM ledger_metadata m WHERE m.key = NEW.key)"
        out.append("CREATE TEMP TRIGGER IF NOT EXISTS rollup_metadata_before_insert BEFORE INSERT ON main.ledger_metadata WHEN \(relevant.replacingOccurrences(of: "KEY", with: "NEW.key")) AND \(existing) IS NOT NEW.value BEGIN "
            + dependent("NEW.key", existing) + dependent("NEW.key", "NEW.value") + "\(contentSQL) END")
        out.append("CREATE TEMP TRIGGER IF NOT EXISTS rollup_metadata_update AFTER UPDATE ON main.ledger_metadata WHEN (\(relevant.replacingOccurrences(of: "KEY", with: "OLD.key")) OR \(relevant.replacingOccurrences(of: "KEY", with: "NEW.key"))) AND (OLD.key IS NOT NEW.key OR OLD.value IS NOT NEW.value) BEGIN "
            + dependent("OLD.key", "OLD.value") + dependent("NEW.key", "NEW.value") + "\(contentSQL) END")
        out.append("CREATE TEMP TRIGGER IF NOT EXISTS rollup_metadata_delete AFTER DELETE ON main.ledger_metadata WHEN \(relevant.replacingOccurrences(of: "KEY", with: "OLD.key")) BEGIN "
            + dependent("OLD.key", "OLD.value") + "\(contentSQL) END")
        for table in [("installation", "installation"), ("subscription_fee", "fee")] {
            for operation in ["insert", "update", "delete"] {
                out.append("CREATE TEMP TRIGGER IF NOT EXISTS rollup_\(table.1)_\(operation) AFTER \(operation.uppercased()) ON main.\(table.0) BEGIN \(contentSQL) END")
            }
        }
        // A write changes at most one projection row. Backfill of existing
        // metadata is a separate bounded phase, never a CREATE INDEX/AS scan.
        let isAttribution = "NEW.key LIKE 'session_attribution.%'"
        let project = "INSERT OR REPLACE INTO usage_rollup_attribution SELECT NEW.key, json_extract(NEW.value,'$.installationID'),json_extract(NEW.value,'$.profileID'),json_extract(NEW.value,'$.sessionID'),json_extract(NEW.value,'$.repositories'),json_extract(NEW.value,'$.installationID') || char(31) || json_extract(NEW.value,'$.profileID') || char(31) || json_extract(NEW.value,'$.sessionID');"
        out.append("CREATE TEMP TRIGGER IF NOT EXISTS rollup_attribution_insert AFTER INSERT ON main.ledger_metadata WHEN \(isAttribution) BEGIN \(project) END")
        out.append("CREATE TEMP TRIGGER IF NOT EXISTS rollup_attribution_update AFTER UPDATE ON main.ledger_metadata BEGIN DELETE FROM usage_rollup_attribution WHERE source_key=OLD.key; INSERT OR REPLACE INTO usage_rollup_attribution SELECT NEW.key,json_extract(NEW.value,'$.installationID'),json_extract(NEW.value,'$.profileID'),json_extract(NEW.value,'$.sessionID'),json_extract(NEW.value,'$.repositories'),json_extract(NEW.value,'$.installationID') || char(31) || json_extract(NEW.value,'$.profileID') || char(31) || json_extract(NEW.value,'$.sessionID') WHERE \(isAttribution); END")
        out.append("CREATE TEMP TRIGGER IF NOT EXISTS rollup_attribution_delete AFTER DELETE ON main.ledger_metadata BEGIN DELETE FROM usage_rollup_attribution WHERE source_key=OLD.key; END")
        return out
    }

    /// Git evidence changes whether the peer gets a project at all.
    /// Refresh only the periods that have matching local facts.
    static func bumpFactsIf(_ condition: String, _ facts: String, affectsPeer: Bool = false) -> String {
        let local = affectsPeer ? "CASE WHEN f.installation_id = \(localSQL) THEN 1 ELSE 0 END" : "0"
        let update = affectsPeer ? ", local_rev = local_rev + excluded.local_rev" : ""
        return "INSERT INTO usage_day_state(day_key, rev, local_rev) SELECT DISTINCT f.day_key, 1, \(local) FROM usage_fact f WHERE \(condition) AND f.period_grain = 'day' AND (\(facts)) "
            + "ON CONFLICT(day_key) DO UPDATE SET rev = rev + 1\(update); "
            + "INSERT INTO usage_week_state(week_key, rev, local_rev) SELECT DISTINCT f.week_key, 1, \(local) FROM usage_fact f WHERE \(condition) AND f.period_grain = 'week' AND (\(facts)) "
            + "ON CONFLICT(week_key) DO UPDATE SET rev = rev + 1\(update);"
    }

    /// Everything `ensureRollups` creates, removed (a backup snapshot).
    static var dropStatements: [String] {
        triggerNames.map { "DROP TRIGGER IF EXISTS \($0)" }
            + (Table.allCases.map(\.rawValue) + ["rollup_state", "usage_day_state", "usage_week_state", "usage_rollup_attribution"]).map { "DROP TABLE IF EXISTS \($0)" }
            + ["DROP INDEX IF EXISTS usage_fact_attribution_session"]
    }

    static let stateStatements = [
        "CREATE TABLE IF NOT EXISTS c2.rollup_state(key TEXT PRIMARY KEY, value TEXT)",
        "CREATE TABLE IF NOT EXISTS c2.usage_rollup_attribution(source_key TEXT PRIMARY KEY, installation TEXT, profile TEXT, session TEXT, repositories TEXT, lookup TEXT)",
        "CREATE INDEX IF NOT EXISTS c2.usage_rollup_attribution_lookup ON usage_rollup_attribution(lookup)",
        "CREATE TABLE IF NOT EXISTS c2.usage_day_state(day_key TEXT PRIMARY KEY, rev INTEGER NOT NULL, local_rev INTEGER NOT NULL, built_rev INTEGER, built_epoch TEXT)",
        "CREATE TABLE IF NOT EXISTS c2.usage_week_state(week_key TEXT PRIMARY KEY, rev INTEGER NOT NULL, local_rev INTEGER NOT NULL)",
    ]
}

/// Test and benchmark seams; the app never sets them.
@_spi(LedgerOracle) public enum UsageLedgerRollupControl {
    /// Reads ignore the rollups (the C1 engine: one full lift per read).
    @TaskLocal public static var readsDisabled = false
    /// The writer's clock for "which days are closed".
    @TaskLocal public static var now: Date? = nil
    /// Days (or scoped rebuilds) and milliseconds one transaction may spend.
    @TaskLocal public static var budget = Budget.standard
    /// Completed-period keys report an inexact discovery (no key).
    @TaskLocal public static var forcesInexactKeys = false
    /// Where project assignments, groups and archived profiles are read
    /// (`nil`: the standard defaults, as in the app).
    @TaskLocal public static var settings: Settings? = nil
    /// Called after a day's rows were deleted, before they are rebuilt.
    @TaskLocal public static var buildFault: (@Sendable (String) throws -> Void)? = nil

    /// A settings suite for `settings` (tests pass an isolated suite).
    public final class Settings: @unchecked Sendable {
        public let defaults: UserDefaults
        public init(_ defaults: UserDefaults) { self.defaults = defaults }
    }

    /// Real wall timings: whole transaction, rollup phase, COMMIT (ms).
    /// Opt-in only; production does not read a clock for this probe.
    @TaskLocal public static var transactionTiming: (@Sendable (Double, Double, Double) -> Void)? = nil

    /// Opt-in aggregate diagnostics; labels/digests only, never SQL values.
    @TaskLocal public static var phaseTiming: (@Sendable (String, Double) -> Void)? = nil

    /// The maintenance clock in nanoseconds (tests drive it; the app never sets it).
    @TaskLocal public static var clock: @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }

    public struct Budget: Sendable, Equatable {
        public var days: Int
        public var milliseconds: Double
        /// Facts one build step folds at most: a day is built in steps of
        /// whole facts, so the work between two deadline checks stays small.
        public var chunkFacts: Int
        public init(days: Int, milliseconds: Double, chunkFacts: Int = 4) {
            self.days = days; self.milliseconds = milliseconds; self.chunkFacts = chunkFacts
        }
        public static let standard = Budget(days: 8, milliseconds: 50)
    }
}

/// `UsageLedgerStore.withReadDeadline`'s context.
final class UsageLedgerRollupDeadline {
    let limit: UInt64
    let clock: @Sendable () -> UInt64
    init(limit: UInt64, clock: @escaping @Sendable () -> UInt64) { self.limit = limit; self.clock = clock }
}

/// The settings a ledger read resolves projects with: one source for both
/// engines, the rollups and the completed-period keys.
enum UsageLedgerSettings {
    static var defaults: UserDefaults { UsageLedgerRollupControl.settings?.defaults ?? .standard }
    static func assignments() -> [String: String] { UsageProjectAssignments.load(defaults: defaults) }
    static func groups() -> [String: [String]] { UsageProjectPreferences(defaults: defaults).groups }
    static func archived() -> Set<String> { UsageProfileArchive.load(defaults: defaults) }

    /// UserDefaults is not part of a SQLite read snapshot. This broad guard
    /// is compared only around a read, never put in a scoped period cache key.
    /// A settings change during assembly must not mint a reusable identity.
    static func reuseGuard(selfHostedDefaults: UserDefaults) -> String {
        CLILedgerText.sha256Hex([json(assignments()), json(normalized(groups())),
            archived().sorted().joined(separator: ","),
            selfHostedDefaults.data(forKey: SelfHostedModels.defaultsKey)?.base64EncodedString() ?? ""].joined(separator: "\u{1f}"))
    }

    /// The engine's group map: lower-cased names and members.
    static func normalized(_ groups: [String: [String]]) -> [String: [String]] {
        Dictionary(groups.map { ($0.key.lowercased(), $0.value.map { $0.lowercased() }) }, uniquingKeysWith: { first, _ in first })
    }

    static func json(_ value: Any) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("{}".utf8), as: UTF8.self)
    }
}

/// Why a statement inside a rollup read lifted its facts live, and the
/// shapes that did (for the PR's list and for tests).
public final class UsageLedgerRollupFallbacks: @unchecked Sendable {
    public static let shared = UsageLedgerRollupFallbacks()
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    func record(_ reason: String, shape: String) {
        lock.lock(); counts[reason + " " + shape, default: 0] += 1; lock.unlock()
        // A statement outside the read's window lifts inline exactly as in
        // C1; the counter holds only the inline lifts the rollups cause.
        if reason != "outsideWindow" { SettledWork.shared.add(.rollupLiveFallbacks) }
    }

    /// "reason shape" → count.
    public func snapshot() -> [String: Int] { lock.lock(); defer { lock.unlock() }; return counts }
}

/// `UsageLedgerStore.rollupDependencyMemo`'s storage.
final class UsageLedgerRollupMemo: @unchecked Sendable {
    static let shared = UsageLedgerRollupMemo()
    private let lock = NSLock()
    private var values: [String: String] = [:]
    func value(_ path: String) -> String? { lock.lock(); defer { lock.unlock() }; return values[path] }
    func set(_ path: String, _ value: String?) { lock.lock(); values[path] = value; lock.unlock() }
}

/// What one rollup read (`withLiftedWindow`) established in its snapshot.
final class UsageLedgerRollupRead {
    let window: UsageLedgerLift.Window
    /// True when some days of the window are served by rollup rows, so the
    /// TEMP lift holds only the live facts.
    let partial: Bool
    let assignments: [String: String]
    let groups: [String: [String]]
    let assignmentsJSON: String
    let groupsJSON: String
    /// (profile, the dependency its clean rows were built with) in the window.
    let profileDependencies: [(profile: String, dependency: String)]
    /// Profiles whose clean rows are stale under the read's settings: their
    /// rows are excluded and their facts are in the TEMP lift.
    let staleProfiles: Set<String>
    private let lock = NSLock()
    private var overrideMemo: [String: Bool] = [:]

    init(window: UsageLedgerLift.Window, partial: Bool, assignments: [String: String], groups: [String: [String]],
         profileDependencies: [(profile: String, dependency: String)], staleProfiles: Set<String>) {
        self.window = window
        self.partial = partial
        self.assignments = assignments
        self.groups = groups
        assignmentsJSON = UsageLedgerSettings.json(assignments)
        groupsJSON = UsageLedgerSettings.json(groups)
        self.profileDependencies = profileDependencies
        self.staleProfiles = staleProfiles
    }

    func memo(_ key: String, _ compute: () throws -> Bool) rethrows -> Bool {
        lock.lock(); let hit = overrideMemo[key]; lock.unlock()
        if let hit { return hit }
        let value = try compute()
        lock.lock(); overrideMemo[key] = value; lock.unlock()
        return value
    }
}

extension UsageLedgerStore {
    // MARK: - Writer: tables, triggers, flush

    /// Creates the tables and triggers on a writable open (inside one
    /// transaction), seeds the state of an existing ledger (every day
    /// unbuilt) and drops every row of another format.
    func ensureRollups() throws {
        // #150: an open of a ledger already in this format takes no write
        // lock (every ingestion round opens the store).
        if rollupsReadable() {
            for statement in UsageLedgerRollups.triggerStatements { try execute(statement) }
        }
        if rollupsInPlace() { rollupsReady = true; return }
        try inTransaction {
            for statement in UsageLedgerRollups.stateStatements { try execute(statement) }
            let stored = try rollupState("format")
            if stored != UsageLedgerRollups.format {
                for name in UsageLedgerRollups.triggerNames { try execute("DROP TRIGGER IF EXISTS \(name)") }
                for table in UsageLedgerRollups.Table.allCases { try execute("DROP TABLE IF EXISTS c2.\(table.rawValue)") }
                try execute("UPDATE usage_day_state SET built_rev = NULL, built_epoch = NULL")
                // Half-built days of the old format have no rows left to resume.
                try execute("DELETE FROM rollup_state WHERE key LIKE 'build.%' OR key LIKE 'attribution.%' OR key LIKE 'scan.%'")
                try execute("DELETE FROM usage_rollup_attribution")
            }
            for table in UsageLedgerRollups.Table.allCases { for statement in table.createStatements { try execute(statement) } }
            if stored == nil {
                for key in ["content_rev", "sh_rev", "sh_explained"] {
                    try withStatement("INSERT OR IGNORE INTO rollup_state VALUES (?, '0')") { try bind($0, 1, key); try stepToCompletion($0) }
                }
                let own = "max(CASE WHEN installation_id = \(UsageLedgerRollups.localSQL) THEN 1 ELSE 0 END)"
                try execute("INSERT OR IGNORE INTO usage_day_state(day_key, rev, local_rev) SELECT day_key, 1, \(own) FROM usage_fact WHERE period_grain = 'day' GROUP BY day_key")
                try execute("INSERT OR IGNORE INTO usage_week_state(week_key, rev, local_rev) SELECT week_key, 1, \(own) FROM usage_fact WHERE period_grain = 'week' GROUP BY week_key")
            }
            for statement in UsageLedgerRollups.triggerStatements { try execute(statement) }
            try setRollupState("format", UsageLedgerRollups.format)
        }
        rollupsReady = true
    }

    /// This build's format, every table, index and trigger present.
    private func rollupsInPlace() -> Bool {
        guard rollupsReadable() else { return false }
        let names = UsageLedgerRollups.triggerNames.map { ("trigger", $0) }
            + (UsageLedgerRollups.Table.allCases.map(\.rawValue) + ["rollup_state", "usage_day_state", "usage_week_state", "usage_rollup_attribution"]).map { ("table", $0) }
            + UsageLedgerRollups.Table.allCases.flatMap { [("index", $0.rawValue + "_day"), ("index", $0.rawValue + "_self_hosted")] }
            + [("index", "usage_rollup_attribution_lookup")]
        let found = (try? withStatement("SELECT type || ':' || name FROM c2.sqlite_master UNION ALL SELECT type || ':' || name FROM sqlite_temp_master") { statement -> Set<String> in
            var out = Set<String>()
            while try stepRow(statement) { if let name = columnText(statement, 0) { out.insert(name) } }
            return out
        }) ?? []
        return names.allSatisfy { found.contains("\($0.0):\($0.1)") }
    }

    func rollupState(_ key: String) throws -> String? {
        try withStatement("SELECT value FROM rollup_state WHERE key = ?") { statement in
            try bind(statement, 1, key)
            return try stepRow(statement) ? columnText(statement, 0) : nil
        }
    }

    private func setRollupState(_ key: String, _ value: String) throws {
        try withStatement("INSERT OR REPLACE INTO rollup_state VALUES (?, ?)") { statement in
            try bind(statement, 1, key); try bind(statement, 2, value); try stepToCompletion(statement)
        }
    }

    /// True when this ledger has rollups of this build's format (a reader
    /// on an older ledger, or one a different format wrote, reads live).
    func rollupsReadable() -> Bool {
        companionIsCurrent() && ((try? rollupState("format")) ?? nil) == UsageLedgerRollups.format
    }

    /// A self-hosted metadata write by THIS build: after its writer marked
    /// the days and weeks it changes, the `sh_rev` the trigger bumped is
    /// explained (an unexplained one invalidates every self-hosted day).
    func explainSelfHostedWrites(_ write: () throws -> Void) throws {
        guard rollupsReady else { return try write() }
        // Only this writer's own bumps are explained: an older writer's
        // earlier write stays unexplained until the flush applies it.
        let before = try rollupState("sh_rev")
        try write()
        try withStatement("UPDATE rollup_state SET value = (SELECT value FROM rollup_state WHERE key = 'sh_rev') WHERE key = 'sh_explained' AND value IS ?") { statement in
            try bind(statement, 1, before); try stepToCompletion(statement)
        }
    }

    /// The flush, after it marked every self-hosted day: all writes so far
    /// are explained.
    private func explainAllSelfHostedWrites() throws {
        try execute("UPDATE rollup_state SET value = (SELECT value FROM rollup_state WHERE key = 'sh_rev') WHERE key = 'sh_explained'")
    }

    /// Marks the days and weeks of the self-hosted facts one route key
    /// prices (`recordSelfHostedRoute`), own facts' peer revision included.
    func markSelfHostedRoute(installation: String, profile: String, session: String, model: String) throws {
        guard rollupsReady else { return }
        try markFacts(where: "f.billing_class = 'localSelfHosted' AND f.installation_id = ? AND coalesce(f.profile_id,'') = ? AND coalesce(f.child_session_id,'') = ? AND f.model = ?",
                      [.text(installation), .text(profile), .text(session), .text(model)])
    }

    /// Marks the days and weeks of the given facts (an imported peer price).
    func markFacts(installation: String, source: String, event: String) throws {
        guard rollupsReady else { return }
        try markFacts(where: "f.installation_id = ? AND f.measurement_source = ? AND f.source_event_id = ?",
                      [.text(installation), .text(source), .text(event)])
    }

    private func markFacts(where whereSQL: String, _ bindings: [UsageLedgerBinding]) throws {
        let own = "max(CASE WHEN f.installation_id = \(UsageLedgerRollups.localSQL) THEN 1 ELSE 0 END)"
        try withStatement("INSERT INTO usage_day_state(day_key, rev, local_rev) SELECT f.day_key, 1, \(own) FROM usage_fact f WHERE f.period_grain = 'day' AND \(whereSQL) GROUP BY f.day_key ON CONFLICT(day_key) DO UPDATE SET rev = rev + 1, local_rev = local_rev + excluded.local_rev") {
            try bindAll($0, bindings); try stepToCompletion($0)
        }
        try withStatement("INSERT INTO usage_week_state(week_key, rev, local_rev) SELECT f.week_key, 1, \(own) FROM usage_fact f WHERE f.period_grain = 'week' AND \(whereSQL) GROUP BY f.week_key ON CONFLICT(week_key) DO UPDATE SET rev = rev + 1, local_rev = local_rev + excluded.local_rev") {
            try bindAll($0, bindings); try stepToCompletion($0)
        }
    }

    /// One unit of rollup work: a whole day, or the rows of one Hermes
    /// profile or one self-hosted route key of a clean day whose settings
    /// dependency moved.
    enum RollupUnit: Hashable {
        case day(String)
        case discovery
        case profile(day: String, profile: String)
        case selfHosted(day: String, key: String)

        var day: String {
            switch self {
            case .discovery: return ""
            case .day(let day), .profile(let day, _), .selfHosted(let day, _): return day
            }
        }
    }

    /// Settings/revisions which can make persisted rows stale. A completed
    /// scan is only an optimization; readers always check current dependencies.
    private func rollupScanKey(includeRows: Bool = true) throws -> String {
        let timing = UsageLedgerRollupControl.phaseTiming
        let beganTiming = timing == nil ? 0 : DispatchTime.now().uptimeNanoseconds
        defer { if let timing { timing("dependencies", Double(DispatchTime.now().uptimeNanoseconds - beganTiming) / 1_000_000) } }
        return CLILedgerText.sha256Hex((try rollupState("sh_rev") ?? "") + "/" + (includeRows ? (try rollupState("rows_rev") ?? "") : "")
            + UsageLedgerSettings.json(UsageLedgerSettings.assignments())
            + UsageLedgerSettings.json(UsageLedgerSettings.normalized(UsageLedgerSettings.groups()))
            + (weeklyPriceDefaults.data(forKey: SelfHostedModels.defaultsKey)?.base64EncodedString() ?? ""))
    }

    /// Discovery itself is resumable work. Seek a bounded newest-first page,
    /// not a DISTINCT/ORDER BY over the entire history. The cursor and its input
    /// key commit with the scan; an interrupted page never advances the cursor.
    /// `.discovery` means a page was scanned but there is more to inspect.
    func pendingRollupUnits(today: String, limit: Int, deadline: UInt64? = nil) throws -> [RollupUnit] {
        let timing = UsageLedgerRollupControl.phaseTiming
        let beganTiming = timing == nil ? 0 : DispatchTime.now().uptimeNanoseconds
        defer { if let timing { timing("discovery", Double(DispatchTime.now().uptimeNanoseconds - beganTiming) / 1_000_000) } }

        var units: [RollupUnit] = []
        let observedRows = try rollupState("rows_rev") ?? ""
        if try rollupState("scan.rows_rev") != observedRows {
            // Check before returning a dirty day too: otherwise our next slice
            // could accidentally acknowledge an intervening external writer.
            try setRollupState("scan.key", "")
            try setRollupState("scan.rows_rev", observedRows)
            rollupDependencyMemo = nil
        }
        let fallbackSettings = try rollupScanKey(includeRows: false)
        try withStatement("SELECT day_key FROM usage_day_state s WHERE day_key < ? AND (built_rev IS NOT rev OR built_epoch IS NOT ?) AND NOT EXISTS (SELECT 1 FROM rollup_state r WHERE r.key='fallback.' || s.day_key AND r.value=CAST(s.rev AS TEXT) || '|' || ? || '|' || ?) ORDER BY day_key DESC LIMIT ?") { statement in
            try bindAll(statement, [.text(today), .text(UsageLedgerRollups.epoch), .text(UsageLedgerRollups.epoch), .text(fallbackSettings), .int64(Int64(limit))])
            while try stepRow(statement) { if let day = columnText(statement, 0) { units.append(.day(day)) } }
        }
        if !units.isEmpty { return units }
        let key = try rollupScanKey()
        if rollupDependencyMemo == key { return [] }
        let settingsKey = try rollupScanKey(includeRows: false)
        let rowsRevision = try rollupState("rows_rev") ?? ""
        // Own successful slices have current dependency tags, so they need not
        // rewind discovery to the beginning. An unrecognized other writer's
        // row revision DOES rewind it. This prevents quadratic rescans.
        let continuing = try rollupState("scan.key") == settingsKey && rollupState("scan.rows_rev") == rowsRevision
        let cursor = continuing ? Int64(try rollupState("scan.cursor") ?? "") ?? Int64.max : Int64.max
        let cursorDay = continuing ? (try rollupState("scan.day") ?? "9999-99-99") : "9999-99-99"
        let assignments = UsageLedgerSettings.json(UsageLedgerSettings.assignments())
        let groups = UsageLedgerSettings.json(UsageLedgerSettings.normalized(UsageLedgerSettings.groups()))
        let host = "coalesce((SELECT m.value FROM ledger_metadata m WHERE m.key = c.sh_key),'')"
        let sql = "SELECT c.rowid, c.day_key, c.profile_id, c.sh_key, "
            + "CASE WHEN c.harness='hermes' AND c.profile_id IS NOT NULL THEN c.proj_dep IS NOT \(UsageLedgerRollups.projectDependencySQL(profile: "c.profile_id")) ELSE 0 END, "
            + "CASE WHEN c.sh_key IS NOT NULL THEN c.sh_dep IS NOT \(UsageLedgerRollups.selfHostedDependencySQL(host: host, model: "c.sh_model")) ELSE 0 END, "
            + "s.built_rev IS s.rev AND s.built_epoch IS ? AND c.day_key < ? "
            + "FROM (SELECT rowid, * FROM usage_day_cell WHERE (day_key,rowid) < (?,?) ORDER BY day_key DESC,rowid DESC LIMIT 32) c LEFT JOIN usage_day_state s ON s.day_key=c.day_key ORDER BY c.day_key DESC,c.rowid DESC"
        var last = cursor, lastDay = cursorDay, rows = 0
        func scan() throws {
            try withStatement(sql) { statement in
                try bindAll(statement, [.text(assignments), .text(groups), .text(UsageLedgerRollups.epoch), .text(today), .text(cursorDay), .int64(cursor)])
                while try stepRow(statement) {
                    last = columnInt64(statement, 0) ?? last; lastDay = columnText(statement, 1) ?? lastDay; rows += 1
                    guard columnInt64(statement, 6) == 1, let day = columnText(statement, 1) else { continue }
                    if columnInt64(statement, 4) == 1, let profile = columnText(statement, 2) { units.append(.profile(day: day, profile: profile)) }
                    if columnInt64(statement, 5) == 1, let route = columnText(statement, 3) { units.append(.selfHosted(day: day, key: route)) }
                }
            }
        }
        if let deadline { try withReadDeadline(limit: deadline, clock: UsageLedgerRollupControl.clock, scan) } else { try scan() }
        try setRollupState("scan.key", settingsKey)
        try setRollupState("scan.rows_rev", rowsRevision)
        try setRollupState("scan.cursor", String(units.isEmpty ? last : cursor))
        try setRollupState("scan.day", units.isEmpty ? lastDay : cursorDay)
        if rows < 32 && units.isEmpty { rollupDependencyMemo = key; return [] }
        if units.isEmpty { return [.discovery] }
        return Array(Set(units)).sorted { $0.day > $1.day }.prefix(max(1, limit)).map { $0 }
    }

    /// The C1 lift materializes EVERY attribution on each call. Doing that
    /// per small fact-slice commit is still O(history). Backfill an indexed projection
    /// in 32-row slices; metadata triggers keep it exact thereafter, preserving
    /// duplicate attribution rows, NULLs, case and all arbitrary source keys.
    private func advanceAttributionProjection(deadline: UInt64, clock: @escaping @Sendable () -> UInt64) throws {
        let timing = UsageLedgerRollupControl.phaseTiming
        let beganTiming = timing == nil ? 0 : DispatchTime.now().uptimeNanoseconds
        defer { if let timing { timing("backfill", Double(DispatchTime.now().uptimeNanoseconds - beganTiming) / 1_000_000) } }

        let cursor = try rollupState("attribution.cursor") ?? ""
        let rows: [[UsageLedgerBinding]] = try withReadDeadline(limit: deadline, clock: clock) {
            try withStatement("WITH page AS MATERIALIZED (SELECT key, CASE WHEN key LIKE 'session_attribution.%' THEN value END value FROM ledger_metadata WHERE key>? ORDER BY key LIMIT 32) SELECT key,json_extract(value,'$.installationID'),json_extract(value,'$.profileID'),json_extract(value,'$.sessionID'),json_extract(value,'$.repositories'),json_extract(value,'$.installationID') || char(31) || json_extract(value,'$.profileID') || char(31) || json_extract(value,'$.sessionID'),value IS NOT NULL FROM page") { statement in
                try bind(statement, 1, cursor)
                var rows: [[UsageLedgerBinding]] = []
                while try stepRow(statement) { rows.append((0..<7).map { .text(columnText(statement, Int32($0))) }) }
                return rows
            }
        }
        try withStatement("INSERT OR REPLACE INTO usage_rollup_attribution VALUES (?,?,?,?,?,?)") { statement in
            for row in rows {
                guard case .text("1") = row[6] else { continue }
                sqlite3_reset(statement); sqlite3_clear_bindings(statement)
                try bindAll(statement, Array(row.prefix(6))); try stepToCompletion(statement)
            }
        }
        if case .text(let key) = rows.last?.first { try setRollupState("attribution.cursor", key ?? "") }
        if rows.count < 32 { try setRollupState("attribution.ready", "1") }
    }

    /// Runs inside the outermost write transaction, before COMMIT: explains
    /// or applies older writers' self-hosted writes, then builds pending
    /// closed days newest first within the budget, in steps of at most
    /// `Budget.chunkFacts` facts, so the clock is checked between small
    /// pieces of work (the first step always runs: progress is guaranteed).
    /// A failure rolls back only that step (the day stays dirty and is read
    /// live); the writer's own facts still commit.
    func flushRollups() {
        #if canImport(ObjectiveC)
        // Backfills may call many slices without returning to a run loop.
        // Bound Foundation's temporary JSON/hash objects to this transaction,
        // not to the lifetime of the whole backfill or caller thread.
        autoreleasepool { flushRollupSlice() }
        #else
        flushRollupSlice()
        #endif
    }

    private func flushRollupSlice() {
        guard rollupsReady, !isReadOnly, !rollupFlushing else { return }
        rollupYieldedLastFlush = false
        rollupFlushing = true
        defer { rollupFlushing = false }
        rollupStepsLastFlush = 0
        let budget = UsageLedgerRollupControl.budget
        let clock = UsageLedgerRollupControl.clock
        let today = AccountingCalendar.dayKey(for: UsageLedgerRollupControl.now ?? Date())
        let started = clock()
        let limit = started &+ UInt64(max(0, min(budget.milliseconds * 0.2, 1e12)) * 1_000_000)
        do {
            try execute("SAVEPOINT rollup_flush;")
            do {
                var explanationSteps = 0
                while try rollupState("attribution.ready") != "1", explanationSteps < budget.days, clock() < limit {
                    do {
                        try advanceAttributionProjection(deadline: limit, clock: clock)
                    } catch {
                        // The interrupted statement is read-only, so earlier
                        // pages are still valid. Commit those pages, not a
                        // rollback of the whole backfill on its last page.
                        if clock() >= limit { rollupYieldedLastFlush = true; break }
                        throw error
                    }
                    explanationSteps += 1
                }
                // The source projection must be complete before any day is
                // labelled built. Pending days continue to read from raw facts.
                guard try rollupState("attribution.ready") == "1" else {
                    if clock() >= limit { rollupYieldedLastFlush = true }
                    try execute("RELEASE rollup_flush;")
                    rollupStepsLastFlush = explanationSteps
                    return
                }
                while try rollupState("sh_rev") != (try rollupState("sh_explained")), explanationSteps < budget.days, clock() < limit {
                    // Unknown older writers: mark by bounded fact-id pages,
                    // including weeks and open/unbuilt days. Do not acknowledge
                    // sh_rev until every page of that revision was applied.
                    let revision = try rollupState("sh_rev") ?? ""
                    let cursor = try rollupState("explain.rev") == revision ? Int64(try rollupState("explain.cursor") ?? "") ?? 0 : 0
                    let ids = try withStatement("SELECT fact_id FROM usage_fact WHERE fact_id > ? ORDER BY fact_id LIMIT 32") { statement -> [Int64] in
                        try bindInt64(statement, 1, cursor)
                        var ids: [Int64] = []
                        while try stepRow(statement) { if let id = columnInt64(statement, 0) { ids.append(id) } }
                        return ids
                    }
                    if let last = ids.last {
                        try execute(UsageLedgerRollups.bumpFacts(where: "f.billing_class = 'localSelfHosted' AND f.fact_id > \(cursor) AND f.fact_id <= \(last)"))
                        try setRollupState("explain.rev", revision)
                        try setRollupState("explain.cursor", String(last))
                    }
                    if ids.count < 32 { try explainAllSelfHostedWrites() }
                    explanationSteps += 1
                }
                var completed = 0, steps = explanationSteps
                while completed < budget.days && steps < budget.days && clock() < limit {
                    let queue: [RollupUnit]
                    do { queue = try pendingRollupUnits(today: today, limit: 1, deadline: limit) } catch {
                        if clock() >= limit { rollupYieldedLastFlush = true; break }
                        throw error
                    }
                    guard let unit = queue.first else { break }
                    if case .discovery = unit { steps += 1; continue }
                    // Discovery may use the entire slice. Never start a first
                    // build step just because no other step ran yet.
                    guard clock() < limit else { rollupYieldedLastFlush = true; break }
                    let unitStarted = clock()
                    try execute("SAVEPOINT rollup_unit;")
                    var outcome: RollupStep
                    do {
                        outcome = try buildRollup(unit, budget: budget, clock: clock, deadline: limit)
                        try withStatement("DELETE FROM rollup_state WHERE key=?") { statement in
                            try bind(statement, 1, "retry.\(unit.day)"); try stepToCompletion(statement)
                        }
                        try execute("RELEASE rollup_unit;")
                    } catch {
                        _ = try? execute("ROLLBACK TO rollup_unit;")
                        _ = try? execute("RELEASE rollup_unit;")
                        if clock() >= limit {
                            if case .day(let day) = unit {
                                // A read whose fan-out cannot finish even at one
                                // fact must not starve unrelated older days. The
                                // fallback is revision/epoch/settings-scoped;
                                // readers still exclude this ENTIRE dirty day.
                                // A late unit may have received only a few
                                // microseconds after prior work/discovery. That
                                // is NOT evidence the unit itself is unbounded.
                                guard unitStarted - started <= (limit - started) / 4 else {
                                    rollupYieldedLastFlush = true
                                    break
                                }
                                let chunk = Int(try rollupState("chunk") ?? "") ?? budget.chunkFacts
                                if chunk > 1 {
                                    try setRollupState("chunk", String(max(1, chunk / 2)))
                                } else {
                                    let key = try fallbackIdentity(day: day)
                                    let attemptKey = "retry.\(day)"
                                    let parts = (try rollupState(attemptKey) ?? "").split(separator: "#")
                                    let attempts = parts.first.map(String.init) == key ? (parts.last.flatMap { Int($0) } ?? 0) + 1 : 1
                                    try setRollupState(attemptKey, "\(key)#\(attempts)")
                                    if attempts >= 3 { try setRollupState("fallback.\(day)", key) }
                                }
                                rollupYieldedLastFlush = true
                                break
                            }
                            // LIMIT bounds matches, not rows searched. An
                            // unproven scope must not retry an unbounded scan:
                            // hand its day to the resumable fact-id builder.
                            try withStatement("UPDATE usage_day_state SET built_rev=NULL WHERE day_key=?") { statement in
                                try bind(statement, 1, unit.day); try stepToCompletion(statement)
                            }
                            outcome = .escalated
                        } else { break }
                    }
                    steps += 1
                    rollupDependencyMemo = nil
                    // These rows were rebuilt under this writer's current
                    // settings. Keep the scan cursor, acknowledge our own write.
                    try setRollupState("scan.rows_rev", try rollupState("rows_rev") ?? "")
                    if case .completed = outcome { completed += 1 }
                }
                if steps == 0 && clock() >= limit { rollupYieldedLastFlush = true }
                if completed > 0 { SettledWork.shared.add(.rollupDaysBuilt, completed) }
                try execute("RELEASE rollup_flush;")
                rollupStepsLastFlush = steps
            } catch {
                if clock() >= limit { rollupYieldedLastFlush = true }
                _ = try? execute("ROLLBACK TO rollup_flush;")
                _ = try? execute("RELEASE rollup_flush;")
                rollupDependencyMemo = nil
            }
        } catch {
            rollupDependencyMemo = nil
        }
    }

    /// Idle maintenance: one bounded transaction when closed days are
    /// pending (the midnight rollover, the first build, an epoch or settings
    /// change). Returns the units or build steps advanced; 0 and no
    /// transaction when idle.
    @discardableResult
    public func maintainRollups(now: Date = Date()) throws -> Int {
        guard rollupsReady, !isReadOnly, isAutocommitting else { return 0 }
        return try UsageLedgerRollupControl.$now.withValue(UsageLedgerRollupControl.now ?? now) {
            let today = AccountingCalendar.dayKey(for: UsageLedgerRollupControl.now ?? now)
            let unexplained = try rollupState("sh_rev") != (try rollupState("sh_explained"))
            let fallbackSettings = try rollupScanKey(includeRows: false)
            let dirty = try withStatement("SELECT EXISTS(SELECT 1 FROM usage_day_state s WHERE day_key < ? AND (built_rev IS NOT rev OR built_epoch IS NOT ?) AND NOT EXISTS (SELECT 1 FROM rollup_state r WHERE r.key='fallback.' || s.day_key AND r.value=CAST(s.rev AS TEXT) || '|' || ? || '|' || ?))") { statement -> Bool in
                try bindAll(statement, [.text(today), .text(UsageLedgerRollups.epoch), .text(UsageLedgerRollups.epoch), .text(fallbackSettings)])
                _ = try stepRow(statement); return columnInt64(statement, 0) == 1
            }
            let scanKey = try rollupScanKey()
            let attributionPending = try rollupState("attribution.ready") != "1"
            guard attributionPending || unexplained || dirty || rollupDependencyMemo != scanKey else { return 0 }
            rollupStepsLastFlush = 0
            rollupYieldedLastFlush = false
            try inTransaction {}
            // A deadline yield before the first completed unit is NOT idle.
            // Return a continuation token so cold I/O/discovery can resume.
            return rollupYieldedLastFlush ? max(1, rollupStepsLastFlush) : rollupStepsLastFlush
        }
    }

    /// #233: maintenance transactions, one after another, until no finished
    /// day is pending or `seconds` have passed. Each transaction keeps its
    /// own bound (`Budget.standard`: 8 units or a 10 ms slice), so writers
    /// never wait longer than before. One transaction per ingest round
    /// folded about 4 facts: the Mini's ledger (25k facts) had 2 of 214
    /// finished days built, so every history/report read lifted the other
    /// 212 days live, every minute. Looping drains such a backlog within
    /// minutes of a first launch, a midnight or a new source.
    @discardableResult
    public func maintainRollups(now: Date = Date(), forAtMost seconds: TimeInterval) throws -> Int {
        let until = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(0, min(seconds, 60)) * 1_000_000_000)
        var total = 0
        repeat {
            let steps = try maintainRollups(now: now)
            total += steps
            if steps == 0 { break }
        } while DispatchTime.now().uptimeNanoseconds < until
        return total
    }

    private func fallbackIdentity(day: String) throws -> String {
        let revision = try withStatement("SELECT rev FROM usage_day_state WHERE day_key=?") { statement -> Int64 in
            try bind(statement, 1, day)
            return try stepRow(statement) ? (columnInt64(statement, 0) ?? 0) : 0
        }
        return "\(revision)|\(UsageLedgerRollups.epoch)|\(try rollupScanKey(includeRows: false))"
    }

    enum RollupStep { case completed, advanced, escalated }

    /// One step of one unit: a day is folded `chunk` facts at a time (its
    /// progress is a `build.<day>` row of `rollup_state`, valid only for the
    /// day revision and epoch it was made at, and the day is read live until
    /// its last step sets `built_rev`); a scoped unit is one step, or hands
    /// its day to the stepped build when its facts exceed a step.
    private func buildRollup(_ unit: RollupUnit, budget: UsageLedgerRollupControl.Budget, clock: @escaping @Sendable () -> UInt64, deadline: UInt64) throws -> RollupStep {
        let timing = UsageLedgerRollupControl.phaseTiming
        let beganTiming = timing == nil ? 0 : DispatchTime.now().uptimeNanoseconds
        defer { if let timing { timing("unit", Double(DispatchTime.now().uptimeNanoseconds - beganTiming) / 1_000_000) } }

        let day = unit.day
        let began = clock()
        let cap = max(1, budget.chunkFacts)
        let chunk = min(cap, max(1, Int(try rollupState("chunk") ?? "") ?? cap))
        var factScope = "", rowScope = "", scopeBindings: [UsageLedgerBinding] = []
        switch unit {
        case .day: break
        case .discovery: return .advanced
        case .profile(_, let profile):
            factScope = " AND f.harness = 'hermes' AND f.profile_id = ?"; rowScope = " AND harness = 'hermes' AND profile_id = ?"
            scopeBindings = [.text(profile)]
        case .selfHosted(_, let key):
            factScope = " AND f.billing_class = 'localSelfHosted' AND \(UsageLedgerRollups.routeKeySQL) = ?"; rowScope = " AND sh_key = ?"
            scopeBindings = [.text(key)]
        }
        var isDay = false
        if case .day = unit { isDay = true }
        let progressKey = "build.\(day)"
        let revision = try withStatement("SELECT rev FROM usage_day_state WHERE day_key = ?") { statement -> Int64 in
            try bind(statement, 1, day)
            return try stepRow(statement) ? (columnInt64(statement, 0) ?? 0) : 0
        }
        // Every row of one build is made under the same project and
        // self-hosted settings: a settings change restarts a half-built day.
        let settings = CLILedgerText.sha256Hex(UsageLedgerSettings.json(UsageLedgerSettings.assignments()) + "\u{1f}"
            + UsageLedgerSettings.json(UsageLedgerSettings.normalized(UsageLedgerSettings.groups())) + "\u{1f}"
            + (weeklyPriceDefaults.data(forKey: SelfHostedModels.defaultsKey)?.base64EncodedString() ?? ""))
        var cursor: Int64 = 0
        var upper = Int64.max
        var facts = 0
        var phase = 0, offset = 0
        var continuingAllocation = false
        if isDay {
            if let record = try rollupState(progressKey) {
                let parts = record.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                // A page belongs to exactly this revision/settings and fact range.
                if (parts.count == 4 || parts.count == 7), parts[0] == String(revision), parts[1] == UsageLedgerRollups.epoch, parts[2] == settings,
                   let saved = Int64(parts[3]) {
                    cursor = saved
                    if parts.count == 7, let end = Int64(parts[4]), let p = Int(parts[5]), let o = Int(parts[6]),
                       end > cursor, (0...1).contains(p), o >= 0 {
                        upper = end; phase = p; offset = o; continuingAllocation = true
                    }
                }
            }
            if continuingAllocation {
                // The exact upper bound is durable: adaptive chunk changes cannot
                // change the window halfway through a fact's allocation pages.
                facts = 1
            } else {
                try withStatement("SELECT max(fact_id), count(*) FROM (SELECT f.fact_id FROM usage_fact f WHERE f.period_grain = 'day' AND f.day_key = ? AND f.fact_id > ? ORDER BY f.fact_id LIMIT ?)") { statement in
                    try bindAll(statement, [.text(day), .int64(max(0, cursor)), .int64(Int64(chunk))])
                    _ = try stepRow(statement)
                    upper = columnInt64(statement, 0) ?? cursor
                    facts = Int(columnInt64(statement, 1) ?? 0)
                }
            }
        } else {
            let count = try withReadDeadline(limit: deadline, clock: clock) {
                try withStatement("SELECT count(*) FROM (SELECT 1 FROM usage_fact f WHERE f.period_grain = 'day' AND f.day_key = ?\(factScope) LIMIT \(chunk + 1))") { statement -> Int in
                    try bindAll(statement, [.text(day)] + scopeBindings)
                    _ = try stepRow(statement)
                    return Int(columnInt64(statement, 0) ?? 0)
                }
            }
            if count > chunk {
                // The day goes dirty; its stepped build replaces the scoped one.
                try withStatement("UPDATE usage_day_state SET built_rev = NULL WHERE day_key = ?") { statement in
                    try bind(statement, 1, day); try stepToCompletion(statement)
                }
                return .escalated
            }
            facts = count
        }
        if cursor <= 0 && !continuingAllocation {
            // Deletion is work too. Bound every table's delete, retain the
            // dirty marker and a durable cleanup phase until no old row is
            // left. A fault rolls back this slice, not prior committed slices.
            if isDay {
                try withStatement("UPDATE usage_day_state SET built_rev = NULL WHERE day_key = ?") { statement in
                    try bind(statement, 1, day); try stepToCompletion(statement)
                }
            }
            var remaining = false
            for table in UsageLedgerRollups.Table.allCases {
                let ids = try withReadDeadline(limit: deadline, clock: clock) {
                    try withStatement("SELECT rowid FROM \(table.rawValue) WHERE day_key = ?\(rowScope) LIMIT \(chunk + 1)") { statement -> [Int64] in
                        try bindAll(statement, [.text(day)] + scopeBindings)
                        var ids: [Int64] = []
                        while try stepRow(statement) { if let id = columnInt64(statement, 0) { ids.append(id) } }
                        return ids
                    }
                }
                remaining = remaining || ids.count > chunk
                // All potentially long searching is READ ONLY and can be
                // interrupted. The mutating statement only seeks known rowids.
                if !ids.isEmpty { try execute("DELETE FROM \(table.rawValue) WHERE rowid IN (\(ids.prefix(chunk).map(String.init).joined(separator: ",")))") }
            }
            try UsageLedgerRollupControl.buildFault?(day)
            if remaining {
                if !isDay {
                    // A small fact scope can still have many allocation rows.
                    // Continue as a dirty, stepped day rather than deleting it
                    // in an unbounded scoped transaction.
                    try withStatement("UPDATE usage_day_state SET built_rev = NULL WHERE day_key = ?") { statement in
                        try bind(statement, 1, day); try stepToCompletion(statement)
                    }
                    return .escalated
                }
                try setRollupState(progressKey, "\(revision)|\(UsageLedgerRollups.epoch)|\(settings)|-1")
                return .advanced
            }
            cursor = 0
        } else {
            try UsageLedgerRollupControl.buildFault?(day)
        }
        try execute("INSERT INTO rollup_state VALUES ('rows_rev', '1') ON CONFLICT(key) DO UPDATE SET value = CAST(value AS INTEGER) + 1")
        if facts > 0 {
            let assignments = UsageLedgerSettings.json(UsageLedgerSettings.assignments())
            let groups = UsageLedgerSettings.json(UsageLedgerSettings.normalized(UsageLedgerSettings.groups()))
            for allocates in [false, true] {
                if phase == 1 && !allocates { continue }
                let pageOffset = (allocates ? 1 : 0) == phase ? offset : 0
                var ctes = UsageLedgerLift.ctes(where: "WHERE f.period_grain = 'day' AND f.day_key = ?\(factScope) AND f.fact_id > ? AND f.fact_id <= ?", projects: true)
                ctes = ctes.map { $0 == UsageLedgerLift.attributionsSQL
                    ? "lift_attributions AS (SELECT installation,profile,session,repositories,lookup FROM usage_rollup_attribution)" : $0 }
                // Evaluate group membership once per attribution row, not once
                // per share and per projected measure after fan-out.
                ctes += UsageLedgerQueryEngine.projectCTEs(lift: UsageLedgerLift.inlineSource, allocates: allocates).map {
                    $0.replacingOccurrences(of: " AS (", with: " AS MATERIALIZED (")
                }
                let host = "f.lift_host"
                var extra = [
                    "CASE WHEN f.billing_class = 'localSelfHosted' THEN \(UsageLedgerRollups.routeKeySQL) END sh_key",
                    "CASE WHEN f.billing_class = 'localSelfHosted' THEN f.model END sh_model",
                    "CASE WHEN f.billing_class = 'localSelfHosted' THEN \(UsageLedgerRollups.selfHostedDependencySQL(host: host, model: "f.model")) END sh_dep",
                    "CASE WHEN f.harness = 'hermes' THEN \(UsageLedgerRollups.projectDependencySQL(profile: "f.profile_id")) END proj_dep",
                ]
                if !allocates { extra.append("CASE WHEN row_number() OVER (PARTITION BY f.fact_id ORDER BY f.attributed_project, f.assigned, f.members, f.touched) = 1 THEN 1 ELSE 0 END primary_row") }
                let projection = "WITH \(ctes.joined(separator: ", ")) SELECT \(UsageLedgerRollups.liveProjection(projects: true, allocates: allocates)), \(extra.joined(separator: ", ")) FROM usage_input f"
                // Page the complete projection, including window allocations.
                // LIMIT is outside the window functions: shares/primary_row are
                // computed over the whole fact, never independently per page.
                // ORDER BY every projected column provides a stable multiset
                // order (identical ties are interchangeable). Persist the offset
                // with the folds in the SAME savepoint/transaction.
                let stageCap = 64
                var names: [String] = []
                let rows: [[UsageLedgerBinding]] = try withReadDeadline(limit: deadline, clock: clock) {
                    try withStatement(projection + " ORDER BY " + (1...(UsageLedgerRollups.rowKeyColumns.count + UsageLedgerRollups.measureColumns.count + extra.count)).map(String.init).joined(separator: ",") + " LIMIT \(stageCap + 1) OFFSET \(pageOffset)") { statement in
                        try bindAll(statement, [.text(day)] + scopeBindings + [.int64(cursor), .int64(upper)] + [.text(assignments), .text(groups), .text(assignments), .text(groups)])
                        let columns = sqlite3_column_count(statement)
                        names = (0..<columns).map { String(cString: sqlite3_column_name(statement, $0)) }
                        var rows: [[UsageLedgerBinding]] = []
                        while try stepRow(statement) {
                            rows.append((0..<columns).map { index in
                                if sqlite3_column_type(statement, index) == SQLITE_INTEGER { return .int64(columnInt64(statement, index)) }
                                return .text(columnText(statement, index))
                            })
                        }
                        return rows
                    }
                }
                guard clock() < deadline else { throw UsageLedgerError.invalidArgument("rollup slice deferred; read live") }
                if rows.count > stageCap && !isDay {
                    // Scoped slices have no continuation identity: escalate to
                    // the durable day builder before writing any partial page.
                    try withStatement("UPDATE usage_day_state SET built_rev=NULL WHERE day_key=?") { statement in
                        try bind(statement, 1, day); try stepToCompletion(statement)
                    }
                    return .escalated
                }
                try execute("DROP TABLE IF EXISTS temp.vis_rollup_stage")
                try execute("CREATE TEMP TABLE vis_rollup_stage(\(names.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",")))")
                let placeholders = Array(repeating: "?", count: names.count).joined(separator: ",")
                try withStatement("INSERT INTO vis_rollup_stage VALUES (\(placeholders))") { statement in
                    for row in rows.prefix(stageCap) {
                        sqlite3_reset(statement); sqlite3_clear_bindings(statement)
                        try bindAll(statement, row); try stepToCompletion(statement)
                    }
                }
                for table in UsageLedgerRollups.Table.allCases where table.allocates == allocates {
                    let keys = table.keyColumns.joined(separator: ", ")
                    let measures = UsageLedgerRollups.measureColumns.map { column -> String in
                        column == "t_min" ? "min(t_min)" : column == "t_max" ? "max(t_max)" : "sum(\(column))"
                    }
                    try execute("INSERT INTO \(table.rawValue)(\(keys), \(UsageLedgerRollups.measureColumns.joined(separator: ", "))) SELECT \(keys), \(measures.joined(separator: ", ")) FROM temp.vis_rollup_stage GROUP BY \(keys)")
                }
                try execute("DROP TABLE temp.vis_rollup_stage")
                if rows.count > stageCap {
                    try setRollupState(progressKey, "\(revision)|\(UsageLedgerRollups.epoch)|\(settings)|\(cursor)|\(upper)|\(allocates ? 1 : 0)|\(pageOffset + stageCap)")
                    return .advanced
                }
            }
        }
        // Step size follows what this step cost against the budget.
        let spent = Double(clock() &- began) / 1_000_000
        var next = chunk
        if spent * 4 > budget.milliseconds { next = max(1, chunk / 2) } else if facts >= chunk, spent * 16 < budget.milliseconds { next = min(cap, chunk * 2) }
        if next != chunk { try setRollupState("chunk", String(next)) }
        guard isDay else { return .completed }
        let more = try withStatement("SELECT EXISTS(SELECT 1 FROM usage_fact f WHERE f.period_grain = 'day' AND f.day_key = ? AND f.fact_id > ?)") { statement -> Bool in
            try bindAll(statement, [.text(day), .int64(upper)])
            _ = try stepRow(statement)
            return (columnInt64(statement, 0) ?? 0) != 0
        }
        if more && facts > 0 {
            try setRollupState(progressKey, "\(revision)|\(UsageLedgerRollups.epoch)|\(settings)|\(upper)")
            return .advanced
        }
        try withStatement("UPDATE usage_day_state SET built_rev = rev, built_epoch = ? WHERE day_key = ?") { statement in
            try bindAll(statement, [.text(UsageLedgerRollups.epoch), .text(day)]); try stepToCompletion(statement)
        }
        try withStatement("DELETE FROM rollup_state WHERE key = ?") { statement in
            try bind(statement, 1, progressKey); try stepToCompletion(statement)
        }
        return .completed
    }

    /// `clearUsageHistory`: no fact is left, so every row goes and every
    /// day is built (empty) at its current revision.
    func clearRollups() throws {
        guard rollupsReady else { return }
        for table in UsageLedgerRollups.Table.allCases { try execute("DELETE FROM \(table.rawValue) WHERE 1") }
        try execute("DELETE FROM rollup_state WHERE key LIKE 'build.%'")
        try execute("INSERT INTO rollup_state VALUES ('rows_rev', '1') ON CONFLICT(key) DO UPDATE SET value = CAST(value AS INTEGER) + 1")
        try withStatement("UPDATE usage_day_state SET built_rev = rev, built_epoch = ? WHERE 1") { statement in
            try bindAll(statement, [.text(UsageLedgerRollups.epoch)]); try stepToCompletion(statement)
        }
    }

    // MARK: - Reader: what a read may take from the rollups

    /// Inside `withLiftedWindow`'s TEMP writes: the window's clean days and
    /// the stale rows to exclude, as TEMP tables, and the matching live
    /// selection for the TEMP lift. `nil`: this read lifts everything (C1).
    func prepareRollupRead(_ window: UsageLedgerLift.Window, assignments explicitAssignments: [String: String]? = nil,
                           groups explicitGroups: [String: [String]]? = nil) throws -> (read: UsageLedgerRollupRead, liveSQL: String, liveAllSQL: String)? {
        // The read's settings: the caller's explicit maps (the history
        // document's), else the current settings, read before any reuse.
        let assignments = explicitAssignments ?? UsageLedgerSettings.assignments()
        let groups = UsageLedgerSettings.normalized(explicitGroups ?? UsageLedgerSettings.groups())
        guard !UsageLedgerRollupControl.readsDisabled, rollupsReadable() else {
            return (UsageLedgerRollupRead(window: window, partial: false, assignments: assignments, groups: groups,
                                          profileDependencies: [], staleProfiles: []), "", "1")
        }
        for statement in ["CREATE TEMP TABLE vis_rollup_clean(day_key TEXT PRIMARY KEY)",
                          "CREATE TEMP TABLE vis_rollup_sh(day_key TEXT, sh_key TEXT, PRIMARY KEY(day_key, sh_key))",
                          "CREATE TEMP TABLE vis_rollup_proj(profile_id TEXT PRIMARY KEY)"] {
            try withStatement(statement) { try stepToCompletion($0) }
        }
        try withStatement("INSERT INTO temp.vis_rollup_clean SELECT day_key FROM c2.usage_day_state WHERE day_key BETWEEN ? AND ? AND built_rev = rev AND built_epoch = ?") { statement in
            try bindAll(statement, [.text(window.dayFrom), .text(window.dayTo), .text(UsageLedgerRollups.epoch)])
            try stepToCompletion(statement)
        }
        let cleanDays = try withStatement("SELECT count(*) FROM temp.vis_rollup_clean") { statement -> Int in
            _ = try stepRow(statement); return Int(columnInt64(statement, 0) ?? 0)
        }
        let read: UsageLedgerRollupRead
        if cleanDays > 0 {
            let unexplained = try rollupState("sh_rev") != (try rollupState("sh_explained"))
            let host = "coalesce((SELECT m.value FROM main.ledger_metadata m WHERE m.key = c.sh_key),'')"
            let current = unexplained ? "" : " AND c.sh_dep IS NOT \(UsageLedgerRollups.selfHostedDependencySQL(host: host, model: "c.sh_model"))"
            try withStatement("INSERT OR IGNORE INTO temp.vis_rollup_sh SELECT c.day_key, c.sh_key FROM (SELECT DISTINCT day_key, sh_key, sh_model, sh_dep FROM c2.usage_day_cell WHERE day_key IN (SELECT day_key FROM temp.vis_rollup_clean) AND sh_key IS NOT NULL) c WHERE 1\(current)") {
                try stepToCompletion($0)
            }
            var dependencies: [(String, String)] = [], stale = Set<String>()
            let assignmentsJSON = UsageLedgerSettings.json(assignments), groupsJSON = UsageLedgerSettings.json(groups)
            try withStatement("SELECT p.profile_id, p.proj_dep, \(UsageLedgerRollups.projectDependencySQL(profile: "p.profile_id")) FROM (SELECT DISTINCT profile_id, proj_dep FROM c2.usage_day_cell WHERE day_key IN (SELECT day_key FROM temp.vis_rollup_clean) AND harness = 'hermes' AND profile_id IS NOT NULL) p") { statement in
                try bindAll(statement, [.text(assignmentsJSON), .text(groupsJSON)])
                while try stepRow(statement) {
                    guard let profile = columnText(statement, 0) else { continue }
                    let built = columnText(statement, 1) ?? ""
                    dependencies.append((profile, built))
                    if built != (columnText(statement, 2) ?? "") { stale.insert(profile) }
                }
            }
            for profile in stale {
                try withStatement("INSERT OR IGNORE INTO temp.vis_rollup_proj VALUES (?)") { try bind($0, 1, profile); try stepToCompletion($0) }
            }
            read = UsageLedgerRollupRead(window: window, partial: true, assignments: assignments, groups: groups,
                                         profileDependencies: dependencies, staleProfiles: stale)
        } else {
            read = UsageLedgerRollupRead(window: window, partial: false, assignments: assignments, groups: groups,
                                         profileDependencies: [], staleProfiles: [])
            return (read, "", "1")
        }
        let notClean = "f.period_grain = 'week' OR f.day_key NOT IN (SELECT day_key FROM temp.vis_rollup_clean)"
        let staleRoute = "(f.billing_class = 'localSelfHosted' AND f.day_key IN (SELECT day_key FROM temp.vis_rollup_sh) AND (f.day_key, \(UsageLedgerRollups.routeKeySQL)) IN (SELECT day_key, sh_key FROM temp.vis_rollup_sh))"
        let staleProfile = "(f.harness = 'hermes' AND f.profile_id IN (SELECT profile_id FROM temp.vis_rollup_proj))"
        return (read, " AND (\(notClean) OR \(staleRoute) OR \(staleProfile))", "CASE WHEN \(notClean) OR \(staleRoute) THEN 1 ELSE 0 END")
    }

    static let rollupReadTables = ["vis_rollup_clean", "vis_rollup_sh", "vis_rollup_proj"]

    /// True when the profiles a statement's explicit project maps make stale
    /// are all lifted live in this read (so the rows it excludes are exactly
    /// the facts it reads live).
    func rollupCovers(_ read: UsageLedgerRollupRead, assignmentsJSON: String, groupsJSON: String) -> Bool {
        if assignmentsJSON == read.assignmentsJSON && groupsJSON == read.groupsJSON { return true }
        return (try? read.memo(assignmentsJSON + "\u{1f}" + groupsJSON) {
            guard !read.profileDependencies.isEmpty else { return true }
            let profiles = UsageLedgerSettings.json(read.profileDependencies.map(\.profile))
            var fresh: [String: String] = [:]
            try withStatement("SELECT p.value, \(UsageLedgerRollups.projectDependencySQL(profile: "p.value")) FROM json_each(?) p") { statement in
                try bindAll(statement, [.text(assignmentsJSON), .text(groupsJSON), .text(profiles)])
                while try stepRow(statement) { if let profile = columnText(statement, 0) { fresh[profile] = columnText(statement, 1) ?? "" } }
            }
            return read.profileDependencies.allSatisfy { fresh[$0.profile] == $0.dependency || read.staleProfiles.contains($0.profile) }
        }) ?? false
    }
}
