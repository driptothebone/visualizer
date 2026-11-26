import Foundation
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
@testable import ClaudeVisualizer
import VisualizerTestSupport

@MainActor
final class UsageComparisonCacheTests: XCTestCase {
    func testPreviousOnlyWriteOnRealLedgerCopy() async throws {
        guard let path = ProcessInfo.processInfo.environment["VISUALIZER_TEST_LEDGER_COPY"],
              let root = ProcessInfo.processInfo.environment["VISUALIZER_TEST_LEDGER_COPY_ROOT"] else {
            throw XCTSkip("opt-in real ledger COPY only")
        }
        let canonical = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let authorizedRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path + "/"
        guard URL(fileURLWithPath: root).lastPathComponent == "c2-benchmark",
              canonical.hasPrefix(authorizedRoot), canonical.hasSuffix("/ledger-copy.db") else {
            XCTFail("refuse anything except the explicitly authorized scratch copy"); return
        }
        let defaults = IsolatedDefaults("real-comparison")
        defer { defaults.remove() }
        var store = try UsageLedgerStore(path: canonical, selfHostedDefaults: defaults.defaults)
        defer { store.close() }
        let cutoff = try XCTUnwrap(AccountingCalendar.dayKey(AccountingCalendar.dayKey(for: Date()), shiftedByDays: -2))
        // Pick Sunday -> Monday, so a selected-day legacy week composition
        // cannot legitimately include the previous day in its dependency key.
        let day = try XCTUnwrap(store.queryText("SELECT max(day_key) FROM usage_fact WHERE period_grain='day' AND day_key<='\(cutoff)' AND strftime('%w',day_key)='0' AND billing_class='meteredAPI' AND total_tokens IS NOT NULL AND input_tokens IS NOT NULL"))
        let id = try XCTUnwrap(store.queryText("SELECT CAST(min(fact_id) AS TEXT) FROM usage_fact WHERE day_key='\(day)' AND billing_class='meteredAPI' AND total_tokens IS NOT NULL AND input_tokens IS NOT NULL"))
        let nextDay = try XCTUnwrap(AccountingCalendar.dayKey(day, shiftedByDays: 1))
        let selected = try UsageReportPeriod.day(nextDay)
        let coordinator = UsageReportCoordinator(ledgerPath: canonical)
        func load() async throws -> UsageReportDashboard.Summary {
            coordinator.load(period: selected, billing: .init(scope: .both, includesUnknownBucket: true))
            for _ in 0..<6000 {
                if !coordinator.isLoading && !coordinator.isEnriching { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertFalse(coordinator.isEnriching)
            XCTAssertNil(coordinator.failure)
            return try XCTUnwrap(coordinator.previousSummary)
        }
        store.close(); store = try UsageLedgerStore(path: canonical, selfHostedDefaults: defaults.defaults)
        let first = try await load()
        let identity = try XCTUnwrap(coordinator.model?.detailReuseKey)
        try store.inTransaction { try store.execute("UPDATE usage_fact SET total_tokens=total_tokens+1,input_tokens=input_tokens+1 WHERE fact_id=\(id)") }
        defer { try? store.execute("UPDATE usage_fact SET total_tokens=total_tokens-1,input_tokens=input_tokens-1 WHERE fact_id=\(id)") }
        store.close(); store = try UsageLedgerStore(path: canonical, selfHostedDefaults: defaults.defaults)
        let changed = try await load()
        XCTAssertEqual(coordinator.model?.detailReuseKey, identity)
        XCTAssertTrue(changed != first, "previous-only write must change its independently read headline")
        XCTAssertEqual(changed.totalTokens, first.totalTokens + 1)
    }

    func testPreviousOnlyWriteRefreshesComparisonWithUnchangedSelectedIdentity() async throws {
        guard let physical = realpath(NSTemporaryDirectory(), nil) else { throw CocoaError(.fileNoSuchFile) }
        let root = URL(fileURLWithPath: String(cString: physical)).appendingPathComponent("comparison-\(UUID())")
        free(physical)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = IsolatedDefaults("comparison")
        defer { defaults.remove() }
        let path = root.appendingPathComponent("usage-ledger.db").path
        var store = try UsageLedgerStore(path: path, selfHostedDefaults: defaults.defaults)
        defer { store.close() }
        try store.registerInstallation(installationID: "comparison", machineID: "machine", createdAtMs: 1)
        let sourceID = CLILedgerMeasurementSource.codexCLI
        func fact(_ day: String, _ tokens: Int64, revision: Int64 = 0) -> UsageLedgerFact {
            let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 3600000
            return UsageLedgerFact(installationID: "comparison", measurementSource: sourceID, sourceEventID: day, sourceRevision: revision,
                harness: UsageHarness(rawValue: "codexCLI")!, provider: "openai", model: "gpt-5", billingClass: .meteredAPI,
                quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens, outputTokens: 0), sourceAtMs: ms, observedAtMs: ms)
        }
        _ = try store.apply(facts: [fact("2026-11-09", 100), fact("2026-11-10", 200)])
        store.close(); store = try UsageLedgerStore(path: path, selfHostedDefaults: defaults.defaults)
        let period = try UsageReportPeriod.day("2026-11-10")
        let coordinator = UsageReportCoordinator(ledgerPath: path)
        func load() async throws -> UsageReportDashboard.Summary {
            coordinator.load(period: period, billing: .init(scope: .both, includesUnknownBucket: true))
            for _ in 0..<3000 {
                if !coordinator.isLoading && !coordinator.isEnriching { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertFalse(coordinator.isLoading)
            XCTAssertFalse(coordinator.isEnriching)
            XCTAssertNil(coordinator.failure)
            return try XCTUnwrap(coordinator.previousSummary)
        }
        let first = try await load()
        let identity = try XCTUnwrap(coordinator.model?.detailReuseKey)
        let vector = coordinator.model?.revisionVector
        let unchanged = try await load()
        XCTAssertEqual(unchanged, first, "unchanged control")
        _ = try store.apply(facts: [fact("2026-11-09", 900, revision: 1)])
        store.close(); store = try UsageLedgerStore(path: path, selfHostedDefaults: defaults.defaults)
        let changed = try await load()
        XCTAssertEqual(coordinator.model?.detailReuseKey, identity, "selected-period key stays narrow")
        XCTAssertEqual(coordinator.model?.revisionVector, vector)
        XCTAssertNotEqual(changed, first, "previous-only write must not reuse the selected cache's comparison")
        let details = try UsageReportDetailSource(ledgerPath: path, measurementSources: UsageReportCoordinator.measurementSources)
            .read(period: try UsageReportPeriod.day("2026-11-09"), scope: .both, includeBreakdowns: false)
        XCTAssertEqual(changed, UsageReportDashboard.summary(details: details, scope: .both))
    }
}
