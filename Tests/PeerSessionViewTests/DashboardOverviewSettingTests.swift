import AppKit
import SwiftUI
import XCTest
import ClaudeVisualizerCore
import TicToolsTheme
@testable import ClaudeVisualizer

/// #180: the Overview choice read through the SAME `@AppStorage`
/// declarations the dashboard uses, in a real SwiftUI host over an isolated
/// defaults suite. Each new host is a fresh launch reading the saved domain.
final class DashboardOverviewSettingTests: XCTestCase {
    /// What a host saw on its first render.
    private final class Seen {
        var presentation: DashboardOverviewPresentation?
        var layout: DashboardOverviewLayout?
        var style: DashboardOverviewStyle?
    }

    /// The dashboard's two declarations, verbatim, and the rule its overview
    /// block reads.
    private struct Probe: View {
        @AppStorage("dashboardCompactMode") private var isCompactMode = false
        @AppStorage(DashboardOverviewStyle.defaultsKey) private var overviewStyle: DashboardOverviewStyle = .defaultStyle
        let seen: Seen

        var body: some View {
            let presentation = DashboardOverviewRules.presentation(style: overviewStyle, isCompactMode: isCompactMode)
            let layout = DashboardOverviewRules.layout(style: overviewStyle, isCompactMode: isCompactMode)
            let _ = record(presentation, layout)
            Text(overviewStyle.title).padding(8)
        }

        private func record(_ presentation: DashboardOverviewPresentation, _ layout: DashboardOverviewLayout) {
            seen.presentation = presentation
            seen.layout = layout
            seen.style = overviewStyle
        }
    }

    @MainActor
    private func launch(_ defaults: UserDefaults) -> Seen {
        let seen = Seen()
        let host = NSHostingView(rootView: Probe(seen: seen).defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = host // Never ordered front or activated.
        host.layoutSubtreeIfNeeded()
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        return seen
    }

    @MainActor
    func testDefaultFollowsTheDensityAndAlwaysLargeKeepsThePanelAcrossRelaunches() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let defaults = isolatedDefaults("overview-setting")

        // A fresh install: Follow dashboard mode, today's layout in both densities.
        var seen = launch(defaults)
        XCTAssertEqual(seen.style, .followDensity)
        XCTAssertEqual(seen.presentation, .largePanel, "detailed mode draws the large panel, as before")
        defaults.set(true, forKey: "dashboardCompactMode")
        seen = launch(defaults)
        XCTAssertEqual(seen.presentation, .compactStrip, "compact mode draws the one-line strip, as before")
        XCTAssertEqual(seen.layout, DashboardOverviewLayout(showsCompactChips: true, showsCompactAlertChip: true,
                                                            showsCompactRecentEvents: true, showsLargePanel: false),
                       "default compact keeps the chips, alert chip and compact events, no panel")

        // Always large, as Settings saves it, survives the next launch.
        defaults.set(DashboardOverviewStyle.alwaysLarge.rawValue, forKey: DashboardOverviewStyle.defaultsKey)
        seen = launch(defaults)
        XCTAssertEqual(seen.style, .alwaysLarge)
        XCTAssertEqual(seen.presentation, .largePanel, "compact + Always large draws the large panel")
        XCTAssertEqual(seen.layout, DashboardOverviewLayout(showsCompactChips: true, showsCompactAlertChip: false,
                                                            showsCompactRecentEvents: false, showsLargePanel: true),
                       "compact + Always large keeps the task/agent chips, draws the panel, hides the alert chip")

        // The density button flips only its own key.
        for _ in 0..<4 {
            defaults.set(!defaults.bool(forKey: "dashboardCompactMode"), forKey: "dashboardCompactMode")
            seen = launch(defaults)
            XCTAssertEqual(seen.style, .alwaysLarge, "toggling the density never changes the Overview setting")
            XCTAssertEqual(seen.presentation, .largePanel)
            XCTAssertEqual(DashboardOverviewStyle.load(from: defaults), .alwaysLarge)
        }

        // An unreadable value falls back to the default, exactly like Core.
        defaults.set("future-choice", forKey: DashboardOverviewStyle.defaultsKey)
        seen = launch(defaults)
        XCTAssertEqual(seen.style, DashboardOverviewStyle.load(from: defaults))
        XCTAssertEqual(seen.style, .followDensity)
    }

    @MainActor
    func testSettingsLabelsComeFromTheLocalizedTable() throws {
        // Compared through the table, so the check holds in English and French.
        XCTAssertEqual(DashboardOverviewStyle.followDensity.title, VisualizerLocalization.text("Follow dashboard mode"))
        XCTAssertEqual(DashboardOverviewStyle.alwaysLarge.title, VisualizerLocalization.text("Always large"))
        XCTAssertNotEqual(DashboardOverviewStyle.followDensity.detail, DashboardOverviewStyle.alwaysLarge.detail)
        let en = try XCTUnwrap(VisualizerLocalization.bundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        let fr = try XCTUnwrap(VisualizerLocalization.bundle.path(forResource: "fr", ofType: "lproj").flatMap(Bundle.init(path:)))
        XCTAssertEqual(VisualizerLocalization.text("Always large", bundle: en), "Always large")
        XCTAssertEqual(VisualizerLocalization.text("Always large", bundle: fr), "Toujours en grand")
        XCTAssertEqual(VisualizerLocalization.text("Follow dashboard mode", bundle: fr), "Suivre le mode du tableau de bord")
    }
}
