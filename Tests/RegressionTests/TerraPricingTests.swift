import Foundation
import ClaudeVisualizerCore

func runTerraPricingTests() {
    func check(_ condition: @autoclosure () -> Bool, _ reason: String) {
        guard condition() else { fputs("FAIL: Terra pricing: \(reason)\n", stderr); exit(1) }
    }
    let model = "gpt-6.1-terra"
    let price = ModelPricingRegistry.knownCodexPricing(forModel: model)!
    check(price.inputPerMTok == 1 && price.cachedInputPerMTok == 0.05 && price.outputPerMTok == 5,
          "exact base rates")
    check(price.cacheWriteRatePerMTok(promptTokens: 272_000) == 1.25 && price.cacheWriteTTLMinutes == 30,
          "explicit 30-minute write rate")
    check(PricingHealthRules.registryPrice(lane: .openai, model: "codex-auto-review") == nil,
          "diagnostic dollar values never borrow the generic OpenAI rate")
    check(price.cacheWriteRatePerMTok(promptTokens: 272_001) == 2.50, "official long table verifies 30-minute write rate")
    let row = PricingProvenance.current.entry(provider: "openAI", model: model)!
    check(row.inputRate.microUSDPerMillionTokens == 1_000_000 && row.cacheReadRate?.microUSDPerMillionTokens == 50_000
          && row.outputRate.microUSDPerMillionTokens == 5_000_000 && row.cacheWriteRate?.microUSDPerMillionTokens == 1_250_000,
          "integer parity")
    let route = UsageBillingRouteRules.route(provider: "openai", baseURL: nil)
    for prompt: Int64 in [271_999, 272_000, 272_001] {
        let long = prompt > 272_000
        let counts = UsageLedgerCounts(inputTokens: prompt - 10_000, cacheReadTokens: 10_000, outputTokens: 100, apiCallCount: 1)
        let expected = ((prompt - 10_000) * (long ? 2_000_000 : 1_000_000) + 10_000 * (long ? 100_000 : 50_000)
                        + 100 * (long ? 7_500_000 : 5_000_000) + 500_000) / 1_000_000
        check(UsageRouteMoney.estimate(route: route, model: model, counts: counts)?.amount.value == expected,
              "integer request boundary \(prompt)")
        check(abs(price.cost(inputTokens: Int(prompt), cachedInputTokens: 10_000, outputTokens: 100)
                  - Double(expected) / 1_000_000) < 0.000_001, "display tier parity")
    }
    let unknown = UsageLedgerCounts(inputTokens: 272_001, outputTokens: 1)
    check(UsageRouteMoney.estimate(route: route, model: model, counts: unknown) == nil, "unknown request size refuses actual estimate")
    check(UsagePricingResolution.gap(provider: "openai", billing: route.billingClass, model: model, counts: unknown) == .requestTierMissing,
          "unknown request size has a reason")
    check(UsageRouteMoney.estimate(route: route, model: model,
          counts: .init(inputTokens: 272_000, cacheWriteTokens: 1, outputTokens: 1, apiCallCount: 1)) != nil,
          "verified higher-tier cache-write amount")
    for name in ["codex-auto-review", "codex-unknown", "unknown-model", model + "-unknown"] {
        let counts = UsageLedgerCounts(inputTokens: 1_000, outputTokens: 100, apiCallCount: 1)
        check(ModelPricingRegistry.knownCodexPricing(forModel: name) == nil, "unknown model has no dollar authority")
        check(UsageRouteMoney.estimate(route: route, model: name, counts: counts) == nil, "no generic fallback even on metered route")
        check(UsagePricingResolution.apiEquivalent(provider: "openai", billing: route.billingClass, model: name, counts: counts) == nil,
              "no nominal fallback dollars")
        check(UsagePricingResolution.gap(provider: "openai", billing: route.billingClass, model: name, counts: counts) == .rateMissing,
              "tokens retained with rateMissing")
    }
    let unknownInfo: [String: Any] = ["total_token_usage": ["input_tokens": 1_000, "cached_input_tokens": 100, "output_tokens": 50]]
    let unknownReduction = CodexTokenCountReducer.reduce(payload: ["info": unknownInfo], previousTotals: CodexTokenCountTotals(), model: "codex-auto-review")
    check(unknownReduction.deltaInputTokens == 1_000 && unknownReduction.totals.outputTokens == 50,
          "live unpriced counters retain tokens")
    check(unknownReduction.deltaCostUSD == 0, "live counter has no generic fallback estimate; display/export mark it unpriced")
    let issues = PricingHealthRules.unpricedIssues(observedModels: ["codex-auto-review", "openai/codex-unknown"])
    check(issues.count == 2 && issues.allSatisfy { $0.registryPrice == nil }, "codex names produce honest unpriced diagnostics")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("terra-pricing-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    do {
        let path = folder.appendingPathComponent("ledger.db").path
        let store = try UsageLedgerStore(path: path)
        try store.recordPricingSnapshot(PricingProvenance.current)
        try store.registerInstallation(installationID: "unpriced-fixture", machineID: "fixture-machine", createdAtMs: 1)
        let day = "2026-10-29"
        _ = try store.apply(facts: [.init(installationID: "unpriced-fixture", measurementSource: "unpriced-fixture",
            sourceEventID: "review", sourceRevision: 1, harness: .codexCLI, provider: "openai-codex",
            model: "codex-auto-review", billingClass: .subscriptionIncluded, quality: .exactSourceRecorded,
            periodGrain: .day, dayKey: day, counts: .init(totalTokens: 1100, inputTokens: 1000, outputTokens: 100),
            sourceAtMs: Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000), observedAtMs: 1)])
        let report = try store.query(.init(periodFrom: day, periodTo: day, measurementSources: ["unpriced-fixture"]), grouping: [.model], limit: 10)
        check(report.aggregates.count == 1 && report.aggregates[0].counters.totalTokens == 1100,
              "unpriced review model survives the report query with tokens")
        check(report.aggregates[0].pricingGaps == ["rateMissing": 1]
              && report.aggregates[0].money.subscriptionAPIEquivalent.value == 0,
              "report carries a reason rather than fallback dollars")
        store.close()
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        let reader = try UsageLedgerStore.openReadOnly(path: path)
        for name in [model, "openai/" + model, model.uppercased(), model + "-unknown", "codex-auto-review"] {
            let actual = try reader.pricingEntry(provider: "openAI", model: name)
            check(actual == PricingProvenance.current.entry(provider: "openAI", model: name),
                  "SQLite and memory matching agree")
        }
        reader.close()
        let after = try Data(contentsOf: URL(fileURLWithPath: path))
        check(after == before, "read-only lookup leaves bytes unchanged")
    } catch { fatalError("Terra pricing SQLite: \(error)") }
    print("Terra exact pricing, request tiers, unpriced models and SQLite checks passed")
}
