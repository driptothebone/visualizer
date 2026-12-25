import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// #234: the week file the app's own rollover writes, after Core's check
/// against the usage ledger (`SavedWeekLedgerCheck`), read back by the app's
/// own model and shown by `history`. Synthetic data; every folder is
/// temporary.
final class SavedWeekLedgerCheck234AppTests: XCTestCase {
    private static let week = "2026-W38"

    func testTheAppReadsAWeekTheCheckRebuiltAndHistoryShowsTheLedgersNumbers() throws {
        let f = try fixture()
        defer { f.remove() }
        let entry = SessionSummary(id: "listed", displayName: "project", startedAt: f.monday.addingTimeInterval(3_600.25),
                                   finishedAt: f.monday.addingTimeInterval(7_200.5), tokens: 0, cost: 0.1, activeTime: 0,
                                   cacheCreation: 0, cacheRead: 0, inputTokens: nil, hookBlocks: 0, compactions: 0,
                                   toolCounts: ["Read": 2, "mcp__tool": 1], turnCount: 0, peakContextUsed: nil,
                                   peakContextTotal: nil)
        // What a build before the #143 fix saved at the week's end: zeros.
        try f.write(snapshot(f.monday, tokens: 0, sessions: 0, entries: [entry]))
        for (index, session) in ["one", "one", "two"].enumerated() {
            try f.addUsage(day: "2026-09-1\(5 + index)", session: session, tokens: 1_000)
        }

        var settled = Set<String>()
        let outcome = SavedWeekLedgerCheck.checkClaudeWeeks(directory: f.weeks, store: f.store,
                                                            installationID: f.installation, settled: &settled)
        XCTAssertEqual(outcome.rebuilt, ["\(Self.week).json"])

        let saved = try XCTUnwrap(WeeklySnapshot.fromArchive(data: try Data(contentsOf: f.file)))
        XCTAssertEqual(saved.totalTokens, 3_000)
        XCTAssertEqual(saved.totalSessionCount, 2)
        XCTAssertEqual(saved.ledgerCheck, SavedWeekLedgerCheck.ledgerValue)
        XCTAssertEqual(saved.weekId, Self.week)
        XCTAssertEqual(saved.weekStart, f.monday)
        XCTAssertEqual(saved.sessionSummaries, [entry], "the entries read back as they were saved")
        XCTAssertEqual(saved.totalCostIsKnown, false, "a model with no price: the cost is not a known amount")
        XCTAssertNil(saved.knownTotalCost)

        // The row `history` builds from it (`AppControlHost.history`).
        let row = HistoryToolRow(tool: "claude", tokens: AppControlHistoryValues.count(saved.totalTokens),
                                 costUSD: saved.knownTotalCost.flatMap { AppControlHistoryValues.costUSD($0) },
                                 sessions: AppControlHistoryValues.count(saved.totalSessionCount),
                                 activeSeconds: AppControlHistoryValues.seconds(saved.totalActiveTime))
            .applying(ledgerCheck: saved.ledgerCheck)
        XCTAssertEqual(row.tokens, 3_000)
        XCTAssertEqual(row.sessions, 2)
        XCTAssertNil(row.costUSD)
        XCTAssertNil(row.activeSeconds, "no active time was saved for that usage")
        XCTAssertNil(row.unavailableReason)
    }

    func testTheAppReadsAnUnknownWeekAndHistoryShowsNoNumbers() throws {
        let f = try fixture()
        defer { f.remove() }
        // Sessions ran, the week was saved as zero, the ledger holds nothing.
        try f.write(snapshot(f.monday, tokens: 0, sessions: 3, entries: []))
        var settled = Set<String>()
        XCTAssertEqual(SavedWeekLedgerCheck.checkClaudeWeeks(directory: f.weeks, store: f.store,
                                                             installationID: f.installation, settled: &settled).unknown,
                       ["\(Self.week).json"])
        let saved = try XCTUnwrap(WeeklySnapshot.fromArchive(data: try Data(contentsOf: f.file)))
        XCTAssertEqual(saved.ledgerCheck, SavedWeekLedgerCheck.unknownValue)
        let row = HistoryToolRow(tool: "claude", tokens: AppControlHistoryValues.count(saved.totalTokens),
                                 costUSD: saved.knownTotalCost.flatMap { AppControlHistoryValues.costUSD($0) },
                                 sessions: AppControlHistoryValues.count(saved.totalSessionCount),
                                 activeSeconds: AppControlHistoryValues.seconds(saved.totalActiveTime))
            .applying(ledgerCheck: saved.ledgerCheck)
        XCTAssertNil(row.tokens)
        XCTAssertNil(row.sessions)
        XCTAssertNil(row.costUSD)
        XCTAssertEqual(row.unavailableReason, SavedWeekLedgerCheck.unknownReason)
    }

    // MARK: Fixture

    private func snapshot(_ monday: Date, tokens: Int, sessions: Int, entries: [SessionSummary]) -> WeeklySnapshot {
        WeeklySnapshot(weekId: Self.week, weekStart: monday, totalTokens: tokens, totalActiveTime: 0, totalCost: 0,
                       totalSessionCount: sessions, peakConcurrentSessions: 0, totalHookBlocks: 0,
                       totalSubagentsSpawned: 0, totalCacheCreation: 0, totalCacheRead: 0, totalCompactions: 0,
                       toolCountsAggregate: [:], sessionSummaries: entries, previousWeekTokens: nil,
                       previousWeekActiveTime: nil, previousWeekCost: nil)
    }

    private struct Fixture {
        let folder: URL
        let weeks: URL
        let file: URL
        let store: UsageLedgerStore
        let installation: String
        let monday: Date

        func remove() {
            store.close()
            try? FileManager.default.removeItem(at: folder)
        }

        /// The bytes `WeeklyAccumulator.writeWeeklyArchive` writes.
        func write(_ snapshot: WeeklySnapshot) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(snapshot).write(to: file)
        }

        func addUsage(day: String, session: String, tokens: Int64) throws {
            let noon = try XCTUnwrap(ISO8601DateFormatter().date(from: "\(day)T12:00:00Z"))
            let atMs = Int64(noon.timeIntervalSince1970 * 1000)
            let fact = UsageLedgerFact(
                installationID: installation, measurementSource: CLILedgerMeasurementSource.claudeCode,
                sourceEventID: "\(day)-\(session)", sourceRevision: 0, harness: .claudeCode, childSessionID: session,
                provider: "synthetic", model: "synthetic", billingClass: .subscriptionIncluded,
                quality: .exactSourceRecorded, periodGrain: .day, dayKey: day, counts: .init(totalTokens: tokens),
                money: [], sourceAtMs: atMs, observedAtMs: atMs)
            _ = try store.apply(facts: [fact], cursors: [])
        }
    }

    private func fixture() throws -> Fixture {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("saved-week-234-app-\(UUID().uuidString)", isDirectory: true)
        let weeks = folder.appendingPathComponent("weekly-reports", isDirectory: true)
        try FileManager.default.createDirectory(at: weeks, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let store = try UsageLedgerStore(path: folder.appendingPathComponent("usage-ledger.db").path)
        let installation = try store.adoptLocalInstallation(proposedInstallationID: "visualizer-test-234-app",
                                                            machineID: "visualizer-test-234-app-machine", createdAtMs: 1)
        let monday = try XCTUnwrap(AccountingCalendar.mondayStart(forWeekKey: Self.week))
        return Fixture(folder: folder, weeks: weeks, file: weeks.appendingPathComponent("\(Self.week).json"),
                       store: store, installation: installation, monday: monday)
    }
}
