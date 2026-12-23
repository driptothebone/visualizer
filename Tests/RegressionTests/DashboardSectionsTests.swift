import Foundation
import ClaudeVisualizerCore

// #72 (owner, 2026-10-02): ONE list in Settings › Appearance where every section
// of the dashboard — Overview, Claude, Codex, Other plans, Hermes, OpenCode,
// Blob World, Analytics, Usage reports — can be dragged into place and set to
// Show / Auto / Hide. It replaces the Tools list (Show / Auto / Hide, fixed
// order) and the Provider order list (reorderable, no hide), and carries both
// over without losing the owner's choices.

private func sectionsExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fputs("FAIL: dashboard sections \(message)\n", stderr); exit(1) }
}

private func sectionsSource(_ path: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? sourceText(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
}

func runDashboardSectionsTests() {
    testSectionOrderDefaultIsTodaysWindowAndDecodesTolerantly()
    testSectionOrderMigratesTheOldProviderOrder()
    testSectionOrderMovesAndKeepsTheProviderOrderInStep()
    testSectionVisibilityShowAutoHide()
    testLayoutBlocksFollowTheOrderInBothLayouts()
    testSettingsHasOneSectionsListAndTheWindowReadsIt()
    print("Dashboard sections checks passed")
}

private func testSectionOrderDefaultIsTodaysWindowAndDecodesTolerantly() {
    let standard = DashboardSectionOrder.standard
    sectionsExpect(standard.items == [.overview, .claude, .codex, .otherPlans, .hermes, .opencode,
                                      .antigravity, .blobWorld, .analytics, .usageReports],
                   "the default is the window as it was: Overview on top, Usage reports last, Antigravity (#11) after OpenCode")
    sectionsExpect(standard.isDefault && standard.providerOrder == .standard,
                   "the default's providers are the default provider order")
    sectionsExpect(DashboardSectionOrder(rawValue: standard.rawValue) == standard, "round trip")
    sectionsExpect(DashboardSectionOrder(rawValue: "") == standard, "empty → default")
    sectionsExpect(DashboardSectionOrder(rawValue: "bogus, analytics,analytics") == standard,
                   "junk, spaces and repeats are tolerated")
    sectionsExpect(DashboardSectionOrder(rawValue: "analytics,overview")?.items.prefix(2) == [.analytics, .overview],
                   "a saved order is kept")
    sectionsExpect(DashboardSectionOrder(rawValue: "usageReports,overview")?.items
                   == [.usageReports, .overview, .claude, .codex, .otherPlans, .hermes, .opencode, .antigravity, .blobWorld, .analytics],
                   "a missing section comes back after its default neighbour")
    for section in DashboardSection.allCases {
        sectionsExpect(!section.title.isEmpty && section.detail.contains("Auto"),
                       "\(section.title) says what Auto does")
        if !section.autoFollowsActivity {
            sectionsExpect(section.detail.contains("Auto is the same as Show"),
                           "\(section.title) has no idle state and says Auto is Show")
        }
    }
    sectionsExpect(DashboardSection.allCases.filter { !$0.autoFollowsActivity } == [.overview, .analytics, .usageReports],
                   "only Overview, Analytics and Usage reports have no idle state")
}

private func testSectionOrderMigratesTheOldProviderOrder() {
    // No section order saved yet: the old provider order carries over, with
    // Overview on top and Blob World, Analytics, Usage reports after it.
    let custom = ProviderOrder(rawValue: "codex,opencode,claude,otherPlans,hermes")!
    let migrated = DashboardSectionOrder.resolved(stored: nil, legacyProviderOrder: custom)
    sectionsExpect(migrated.items == [.overview, .codex, .opencode, .antigravity, .claude, .otherPlans, .hermes,
                                      .blobWorld, .analytics, .usageReports],
                   "the old provider order is kept exactly, inside today's window")
    sectionsExpect(migrated.providerOrder == custom, "the popover's order does not move on upgrade")
    sectionsExpect(DashboardSectionOrder.resolved(stored: nil, legacyProviderOrder: .standard) == .standard,
                   "no old order → the default")
    // A saved section order wins over the old provider order.
    let saved = DashboardSectionOrder.standard.moving(.usageReports, to: .overview)
    sectionsExpect(DashboardSectionOrder.resolved(stored: saved.rawValue, legacyProviderOrder: custom) == saved,
                   "a saved section order is read back as is")

    // The settings file: the old Tools modes keep their keys, every new key is
    // additive and Auto when absent, and a missing order is migrated.
    let model = sectionsSource("visualizer/visualizer/ClaudeVisualizer/Models/DisplaySettings.swift")
    for key in ["sectionOrder", "overviewVisibility", "otherPlansVisibility", "blobWorldVisibility",
                "analyticsVisibility", "usageReportsVisibility"] {
        sectionsExpect(model.contains("case \(key)\n"), "display-settings.json has the \(key) key")
    }
    for key in ["overviewVisibility", "otherPlansVisibility", "blobWorldVisibility", "analyticsVisibility", "usageReportsVisibility"] {
        sectionsExpect(model.contains("ActivitySourceVisibilityMode.self, forKey: .\(key)) ?? .auto"),
                       "\(key) decodes to Auto when absent (today's behaviour)")
    }
    for key in ["claudeProviderVisibility", "codexProviderVisibility", "hermesProviderVisibility", "openCodeProviderVisibility"] {
        sectionsExpect(model.contains("case \(key)\n"), "the old Tools choice \(key) keeps its key")
    }
    // #5 design check 3: one new optional key, Auto when absent or unreadable,
    // and an unreadable value never costs the rest of the file.
    sectionsExpect(model.contains("case antigravityProviderVisibility\n")
                   && model.contains("antigravityProviderVisibility = (try? container.decodeIfPresent(\n                ActivitySourceVisibilityMode.self, forKey: .antigravityProviderVisibility)) ?? .auto"),
                   "the Antigravity section's mode is an optional key that reads as Auto")
    sectionsExpect(model.contains("sectionOrder = DashboardSectionOrder.resolved(\n            stored: stored.sectionOrder,\n            legacyProviderOrder: ProviderOrder.stored()\n        )"),
                   "a file without a section order takes the old provider order")
    sectionsExpect(model.contains("sectionOrder: nil,\n            codexCapacityConnectorEnabled: false,"),
                   "no settings file yet still migrates the old provider order")
}

private func testSectionOrderMovesAndKeepsTheProviderOrderInStep() {
    var order = DashboardSectionOrder.standard
    sectionsExpect(!order.canMove(.overview, by: -1) && !order.canMove(.usageReports, by: 1),
                   "the top row has no ↑ and the bottom row no ↓")
    order.move(.overview, by: 1)
    sectionsExpect(order.items.prefix(2) == [.claude, .overview], "↓ swaps with the row below")
    let dragged = DashboardSectionOrder.standard.moving(.analytics, to: .overview)
    sectionsExpect(dragged.items.prefix(2) == [.analytics, .overview], "drag up lands above the target")
    let down = DashboardSectionOrder.standard.moving(.claude, to: .hermes)
    sectionsExpect(down.items.prefix(5) == [.overview, .codex, .otherPlans, .hermes, .claude],
                   "drag down lands under the target")
    sectionsExpect(DashboardSectionOrder.standard.moving(.codex, to: .claude)
                   == DashboardSectionOrder.standard.moving(.codex, by: -1), "drag and ↑ agree")
    // Moving a provider moves it in the provider order every other surface
    // reads; moving a non-provider section leaves that order alone.
    sectionsExpect(down.providerOrder.items == [.codex, .otherPlans, .hermes, .claude, .opencode, .antigravity],
                   "the provider order follows the section order")
    sectionsExpect(dragged.providerOrder == .standard, "moving Analytics does not touch the provider order")
    let model = sectionsSource("visualizer/visualizer/ClaudeVisualizer/Models/DisplaySettings.swift")
    sectionsExpect(model.contains("persist()\n            syncProviderOrder()")
                   && model.contains("defaults.set(providers.rawValue, forKey: ProviderOrder.defaultsKey)"),
                   "a saved section order writes its providers to the one provider-order key")
}

private func testSectionVisibilityShowAutoHide() {
    sectionsExpect(DashboardSectionVisibilityRules.isVisible(.show, hasContent: false), "Show always shows")
    sectionsExpect(!DashboardSectionVisibilityRules.isVisible(.hide, hasContent: true), "Hide always hides")
    sectionsExpect(DashboardSectionVisibilityRules.isVisible(.auto, hasContent: true)
                   && !DashboardSectionVisibilityRules.isVisible(.auto, hasContent: false),
                   "Auto follows content")
    sectionsExpect(DashboardSectionVisibilityRules.overviewSummary(tasks: 0, agents: 0, alerts: 0) == "Nothing running",
                   "an idle overview says so")
    sectionsExpect(DashboardSectionVisibilityRules.overviewSummary(tasks: 2, agents: 1, alerts: 0)
                   == "2 tasks \u{00B7} 1 agent \u{00B7} 0 alerts", "the collapsed overview still counts")

    let detail = sectionsSource("visualizer/visualizer/ClaudeVisualizer/Views/DetailWindowView.swift")
    let rule = detail.components(separatedBy: "private func isSectionVisible(").dropFirst().first?
        .components(separatedBy: "private func dashboardBlock(").first ?? ""
    sectionsExpect(rule.contains("case .claude: return shouldShowClaudeProvider")
                   && rule.contains("case .hermes: return shouldShowHermesProvider"),
                   "the tools keep their evidence rules")
    // #11: another machine's Antigravity rows get their own section in both
    // layouts, kept by its own Show / Auto / Hide (Auto: while a row is listed).
    // Live rows only, by the same call as every other tool (#206).
    sectionsExpect(rule.contains("case .antigravity: return shouldShowAntigravityProvider")
                   && detail.contains("mode: prefs.antigravityProviderVisibility,\n            evidence: ActivitySourceEvidence(hasLiveActivity: !peerAntigravitySessions.isEmpty)")
                   && detail.contains("if limitsOnTop { antigravityToolGroup } else { antigravitySection.hudBrackets() }")
                   && detail.contains("peers.liveSessions(provider: .antigravity)"),
                   "the Antigravity section lists every machine's Antigravity rows in both layouts")
    sectionsExpect(rule.contains("isVisible(mode, hasContent: showsConnectorLimits)"),
                   "Other plans: Auto follows a reading or balance, as before")
    sectionsExpect(rule.contains("isVisible(mode, hasContent: services.blobWorldEnabled)"),
                   "Blob World: Auto follows its on/off switch, as before")
    sectionsExpect(rule.contains("case .overview, .analytics, .usageReports:\n            return DashboardSectionVisibilityRules.isVisible(mode, hasContent: true)"),
                   "Overview, Analytics and Usage reports: Auto is Show")
    sectionsExpect(detail.contains("emptyProviderState(Self.noOtherPlansText)")
                   && detail.contains("\"Turn it on in Settings › Connections.\""),
                   "a section shown with nothing in it says why")

    let popover = sectionsSource("visualizer/visualizer/ClaudeVisualizer/Views/SessionListView.swift")
    sectionsExpect(popover.contains("case .otherPlans: return prefs.otherPlansVisibility != .hide && (showsGLMCapacityRow || showsKimiCapacityRow)"),
                   "hiding Other plans hides it in the popover too, like Claude and Codex")
}

private func testLayoutBlocksFollowTheOrderInBothLayouts() {
    let all = DashboardSection.allCases
    sectionsExpect(DashboardSectionOrder.blocks(for: all, limitsOnTop: false) == all.map(DashboardBlock.section),
                   "by provider: one block per section, in order")
    sectionsExpect(DashboardSectionOrder.blocks(for: all, limitsOnTop: true)
                   == [.section(.overview), .limits, .section(.claude), .section(.codex), .section(.hermes),
                       .section(.opencode), .section(.antigravity), .section(.blobWorld), .section(.analytics),
                       .section(.usageReports)],
                   "limits on top: the limits block where the providers start, Other plans inside it")
    let analyticsFirst: [DashboardSection] = [.analytics, .hermes, .overview, .codex]
    sectionsExpect(DashboardSectionOrder.blocks(for: analyticsFirst, limitsOnTop: true)
                   == [.section(.analytics), .limits, .section(.hermes), .section(.overview), .section(.codex)],
                   "limits on top keeps every other section where the owner put it")
    sectionsExpect(DashboardSectionOrder.blocks(for: [.overview, .hermes], limitsOnTop: true)
                   == [.section(.overview), .section(.hermes)],
                   "no account visible → no limits block")
    sectionsExpect(DashboardSectionOrder.blocks(for: [.otherPlans], limitsOnTop: true) == [.limits],
                   "Other plans alone is the limits block")
    sectionsExpect(DashboardBlock.section(.claude).isToolGroup && !DashboardBlock.section(.otherPlans).isToolGroup
                   && !DashboardBlock.limits.isToolGroup, "only tools are tool groups")
}

private func testSettingsHasOneSectionsListAndTheWindowReadsIt() {
    let views = "visualizer/visualizer/ClaudeVisualizer/Views/"
    let settings = sectionsSource(views + "DisplaySettingsView.swift")
    for needle in ["title: \"Sections\"", "ForEach(prefs.sectionOrder.items) { section in",
                   ".draggable(section.rawValue)", ".dropDestination(for: String.self)",
                   "symbol: \"chevron.up\"", "symbol: \"chevron.down\"",
                   ".disabled(!prefs.sectionOrder.canMove(section, by: offset))",
                   "ThemedMenuPicker(section.title, selection: Binding(", "prefs.setVisibility($0, for: section)",
                   "openMenu: $openMenu)", ".help(section.detail)", "Button(\"Reset to default\")",
                   "prefs.sectionOrder = .standard", ".disabled(sectionsAreDefault)",
                   "SettingsRowIcon(name: \"line.3.horizontal\")", "SettingsGroup("] {
        sectionsExpect(settings.contains(needle), "Settings › Appearance has \(needle)")
    }
    sectionsExpect(!settings.contains("title: \"Provider order\"") && !settings.contains("SettingsGroup(title: \"Tools\""),
                   "the two old lists are gone")
    sectionsExpect(!settings.contains(".pickerStyle(.segmented)"), "menus, not segmented controls")
    // Owner 2026-10-06: Show and Hide could not be picked. A `.contentShape` on
    // the row clips hit-testing to the row, so the open menu's lower choices
    // (drawn over the next row) went to that row. The hit area sits behind.
    let row = settings.components(separatedBy: "private func sectionRow(").dropFirst().first?
        .components(separatedBy: "private func orderArrow(").first ?? ""
    sectionsExpect(row.contains(".background { Color.clear.contentShape(Rectangle()) }")
                   && !row.contains("\n        .contentShape(Rectangle())"),
                   "a section row never clips its open Show / Auto / Hide menu")
    // #209: a name that does not fit beside the controls gets its own line,
    // and names and choices are shown in the system language. Read raw:
    // `sectionsSource` drops the localization wrapper this checks for.
    sectionsExpect(row.contains("ViewThatFits(in: .horizontal)"), "a long section name is never cut by its controls")
    let raw = (try? String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent(views + "DisplaySettingsView.swift"), encoding: .utf8)) ?? ""
    for needle in ["let name = VisualizerLocalization.text(section.title)",
                   "ThemedMenuPicker(VisualizerLocalization.text(section.title), selection: Binding(",
                   ".map { ($0, VisualizerLocalization.text($0.displayName)) }",
                   "openMenu == VisualizerLocalization.text(section.title)"] {
        sectionsExpect(raw.contains(needle), "section names and choices are localized: \(needle)")
    }

    // The window: every section in the saved order, the overview included.
    let detail = sectionsSource(views + "DetailWindowView.swift")
    sectionsExpect(detail.contains("for: prefs.sectionOrder.items.filter(isSectionVisible),")
                   && detail.contains("ForEach(Array(blocks.enumerated()), id: \\.element.id) { index, block in"),
                   "the window draws the visible sections in the saved order")
    sectionsExpect(!detail.contains("@AppStorage(ProviderOrder.defaultsKey)"),
                   "the window reads the section order, not a second provider list")
    let overview = detail.components(separatedBy: "private var overviewSection: some View {").dropFirst().first?
        .components(separatedBy: "// MARK: Limits-first layout").first ?? ""
    sectionsExpect(overview.contains("title: \"Overview\"") && overview.contains("isExpanded: $showOverviewSection"),
                   "the overview header controls the section's disclosure")
    // #180 selects the panel independently of the compact task/agent chips;
    // both still belong to the expanded section and share its activity plan.
    let expandedContent = """
                if showOverviewSection {
                    if layout.showsCompactChips {
                        compactOverviewRow(activity: activity, showsAlertChip: layout.showsCompactAlertChip)
                    }
                    if layout.showsCompactRecentEvents {
                        compactRecentEventsRow
                    }
                    if layout.showsLargePanel {
                        DashboardOverviewView(scanner: scanner, activity: activity)
                    }
                }
    """
    sectionsExpect(overview.contains("let layout = DashboardOverviewRules.layout(style: overviewStyle, isCompactMode: isCompactMode)")
                   && overview.contains(expandedContent),
                   "the expanded overview draws the compact activity chips and full panel under their layout conditions, and collapsing hides both")
    sectionsExpect(detail.contains("@State private var showOverviewSection = true"), "the overview opens by default")
    sectionsExpect(detail.components(separatedBy: "DashboardOverviewView(scanner: scanner, activity: activity)").count - 1 == 1,
                   "the overview is drawn in one place")
}
