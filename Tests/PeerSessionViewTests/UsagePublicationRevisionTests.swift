import Foundation
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
@testable import ClaudeVisualizer
import VisualizerTestSupport

@MainActor
final class UsagePublicationRevisionTests: XCTestCase {
    func testHourDayWeekAndMonthBoundariesRebuildButSameHourDoesNot() async throws {
        try await scenario { coordinator, store, root, now, finished in
            var instant = now
            let output = UsageReportExportService(archiveRoot: root.appendingPathComponent("archive")).dashboardSourceURL
            let original = try Data(contentsOf: output)
            for delta in [121.0, 242.0, 363.0, 3600.0, 86400.0, 7 * 86400.0, 31 * 86400.0] {
                let before = SettledWork.shared.snapshot()
                instant = now.addingTimeInterval(delta)
                coordinator.noteLedgerIngested(now: instant)
                try await finished()
                let lifts = SettledWork.shared.since(before)[.usageLifts] ?? 0
                if delta < 3600 {
                    XCTAssertEqual(lifts, 0)
                    XCTAssertEqual(try Data(contentsOf: output), original, "idle notification must not rewrite generatedAt")
                } else { XCTAssertGreaterThan(lifts, 0, "accounting boundary must rebuild open reports") }
            }
        }
    }

    func testLabelOnlyChangeAndUncoveredLedgerCannotSkip() async throws {
        try await scenario { coordinator, store, root, now, finished in
            let codex = root.appendingPathComponent(".codex")
            try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
            try Data("{\"id\":\"label-only\",\"thread_name\":\"changed title\"}\n".utf8).write(to: codex.appendingPathComponent("session_index.jsonl"))
            var before = SettledWork.shared.snapshot()
            coordinator.noteLedgerIngested(now: now.addingTimeInterval(121))
            try await finished()
            XCTAssertGreaterThan(SettledWork.shared.since(before)[.usageLifts] ?? 0, 0)
            try store.execute("UPDATE c2.companion_seal SET digest=NULL WHERE id=1")
            for cycle in 2...3 {
                before = SettledWork.shared.snapshot()
                coordinator.noteLedgerIngested(now: now.addingTimeInterval(Double(cycle) * 121))
                try await finished()
                XCTAssertEqual(SettledWork.shared.since(before)[.usageLifts] ?? 0, UsageReportsPresentation.startupPeriods(now: now).count,
                               "an unsealed companion must fully rebuild, including completed periods")
            }
            try store.ensureContentRevision(force: true)
            store.close()
            before = SettledWork.shared.snapshot()
            coordinator.noteLedgerIngested(now: now.addingTimeInterval(4 * 121))
            try await finished()
            XCTAssertEqual(SettledWork.shared.since(before)[.usageLifts] ?? 0, UsageReportsPresentation.startupPeriods(now: now).count,
                           "a repaired incarnation cannot inherit old scoped revision keys")
            before = SettledWork.shared.snapshot()
            coordinator.noteLedgerIngested(now: now.addingTimeInterval(5 * 121))
            try await finished()
            XCTAssertEqual(SettledWork.shared.since(before)[.usageLifts] ?? 0, 0)
        }
    }

    private func scenario(_ body: (UsageReportCoordinator, UsageLedgerStore, URL, Date, () async throws -> Void) async throws -> Void) async throws {
        guard let physical = realpath(NSTemporaryDirectory(), nil) else { throw CocoaError(.fileNoSuchFile) }
        let root = URL(fileURLWithPath: String(cString: physical)).appendingPathComponent("publication-revision-\(UUID())"); free(physical)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = IsolatedDefaults("publication-revision"); defer { defaults.remove() }
        let path = root.appendingPathComponent("usage-ledger.db").path
        var store = try UsageLedgerStore(path: path, selfHostedDefaults: defaults.defaults); defer { store.close() }
        try store.registerInstallation(installationID: "revision", machineID: "revision-machine", createdAtMs: 1)
        let now = ISO8601DateFormatter().date(from: "2026-11-12T14:00:00Z")!
        let day = AccountingCalendar.dayKey(for: now)
        let fact = UsageLedgerFact(installationID: "revision", measurementSource: CLILedgerMeasurementSource.codexCLI, sourceEventID: "revision", sourceRevision: 0,
                                  harness: UsageHarness(rawValue: "codexCLI")!, provider: "openai", model: "gpt-5", billingClass: .meteredAPI,
                                  quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                                  counts: UsageLedgerCounts(totalTokens: 100, inputTokens: 80, outputTokens: 20), sourceAtMs: Int64(now.timeIntervalSince1970 * 1000), observedAtMs: 1)
        _ = try store.apply(facts: [fact])
        store.close(); store = try UsageLedgerStore(path: path, selfHostedDefaults: defaults.defaults)
        let coordinator = UsageReportCoordinator(ledgerPath: path, exportService: UsageReportExportService(archiveRoot: root.appendingPathComponent("archive")))
        func finished() async throws {
            for _ in 0..<3000 {
                if !coordinator.isRefreshingPublication { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertFalse(coordinator.isRefreshingPublication); XCTAssertNil(coordinator.lastPublicationFailure)
        }
        coordinator.publishStartupSummary(now: now.addingTimeInterval(-242)); try await finished()
        _ = try store.apply(facts: [])
        store.close(); store = try UsageLedgerStore(path: path, selfHostedDefaults: defaults.defaults)
        coordinator.noteLedgerIngested(now: now); try await finished()
        try await body(coordinator, store, root, now, finished)
    }
}
