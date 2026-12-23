import XCTest
import ClaudeVisualizerCore

/// #210: Analytics offers only the groupings that suit the range, lists the
/// series with usage in the period largest first with an honest remainder,
/// shows one series alone and back with one click each, filters by Model
/// from the ledger, fits one row per series with tokens, cost and share, and
/// builds the request that opens the sessions behind any row. Synthetic
/// names only.
final class Analytics210Tests: XCTestCase {
    typealias A = DesktopUsageAnalytics
    static let lastDay = "2026-12-18"
    let now = AccountingCalendar.date(fromDayKey: Analytics210Tests.lastDay)!.addingTimeInterval(15 * 3600)

    // MARK: Groupings per range

    func testOnlyTheGroupingsThatSuitTheRangeAreOffered() {
        func labels(_ range: A.Range) -> [String] { A.grainOptions(for: range).map(\.label) }
        XCTAssertEqual(labels(.today), ["Hour"])
        XCTAssertEqual(labels(.yesterday), ["Hour"])
        XCTAssertEqual(labels(.sevenDays), ["Day"], "no Month (or Week) for seven days")
        XCTAssertEqual(labels(.thirtyDays), ["Day", "Week"])
        XCTAssertEqual(labels(.month), ["Day", "Week"])
        XCTAssertEqual(labels(.lastMonth), ["Day", "Week"])
        XCTAssertEqual(labels(.ninetyDays), ["Day", "Week", "Month"])
        XCTAssertEqual(labels(.threeMonths), ["Day", "Week", "Month"])
        XCTAssertEqual(labels(.all), ["Day", "Week", "Month"])
        XCTAssertEqual(A.widestGrainOptions.count, A.Range.allCases.map { A.grainOptions(for: $0).count }.max(),
                       "the control's footprint holds every range's choices")
        for range in A.Range.allCases where !range.grains.isEmpty {
            XCTAssertTrue(range.grains.contains(A.effectiveGrain(range: range, chosen: nil, dayCount: 1)),
                          "the automatic grain is one the range offers: \(range)")
        }
        XCTAssertEqual(A.effectiveGrain(range: .sevenDays, chosen: .month, dayCount: 7), .day)
        XCTAssertEqual(A.effectiveGrain(range: .thirtyDays, chosen: .week, dayCount: 30), .week)
        XCTAssertEqual(A.effectiveGrain(range: .all, chosen: nil, dayCount: 1_000), .month)

        var selection = A.Selection(range: .sevenDays)
        selection.choose(grain: .month)
        XCTAssertNil(selection.grain, "a grain the range does not offer is not taken")
        selection.choose(range: .ninetyDays)
        selection.choose(grain: .month)
        XCTAssertEqual(selection.grain, .month)
        selection.choose(range: .sevenDays)
        XCTAssertNil(selection.grain, "a new range is automatic again")
    }

    func testAShortRangeNeverDrawsMonthsEvenWhenAMonthWasChosenBefore() throws {
        let doc = try A(data: Self.document())
        var selection = A.Selection(range: .all, grain: .month, metric: .tokens, dimension: .model)
        XCTAssertEqual(doc.present(selection, now: now).grain, .month)
        selection.range = .sevenDays // set directly, as a saved selection could be
        let week = doc.present(selection, now: now)
        XCTAssertEqual(week.grain, .day)
        XCTAssertEqual(week.stacks.count, 7)
    }

    // MARK: Legend, table, remainder

    func testLegendAndTableListOnlyTheSeriesWithUsageInThePeriodLargestFirst() throws {
        let doc = try A(data: Self.document())
        let week = doc.present(A.Selection(range: .sevenDays, metric: .tokens, dimension: .model), now: now)
        // "old-model" was used 40 days ago only; "quiet-model" has no tokens
        // but one recorded call this week, so it is listed (it was used).
        XCTAssertEqual(week.ranked.map(\.key), ["big-model", "mid-model", "small-model", "mystery-model", "quiet-model"])
        XCTAssertFalse(week.ranked.contains { $0.key == "old-model" })
        XCTAssertEqual(week.allTotal, week.rangeTotal, "nothing hidden: the rows add up to the headline")
        XCTAssertEqual(week.ranked.reduce(0) { $0 + $1.value }, week.rangeTotal)
        XCTAssertEqual(week.ranked.reduce(0) { $0 + $1.share }, 1, accuracy: 1e-9)
        XCTAssertNil(week.visibility)

        let legend = week.legend(limit: 2)
        XCTAssertEqual(legend.items.map(\.key), ["big-model", "mid-model"])
        let rest = try XCTUnwrap(legend.rest)
        XCTAssertEqual(rest.count, 3)
        XCTAssertEqual(rest.value, week.allTotal - legend.items.reduce(0) { $0 + $1.value })
        XCTAssertNil(week.legend(limit: 4).rest, "never a remainder of one: it is listed instead")
        XCTAssertEqual(week.legend(limit: nil).items.count, 5)

        let table = week.table(limit: 3)
        XCTAssertEqual(table.rows.map(\.key), ["big-model", "mid-model", "small-model"])
        XCTAssertEqual(table.more?.count, 2)
        XCTAssertNil(table.hidden)
        XCTAssertEqual(table.total.value, week.allTotal)
        XCTAssertEqual(table.total.tokens, 7_000 + 2_000 + 300 + 300)
        XCTAssertEqual(table.rows.reduce(0) { $0 + $1.tokens } + (table.more?.tokens ?? 0), table.total.tokens)

        // Every row carries tokens, cost and share whatever the metric.
        let money = doc.present(A.Selection(range: .sevenDays, metric: .total, dimension: .model), now: now)
        let big = try XCTUnwrap(money.ranked.first { $0.key == "big-model" })
        XCTAssertEqual(big.tokens, 7_000)
        XCTAssertEqual(big.cost, 7.0)
        XCTAssertEqual(money.ranked.first?.key, "big-model")
        XCTAssertEqual(A.costMetric(for: .tokens), .total)
        XCTAssertEqual(A.costMetric(for: .spend), .spend)
    }

    func testTodayRowsIncludeTheUsageWithoutAnHour() throws {
        let doc = try A(data: Self.document())
        let today = doc.present(A.Selection(range: .today, metric: .tokens, dimension: .model), now: now)
        XCTAssertTrue(today.isSingleDay)
        XCTAssertEqual(today.ranked.reduce(0) { $0 + $1.value }, today.rangeTotal)
        XCTAssertEqual(today.rangeTotal, 1_000 + 300)
    }

    func testACostThatIsPartlyUnpricedNeverLooksComplete() throws {
        let doc = try A(data: Self.document())
        let week = doc.present(A.Selection(range: .sevenDays, metric: .total, dimension: .model), now: now)
        let mystery = try XCTUnwrap(week.ranked.first { $0.key == "mystery-model" })
        XCTAssertTrue(mystery.isPartlyUnpriced)
        XCTAssertEqual(A.costText(mystery.cost, metric: .total, partlyUnpriced: mystery.isPartlyUnpriced), "no price")
        XCTAssertEqual(A.costText(2.5, metric: .total, partlyUnpriced: true), "≥ $2.50")
        XCTAssertEqual(A.costText(2.5, metric: .total, partlyUnpriced: false), "$2.50")
        XCTAssertEqual(A.costText(2.5, metric: .tokens, partlyUnpriced: false), "$2.50", "a token view shows API-price cost")
        XCTAssertEqual(A.costText(0, metric: .spend, partlyUnpriced: true), "$0.00",
                       "spend is not an API price: zero spend is not 'no price'")
        XCTAssertEqual(A.costText(1, metric: .total, partlyUnpriced: false, available: false), "—")
        let table = week.table(limit: nil)
        XCTAssertTrue(table.total.isPartlyUnpriced, "the total says so too")
        XCTAssertEqual(A.shareText(0), "—")
        XCTAssertEqual(A.shareText(0.004), "<1%")
        XCTAssertEqual(A.shareText(0.995), ">99%")
        XCTAssertEqual(A.shareText(1), "100%")
        XCTAssertEqual(A.shareText(0.426), "43%")
    }

    // MARK: One click shows one series, another click brings all back

    func testOneClickShowsASeriesAloneAndAnotherBringsAllBack() throws {
        let doc = try A(data: Self.document())
        var selection = A.Selection(range: .sevenDays, metric: .tokens, dimension: .model)
        let all = doc.present(selection, now: now)

        selection.isolate("mid-model")
        XCTAssertFalse(selection.shows("big-model"))
        XCTAssertTrue(selection.shows("mid-model"))
        XCTAssertTrue(selection.shows("mid-model") && !selection.showsEverySeries)
        let alone = doc.present(selection, now: now)
        XCTAssertEqual(alone.rangeTotal, 2_000, "the headline is the series shown")
        XCTAssertEqual(alone.allTotal, all.allTotal, "the period's total stays")
        XCTAssertEqual(alone.visibility, "mid-model only")
        XCTAssertTrue(alone.headlineDetail.contains("mid-model only"), alone.headlineDetail)
        XCTAssertEqual(alone.compactSummary, all.compactSummary, "the collapsed row still sums every series")
        XCTAssertTrue(alone.stacks.allSatisfy { $0.segments.allSatisfy { $0.key == "mid-model" } })
        let table = alone.table(limit: nil)
        XCTAssertEqual(table.rows.map(\.key), ["mid-model"])
        XCTAssertEqual(table.hidden?.count, 4)
        XCTAssertEqual((table.hidden?.value ?? 0) + table.rows[0].value, table.total.value, "rows, hidden and total add up")
        XCTAssertEqual(alone.legend(limit: nil).items.count, 5, "the legend keeps every key to click")

        selection.isolate("big-model")
        XCTAssertEqual(selection.isolated, "big-model", "a click on another key shows that one alone")
        selection.isolate("big-model")
        XCTAssertTrue(selection.showsEverySeries, "a click on the series shown alone brings all back")
        XCTAssertEqual(doc.present(selection, now: now).rangeTotal, all.rangeTotal)

        // Hiding one more from a series shown alone keeps the others hidden.
        let keys = doc.series(for: .model).map(\.key)
        selection.isolate("mid-model")
        selection.toggle(series: "small-model", among: keys)
        XCTAssertNil(selection.isolated)
        XCTAssertTrue(selection.shows("mid-model") && selection.shows("small-model") && !selection.shows("big-model"))
        let two = doc.present(selection, now: now)
        XCTAssertEqual(two.rangeTotal, 2_300)
        XCTAssertEqual(two.visibility, "2 of 5 models")
        selection.showAll()
        XCTAssertTrue(selection.showsEverySeries)
        selection.isolate("mid-model")
        selection.choose(dimension: .tool)
        XCTAssertTrue(selection.showsEverySeries, "a new grouping shows every series")
    }

    func testTheHourlyChartFollowsTheSeriesShownAlone() throws {
        let doc = try A(data: Self.document())
        var selection = A.Selection(range: .today, metric: .tokens, dimension: .model)
        selection.isolate("small-model")
        let today = doc.present(selection, now: now)
        XCTAssertEqual(today.rangeTotal, 300)
        XCTAssertTrue(today.stacks.allSatisfy { $0.segments.allSatisfy { $0.key == "small-model" } })
    }

    // MARK: Sessions behind a row

    func testTheDrilldownRequestCarriesThePeriodMachineFiltersAndRow() throws {
        let doc = try A(data: Self.document())
        let selection = A.Selection(range: .sevenDays, metric: .tokens, dimension: .model, machine: "m-local",
                                    tool: "hermes", profile: "p-key", project: "r-key", model: nil)
        let p = doc.present(selection, now: now)
        let request = try XCTUnwrap(doc.drilldown(selection, presentation: p, key: "mid-model"))
        XCTAssertEqual(request.fromDay, "2026-12-12")
        XCTAssertEqual(request.toDay, "2026-12-18", "both days included: seven days")
        XCTAssertEqual(request.accountingZone, "UTC")
        XCTAssertEqual(request.range, .sevenDays)
        XCTAssertEqual(request.dimension, .model)
        XCTAssertEqual(request.key, "mid-model")
        XCTAssertEqual(request.label, "mid-model")
        XCTAssertEqual(request.machine, "m-local")
        XCTAssertEqual(request.machineLabel, "This Mac")
        XCTAssertEqual(request.tool, "hermes")
        XCTAssertEqual(request.profile, "p-key")
        XCTAssertEqual(request.project, "r-key")
        XCTAssertNil(request.model)
        XCTAssertFalse(request.includesWeeklyTotals, "a day view leaves weekly-only totals out")
        XCTAssertEqual(request.key(for: .model), "mid-model")
        XCTAssertEqual(request.key(for: .tool), "hermes")
        XCTAssertEqual(request.key(for: .machine), "m-local")
        XCTAssertNil(request.key(for: .provider))

        let whole = try XCTUnwrap(doc.drilldown(selection, presentation: p, key: nil))
        XCTAssertNil(whole.dimension)
        XCTAssertNil(whole.key)
        XCTAssertEqual(whole.label, "All usage")

        let today = A.Selection(range: .today, dimension: .model)
        let one = try XCTUnwrap(doc.drilldown(today, presentation: doc.present(today, now: now), key: "big-model"))
        XCTAssertEqual(one.fromDay, Self.lastDay)
        XCTAssertEqual(one.toDay, Self.lastDay)

        let months = A.Selection(range: .all, grain: .month, dimension: .provider)
        let monthly = doc.present(months, now: now)
        let byMonth = try XCTUnwrap(doc.drilldown(months, presentation: monthly, key: "openai"))
        XCTAssertTrue(byMonth.includesWeeklyTotals)
        XCTAssertEqual(byMonth.fromDay, "2026-11-08", "All time starts on the first day of history")
        XCTAssertNil(doc.drilldown(months, presentation: monthly, key: UsageHistoryLabels.otherKey), "the Other fold is no one thing")
        XCTAssertNil(doc.drilldown(months, presentation: monthly, key: "no-such-series"))
    }

    // MARK: Model filter, read from the ledger

    struct Use {
        let model: String
        let tool: UsageHarness
        let back: Int
        let tokens: Int64
        var money = true
    }

    static let sources = [HermesLedgerMeasurementSource.sessionModelUsage, "f210-claude"]
    static let uses: [Use] = [
        Use(model: "gpt-5", tool: .hermes, back: 0, tokens: 1_000),
        Use(model: "gpt-5", tool: .codexCLI, back: 2, tokens: 400),
        Use(model: "gpt-5", tool: .codexCLI, back: 50, tokens: 9_000),
        Use(model: "claude-fixture-4", tool: UsageHarness(rawValue: "claudeCode")!, back: 1, tokens: 3_000),
        Use(model: "mystery-model-1", tool: .hermes, back: 3, tokens: 70, money: false),
    ]

    private func withStore(_ body: (UsageLedgerStore) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vz210-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("usage-ledger.db").path
        let writer = try UsageLedgerStore(path: path)
        try writer.registerInstallation(installationID: "inst-desk", machineID: "machine-desk", createdAtMs: 0)
        let facts = try Self.uses.enumerated().map { index, use -> UsageLedgerFact in
            let day = AccountingCalendar.dayKey(Self.lastDay, shiftedByDays: -use.back)!
            let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 43_200_000
            return UsageLedgerFact(
                installationID: "inst-desk", measurementSource: use.tool == .hermes ? Self.sources[0] : Self.sources[1],
                sourceEventID: "e\(index)", sourceRevision: 1, harness: use.tool,
                profileID: nil, projectID: nil, childSessionID: "s\(index)",
                provider: use.model.hasPrefix("claude") ? "anthropic" : "openai", model: use.model,
                billingClass: .meteredAPI, quality: .exactSourceRecorded,
                periodGrain: .day, dayKey: day,
                counts: .init(totalTokens: use.tokens, inputTokens: use.tokens, outputTokens: 0),
                money: use.money ? [.init(kind: .estimatedAPI, amount: try MicroUSD(use.tokens * 10))] : [],
                sourceAtMs: ms, observedAtMs: ms)
        }
        _ = try writer.apply(facts: facts, cursor: nil)
        writer.close()
        let store = try UsageLedgerStore.openReadOnly(path: path)
        defer { store.close() }
        try body(store)
    }

    private func filtered(_ store: UsageLedgerStore, tool: String? = nil, model: String?) throws -> (document: [String: Any], json: Data)? {
        try UsageHistoryDocument.buildFiltered(store: store, measurementSources: Self.sources, localMachineID: "machine-desk",
                                               now: now, tool: tool, profile: nil, project: nil, model: model,
                                               projectAssignments: [:], projectGroups: [:])
    }

    func testAModelFilterReadsThatModelsUsageInEveryGrouping() throws {
        try withStore { store in
            let built = try UsageHistoryDocument.build(store: store, measurementSources: Self.sources, localMachineID: "machine-desk",
                                                       now: now, projectAssignments: [:], projectGroups: [:], archivedProfiles: [])
            var analytics = try A(data: built.json)
            XCTAssertTrue(analytics.readsChoicesOnDemand)

            // The Model menu: models with usage in the range, most tokens first.
            let week = A.Selection(range: .sevenDays, metric: .tokens)
            XCTAssertEqual(analytics.modelOptions(week, now: now).map(\.label),
                           ["All models", "claude-fixture-4", "gpt-5", "mystery-model-1"])
            XCTAssertEqual(analytics.modelOptions(A.Selection(range: .today), now: now).map(\.label), ["All models", "gpt-5"])
            var keeping = A.Selection(range: .today)
            keeping.model = "claude-fixture-4"
            XCTAssertEqual(analytics.modelOptions(keeping, now: now).map(\.label), ["All models", "gpt-5", "claude-fixture-4"],
                           "the current model stays")

            var selection = A.Selection(range: .all, metric: .tokens, dimension: .tool)
            selection.model = "gpt-5"
            let pending = try XCTUnwrap(analytics.pendingFilter(for: selection))
            XCTAssertEqual(pending, A.FilterChoice(model: "gpt-5"))
            XCTAssertNil(analytics.present(selection, now: now).ranked.first,
                         "until it is read, a Model shows nothing, never every model")

            let read = try XCTUnwrap(try filtered(store, model: "gpt-5"))
            analytics = try analytics.attaching(read.json, for: pending)
            XCTAssertNil(analytics.pendingFilter(for: selection))
            let byTool = analytics.present(selection, now: now)
            XCTAssertEqual(byTool.rangeTotal, 10_400)
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: byTool.ranked.map { ($0.key, $0.value) }),
                           ["codexCLI": 9_400, "hermes": 1_000])
            for dimension in A.Dimension.allCases {
                var other = selection
                other.dimension = dimension
                XCTAssertEqual(analytics.present(other, now: now).allTotal, 10_400,
                               "every grouping of the model adds up to its usage: \(dimension)")
            }
            var week2 = selection
            week2.range = .sevenDays
            XCTAssertEqual(analytics.present(week2, now: now).allTotal, 1_400)

            // With a Tool too: only that tool's use of the model.
            let both = try XCTUnwrap(try filtered(store, tool: "codexCLI", model: "gpt-5"))
            let bothDoc = try A.chosenDocument(both.json)
            XCTAssertEqual(bothDoc.present(A.Selection(range: .all, metric: .tokens), now: now).rangeTotal, 9_400)

            // A key that names no model is no choice.
            XCTAssertNil(try filtered(store, model: "no-such-model"))
        }
    }

    func testTheFilterReaderReadsAModelChoice() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vz210r-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = root.appendingPathComponent("usage-ledger.db")
        let writer = try UsageLedgerStore(path: ledger.path)
        try writer.registerInstallation(installationID: "inst-desk", machineID: "machine-desk", createdAtMs: 0)
        let ms = Int64(AccountingCalendar.date(fromDayKey: Self.lastDay)!.timeIntervalSince1970 * 1000) + 43_200_000
        let facts = try ["gpt-5", "claude-fixture-4"].enumerated().map { index, model in
            UsageLedgerFact(
                installationID: "inst-desk", measurementSource: Self.sources[0], sourceEventID: "r\(index)", sourceRevision: 1,
                harness: .hermes, profileID: nil, projectID: nil, childSessionID: "s\(index)",
                provider: "openai", model: model, billingClass: .meteredAPI, quality: .exactSourceRecorded,
                periodGrain: .day, dayKey: Self.lastDay,
                counts: .init(totalTokens: 100 * Int64(index + 1), inputTokens: 100 * Int64(index + 1), outputTokens: 0),
                money: [.init(kind: .estimatedAPI, amount: try MicroUSD(1_000))], sourceAtMs: ms, observedAtMs: ms)
        }
        _ = try writer.apply(facts: facts, cursor: nil)
        writer.close()
        let reader = UsageHistoryFilterReader(ledgerURL: ledger, sources: Self.sources, localMachineID: "machine-desk",
                                              settings: { Data() }, projectAssignments: [:], projectGroups: [:])
        let data = try reader.document(for: A.FilterChoice(model: "claude-fixture-4"), now: now)
        let doc = try A.chosenDocument(data)
        XCTAssertEqual(doc.present(A.Selection(range: .all, metric: .tokens), now: now).rangeTotal, 200)
        XCTAssertEqual(reader.buildCount, 1)
        _ = try reader.document(for: A.FilterChoice(model: "claude-fixture-4"), now: now)
        XCTAssertEqual(reader.buildCount, 1, "a model's answer is cached like any choice")
        _ = try reader.document(for: A.FilterChoice(model: "gpt-5"), now: now)
        XCTAssertEqual(reader.buildCount, 2, "another model is another answer")
        XCTAssertThrowsError(try reader.document(for: A.FilterChoice(model: "../etc"), now: now)) { error in
            XCTAssertEqual(error as? UsageHistoryFilterReader.Failure, .unknownChoice)
        }
        XCTAssertThrowsError(try reader.document(for: A.FilterChoice(model: "no-such-model"), now: now)) { error in
            XCTAssertEqual(error as? UsageHistoryFilterReader.Failure, .unknownChoice)
        }
        XCTAssertTrue(UsageHistoryFilterReader.isValidModelKey("claude-opus-5-5[1m]"))
        XCTAssertTrue(UsageHistoryFilterReader.isValidModelKey("openai/gpt-5.6-luna"))
        XCTAssertFalse(UsageHistoryFilterReader.isValidModelKey("/etc/passwd"))
        // The web route does not read a Model yet (#212): it fails closed.
        XCTAssertEqual(A.FilterChoice(tool: "hermes", model: "gpt-5.5").routePath, "/api/usage-history/filter/tool/hermes/model/gpt-5%2E5")
        XCTAssertNil(UsageHistoryFilterReader.choice(routePath: A.FilterChoice(model: "gpt-5").routePath))
        XCTAssertEqual(A.FilterChoice(tool: "hermes").routePath, "/api/usage-history/filter/tool/hermes", "unchanged without a model")
    }

    // MARK: Synthetic history document

    /// A one-machine document ending on `lastDay` in UTC: five models this
    /// week (one unpriced, one with a call but no tokens), one used 40 days
    /// ago, and Today's usage partly without an hour.
    static func document() throws -> Data {
        let metrics = UsageHistoryMetrics.order
        func vector(tokens: Double = 0, micros: Double = 0, calls: Double = 0, gaps: Double = 0) -> [Double] {
            var values = [Double](repeating: 0, count: metrics.count)
            func set(_ name: String, _ value: Double) { if let i = metrics.firstIndex(of: name) { values[i] = value } }
            set("tokens", tokens); set("input", tokens); set("facts", 1); set("calls", calls)
            set("apiPriceMicros", micros); set("estimatedAPIMicros", micros)
            set(UsagePricingResolution.Gap.rateMissing.metric, gaps)
            return values
        }
        func sum(_ vectors: [[Double]]) -> [Double] {
            vectors.reduce([Double](repeating: 0, count: metrics.count)) { zip($0, $1).map(+) }
        }
        let models = ["big-model", "mid-model", "small-model", "mystery-model", "quiet-model", "old-model"]
        // (day offset back from lastDay, model index, tokens, priced)
        let uses: [(Int, Int, Double, Bool, Double)] = [
            (0, 0, 1_000, true, 0), (2, 0, 6_000, true, 0), (1, 1, 2_000, true, 0), (0, 2, 300, true, 0),
            (3, 3, 300, false, 0), (4, 4, 0, true, 1), (40, 5, 50_000, true, 0),
        ]
        var days: [[String: Any]] = []
        let grouped = Dictionary(grouping: uses, by: { $0.0 })
        for back in grouped.keys.sorted(by: >) {
            let day = AccountingCalendar.dayKey(lastDay, shiftedByDays: -back)!
            var modelParts: [[Double]] = []
            var vectors: [[Double]] = []
            for use in grouped[back]! {
                let v = vector(tokens: use.2, micros: use.3 ? use.2 * 1_000 : 0, calls: use.4, gaps: use.3 ? 0 : 1)
                vectors.append(v)
                modelParts.append([Double(use.1)] + v)
            }
            let total = sum(vectors)
            days.append(["day": day, "total": total, "model": modelParts, "provider": [[0] + total],
                         "tool": [[0] + total], "billing": [[0] + total], "machine": [[0] + total]])
        }
        let document: [String: Any] = [
            "generator": UsageHistoryDocument.generator, "schemaVersion": 1, "metrics": metrics,
            "accountingZone": "UTC", "firstDay": AccountingCalendar.dayKey(lastDay, shiftedByDays: -40)!, "lastDay": lastDay,
            "generatedAt": "2026-12-18T15:00:00Z",
            "dimensions": [
                "model": ["series": models.enumerated().map { ["key": $0.element, "label": $0.element, "slot": $0.offset % 7] }],
                "provider": ["series": [["key": "openai", "label": "OpenAI", "slot": 4]]],
                "tool": ["series": [["key": "hermes", "label": "Hermes", "slot": 5]]],
                "billing": ["series": [["key": "meteredAPI", "label": "Metered API", "slot": 2]]],
                "machine": ["series": [["key": "m-local", "label": "This Mac", "slot": 0]]],
            ],
            "days": days, "weeks": [],
            // Today's hours: only the big model's 1,000 tokens have one.
            "hours": ["days": [lastDay], "tools": [["key": "hermes", "label": "Hermes"]],
                      "entries": [["hour": lastDay + "T09", "total": vector(tokens: 1_000, micros: 1_000_000),
                                   "model": [[0] + vector(tokens: 1_000, micros: 1_000_000)]]]],
        ]
        return try JSONSerialization.data(withJSONObject: document)
    }
}
