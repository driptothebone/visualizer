import Foundation
import ClaudeVisualizerCore

func runPricingResolutionTests() {
    testAggregateAPIEquivalentHistory()
    func check(_ ok: @autoclosure () -> Bool, _ text: String) {
        if !ok() { fatalError("Pricing resolution: " + text) }
    }
    let counts = UsageLedgerCounts(totalTokens: 1_100_000, inputTokens: 1_000_000, cacheReadTokens: 0,
                                  cacheWriteTokens: 0, outputTokens: 100_000, apiCallCount: 2)
    func model(_ raw: String, _ day: String, _ provider: String = "lab-node") -> String {
        UsagePricingResolution.model(raw, provider: provider, billing: provider == "lab-node" ? .localSelfHosted : .unknown, day: day)
    }
    check(model("lab-node", "2026-09-15") == "LibertAIDAI/GLM-5.3-Flash-NVFP4", "dated GLM alias")
    check(model("lab-node", "2026-09-16") == "lab-node", "mixed switch day remains ambiguous")
    check(model("deepseek", "2026-09-20") == "deepseek-v4-flash-0731", "dated DeepSeek alias")
    check(model("lab-node", "2026-07-20") == "lab-node", "benchmark rotation never guessed")
    check(model("deepseek", "2026-10-02") == "deepseek", "expired alias never extended")
    check(model("lab-node", "2026-09-20", "unknown") == "lab-node", "missing route not inferred")
    check(UsagePricingResolution.estimate(provider: "nous-portal", billing: .meteredAPI,
                                         model: "z-ai/glm-5.3-flash", counts: counts) == nil, "gateway price not borrowed")
    check(UsagePricingResolution.estimate(provider: "unknown", billing: .unknown,
                                         model: "deepseek-flash", counts: counts) == nil, "model is not route evidence")
    check(UsagePricingResolution.estimate(provider: "xai", billing: .meteredAPI,
                                         model: "grok-4.3", counts: counts) == nil, "cumulative prompt not request tier")
    var single = counts; single.apiCallCount = 1
    check(UsagePricingResolution.estimate(provider: "xai", billing: .meteredAPI,
                                         model: "grok-4.3", counts: single)?.amount.value == 3_000_000, "xAI long tier doubles full request")
    let pathModel = "/home/example/models/bonsai2-27b/Ternary-Bonsai-2-27B-PTQ1_0.gguf"
    check(UsageHistoryLabels.model(pathModel).key == "ternary-bonsai-2-27b", "known artifact gives safe concrete model")
    check(UsageHistoryLabels.model("/home/private/unknown.gguf").label.hasPrefix("Model name withheld for privacy"), "unknown path has named reason")
    let series = UsageHistorySeriesSelection.select(dimension: .model,
        totals: Dictionary(uniqueKeysWithValues: (0..<40).map { ("model-\($0)", Int64($0)) }), labels: [:])
    check(series.series.count == 40 && series.folded.isEmpty, "all models retained beyond palette and API series caps")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("pricing-tests-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    do {
        let path = root.appendingPathComponent("ledger.db").path
        let store = try UsageLedgerStore(path: path)
        try store.registerInstallation(installationID: "pricing-test", machineID: "pricing-machine", createdAtMs: 1)
        let day = "2026-09-20"
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
        func fact(_ id: String, _ provider: String, _ model: String, _ billing: BillingClass,
                  _ money: [UsageLedgerMoneyAmount] = []) -> UsageLedgerFact {
            .init(installationID: "pricing-test", measurementSource: "pricing-test", sourceEventID: id, sourceRevision: 1,
                  harness: .hermes, provider: provider, model: model, billingClass: billing, quality: .exactSourceRecorded,
                  periodGrain: .day, dayKey: day, counts: counts, money: money, sourceAtMs: at, observedAtMs: at)
        }
        let facts = [fact("alias", "lab-node", "deepseek", .localSelfHosted),
                     fact("source", "deepseek", "deepseek-flash", .meteredAPI, [.init(kind: .estimatedAPI, amount: try MicroUSD(123))]),
                     fact("missing", "unknown", "deepseek-flash", .unknown),
                     fact("bonsai", "lab-node", pathModel, .localSelfHosted)]
        _ = try store.apply(facts: facts)
        store.close()
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        let reader = try UsageLedgerStore.openReadOnly(path: path)
        let filter = UsageLedgerFilter(periodFrom: day, periodTo: day, measurementSources: ["pricing-test"])
        let result = try reader.query(filter, grouping: [.provider, .model], limit: 100)
        check(result.aggregates.count == 4, "all rows kept")
        let alias = result.aggregates.first { $0.groupKey.last == "deepseek-v4-flash-0731" }!
        check(alias.money.subscriptionAPIEquivalent.value == 420_000, "historical equivalent filled in query")
        check(result.aggregates.first { $0.groupKey.first == "deepseek" }!.money.estimatedAPI.value == 123, "stored money preserved")
        check(result.aggregates.first { $0.groupKey.first == "unknown" }!.pricingGaps == ["routeMissing": 1], "named route gap")
        check(result.aggregates.first { $0.groupKey.last == "ternary-bonsai-2-27b" }!.pricingGaps == ["noAPIEquivalent": 1], "Bonsai explicitly has no equivalent")
        let history = try UsageHistoryCollector.collect(store: reader, measurementSources: ["pricing-test"], fromDay: day, toDay: day)
        check(history.dayModelCells.reduce(Int64(0)) { $0 + $1.metrics.apiPriceMicros } == 420_123, "history and query use same price")
        let document = try UsageHistoryDocument.build(store: reader, measurementSources: ["pricing-test"],
                                                     localMachineID: nil, now: AccountingCalendar.date(fromDayKey: day)!)
        let analytics = try DesktopUsageAnalytics(data: document.json)
        let presentation = analytics.present(.init(range: .all), now: AccountingCalendar.date(fromDayKey: day)!)
        check(presentation.notes.contains { $0.hasPrefix("deepseek-flash: Billing route not recorded") },
              "notes name models, never vector positions")
        check(presentation.notes.contains { $0.hasPrefix("ternary-bonsai-2-27b: no price ·") && $0.hasSuffix(" tokens") },
              "notes explain the local model gap")
        var canonicalFilter = filter; canonicalFilter.model = "deepseek-v4-flash-0731"
        let canonical = try reader.query(canonicalFilter, grouping: [.model], limit: 10)
        check(canonical.aggregates.count == 1,
              "canonical model filter includes dated aliases")
        reader.close()
        let after = try Data(contentsOf: URL(fileURLWithPath: path))
        check(after == before, "read-time enrichment never rewrites source ledger")
    } catch { fatalError("Pricing fixture: \(error)") }
    print("Pricing resolution regression checks passed")
}

/// Load-bearing SQL fixture: the same disjoint tokens retain their nominal
/// API-equivalent value whether observed as two short requests or one total.
private func testAggregateAPIEquivalentHistory() {
    func check(_ ok: @autoclosure () -> Bool, _ text: String) {
        if !ok() { fatalError("Aggregate API equivalent: " + text) }
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("aggregate-pricing-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    do {
        let path = root.appendingPathComponent("ledger.db").path
        let store = try UsageLedgerStore(path: path)
        try store.registerInstallation(installationID: "aggregate", machineID: "fixture-machine", createdAtMs: 1)
        try store.registerInstallation(installationID: "aggregate-peer", machineID: "fixture-peer", createdAtMs: 1)
        let day = "2026-10-25"
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
        let short = UsageLedgerCounts(totalTokens: 160_100, inputTokens: 100_000, cacheReadTokens: 40_000,
                                      cacheWriteTokens: 20_000, outputTokens: 100, apiCallCount: 1)
        var aggregate = UsageLedgerCounts(totalTokens: 320_200, inputTokens: 200_000, cacheReadTokens: 80_000,
                                         cacheWriteTokens: 40_000, outputTokens: 200, apiCallCount: 2)
        var facts: [UsageLedgerFact] = []
        func append(_ id: String, _ harness: UsageHarness, _ counts: UsageLedgerCounts,
                    provider: String = "openai-codex", billing: BillingClass = .subscriptionIncluded,
                    model: String = "gpt-6.1-sol", money: [UsageLedgerMoneyAmount] = []) {
            facts.append(.init(installationID: "aggregate", measurementSource: "aggregate-fixture", sourceEventID: id,
                sourceRevision: 1, harness: harness, provider: provider, model: model, billingClass: billing,
                quality: .exactSourceRecorded, periodGrain: .day, dayKey: day, counts: counts,
                money: money, sourceAtMs: at, observedAtMs: at))
        }
        append("short-1", .codexCLI, short); append("short-2", .codexCLI, short)
        append("aggregate", .hermes, aggregate)
        aggregate.apiCallCount = nil
        append("missing-calls", .opencode, aggregate, provider: "openai", billing: .meteredAPI)
        append("unknown", .hermes, aggregate, model: "unpriced-model")
        append("gateway", .hermes, aggregate, provider: "openrouter", billing: .meteredAPI)
        append("nous", .hermes, aggregate, provider: "nous-portal", billing: .meteredAPI)
        append("stored", .hermes, aggregate, money: [.init(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(123))])
        append("zero", .hermes, aggregate, money: [.init(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(0))])
        append("actual", .hermes, aggregate, provider: "openai", billing: .meteredAPI,
            money: [.init(kind: .actualAPI, amount: try MicroUSD(100)), .init(kind: .estimatedAPI, amount: try MicroUSD(900))])
        _ = try store.apply(facts: facts)
        // Earlier dated usage survives provider reset windows. A different
        // machine and week-only period carry the same estimate provenance.
        let previousDay = "2026-10-24"
        let previous = UsageLedgerFact(installationID: "aggregate-peer", measurementSource: "aggregate-fixture",
            sourceEventID: "previous", sourceRevision: 1, harness: .hermes, provider: "openai-codex", model: "gpt-6.1-sol",
            billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day,
            dayKey: previousDay, counts: aggregate, money: [], sourceAtMs: at - 86_400_000, observedAtMs: at)
        let weekly = UsageLedgerFact(installationID: "aggregate-peer", measurementSource: "aggregate-fixture",
            sourceEventID: "weekly", sourceRevision: 1, harness: .hermes, provider: "openai-codex", model: "gpt-6.1-sol",
            billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .week,
            weekKey: "2026-W42", counts: aggregate, money: [], sourceAtMs: at - 604_800_000, observedAtMs: at)
        var hourlyFact = previous
        hourlyFact.installationID = "aggregate"
        hourlyFact.measurementSource = OpenCodeLedgerMeasurementSource.messageUsage
        hourlyFact.sourceEventID = "hourly-unknown-count"
        hourlyFact.harness = .opencode
        hourlyFact.dayKey = day
        hourlyFact.sourceAtMs = at + 3_600_000
        _ = try store.apply(facts: [previous, weekly, hourlyFact])
        store.close()
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        let reader = try UsageLedgerStore.openReadOnly(path: path)
        let history = try UsageHistoryCollector.collect(store: reader, measurementSources: ["aggregate-fixture"], fromDay: day, toDay: day)
        let cells = history.dayModelCells
        let knownShort = cells.filter { $0.tool == "codexCLI" }.reduce(Int64(0)) { $0 + $1.metrics.apiPriceMicros }
        let hermes = cells.filter { $0.tool == "hermes" && $0.provider == "openai" && $0.model == "gpt-6.1-sol" }
        check(knownShort > 0, "ordinary short requests are valued")
        check(knownShort == 510_000, "disjoint input/read/write/output priced once at published base rates")
        check(hermes.reduce(Int64(0)) { $0 + $1.metrics.apiPriceMicros } == knownShort + 223,
              "aggregation alone must not erase value; stored zero and amount win")
        check(cells.first { $0.tool == "opencode" }?.metrics.apiPriceMicros == knownShort,
              "missing call count on API-key route retains the same nominal value")
        check(cells.first { $0.tool == "hermes" && $0.provider == "openai" && $0.model == "gpt-6.1-sol" }?.metrics.actualAPIMicros == 100,
              "stored actual takes precedence over stored estimate without same-fact double counting")
        check(cells.filter { ["openrouter", "nous-portal"].contains($0.provider ?? "") }.allSatisfy {
            $0.metrics.apiPriceMicros == 0 && $0.metrics.pricingGaps["rateMissing"] == 1
        }, "gateways do not borrow direct vendor pricing")
        check(cells.first { $0.model == "unpriced-model" }?.metrics.pricingGaps["rateMissing"] == 1,
              "genuinely unknown model remains unpriced")
        let allMetrics = cells.reduce(into: UsageHistoryMetrics()) { $0.add($1.metrics) }
        check(allMetrics.tokens == facts.reduce(Int64(0)) { $0 + ($1.counts.totalTokens ?? 0) }, "token totals unchanged")
        check(allMetrics.calls == 4, "recorded calls unchanged; nil never fabricated")
        check(allMetrics.actualAPIMicros == 100 && allMetrics.payPerUseMicros == 100,
              "nominal tier estimate is not invented actual or pay-per-use spend")
        check(allMetrics.contextTierEstimatedFacts == 2 && allMetrics.pricingGaps["requestTierMissing"] == nil,
              "two valued aggregates carry provenance, not excluded gaps")
        check(history.dayClassCells.reduce(Int64(0)) { $0 + $1.metrics.contextTierEstimatedFacts } == 2,
              "billing and machine cells retain the same once-per-fact provenance")
        let built = try UsageHistoryDocument.build(store: reader, measurementSources: ["aggregate-fixture"],
            localMachineID: "fixture-machine", now: AccountingCalendar.date(fromDayKey: day)!)
        let metrics = built.document["metrics"] as! [String]
        let tierIndex = metrics.firstIndex(of: UsagePricingResolution.contextTierEstimateMetric)!
        let priceIndex = metrics.firstIndex(of: "apiPriceMicros")!
        let dayEntry = (built.document["days"] as! [[String: Any]]).first { $0["day"] as? String == day }!
        let total = dayEntry["total"] as! [Int64]
        check(total[tierIndex] == 2 && total[priceIndex] == knownShort * 3 + 223, "document total includes all three harnesses")
        let providers = ((built.document["dimensions"] as! [String: Any])["provider"] as! [String: Any])["series"] as! [[String: Any]]
        let openAI = providers.firstIndex { $0["key"] as? String == "openai" }!
        let provider = (dayEntry["provider"] as! [[Int64]]).first { $0.first == Int64(openAI) }!
        check(provider[priceIndex + 1] == knownShort * 3 + 223 && provider[tierIndex + 1] == 2,
              "OpenAI provider combines Codex CLI, Hermes and OpenCode without multiplying tool totals")
        let weeks = built.document["weeks"] as! [[String: Any]]
        check((weeks.first?["total"] as? [Int64])?[tierIndex] == 1, "week-only valuation retains estimate count")
        let days = built.document["days"] as! [[String: Any]]
        check(days.count == 2 && (days.first?["total"] as? [Int64])?[priceIndex] == knownShort,
              "prior dated provider usage is not deleted by quota resets")
        let machines = built.document["machines"] as! [String: [String: Any]]
        check(machines.count == 2, "per-machine projections remain separate")
        let hours = try UsageHistoryCollector.collectHours(store: reader,
            measurementSources: [OpenCodeLedgerMeasurementSource.messageUsage], days: [day])
        check(hours.modelCells.first?.metrics.apiPriceMicros == knownShort
            && hours.modelCells.first?.metrics.contextTierEstimatedFacts == 1,
              "fact-backed hourly projection retains nominal value and provenance")
        check(hours.classCells.first?.metrics.contextTierEstimatedFacts == 1, "hourly machine/billing projection carries provenance")
        if let fixturePath = ProcessInfo.processInfo.environment["VISUALIZER_AGGREGATE_PRICING_FIXTURE"] {
            try built.json.write(to: URL(fileURLWithPath: fixturePath))
        }
        reader.close()
        let after = try Data(contentsOf: URL(fileURLWithPath: path))
        check(after == before, "read-time SQL leaves ledger and cursors byte-identical")
    } catch { fatalError("Aggregate pricing fixture: \(error)") }
}
