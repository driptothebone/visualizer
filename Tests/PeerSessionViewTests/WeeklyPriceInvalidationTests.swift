import XCTest
import VisualizerTestSupport
@testable import ClaudeVisualizer
@testable import ClaudeVisualizerCore

/// Runs the real scanner in a child with a disposable Foundation home. No
/// polling of the owner's coding tools, preferences, ledger or installed app.
final class WeeklyPriceInvalidationTests: XCTestCase {
    @MainActor
    func testSavedPricesRefreshNativeWeeklyConsumersWithoutSourceChanges() async throws {
        let marker = "VISUALIZER_WEEKLY_PRICE_TEST_HOME"
        guard let home = ProcessInfo.processInfo.environment[marker] else {
            let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let root = repository.appendingPathComponent(".build/weekly-price-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = ["-XCTest", "PeerSessionViewTests.WeeklyPriceInvalidationTests/testSavedPricesRefreshNativeWeeklyConsumersWithoutSourceChanges", Bundle(for: Self.self).bundleURL.path]
            var environment = ProcessInfo.processInfo.environment.filter {
                ["PATH", "DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH"].contains($0.key)
            }
            environment["TMPDIR"] = root.path + "/"
            environment[marker] = root.path
            environment["HOME"] = root.path
            environment["CFFIXED_USER_HOME"] = root.path
            environment["HERMES_HOME"] = root.appendingPathComponent(".hermes").path
            process.environment = environment
            // Inherit output so a failure preserves the child's exact assertions.
            try process.run()
            // Do not block the main actor: XCTest needs its run loop in the child.
            while process.isRunning { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(process.terminationStatus, 0, "isolated native scanner regression")
            return
        }
        // Compare the folders, not their spelling: Foundation can report a
        // checkout under /private/tmp or /private/var without /private.
        let isolatedHome = try XCTUnwrap(VisualizerCLILocal.physicalPath(URL(fileURLWithPath: home)))
        let actualHome = VisualizerCLILocal.physicalPath(FileManager.default.homeDirectoryForCurrentUser)
        XCTAssertEqual(actualHome, isolatedHome)
        guard actualHome == isolatedHome else { return }
        let defaults = IsolatedDefaults("weekly-price-caller")
        defer { defaults.remove() }
        func save(_ rate: String) throws {
            let configuration = try SelfHostedModels.Configuration(name: "Fixture local", prices: Array(repeating: rate, count: 4))
            // The standard defaults overlay is memory-only. The actual save below
            // persists exclusively in the isolated suite and sends the real event.
            let values = ["node.local": ["default": configuration]]
            UserDefaults.standard.setVolatileDomain(
                [SelfHostedModels.defaultsKey: try JSONEncoder().encode(values)], forName: UserDefaults.argumentDomain)
            try SelfHostedModels.save(configuration, host: "node.local", detectedModel: "default", defaults: defaults.defaults)
        }
        try save("1")
        let ledgerURL = VisualizerPaths.appDirectory().appendingPathComponent("usage-ledger.db")
        try FileManager.default.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let store = try UsageLedgerStore(path: ledgerURL.path)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "fixture", createdAtMs: 1)
        let now = Date(), day = AccountingCalendar.dayKey(for: now)
        for slot in 0..<2 {
            try store.recordSelfHostedRoute(installation: "local", profile: "fixture", session: "session-\(slot)", model: "default", endpoint: "http://node.local:8000/v1")
            _ = try store.apply(facts: [.init(installationID: "local", measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
                sourceEventID: "event-\(slot)", sourceRevision: 0, harness: .hermes, profileID: "fixture", childSessionID: "session-\(slot)",
                provider: "self-hosted", model: "default", billingClass: .localSelfHosted, quality: .exactSourceRecorded,
                periodGrain: .day, dayKey: day, counts: .init(totalTokens: 1000, inputTokens: 500, outputTokens: 500), money: [],
                sourceAtMs: Int64(now.timeIntervalSince1970 * 1000), observedAtMs: 1)])
        }
        let scanner = SessionScanner()
        scanner.startPolling()
        // Cancel source scans before yielding. The independent weekly read still
        // finishes; subsequent changes have no source callback or rollover.
        scanner.stopPolling()
        func waitForCost(_ expected: Double?) async throws {
            for _ in 0..<150 {
                if scanner.ledgerWeeklyTotals[.hermes] != nil, scanner.knownWeeklyCost(.hermes) == expected { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(scanner.knownWeeklyCost(.hermes), expected, "saved settings must invalidate the same-week scanner value")
        }
        func assertConsumers(_ expected: Double?) async throws {
            XCTAssertEqual(scanner.knownWeeklyCost(.hermes), expected, "native headline authority")
            let snapshot = WeeklySnapshot.fromLive(scanner: scanner, provider: .hermes)
            XCTAssertEqual(snapshot.knownTotalCost, expected, "current-week snapshot / control-history authority")
            let stateURL = VisualizerPaths.file("state.json")
            var published: [String: Any]?
            for _ in 0..<150 {
                if let data = try? Data(contentsOf: stateURL),
                   let state = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let weekly = state["weekly"] as? [String: [String: Any]], let row = weekly["hermes"],
                   (row["costUSD"] as? Double) == expected {
                    published = row
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNotNil(published, "settings refresh must schedule ExternalStateExporter without a scan")
            XCTAssertEqual(published?["costUSD"] as? Double, expected)
            if expected == nil { XCTAssertEqual(scanner.ledgerWeeklyTotals[.hermes]?.unpricedFacts, 2) }
        }
        try await waitForCost(0.002)
        // Initial exports are not part of the old startup contract; settings
        // changes below must export even with all polling stopped.
        try save("2")
        try await waitForCost(0.004)
        try await assertConsumers(0.004)
        try save("")
        try await waitForCost(nil)
        try await assertConsumers(nil)
        let before = SettledWork.shared.snapshot()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(SettledWork.shared.since(before).isEmpty, "settled native settings refresh does no recurring ledger/pricing work")
    }

    func testCachedCurrentWeekAndControlHistoryObserveAvailability() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(contentsOf: root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Views/WeeklyDetailView.swift"))
        XCTAssertTrue(view.contains(".onChange(of: scanner.ledgerWeeklyTotals[provider])"), "an already-open current-week browser must invalidate its cached snapshot")
        let control = try String(contentsOf: root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Services/AppControlRouter.swift"))
        XCTAssertTrue(control.contains("snapshot.knownTotalCost.flatMap"))
        XCTAssertTrue(control.contains("WeeklySnapshot.fromLive(scanner: scanner, provider: provider)"))
    }
}
