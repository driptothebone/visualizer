import Foundation
import SQLite3
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #177 C2: persistent day rollups. Every read on rollups must equal the
/// pre-C1 engine (`onLegacyEngine`) field by field, through writes of every
/// kind, settings-only edits, a bounded resumable first build and injected
/// faults; and the work and keys must stay scoped to what changed.
final class UsageRollupOracleTests: XCTestCase {
    typealias Fixture = UsageLiftFoldFixture
    typealias Control = UsageLedgerRollupControl

    // MARK: - Harness

    /// Runs `body` with the fixture's settings suite, its clock and `budget`.
    static func within<T>(_ fixture: Fixture, budget: Control.Budget = .standard, _ body: () throws -> T) rethrows -> T {
        try Control.$settings.withValue(Control.Settings(fixture.defaults.defaults)) {
            try Control.$now.withValue(Fixture.now) {
                try Control.$budget.withValue(budget) { try body() }
            }
        }
    }

    static func setProjects(_ fixture: Fixture, assignments: [String: String], groups: [String: [String]]) throws {
        fixture.defaults.defaults.set(UsageProjectAssignments.text(assignments), forKey: UsageProjectAssignments.defaultsKey)
        fixture.defaults.defaults.set(try JSONEncoder().encode(groups), forKey: UsageProjectPreferences.groupsKey)
    }

    /// Builds every pending closed day.
    static func buildAll(_ fixture: Fixture) throws {
        try within(fixture, budget: .init(days: 10_000, milliseconds: 1e9)) {
            let store = try fixture.writableStore()
            defer { store.close() }
            _ = try store.maintainRollups(now: Fixture.now)
        }
    }

    struct Shape: CustomStringConvertible {
        var filter: UsageLedgerFilter
        var grouping: [UsageLedgerGrouping]
        var limit: Int
        var description: String { "filter=\(filter) grouping=\(grouping.map(\.rawValue)) limit=\(limit)" }
    }

    /// Random query shapes over the fixture: every grouping the engine has
    /// (hour included), day, week and composed windows, project and session
    /// filters, allocation, mixed-only, explicit maps.
    static func randomShape(_ random: inout Fixture.Random, _ fixture: Fixture) -> Shape {
        let days = fixture.days
        var sources = Fixture.sources
        if random.chance(20) { sources = Array(sources.shuffledDeterministically(&random).prefix(random.int(1...4))) }
        var filter: UsageLedgerFilter
        var grains: [UsageLedgerGrouping] = []
        switch random.int(0...4) {
        case 0, 1, 2:
            var from = random.pick(days), to = random.pick(days)
            if from > to { swap(&from, &to) }
            if random.chance(8) { from = AccountingCalendar.dayKey(days[0], shiftedByDays: -random.int(1...30))! }
            filter = UsageLedgerFilter(grain: .day, periodFrom: from, periodTo: to, measurementSources: sources)
            grains = [.day, .hour]
        case 3:
            let all = fixture.weeks + days.map { AccountingCalendar.weekKey(for: AccountingCalendar.date(fromDayKey: $0)!) }
            var from = random.pick(all), to = random.pick(all)
            if from > to { swap(&from, &to) }
            filter = UsageLedgerFilter(grain: .week, periodFrom: from, periodTo: to, measurementSources: sources)
            grains = [.week]
        default:
            let base = UsageLedgerFilter(measurementSources: sources)
            let month = String(random.pick(days).prefix(7))
            filter = UsageLedgerWeekComposition.filter(weeks: UsageLedgerWeekComposition.weeks(forMonthKey: month), base: base)!
            let monthDays = AccountingCalendar.dayKeys(ofMonthKey: month)!
            filter.periodFrom = monthDays.first; filter.periodTo = monthDays.last
            grains = [.week]
        }
        if random.chance(12) { filter.installationID = random.pick([Fixture.local, Fixture.peer]) }
        if random.chance(12) { filter.harness = random.pick([Fixture.profileTool, Fixture.transcriptTool, Fixture.rolloutTool, Fixture.messageTool]) }
        if random.chance(10) { filter.profileID = random.pick(Fixture.profiles + ["repo-r"]) }
        if random.chance(25) { filter.projectID = random.pick(["repo-r", "repo-s", "Repo-R", "group-g", "group-h", "repo-t", "no-project:"]) }
        if random.chance(20) { filter.projectAssignments = Fixture.assignments; filter.projectGroups = Fixture.groups }
        if random.chance(5) { filter.projectAssignments = [:]; filter.projectGroups = [:] }
        if random.chance(15) { filter.projectMemberBreakdown = true }
        if random.chance(10) { filter.projectMixedOnly = true }
        if random.chance(8) { filter.parentSessionID = "s-\(random.int(0...40))" }
        if random.chance(8) { filter.childSessionID = "s-\(random.int(0...40))" + (random.chance(50) ? "" : "-c\(random.int(0...3))") }
        if random.chance(8) { filter.provider = random.pick(["xai", "openai-codex", "anthropic", "self-hosted", "unknown"]) }
        if random.chance(8) { filter.model = random.pick(["Fixture local", "Peer local", "grok-4.3", "unknown", "default", "unspecified"]) }
        if random.chance(15) { filter.billingClass = random.pick(BillingClass.allCases) }
        if random.chance(6) { filter.quality = random.pick([MeasurementQuality.exactSourceRecorded, .estimated, .lowerBound]) }
        var dimensions: [UsageLedgerGrouping] = [.machine, .installation, .harness, .profile, .project, .parentSession,
                                                 .childSession, .provider, .model, .billingClass, .quality] + grains
        dimensions = dimensions.shuffledDeterministically(&random)
        return Shape(filter: filter, grouping: Array(dimensions.prefix(random.int(0...4))), limit: random.pick([1, 3, 50, 5_000]))
    }

    /// Describes the first difference between two results.
    static func difference(_ new: OracleOutcome<UsageLedgerQueryResult>, _ old: OracleOutcome<UsageLedgerQueryResult>) -> String? {
        guard new != old else { return nil }
        switch (new, old) {
        case (.value(let a), .value(let b)):
            if a.truncated != b.truncated { return "truncated \(a.truncated) vs \(b.truncated)" }
            if a.aggregates.count != b.aggregates.count {
                return "rows \(a.aggregates.count) vs \(b.aggregates.count): new keys \(a.aggregates.map(\.groupKey).prefix(8)) old keys \(b.aggregates.map(\.groupKey).prefix(8))"
            }
            for (x, y) in zip(a.aggregates, b.aggregates) where x != y {
                return "row \(y.groupKey):\n new \(x)\n old \(y)"
            }
            return "equal rows, different result"
        case (.failure(let message), _): return "new failed: \(message)"
        case (_, .failure(let message)): return "old failed: \(message)"
        }
    }

    /// Every shape on rollups (TEMP read and lone queries) equals the pre-C1 engine.
    static func assertShapesEqualOracle(_ fixture: Fixture, shapes: [Shape], context: String,
                                        file: StaticString = #filePath, line: UInt = #line) throws {
        try within(fixture) {
            let store = try fixture.readOnlyStore()
            defer { store.close() }
            let old = onLegacyEngine { shapes.map { shape in OracleOutcome { try store.query(shape.filter, grouping: shape.grouping, limit: shape.limit) } } }
            let lone = shapes.map { shape in OracleOutcome { try store.query(shape.filter, grouping: shape.grouping, limit: shape.limit) } }
            var read: [OracleOutcome<UsageLedgerQueryResult>] = []
            let window = UsageLedgerLift.Window(dayFrom: AccountingCalendar.dayKey(fixture.days[0], shiftedByDays: -40)!, dayTo: fixture.days.last!,
                                                weekFrom: fixture.weeks.min()!, weekTo: AccountingCalendar.weekKey(for: Fixture.now))!
            try store.withLiftedWindow(window) {
                read = shapes.map { shape in OracleOutcome { try store.query(shape.filter, grouping: shape.grouping, limit: shape.limit) } }
            }
            for index in shapes.indices {
                if let difference = difference(lone[index], old[index]) {
                    XCTFail("\(context) lone shape \(index): \(shapes[index])\n\(difference)", file: file, line: line); return
                }
                if let difference = difference(read[index], old[index]) {
                    XCTFail("\(context) read shape \(index): \(shapes[index])\n\(difference)", file: file, line: line); return
                }
            }
        }
    }

    static func count(_ store: UsageLedgerStore, _ sql: String) throws -> Int {
        try store.withStatement(sql) { statement in
            _ = try store.stepRow(statement)
            return Int(store.columnInt64(statement, 0) ?? -1)
        }
    }

    // MARK: - I1: fold equals full recompute

    func testRandomShapesOnBuiltRollupsEqualThePreLiftEngine() throws {
        let fixture = try Fixture(seed: 0xC2_0001)
        defer { fixture.remove() }
        try Self.setProjects(fixture, assignments: Fixture.assignments, groups: Fixture.groups)
        try Self.buildAll(fixture)
        let store = try fixture.readOnlyStore()
        let built = try Self.count(store, "SELECT count(*) FROM usage_day_state WHERE built_rev = rev")
        store.close()
        XCTAssertGreaterThan(built, 60, "control: the closed days are built")
        var random = Fixture.Random(state: 0xC2)
        let shapes = (0..<200).map { _ in Self.randomShape(&random, fixture) }
        let fallbacksBefore = UsageLedgerRollupFallbacks.shared.snapshot()
        try Self.assertShapesEqualOracle(fixture, shapes: shapes, context: "built")
        // The shapes no rollup table serves (the PR lists them): an hour
        // grouping with sessions or allocation, explicit project maps.
        let reasons = Set(UsageLedgerRollupFallbacks.shared.snapshot().filter { $0.value != fallbacksBefore[$0.key] }.keys.map { String($0.prefix { $0 != " " }) })
        XCTAssertTrue(reasons.isSubset(of: ["outsideWindow", "hourWithSessionOrAllocation", "projectSettingsOverride"]), "\(reasons)")
        for (shape, count) in UsageLedgerRollupFallbacks.shared.snapshot().sorted(by: { $0.key < $1.key }) where count != fallbacksBefore[shape] {
            print("rollupLiveFallback \(count - (fallbacksBefore[shape] ?? 0))x \(shape)")
        }
    }

    /// #30, #49: Usage reports' per-fact API price and spend, summed per billing
    /// class from built rollups (and from a TEMP lift), equal the pre-lift
    /// engine's per-fact sums.
    func testReportPricePartsOnBuiltRollupsEqualThePreLiftEngine() throws {
        let fixture = try Fixture(seed: 0xC2_0030)
        defer { fixture.remove() }
        try Self.setProjects(fixture, assignments: Fixture.assignments, groups: Fixture.groups)
        try Self.buildAll(fixture)
        var random = Fixture.Random(state: 0x30)
        // The filters a per-fact price read takes (as the history prices'
        // oracle): no week composition, no member breakdown.
        let shapes = (0..<120).map { _ -> Shape in
            var shape = Self.randomShape(&random, fixture)
            shape.filter.projectMemberBreakdown = false; shape.filter.projectMixedOnly = false
            return shape
        }.filter { $0.filter.uncoveredWeeks.isEmpty }
        XCTAssertGreaterThan(shapes.count, 60)
        let measures: [UsageLedgerMeasure] = [
            .reportRecorded, .reportEstimated, .reportReported, .payPerUse, .payPerUseEstimated,
        ]
        try Self.within(fixture) {
            let store = try fixture.readOnlyStore()
            defer { store.close() }
            func read(_ shape: Shape) -> OracleOutcome<[String?: [Int64]]> {
                OracleOutcome { try store.measureSums(shape.filter, grouping: .billingClass, measures: measures) }
            }
            let old = onLegacyEngine { shapes.map(read) }
            let new = shapes.map(read)
            var answered = 0, sawMoney = false, sawMixedSpend = false
            for index in shapes.indices {
                XCTAssertEqual(new[index], old[index], "shape \(index): \(shapes[index])")
                guard case .value(let sums) = new[index] else { continue }
                answered += 1
                if sums.values.contains(where: { $0.prefix(3).contains { $0 > 0 } }) { sawMoney = true }
                if let metered = sums[BillingClass.meteredAPI.rawValue], metered[3] > metered[4], metered[4] > 0 {
                    sawMixedSpend = true
                }
            }
            XCTAssertGreaterThan(answered, shapes.count / 2, "control: most shapes are answered, not refused")
            XCTAssertTrue(sawMoney, "control: the fixture's shapes carry money")
            XCTAssertTrue(sawMixedSpend, "control: the rollups include both recorded and estimated spend")
        }
    }

    func testBreakdownRowsPickOnePricePerFactBeforeAndAfterRollup() throws {
        let fixture = try Fixture(seed: 0xC2_0079, factsPerDay: 0...0, bigDayFacts: 0)
        defer { fixture.remove() }
        let day = fixture.bigDay
        let period = try UsageReportPeriod.day(day)
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 3_600_000
        func fact(_ event: String, _ profile: String, _ model: String, _ money: [MoneyKind: Int64],
                  billing: BillingClass = .meteredAPI) throws -> UsageLedgerFact {
            let amounts = try money.map { UsageLedgerMoneyAmount(kind: $0.key, amount: try MicroUSD($0.value)) }
            return UsageLedgerFact(
                installationID: Fixture.local, measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
                sourceEventID: event, sourceRevision: 0, harness: Fixture.profileTool, profileID: profile,
                childSessionID: event, provider: "gemini", model: model, billingClass: billing,
                quality: .exactSourceRecorded, periodGrain: .day, dayKey: day, counts: .init(totalTokens: 100),
                money: amounts, sourceAtMs: at, observedAtMs: at)
        }
        let carbon = "gemini-4-carbon", neon = "gemini-4-neon"
        try Self.within(fixture, budget: .init(days: 0, milliseconds: 0)) {
            let store = try fixture.writableStore()
            defer { store.close() }
            _ = try store.apply(facts: [
                fact("list", "alpha", carbon, [.subscriptionAPIEquivalent: 60_000]),
                fact("estimate", "alpha", carbon, [.estimatedAPI: 25_000]),
                fact("gap", "alpha", carbon, [:]),
                fact("plan", "alpha", carbon, [.subscriptionAPIEquivalent: 15_000], billing: .subscriptionIncluded),
                fact("unknown", "alpha", carbon, [.estimatedAPI: 90_000], billing: .unknown),
                fact("charge", "beta", neon, [.actualAPI: 72_000, .estimatedAPI: 500_000]),
                fact("free", "beta", neon, [.actualAPI: 0, .estimatedAPI: 30_000]),
                fact("reported", "beta", neon, [.sourceReportedUnknown: 3_000]),
                fact("missing", "gamma", "unpriced", [:]),
            ])
        }

        func read(_ scope: UsageBillingScope) throws -> UsageReportReadModel {
            let source = fixture.reportSource(maximumRows: 50, scope: scope)
            let local = UsageReportScope.local(installation: UsageReportScopeToken.token(from: "row-price"))
            return try Self.within(fixture) {
                let old = try onLegacyEngine { try source.readModel(scope: local, period: period, now: Fixture.now) }
                let new = try source.readModel(scope: local, period: period, now: Fixture.now)
                XCTAssertEqual(new, old)
                return new
            }
        }
        let live = try UsageBillingScope.allCases.map(read)
        try Self.buildAll(fixture)
        for (scope, before) in zip(UsageBillingScope.allCases, live) {
            let model = try read(scope)
            XCTAssertEqual(model.sections, before.sections)
            XCTAssertEqual(model.unknownBucket.totalTokens, 100)
            let snapshot = UsageReportPresentationSnapshot(model: model, details: nil, previousSummary: nil,
                sessionLabels: [:], machineLabels: [:], localMachineID: Fixture.localMachine)
            for dimension in [UsageReportDimension.model, .profile] {
                let table = try XCTUnwrap(snapshot.allTables.first { $0.dimension == dimension })
                let keys = dimension == .model ? [carbon, neon, "unpriced"] : ["alpha", "beta", "gamma"]
                XCTAssertEqual(table.rows.compactMap(\.key), scope == .subscription ? [keys[0]] : keys)
                let mixed = try XCTUnwrap(table.rows.first { $0.key == keys[0] })
                if scope == .subscription {
                    XCTAssertEqual(mixed.apiPrice, .init(recordedMicroUSD: 15_000))
                    continue
                }
                let recorded: Int64 = scope == .api ? 60_000 : 75_000
                XCTAssertEqual(mixed.apiPrice, .init(recordedMicroUSD: recorded, estimatedMicroUSD: 25_000, unpricedTokens: 100))
                let display = UsageReportsPresentation.displayUSD(try MicroUSD(mixed.apiPrice.microUSD))
                XCTAssertEqual(display, scope == .api ? "$0.09" : "$0.10")
                XCTAssertEqual(mixed.totals.totalTokens, scope == .api ? 300 : 400, "keep unpriced tokens")
                XCTAssertEqual(mixed.barFraction, 1)
                let charged = try XCTUnwrap(table.rows.first { $0.key == keys[1] })
                XCTAssertEqual(charged.apiPrice, .init(recordedMicroUSD: 72_000, reportedMicroUSD: 3_000))
                XCTAssertEqual(charged.totals.amount(.estimatedAPI).value, 530_000, "keep the source amounts separate")
                XCTAssertEqual(charged.barFraction, 75_000 / Double(recorded + 25_000), accuracy: 0.000001)
                let missing = try XCTUnwrap(table.rows.first { $0.key == keys[2] })
                XCTAssertEqual(missing.totals.totalTokens, 100)
                XCTAssertFalse(missing.apiPrice.isPresent)
            }
        }
    }

    /// The same model, profile and session cross providers and classes.
    /// The final read deliberately caps the provider rows.
    func testMixedMonthReconcilesRawTokensWithReportsAndAnalytics() throws {
        let fixture = try Fixture(seed: 0x207, factsPerDay: 0...0, bigDayFacts: 0)
        defer { fixture.remove() }
        let month = try UsageReportPeriod.month("2026-10")
        let day = "2026-10-20"
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
        let hermes = HermesLedgerMeasurementSource.sessionModelUsage
        let codex = CLILedgerLane.codexCLI.measurementSource
        let claude = CLILedgerLane.claudeCode.measurementSource
        let sol = "gpt-6.2-sol", opus = "claude-opus-5-5[1m]"
        let opusNext = "claude-opus-5-6"
        // Each vector is input, cache hit, cache write, output, in disjoint tokens.
        let counters: [[Int64]] = [
            [80_000, 7_800_000, 16_000, 20_000], [30_000, 450_000, 0, 3_000],
            [2_000, 180_000, 8_000, 1_400], [1_000, 40_000, 3_000, 1_000],
            [20_000, 15_000, 1_000, 1_200], [5_000, 2_000, 0, 500],
            [1_000, 12_000, 0, 1_000], [500, 7_000, 100, 500],
        ]
        // Independent published rates, USD / million. Row 2 proves one long
        // request. Row 1 has unknown request lengths and cache-write lifetime.
        let rates: [[Double]] = [
            [2, 0.10, 2.50, 10], [4, 0.20, 5, 15],
            [4, 0.20, 5, 20], [4, 0.20, 5, 20],
            [1, 0.05, 1.25, 5], [2, 0.10, 2.50, 10],
            [0, 0, 0, 0], [4, 0.20, 5, 20],
        ]
        let charges = zip(counters, rates).map { tokens, rate in
            Int64(zip(tokens, rate).reduce(0.0) { $0 + Double($1.0) * $1.1 }.rounded())
        }
        let providers = ["openai-codex", "openai", "anthropic", "anthropic", "openai", "openai", "openai-codex", "anthropic"]
        let models = [sol, sol, opus, opus, "gpt-6.1-terra", sol, "unverified-model", opusNext]
        let billing: [BillingClass] = [.subscriptionIncluded, .subscriptionIncluded, .subscriptionIncluded,
                                       .subscriptionIncluded, .meteredAPI, .meteredAPI, .subscriptionIncluded, .subscriptionIncluded]
        let tools = [Fixture.profileTool, Fixture.rolloutTool, Fixture.profileTool, Fixture.transcriptTool,
                     Fixture.profileTool, Fixture.profileTool, Fixture.profileTool, Fixture.transcriptTool]
        let sources = [hermes, codex, hermes, claude, hermes, hermes, hermes, claude]
        let unpriced = counters[6].reduce(0, +)
        let stored = try [5: UsageLedgerMoneyAmount(kind: .actualAPI, amount: MicroUSD(charges[5])),
                          7: UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: MicroUSD(36_125))]
        let oldSnapshot = PricingProvenance.makeSnapshot(rows: PricingProvenance.current.rows.filter { $0.entryID != "claude.opus-5-6" })
        let facts = counters.indices.map { index in
            let tokens = counters[index]
            return UsageLedgerFact(
                installationID: Fixture.local, measurementSource: sources[index],
                sourceEventID: "mixed-\(index)", sourceRevision: 0, harness: tools[index],
                profileID: tools[index] == Fixture.profileTool ? "fixture-profile" : nil,
                childSessionID: "mixed-\(index)", provider: providers[index], model: models[index], billingClass: billing[index],
                quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                counts: .init(totalTokens: tokens.reduce(0, +), inputTokens: tokens[0],
                              cacheReadTokens: tokens[1], cacheWriteTokens: tokens[2], outputTokens: tokens[3],
                              apiCallCount: index == 1 ? 1 : nil),
                money: stored[index].map { [$0] } ?? [], pricingSnapshotID: index == 7 ? oldSnapshot.snapshotID : nil,
                sourceAtMs: at, observedAtMs: at)
        }
        try Self.within(fixture, budget: .init(days: 0, milliseconds: 0)) {
            let store = try fixture.writableStore()
            defer { store.close() }
            try store.recordPricingSnapshot(oldSnapshot)
            _ = try store.apply(facts: facts)
        }
        func checkMonth() throws {
            try Self.within(fixture) {
                let expected = charges.reduce(0, +)
                let report = try fixture.reportSource(maximumRows: 100).readModel(
                    scope: .local(installation: UsageReportScopeToken.token(from: "mixed-month")), period: month, now: Fixture.now)
                let details = try UsageReportDetailSource(ledgerPath: fixture.path, measurementSources: Fixture.sources).read(
                    period: month, scope: .both, includeBreakdowns: true, projectAssignments: [:], projectGroups: [:])
                let summary = UsageReportDashboard.summary(model: report, details: details)
                XCTAssertEqual(Int64(summary.totalTokens), counters.flatMap { $0 }.reduce(0, +))
                XCTAssertEqual(summary.apiPrice.microUSD, expected)
                XCTAssertTrue(summary.apiPrice.includesEstimate)
                XCTAssertEqual(summary.apiPrice.unpricedTokens, unpriced)
                XCTAssertEqual(summary.payPerUse, .init(microUSD: charges[4] + charges[5], isEstimate: true))
                XCTAssertEqual(UsageReportDashboard.summary(details: details, scope: .both).apiPrice, summary.apiPrice)
                let document = UsageReportBuilder.totalsDocument(report.overall)
                XCTAssertEqual(document.apiPriceMicroUSD, expected)
                XCTAssertEqual(document.apiUnpricedTokens, unpriced)
                let split = UsageReportDashboard.billingSplit(classTotals: details.classTotals, scope: .both)
                for segment in split {
                    let indices = billing.indices.filter { billing[$0] == segment.billingClass }
                    XCTAssertEqual(segment.apiPrice.microUSD, indices.reduce(0) { $0 + charges[$1] })
                }
                for section in report.sections {
                    let prices = section.rows.map { UsageReportDashboard.apiPrice($0.totals) }
                    let expectedSection = section.dimension == .profile
                        ? charges.indices.filter { tools[$0] == Fixture.profileTool }.reduce(0) { $0 + charges[$1] }
                        : expected
                    XCTAssertEqual(prices.reduce(0) { $0 + $1.microUSD }, expectedSection, section.dimension.rawValue)
                    XCTAssertEqual(prices.reduce(0) { $0 + $1.unpricedTokens }, unpriced, section.dimension.rawValue)
                }
                let sessions = try XCTUnwrap(report.sections.first { $0.dimension == .childSession })
                for (index, charge) in charges.enumerated() {
                    let key = UsageReportPseudonym.make("mixed-\(index)")
                    let row = try XCTUnwrap(sessions.rows.first { $0.key == key })
                    XCTAssertEqual(UsageReportDashboard.apiPrice(row.totals).microUSD, charge)
                }
                let store = try fixture.readOnlyStore()
                defer { store.close() }
                let history = try UsageHistoryDocument.build(store: store, measurementSources: Fixture.sources,
                    localMachineID: Fixture.localMachine, now: Fixture.now)
                let analytics = try DesktopUsageAnalytics(data: history.json)
                for dimension in [DesktopUsageAnalytics.Dimension.model, .provider, .tool, .billing, .machine] {
                    let view = analytics.present(.init(range: .lastMonth, grain: .month, metric: .total, dimension: dimension),
                                                 now: Fixture.now)
                    XCTAssertEqual(view.rangeTotal, Double(expected) / 1_000_000, accuracy: 0.000001)
                    XCTAssertEqual(view.stacks.reduce(0) { $0 + $1.unpricedTokens }, unpriced)
                    XCTAssertTrue(view.headlineDetail.contains("unpriced"))
                }
            }
        }
        try checkMonth()
        try Self.buildAll(fixture)
        try checkMonth()
    }

    func testMixedReportPriceSourcesBeforeAndAfterRollup() throws {
        let fixture = try Fixture(seed: 0xC2_0063, factsPerDay: 0...0, bigDayFacts: 0)
        defer { fixture.remove() }
        let day = fixture.bigDay
        let period = try UsageReportPeriod.day(day)
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 3_600_000
        func fact(_ event: String, _ provider: String, _ kind: MoneyKind, _ amount: Int64,
                  billing: BillingClass = .meteredAPI, snapshot: Bool = false) throws -> UsageLedgerFact {
            UsageLedgerFact(installationID: Fixture.local, measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
                            sourceEventID: event, sourceRevision: 0, harness: Fixture.profileTool, profileID: "alpha",
                            childSessionID: "price-session", provider: provider, model: "gemini-4-carbon",
                            billingClass: billing, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                            counts: .init(totalTokens: 100), money: [.init(kind: kind, amount: try MicroUSD(amount))],
                            pricingSnapshotID: snapshot ? PricingProvenance.current.snapshotID : nil,
                            sourceAtMs: at, observedAtMs: at)
        }
        try Self.within(fixture, budget: .init(days: 0, milliseconds: 0)) {
            let store = try fixture.writableStore()
            defer { store.close() }
            _ = try store.apply(facts: [
                fact("reported", "gemini", .estimatedAPI, 20_000),
                fact("alias", "custom", .subscriptionAPIEquivalent, 40_000, snapshot: true),
                fact("redirected", "gemini", .estimatedAPI, 5_000, snapshot: true),
                fact("other", "openrouter", .estimatedAPI, 500_000, snapshot: true),
                fact("custom-tool", "custom", .estimatedAPI, 1_000),
                fact(UsageLedgerMachineImport.eventIDPrefix + "lost", "gemini", .estimatedAPI, 3_000),
                fact("legacy", "google", .subscriptionAPIEquivalent, 4_000),
                fact("included", "anthropic", .subscriptionAPIEquivalent, 9_000_000, billing: .subscriptionIncluded, snapshot: true),
                fact("unknown", "gemini", .estimatedAPI, 60_000, billing: .unknown),
                fact("unknown-kind", "gemini", .sourceReportedUnknown, 7_000),
                fact("charge", "gemini", .actualAPI, 11_000),
            ])
        }
        func read(limit: Int) throws -> UsageReportReadModel {
            let source = fixture.reportSource(maximumRows: limit)
            let scope = UsageReportScope.local(installation: UsageReportScopeToken.token(from: "price-source"))
            return try Self.within(fixture) {
                let old = try onLegacyEngine { try source.readModel(scope: scope, period: period, now: Fixture.now) }
                let new = try source.readModel(scope: scope, period: period, now: Fixture.now)
                XCTAssertEqual(new, old)
                let report = try UsageReportBuilder.build(new, archivedProfiles: [])
                XCTAssertEqual(report.digest, try UsageReportBuilder.build(old, archivedProfiles: []).digest)
                XCTAssertTrue(report.markdown.contains("Reported by the tool (its own rates) · 0.021000 USD"))
                XCTAssertTrue(report.html.contains("Estimated by visualizer · 0.505000 USD"))
                return new
            }
        }
        let live = try read(limit: 50)
        try Self.buildAll(fixture)
        let built = try read(limit: 50)
        XCTAssertEqual(built.overall, live.overall)
        XCTAssertEqual(try read(limit: 1).overall, live.overall)
        XCTAssertEqual(built.unknownBucket.moneyBasis, .init())
        XCTAssertEqual(built.overall.amount(.actualAPI).value, 11_000)
        XCTAssertEqual(built.overall.amount(.sourceReportedUnknown).value, 7_000)
        for dimension in [UsageReportDimension.model, .profile, .harness, .childSession] {
            let section = try XCTUnwrap(built.sections.first { $0.dimension == dimension })
            let totals = try XCTUnwrap(UsageReportDashboard.tableRows(section).first?.totals)
            XCTAssertEqual(totals.moneyBasis, built.overall.moneyBasis)
            XCTAssertEqual(totals.amount(.estimatedAPI).value, 529_000)
            XCTAssertEqual(totals.amount(.subscriptionAPIEquivalent).value, 9_044_000)
            let rows = UsageReportsPresentation.moneyRows(for: totals)
            let estimates = try XCTUnwrap(rows.first { $0.kind == .estimatedAPI }).parts
            XCTAssertEqual(estimates.map(\.basis), [.toolReported, .visualizerEstimate, .unattributedEstimate])
            XCTAssertEqual(estimates.map(\.microUSD), [21_000, 505_000, 3_000])
            let equivalents = try XCTUnwrap(rows.first { $0.kind == .subscriptionAPIEquivalent }).parts
            XCTAssertEqual(equivalents.map(\.basis), [.visualizerListPrice, .unattributedEquivalent, .otherEquivalent])
            XCTAssertEqual(equivalents.map(\.microUSD), [40_000, 4_000, 9_000_000])
        }
    }

    func testPriceSourcesUseReadTimeFillsAndIgnoreOldCache() throws {
        let fixture = try Fixture(seed: 0xC2_0064, factsPerDay: 0...0, bigDayFacts: 0)
        defer { fixture.remove() }
        let day = fixture.bigDay
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 3_600_000
        let counts = UsageLedgerCounts(totalTokens: 1_250, inputTokens: 1_000, outputTokens: 250, apiCallCount: 1)
        let fact = UsageLedgerFact(
            installationID: Fixture.local, measurementSource: OpenCodeLedgerMeasurementSource.messageUsage,
            sourceEventID: "fill", sourceRevision: 0, harness: Fixture.messageTool, provider: "xai", model: "grok-4.3",
            billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
            counts: counts, sourceAtMs: at, observedAtMs: at)
        var zero = fact
        zero.sourceEventID = "zero"
        zero.money = [.init(kind: .estimatedAPI, amount: .zero)]
        var ambiguous = fact
        ambiguous.sourceEventID = "ambiguous"
        ambiguous.pricingSnapshotID = PricingProvenance.current.snapshotID
        ambiguous.money = [.init(kind: .estimatedAPI, amount: try MicroUSD(100)),
                           .init(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(200))]
        try Self.within(fixture) {
            let store = try fixture.writableStore()
            defer { store.close() }
            _ = try store.apply(facts: [fact, zero, ambiguous])
        }
        try Self.buildAll(fixture)
        let filter = UsageLedgerFilter(grain: .day, periodFrom: day, periodTo: day, measurementSources: Fixture.sources)
        func read() throws -> UsageLedgerAggregate {
            let store = try fixture.readOnlyStore()
            defer { store.close() }
            let query = { try store.query(filter, grouping: [], limit: 1) }
            let fresh = try store.withLiftedWindow(UsageLedgerLift.Window(dayFrom: day, dayTo: day), query)
            XCTAssertEqual(fresh, try onLegacyEngine(query))
            return try XCTUnwrap(fresh.aggregates.first)
        }
        let built = try Self.within(fixture, read)
        XCTAssertGreaterThan(built.moneyBasis.visualizerEstimate.value, 0)
        XCTAssertEqual(built.moneyBasis.visualizerEstimate.value + 100, built.money.estimatedAPI.value)
        XCTAssertEqual(built.moneyBasis.toolEstimate, .zero)
        XCTAssertEqual(built.moneyBasis.visualizerEquivalent, .zero)
        XCTAssertEqual(built.moneyBasis.unattributedEquivalent.value, 200)
        XCTAssertEqual(built.money.factCounts[.estimatedAPI], 3)
        try Self.within(fixture) {
            let store = try fixture.writableStore()
            defer { store.close() }
            XCTAssertGreaterThan(UsageLedgerRollups.liftVersion, 7)
            XCTAssertGreaterThan(try Self.count(store, "SELECT count(*) FROM c2.usage_day_cell WHERE visualizer_estimate > 0"), 0)
            try store.execute("UPDATE c2.usage_day_cell SET visualizer_estimate = 0, rpe = 0")
            try store.execute("UPDATE c2.rollup_state SET value = 'schema\(UsageLedgerSchema.version)|lift7|' || '\(AccountingCalendar.identifier)' WHERE key = 'format'")
        }
        XCTAssertEqual(try Self.within(fixture, read), built, "old cache must be ignored before a writable open")
        try Self.buildAll(fixture)
        XCTAssertEqual(try Self.within(fixture, read), built)
    }

    /// `VZ_ROLLUP_FIXTURE_OUT=<absolute path>`: leaves a copy of the seeded
    /// fixture ledger there (no rollups built), so the `rollups` benchmark
    /// mode can be smoke-run without any real ledger. Skipped otherwise.
    func testWritesASyntheticBenchmarkLedgerWhenAsked() throws {
        guard let out = ProcessInfo.processInfo.environment["VZ_ROLLUP_FIXTURE_OUT"], out.hasPrefix("/") else {
            throw XCTSkip("set VZ_ROLLUP_FIXTURE_OUT to write a synthetic ledger")
        }
        let fixture = try Fixture(seed: 0xB3, dayCount: 120, bigDayFacts: 2_000)
        defer { fixture.remove() }
        let store = try fixture.writableStore()
        store.close()
        Self.raw(fixture, "UPDATE usage_day_state SET built_rev = NULL, built_epoch = NULL; PRAGMA wal_checkpoint(TRUNCATE);")
        try? FileManager.default.removeItem(atPath: out)
        try FileManager.default.copyItem(atPath: fixture.path, toPath: out)
    }

    /// #233: finished days are built once, not a few facts per round. At the
    /// production budget one maintenance transaction folds only a handful of
    /// facts, so a real ledger's backlog (the Mini: 2 of 214 finished days
    /// built) was never caught up and every history read lifted the rest
    /// live. One ingest round now runs bounded transactions until no
    /// finished day is pending; every read still equals the oracle.
    ///
    /// The budget runs on the step clock (`Fixture.onStepClock`, as #206's
    /// budget tests do): each build step costs 2 ms of the 10 ms production
    /// slice, so what one transaction and one round build is the same on
    /// every machine. On the wall clock a slow host spent the whole slice on
    /// a one-fact step; after three such tries the day is read live by design
    /// (`fallback.<day>`), and this test then counted it as pending (#29).
    /// Real-time slices are `PollingBenchmarks rollup-budget`'s job.
    func testOneRoundDrainsABacklogOfFinishedDaysAtTheProductionBudget() throws {
        let drain = try Self.drainBacklog { fixture in
            var random = Fixture.Random(state: 0x233)
            try Self.assertShapesEqualOracle(fixture, shapes: (0..<40).map { _ in Self.randomShape(&random, fixture) }, context: "drained backlog")
        }
        XCTAssertGreaterThan(drain.backlog, 20, "the fixture starts with every finished day unbuilt")
        // The old round: ONE transaction at the production budget.
        XCTAssertGreaterThan(drain.afterOneTransaction, 0, "one bounded transaction cannot build them all")
        // The new round: bounded transactions until none is pending.
        XCTAssertGreaterThan(drain.work, 0)
        XCTAssertEqual(drain.readLive, 0, "no finished day was left to live reads")
        XCTAssertEqual(drain.pending, 0, "one round builds every finished day")
        // Idle afterwards: nothing pending means no transaction at all.
        XCTAssertEqual(drain.idleWork, 0)
    }

    /// #29: a host too slow for the slice drains the backlog exactly as a
    /// fast one. The first build steps each also take 15 ms of real time,
    /// more than the whole 10 ms slice; on the wall clock this left days
    /// read live and pending, the CI failure. The step clock does not see it.
    func testABacklogDrainsTheSameWayOnAHostTooSlowForTheSlice() throws {
        let fast = try Self.drainBacklog()
        let slow = try Self.drainBacklog(slowedSteps: 24, realSecondsPerSlowedStep: 0.015)
        XCTAssertEqual(slow.slowedSteps, 24, "control: the slow host really slowed 24 build steps")
        XCTAssertEqual(fast.slowedSteps, 0)
        XCTAssertEqual(slow.outcome, fast.outcome, "machine speed changes nothing the round builds")
        XCTAssertEqual(slow.pending, 0)
        XCTAssertEqual(slow.readLive, 0)
    }

    struct BacklogDrain {
        struct Outcome: Equatable {
            var backlog = 0, afterOneTransaction = 0, work = 0, pending = 0, readLive = 0, idleWork = 0
        }
        var outcome = Outcome()
        var slowedSteps = 0
        var backlog: Int { outcome.backlog }
        var afterOneTransaction: Int { outcome.afterOneTransaction }
        var work: Int { outcome.work }
        var pending: Int { outcome.pending }
        var readLive: Int { outcome.readLive }
        var idleWork: Int { outcome.idleWork }
    }

    /// Counts build steps for the slow-host hook.
    final class StepCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count - 1 }
    }

    /// #233's backlog (every finished day unbuilt), then one transaction at
    /// the production budget, one round (`forAtMost:`) and an idle round,
    /// all on the step clock. The first `slowedSteps` build steps also
    /// sleep `realSecondsPerSlowedStep` of real time: a slow host.
    /// `inspect` sees the drained fixture.
    static func drainBacklog(slowedSteps: Int = 0, realSecondsPerSlowedStep: TimeInterval = 0,
                             _ inspect: (Fixture) throws -> Void = { _ in }) throws -> BacklogDrain {
        let fixture = try Fixture(seed: 0x233, dayCount: 30, bigDayFacts: 80)
        defer { fixture.remove() }
        let counter = StepCounter(), slowed = StepCounter()
        let slowHost: @Sendable (String) throws -> Void = { _ in
            if counter.next() < slowedSteps {
                _ = slowed.next()
                Thread.sleep(forTimeInterval: realSecondsPerSlowedStep)
            }
        }
        return try Control.$buildFault.withValue(slowHost) {
            try Fixture.onStepClock {
                raw(fixture, "UPDATE usage_day_state SET built_rev = NULL, built_epoch = NULL")
                let today = AccountingCalendar.dayKey(for: Fixture.now)
                let pending = "SELECT count(*) FROM usage_day_state WHERE day_key < '\(today)' AND built_rev IS NOT rev"
                let readLive = "SELECT count(*) FROM rollup_state WHERE key LIKE 'fallback.%'"
                var drain = BacklogDrain()
                drain.outcome.backlog = try scalar(fixture, pending)
                try within(fixture) {
                    let store = try fixture.writableStore(); defer { store.close() }
                    _ = try store.maintainRollups(now: Fixture.now)
                }
                drain.outcome.afterOneTransaction = try scalar(fixture, pending)
                drain.outcome.work = try within(fixture) {
                    let store = try fixture.writableStore(); defer { store.close() }
                    return try store.maintainRollups(now: Fixture.now, forAtMost: 30)
                }
                drain.outcome.pending = try scalar(fixture, pending)
                drain.outcome.readLive = try scalar(fixture, readLive)
                drain.outcome.idleWork = try within(fixture) {
                    let store = try fixture.writableStore(); defer { store.close() }
                    return try store.maintainRollups(now: Fixture.now, forAtMost: 30)
                }
                drain.slowedSteps = slowed.next()
                try inspect(fixture)
                return drain
            }
        }
    }

    // MARK: - Helpers for writes

    /// Direct SQL on a current connection exercises the per-connection TEMP
    /// triggers. Actual untracked/released writers are covered separately by
    /// UsageCompanionTests and the linked f091cb38 downloader regression.
    static func raw(_ fixture: Fixture, _ sql: String, file: StaticString = #filePath, line: UInt = #line) {
        do {
            let store = try fixture.writableStore()
            defer { store.close() }
            let db = try store.requireOpen()
            var error: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(db, sql, nil, nil, &error) != SQLITE_OK {
                XCTFail("direct SQL failed: \(error.map { String(cString: $0) } ?? "?")", file: file, line: line)
                sqlite3_free(error)
            }
        } catch { XCTFail("direct SQL setup failed", file: file, line: line) }
    }

    static func write(_ fixture: Fixture, _ body: (UsageLedgerStore) throws -> Void) throws {
        try within(fixture) {
            let store = try fixture.writableStore()
            defer { store.close() }
            try body(store)
        }
    }

    static func maintain(_ fixture: Fixture) throws -> Int {
        try within(fixture, budget: .init(days: 10_000, milliseconds: 1e9)) {
            let store = try fixture.writableStore()
            defer { store.close() }
            return try store.maintainRollups(now: Fixture.now)
        }
    }

    static func scalar(_ fixture: Fixture, _ sql: String) throws -> Int {
        let store = try fixture.readOnlyStore()
        defer { store.close() }
        return try count(store, sql)
    }

    static func lateFact(day: String, event: String, revision: Int64 = 0, tokens: Int64, profile: String = "alpha",
                         billing: BillingClass = .meteredAPI, model: String = "grok-4.3", provider: String = "xai") -> UsageLedgerFact {
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 3_600_000
        return UsageLedgerFact(installationID: Fixture.local, measurementSource: HermesLedgerMeasurementSource.all[0], sourceEventID: event,
                               sourceRevision: revision, harness: Fixture.profileTool, profileID: profile, parentSessionID: "s-late",
                               childSessionID: "s-late", provider: provider, model: model, billingClass: billing, quality: .exactSourceRecorded,
                               periodGrain: .day, dayKey: day, counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens / 2),
                               money: [UsageLedgerMoneyAmount(kind: .actualAPI, amount: try! MicroUSD(tokens))], sourceAtMs: at, observedAtMs: at)
    }

    static func reportsEqualOracle(_ fixture: Fixture, context: String, file: StaticString = #filePath, line: UInt = #line) throws {
        try within(fixture) {
            let source = fixture.reportSource(maximumRows: 50)
            for period in UsageReportsPresentation.startupPeriods(now: Fixture.now) {
                let scope = UsageReportScopeToken.token(from: "oracle")
                let old = try onLegacyEngine { try source.readModel(scope: .local(installation: scope), period: period, now: Fixture.now) }
                let new = try source.readModel(scope: .local(installation: scope), period: period, now: Fixture.now)
                XCTAssertEqual(try UsageReportBuilder.build(new, archivedProfiles: []).json, try UsageReportBuilder.build(old, archivedProfiles: []).json,
                               "\(context) \(period.key)", file: file, line: line)
            }
        }
    }

    // MARK: - Writes of every kind (I2), settings-only edits (I3)

    func testWritesOfEveryKindAndSettingsEditsKeepReadsEqualTheOracle() throws {
        // #206: every write's flush runs on the step clock, so "the writer's
        // transaction rebuilt it" is a property of the budget logic, not of
        // how fast this machine folds a day. Real time: `PollingBenchmarks
        // rollup-budget`.
        try Fixture.onStepClock { try writesOfEveryKindAndSettingsEdits() }
    }

    private func writesOfEveryKindAndSettingsEdits() throws {
        let fixture = try Fixture(seed: 0xC2_0002, dayCount: 30, bigDayFacts: 80)
        defer { fixture.remove() }
        try Self.setProjects(fixture, assignments: Fixture.assignments, groups: Fixture.groups)
        try Self.buildAll(fixture)
        var random = Fixture.Random(state: 0xC2_0002)
        let shapes = (0..<70).map { _ in Self.randomShape(&random, fixture) }
        func check(_ context: String, line: UInt = #line) throws {
            try Self.assertShapesEqualOracle(fixture, shapes: shapes, context: context, line: line)
        }
        func rev(_ day: String) throws -> (rev: Int, built: Int) {
            (try Self.scalar(fixture, "SELECT rev FROM usage_day_state WHERE day_key = '\(day)'"),
             try Self.scalar(fixture, "SELECT coalesce(built_rev, -1) FROM usage_day_state WHERE day_key = '\(day)'"))
        }
        try check("built")

        // A late fact on a closed day, then its revision: rebuilt in the writer's transaction.
        let late = fixture.days[3]
        let before = try rev(late)
        try Self.write(fixture) { _ = try $0.apply(facts: [Self.lateFact(day: late, event: "late-1", tokens: 1_000)]) }
        try Self.write(fixture) { _ = try $0.apply(facts: [Self.lateFact(day: late, event: "late-1", revision: 1, tokens: 3_000)]) }
        let after = try rev(late)
        XCTAssertGreaterThan(after.rev, before.rev, "the late write moved its day")
        XCTAssertEqual(after.built, after.rev, "the writer's transaction rebuilt it")
        try check("late write")

        // An older writer (no rollup code at all): plain-SQL triggers mark the days.
        Self.raw(fixture, "UPDATE usage_fact SET total_tokens = coalesce(total_tokens, 0) + 7 WHERE fact_id = (SELECT min(fact_id) FROM usage_fact WHERE day_key = '\(fixture.days[5])')")
        Self.raw(fixture, "DELETE FROM usage_fact WHERE fact_id = (SELECT max(fact_id) FROM usage_fact WHERE day_key = '\(fixture.days[6])')")
        Self.raw(fixture, "DELETE FROM usage_money WHERE fact_id = (SELECT max(fact_id) FROM usage_money m JOIN usage_fact f USING (fact_id) WHERE f.day_key = '\(fixture.days[7])')")
        for day in fixture.days[5...7] { let state = try rev(day); XCTAssertNotEqual(state.built, state.rev, "\(day) is dirty, read live") }
        try check("older writer, dirty")
        XCTAssertGreaterThan(try Self.maintain(fixture), 0)
        try check("older writer, rebuilt")

        // A session attribution: the days of that session move.
        try Self.write(fixture) { store in
            let target = try store.withStatement("SELECT profile_id, child_session_id FROM usage_fact WHERE harness = 'hermes' AND period_grain = 'day' AND installation_id = '\(Fixture.local)' AND profile_id IS NOT NULL AND day_key < '\(fixture.days.last!)' ORDER BY fact_id DESC LIMIT 1") { statement -> (String, String) in
                XCTAssertTrue(try store.stepRow(statement), "control: a Hermes session")
                return (store.columnText(statement, 0) ?? "", store.columnText(statement, 1) ?? "")
            }
            let value = try String(decoding: JSONSerialization.data(withJSONObject: [
                "installationID": Fixture.local, "profileID": target.0, "sessionID": target.1, "repositories": ["repo-s", "repo-r"],
            ], options: [.sortedKeys]), as: UTF8.self)
            let revisions = try Self.count(store, "SELECT sum(rev) FROM usage_day_state")
            try store.writeMetadata(key: "session_attribution.c2-new", value: value)
            XCTAssertGreaterThan(try Self.count(store, "SELECT sum(rev) FROM usage_day_state"), revisions, "the session's days moved")
        }
        try check("attribution")
        // An attribution file stamp alone moves no day.
        let revisions = try Self.scalar(fixture, "SELECT sum(rev) FROM usage_day_state")
        try Self.write(fixture) { try $0.writeMetadata(key: "session_attribution_stamp.c2", value: "123:456") }
        XCTAssertEqual(try Self.scalar(fixture, "SELECT sum(rev) FROM usage_day_state"), revisions, "stamps move nothing")

        // An older writer's self-hosted metadata: unexplained, so every
        // self-hosted day reads live until the next flush applies it.
        Self.raw(fixture, "UPDATE ledger_metadata SET value = '{\"micros\":31337,\"name\":\"Peer local\",\"provenance\":\"your price\"}' WHERE key = (SELECT min(key) FROM ledger_metadata WHERE key LIKE 'self_hosted_peer.%')")
        XCTAssertNotEqual(try Self.scalar(fixture, "SELECT value FROM rollup_state WHERE key = 'sh_rev'"),
                          try Self.scalar(fixture, "SELECT value FROM rollup_state WHERE key = 'sh_explained'"))
        try check("unexplained self-hosted write")
        XCTAssertGreaterThan(try Self.maintain(fixture), 0, "the flush applies it")
        try check("self-hosted write applied")

        // Settings only (no writer ran): equal to live recomputation at once.
        try SelfHostedModels.save(try SelfHostedModels.Configuration(name: "Fixture local", prices: ["9", "8", "7", "6"]),
                                  host: Fixture.selfHostedHost, detectedModel: "default", defaults: fixture.defaults.defaults)
        try check("self-hosted price edit, before any writer")
        try Self.setProjects(fixture, assignments: ["alpha": "repo-s", "beta": "group-g", "gamma": "group-h"],
                             groups: ["group-g": ["repo-s", "repo-t"], "group-h": ["repo-r"]])
        try check("project settings edit, before any writer")
        try Self.reportsEqualOracle(fixture, context: "settings edit")
        let built = SettledWork.shared.count(.rollupDaysBuilt)
        XCTAssertGreaterThan(try Self.maintain(fixture), 0, "scoped rebuilds")
        XCTAssertGreaterThan(SettledWork.shared.count(.rollupDaysBuilt), built)
        XCTAssertEqual(try Self.maintain(fixture), 0, "then idle")
        try check("settings edits rebuilt")

        // A backup merge (raw connection, plain SQL) of another machine's ledger.
        let other = try Fixture(seed: 0xC2_0003, dayCount: 20, bigDayFacts: 40)
        defer { other.remove() }
        let outside = fixture.root.deletingLastPathComponent().appendingPathComponent("vz177c2-backup-\(UUID())")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: outside) }
        let backup = outside.appendingPathComponent("other.\(UsageLedgerBackup.fileExtension)")
        try UsageLedgerBackup.download(from: other.root, to: backup, machineLabel: "Other")
        let merged = try UsageLedgerBackup.importBackup(backup, into: fixture.root)
        XCTAssertGreaterThan(merged, 0, "control: the merge added facts")
        try check("backup merged, dirty")
        _ = try Self.maintain(fixture)
        try check("backup merged, rebuilt")

        // Clear: no fact, no row.
        try Self.write(fixture) { try $0.clearUsageHistory() }
        XCTAssertEqual(try Self.scalar(fixture, "SELECT count(*) FROM usage_day_cell"), 0)
        try check("cleared")
    }

    // MARK: - Bounded, resumable first build; faults

    func testFirstBuildResumesNewestFirstWithinTheBudget() throws {
        // #206: the production budget on the step clock: how many days one
        // transaction builds, and that it resumes newest first without a gap,
        // is the same on every machine. Real time: `PollingBenchmarks
        // rollup-budget` and `rollups`.
        try Fixture.onStepClock { try firstBuildResumesNewestFirst() }
    }

    private func firstBuildResumesNewestFirst() throws {
        let fixture = try Fixture(seed: 0xC2_0004, dayCount: 40, bigDayFacts: 60)
        defer { fixture.remove() }
        Self.raw(fixture, "UPDATE usage_day_state SET built_rev = NULL, built_epoch = NULL")
        let today = AccountingCalendar.dayKey(for: Fixture.now)
        let closed = try Self.scalar(fixture, "SELECT count(*) FROM usage_day_state WHERE day_key < '\(today)'")
        XCTAssertGreaterThan(closed, 30)
        var random = Fixture.Random(state: 4)
        let shapes = (0..<30).map { _ in Self.randomShape(&random, fixture) }
        var transactions = 0
        while true {
            let before = try Self.scalar(fixture, "SELECT count(*) FROM usage_day_state WHERE built_rev = rev AND day_key < '\(today)'")
            let steps = try Self.within(fixture) { () -> Int in
                let store = try fixture.writableStore()
                defer { store.close() }
                return try store.maintainRollups(now: Fixture.now)
            }
            if steps == 0 { break }
            transactions += 1
            let after = try Self.scalar(fixture, "SELECT count(*) FROM usage_day_state WHERE built_rev = rev AND day_key < '\(today)'")
            XCTAssertLessThanOrEqual(after - before, 8, "at most 8 completed days per transaction")
            XCTAssertGreaterThan(steps, 0, "partial builds or discovery also count as progress")
            XCTAssertLessThanOrEqual(steps, 8, "the retained work-count contract is still bounded")
            // Built days are always the newest closed days: newest first.
            let builtDays = try Self.scalar(fixture, "SELECT count(*) FROM usage_day_state WHERE built_rev = rev AND day_key < '\(today)'")
            let oldestBuilt = try Self.scalar(fixture, "SELECT count(*) FROM usage_day_state WHERE day_key < '\(today)' AND day_key >= (SELECT min(day_key) FROM usage_day_state WHERE built_rev = rev)")
            XCTAssertEqual(builtDays, oldestBuilt, "no gap: the build resumes newest-first")
            if transactions == 2 { try Self.assertShapesEqualOracle(fixture, shapes: shapes, context: "half built") }
            XCTAssertLessThan(transactions, 100)
        }
        XCTAssertGreaterThanOrEqual(transactions, (closed + 7) / 8)
        XCTAssertEqual(try Self.scalar(fixture, "SELECT count(*) FROM usage_day_state WHERE day_key = '\(today)' AND built_rev IS NOT NULL"), 0,
                       "today is never folded")
        try Self.assertShapesEqualOracle(fixture, shapes: shapes, context: "fully built")
    }

    func testFaultsAndRollbacksKeepPreviousRowsAndBuiltRevision() throws {
        let fixture = try Fixture(seed: 0xC2_0005, dayCount: 20, bigDayFacts: 40)
        defer { fixture.remove() }
        try Self.buildAll(fixture)
        let day = fixture.days[4]
        func state() throws -> [Int] {
            [try Self.scalar(fixture, "SELECT rev FROM usage_day_state WHERE day_key = '\(day)'"),
             try Self.scalar(fixture, "SELECT built_rev FROM usage_day_state WHERE day_key = '\(day)'"),
             try Self.scalar(fixture, "SELECT count(*) FROM usage_day_cell WHERE day_key = '\(day)'"),
             try Self.scalar(fixture, "SELECT coalesce(sum(s_total_tokens), 0) FROM usage_day_cell WHERE day_key = '\(day)'"),
             try Self.scalar(fixture, "SELECT count(*) FROM usage_fact WHERE day_key = '\(day)'")]
        }
        let initial = try state()
        // A writer transaction that fails: nothing of it stays.
        XCTAssertThrowsError(try Self.write(fixture) { store in
            try store.inTransaction {
                _ = try store.apply(facts: [Self.lateFact(day: day, event: "rolled-back", tokens: 77)])
                throw UsageLedgerError.invalidArgument("injected")
            }
        })
        XCTAssertEqual(try state(), initial, "a rolled-back writer leaves rows and revisions")
        // A rebuild that fails after deleting the day's rows: the fact
        // commits, the rows and built_rev stay as they were, reads are live.
        try UsageLedgerRollupControl.$buildFault.withValue({ if $0 == day { throw UsageLedgerError.invalidArgument("injected build fault") } }) {
            try Self.write(fixture) { _ = try $0.apply(facts: [Self.lateFact(day: day, event: "faulted", tokens: 55)]) }
        }
        let faulted = try state()
        XCTAssertEqual(faulted[4], initial[4] + 1, "the fact committed")
        XCTAssertGreaterThan(faulted[0], initial[0], "its day moved")
        XCTAssertEqual(Array(faulted[1...3]), Array(initial[1...3]), "previous rows and built_rev kept")
        var random = Fixture.Random(state: 5)
        let shapes = (0..<40).map { _ in Self.randomShape(&random, fixture) }
        try Self.assertShapesEqualOracle(fixture, shapes: shapes, context: "after a build fault")
        _ = try Self.maintain(fixture)
        let healed = try state()
        XCTAssertEqual(healed[1], healed[0], "the next transaction builds it")
        try Self.assertShapesEqualOracle(fixture, shapes: shapes, context: "healed")
    }

    // MARK: - Completed-period keys (design 3.1)

    func testCompletedPeriodKeysMoveExactlyWithTheirInputs() throws {
        let fixture = try Fixture(seed: 0xC2_0006, dayCount: 30, bigDayFacts: 40)
        defer { fixture.remove() }
        try Self.setProjects(fixture, assignments: Fixture.assignments, groups: Fixture.groups)
        try Self.buildAll(fixture)
        // A closed day with self-hosted and Hermes alpha facts.
        let candidates = fixture.days.dropLast(2).filter { day in
            ((try? Self.scalar(fixture, "SELECT count(*) FROM usage_fact WHERE day_key = '\(day)' AND billing_class = 'localSelfHosted'")) ?? 0) > 0
                && ((try? Self.scalar(fixture, "SELECT count(*) FROM usage_fact WHERE day_key = '\(day)' AND harness = 'hermes' AND profile_id = 'alpha'")) ?? 0) > 0
        }
        let day = try XCTUnwrap(candidates.first)
        let period = try UsageReportPeriod.day(day)
        func key() -> String? {
            Self.within(fixture) { UsageReportLedgerSource.periodFingerprint(ledgerPath: fixture.path, period: period, selfHostedDefaults: fixture.defaults.defaults) }
        }
        let first = try XCTUnwrap(key())
        XCTAssertEqual(key(), first, "stable")
        // (A day of another week: a composed week's whole day span is in
        // the key on purpose, design 3.1.)
        func week(_ day: String) -> String { AccountingCalendar.weekKey(for: AccountingCalendar.date(fromDayKey: day)!) }
        let other = fixture.days.last { week($0) != week(day) && $0 < fixture.days.last! }!
        try Self.write(fixture) { _ = try $0.apply(facts: [Self.lateFact(day: other, event: "elsewhere", tokens: 5)]) }
        XCTAssertEqual(key(), first, "another day's write leaves it")
        try Self.write(fixture) { try $0.writeMetadata(key: "session_attribution_stamp.c2", value: "1:2") }
        XCTAssertEqual(key(), first, "an attribution stamp leaves it")

        // Drain the legitimate earlier late write before measuring an
        // unrelated settings edit (one bounded write need not finish a day).
        try Self.buildAll(fixture)
        // Unrelated settings: identical key, zero rebuild work.
        let rowsBefore = try Self.scalar(fixture, "SELECT CAST(value AS INTEGER) FROM rollup_state WHERE key='rows_rev'")
        let builtBefore = SettledWork.shared.count(.rollupDaysBuilt)
        try Self.setProjects(fixture, assignments: Fixture.assignments.merging(["delta": "repo-z"]) { $1 }, groups: Fixture.groups)
        try SelfHostedModels.save(try SelfHostedModels.Configuration(name: "Elsewhere", prices: ["1", "1", "1", "1"]),
                                  host: "elsewhere.local", detectedModel: "zzz", defaults: fixture.defaults.defaults)
        XCTAssertEqual(key(), first, "another profile's assignment or another model's price leaves it")
        _ = try Self.maintain(fixture) // discovery steps are not rebuilt days
        XCTAssertEqual(try Self.scalar(fixture, "SELECT CAST(value AS INTEGER) FROM rollup_state WHERE key='rows_rev'"), rowsBefore, "no rollup rows were rebuilt")
        XCTAssertEqual(SettledWork.shared.count(.rollupDaysBuilt), builtBefore)

        // Its own inputs move it, before any writer runs.
        try Self.setProjects(fixture, assignments: Fixture.assignments.merging(["alpha": "repo-t"]) { $1 }, groups: Fixture.groups)
        let reassigned = try XCTUnwrap(key())
        XCTAssertNotEqual(reassigned, first, "its profile's assignment moves it")
        try SelfHostedModels.save(try SelfHostedModels.Configuration(name: "Fixture local", prices: ["3", "3", "3", "3"]),
                                  host: Fixture.selfHostedHost, detectedModel: "default", defaults: fixture.defaults.defaults)
        let repriced = try XCTUnwrap(key())
        if (try Self.scalar(fixture, "SELECT count(*) FROM usage_fact WHERE day_key = '\(day)' AND billing_class = 'localSelfHosted' AND model = 'default'")) > 0 {
            XCTAssertNotEqual(repriced, reassigned, "its self-hosted model's price moves it")
        }
        try Self.write(fixture) { _ = try $0.apply(facts: [Self.lateFact(day: day, event: "inside", tokens: 5)]) }
        XCTAssertNotEqual(key(), repriced, "a late write to it moves it")

        // Fail closed.
        UsageLedgerRollupControl.$forcesInexactKeys.withValue(true) { XCTAssertNil(key(), "inexact discovery: no reuse") }
        Self.raw(fixture, "UPDATE ledger_metadata SET value = '{}' WHERE key = (SELECT min(key) FROM ledger_metadata WHERE key LIKE 'self_hosted_%')")
        XCTAssertNil(key(), "an unexplained older-writer self-hosted write: no reuse")
        _ = try Self.maintain(fixture)
        XCTAssertNotNil(key())

        // A week-only profile in a composed month: its settings move the key.
        let week = fixture.weeks.last!
        let monday = AccountingCalendar.mondayStart(forWeekKey: week)!
        let monthKey = String(AccountingCalendar.dayKey(for: monday).prefix(7))
        let month = try UsageReportPeriod.month(monthKey)
        try Self.write(fixture) { store in
            let at = Int64(monday.timeIntervalSince1970 * 1000) + 7_200_000
            _ = try store.apply(facts: [UsageLedgerFact(installationID: Fixture.local, measurementSource: UsageLedgerLegacyLane.allCases.first { $0.harness == Fixture.profileTool }!.measurementSource,
                                                        sourceEventID: "week-only-omega", sourceRevision: 0, harness: Fixture.profileTool, profileID: "omega",
                                                        provider: "xai", model: "grok-4.3", billingClass: .meteredAPI, quality: .estimated,
                                                        periodGrain: .week, weekKey: week, counts: UsageLedgerCounts(totalTokens: 12_345), sourceAtMs: at, observedAtMs: at)])
        }
        func monthKeyValue() -> String? {
            Self.within(fixture) { UsageReportLedgerSource.periodFingerprint(ledgerPath: fixture.path, period: month, selfHostedDefaults: fixture.defaults.defaults) }
        }
        let monthFirst = monthKeyValue()
        try Self.setProjects(fixture, assignments: Fixture.assignments.merging(["alpha": "repo-t", "omega": "repo-s"]) { $1 }, groups: Fixture.groups)
        XCTAssertNotEqual(monthKeyValue(), monthFirst, "a week-only profile's assignment moves the composed month before any writer")
        try Self.reportsEqualOracle(fixture, context: "week-only assignment")

        // Coverage: a first day fact inside a weekly-only week of a closed
        // month changes which weeks compose, so the month key moves.
        let weeklyOnly = fixture.weeks[3]
        let weeklyMonday = AccountingCalendar.mondayStart(forWeekKey: weeklyOnly)!
        let coveredDay = AccountingCalendar.dayKey(AccountingCalendar.dayKey(for: weeklyMonday), shiftedByDays: 2)!
        let coveredMonth = try UsageReportPeriod.month(String(coveredDay.prefix(7)))
        func coveredKey() -> String? {
            Self.within(fixture) { UsageReportLedgerSource.periodFingerprint(ledgerPath: fixture.path, period: coveredMonth, selfHostedDefaults: fixture.defaults.defaults) }
        }
        let uncovered = try XCTUnwrap(coveredKey())
        try Self.write(fixture) { _ = try $0.apply(facts: [Self.lateFact(day: coveredDay, event: "covers-week", tokens: 9)]) }
        XCTAssertNotEqual(coveredKey(), uncovered, "a coverage change moves the composed month")
        var random = Fixture.Random(state: 6)
        let monthDays = AccountingCalendar.dayKeys(ofMonthKey: String(coveredDay.prefix(7)))!
        var composed = UsageLedgerWeekComposition.filter(weeks: UsageLedgerWeekComposition.weeks(forMonthKey: String(coveredDay.prefix(7))),
                                                         base: UsageLedgerFilter(measurementSources: Fixture.sources))!
        composed.periodFrom = monthDays.first; composed.periodTo = monthDays.last
        let shapes = [Shape(filter: composed, grouping: [.week, .profile], limit: 50), Shape(filter: composed, grouping: [.project], limit: 50)]
            + (0..<20).map { _ in Self.randomShape(&random, fixture) }
        try Self.assertShapesEqualOracle(fixture, shapes: shapes, context: "coverage change")
    }

    // MARK: - Production shapes: report and history on rollups

    func testReportAndHistoryOnRollupsEqualTheOracleWithoutLiveFallbacks() throws {
        let fixture = try Fixture(seed: 0x177C1)
        defer { fixture.remove() }
        try Self.setProjects(fixture, assignments: Fixture.assignments, groups: Fixture.groups)
        try Self.buildAll(fixture)
        let fallbacksBefore = UsageLedgerRollupFallbacks.shared.snapshot()
        try Self.within(fixture) {
            let source = fixture.reportSource(maximumRows: 50)
            for period in UsageReportsPresentation.startupPeriods(now: Fixture.now) {
                let scope = UsageReportScopeToken.token(from: "oracle")
                let old = try onLegacyEngine { try source.readModel(scope: .local(installation: scope), period: period, now: Fixture.now) }
                let before = SettledWork.shared.snapshot()
                let new = try source.readModel(scope: .local(installation: scope), period: period, now: Fixture.now)
                let work = SettledWork.shared.since(before)
                XCTAssertEqual(new, old, period.key)
                XCTAssertEqual(work[.usageLifts], 1, period.key)
                XCTAssertEqual(work[.inlineLifts] ?? 0, 0, "\(period.key): every statement folds rollups plus the lift")
                XCTAssertEqual(work[.rollupLiveFallbacks] ?? 0, 0, "\(period.key): no production shape falls back")
                // A reused read takes the current session titles again.
                var stale = new
                stale.sessionLabels = stale.sessionLabels.mapValues { _ in .init(title: "stale", subtitle: nil) }
                XCTAssertEqual(source.refreshingSessionLabels(stale), new, "\(period.key): labels refreshed on reuse")
            }
            let store = try fixture.readOnlyStore()
            defer { store.close() }
            func build() throws -> Data {
                try UsageHistoryDocument.build(store: store, measurementSources: Fixture.sources, localMachineID: Fixture.localMachine,
                    machineNames: [Fixture.peerMachine: "Peer"], now: Fixture.now, projectAssignments: Fixture.assignments,
                    projectGroups: Fixture.groups, archivedProfiles: []).json
            }
            let old = try onLegacyEngine { try build() }
            let before = SettledWork.shared.snapshot()
            let new = try build()
            let work = SettledWork.shared.since(before)
            XCTAssertEqual(new, old, "history document bytes")
            XCTAssertEqual(work[.inlineLifts] ?? 0, 0)
            XCTAssertEqual(work[.rollupLiveFallbacks] ?? 0, 0, "the history's shapes are all served")
            XCTAssertLessThan(work[.liftedFacts] ?? 0, fixture.factCount / 4, "only today, week facts and stale rows are lifted")
        }
        var shapes: [String: Int] = [:]
        for (shape, count) in UsageLedgerRollupFallbacks.shared.snapshot() where count != fallbacksBefore[shape] { shapes[shape] = count - (fallbacksBefore[shape] ?? 0) }
        print("rollupLiveFallbacks (report + history): \(shapes)")
        // Trigger SQL is plain: an older build or `sqlite3` can write.
        let store = try fixture.readOnlyStore()
        defer { store.close() }
        XCTAssertEqual(try Self.count(store, "SELECT count(*) FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'rollup_%' AND sql LIKE '%vis\\_%' ESCAPE '\\'"), 0)
    }

    /// The fixture as its own writer transactions left it (some days built
    /// on the way, the rest dirty), with the standard (empty) settings.
    func testRandomShapesOnPartlyBuiltRollupsEqualThePreLiftEngine() throws {
        let fixture = try Fixture(seed: 0x177C1)
        defer { fixture.remove() }
        var random = Fixture.Random(state: 0x177C1 ^ 0xA11)
        let shapes = (0..<200).map { _ in Self.randomShape(&random, fixture) }
        let store = try fixture.readOnlyStore()
        let old = onLegacyEngine { shapes.map { shape in OracleOutcome { try store.query(shape.filter, grouping: shape.grouping, limit: shape.limit) } } }
        let new = shapes.map { shape in OracleOutcome { try store.query(shape.filter, grouping: shape.grouping, limit: shape.limit) } }
        store.close()
        for index in shapes.indices {
            if let difference = Self.difference(new[index], old[index]) { XCTFail("shape \(index): \(shapes[index])\n\(difference)"); return }
        }
    }
}
