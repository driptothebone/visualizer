import Foundation
import ClaudeVisualizerCore
import VisualizerTestSupport

// Round 2 (owner, 2026-10-01): "the user can slide one over the other ... I
// could slide Codex over Claude". One saved order in Settings, read by every
// surface that lists providers as rows; the default is today's order.

private func orderExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fputs("FAIL: provider order \(message)\n", stderr); exit(1) }
}

private func orderSource(_ path: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? sourceText(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
}

func runProviderOrderTests() {
    testProviderOrderDefaultIsTodaysOrderAndDecodesTolerantly()
    testProviderOrderMovesByArrowsDragAndReset()
    testProviderOrderReachesAnalyticsAndTheWebStateOnlyAsKnownNames()
    testEveryProviderListReadsTheOneSavedOrder()
    print("Provider order checks passed")
}

private func testProviderOrderDefaultIsTodaysOrderAndDecodesTolerantly() {
    let standard = ProviderOrder.standard
    orderExpect(standard.items == [.claude, .codex, .otherPlans, .hermes, .opencode, .antigravity],
                "the default is today's order: Claude, Codex, Other plans, Hermes, OpenCode, then Antigravity (#11)")
    orderExpect(standard.isDefault, "the default reads as default")
    orderExpect(standard.rawValue == "claude,codex,otherPlans,hermes,opencode,antigravity", "stored as names")
    orderExpect(ProviderOrder(rawValue: standard.rawValue) == standard, "round trip")
    orderExpect(standard.tools == [.claude, .codex, .hermes, .opencode, .antigravity], "tools skip Other plans")

    // Never fails: junk and repeats are dropped, a missing entry returns to
    // its default place after its neighbour.
    orderExpect(ProviderOrder(rawValue: "") == standard, "empty → default")
    orderExpect(ProviderOrder(rawValue: "nonsense") == standard, "unknown → default")
    orderExpect(ProviderOrder(rawValue: "codex,claude")?.items == [.codex, .claude, .otherPlans, .hermes, .opencode, .antigravity],
                "missing entries come back after their default neighbour")
    orderExpect(ProviderOrder(rawValue: "opencode, claude,claude,bogus")?.items
                == [.opencode, .antigravity, .claude, .codex, .otherPlans, .hermes],
                "spaces, repeats and unknown names are tolerated")
    orderExpect(ProviderOrder(rawValue: "hermes,opencode,otherPlans,codex,claude")?.isDefault == false, "custom is not default")

    // `stored(in:)` reads the same key the views' @AppStorage writes.
    let scratch = IsolatedDefaults("provider-order")
    defer { scratch.remove() }
    let defaults = scratch.defaults
    orderExpect(ProviderOrder.stored(in: defaults) == standard, "nothing saved → default")
    defaults.set("codex,claude,otherPlans,hermes,opencode", forKey: ProviderOrder.defaultsKey)
    orderExpect(ProviderOrder.stored(in: defaults).items.first == .codex, "saved order is read back")
    orderExpect(ProviderOrder.defaultsKey == "providerOrder", "one stable key")

    let sorted = standard.moving(.codex, by: -1).sorted(["a-claude", "b-codex", "c-claude"]) { value in
        value.hasSuffix("codex") ? .codex : .claude
    }
    orderExpect(sorted == ["b-codex", "a-claude", "c-claude"], "sorted is stable inside one entry")
}

private func testProviderOrderMovesByArrowsDragAndReset() {
    var order = ProviderOrder.standard
    orderExpect(!order.canMove(.claude, by: -1), "the top row has no ↑")
    orderExpect(!order.canMove(.antigravity, by: 1), "the bottom row has no ↓")
    orderExpect(order.canMove(.codex, by: -1) && order.canMove(.codex, by: 1), "a middle row moves both ways")
    order.move(.codex, by: -1)
    orderExpect(order.items == [.codex, .claude, .otherPlans, .hermes, .opencode, .antigravity], "↑ swaps with the row above")
    order.move(.codex, by: -1)
    orderExpect(order.items.first == .codex, "an impossible move does nothing")
    order.move(.hermes, by: 1)
    orderExpect(order.items == [.codex, .claude, .otherPlans, .opencode, .hermes, .antigravity], "↓ swaps with the row below")

    // Drag: drop on a row below lands under it, on a row above lands above it.
    let dragged = ProviderOrder.standard.moving(.claude, to: .hermes)
    orderExpect(dragged.items == [.codex, .otherPlans, .hermes, .claude, .opencode, .antigravity], "drag down lands under the target")
    let up = ProviderOrder.standard.moving(.opencode, to: .codex)
    orderExpect(up.items == [.claude, .opencode, .codex, .otherPlans, .hermes, .antigravity], "drag up lands above the target")
    orderExpect(ProviderOrder.standard.moving(.codex, to: .codex) == .standard, "dropping on itself does nothing")
    orderExpect(ProviderOrder.standard.moving(.codex, to: .claude) == ProviderOrder.standard.moving(.codex, by: -1),
                "drag and ↑ agree")

    // Reset is the default value.
    orderExpect(ProviderOrder(rawValue: dragged.rawValue) == dragged, "a custom order is saved as is")
    orderExpect(ProviderOrder.standard.isDefault && !dragged.isDefault, "reset target")
}

private func testProviderOrderReachesAnalyticsAndTheWebStateOnlyAsKnownNames() {
    // Analytics: the default leaves the chart's own order; a custom order puts
    // the mapped series first, others keep their place after.
    let labels = ["Local", "OpenAI", "Anthropic", "Z.ai", "Codex CLI"]
    orderExpect(ProviderOrder.standard.orderedUsageSeries(labels, key: { $0 }) == labels,
                "default order: analytics unchanged")
    let codexFirst = ProviderOrder.standard.moving(.codex, by: -1)
    orderExpect(codexFirst.orderedUsageSeries(labels, key: { $0 }) == ["OpenAI", "Codex CLI", "Anthropic", "Z.ai", "Local"],
                "Codex over Claude in analytics")
    orderExpect(ProviderOrder.item(forUsageSeries: "claudeCode") == .claude
                && ProviderOrder.item(forUsageSeries: "Claude Code") == .claude
                && ProviderOrder.item(forUsageSeries: "Nous Portal") == .otherPlans
                && ProviderOrder.item(forUsageSeries: "kimi") == .otherPlans
                && ProviderOrder.item(forUsageSeries: "claude-opus-5") == nil,
                "series map by key or label; models never map")

    // Export: names only, and a hostile list is refused whole. Antigravity
    // (#11) stays out until the web dashboard knows the name: today's page
    // drops a whole list with an unknown name.
    orderExpect(codexFirst.exportKeys == ["codex", "claude", "otherPlans", "hermes", "opencode"], "export names")
    orderExpect(ProviderOrder.standard.moving(.antigravity, to: .claude).exportKeys
                == ["claude", "codex", "otherPlans", "hermes", "opencode"], "Antigravity never reaches the web order")
    orderExpect(ProviderOrder.fromExport(codexFirst.exportKeys) == codexFirst, "export round trip")
    orderExpect(ProviderOrder.fromExport(["codex", "not-a-provider"]) == nil, "unknown value refused")
    orderExpect(ProviderOrder.fromExport("codex,claude") == nil, "a string is not a list")
    orderExpect(ProviderOrder.fromExport(Array(repeating: "codex", count: 40)) == nil, "bounded")

    // The in-process dashboard projection forwards it as known names only.
    func project(_ order: Any) -> [String: Any] {
        let export: [String: Any] = ["schemaVersion": 1, "machineName": "This Mac", "sessions": [], "providerOrder": order]
        let data = try! JSONSerialization.data(withJSONObject: export)
        let dto = try! DashboardStateDTO(legacyExport: data)
        let encoded = try! JSONEncoder().encode(dto)
        return try! JSONSerialization.jsonObject(with: encoded) as! [String: Any]
    }
    orderExpect(project(codexFirst.exportKeys)["providerOrder"] as? [String] == codexFirst.exportKeys,
                "the dashboard state carries the saved order")
    orderExpect(project(["codex", "not-a-provider"])["providerOrder"] == nil,
                "a hostile order never reaches the page")
    orderExpect(project("claude")["providerOrder"] == nil, "a non-list never reaches the page")
}

private func testEveryProviderListReadsTheOneSavedOrder() {
    let views = "visualizer/visualizer/ClaudeVisualizer/Views/"
    let key = "@AppStorage(ProviderOrder.defaultsKey) private var providerOrder: ProviderOrder = .standard"
    for file in ["SessionListView.swift", "UsageAnalyticsView.swift"] {
        orderExpect(orderSource(views + file).contains(key), "\(file) reads the one saved order")
    }
    // #72: the dashboard and Settings read the section order, whose provider
    // entries are the provider order (`DashboardSectionsTests`).
    let model = orderSource("visualizer/visualizer/ClaudeVisualizer/Models/DisplaySettings.swift")
    orderExpect(model.contains("defaults.set(providers.rawValue, forKey: ProviderOrder.defaultsKey)"),
                "the section order keeps the one provider-order key in step")

    // Popover: Claude, Codex and the GLM/Kimi block in the order.
    let popover = orderSource(views + "SessionListView.swift")
    orderExpect(popover.contains("let visible = providerOrder.items.filter")
                && popover.contains("case .otherPlans:\n                    connectorLimitsSection"),
                "the popover's blocks follow the order")

    // Dashboard: the sections, the limits block and its summary.
    let detail = orderSource(views + "DetailWindowView.swift")
    orderExpect(detail.contains("private var providerOrder: ProviderOrder { prefs.sectionOrder.providerOrder }"),
                "the dashboard's provider order is the section order's providers")
    // The account header now receives its peer reading. Keep the provider
    // order/visibility/call contract exact, but do not freeze indentation.
    let orderedClaudeLimits = """
    ForEach(providerOrder.items) { item in
        switch item {
        case .claude:
            if showClaude {
                limitGroupLabel("Claude", peerRateLimits: scanner.sharedClaudePeerRateLimits)
    """
    orderExpect(detail.filter { !$0.isWhitespace }.contains(orderedClaudeLimits.filter { !$0.isWhitespace }),
                "the limits block follows the order")
    orderExpect(detail.contains("for item in providerOrder.items {"), "the collapsed limits summary follows the order")
    // Owner: not in the main window ("that could be a little flaky").
    orderExpect(!detail.contains(".draggable(") && !detail.contains(".dropDestination("),
                "no dragging providers in the main window")
    orderExpect(!popover.contains(".draggable(") && !popover.contains(".dropDestination("),
                "no dragging providers in the popover")

    // Settings (#209): each provider's limit bars are on its own page.
    let settings = orderSource(views + "ProviderSettingsView.swift")
    orderExpect(settings.contains("\\.showClaudeFiveHourRow") && settings.contains("\\.showCodexWeeklyRow"),
                "Settings › Providers › each provider holds its own limit bars")

    // Analytics and the web state.
    let analytics = orderSource(views + "UsageAnalyticsView.swift")
    orderExpect(analytics.contains("providerOrder.orderedUsageSeries(series, key: \\.label)")
                && analytics.contains("order.orderedUsageSeries(stack.segments, key: \\.label)"),
                "desktop analytics stacks and legend follow the order")
    let exporter = orderSource("visualizer/visualizer/ClaudeVisualizer/Services/ExternalStateExporter.swift")
    orderExpect(exporter.contains("providerOrder: ProviderOrder.stored().exportKeys"),
                "state.json carries the saved order for the web dashboard")
    let page = orderSource("dashboard/index.html")
    orderExpect(page.contains("function savedProviderOrder(") && page.contains("function quotaProviders()")
                && page.contains("function historyOrderedSeries("),
                "the web dashboard reads the order from the state it already gets")
}
