import ClaudeVisualizerCore
import VisualizerCollectorKit
import XCTest

/// The collector's strict snapshot keeps the build's snapshot ID but drops the
/// catch-all resolution. Equal IDs must never mean equal rows: a model the list
/// does not name stays unpriced on the collector, however the snapshot reaches the
/// estimator (PR #169 review pass 1, finding 1).
final class CollectorStrictPricingTests: XCTestCase {
    private let counts = UsageLedgerCounts(totalTokens: 2_000, inputTokens: 1_000, outputTokens: 1_000)

    func testSuppliedStrictSnapshotIsHonoredEvenWhenItsIDEqualsTheBuildID() {
        let strict = CollectorUsageLedger.strictPricing
        XCTAssertEqual(strict.snapshotID, PricingProvenance.current.snapshotID, "premise: the IDs are equal")
        XCTAssertNotEqual(strict, PricingProvenance.current, "premise: the rows differ")
        let route = UsageBillingRouteRules.route(provider: "anthropic", baseURL: nil)
        let unlisted = "review-unlisted-model-qzx"
        let lane = UsageRouteMoney.pricingLane(route: route, model: unlisted)
        XCTAssertNotNil(lane)
        XCTAssertNil(strict.entry(provider: lane ?? "", model: unlisted).flatMap { $0.entryID == PricingProvenance.fallbackEntryID(provider: lane ?? "") ? $0 : nil },
                     "the strict list has no catch-all row")
        XCTAssertNil(UsageRouteMoney.estimate(route: route, model: unlisted, counts: counts, snapshot: strict),
                     "an unknown collector model never gains fallback money")
        XCTAssertNil(UsageRouteMoney.estimate(route: route, model: unlisted, counts: counts, snapshot: PricingProvenance.current),
                     "the build also leaves unlisted usage unpriced")
        for snapshot in [strict, PricingProvenance.current] {
            for unknown in ["claude-sonnet-9-9", "claude-sonnet-4-5-unknown", "test-sonnet"] {
                XCTAssertNil(UsageRouteMoney.estimate(route: route, model: unknown, counts: counts, snapshot: snapshot),
                             "a family substring alone cannot supply money")
            }
        }
        // Both snapshots can still price a model that matches the Sonnet family.
        let named = "claude-sonnet-4-5"
        let strictNamed = UsageRouteMoney.estimate(route: route, model: named, counts: counts, snapshot: strict)
        XCTAssertNotNil(strictNamed)
        XCTAssertEqual(strictNamed, UsageRouteMoney.estimate(route: route, model: named, counts: counts, snapshot: PricingProvenance.current))
        let modified = UsageLedgerPricingSnapshot(snapshotID: strict.snapshotID, registryVersion: strict.registryVersion,
            rows: strict.rows.map { $0.modelMatcher == "sonnet" ? $0.replacing(inputRateMicro: 1_000_000) : $0 })
        XCTAssertNotEqual(strictNamed, UsageRouteMoney.estimate(route: route, model: named, counts: counts, snapshot: modified),
                          "a supplied price table with the build ID still uses its own rates")
    }
}
