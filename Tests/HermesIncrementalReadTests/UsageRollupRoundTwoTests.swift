import Foundation
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore

final class UsageRollupRoundTwoTests: XCTestCase {
    typealias F = UsageLiftFoldFixture
    typealias O = UsageRollupOracleTests
    typealias C = UsageLedgerRollupControl

    private func wide(_ count: Int = 81) throws -> F {
        let f = try F(seed: 0xC2_0301, dayCount: 12, bigDayFacts: 4)
        O.raw(f, "DELETE FROM usage_money; DELETE FROM usage_fact; DELETE FROM usage_day_state; DELETE FROM ledger_metadata WHERE key LIKE 'session_attribution.%';")
        let members = (0..<count).map { "repo-\($0)" }
        try O.setProjects(f, assignments: ["wide": "wide-group"], groups: ["wide-group": members])
        try O.within(f, budget: .init(days: 0, milliseconds: 0)) {
            let store = try f.writableStore(); defer { store.close() }
            var fact = O.lateFact(day: f.bigDay, event: "wide", tokens: 1001, profile: "wide")
            fact.parentSessionID = "wide-session"; fact.childSessionID = "wide-session"
            _ = try store.apply(facts: [fact, O.lateFact(day: f.days[0], event: "older", tokens: 200, profile: "plain")])
            let json = String(decoding: try JSONSerialization.data(withJSONObject: ["installationID": F.local, "profileID": "wide", "sessionID": "wide-session", "repositories": members]), as: UTF8.self)
            try store.withStatement("INSERT INTO ledger_metadata(key,value) VALUES ('session_attribution.round-two',?)") {
                try store.bind($0, 1, json); try store.stepToCompletion($0)
            }
        }
        return f
    }

    private func state(_ f: F) throws -> String? {
        let store = try f.readOnlyStore(); defer { store.close() }
        return try store.withStatement("SELECT value FROM rollup_state WHERE key=?") {
            try store.bind($0, 1, "build.\(f.bigDay)")
            return try store.stepRow($0) ? store.columnText($0, 0) : nil
        }
    }

    @discardableResult private func step(_ f: F) throws -> Int {
        try O.within(f, budget: .init(days: 1, milliseconds: 100_000, chunkFacts: 1)) {
            let store = try f.writableStore(); defer { store.close() }
            return try store.maintainRollups(now: F.now)
        }
    }

    private func assertExact(_ f: F) throws {
        var base = UsageLedgerFilter(grain: .day, periodFrom: f.days[0], periodTo: f.bigDay, measurementSources: F.sources)
        let plain = O.Shape(filter: base, grouping: [.day, .project], limit: 1000)
        base.projectMemberBreakdown = true
        let allocation = O.Shape(filter: base, grouping: [.day, .project, .parentSession], limit: 1000)
        try O.assertShapesEqualOracle(f, shapes: [plain, allocation], context: "paged allocation, partial and complete")
    }

    func testProductionBudgetWideTransactionsStayBelow50msAndDrain() throws {
        let f = try wide(); defer { f.remove() }
        var maximum = 0.0
        // #206: on the step clock of `UsageLiftFoldFixture.onStepClock` (2 ms
        // per build step), held here to time each transaction on it, so
        // "within 50 ms" and "drains" hold for
        // the budget logic on every machine. The real-time < 50 ms check of
        // the same wide day (discovery, folds and COMMIT on the wall clock)
        // is `PollingBenchmarks rollup-budget`.
        let clock = UsageRollupReviewTests.StepClock()
        for _ in 0..<30 {
            try C.$clock.withValue({ clock.now }) {
                try C.$buildFault.withValue({ _ in clock.advance(milliseconds: 2) }) {
                    try O.within(f, budget: .standard) {
                        let store = try f.writableStore(); defer { store.close() }
                        let start = clock.now
                        let work = try store.maintainRollups(now: F.now)
                        let ms = Double(clock.now - start) / 1_000_000
                        maximum = max(maximum, ms)
                        XCTAssertLessThan(ms, 50, "wide allocations include discovery, folds and COMMIT")
                        XCTAssertLessThanOrEqual(work, 8)
                    }
                }
            }
        }
        let pending = try O.scalar(f, "SELECT count(*) FROM usage_day_state WHERE built_rev IS NOT rev")
        XCTAssertEqual(pending, 0)
        print("C2 round two wide 81 repositories: maintenance maximum ms=\(maximum), pending=\(pending)")
    }

    func testAllocationPagesReopenRollbackAndNeverSealPartialDay() throws {
        let f = try wide(); defer { f.remove() }
        for _ in 0..<30 {
            _ = try step(f)
            if try state(f)?.split(separator: "|").count == 7 { break }
        }
        let page = try XCTUnwrap(state(f))
        XCTAssertEqual(page.split(separator: "|").count, 7)
        XCTAssertEqual(try O.scalar(f, "SELECT count(*) FROM usage_day_state WHERE day_key='\(f.bigDay)' AND built_rev IS NOT rev"), 1)
        try assertExact(f)
        enum Injected: Error { case rollback }
        try C.$buildFault.withValue({ _ in throw Injected.rollback }) { _ = try step(f) }
        XCTAssertEqual(try state(f), page, "failed folds cannot advance the page cursor")
        for _ in 0..<100 { if try step(f) == 0 { break } }
        XCTAssertEqual(try O.scalar(f, "SELECT count(*) FROM usage_day_state WHERE built_rev IS NOT rev"), 0)
        try assertExact(f)
    }

    func testNonAllocatingFanoutAlsoPagesWithoutDoubleCounting() throws {
        let f = try wide(1); defer { f.remove() }
        O.raw(f, "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<80) INSERT INTO ledger_metadata(key,value) SELECT 'session_attribution.duplicate-' || x,value FROM n CROSS JOIN ledger_metadata WHERE key='session_attribution.round-two'")
        var sawPrimaryPage = false
        for _ in 0..<100 {
            let work = try step(f)
            if let parts = try state(f)?.split(separator: "|"), parts.count == 7, parts[5] == "0" { sawPrimaryPage = true }
            if work == 0 { break }
        }
        XCTAssertTrue(sawPrimaryPage, "the non-allocating relation can exceed the same cap")
        XCTAssertEqual(try O.scalar(f, "SELECT count(*) FROM usage_day_state WHERE built_rev IS NOT rev"), 0)
        try assertExact(f)
    }

    func testSettingsAndFactWritesRestartAllocationPages() throws {
        let f = try wide(); defer { f.remove() }
        for _ in 0..<30 { _ = try step(f); if try state(f)?.split(separator: "|").count == 7 { break } }
        XCTAssertEqual(try state(f)?.split(separator: "|").count, 7)
        try O.setProjects(f, assignments: ["wide": "wide-group"], groups: ["wide-group": (0..<17).map { "repo-\($0)" }])
        O.raw(f, "UPDATE usage_fact SET input_tokens=7, output_tokens=994 WHERE profile_id='wide'")
        for _ in 0..<100 { if try step(f) == 0 { break } }
        XCTAssertEqual(try O.scalar(f, "SELECT count(*) FROM usage_day_state WHERE built_rev IS NOT rev"), 0)
        try assertExact(f)
        // A clean day gets a scoped settings unit; its >64-row allocation
        // must escalate to this same resumable day builder.
        try O.setProjects(f, assignments: ["wide": "wide-group"], groups: ["wide-group": (0..<81).map { "repo-\($0)" }])
        for _ in 0..<100 { if try step(f) == 0 { break } }
        XCTAssertEqual(try O.scalar(f, "SELECT count(*) FROM usage_day_state WHERE built_rev IS NOT rev"), 0)
        try assertExact(f)
    }

    func testUnboundedReadIsIsolatedAndInputsReenableIt() throws {
        let f = try wide(80); defer { f.remove() }
        O.raw(f, "INSERT OR REPLACE INTO rollup_state(key,value) VALUES ('chunk','1')")
        let clock = UsageRollupReviewTests.StepClock()
        let newest = f.bigDay
        enum Injected: Error { case deadline }
        for _ in 0..<20 {
            try C.$clock.withValue({ clock.now }) {
                try C.$buildFault.withValue({ day in
                    if day == newest { clock.advance(milliseconds: 51); throw Injected.deadline }
                }) {
                    _ = try O.within(f) {
                        let store = try f.writableStore(); defer { store.close() }
                        return try store.maintainRollups(now: F.now)
                    }
                }
            }
        }
        XCTAssertEqual(try O.scalar(f, "SELECT count(*) FROM rollup_state WHERE key='fallback.\(f.bigDay)'"), 1)
        XCTAssertEqual(try O.scalar(f, "SELECT count(*) FROM usage_day_state WHERE day_key='\(f.days[0])' AND built_rev IS NOT rev"), 0)
        XCTAssertEqual(try O.scalar(f, "SELECT count(*) FROM usage_day_state WHERE day_key='\(f.bigDay)' AND built_rev IS NOT rev"), 1, "fallback is raw, never a partial seal")
        try assertExact(f)
        O.raw(f, "UPDATE usage_fact SET input_tokens=9 WHERE profile_id='wide'")
        for _ in 0..<100 { if try step(f) == 0 { break } }
        XCTAssertEqual(try O.scalar(f, "SELECT count(*) FROM usage_day_state WHERE built_rev IS NOT rev"), 0)
        try assertExact(f)
    }

    func testLateSliceExhaustionDoesNotQuarantineBoundedDay() throws {
        let f = try wide(8); defer { f.remove() }
        O.raw(f, "INSERT OR REPLACE INTO rollup_state(key,value) VALUES ('chunk','1')")
        let clock = UsageRollupReviewTests.StepClock()
        let newest = f.bigDay
        enum Injected: Error { case deadline }
        for _ in 0..<20 {
            try C.$clock.withValue({ clock.now }) {
                try C.$phaseTiming.withValue({ phase, _ in if phase == "discovery" { clock.advance(milliseconds: 4) } }) {
                    try C.$buildFault.withValue({ day in
                        if day == newest { clock.advance(milliseconds: 51); throw Injected.deadline }
                    }) {
                        _ = try O.within(f) {
                            let store = try f.writableStore(); defer { store.close() }
                            return try store.maintainRollups(now: F.now)
                        }
                    }
                }
            }
        }
        XCTAssertEqual(try O.scalar(f, "SELECT count(*) FROM rollup_state WHERE key LIKE 'fallback.%'"), 0)
        for _ in 0..<100 { if try step(f) == 0 { break } }
        XCTAssertEqual(try O.scalar(f, "SELECT count(*) FROM usage_day_state WHERE built_rev IS NOT rev"), 0)
        try assertExact(f)
    }

    func testWholeInputKeyTracksRawEqualAggregateEditsAndUnchangedControl() throws {
        let f = try wide(8); defer { f.remove() }
        func key() throws -> String {
            try O.within(f) {
                let store = try f.readOnlyStore(); defer { store.close() }
                return try UsageHistoryDocument.inputFingerprint(store: store, measurementSources: F.sources, localMachineID: nil, now: F.now, defaults: f.defaults.defaults)
            }
        }
        var previous = try key()
        XCTAssertEqual(try key(), previous)
        for sql in [
            "UPDATE usage_fact SET input_tokens=5,output_tokens=996 WHERE profile_id='wide'",
            "UPDATE usage_fact SET source_at_ms=source_at_ms+1 WHERE profile_id='wide'",
            "UPDATE usage_fact SET api_call_count=1.0000000000000002 WHERE profile_id='wide'",
            "UPDATE usage_fact SET api_call_count=1.0000000000000004 WHERE profile_id='wide'",
            "INSERT OR REPLACE INTO usage_money(fact_id,kind,amount_micro_usd) SELECT fact_id,'actualAPI',17 FROM usage_fact",
            "UPDATE usage_money SET amount_micro_usd=CASE WHEN fact_id=(SELECT min(fact_id) FROM usage_fact) THEN 16 ELSE 18 END",
            "INSERT INTO usage_hour_key(key_id,installation_id,measurement_source,harness,provider,model,billing_class) VALUES (99999,'test','test','hermes','test','test','meteredAPI')",
            "INSERT INTO usage_hour(hour,key_id,total_tokens,input_tokens,output_tokens) VALUES (99999,99999,100,80,20)",
            "UPDATE usage_hour SET input_tokens=20,output_tokens=80 WHERE key_id=99999",
            "UPDATE usage_hour_key SET model='changed' WHERE key_id=99999"
        ] {
            O.raw(f, sql)
            let next = try key()
            XCTAssertNotEqual(next, previous, "actual column content, not counts/sums")
            XCTAssertEqual(try key(), next, "unchanged control")
            previous = next
        }
    }
}
