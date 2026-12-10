@testable import ClaudeVisualizerCore
import Foundation
import SQLite3
import XCTest

/// PR #7 review (#6): the mechanism behind `DecemberPricingUpgradeTests`, one
/// rule at a time.
final class UsageLedgerEstimateBasisTests: XCTestCase {
    private static let installation = "estimate-basis-installation"
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("estimate-basis-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func openStore() throws -> UsageLedgerStore {
        let store = try UsageLedgerStore(path: root.appendingPathComponent("ledger.sqlite").path)
        try store.registerInstallation(installationID: Self.installation, machineID: "estimate-basis-machine", createdAtMs: 1)
        return store
    }

    /// A Claude Code day fact: 100K input + 10K output of `model` on 5 Dec.
    private func claudeFact(model: String, amount: Int64?, snapshot: String?, event: String = "day-1") throws -> UsageLedgerFact {
        UsageLedgerFact(
            installationID: Self.installation, measurementSource: CLILedgerMeasurementSource.claudeCode,
            sourceEventID: event, sourceRevision: 0, harness: .claudeCode, provider: "anthropic", model: model,
            billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day, dayKey: "2026-12-05",
            counts: UsageLedgerCounts(totalTokens: 110_000, inputTokens: 100_000, cacheReadTokens: 0, cacheWriteTokens: 0,
                                      outputTokens: 10_000, apiCallCount: 1),
            money: try amount.map { [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: try MicroUSD($0))] } ?? [],
            pricingSnapshotID: snapshot,
            sourceAtMs: 1_796_468_400_000, observedAtMs: 1_796_468_400_000
        )
    }

    func testVerdictsKeepRepriceOrDrop() throws {
        let released = try DecemberPricingUpgradeTests.releasedSnapshot()
        let resolver = UsageLedgerEstimateBasis.Resolver(current: PricingProvenance.current) {
            $0 == released.snapshotID ? released : nil
        }
        func verdict(_ fact: UsageLedgerFact) -> UsageLedgerEstimateBasis.Verdict {
            resolver.verdict(UsageLedgerEstimateBasis.Stored(fact: fact))
        }
        // Mythos 5.2 under the Mythos 5 row ($1.50) reprices to its own ($1.20).
        XCTAssertEqual(verdict(try claudeFact(model: "claude-mythos-5-2", amount: 1_500_000, snapshot: released.snapshotID)),
                       .repriced(1_200_000))
        // An amount the old row does not reproduce is not the app's arithmetic
        // on these counts: unknown, never a guess.
        XCTAssertEqual(verdict(try claudeFact(model: "claude-mythos-5-2", amount: 1_400_000, snapshot: released.snapshotID)),
                       .unknown)
        // A price list this ledger does not hold cannot be checked.
        XCTAssertEqual(verdict(try claudeFact(model: "claude-mythos-5-2", amount: 1_500_000, snapshot: "unrecorded")), .unknown)
        // An unchanged row, the current list and source-reported money stay.
        XCTAssertEqual(verdict(try claudeFact(model: "claude-opus-5-5", amount: 999, snapshot: released.snapshotID)), .keep,
                       "an unchanged row is not even re-verified")
        XCTAssertEqual(verdict(try claudeFact(model: "claude-mythos-5-2", amount: 1_500_000,
                                              snapshot: PricingProvenance.current.snapshotID)), .keep)
        XCTAssertEqual(verdict(try claudeFact(model: "claude-mythos-5-2", amount: 1_500_000, snapshot: nil)), .keep)

        // The corrected fact: the estimate replaced and stamped with the
        // current list, or removed with its stamp. Counts never change.
        let stale = try claudeFact(model: "claude-mythos-5-2", amount: 1_500_000, snapshot: released.snapshotID)
        let repriced = resolver.corrected(stale)
        XCTAssertEqual(repriced.money.first?.amount.value, 1_200_000)
        XCTAssertEqual(repriced.pricingSnapshotID, PricingProvenance.current.snapshotID)
        XCTAssertEqual(repriced.counts, stale.counts)
        let dropped = resolver.corrected(try claudeFact(model: "claude-mythos-5-2", amount: 1_400_000, snapshot: released.snapshotID))
        XCTAssertTrue(dropped.money.isEmpty)
        XCTAssertNil(dropped.pricingSnapshotID)
    }

    func testTheCorrectionRunsOncePerPriceListInOneTransaction() throws {
        let released = try DecemberPricingUpgradeTests.releasedSnapshot()
        let store = try openStore()
        defer { store.close() }
        try store.recordPricingSnapshot(released)
        _ = try store.apply(facts: [
            try claudeFact(model: "claude-mythos-5-2", amount: 1_500_000, snapshot: released.snapshotID, event: "mythos"),
            try claudeFact(model: "claude-opus-5-5", amount: 600_000, snapshot: released.snapshotID, event: "opus"),
            try claudeFact(model: "claude-mythos-5-2", amount: 1_400_000, snapshot: released.snapshotID, event: "odd"),
        ])
        XCTAssertEqual(try store.reconcileStoredEstimates().skipped, true, "this open already settled its price list")
        // As the released app leaves it: no basis recorded (the key is not
        // caller-writable, so a second connection removes it).
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("ledger.sqlite").path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "DELETE FROM ledger_metadata WHERE key = 'estimate_basis';", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let first = try store.reconcileStoredEstimates()
        XCTAssertEqual(first.checked, 3)
        XCTAssertEqual(first.repriced, 1)
        XCTAssertEqual(first.dropped, 1)
        XCTAssertEqual(try store.metadataValue(forKey: UsageLedgerEstimateBasis.metadataKey),
                       PricingProvenance.current.snapshotID)
        let opus = try XCTUnwrap(try store.factState(installationID: Self.installation,
                                                     measurementSource: CLILedgerMeasurementSource.claudeCode,
                                                     sourceEventID: "opus", grain: .day))
        XCTAssertEqual(opus.revision, 0, "an unchanged row is never rewritten")
        let mythos = try XCTUnwrap(try store.factState(installationID: Self.installation,
                                                       measurementSource: CLILedgerMeasurementSource.claudeCode,
                                                       sourceEventID: "mythos", grain: .day))
        XCTAssertEqual(mythos.revision, 1)
        XCTAssertEqual(mythos.money.first?.amount.value, 1_200_000)
        XCTAssertTrue(try store.reconcileStoredEstimates().skipped, "a second pass does nothing")
    }

    func testACopiedLedgerFollowsTheCurrentListToo() throws {
        let released = try DecemberPricingUpgradeTests.releasedSnapshot()
        let store = try openStore()
        defer { store.close() }
        try store.recordPricingSnapshot(released)
        var summary = UsageLedgerMachineImport.Summary()
        let copied = UsageLedgerMachineImport.copiedLedgerFacts(
            [try claudeFact(model: "claude-mythos-5-2", amount: 1_500_000, snapshot: released.snapshotID),
             try claudeFact(model: "claude-mythos-5-2", amount: 1_500_000, snapshot: nil, event: "day-2")],
            installationID: "other-mac", archivedWeeks: [], localSessions: [:],
            knownSnapshots: try store.pricingSnapshotIDs(),
            estimates: UsageLedgerEstimateBasis.Resolver(store: store), summary: &summary
        )
        XCTAssertEqual(copied.count, 2)
        let amounts = copied.map { $0.money.first?.amount.value }.sorted { ($0 ?? 0) < ($1 ?? 0) }
        XCTAssertEqual(amounts, [1_200_000, 1_500_000], "the app's own estimate follows; the unstamped amount stays")
    }

    func testTheDroppedFolderStampFollowsThePriceList() throws {
        let released = try DecemberPricingUpgradeTests.releasedSnapshot()
        let index = UsageLedgerStore.ImportedMachineFactIndex()
        XCTAssertNotEqual(UsageLedgerMachineHistory.inputStamp(root, index: index, pricing: released),
                          UsageLedgerMachineHistory.inputStamp(root, index: index),
                          "a new price list re-plans a dropped folder's history from its files")
        XCTAssertEqual(UsageLedgerMachineHistory.inputStamp(root, index: index),
                       UsageLedgerMachineHistory.inputStamp(root, index: index))
    }
}
