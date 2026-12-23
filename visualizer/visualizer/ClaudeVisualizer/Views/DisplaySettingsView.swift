import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// Settings › Appearance (#65, #209): theme, Dock and menu bar, dashboard
/// layout, sections and energy. Anything about one provider (its limit bars
/// included) lives on that provider's page in Providers.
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
                    isOn: $colourMenuBarIcon
                )
                // Independent suite visibility switches (owner 2026-10-07).
                Divider()
                SettingsSwitchRow(title: String(localized: "Show in Dock", bundle: VisualizerLocalization.bundle), isOn: $presence.showInDock)
                Divider()
                SettingsSwitchRow(title: String(localized: "Show in menu bar", bundle: VisualizerLocalization.bundle), isOn: $presence.showInMenuBar)
                // Only when it matters: with both off, the way back is not visible.
                if !presence.showInDock && !presence.showInMenuBar {
                    SettingsNote(AppPresence.visibilityDetail, tint: .orange)
                        .padding(.bottom, 8)
                }
            }
            .localized(in: VisualizerLocalization.bundle)
            .zIndex(3)

            SettingsGroup(title: String(localized: "Dashboard", bundle: VisualizerLocalization.bundle)) {
                SettingsControlRow(title: String(localized: "Layout", bundle: VisualizerLocalization.bundle)) { stacked in
                    ThemedMenuPicker(String(localized: "Dashboard layout", bundle: VisualizerLocalization.bundle), selection: $dashboardLayout,
                                     options: DashboardLayout.allCases.map { ($0, $0.title) },
                                     openMenu: $openMenu, allowsCompression: stacked)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(localized: "Dashboard layout", bundle: VisualizerLocalization.bundle))
                .accessibilityValue(dashboardLayout.title)
                .help(dashboardLayout.detail)
                // #180: which overview the dashboard draws. Its own key; the
                // dashboard's density button never changes it.
                SettingsRowDivider()
                SettingsControlRow(title: String(localized: "Overview", bundle: VisualizerLocalization.bundle)) { stacked in
                    ThemedMenuPicker(String(localized: "Dashboard overview", bundle: VisualizerLocalization.bundle), selection: $overviewStyle,
                                     options: DashboardOverviewStyle.allCases.map { ($0, $0.title) },
                                     openMenu: $openMenu, allowsCompression: stacked)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(localized: "Dashboard overview", bundle: VisualizerLocalization.bundle))
                .accessibilityValue(overviewStyle.title)
                .help(overviewStyle.detail)
            }
            .zIndex(2)

            sectionsGroup
                .zIndex(1)


            EnergySaverSettingsGroup()

            SettingsGuide(topics: [
                (String(localized: "Sections", bundle: VisualizerLocalization.bundle),
                 String(localized: "Drag a row or use the arrows to change the order. Auto shows a section only when it has something to show. The menu bar, analytics and web dashboard follow the same provider order.", bundle: VisualizerLocalization.bundle)),
                (String(localized: "Energy saver", bundle: VisualizerLocalization.bundle),
                 String(localized: "No live clocks or animations while no visualizer window, menu-bar panel or web dashboard is open. Data collection and notifications keep running.", bundle: VisualizerLocalization.bundle)),
            ])
        }
    }

    // MARK: - Sections

    /// One row per dashboard section, in the saved order: drag a row onto
    /// another, or use ↑ ↓, and pick Show / Auto / Hide on the right. "Reset
    /// to default" puts back the order and makes every section Auto.
    private var sectionsGroup: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsGroup(title: String(localized: "Sections", bundle: VisualizerLocalization.bundle)) {
                ForEach(prefs.sectionOrder.items) { section in
                    if section != prefs.sectionOrder.items.first { SettingsRowDivider() }
                    sectionRow(section)
                        .zIndex(openMenu == VisualizerLocalization.text(section.title) ? 1 : 0)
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
    /// holds and what Auto does with it is its tooltip. A name that does not
    /// fit beside the controls gets its own line instead of being cut (#209:
    /// "Rapports d’usage" in Retro).
    private func sectionRow(_ section: DashboardSection) -> some View {
        let order = prefs.sectionOrder
        let position = order.rank(of: section) + 1
        let name = VisualizerLocalization.text(section.title)
        return HStack(alignment: .center, spacing: 10) {
            SettingsRowIcon(name: "line.3.horizontal")
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 10) {
                    sectionName(name)
                    Spacer(minLength: 8)
                    sectionControls(section, name: name)
                }
                VStack(alignment: .leading, spacing: 4) {
                    sectionName(name)
                    HStack(alignment: .center, spacing: 10) {
                        Spacer(minLength: 0)
                        sectionControls(section, name: name)
                    }
                }
            }
        }
        .help(VisualizerLocalization.text(section.detail))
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
        .accessibilityLabel(VisualizerLocalization.format("%@, %@ of %@, %@", name, VisualizerLocalization.argument(position),
                                                          VisualizerLocalization.argument(order.items.count),
                                                          VisualizerLocalization.text(prefs.visibility(for: section).displayName)))
    }

    private func sectionName(_ name: String) -> some View {
        Text(name)
            .themedText(.label)
            .foregroundStyle(.primary)
            .lineLimit(1)
    }

    @ViewBuilder private func sectionControls(_ section: DashboardSection, name: String) -> some View {
        visibilityPicker(section)
        orderArrow(section, offset: -1, symbol: "chevron.up", label: VisualizerLocalization.format("Move %@ up", name))
        orderArrow(section, offset: 1, symbol: "chevron.down", label: VisualizerLocalization.format("Move %@ down", name))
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
        ThemedMenuPicker(VisualizerLocalization.text(section.title), selection: Binding(
            get: { prefs.visibility(for: section) },
            set: { prefs.setVisibility($0, for: section) }
        ), options: ActivitySourceVisibilityMode.allCases.map { ($0, VisualizerLocalization.text($0.displayName)) }, openMenu: $openMenu)
        .layoutPriority(1)
        .help(section.autoFollowsActivity ? String(localized: "Show, Auto or Hide", bundle: VisualizerLocalization.bundle) : String(localized: "Show, Auto or Hide. Auto is the same as Show here.", bundle: VisualizerLocalization.bundle))
        .accessibilityLabel(VisualizerLocalization.format("%@ visibility", VisualizerLocalization.text(section.title)))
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
                isOn: Binding(get: { saver.settingOn }, set: { saver.setSettingOn($0) })
            )
        }
    }
}
