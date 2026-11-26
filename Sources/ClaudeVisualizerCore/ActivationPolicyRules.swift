import Foundation

public enum ActivationPolicyRules {
    /// Dock ON (Settings › Appearance › "Show in Dock") keeps the app `.regular`
    /// at all times. Dock OFF keeps the menu-bar agent rule: `.regular` only
    /// while one of its windows is open or the notification prompt is up.
    public static func shouldUseRegularPolicy(
        showInDock: Bool = false,
        detailWindowIsOpen: Bool,
        permissionPromptIsActive: Bool
    ) -> Bool {
        showInDock || detailWindowIsOpen || permissionPromptIsActive
    }
}

/// Independent Dock and menu-bar visibility (suite rule, owner 2026-10-07).
/// Both may be off for CLI/macros-only use. Opening or reopening the app brings
/// back the dashboard without changing either choice. New installs show in the
/// menu bar and not in the Dock (the defaults before these switches existed).
public struct AppPresence: Equatable, Sendable {
    public static let showInDockKey = "showInDock"
    public static let showInMenuBarKey = "showInMenuBar"
    /// Session 82's Dock-app switch (F-045). It was removed in session 85 and
    /// every build since has ignored it, so a value still stored under it does
    /// not describe how the app behaves today. It is never read as a choice.
    public static let retiredDockAppModeKey = "dockAppMode"

    public static let defaults = AppPresence(showInDock: false, showInMenuBar: true)

    /// How to recover the window when both visibility switches are off.
    public static let visibilityDetail = "Both may be off. Open visualizer from Finder, Spotlight or visualizer launch to return to the dashboard."

    public private(set) var showInDock: Bool
    public private(set) var showInMenuBar: Bool

    /// Preserve all four combinations, including both off.
    public init(showInDock: Bool, showInMenuBar: Bool) {
        self.showInDock = showInDock
        self.showInMenuBar = showInMenuBar
    }

    public mutating func setShowInDock(_ on: Bool) {
        showInDock = on
    }

    public mutating func setShowInMenuBar(_ on: Bool) {
        showInMenuBar = on
    }

    /// A missing or non-Bool value uses that switch's default. A stored
    /// both-off is preserved. The retired `dockAppMode` key is ignored.
    public static func load(from store: UserDefaults) -> AppPresence {
        let dock = store.object(forKey: showInDockKey) as? Bool ?? defaults.showInDock
        let menuBar = store.object(forKey: showInMenuBarKey) as? Bool ?? defaults.showInMenuBar
        return AppPresence(showInDock: dock, showInMenuBar: menuBar)
    }

    public func save(to store: UserDefaults) {
        store.set(showInDock, forKey: Self.showInDockKey)
        store.set(showInMenuBar, forKey: Self.showInMenuBarKey)
    }

    /// Finder, Spotlight, a Dock click or `open` always opens/brings forward
    /// the dashboard, even when another (for example Blob World) window is up.
    public func opensDashboardOnReopen(hasVisibleWindows: Bool) -> Bool {
        true
    }

    /// Launching the app restores its full window without changing visibility.
    public var opensDashboardAtLaunch: Bool { true }
}
