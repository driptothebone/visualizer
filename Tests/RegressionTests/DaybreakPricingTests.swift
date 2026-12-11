import Foundation
import ClaudeVisualizerCore

private func daybreakCheck(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fputs("FAIL: Daybreak pricing: \(message)\n", stderr); exit(1) }
}

func runDaybreakPricingRegistryTests() {
    let model = "gpt-daybreak-blue-latest"
    let snapshot = PricingProvenance.current
    for name in [model, "openai/" + model, model.uppercased()] {
        let entry = ModelPricingRegistry.codexEntry(forModel: name)
        daybreakCheck(entry.modelMatchers == [model], "verified exact alias has its own entry")
        // #6: the snapshot's promotion ended on 30 November 2026; today's
        // (undated) rate is the list rate.
        let price = CodexModelPricing.forModel(name)
        daybreakCheck(price.inputPerMTok == 5 && price.cachedInputPerMTok == 0.5
            && price.outputPerMTok == 30 && price.cacheWritePerMTok == 6.25, "official snapshot list rates")
        let promotional = ModelPricingRegistry.knownCodexPricing(forModel: name, onDay: "2026-11-30")
        daybreakCheck(promotional?.inputPerMTok == 4 && promotional?.cachedInputPerMTok == 0.4
            && promotional?.outputPerMTok == 20 && promotional?.cacheWritePerMTok == 5,
            "promotional snapshot rates through 30 November 2026")
        daybreakCheck(price.longContextThreshold == 272_000 && price.longContextInputMultiplier == 2
            && price.longContextOutputMultiplier == 1.5, "strict published prompt tier")
        guard let row = snapshot.entry(provider: "openAI", model: name) else {
            fatalError("Daybreak pricing provenance missing")
        }
        daybreakCheck(row.modelMatcher == model && row.inputRate.microUSDPerMillionTokens == 5_000_000
            && row.outputRate.microUSDPerMillionTokens == 30_000_000
            && row.cacheReadRate?.microUSDPerMillionTokens == 500_000
            && row.cacheWriteRate?.microUSDPerMillionTokens == 6_250_000, "integer/display parity")
        daybreakCheck(row.sourceURL == entry.sourceURL && row.verifiedDate == "2026-12-10"
            && row.promotion == nil && row.effectiveFromDay == "2026-12-01" && row.effectiveUntilDay == nil,
            "list rate from 1 December 2026, re-verified alias-to-snapshot provenance")
        guard let promotionRow = snapshot.entry(provider: "openAI", model: name, on: .day("2026-11-30")) else {
            fatalError("Daybreak promotional provenance missing")
        }
        daybreakCheck(promotionRow.entryID == PricingProvenance.daybreakBlueSnapshotEntryID
            && promotionRow.inputRate.microUSDPerMillionTokens == 4_000_000
            && promotionRow.outputRate.microUSDPerMillionTokens == 20_000_000
            && promotionRow.cacheReadRate?.microUSDPerMillionTokens == 400_000
            && promotionRow.cacheWriteRate?.microUSDPerMillionTokens == 5_000_000
            && promotionRow.verifiedDate == "2026-10-26"
            && promotionRow.promotion?.guaranteedThroughDate == "2026-11-21"
            && promotionRow.effectiveUntilDay == "2026-12-01",
            "the promotional snapshot identity keeps its rates and ends on 30 November 2026")
        daybreakCheck(row.entryID.contains("gpt-daybreak-blue-latest") && row.entryID.contains("gpt-5.6-sol"),
            "mutable alias has a separate snapshot-specific immutable pricing identity")
        for prompt in [271_999, 272_000, 272_001] {
            let inputMultiplier = prompt > 272_000 ? 2.0 : 1.0
            let outputMultiplier = prompt > 272_000 ? 1.5 : 1.0
            let expected = (Double(prompt - 30_000) * 5 + 30_000 * 0.5) / 1_000_000 * inputMultiplier
                + 101 * 30.0 / 1_000_000 * outputMultiplier
            daybreakCheck(abs(price.cost(inputTokens: prompt, cachedInputTokens: 30_000, outputTokens: 101)
                - expected) < 0.000_000_001, "cache accounting and strict >272K boundary at \(prompt)")
        }
    }
    for unknown in ["gpt-daybreak-blue", "gpt-daybreak-red-latest", model + "-unknown", "prefix-" + model] {
        daybreakCheck(!ModelPricingRegistry.codexEntry(forModel: unknown).modelMatchers.contains(model),
            "unverified lookalike does not inherit Blue rates")
        daybreakCheck(snapshot.entry(provider: "openAI", model: unknown)?.modelMatcher != model,
            "provenance agrees about unverified lookalikes")
        daybreakCheck(ModelPricingRegistry.knownContextWindowLimit(forModel: unknown) == nil,
            "unverified alias cannot borrow the advertised context estimate")
    }
    for (provider, entries) in [("claude", ModelPricingRegistry.claudeEntries), ("openAI", ModelPricingRegistry.codexEntries)] {
        for (ordinal, entry) in entries.enumerated() {
            for (matcherOrdinal, matcher) in entry.modelMatchers.enumerated() {
                let row = snapshot.rows.first { $0.provider == provider && $0.entryOrdinal == ordinal
                    && $0.matcherOrdinal == matcherOrdinal }!
                daybreakCheck(row.modelMatcher == matcher && row.sourceURL == entry.sourceURL
                    && row.verifiedDate == entry.lastVerifiedDate && row.promotion == entry.promotion,
                    "complete registry/provenance ordering, source and promotion parity")
            }
        }
    }
    for codexPolicy in [false, true] {
        let observed = TokenUsage(inputTokens: 244_000, cacheCreationInputTokens: 0, cacheReadInputTokens: 0,
            outputTokens: 0, model: model, contextWindowUsedOverride: 244_000,
            contextWindowLimitOverride: 258_400, usesCodexContextPolicy: codexPolicy)
        daybreakCheck(observed.knownContextWindowLimit == 258_400, "pricing never replaces observed effective capacity")
    }
    print("Daybreak pricing registry/provenance/boundary checks passed")
}

// Real store coverage runs in the canonical regression executable, not the
// narrower source-linked registry fixture. No live database or migration.
func runDaybreakPricingStoreTests() {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("daybreak-pricing-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    do {
        let path = folder.appendingPathComponent("ledger.db").path
        let store = try UsageLedgerStore(path: path)
        try store.recordPricingSnapshot(PricingProvenance.current)
        store.close()
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        let reader = try UsageLedgerStore.openReadOnly(path: path)
        for model in ["gpt-daybreak-blue-latest", "openai/gpt-daybreak-blue-latest", "GPT-DAYBREAK-BLUE-LATEST",
                      "gpt-daybreak-blue", "gpt-daybreak-red-latest", "gpt-daybreak-blue-latest-unknown",
                      "prefix-gpt-daybreak-blue-latest"] {
            let actual: UsageLedgerPricingRow? = try reader.pricingEntry(provider: "openAI", model: model)
            let expected = PricingProvenance.current.entry(provider: "openAI", model: model)
            daybreakCheck(actual == expected, "persisted exact alias matching: \(model)")
            for day in ["2026-11-30", "2026-12-01"] {
                let datedActual: UsageLedgerPricingRow? = try reader.pricingEntry(provider: "openAI", model: model, on: .day(day))
                let datedExpected = PricingProvenance.current.entry(provider: "openAI", model: model, on: .day(day))
                daybreakCheck(datedActual == datedExpected, "persisted dated alias matching: \(model) on \(day)")
            }
        }
        reader.close()
        let after = try Data(contentsOf: URL(fileURLWithPath: path))
        daybreakCheck(after == before, "read-only pricing leaves DB unchanged")
    } catch { fatalError("Daybreak real-store fixture: \(error)") }
    print("Daybreak persisted SQLite pricing checks passed")
}
