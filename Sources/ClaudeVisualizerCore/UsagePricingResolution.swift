import Foundation
import SQLite3

/// Respect source-reported amounts. Fill missing prices and repair known
/// visualizer estimates at read time without rewriting source history,
/// cursor revisions, imports, or their content digests.
public enum UsagePricingResolution {
    public static func unpricedLabel(_ tokens: Int64) -> String? {
        guard tokens > 0 else { return nil }
        return VisualizerLocalization.format("%@ tokens unpriced",
                                             VisualizerLocalization.argument(tokens.formatted(.number.notation(.compactName))))
    }

    public enum Gap: String, CaseIterable, Sendable {
        case modelMissing, routeMissing, aliasAmbiguous, noAPIEquivalent, rateMissing, tokensMissing, requestTierMissing

        public var explanation: String {
            switch self {
            case .modelMissing: return "Model not recorded by the source"
            case .routeMissing: return "Billing route not recorded by the source"
            case .aliasAmbiguous: return "Historical model alias cannot be resolved for this day"
            case .noAPIEquivalent: return "Local model has no API equivalent"
            case .rateMissing: return "No verified price for this model on this route"
            case .tokensMissing: return "No billable token breakdown recorded"
            case .requestTierMissing: return "Per-request prompt size not recorded; pricing tier cannot be determined"
            }
        }
        public var metric: String { "pricingGap_" + rawValue }

        /// The explanation shown beside one model's gap (#31). A model the
        /// price list leaves unpriced on purpose adds the catalogue's reason
        /// (`ModelPricingRegistry.googleUnpricedReason`); the gap itself, and
        /// every other model's text, is unchanged.
        public func explanation(forModel model: String) -> String {
            guard self == .rateMissing,
                  let reason = ModelPricingRegistry.googleUnpricedReason(forModel: model) else { return explanation }
            return explanation + " — " + reason
        }
    }

    /// Only an explicitly imported owner mapping can resolve historical aliases.
    /// Missing route evidence never proves a vendor bill.
    public static func model(_ raw: String, provider: String, billing: BillingClass, day: String?, ownerMapping: OwnerHistoryMapping = .current) -> String {
        ownerMapping.model(raw.trimmingCharacters(in: .whitespacesAndNewlines), provider: provider, billing: billing, day: day)
    }

    /// `date` is the fact's day (#6): a dated change prices each day at its
    /// own rate, so a newer rate never re-prices older days.
    public static func estimate(provider: String, billing: BillingClass, model: String,
                                counts: UsageLedgerCounts, on date: UsagePricingDate = .current) -> UsageLedgerMoneyAmount? {
        // A route is evidence, a vendor prefix is not. Gateway prices never
        // borrow the underlying vendor's price; Hermes' reported amount wins.
        guard billing != .unknown else { return nil }
        var route = UsageBillingRouteRules.route(provider: provider, baseURL: nil)
        route = UsageBillingRoute(billingClass: billing, providerID: route.providerID, pricingLane: route.pricingLane)
        guard let lane = UsageRouteMoney.pricingLane(route: route, model: model),
              let row = PricingProvenance.currentEntry(provider: lane, model: model, on: date),
              PricingProvenance.hasNamedRate(row, for: model),
              counts.inputTokens != nil, counts.outputTokens != nil else { return nil }
        return UsageRouteMoney.estimate(route: route, model: model, counts: counts, on: date)
    }

    public static func gap(provider: String, billing: BillingClass, model: String,
                           counts: UsageLedgerCounts, on date: UsagePricingDate = .current) -> Gap {
        if ["", "unknown", "unspecified"].contains(model.lowercased()) { return .modelMissing }
        if billing == .unknown || provider == "unknown" { return .routeMissing }
        if OwnerHistoryMapping.current.isAmbiguousAlias(model) { return .aliasAmbiguous }
        if model.lowercased().contains("bonsai") && billing == .localSelfHosted { return .noAPIEquivalent }
        if counts.inputTokens == nil || counts.outputTokens == nil ||
            [counts.inputTokens, counts.outputTokens, counts.cacheReadTokens, counts.cacheWriteTokens]
                .allSatisfy({ ($0 ?? 0) == 0 }) { return .tokensMissing }
        let classified = UsageBillingRouteRules.route(provider: provider, baseURL: nil)
        let route = UsageBillingRoute(billingClass: billing, providerID: classified.providerID, pricingLane: classified.pricingLane)
        if route.pricingLane == "openAI", ModelPricingRegistry.knownCodexPricing(forModel: model) == nil { return .rateMissing }
        if let lane = UsageRouteMoney.pricingLane(route: route, model: model),
           let row = PricingProvenance.currentEntry(provider: lane, model: model, on: date),
           PricingProvenance.hasNamedRate(row, for: model),
           UsageRouteMoney.requestTierMissing(row: row, counts: counts) { return .requestTierMissing }
        return .rateMissing
    }

    public static let contextTierEstimateMetric = "pricingEstimate_contextTierUnknown"
    public static let contextTierEstimateExplanation = "Published-base-rate API-equivalent estimate; per-request context tier unknown (not a bill)"

    public struct APIEquivalent: Equatable, Sendable {
        public let amount: UsageLedgerMoneyAmount
        public let contextTierUnknown: Bool
    }

    /// Nominal comparison only. Exact known single-request tiers and the route
    /// authority remain unchanged; this never relaxes the ingestion/spend helper.
    public static func apiEquivalent(provider: String, billing: BillingClass, model: String,
                                     counts: UsageLedgerCounts, on date: UsagePricingDate = .current) -> APIEquivalent? {
        if let amount = estimate(provider: provider, billing: billing, model: model, counts: counts, on: date) {
            return APIEquivalent(amount: amount, contextTierUnknown: false)
        }
        guard gap(provider: provider, billing: billing, model: model, counts: counts, on: date) == .requestTierMissing else { return nil }
        let classified = UsageBillingRouteRules.route(provider: provider, baseURL: nil)
        let route = UsageBillingRoute(billingClass: billing, providerID: classified.providerID, pricingLane: classified.pricingLane)
        guard let amount = UsageRouteMoney.publishedBaseEstimate(route: route, model: model, counts: counts, on: date) else { return nil }
        return APIEquivalent(amount: amount, contextTierUnknown: true)
    }

    // Self-hosted route/peer metadata only prices localSelfHosted facts, so
    // only those pay for the hashed key callback and the metadata lookup.
    // Subscription/API/unknown facts get the empty host / empty peer value
    // directly. Nothing is cached: prices stay live preferences.
    static let hostSQL = "CASE WHEN f.billing_class = 'localSelfHosted' THEN coalesce((SELECT m.value FROM ledger_metadata m WHERE m.key = vis_self_hosted_key(f.installation_id, coalesce(f.profile_id,''), coalesce(f.child_session_id,''), f.model)), '') ELSE '' END"
    static let peerSQL = "CASE WHEN f.billing_class = 'localSelfHosted' THEN coalesce((SELECT m.value FROM ledger_metadata m WHERE m.key = vis_self_hosted_peer_key(f.installation_id, f.measurement_source, f.source_event_id)), '{}') ELSE '{}' END"
    static let localProvenanceSQL = "coalesce(json_extract(\(peerSQL),'$.provenance'),vis_self_hosted_provenance(\(hostSQL), f.model))"
    static let modelSQL = "coalesce(json_extract(\(peerSQL),'$.name'),vis_pricing_model(f.model, f.provider, f.billing_class, f.day_key, \(hostSQL)))"
    static let selfHostedSQL = "coalesce(json_extract(\(peerSQL),'$.micros'),vis_self_hosted_price(\(hostSQL), f.model, f.total_tokens, f.input_tokens, f.output_tokens, f.cache_read_tokens, f.cache_write_tokens))"
    static let userPriceSQL = "CASE WHEN f.billing_class = 'localSelfHosted' AND \(localProvenanceSQL) = 'your price' THEN 1 ELSE 0 END"
    /// A self-hosted fact (own configuration or imported peer provenance) whose
    /// rates are blank. The resolver's numeric zero is a sentinel, never known $0.
    static let noPriceLocalSQL = "(f.billing_class = 'localSelfHosted' AND \(localProvenanceSQL) = 'no price' AND \(selfHostedSQL) IS NOT NULL)"
    static let noPriceTokensSQL = "CASE WHEN f.billing_class = 'localSelfHosted' AND (\(gapSQL)) IS NOT NULL THEN coalesce(f.total_tokens,coalesce(f.input_tokens,0)+coalesce(f.output_tokens,0)+coalesce(f.cache_read_tokens,0)+coalesce(f.cache_write_tokens,0)) ELSE 0 END"
    static let argumentsSQL = "f.provider, f.billing_class, \(modelSQL), f.total_tokens, f.input_tokens, f.output_tokens, f.cache_read_tokens, f.cache_write_tokens, f.api_call_count, coalesce(f.day_key, f.week_key)"
    static let estimateSQL = "COALESCE(\(selfHostedSQL), vis_pricing_amount(\(argumentsSQL)))"
    /// Early GPT-6.3 rollouts could gain a rate partway through a day.
    /// A CLI-generated amount below even the ordinary token rates cannot
    /// cover the bucket. Allow a microdollar per call for rounding. Keep
    /// measured long-context premiums, explicit zeroes, other sources and
    /// mixed money intact. Peers omit the writer's pricing snapshot.
    ///
    /// Treat the demonstrably partial amount as absent for BOTH lookups.
    /// The normal whole-fact estimator then also reports any missing tier.
    private static let completeMoneySQL = """
        CASE WHEN f.measurement_source = '\(CLILedgerLane.codexCLI.measurementSource)'
          AND f.harness = 'codexCLI' AND f.provider = 'openai'
          AND f.billing_class = 'subscriptionIncluded' AND f.period_grain = 'day'
          AND f.model = 'gpt-6.3-astra' AND f.api_call_count > 1
          AND ((f.pricing_snapshot_id IS NOT NULL AND f.source_event_id GLOB 'cli-day-v1-*')
               OR f.source_event_id GLOB '\(UsageLedgerMachineImport.eventIDPrefix)*')
          AND m.kind = 'subscriptionAPIEquivalent' AND m.amount_micro_usd > 0
          AND m.amount_micro_usd < vis_pricing_equivalent(\(argumentsSQL.replacingOccurrences(of: modelSQL, with: "f.model"))) - f.api_call_count
          AND NOT EXISTS (SELECT 1 FROM usage_money other WHERE other.fact_id = f.fact_id AND other.kind <> m.kind)
          THEN 0 ELSE 1 END
        """
    static let hasMoneySQL = "EXISTS (SELECT 1 FROM usage_money m WHERE m.fact_id = f.fact_id AND \(completeMoneySQL))"
    static let gapSQL = "CASE WHEN f.billing_class = 'localSelfHosted' AND \(localProvenanceSQL) = 'no price' AND \(selfHostedSQL) IS NOT NULL THEN 'noAPIEquivalent' WHEN \(hasMoneySQL) OR \(equivalentSQL) IS NOT NULL THEN NULL ELSE vis_pricing_gap(\(argumentsSQL)) END"
    static let equivalentSQL = "COALESCE(\(selfHostedSQL), vis_pricing_equivalent(\(argumentsSQL)))"
    // Choose one price per fact. A source amount, including zero, blocks
    // the nominal fallback. Unknown-semantics money has its own metric.
    private static let nominalSQL = "CASE WHEN NOT \(hasMoneySQL) AND NOT \(noPriceLocalSQL) THEN \(equivalentSQL) END"
    private static let apiAmountSQL = "COALESCE(\(moneySQL(.actualAPI)), \(moneySQL(.estimatedAPI)), CASE WHEN NOT \(noPriceLocalSQL) THEN \(moneySQL(.subscriptionAPIEquivalent)) END, \(nominalSQL))"
    static let apiPriceSQL = "COALESCE(\(apiAmountSQL), 0)"
    static let contextTierEstimateSQL = "CASE WHEN \(nominalSQL) IS NOT NULL AND \(estimateSQL) IS NULL THEN 1 ELSE 0 END"
    static let apiEstimatedSQL = "CASE WHEN \(moneySQL(.actualAPI)) IS NULL THEN COALESCE(\(moneySQL(.estimatedAPI)), \(nominalSQL), 0) ELSE 0 END"
    private static let tokensSQL = "coalesce(f.total_tokens,coalesce(f.input_tokens,0)+coalesce(f.output_tokens,0)+coalesce(f.cache_read_tokens,0)+coalesce(f.cache_write_tokens,0))"
    static let apiUnpricedSQL = "CASE WHEN \(apiAmountSQL) IS NULL THEN \(tokensSQL) ELSE 0 END"
    static let reportUnpricedSQL = "CASE WHEN \(moneySQL(.sourceReportedUnknown)) IS NULL THEN \(apiUnpricedSQL) ELSE 0 END"
    /// Pay-per-use spend of one fact: its actual API amount, else its
    /// estimated API amount, for `meteredAPI` facts only; and the estimated
    /// share of it. Usage history sums both per group.
    static let payPerUseSQL = "CASE WHEN f.billing_class = '\(BillingClass.meteredAPI.rawValue)' THEN COALESCE(\(moneySQL(.actualAPI)), \(moneySQL(.estimatedAPI)), 0) ELSE 0 END"
    static let payPerUseEstimatedSQL = "CASE WHEN f.billing_class = '\(BillingClass.meteredAPI.rawValue)' AND \(moneySQL(.actualAPI)) IS NULL "
        + "THEN COALESCE(\(moneySQL(.estimatedAPI)), 0) ELSE 0 END"

    /// Pick once per fact before grouping (#30, #79). A present amount,
    /// including a recorded zero, rules out every lower-priority kind.
    private static let reportRecordedAmountSQL = "COALESCE(\(moneySQL(.actualAPI)), CASE WHEN NOT \(noPriceLocalSQL) THEN \(moneySQL(.subscriptionAPIEquivalent)) END)"
    static let reportRecordedSQL = "COALESCE(\(reportRecordedAmountSQL), 0)"
    static let reportEstimatedSQL = "CASE WHEN \(reportRecordedAmountSQL) IS NULL THEN COALESCE(\(moneySQL(.estimatedAPI)), \(nominalSQL), 0) ELSE 0 END"
    static let reportReportedSQL = "CASE WHEN \(reportRecordedAmountSQL) IS NULL AND \(moneySQL(.estimatedAPI)) IS NULL "
        + "THEN COALESCE(\(moneySQL(.sourceReportedUnknown)), 0) ELSE 0 END"

    // #63. Hermes and OpenCode attach a pricing snapshot only when
    // UsageRouteMoney.combine applied our price. A read-time fill is ours
    // too. Imports can strip snapshots, so their absence there proves
    // nothing. Neither a provider name nor the model is route evidence.
    private static let localToolSQL = (HermesLedgerMeasurementSource.all + OpenCodeLedgerMeasurementSource.all)
        .map { "'\($0)'" }.joined(separator: ",")
    private static let notImportedSQL = UsageLedgerMachineImport.importedEventIDPrefixes
        .map { "f.source_event_id NOT GLOB '\($0)*'" }.joined(separator: " AND ")
    static let toolEstimateSQL = "CASE WHEN f.billing_class = 'meteredAPI' AND f.pricing_snapshot_id IS NULL "
        + "AND f.measurement_source IN (\(localToolSQL)) AND \(notImportedSQL) "
        + "THEN COALESCE(\(storedMoneySQL(.estimatedAPI)), 0) ELSE 0 END"
    static let visualizerEstimateSQL = "CASE WHEN f.billing_class = 'meteredAPI' AND (NOT \(hasMoneySQL) "
        + "OR (f.pricing_snapshot_id IS NOT NULL AND \(storedMoneySQL(.subscriptionAPIEquivalent)) IS NULL)) "
        + "THEN COALESCE(\(moneySQL(.estimatedAPI)), 0) ELSE 0 END"
    // A snapshot belongs to a fact, not a money row. If both candidate
    // kinds coexist, do not guess which one the snapshot priced.
    private static let pricedEquivalentSQL = "(f.pricing_snapshot_id IS NOT NULL AND \(storedMoneySQL(.estimatedAPI)) IS NULL)"
    static let visualizerEquivalentSQL = "CASE WHEN f.billing_class = 'meteredAPI' AND \(pricedEquivalentSQL) "
        + "THEN COALESCE(\(storedMoneySQL(.subscriptionAPIEquivalent)), 0) ELSE 0 END"
    static let unattributedEquivalentSQL = "CASE WHEN f.billing_class = 'meteredAPI' AND NOT \(pricedEquivalentSQL) "
        + "THEN COALESCE(\(storedMoneySQL(.subscriptionAPIEquivalent)), 0) ELSE 0 END"

    /// The fact's stored amount of one money kind (NULL when it has none).
    static func storedMoneySQL(_ kind: MoneyKind) -> String {
        let condition = kind == .subscriptionAPIEquivalent ? " AND \(completeMoneySQL)" : ""
        return "(SELECT m.amount_micro_usd FROM usage_money m WHERE m.fact_id = f.fact_id AND m.kind = '\(kind.rawValue)'\(condition))"
    }

    static func moneySQL(_ kind: MoneyKind) -> String {
        let source = storedMoneySQL(kind)
        let corrected = correctedStoredMoneySQL(kind, source: source)
        let stored = kind == .subscriptionAPIEquivalent ? "CASE WHEN f.billing_class = 'localSelfHosted' THEN COALESCE(\(selfHostedSQL), \(corrected)) ELSE \(corrected) END" : corrected
        let eligible: String
        switch kind {
        case .estimatedAPI: eligible = "f.billing_class = 'meteredAPI'"
        case .subscriptionAPIEquivalent: eligible = "f.billing_class IN ('subscriptionIncluded', 'localSelfHosted')"
        default: return stored
        }
        return "COALESCE(\(stored), CASE WHEN NOT \(hasMoneySQL) AND \(eligible) THEN \(estimateSQL) END)"
    }

    /// Older builds priced these exact model IDs as their costlier siblings.
    /// Their Standard rates are flat, so the full bucket counters suffice.
    /// Hermes can carry a tool's own estimate: require the writer's pricing
    /// snapshot there. Peer documents omit that snapshot. Only the Claude
    /// transcript adapter always creates its own subscription equivalent.
    /// Never change an actual charge, reported amount, zero or mixed row.
    static let correctFlatRateSQL = """
        CASE WHEN (('/' || lower(f.model)) GLOB '*/claude-opus-5-6'
             OR ('/' || lower(f.model)) GLOB '*/claude-opus-5-6[[]1m]'
             OR ('/' || lower(f.model)) GLOB '*/claude-fable-5-2'
             OR ('/' || lower(f.model)) GLOB '*/claude-mythos-5-2')
        AND ((f.pricing_snapshot_id IS NOT NULL
              AND f.measurement_source IN (\((HermesLedgerMeasurementSource.all + [CLILedgerLane.claudeCode.measurementSource])
                .map { "'\($0)'" }.joined(separator: ","))))
             OR (f.measurement_source = '\(CLILedgerLane.claudeCode.measurementSource)'
                 AND f.harness = 'claudeCode' AND f.billing_class = 'subscriptionIncluded'
                 AND f.provider = 'anthropic' AND f.source_event_id GLOB '\(UsageLedgerMachineImport.eventIDPrefix)*'))
        THEN (SELECT count(*) FROM usage_money pm WHERE pm.fact_id = f.fact_id) = 1
        ELSE 0 END
        """

    static let correctedFlatPriceSQL = "CASE WHEN (\(correctFlatRateSQL)) THEN vis_pricing_amount(\(argumentsSQL.replacingOccurrences(of: modelSQL, with: "f.model"))) END"

    /// A Hermes amount can come from the tool or from visualizer. Apply
    /// the report's correction while the sender still has the snapshot (#223).
    /// Both publication paths read this projection. Backups keep the original.
    static let peerMoneyAmountSQL = """
        CASE WHEN f.harness = 'hermes' AND f.pricing_snapshot_id IS NOT NULL THEN
            CASE m.kind
            WHEN '\(MoneyKind.estimatedAPI.rawValue)' THEN \(correctedStoredMoneySQL(.estimatedAPI, source: "m.amount_micro_usd"))
            WHEN '\(MoneyKind.subscriptionAPIEquivalent.rawValue)' THEN \(correctedStoredMoneySQL(.subscriptionAPIEquivalent, source: "m.amount_micro_usd"))
            ELSE m.amount_micro_usd END
        ELSE m.amount_micro_usd END
        """

    private static func correctedStoredMoneySQL(_ kind: MoneyKind, source: String) -> String {
        guard kind == .estimatedAPI || kind == .subscriptionAPIEquivalent else { return source }
        let billing = kind == .estimatedAPI ? BillingClass.meteredAPI : BillingClass.subscriptionIncluded
        return """
        CASE WHEN \(source) > 0 AND f.billing_class = '\(billing.rawValue)'
        THEN COALESCE(\(correctedFlatPriceSQL), \(source)) ELSE \(source) END
        """
    }

    /// Connection-local deterministic functions; no writes, files or network.
    static func register(on database: OpaquePointer, defaults: UserDefaults = .standard) throws {
        // Preferences are read on each query: a save does not require re-ingestion.
        let flags = SQLITE_UTF8
        let keyResult = sqlite3_create_function_v2(database, "vis_self_hosted_key", 4, flags, nil, { context, _, args in
            guard let args else { return }
            let key = SelfHostedModels.routeKey(installation: UsagePricingResolution.string(args[0]), profile: UsagePricingResolution.string(args[1]), session: UsagePricingResolution.string(args[2]), model: UsagePricingResolution.string(args[3]))
            key.withCString { sqlite3_result_text(context, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        }, nil, nil, nil)
        let peerKeyResult = sqlite3_create_function_v2(database, "vis_self_hosted_peer_key", 3, flags, nil, { context, _, args in
            guard let args else { return }
            let key = SelfHostedModels.peerKey(installation: UsagePricingResolution.string(args[0]), source: UsagePricingResolution.string(args[1]), event: UsagePricingResolution.string(args[2]))
            key.withCString { sqlite3_result_text(context, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        }, nil, nil, nil)
        let localResult = sqlite3_create_function_v2(database, "vis_self_hosted_price", 7, flags, Unmanaged.passRetained(defaults).toOpaque(), { context, _, args in
            guard let args, let config = SelfHostedModels.configuration(host: UsagePricingResolution.string(args[0]), model: UsagePricingResolution.string(args[1]), defaults: Unmanaged<UserDefaults>.fromOpaque(sqlite3_user_data(context)).takeUnretainedValue()) else { sqlite3_result_null(context); return }
            func number(_ i: Int) -> Int64? { sqlite3_value_type(args[i]) == SQLITE_NULL ? nil : sqlite3_value_int64(args[i]) }
            let counts = UsageLedgerCounts(totalTokens: number(2), inputTokens: number(3), cacheReadTokens: number(5), cacheWriteTokens: number(6), outputTokens: number(4))
            sqlite3_result_int64(context, SelfHostedModels.resolve(detectedModel: UsagePricingResolution.string(args[1]), configuration: config, counts: counts).micros)
        }, nil, nil, { pointer in if let pointer { Unmanaged<UserDefaults>.fromOpaque(pointer).release() } })
        let provenanceResult = sqlite3_create_function_v2(database, "vis_self_hosted_provenance", 2, flags, Unmanaged.passRetained(defaults).toOpaque(), { context, _, args in
            guard let args else { return }
            let config = SelfHostedModels.configuration(host: UsagePricingResolution.string(args[0]), model: UsagePricingResolution.string(args[1]), defaults: Unmanaged<UserDefaults>.fromOpaque(sqlite3_user_data(context)).takeUnretainedValue())
            let value = SelfHostedModels.resolve(detectedModel: UsagePricingResolution.string(args[1]), configuration: config, counts: .init()).provenance
            value.withCString { sqlite3_result_text(context, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        }, nil, nil, { pointer in if let pointer { Unmanaged<UserDefaults>.fromOpaque(pointer).release() } })
        let modelResult = sqlite3_create_function_v2(database, "vis_pricing_model", 5, flags, Unmanaged.passRetained(defaults).toOpaque(), { context, _, args in
            guard let args else { return }
            let host = UsagePricingResolution.string(args[4])
            let raw = UsagePricingResolution.string(args[0])
            let configuration = UsagePricingResolution.string(args[2]) == BillingClass.localSelfHosted.rawValue ? SelfHostedModels.configuration(host: host, model: raw, defaults: Unmanaged<UserDefaults>.fromOpaque(sqlite3_user_data(context)).takeUnretainedValue()) : nil
            let result = configuration?.name ?? UsagePricingResolution.model(raw, provider: UsagePricingResolution.string(args[1]),
                               billing: BillingClass(rawValue: UsagePricingResolution.string(args[2])) ?? .unknown,
                               day: sqlite3_value_type(args[3]) == SQLITE_NULL ? nil : UsagePricingResolution.string(args[3]))
            result.withCString { sqlite3_result_text(context, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        }, nil, nil, { pointer in if let pointer { Unmanaged<UserDefaults>.fromOpaque(pointer).release() } })
        let amountResult = sqlite3_create_function_v2(database, "vis_pricing_amount", 10, flags, nil, { context, _, args in
            guard let args else { return }
            let counts = UsagePricingResolution.counts(args)
            if let amount = UsagePricingResolution.estimate(provider: UsagePricingResolution.string(args[0]), billing: BillingClass(rawValue: UsagePricingResolution.string(args[1])) ?? .unknown,
                                     model: UsagePricingResolution.string(args[2]), counts: counts, on: UsagePricingResolution.date(args)) {
                sqlite3_result_int64(context, amount.amount.value)
            } else { sqlite3_result_null(context) }
        }, nil, nil, nil)
        let equivalentResult = sqlite3_create_function_v2(database, "vis_pricing_equivalent", 10, flags, nil, { context, _, args in
            guard let args else { return }
            if let projection = UsagePricingResolution.apiEquivalent(provider: UsagePricingResolution.string(args[0]),
                billing: BillingClass(rawValue: UsagePricingResolution.string(args[1])) ?? .unknown,
                model: UsagePricingResolution.string(args[2]), counts: UsagePricingResolution.counts(args), on: UsagePricingResolution.date(args)) {
                sqlite3_result_int64(context, projection.amount.amount.value)
            } else { sqlite3_result_null(context) }
        }, nil, nil, nil)
        let gapResult = sqlite3_create_function_v2(database, "vis_pricing_gap", 10, flags, nil, { context, _, args in
            guard let args else { return }
            let result = UsagePricingResolution.gap(provider: UsagePricingResolution.string(args[0]), billing: BillingClass(rawValue: UsagePricingResolution.string(args[1])) ?? .unknown,
                             model: UsagePricingResolution.string(args[2]), counts: UsagePricingResolution.counts(args), on: UsagePricingResolution.date(args)).rawValue
            result.withCString { sqlite3_result_text(context, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        }, nil, nil, nil)
        guard [keyResult, peerKeyResult, localResult, provenanceResult, modelResult, amountResult, equivalentResult, gapResult].allSatisfy({ $0 == SQLITE_OK }) else {
            throw UsageLedgerError.invalidArgument("could not register pricing resolution")
        }
    }

    private static func string(_ value: OpaquePointer?) -> String {
        sqlite3_value_text(value).map { String(cString: $0) } ?? ""
    }
    private static func counts(_ args: UnsafeMutablePointer<OpaquePointer?>) -> UsageLedgerCounts {
        func number(_ index: Int) -> Int64? {
            sqlite3_value_type(args[index]) == SQLITE_NULL ? nil : sqlite3_value_int64(args[index])
        }
        return .init(totalTokens: number(3), inputTokens: number(4), cacheReadTokens: number(6), cacheWriteTokens: number(7),
                     outputTokens: number(5), apiCallCount: number(8))
    }
    /// The fact's period key (its day key, else its week key): it picks a
    /// dated change's rate (#6). NULL or malformed stays an unknown day.
    private static func date(_ args: UnsafeMutablePointer<OpaquePointer?>) -> UsagePricingDate {
        sqlite3_value_type(args[9]) == SQLITE_NULL ? .unknown : .periodKey(string(args[9]))
    }
}
