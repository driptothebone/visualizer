import AppKit
import SwiftUI
import XCTest
import ClaudeVisualizerCore
@_spi(Rendering) import TicToolsTheme
@testable import ClaudeVisualizer

final class CodexQuotaRowsTests: XCTestCase {
    private let both = RateLimitRowVisibility.Decision(showFiveHour: true, showWeekly: true)

    private func values(accounts: Int, current: Bool, now: Date, percentage: Int = 42) -> [QuotaAccountProjection.Value] {
        QuotaAccountProjection.select((0..<accounts).flatMap { account in
            ["fiveHour", "weekly"].map { window in
                QuotaAccountProjection.Candidate(account: "quota-fixture-\(account)", label: accounts == 1 ? "Codex" : "Account \(account + 1)",
                    source: account == 0 ? "local" : "peer", percentage: percentage,
                    observedAt: now.addingTimeInterval(-240), resetsAt: now.addingTimeInterval(window == "fiveHour" ? 7200 : 432000),
                    windowID: window, duration: window == "fiveHour" ? 18000 : 604800,
                    currentReadSucceeded: current, maximumAge: 900)
            }
        }, now: now)
    }

    @MainActor
    private func render<V: View>(_ content: V, theme: VisualTheme, width: CGFloat, name: String) throws -> (Data, CGFloat) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let view = content
            .environment(\.controlActiveState, .key)
            .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
            .environment(\.colorScheme, theme == .standard ? .light : .dark)
            .frame(width: width).fixedSize(horizontal: false, vertical: true)
            .background(theme == .standard ? Color.white : Color.black)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: width, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = host
        host.setFrameSize(.init(width: width, height: 500))
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        XCTAssertLessThanOrEqual(host.fittingSize.width, width + 0.01)
        host.setFrameSize(.init(width: width, height: host.fittingSize.height))
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertGreaterThan(bitmap.pixelsHigh, 20)
        if let path = ProcessInfo.processInfo.environment["VISUALIZER_TEST_SCRATCH"] {
            let directory = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
        }
        let bytes = try XCTUnwrap(bitmap.bitmapData)
        var pixels = Data()
        for row in 0..<bitmap.pixelsHigh {
            pixels.append(bytes.advanced(by: row * bitmap.bytesPerRow), count: bitmap.pixelsWide * bitmap.bitsPerPixel / 8)
        }
        XCTAssertGreaterThan(Set(pixels).count, 2)
        return (pixels, host.fittingSize.height)
    }

    @MainActor
    func testCodexCurrentRowsArePixelIdenticalToClaudeRowsInBothThemesAndDensities() throws {
        let now = Date()
        let fixtures = values(accounts: 1, current: true, now: now)
        let limits = RateLimits(fiveHour: .init(usedPercentage: 42, resetsAt: fixtures.first { $0.windowID == "fiveHour" }!.resetsAt,
                                              windowType: .fiveHour, canBeStaleImmediatelyAfterReset: false, observedAt: now),
                                sevenDay: .init(usedPercentage: 42, resetsAt: fixtures.first { $0.windowID == "weekly" }!.resetsAt,
                                               windowType: .sevenDay, canBeStaleImmediatelyAfterReset: false, observedAt: now))
        for theme in VisualTheme.allCases {
            for width in [CGFloat(320), CGFloat(900)] {
                let codex = try render(CodexQuotaAccountsView(values: fixtures, visibilityOverride: both), theme: theme, width: width, name: "codex-\(theme.rawValue)-\(Int(width))-current-one")
                let claude = try render(RateLimitsView(rateLimits: limits, provider: .claude, visibilityOverride: both), theme: theme, width: width, name: "claude-\(theme.rawValue)-\(Int(width))-current-one")
                XCTAssertEqual(codex.1, claude.1, "same row height and padding")
                XCTAssertEqual(codex.0, claude.0, "decoded RGBA pixel parity, not PNG metadata")
            }
        }
    }

    /// 1.5.2: collapsed Codex uses Claude's compact column labels and the same
    /// visibility as the expanded rows (alert floor still forces a row on).
    func testCompactCodexLinesShareClaudeLabelsAndVisibility() {
        let now = Date()
        let one = values(accounts: 1, current: true, now: now)
        let five = one.first { $0.windowID == "fiveHour" }!
        let weekly = one.first { $0.windowID == "weekly" }!
        XCTAssertEqual(CodexQuotaAccountsView.compactLabel(five, multipleAccounts: false), VisualizerLocalization.text("5-hour"))
        XCTAssertEqual(CodexQuotaAccountsView.compactLabel(weekly, multipleAccounts: false), VisualizerLocalization.text("Weekly (compact)"))
        let two = values(accounts: 2, current: true, now: now)
        XCTAssertTrue(CodexQuotaAccountsView.compactLabel(two[0], multipleAccounts: true).hasPrefix(two[0].label + " · "))
        let none = RateLimitRowVisibility.Decision(showFiveHour: false, showWeekly: false)
        XCTAssertFalse(CodexQuotaAccountsView.isVisible(five, selection: none, now: now))
        XCTAssertTrue(CodexQuotaAccountsView.isVisible(five, selection: both, now: now))
        let alert = values(accounts: 1, current: true, now: now, percentage: 99).first { $0.windowID == "fiveHour" }!
        XCTAssertTrue(CodexQuotaAccountsView.isVisible(alert, selection: none, now: now))
    }

    @MainActor
    func testQuotaAccountMatrixAndLastKnownPercentagesRenderWithoutAnotherSourceLine() throws {
        let now = Date()
        for theme in VisualTheme.allCases {
            for width in [CGFloat(320), CGFloat(900)] {
                for accounts in [1, 2] {
                    for current in [true, false] {
                        let fixtures = values(accounts: accounts, current: current, now: now)
                        let result = try render(CodexQuotaAccountsView(values: fixtures, visibilityOverride: both), theme: theme, width: width,
                                                name: "codex-\(theme.rawValue)-\(Int(width))-\(current ? "current" : "stale")-\(accounts)")
                        let changed = try render(CodexQuotaAccountsView(values: values(accounts: accounts, current: current, now: now, percentage: 75), visibilityOverride: both), theme: theme, width: width,
                                                 name: "codex-\(theme.rawValue)-\(Int(width))-\(current ? "current" : "stale")-\(accounts)-75")
                        XCTAssertNotEqual(result.0, changed.0, "current and retained percentages both really draw")
                        XCTAssertEqual(CodexQuotaAccountsView.rowLabel(fixtures[0], multipleAccounts: accounts > 1), accounts == 1 ? "5-hour" : "Account 1 · 5-hour")
                        XCTAssertTrue(CodexQuotaAccountsView.readingHelp(fixtures[0], now: now).contains(current ? "This Mac" : "Last known"))
                    }
                }
            }
        }
    }
}
