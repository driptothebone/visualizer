import AppKit
import SwiftUI
import XCTest
@_spi(LedgerOracle) import ClaudeVisualizerCore
import VisualizerTestSupport
@_spi(Rendering) import TicToolsTheme
@testable import ClaudeVisualizer

final class ProjectsNativeLayoutTests: XCTestCase {
    @MainActor
    private func render<V: View>(_ content: V, width: CGFloat, name: String) throws -> CGFloat {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let host = NSHostingView(rootView: content.frame(width: width).fixedSize(horizontal: false, vertical: true).padding(.vertical, 10))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: width, height: 1000), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = host // Never shown, activated or installed.
        host.setFrameSize(.init(width: width, height: 1000))
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        XCTAssertLessThanOrEqual(host.fittingSize.width, width + 0.01)
        host.setFrameSize(.init(width: width, height: host.fittingSize.height))
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        XCTAssertGreaterThan(image.pixelsHigh, 20)
        let dir = ProcessInfo.processInfo.environment["VISUALIZER_TEST_SCRATCH"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory.appendingPathComponent("projects-native-renders")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent(name + ".png"))
        return host.fittingSize.height
    }

    /// Keep the same model, tokens and absent price column. Only an actual
    /// missing rate should add a visible line to the unexpanded model row.
    @MainActor
    func testUsageReportsRendersGeminiReasonsInBothThemes() throws {
        let scratch = IsolatedDefaults("gemini-render")
        defer { scratch.remove() }
        let service = UsageReportExportService(archiveRoot: scratch.folder.appendingPathComponent("archive"))
        let period = try UsageReportPeriod.day("2026-12-01")
        for theme in VisualTheme.allCases {
            @MainActor
            func height(_ key: String, missing: Int) throws -> CGFloat {
                let totals = UsageReportTotals(totalTokens: 12_000, factCount: 1, rateMissingFacts: missing)
                let row = UsageReportRow(dimension: .model, key: key, label: key, totals: totals, measurementSources: ["fixture"])
                let model = UsageReportReadModel(
                    period: period, periodStatus: .completed, billing: .init(), authority: .additive,
                    measurementSources: ["fixture"], overall: totals,
                    sections: [.init(dimension: .model, rows: [row], truncated: false)], generatedAt: Date(timeIntervalSince1970: 1)
                )
                let snapshot = UsageLedgerRollupControl.$settings.withValue(.init(scratch.defaults)) {
                    UsageReportPresentationSnapshot(model: model, details: nil, previousSummary: nil,
                                                    sessionLabels: [:], machineLabels: [:], localMachineID: "fixture")
                }
                let view = UsageReportsView(
                    service: service, model: model, presentation: snapshot, period: period, billing: model.billing,
                    isLoading: false, isEnriching: false, failureText: nil, unavailableReason: nil,
                    onSelectGrain: { _ in }, onNavigate: { _ in }, onSelectBilling: { _ in }
                )
                .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
                .environment(\.colorScheme, theme == .standard ? .light : .dark)
                .defaultAppStorage(scratch.defaults)
                return try render(view, width: 720, name: "\(key)-\(theme.rawValue)-\(missing)")
            }
            for key in ["gemini-3.8-flash", "gemini-pro-orchestrator-neon"] {
                let baseline = try height(key, missing: 0)
                XCTAssertGreaterThan(try height(key, missing: 1), baseline, "\(key) in \(theme)")
            }
        }
    }

    @MainActor
    func testSelfHostedModelsSettingsRendersInBothThemes() throws {
        for theme in VisualTheme.allCases {
            let defaults = isolatedDefaults("self-hosted-native")
            let models: [SelfHostedModels.DetectedModel] = [
                .init(host: "inference.local", model: "default", tokens: 123456),
                .init(host: "inference.local", model: "qwen3.8-flash", tokens: 987654)]
            let view = SelfHostedNamesSettingsView(detectedModels: models, defaults: defaults, loadsLedger: false)
                .padding(12).themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
                .environment(\.colorScheme, theme == .standard ? .light : .dark)
                .background(theme == .standard ? Color.white : Color.black)
            let height = try render(view, width: 520, name: "self-hosted-\(theme.rawValue)")
            XCTAssertGreaterThan(height, 250, "real machine, model search and price fields render")
        }
    }

    @MainActor
    func testSettingsAndReportPartsAtNarrowWidthInBothThemes() throws {
        for theme in VisualTheme.allCases {
            let defaults = isolatedDefaults("projects-native")
            defaults.set(theme.rawValue, forKey: VisualTheme.defaultsKey)
            let preferences = UsageProjectPreferences(defaults: defaults)
            try preferences.createGroup("fixture-suite", repositories: ["fixture-repository-with-a-long-development-name"])
            try preferences.assign("fixture-builder-with-a-long-profile-name", to: "fixture-suite", knownRepositories: [])
            try UsageProfileArchive.setArchived("fixture-old-profile", archived: true, defaults: defaults)
            func themed<V: View>(_ view: V) -> some View {
                view.padding(.horizontal, 12)
                    .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
                    .environment(\.colorScheme, theme == .standard ? .light : .dark)
                    .defaultAppStorage(defaults)
            }
            for width in [CGFloat(360), CGFloat(520)] {
                _ = try render(themed(ProjectSettingsEditor(profiles: ["fixture-builder-with-a-long-profile-name", "fixture-missing-profile", "fixture-old-profile"], repositories: ["fixture-repository-with-a-long-development-name"], foundProfiles: ["fixture-builder-with-a-long-profile-name"], defaults: defaults)), width: width, name: "settings-\(theme.rawValue)-\(Int(width))")
            }
            let entries = (0..<12).map { index in
                UsageReportDetails.Subagent(id: "session-fixture-\(index)", startedAtMs: 1_793_000_000_000 - Int64(index) * 60_000,
                    totals: .init(totalTokens: 12345, moneyByKind: [.subscriptionAPIEquivalent: .zero]),
                    models: [.init(key: "gpt-6.1-sol", totals: .init(totalTokens: 12345))])
            }
            let collapsed = try render(themed(ProfileSubagentHistoryView(entries: entries)), width: 360, name: "subagents-\(theme.rawValue)-ten")
            let expanded = try render(themed(ProfileSubagentHistoryView(entries: entries, showAll: true)), width: 360, name: "subagents-\(theme.rawValue)-all")
            XCTAssertGreaterThan(expanded, collapsed)
            _ = try render(themed(ReportSessionLabelView(label: .init(title: "A deliberately long session title that must not squeeze the date away", subtitle: "Fixture builder"), sourceAtMs: 1_793_000_000_000)), width: 200, name: "session-date-\(theme.rawValue)")
        }
    }
}
