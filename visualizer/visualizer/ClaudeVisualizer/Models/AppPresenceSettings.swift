import AppKit
import SwiftUI
import ClaudeVisualizerCore
import TicToolsTheme

/// Settings › Appearance: "Show in Dock" and "Show in menu bar"
/// (suite rule, owner 2026-10-07). The independent choices and defaults live
/// in Core's `AppPresence`; this object
/// keeps the live copy, writes it to `UserDefaults.standard` under the keys
/// the menu-bar scene's `@AppStorage` reads, and hands the Dock choice to the
/// activation policy. Settings and the `visualizer` CLI both write through it.
@MainActor
@Observable
final class AppPresenceSettings {
    static let shared = AppPresenceSettings()

    private(set) var presence: AppPresence

    private init() {
        let stored = AppPresence.load(from: .standard)
        presence = stored
        // Persist missing defaults, preserving an explicit both-off choice so
        // the menu-bar scene's @AppStorage agrees with this object.
        stored.save(to: .standard)
    }

    var showInDock: Bool {
        get { presence.showInDock }
        set { update { $0.setShowInDock(newValue) } }
    }

    var showInMenuBar: Bool {
        get { presence.showInMenuBar }
        set { update { $0.setShowInMenuBar(newValue) } }
    }

    private func update(_ change: (inout AppPresence) -> Void) {
        var next = presence
        change(&next)
        guard next != presence else { return }
        presence = next
        next.save(to: .standard)
        AppActivationPolicyController.shared.setShowInDock(next.showInDock)
    }
}

/// Opens the dashboard window from places that have no SwiftUI environment:
/// the Dock-click / Finder reopen and launch, regardless of icon visibility.
/// `DashboardWindowCommands` hands it the app's `openWindow` when the menus are
/// built at launch; the popover and the dashboard hand it theirs too.
@MainActor
enum DashboardWindowOpener {
    static let windowID = "detail"
    private static var openWindow: OpenWindowAction?
    /// The app's one `NavigationState`, set at launch: it carries a Settings
    /// request to the dashboard.
    static var navigation: NavigationState?

    static func adopt(_ action: OpenWindowAction) {
        openWindow = action
    }

    /// Opens (or brings forward) the dashboard, optionally on Settings, and
    /// activates the app. Returns false when no way to open it is known yet.
    @discardableResult
    static func open(showingSettings: Bool) -> Bool {
        if showingSettings { navigation?.requestSettings() }
        if let openWindow {
            openWindow(id: windowID)
        } else if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix(windowID) == true }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            return false
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        return true
    }
}

/// The app's menus read `openWindow` from the app environment, which exists
/// from launch on, even with the menu-bar icon hidden. Building them hands
/// that action to `DashboardWindowOpener`; this group adds no menu items.
struct DashboardWindowCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        let _ = DashboardWindowOpener.adopt(openWindow)
        CommandGroup(after: .appInfo) {}
    }
}

/// AppKit's launch and reopen callbacks, which SwiftUI's `App` does not expose.
@MainActor
final class AppPresenceDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // One running copy: a second launch shows the first and quits.
        TicToolsSingleInstance.handOffIfAlreadyRunning()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let presence = AppPresenceSettings.shared.presence
        AppActivationPolicyController.shared.setShowInDock(presence.showInDock)
        if presence.opensDashboardAtLaunch {
            // After the scenes and menus exist, so the opener has its action.
            DispatchQueue.main.async {
                DashboardWindowOpener.open(showingSettings: false)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard AppPresenceSettings.shared.presence.opensDashboardOnReopen(hasVisibleWindows: hasVisibleWindows) else {
            return true
        }
        // Opened here; AppKit's own reopen handling would only add a second try.
        return !DashboardWindowOpener.open(showingSettings: false)
    }
}
