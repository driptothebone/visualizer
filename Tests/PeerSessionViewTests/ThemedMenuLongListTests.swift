import AppKit
import SwiftUI
import XCTest
@_spi(Rendering) import TicToolsTheme

/// #203: the shared menu with a long list of long names, opened in a real
/// window while the view keeps re-rendering (the 3-second scanner does that
/// in the app). Synthetic names only.
@MainActor
final class ThemedMenuLongListTests: XCTestCase {
    final class Ticker: ObservableObject {
        @Published var tick = 0
        @Published var open: String?
        @Published var selection = "option-250"
    }

    struct Harness: View {
        @ObservedObject var ticker: Ticker
        let options: [(value: String, label: String)]

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                Text("Refresh \(ticker.tick)").font(.caption2)
                HStack(spacing: 5) {
                    Text("PROJECT").font(.caption2)
                    ThemedMenuPicker("Project", selection: $ticker.selection,
                                     options: options,
                                     openMenu: $ticker.open, allowsCompression: true)
                        .controlSize(.small)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
        }
    }

    static func longOptions(_ count: Int) -> [(value: String, label: String)] {
        (0..<count).map { index in
            ("option-\(index)", "fixture-project-\(index)-with-a-deliberately-long-synthetic-name-for-menu-tests-\(index % 7)")
        }
    }

    private func window(theme: VisualTheme, ticker: Ticker, count: Int) -> NSWindow {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let root = Harness(ticker: ticker, options: Self.longOptions(count))
            .frame(width: 520, height: 640, alignment: .topLeading)
            .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
            .environment(\.colorScheme, theme == .standard ? .light : .dark)
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 520, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: theme == .standard ? .aqua : .darkAqua)
        window.contentView = NSHostingView(rootView: root)
        window.orderFrontRegardless()
        return window
    }

    private func pump(_ window: NSWindow, seconds: TimeInterval, tick: (() -> Void)? = nil) {
        let end = Date(timeIntervalSinceNow: seconds)
        while Date() < end {
            tick?()
            window.contentView?.layoutSubtreeIfNeeded()
            for child in window.childWindows ?? [] { child.contentView?.layoutSubtreeIfNeeded(); child.displayIfNeeded() }
            window.displayIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
    }

    /// Opening the menu with 500 long entries while the view re-renders must
    /// neither raise AppKit's "too many Update Constraints passes" exception
    /// (which quit the app) nor hang.
    func testOpeningAFiveHundredEntryMenuWhileReRenderingDoesNotCrash() throws {
        for theme in VisualTheme.allCases {
            let ticker = Ticker()
            let window = window(theme: theme, ticker: ticker, count: 500)
            defer { window.childWindows?.forEach { window.removeChildWindow($0); $0.orderOut(nil) }; window.orderOut(nil); window.contentView = nil }
            pump(window, seconds: 0.2)
            for round in 0..<3 {
                let started = Date()
                ticker.open = "Project"
                pump(window, seconds: 0.6) { ticker.tick += 1 }
                XCTAssertLessThan(Date().timeIntervalSince(started), 5, "\(theme) round \(round): opening stays quick")
                if theme == .retro {
                    XCTAssertFalse((window.childWindows ?? []).isEmpty, "\(theme): the menu panel is open")
                }
                ticker.open = nil
                pump(window, seconds: 0.1)
            }
        }
    }
}
