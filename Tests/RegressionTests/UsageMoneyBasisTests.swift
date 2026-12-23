import Foundation
import ClaudeVisualizerCore

func runUsageMoneyBasisTests() {
    func check(_ condition: Bool, _ message: String) {
        if !condition {
            fputs("FAIL: usage money basis (#63): \(message)\n", stderr)
            exit(1)
        }
    }

    // A provider ID alone proves neither an endpoint nor a price source.
    let amount = try! MicroUSD(20_000)
    let row = UsageReportRow(dimension: .provider, key: "gemini", label: "Gemini",
                             totals: UsageReportTotals(moneyByKind: [.estimatedAPI: amount]),
                             measurementSources: [])
    let general = UsageReportsPresentation.moneyRows(for: row.totals)
    check(general.allSatisfy { $0.parts.isEmpty }, "no attribution without per-fact evidence")
    let basis = UsageMoneyBasis(toolEstimate: amount, visualizerEstimate: try! MicroUSD(500_000),
                                visualizerEquivalent: try! MicroUSD(40_000))
    check(basis.parts(for: .actualAPI, amount: amount).isEmpty, "a charge keeps its own meaning")
    check(basis.parts(for: .sourceReportedUnknown, amount: amount).isEmpty, "unknown money stays unknown")
    check(basis.parts(for: .estimatedAPI, amount: amount).isEmpty, "an inconsistent partition is withheld")
    check(basis.parts(for: .estimatedAPI, amount: .zero).isEmpty, "zero never produces an invented price")

    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func text(_ path: String) -> String {
        (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }
    let page = text("dashboard/index.html")
    let view = text("visualizer/visualizer/ClaudeVisualizer/Views/UsageReportsView.swift")
        + text("visualizer/visualizer/ClaudeVisualizer/Views/UsageExplorerView.swift")
    check(view.contains("UsagePriceSourceLine(part: part, subtotal: false)") && view.contains("UsagePriceSourceLine(part: part, subtotal: true)"),
          "opened rows and period use the same source labels")
    check(!page.contains("USAGE_GEMINI_API_KEY_ROUTES") && !view.contains("googleAPIKeySplit"),
          "the provider list never decides the source")
    let labels: [UsageMoneyBasis.Basis] = [.toolReported, .visualizerEstimate, .unattributedEstimate,
                                           .visualizerListPrice, .unattributedEquivalent, .otherEquivalent]
    for basis in labels {
        check(page.contains("\(basis.rawValue): \"\(basis.label)\""), "dashboard matches \(basis.label)")
    }
    for language in ["en", "fr"] {
        let strings = text("Sources/ClaudeVisualizerCore/Localizations/\(language).lproj/Localizable.strings")
        for key in labels.map(\.label) + ["of which %@", "API-price equivalent",
                                          "Estimated where no charge was recorded (by the tool or by visualizer): "] {
            check(strings.contains("\"\(key)\" = "), "\(language) has \(key)")
        }
    }
}
