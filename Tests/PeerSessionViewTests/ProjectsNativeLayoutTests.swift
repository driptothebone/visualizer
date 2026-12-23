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

    /// Same model name, tokens and record count. Only a missing rate adds the
    /// line that says why the opened model has no price (#211).
    @MainActor
    func testUsageReportsRendersGeminiReasonsInBothThemes() async throws {
        let scratch = IsolatedDefaults("gemini-render")
        defer { scratch.remove() }
        let day = "2026-12-01"
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 43_200_000
        for key in ["gemini-3.8-flash", "gemini-pro-orchestrator-neon"] {
            func explorer(priced: Bool) async throws -> UsageExplorerModel {
                let folder = scratch.folder.appendingPathComponent("\(key)-\(priced)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let path = folder.appendingPathComponent("usage-ledger.db").path
                let store = try UsageLedgerStore(path: path)
                try store.registerInstallation(installationID: "fixture", machineID: "fixture", createdAtMs: 0)
                _ = try store.apply(facts: [.init(
                    installationID: "fixture", measurementSource: CLILedgerMeasurementSource.codexCLI, sourceEventID: "one", sourceRevision: 0,
                    harness: .codexCLI, childSessionID: "one", provider: "gemini", model: key, billingClass: .meteredAPI,
                    quality: .exactSourceRecorded, periodGrain: .day, dayKey: day, counts: .init(totalTokens: 12_000),
                    money: priced ? [.init(kind: .actualAPI, amount: .zero)] : [], sourceAtMs: at, observedAtMs: at)])
                store.close()
                let model = UsageExplorerModel(filter: .init([.init(.model, key)]), ledgerPath: path)
                await model.load(.period(try UsageReportPeriod.day(day)))
                XCTAssertEqual(model.page?.breakdown.total.unpricedRecords, priced ? 0 : 1)
                return model
            }
            let priced = try await explorer(priced: true), missing = try await explorer(priced: false)
            for theme in VisualTheme.allCases {
                func height(_ model: UsageExplorerModel, _ name: String) throws -> CGFloat {
                    try render(UsageExplorerView(model: model)
                        .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
                        .environment(\.colorScheme, theme == .standard ? .light : .dark)
                        .defaultAppStorage(scratch.defaults), width: 720, name: "\(key)-\(theme.rawValue)-\(name)")
                }
                XCTAssertGreaterThan(try height(missing, "missing"), try height(priced, "priced"), "\(key) in \(theme)")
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
