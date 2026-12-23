import Foundation
import ClaudeVisualizerCore
import VisualizerTestSupport

// #180 (owner, 2026-11-15): Settings › Appearance › Dashboard › Overview.
// Follow dashboard mode (default, today's behaviour) or Always large (the
// large overview panel in compact mode too). Only the overview block reads
// it; session rows, limit rows and the header keep following the density
// toggle, which never changes this setting. The web dashboard is unchanged.

private func overviewExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fputs("FAIL: dashboard overview setting: \(message)\n", stderr); exit(1) }
}

private let overviewRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func overviewSource(_ path: String) -> String {
    (try? sourceText(contentsOf: overviewRoot.appendingPathComponent(path), encoding: .utf8)) ?? ""
}

/// The text between two markers of `text` ("" when either is missing).
private func overviewSlice(_ text: String, from start: String, to end: String) -> String {
    guard let lower = text.range(of: start) else { return "" }
    guard let upper = text.range(of: end, range: lower.upperBound..<text.endIndex) else { return "" }
    return String(text[lower.lowerBound..<upper.lowerBound])
}

private let overviewApp = "visualizer/visualizer/ClaudeVisualizer/"
private let overviewCompactKey = "dashboardCompactMode"

func runDashboardOverviewStyleTests() {
    testOverviewDefaultKeepsTodaysLayoutInBothDensities()
    testOverviewAlwaysLargeShowsThePanelInCompactMode()
    testOverviewDensityToggleNeverChangesTheSetting()
    testOverviewSettingSurvivesRelaunch()
    testOverviewSettingsRowCatalogueAndStrings()
    print("Dashboard overview setting checks passed")
}

private func testOverviewDefaultKeepsTodaysLayoutInBothDensities() {
    overviewExpect(DashboardOverviewStyle.defaultStyle == .followDensity, "the default is Follow dashboard mode")
    overviewExpect(DashboardOverviewStyle.allCases == [.followDensity, .alwaysLarge], "two choices, Follow first")
    for stored in [nil, "", "large", "Follow", "alwayslarge", "compact"] as [String?] {
        overviewExpect(DashboardOverviewStyle(storedValue: stored) == .followDensity,
                       "nothing stored, or an unknown value \(stored.debugDescription), reads as Follow dashboard mode")
    }
    // Today: compact draws the one-line strip, detailed the large panel.
    overviewExpect(DashboardOverviewRules.presentation(style: .followDensity, isCompactMode: true) == .compactStrip,
                   "Follow + compact draws the one-line strip, as before")
    overviewExpect(DashboardOverviewRules.presentation(style: .followDensity, isCompactMode: false) == .largePanel,
                   "Follow + detailed draws the large panel, as before")
    overviewExpect(DashboardOverviewRules.showsCompactAlertChip(style: .followDensity, isCompactMode: true)
                   && !DashboardOverviewRules.showsCompactAlertChip(style: .followDensity, isCompactMode: false),
                   "the compact alert/risk chip shows exactly where it did before")
    // The pieces drawn in each default layout, exactly as before the setting:
    // compact = task/agent chips + alert chip + compact events, no panel;
    // detailed = the panel only.
    overviewExpect(DashboardOverviewRules.layout(style: .followDensity, isCompactMode: true)
                   == DashboardOverviewLayout(showsCompactChips: true, showsCompactAlertChip: true,
                                              showsCompactRecentEvents: true, showsLargePanel: false),
                   "Follow + compact: chips, alert chip, compact events, no panel (unchanged)")
    overviewExpect(DashboardOverviewRules.layout(style: .followDensity, isCompactMode: false)
                   == DashboardOverviewLayout(showsCompactChips: false, showsCompactAlertChip: false,
                                              showsCompactRecentEvents: false, showsLargePanel: true),
                   "Follow + detailed: the panel only (unchanged)")

    // The window draws the same pieces as before, in the same places, each
    // chosen from the layout, and no theme branch (Standard stays
    // pixel-identical in the default setting).
    let detail = overviewSource(overviewApp + "Views/DetailWindowView.swift")
    let overview = overviewSlice(detail, from: "private var overviewSection: some View {", to: "// MARK: Limits-first layout")
    let indent = String(repeating: " ", count: 16)
    let branch = [
        "            if showOverviewSection {",
        indent + "if layout.showsCompactChips {",
        indent + "    compactOverviewRow(activity: activity, showsAlertChip: layout.showsCompactAlertChip)",
        indent + "}",
        indent + "if layout.showsCompactRecentEvents {",
        indent + "    compactRecentEventsRow",
        indent + "}",
        indent + "if layout.showsLargePanel {",
        indent + "    DashboardOverviewView(scanner: scanner, activity: activity)",
        indent + "}",
        "            }",
    ].joined(separator: "\n")
    overviewExpect(overview.contains(branch),
                   "the overview block draws the chips, compact events and panel from the layout, inside the open section")
    overviewExpect(overview.contains("let layout = DashboardOverviewRules.layout(style: overviewStyle, isCompactMode: isCompactMode)"),
                   "the layout is computed from the setting and the density")
    overviewExpect(!overview.contains("if isCompactMode") && !overview.contains("visualTheme") && !overview.contains("isRetro"),
                   "the overview block reads the rule only, never the density or the theme directly")
    overviewExpect(detail.components(separatedBy: "compactOverviewRow(activity: activity").count - 1 == 1
                   && detail.components(separatedBy: "compactRecentEventsRow\n").count - 1 == 1
                   && detail.components(separatedBy: "DashboardOverviewView(scanner: scanner, activity: activity)").count - 1 == 1,
                   "the chips, compact events and the panel are each drawn in one place")
    overviewExpect(detail.components(separatedBy: "overviewStyle").count - 1 == 2,
                   "only the overview block reads the setting (its declaration and the one branch)")
}

private func testOverviewAlwaysLargeShowsThePanelInCompactMode() {
    overviewExpect(DashboardOverviewRules.presentation(style: .alwaysLarge, isCompactMode: true) == .largePanel,
                   "Always large + compact draws the large panel")
    overviewExpect(DashboardOverviewRules.presentation(style: .alwaysLarge, isCompactMode: false) == .largePanel,
                   "Always large + detailed draws the large panel")
    overviewExpect(!DashboardOverviewRules.showsCompactAlertChip(style: .alwaysLarge, isCompactMode: true)
                   && !DashboardOverviewRules.showsCompactAlertChip(style: .alwaysLarge, isCompactMode: false),
                   "with the panel the compact alert/risk chip is hidden; the panel's own Alerts list stays")
    // Compact + Always large: the task/agent chips and popovers stay (they
    // follow dashboardCompactMode), the panel is drawn, and only the alert
    // chip (and the compact events the panel repeats) is gone.
    let compactLarge = DashboardOverviewRules.layout(style: .alwaysLarge, isCompactMode: true)
    overviewExpect(compactLarge.showsCompactChips, "compact + Always large keeps the task/agent chips and popovers")
    overviewExpect(compactLarge.showsLargePanel, "compact + Always large draws the large panel (with its Alerts)")
    overviewExpect(!compactLarge.showsCompactAlertChip, "compact + Always large hides the duplicate compact alert chip")
    overviewExpect(!compactLarge.showsCompactRecentEvents, "compact + Always large does not repeat Recent events beside the panel")
    // Detailed + Always large is today's detailed layout: the panel alone.
    overviewExpect(DashboardOverviewRules.layout(style: .alwaysLarge, isCompactMode: false)
                   == DashboardOverviewRules.layout(style: .followDensity, isCompactMode: false),
                   "detailed + Always large equals detailed + Follow")
    // The task/agent chips follow the density alone, whatever the style.
    for style in DashboardOverviewStyle.allCases {
        for compact in [true, false] {
            overviewExpect(DashboardOverviewRules.layout(style: style, isCompactMode: compact).showsCompactChips == compact,
                           "task/agent chips follow dashboardCompactMode only (\(style.rawValue), compact \(compact))")
        }
    }
    let detail = overviewSource(overviewApp + "Views/DetailWindowView.swift")
    let strip = overviewSlice(detail, from: "private func compactOverviewRow(activity: DashboardOverviewActivity, showsAlertChip: Bool) -> some View {",
                              to: "private func overviewOverflow(")
    // The task and agent chips are drawn unconditionally in the row; the
    // alert chip alone sits behind `showsAlertChip`.
    let beforeAlert = overviewSlice(strip, from: "compactDetailChip(", to: "if showsAlertChip {")
    overviewExpect(beforeAlert.contains("isPresented: $showCompactTasks") && beforeAlert.contains("isPresented: $showCompactAgents"),
                   "the task and agent chips and popovers are not gated by the Overview setting")
    let alertChip = overviewSlice(strip, from: "if showsAlertChip {", to: "// The header's density button")
    overviewExpect(alertChip.contains("isPresented: $showCompactAlerts") && alertChip.contains("icon: \"exclamationmark.triangle.fill\""),
                   "the alert/risk chip alone is behind showsAlertChip")
    overviewExpect(detail.components(separatedBy: "$showCompactAlerts").count - 1 == 1
                   && detail.components(separatedBy: "$showCompactTasks").count - 1 == 1
                   && detail.components(separatedBy: "$showCompactAgents").count - 1 == 1,
                   "each chip is drawn in one place")
    let panel = overviewSource(overviewApp + "Views/DashboardOverviewView.swift")
    overviewExpect(panel.contains("dashboardAlerts(for: scanner") && !panel.contains("overviewStyle")
                   && !panel.contains("dashboardCompactMode"),
                   "the panel keeps its own Alerts list and draws the same in both densities")
    // Everything else still follows the density toggle.
    for needle in ["private func providerSessionRows(_ sessions: [ClaudeSession], remote: [PeerSession]) -> some View {\n        if isCompactMode {",
                   "private func hermesSessionRows(_ roster: HermesRoster) -> some View {\n        if isCompactMode {",
                   "if !isCompactMode {\n            weeklyDisclosureHeader($showClaudeWeeklyStats"] {
        overviewExpect(detail.contains(needle), "session rows and weekly rows still follow the density: \(needle.prefix(60))")
    }
}

private func testOverviewDensityToggleNeverChangesTheSetting() {
    overviewExpect(DashboardOverviewStyle.defaultsKey == "dashboardOverviewStyle"
                   && DashboardOverviewStyle.defaultsKey != overviewCompactKey,
                   "the setting has its own key beside dashboardCompactMode")
    for style in DashboardOverviewStyle.allCases {
        IsolatedDefaults.with("overview-density") { defaults in
            defaults.set(style.rawValue, forKey: DashboardOverviewStyle.defaultsKey)
            for flip in 0..<6 {
                // The header's density button: `isCompactMode.toggle()`.
                defaults.set(!defaults.bool(forKey: overviewCompactKey), forKey: overviewCompactKey)
                overviewExpect(DashboardOverviewStyle.load(from: defaults) == style,
                               "flip \(flip + 1) of the density leaves \(style.rawValue) in place")
                overviewExpect(defaults.bool(forKey: overviewCompactKey) == (flip % 2 == 0), "the density itself flips")
            }
            // And the other way round: choosing a style never moves the density.
            defaults.set(true, forKey: overviewCompactKey)
            for next in DashboardOverviewStyle.allCases {
                defaults.set(next.rawValue, forKey: DashboardOverviewStyle.defaultsKey)
                overviewExpect(defaults.bool(forKey: overviewCompactKey), "choosing \(next.rawValue) keeps compact mode")
            }
        }
    }
    // The only writers of the density never touch the overview key.
    let detail = overviewSource(overviewApp + "Views/DetailWindowView.swift")
    overviewExpect(detail.contains("withAnimation(.snappy(duration: 0.15)) { isCompactMode.toggle() }"),
                   "the header's density button toggles the density only")
    overviewExpect(!detail.contains("overviewStyle =") && !detail.contains("$overviewStyle"),
                   "the dashboard never writes the overview setting")
    let settings = overviewSource(overviewApp + "Services/AppControlSettings.swift")
    overviewExpect(settings.contains("case \"display.compact\": defaults.set(on, forKey: Self.compactModeKey)\n")
                   && settings.contains("case \"display.overview\": defaults.set(text, forKey: DashboardOverviewStyle.defaultsKey)\n"),
                   "settings set display.compact and display.overview each write their own key")
}

private func testOverviewSettingSurvivesRelaunch() {
    overviewExpect(DashboardOverviewStyle.followDensity.rawValue == "follow" && DashboardOverviewStyle.alwaysLarge.rawValue == "alwaysLarge",
                   "the stored values are stable (changing them would reset everyone's choice)")
    IsolatedDefaults.with("overview-relaunch") { defaults in
        overviewExpect(DashboardOverviewStyle.load(from: defaults) == .followDensity, "a fresh install reads Follow dashboard mode")
        // `@AppStorage` stores a String raw value under the key.
        defaults.set(DashboardOverviewStyle.alwaysLarge.rawValue, forKey: DashboardOverviewStyle.defaultsKey)
        defaults.set(true, forKey: overviewCompactKey)
        defaults.synchronize()
        // The next launch reads the saved domain afresh.
        let relaunched = DashboardOverviewStyle.load(from: defaults)
        overviewExpect(relaunched == .alwaysLarge, "Always large is still chosen after a relaunch")
        overviewExpect(DashboardOverviewRules.presentation(style: relaunched, isCompactMode: defaults.bool(forKey: overviewCompactKey)) == .largePanel,
                       "and the relaunched compact dashboard draws the large panel")
        defaults.set(DashboardOverviewStyle.followDensity.rawValue, forKey: DashboardOverviewStyle.defaultsKey)
        overviewExpect(DashboardOverviewStyle.load(from: defaults) == .followDensity, "switching back is saved too")
    }
    // Both views and the agent reader use the same key and fallback.
    let declaration = "@AppStorage(DashboardOverviewStyle.defaultsKey) private var overviewStyle: DashboardOverviewStyle = .defaultStyle"
    overviewExpect(overviewSource(overviewApp + "Views/DetailWindowView.swift").contains(declaration)
                   && overviewSource(overviewApp + "Views/DisplaySettingsView.swift").contains(declaration),
                   "the dashboard and Settings read the same persisted key with the same default")
    overviewExpect(overviewSource(overviewApp + "Services/AppControlSettings.swift")
                   .contains("case \"display.overview\": return .string(DashboardOverviewStyle.load(from: defaults).rawValue)"),
                   "settings get display.overview reads the saved choice")
}

private func testOverviewSettingsRowCatalogueAndStrings() {
    // Settings › Appearance › Dashboard, right under Layout.
    let display = overviewSource(overviewApp + "Views/DisplaySettingsView.swift")
    let group = overviewSlice(display, from: "SettingsGroup(title: \"Dashboard\")", to: ".zIndex(2)")
    let layout = group.range(of: "SettingsControlRow(title: \"Layout\"")
    let row = group.range(of: "SettingsControlRow(title: \"Overview\")")
    overviewExpect(layout != nil && row != nil && layout!.lowerBound < row!.lowerBound,
                   "the Overview row sits in the Dashboard group, under Layout")
    // #209: the choice's explanation is its tooltip, so the label keeps its width.
    overviewExpect(group.contains(".help(overviewStyle.detail)"), "the Overview row explains the choice on hover")
    overviewExpect(group.contains("ThemedMenuPicker(\"Dashboard overview\", selection: $overviewStyle,")
                   && group.contains("options: DashboardOverviewStyle.allCases.map { ($0, $0.title) },")
                   && group.contains(".accessibilityValue(overviewStyle.title)"),
                   "a themed menu with both choices, like Layout")
    let models = overviewSource(overviewApp + "Models/DisplaySettings.swift")
    for label in ["case .followDensity: return \"Follow dashboard mode\"", "case .alwaysLarge: return \"Always large\""] {
        overviewExpect(models.contains(label), "Settings label: \(label)")
    }

    // The agent catalogue lists it with the stored values.
    guard let spec = SettingsCatalog.spec("display.overview") else { overviewExpect(false, "display.overview is in the catalogue"); return }
    overviewExpect(spec.page == "display" && spec.kind == .enumeration(DashboardOverviewStyle.allCases.map(\.rawValue))
                   && spec.defaultValue == .string(DashboardOverviewStyle.defaultStyle.rawValue),
                   "display.overview: follow / alwaysLarge, default follow")
    overviewExpect(SettingsCatalog.parse("alwayslarge", for: spec) == .success(.string("alwaysLarge"))
                   && SettingsCatalog.parse("FOLLOW", for: spec) == .success(.string("follow")),
                   "the CLI accepts either value in any case")
    if case .success = SettingsCatalog.parse("large", for: spec) { overviewExpect(false, "an unknown value is refused") }
    overviewExpect(overviewSource("docs/CLI.md").contains("| `display.overview` | follow / alwaysLarge | follow |"),
                   "docs/CLI.md documents display.overview")

    // English and French, in the Core table the app reads and its app copy.
    let french = [
        "Overview": "Vue d’ensemble",
        "Dashboard overview": "Vue d’ensemble du tableau de bord",
        "Follow dashboard mode": "Suivre le mode du tableau de bord",
        "Always large": "Toujours en grand",
        "Compact mode shows the one-line overview; detailed mode shows the full panel.":
            "Le mode compact affiche la vue d’ensemble sur une ligne ; le mode détaillé, le panneau complet.",
        "The full overview panel in compact and detailed mode. Session rows still follow the mode.":
            "Le panneau complet de la vue d’ensemble, en mode compact comme détaillé. Les lignes de session suivent toujours le mode.",
    ]
    for table in ["Sources/ClaudeVisualizerCore/Localizations/", overviewApp + "Localizations/"] {
        let en = overviewSource(table + "en.lproj/Localizable.strings")
        let fr = overviewSource(table + "fr.lproj/Localizable.strings")
        for (key, translation) in french {
            overviewExpect(en.contains("\"\(key)\" = \"\(key)\";"), "\(table) English: \(key)")
            overviewExpect(fr.contains("\"\(key)\" = \"\(translation)\";"), "\(table) French: \(key)")
        }
    }

    // Desktop only: the web dashboard and the exported state never read it.
    for path in ["dashboard/index.html", "dashboard/server.py"] {
        let text = overviewSource(path)
        overviewExpect(!text.isEmpty && !text.contains("dashboardOverviewStyle") && !text.contains("display.overview"),
                       "\(path) is unchanged by the desktop Overview setting")
    }
}
