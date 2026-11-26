import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

final class LedgerWeeklyTotalsTests: XCTestCase {
    func testWeeklyHeadersCountConversationsNotProfilesAndIgnoreWeekDuplicates() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!).appendingPathComponent("weekly-ledger-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try UsageLedgerStore(path: root.appendingPathComponent("usage.db").path)
        defer { store.close() }
        let installation = try store.adoptLocalInstallation(proposedInstallationID: "test-installation", machineID: "test-machine", createdAtMs: 1)
        for (index, session) in ["conversation-a", "conversation-b", "conversation-a"].enumerated() {
            let fact = UsageLedgerFact(installationID: installation, measurementSource: HermesLedgerMeasurementSource.sessionModelUsage, sourceEventID: "event-\(index)", sourceRevision: 0, harness: .hermes, profileID: "MixedCase", childSessionID: session, provider: "synthetic", model: "synthetic", billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day, dayKey: "2026-10-27", counts: .init(totalTokens: 100, activeMilliseconds: 1000), money: [], sourceAtMs: 1793102400000, observedAtMs: 1793102400000)
            _ = try store.apply(facts: [fact], cursors: [])
        }
        let snapshot = try LedgerWeeklyTotals.read(store: store, weekKey: "2026-W44", installationID: installation)
        XCTAssertEqual(snapshot[.hermes]?.tokens, 300)
        XCTAssertEqual(snapshot[.hermes]?.sessionCount, 2)
        XCTAssertEqual(snapshot[.hermes]?.activeSeconds, 3)
        XCTAssertEqual(snapshot[.codex]?.tokens, 0)
    }

    func testWeeklyNativeTotalsNeverIncludeImportedPeerFacts() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? ".build/test-scratch").appendingPathComponent("weekly-scope-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageLedgerStore(path: root.appendingPathComponent("ledger.db").path)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "local-machine", createdAtMs: 1)
        try store.registerInstallation(installationID: "peer", machineID: "other-machine", createdAtMs: 1)
        for installation in ["local", "peer"] {
            let fact = UsageLedgerFact(installationID: installation, measurementSource: HermesLedgerMeasurementSource.sessionModelUsage, sourceEventID: installation, sourceRevision: 0, harness: .hermes, childSessionID: installation, provider: "synthetic", model: "synthetic", billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day, dayKey: "2026-10-27", counts: .init(totalTokens: 100), money: [], sourceAtMs: 1793102400000, observedAtMs: 1793102400000)
            _ = try store.apply(facts: [fact], cursors: [])
        }
        let totals = try LedgerWeeklyTotals.read(store: store, weekKey: "2026-W44")
        XCTAssertEqual(totals[.hermes]?.tokens, 100)
        XCTAssertEqual(totals[.hermes]?.sessionCount, 1)
    }

    func testIdleLedgerRollsOverWithoutNewReceipts() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let monday = calendar.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 12))!
        XCTAssertEqual(LedgerWeeklyTotals.refreshWeek(publishedWeek: "2026-W44", now: monday), "2026-W45")
        XCTAssertNil(LedgerWeeklyTotals.refreshWeek(publishedWeek: "2026-W45", now: monday))
        XCTAssertEqual(LedgerWeeklyTotals.refreshWeek(publishedWeek: nil, now: monday), "2026-W45", "retry failed or missing ledger reads without a source commit")
    }

    func testNativeHeadlinesReadLedgerNotVisibleRows() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        XCTAssertTrue(text.contains("ledgerWeeklyCache = LedgerWeeklyTotalsCache()") && text.contains("cache.read(store: store, weekKey: week)"))
        let headlines = text.components(separatedBy: "var weeklyTokens: Int {")[1].components(separatedBy: "func startPolling()")[0]
        XCTAssertFalse(headlines.contains(".reduce("))
        XCTAssertFalse(headlines.contains("closedTokens"))
    }

    func testCopiedOwnerParityWhenExplicitlyRequested() throws {
        guard let path = ProcessInfo.processInfo.environment["VISUALIZER_PARITY_COPY"] else { throw XCTSkip("owner snapshot comparison is opt-in") }
        XCTAssertFalse(path.isEmpty)
        let root = URL(fileURLWithPath: path)
        let store = try UsageLedgerStore.openReadOnly(path: root.appendingPathComponent("usage-ledger.db").path)
        defer { store.close() }
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("state.json"))) as? [String: Any])
        let legacy = state["weekly"] as! [String: [String: Any]]
        let week = legacy["claude"]!["weekId"] as! String
        let snapshot = try LedgerWeeklyTotals.read(store: store, weekKey: week)
        var receipt: [String: Any] = ["week": week]
        for provider in [SessionProvider.claude, .codex, .hermes, .opencode] {
            let old = legacy[provider.rawValue]!, value = snapshot[provider]!
            receipt[provider.rawValue] = ["legacyTokens": old["tokens"]!, "ledgerTokens": value.tokens, "tokensDifference": value.tokens - (old["tokens"] as! Int), "legacyActiveSeconds": old["activeSeconds"]!, "ledgerActiveSeconds": value.activeSeconds, "activeSecondsDifference": value.activeSeconds - (old["activeSeconds"] as! Double), "legacyCostUSD": old["costUSD"]!, "ledgerCostUSD": value.costUSD, "costUSDDifference": value.costUSD - (old["costUSD"] as! Double)]
        }
        let bytes = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys, .prettyPrinted])
        try bytes.write(to: root.appendingPathComponent("weekly-parity.json"))
        print("PARITY_NUMERIC_ONLY " + String(decoding: bytes, as: UTF8.self))
    }
}
