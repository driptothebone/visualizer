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
        let price = CodexModelPricing.forModel(name)
        daybreakCheck(price.inputPerMTok == 4 && price.cachedInputPerMTok == 0.4
            && price.outputPerMTok == 20 && price.cacheWritePerMTok == 5, "official snapshot rates")
        daybreakCheck(price.longContextThreshold == 272_000 && price.longContextInputMultiplier == 2
            && price.longContextOutputMultiplier == 1.5, "strict published prompt tier")
        guard let row = snapshot.entry(provider: "openAI", model: name) else {
            fatalError("Daybreak pricing provenance missing")
        }
        daybreakCheck(row.modelMatcher == model && row.inputRate.microUSDPerMillionTokens == 4_000_000
            && row.outputRate.microUSDPerMillionTokens == 20_000_000
            && row.cacheReadRate?.microUSDPerMillionTokens == 400_000
            && row.cacheWriteRate?.microUSDPerMillionTokens == 5_000_000, "integer/display parity")
        daybreakCheck(row.sourceURL == entry.sourceURL && row.verifiedDate == "2026-10-26"
            && row.promotion == entry.promotion && row.promotion?.guaranteedThroughDate == "2026-11-21",
            "dated alias-to-snapshot provenance and non-expiring minimum promotion guarantee")
        daybreakCheck(row.entryID.contains("gpt-daybreak-blue-latest") && row.entryID.contains("gpt-5.6-sol"),
            "mutable alias has a separate snapshot-specific immutable pricing identity")
        for prompt in [271_999, 272_000, 272_001] {
            let inputMultiplier = prompt > 272_000 ? 2.0 : 1.0
            let outputMultiplier = prompt > 272_000 ? 1.5 : 1.0
            let expected = (Double(prompt - 30_000) * 4 + 30_000 * 0.4) / 1_000_000 * inputMultiplier
                + 101 * 20.0 / 1_000_000 * outputMultiplier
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
        }
        reader.close()
        let after = try Data(contentsOf: URL(fileURLWithPath: path))
        daybreakCheck(after == before, "read-only pricing leaves DB unchanged")
    } catch { fatalError("Daybreak real-store fixture: \(error)") }
    print("Daybreak persisted SQLite pricing checks passed")
}
