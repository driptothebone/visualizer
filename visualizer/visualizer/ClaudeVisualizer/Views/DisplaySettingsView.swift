import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// Settings › Appearance (#65): grouped rows, label left and control right. The
/// provider accounts (DeepSeek, OpenRouter, Nous, GLM, Kimi) moved to their own
/// Providers page; the limit-bar choices are collapsed per subscription.
struct DisplaySettingsView: View {
    @Bindable private var prefs = DisplayPreferences.shared
    @AppStorage(DashboardLayout.defaultsKey) private var dashboardLayout: DashboardLayout = .byProvider
    @AppStorage(DashboardOverviewStyle.defaultsKey) private var overviewStyle: DashboardOverviewStyle = .defaultStyle
    @AppStorage(MenuBarIconStyle.defaultsKey) private var colourMenuBarIcon = true
    /// Independent Dock and menu-bar visibility; both may be off.
    @Bindable private var presence = AppPresenceSettings.shared
    /// #72: the ONE list of dashboard sections — order and Show / Auto / Hide
    /// for each. Set here only — never by dragging in the main window, which
    /// the owner called "a little flaky" (Round 2).
    @State private var dropTarget: DashboardSection?
    /// The one open Retro menu on this page (Layout or a section's Show /
    /// Auto / Hide); its row is raised so the drop-down covers the rows below.
    @State private var openMenu: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // The kit's Appearance group: Theme (Retro CRT by default), Accent
            // colour (Standard only) and the CRT refresh sweep, plus
            // Visualizer's own menu-bar row. Raised above the groups below so
            // an open Retro menu covers them.
            AppearanceSettingsSection {
                // Its own option, shown in BOTH themes (#62): the theme never
                // changes the menu-bar icon, only this switch does.
                SettingsSwitchRow(
                    title: String(localized: "Colour menu-bar icon", bundle: VisualizerLocalization.bundle),
                    detail: String(localized: "On: the purple pixel blob. Off: a one-colour blob that matches the menu bar. Same in both themes.", bundle: VisualizerLocalization.bundle),
                    isOn: $colourMenuBarIcon
                )
                // Independent suite visibility switches (owner 2026-10-07).
                Divider()
                SettingsSwitchRow(title: String(localized: "Show in Dock", bundle: VisualizerLocalization.bundle), isOn: $presence.showInDock)
                Divider()
                SettingsSwitchRow(title: String(localized: "Show in menu bar", bundle: VisualizerLocalization.bundle), isOn: $presence.showInMenuBar)
                Text(AppPresence.visibilityDetail)
                    .themedText(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 8)
            }
            .zIndex(3)

            SettingsGroup(title: String(localized: "Dashboard", bundle: VisualizerLocalization.bundle)) {
                SettingsControlRow(title: String(localized: "Layout", bundle: VisualizerLocalization.bundle), detail: dashboardLayout.detail) {
                    ThemedMenuPicker(String(localized: "Dashboard layout", bundle: VisualizerLocalization.bundle), selection: $dashboardLayout,
                                     options: DashboardLayout.allCases.map { ($0, $0.title) },
                                     openMenu: $openMenu)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(localized: "Dashboard layout", bundle: VisualizerLocalization.bundle))
                .accessibilityValue(dashboardLayout.title)
                // #180: which overview the dashboard draws. Its own key; the
                // dashboard's density button never changes it.
                SettingsRowDivider()
                SettingsControlRow(title: String(localized: "Overview", bundle: VisualizerLocalization.bundle), detail: overviewStyle.detail) {
                    ThemedMenuPicker(String(localized: "Dashboard overview", bundle: VisualizerLocalization.bundle), selection: $overviewStyle,
                                     options: DashboardOverviewStyle.allCases.map { ($0, $0.title) },
                                     openMenu: $openMenu)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(localized: "Dashboard overview", bundle: VisualizerLocalization.bundle))
                .accessibilityValue(overviewStyle.title)
            }
            .zIndex(2)

            sectionsGroup
                .zIndex(1)

            SettingsGroup(
                title: String(localized: "Limit bars", bundle: VisualizerLocalization.bundle),
                note: String(localized: "Which subscription limits the dashboard shows. Hidden bars reappear automatically when you get close to that limit. Other accounts are under Providers.", bundle: VisualizerLocalization.bundle)
            ) {
                let subscriptions = prefs.sectionOrder.items.filter { $0 == .claude || $0 == .codex }
                ForEach(subscriptions) { item in
                    if item != subscriptions.first { SettingsRowDivider() }
                    if item == .claude {
                        SettingsDisclosureRow(
                            title: "Claude",
                            detail: String(localized: "Subscription", bundle: VisualizerLocalization.bundle),
                            summary: shownSummary([prefs.showClaudeFiveHourRow, prefs.showClaudeWeeklyRow, prefs.showClaudeFableRow])
                        ) {
                            toggleRow(String(localized: "5-hour limit", bundle: VisualizerLocalization.bundle), on: $prefs.showClaudeFiveHourRow)
                            toggleRow(String(localized: "Weekly limit", bundle: VisualizerLocalization.bundle), on: $prefs.showClaudeWeeklyRow)
                            toggleRow(String(localized: "Fable 5 weekly limit", bundle: VisualizerLocalization.bundle), on: $prefs.showClaudeFableRow)
                        }
                    } else {
                        SettingsDisclosureRow(
                            title: "Codex",
                            detail: String(localized: "Subscription", bundle: VisualizerLocalization.bundle),
                            summary: shownSummary([prefs.showCodexFiveHourRow, prefs.showCodexWeeklyRow])
                        ) {
                            toggleRow(String(localized: "5-hour limit", bundle: VisualizerLocalization.bundle), on: $prefs.showCodexFiveHourRow)
                            toggleRow(String(localized: "Weekly limit", bundle: VisualizerLocalization.bundle), on: $prefs.showCodexWeeklyRow)
                        }
                    }
                }
            }

            SettingsGroup(title: "Nous Portal") {
                toggleRow(String(localized: "Usage-window limits", bundle: VisualizerLocalization.bundle), on: $prefs.showNousGauges)
            }

            EnergySaverSettingsGroup()

            if !prefs.isDefault {
                HStack {
                    Spacer()
                    Button(String(localized: "Reset to defaults", bundle: VisualizerLocalization.bundle)) { prefs.resetToDefaults() }
                        .settingsActionButton()
                }
            }
        }
    }

    // MARK: - Sections

    /// One row per dashboard section, in the saved order: drag a row onto
    /// another, or use ↑ ↓, and pick Show / Auto / Hide on the right. "Reset
    /// to default" puts back the order and makes every section Auto.
    private var sectionsGroup: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsGroup(
                title: String(localized: "Sections", bundle: VisualizerLocalization.bundle),
                note: String(localized: "The dashboard's sections, top to bottom. Drag a row or use the arrows. Auto shows a section only when it has something to show. The menu bar, analytics and web dashboard follow the same provider order.", bundle: VisualizerLocalization.bundle)
            ) {
                ForEach(prefs.sectionOrder.items) { section in
                    if section != prefs.sectionOrder.items.first { SettingsRowDivider() }
                    sectionRow(section)
                        .zIndex(openMenu == section.title ? 1 : 0)
                }
            }
            HStack {
                Spacer()
                Button(String(localized: "Reset to default", bundle: VisualizerLocalization.bundle)) {
                    withAnimation(.snappy(duration: 0.15)) {
                        prefs.sectionOrder = .standard
                        for section in DashboardSection.allCases { prefs.setVisibility(.auto, for: section) }
                    }
                }
                .settingsActionButton()
                .disabled(sectionsAreDefault)
                .help(String(localized: "Overview, Claude, Codex, Other plans, Hermes, OpenCode, Blob World, Analytics, Usage reports, all on Auto", bundle: VisualizerLocalization.bundle))
            }
        }
    }

    private var sectionsAreDefault: Bool {
        prefs.sectionOrder.isDefault && DashboardSection.allCases.allSatisfy { prefs.visibility(for: $0) == .auto }
    }

    /// The handle, the name and the controls on one line; what the section
    /// holds and what Auto does with it on the full width below.
    private func sectionRow(_ section: DashboardSection) -> some View {
        let order = prefs.sectionOrder
        let position = order.rank(of: section) + 1
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .center, spacing: 10) {
                SettingsRowIcon(name: "line.3.horizontal")
                Text(section.title)
                    .themedText(.label)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                visibilityPicker(section)
                orderArrow(section, offset: -1, symbol: "chevron.up", label: VisualizerLocalization.format("Move %@ up", VisualizerLocalization.argument(section.title)))
                orderArrow(section, offset: 1, symbol: "chevron.down", label: VisualizerLocalization.format("Move %@ down", VisualizerLocalization.argument(section.title)))
            }
            Text(section.detail)
                .themedText(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 26)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 7)
        // The whole row is the drag handle, but its hit area sits BEHIND the
        // row: a `.contentShape` on the row itself clips hit-testing to the
        // row's rectangle, so the open Show / Auto / Hide panel (which hangs
        // below into the next row) lost Show and Hide clicks to that row.
        .background { Color.clear.contentShape(Rectangle()) }
        // The row a drag is hovering over; the dragged row lands in its place.
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(.tint.opacity(dropTarget == section ? 0.15 : 0))
                .padding(.horizontal, -6)
        )
        .draggable(section.rawValue)
        .dropDestination(for: String.self) { names, _ in
            guard let name = names.first, let dragged = DashboardSection(rawValue: name),
                  dragged != section else { return false }
            withAnimation(.snappy(duration: 0.15)) {
                prefs.sectionOrder = prefs.sectionOrder.moving(dragged, to: section)
            }
            return true
        } isTargeted: { targeted in
            if targeted { dropTarget = section } else if dropTarget == section { dropTarget = nil }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(section.title), \(position) of \(order.items.count), \(prefs.visibility(for: section).displayName)")
    }

    private func orderArrow(_ section: DashboardSection, offset: Int, symbol: String, label: String) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.15)) {
                prefs.sectionOrder = prefs.sectionOrder.moving(section, by: offset)
            }
        } label: {
            Image(systemName: symbol)
                .font(.caption.weight(.semibold))
                .frame(width: 22, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(!prefs.sectionOrder.canMove(section, by: offset))
        .help(label)
        .accessibilityLabel(label)
    }

    /// Show / Auto / Hide as a menu, like Theme and Layout (#65): nine rows
    /// of segmented controls would read as a wall of buttons.
    private func visibilityPicker(_ section: DashboardSection) -> some View {
        ThemedMenuPicker(section.title, selection: Binding(
            get: { prefs.visibility(for: section) },
            set: { prefs.setVisibility($0, for: section) }
        ), options: ActivitySourceVisibilityMode.allCases.map { ($0, $0.displayName) }, openMenu: $openMenu)
        .layoutPriority(1)
        .help(section.autoFollowsActivity ? String(localized: "Show, Auto or Hide", bundle: VisualizerLocalization.bundle) : String(localized: "Show, Auto or Hide. Auto is the same as Show here.", bundle: VisualizerLocalization.bundle))
        .accessibilityLabel("\(section.title) visibility")
    }

    // MARK: - Pieces

    /// "All shown", "2 of 3 shown", "All hidden".
    private func shownSummary(_ flags: [Bool]) -> String {
        let shown = flags.filter { $0 }.count
        if shown == flags.count { return "All shown" }
        if shown == 0 { return "All hidden" }
        return "\(shown) of \(flags.count) shown"
    }

    private func toggleRow(_ label: String, detail: String? = nil, on binding: Binding<Bool>) -> some View {
        SettingsSwitchRow(
            title: label,
            detail: detail,
            isOn: binding,
            onValue: String(localized: "Shown", bundle: VisualizerLocalization.bundle),
            offValue: String(localized: "Hidden", bundle: VisualizerLocalization.bundle)
        )
    }
}

/// #194 Settings › Appearance › Energy: the owner's switch (`energy.saver`,
/// off by default) and, while macOS Low Power Mode is on, a note that the
/// saver works anyway. The switch itself never changes with Low Power Mode.
private struct EnergySaverSettingsGroup: View {
    private let saver = EnergySaver.shared

    var body: some View {
        SettingsGroup(
            title: String(localized: "Energy", bundle: VisualizerLocalization.bundle),
            note: saver.lowPowerMode
                ? String(localized: "On now: macOS Low Power Mode is on.", bundle: VisualizerLocalization.bundle)
                : nil
        ) {
            SettingsSwitchRow(
                title: String(localized: "Energy saver", bundle: VisualizerLocalization.bundle),
                detail: String(localized: "No live clocks or animations while no visualizer window, menu-bar panel or web dashboard is open. Data collection and notifications keep running.", bundle: VisualizerLocalization.bundle),
                isOn: Binding(get: { saver.settingOn }, set: { saver.setSettingOn($0) })
            )
        }
    }
}
