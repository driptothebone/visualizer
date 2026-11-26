import Foundation

/// 1.3.31 (suite fix, owner report): the menu-bar panel must close when
/// another menu-bar item is clicked, like a native menu extra. SwiftUI's
/// `MenuBarExtra(.window)` only closes when its panel resigns key, and opening
/// another accessory app's status item (another suite app's popover, …) does not
/// take key from it, so both stayed open.
///
/// While the panel is open the app installs a GLOBAL mouse-down monitor (it
/// only sees clicks delivered to OTHER apps — the desktop, another app's menu
/// bar item — so in-panel clicks, our own menus, sheets and text fields never
/// reach it; it needs no Accessibility permission) and announces itself on the
/// suite handshake; every suite app closes its own panel when another
/// one announces. This type is the effect-free state machine; AppKit lives in
/// the app (`MenuBarPanelCloser`), injected through `Effects`.
public final class MenuBarPanelDismissal {
    /// The suite-wide distributed notification name. `object` is the sender's
    /// bundle identifier.
    public static let panelDidOpenNotification = "com.tictools.menubar.panelDidOpen"

    /// True when a `panelDidOpen` announcement came from ANOTHER app: a
    /// missing sender is not ours either. Our own echo is ignored.
    public static func announcementClosesOurPanel(sender: String?, ownBundleID: String) -> Bool {
        sender != ownBundleID
    }

    public struct Effects {
        /// Installs the global mouse-down monitor; the handler runs on a click
        /// in another app. Returns the monitor token.
        public var installClickMonitor: (@escaping () -> Void) -> AnyObject?
        public var removeClickMonitor: (AnyObject) -> Void
        /// Posts the suite announcement with our bundle identifier.
        public var announceOpen: (String) -> Void
        /// Closes the panel the way the menu-bar item expects.
        public var closePanel: () -> Void

        public init(installClickMonitor: @escaping (@escaping () -> Void) -> AnyObject?,
                    removeClickMonitor: @escaping (AnyObject) -> Void,
                    announceOpen: @escaping (String) -> Void,
                    closePanel: @escaping () -> Void) {
            self.installClickMonitor = installClickMonitor
            self.removeClickMonitor = removeClickMonitor
            self.announceOpen = announceOpen
            self.closePanel = closePanel
        }
    }

    public let ownBundleID: String
    private let effects: Effects
    private var monitor: AnyObject?
    public private(set) var isPanelOpen = false

    /// Whether the outside-click monitor is installed (only while open).
    public var isMonitoring: Bool { monitor != nil }

    public init(ownBundleID: String, effects: Effects) {
        self.ownBundleID = ownBundleID
        self.effects = effects
    }

    /// The panel became visible. Idempotent: a repeated signal neither adds a
    /// second monitor nor announces again.
    public func panelDidOpen() {
        guard !isPanelOpen else { return }
        isPanelOpen = true
        if monitor == nil {
            monitor = effects.installClickMonitor { [weak self] in self?.outsideClick() }
        }
        effects.announceOpen(ownBundleID)
    }

    /// The panel is no longer visible (closed by us, by the icon, or by losing
    /// key). Removes the monitor; idempotent.
    public func panelDidClose() {
        isPanelOpen = false
        if let monitor {
            effects.removeClickMonitor(monitor)
            self.monitor = nil
        }
    }

    /// Another suite app opened its panel.
    public func receivedPanelDidOpen(sender: String?) {
        guard isPanelOpen, Self.announcementClosesOurPanel(sender: sender, ownBundleID: ownBundleID) else { return }
        close()
    }

    /// A click landed outside our app while the panel was open.
    public func outsideClick() {
        guard isPanelOpen else { return }
        close()
    }

    private func close() {
        // Monitor off first, so a close that is slow to report back can never
        // fire a second close (which would toggle the panel open again).
        panelDidClose()
        effects.closePanel()
    }
}
