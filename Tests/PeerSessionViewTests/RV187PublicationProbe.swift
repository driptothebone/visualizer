import Foundation
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
@testable import ClaudeVisualizer
import VisualizerTestSupport

@MainActor
final class RV187PublicationProbe: XCTestCase {
    func testAtomicIdentityReplacementCannotReuseOldPublishedPayload() async throws {
        guard let physical = realpath(NSTemporaryDirectory(), nil) else { throw CocoaError(.fileNoSuchFile) }
        let root = URL(fileURLWithPath: String(cString: physical)).appendingPathComponent("rv187-publication-\(UUID())")
        free(physical)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = IsolatedDefaults("rv187-publication")
        defer { defaults.remove() }
        let path = root.appendingPathComponent("usage-ledger.db").path
        let s = try UsageLedgerStore(path: path, selfHostedDefaults: defaults.defaults)
        defer { s.close() }
        try s.registerInstallation(installationID: "review", machineID: "review-machine", createdAtMs: 1)
        func fact(_ day: String, event: String, input: Int64 = 80, output: Int64 = 20) -> UsageLedgerFact {
            let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 3_600_000
            return UsageLedgerFact(installationID: "review", measurementSource: CLILedgerMeasurementSource.codexCLI, sourceEventID: event, sourceRevision: 0,
                harness: UsageHarness(rawValue: "codexCLI")!, provider: "openai", model: "gpt-5", billingClass: .meteredAPI,
                quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                counts: UsageLedgerCounts(totalTokens: 100, inputTokens: input, outputTokens: output), sourceAtMs: ms, observedAtMs: ms)
        }
        let old = fact("2026-11-12", event: "today-old")
        _ = try s.apply(facts: [fact("2026-10-15", event: "october"), fact("2026-11-03", event: "previous-week"), fact("2026-11-11", event: "yesterday"), old])
        let now = ISO8601DateFormatter().date(from: "2026-11-12T14:00:00Z")!
        let export = UsageReportExportService(archiveRoot: root.appendingPathComponent("archive"))
        let c = UsageReportCoordinator(ledgerPath: path, exportService: export)
        func finished(_ coordinator: UsageReportCoordinator) async throws {
            for _ in 0..<3000 {
                if !coordinator.isRefreshingPublication { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertFalse(coordinator.isRefreshingPublication)
            XCTAssertNil(coordinator.lastPublicationFailure)
        }
        func fingerprint() throws -> String {
            let reader = try UsageLedgerStore.openReadOnly(path: path)
            defer { reader.close() }
            return try UsageHistoryDocument.inputFingerprint(store: reader, measurementSources: UsageReportCoordinator.measurementSources, localMachineID: nil, now: now)
        }
        // Stabilize lazy project-name reconciliation before the baseline.
        let warm = UsageReportCoordinator(ledgerPath: path, exportService: export)
        warm.publishStartupSummary(now: now)
        try await finished(warm)
        _ = try s.apply(facts: [])
        let fingerprintBefore = try fingerprint()
        c.publishStartupSummary(now: now)
        try await finished(c)
        let original = try Data(contentsOf: export.dashboardSourceURL)
        _ = try s.commitRebuild(.init(deleteFacts: [UsageLedgerFactKey(old)], facts: [fact("2026-11-12", event: "today-new", input: 20, output: 80)]))
        let fingerprintAfter = try fingerprint()
        print("RV187 native fingerprintEqual=\(fingerprintBefore == fingerprintAfter)")
        c.noteLedgerIngested(now: now.addingTimeInterval(UsageReportCoordinator.refreshCooldown + 1))
        try await finished(c)
        let refreshed = try Data(contentsOf: export.dashboardSourceURL)
        let freshExport = UsageReportExportService(archiveRoot: root.appendingPathComponent("fresh/archive"))
        let fresh = UsageReportCoordinator(ledgerPath: path, exportService: freshExport)
        fresh.publishStartupSummary(now: now)
        try await finished(fresh)
        let recomputed = try Data(contentsOf: freshExport.dashboardSourceURL)
        print("RV187 native publication: reusedOldBytes=\(original == refreshed) fullRecomputeChanged=\(original != recomputed)")
        XCTAssertNotEqual(original, recomputed, "full recompute control")
        XCTAssertNotEqual(original, refreshed, "ingestion must not bypass changed facts with a colliding aggregate fingerprint")
    }
}
