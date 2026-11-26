import SwiftUI
import AppKit
import ClaudeVisualizerCore

// 1.3.31 (suite fix, owner report): the popover closes when another menu-bar
// item is clicked — another app's, including the suite's other apps — or
// anywhere outside visualizer, like a native menu extra. SwiftUI's
// `MenuBarExtra(.window)` closes only when its panel resigns key, and another
// accessory app's status item opens without taking key, so both stayed open.
//
// The decisions live in Core (`MenuBarPanelDismissal`); this file only wires
// AppKit: the panel window (found by `MenuBarPanelWindowReader` inside the
// popover content), a global mouse-down monitor while it is open (no
// Accessibility permission; it never sees clicks inside visualizer), and the
// suite's distributed `panelDidOpen` handshake.

@MainActor
final class MenuBarPanelCloser {
    static let shared = MenuBarPanelCloser()

    private weak var panel: NSWindow?
    /// SwiftUI's own dismiss for the MenuBarExtra presentation. Closing the
    /// NSWindow directly left SwiftUI's private "presented" flag true, so the
    /// next icon click only flipped it back (lost first click, 1.5.17 live).
    private var dismissPanel: DismissAction?
    private var windowObservers: [NSObjectProtocol] = []
    private var suiteObserver: NSObjectProtocol?
    private var lifecycleObservers: [NSObjectProtocol] = []

    private lazy var dismissal = MenuBarPanelDismissal(
        ownBundleID: Bundle.main.bundleIdentifier ?? VisualizerLaunchTarget.bundleIdentifier,
        effects: .init(
            installClickMonitor: { handler in
                NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { _ in
                    // Global monitor handlers arrive on the main thread.
                    MainActor.assumeIsolated { handler() }
                } as AnyObject?
            },
            removeClickMonitor: { NSEvent.removeMonitor($0) },
            announceOpen: { bundleID in
                DistributedNotificationCenter.default().postNotificationName(
                    .init(MenuBarPanelDismissal.panelDidOpenNotification),
                    object: bundleID, userInfo: nil, deliverImmediately: true
                )
            },
            closePanel: { [weak self] in self?.closePanel() }
        )
    )

    /// The popover content reports its window once it is in one.
    func attach(_ window: NSWindow, dismiss: DismissAction?) {
        if let dismiss { dismissPanel = dismiss }
        startSuiteObserver()
        startLifecycleObservers()
        guard panel !== window else { return sync() }
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        panel = window
        let center = NotificationCenter.default
        windowObservers = [
            NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification, NSWindow.willCloseNotification,
        ].map { name in
            center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sync() }
            }
        }
        sync()
    }

    /// Mirrors the panel's real visibility into the state machine.
    private func sync() {
        if let panel, panel.isVisible, panel.occlusionState.contains(.visible) {
            dismissal.panelDidOpen()
            EnergySaver.shared.setVisible(.menuBarPanel, true)
        } else {
            dismissal.panelDidClose()
            // #194: a closed panel is not looked at (its clocks may live on).
            EnergySaver.shared.setVisible(.menuBarPanel, false)
        }
    }

    private func startSuiteObserver() {
        guard suiteObserver == nil else { return }
        suiteObserver = DistributedNotificationCenter.default().addObserver(
            forName: .init(MenuBarPanelDismissal.panelDidOpenNotification), object: nil, queue: .main
        ) { [weak self] note in
            let sender = note.object as? String
            MainActor.assumeIsolated { self?.dismissal.receivedPanelDidOpen(sender: sender) }
        }
    }

    /// 1.5.17 (owner report: the dropdown stayed open after switching apps or
    /// after the Mac woke, and Dashboard/Settings then did nothing): the
    /// global click monitor misses ⌘-Tab, focus moved by another app and
    /// sleep, so the panel also closes whenever visualizer stops being the
    /// active app, and is closed and re-synced after wake.
    private func startLifecycleObservers() {
        guard lifecycleObservers.isEmpty else { return }
        let resign = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissal.outsideClick() }
        }
        let wake = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dismissal.outsideClick()
            }
        }
        // Live test (1.5.17): the MenuBarExtra panel opens WITHOUT making
        // visualizer the active app, so "resign active" never fires when the
        // user switches to Finder. Any other app becoming active closes it.
        let otherApp = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let activated = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated {
                if activated != Bundle.main.bundleIdentifier { self?.dismissal.outsideClick() }
            }
        }
        lifecycleObservers = [resign, wake, otherApp]
    }

    /// The popover's gear: close the panel before Settings comes forward.
    func closeNow() {
        closePanel()
    }

    /// Closes through SwiftUI's dismiss so MenuBarExtra's presented state and
    /// the window change together. Live test (1.5.17): `performClick`,
    /// `orderOut` and `NSWindow.close()` all left SwiftUI believing the panel
    /// was still presented, so the first icon click afterwards was lost.
    /// `close()` stays only as a fallback before SwiftUI has handed us dismiss.
    private func closePanel() {
        guard let panel, panel.isVisible else { return }
        if let dismissPanel { dismissPanel() } else { panel.close() }
        verifyClosed(panel)
    }

    /// #88 (1.5.17: dropdown stuck open, clicks outside
    /// did nothing). The state machine removes the outside-click monitor
    /// before closing, so if SwiftUI's dismiss silently does nothing (a stale
    /// action from an earlier presentation), no later click can close the
    /// panel. Check shortly after: a panel still on screen is closed directly,
    /// and the state is re-synced so the monitor is armed again either way.
    private func verifyClosed(_ window: NSWindow) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.closeCheckDelay) { [weak self, weak window] in
            MainActor.assumeIsolated {
                guard let self, let window, window === self.panel else { return }
                if window.isVisible { window.close() }
                self.sync()
            }
        }
    }

    static let closeCheckDelay: TimeInterval = 0.3
}

/// Placed in the popover content: hands the MenuBarExtra panel window to
/// `MenuBarPanelCloser` once SwiftUI has put the content in it.
struct MenuBarPanelWindowReader: NSViewRepresentable {
    @Environment(\.dismiss) private var dismiss

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.dismiss = dismiss
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.dismiss = dismiss
        view.attachIfReady()
    }

    final class ReaderView: NSView {
        var dismiss: DismissAction?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachIfReady()
        }

        func attachIfReady() {
            if let window { MenuBarPanelCloser.shared.attach(window, dismiss: dismiss) }
        }
    }
}
