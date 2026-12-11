import Foundation
import ClaudeVisualizerCore

// Issue #32: a Gemini API-key amount says who priced it. The tool's own amount
// (older rates, e.g. Hermes' Gemini 4 Carbon at $2/$10) and Visualizer's list
// price ($4/$20) are told apart on the report; stored money is unchanged.

func runUsageMoneyBasisTests() {
    usageMoneyBasisTestGoogleProviderRowsNameTheirBasis()
    usageMoneyBasisTestMixedPeriodSplitsOnlyTheGeminiAPIKeyPart()
    usageMoneyBasisTestSurfacesUseTheSameRoutesAndWords()
}

private func basisExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: usage money basis (#32): \(message)\n", stderr)
        exit(1)
    }
}

private func basisRow(_ dimension: UsageReportDimension, _ key: String?, _ money: [MoneyKind: Int64]) -> UsageReportRow {
    UsageReportRow(
        dimension: dimension,
        key: key,
        label: key ?? UsageReportRow.unattributedLabel,
        totals: UsageReportTotals(
            totalTokens: 10,
            factCount: 1,
            moneyByKind: money.compactMapValues { try? MicroUSD($0) }
        ),
        measurementSources: ["hermes"]
    )
}

private func usageMoneyBasisTestGoogleProviderRowsNameTheirBasis() {
    for key in ["gemini", "google", "google-gemini", "google-ai-studio", "Gemini"] {
        basisExpect(UsageMoneyBasis.basis(of: .estimatedAPI, dimension: .provider, key: key) == .toolReported,
                    "\(key): an estimate on a Gemini API-key row is the tool's own amount")
        basisExpect(UsageMoneyBasis.basis(of: .subscriptionAPIEquivalent, dimension: .provider, key: key) == .visualizerListPrice,
                    "\(key): an equivalent on a Gemini API-key row is Visualizer's list price")
        basisExpect(UsageMoneyBasis.basis(of: .actualAPI, dimension: .provider, key: key) == nil,
                    "\(key): a charge keeps its ordinary label")
    }
    // Rows that can mix routes keep today's wording: another metered provider
    // (Visualizer's own estimate is `estimatedAPI` there), a model reached
    // through several providers, a subscription, or a missing key.
    basisExpect(UsageMoneyBasis.basis(of: .estimatedAPI, dimension: .provider, key: "openrouter") == nil, "openrouter is not relabelled")
    basisExpect(UsageMoneyBasis.basis(of: .subscriptionAPIEquivalent, dimension: .provider, key: "anthropic") == nil, "a subscription keeps its label")
    basisExpect(UsageMoneyBasis.basis(of: .estimatedAPI, dimension: .model, key: "gemini") == nil, "only provider rows are relabelled")
    basisExpect(UsageMoneyBasis.basis(of: .estimatedAPI, dimension: .provider, key: nil) == nil, "an unattributed row is not relabelled")
    basisExpect(UsageMoneyBasis.Basis.toolReported.label == "Reported by the tool (its own rates)", "the tool's basis wording")
    basisExpect(UsageMoneyBasis.Basis.visualizerListPrice.label == "API-price equivalent (Visualizer list price)", "Visualizer's basis wording")
}

private func usageMoneyBasisTestMixedPeriodSplitsOnlyTheGeminiAPIKeyPart() {
    // A mixed Carbon period: one call Hermes priced at its own rates (0.02),
    // one at Visualizer's list price (0.04), plus OpenRouter's estimate (0.5)
    // and a subscription's equivalent (9).
    let section = UsageReportSection(dimension: .provider, rows: [
        basisRow(.provider, "gemini", [.estimatedAPI: 20_000, .subscriptionAPIEquivalent: 40_000]),
        basisRow(.provider, "openrouter", [.estimatedAPI: 500_000]),
        basisRow(.provider, "anthropic", [.subscriptionAPIEquivalent: 9_000_000]),
    ], truncated: false)
    let model = UsageReportSection(dimension: .model, rows: [
        basisRow(.model, "gemini-4-carbon", [.estimatedAPI: 20_000, .subscriptionAPIEquivalent: 40_000]),
    ], truncated: false)
    let split = UsageMoneyBasis.googleAPIKeySplit(sections: [model, section])
    basisExpect(split == .init(toolReportedMicroUSD: 20_000, visualizerListPriceMicroUSD: 40_000),
                "only the Gemini API-key provider row counts: \(split)")
    basisExpect(UsageMoneyBasis.googleAPIKeySplit(sections: [model]).isEmpty, "no provider section means no split")
    let none = UsageMoneyBasis.googleAPIKeySplit(providerRows: [basisRow(.provider, "openrouter", [.estimatedAPI: 1])])
    basisExpect(none.isEmpty, "a period without Gemini API-key calls has no split")
}

private func usageMoneyBasisTestSurfacesUseTheSameRoutesAndWords() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func text(_ path: String) -> String {
        (try? sourceText(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }
    let page = text("dashboard/index.html")
    basisExpect(page.contains(#"const USAGE_GEMINI_API_KEY_ROUTES = ["gemini", "google", "google-gemini", "google-ai-studio"];"#),
                "the web page lists the same Gemini API-key routes as Core")
    basisExpect(page.contains("of which Gemini API key, reported by the tool (its own rates)")
                    && page.contains("of which Gemini API key, API-price equivalent (Visualizer list price)"),
                "the web page uses the native wording")
    let view = text("visualizer/visualizer/ClaudeVisualizer/Views/UsageReportsView.swift")
    basisExpect(view.contains("UsageMoneyBasis.basis(of: kind, dimension: dimension, key: key)"), "row money asks Core for the basis")
    basisExpect(view.contains("UsageMoneyBasis.googleAPIKeySplit(sections: model.sections)"), "the money detail lists the Gemini API-key part")
    basisExpect(!view.contains("Estimated by Visualizer where nothing was recorded"),
                "the tooltip no longer calls a tool's amount Visualizer's estimate")
    for language in ["en", "fr"] {
        let strings = text("Sources/ClaudeVisualizerCore/Localizations/\(language).lproj/Localizable.strings")
        for key in ["reported by the tool", "Visualizer list price",
                    "of which Gemini API key, reported by the tool (its own rates)",
                    "of which Gemini API key, API-price equivalent (Visualizer list price)",
                    "API charges + usage at API prices: ",
                    "Estimated where nothing was charged (by the tool or by Visualizer): "] {
            basisExpect(strings.contains("\"\(key)\" = "), "\(language) has \"\(key)\"")
        }
    }
}
