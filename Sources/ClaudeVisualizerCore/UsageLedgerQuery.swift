import Foundation

/// Supported ingestion lanes are valid even before they have produced a fact.
/// Stored historical sources also remain queryable across adapter upgrades.
public enum UsageLedgerMeasurementSources {
    public static let supported = (CLILedgerMeasurementSource.all + HermesLedgerMeasurementSource.all
        + OpenCodeLedgerMeasurementSource.all + MachineHistoryMeasurementSource.all
        + UsageLedgerLegacyLane.allCases.map(\.measurementSource)
        + AntigravityRoots.measurementSources).sorted()
}

extension UsageLedgerStore {
    /// Bounded inventory across ALL periods, never just the requested window.
    public func queryMeasurementSources() throws -> [String] {
        try withStatement("SELECT DISTINCT measurement_source FROM usage_fact ORDER BY measurement_source LIMIT 64;") { statement in
            var sources: [String] = []
            while try stepRow(statement) {
                if let source = columnText(statement, 0), ReadOnlySafeTokens.isSafe(source) { sources.append(source) }
            }
            return sources
        }
    }
}

/// Grouping dimensions for a ledger query. Each case maps to a FIXED SQL
/// expression from a static catalog: no caller text ever reaches a statement,
/// and the values are always bound.
public enum UsageLedgerGrouping: String, CaseIterable, Sendable {
    case day
    case week
    case machine
    case installation
    case harness
    case profile = "profile"
    case project
    case parentSession = "parent_session"
    case childSession = "child_session"
    case provider
    case model
    case billingClass = "billing_class"
    case quality
    /// Round 3 (hourly Analytics): the UTC hour of the fact's own source
    /// instant, as a local accounting `YYYY-MM-DDTHH` key. Only meaningful for
    /// sources that write one fact per call stamped with that call's time
    /// (`UsageHistoryHours.measurementSources`); a day accumulator's instant
    /// says nothing about its hour. Never part of the read-only query documents, whose
    /// vocabulary is its own (`ReadOnlyQueryRequest`).
    case hour

    /// The grain whose rows actually carry this dimension's key.
    var requiredGrain: UsageLedgerPeriodGrain? {
        switch self {
        case .day, .hour: return .day
        case .week: return .week
        default: return nil
        }
    }

    /// Static, ordered SQL projection for this dimension.
    var sqlExpression: String {
        switch self {
        case .day: return "f.day_key"
        case .week: return "f.week_key"
        case .machine: return "(SELECT i.machine_id FROM installation i WHERE i.installation_id = f.installation_id)"
        case .installation: return "f.installation_id"
        case .harness: return "f.harness"
        case .profile: return "CASE WHEN f.harness = 'hermes' THEN f.profile_id END"
        case .project: return "f.attributed_project"
        case .parentSession: return "f.parent_session_id"
        case .childSession: return "f.child_session_id"
        case .provider: return "CASE WHEN lower(f.provider) IN ('openai', 'openai-codex') THEN 'openai' ELSE f.provider END"
        case .model: return UsagePricingResolution.modelSQL
        case .billingClass: return "f.billing_class"
        case .quality: return "f.quality"
        case .hour:
            // Shared by live queries and the closed-day rollup. Only the
            // fixed call sources carry an instant that identifies the hour.
            let calls = UsageHistoryHours.factSources.map { "'\($0)'" }.joined(separator: ",")
            return "CASE WHEN f.measurement_source IN (\(calls)) THEN vis_accounting_hour(f.source_at_ms) END"
        }
    }
}

/// Query caps. Every one of these is enforced BEFORE SQLite is touched.
public enum UsageLedgerQueryLimits {
    /// A source allowlist longer than this is a bug, not a query.
    public static let maximumMeasurementSources = 64
    /// More than four grouping dimensions stops being a bounded aggregation.
    public static let maximumGroupings = 4
    /// Maximum returned groups/aggregates in one call.
    public static let maximumLimit = 5_000
    /// A day-grain window is capped so the scan is bounded.
    public static let maximumDayRange = 400
    /// A week-grain window is capped the same way.
    public static let maximumWeekRange = 64
    /// #214: rows of one read that keeps a folded choice's values apart.
    static let maximumFoldedLimit = 250_000
}

/// A bounded, explicit query.
///
/// There is no implicit "all time" and no implicit source set: a query must name
/// a closed period and a non-empty measurement-source allowlist, so a caller can
/// never accidentally read or sum a source it did not opt into.
public struct UsageLedgerFilter: Equatable, Sendable {
    public var projectAssignments: [String: String]? = nil
    public var projectGroups: [String: [String]]? = nil
    public var projectMemberBreakdown = false
    public var projectMixedOnly = false
    public var grain: UsageLedgerPeriodGrain
    public var periodFrom: String?
    public var periodTo: String?
    public var measurementSources: [String]
    public var installationID: String?
    public var harness: UsageHarness?
    public var profileID: String?
    public var projectID: String?
    public var parentSessionID: String?
    public var childSessionID: String?
    public var provider: String?
    public var model: String?
    public var billingClass: BillingClass?
    public var quality: MeasurementQuality?
    /// #214: every raw value a menu choice stands for ("Other machine" is one
    /// per hidden name), matched in one read. Project values are repositories
    /// with `projectMemberBreakdown`, else group names.
    var profileIDs: [String]?
    var projectIDs: [String]?
    var models: [String]?
    /// s127 — WEEK facts a DAY-grain read may fold in (see
    /// `UsageLedgerWeekComposition`). Empty (the default) reads one grain only,
    /// exactly as before.
    public var uncoveredWeeks: [UsageLedgerWeekSpan]

    public init(
        grain: UsageLedgerPeriodGrain = .day,
        periodFrom: String? = nil,
        periodTo: String? = nil,
        measurementSources: [String] = [],
        installationID: String? = nil,
        harness: UsageHarness? = nil,
        profileID: String? = nil,
        projectID: String? = nil,
        parentSessionID: String? = nil,
        childSessionID: String? = nil,
        provider: String? = nil,
        model: String? = nil,
        billingClass: BillingClass? = nil,
        quality: MeasurementQuality? = nil,
        uncoveredWeeks: [UsageLedgerWeekSpan] = []
    ) {
        self.uncoveredWeeks = uncoveredWeeks
        self.grain = grain
        self.periodFrom = periodFrom
        self.periodTo = periodTo
        self.measurementSources = measurementSources
        self.installationID = installationID
        self.harness = harness
        self.profileID = profileID
        self.projectID = projectID
        self.parentSessionID = parentSessionID
        self.childSessionID = childSessionID
        self.provider = provider
        self.model = model
        self.billingClass = billingClass
        self.quality = quality
    }

    public func validate() throws {
        guard measurementSources.count <= UsageLedgerQueryLimits.maximumMeasurementSources else {
            throw UsageLedgerError.tooManyMeasurementSources(measurementSources.count)
        }
        guard !measurementSources.isEmpty else {
            throw UsageLedgerError.emptyMeasurementSourceAllowlist
        }
        for source in measurementSources {
            try UsageLedgerFact.validateIdentifier(source, field: "measurement_source", required: true)
        }
        try UsageLedgerFact.validateIdentifier(installationID, field: "installation_id", required: false)
        try UsageLedgerFact.validateIdentifier(profileID, field: "profile_id", required: false)
        try UsageLedgerFact.validateIdentifier(parentSessionID, field: "parent_session_id", required: false)
        try UsageLedgerFact.validateIdentifier(childSessionID, field: "child_session_id", required: false)
        try UsageLedgerFact.validateIdentifier(provider, field: "provider", required: false)
        try UsageLedgerFact.validateIdentifier(model, field: "model", required: false)
        for id in profileIDs ?? [] { try UsageLedgerFact.validateIdentifier(id, field: "profile_id", required: false) }
        for id in models ?? [] { try UsageLedgerFact.validateIdentifier(id, field: "model", required: false) }

        guard let from = periodFrom, let to = periodTo else {
            throw UsageLedgerError.missingPeriodRange(grain: grain.rawValue)
        }
        switch grain {
        case .day:
            guard AccountingCalendar.isValidDayKey(from) else {
                throw UsageLedgerError.invalidPeriodKey(field: "period_from", value: from)
            }
            guard AccountingCalendar.isValidDayKey(to) else {
                throw UsageLedgerError.invalidPeriodKey(field: "period_to", value: to)
            }
            guard let distance = AccountingCalendar.dayKeyDistance(from: from, to: to) else {
                throw UsageLedgerError.invalidArgument("period range is not comparable")
            }
            guard distance >= 0 else {
                throw UsageLedgerError.invalidArgument("period range is reversed")
            }
            // A composed read covers whole ISO weeks, so its day span may reach
            // the week bound (64 weeks = 448 days) rather than the day bound.
            let dayBound = uncoveredWeeks.isEmpty
                ? UsageLedgerQueryLimits.maximumDayRange
                : max(UsageLedgerQueryLimits.maximumDayRange, UsageLedgerQueryLimits.maximumWeekRange * 7)
            guard distance + 1 <= dayBound else {
                throw UsageLedgerError.dayRangeTooLong(distance + 1)
            }
            guard uncoveredWeeks.count <= UsageLedgerQueryLimits.maximumWeekRange else {
                throw UsageLedgerError.weekRangeTooLong(uncoveredWeeks.count)
            }
            for span in uncoveredWeeks {
                try span.validate()
            }
        case .week:
            guard uncoveredWeeks.isEmpty else {
                throw UsageLedgerError.invalidArgument("week composition is a day-grain read")
            }
            guard AccountingCalendar.isValidWeekKey(from) else {
                throw UsageLedgerError.invalidPeriodKey(field: "period_from", value: from)
            }
            guard AccountingCalendar.isValidWeekKey(to) else {
                throw UsageLedgerError.invalidPeriodKey(field: "period_to", value: to)
            }
            guard let weeks = AccountingCalendar.weekKeyDistance(from: from, to: to) else {
                throw UsageLedgerError.invalidArgument("period range is not comparable")
            }
            guard weeks >= 0 else {
                throw UsageLedgerError.invalidArgument("period range is reversed")
            }
            guard weeks + 1 <= UsageLedgerQueryLimits.maximumWeekRange else {
                throw UsageLedgerError.weekRangeTooLong(weeks + 1)
            }
        }
    }
}

extension UsageLedgerFilter {
    /// The choices of several values. A read groups by these as well, so each
    /// value keeps the rows a read of it alone would return.
    var foldedDimensions: [UsageLedgerGrouping] {
        [(UsageLedgerGrouping.profile, profileIDs), (.project, projectIDs), (.model, models)]
            .compactMap { ($0.1?.count ?? 0) > 1 ? $0.0 : nil }
    }

    /// Values travel as one bound JSON list, whatever their number.
    func choicePredicates(modelSQL: String, rawColumnsOnly: Bool = false) -> (clauses: [String], bindings: [UsageLedgerBinding]) {
        var clauses: [String] = [], bindings: [UsageLedgerBinding] = []
        func match(_ column: String, _ values: [String]?, _ value: String = "j.value") {
            guard let values else { return }
            clauses.append("\(column) IN (SELECT \(value) FROM json_each(?) j)")
            bindings.append(.text(UsageLedgerSettings.json(values)))
        }
        match("f.profile_id", profileIDs)
        guard !rawColumnsOnly else { return (clauses, bindings) }
        if projectMemberBreakdown {
            match("lower(f.allocated_repository)", projectIDs, "lower(\(GitProjectNames.lookupSQL("j.value")))")
        } else {
            match("f.attributed_project", projectIDs, "lower(j.value)")
        }
        match(modelSQL, models)
        return (clauses, bindings)
    }
}

extension UsageLedgerStore {
    /// `query`, keeping the values of folded choices apart: their dimensions
    /// follow `grouping` in every group key. The row bound allows for them.
    func queryChoices(_ filter: UsageLedgerFilter, grouping: [UsageLedgerGrouping]) throws -> UsageLedgerQueryResult {
        let folded = filter.foldedDimensions
        guard !folded.isEmpty else { return try query(filter, grouping: grouping, limit: UsageLedgerQueryLimits.maximumLimit) }
        try Self.validate(grouping: grouping, grain: filter.grain, limit: UsageLedgerQueryLimits.maximumLimit)
        try filter.validate()
        return try UsageLedgerQueryEngine.make(store: self, filter: filter, grain: filter.grain)
            .run(grouping: grouping + folded, limit: UsageLedgerQueryLimits.maximumFoldedLimit)
    }
}

extension UsageLedgerStore {
    /// #241: `query` with every group of the period, for a caller that ranks
    /// the groups by size before it keeps a few. `query` returns its first
    /// `limit` groups in KEY order, so a caller that cut there and sorted
    /// afterwards published whichever keys sorted first, not the largest. The
    /// read is still bounded (`maximumFoldedLimit` groups); `truncated` says
    /// when that bound was reached.
    func queryAllGroups(_ filter: UsageLedgerFilter, grouping: [UsageLedgerGrouping]) throws -> UsageLedgerQueryResult {
        try Self.validate(grouping: grouping, grain: filter.grain, limit: UsageLedgerQueryLimits.maximumLimit,
                          weekKeyedDays: !filter.uncoveredWeeks.isEmpty)
        try filter.validate()
        return try withRollupWindow(filter) {
            try UsageLedgerQueryEngine.make(store: self, filter: filter, grain: filter.grain)
                .run(grouping: grouping, limit: UsageLedgerQueryLimits.maximumFoldedLimit)
        }
    }
}

extension UsageLedgerStore {
    /// #241: the distinct group keys of the facts `filter` selects, with no
    /// aggregate (bounded like `queryAllGroups`). Same predicates and group
    /// expressions as `query`, for a caller that needs only which values
    /// occur together (a session and its parent), not their sums.
    func queryGroupKeys(_ filter: UsageLedgerFilter, grouping: [UsageLedgerGrouping]) throws -> (keys: [[String?]], truncated: Bool) {
        guard !grouping.isEmpty else { return ([], false) }
        try Self.validate(grouping: grouping, grain: filter.grain, limit: UsageLedgerQueryLimits.maximumLimit,
                          weekKeyedDays: !filter.uncoveredWeeks.isEmpty)
        try filter.validate()
        return try withRollupWindow(filter) {
            let engine = UsageLedgerQueryEngine.make(store: self, filter: filter, grain: filter.grain)
            let context = engine.withSQL(grouping: grouping), predicates = engine.predicateSQL()
            let groups = grouping.map { engine.expression(for: $0) }.joined(separator: ", ")
            let sql = "\(context.sql)SELECT \(groups) FROM \(context.source) f \(predicates.sql) GROUP BY \(groups) LIMIT ?;"
            let limit = UsageLedgerQueryLimits.maximumFoldedLimit
            var keys: [[String?]] = []
            try withStatement(sql) { statement in
                try bindAll(statement, context.bindings + predicates.bindings + [.int64(Int64(limit + 1))])
                while try stepRow(statement) {
                    keys.append(grouping.indices.map { columnText(statement, Int32($0)) })
                }
            }
            let truncated = keys.count > limit
            if truncated { keys.removeLast(keys.count - limit) }
            return (keys, truncated)
        }
    }
}

/// Money totals with the kinds kept SEPARATE. There is deliberately no combined
/// total: summing actual API spend into "estimated API-equivalent" value would
/// invent a number the sources never reported.
public struct UsageLedgerMoneyTotals: Equatable, Sendable {
    public let actualAPI: MicroUSD
    public let estimatedAPI: MicroUSD
    public let subscriptionAPIEquivalent: MicroUSD
    public let sourceReportedUnknown: MicroUSD
    /// How many facts contributed to each kind (a fact with no money rows for a
    /// kind contributes nothing to it).
    public let factCounts: [MoneyKind: Int]

    public init(
        actualAPI: MicroUSD,
        estimatedAPI: MicroUSD,
        subscriptionAPIEquivalent: MicroUSD,
        sourceReportedUnknown: MicroUSD,
        factCounts: [MoneyKind: Int]
    ) {
        self.actualAPI = actualAPI
        self.estimatedAPI = estimatedAPI
        self.subscriptionAPIEquivalent = subscriptionAPIEquivalent
        self.sourceReportedUnknown = sourceReportedUnknown
        self.factCounts = factCounts
    }

    public static let zero = UsageLedgerMoneyTotals(
        actualAPI: .zero,
        estimatedAPI: .zero,
        subscriptionAPIEquivalent: .zero,
        sourceReportedUnknown: .zero,
        factCounts: [:]
    )

    public func amount(for kind: MoneyKind) -> MicroUSD? {
        switch kind {
        case .actualAPI: return actualAPI
        case .estimatedAPI: return estimatedAPI
        case .subscriptionAPIEquivalent: return subscriptionAPIEquivalent
        case .sourceReportedUnknown: return sourceReportedUnknown
        case .fixedSubscriptionFee, .unsupported: return nil
        }
    }
}

/// One group of facts, summed with typed coverage.
public struct UsageLedgerAggregate: Equatable, Sendable {
    /// Group key in the query's grouping order. `nil` marks an unset dimension
    /// (for example a fact with no profile), which is never coerced to "-".
    public let groupKey: [String?]
    public let factCount: Int
    public let counters: UsageLedgerCounts
    /// Per-counter count of contributing facts that actually had a value.
    public let counterCoverage: [String: Int]
    public let money: UsageLedgerMoneyTotals
    public let qualityCounts: [MeasurementQuality: Int]
    public var pricingGaps: [String: Int] = [:]
    public var moneyBasis = UsageMoneyBasis()
    /// Sum of the report's per-fact picks, distinct from the raw money by kind.
    var reportPrice: UsageReportDashboard.APIPrice?
    public var userPricedFacts: Int64 = 0
    public var noPriceTokens: Int64 = 0
    public let measurementSources: [String]
    public let earliestSourceAtMs: Int64?
    public let latestSourceAtMs: Int64?

    public init(
        groupKey: [String?],
        factCount: Int,
        counters: UsageLedgerCounts,
        counterCoverage: [String: Int],
        money: UsageLedgerMoneyTotals,
        qualityCounts: [MeasurementQuality: Int],
        measurementSources: [String],
        earliestSourceAtMs: Int64?,
        latestSourceAtMs: Int64?
    ) {
        self.groupKey = groupKey
        self.factCount = factCount
        self.counters = counters
        self.counterCoverage = counterCoverage
        self.money = money
        self.qualityCounts = qualityCounts
        self.measurementSources = measurementSources
        self.earliestSourceAtMs = earliestSourceAtMs
        self.latestSourceAtMs = latestSourceAtMs
    }
}

/// Result of one query. The grain label is mandatory: mixed-grain output is
/// never merged into a single number.
public struct UsageLedgerQueryResult: Equatable, Sendable {
    public let grain: UsageLedgerPeriodGrain
    public let grouping: [UsageLedgerGrouping]
    public let aggregates: [UsageLedgerAggregate]
    public let truncated: Bool

    public init(
        grain: UsageLedgerPeriodGrain,
        grouping: [UsageLedgerGrouping],
        aggregates: [UsageLedgerAggregate],
        truncated: Bool
    ) {
        self.grain = grain
        self.grouping = grouping
        self.aggregates = aggregates
        self.truncated = truncated
    }
}

/// Bound parameter for a static statement.
enum UsageLedgerBinding: Equatable {
    case text(String?)
    case int64(Int64?)
}

/// What every ledger read is built from: the engine's static SQL pieces, so
/// callers that add their own aggregate (`UsageHistoryCollector.apiPriceByGroup`,
/// `LedgerWeeklyTotals`) read the same facts with the same predicates as the
/// engine's own query. `UsageLedgerQueryEngine` (fold over the lift) and the
/// pre-C1 `UsageLedgerLegacyQueryEngine` (the oracle) both provide them.
protocol UsageLedgerFoldEngine {
    func withSQL(grouping: [UsageLedgerGrouping]) -> (sql: String, bindings: [UsageLedgerBinding], source: String)
    func predicateSQL() -> (sql: String, bindings: [UsageLedgerBinding])
    func run(grouping: [UsageLedgerGrouping], limit: Int) throws -> UsageLedgerQueryResult
    /// #177 C2: the aggregate of one per-fact value over the rows `f` of
    /// `withSQL` (allocated where the engine allocates it).
    func measure(_ measure: UsageLedgerMeasure) -> String
    /// A grouping's plain expression on the row `f` (no week composition).
    func groupExpression(_ dimension: UsageLedgerGrouping) -> String
    /// The expression `run` groups by (project shares, composed weeks).
    func expression(for dimension: UsageLedgerGrouping) -> String
}

/// Per-fact values callers sum on their own (history prices, weekly totals).
enum UsageLedgerMeasure {
    case apiPrice, payPerUse, payPerUseEstimated, contextTier, unknownPrice
    /// Usage reports' per-fact API price parts (#30).
    case reportRecorded, reportEstimated, reportReported, reportUnpriced
    case apiEstimated, apiUnpriced
}

extension UsageLedgerFoldEngine {
    var reportPriceColumns: [String] {
        [measure(.reportRecorded), measure(.reportEstimated), measure(.reportReported), measure(.reportUnpriced)]
    }
}

extension UsageLedgerStore {
    func reportPrice(_ statement: OpaquePointer, startingAt index: Int32) -> UsageReportDashboard.APIPrice {
        .init(recordedMicroUSD: columnInt64(statement, index) ?? 0,
              estimatedMicroUSD: columnInt64(statement, index + 1) ?? 0,
              reportedMicroUSD: columnInt64(statement, index + 2) ?? 0,
              unpricedTokens: columnInt64(statement, index + 3) ?? 0)
    }
}

extension UsageLedgerQueryEngine {
    /// The engine for one read: the lift/fold engine, or the pre-C1 engine
    /// while `UsageLedgerFoldOracle.usesLegacyEngine` is set.
    static func make(store: UsageLedgerStore, filter: UsageLedgerFilter, grain: UsageLedgerPeriodGrain) -> any UsageLedgerFoldEngine {
        if UsageLedgerFoldOracle.usesLegacyEngine { return UsageLedgerLegacyQueryEngine(store: store, filter: filter, grain: grain) }
        return UsageLedgerQueryEngine(store: store, filter: filter, grain: grain)
    }
}

extension UsageLedgerLegacyQueryEngine: UsageLedgerFoldEngine {
    func value(_ value: UsageLedgerLift.Value) -> String {
        switch value {
        case .machine: return UsageLedgerGrouping.machine.sqlExpression
        case .model: return UsagePricingResolution.modelSQL
        case .gap: return UsagePricingResolution.gapSQL
        case .userPrice: return UsagePricingResolution.userPriceSQL
        case .noPriceTokens: return UsagePricingResolution.noPriceTokensSQL
        case .apiPrice: return UsagePricingResolution.apiPriceSQL
        case .payPerUse: return UsagePricingResolution.payPerUseSQL
        case .payPerUseEstimated: return UsagePricingResolution.payPerUseEstimatedSQL
        case .contextTier: return UsagePricingResolution.contextTierEstimateSQL
        case .unknownPrice: return LedgerWeeklyTotals.unknownPriceSQL
        case .reportRecorded: return UsagePricingResolution.reportRecordedSQL
        case .reportEstimated: return UsagePricingResolution.reportEstimatedSQL
        case .apiEstimated: return UsagePricingResolution.apiEstimatedSQL
        case .apiUnpriced: return UsagePricingResolution.apiUnpricedSQL
        case .reportUnpriced: return UsagePricingResolution.reportUnpricedSQL
        case .reportReported: return UsagePricingResolution.reportReportedSQL
        case .toolEstimate: return UsagePricingResolution.toolEstimateSQL
        case .visualizerEstimate: return UsagePricingResolution.visualizerEstimateSQL
        case .visualizerEquivalent: return UsagePricingResolution.visualizerEquivalentSQL
        case .unattributedEquivalent: return UsagePricingResolution.unattributedEquivalentSQL
        }
    }

    func groupExpression(_ dimension: UsageLedgerGrouping) -> String { dimension.sqlExpression }

    func measure(_ measure: UsageLedgerMeasure) -> String {
        switch measure {
        case .apiPrice: return "sum(\(allocated(value(.apiPrice))))"
        case .payPerUse: return "sum(\(allocated(value(.payPerUse))))"
        case .payPerUseEstimated: return "sum(\(allocated(value(.payPerUseEstimated))))"
        case .contextTier: return "sum(\(value(.contextTier)))"
        case .unknownPrice: return "sum(\(value(.unknownPrice)))"
        case .reportRecorded: return "sum(\(allocated(value(.reportRecorded))))"
        case .reportEstimated: return "sum(\(allocated(value(.reportEstimated))))"
        case .apiEstimated: return "sum(\(allocated(value(.apiEstimated))))"
        case .apiUnpriced: return "sum(\(allocated(value(.apiUnpriced))))"
        case .reportUnpriced: return "sum(\(allocated(value(.reportUnpriced))))"
        case .reportReported: return "sum(\(allocated(value(.reportReported))))"
        }
    }
}

/// Builds and runs the ledger's bounded aggregation as a fold over the lift
/// (#177 C1, `UsageLedgerLift`): one statement per query that sums lifted
/// per-fact columns, never re-pricing a fact.
///
/// SQL text is assembled ONLY from the static fragments below plus a run of `?`
/// placeholders; every value travels as a bound parameter.
struct UsageLedgerQueryEngine: UsageLedgerFoldEngine {
    let store: UsageLedgerStore
    let filter: UsageLedgerFilter
    let grain: UsageLedgerPeriodGrain

    private var periodColumn: String { grain == .day ? "f.day_key" : "f.week_key" }

    private var isComposed: Bool { grain == .day && !filter.uncoveredWeeks.isEmpty }

    /// The read's settings when a rollup read holds them (one settings
    /// snapshot for the whole read), else the current settings.
    private var projectGroups: [String: [String]] {
        UsageLedgerSettings.normalized(filter.projectGroups ?? store.activeRollupRead?.groups ?? UsageLedgerSettings.groups())
    }
    private var projectAssignments: [String: String] {
        filter.projectAssignments ?? store.activeRollupRead?.assignments ?? UsageLedgerSettings.assignments()
    }
    private var allocatesProjects: Bool {
        filter.projectMemberBreakdown || (filter.projectID.map { projectGroups[$0.lowercased()] == nil && !$0.hasPrefix(UsageProjectAssignments.noProjectPrefix) } ?? false)
    }

    private func usesProjects(_ grouping: [UsageLedgerGrouping]) -> Bool { grouping.contains(.project) || filter.projectID != nil || filter.projectIDs != nil }

    func groupExpression(_ dimension: UsageLedgerGrouping) -> String {
        switch dimension {
        case .model: return "f.lift_model"
        case .hour: return "f.hour_key"
        default: return dimension.sqlExpression
        }
    }

    func measure(_ measure: UsageLedgerMeasure) -> String {
        switch measure {
        case .apiPrice: return "sum(f.ap)"
        case .payPerUse: return "sum(f.ppu)"
        case .payPerUseEstimated: return "sum(f.ppue)"
        case .contextTier: return "sum(f.ctx)"
        case .unknownPrice: return "sum(f.unk)"
        case .reportRecorded: return "sum(f.rpr)"
        case .reportEstimated: return "sum(f.rpe)"
        case .apiEstimated: return "sum(f.ape)"
        case .apiUnpriced: return "sum(f.apu)"
        case .reportUnpriced: return "sum(f.rpt)"
        case .reportReported: return "sum(f.rpu)"
        }
    }

    /// Where one statement's facts come from (#177 C2).
    private struct Plan {
        /// Lift the statement's own facts (no TEMP lift covers it).
        var inline = false
        /// The TEMP lift holds only live facts; `table` serves the rest.
        var partial = false
        var table: UsageLedgerRollups.Table?
    }

    private func plan(_ grouping: [UsageLedgerGrouping]) -> Plan {
        guard let window = store.activeLiftWindow, window.covers(filter, grain: grain) else {
            if store.activeRollupRead?.partial == true { record("outsideWindow", grouping) }
            return Plan(inline: true)
        }
        guard let read = store.activeRollupRead, read.partial else { return Plan() }
        let projects = usesProjects(grouping)
        let allocates = projects && allocatesProjects
        let sessions = grouping.contains(.parentSession) || grouping.contains(.childSession)
            || filter.parentSessionID != nil || filter.childSessionID != nil
        let hours = grouping.contains(.hour)
        if hours && (sessions || allocates) {
            record("hourWithSessionOrAllocation", grouping)
            return Plan(inline: true)
        }
        if projects, !store.rollupCovers(read, assignmentsJSON: UsageLedgerSettings.json(projectAssignments),
                                         groupsJSON: UsageLedgerSettings.json(projectGroups)) {
            record("projectSettingsOverride", grouping)
            return Plan(inline: true)
        }
        guard grain == .day else { return Plan(partial: true) }
        let table: UsageLedgerRollups.Table
        switch (allocates, sessions, hours) {
        case (_, _, true): table = .hour
        case (true, true, _): table = .allocSession
        case (true, false, _): table = .alloc
        case (false, true, _): table = .session
        case (false, false, _): table = .cell
        }
        return Plan(partial: true, table: table)
    }

    private func record(_ reason: String, _ grouping: [UsageLedgerGrouping]) {
        var parts = ["grain=\(grain.rawValue)", "grouping=\(grouping.map(\.rawValue).joined(separator: "+"))"]
        if filter.projectID != nil || filter.projectIDs != nil { parts.append("projectFilter") }
        if filter.projectMemberBreakdown { parts.append("memberBreakdown") }
        if filter.projectMixedOnly { parts.append("mixedOnly") }
        if filter.parentSessionID != nil || filter.childSessionID != nil { parts.append("sessionFilter") }
        if filter.projectAssignments != nil || filter.projectGroups != nil { parts.append("explicitProjectMaps") }
        if !filter.uncoveredWeeks.isEmpty { parts.append("composed") }
        UsageLedgerRollupFallbacks.shared.record(reason, shape: parts.joined(separator: " "))
    }

    /// The project relation over a lift `lift`: the pre-C1 assignment, group
    /// and attribution joins (one row per matching attribution and
    /// assignment row), then one row per allocation share when `allocates`.
    /// Binds the assignments JSON, then the groups JSON. The rollups build
    /// their rows with exactly these CTEs.
    static func projectCTEs(lift: String, allocates: Bool) -> [String] {
        var ctes = [
            "project_assignments(profile, project) AS (SELECT lower(x.key), CASE WHEN lower(x.value) IN (SELECT name FROM project_groups) THEN x.value ELSE \(GitProjectNames.lookupSQL("x.value")) END FROM json_each(?) x)",
            "project_groups(name, members) AS MATERIALIZED (SELECT lower(g.key), (SELECT json_group_array(\(GitProjectNames.lookupSQL("m.value"))) FROM json_each(g.value) m) FROM json_each(?) g)",
            "project_base AS (SELECT f.*, pa.project assigned, pg.members members, coalesce(t.value,'[]') touched FROM \(lift) f LEFT JOIN project_assignments pa ON f.harness = 'hermes' AND pa.profile = lower(f.profile_id) LEFT JOIN project_groups pg ON pg.name = lower(pa.project) LEFT JOIN json_each(f.lift_touched) t)",
            "project_candidates AS (SELECT *, (SELECT json_group_array(value) FROM (SELECT DISTINCT lower(\(GitProjectNames.lookupSQL("j.value"))) value FROM json_each(touched) j WHERE lower(\(GitProjectNames.lookupSQL("j.value"))) IN (SELECT lower(value) FROM json_each(members)) ORDER BY value)) eligible FROM project_base)",
            // Only Hermes joined an assignment. All other sources also
            // contribute to the same selectable unassigned project.
            "project_resolved AS (SELECT *, lower(coalesce(resolved_repo, CASE WHEN members IS NULL THEN assigned WHEN json_array_length(eligible)>0 THEN assigned END, 'no-project:')) attributed_project FROM project_candidates)"
        ]
        if allocates {
            ctes.append("usage_input AS (SELECT r.*, coalesce(r.resolved_repo, CASE WHEN r.members IS NULL THEN r.assigned ELSE j.value END) allocated_repository, CASE WHEN r.resolved_repo IS NULL AND r.members IS NOT NULL THEN max(1,json_array_length(r.eligible)) ELSE 1 END allocation_n, coalesce(j.key,0) allocation_ordinal FROM project_resolved r LEFT JOIN json_each(CASE WHEN r.resolved_repo IS NULL AND r.members IS NOT NULL THEN r.eligible ELSE '[null]' END) j)")
        } else {
            ctes.append("usage_input AS (SELECT r.*, coalesce(resolved_repo, assigned) allocated_repository, 1 allocation_n, 0 allocation_ordinal FROM project_resolved r)")
        }
        return ctes
    }

    /// The CTEs of one statement: the composed read's week table (one row per
    /// ISO week whose week facts MAY fold in, with that week's first and last
    /// accounting day, computed by `AccountingCalendar`, never by SQL date
    /// arithmetic), the inline lift unless the TEMP lift covers the query,
    /// then the project expressions over the lift.
    func withSQL(grouping: [UsageLedgerGrouping]) -> (sql: String, bindings: [UsageLedgerBinding], source: String) {
        var ctes: [String] = [], bindings: [UsageLedgerBinding] = []
        if isComposed {
            let rows = Array(repeating: "(?, ?, ?)", count: filter.uncoveredWeeks.count).joined(separator: ", ")
            ctes.append("wk(week_key, first_day, last_day) AS (VALUES \(rows))")
            for span in filter.uncoveredWeeks { bindings += [.text(span.weekKey), .text(span.firstDayKey), .text(span.lastDayKey)] }
        }
        let projects = usesProjects(grouping)
        let allocates = projects && allocatesProjects
        let plan = plan(grouping)
        var lift = UsageLedgerLift.tableName
        if plan.inline {
            // Only the raw-column predicates select the facts to lift; the
            // statement applies every predicate again over the lift.
            let prefilter = predicates(rawColumnsOnly: true)
            ctes += UsageLedgerLift.ctes(where: prefilter.sql, projects: projects)
            bindings += prefilter.bindings
            lift = UsageLedgerLift.inlineSource
            SettledWork.shared.add(.inlineLifts)
        } else if plan.partial && !projects {
            // Facts lifted only for a project query's stale profiles: their
            // rows still serve this query.
            lift = "(SELECT * FROM \(UsageLedgerLift.tableName) WHERE live_all = 1)"
        }
        var live = lift
        if projects {
            // The assignment and group joins are the pre-C1 ones; the
            // attribution rows come back from `lift_touched` one per
            // matching row, as the old LEFT JOIN produced them.
            ctes += Self.projectCTEs(lift: lift, allocates: allocates)
            bindings += [.text(UsageLedgerSettings.json(projectAssignments)), .text(UsageLedgerSettings.json(projectGroups))]
            live = "usage_input"
        }
        // #177 C2: every statement folds rows of one shape: one per lifted
        // fact (or allocation share), plus the persisted rows of the clean
        // days, minus the rows whose settings dependency is stale.
        ctes.append("fold_live AS (SELECT \(UsageLedgerRollups.liveProjection(projects: projects, allocates: allocates)) FROM \(live) f)")
        guard let table = plan.table else {
            return ("WITH " + ctes.joined(separator: ", ") + " ", bindings, "fold_live")
        }
        var exclusions = ["NOT (r.sh_key IS NOT NULL AND (r.day_key, r.sh_key) IN (SELECT day_key, sh_key FROM temp.vis_rollup_sh))"]
        if projects {
            exclusions.append("NOT (r.harness = 'hermes' AND r.profile_id IS NOT NULL AND r.profile_id IN (SELECT profile_id FROM temp.vis_rollup_proj))")
        } else if !table.allocates {
            exclusions.append("r.primary_row = 1")
        }
        ctes.append("fold_rows AS (SELECT \(table.rowProjection) FROM \(table.rawValue) r WHERE r.day_key BETWEEN ? AND ? "
            + "AND r.day_key IN (SELECT day_key FROM temp.vis_rollup_clean) AND \(exclusions.joined(separator: " AND ")) "
            + "UNION ALL SELECT * FROM fold_live)")
        bindings += [.text(filter.periodFrom), .text(filter.periodTo)]
        return ("WITH " + ctes.joined(separator: ", ") + " ", bindings, "fold_rows")
    }

    /// The static SQL expression for one grouping. In a composed read a day
    /// fact is keyed by the ISO week its day belongs to, so a `week` grouping
    /// puts a week's day facts and its (uncovered) week fact in one row.
    func expression(for dimension: UsageLedgerGrouping) -> String {
        if dimension == .project && filter.projectMemberBreakdown { return "lower(f.allocated_repository)" }
        guard isComposed, dimension == .week else { return groupExpression(dimension) }
        return "COALESCE(f.week_key, (SELECT wk.week_key FROM wk WHERE f.day_key BETWEEN wk.first_day AND wk.last_day))"
    }

    /// Predicates shared by every statement of one query.
    func predicateSQL() -> (sql: String, bindings: [UsageLedgerBinding]) {
        predicates(rawColumnsOnly: false)
    }

    /// `rawColumnsOnly`: just the predicates on stored `usage_fact` columns
    /// (the inline lift's selection); otherwise every predicate, over the
    /// lift's columns.
    private func predicates(rawColumnsOnly: Bool) -> (sql: String, bindings: [UsageLedgerBinding]) {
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
        if !rawColumnsOnly, let projectID = filter.projectID {
            let column = allocatesProjects && projectGroups[projectID.lowercased()] == nil ? "lower(f.allocated_repository)" : "f.attributed_project"
            if projectGroups[projectID.lowercased()] != nil || projectID.hasPrefix(UsageProjectAssignments.noProjectPrefix) {
                clauses.append("\(column) = lower(?)")
            } else {
                clauses.append("\(column) = lower(\(GitProjectNames.lookupSQL("?")))")
                bindings.append(.text(projectID))
            }
            bindings.append(.text(projectID))
        }
        if !rawColumnsOnly, filter.projectMixedOnly { clauses.append("f.mixed = 1") }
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
        if !rawColumnsOnly, let model = filter.model {
            clauses.append("f.lift_model = ?")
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
        let choices = filter.choicePredicates(modelSQL: "f.lift_model", rawColumnsOnly: rawColumnsOnly)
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

    /// Static aggregate projection over fold rows (`UsageLedgerRollups`):
    /// each row carries its facts' count and sums (allocated where the
    /// query allocates), so the fold is sums of sums. Money is a lifted
    /// per-fact column, so money rows can never multiply token sums.
    private func aggregateSQL() -> String {
        var parts: [String] = ["sum(f.n) AS fact_count"]
        for counter in Self.counterColumns {
            parts.append("sum(f.s_\(counter.column)) AS sum_\(counter.label)")
            parts.append("sum(f.c_\(counter.column)) AS coverage_\(counter.label)")
        }
        parts.append("min(f.t_min)")
        parts.append("max(f.t_max)")
        for kind in Self.moneyKinds {
            let literal = kind.rawValue
            parts.append("sum(f.mo_\(literal)) AS money_\(literal)")
            parts.append("sum(f.mf_\(literal)) AS moneyfacts_\(literal)")
        }
        for quality in Self.qualities {
            parts.append("sum(CASE WHEN f.quality = '\(quality.rawValue)' THEN f.n ELSE 0 END) AS quality_\(quality.rawValue)")
        }
        for gap in UsagePricingResolution.Gap.allCases {
            parts.append("sum(f.g_\(gap.rawValue))")
        }
        parts.append("sum(f.up)")
        parts.append("sum(f.npt)")
        parts.append("sum(f.tool_estimate)")
        parts.append("sum(f.visualizer_estimate)")
        parts.append("sum(f.visualizer_equivalent)")
        parts.append("sum(f.unattributed_equivalent)")
        parts.append(contentsOf: reportPriceColumns)
        // The pre-C1 engine read these in a second statement over the same
        // rows, grouped by (groups, source); one fold gives the same set.
        parts.append("json_group_array(DISTINCT f.measurement_source)")
        return parts.joined(separator: ", ")
    }

    func run(grouping: [UsageLedgerGrouping], limit: Int) throws -> UsageLedgerQueryResult {
        // The pre-C1 engine reads these options' columns only from its
        // project relation; without a project grouping or filter its SQL
        // fails, and so does this one (the same refusal).
        if (filter.projectMemberBreakdown || filter.projectMixedOnly), !usesProjects(grouping) {
            throw UsageLedgerError.invalidArgument("project options need a project grouping or filter")
        }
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
        if grouping.isEmpty, !rows.isEmpty { rows[0].sources = try ungroupedSources(limit: limit) }

        let aggregates = rows.map { row -> UsageLedgerAggregate in
            var aggregate = UsageLedgerAggregate(
                groupKey: row.groupKey,
                factCount: row.factCount,
                counters: row.counters,
                counterCoverage: row.coverage,
                money: row.money,
                qualityCounts: row.qualityCounts,
                measurementSources: row.sources,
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
        var sources: [String]
    }

    /// An UNGROUPED query's sources, exactly as the pre-C1 engine read them:
    /// its sources statement had no GROUP BY, so it returns one entry per
    /// matching fact, at most `(limit + 1) × 64` of them in the planner's
    /// scan order, sorted. Report read models take their contributing
    /// sources from these lists, so C1 keeps the statement verbatim (same
    /// text, same plan, same snapshot) to keep every report and its digest
    /// identical. It stops after that many rows and prices nothing unless a
    /// model filter asks. A source outside the first rows can be missing
    /// from the list; changing that changes report digests (a #177
    /// follow-up decision, not part of C1).
    private func ungroupedSources(limit: Int) throws -> [String] {
        let legacy = UsageLedgerLegacyQueryEngine(store: store, filter: filter, grain: grain)
        let with = legacy.withSQL(grouping: []), predicates = legacy.predicateSQL()
        let sql = "\(with.sql)SELECT f.measurement_source FROM \(with.source) f \(predicates.sql) LIMIT ?;"
        var bindings = with.bindings + predicates.bindings
        bindings.append(.int64(Int64((limit + 1) * UsageLedgerQueryLimits.maximumMeasurementSources)))
        return try store.withStatement(sql) { statement in
            try store.bindAll(statement, bindings)
            var sources: [String] = []
            while try store.stepRow(statement) { sources.append(store.columnText(statement, 0) ?? "") }
            return sources.sorted()
        }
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
                let userPriced = store.columnInt64(statement, index) ?? 0
                let noPriceTokens = store.columnInt64(statement, index + 1) ?? 0
                let sources = Self.sources(store.columnText(statement, index + 10))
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
                        userPricedFacts: userPriced,
                        noPriceTokens: noPriceTokens,
                        earliestSourceAtMs: earliest,
                        latestSourceAtMs: latest,
                        sources: sources
                    )
                )
            }
            return rows
        }
    }

    /// The group's distinct sources (a JSON array of strings), sorted.
    private static func sources(_ json: String?) -> [String] {
        guard let json, let values = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [Any] else { return [] }
        return values.map { ($0 as? String) ?? "" }.sorted()
    }
}

// MARK: - s127 week composition

/// One ISO week a DAY-grain read may cover with its weekly total, plus the
/// accounting days that week spans.
///
/// Live transcript lanes write day facts; weeks from before the transcripts
/// exist only as WEEK facts (the legacy weekly archive). A composed read folds
/// such a week fact in ONLY when the same installation and harness has no day
/// fact inside that week, so a week is counted from its days or from its
/// weekly total, never both.
public struct UsageLedgerWeekSpan: Equatable, Sendable {
    public let weekKey: String
    public let firstDayKey: String
    public let lastDayKey: String

    public init?(weekKey: String) {
        guard AccountingCalendar.isValidWeekKey(weekKey),
              let monday = AccountingCalendar.mondayStart(forWeekKey: weekKey) else { return nil }
        let first = AccountingCalendar.dayKey(for: monday)
        guard let last = AccountingCalendar.dayKey(first, shiftedByDays: 6) else { return nil }
        self.weekKey = weekKey
        self.firstDayKey = first
        self.lastDayKey = last
    }

    func validate() throws {
        guard let expected = UsageLedgerWeekSpan(weekKey: weekKey),
              expected.firstDayKey == firstDayKey, expected.lastDayKey == lastDayKey else {
            throw UsageLedgerError.invalidPeriodKey(field: "uncovered_week", value: weekKey)
        }
    }
}

public enum UsageLedgerWeekComposition {
    /// The weeks a calendar MONTH may take weekly totals from: the ISO weeks
    /// whose MONDAY falls inside the month. A week straddling two months is
    /// therefore attributed to exactly one of them (the month it starts in), so
    /// the months of a year still sum to its weeks.
    public static func weeks(forMonthKey monthKey: String) -> [UsageLedgerWeekSpan] {
        guard let days = AccountingCalendar.dayKeys(ofMonthKey: monthKey) else { return [] }
        var spans: [UsageLedgerWeekSpan] = []
        for day in days {
            guard let date = AccountingCalendar.date(fromDayKey: day) else { continue }
            let week = AccountingCalendar.weekKey(for: date)
            guard let span = UsageLedgerWeekSpan(weekKey: week), span.firstDayKey == day else { continue }
            spans.append(span)
        }
        return spans
    }

    /// The consecutive weeks `from...to` (bounded by the week-range cap).
    public static func weeks(from: String, to: String) -> [UsageLedgerWeekSpan]? {
        guard AccountingCalendar.isValidWeekKey(from), AccountingCalendar.isValidWeekKey(to) else { return nil }
        var spans: [UsageLedgerWeekSpan] = []
        var key = from
        while spans.count < UsageLedgerQueryLimits.maximumWeekRange {
            guard let span = UsageLedgerWeekSpan(weekKey: key) else { return nil }
            spans.append(span)
            if key == to { return spans }
            guard let next = AccountingCalendar.weekKey(key, shiftedByWeeks: 1) else { return nil }
            key = next
        }
        return nil
    }

    /// A day-grain filter that reads `weeks` whole: their day facts plus the
    /// weekly totals of the weeks with no day facts.
    public static func filter(
        weeks: [UsageLedgerWeekSpan],
        base: UsageLedgerFilter
    ) -> UsageLedgerFilter? {
        guard let first = weeks.first, let last = weeks.last else { return nil }
        var filter = base
        filter.grain = .day
        filter.periodFrom = first.firstDayKey
        filter.periodTo = last.lastDayKey
        filter.uncoveredWeeks = weeks
        return filter
    }
}
