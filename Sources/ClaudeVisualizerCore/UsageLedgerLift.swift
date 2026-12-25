import Foundation
import SQLite3

/// #177 C1: lift once, fold many.
///
/// The lift evaluates, once per fact, everything the ledger engine used to
/// re-evaluate per fact in every statement: the resolved model, the stored
/// and estimated money per kind, the pricing gap, the self-hosted price and
/// provenance, the API price, pay-per-use and the context-tier flag, plus the
/// fact's machine and its project inputs (resolved repository and attributed
/// repositories). A fold then only sums lifted columns.
///
/// There is one lift definition: every lifted column is the engine's existing
/// SQL fragment (`UsagePricingResolution`, `LedgerWeeklyTotals.unknownPriceSQL`
/// and the project expressions) with its inner fragments replaced by the
/// columns of earlier stages (`rewrite(_:before:)`). SQLite has no common
/// sub-expression elimination, so each stage is a MATERIALIZED CTE: a fragment
/// that the old SQL repeated is then evaluated once per fact.
///
/// The lift lives either inline, as the CTE chain of one statement (any
/// `store.query`), or in a TEMP table that `withLiftedWindow` builds once per
/// read snapshot and every statement of that read folds (report read models,
/// the history document).
enum UsageLedgerLift {
    /// The facts a TEMP lift holds: every day fact of `dayFrom...dayTo` and
    /// every week fact of `weekFrom...weekTo`, from every measurement source.
    struct Window: Equatable, Sendable {
        let dayFrom: String
        let dayTo: String
        let weekFrom: String
        let weekTo: String

        init?(dayFrom: String, dayTo: String, weekFrom: String, weekTo: String) {
            guard AccountingCalendar.isValidDayKey(dayFrom), AccountingCalendar.isValidDayKey(dayTo), dayFrom <= dayTo,
                  AccountingCalendar.isValidWeekKey(weekFrom), AccountingCalendar.isValidWeekKey(weekTo), weekFrom <= weekTo
            else { return nil }
            self.dayFrom = dayFrom
            self.dayTo = dayTo
            self.weekFrom = weekFrom
            self.weekTo = weekTo
        }

        /// A window of days plus the ISO weeks those days touch.
        init?(dayFrom: String, dayTo: String) {
            guard let first = AccountingCalendar.date(fromDayKey: dayFrom),
                  let last = AccountingCalendar.date(fromDayKey: dayTo) else { return nil }
            self.init(dayFrom: dayFrom, dayTo: dayTo,
                      weekFrom: AccountingCalendar.weekKey(for: first), weekTo: AccountingCalendar.weekKey(for: last))
        }

        /// True when every fact a query of `filter` can read is in the lift.
        /// Day and week keys are fixed-width, so text order is calendar order
        /// (the same comparison SQLite's BETWEEN makes).
        func covers(_ filter: UsageLedgerFilter, grain: UsageLedgerPeriodGrain) -> Bool {
            guard let from = filter.periodFrom, let to = filter.periodTo else { return false }
            switch grain {
            case .day:
                guard dayFrom <= from, to <= dayTo else { return false }
                return filter.uncoveredWeeks.allSatisfy { weekFrom <= $0.weekKey && $0.weekKey <= weekTo }
            case .week:
                return weekFrom <= from && to <= weekTo
            }
        }
    }

    static let tableName = "temp.vis_usage_lift"
    /// The last stage of the inline chain.
    static let inlineSource = "lift_e"

    /// Raw `usage_fact` columns the folds read (predicates, groupings,
    /// counters, the project expressions).
    static let rawColumns = [
        "fact_id", "installation_id", "measurement_source", "source_event_id", "period_grain", "day_key", "week_key",
        "harness", "profile_id", "project_id", "parent_session_id", "child_session_id", "provider", "model",
        "billing_class", "quality", "total_tokens", "input_tokens", "cache_read_tokens", "cache_write_tokens",
        "output_tokens", "reasoning_tokens", "api_call_count", "tool_call_count", "active_milliseconds", "source_at_ms",
    ]

    static let moneyKinds: [MoneyKind] = [.actualAPI, .estimatedAPI, .subscriptionAPIEquivalent, .sourceReportedUnknown]

    /// Per-fact values a fold sums or groups by.
    enum Value: String, CaseIterable {
        case machine = "lift_machine"
        case model = "lift_model"
        case gap = "lift_gap"
        case userPrice = "lift_user_price"
        case noPriceTokens = "lift_no_price_tokens"
        case apiPrice = "lift_api_price"
        case payPerUse = "lift_pay_per_use"
        case payPerUseEstimated = "lift_pay_per_use_estimated"
        case contextTier = "lift_context_tier"
        case unknownPrice = "lift_unknown_price"
        case reportRecorded = "lift_report_recorded"
        case reportEstimated = "lift_report_estimated"
        case apiEstimated = "lift_api_estimated"
        case apiUnpriced = "lift_api_unpriced"
        case reportUnpriced = "lift_report_unpriced"
        case reportReported = "lift_report_reported"
        case toolEstimate = "lift_tool_estimate"
        case visualizerEstimate = "lift_visualizer_estimate"
        case visualizerEquivalent = "lift_visualizer_equivalent"
        case unattributedEquivalent = "lift_unattributed_equivalent"

        var column: String { "f." + rawValue }
    }

    static func moneyColumn(_ kind: MoneyKind) -> String { "f.lift_money_" + kind.rawValue }
    private static func storedColumn(_ kind: MoneyKind) -> String { "f.lift_stored_" + kind.rawValue }

    /// Every fragment a later stage reads as a column, in replacement order:
    /// a fragment that contains another comes first. `stage` is the stage
    /// that computes it (1 = `lift_a`).
    private static let substitutions: [(fragment: String, column: String, stage: Int)] = {
        typealias P = UsagePricingResolution
        var list: [(String, String, Int)] = [(P.gapSQL, "f.lift_gap", 4)]
        for kind in [MoneyKind.subscriptionAPIEquivalent, .estimatedAPI, .actualAPI, .sourceReportedUnknown] {
            list.append((P.moneySQL(kind), moneyColumn(kind), 4))
        }
        list += [
            (P.equivalentSQL, "f.lift_equivalent", 3),
            (P.correctedFlatPriceSQL, "f.lift_corrected_flat_price", 3),
            (P.estimateSQL, "f.lift_estimate", 3),
            (P.modelSQL, "f.lift_model", 2),
            (P.selfHostedSQL, "f.lift_self_hosted", 2),
            (P.localProvenanceSQL, "f.lift_local_provenance", 2),
            (P.hasMoneySQL, "f.lift_has_money", 1),
            (P.correctFlatRateSQL, "f.lift_correct_flat_rate", 1),
        ]
        for kind in moneyKinds { list.append((P.storedMoneySQL(kind), storedColumn(kind), 1)) }
        list += [(P.hostSQL, "f.lift_host", 1), (P.peerSQL, "f.lift_peer", 1)]
        return list
    }()

    /// `sql` with every fragment computed by a stage before `stage` replaced
    /// by that stage's column.
    static func rewrite(_ sql: String, before stage: Int) -> String {
        var out = sql
        for entry in substitutions where entry.stage < stage {
            out = out.replacingOccurrences(of: entry.fragment, with: entry.column)
        }
        return out
    }

    /// The lifted columns of stages 2...5, as (stage, column name, SQL).
    static let derivedColumns: [(stage: Int, name: String, sql: String)] = {
        typealias P = UsagePricingResolution
        var columns: [(Int, String, String)] = [
            (2, "lift_model", P.modelSQL),
            (2, "lift_self_hosted", P.selfHostedSQL),
            (2, "lift_local_provenance", P.localProvenanceSQL),
            (3, "lift_estimate", P.estimateSQL),
            (3, "lift_equivalent", P.equivalentSQL),
            (3, "lift_corrected_flat_price", P.correctedFlatPriceSQL),
        ]
        for kind in moneyKinds { columns.append((4, "lift_money_" + kind.rawValue, P.moneySQL(kind))) }
        columns += [
            (4, Value.gap.rawValue, P.gapSQL),
            (5, Value.userPrice.rawValue, P.userPriceSQL),
            (5, Value.noPriceTokens.rawValue, P.noPriceTokensSQL),
            (5, Value.apiPrice.rawValue, P.apiPriceSQL),
            (5, Value.payPerUse.rawValue, P.payPerUseSQL),
            (5, Value.payPerUseEstimated.rawValue, P.payPerUseEstimatedSQL),
            (5, Value.contextTier.rawValue, P.contextTierEstimateSQL),
            (5, Value.unknownPrice.rawValue, LedgerWeeklyTotals.unknownPriceSQL),
            (5, Value.reportRecorded.rawValue, P.reportRecordedSQL),
            (5, Value.reportEstimated.rawValue, P.reportEstimatedSQL),
            (5, Value.reportReported.rawValue, P.reportReportedSQL),
            (5, Value.apiEstimated.rawValue, P.apiEstimatedSQL),
            (5, Value.apiUnpriced.rawValue, P.apiUnpricedSQL),
            (5, Value.reportUnpriced.rawValue, P.reportUnpricedSQL),
            (5, Value.toolEstimate.rawValue, P.toolEstimateSQL),
            (5, Value.visualizerEstimate.rawValue, P.visualizerEstimateSQL),
            (5, Value.visualizerEquivalent.rawValue, P.visualizerEquivalentSQL),
            (5, Value.unattributedEquivalent.rawValue, P.unattributedEquivalentSQL),
        ]
        return columns.map { ($0.0, $0.1, rewrite($0.2, before: $0.0)) }
    }()

    /// The engine's project inputs that do not depend on assignments or
    /// groups, verbatim from the pre-C1 `project_base`. `lift_touched` keeps
    /// one entry per matching attribution row (an array of the rows'
    /// repository arrays), so the fold's `json_each` restores exactly the
    /// rows the old LEFT JOIN produced.
    static let attributionsSQL = "lift_attributions AS MATERIALIZED (SELECT json_extract(value,'$.installationID') installation, json_extract(value,'$.profileID') profile, json_extract(value,'$.sessionID') session, json_extract(value,'$.repositories') repositories, json_extract(value,'$.installationID') || char(31) || json_extract(value,'$.profileID') || char(31) || json_extract(value,'$.sessionID') lookup FROM ledger_metadata WHERE key LIKE 'session_attribution.%')"
    // #205: a fact's project name is a project only when it is a verified
    // repository name (`GitProjectNames.catalog`, kept as `git_verified.*`).
    // Every source keeps the folder name it recorded as a hint, so a later
    // walk can confirm it; until one does, the usage counts under "No
    // project". This holds for every fact of this machine, whichever tool
    // or build wrote it, and for another machine's facts unless that
    // machine says it only sends repository names it confirmed
    // (`machine_import.names.<installation>`): its evidence lives there.
    // The label for a machine that shares no names is not a folder name.
    // Another machine's name can also be the name of an origin recorded here
    // (`git_alias.*` values): that machine shows a clone under its origin's
    // name, where this machine's own facts always carry a folder's name.
    static let verifiedSenderSQL = """
        f.source_event_id LIKE '\(UsageLedgerMachineImport.eventIDPrefix)%' AND f.installation_id IN (
            SELECT substr(key, \(UsageLedgerMachineImport.namesMetadataPrefix.count + 1)) FROM ledger_metadata
            WHERE key LIKE '\(UsageLedgerMachineImport.namesMetadataPrefix)%' AND value = '\(PeerUsageExchange.verifiedProjectNames)')
        """
    static let requiresKnownProjectSQL = """
        f.project_id != 'Other Mac project' AND f.project_id NOT LIKE 'pu2-%' AND NOT (\(verifiedSenderSQL))
        """
    // The peer publisher uses this same test before producing a project ID.
    // Otherwise a private repair hint would become a project on the receiver.
    static let projectHintOnlySQL = """
        \(requiresKnownProjectSQL)
        AND lower(f.project_id) NOT IN (SELECT lower(value) FROM ledger_metadata WHERE key LIKE '\(GitProjectNames.verifiedPrefix)%')
        AND NOT (f.source_event_id LIKE 'peer-%' AND lower(f.project_id) IN (
            SELECT lower(value) FROM ledger_metadata WHERE key LIKE '\(GitProjectNames.prefix)%'))
        """
    static let resolvedRepositorySQL = """
        CASE WHEN \(projectHintOnlySQL) THEN NULL ELSE \(GitProjectNames.lookupSQL("f.project_id")) END
        """
    static let attributionJoinSQL = "LEFT JOIN lift_attributions a ON a.lookup = f.installation_id || char(31) || f.profile_id || char(31) || f.child_session_id AND a.installation = f.installation_id AND a.profile = f.profile_id AND a.session = f.child_session_id"
    static let touchedSQL = "json_group_array(coalesce(a.repositories,'[]')) FILTER (WHERE a.lookup IS NOT NULL)"

    /// The lift as CTEs ending in `lift_e`, over the facts `whereSQL` selects
    /// from `usage_fact f`. Without `projects` the project inputs are left
    /// out (NULL repository, no attributions): only folds that never read
    /// them may use such a lift.
    static func ctes(where whereSQL: String, projects: Bool, extraColumns: [String] = []) -> [String] {
        typealias P = UsagePricingResolution
        var first = rawColumns.map { "f.\($0)" } + extraColumns
        first.append("f.pricing_snapshot_id")
        first.append("(SELECT i.machine_id FROM installation i WHERE i.installation_id = f.installation_id) \(Value.machine.rawValue)")
        first.append("\(P.hostSQL) lift_host")
        first.append("\(P.peerSQL) lift_peer")
        first.append("\(P.hasMoneySQL) lift_has_money")
        first.append("\(P.correctFlatRateSQL) lift_correct_flat_rate")
        for kind in moneyKinds { first.append("\(P.storedMoneySQL(kind)) lift_stored_\(kind.rawValue)") }
        var ctes: [String] = []
        if projects {
            first.append("\(resolvedRepositorySQL) resolved_repo")
            first.append("\(touchedSQL) lift_touched")
            ctes.append(attributionsSQL)
            ctes.append("lift_a AS MATERIALIZED (SELECT \(first.joined(separator: ", ")) FROM usage_fact f \(attributionJoinSQL) \(whereSQL) GROUP BY f.fact_id)")
        } else {
            first.append("NULL resolved_repo")
            first.append("'[]' lift_touched")
            ctes.append("lift_a AS MATERIALIZED (SELECT \(first.joined(separator: ", ")) FROM usage_fact f \(whereSQL))")
        }
        let names = ["lift_a", "lift_b", "lift_c", "lift_d", "lift_e"]
        for stage in 2...5 {
            let columns = derivedColumns.filter { $0.stage == stage }.map { "\($0.sql) \($0.name)" }
            ctes.append("\(names[stage - 1]) AS MATERIALIZED (SELECT f.*, \(columns.joined(separator: ", ")) FROM \(names[stage - 2]) f)")
        }
        return ctes
    }

    static let windowSQL = "WHERE (f.period_grain = 'day' AND f.day_key BETWEEN ? AND ?) OR (f.period_grain = 'week' AND f.week_key BETWEEN ? AND ?)"

    /// What a fold reads from the TEMP table: the raw columns, the project
    /// inputs and every `Value` (stage-internal columns are left out).
    static let foldedColumns: [String] = rawColumns + ["resolved_repo", "lift_touched"]
        + moneyKinds.map { "lift_money_" + $0.rawValue } + Value.allCases.map(\.rawValue)

    /// #177 C2: `live` narrows the window to the facts no clean rollup row
    /// holds; `liveAll` marks the ones every query reads (the rest are read
    /// only by project queries, whose rows of those profiles are stale).
    static func createTableSQL(live: String = "", liveAll: String = "1") -> String {
        "CREATE TABLE \(tableName) AS WITH \(ctes(where: "WHERE (\(windowSQL.dropFirst(6)))\(live)", projects: true, extraColumns: ["\(liveAll) live_all"]).joined(separator: ", ")) SELECT \((foldedColumns + ["live_all"]).joined(separator: ", ")) FROM \(inlineSource)"
    }
}

extension UsageLedgerStore {
    /// Runs `body` with `window`'s facts lifted ONCE into a TEMP table on this
    /// connection, inside one read snapshot. Every engine statement in `body`
    /// whose facts lie inside the window folds that table instead of lifting
    /// its own (`UsageLedgerLift.Window.covers`); any other statement lifts
    /// inline, so the answers are the same either way.
    ///
    /// The TEMP lift is built only where its snapshot is the caller's: on a
    /// read-only store (which begins and ends its own `BEGIN DEFERRED` when
    /// the caller has none), or inside a transaction the caller already
    /// holds. A writable store in autocommit may share its connection with a
    /// writer, whose writes a BEGIN of ours would capture; it lifts inline.
    ///
    /// A read-only store's main database stays read-only throughout: the
    /// connection is opened `SQLITE_OPEN_READONLY` (checked here with
    /// `sqlite3_db_readonly`), and `query_only` is lifted only around the
    /// TEMP statements. TEMP lives in memory there (`temp_store`), so no
    /// lifted fact reaches a temporary file.
    /// #177 C2: `projectAssignments`/`projectGroups` are the read's explicit
    /// project maps (the history document's); `nil` reads the current
    /// settings. The rollup rows a read reuses are checked against them.
    func withLiftedWindow<T>(_ window: UsageLedgerLift.Window?, projectAssignments: [String: String]? = nil,
                             projectGroups: [String: [String]]? = nil, _ body: () throws -> T) throws -> T {
        guard let window, !UsageLedgerFoldOracle.usesLegacyEngine, activeLiftWindow == nil else { return try body() }
        let database = try requireOpen()
        let ownsSnapshot = sqlite3_get_autocommit(database) != 0
        guard isReadOnly || !ownsSnapshot else { return try body() }
        if isReadOnly, sqlite3_db_readonly(database, "main") != 1 { return try body() }
        if ownsSnapshot { try withStatement("BEGIN DEFERRED") { try stepToCompletion($0) } }
        defer {
            if ownsSnapshot { try? withStatement("ROLLBACK") { try stepToCompletion($0) } }
        }
        var built = false
        var rollup: UsageLedgerRollupRead?
        func dropTemporaryTables() throws {
            for table in [UsageLedgerLift.tableName] + Self.rollupReadTables.map({ "temp." + $0 }) {
                try withStatement("DROP TABLE IF EXISTS \(table)") { try stepToCompletion($0) }
            }
        }
        do {
            try withTemporaryWrites {
                try dropTemporaryTables()
                // #177 C2: the window's clean days come from the rollups;
                // only the other facts are lifted.
                let prepared = try prepareRollupRead(window, assignments: projectAssignments, groups: projectGroups)
                rollup = prepared?.read
                try withStatement(UsageLedgerLift.createTableSQL(live: prepared?.liveSQL ?? "", liveAll: prepared?.liveAllSQL ?? "1")) { statement in
                    try bindAll(statement, [.text(window.dayFrom), .text(window.dayTo), .text(window.weekFrom), .text(window.weekTo)])
                    try stepToCompletion(statement)
                }
                try withStatement("CREATE INDEX temp.vis_usage_lift_day ON vis_usage_lift(period_grain, day_key)") { try stepToCompletion($0) }
                try withStatement("CREATE INDEX temp.vis_usage_lift_week ON vis_usage_lift(period_grain, week_key)") { try stepToCompletion($0) }
            }
            built = true
        } catch {
            // Any failure leaves the per-statement lift, which answers the same.
            try? withTemporaryWrites { try dropTemporaryTables() }
        }
        guard built else { return try body() }
        let lifted = (try? withStatement("SELECT count(*) FROM \(UsageLedgerLift.tableName)") { statement -> Int in
            _ = try stepRow(statement); return Int(columnInt64(statement, 0) ?? 0)
        }) ?? 0
        SettledWork.shared.add(.usageLifts)
        SettledWork.shared.add(.liftedFacts, lifted)
        activeLiftWindow = window
        activeRollupRead = rollup
        defer {
            activeLiftWindow = nil
            activeRollupRead = nil
            if !ownsSnapshot {
                try? withTemporaryWrites { try dropTemporaryTables() }
            }
        }
        return try body()
    }

    /// TEMP writes on a read-only store: `query_only` off for `body` only. If
    /// it cannot be restored the connection is closed, so nothing ever runs
    /// on it with the lock lifted.
    private func withTemporaryWrites<T>(_ body: () throws -> T) throws -> T {
        guard isReadOnly else { return try body() }
        try withStatement("PRAGMA query_only = 0") { try stepToCompletion($0) }
        defer {
            do { try withStatement("PRAGMA query_only = 1") { try stepToCompletion($0) } } catch { close() }
        }
        return try body()
    }
}
