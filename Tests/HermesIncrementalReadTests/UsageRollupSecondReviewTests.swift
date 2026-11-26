import Foundation
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore

final class UsageRollupSecondReviewTests: XCTestCase {
    typealias Fixture = UsageLiftFoldFixture
    typealias Oracle = UsageRollupOracleTests
    typealias Control = UsageLedgerRollupControl

    func testRealClockSettingsDiscoveryAndReplacementAreBounded() throws {
        let fixture = try Fixture(seed: 0xC2_0201, dayCount: 12, bigDayFacts: 300)
        defer { fixture.remove() }
        try Oracle.setProjects(fixture, assignments: Fixture.assignments, groups: Fixture.groups)
        // Bulk valid facts keep SETUP bounded: thousands of individual
        // attribution writes would benchmark fixture construction instead.
        try Oracle.within(fixture, budget: .init(days: 0, milliseconds: 0)) {
            let store = try fixture.writableStore()
            defer { store.close() }
            let bulk = (0..<9_700).map { index -> UsageLedgerFact in
                var fact = Oracle.lateFact(day: fixture.bigDay, event: "bounded-big-\(index)", tokens: 10)
                fact.parentSessionID = "bounded-session-\(index)"
                fact.childSessionID = fact.parentSessionID
                return fact
            }
            _ = try store.apply(facts: bulk + [Oracle.lateFact(day: fixture.bigDay, event: "rare-scope", tokens: 1, profile: "rare")])
        }
        try Oracle.buildAll(fixture)
        // A tiny scope can require a whole large day to be searched. LIMIT
        // bounds matches, not the cost of finding that one rare profile.
        try Oracle.setProjects(fixture, assignments: Fixture.assignments.merging(["rare": "repo-r"]) { $1 }, groups: Fixture.groups)
        try Oracle.within(fixture) {
            let store = try fixture.writableStore()
            defer { store.close() }
            let start = DispatchTime.now().uptimeNanoseconds
            try store.inTransaction {}
            XCTAssertLessThanOrEqual(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000, 50,
                                     "rare-scope discovery is bounded even when it must search non-matching facts")
        }
        try Oracle.buildAll(fixture)
        try Oracle.setProjects(fixture, assignments: Fixture.assignments.merging(["alpha": "repo-t"]) { $1 }, groups: Fixture.groups)
        try Oracle.within(fixture) {
            let store = try fixture.writableStore()
            defer { store.close() }
            let start = DispatchTime.now().uptimeNanoseconds
            try store.inTransaction {}
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            XCTAssertLessThanOrEqual(ms, 50, "settings-only commit includes discovery, deletion, lift, folds and COMMIT")
        }
        // No hidden whole-day delete when restarting an already built large day.
        Oracle.raw(fixture, "UPDATE usage_day_state SET rev=rev+1 WHERE day_key='\(fixture.bigDay)'")
        try Oracle.within(fixture) {
            let store = try fixture.writableStore()
            defer { store.close() }
            let start = DispatchTime.now().uptimeNanoseconds
            try store.inTransaction {}
            XCTAssertLessThanOrEqual(Double(DispatchTime.now().uptimeNanoseconds-start)/1_000_000, 50)
        }
        try Oracle.buildAll(fixture)
        try Oracle.reportsEqualOracle(fixture, context: "real-clock settings rebuild")
    }
}
