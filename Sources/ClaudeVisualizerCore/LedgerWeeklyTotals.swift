import Foundation

/// Native weekly headlines and exported weekly values read the same durable
/// authority as reports. The legacy accumulator remains migration/archive state
/// until an explicit parity check proves it can be retired.
public enum LedgerWeeklyTotals {
    /// Idle computers still roll into a new week, without a new ingestion receipt.
    public static func refreshWeek(publishedWeek: String?, now: Date) -> String? {
        let current = AccountingCalendar.weekKey(for: now)
        return publishedWeek == current ? nil : current
    }
    public struct Value: Sendable, Equatable {
        public var tokens: Int
        public var activeSeconds: Double
        public var costUSD: Double
        public var sessionCount: Int
        public var unpricedFacts: Int = 0
        public var knownCostUSD: Double? { unpricedFacts == 0 ? costUSD : nil }
    }
    public static let measurementSources = HermesLedgerMeasurementSource.all + OpenCodeLedgerMeasurementSource.all
        + CLILedgerMeasurementSource.all + MachineHistoryMeasurementSource.all
        + UsageLedgerLegacyLane.allCases.map(\.measurementSource)

    public static func read(store: UsageLedgerStore, weekKey: String, installationID: String? = nil) throws -> [SessionProvider: Value] {
        try read(store: store, weekKey: weekKey, installationID: installationID, completeConversationScan: false)
    }

    /// The internal consistency oracle must compare every retained week, however
    /// many conversations it holds. The public display contract keeps its
    /// 5,000-group bound; this scan streams the distinct groups of one statement
    /// instead, so it never trades correctness for a result cap.
    static func readComplete(store: UsageLedgerStore, weekKey: String, installationID: String? = nil) throws -> [SessionProvider: Value] {
        try read(store: store, weekKey: weekKey, installationID: installationID, completeConversationScan: true)
    }

    /// One tool's week, for a week that may be long past (#234: a saved week
    /// is checked against the ledger's own total for that week). The complete
    /// conversation scan, so a busy week is counted rather than refused.
    static func readComplete(store: UsageLedgerStore, weekKey: String, installationID: String? = nil,
                             only provider: SessionProvider) throws -> Value? {
        try read(store: store, weekKey: weekKey, installationID: installationID, completeConversationScan: true,
                 only: provider)[provider]
    }

    private static func read(store: UsageLedgerStore, weekKey: String, installationID: String?, completeConversationScan: Bool,
                             only: SessionProvider? = nil) throws -> [SessionProvider: Value] {
        SettledWork.shared.add(.weeklyAggregateReads)
        guard let span = UsageLedgerWeekSpan(weekKey: weekKey) else { throw UsageLedgerError.invalidArgument("invalid weekly headline period") }
        let local = try installationID ?? store.metadataValue(forKey: "local_installation_id")
        var values: [SessionProvider: Value] = [:]
        for (provider, harness) in [(SessionProvider.claude, UsageHarness.claudeCode), (.codex, .codexCLI), (.hermes, .hermes), (.opencode, .opencode)]
        where only == nil || only == provider {
            var filter = UsageLedgerFilter(grain: .day, periodFrom: span.firstDayKey, periodTo: span.lastDayKey,
                measurementSources: measurementSources, installationID: local, harness: harness)
            var overall = try store.query(filter, grouping: [.harness], limit: 1)
            // A weekly legacy total is used only when this installation/tool has
            // no day authority, exactly as report week composition does.
            if overall.aggregates.first?.factCount ?? 0 == 0 {
                filter.grain = .week; filter.periodFrom = weekKey; filter.periodTo = weekKey
                overall = try store.query(filter, grouping: [.harness], limit: 1)
            }
            var roots = Set<String>()
            var parents: [String: String] = [:]
            func note(profile: String?, parent: String?, child: String?) {
                guard let child else { return }
                let prefix = (profile ?? "") + "|"
                if let parent, parent != child { parents[prefix + child] = prefix + parent }
                roots.insert(prefix + child)
            }
            if completeConversationScan {
                let scan = UsageLedgerQueryEngine.make(store: store, filter: filter, grain: filter.grain ?? .day)
                let scanContext = scan.withSQL(grouping: [.profile, .parentSession, .childSession]), scanPredicates = scan.predicateSQL()
                try store.withStatement("\(scanContext.sql)SELECT DISTINCT \(scan.groupExpression(.profile)), f.parent_session_id, f.child_session_id FROM \(scanContext.source) f \(scanPredicates.sql)") { s in
                    try store.bindAll(s, scanContext.bindings + scanPredicates.bindings)
                    while try store.stepRow(s) { note(profile: store.columnText(s, 0), parent: store.columnText(s, 1), child: store.columnText(s, 2)) }
                }
            } else {
                let sessions = try store.query(filter, grouping: [.profile, .parentSession, .childSession], limit: UsageLedgerQueryLimits.maximumLimit)
                guard !sessions.truncated else { throw UsageLedgerError.invalidArgument("weekly conversation count exceeds bound") }
                for row in sessions.aggregates { note(profile: row.groupKey[0], parent: row.groupKey[1], child: row.groupKey[2]) }
            }
            roots = Set(roots.map { child in
                var root = child, seen = Set<String>()
                while let parent = parents[root], seen.insert(root).inserted { root = parent }
                return root
            })
            let aggregate = overall.aggregates.first
            let prices = try UsageHistoryCollector.apiPriceByGroup(store: store, grain: filter.grain,
                from: filter.periodFrom!, to: filter.periodTo!, sources: measurementSources,
                harness: harness, billing: nil, installationID: local, grouping: [.harness])
            let apiMicros = prices[UsageHistoryCollector.priceKey([harness.rawValue])]?.apiPrice ?? 0
            let costMicros = provider == .opencode ? aggregate?.money.sourceReportedUnknown.value ?? 0 : apiMicros
            values[provider] = Value(tokens: Int(aggregate?.counters.totalTokens ?? 0),
                activeSeconds: Double(aggregate?.counters.activeMilliseconds ?? 0) / 1000,
                costUSD: Double(costMicros) / 1_000_000, sessionCount: roots.count)
            let engine = UsageLedgerQueryEngine.make(store: store, filter: filter, grain: filter.grain ?? .day)
            let context = engine.withSQL(grouping: [.harness]), predicates = engine.predicateSQL()
            values[provider]?.unpricedFacts = try store.withStatement("\(context.sql)SELECT coalesce(\(engine.measure(.unknownPrice)),0) FROM \(context.source) f \(predicates.sql)") { s in
                try store.bindAll(s, context.bindings + predicates.bindings); _ = try store.stepRow(s)
                return Int(store.columnInt64(s,0) ?? 0)
            }
        }
        return values
    }
    static let unknownPriceSQL = "CASE WHEN f.harness='opencode' THEN CASE WHEN \(UsagePricingResolution.moneySQL(.sourceReportedUnknown)) IS NULL THEN 1 ELSE 0 END ELSE CASE WHEN \(UsagePricingResolution.noPriceLocalSQL) THEN CASE WHEN \(UsagePricingResolution.moneySQL(.actualAPI)) IS NULL AND \(UsagePricingResolution.moneySQL(.estimatedAPI)) IS NULL THEN 1 ELSE 0 END WHEN \(UsagePricingResolution.moneySQL(.actualAPI)) IS NULL AND \(UsagePricingResolution.moneySQL(.estimatedAPI)) IS NULL AND \(UsagePricingResolution.moneySQL(.subscriptionAPIEquivalent)) IS NULL AND (\(UsagePricingResolution.hasMoneySQL) OR \(UsagePricingResolution.equivalentSQL) IS NULL) THEN 1 ELSE 0 END END"

}
