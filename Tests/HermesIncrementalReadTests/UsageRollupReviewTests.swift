import Foundation
import SQLite3
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #177 C2, review pass 1: the five findings, each with a red-then-green
/// oracle (a fresh read or a fresh build is the truth) and a control that
/// must stay unchanged.
final class UsageRollupReviewTests: XCTestCase {
    typealias Fixture = UsageLiftFoldFixture
    typealias Control = UsageLedgerRollupControl
    typealias Oracle = UsageRollupOracleTests

    /// A clock the tests advance by hand: the work between two checks is
    /// then exactly what the test says, never a machine's speed.
    final class StepClock: @unchecked Sendable {
        private let lock = NSLock()
        private var nanos: UInt64 = 1_000_000_000
        var now: UInt64 { lock.lock(); defer { lock.unlock() }; return nanos }
        func advance(milliseconds: Double) { lock.lock(); nanos += UInt64(milliseconds * 1_000_000); lock.unlock() }
    }

    static func model(_ fixture: Fixture, _ period: UsageReportPeriod, maximumRows: Int = 50) throws -> UsageReportReadModel {
        try Oracle.within(fixture) {
            try fixture.reportSource(maximumRows: maximumRows).readModel(
                scope: .local(installation: UsageReportScopeToken.token(from: "oracle")), period: period, now: Fixture.now)
        }
    }

    /// One maintenance transaction under the step clock: every build step
    /// costs `perStep` ms. Returns the steps it advanced and the clock time it used.
    static func maintainStep(_ fixture: Fixture, _ clock: StepClock, perStep: Double = 2,
                             fault: (@Sendable (String) throws -> Void)? = nil) throws -> (steps: Int, elapsedMs: Double) {
        let start = clock.now
        let steps = try Control.$clock.withValue({ clock.now }) {
            try Control.$buildFault.withValue({ day in clock.advance(milliseconds: perStep); try fault?(day) }) {
                try Oracle.within(fixture, budget: .init(days: 8, milliseconds: 50)) {
                    let store = try fixture.writableStore()
                    defer { store.close() }
                    return try store.maintainRollups(now: Fixture.now)
                }
            }
        }
        return (steps, Double(clock.now - start) / 1_000_000)
    }

    /// A writer transaction whose rollup flush runs under the step clock.
    static func writeStepped(_ fixture: Fixture, _ clock: StepClock, perStep: Double = 2, _ body: (UsageLedgerStore) throws -> Void) throws {
        try Control.$clock.withValue({ clock.now }) {
            try Control.$buildFault.withValue({ _ in clock.advance(milliseconds: perStep) }) {
                try Oracle.write(fixture, body)
            }
        }
    }

    /// The fact id a half-built day's progress has reached.
    static func cursor(_ fixture: Fixture, day: String) throws -> Int64 {
        let store = try fixture.readOnlyStore()
        defer { store.close() }
        let value = try store.withStatement("SELECT value FROM rollup_state WHERE key = ?") { statement -> String? in
            try store.bind(statement, 1, "build.\(day)")
            return try store.stepRow(statement) ? store.columnText(statement, 0) : nil
        }
        return Int64(value?.split(separator: "|").last ?? "") ?? -1
    }

    static func closedDays(_ fixture: Fixture) -> [String] { Array(fixture.days.dropLast(2)) }

    // MARK: - 1. Selected-detail reuse fails closed and covers prices

    func testDetailReuseKeyFailsClosedOnUnexplainedSelfHostedPricesAndMovesWithThem() throws {
        let fixture = try Fixture(seed: 0xC2_0101, dayCount: 30, bigDayFacts: 40)
        defer { fixture.remove() }
        try Oracle.setProjects(fixture, assignments: Fixture.assignments, groups: Fixture.groups)
        try Oracle.buildAll(fixture)
        let periods = try Self.closedDays(fixture).map { try UsageReportPeriod.day($0) }
        var before: [String: UsageReportReadModel] = [:]
        for period in periods { before[period.key] = try Self.model(fixture, period) }
        // Normal unchanged-read control: the same inputs, the same non-nil key.
        for period in periods {
            let again = try Self.model(fixture, period)
            XCTAssertNotNil(again.detailReuseKey, period.key)
            XCTAssertEqual(again.detailReuseKey, before[period.key]?.detailReuseKey, "\(period.key): an unchanged read keeps its key")
        }
        // An older writer edits every imported peer price (raw SQL, no rollup code).
        Oracle.raw(fixture, "UPDATE ledger_metadata SET value = '{\"micros\":777777,\"name\":\"Peer local\",\"provenance\":\"your price\"}' WHERE key LIKE 'self_hosted_peer.%'")
        var changed: [String] = []
        for period in periods {
            let fresh = try Self.model(fixture, period)
            if fresh.sections != before[period.key]?.sections || fresh.overall != before[period.key]?.overall {
                changed.append(period.key)
                XCTAssertNil(fresh.detailReuseKey, "\(period.key): its rows changed and nobody explained why, so nothing may be reused")
            }
        }
        XCTAssertFalse(changed.isEmpty, "control: the raw price edit changes fresh rows")
        // The flush explains the write: exact keys again, and they moved.
        _ = try Oracle.maintain(fixture)
        for period in periods {
            let after = try Self.model(fixture, period)
            XCTAssertNotNil(after.detailReuseKey, "\(period.key): explained, exact again")
            if changed.contains(period.key) { XCTAssertNotEqual(after.detailReuseKey, before[period.key]?.detailReuseKey, "\(period.key): its key moved with its prices") }
        }
        // An inexact discovery never yields a key.
        let any = periods[3]
        Control.$forcesInexactKeys.withValue(true) {
            XCTAssertNil((try? Self.model(fixture, any))?.detailReuseKey)
        }
    }

    func testDetailReuseKeyIgnoresUnrelatedSettingsAndMovesWithItsOwn() throws {
        let fixture = try Fixture(seed: 0xC2_0106, dayCount: 30, bigDayFacts: 40)
        defer { fixture.remove() }
        try Oracle.setProjects(fixture, assignments: Fixture.assignments, groups: Fixture.groups)
        try Oracle.buildAll(fixture)
        let days = Self.closedDays(fixture).filter { day in
            ((try? Oracle.scalar(fixture, "SELECT count(*) FROM usage_fact WHERE day_key = '\(day)' AND harness = 'hermes' AND profile_id = 'alpha'")) ?? 0) > 0
        }
        let period = try UsageReportPeriod.day(try XCTUnwrap(days.first))
        let first = try XCTUnwrap(Self.model(fixture, period).detailReuseKey)
        // Unrelated profile, group and model edits: the same key, so nothing is evicted.
        try Oracle.setProjects(fixture, assignments: Fixture.assignments.merging(["delta": "repo-z"]) { $1 },
                               groups: Fixture.groups.merging(["group-unused": ["repo-q"]]) { $1 })
        try SelfHostedModels.save(try SelfHostedModels.Configuration(name: "Elsewhere", prices: ["1", "1", "1", "1"]),
                                  host: "elsewhere.local", detectedModel: "zzz", defaults: fixture.defaults.defaults)
        XCTAssertEqual(try Self.model(fixture, period).detailReuseKey, first, "unrelated profile/group/model edits leave the key")
        // Its own profile's assignment moves it.
        try Oracle.setProjects(fixture, assignments: Fixture.assignments.merging(["alpha": "repo-t"]) { $1 }, groups: Fixture.groups)
        XCTAssertNotEqual(try Self.model(fixture, period).detailReuseKey, first, "its own profile's assignment moves the key")
    }

    // MARK: - 2. Installation → machine mappings are in the key

    func testCompletedPeriodKeyMovesWithItsInstallationMachineMappings() throws {
        let fixture = try Fixture(seed: 0xC2_0102, dayCount: 30, bigDayFacts: 40)
        defer { fixture.remove() }
        try Oracle.buildAll(fixture)
        let day = try XCTUnwrap(Self.closedDays(fixture).first { day in
            ((try? Oracle.scalar(fixture, "SELECT count(*) FROM usage_fact WHERE day_key = '\(day)' AND installation_id = '\(Fixture.local)'")) ?? 0) > 0
        })
        let period = try UsageReportPeriod.day(day)
        func key() -> String? {
            Oracle.within(fixture) { UsageReportLedgerSource.periodFingerprint(ledgerPath: fixture.path, period: period, selfHostedDefaults: fixture.defaults.defaults) }
        }
        func machines() throws -> [String] {
            try Self.model(fixture, period).sections.first { $0.dimension == .machine }?.rows.compactMap(\.key).sorted() ?? []
        }
        let first = try XCTUnwrap(key())
        let rows = try machines()
        XCTAssertTrue(rows.contains(Fixture.localMachine), "control: the machine rows name the local machine")
        // Unrelated installations (no fact in the period) leave it.
        try Oracle.write(fixture) { try $0.registerInstallation(installationID: "unrelated-installation", machineID: "unrelated-machine", createdAtMs: 2) }
        XCTAssertEqual(key(), first, "a new installation without facts in the period leaves the key")
        Oracle.raw(fixture, "UPDATE installation SET machine_id = 'elsewhere-machine' WHERE installation_id = 'unrelated-installation'")
        XCTAssertEqual(key(), first, "remapping an unrelated installation leaves the key")
        // A raw remap of the period's own installation (only content_rev moves).
        Oracle.raw(fixture, "UPDATE installation SET machine_id = 'changed-machine' WHERE installation_id = '\(Fixture.local)'")
        XCTAssertNotEqual(try machines(), rows, "control: the fresh machine rows changed")
        XCTAssertNotEqual(try XCTUnwrap(key()), first, "the key moved with the mapping")
    }

    // MARK: - 3. A refresh returns removed session titles to their fresh labels

    /// #241: the fallback titles are read for every LISTED session (they
    /// used to be the first rows in key order, so a listed session often had
    /// none saved, which was this test's control). The refresh contract is
    /// unchanged: a refreshed read equals a fresh one.
    func testLabelRefreshResetsRemovedTitlesAndEveryListedSessionHasItsFallback() throws {
        let fixture = try Fixture(seed: 9005, dayCount: 14, bigDayFacts: 200)
        defer { fixture.remove() }
        try Oracle.buildAll(fixture)
        let period = try UsageReportPeriod.day(fixture.bigDay)
        let source = fixture.reportSource(maximumRows: 2)
        let store = try fixture.readOnlyStore()
        var raw: [String] = []
        try store.withStatement("SELECT DISTINCT child_session_id FROM usage_fact WHERE day_key = ? AND child_session_id IS NOT NULL UNION SELECT DISTINCT parent_session_id FROM usage_fact WHERE day_key = ? AND parent_session_id IS NOT NULL ORDER BY 1") { statement in
            try store.bindAll(statement, [.text(fixture.bigDay), .text(fixture.bigDay)])
            while try store.stepRow(statement) { if let id = store.columnText(statement, 0) { raw.append(id) } }
        }
        store.close()
        XCTAssertGreaterThan(raw.count, 6)
        let codex = fixture.metadataHome.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        let index = codex.appendingPathComponent("session_index.jsonl")
        func writeTitles(_ title: (Int, String) -> String) throws {
            let lines = raw.enumerated().map { "{\"id\":\"\($0.element)\",\"thread_name\":\"\(title($0.offset, $0.element))\"}" }
            try (lines.joined(separator: "\n") + "\n").write(to: index, atomically: true, encoding: .utf8)
        }
        func read() throws -> UsageReportReadModel {
            try Oracle.within(fixture) { try source.readModel(scope: .local(installation: UsageReportScopeToken.token(from: "oracle")), period: period, now: Fixture.now) }
        }
        try writeTitles { index, _ in "REVIEW_TITLE_\(index)" }
        let titled = try read()
        let displayed = Set(titled.sections.filter { $0.dimension.isIdentifierDimension }.flatMap(\.rows).compactMap(\.key))
        let omitted = displayed.filter { titled.sessionLabelFallbacks[$0] == nil }
        XCTAssertTrue(omitted.isEmpty, "every displayed session has its saved fallback under the cap")
        XCTAssertTrue(titled.sections.contains { $0.omitted != nil }, "control: the cap left sessions out")
        XCTAssertTrue(titled.sections.flatMap(\.rows).contains { $0.label.hasPrefix("REVIEW_TITLE_") }, "control: titles applied")

        // Renamed and disambiguated titles: a refresh equals a fresh read.
        try writeTitles { index, _ in index % 3 == 0 ? "Same title" : "Renamed \(index)" }
        let renamed = try read()
        XCTAssertEqual(source.refreshingSessionLabels(titled), renamed, "rename and disambiguation")
        // The titles are gone: every row is as fresh.
        try FileManager.default.removeItem(at: index)
        let fresh = try read()
        let refreshed = source.refreshingSessionLabels(titled)
        XCTAssertFalse(fresh.sections.flatMap(\.rows).contains { $0.label.hasPrefix("REVIEW_TITLE_") })
        XCTAssertEqual(refreshed.sections, fresh.sections, "removed titles reset on every displayed row")
        XCTAssertEqual(refreshed, fresh)
        XCTAssertEqual(source.refreshingSessionLabels(renamed), fresh)
    }

    // MARK: - 4. The maintenance bound holds inside the build

    func testHugeDayBuildsInBoundedStepsThatKeepProgressAndEqualTheOracle() throws {
        let fixture = try Fixture(seed: 0xC2_0103, dayCount: 12, bigDayFacts: 850)
        defer { fixture.remove() }
        let big = fixture.bigDay
        Oracle.raw(fixture, "UPDATE usage_day_state SET built_rev = NULL, built_epoch = NULL")
        var random = Fixture.Random(state: 0xC2_0103)
        let shapes = (0..<40).map { _ in Oracle.randomShape(&random, fixture) }
        let clock = StepClock()
        var transactions = 0, bigAdvanced = 0, lastCursor: Int64 = 0, checkedPartial = false
        while true {
            let counts = UsageLedgerRollups.Table.allCases.map { "SELECT count(*) n FROM \($0.rawValue) WHERE day_key='\(big)'" }.joined(separator: " UNION ALL ")
            let beforeRows = try Oracle.scalar(fixture, "SELECT sum(n) FROM (\(counts))")
            let (steps, elapsed) = try Self.maintainStep(fixture, clock)
            if steps == 0 { break }
            transactions += 1
            XCTAssertLessThanOrEqual(steps, 8, "all units, including discovery, fit the retained work-count cap")
            XCTAssertLessThanOrEqual(elapsed, 50, "the budget includes the final build step")
            let state = try Oracle.scalar(fixture, "SELECT built_rev IS rev FROM usage_day_state WHERE day_key = '\(big)'")
            let record = try Oracle.scalar(fixture, "SELECT count(*) FROM rollup_state WHERE key = 'build.\(big)'")
            if record == 1 {
                XCTAssertEqual(state, 0, "a half-built day is not clean: it is read live")
                let cursor = try Self.cursor(fixture, day: big)
                if cursor == -1 {
                    let afterRows = try Oracle.scalar(fixture, "SELECT sum(n) FROM (\(counts))")
                    XCTAssertLessThanOrEqual(afterRows, beforeRows, "cleanup never adds retained rows")
                    if afterRows < beforeRows { bigAdvanced += 1 }
                } else {
                    XCTAssertGreaterThanOrEqual(cursor, lastCursor, "other units or a deadline yield may leave this day unchanged, never rewind it")
                    if cursor > lastCursor { bigAdvanced += 1 }
                }
                lastCursor = cursor
                if !checkedPartial {
                    checkedPartial = true
                    try Oracle.assertShapesEqualOracle(fixture, shapes: shapes, context: "half-built huge day")
                    try Oracle.reportsEqualOracle(fixture, context: "half-built huge day")
                }
            }
            XCTAssertLessThan(transactions, 200, "eventual progress")
        }
        XCTAssertTrue(checkedPartial, "control: the huge day was caught half built")
        XCTAssertGreaterThanOrEqual(bigAdvanced, 3, "850 facts and any retained rows take multiple bounded cleanup/lift transactions")
        XCTAssertEqual(try Oracle.scalar(fixture, "SELECT count(*) FROM usage_day_state WHERE built_rev IS NOT rev AND day_key < '\(AccountingCalendar.dayKey(for: Fixture.now))'"), 0, "every closed day finished")
        XCTAssertEqual(try Oracle.scalar(fixture, "SELECT count(*) FROM rollup_state WHERE key LIKE 'build.%'"), 0, "no progress left behind")
        try Oracle.assertShapesEqualOracle(fixture, shapes: shapes, context: "huge day built in steps")
        try Oracle.reportsEqualOracle(fixture, context: "huge day built in steps")
    }

    func testAFaultedStepRollsBackOnlyItselfAndTheBuildResumes() throws {
        let fixture = try Fixture(seed: 0xC2_0104, dayCount: 12, bigDayFacts: 300)
        defer { fixture.remove() }
        try Oracle.buildAll(fixture)
        let big = fixture.bigDay
        Oracle.raw(fixture, "UPDATE usage_day_state SET built_rev = NULL, built_epoch = NULL WHERE day_key = '\(big)'")
        let clock = StepClock()
        // The third step of the huge day fails; the first two committed.
        final class Counter: @unchecked Sendable { var calls = 0 }
        let counter = Counter()
        let chunk = Control.Budget.standard.chunkFacts
        let first = try Self.maintainStep(fixture, clock, fault: { day in
            guard day == big else { return }
            counter.calls += 1
            if counter.calls == 3 { throw UsageLedgerError.invalidArgument("injected step fault") }
        })
        XCTAssertEqual(first.steps, 2, "two steps committed before the fault")
        XCTAssertEqual(try Oracle.scalar(fixture, "SELECT value LIKE '%|-1' FROM rollup_state WHERE key = 'build.\(big)'"), 1, "cleanup progress survived the fault")
        XCTAssertEqual(try Oracle.scalar(fixture, "SELECT count(*) FROM usage_day_cell WHERE day_key = '\(big)'"), 300 - 2 * chunk,
                       "only two deletion slices committed; the faulted third slice rolled back")
        XCTAssertEqual(try Oracle.scalar(fixture, "SELECT built_rev IS rev FROM usage_day_state WHERE day_key = '\(big)'"), 0)
        var random = Fixture.Random(state: 0xC2_0104)
        let shapes = (0..<40).map { _ in Oracle.randomShape(&random, fixture) }
        try Oracle.assertShapesEqualOracle(fixture, shapes: shapes, context: "after a faulted step")
        var rounds = 0
        while try Self.maintainStep(fixture, clock).steps > 0 { rounds += 1; XCTAssertLessThan(rounds, 50) }
        XCTAssertEqual(try Oracle.scalar(fixture, "SELECT built_rev IS rev FROM usage_day_state WHERE day_key = '\(big)'"), 1, "the next transactions finish it")
        try Oracle.assertShapesEqualOracle(fixture, shapes: shapes, context: "resumed")
    }

    func testAWriteDuringAHalfBuiltDayRestartsItAndSettingsRebuildsStayBoundedAndExact() throws {
        let fixture = try Fixture(seed: 0xC2_0105, dayCount: 30, bigDayFacts: 200)
        defer { fixture.remove() }
        try Oracle.setProjects(fixture, assignments: Fixture.assignments, groups: Fixture.groups)
        try Oracle.buildAll(fixture)
        let big = fixture.bigDay
        var random = Fixture.Random(state: 0xC2_0105)
        let shapes = (0..<40).map { _ in Oracle.randomShape(&random, fixture) }
        let clock = StepClock()
        // A late write dirties the huge day; its own transaction's bounded
        // flush (small fake-clock slices inside a 50 ms allowance) leaves it half built...
        try Self.writeStepped(fixture, clock) { _ = try $0.apply(facts: [Oracle.lateFact(day: big, event: "restart-1", tokens: 10)]) }
        XCTAssertEqual(try Oracle.scalar(fixture, "SELECT count(*) FROM rollup_state WHERE key = 'build.\(big)'"), 1, "control: half built")
        let halfCursor = try Self.cursor(fixture, day: big)
        try Oracle.assertShapesEqualOracle(fixture, shapes: shapes, context: "half-built day after a write")
        // ...then another write moves the day under it: the build starts over, exactly.
        try Self.writeStepped(fixture, clock) { _ = try $0.apply(facts: [Oracle.lateFact(day: big, event: "restart-2", tokens: 20)]) }
        XCTAssertEqual(try Self.cursor(fixture, day: big), halfCursor, "a new revision restarts the same bounded cleanup phase")
        try Oracle.assertShapesEqualOracle(fixture, shapes: shapes, context: "write under a half-built day")
        var rounds = 0
        while try Self.maintainStep(fixture, clock).steps > 0 { rounds += 1; XCTAssertLessThan(rounds, 100) }
        XCTAssertEqual(try Oracle.scalar(fixture, "SELECT built_rev IS rev FROM usage_day_state WHERE day_key = '\(big)'"), 1)
        try Oracle.assertShapesEqualOracle(fixture, shapes: shapes, context: "restarted build")

        // A settings change makes every alpha day stale: discovery returns
        // only what one transaction may build, newest first.
        try Oracle.setProjects(fixture, assignments: Fixture.assignments.merging(["alpha": "repo-t"]) { $1 }, groups: Fixture.groups)
        try Oracle.within(fixture, budget: .init(days: 3, milliseconds: 50)) {
            let store = try fixture.writableStore()
            defer { store.close() }
            let units = try store.pendingRollupUnits(today: AccountingCalendar.dayKey(for: Fixture.now), limit: 3)
            XCTAssertGreaterThan(units.count, 0)
            XCTAssertLessThanOrEqual(units.count, 3, "a discovery page need not fill the entire day budget")
            XCTAssertEqual(units.map(\.day), units.map(\.day).sorted(by: >), "newest first")
        }
        try Oracle.assertShapesEqualOracle(fixture, shapes: shapes, context: "stale before any rebuild")
        rounds = 0
        while try Self.maintainStep(fixture, clock).steps > 0 { rounds += 1; XCTAssertLessThan(rounds, 300) }
        try Oracle.assertShapesEqualOracle(fixture, shapes: shapes, context: "scoped rebuilds done")
        XCTAssertEqual(try Oracle.scalar(fixture, "SELECT count(*) FROM rollup_state WHERE key LIKE 'build.%'"), 0)
        try Oracle.reportsEqualOracle(fixture, context: "scoped rebuilds done")
    }
}
