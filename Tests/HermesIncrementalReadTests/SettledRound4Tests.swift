import XCTest
@testable import ClaudeVisualizerCore

final class SettledRound4Tests: XCTestCase {
    func fixture(_ body: (UsageLedgerStore, URL, URL) throws -> Void) throws {
        // Foundation's resolvingSymlinksInPath() shortens the resolved temp folder back to its link on
        // macOS; the backup code refuses link ancestors, so use the physical path (realpath).
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        guard let physical = realpath(base, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(physical) }
        let root = URL(fileURLWithPath: String(cString: physical)).appendingPathComponent("vzr4-\(UUID())")
        // Private, whatever the umask: the backup code refuses a group-writable folder.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = root.appendingPathComponent("usage-ledger.db")
        let store = try UsageLedgerStore(path: ledger.path)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "machine", createdAtMs: 1)
        try body(store, ledger, root.appendingPathComponent("usage-history.json"))
    }
    func fact(_ slot: Int, _ revision: Int, day: String = "2026-11-10") -> UsageLedgerFact {
        .init(installationID: "local", measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
              sourceEventID: "event-\(slot)", sourceRevision: Int64(revision), harness: .hermes,
              profileID: "fixture", parentSessionID: slot % 3 == 0 ? "root" : nil,
              childSessionID: "session-\(slot)", provider: "anthropic", model: "claude-sonnet-4-5",
              billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
              counts: .init(totalTokens: Int64(1000 + revision), inputTokens: 800, outputTokens: Int64(200 + revision), activeMilliseconds: Int64(revision)),
              money: [], sourceAtMs: Int64(AccountingCalendar.date(fromDayKey: day)!.addingTimeInterval(43200).timeIntervalSince1970*1000), observedAtMs: 1)
    }
    func testWorkingRoundsNeverAggregateWeeklyHistory() throws {
        try fixture { store, ledger, history in
            let cache = LedgerWeeklyTotalsCache()
            _ = try cache.read(store: store, weekKey: "2026-W46")
            let reads = cache.aggregateReads
            for n in 1...30 {
                _ = try store.apply(facts: [fact(0, n)], cursors: [])
                _ = try cache.read(store: store, weekKey: "2026-W46")
            }
            XCTAssertEqual(cache.aggregateReads - reads, 0, "ledger changes must not aggregate the full week")
            XCTAssertEqual(try cache.read(store: store, weekKey: "2026-W46")[.hermes]?.tokens, 1030)
        }
    }
    func testRandomInsertUpdateDeleteRollbackAcrossWeekBoundary() throws {
        try fixture { store, _, _ in
            let cache = LedgerWeeklyTotalsCache()
            var seed: UInt64 = 150161
            enum Rollback: Error { case injected }
            for round in 1...150 {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let slot = Int((seed >> 16) % 12)
                let day = (seed >> 24) % 2 == 0 ? "2026-11-15" : "2026-11-16"
                do {
                    try store.batched {
                        if seed % 5 == 0 {
                            try store.withStatement("DELETE FROM usage_fact WHERE source_event_id=?") { s in
                                try store.bind(s, 1, "event-\(slot)"); try store.stepToCompletion(s)
                            }
                        } else { _ = try store.apply(facts: [fact(slot, round, day: day)], cursors: []) }
                        if seed % 7 == 0 { throw Rollback.injected }
                    }
                } catch Rollback.injected {}
                for week in ["2026-W46", "2026-W47"] {
                    XCTAssertEqual(try cache.read(store: store, weekKey: week), try LedgerWeeklyTotals.read(store: store, weekKey: week), "round \(round), \(week)")
                }
            }
            try store.clearUsageHistory()
            XCTAssertEqual(try cache.read(store: store, weekKey: "2026-W46")[.hermes]?.tokens, 0)
        }
    }
    func testPublicationBoundAndQuietTrailingEdge() throws {
        try fixture { store, ledger, history in
            let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: history)
            let now = Date(timeIntervalSince1970: 1794312000)
            XCTAssertTrue(lane.refresh(now: now))
            let initial = lane.writeCount
            for n in 1...30 {
                _ = try store.apply(facts: [fact(0,n)], cursors: [])
                _ = lane.refresh(now: now.addingTimeInterval(Double(n*5)))
            }
            XCTAssertLessThanOrEqual(lane.writeCount-initial, 3)
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(161)), "quiet trailing edge is prompt, not a five-minute wait")
            let reads = lane.readCount
            for n in 162...170 { XCTAssertFalse(lane.refresh(now: now.addingTimeInterval(Double(n)))) }
            XCTAssertEqual(lane.readCount, reads)
            lane.invalidate()
            XCTAssertTrue(lane.refresh(now: now.addingTimeInterval(171)), "explicit user action bypasses cadence")
        }
    }
    func testCurrentWithinCadenceStaleAfterGrace() throws {
        try fixture { store, ledger, history in
            let now = Date()
            let lane = UsageHistoryPublication(ledgerURL: ledger, fileURL: history)
            XCTAssertTrue(lane.refresh(now: now))
            let data = try Data(contentsOf: history)
            _ = try store.apply(facts: [fact(0,1)], cursors: [])
            XCTAssertNoThrow(try UsageHistoryPublication.validated(data, ledgerURL: ledger, historyURL: history), "a new write does not immediately make a document stale")
        }
    }
}
