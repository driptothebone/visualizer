import Foundation
import ClaudeVisualizerCore

// 1.3.31 (suite fix, owner report): the menu-bar popover closes when another
// menu-bar item is clicked (any app's, including the suite's other apps) or
// anywhere outside visualizer. The live AppKit pieces (the MenuBarExtra panel,
// the global monitor, the distributed handshake, the status-item toggle) need
// a person to click in the real menu bar; what is checked here is the state
// machine and the wiring that feeds it.

private func menuBarCloseExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private final class FakeMonitor {}

private final class MenuBarCloseHarness {
    var installed = 0
    var removed = 0
    var announcements: [String] = []
    var closes = 0
    var handler: (() -> Void)?
    var live: FakeMonitor?
    lazy var dismissal = MenuBarPanelDismissal(ownBundleID: "com.example.ours", effects: .init(
        installClickMonitor: { [unowned self] handler in
            installed += 1
            self.handler = handler
            let monitor = FakeMonitor()
            live = monitor
            return monitor
        },
        removeClickMonitor: { [unowned self] monitor in
            menuBarCloseExpect(monitor === live, "the monitor removed is the one installed")
            removed += 1
            live = nil
        },
        announceOpen: { [unowned self] in announcements.append($0) },
        closePanel: { [unowned self] in closes += 1 }
    ))
}

private func testMenuBarPanelHandshakeFiltersOwnBundleID() {
    let expect = menuBarCloseExpect
    expect(MenuBarPanelDismissal.panelDidOpenNotification == "com.tictools.menubar.panelDidOpen",
           "the suite-wide notification name")
    expect(!MenuBarPanelDismissal.announcementClosesOurPanel(sender: "com.example.ours", ownBundleID: "com.example.ours"),
           "our own announcement never closes our panel")
    expect(MenuBarPanelDismissal.announcementClosesOurPanel(sender: "com.example.voice", ownBundleID: "com.example.ours"),
           "another app's announcement closes our panel")
    expect(MenuBarPanelDismissal.announcementClosesOurPanel(sender: nil, ownBundleID: "com.example.ours"),
           "an announcement without a sender is not ours either")
}

private func testMenuBarPanelMonitorLifecycle() {
    let expect = menuBarCloseExpect
    let h = MenuBarCloseHarness()
    expect(!h.dismissal.isMonitoring && h.installed == 0, "no monitor while the panel is closed")
    h.dismissal.outsideClick()
    h.dismissal.receivedPanelDidOpen(sender: "com.example.other")
    expect(h.closes == 0, "a closed panel ignores clicks and announcements")

    h.dismissal.panelDidOpen()
    expect(h.dismissal.isMonitoring && h.installed == 1, "opening installs one monitor")
    expect(h.announcements == ["com.example.ours"], "opening announces with our bundle id")
    h.dismissal.panelDidOpen()
    expect(h.installed == 1 && h.announcements.count == 1, "a repeated open signal adds no monitor and no announcement")

    h.dismissal.receivedPanelDidOpen(sender: "com.example.ours")
    expect(h.closes == 0 && h.dismissal.isPanelOpen, "our own echo leaves the panel open")

    h.handler?()
    expect(h.closes == 1, "a click in another app closes the panel")
    expect(!h.dismissal.isMonitoring && h.removed == 1 && !h.dismissal.isPanelOpen,
           "closing removes the monitor before asking the panel to close")
    h.handler?()
    expect(h.closes == 1, "a late click from the removed monitor cannot close (and so re-toggle) again")
    h.dismissal.panelDidClose()
    expect(h.removed == 1, "the panel's own close report after ours removes nothing twice")

    h.dismissal.panelDidOpen()
    expect(h.installed == 2 && h.announcements.count == 2, "reopening installs a fresh monitor and announces again")
    h.dismissal.receivedPanelDidOpen(sender: "com.example.snippet-bar")
    expect(h.closes == 2 && !h.dismissal.isMonitoring, "another suite panel opening closes ours")

    h.dismissal.panelDidOpen()
    h.dismissal.panelDidClose()
    expect(h.closes == 2 && h.removed == 3 && !h.dismissal.isMonitoring,
           "closing from the icon removes the monitor without a second close")
}

private func testMenuBarPanelCloserWiring() {
    let expect = menuBarCloseExpect
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func source(_ path: String) -> String {
        (try? sourceText(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }
    let app = source("visualizer/visualizer/ClaudeVisualizer/App.swift")
    expect(app.contains("SessionListView(scanner: scanner, navigation: navigation, services: services)")
            && app.contains(".background(MenuBarPanelWindowReader())")
            && app.contains(".menuBarExtraStyle(.window)"),
           "the popover content hands its MenuBarExtra panel to the closer")
    let closer = source("visualizer/visualizer/ClaudeVisualizer/Views/MenuBarPanelCloser.swift")
    expect(closer.contains("NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown])")
            && closer.contains("removeClickMonitor: { NSEvent.removeMonitor($0) }"),
           "a global (no Accessibility permission) mouse-down monitor, removed on close")
    expect(!closer.contains("addLocalMonitorForEvents"),
           "no local monitor: clicks inside visualizer (panel, menus, sheets, fields) never close it")
    expect(closer.contains("DistributedNotificationCenter.default().postNotificationName(")
            && closer.contains("object: bundleID, userInfo: nil, deliverImmediately: true")
            && closer.contains("forName: .init(MenuBarPanelDismissal.panelDidOpenNotification), object: nil"),
           "the suite handshake posts our bundle id and listens to everyone")
    expect(closer.contains("@Environment(\\.dismiss) private var dismiss")
            && closer.contains("if let dismissPanel { dismissPanel() } else { panel.close() }")
            && !closer.contains("button.performClick(nil)") && !closer.contains("panel.orderOut(nil)"),
           "the panel closes through SwiftUI's dismiss so MenuBarExtra's presented state stays in step; no toggle, no hide-only orderOut (lost first click, 1.5.17)")
    expect(closer.contains("verifyClosed(panel)")
            && closer.contains("if window.isVisible { window.close() }")
            && closer.contains("self.sync()"),
           "a dismiss that leaves the panel on screen is followed by a direct close and a re-sync, so the panel can never stay stuck without its outside-click monitor (#88)")
    for name in ["didChangeOcclusionStateNotification", "didBecomeKeyNotification", "didResignKeyNotification", "willCloseNotification"] {
        expect(closer.contains("NSWindow.\(name)"), "the closer follows the panel's real visibility (\(name))")
    }
}

func runMenuBarPanelCloseTests() {
    testMenuBarPanelHandshakeFiltersOwnBundleID()
    testMenuBarPanelMonitorLifecycle()
    testMenuBarPanelCloserWiring()
}
