import Foundation
import XCTest
@testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// Count writes inside the importer's real transaction. Row IDs can be
/// reused after a delete, so comparing IDs alone would miss a full rewrite.
final class PeerUsageRefresh220Tests: XCTestCase {
    private let day = "2026-11-11"
    private let source = "test-sender"
    private let target = "test-viewer"

    private func fact(_ index: Int, tokens: Int64 = 1000) throws -> UsageLedgerFact {
        let ms = Int64(try XCTUnwrap(AccountingCalendar.date(fromDayKey: day)).timeIntervalSince1970 * 1000) + 3_600_000
        return UsageLedgerFact(
            installationID: source, measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
            sourceEventID: "event-\(index)", sourceRevision: 0, harness: .hermes,
            profileID: "fixture", projectID: "Example", parentSessionID: index.isMultiple(of: 2) ? nil : "session-\(index - 1)",
            childSessionID: "session-\(index)", provider: "fixture", model: "without-a-list-price",
            billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
            counts: .init(totalTokens: tokens, inputTokens: tokens, apiCallCount: 1),
            money: index.isMultiple(of: 2) ? [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent,
                                                                     amount: try MicroUSD(tokens * 2))] : [],
            sourceAtMs: ms, observedAtMs: ms)
    }

    private func wire(_ facts: [UsageLedgerFact], names: Bool = true) throws -> Data {
        try PeerUsageExchange.encode(.init(installationID: source, machineID: "fixture",
            machineName: nil, ledgerSchema: UsageLedgerStore.currentSchemaVersion, facts: facts,
            shareNames: names, accountingZone: AccountingCalendar.timeZone.identifier))
    }

    private func withReceiver(_ body: (UsageLedgerStore) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let prefs = IsolatedDefaults("peer-refresh")
        defer { prefs.remove() }
        let store = try UsageLedgerStore(path: root.appendingPathComponent("usage.db").path, selfHostedDefaults: prefs.defaults)
        defer { store.close() }
        try store.execute("CREATE TEMP TABLE mutations(kind TEXT)")
        for kind in ["INSERT", "DELETE", "UPDATE"] {
            try store.execute("""
                CREATE TEMP TRIGGER count_\(kind) AFTER \(kind) ON usage_fact
                BEGIN INSERT INTO mutations VALUES('\(kind)'); END
                """)
        }
        try body(store)
        XCTAssertEqual(store.openPreparedStatementCount, 0)
    }

    private func checkTotals(_ store: UsageLedgerStore, tokens: Int, sessions: Int, unpriced: Int) throws {
        let installation = PeerUsageExchange.pseudonym("installation", source)
        let week = AccountingCalendar.weekKey(for: try XCTUnwrap(AccountingCalendar.date(fromDayKey: day)))
        let saved = try store.readWeeklyMaterialization(weekKey: week, installationID: installation)
        XCTAssertEqual(saved, try LedgerWeeklyTotals.readComplete(store: store, weekKey: week, installationID: installation))
        let sum = try XCTUnwrap(saved[.hermes])
        XCTAssertEqual(sum.tokens, tokens)
        XCTAssertEqual(sum.sessionCount, sessions)
        XCTAssertEqual(sum.unpricedFacts, unpriced)
        XCTAssertEqual(try store.queryText("SELECT count(*) FROM weekly_dirty"), "0")
        XCTAssertEqual(store.openPreparedStatementCount, 0)
    }

    func testRenameOneCorrectionAndRemovalOnlyTouchTheirOwnEvents() throws {
        try withReceiver { store in
            var entries = try (0..<240).map { try fact($0) }
            let original = try wire(entries)
            var now: Int64 = 1_000
            func refresh(_ bytes: Data, _ label: String, count: Int, writes: Int) throws {
                try store.execute("DELETE FROM mutations")
                now += 1
                let result = PeerUsageExchange.importDocument(body: bytes, store: store, localMachineID: target,
                                                              nowMs: now, machineLabel: label)
                XCTAssertEqual(result, .imported(factCount: count, label: label))
                XCTAssertEqual(try store.queryText("SELECT count(*) FROM mutations"), String(writes))
            }
            try refresh(original, "Desktop", count: 240, writes: 240)
            try checkTotals(store, tokens: 240_000, sessions: 120, unpriced: 120)
            try refresh(original, "Notebook", count: 240, writes: 0)

            entries[0] = try fact(0, tokens: 3000)
            entries[1].projectID = "Renamed" // the measurement digest alone would miss this
            entries.removeLast()
            try refresh(wire(entries), "Notebook", count: 239, writes: 5)
            XCTAssertEqual(try store.queryText("SELECT count(*) FROM usage_fact WHERE project_id = 'Renamed'"), "1")
            XCTAssertEqual(try store.queryText("SELECT sum(amount_micro_usd) FROM usage_money"), "244000")
            try checkTotals(store, tokens: 241_000, sessions: 120, unpriced: 119)
            try refresh(original, "Desktop", count: 240, writes: 5)
            try checkTotals(store, tokens: 240_000, sessions: 120, unpriced: 120)
            XCTAssertEqual(try store.queryText("SELECT count(*) FROM usage_fact WHERE project_id = 'Example'"), "240")
            XCTAssertEqual(PeerUsageExchange.importDocument(body: original, store: store, localMachineID: target,
                nowMs: now + 1, machineLabel: "Desktop"), .unchanged(label: "Desktop"))
        }
    }

    func testProjectSpellingMatchesTheReceiptByteForByte() throws {
        try withReceiver { store in
            var first = try fact(0), second = try fact(1)
            first.projectID = "Cafe\u{0301}"
            let old = try wire([first])
            first.projectID = "Caf\u{00e9}"
            second.projectID = first.projectID
            let revised = try wire([first, second])

            func receive(_ body: Data, _ tick: Int64) -> PeerUsageExchange.ImportResult {
                PeerUsageExchange.importDocument(body: body, store: store, localMachineID: target,
                                                 nowMs: tick, machineLabel: "Laptop")
            }
            XCTAssertEqual(receive(old, 1), .imported(factCount: 1, label: "Laptop"))
            XCTAssertEqual(try store.queryText("SELECT hex(project_id) FROM usage_fact"), "43616665CC81")
            XCTAssertEqual(receive(revised, 2), .imported(factCount: 2, label: "Laptop"))
            XCTAssertEqual(receive(revised, 3), .unchanged(label: "Laptop"))
            // SQLite groups the bytes. String equality would miss a stale spelling.
            XCTAssertEqual(try store.queryText("SELECT count(*) FROM usage_fact WHERE hex(project_id) = '436166C3A9'"), "2")
            XCTAssertEqual(try store.queryText("SELECT count(DISTINCT lower(project_id)) FROM usage_fact"), "1")
        }
    }

    func testStatementReuseIsScopedAndClearsBindingsEvenOnEarlyExit() throws {
        try withReceiver { store in
            enum Stop: Error { case fixture }
            let sql = "SELECT ?"
            XCTAssertThrowsError(try store.withRepeatedStatements {
                try store.withStatement(sql) { outer in
                    try store.bind(outer, 1, "first")
                    try store.withStatement(sql) { inner in
                        XCTAssertNotEqual(outer, inner)
                        try store.bind(inner, 1, "second")
                        XCTAssertTrue(try store.stepRow(inner))
                        XCTAssertEqual(store.columnText(inner, 0), "second")
                    }
                    XCTAssertTrue(try store.stepRow(outer))
                    XCTAssertEqual(store.columnText(outer, 0), "first")
                }
                XCTAssertEqual(store.openPreparedStatementCount, 1)
                // A re-bound null, even if the prior query left a row unread.
                XCTAssertNil(try store.queryText(sql))
                XCTAssertEqual(store.openPreparedStatementCount, 1)
                throw Stop.fixture
            }) { XCTAssertTrue($0 is Stop) }
            XCTAssertEqual(store.openPreparedStatementCount, 0)
            XCTAssertEqual(try store.queryText("SELECT 1"), "1")
        }
    }

    func testFailedReplacementRollsBackThenASecondImportRemovesNames() throws {
        try withReceiver { store in
            let entries = try (0..<4).map { try fact($0) }
            let named = try wire(entries), anonymous = try wire(entries, names: false)
            func refresh(_ data: Data, _ tick: Int64) -> PeerUsageExchange.ImportResult {
                PeerUsageExchange.importDocument(body: data, store: store, localMachineID: target,
                                                 nowMs: tick, machineLabel: "Notebook")
            }
            let accepted = PeerUsageExchange.ImportResult.imported(factCount: 4, label: "Notebook")
            XCTAssertEqual(refresh(named, 1), accepted)
            try store.execute("DELETE FROM mutations")
            try store.execute("""
                CREATE TEMP TRIGGER stop_refresh BEFORE INSERT ON usage_money
                BEGIN SELECT RAISE(ABORT, 'fixture failure'); END
                """)
            XCTAssertEqual(refresh(anonymous, 2), .refused("import_failed"))
            XCTAssertEqual(try store.queryText("SELECT count(*) FROM mutations"), "0")
            XCTAssertEqual(try store.queryText("SELECT count(*) FROM usage_fact WHERE project_id = 'Example'"), "4")
            XCTAssertEqual(refresh(named, 3), .unchanged(label: "Notebook"))
            try checkTotals(store, tokens: 4000, sessions: 2, unpriced: 2)
            try store.execute("DROP TRIGGER stop_refresh")
            XCTAssertEqual(refresh(anonymous, 4), accepted)
            XCTAssertEqual(try store.queryText("SELECT count(*) FROM usage_fact WHERE project_id = 'Example' OR profile_id = 'fixture'"), "0")
            try checkTotals(store, tokens: 4000, sessions: 2, unpriced: 2)
        }
    }
}
