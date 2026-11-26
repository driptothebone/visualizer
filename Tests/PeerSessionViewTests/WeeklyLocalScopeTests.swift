import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

final class WeeklyLocalScopeTests: XCTestCase {
    func testLocalEmptyRemoteNonemptyMatchedOrMismatchedWeekRemainsQualified() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!).appendingPathComponent("weekly-local-scope-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageLedgerStore(path: root.appendingPathComponent("ledger.db").path)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "local-machine", createdAtMs: 1)
        try store.registerInstallation(installationID: "peer", machineID: "peer-machine", createdAtMs: 1)
        for day in ["2026-10-27", "2026-11-03"] {
            let milliseconds = Int64(ISO8601DateFormatter().date(from: day + "T12:00:00Z")!.timeIntervalSince1970 * 1000)
            let fact = UsageLedgerFact(installationID: "peer", measurementSource: HermesLedgerMeasurementSource.sessionModelUsage, sourceEventID: day, sourceRevision: 0, harness: .hermes, childSessionID: "remote-session", provider: "synthetic", model: "synthetic", billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day, counts: .init(totalTokens: 100), money: [], sourceAtMs: milliseconds, observedAtMs: milliseconds)
            _ = try store.apply(facts: [fact], cursors: [])
            _ = try store.apply(facts: [fact], cursors: []) // repeated peer import is idempotent
        }
        for week in ["2026-W44", "2026-W45", "2026-W46"] {
            // Neither fresh nor stale imported peer receipts belong to local totals.
            let totals = try LedgerWeeklyTotals.read(store: store, weekKey: week)
            XCTAssertEqual(totals[.hermes]?.tokens, 0)
            XCTAssertEqual(totals[.hermes]?.sessionCount, 0)
            XCTAssertEqual(WeeklyCoverageNotice.scopeTitle, "This Mac only")
            XCTAssertEqual(WeeklyCoverageNotice.emptySessionsText, "No local sessions recorded for this week")
            XCTAssertTrue(WeeklyCoverageNotice.coverageText.contains("unknown"), "no collection evidence is not proven fleet-wide zero")
            XCTAssertTrue(WeeklyCoverageNotice.coverageText.contains("Usage reports"))
        }
        let report = try store.query(.init(grain: .day, periodFrom: "2026-10-27", periodTo: "2026-11-03", measurementSources: HermesLedgerMeasurementSource.all), grouping: [.installation], limit: 10)
        XCTAssertEqual(report.aggregates.reduce(Int64(0)) { $0 + ($1.counters.totalTokens ?? 0) }, 200,
                       "remote activity exists in the report but is neither added to local totals nor double-counted")

        let milliseconds = Int64(ISO8601DateFormatter().date(from: "2026-11-10T12:00:00Z")!.timeIntervalSince1970 * 1000)
        let zero = UsageLedgerFact(installationID: "local", measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
            sourceEventID: "true-local-zero", sourceRevision: 0, harness: .hermes, childSessionID: "local-session",
            provider: "synthetic", model: "synthetic", billingClass: .meteredAPI, quality: .exactSourceRecorded,
            periodGrain: .day, dayKey: "2026-11-10", counts: .init(totalTokens: 0), money: [],
            sourceAtMs: milliseconds, observedAtMs: milliseconds)
        _ = try store.apply(facts: [zero], cursors: [])
        let measuredZero = try LedgerWeeklyTotals.read(store: store, weekKey: "2026-W46")
        XCTAssertEqual(measuredZero[.hermes]?.tokens, 0, "an actual local zero remains zero")
        XCTAssertEqual(measuredZero[.hermes]?.sessionCount, 1, "a recorded zero is distinguishable from no local records")
        XCTAssertThrowsError(try UsageLedgerStore.openReadOnly(path: root.appendingPathComponent("unavailable.db").path))
        XCTAssertTrue(WeeklyCoverageNotice.coverageText.contains("Collection coverage"), "an unavailable source never proves complete collection")
    }

    func testScopeAndEmptyStateAreWiredToTheActualWeeklyView() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Views/WeeklyDetailView.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        XCTAssertTrue(text.contains("WeeklyCoverageNotice()"))
        XCTAssertTrue(text.contains("WeeklyCoverageNotice.emptySessionsText"))
        XCTAssertFalse(text.contains("String(localized: \"No sessions this week\""))
    }
}
