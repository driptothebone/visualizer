import Foundation
import SQLite3
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #177 C1, invariant I1 with rollups = none: the lift/fold engine answers
/// exactly what the engine it replaced answers, on the same ledger, for every
/// query shape the reports, the history and the read-only API issue, with and
/// without a TEMP lift. Plus I2 (unknown stays unknown) and the TEMP lift's
/// own rules (read-only main database, one lift per read, cleanup).
/// Every failure names its seed and query shape.
final class UsageLiftFoldOracleTests: XCTestCase {
    typealias Fixture = UsageLiftFoldFixture

    /// `LIFT_FOLD_ORACLE_SEEDS=<n>` adds n more seeds to every oracle test
    /// (the whole-read tests then run on all of them, not just the first).
    private static let extraSeeds = Int(ProcessInfo.processInfo.environment["LIFT_FOLD_ORACLE_SEEDS"] ?? "") ?? 0
    private static let seeds: [UInt64] = [0x177C1, 0xC0FFEE, 0x5EED_0003] + (0..<max(0, extraSeeds)).map { UInt64(0x5EED_1000 + $0) }
    private static var wholeReadSeeds: [UInt64] { extraSeeds > 0 ? seeds : [seeds[0]] }

    // MARK: - Random query shapes

    private struct Shape: CustomStringConvertible {
        var filter: UsageLedgerFilter
        var grouping: [UsageLedgerGrouping]
        var limit: Int
        var description: String { "filter=\(filter) grouping=\(grouping.map(\.rawValue)) limit=\(limit)" }
    }

    private static func randomShape(_ random: inout Fixture.Random, _ fixture: Fixture) -> Shape {
        let days = fixture.days
        func dayWindow() -> (String, String) {
            // Sometimes reaching past either end of the data.
            var from = random.pick(days), to = random.pick(days)
            if from > to { swap(&from, &to) }
            if random.chance(10) { from = AccountingCalendar.dayKey(days[0], shiftedByDays: -random.int(1...90))! }
            if random.chance(10) { to = AccountingCalendar.dayKey(days[days.count - 1], shiftedByDays: random.int(1...20))! }
            return (from, to)
        }
        var sources = Fixture.sources
        if random.chance(20) { sources = Array(sources.shuffledDeterministically(&random).prefix(random.int(1...4))) }
        var filter: UsageLedgerFilter
        var grains: [UsageLedgerGrouping] = []
        switch random.int(0...3) {
        case 0, 1:
            let window = dayWindow()
            filter = UsageLedgerFilter(grain: .day, periodFrom: window.0, periodTo: window.1, measurementSources: sources)
            grains = [.day, .hour]
        case 2:
            let allWeeks = fixture.weeks + days.map { AccountingCalendar.weekKey(for: AccountingCalendar.date(fromDayKey: $0)!) }
            var from = random.pick(allWeeks), to = random.pick(allWeeks)
            if from > to { swap(&from, &to) }
            filter = UsageLedgerFilter(grain: .week, periodFrom: from, periodTo: to, measurementSources: sources)
            grains = [.week]
        default:
            let base = UsageLedgerFilter(measurementSources: sources)
            if random.chance(50) {
                let month = String(random.pick(days).prefix(7))
                let start = AccountingCalendar.dayKeys(ofMonthKey: month)!
                filter = UsageLedgerWeekComposition.filter(weeks: UsageLedgerWeekComposition.weeks(forMonthKey: month), base: base)
                    ?? UsageLedgerFilter(grain: .day, periodFrom: start.first, periodTo: start.last, measurementSources: sources)
                filter.periodFrom = start.first; filter.periodTo = start.last
            } else {
                let first = random.pick(fixture.weeks + [AccountingCalendar.weekKey(for: AccountingCalendar.date(fromDayKey: days[0])!)])
                let spans = UsageLedgerWeekComposition.weeks(from: first, to: AccountingCalendar.weekKey(first, shiftedByWeeks: random.int(0...9))!)!
                filter = UsageLedgerWeekComposition.filter(weeks: spans, base: base)!
            }
            grains = [.week]
        }
        if random.chance(15) { filter.installationID = random.pick([Fixture.local, Fixture.peer]) }
        if random.chance(15) { filter.harness = random.pick([Fixture.profileTool, Fixture.transcriptTool, Fixture.rolloutTool, Fixture.messageTool]) }
        if random.chance(12) { filter.profileID = random.pick(Fixture.profiles + ["repo-r"]) }
        if random.chance(25) { filter.projectID = random.pick(["repo-r", "repo-s", "Repo-R", "group-g", "group-h", "repo-t", "mixed-case", "no-project:"]) }
        switch random.int(0...3) {
        case 0: filter.projectAssignments = [:]; filter.projectGroups = [:]
        case 1: break
        default: filter.projectAssignments = Fixture.assignments; filter.projectGroups = Fixture.groups
        }
        if random.chance(15) { filter.projectMemberBreakdown = true }
        if random.chance(10) { filter.projectMixedOnly = true }
        if random.chance(8) { filter.parentSessionID = "s-\(random.int(0...40))" }
        if random.chance(8) { filter.childSessionID = random.chance(50) ? "s-\(random.int(0...40))" : "s-\(random.int(0...40))-c\(random.int(0...3))" }
        if random.chance(10) { filter.provider = random.pick(["xai", "openai-codex", "openai", "anthropic", "self-hosted", "hermes", "unknown"]) }
        if random.chance(10) { filter.model = random.pick(["Fixture local", "Peer local", "grok-4.3", "unknown", "default", "unspecified", "gpt-5.4"]) }
        if random.chance(20) { filter.billingClass = random.pick(BillingClass.allCases) }
        if random.chance(8) { filter.quality = random.pick([MeasurementQuality.exactSourceRecorded, .estimated, .lowerBound, .reconstructed]) }
        var dimensions: [UsageLedgerGrouping] = [.machine, .installation, .harness, .profile, .project, .parentSession,
                                                 .childSession, .provider, .model, .billingClass, .quality] + grains
        dimensions = dimensions.shuffledDeterministically(&random)
        let grouping = Array(dimensions.prefix(random.int(0...4)))
        return Shape(filter: filter, grouping: grouping, limit: random.pick([1, 2, 5, 50, 5_000]))
    }

    private static func fullWindow(_ fixture: Fixture) -> UsageLedgerLift.Window {
        UsageLedgerLift.Window(dayFrom: fixture.days[0], dayTo: fixture.days[fixture.days.count - 1],
                               weekFrom: fixture.weeks.min()!, weekTo: AccountingCalendar.weekKey(for: Fixture.now))!
    }

    /// I1: every random shape, inline lift and TEMP lift, equals the old engine.
    func testRandomQueryShapesEqualThePreLiftEngine() throws {
        for seed in Self.seeds {
            let fixture = try Fixture(seed: seed)
            defer { fixture.remove() }
            let store = try fixture.readOnlyStore()
            defer { store.close() }
            var random = Fixture.Random(state: seed ^ 0xA11)
            let shapes = (0..<120).map { _ in Self.randomShape(&random, fixture) }
            let old = onLegacyEngine { shapes.map { shape in OracleOutcome { try store.query(shape.filter, grouping: shape.grouping, limit: shape.limit) } } }
            let inline = shapes.map { shape in OracleOutcome { try store.query(shape.filter, grouping: shape.grouping, limit: shape.limit) } }
            var lifted: [OracleOutcome<UsageLedgerQueryResult>] = []
            let before = SettledWork.shared.snapshot()
            try store.withLiftedWindow(Self.fullWindow(fixture)) {
                lifted = shapes.map { shape in OracleOutcome { try store.query(shape.filter, grouping: shape.grouping, limit: shape.limit) } }
            }
            let work = SettledWork.shared.since(before)
            XCTAssertEqual(work[.usageLifts], 1, "seed \(seed)")
            // Only the windows reaching past the data lift inline.
            // (#177 C2: a project option without a project axis is refused
            // before any statement, so it lifts nothing.)
            let outside = shapes.filter { shape in
                let refused = (shape.filter.projectMemberBreakdown || shape.filter.projectMixedOnly)
                    && !(shape.grouping.contains(.project) || shape.filter.projectID != nil)
                return !refused && !Self.fullWindow(fixture).covers(shape.filter, grain: shape.filter.grain)
            }.count
            // #177 C2: plus the statements the rollups cannot serve (an hour
            // grouping with sessions or allocation, explicit project maps
            // their clean rows were not built with), each counted.
            XCTAssertEqual(work[.inlineLifts] ?? 0, outside + (work[.rollupLiveFallbacks] ?? 0), "seed \(seed): only uncovered windows lift inline")
            var nonEmpty = 0, failures = 0
            for index in shapes.indices {
                XCTAssertEqual(inline[index], old[index], "seed \(seed) shape \(index): \(shapes[index])")
                XCTAssertEqual(lifted[index], old[index], "seed \(seed) TEMP shape \(index): \(shapes[index])")
                if case .value(let result) = old[index], !result.aggregates.isEmpty { nonEmpty += 1 }
                if case .failure = old[index] { failures += 1 }
            }
            // Controls: the shapes really read facts, and most are legal.
            XCTAssertGreaterThan(nonEmpty, 30, "seed \(seed)")
            XCTAssertLessThan(failures, 30, "seed \(seed)")
        }
    }

    /// I1a-style fixed project/session axes, both engines.
    func testProjectAllocationAndSessionAxesEqualThePreLiftEngine() throws {
        let fixture = try Fixture(seed: 0xA1A)
        defer { fixture.remove() }
        let store = try fixture.readOnlyStore()
        defer { store.close() }
        var shapes: [Shape] = []
        for project in ["group-g", "group-h", "repo-r", "repo-s", "Repo-R", "no-project:"] {
            for breakdown in [false, true] {
                for mixed in [false, true] {
                    for grouping in [[UsageLedgerGrouping.project], [.project, .parentSession], [.childSession, .project], [.profile, .project, .harness]] {
                        var filter = UsageLedgerFilter(grain: .day, periodFrom: fixture.days[0], periodTo: fixture.days.last!,
                                                       measurementSources: Fixture.sources, projectID: project)
                        filter.projectAssignments = Fixture.assignments; filter.projectGroups = Fixture.groups
                        filter.projectMemberBreakdown = breakdown; filter.projectMixedOnly = mixed
                        shapes.append(Shape(filter: filter, grouping: grouping, limit: 5_000))
                        var session = filter; session.parentSessionID = "s-3"
                        shapes.append(Shape(filter: session, grouping: grouping, limit: 5_000))
                    }
                }
            }
        }
        let old = onLegacyEngine { shapes.map { shape in OracleOutcome { try store.query(shape.filter, grouping: shape.grouping, limit: shape.limit) } } }
        var lifted: [OracleOutcome<UsageLedgerQueryResult>] = []
        try store.withLiftedWindow(Self.fullWindow(fixture)) {
            lifted = shapes.map { shape in OracleOutcome { try store.query(shape.filter, grouping: shape.grouping, limit: shape.limit) } }
        }
        let inline = shapes.map { shape in OracleOutcome { try store.query(shape.filter, grouping: shape.grouping, limit: shape.limit) } }
        var allocated = 0
        for index in shapes.indices {
            XCTAssertEqual(lifted[index], old[index], "TEMP \(shapes[index])")
            XCTAssertEqual(inline[index], old[index], "inline \(shapes[index])")
            if case .value(let result) = old[index], result.aggregates.contains(where: { $0.factCount > 0 }), shapes[index].filter.projectMemberBreakdown { allocated += 1 }
        }
        XCTAssertGreaterThan(allocated, 10, "control: allocation shapes read facts")
    }

    /// The history's per-group money and the weekly headline's own
    /// statements, on both engines.
    func testHistoryPricesAndWeeklyTotalsEqualThePreLiftEngine() throws {
        for seed in Self.wholeReadSeeds {
            let fixture = try Fixture(seed: seed)
            defer { fixture.remove() }
            let store = try fixture.readOnlyStore()
            defer { store.close() }
            var random = Fixture.Random(state: seed ^ 0xB0B)
            typealias Prices = [String: UsageHistoryCollector.GroupPrices]
            var calls: [() throws -> Prices] = []
            for _ in 0..<60 {
                let shape = Self.randomShape(&random, fixture)
                guard shape.filter.uncoveredWeeks.isEmpty, !shape.grouping.isEmpty,
                      !shape.grouping.contains(.week) || shape.filter.grain == .week else { continue }
                var project: UsageLedgerFilter?
                if shape.filter.projectID != nil { project = shape.filter }
                calls.append {
                    try UsageHistoryCollector.apiPriceByGroup(store: store, grain: shape.filter.grain, from: shape.filter.periodFrom!,
                        to: shape.filter.periodTo!, sources: shape.filter.measurementSources, harness: shape.filter.harness,
                        billing: shape.filter.billingClass, profileID: shape.filter.profileID, projectFilter: project,
                        installationID: shape.filter.installationID, grouping: shape.grouping)
                }
            }
            let old = onLegacyEngine { calls.map { call in OracleOutcome { try call() } } }
            let new = calls.map { call in OracleOutcome { try call() } }
            var lifted: [OracleOutcome<Prices>] = []
            try store.withLiftedWindow(Self.fullWindow(fixture)) { lifted = calls.map { call in OracleOutcome { try call() } } }
            XCTAssertGreaterThan(calls.count, 20)
            for index in calls.indices {
                XCTAssertEqual(new[index], old[index], "seed \(seed) prices \(index)")
                XCTAssertEqual(lifted[index], old[index], "seed \(seed) TEMP prices \(index)")
            }
            let weeks = Set(fixture.days.map { AccountingCalendar.weekKey(for: AccountingCalendar.date(fromDayKey: $0)!) }).union(fixture.weeks).sorted()
            for week in weeks {
                for complete in [false, true] {
                    func read() -> OracleOutcome<[SessionProvider: LedgerWeeklyTotals.Value]> {
                        OracleOutcome { complete ? try LedgerWeeklyTotals.readComplete(store: store, weekKey: week) : try LedgerWeeklyTotals.read(store: store, weekKey: week) }
                    }
                    XCTAssertEqual(read(), onLegacyEngine { read() }, "seed \(seed) week \(week) complete \(complete)")
                }
            }
        }
    }

    // MARK: - Whole reads: report read models and the history document

    /// I1 on the two reads C1 lifts once: the six startup report periods
    /// (model, rendered JSON and digest) and the history document bytes.
    func testReportBatchAndHistoryDocumentEqualThePreLiftEngine() throws {
        for seed in Self.wholeReadSeeds {
            let fixture = try Fixture(seed: seed)
            defer { fixture.remove() }
            for rows in [500, 3] {
                let source = fixture.reportSource(maximumRows: rows)
                for period in UsageReportsPresentation.startupPeriods(now: Fixture.now) {
                    let old = try onLegacyEngine { try source.readModel(scope: .local(installation: UsageReportScopeToken.token(from: "oracle")), period: period, now: Fixture.now) }
                    let before = SettledWork.shared.snapshot()
                    let new = try source.readModel(scope: .local(installation: UsageReportScopeToken.token(from: "oracle")), period: period, now: Fixture.now)
                    let work = SettledWork.shared.since(before)
                    XCTAssertEqual(new, old, "seed \(seed) rows \(rows) period \(period.key)")
                    let oldReport = try UsageReportBuilder.build(old, archivedProfiles: [])
                    let newReport = try UsageReportBuilder.build(new, archivedProfiles: [])
                    XCTAssertEqual(newReport.digest, oldReport.digest, "seed \(seed) rows \(rows) period \(period.key): report digest")
                    XCTAssertEqual(newReport.json, oldReport.json, "seed \(seed) rows \(rows) period \(period.key)")
                    XCTAssertEqual(work[.usageLifts], 1, "one lift per read model (\(period.key))")
                    XCTAssertEqual(work[.inlineLifts] ?? 0, 0, "every statement of the read model folds the TEMP lift (\(period.key))")
                    XCTAssertGreaterThan(old.overall.factCount + old.unknownBucket.factCount, 0, "control: \(period.key) has facts")
                }
            }
            for archived in [Set<String>(), ["beta"]] {
                func build(_ store: UsageLedgerStore) throws -> Data {
                    try UsageHistoryDocument.build(store: store, measurementSources: Fixture.sources, localMachineID: Fixture.localMachine,
                        machineNames: [Fixture.peerMachine: "Peer"], now: Fixture.now, projectAssignments: Fixture.assignments,
                        projectGroups: Fixture.groups, archivedProfiles: archived).json
                }
                let store = try fixture.readOnlyStore()
                defer { store.close() }
                let old = try onLegacyEngine { try build(store) }
                let before = SettledWork.shared.snapshot()
                let new = try build(store)
                let work = SettledWork.shared.since(before)
                XCTAssertEqual(new, old, "seed \(seed) archived \(archived): history document bytes")
                XCTAssertEqual(work[.usageLifts], 1)
                XCTAssertEqual(work[.inlineLifts] ?? 0, 0, "every history statement folds the TEMP lift")
                XCTAssertGreaterThan(old.count, 10_000, "control: a real document")
                // Inside a transaction the caller holds (the publisher's).
                try store.withStatement("BEGIN DEFERRED") { try store.stepToCompletion($0) }
                XCTAssertEqual(try build(store), old, "seed \(seed): inside the caller's snapshot")
                XCTAssertEqual(try Self.tempTables(store), 0, "the lift is dropped while the caller's transaction stays open")
                try store.withStatement("ROLLBACK") { try store.stepToCompletion($0) }
                // A writable store in autocommit lifts per statement.
                let writable = try fixture.writableStore()
                defer { writable.close() }
                XCTAssertEqual(try build(writable), old, "seed \(seed): writable store")
            }
        }
    }

    // MARK: - I2: unknown stays unknown

    func testUnknownCountersMoneyAndBillingStayUnknownThroughTheFold() throws {
        let fixture = try Fixture(seed: 0x12, dayCount: 60, factsPerDay: 0...0, bigDayFacts: 0)
        defer { fixture.remove() }
        let day = fixture.days[40]
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 3_600_000
        func fact(_ event: String, provider: String, model: String, billing: BillingClass, counts: UsageLedgerCounts,
                  money: [UsageLedgerMoneyAmount] = [], harness: UsageHarness = Fixture.profileTool,
                  source: String = HermesLedgerMeasurementSource.sessionModelUsage) -> UsageLedgerFact {
            UsageLedgerFact(installationID: Fixture.local, measurementSource: source, sourceEventID: event, sourceRevision: 0,
                            harness: harness, profileID: "alpha", childSessionID: "i2", provider: provider, model: model,
                            billingClass: billing, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                            counts: counts, money: money, sourceAtMs: at, observedAtMs: at)
        }
        do {
            let store = try fixture.writableStore()
            defer { store.close() }
            _ = try store.apply(facts: [
                // Only an active time: every token counter stays NULL.
                fact("null-tokens", provider: "xai", model: "grok-4.3", billing: .meteredAPI, counts: .init(activeMilliseconds: 5)),
                // Unpriced: no verified rate.
                fact("unpriced", provider: "openrouter", model: "mystery-model", billing: .meteredAPI,
                     counts: .init(totalTokens: 100, inputTokens: 60, outputTokens: 40)),
                // Unknown billing route.
                fact("unknown-route", provider: "unknown", model: "mystery-model", billing: .unknown, counts: .init(totalTokens: 7)),
                // Money of unknown meaning only.
                fact("source-unknown", provider: "zai", model: "glm-4.6", billing: .subscriptionIncluded, counts: .init(totalTokens: 9),
                     money: [UsageLedgerMoneyAmount(kind: .sourceReportedUnknown, amount: try MicroUSD(1_234))],
                     harness: Fixture.messageTool, source: OpenCodeLedgerMeasurementSource.messageUsage),
            ])
        }
        let store = try fixture.readOnlyStore()
        defer { store.close() }
        func query(_ filter: UsageLedgerFilter, _ grouping: [UsageLedgerGrouping]) throws -> UsageLedgerQueryResult {
            let new = try store.query(filter, grouping: grouping, limit: 50)
            let old = try onLegacyEngine { try store.query(filter, grouping: grouping, limit: 50) }
            XCTAssertEqual(new, old, "\(grouping)")
            var lifted: UsageLedgerQueryResult?
            try store.withLiftedWindow(Self.fullWindow(fixture)) { lifted = try store.query(filter, grouping: grouping, limit: 50) }
            XCTAssertEqual(lifted, old, "TEMP \(grouping)")
            return new
        }
        let base = UsageLedgerFilter(grain: .day, periodFrom: day, periodTo: day, measurementSources: Fixture.sources)
        var nullOnly = base; nullOnly.billingClass = .meteredAPI; nullOnly.model = "grok-4.3"
        let nulls = try XCTUnwrap(query(nullOnly, []).aggregates.first)
        XCTAssertNil(nulls.counters.totalTokens, "NULL counters fold to NULL, not 0")
        XCTAssertNil(nulls.counters.inputTokens)
        XCTAssertEqual(nulls.counterCoverage["total_tokens"], 0)
        XCTAssertEqual(nulls.counters.activeMilliseconds, 5)
        XCTAssertEqual(nulls.pricingGaps, ["tokensMissing": 1], "a fact without tokens stays a pricing gap")
        let byClass = Dictionary(uniqueKeysWithValues: try query(base, [.billingClass]).aggregates.map { ($0.groupKey[0] ?? "", $0) })
        let unknown = try XCTUnwrap(byClass["unknown"])
        XCTAssertEqual(unknown.factCount, 1, "the unknown bucket stays its own row")
        XCTAssertEqual(unknown.money, .zero, "an unknown route gets no money")
        XCTAssertEqual(unknown.pricingGaps, ["routeMissing": 1])
        let metered = try XCTUnwrap(byClass["meteredAPI"])
        XCTAssertEqual(metered.pricingGaps["rateMissing"], 1, "the unpriced fact stays counted as a gap")
        let included = try XCTUnwrap(byClass["subscriptionIncluded"])
        XCTAssertEqual(included.money.sourceReportedUnknown.value, 1_234)
        XCTAssertEqual(included.money.subscriptionAPIEquivalent.value + included.money.actualAPI.value + included.money.estimatedAPI.value, 0,
                       "source-reported money of unknown meaning never enters an API kind")
        XCTAssertEqual(included.money.factCounts, [.sourceReportedUnknown: 1])
        let prices = try UsageHistoryCollector.apiPriceByGroup(store: store, grain: .day, from: day, to: day, sources: Fixture.sources,
                                                               harness: nil, billing: nil, grouping: [.billingClass])
        XCTAssertEqual(prices[UsageHistoryCollector.priceKey(["subscriptionIncluded"])]?.apiPrice, 0, "nor the API price")
        XCTAssertEqual(prices[UsageHistoryCollector.priceKey(["unknown"])]?.apiPrice, 0)
        XCTAssertEqual(prices, try onLegacyEngine { try UsageHistoryCollector.apiPriceByGroup(store: store, grain: .day, from: day, to: day,
                                                    sources: Fixture.sources, harness: nil, billing: nil, grouping: [.billingClass]) })
    }

    // MARK: - The TEMP lift itself

    func testTemporaryLiftLeavesTheLedgerReadOnlyAndCleansUp() throws {
        let fixture = try Fixture(seed: 0x7E, dayCount: 60, factsPerDay: 2...4, bigDayFacts: 30)
        defer { fixture.remove() }
        let files = try Self.folderStamp(fixture.root)
        let store = try fixture.readOnlyStore()
        defer { store.close() }
        let window = UsageLedgerLift.Window(dayFrom: fixture.days[10], dayTo: fixture.days[40])!
        let expected = try Self.count(store, "SELECT count(*) FROM usage_fact WHERE (period_grain = 'day' AND day_key BETWEEN '\(window.dayFrom)' AND '\(window.dayTo)') OR (period_grain = 'week' AND week_key BETWEEN '\(window.weekFrom)' AND '\(window.weekTo)')")
        XCTAssertGreaterThan(expected, 50)
        let before = SettledWork.shared.snapshot()
        try store.withLiftedWindow(window) {
            XCTAssertEqual(try Self.count(store, "SELECT count(*) FROM temp.vis_usage_lift"), expected)
            XCTAssertEqual(try Self.count(store, "PRAGMA query_only"), 1, "the lock is back on while the lift is read")
            XCTAssertThrowsError(try store.withStatement("INSERT INTO ledger_metadata(key, value) VALUES ('x', 'y')") { try store.stepToCompletion($0) },
                                 "the main database refuses writes during the lift")
            XCTAssertEqual(sqlite3_db_readonly(try store.requireOpen(), "main"), 1)
            // Nested scopes reuse the outer lift.
            try store.withLiftedWindow(window) {}
            let inside = UsageLedgerFilter(grain: .day, periodFrom: fixture.days[12], periodTo: fixture.days[30], measurementSources: Fixture.sources)
            _ = try store.query(inside, grouping: [.model], limit: 50)
            let outside = UsageLedgerFilter(grain: .day, periodFrom: fixture.days[5], periodTo: fixture.days[30], measurementSources: Fixture.sources)
            _ = try store.query(outside, grouping: [.model], limit: 50)
        }
        let work = SettledWork.shared.since(before)
        XCTAssertEqual(work[.usageLifts], 1)
        XCTAssertEqual(work[.liftedFacts], expected)
        XCTAssertEqual(work[.inlineLifts], 1, "only the query reaching outside the window lifts inline")
        XCTAssertEqual(try Self.tempTables(store), 0, "the lift is gone after the read")
        XCTAssertEqual(sqlite3_get_autocommit(try store.requireOpen()), 1, "the read snapshot is closed")
        XCTAssertEqual(try Self.count(store, "PRAGMA query_only"), 1)
        XCTAssertEqual(try Self.count(store, "PRAGMA temp_store"), 2, "TEMP stays in memory")
        XCTAssertThrowsError(try store.withStatement("INSERT INTO ledger_metadata(key, value) VALUES ('x', 'y')") { try store.stepToCompletion($0) })
        store.close()
        XCTAssertEqual(try Self.folderStamp(fixture.root), files, "the read wrote nothing next to the ledger")
        // The oracle switch never lifts.
        let legacy = try fixture.readOnlyStore()
        defer { legacy.close() }
        let legacyBefore = SettledWork.shared.snapshot()
        try onLegacyEngine { try legacy.withLiftedWindow(window) {} }
        XCTAssertNil(SettledWork.shared.since(legacyBefore)[.usageLifts])
    }

    /// One definition: every lifted column is an existing fragment with its
    /// inner fragments replaced by earlier stages, so no stage after the
    /// first reads the ledger again or recomputes a lookup.
    func testLiftStagesReplaceEveryInnerFragment() {
        for column in UsageLedgerLift.derivedColumns {
            XCTAssertFalse(column.sql.contains("SELECT"), "\(column.name) re-reads the ledger: \(column.sql)")
            XCTAssertFalse(column.sql.contains("vis_self_hosted_key") || column.sql.contains("vis_self_hosted_peer_key"), column.name)
            XCTAssertFalse(column.sql.contains("EXISTS"), column.name)
        }
        let byName = Dictionary(uniqueKeysWithValues: UsageLedgerLift.derivedColumns.map { ($0.name, $0.sql) })
        XCTAssertTrue(byName["lift_model"]!.contains("f.lift_peer") && byName["lift_model"]!.contains("f.lift_host"))
        XCTAssertTrue(byName["lift_api_price"]!.contains("f.lift_money_actualAPI") && byName["lift_api_price"]!.contains("f.lift_equivalent"))
        XCTAssertTrue(byName["lift_no_price_tokens"]!.contains("f.lift_gap"))
        XCTAssertFalse(byName["lift_gap"]!.contains("vis_pricing_amount"), "the estimate is computed once, in stage 3")
        XCTAssertEqual(byName["lift_gap"]!.components(separatedBy: "vis_pricing_gap").count - 1, 1)
    }

    // MARK: - Helpers

    private static func count(_ store: UsageLedgerStore, _ sql: String) throws -> Int {
        try store.withStatement(sql) { statement in
            _ = try store.stepRow(statement)
            return Int(store.columnInt64(statement, 0) ?? -1)
        }
    }

    private static func tempTables(_ store: UsageLedgerStore) throws -> Int {
        try count(store, "SELECT count(*) FROM temp.sqlite_master WHERE name LIKE 'vis_usage_lift%'")
    }

    /// Names, sizes and modification times of every file in the folder.
    private static func folderStamp(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted().map { name in
            let attributes = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)
            return "\(name):\(attributes[.size] ?? 0):\((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        }
    }
}
