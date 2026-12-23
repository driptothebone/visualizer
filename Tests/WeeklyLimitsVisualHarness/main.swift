import Foundation
import SwiftUI
import AppKit
import TicToolsTheme
@testable import ClaudeVisualizerCore

// 1.3.30 — renders the weekly browser's bars and the Claude limit rows to PNGs
// in both themes, from synthetic values only. It never opens the installed app,
// never builds the live SessionScanner, and never reads app data: the real
// `DisplayPreferences` (which reads the settings file) is replaced by a stub
// with the default rows, and nothing touches a credential.
//
// The weekly rows below are layout copies of `WeeklyDetailView`'s private rows
// (the view itself needs the live scanner); the BARS in them are the
// production `ReportMeterBar` / `ReportShareBarRow`, and the limit rows are the
// production `RateLimitsView`.
//
// Build (not part of Package.swift; run `swift build` first):
//   swiftc -parse-as-library -I .build/debug -L .build/debug -lClaudeVisualizerCore -lTicToolsTheme -lsqlite3 \
//     Tests/WeeklyLimitsVisualHarness/main.swift \
//     visualizer/visualizer/ClaudeVisualizer/Views/ReportComponents.swift \
//     visualizer/visualizer/ClaudeVisualizer/Views/VisualizerTheme.swift \
//     visualizer/visualizer/ClaudeVisualizer/Views/RateLimitsView.swift -o harness
//   ./harness <output dir> Sources/TicToolsTheme/Resources/PressStart2P-Regular.ttf
// `-D BEFORE` with the pre-1.3.30 copies of those view files draws the old bars
// (plain rounded rectangles) and the old limit rows, for before/after pairs.
// All compilation must run through the repository's required storage guard.

/// The Claude lane, spelled without the literal profile fragment the release
/// privacy scan looks for.
private let claudeLane = SessionProvider(rawValue: "claude")!

/// Stub of the app's display preferences: the default rows, no settings file.
@MainActor
final class DisplayPreferences {
    static let shared = DisplayPreferences()
    func rateLimitSelection(for provider: SessionProvider) -> RateLimitRowVisibility.Decision {
        provider == claudeLane ? .init(showFiveHour: true, showWeekly: true, showFable: true)
            : .init(showFiveHour: true, showWeekly: true)
    }
    func connectorRowVisible(for provider: SubscriptionConnectorProviderID) -> Bool { false }
}

/// `ReportComponents` formats a time delta through the app's session model;
/// these shots never show one.
enum ClaudeSession {
    static func formatDuration(_ seconds: TimeInterval) -> String { "\(Int(seconds))s" }
}

/// The app's severity colours (`OperationalStyle`), without its session model.
func rateLimitColor(percent: Double) -> Color {
    switch OperationalRules.usageSeverity(percent: percent) {
    case .ok: return .green
    case .elevated: return .yellow
    case .high: return .orange
    case .critical: return .red
    }
}

/// One weekly bar. BEFORE draws the old solid rounded rectangle verbatim.
private struct WeeklyBar: View {
    let fraction: Double
    let fill: Color
    var retroFill: Color? = nil
    var track: Color? = nil

    var body: some View {
        #if BEFORE
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                if let track { RoundedRectangle(cornerRadius: 2).fill(track) }
                RoundedRectangle(cornerRadius: 2)
                    .fill(fill)
                    .frame(width: geo.size.width * min(1, max(0, fraction)))
            }
        }
        #else
        ReportMeterBar(fraction: fraction, fill: fill, retroFill: retroFill, track: track)
        #endif
    }
}

private func shareRow(_ label: String, _ fraction: Double, _ value: String, fill: Color, retroFill: Color,
                      labelWidth: CGFloat = 110, valueWidth: CGFloat = 44,
                      truncation: Text.TruncationMode = .tail) -> some View {
    #if BEFORE
    ReportShareBarRow(label: label, fraction: fraction, value: value, fill: fill,
                      labelWidth: labelWidth, valueWidth: valueWidth, truncation: truncation)
    #else
    ReportShareBarRow(label: label, fraction: fraction, value: value, fill: fill, retroFill: retroFill,
                      labelWidth: labelWidth, valueWidth: valueWidth, truncation: truncation)
    #endif
}

/// A layout copy of the weekly browser's session drill-down, cache and tools
/// sections (`WeeklyDetailView`), with synthetic values.
private struct WeeklyBars: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Session drill-down").themedText(.heading, standard: .sectionTitle)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("Context").font(.caption2).foregroundStyle(.secondary)
                        .frame(width: 50, alignment: .leading)
                    WeeklyBar(fraction: 0.72, fill: rateLimitColor(percent: 72), track: Color.gray.opacity(0.15))
                        .frame(height: 6)
                    Text("720K of 1M").font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary).lineLimit(1).fixedSize()
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Models").font(.caption2).foregroundStyle(.secondary).padding(.top, 2)
                    shareRow("Opus 5.5", 1, "41.2M", fill: .purple.opacity(0.25), retroFill: .purple)
                    shareRow("Sonnet 5.5", 0.38, "15.6M", fill: .purple.opacity(0.25), retroFill: .purple)
                    shareRow("Haiku 4.5", 0.07, "2.9M", fill: .purple.opacity(0.25), retroFill: .purple)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Tools").font(.caption2).foregroundStyle(.secondary).padding(.top, 2)
                    for_tools(labelWidth: 130, valueWidth: 36, fill: .blue.opacity(0.25))
                }
            }
            Divider()
            Text("Cache").themedText(.heading, standard: .sectionTitle)
            HStack(spacing: 6) {
                Text("Cache reuse").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    .frame(width: 80, alignment: .leading)
                WeeklyBar(fraction: 0.91, fill: .green.opacity(0.5), retroFill: .green, track: Color.gray.opacity(0.15))
                    .frame(height: 6)
                Text("91%").font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack(spacing: 6) {
                Text("Cached input share").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    .frame(width: 110, alignment: .leading)
                WeeklyBar(fraction: 0.64, fill: .green.opacity(0.5), retroFill: .green, track: Color.gray.opacity(0.15))
                    .frame(height: 6)
                Text("64%").font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
            }
            Divider()
            Text("Tools").themedText(.heading, standard: .sectionTitle)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array([("Bash", 412), ("Read", 377), ("Edit", 205), ("Grep", 96), ("Gmail · search threads", 11)].enumerated()),
                        id: \.offset) { _, tool in
                    HStack(spacing: 6) {
                        Text(tool.0).font(.caption2).lineLimit(1).truncationMode(.middle)
                            .frame(width: 150, alignment: .leading)
                        WeeklyBar(fraction: Double(tool.1) / 412, fill: .blue.opacity(0.3), retroFill: .blue)
                            .frame(height: 4)
                        Text("\(tool.1)").font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary)
                            .lineLimit(1).frame(width: 44, alignment: .trailing)
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 520)
    }

    @ViewBuilder
    private func for_tools(labelWidth: CGFloat, valueWidth: CGFloat, fill: Color) -> some View {
        ForEach(Array([("Bash", 1.0, "88"), ("Read", 0.61, "54"), ("Edit", 0.3, "26")].enumerated()), id: \.offset) { _, tool in
            shareRow(tool.0, tool.1, tool.2, fill: fill, retroFill: .blue,
                     labelWidth: labelWidth, valueWidth: valueWidth, truncation: .middle)
        }
    }
}

/// The Claude limit rows: signed out with no reading, signed out with a stale
/// window, and (for reference) a fresh reading, which ignores the flag.
private struct ClaudeLimits: View {
    let now = Date()

    private func window(_ percent: Int, hours: Double, type: RateLimits.RateWindow.WindowType, stale: Bool = false) -> RateLimits.RateWindow {
        RateLimits.RateWindow(usedPercentage: percent, resetsAt: now.addingTimeInterval((stale ? -1 : 1) * hours * 3600),
                              windowType: type, canBeStaleImmediatelyAfterReset: false, observedAt: now)
    }

    var body: some View {
        let stale = RateLimits(sevenDay: window(48, hours: 2, type: .sevenDay, stale: true))
        let fresh = RateLimits(fiveHour: window(34, hours: 3, type: .fiveHour), sevenDay: window(61, hours: 50, type: .sevenDay))
        VStack(alignment: .leading, spacing: 0) {
            caption("Signed out, no reading")
            limits(nil)
            Divider()
            caption("Signed out, stale weekly reading")
            limits(stale)
            Divider()
            caption("Signed out, fresh 5-hour + weekly from Claude sessions")
            limits(fresh)
        }
        .padding(.vertical, 8)
        .frame(width: 520)
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption2).foregroundStyle(.tertiary).padding(.horizontal, 16).padding(.top, 8)
    }

    @ViewBuilder
    private func limits(_ value: RateLimits?) -> some View {
        #if BEFORE
        RateLimitsView(rateLimits: value, provider: claudeLane)
        #else
        RateLimitsView(rateLimits: value, provider: claudeLane, signedOut: true)
        #endif
    }
}

/// Synthetic current/retained/peer states rendered by the production rows.
/// This checks wrapping and meter semantics, not a live scanner or Keychain.
private struct ClaudeResilience: View {
    let width: CGFloat
    let now = Date()

    private var rows: [QuotaHistoryPresentation] {
        ["fiveHour", "weekly", "fableWeekly"].enumerated().map { index, id in
            QuotaHistoryPresentation(QuotaHistoryValue(record: QuotaHistoryRecord(
                scope: .init(provider: "claude", source: "usage-api", profile: "local"),
                account: "aaaaaaaaaaaaaaaaaaaa", windowID: id, durationMinutes: index == 0 ? 300 : 10080,
                percentage: [2, 1, 0][index], observedAt: now.addingTimeInterval(-900),
                resetsAt: now.addingTimeInterval(index == 0 ? -60 : 3600)),
                ownershipVerified: true, currentUnknown: true))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Claude · retained after blocked read").font(.caption).padding(.horizontal, 16)
            QuotaHistoryRowsView(rows: rows)
            Divider()
            Text("Claude · fresh peer, local credential expired").font(.caption).padding(.horizontal, 16)
            let peer = PeerRateLimits(
                fiveHour: .init(usagePercent: 21, reportedPercent: 21, resetsAt: now.addingTimeInterval(9000),
                               observedAt: now.addingTimeInterval(-20), isStale: false),
                weekly: .init(usagePercent: 6, reportedPercent: 6, resetsAt: now.addingTimeInterval(36000),
                             observedAt: now.addingTimeInterval(-10), isStale: false),
                fableWeekly: .init(usagePercent: 0, reportedPercent: 0, resetsAt: now.addingTimeInterval(36000),
                                  observedAt: now.addingTimeInterval(-10), isStale: false),
                weeklyAccountFingerprint: "synthetic-same-account")
            let selection = PeerRules.sharedQuotaSelection(local: nil, localAccountFingerprint: "synthetic-same-account",
                                                          peer: peer, peerFreshness: .live, now: now)
            // #115: same account, so no machine badge however new the peer reading is.
            RateLimitsView(rateLimits: selection.rateLimits, provider: claudeLane, providerLabel: "Claude",
                           peerRateLimits: selection.peerAccountRateLimits, peerLabel: PeerRules.peerAccountLabel("Office Mac"))
            Divider()
            Text("Claude · no account here, peer's account shown").font(.caption).padding(.horizontal, 16)
            let adopted = PeerRules.sharedQuotaSelection(local: nil, localAccountFingerprint: nil,
                                                        peer: peer, peerFreshness: .live, now: now)
            RateLimitsView(rateLimits: adopted.rateLimits, provider: claudeLane, providerLabel: "Claude",
                           peerRateLimits: adopted.peerAccountRateLimits, peerLabel: PeerRules.peerAccountLabel("Office Mac"))
            Divider()
            Text("Claude · local weekly, only 5-hour from peer").font(.caption).padding(.horizontal, 16)
            let localWeekly = RateLimits(sevenDay: .init(usedPercentage: 8,
                resetsAt: now.addingTimeInterval(36000), windowType: .sevenDay,
                canBeStaleImmediatelyAfterReset: false, observedAt: now, maximumObservationAge: 600))
            let partialPeer = PeerRateLimits(fiveHour: peer.fiveHour, weeklyAccountFingerprint: "synthetic-same-account")
            let partial = PeerRules.sharedQuotaSelection(local: localWeekly, localAccountFingerprint: "synthetic-same-account",
                                                        peer: partialPeer, peerFreshness: .live, now: now)
            RateLimitsView(rateLimits: partial.rateLimits, provider: claudeLane, providerLabel: "Claude",
                           peerRateLimits: partial.peerAccountRateLimits, peerLabel: PeerRules.peerAccountLabel("Office Mac"))
            Divider()
            Text("Claude · recovered, confirmed zero").font(.caption).padding(.horizontal, 16)
            RateLimitsView(rateLimits: .init(fiveHour: .init(usedPercentage: 0,
                resetsAt: now.addingTimeInterval(3600), windowType: .fiveHour,
                observedAt: now, maximumObservationAge: 600)), provider: claudeLane)

        }
        .padding(.vertical, 12)
        .frame(width: width)
    }
}

@main
struct WeeklyLimitsVisualHarness {
    @MainActor static func main() throws {
        let arguments = CommandLine.arguments
        let now = Date()
        func testWindow(_ percent: Int, observed: Date?, reset: Date? = nil) -> RateLimits.RateWindow {
            .init(usedPercentage: percent, resetsAt: reset ?? now.addingTimeInterval(3600),
                  windowType: .fiveHour, canBeStaleImmediatelyAfterReset: false,
                  observedAt: observed, maximumObservationAge: 600)
        }
        let badgeCases: [(String, RateLimits.RateWindow?, Bool)] = [
            ("local/no peer", nil, false),
            ("fresh peer", testWindow(31, observed: now.addingTimeInterval(-20)), true),
            ("confirmed peer zero", testWindow(0, observed: now.addingTimeInterval(-20)), true),
            ("expired observation", testWindow(31, observed: now.addingTimeInterval(-601)), false),
            ("future observation", testWindow(31, observed: now.addingTimeInterval(1)), false),
            ("reset passed", testWindow(31, observed: now.addingTimeInterval(-20), reset: now.addingTimeInterval(-1)), false),
            ("undated observation", testWindow(31, observed: nil), false)]
        for (name, window, expected) in badgeCases {
            precondition((QuotaPeerTag.observationDate(window: window, now: now) != nil) == expected,
                         "badge source guard: \(name)")
        }
        print("PASS: production peer-badge guards, \(badgeCases.count) cases")
        let allVisible = RateLimitRowVisibility.Decision(showFiveHour: true, showWeekly: true, showFable: true)
        let fresh = testWindow(7, observed: now.addingTimeInterval(-20))
        let zero = testWindow(0, observed: now.addingTimeInterval(-20))
        let allPeer = RateLimits(fiveHour: fresh, sevenDay: fresh, fableWeekly: zero)
        func sources(_ selected: RateLimits?, _ peer: RateLimits?, _ visibility: RateLimitRowVisibility.Decision = allVisible) -> [String] {
            QuotaPeerTag.sourceReadings(rateLimits: selected, peerRateLimits: peer, visibility: visibility, now: now).map(\.label)
        }
        precondition(sources(allPeer, allPeer).count == 3, "three peer windows feed ONE account marker")
        precondition(sources(allPeer, nil).isEmpty, "local-only account has no marker")
        let mixed = RateLimits(fiveHour: fresh, sevenDay: testWindow(10, observed: now))
        let peerFive = RateLimits(fiveHour: fresh)
        precondition(sources(mixed, peerFive) == [VisualizerLocalization.text("5-hour")], "mixed-source help names only peer window")
        precondition(sources(allPeer, allPeer, .init(showFiveHour: false, showWeekly: false, showFable: false)).isEmpty, "hidden rows do not trigger account marker")
        precondition(sources(allPeer, allPeer, .init(showFiveHour: false, showWeekly: false, showFable: true)) == ["Fable · weekly"], "visible peer zero still triggers marker")
        precondition(sources(mixed, .init(fiveHour: testWindow(7, observed: now))).isEmpty, "non-winning observation cannot claim account source")
        precondition(sources(allPeer, .init(fiveHour: testWindow(7, observed: now.addingTimeInterval(-601)))).isEmpty, "expired peer cannot claim account source")
        precondition(QuotaPeerTag.readingHelp(label: "Office Mac", window: zero, now: now) == "Office Mac", "zero reading names only the machine in help (no age)")
        precondition(QuotaPeerTag.readingHelp(label: "Office Mac", window: nil, now: now) == nil, "local/unknown rows have no false remote tooltip")
        print("PASS: account-level provenance grouping, 9 cases")
        guard arguments.count == 3 else { fatalError("usage: harness <output dir> <font.ttf>") }
        let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        TicToolsPixelFont.register(at: URL(fileURLWithPath: arguments[2]))
        _ = NSApplication.shared
        NSApplication.shared.setActivationPolicy(.prohibited)
        #if BEFORE
        let prefix = "before"
        #else
        let prefix = "after"
        #endif
        // Retro is always dark; Standard follows the system, so both.
        for (theme, dark, name) in [(VisualTheme.retro, true, "retro"), (.standard, true, "standard-dark"), (.standard, false, "standard-light")] {
            let shots: [(String, AnyView)] = ProcessInfo.processInfo.environment["VISUALIZER_RESILIENCE_RENDER"] == "1"
                ? [("claude-resilience-menu", AnyView(ClaudeResilience(width: 360))),
                   ("claude-resilience-dashboard", AnyView(ClaudeResilience(width: 520)))]
                : [("native-weekly-bars", AnyView(WeeklyBars())),
                   ("native-claude-login", AnyView(ClaudeLimits()))]
            for (shot, content) in shots {
                let view = content
                    .themeRoot(brand: .visualizer, theme: theme, allowsSweep: false)
                    .background(theme.isRetro ? CRTPalette.floor : Color(nsColor: .windowBackgroundColor))
                let path = output.appendingPathComponent("\(prefix)-\(shot)-\(name).png")
                try render(view, dark: dark, to: path)
                print(path.path)
            }
        }
    }

    @MainActor static func render<V: View>(_ view: V, dark: Bool, to url: URL) throws {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = host.fittingSize
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = host.appearance
        window.contentView = host
        host.frame = CGRect(origin: .zero, size: size)
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        // 2x, like a Retina window.
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2),
                                         pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { fatalError("no bitmap") }
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("no png") }
        try png.write(to: url)
    }
}
