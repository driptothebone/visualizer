import XCTest
import VisualizerTestSupport
@testable import ClaudeVisualizerCore

/// Review pass 1 (PR #169) regressions: oversized-week consistency check,
/// open-store price-preference repricing, no-price availability, and the
/// explicit publisher-failure marker with no ledger beside the history.
extension SettledRound4Tests {
    private func localFixture(defaults: UserDefaults, _ body: (UsageLedgerStore, URL, URL) throws -> Void) throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).resolvingSymlinksInPath().appendingPathComponent("vzr4r-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = root.appendingPathComponent("usage-ledger.db")
        let store = try UsageLedgerStore(path: ledger.path, selfHostedDefaults: defaults)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "machine", createdAtMs: 1)
        try body(store, ledger, root.appendingPathComponent("usage-history.json"))
    }

    /// 1,000 tokens (500 input + 500 output): $0.001 at a rate of 1 USD per million.
    private func localFact(_ slot: Int, _ revision: Int) -> UsageLedgerFact {
        let day = "2026-11-10"
        return .init(installationID: "local", measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
                     sourceEventID: "local-\(slot)", sourceRevision: Int64(revision), harness: .hermes,
                     profileID: "fixture", parentSessionID: nil, childSessionID: "lsession-\(slot)",
                     provider: "self-hosted", model: "default", billingClass: .localSelfHosted,
                     quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                     counts: .init(totalTokens: 1000, inputTokens: 500, outputTokens: 500, activeMilliseconds: Int64(revision)),
                     money: [], sourceAtMs: Int64(AccountingCalendar.date(fromDayKey: day)!.addingTimeInterval(43200).timeIntervalSince1970 * 1000),
                     observedAtMs: 1)
    }

    private func route(_ store: UsageLedgerStore, slots: [Int]) throws {
        for slot in slots {
            try store.recordSelfHostedRoute(installation: "local", profile: "fixture", session: "lsession-\(slot)", model: "default", endpoint: "http://node.local:8000/v1")
        }
    }

    private func configure(_ defaults: UserDefaults, _ prices: [String]) throws {
        try SelfHostedModels.save(try SelfHostedModels.Configuration(name: "Fixture local", prices: prices), host: "node.local", detectedModel: "default", defaults: defaults)
    }

    private func hermes(_ values: [SessionProvider: LedgerWeeklyTotals.Value]) -> LedgerWeeklyTotals.Value {
        values[.hermes] ?? .init(tokens: 0, activeSeconds: 0, costUSD: 0, sessionCount: 0)
    }

    // Finding 2.
    func testOversizedHistoricalWeekDoesNotLockOutTheWriter() throws {
        try fixture { store, ledger, _ in
            let groups = 5_001
            for start in stride(from: 0, to: groups, by: 500) {
                _ = try store.apply(facts: (start..<min(start + 500, groups)).map { self.fact($0, 1) }, cursors: [])
            }
            let count = { (target: UsageLedgerStore) throws -> Int64 in
                try target.withStatement("SELECT count(*) FROM usage_fact") { s in _ = try target.stepRow(s); return target.columnInt64(s, 0)! }
            }
            XCTAssertEqual(try count(store), Int64(groups))
            XCTAssertThrowsError(try LedgerWeeklyTotals.read(store: store, weekKey: "2026-W46"), "the public display bound is unchanged")
            let running = try LedgerWeeklyTotalsCache().read(store: store, weekKey: "2026-W46")
            XCTAssertEqual(running[.hermes]?.tokens, groups * 1001)
            for attempt in 1...2 {
                try store.execute("INSERT OR REPLACE INTO weekly_state VALUES('weekly_projection_checked_ms','0')")
                let before = SettledWork.shared.snapshot()
                let reopened = try UsageLedgerStore(path: ledger.path)
                defer { reopened.close() }
                XCTAssertEqual(try count(reopened), Int64(groups), "no fact is deleted, attempt \(attempt)")
                XCTAssertNotEqual(try reopened.withStatement("SELECT value FROM weekly_state WHERE key='weekly_projection_checked_ms'") { s -> String? in
                    _ = try reopened.stepRow(s); return reopened.columnText(s, 0) }, "0", "the due check ran and settled, attempt \(attempt)")
                XCTAssertTrue(SettledWork.shared.since(before)[.weeklyFullRecomputes] == nil, "an oversized week is consistent, so nothing is rebuilt")
                XCTAssertEqual(try LedgerWeeklyTotalsCache().read(store: reopened, weekKey: "2026-W46"),
                               try LedgerWeeklyTotals.readComplete(store: reopened, weekKey: "2026-W46"))
                XCTAssertNoThrow(try reopened.checkWeeklyConsistency(force: true))
            }
        }
    }

    // Finding 3.
    func testChangedPricePreferencesRepriceUnchangedAndRevisedFactsOnAnOpenStore() throws {
        try IsolatedDefaults.with("r4-reprice") { defaults in
            try localFixture(defaults: defaults) { store, ledger, _ in
                try route(store, slots: [0, 1])
                _ = try store.apply(facts: [localFact(0, 1), localFact(1, 1)])
                let cache = LedgerWeeklyTotalsCache()
                try configure(defaults, ["1", "1", "1", "1"])
                XCTAssertEqual(try cache.read(store: store, weekKey: "2026-W46")[.hermes]?.knownCostUSD ?? -1, 0.002, accuracy: 1e-9)
                // Rate 1 -> 2, then revise only one fact: both must carry the new rate.
                try configure(defaults, ["2", "2", "2", "2"])
                _ = try store.apply(facts: [localFact(0, 2)])
                let revised = try cache.read(store: store, weekKey: "2026-W46")
                XCTAssertEqual(revised[.hermes]?.knownCostUSD ?? -1, 0.004, accuracy: 1e-9)
                XCTAssertEqual(revised, try LedgerWeeklyTotals.readComplete(store: store, weekKey: "2026-W46"))
                // Settings-only change: no fact is touched at all.
                try configure(defaults, ["3", "3", "3", "3"])
                let settingsOnly = try cache.read(store: store, weekKey: "2026-W46")
                XCTAssertEqual(settingsOnly[.hermes]?.knownCostUSD ?? -1, 0.006, accuracy: 1e-9)
                XCTAssertEqual(settingsOnly, try LedgerWeeklyTotals.readComplete(store: store, weekKey: "2026-W46"))
                // A native/read-only refresh with a newer preference answers from the same rate.
                let reader = try UsageLedgerStore.openReadOnly(path: ledger.path, selfHostedDefaults: defaults)
                defer { reader.close() }
                try configure(defaults, ["4", "4", "4", "4"])
                let refreshed = try LedgerWeeklyTotalsCache().read(store: reader, weekKey: "2026-W46")
                XCTAssertEqual(refreshed[.hermes]?.knownCostUSD ?? -1, 0.008, accuracy: 1e-9)
                XCTAssertEqual(refreshed, try LedgerWeeklyTotals.readComplete(store: reader, weekKey: "2026-W46"))
            }
        }
    }

    // Finding 4.
    func testBlankSelfHostedPricesAndNoPriceProvenanceStayUnavailable() throws {
        try IsolatedDefaults.with("r4-noprice") { defaults in
            try localFixture(defaults: defaults) { store, _, _ in
                try route(store, slots: [0, 1])
                _ = try store.apply(facts: [localFact(0, 1), localFact(1, 1)])
                try configure(defaults, ["", "", "", ""])
                let cache = LedgerWeeklyTotalsCache()
                let blank = try cache.read(store: store, weekKey: "2026-W46")
                XCTAssertNil(blank[.hermes]?.knownCostUSD, "blank prices are unavailable, not known $0")
                XCTAssertEqual(blank[.hermes]?.unpricedFacts, 2)
                XCTAssertEqual(blank, try LedgerWeeklyTotals.readComplete(store: store, weekKey: "2026-W46"))
                // Control: an explicitly configured genuine zero is a known $0.
                try configure(defaults, ["0", "0", "0", "0"])
                let zero = try cache.read(store: store, weekKey: "2026-W46")
                XCTAssertEqual(zero[.hermes]?.knownCostUSD, 0)
                XCTAssertEqual(zero[.hermes]?.unpricedFacts, 0)
                XCTAssertEqual(zero, try LedgerWeeklyTotals.readComplete(store: store, weekKey: "2026-W46"))
            }
        }
    }

    func testImportedNoPriceProvenanceStaysUnavailableAndImportedZeroStaysKnown() throws {
        try IsolatedDefaults.with("r4-peer") { defaults in
            try localFixture(defaults: defaults) { store, _, _ in
                _ = try store.apply(facts: [localFact(0, 1), localFact(1, 1)])
                func peer(_ slot: Int, _ provenance: String) throws {
                    let fact = localFact(slot, 1)
                    let key = SelfHostedModels.peerKey(installation: fact.installationID, source: fact.measurementSource, event: fact.sourceEventID)
                    let value = String(decoding: try JSONEncoder().encode(SelfHostedModels.Resolution(name: "Imported", micros: 0, tokens: 1000, provenance: provenance)), as: UTF8.self)
                    try store.writeMetadata(key: key, value: value)
                }
                try peer(0, "no price")
                try peer(1, "your price")
                let values = try LedgerWeeklyTotalsCache().read(store: store, weekKey: "2026-W46")
                XCTAssertNil(values[.hermes]?.knownCostUSD)
                XCTAssertEqual(values[.hermes]?.unpricedFacts, 1, "only the imported no-price fact is unavailable; the imported genuine zero is known")
                XCTAssertEqual(values, try LedgerWeeklyTotals.readComplete(store: store, weekKey: "2026-W46"))
            }
        }
    }

    // Finding 6.
    func testExplicitPublisherFailureMarksHistoryStaleWithoutALedger() throws {
        try fixture { store, ledger, history in
            _ = try store.apply(facts: [self.fact(0, 1)])
            let now = Date()
            XCTAssertTrue(UsageHistoryPublication(ledgerURL: ledger, fileURL: history).refresh(now: now))
            let data = try Data(contentsOf: history)
            let missing = ledger.deletingLastPathComponent().appendingPathComponent("no-ledger-here.db")
            XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
            // Control: a published, successful status and no ledger is current.
            XCTAssertNoThrow(try UsageHistoryPublication.validated(data, ledgerURL: missing, historyURL: history, now: now))
            // The publisher fails; the ledger is absent. The explicit failure still wins.
            let failing = UsageHistoryPublication(ledgerURL: missing, fileURL: history)
            XCTAssertFalse(failing.refresh(now: now.addingTimeInterval(100)))
            XCTAssertThrowsError(try UsageHistoryPublication.validated(data, ledgerURL: missing, historyURL: history, now: now))
            let annotated = try UsageHistoryPublication.annotated(data, ledgerURL: missing, historyURL: history, now: now)
            XCTAssertEqual((try JSONSerialization.jsonObject(with: annotated) as? [String: Any])?["freshness"] as? String, "stale")
            // Recovery clears it.
            XCTAssertTrue(UsageHistoryPublication(ledgerURL: ledger, fileURL: history).refresh(now: now.addingTimeInterval(200)))
            XCTAssertNoThrow(try UsageHistoryPublication.validated(data, ledgerURL: missing, historyURL: history, now: now))
            // Standalone compatibility: no status file at all.
            try FileManager.default.removeItem(at: UsageHistoryPublication.statusURL(history))
            XCTAssertNoThrow(try UsageHistoryPublication.validated(data, ledgerURL: missing, historyURL: history, now: now))
        }
    }
}
