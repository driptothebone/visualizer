import Foundation
import ClaudeVisualizerCore

private func pricingCheck(_ ok: @autoclosure () -> Bool, _ message: String) {
    if !ok() {
        fputs("FAIL: Pricing corrections: \(message)\n", stderr)
        exit(1)
    }
}

func runPricingCorrectionsTests() {
    testFableAndGPT6PricingEntries()
    runTerraPricingTests()
    runDaybreakPricingRegistryTests()
    runDaybreakPricingStoreTests()
    let sonnet = ModelPricing.forModel("claude-sonnet-5-5")
    pricingCheck(sonnet.cacheReadPerMTok == 0.10, "Sonnet 5.5 cache read is $0.10, not $0.20")
    pricingCheck(sonnet.inputPerMTok == 2 && sonnet.cacheWritePerMTok == 2.5 && sonnet.outputPerMTok == 10,
                 "Sonnet 5.5 other rates stay unchanged")
    let haiku = ModelPricing.forModel("claude-haiku-5-5")
    pricingCheck(haiku.inputPerMTok == 0.10 && haiku.cacheReadPerMTok == 0.01
                 && haiku.cacheWritePerMTok == 0.125 && haiku.outputPerMTok == 0.50, "Haiku 5.5 exact short rates")
    pricingCheck(ModelPricingRegistry.claudeEntry(forModel: "claude-haiku-5-5").modelMatchers == ["haiku-5-5"],
                 "Haiku 5.5 precedes the generic Haiku matcher")
    pricingCheck(ModelPricingRegistry.knownContextWindowLimit(forModel: "claude-haiku-5-5") == 1_000_000,
                 "Haiku 5.5 official overview confirms 1M context")
    pricingCheck(ModelDisplayName.shortName(for: "claude-haiku-5-5") == "Haiku 5.5", "Haiku display retains minor version")
    pricingCheck(sonnet.cacheWriteOneHourPerMTok == 4 && haiku.cacheWriteOneHourPerMTok == 0.20,
                 "published 1-hour rates are explicit metadata, never inferred TTL")
    pricingCheck(haiku.cacheWriteRatePerMTok(promptTokens: 100_000) == 0.125
                 && haiku.cacheWriteRatePerMTok(promptTokens: 100_001) == 0.625
                 && haiku.cacheWriteRatePerMTok(promptTokens: 100_000, oneHour: true) == 0.20
                 && haiku.cacheWriteRatePerMTok(promptTokens: 100_001, oneHour: true) == 1,
                 "Haiku publishes both 5-minute and 1-hour write tiers")
    let legacy = ModelPricing(inputPerMTok: 1, cacheWritePerMTok: 1.25, cacheReadPerMTok: 0.1, outputPerMTok: 5)
    pricingCheck(legacy.longContextThreshold == nil && legacy.cacheWriteOneHourPerMTok == nil
                 && legacy.cacheWriteRatePerMTok(promptTokens: 1, oneHour: true) == nil,
                 "legacy initializer does not invent TTL metadata or tiers")
    for prompt in [99_999, 100_000, 100_001] {
        let multiplier = prompt > 100_000 ? 5.0 : 1.0
        let expected = (Double(prompt - 70_000) * 0.10 + 30_000 * 0.125 + 40_000 * 0.01 + 100 * 0.50)
            * multiplier / 1_000_000
        pricingCheck(abs(haiku.cost(inputTokens: prompt - 70_000, cacheCreationTokens: 30_000,
                                   cacheReadTokens: 40_000, outputTokens: 100) - expected) < 0.000_000_001,
                     "Haiku single request uses full prompt and strict >100K at \(prompt)")
    }
    let writes: [(String, Double)] = [("gpt-6-astra", 12.50), ("gpt-6-sol", 2.50), ("gpt-6-luna", 0.125),
                                     ("gpt-5.6-terra", 2.50), ("gpt-5.6-luna", 0.25), ("gpt-6.1-sol", 2.50)]
    for (model, write) in writes {
        pricingCheck(CodexModelPricing.forModel(model).cacheWritePerMTok == write, "\(model) published cache write")
    }
    // #6: the promotion ended on 30 November 2026; today's rate is the list rate.
    let sol = CodexModelPricing.forModel("gpt-5.6-sol")
    pricingCheck(sol.inputPerMTok == 5 && sol.cachedInputPerMTok == 0.5 && sol.cacheWritePerMTok == 6.25
                 && sol.outputPerMTok == 30, "Sol 5.6 current list rates")
    let solPromotion = ModelPricingRegistry.knownCodexPricing(forModel: "gpt-5.6-sol", onDay: "2026-11-30")
    pricingCheck(solPromotion?.inputPerMTok == 4 && solPromotion?.cachedInputPerMTok == 0.4
                 && solPromotion?.cacheWritePerMTok == 5 && solPromotion?.outputPerMTok == 20,
                 "Sol 5.6 promotional rates through 30 November 2026")
    for alias in ["gpt-5.6", "gpt-5.6-codex"] {
        let price = CodexModelPricing.forModel(alias)
        pricingCheck(price.inputPerMTok == 5 && price.cachedInputPerMTok == 0.5 && price.outputPerMTok == 30
                     && price.cacheWritePerMTok == (alias == "gpt-5.6" ? 6.25 : nil), "\(alias) uses its verified write rate without inheriting the promotion")
    }
    pricingCheck(ModelPricingRegistry.knownCodexPricing(forModel: "gpt-5.6-sol-unknown") == nil,
                 "an unverified Sol lookalike cannot inherit a listed rate")
    for model in ["gpt-5.4", "gpt-5.5"] {
        let price = CodexModelPricing.forModel(model)
        pricingCheck(price.longContextThreshold == 272_000 && price.longContextInputMultiplier == 2
                     && price.longContextOutputMultiplier == 1.5, "\(model) exact long-context metadata")
    }
    for model in ["gpt-5.4-mini", "gpt-5.4-nano", "unverified-gpt", "gpt-5.5-mini", "gpt-5.4-unknown"] {
        pricingCheck(CodexModelPricing.forModel(model).longContextThreshold == nil, "\(model) must not acquire full-model tier")
    }
    testPricingCorrectionsPromotionAndParity()
    testPricingCorrectionsLedgerTiers()
    testPricingCorrectionsRecordedMoney()
    print("Pricing corrections regression checks passed")
}

private func testFableAndGPT6PricingEntries() {
    let snapshot = PricingProvenance.current
    let fable = "claude-fable-5-2"
    let fablePrice = ModelPricing.forModel(fable)
    pricingCheck(fablePrice.inputPerMTok == 8 && fablePrice.cacheReadPerMTok == 0.20
                 && fablePrice.cacheWritePerMTok == 10 && fablePrice.outputPerMTok == 40,
                 "Fable 5.2 uses its own rates, not Fable 5's")
    pricingCheck(fablePrice.cacheWriteRatePerMTok(promptTokens: 400_000, oneHour: true) == 16
                 && fablePrice.cacheWriteRatePerMTok(promptTokens: 400_000) == 10
                 && fablePrice.longContextThreshold == nil, "Fable 5.2 uses its published cache rates across its window")
    let fableRow = snapshot.entry(provider: "claude", model: "anthropic/" + fable)
    pricingCheck(fableRow?.entryID == "claude.fable-5-2" && fableRow?.inputRate.microUSDPerMillionTokens == 8_000_000
                 && fableRow?.cacheReadRate?.microUSDPerMillionTokens == 200_000
                 && fableRow?.cacheWriteRate?.microUSDPerMillionTokens == 10_000_000
                 && fableRow?.outputRate.microUSDPerMillionTokens == 40_000_000,
                 "Fable 5.2 namespaced ledger lookup uses its exact integer rates")
    for (model, oldID) in [("claude-fable-5", "claude.fable"), ("claude-fable-5[1m]", "claude.fable"),
                           ("claude-fable-5-1", "claude.fable-5-1")] {
        pricingCheck(snapshot.entry(provider: "claude", model: model)?.entryID == oldID
                     && ModelPricing.forModel(model).inputPerMTok == 10, "older Fable pricing is unchanged for \(model)")
    }
    pricingCheck(snapshot.entry(provider: "claude", model: fable + "-unknown")?.entryID != fableRow?.entryID,
                 "a lookalike cannot inherit the Fable 5.2 entry")
    let claudeRoute = UsageBillingRouteRules.route(provider: "anthropic", baseURL: nil)
    let fableCounts = UsageLedgerCounts(inputTokens: 350_000, cacheReadTokens: 30_000,
                                       cacheWriteTokens: 20_000, outputTokens: 100, apiCallCount: 1)
    pricingCheck(UsageRouteMoney.estimate(route: claudeRoute, model: fable, counts: fableCounts)?.amount.value == 3_010_000,
                 "Fable 5.2 ledger applies the 5-minute write basis without a context surcharge")
    pricingCheck(PricingHealthRules.registryPrice(lane: .anthropic, model: fable) != nil, "Fable 5.2 no longer flags unpriced")

    let gptRates: [(String, Int64, Int64, Int64, Int64)] = [
        ("gpt-6.2-sol", 2_000_000, 100_000, 2_500_000, 10_000_000),
        ("gpt-6.2-astra", 8_000_000, 400_000, 10_000_000, 40_000_000),
        ("gpt-6.3-astra", 8_000_000, 400_000, 10_000_000, 40_000_000)
    ]
    let codex = UsageBillingRouteRules.route(provider: "openai-codex", baseURL: nil)
    for (model, input, read, write, output) in gptRates {
        let namespaced = "openai/" + model.uppercased()
        guard let price = ModelPricingRegistry.knownCodexPricing(forModel: namespaced) else {
            pricingCheck(false, "\(model) is a verified model in live Codex pricing")
            return
        }
        pricingCheck(ModelPricingRegistry.codexEntry(forModel: namespaced).modelMatchers == [model]
                     && PricingHealthRules.exactEntry(lane: .openai, slug: model)?.modelMatchers == [model],
                     "\(model) has its own exact entry even when another model has the same rates")
        let row = snapshot.entry(provider: "openAI", model: namespaced)
        pricingCheck(row?.entryID == "openAI." + model && row?.inputRate.microUSDPerMillionTokens == input
                     && row?.cacheReadRate?.microUSDPerMillionTokens == read
                     && row?.cacheWriteRate?.microUSDPerMillionTokens == write
                     && row?.outputRate.microUSDPerMillionTokens == output, "\(model) exact Standard rates")
        pricingCheck(price.cacheWriteTTLMinutes == 30, "\(model) default write is for 30 minutes")
        pricingCheck(ModelPricingRegistry.exactCodexContextWindowLimit(forModel: model) == nil
                     && ModelPricingRegistry.knownContextWindowLimit(forModel: model, observedLimit: 500_000) == 500_000,
                     "pricing tier does not introduce a guessed Codex or Hermes context capacity")
        for prompt in [271_999, 272_000, 272_001] {
            let long = prompt > 272_000
            let expected = Double(Int64(prompt - 30_000) * input + 30_000 * read) * (long ? 2 : 1)
                + Double(100 * output) * (long ? 1.5 : 1)
            pricingCheck(abs(price.cost(inputTokens: prompt, cachedInputTokens: 30_000, outputTokens: 100)
                             - expected / 1_000_000_000_000) < 0.000_000_001, "\(model) live cost at \(prompt)")
            pricingCheck(price.cacheWriteRatePerMTok(promptTokens: prompt) == Double(write) * (long ? 2 : 1) / 1_000_000,
                         "\(model) 30-minute write tier at \(prompt)")
        }
        let counts = UsageLedgerCounts(inputTokens: 1_000, outputTokens: 100, apiCallCount: 1)
        pricingCheck(UsageRouteMoney.estimate(route: codex, model: model, counts: counts)?.kind == .subscriptionAPIEquivalent,
                     "\(model) Codex usage is not API spend")
        pricingCheck(PricingHealthRules.registryPrice(lane: .openai, model: model) != nil, "\(model) no longer flags unpriced")
        for lookalike in [model + "-unknown", model + "-healthcare", "x" + model, "codex-auto-review"] {
            pricingCheck(ModelPricingRegistry.knownCodexPricing(forModel: lookalike) == nil
                         && ModelPricingRegistry.codexEntry(forModel: lookalike).modelMatchers != [model]
                         && UsageRouteMoney.estimate(route: codex, model: lookalike, counts: counts) == nil,
                         "\(lookalike) does not borrow \(model)'s pricing")
        }
    }
    pricingCheck(ModelDisplayName.shortName(for: "openai/GPT-6.3-ASTRA") == "GPT-6.3-astra"
                 && ModelDisplayName.shortName(for: "gpt-6.3-astra-unknown") == "gpt-6.3-astra-unknown",
                 "Astra 6.3 display keeps unknown suffixes distinct")
}

private func testPricingCorrectionsLedgerTiers() {
    let cases: [(String, String, Int64)] = [("anthropic", "claude-haiku-5-5", 100_000),
        ("openai", "gpt-5.4", 272_000), ("openai", "gpt-5.5", 272_000), ("openai", "gpt-5.6-sol", 272_000),
        ("openai", "gpt-daybreak-blue-latest", 272_000),
        ("openai", "gpt-6-astra", 272_000), ("openai", "gpt-6-sol", 272_000), ("openai", "gpt-6-luna", 272_000),
        ("openai", "gpt-5.6-terra", 272_000), ("openai", "gpt-5.6-luna", 272_000), ("openai", "gpt-6.1-sol", 272_000),
        ("openai", "gpt-6.2-sol", 272_000), ("openai", "gpt-6.2-astra", 272_000), ("openai", "gpt-6.3-astra", 272_000),
        ("xai", "grok-4.3", 199_999)]
    for (provider, model, threshold) in cases {
        let route = UsageBillingRouteRules.route(provider: provider, baseURL: nil)
        let lane = UsageRouteMoney.pricingLane(route: route, model: model)!
        let row = PricingProvenance.current.entry(provider: lane, model: model)!
        for prompt in [threshold - 1, threshold, threshold + 1] {
            var counts = UsageLedgerCounts(inputTokens: prompt - 50_000, cacheReadTokens: 30_000,
                                           cacheWriteTokens: 20_000, outputTokens: 101, apiCallCount: 1)
            let long = prompt > threshold
            let inputMultiplier: Int64 = long ? (provider == "anthropic" ? 5 : 2) : 1
            let outputMultiplierMicro: Int64 = long ? (provider == "anthropic" ? 5_000_000 : provider == "xai" ? 2_000_000 : 1_500_000) : 1_000_000
            // Independently accumulate scaled integer rates; normalize NO cached tokens a second time.
            let input = (prompt - 50_000) * row.inputRate.microUSDPerMillionTokens * inputMultiplier
            let read = 30_000 * (row.cacheReadRate?.microUSDPerMillionTokens ?? 0) * inputMultiplier
            let write = 20_000 * (row.cacheWriteRate?.microUSDPerMillionTokens ?? 0) * inputMultiplier
            let output = 101 * (row.outputRate.microUSDPerMillionTokens * outputMultiplierMicro / 1_000_000)
            let expected = (input + read + write + output + 500_000) / 1_000_000
            pricingCheck(UsageRouteMoney.estimate(route: route, model: model, counts: counts)?.amount.value == expected,
                         "\(model) exact integer single-request boundary \(prompt)")
            let known = UsagePricingResolution.apiEquivalent(provider: provider, billing: route.billingClass, model: model, counts: counts)
            pricingCheck(known?.amount.amount.value == expected && known?.contextTierUnknown == false,
                         "\(model) nominal projection retains exact known request tier")
            for calls: Int64? in [nil, 2] {
                counts.apiCallCount = calls
                if long {
                    pricingCheck(UsageRouteMoney.estimate(route: route, model: model, counts: counts) == nil,
                                 "\(model) aggregated/unknown calls above threshold stay unpriced")
                    pricingCheck(UsagePricingResolution.gap(provider: provider, billing: route.billingClass, model: model, counts: counts)
                                 == .requestTierMissing, "\(model) reports requestTierMissing")
                    let nominal = UsagePricingResolution.apiEquivalent(provider: provider, billing: route.billingClass, model: model, counts: counts)
                    let base = ((prompt - 50_000) * row.inputRate.microUSDPerMillionTokens
                        + 30_000 * (row.cacheReadRate?.microUSDPerMillionTokens ?? 0)
                        + 20_000 * (row.cacheWriteRate?.microUSDPerMillionTokens ?? 0)
                        + 101 * row.outputRate.microUSDPerMillionTokens + 500_000) / 1_000_000
                    pricingCheck(nominal?.amount.amount.value == base && nominal?.contextTierUnknown == true,
                                 "\(model) nominal aggregate uses base rates once with explicit unknown tier")
                } else {
                    pricingCheck(UsageRouteMoney.estimate(route: route, model: model, counts: counts)?.amount.value == expected,
                                 "\(model) aggregate at/below threshold is safely short")
                }
            }
        }
    }
    let local = UsageBillingRouteRules.route(provider: "lab-node", baseURL: nil)
    pricingCheck(UsageRouteMoney.estimate(route: local, model: "gpt-unknown", counts: .init(inputTokens: 1_000,
        outputTokens: 1, apiCallCount: 1)) == nil, "unknown local model remains unpriced")
    pricingCheck(UsagePricingResolution.estimate(provider: "openai", billing: .meteredAPI, model: "unknown-model",
        counts: .init(inputTokens: 1_000, outputTokens: 1, apiCallCount: 1)) == nil, "unknown API model remains unpriced")
}

private func testPricingCorrectionsRecordedMoney() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("pricing-corrections-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    do {
        let path = root.appendingPathComponent("ledger.db").path
        let store = try UsageLedgerStore(path: path)
        try store.registerInstallation(installationID: "pricing-corrections", machineID: "fixture", createdAtMs: 1)
        let day = "2026-10-15"
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
        var facts: [UsageLedgerFact] = []
        for (id, amount, billing) in [("zero", Int64(0), BillingClass.meteredAPI), ("source", 123, .meteredAPI),
                                      ("subscription", 456, .subscriptionIncluded)] {
            facts.append(.init(installationID: "pricing-corrections", measurementSource: "fixture", sourceEventID: id,
                sourceRevision: 1, harness: .hermes, profileID: id, provider: "openai", model: "gpt-5.6-sol",
                billingClass: billing, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                counts: .init(inputTokens: 300_000, cacheReadTokens: 10_000, cacheWriteTokens: 10_000,
                              outputTokens: 100, apiCallCount: 1),
                money: [.init(kind: billing == .meteredAPI ? .estimatedAPI : .subscriptionAPIEquivalent,
                              amount: try MicroUSD(amount))], sourceAtMs: at, observedAtMs: at))
        }
        _ = try store.apply(facts: facts)
        try store.recordPricingSnapshot(PricingProvenance.current)
        for model in ["gpt-5.6-sol", "openai/gpt-5.6-sol", "gpt-5.6-sol-unknown", "gpt-5.6-codex",
                      "gpt-5.4", "gpt-5.4-unknown", "gpt-5.5", "gpt-5.5-mini", "gpt-6.2-sol",
                      "openai/GPT-6.2-ASTRA", "gpt-6.2-astra-unknown", "openai/GPT-6.3-ASTRA",
                      "gpt-6.3-astra-unknown", "codex-auto-review"] {
            let persisted = try store.pricingEntry(provider: "openAI", model: model)
            let expected = PricingProvenance.current.entry(provider: "openAI", model: model)
            pricingCheck(persisted == expected, "persisted pricing obeys exact matcher isolation for \(model)")
        }
        for model in ["claude-fable-5-2", "anthropic/CLAUDE-FABLE-5-2", "claude-fable-5-2-unknown"] {
            let persisted = try store.pricingEntry(provider: "claude", model: model)
            pricingCheck(persisted == PricingProvenance.current.entry(provider: "claude", model: model),
                         "persisted Fable pricing agrees for \(model)")
        }
        store.close()
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        let reader = try UsageLedgerStore.openReadOnly(path: path)
        let result = try reader.query(.init(periodFrom: day, periodTo: day, measurementSources: ["fixture"]),
                                      grouping: [.profile], limit: 10)
        for (id, value) in [("zero", Int64(0)), ("source", 123), ("subscription", 456)] {
            let aggregate = result.aggregates.first { $0.groupKey == [id] }!
            pricingCheck(aggregate.money.estimatedAPI.value + aggregate.money.subscriptionAPIEquivalent.value == value,
                         "recorded \(id) money wins over revised promotional estimate")
            pricingCheck(aggregate.pricingGaps.isEmpty, "recorded \(id) remains covered")
        }
        reader.close()
        let after = try Data(contentsOf: URL(fileURLWithPath: path))
        pricingCheck(after == before, "query does not rewrite raw facts or money")
    } catch { fatalError("Pricing corrections fixture: \(error)") }
}

private func testPricingCorrectionsPromotionAndParity() {
    // #6: the promotional row now ends on the date OpenAI published
    // ("available until November 30, 2026"); it is looked up on its own day.
    let registry = ModelPricingRegistry.codexEntries.first { $0.modelMatchers == ["gpt-5.6-sol"] && $0.promotion != nil }!
    let snapshot = PricingProvenance.current
    let promotionDay = UsagePricingDate.day("2026-11-30")
    let row = snapshot.entry(provider: "openAI", model: "gpt-5.6-sol", on: promotionDay)!
    pricingCheck(row.entryID == "openAI.gpt-5.6-sol.promotion-guaranteed-through-2026-11-21",
                 "promotion keeps its distinct persisted identity")
    pricingCheck(row.promotion == registry.promotion && row.promotion?.guaranteedThroughDate == "2026-11-21"
                 && row.promotion?.label.contains("at least") == true, "the original guarantee is not relabelled")
    pricingCheck(row.effectiveFromMs == nil && row.effectiveUntilDay == "2026-12-01"
                 && registry.effectiveUntilDay == "2026-12-01", "no invented start; the published end is recorded")
    pricingCheck(snapshot.entry(provider: "openAI", model: "gpt-5.6-sol")?.entryID == PricingProvenance.gpt56SolListEntryID,
                 "an undated lookup is today's list rate")
    let old = UsageLedgerPricingRow(provider: "openAI", entryID: "openAI.gpt-5.6-sol", entryOrdinal: 6,
        matcherOrdinal: 0, modelMatcher: "gpt-5.6-sol", inputRate: row.inputRate, outputRate: row.outputRate,
        sourceURL: "https://openai.com/api/pricing/", verifiedDate: "2026-07-15")
    pricingCheck(old.promotion == nil, "historical snapshots never acquire a promotion label")
    for model in ["gpt-5.6", "gpt-5.6-codex", "gpt-5.6-sol-unknown", "gpt-5.4-mini", "gpt-5.5-mini"] {
        pricingCheck(snapshot.entry(provider: "openAI", model: model)?.promotion == nil
                     && ModelPricingRegistry.codexEntry(forModel: model).promotion == nil, "\(model) promotion isolation")
    }
    for (provider, entries) in [("claude", ModelPricingRegistry.claudeEntries), ("openAI", ModelPricingRegistry.codexEntries)] {
        for (ordinal, entry) in entries.enumerated() {
            for (matcherOrdinal, matcher) in entry.modelMatchers.enumerated() {
                let row = snapshot.rows.first { $0.provider == provider && $0.entryOrdinal == ordinal
                    && $0.matcherOrdinal == matcherOrdinal }!
                pricingCheck(row.modelMatcher == matcher && row.sourceURL == entry.sourceURL
                             && row.verifiedDate == entry.lastVerifiedDate, "\(matcher) ordering and source/date parity")
                pricingCheck(row.promotion == entry.promotion, "\(matcher) exact promotion identity parity")
            }
        }
    }
    pricingCheck(snapshot.entry(provider: "openAI", model: "openai/gpt-5.6-sol", on: promotionDay)?.entryID == row.entryID,
                 "provider namespace does not erase exact model identity")
    pricingCheck(PricingProvenance.registryVersion(for: snapshot.rows) == snapshot.registryVersion
                 && PricingProvenance.snapshotID(for: snapshot.rows) == snapshot.snapshotID, "current digests are reproducible")
}
