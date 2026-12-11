@testable import ClaudeVisualizerCore
import XCTest

/// #6: GPT-5.6 Sol's promotion is a dated change, not an overwrite. Usage on
/// or before 30 November 2026 (accounting calendar) keeps the promotional
/// rates; usage from 1 December 2026 gets the list rates. Daybreak Blue is an
/// alias of `gpt-5.6-sol` and follows the same change.
final class DecemberPricingBoundaryTests: XCTestCase {
    private let lastPromotionalDay = "2026-11-30"
    private let firstListDay = "2026-12-01"
    private let models = ["gpt-5.6-sol", "openai/gpt-5.6-sol", "GPT-5.6-SOL", "gpt-daybreak-blue-latest",
                          "openai/gpt-daybreak-blue-latest"]

    /// Prompt 160,000 tokens: the ≤272K tier.
    private let short = UsageLedgerCounts(inputTokens: 100_000, cacheReadTokens: 50_000, cacheWriteTokens: 10_000,
                                          outputTokens: 10_000, apiCallCount: 1)
    /// Prompt 360,000 tokens in one request: the >272K tier.
    private let long = UsageLedgerCounts(inputTokens: 300_000, cacheReadTokens: 50_000, cacheWriteTokens: 10_000,
                                         outputTokens: 10_000, apiCallCount: 1)
    /// Prompt exactly 272,000 tokens: still the short tier.
    private let atThreshold = UsageLedgerCounts(inputTokens: 212_000, cacheReadTokens: 50_000, cacheWriteTokens: 10_000,
                                                outputTokens: 10_000, apiCallCount: 1)
    private let codex = UsageBillingRouteRules.route(provider: "openai-codex", baseURL: nil)

    private func amount(_ model: String, _ counts: UsageLedgerCounts, _ date: UsagePricingDate) -> Int64? {
        UsageRouteMoney.estimate(route: codex, model: model, counts: counts, on: date)?.amount.value
    }

    func testBothTiersSwitchFromPromotionalToListRatesOnDecember1() {
        for model in models {
            // ≤272K promotional: 100K × 4 + 50K × 0.40 + 10K × 5 + 10K × 20 = $0.67
            XCTAssertEqual(amount(model, short, .day(lastPromotionalDay)), 670_000, model)
            // ≤272K list: 100K × 5 + 50K × 0.50 + 10K × 6.25 + 10K × 30 = $0.8875
            XCTAssertEqual(amount(model, short, .day(firstListDay)), 887_500, model)
            // >272K promotional: 300K × 8 + 50K × 0.80 + 10K × 10 + 10K × 30 = $2.84
            XCTAssertEqual(amount(model, long, .day(lastPromotionalDay)), 2_840_000, model)
            // >272K list: 300K × 10 + 50K × 1.00 + 10K × 12.50 + 10K × 45 = $3.625
            XCTAssertEqual(amount(model, long, .day(firstListDay)), 3_625_000, model)
            // Exactly 272,000 stays in the short tier on both sides.
            // Promotional: 212K × 4 + 50K × 0.40 + 10K × 5 + 10K × 20 = $1.118
            XCTAssertEqual(amount(model, atThreshold, .day(lastPromotionalDay)), 1_118_000, model)
            // List: 212K × 5 + 50K × 0.50 + 10K × 6.25 + 10K × 30 = $1.4475
            XCTAssertEqual(amount(model, atThreshold, .day(firstListDay)), 1_447_500, model)
        }
    }

    func testDaysFarFromTheBoundaryAndTodayUseTheirOwnRate() {
        for model in models {
            XCTAssertEqual(amount(model, short, .day("2026-10-15")), 670_000, model)
            XCTAssertEqual(amount(model, short, .day("2026-12-31")), 887_500, model)
            XCTAssertEqual(amount(model, short, .current), 887_500, "\(model): today is the list rate")
        }
    }

    /// An unknown day, or a week that straddles the change, cannot prove its
    /// rate: it stays unpriced instead of borrowing either side or a broader
    /// matcher's rate.
    func testUnprovableDaysStayUnpriced() throws {
        let straddling = AccountingCalendar.weekKey(for: try XCTUnwrap(AccountingCalendar.date(fromDayKey: firstListDay)))
        XCTAssertEqual(try XCTUnwrap(AccountingCalendar.date(fromDayKey: lastPromotionalDay)).timeIntervalSince1970,
                       try XCTUnwrap(AccountingCalendar.mondayStart(forWeekKey: straddling)).timeIntervalSince1970,
                       "premise: the change falls inside one accounting week (Monday 30 November)")
        let before = try XCTUnwrap(AccountingCalendar.weekKey(straddling, shiftedByWeeks: -1))
        let after = try XCTUnwrap(AccountingCalendar.weekKey(straddling, shiftedByWeeks: 1))
        for model in models {
            XCTAssertNil(amount(model, short, .unknown), model)
            XCTAssertNil(amount(model, short, .day("not-a-day")), model)
            XCTAssertNil(amount(model, short, .period(straddling)), "\(model) in \(straddling)")
            XCTAssertEqual(amount(model, short, .period(before)), 670_000, "\(model) in \(before)")
            XCTAssertEqual(amount(model, short, .period(after)), 887_500, "\(model) in \(after)")
            // The SQL path's raw key resolves the same way, only when needed.
            XCTAssertEqual(amount(model, short, .periodKey(lastPromotionalDay)), 670_000, model)
            XCTAssertEqual(amount(model, short, .periodKey(firstListDay)), 887_500, model)
            XCTAssertEqual(amount(model, short, .periodKey(before)), 670_000, model)
            XCTAssertNil(amount(model, short, .periodKey(straddling)), model)
            XCTAssertNil(amount(model, short, .periodKey("2026-13-45")), model)
        }
        // Undated models are unaffected by an unknown day.
        XCTAssertNotNil(amount("gpt-5.5", short, .unknown))
    }

    func testRowsCarryTheirWindowsAndIdentities() {
        let snapshot = PricingProvenance.current
        let promo = snapshot.entry(provider: "openAI", model: "gpt-5.6-sol", on: .day(lastPromotionalDay))
        XCTAssertEqual(promo?.entryID, PricingProvenance.gpt56SolPromotionEntryID)
        XCTAssertEqual(promo?.effectiveUntilDay, firstListDay)
        XCTAssertNil(promo?.effectiveFromDay)
        XCTAssertEqual(promo?.promotion, ModelPricingRegistry.gpt56SolPromotion)
        let list = snapshot.entry(provider: "openAI", model: "gpt-5.6-sol", on: .day(firstListDay))
        XCTAssertEqual(list?.entryID, PricingProvenance.gpt56SolListEntryID)
        XCTAssertEqual(list?.effectiveFromDay, firstListDay)
        XCTAssertNil(list?.effectiveUntilDay)
        XCTAssertNil(list?.promotion)
        XCTAssertEqual(list?.sourceURL, "https://developers.openai.com/api/docs/pricing")
        XCTAssertEqual(list?.verifiedDate, "2026-12-10")
        XCTAssertEqual(snapshot.entry(provider: "openAI", model: "gpt-daybreak-blue-latest", on: .day(lastPromotionalDay))?.entryID,
                       PricingProvenance.daybreakBlueSnapshotEntryID)
        XCTAssertEqual(snapshot.entry(provider: "openAI", model: "gpt-daybreak-blue-latest", on: .day(firstListDay))?.entryID,
                       PricingProvenance.daybreakBlueListEntryID)
        // Lookalikes never join the dated change.
        for model in ["gpt-5.6", "gpt-5.6-codex", "gpt-5.6-sol-unknown", "gpt-daybreak-blue"] {
            for day in [lastPromotionalDay, firstListDay] {
                let row = snapshot.entry(provider: "openAI", model: model, on: .day(day))
                XCTAssertFalse(row?.isDated ?? false, "\(model) on \(day)")
            }
        }
    }

    /// The registry (display cost paths) and the provenance table (ledger)
    /// agree entry by entry: order, rates, source, date and window.
    func testRegistryAndProvenanceAgreeIncludingWindows() {
        let snapshot = PricingProvenance.current
        func micro(_ value: Double?) -> Int64? { value.map { Int64(($0 * 1_000_000).rounded()) } }
        for (provider, entries) in [("claude", ModelPricingRegistry.claudeEntries), ("openAI", ModelPricingRegistry.codexEntries)] {
            for (ordinal, entry) in entries.enumerated() {
                for (matcherOrdinal, matcher) in entry.modelMatchers.enumerated() {
                    guard let row = snapshot.rows.first(where: { $0.provider == provider && $0.entryOrdinal == ordinal
                        && $0.matcherOrdinal == matcherOrdinal }) else {
                        XCTFail("\(provider) \(ordinal) \(matcher) has no provenance row"); continue
                    }
                    XCTAssertEqual(row.modelMatcher, matcher)
                    XCTAssertEqual(row.sourceURL, entry.sourceURL, matcher)
                    XCTAssertEqual(row.verifiedDate, entry.lastVerifiedDate, matcher)
                    XCTAssertEqual(row.promotion, entry.promotion, matcher)
                    XCTAssertEqual(row.effectiveFromDay, entry.effectiveFromDay, matcher)
                    XCTAssertEqual(row.effectiveUntilDay, entry.effectiveUntilDay, matcher)
                    if let price = entry.codexPricing {
                        XCTAssertEqual(row.inputRate.microUSDPerMillionTokens, micro(price.inputPerMTok), matcher)
                        XCTAssertEqual(row.outputRate.microUSDPerMillionTokens, micro(price.outputPerMTok), matcher)
                        XCTAssertEqual(row.cacheReadRate?.microUSDPerMillionTokens, micro(price.cachedInputPerMTok), matcher)
                        XCTAssertEqual(row.cacheWriteRate?.microUSDPerMillionTokens, micro(price.cacheWritePerMTok), matcher)
                    }
                    if let price = entry.claudePricing {
                        XCTAssertEqual(row.inputRate.microUSDPerMillionTokens, micro(price.inputPerMTok), matcher)
                        XCTAssertEqual(row.outputRate.microUSDPerMillionTokens, micro(price.outputPerMTok), matcher)
                        XCTAssertEqual(row.cacheReadRate?.microUSDPerMillionTokens, micro(price.cacheReadPerMTok), matcher)
                        XCTAssertEqual(row.cacheWriteRate?.microUSDPerMillionTokens, micro(price.cacheWritePerMTok), matcher)
                    }
                }
            }
        }
        // A window is part of the rate table, so the digests move with it and
        // stay reproducible.
        XCTAssertEqual(PricingProvenance.registryVersion(for: snapshot.rows), snapshot.registryVersion)
        XCTAssertEqual(PricingProvenance.snapshotID(for: snapshot.rows), snapshot.snapshotID)
    }

    func testRegistryDatedLookupMatchesTheLedger() {
        for model in ["gpt-5.6-sol", "gpt-daybreak-blue-latest"] {
            XCTAssertEqual(ModelPricingRegistry.knownCodexPricing(forModel: model, onDay: lastPromotionalDay)?.inputPerMTok, 4)
            XCTAssertEqual(ModelPricingRegistry.knownCodexPricing(forModel: model, onDay: firstListDay)?.inputPerMTok, 5)
            XCTAssertEqual(ModelPricingRegistry.knownCodexPricing(forModel: model, onDay: nil)?.inputPerMTok, 5)
        }
        XCTAssertEqual(ModelPricingRegistry.knownCodexPricing(forModel: "gpt-5.5", onDay: lastPromotionalDay)?.inputPerMTok, 5)
    }

    /// The persisted price list resolves the same dated rows as the build's
    /// table, and the SQL read path prices each stored day at its own rate.
    func testStoredLedgerPricesEachDayAtItsOwnRate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("december-pricing-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("ledger.db").path
        let store = try UsageLedgerStore(path: path)
        try store.registerInstallation(installationID: "december-pricing", machineID: "fixture", createdAtMs: 1)
        var facts: [UsageLedgerFact] = []
        for (index, day) in [lastPromotionalDay, firstListDay].enumerated() {
            let at = Int64(try XCTUnwrap(AccountingCalendar.date(fromDayKey: day)).timeIntervalSince1970 * 1000)
            for (kind, counts) in [("short", short), ("long", long)] {
                facts.append(.init(installationID: "december-pricing", measurementSource: "fixture",
                    sourceEventID: "\(kind)-\(index)", sourceRevision: 1, harness: .hermes, profileID: "\(kind)-\(day)",
                    provider: "openai-codex", model: "gpt-5.6-sol", billingClass: .subscriptionIncluded,
                    quality: .exactSourceRecorded, periodGrain: .day, dayKey: day, counts: counts, money: [],
                    sourceAtMs: at, observedAtMs: at))
            }
        }
        _ = try store.apply(facts: facts)
        try store.recordPricingSnapshot(PricingProvenance.current)
        for model in ["gpt-5.6-sol", "gpt-daybreak-blue-latest", "gpt-5.6-codex"] {
            for date in [UsagePricingDate.day(lastPromotionalDay), .day(firstListDay), .current, .unknown] {
                XCTAssertEqual(try store.pricingEntry(provider: "openAI", model: model, on: date),
                               PricingProvenance.current.entry(provider: "openAI", model: model, on: date), "\(model) \(date)")
            }
        }
        store.close()
        let reader = try UsageLedgerStore.openReadOnly(path: path)
        defer { reader.close() }
        let result = try reader.query(.init(periodFrom: lastPromotionalDay, periodTo: firstListDay,
                                            measurementSources: ["fixture"]), grouping: [.profile], limit: 10)
        let expected: [String: Int64] = [
            "short-\(lastPromotionalDay)": 670_000, "short-\(firstListDay)": 887_500,
            "long-\(lastPromotionalDay)": 2_840_000, "long-\(firstListDay)": 3_625_000,
        ]
        for (profile, value) in expected {
            let aggregate = try XCTUnwrap(result.aggregates.first { $0.groupKey == [profile] }, profile)
            XCTAssertEqual(aggregate.money.subscriptionAPIEquivalent.value, value, profile)
            XCTAssertTrue(aggregate.pricingGaps.isEmpty, profile)
        }
    }

    /// The CLI planner (Codex/Claude Code transcripts) prices a bucket on
    /// its own day.
    func testCLIPlannerPricesABucketOnItsDay() {
        var delta = CLILedgerBucketDelta()
        delta.input = 200_000
        delta.output = 10_000
        let promo = CLILedgerPlanner.apiEquivalent(lane: .codexCLI, model: "gpt-5.6-sol", delta: delta,
                                                   pricing: PricingProvenance.current, on: .day(lastPromotionalDay))
        let list = CLILedgerPlanner.apiEquivalent(lane: .codexCLI, model: "gpt-5.6-sol", delta: delta,
                                                  pricing: PricingProvenance.current, on: .day(firstListDay))
        XCTAssertEqual(promo?.value, 1_000_000, "200K × 4 + 10K × 20")
        XCTAssertEqual(list?.value, 1_300_000, "200K × 5 + 10K × 30")
        XCTAssertNil(CLILedgerPlanner.apiEquivalent(lane: .codexCLI, model: "gpt-5.6-sol", delta: delta,
                                                    pricing: PricingProvenance.current, on: .unknown))
    }
}
