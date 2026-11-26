import Foundation
import ClaudeVisualizerCore

// Session 127 — owner feedback on the app surfaces.
//
// (1) Retro theme: the per-session context bars were still rounded Apple
//     capsules / native ProgressViews next to the square block-segment limit
//     meters. They now render through the SAME meter (`ThemedBarShape` +
//     `retroMeterFill`), and Standard keeps exactly what it drew before.
// (2) The web-dashboard opener disappeared in the settings reshuffle (only
//     "Open in browser" behind the default-OFF switch survived). One always-
//     present button in the dashboard header and the popover footer opens it,
//     and says "offline" on its glyph instead of vanishing.
// (3) Blob World hides idle blobs by default.

private func s127FeedbackExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func s127FeedbackSource(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

private let s127Views = "visualizer/visualizer/ClaudeVisualizer/Views/"

private func testS127RetroSessionBarsUseTheBlockSegmentMeter() {
    let theme = s127FeedbackSource(s127Views + "VisualizerTheme.swift")
    let expect = s127FeedbackExpect

    // The shared meter is the limit bars' track + fill.
    expect(theme.contains("struct ThemedMeterBar: View")
            && theme.contains("ThemedBarShape(retro: theme.isRetro)")
            && theme.contains(".retroMeterFill(glow: isDimmed ? .clear : color)"),
           "ThemedMeterBar draws the limit bars' ThemedBarShape + retroMeterFill")

    // The big session bar keeps the native ProgressView in Standard, never
    // behind an `if` (identity/state must survive a theme flip), and lays the
    // block meter over it only in Retro.
    expect(theme.contains("struct ThemedContextProgress: View")
            && theme.contains("ProgressView(value: value)\n            .tint(tint)\n            .opacity(theme.isRetro ? 0 : 1)")
            && theme.contains("if theme.isRetro {\n                    ThemedMeterBar("),
           "ThemedContextProgress hides the ProgressView by opacity and overlays the meter only in Retro")

    // Every session row bar goes through the themed components.
    let rows: [(String, String)] = [
        ("SessionRowView.swift", "ThemedContextProgress(value: usage.usageFraction, tint: progressColor())"),
        ("DetailSessionRowView.swift", "ThemedContextProgress(value: usage.usageFraction, tint: progressColor())"),
        ("PeerSessionsView.swift", "ThemedContextProgress(value: clamped(fraction), tint: contextColor)"),
        ("CompactSessionRowView.swift", "ThemedMeterBar(fraction: clampedContextFraction, color: contextColor)"),
        ("PeerSessionsView.swift", "ThemedMeterBar(fraction: fraction, color: contextColor)"),
        ("DetailSessionRowView.swift", "ThemedMeterBar(\n                fraction: fraction,\n                color: rateLimitColor(percent: percent),"),
    ]
    for (file, call) in rows {
        expect(s127FeedbackSource(s127Views + file).contains(call),
               "\(file) renders its context bar through the themed meter (\(call.prefix(40))…)")
    }
    for file in ["SessionRowView.swift", "DetailSessionRowView.swift", "PeerSessionsView.swift"] {
        let source = s127FeedbackSource(s127Views + file)
        expect(!source.contains("ProgressView(value: usage.usageFraction)")
                && !source.contains("ProgressView(value: clamped(fraction))"),
               "\(file) has no bare ProgressView context bar left to stay rounded in Retro")
    }
    for file in ["CompactSessionRowView.swift", "PeerSessionsView.swift"] {
        let source = s127FeedbackSource(s127Views + file)
        guard let bar = source.range(of: "private var contextBar: some View {") else {
            expect(false, "\(file) keeps its contextBar")
            return
        }
        let body = source[bar.upperBound...].prefix(400)
        expect(!body.contains("Capsule()"), "\(file)'s compact context bar is no longer a hard-coded Capsule")
    }
}

private func testS127WebDashboardButtonIsAlwaysAvailable() {
    let expect = s127FeedbackExpect
    let button = s127FeedbackSource(s127Views + "WebDashboardButton.swift")
    let detail = s127FeedbackSource(s127Views + "DetailWindowView.swift")
    let popover = s127FeedbackSource(s127Views + "SessionListView.swift")
    let services = s127FeedbackSource("visualizer/visualizer/ClaudeVisualizer/Services/ExternalServices.swift")

    expect(button.contains("services.openDashboardInBrowser()"), "the button opens the web dashboard")
    expect(button.contains("services.dashboardReachable ? \"globe\" : \"network.slash\""),
           "the stopped listener shows on the glyph instead of hiding the button")
    expect(!button.contains(".green") && !button.contains(".orange"),
           "link state never borrows a channel-1/2 hue")
    expect(button.contains(".disabled(!services.dashboardReachable)"),
           "the old connect-only button cannot open an unrelated :8077 listener")

    expect(detail.contains("WebDashboardButton(services: services)"), "the dashboard header carries the button")
    expect(popover.contains("WebDashboardButton(services: services)"), "the popover footer carries the button")
    for (name, source) in [("DetailWindowView", detail), ("SessionListView", popover)] {
        guard let use = source.range(of: "WebDashboardButton(services: services)") else { continue }
        let before = source[..<use.lowerBound].suffix(200)
        expect(!before.contains("if services.dashboardEnabled") && !before.contains("if services.dashboardReachable"),
               "\(name) never hides the button behind the switch or reachability")
    }

    // Issue #32: listener state replaces an external reachability probe.
    expect(!services.contains("startDashboardProbing()") && !services.contains("dashboardProbeSession"),
           "off creates no dashboard probe or poll timer")
    expect(services.contains("var dashboardReachable: Bool { dashboardState == .ready }")
            && services.contains("dashboardState = dashboardLifecycle.state")
            && services.contains("DashboardLocalHTTPServer(onAddressesChanged:"),
           "Settings reports only its own in-process listener")
    expect(services.contains("var dashboardURL: URL { URL(string: \"http://127.0.0.1:\\(dashboardPort)/\")! }")
            && services.contains("let dashboardPort = 8077")
            && services.contains("guard dashboardReachable else { return false }"),
           "the button opens local :8077 only when owned and running")
}

private func testS127BlobWorldHidesIdleByDefault() {
    let expect = s127FeedbackExpect
    expect(BlobWorldRuntimePolicy.awakeOnlyDefaultsKey == "blobWorldAwakeOnly",
           "the existing key is kept, so an explicit stored choice is still honored")
    expect(!BlobWorldRuntimePolicy.awakeOnlyByDefault, "#215: asleep blobs show unless the owner hides them")
    expect(BlobWorldRuntimePolicy.pageURL(compact: true, awakeOnly: BlobWorldRuntimePolicy.awakeOnlyByDefault)
            .absoluteString == "http://127.0.0.1:7777/?compact=1",
           "the default pane URL shows every blob, asleep ones included")

    let storage = "@AppStorage(BlobWorldRuntimePolicy.awakeOnlyDefaultsKey) private var"
    let pane = s127FeedbackSource(s127Views + "DetailWindowView.swift")
    let page = s127FeedbackSource(s127Views + "BlobWorldView.swift")
    expect(pane.contains(storage + " blobWorldAwakeOnly = BlobWorldRuntimePolicy.awakeOnlyByDefault"),
           "the dashboard pane's toggle uses the shared default")
    expect(page.contains(storage + " awakeOnly = BlobWorldRuntimePolicy.awakeOnlyByDefault"),
           "the full Blob World page's toggle uses the shared default")
    expect(!pane.contains("@AppStorage(\"blobWorldAwakeOnly\")") && !page.contains("@AppStorage(\"blobWorldAwakeOnly\")"),
           "no surface keeps its own literal default")
}

func runS127AppFeedbackTests() {
    testS127RetroSessionBarsUseTheBlockSegmentMeter()
    testS127WebDashboardButtonIsAlwaysAvailable()
    testS127BlobWorldHidesIdleByDefault()
}
