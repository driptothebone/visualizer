import AppKit
import SwiftUI
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
import VisualizerTestSupport
@_spi(Rendering) import TicToolsTheme
@testable import ClaudeVisualizer

/// #211: the Usage reports breakdown on a small invented ledger: what the
/// screen's model publishes, and what the real views draw. No window is shown.
@MainActor
final class UsageExplorerViewTests: XCTestCase {
    private var root: URL!
    private var path: String { root.appendingPathComponent("usage-ledger.db").path }
    private let october = UsageDrilldownRange.days(from: "2026-10-01", to: "2026-10-31")
    private static let longProject = "a-project-with-a-very-long-name-that-never-fits-into-one-narrow-column"

    override func setUp() async throws {
        let physical = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(physical) }
        root = URL(fileURLWithPath: String(cString: physical)).appendingPathComponent("vz211-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try writeLedger()
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    /// 14 projects, 8 models, all five tools, 30 sessions with one helper, in
    /// October and November; one model without a price and one session with
    /// no billing type.
    private func writeLedger() throws {
        let store = try UsageLedgerStore(path: path)
        defer { store.close() }
        try store.registerInstallation(installationID: "fixture", machineID: "fixture-machine", createdAtMs: 1)
        try store.registerInstallation(installationID: "fixture-two", machineID: "fixture-machine-two", createdAtMs: 1)
        let projects = [Self.longProject] + (1...13).map { "project-\($0)" }
        let models = ["claude-sonnet-4-5", "gpt-5.4", "gemini-pro-orchestrator-neon", "claude-opus-4-5", "gpt-5.4-mini", "grok-4.3",
                      "deepseek-v4", "claude-haiku-4-5"]
        let tools: [(UsageHarness, String)] = [
            (.codexCLI, CLILedgerMeasurementSource.codexCLI), (.claudeCode, CLILedgerMeasurementSource.claudeCode),
            (.hermes, HermesLedgerMeasurementSource.sessionModelUsage), (.opencode, OpenCodeLedgerMeasurementSource.all[0]),
            (.antigravity, AntigravityRoots.measurementSources[0])]
        for project in projects { try store.writeMetadata(key: "git_project.\(project)", value: project) }
        var facts: [UsageLedgerFact] = []
        for month in ["2026-10", "2026-11"] {
            for index in 0..<30 {
                let day = month + String(format: "-%02d", index % 28 + 1)
                let start: Double = AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970
                let at = Int64(start * 1000) + 43_200_000
                let tokens = Int64(100 * (index + 1))
                let price: MicroUSD = try MicroUSD(tokens * 100)
                let counts = UsageLedgerCounts(totalTokens: tokens * 10, inputTokens: tokens * 9, outputTokens: tokens)
                let tool = tools[index % tools.count], model = models[index % models.count]
                let priced = model != "gemini-pro-orchestrator-neon"
                facts.append(UsageLedgerFact(
                    installationID: index % 4 == 0 ? "fixture-two" : "fixture", measurementSource: tool.1, sourceEventID: "\(month)-\(index)",
                    sourceRevision: 0, harness: tool.0, profileID: tool.0 == .hermes ? "builder" : nil, projectID: projects[index % projects.count],
                    parentSessionID: index == 29 ? "\(month)-session-0" : nil, childSessionID: "\(month)-session-\(index)",
                    provider: "fixture-provider", model: model, billingClass: index == 7 ? .unknown : .subscriptionIncluded,
                    quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                    counts: counts,
                    money: priced ? [.init(kind: .subscriptionAPIEquivalent, amount: price)] : [],
                    sourceAtMs: at, observedAtMs: at))
            }
        }
        _ = try store.apply(facts: facts)
    }

    private func loaded(_ range: UsageDrilldownRange? = nil, _ filter: UsageDrilldownFilter = .init()) async -> UsageExplorerModel {
        let model = UsageExplorerModel(filter: filter, ledgerPath: path)
        await model.load(range ?? october)
        XCTAssertNil(model.failure)
        XCTAssertFalse(model.isLoading)
        return model
    }

    /// Waits for work the model does off the main thread.
    private func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), what)
    }

    private func rows(_ model: UsageExplorerModel, _ dimension: UsageReportDimension) -> [UsageDrilldownRow] { model.rows[dimension] ?? [] }

    // MARK: Model

    func testEverythingWithUsageIsListedAndReachable() async throws {
        let model = await loaded()
        XCTAssertEqual(rows(model, .project).count, 14)
        XCTAssertEqual(rows(model, .model).count, 8)
        XCTAssertEqual(Set(rows(model, .harness).compactMap(\.step.key)), ["codexCLI", "claudeCode", "hermes", "opencode", "antigravity"])
        XCTAssertEqual(rows(model, .machine).count, 2)
        XCTAssertEqual(rows(model, .childSession).count, 30)
        XCTAssertEqual(rows(model, .project).reduce(0) { $0 + $1.amount.tokens }, 465_000)
        XCTAssertEqual(model.details?.classTotals[.unknown]?.totalTokens, 8_000)

        // Two clicks: a project, then a tool in it.
        let project = try XCTUnwrap(rows(model, .project).first { $0.step.key == "project-1" })
        model.open(project.step)
        try await until("the project opens") { model.page?.filter.steps == [project.step] }
        XCTAssertEqual(model.page?.breakdown.total.tokens, project.amount.tokens)
        XCTAssertNil(model.rows[.project])
        XCTAssertEqual(rows(model, .harness).reduce(0) { $0 + $1.amount.tokens }, project.amount.tokens)
        XCTAssertEqual(rows(model, .childSession).reduce(0) { $0 + $1.amount.tokens }, project.amount.tokens)
        let tool = try XCTUnwrap(rows(model, .harness).first)
        model.open(tool.step)
        try await until("the tool opens inside it") { model.page?.filter.steps.count == 2 }
        XCTAssertEqual(model.page?.breakdown.total.tokens, tool.amount.tokens)
        model.close(.project)
        try await until("the tool stays open alone") { model.page?.filter.steps == [tool.step] }
        XCTAssertGreaterThan(try XCTUnwrap(model.page).breakdown.total.tokens, tool.amount.tokens)
    }

    func testSearchReachesPastTheFirstPageAndEndsWhenARowOpens() async throws {
        let model = await loaded()
        model.turnPage(.project, to: 2)
        model.query = "PROJECT-13"
        try await until("the search arrives") { self.rows(model, .project).count == 1 }
        XCTAssertEqual(rows(model, .project).first?.step.key, "project-13")
        XCTAssertTrue(rows(model, .harness).isEmpty)
        XCTAssertFalse(rows(model, .childSession).isEmpty, "a session is found by its project")
        XCTAssertEqual(model.pageNumbers, [:], "results start on their first page")
        model.open(try XCTUnwrap(rows(model, .project).first).step)
        try await until("the row opens") { model.page?.filter.steps.count == 1 && !self.rows(model, .harness).isEmpty }
        XCTAssertEqual(model.query, "")
        model.query = "nothing is called this"
        try await until("no result") { model.rows.values.allSatisfy(\.isEmpty) }
        XCTAssertGreaterThan(model.page?.breakdown.total.tokens ?? 0, 0, "a search never changes a total")
    }

    func testScopeAndOrderOnlyRearrange() async throws {
        let model = await loaded()
        model.scope = .api
        try await until("only pay-per-use is left") { model.page?.breakdown.total.records == 0 }
        model.scope = .subscription
        try await until("unclassified usage is left out") { model.page?.breakdown.total.tokens == 457_000 }
        model.order = .tokens
        try await until("largest first") { self.rows(model, .childSession).first?.amount.tokens == 30_000 }
        XCTAssertEqual(model.details?.classTotals[.unknown]?.totalTokens, 8_000, "the billing split still shows it")
    }

    func testTheNewestRangeWins() async throws {
        let model = UsageExplorerModel(ledgerPath: path)
        let first = Task { await model.load(.allTime) }
        await Task.yield()
        await model.load(october)
        await first.value
        XCTAssertEqual(model.range, october)
        XCTAssertFalse(model.isLoading)
        XCTAssertFalse(model.isStale)
        XCTAssertEqual(model.page?.breakdown.total.tokens, 465_000)
        await model.load(.allTime)
        XCTAssertEqual(model.page?.breakdown.total.tokens, 930_000)
        XCTAssertEqual(model.days?.from, "2026-10-01")
    }

    func testAClosedSectionHoldsNothingAndReopensWhereItWas() async throws {
        let model = await loaded(nil, .init(project: "project-1"))
        let tokens = model.page?.breakdown.total.tokens
        model.release()
        XCTAssertNil(model.page)
        XCTAssertNil(model.labels)
        XCTAssertNil(model.range)
        XCTAssertTrue(model.rows.isEmpty)
        model.query = "tool"
        model.query = ""
        XCTAssertNil(model.page, "nothing is arranged without a read")
        await model.load(october)
        XCTAssertEqual(model.page?.filter.steps.map(\.key), ["project-1"])
        XCTAssertEqual(model.page?.breakdown.total.tokens, tokens)
        XCTAssertNotNil(tokens)
        // Closing while a read runs leaves nothing behind either.
        let reading = Task { await model.load(.allTime) }
        await Task.yield()
        model.release()
        await reading.value
        XCTAssertNil(model.page)
        XCTAssertFalse(model.isLoading)
    }

    func testAMissingLedgerSaysSoAndIsNotCreated() async {
        let missing = root.appendingPathComponent("absent/usage-ledger.db").path
        let model = UsageExplorerModel(ledgerPath: missing)
        await model.load(october)
        XCTAssertNotNil(model.failure)
        XCTAssertNil(model.page)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing))
    }

    // MARK: Views

    private func themed<V: View>(_ view: V, _ theme: VisualTheme, _ defaults: UserDefaults) -> some View {
        view.padding(.horizontal, 12)
            .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
            .environment(\.colorScheme, theme == .standard ? .light : .dark)
            .defaultAppStorage(defaults)
            .background(theme == .standard ? Color.white : Color.black)
    }

    /// Draws `content` and returns its height; `until` waits for a view that
    /// reads by itself.
    @discardableResult
    private func render<V: View>(_ content: V, width: CGFloat, name: String, until: (CGFloat) -> Bool = { _ in true }) throws -> CGFloat {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let host = NSHostingView(rootView: content.frame(width: width).fixedSize(horizontal: false, vertical: true))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: width, height: 1400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = host // Never shown, activated or installed.
        func settle() { for _ in 0..<4 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) } }
        settle()
        let deadline = Date(timeIntervalSinceNow: 10)
        while !until(host.fittingSize.height), Date() < deadline { settle() }
        XCTAssertLessThanOrEqual(host.fittingSize.width, width + 0.01, name)
        host.setFrameSize(.init(width: width, height: host.fittingSize.height))
        settle()
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let folder = ProcessInfo.processInfo.environment["VISUALIZER_TEST_SCRATCH"].map { URL(fileURLWithPath: $0) } ?? root!
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("usage-\(name).png"))
        return host.fittingSize.height
    }

    func testListsKeepTheirHeightAndPagerInBothThemes() async throws {
        let scratch = IsolatedDefaults("usage-explorer")
        defer { scratch.remove() }
        for theme in VisualTheme.allCases {
            for width in [CGFloat(360), 720] {
                let model = await loaded()
                let name = "\(theme.rawValue)-\(Int(width))"
                let first = try render(themed(UsageExplorerView(model: model), theme, scratch.defaults), width: width, name: "all-" + name)
                model.turnPage(.project, to: 2)
                XCTAssertEqual(try render(themed(UsageExplorerView(model: model), theme, scratch.defaults), width: width, name: "last-page-" + name),
                               first, accuracy: 0.5, "a shorter page keeps the page buttons in place")
                let longest = try XCTUnwrap(rows(model, .project).first { $0.step.key == Self.longProject })
                model.open(longest.step)
                try await until("the project opens") { model.page?.filter.steps.count == 1 }
                try render(themed(UsageExplorerView(model: model), theme, scratch.defaults), width: width, name: "opened-" + name)
                model.query = "sonnet"
                try await until("the search arrives") { self.rows(model, .harness).isEmpty }
                try render(themed(UsageExplorerView(model: model), theme, scratch.defaults), width: width, name: "search-" + name)
            }
        }
    }

    /// The breakdown another page can show for a chart value reads by itself.
    func testTheReusableDrilldownReadsItsOwnRange() throws {
        let scratch = IsolatedDefaults("usage-drilldown")
        defer { scratch.remove() }
        for theme in VisualTheme.allCases {
            let view = UsageSessionDrilldownView(fromDay: "2026-10-01", toDay: "2026-10-31", harness: "antigravity", ledgerPath: path)
            let height = try render(themed(view, theme, scratch.defaults), width: 420, name: "reusable-\(theme.rawValue)") { $0 > 500 }
            XCTAssertGreaterThan(height, 500, "its lists and sessions are on screen")
        }
    }

    func testMetricKeepsItsWholeLabelInANarrowColumn() throws {
        let scratch = IsolatedDefaults("metric-width")
        defer { scratch.remove() }
        for theme in VisualTheme.allCases {
            let metric = ReportDetailStat(label: "subscription value", value: "$1,234,567.89")
            let content = themed(metric, theme, scratch.defaults)
            let wide = try render(content, width: 340, name: "metric-wide-\(theme.rawValue)")
            let narrow = try render(content, width: 154, name: "metric-narrow-\(theme.rawValue)")
            XCTAssertGreaterThan(narrow, wide + 6, "Keep a second line for the full label")
        }
    }

    func testChartOpensJustTheMatchingSessionsInEitherTheme() async throws {
        let scratch = IsolatedDefaults("chart-sessions")
        defer { scratch.remove() }
        let request = DesktopUsageAnalytics.DrilldownRequest(
            fromDay: "2026-10-01", toDay: "2026-10-31", accountingZone: "UTC", range: .all,
            includesWeeklyTotals: false, dimension: .tool, key: "antigravity", label: "Antigravity",
            machine: nil, machineLabel: nil, tool: nil, profile: nil, project: nil, model: nil)
        let model = UsageExplorerModel(ledgerPath: path)
        await model.load(.analytics(request))
        XCTAssertEqual(rows(model, .harness).map(\.title), ["Antigravity"])
        XCTAssertEqual(rows(model, .childSession).count, 6)
        for theme in VisualTheme.allCases {
            scratch.defaults.set(theme.rawValue, forKey: VisualTheme.defaultsKey)
            let content = UsageExplorerView(model: model, sessionsFirst: true)
            try render(themed(content, theme, scratch.defaults), width: 390, name: "chart-list-\(theme.rawValue)")
            let sheet = UsageChartSessionSheet(request: request, sessionDirectory: [], explorer: model)
            try render(themed(sheet, theme, scratch.defaults), width: 480, name: "chart-sheet-\(theme.rawValue)")
        }
    }

    func testReportShowsPeriodsDatesAndAllTimeInBothThemes() async throws {
        let scratch = IsolatedDefaults("usage-report")
        defer { scratch.remove() }
        let service = UsageReportExportService(archiveRoot: scratch.folder.appendingPathComponent("archive"))
        let period = try UsageReportPeriod.month("2026-10")
        for theme in VisualTheme.allCases {
            for (name, span) in [("month", nil), ("dates", .dates(from: "2026-10-05", to: "2026-11-09")), ("all-time", .allTime)] as [(String, UsageReportSpan?)] {
                let explorer = await loaded(span?.range ?? .period(period))
                let details = try XCTUnwrap(explorer.details)
                let model = UsageReportReadModel(period: period, periodStatus: .completed, billing: .init(), authority: .additive,
                                                 measurementSources: ["fixture"], overall: details.classTotals[.subscriptionIncluded] ?? .zero,
                                                 unknownBucket: details.classTotals[.unknown] ?? .zero, sections: [],
                                                 generatedAt: Date(timeIntervalSince1970: 1))
                let snapshot = UsageReportPresentationSnapshot(model: model, details: details, previousSummary: nil, sessionLabels: [:],
                                                               machineLabels: [:], localMachineID: "fixture")
                func report(_ explorer: UsageExplorerModel?) -> some View {
                    themed(UsageReportsView(service: service, model: model, presentation: snapshot, details: details, period: period,
                                            billing: model.billing, isLoading: false, isEnriching: false, failureText: nil,
                                            unavailableReason: nil, explorer: explorer, span: span, onSelectGrain: { _ in },
                                            onNavigate: { _ in }, onSelectBilling: { _ in }), theme, scratch.defaults)
                }
                let height = try render(report(explorer), width: 480, name: "report-\(name)-\(theme.rawValue)")
                XCTAssertGreaterThan(height, try render(report(nil), width: 480, name: "report-\(name)-\(theme.rawValue)-without") + 500)
            }
        }
    }
}
