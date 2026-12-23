import Foundation

/// #177 C1: the test and benchmark switch between the lift/fold engine and the
/// engine it replaced. The app never sets it. `UsageLiftFoldOracleTests` and
/// `PollingBenchmarks lift-fold` run the same reads (queries, report read
/// models, the history document) once per engine and require identical output.
@_spi(LedgerOracle) public enum UsageLedgerFoldOracle {
    /// Run every ledger read in this task on the pre-#177-C1 engine.
    @TaskLocal public static var usesLegacyEngine = false
}

/// The ledger engine as it was before #177 C1: every statement scans the
/// window's raw facts and prices each fact again, several times per
/// statement. Kept as the independent pricing and grouping oracle the
/// lift/fold engine must equal; reached only through `UsageLedgerFoldOracle`.
struct UsageLedgerLegacyQueryEngine {
    let store: UsageLedgerStore
    let filter: UsageLedgerFilter
    let grain: UsageLedgerPeriodGrain

    private var periodColumn: String { grain == .day ? "f.day_key" : "f.week_key" }

    private var isComposed: Bool { grain == .day && !filter.uncoveredWeeks.isEmpty }

    /// The composed read's week table, as a CTE of bound values: one row per
    /// ISO week whose week facts MAY fold in, with that week's first and last
    /// accounting day (computed by `AccountingCalendar`, never by SQL date
    /// arithmetic). Empty for a single-grain read.
    private var projectGroups: [String: [String]] {
        Dictionary((filter.projectGroups ?? UsageLedgerSettings.groups()).map { ($0.key.lowercased(), $0.value.map { $0.lowercased() }) }, uniquingKeysWith: { first, _ in first })
    }
    private var allocatesProjects: Bool {
        filter.projectMemberBreakdown || (filter.projectID.map { projectGroups[$0.lowercased()] == nil && !$0.hasPrefix(UsageProjectAssignments.noProjectPrefix) } ?? false)
    }
    func withSQL(grouping: [UsageLedgerGrouping]) -> (sql: String, bindings: [UsageLedgerBinding], source: String) {
        var ctes: [String] = [], bindings: [UsageLedgerBinding] = []
        if isComposed {
            let rows = Array(repeating: "(?, ?, ?)", count: filter.uncoveredWeeks.count).joined(separator: ", ")
            ctes.append("wk(week_key, first_day, last_day) AS (VALUES \(rows))")
            for span in filter.uncoveredWeeks { bindings += [.text(span.weekKey), .text(span.firstDayKey), .text(span.lastDayKey)] }
        }
        let projects = grouping.contains(.project) || filter.projectID != nil || filter.projectIDs != nil
        if projects {
            // `lookup` is one column so SQLite can build an automatic index for
            // the session join; three separate columns made it scan every
            // attribution per fact (minutes per project chart). The three
            // equalities stay, so matching is unchanged.
            func json(_ value: Any) -> String { String(decoding: (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("{}".utf8), as: UTF8.self) }
            ctes += [
                "project_assignments(profile, project) AS (SELECT lower(x.key), CASE WHEN lower(x.value) IN (SELECT name FROM project_groups) THEN x.value ELSE \(GitProjectNames.lookupSQL("x.value")) END FROM json_each(?) x)",
                "project_groups(name, members) AS MATERIALIZED (SELECT lower(g.key), (SELECT json_group_array(\(GitProjectNames.lookupSQL("m.value"))) FROM json_each(g.value) m) FROM json_each(?) g)",
                "attributions AS MATERIALIZED (SELECT json_extract(value,'$.installationID') installation, json_extract(value,'$.profileID') profile, json_extract(value,'$.sessionID') session, json_extract(value,'$.repositories') repositories, json_extract(value,'$.installationID') || char(31) || json_extract(value,'$.profileID') || char(31) || json_extract(value,'$.sessionID') lookup FROM ledger_metadata WHERE key LIKE 'session_attribution.%')",
                "project_base AS (SELECT f.*, CASE WHEN (f.fact_id <= coalesce((SELECT CAST(value AS INTEGER) FROM ledger_metadata WHERE key = 'git_only_project_cutoff_v1'),0) OR f.measurement_source IN ('\(CLILedgerMeasurementSource.claudeCode)','\(CLILedgerMeasurementSource.codexCLI)')) AND f.source_event_id NOT LIKE 'peer-%' AND lower(f.project_id) NOT IN (SELECT lower(value) FROM ledger_metadata WHERE key LIKE 'git_project.%') THEN NULL ELSE \(GitProjectNames.lookupSQL("f.project_id")) END resolved_repo, pa.project assigned, pg.members members, coalesce(a.repositories,'[]') touched FROM usage_fact f LEFT JOIN project_assignments pa ON f.harness = 'hermes' AND pa.profile = lower(f.profile_id) LEFT JOIN project_groups pg ON pg.name = lower(pa.project) LEFT JOIN attributions a ON a.lookup = f.installation_id || char(31) || f.profile_id || char(31) || f.child_session_id AND a.installation = f.installation_id AND a.profile = f.profile_id AND a.session = f.child_session_id)",
                "project_candidates AS (SELECT *, (SELECT json_group_array(value) FROM (SELECT DISTINCT lower(\(GitProjectNames.lookupSQL("j.value"))) value FROM json_each(touched) j WHERE lower(\(GitProjectNames.lookupSQL("j.value"))) IN (SELECT lower(value) FROM json_each(members)) ORDER BY value)) eligible FROM project_base)",
                "project_resolved AS (SELECT *, CASE WHEN harness != 'hermes' THEN coalesce(lower(resolved_repo),'no-project:') ELSE lower(coalesce(resolved_repo, CASE WHEN members IS NULL THEN assigned WHEN json_array_length(eligible)>0 THEN assigned END, 'no-project:')) END attributed_project FROM project_candidates)"
            ]
            bindings += [.text(json(filter.projectAssignments ?? UsageLedgerSettings.assignments())), .text(json(projectGroups))]
            if allocatesProjects {
                ctes.append("usage_input AS (SELECT r.*, coalesce(r.resolved_repo, CASE WHEN r.members IS NULL THEN r.assigned ELSE j.value END) allocated_repository, CASE WHEN r.resolved_repo IS NULL AND r.members IS NOT NULL THEN max(1,json_array_length(r.eligible)) ELSE 1 END allocation_n, coalesce(j.key,0) allocation_ordinal FROM project_resolved r LEFT JOIN json_each(CASE WHEN r.resolved_repo IS NULL AND r.members IS NOT NULL THEN r.eligible ELSE '[null]' END) j)")
            } else {
                ctes.append("usage_input AS (SELECT r.*, coalesce(resolved_repo, assigned) allocated_repository, 1 allocation_n, 0 allocation_ordinal FROM project_resolved r)")
            }
        }
        return (ctes.isEmpty ? "" : "WITH " + ctes.joined(separator: ", ") + " ", bindings, projects ? "usage_input" : "usage_fact")
    }

    /// The static SQL expression for one grouping. In a composed read a day
    /// fact is keyed by the ISO week its day belongs to, so a `week` grouping
    /// puts a week's day facts and its (uncovered) week fact in one row.
    func expression(for dimension: UsageLedgerGrouping) -> String {
        if dimension == .project && filter.projectMemberBreakdown { return "lower(f.allocated_repository)" }
        guard isComposed, dimension == .week else { return dimension.sqlExpression }
        return "COALESCE(f.week_key, (SELECT wk.week_key FROM wk WHERE f.day_key BETWEEN wk.first_day AND wk.last_day))"
    }

    /// Predicates shared by every statement of one query.
    func predicateSQL() -> (sql: String, bindings: [UsageLedgerBinding]) {
        var clauses: [String] = []
        var bindings: [UsageLedgerBinding] = []
        let placeholders = Array(repeating: "?", count: filter.measurementSources.count).joined(separator: ", ")
        if isComposed {
            // Day facts in range, PLUS the week facts of the listed weeks for
            // which the SAME installation and harness has no day fact (from an
            // allowed source) anywhere inside that week. A week is therefore
            // counted from its days or from its weekly total, never both.
            clauses.append(
                "((f.period_grain = 'day' AND f.day_key BETWEEN ? AND ?) OR "
                    + "(f.period_grain = 'week' AND EXISTS (SELECT 1 FROM wk WHERE wk.week_key = f.week_key "
                    + "AND NOT EXISTS (SELECT 1 FROM usage_fact d WHERE d.period_grain = 'day' "
                    + "AND d.installation_id = f.installation_id AND d.harness = f.harness "
                    + "AND d.day_key BETWEEN wk.first_day AND wk.last_day "
                    + "AND d.measurement_source IN (\(placeholders))))))"
            )
            bindings.append(.text(filter.periodFrom))
            bindings.append(.text(filter.periodTo))
            bindings.append(contentsOf: filter.measurementSources.map { .text($0) })
        } else {
            clauses.append("f.period_grain = ?")
            bindings.append(.text(grain.rawValue))
            clauses.append("\(periodColumn) BETWEEN ? AND ?")
            bindings.append(.text(filter.periodFrom))
            bindings.append(.text(filter.periodTo))
        }
        clauses.append("f.measurement_source IN (\(placeholders))")
        bindings.append(contentsOf: filter.measurementSources.map { .text($0) })
        if let installationID = filter.installationID {
            clauses.append("f.installation_id = ?")
            bindings.append(.text(installationID))
        }
        if let harness = filter.harness {
            clauses.append("f.harness = ?")
            bindings.append(.text(harness.rawValue))
        }
        if let profileID = filter.profileID {
            clauses.append("f.profile_id = ?")
            bindings.append(.text(profileID))
        }
        if let projectID = filter.projectID {
            let column = allocatesProjects && projectGroups[projectID.lowercased()] == nil ? "lower(f.allocated_repository)" : "f.attributed_project"
            if projectGroups[projectID.lowercased()] != nil || projectID.hasPrefix(UsageProjectAssignments.noProjectPrefix) {
                clauses.append("\(column) = lower(?)")
            } else {
                clauses.append("\(column) = lower(\(GitProjectNames.lookupSQL("?")))")
                bindings.append(.text(projectID))
            }
            bindings.append(.text(projectID))
        }
        if filter.projectMixedOnly { clauses.append("f.resolved_repo IS NULL AND json_array_length(f.eligible) > 1") }
        if let parentSessionID = filter.parentSessionID {
            clauses.append("f.parent_session_id = ?")
            bindings.append(.text(parentSessionID))
        }
        if let childSessionID = filter.childSessionID {
            clauses.append("f.child_session_id = ?")
            bindings.append(.text(childSessionID))
        }
        if let provider = filter.provider {
            clauses.append("\(UsageLedgerGrouping.provider.sqlExpression) = ?")
            bindings.append(.text(provider == "openai-codex" ? "openai" : provider))
        }
        if let model = filter.model {
            clauses.append("\(UsagePricingResolution.modelSQL) = ?")
            bindings.append(.text(model))
        }
        if let billingClass = filter.billingClass {
            clauses.append("f.billing_class = ?")
            bindings.append(.text(billingClass.rawValue))
        }
        if let quality = filter.quality {
            clauses.append("f.quality = ?")
            bindings.append(.text(quality.rawValue))
        }
        let choices = filter.choicePredicates(modelSQL: UsagePricingResolution.modelSQL)
        clauses += choices.clauses
        bindings += choices.bindings
        return ("WHERE " + clauses.joined(separator: " AND "), bindings)
    }

    private func groupSQL(_ grouping: [UsageLedgerGrouping]) -> (projection: String, groupBy: String, orderBy: String) {
        guard !grouping.isEmpty else { return ("", "", "") }
        let expressions = grouping.map { expression(for: $0) }
        let columnNames = grouping.enumerated().map { "g\($0.offset)" }
        let projectList = zip(expressions, columnNames).map { "\($0.0) AS \($0.1)" }.joined(separator: ", ")
        let grouped = expressions.joined(separator: ", ")
        let ordered = columnNames.joined(separator: ", ")
        return (projectList + ", ", grouped, ordered)
    }

    private static let moneyKinds: [MoneyKind] = [.actualAPI, .estimatedAPI, .subscriptionAPIEquivalent, .sourceReportedUnknown]
    private static let qualities: [MeasurementQuality] = [
        .exactSourceRecorded, .reconstructed, .estimated, .lowerBound, .unavailable
    ]
    private static let counterColumns: [(column: String, label: String)] = [
        ("total_tokens", "total_tokens"),
        ("input_tokens", "input_tokens"),
        ("cache_read_tokens", "cache_read_tokens"),
        ("cache_write_tokens", "cache_write_tokens"),
        ("output_tokens", "output_tokens"),
        ("reasoning_tokens", "reasoning_tokens"),
        ("api_call_count", "api_call_count"),
        ("tool_call_count", "tool_call_count"),
        ("active_milliseconds", "active_milliseconds"),
    ]

    /// Static aggregate projection: counters plus one conditional aggregate per
    /// money kind and per quality. Money is read through a scalar subquery per
    /// fact, so joining money rows can never multiply token sums.
    func allocated(_ value: String) -> String {
        guard allocatesProjects else { return value }
        return "(\(value) / f.allocation_n + CASE WHEN f.allocation_ordinal < (\(value) % f.allocation_n) THEN 1 ELSE 0 END)"
    }
    private func aggregateSQL() -> String {
        var parts: [String] = ["count(*) AS fact_count"]
        for counter in Self.counterColumns {
            parts.append("sum(\(allocated("f." + counter.column))) AS sum_\(counter.label)")
            parts.append("count(f.\(counter.column)) AS coverage_\(counter.label)")
        }
        parts.append("min(f.source_at_ms)")
        parts.append("max(f.source_at_ms)")
        for kind in Self.moneyKinds {
            let literal = kind.rawValue
            parts.append("sum(\(allocated("COALESCE(" + UsagePricingResolution.moneySQL(kind) + ", 0)"))) AS money_\(literal)")
            parts.append(
                "sum(CASE WHEN \(UsagePricingResolution.moneySQL(kind)) IS NOT NULL THEN 1 ELSE 0 END) AS moneyfacts_\(literal)"
            )
        }
        for quality in Self.qualities {
            parts.append("sum(CASE WHEN f.quality = '\(quality.rawValue)' THEN 1 ELSE 0 END) AS quality_\(quality.rawValue)")
        }
        for gap in UsagePricingResolution.Gap.allCases {
            parts.append("sum(CASE WHEN \(UsagePricingResolution.gapSQL) = '\(gap.rawValue)' THEN 1 ELSE 0 END)")
        }
        parts.append("sum(\(UsagePricingResolution.userPriceSQL))")
        parts.append("sum(\(allocated(UsagePricingResolution.noPriceTokensSQL)))")
        parts.append("sum(\(allocated(UsagePricingResolution.toolEstimateSQL)))")
        parts.append("sum(\(allocated(UsagePricingResolution.visualizerEstimateSQL)))")
        parts.append("sum(\(allocated(UsagePricingResolution.visualizerEquivalentSQL)))")
        parts.append("sum(\(allocated(UsagePricingResolution.unattributedEquivalentSQL)))")
        parts.append(contentsOf: reportPriceColumns)
        return parts.joined(separator: ", ")
    }

    func run(grouping: [UsageLedgerGrouping], limit: Int) throws -> UsageLedgerQueryResult {
        let predicates = predicateSQL()
        let groups = groupSQL(grouping)
        let groupByClause = groups.groupBy.isEmpty ? "" : " GROUP BY \(groups.groupBy)"
        let orderByClause = groups.orderBy.isEmpty ? "" : " ORDER BY \(groups.orderBy)"
        let with = withSQL(grouping: grouping)
        let aggregateStatement =
            "\(with.sql)SELECT \(groups.projection)\(aggregateSQL()) FROM \(with.source) f \(predicates.sql)"
            + "\(groupByClause)\(orderByClause) LIMIT ?;"
        var aggregateBindings = with.bindings + predicates.bindings
        aggregateBindings.append(.int64(Int64(limit + 1)))

        var rows = try runAggregateStatement(aggregateStatement, bindings: aggregateBindings, grouping: grouping)
        // An ungrouped aggregate over an empty window always returns one row with
        // fact_count = 0. Dropping it keeps "no facts matched" as an EMPTY list
        // instead of a zero-valued row that looks like a measurement.
        rows.removeAll { $0.factCount == 0 }
        var truncated = false
        if rows.count > limit {
            truncated = true
            rows.removeLast(rows.count - limit)
        }

        let selectedKeys = Set(rows.map { GroupKey($0.groupKey) })
        let sourcesByGroup = try sources(grouping: grouping, predicates: predicates, limit: limit, selected: selectedKeys)
        let aggregates = rows.map { row -> UsageLedgerAggregate in
            let sources = sourcesByGroup[GroupKey(row.groupKey)] ?? []
            var aggregate = UsageLedgerAggregate(
                groupKey: row.groupKey,
                factCount: row.factCount,
                counters: row.counters,
                counterCoverage: row.coverage,
                money: row.money,
                qualityCounts: row.qualityCounts,
                measurementSources: sources,
                earliestSourceAtMs: row.earliestSourceAtMs,
                latestSourceAtMs: row.latestSourceAtMs
            )
            aggregate.pricingGaps = row.pricingGaps
            aggregate.moneyBasis = row.moneyBasis
            aggregate.reportPrice = row.reportPrice
            aggregate.userPricedFacts = row.userPricedFacts
            aggregate.noPriceTokens = row.noPriceTokens
            return aggregate
        }
        return UsageLedgerQueryResult(
            grain: grain,
            grouping: grouping,
            aggregates: aggregates,
            truncated: truncated
        )
    }

    /// Hashable wrapper around an optional-string group key.
    private struct GroupKey: Hashable {
        let parts: [String?]

        init(_ parts: [String?]) { self.parts = parts }

        static func == (lhs: GroupKey, rhs: GroupKey) -> Bool { lhs.parts == rhs.parts }

        func hash(into hasher: inout Hasher) {
            for part in parts {
                hasher.combine(part)
            }
        }
    }

    private struct AggregateRow {
        let groupKey: [String?]
        let factCount: Int
        let counters: UsageLedgerCounts
        let coverage: [String: Int]
        let money: UsageLedgerMoneyTotals
        let qualityCounts: [MeasurementQuality: Int]
        let pricingGaps: [String: Int]
        let moneyBasis: UsageMoneyBasis
        let reportPrice: UsageReportDashboard.APIPrice
        let userPricedFacts: Int64
        let noPriceTokens: Int64
        let earliestSourceAtMs: Int64?
        let latestSourceAtMs: Int64?
    }

    private func runAggregateStatement(
        _ sql: String,
        bindings: [UsageLedgerBinding],
        grouping: [UsageLedgerGrouping]
    ) throws -> [AggregateRow] {
        try store.withStatement(sql) { statement -> [AggregateRow] in
            try store.bindAll(statement, bindings)
            var rows: [AggregateRow] = []
            while try store.stepRow(statement) {
                var index: Int32 = 0
                var key: [String?] = []
                for _ in grouping {
                    key.append(store.columnText(statement, index))
                    index += 1
                }
                guard let factCount = store.columnInt64(statement, index) else { return [] }
                index += 1
                var sums: [String: Int64] = [:]
                var coverage: [String: Int] = [:]
                for counter in Self.counterColumns {
                    sums[counter.label] = store.columnInt64(statement, index)
                    coverage[counter.label] = Int(store.columnInt64(statement, index + 1) ?? 0)
                    index += 2
                }
                let earliest = store.columnInt64(statement, index)
                let latest = store.columnInt64(statement, index + 1)
                index += 2
                var moneyAmounts: [MoneyKind: Int64] = [:]
                var moneyFacts: [MoneyKind: Int] = [:]
                for kind in Self.moneyKinds {
                    moneyAmounts[kind] = store.columnInt64(statement, index)
                    moneyFacts[kind] = Int(store.columnInt64(statement, index + 1) ?? 0)
                    index += 2
                }
                var qualityCounts: [MeasurementQuality: Int] = [:]
                for quality in Self.qualities {
                    let count = Int(store.columnInt64(statement, index) ?? 0)
                    if count > 0 { qualityCounts[quality] = count }
                    index += 1
                }
                var pricingGaps: [String: Int] = [:]
                for gap in UsagePricingResolution.Gap.allCases {
                    let count = Int(store.columnInt64(statement, index) ?? 0)
                    if count > 0 { pricingGaps[gap.rawValue] = count }
                    index += 1
                }
                func micro(_ value: Int64?) -> MicroUSD {
                    guard let value, value > 0 || value == 0 else { return .zero }
                    return (try? MicroUSD(value)) ?? .zero
                }
                rows.append(
                    AggregateRow(
                        groupKey: key,
                        factCount: Int(factCount),
                        counters: UsageLedgerCounts(
                            totalTokens: sums["total_tokens"],
                            inputTokens: sums["input_tokens"],
                            cacheReadTokens: sums["cache_read_tokens"],
                            cacheWriteTokens: sums["cache_write_tokens"],
                            outputTokens: sums["output_tokens"],
                            reasoningTokens: sums["reasoning_tokens"],
                            apiCallCount: sums["api_call_count"],
                            toolCallCount: sums["tool_call_count"],
                            activeMilliseconds: sums["active_milliseconds"]
                        ),
                        coverage: coverage,
                        money: UsageLedgerMoneyTotals(
                            actualAPI: micro(moneyAmounts[.actualAPI]),
                            estimatedAPI: micro(moneyAmounts[.estimatedAPI]),
                            subscriptionAPIEquivalent: micro(moneyAmounts[.subscriptionAPIEquivalent]),
                            sourceReportedUnknown: micro(moneyAmounts[.sourceReportedUnknown]),
                            factCounts: moneyFacts.filter { $0.value > 0 }
                        ),
                        qualityCounts: qualityCounts,
                        pricingGaps: pricingGaps,
                        moneyBasis: UsageMoneyBasis(
                            toolEstimate: micro(store.columnInt64(statement, index + 2)),
                            visualizerEstimate: micro(store.columnInt64(statement, index + 3)),
                            visualizerEquivalent: micro(store.columnInt64(statement, index + 4)),
                            unattributedEquivalent: micro(store.columnInt64(statement, index + 5))
                        ),
                        reportPrice: store.reportPrice(statement, startingAt: index + 6),
                        userPricedFacts: store.columnInt64(statement, index) ?? 0,
                        noPriceTokens: store.columnInt64(statement, index + 1) ?? 0,
                        earliestSourceAtMs: earliest,
                        latestSourceAtMs: latest
                    )
                )
            }
            return rows
        }
    }

    /// Distinct contributing sources per selected group. Bounded by the
    /// allowlist cap (64) times the returned groups.
    private func sources(
        grouping: [UsageLedgerGrouping],
        predicates: (sql: String, bindings: [UsageLedgerBinding]),
        limit: Int,
        selected: Set<GroupKey>
    ) throws -> [GroupKey: [String]] {
        let groups = groupSQL(grouping)
        let groupByClause = groups.groupBy.isEmpty ? "" : " GROUP BY \(groups.groupBy), f.measurement_source"
        let orderByClause = groups.orderBy.isEmpty ? "" : " ORDER BY \(groups.orderBy), f.measurement_source"
        let with = withSQL(grouping: grouping)
        let sql =
            "\(with.sql)SELECT \(groups.projection)f.measurement_source FROM \(with.source) f \(predicates.sql)"
            + "\(groupByClause)\(orderByClause) LIMIT ?;"
        var bindings = with.bindings + predicates.bindings
        bindings.append(.int64(Int64((limit + 1) * UsageLedgerQueryLimits.maximumMeasurementSources)))

        var result: [GroupKey: [String]] = [:]
        try store.withStatement(sql) { statement in
            try store.bindAll(statement, bindings)
            while try store.stepRow(statement) {
                var index: Int32 = 0
                var key: [String?] = []
                for _ in grouping {
                    key.append(store.columnText(statement, index))
                    index += 1
                }
                let source = store.columnText(statement, index) ?? ""
                let wrapped = GroupKey(key)
                guard selected.contains(wrapped) else { continue }
                result[wrapped, default: []].append(source)
            }
        }
        return result.mapValues { $0.sorted() }
    }
}
