import Foundation
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore

final class RV187IndependentProbes: XCTestCase {
    typealias F = UsageLiftFoldFixture
    typealias O = UsageRollupOracleTests
    typealias C = UsageLedgerRollupControl

    func testWholePublicationFingerprintTracksAtomicIdentityReplacement() throws {
        let f = try F(seed: 0x188, dayCount: 12, bigDayFacts: 4)
        defer { f.remove() }
        O.raw(f, "DELETE FROM usage_money; DELETE FROM usage_fact; DELETE FROM usage_day_state; DELETE FROM ledger_metadata WHERE key LIKE 'session_attribution.%';")
        var before = O.lateFact(day: f.bigDay, event: "event-old", tokens: 100)
        before.counts = UsageLedgerCounts(totalTokens: 100, inputTokens: 80, outputTokens: 20)
        try O.write(f) { _ = try $0.apply(facts: [before]) }
        func snapshot() throws -> (String, Data, Data, String?) {
            try O.within(f) {
                let s = try f.readOnlyStore(); defer { s.close() }
                let fingerprint = try UsageHistoryDocument.inputFingerprint(store: s, measurementSources: F.sources, localMachineID: nil, now: F.now, defaults: f.defaults.defaults)
                let history = try C.$readsDisabled.withValue(true) {
                    try UsageHistoryDocument.build(store: s, measurementSources: F.sources, localMachineID: nil, now: F.now, projectAssignments: [:], projectGroups: [:], archivedProfiles: []).json
                }
                let period = try UsageReportPeriod.day(f.bigDay)
                let source = f.reportSource(maximumRows: 50)
                let model = try C.$readsDisabled.withValue(true) {
                    try source.readModel(scope: .local(installation: UsageReportScopeToken.token(from: "oracle")), period: period, now: F.now)
                }
                return (fingerprint, history, try UsageReportBuilder.build(model, archivedProfiles: []).json, model.detailReuseKey)
            }
        }
        let a = try snapshot()
        var replacement = O.lateFact(day: f.bigDay, event: "event-new", tokens: 100)
        replacement.counts = UsageLedgerCounts(totalTokens: 100, inputTokens: 20, outputTokens: 80)
        try O.write(f) { _ = try $0.commitRebuild(.init(deleteFacts: [UsageLedgerFactKey(before)], facts: [replacement])) }
        let b = try snapshot()
        print("RV187 whole publication: fingerprintEqual=\(a.0 == b.0) historyEqual=\(a.1 == b.1) reportEqual=\(a.2 == b.2) periodKeyEqual=\(a.3 == b.3)")
        XCTAssertNotEqual(a.1, b.1, "full history recompute control changed")
        XCTAssertNotEqual(a.2, b.2, "full report recompute control changed")
        XCTAssertNotEqual(a.3, b.3, "narrow C2 period key correctly changes")
        XCTAssertNotEqual(a.0, b.0, "the whole-publication skip key must change before it can bypass narrow period keys")
    }

    func testSupportedWideAttributionCannotStarveAllOlderDays() throws {
        let f = try F(seed: 0x187, dayCount: 12, bigDayFacts: 4)
        defer { f.remove() }
        O.raw(f, "DELETE FROM usage_money; DELETE FROM usage_fact; DELETE FROM usage_day_state; DELETE FROM ledger_metadata WHERE key LIKE 'session_attribution.%';")
        let members = (0..<80).map { "repo-\($0)" }
        try O.setProjects(f, assignments: ["wide": "wide-group"], groups: ["wide-group": members])
        try O.within(f, budget: .init(days: 0, milliseconds: 0)) {
            let s = try f.writableStore(); defer { s.close() }
            var newest = O.lateFact(day: f.bigDay, event: "wide", tokens: 100, profile: "wide")
            newest.parentSessionID = "wide-session"; newest.childSessionID = "wide-session"
            _ = try s.apply(facts: [newest, O.lateFact(day: f.days[0], event: "older", tokens: 200, profile: "plain")])
            let value = String(data: try JSONSerialization.data(withJSONObject: ["installationID": F.local, "profileID": "wide", "sessionID": "wide-session", "repositories": members]), encoding: .utf8)!
            try s.withStatement("INSERT INTO ledger_metadata(key,value) VALUES ('session_attribution.independent-review',?)") {
                try s.bind($0, 1, value); try s.stepToCompletion($0)
            }
        }
        var work: [Int] = []
        // #206: the production budget on the step clock (each build step
        // costs 2 ms of the 10 ms slice on every machine). On the wall clock
        // a slow host (one wide step: 5-14 ms of SQLite work on the Linux machine) took
        // the designed fallback for this day, so the assertion measured the
        // host. The real-time bound is `PollingBenchmarks rollup-budget`.
        try F.onStepClock {
            for _ in 0..<30 {
                work.append(try O.within(f, budget: .standard) {
                    let s = try f.writableStore(); defer { s.close() }
                    return try s.maintainRollups(now: F.now)
                })
            }
        }
        let pending = try O.scalar(f, "SELECT count(*) FROM usage_day_state WHERE built_rev IS NOT rev")
        let olderPending = try O.scalar(f, "SELECT count(*) FROM usage_day_state WHERE day_key='\(f.days[0])' AND built_rev IS NOT rev")
        print("RV187 wide-attribution: attempts=30 finalWork=\(work.last!) pendingDays=\(pending) olderPending=\(olderPending)")
        XCTAssertEqual(pending, 0, "valid 80-repository attribution must not permanently stall the rollup queue")
        XCTAssertEqual(olderPending, 0, "even unrelated older days must eventually build")
        let shape = O.Shape(filter: UsageLedgerFilter(grain: .day, periodFrom: f.days[0], periodTo: f.bigDay, measurementSources: F.sources), grouping: [.day, .project], limit: 500)
        try O.assertShapesEqualOracle(f, shapes: [shape], context: "oversized stage stays exact live")
        // Same facts and attribution, smaller supported group: causal control.
        try O.setProjects(f, assignments: ["wide": "wide-group"], groups: ["wide-group": Array(members.prefix(8))])
        try O.buildAll(f)
        XCTAssertEqual(try O.scalar(f, "SELECT count(*) FROM usage_day_state WHERE built_rev IS NOT rev"), 0)
    }
}
