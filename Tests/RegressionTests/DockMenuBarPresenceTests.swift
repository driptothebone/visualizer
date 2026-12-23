import Foundation
import ClaudeVisualizerCore
import VisualizerTestSupport

// Suite rule (owner, 2026-10-07): visibility switches are independent;
// both may be off, and launch/reopen restores the dashboard. New
// installs: menu bar on, Dock off (the app's behaviour before the switches).
// Visualizer had no live key to migrate: session 82's `dockAppMode` was removed
// in session 85 and ignored since, so a value left under it must not change
// how the app behaves today. The live AppKit pieces (the status item hiding,
// the Dock icon, the reopen) need the real app; what is checked here is the
// rule and the wiring that feeds it.

private func presenceExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fputs("FAIL: dock/menu-bar presence: \(message)\n", stderr); exit(1) }
}

private let presenceRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func presenceSource(_ path: String) -> String {
    (try? sourceText(contentsOf: presenceRoot.appendingPathComponent(path), encoding: .utf8)) ?? ""
}

private let presenceApp = "visualizer/visualizer/ClaudeVisualizer/"

func runDockMenuBarPresenceTests() {
    testPresenceDefaults()
    testPresenceIndependentSwitches()
    testPresenceStoredValuesAndRetiredKey()
    testPresenceDrivesTheActivationPolicy()
    testPresenceReopenAndLaunch()
    testPresenceInTheCatalogue()
    testPresenceWiring()
    print("Dock / menu-bar presence checks passed")
}

private func scratchDefaults(_ body: (UserDefaults) -> Void) {
    IsolatedDefaults.with("presence", body)
}

private func testPresenceDefaults() {
    presenceExpect(AppPresence.defaults == AppPresence(showInDock: false, showInMenuBar: true),
                   "a new install shows in the menu bar and not in the Dock")
    scratchDefaults { defaults in
        presenceExpect(AppPresence.load(from: defaults) == .defaults, "nothing stored reads as the defaults")
    }
    presenceExpect(AppPresence.showInDockKey == "showInDock" && AppPresence.showInMenuBarKey == "showInMenuBar",
                   "the two keys are stable")
    presenceExpect(AppPresence.visibilityDetail == "Both may be off. Open visualizer from Finder, Spotlight or visualizer launch to return to the dashboard.",
                   "the detail line explains how to recover the window")
}

private func testPresenceIndependentSwitches() {
    // All four starting states and every two-write sequence, including repeated
    // setters: only the requested switch may change.
    for dock in [false, true] {
        for menuBar in [false, true] {
            for first in 0..<4 {
                for second in 0..<4 {
                    var walk = AppPresence(showInDock: dock, showInMenuBar: menuBar)
                    var expectedDock = dock
                    var expectedMenuBar = menuBar
                    presenceExpect(walk.showInDock == dock && walk.showInMenuBar == menuBar,
                                   "all four states can be constructed")
                    for step in [first, second] {
                        switch step {
                        case 0: walk.setShowInDock(false); expectedDock = false
                        case 1: walk.setShowInDock(true); expectedDock = true
                        case 2: walk.setShowInMenuBar(false); expectedMenuBar = false
                        default: walk.setShowInMenuBar(true); expectedMenuBar = true
                        }
                        presenceExpect(walk.showInDock == expectedDock && walk.showInMenuBar == expectedMenuBar,
                                       "a setter leaves the other switch alone")
                        scratchDefaults { defaults in
                            walk.save(to: defaults)
                            presenceExpect(AppPresence.load(from: defaults) == walk,
                                           "every state round-trips, including both off")
                        }
                    }
                }
            }
        }
    }
}

private func testPresenceStoredValuesAndRetiredKey() {
    scratchDefaults { defaults in
        AppPresence(showInDock: true, showInMenuBar: false).save(to: defaults)
        presenceExpect(AppPresence.load(from: defaults) == AppPresence(showInDock: true, showInMenuBar: false),
                       "a stored choice round-trips")
    }
    scratchDefaults { defaults in
        defaults.set(true, forKey: AppPresence.showInDockKey)
        presenceExpect(AppPresence.load(from: defaults) == AppPresence(showInDock: true, showInMenuBar: true),
                       "a missing menu-bar value is on")
    }
    scratchDefaults { defaults in
        defaults.set(false, forKey: AppPresence.showInDockKey)
        defaults.set(false, forKey: AppPresence.showInMenuBarKey)
        presenceExpect(AppPresence.load(from: defaults) == AppPresence(showInDock: false, showInMenuBar: false),
                       "a stored both-off stays off")
    }
    scratchDefaults { defaults in
        defaults.set("yes", forKey: AppPresence.showInDockKey)
        defaults.set(["no"], forKey: AppPresence.showInMenuBarKey)
        presenceExpect(AppPresence.load(from: defaults) == .defaults, "non-Bool values read as the defaults")
    }
    // The retired session-82 key, both values: neither changes how the app
    // behaves today (menu bar, Dock only while a window is open).
    for legacy in [true, false] {
        scratchDefaults { defaults in
            defaults.set(legacy, forKey: AppPresence.retiredDockAppModeKey)
            presenceExpect(AppPresence.load(from: defaults) == .defaults,
                           "a leftover dockAppMode = \(legacy) keeps today's behaviour")
        }
    }
    scratchDefaults { defaults in
        defaults.set(true, forKey: AppPresence.retiredDockAppModeKey)
        defaults.set(true, forKey: AppPresence.showInDockKey)
        defaults.set(false, forKey: AppPresence.showInMenuBarKey)
        presenceExpect(AppPresence.load(from: defaults) == AppPresence(showInDock: true, showInMenuBar: false),
                       "a choice made with the new switches wins over anything left in the old key")
    }
}

private func testPresenceDrivesTheActivationPolicy() {
    for window in [false, true] {
        for prompt in [false, true] {
            presenceExpect(ActivationPolicyRules.shouldUseRegularPolicy(
                showInDock: true, detailWindowIsOpen: window, permissionPromptIsActive: prompt),
                "Dock on is .regular at all times (window \(window), prompt \(prompt))")
            presenceExpect(ActivationPolicyRules.shouldUseRegularPolicy(
                showInDock: false, detailWindowIsOpen: window, permissionPromptIsActive: prompt) == (window || prompt),
                "Dock off keeps the window-open / permission-prompt rule (window \(window), prompt \(prompt))")
        }
    }
}

private func testPresenceReopenAndLaunch() {
    for dock in [false, true] {
        for menuBar in [false, true] {
            let presence = AppPresence(showInDock: dock, showInMenuBar: menuBar)
            presenceExpect(presence.opensDashboardOnReopen(hasVisibleWindows: false),
                           "Finder / Spotlight / open recovers the dashboard in every state")
            presenceExpect(presence.opensDashboardOnReopen(hasVisibleWindows: true),
                           "reopen brings the dashboard forward even with another window visible")
            presenceExpect(presence.opensDashboardAtLaunch,
                           "launch shows the dashboard independently of either visibility switch")
        }
    }
}

private func testPresenceInTheCatalogue() {
    let dock = SettingsCatalog.spec("display.show-in-dock")
    let menuBar = SettingsCatalog.spec("display.show-in-menu-bar")
    presenceExpect(dock?.title == "Show in Dock" && dock?.page == "display" && dock?.defaultValue == .bool(false),
                   "display.show-in-dock is in the catalogue, off by default")
    presenceExpect(menuBar?.title == "Show in menu bar" && menuBar?.page == "display" && menuBar?.defaultValue == .bool(true),
                   "display.show-in-menu-bar is in the catalogue, on by default")
    let control = presenceSource(presenceApp + "Services/AppControlSettings.swift")
    presenceExpect(control.contains("case \"display.show-in-dock\": return .bool(AppPresenceSettings.shared.showInDock)")
                   && control.contains("case \"display.show-in-menu-bar\": return .bool(AppPresenceSettings.shared.showInMenuBar)")
                   && control.contains("return .success(Self.setPresence { $0.showInDock = on })")
                   && control.contains("return .success(Self.setPresence { $0.showInMenuBar = on })"),
                   "the CLI reads and writes through the same owner as Settings, so the rule holds there too")
}

private func testPresenceWiring() {
    let popover = presenceSource(presenceApp + "Views/SessionListView.swift")
    let header = popover.components(separatedBy: "private var header: some View {").dropFirst().first?
        .components(separatedBy: "private var hiddenProvidersState").first ?? ""
    presenceExpect(header.contains("TicToolsSettingsButton(help:"),
                   "the panel header carries the suite's shared wide Settings gear")
    let gearAt = header.range(of: "TicToolsSettingsButton(")?.lowerBound
    let spacerAt = header.range(of: "Spacer()")?.lowerBound
    presenceExpect(gearAt != nil && spacerAt != nil && spacerAt! < gearAt!, "the gear sits at the top right, after the spacer")
    let open = popover.components(separatedBy: "private func openSettings() {").dropFirst().first?
        .components(separatedBy: "\n    }\n").first ?? ""
    let closeAt = open.range(of: "MenuBarPanelCloser.shared.closeNow()")?.lowerBound
    let windowAt = open.range(of: "openWindow(id: \"detail\")")?.lowerBound
    presenceExpect(closeAt != nil && windowAt != nil && closeAt! < windowAt!
                   && open.contains("navigation.requestSettings()") && open.contains("activate(ignoringOtherApps: true)"),
                   "the gear closes the panel first, then brings the dashboard forward on Settings")

    let footer = popover.components(separatedBy: "private var footer: some View {").dropFirst().first?
        .components(separatedBy: "private func openDashboard()").first ?? ""
    presenceExpect(footer.contains("TicToolsFooterLink(\"Dashboard\")")
                   && !footer.contains(".foregroundStyle(.primary)"),
                   "Dashboard uses the suite's shared grey footer link")

    let detail = presenceSource(presenceApp + "Views/DetailWindowView.swift")
    presenceExpect(detail.contains(".onChange(of: navigation.settingsRequested)")
                   && detail.contains("guard navigation.takeSettingsRequest() else { return }")
                   && detail.contains("showSettings = true"),
                   "the dashboard shows Settings when asked, opened fresh or already open")

    let display = presenceSource(presenceApp + "Views/DisplaySettingsView.swift")
    let appearance = display.components(separatedBy: "AppearanceSettingsSection {").dropFirst().first?
        .components(separatedBy: ".zIndex(3)").first ?? ""
    presenceExpect(appearance.contains("SettingsSwitchRow(title: \"Show in Dock\", isOn: $presence.showInDock)")
                   && appearance.contains("SettingsSwitchRow(title: \"Show in menu bar\", isOn: $presence.showInMenuBar)")
                   && appearance.contains("if !presence.showInDock && !presence.showInMenuBar {")
                   && appearance.contains("SettingsNote(AppPresence.visibilityDetail, tint: .orange)"),
                   "both switches live in the Appearance group; the way back shows there when both are off")

    let app = presenceSource(presenceApp + "App.swift")
    presenceExpect(app.contains("MenuBarExtra(isInserted: Binding(")
                   && app.contains("set: { AppPresenceSettings.shared.showInMenuBar = $0 }"),
                   "menu bar off hides the status item (without quitting); a system removal follows the same rule")
    presenceExpect(app.contains("@NSApplicationDelegateAdaptor(AppPresenceDelegate.self)")
                   && app.contains("showInDock: showInDock,") && app.contains("DashboardWindowCommands()"),
                   "the Dock choice reaches the activation policy and the reopen path has a way to open the window")
    let migrationAt = app.range(of: "private let dataMigration: Void = AppObjects.dataMigration")?.lowerBound
    let adaptorAt = app.range(of: "@NSApplicationDelegateAdaptor")?.lowerBound
    presenceExpect(migrationAt != nil && adaptorAt != nil && migrationAt! < adaptorAt!,
                   "the data migration stays the first stored property")

    let model = presenceSource(presenceApp + "Models/AppPresenceSettings.swift")
    presenceExpect(model.contains("func applicationShouldHandleReopen(") && model.contains("opensDashboardOnReopen(hasVisibleWindows:")
                   && model.contains("opensDashboardAtLaunch"),
                   "reopen and launch follow the Core rule")
}
