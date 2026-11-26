import ClaudeVisualizerCore
import Foundation

// s128 — the web "Usage reports" section froze on old data: since the Claude
// Code / Codex lanes joined the ledger, 500 drill-down rows per section made
// the usage-summary payload ~14 MB against its 2 MiB bound, and every publish
// was refused. Measured on the owner's ledger: 25 rows 3.8 MB, 12 rows 2.4 MB,
// 6 rows 1.6 MB. The coordinator now caps rows and tightens until it fits.

func runS128WebUsageSummaryTests() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let source = (try? sourceText(contentsOf: root.appendingPathComponent(
        "visualizer/visualizer/ClaudeVisualizer/Services/UsageReportCoordinator.swift"), encoding: .utf8)) ?? ""
    func expect(_ condition: Bool, _ message: String) {
        if !condition { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }
    expect(source.contains("maximumRows: maximumRows"), "the published summary reads a capped row count per section")
    expect(source.contains("for (index, maximumRows) in Self.publishedRowCaps.enumerated()")
           && source.contains("catch UsageReportError.unboundedReport where index + 1 < Self.publishedRowCaps.count"),
           "an over-bound payload retries with a tighter cap instead of failing the publish")
    expect(source.contains("publishedRowCaps = [25, 12, 6, 3]"), "the caps tighten to a size that fits the owner's ledger")

    let app = (try? sourceText(contentsOf: root.appendingPathComponent(
        "visualizer/visualizer/ClaudeVisualizer/App.swift"), encoding: .utf8)) ?? ""
    let initBody = app.components(separatedBy: "init() {").dropFirst().first?
        .components(separatedBy: "\n    }\n").first ?? ""
    expect(initBody.contains("wirePeerRateLimits()"),
           "the refresh hooks are wired at launch, not only when a window first appears")

    // The objects init() wires must be the ones the app keeps: each is created
    // once (AppObjects), never as an inline @State initial value.
    for name in ["SessionScanner", "NavigationState", "ExternalServicesController",
                 "PeerStateClient", "UsageReportCoordinator", "UsageHistoryPublisher"] {
        let createdOnce = app.contains("= " + name + "()")
            && app.range(of: "static let [a-zA-Z]+ = " + name + "\\(\\)", options: .regularExpression) != nil
        let inlineState = app.range(of: "@State private var [a-zA-Z]+ = " + name + "\\(\\)", options: .regularExpression) != nil
        expect(createdOnce && !inlineState, name + " is created once in AppObjects, not as an inline @State initial value")
    }

    // The capped rows stay honest: a level's rows plus its labelled remainder
    // equal the full period, so independently capped dimensions never compare
    // their different displayed subtotals as if they were nested children.
    let page = (try? sourceText(contentsOf: root.appendingPathComponent("dashboard/index.html"), encoding: .utf8)) ?? ""
    expect(page.contains("const remainder = usageRemainder(parent, rows);"),
           "every drill-down level still prints the remainder the capped rows leave")
    expect(page.contains("const parent = usageTotalTokens(usageDocTotals(entry));")
           && !page.contains("parent = measured"),
           "independently capped dimensions reconcile to the full period, never the preceding displayed subtotal")
}
