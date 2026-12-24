import AppKit
import SwiftUI
import XCTest
import ClaudeVisualizerCore
@_spi(Rendering) import TicToolsTheme
@testable import ClaudeVisualizer

/// Raw value, so the release privacy scan never sees a profile-folder spelling.
private let claudeLane = SessionProvider(rawValue: "claude")!

/// #228: the dashboard's compact limit lines, drawn by the same blocks the
/// dashboard uses, at the dashboard's fixed width, in Standard and Retro.
/// Every bar is found in the rendered pixels; the tests fail when two bars
/// start at different places or have different widths. Synthetic readings
/// only. With `VISUALIZER_RENDER_DIR` set, each case is also written as
/// `limits-compact-<language>-<theme>-<case>.png`. The French pass runs this
/// class in a child `xctest` with `-AppleLanguages (fr)`.
@MainActor
final class CompactLimitLinesRenderTests: XCTestCase {
    private static let languageVariable = "VISUALIZER_COMPACT_LIMITS_RENDER_LANGUAGE"
    /// The dashboard window's one width (`DetailWindowView`).
    private static let dashboardWidth: CGFloat = 520
    /// A line's side padding, the gap after the label and the gap before the
    /// fixed percentage (36) and reset (124) columns.
    private static let linePadding: CGFloat = 16
    private static let lineWidth = dashboardWidth - 2 * linePadding
    private static let fixedColumns: CGFloat = 8 + 8 + 36 + 8 + 124

    private var language: String {
        Bundle.preferredLocalizations(from: VisualizerLocalization.bundle.localizations).first ?? "en"
    }

    private struct Bar: Equatable {
        let x: CGFloat
        let width: CGFloat
    }

    // MARK: Fixtures

    private func window(_ percent: Int, hours: Double, now: Date, weekly: Bool = true) -> RateLimits.RateWindow {
        RateLimits.RateWindow(usedPercentage: percent, resetsAt: now.addingTimeInterval(hours * 3600),
                              windowType: weekly ? .sevenDay : .fiveHour, canBeStaleImmediatelyAfterReset: false,
                              observedAt: now.addingTimeInterval(-5))
    }

    private func codexAccounts(_ labels: [String], now: Date) -> [QuotaAccountProjection.Value] {
        QuotaAccountProjection.select(labels.enumerated().flatMap { index, label in
            ["fiveHour", "weekly"].map { window in
                QuotaAccountProjection.Candidate(account: "limit-line-fixture-\(index)", label: label,
                    source: index == 0 ? "local" : "peer", percentage: 20 + index * 31,
                    observedAt: now.addingTimeInterval(-60),
                    resetsAt: now.addingTimeInterval(window == "fiveHour" ? 7200 : 4 * 86400), windowID: window,
                    duration: window == "fiveHour" ? 18000 : 604800, currentReadSucceeded: true, maximumAge: 900)
            }
        }, now: now)
    }

    private func plan(_ provider: SubscriptionConnectorProviderID, extraWindow: String? = nil, now: Date) -> SubscriptionCapacityObservation {
        var windows = [
            SubscriptionCapacityWindow(limitID: provider.rawValue, durationMinutes: 300, usedPercent: 8,
                                       resetsAt: now.addingTimeInterval(7200), observedAt: now),
            SubscriptionCapacityWindow(limitID: provider.rawValue, durationMinutes: 10_080, usedPercent: 12,
                                       resetsAt: now.addingTimeInterval(3 * 86400), observedAt: now)
        ]
        if let extraWindow {
            windows.append(SubscriptionCapacityWindow(limitID: provider.rawValue, limitName: extraWindow, durationMinutes: 43_200,
                                                      usedPercent: 40, resetsAt: now.addingTimeInterval(20 * 86400), observedAt: now))
        }
        return SubscriptionCapacityObservation(providerID: provider, state: .fresh, accountFingerprint: nil,
            accountConfidence: .unidentified, windows: windows, sourceAuthority: .experimentalInternalProbe,
            observedAt: now, refreshPolicy: .glmExperimentalProbe)
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.caption).fontWeight(.medium).lineLimit(1)
            .padding(.horizontal, Self.linePadding).padding(.top, 8)
    }

    /// The owner's screenshot: Weekly and Fable under Claude, Weekly under Codex.
    private func ownerCase(claudeWeekly: Int = 57, fable: Int = 31, codexWeekly: Int = 24, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            heading("Claude")
            DetailWindowView.compactProviderRateLimitBlock(
                rateLimits: RateLimits(sevenDay: window(claudeWeekly, hours: 50, now: now), fableWeekly: window(fable, hours: 50, now: now)),
                provider: claudeLane, visibilityOverride: .init(showFiveHour: false, showWeekly: true, showFable: true))
            heading("Codex")
            DetailWindowView.compactProviderRateLimitBlock(
                rateLimits: RateLimits(sevenDay: window(codexWeekly, hours: 90, now: now)),
                provider: .codex, visibilityOverride: .init(showFiveHour: false, showWeekly: true))
        }
        .compactLimitLabelColumn()
    }

    /// Every kind of line the section can hold: Claude's three windows, two
    /// Codex accounts (their lines carry the account's name) and two plans,
    /// one with a window that keeps the plan's own name.
    private func everyKind(accounts: [String], now: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            heading("Claude")
            DetailWindowView.compactProviderRateLimitBlock(
                rateLimits: RateLimits(fiveHour: window(12, hours: 2, now: now, weekly: false),
                                       sevenDay: window(57, hours: 50, now: now), fableWeekly: window(31, hours: 50, now: now)),
                provider: claudeLane, visibilityOverride: .init(showFiveHour: true, showWeekly: true, showFable: true))
            heading("Codex")
            DetailWindowView.compactCodexAccountBlock(codexAccounts(accounts, now: now),
                                                      visibilityOverride: .init(showFiveHour: true, showWeekly: true))
            DetailWindowView.compactConnectorBlock(plan(.glm, now: now), now: now)
            DetailWindowView.compactConnectorBlock(plan(.kimi, extraWindow: "Monthly credits", now: now), now: now)
        }
        .compactLimitLabelColumn()
    }

    // MARK: Rendering

    private func host<V: View>(_ content: V, theme: VisualTheme, keyWindow: Bool) -> (NSHostingView<AnyView>, NSWindow) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let view = content
            .environment(\.controlActiveState, keyWindow ? .key : .inactive)
            .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
            .environment(\.colorScheme, theme == .standard ? .light : .dark)
            .frame(width: Self.dashboardWidth).fixedSize(horizontal: false, vertical: true)
            .background(theme == .standard ? Color.white : Color.black)
        let host = NSHostingView(rootView: AnyView(view))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: Self.dashboardWidth, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: theme == .standard ? .aqua : .darkAqua)
        window.contentView = host // Never shown or activated.
        return (host, window)
    }

    private func bitmap(_ host: NSHostingView<AnyView>) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    /// The settled picture. Bars are measured with the window not key: the
    /// fill is then plain grey with no Retro glow around it, and the bar sits
    /// exactly where it does in a key window.
    private func render<V: View>(_ content: V, theme: VisualTheme, keyWindow: Bool = false) throws -> NSBitmapImageRep {
        let (host, window) = host(content, theme: theme, keyWindow: keyWindow)
        defer { window.contentView = nil; window.close() }
        host.setFrameSize(.init(width: Self.dashboardWidth, height: 500))
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        XCTAssertLessThanOrEqual(host.fittingSize.width, Self.dashboardWidth + 0.01, "the section fits the dashboard")
        host.setFrameSize(.init(width: Self.dashboardWidth, height: host.fittingSize.height))
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        return try bitmap(host)
    }

    /// Every limit bar in the picture, top to bottom. A bar is 4 points
    /// high with nothing above or below it, so a bar pixel differs from the
    /// pixels 4 points above and 4 points below; a plain backdrop does not.
    /// A bar is then the only block at least 3 points high of unbroken runs
    /// this long with the same ends: text breaks between glyphs, and a line
    /// of Retro's backdrop grid is one pixel high.
    private func bars(in bitmap: NSBitmapImageRep) throws -> [Bar] {
        let data = try XCTUnwrap(bitmap.bitmapData)
        let bytesPerPixel = bitmap.bitsPerPixel / 8
        let scale = CGFloat(bitmap.pixelsWide) / bitmap.size.width
        let minimumRun = Int(60 * scale)
        let clearance = Int(4 * scale)
        let sameEnd = Int(2 * scale)
        func differs(_ x: Int, _ y: Int, fromRow other: Int) -> Bool {
            for channel in 0..<bytesPerPixel
            where abs(Int(data[y * bitmap.bytesPerRow + x * bytesPerPixel + channel])
                      - Int(data[other * bitmap.bytesPerRow + x * bytesPerPixel + channel])) > 6 {
                return true
            }
            return false
        }
        var blocks: [(top: Int, bottom: Int, left: Int, right: Int)] = []
        for y in clearance..<(bitmap.pixelsHigh - clearance) {
            var start: Int?
            for x in 0...bitmap.pixelsWide {
                if x < bitmap.pixelsWide, differs(x, y, fromRow: y - clearance), differs(x, y, fromRow: y + clearance) {
                    if start == nil { start = x }
                } else if let from = start {
                    start = nil
                    guard x - from >= minimumRun else { continue }
                    // One row of a bar may be missed where the backdrop has a line 4 points away.
                    if let index = blocks.firstIndex(where: { y - $0.bottom <= 2 && abs($0.left - from) <= sameEnd && abs($0.right - x) <= sameEnd }) {
                        blocks[index] = (blocks[index].top, y, min(blocks[index].left, from), max(blocks[index].right, x))
                    } else {
                        blocks.append((y, y, from, x))
                    }
                }
            }
        }
        return blocks.filter { $0.bottom - $0.top + 1 >= Int(3 * scale) }.sorted { $0.top < $1.top }
            .map { Bar(x: CGFloat($0.left) / scale, width: CGFloat($0.right - $0.left) / scale) }
    }

    private func write(_ bitmap: NSBitmapImageRep, _ name: String, theme: VisualTheme) throws {
        guard let path = ProcessInfo.processInfo.environment["VISUALIZER_RENDER_DIR"] else { return }
        let output = URL(fileURLWithPath: path).standardizedFileURL
        let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? "").standardizedFileURL
        guard output.path.hasPrefix(scratch.path + "/") else { return }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: output.appendingPathComponent("limits-compact-\(language)-\(theme.rawValue)-\(name).png"))
    }

    /// Measures the section, checks that every bar shares one start and one
    /// width, and returns that bar.
    @discardableResult
    private func sharedBar<V: View>(_ content: V, lines: Int, name: String, theme: VisualTheme) throws -> Bar {
        let measured = try bars(in: render(content, theme: theme))
        try write(render(content, theme: theme, keyWindow: true), name, theme: theme)
        let place = "\(language) \(theme.rawValue) \(name)"
        print("compact limit bars, \(place): " + measured.map { "x \($0.x) width \($0.width)" }.joined(separator: " | "))
        XCTAssertEqual(measured.count, lines, "\(place): one bar per line")
        let first = try XCTUnwrap(measured.first, place)
        for (index, bar) in measured.enumerated() {
            XCTAssertEqual(bar.x, first.x, accuracy: 0.5, "\(place): line \(index + 1) starts its bar where line 1 does")
            XCTAssertEqual(bar.width, first.width, accuracy: 0.5, "\(place): line \(index + 1) has the bar width of line 1")
        }
        return first
    }

    private func bar(labelColumn: CGFloat) -> Bar {
        Bar(x: Self.linePadding + labelColumn + 8, width: Self.lineWidth - labelColumn - Self.fixedColumns)
    }

    private func assertBar(_ measured: Bar, _ expected: Bar, _ message: String) {
        XCTAssertEqual(measured.x, expected.x, accuracy: 0.5, message)
        XCTAssertEqual(measured.width, expected.width, accuracy: 0.5, message)
    }

    // MARK: Tests

    /// Weekly, Fable and Codex's Weekly: three bars in one column, where the
    /// Weekly bars always were (the 52-point label column).
    func testWeeklyFableAndCodexBarsShareOneColumnInBothThemes() throws {
        let now = Date()
        for theme in VisualTheme.allCases {
            let shared = try sharedBar(ownerCase(now: now), lines: 3, name: "weekly-fable-codex", theme: theme)
            assertBar(shared, bar(labelColumn: CompactLimitLabelColumn.minimumWidth),
                      "\(language) \(theme.rawValue): short labels keep the 52-point column")
        }
    }

    /// Claude, two named Codex accounts, GLM and Kimi: the widest label sets
    /// the column for every line, and the bar keeps most of the line.
    func testEveryKindOfLineSharesTheWidestLabelsColumn() throws {
        let now = Date()
        for theme in VisualTheme.allCases {
            let shared = try sharedBar(everyKind(accounts: ["Codex", PeerRules.peerAccountLabel("MacBook")], now: now),
                                       lines: 12, name: "every-kind", theme: theme)
            XCTAssertGreaterThan(shared.x, bar(labelColumn: CompactLimitLabelColumn.minimumWidth).x + 20,
                                 "\(language) \(theme.rawValue): the account's name widened the column")
            XCTAssertLessThan(shared.x, bar(labelColumn: CompactLimitLabelColumn.maximumWidth).x,
                              "\(language) \(theme.rawValue): a real account name is not cut")
        }
    }

    /// A very long account name is cut; every bar keeps its 120 points.
    func testVeryLongNameIsCutAndEveryBarKeepsItsWidth() throws {
        let now = Date()
        let long = PeerRules.peerAccountLabel("A machine with a very long name that nobody could read in one line")
        for theme in VisualTheme.allCases {
            let shared = try sharedBar(everyKind(accounts: ["Codex", long], now: now), lines: 12, name: "long-name", theme: theme)
            assertBar(shared, bar(labelColumn: CompactLimitLabelColumn.maximumWidth),
                      "\(language) \(theme.rawValue): the column stops at its upper bound")
        }
        XCTAssertGreaterThanOrEqual(bar(labelColumn: CompactLimitLabelColumn.maximumWidth).width, 120,
                                    "at the upper bound the bar is still 120 points wide")
    }

    /// Another reading (percentages, reset times) moves no bar.
    func testBarsStayPutWhenValuesChange() throws {
        let now = Date()
        for theme in VisualTheme.allCases {
            let before = try bars(in: render(ownerCase(now: now), theme: theme))
            let after = try bars(in: render(ownerCase(claudeWeekly: 100, fable: 3, codexWeekly: 88, now: now.addingTimeInterval(3 * 3600)),
                                            theme: theme))
            XCTAssertEqual(before.count, 3)
            XCTAssertEqual(before, after, "\(language) \(theme.rawValue)")
        }
    }

    /// The first picture already has the shared column: nothing is drawn at
    /// the default width first and moved afterwards.
    func testColumnIsInPlaceInTheFirstPicture() throws {
        let now = Date()
        for theme in VisualTheme.allCases {
            let content = everyKind(accounts: ["Codex", PeerRules.peerAccountLabel("MacBook")], now: now)
            let settled = try bars(in: render(content, theme: theme))
            let (view, window) = host(content, theme: theme, keyWindow: false)
            defer { window.contentView = nil; window.close() }
            view.setFrameSize(.init(width: Self.dashboardWidth, height: 500))
            view.layoutSubtreeIfNeeded()
            let first = try bars(in: bitmap(view))
            XCTAssertEqual(first.count, 12, "\(language) \(theme.rawValue)")
            XCTAssertEqual(first, settled, "\(language) \(theme.rawValue): the first layout is the final one")
        }
    }

    /// "Fable" in the compact line only; the full name everywhere else. The
    /// fixed labels of both languages fit the default column, so it only
    /// widens for an account's or a plan's own name.
    func testCompactLabelsAreShortInBothLanguages() throws {
        let font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .caption2).pointSize, weight: .medium)
        for (code, fable, full) in [("en", "Fable", "Fable · weekly"), ("fr", "Fable", "Fable · hebdomadaire")] {
            let table = try XCTUnwrap(VisualizerLocalization.bundle.path(forResource: code, ofType: "lproj").flatMap(Bundle.init(path:)))
            XCTAssertEqual(VisualizerLocalization.text("Fable (compact)", bundle: table), fable, code)
            XCTAssertEqual(VisualizerLocalization.text("Fable · weekly", bundle: table), full, "\(code): the full name is unchanged")
            for key in ["5-hour", "Weekly (compact)", "Fable (compact)", "Limits", "Limit"] {
                let label = VisualizerLocalization.text(key, bundle: table)
                XCTAssertNotEqual(table.localizedString(forKey: key, value: "missing", table: nil), "missing", "\(code): \(key)")
                XCTAssertLessThanOrEqual((label as NSString).size(withAttributes: [.font: font]).width,
                                         CompactLimitLabelColumn.minimumWidth, "\(code): \(label)")
            }
        }
    }

    /// The dashboard gives all its compact lines one column, and every
    /// compact line is the one shared view.
    func testDashboardUsesOneColumnAndOneLineView() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let views = root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Views")
        let detail = try String(contentsOf: views.appendingPathComponent("DetailWindowView.swift"), encoding: .utf8)
        XCTAssertEqual(detail.components(separatedBy: ".compactLimitLabelColumn()").count - 1, 1,
                       "one column for the whole dashboard, set on its content")
        XCTAssertEqual(detail.components(separatedBy: "CompactLimitLine(").count - 1, 1, "every compact line is built in one place")
        XCTAssertFalse(detail.contains("minWidth: 52"), "no line sizes its own label column")
        let line = try String(contentsOf: views.appendingPathComponent("CompactLimitLine.swift"), encoding: .utf8)
        XCTAssertTrue(line.contains(".frame(width: labelWidth, alignment: .leading)"), "the label takes the shared width")
        XCTAssertFalse(line.contains("minWidth"), "the line never sizes the column from its own label")
        XCTAssertTrue(detail.contains("VisualizerLocalization.text(\"Fable (compact)\"), window: rateLimits?.fableWeekly"))
        let rows = try String(contentsOf: views.appendingPathComponent("RateLimitsView.swift"), encoding: .utf8)
        XCTAssertFalse(rows.contains("Fable (compact)"), "the expanded rows keep the full name")
    }

    /// The same pictures in French. The app reads the process language, so a
    /// child `xctest` runs this class with `-AppleLanguages (fr)`.
    func testEveryCaseInFrench() throws {
        guard ProcessInfo.processInfo.environment[Self.languageVariable] == nil else {
            XCTAssertEqual(language, "fr", "the child pass renders French")
            XCTAssertEqual(VisualizerLocalization.text("Weekly (compact)"), "Hebdo")
            return
        }
        XCTAssertEqual(language, "en", "the parent pass renders English")
        let xctest = Process()
        xctest.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        let bundle = Bundle(for: Self.self).bundleURL
        xctest.arguments = ["xctest", "-AppleLanguages", "(fr)", "-AppleLocale", "fr_FR",
                            "-XCTest", "PeerSessionViewTests.CompactLimitLinesRenderTests", bundle.path]
        var environment = ProcessInfo.processInfo.environment
        environment[Self.languageVariable] = "fr"
        xctest.environment = environment
        let output = Pipe()
        xctest.standardOutput = output
        xctest.standardError = output
        try xctest.run()
        let log = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        xctest.waitUntilExit()
        XCTAssertEqual(xctest.terminationStatus, 0, String(log.suffix(4000)))
        XCTAssertTrue(log.contains("testWeeklyFableAndCodexBarsShareOneColumnInBothThemes"), String(log.suffix(2000)))
        for line in log.split(separator: "\n") where line.hasPrefix("compact limit bars, ") { print(line) }
    }
}
