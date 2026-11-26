import Foundation
import SwiftUI
import TicToolsTheme
import AppKit
import ClaudeVisualizerCore

// Renders the production `UsageAnalyticsView` (and its model) to PNGs in both
// themes, inside the dashboard's section stack, from a usage-history document.
// It never opens the installed app, never builds the live SessionScanner (which
// would write app state), and reads only the document path it is given.
//
// Build (not part of Package.swift — it compiles app view files directly):
//   swiftc -parse-as-library -I <core module dir> -L <core lib dir> -lClaudeVisualizerCore -lTicToolsTheme \
//     Tests/AnalyticsVisualHarness/main.swift \
//     visualizer/visualizer/ClaudeVisualizer/Views/UsageAnalyticsView.swift \
//     visualizer/visualizer/ClaudeVisualizer/Views/VisualizerTheme.swift -o harness
//   ./harness <output dir> <usage-history.json|--hover-regression> <font.ttf>
// SwiftPM's Xcode backend instead emits the module and ClaudeVisualizerCore.o
// in .build/out/Products/Debug; link that object with -lsqlite3 (no -lCore).
// All compilation must run through the repository's required storage guard.

enum UsageHistoryPublisher {
    nonisolated static var liveFileURL: URL { URL(fileURLWithPath: "/nonexistent/usage-history.json") }
}

/// Verbatim copy of `DetailWindowView.providerHeaderRow` (private there): the
/// one header/chevron row every dashboard section uses.
private struct SectionHeader: View {
    let title: String
    let isExpanded: Bool
    let summary: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 10)
            Text(title)
                .themedText(.heading, standard: .sectionTitle)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 8)
            Text(summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 16)
    }
}

/// The dashboard's lower section stack, in production order: … → Blob World
/// → Analytics → Usage reports.
private struct DashboardTail: View {
    let model: UsageAnalyticsModel
    let expanded: Bool
    let hover: Int?
    let showTable: Bool
    var openMenu: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "OpenCode", isExpanded: false, summary: "1 session").hudBrackets()
            Divider()
            SectionHeader(title: "Blob World", isExpanded: false, summary: "14 blobs").hudBrackets()
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                SectionHeader(title: "Analytics", isExpanded: expanded, summary: model.summary)
                if expanded {
                    UsageAnalyticsView(model: model, hoverIndex: hover, showTable: showTable, openMenu: openMenu)
                        .padding(.bottom, 12)
                }
            }
            .hudBrackets()
            Divider()
            SectionHeader(title: "Usage reports", isExpanded: false, summary: "Week 40 · Sep 29 – Oct 5").hudBrackets()
            Spacer(minLength: 8)
        }
        .frame(width: 520)
    }
}

@main
struct AnalyticsVisualHarness {
    @MainActor static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 4 else { fatalError("usage: harness <output dir> <usage-history.json|--hover-regression> <font.ttf>") }
        let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        // Like the app: "This Mac" names itself (round 4).
        let hoverRegression = arguments[2] == "--hover-regression"
        let analytics = try DesktopUsageAnalytics(data: hoverRegression ? manyModelFixture()
            : Data(contentsOf: URL(fileURLWithPath: arguments[2])),
                                                  localMachineName: hoverRegression ? "Fixture Mac" : Host.current().localizedName)
        TicToolsPixelFont.register(at: URL(fileURLWithPath: arguments[3]))
        _ = NSApplication.shared
        NSApplication.shared.setActivationPolicy(.prohibited)

        typealias S = DesktopUsageAnalytics.Selection
        let now = hoverRegression ? ISO8601DateFormatter().date(from: "2026-10-04T12:00:00Z")! : Date()
        // (name, selection, expanded, hover column (negative = from the end;
        // `busiest` = the tallest column), table, open Retro menu)
        let busiest = Int.min
        var shots: [(String, S, Bool, Int?, Bool, String?)] = [
            ("collapsed", S(), false, nil, false, nil),
            ("expanded-7d-hover", S(), true, -2, false, nil),
            ("30d-tokens-model-hover", S(range: .thirtyDays, metric: .tokens, dimension: .model), true, -6, false, nil),
            ("all-weekly-tool-hover", S(range: .all, grain: .week, dimension: .tool), true, 3, false, nil),
            ("this-month-spend-billing", S(range: .month, metric: .spend, dimension: .billing), true, nil, false, nil),
            ("this-mac-30d-table", S(range: .thirtyDays, machine: analytics.machineOptions.first { $0.label.hasPrefix("This Mac") }?.key),
             true, nil, true, nil),
            // Round 3: Today / Yesterday hour by hour, and the Retro menus open.
            ("today-hourly-hover", S(range: .today), true, busiest, false, nil),
            ("yesterday-hourly-tool-table", S(range: .yesterday, dimension: .tool), true, busiest, true, nil),
            ("today-hourly-tokens-model", S(range: .today, metric: .tokens, dimension: .model), true, nil, false, nil),
            ("menu-range-open", S(), true, nil, false, "Range"),
            ("menu-show-open", S(), true, nil, false, "Show"),
            ("menu-groupby-open", S(), true, nil, false, "Group by"),
            ("menu-machine-open", S(), true, nil, false, "Machine"),
            ("menu-tool-open", S(), true, nil, false, "Tool"),
            ("menu-profile-open", S(), true, nil, false, "Profile"),
        ]
        if hoverRegression {
            shots = [DesktopUsageAnalytics.Grain.week, .month].flatMap { grain -> [(String, S, Bool, Int?, Bool, String?)] in
                let selection = S(range: .all, grain: grain, dimension: .model)
                return [("all-\(grain.rawValue)-model-nohover", selection, true, nil, false, nil),
                        ("all-\(grain.rawValue)-model-first-hover", selection, true, 0, false, nil),
                        ("all-\(grain.rawValue)-model-last-hover", selection, true, -1, false, nil)]
            }
        }
        for theme in [VisualTheme.retro, .standard] {
            for (name, selection, expanded, hover, table, menu) in shots {
                let model = UsageAnalyticsModel(fixture: analytics, selection: selection, clock: { now })
                let stacks = model.presentation?.stacks ?? []
                let tallest = stacks.indices.max { stacks[$0].total < stacks[$1].total }
                let column = hover.flatMap { $0 == busiest ? tallest : ($0 < 0 ? stacks.count + $0 : $0) }
                let view = DashboardTail(model: model, expanded: expanded, hover: column, showTable: table, openMenu: menu)
                    .themeRoot(brand: .visualizer, theme: theme, allowsSweep: false)
                    .background(theme.isRetro ? CRTPalette.floor : Color(nsColor: .windowBackgroundColor))
                let path = output.appendingPathComponent("\(theme.rawValue)-\(name).png")
                try render(view, dark: theme.isRetro, to: path)
                print(path.path)
            }
        }
    }

    /// Deterministic, synthetic 18-model history; never reads the owner's ledger.
    /// Pass --hover-regression instead of a document path to render both edge
    /// hovers and matching no-hover frames for Week and Month in both themes.
    static func manyModelFixture() throws -> Data {
        let models = (0..<18).map { i in
            ["key": "model-\(i)", "label": "Example model \(i + 1)", "slot": i % 7] as [String: Any]
        }
        let rows = (0..<18).map { i in [i, (18 - i) * 1_250_000, (18 - i) * 1_000] }
        let total = [rows.reduce(0) { $0 + $1[1] }, rows.reduce(0) { $0 + $1[2] }]
        let days = ["2026-07-27", "2026-08-03", "2026-10-04"].map {
            ["day": $0, "total": total, "model": rows] as [String: Any]
        }
        return try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "generator": "visualizer.usage-history", "accountingZone": "UTC",
            "metrics": ["apiPriceMicros", "tokens"],
            "firstDay": "2026-07-27", "lastDay": "2026-10-04",
            "dimensions": ["model": ["series": models]], "days": days, "weeks": []
        ])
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
        print("Rendered \(Int(size.width))×\(Int(size.height))pt")
    }
}
