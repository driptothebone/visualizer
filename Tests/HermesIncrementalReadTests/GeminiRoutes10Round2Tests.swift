import XCTest
@testable import ClaudeVisualizerCore

/// Issue #10 (PR #13, review 2). Visualizer cannot know whether a Gemini API
/// key is on Google's paid or free tier, so its own list-price estimate on the
/// Gemini API-key route is an API-price equivalent, never pay-per-use spend.
/// The route keeps the ids earlier releases stored (`gemini`, `google`, ...),
/// so a saved budget keeps matching, and an amount Hermes itself reported keeps
/// the meaning it had before. Runs in the macOS CI target.
final class GeminiRoutes10Round2Tests: XCTestCase {
    private static let observedAtMs: Int64 = 1_796_900_000_000
    private static let studioHost = "https://generativelanguage.googleapis.com/v1beta"
    private static let vertexHost = "https://aiplatform.googleapis.com/v1"
    private static let spendKinds: Set<MoneyKind> = [.estimatedAPI, .actualAPI]
    private static let million = UsageLedgerCounts(totalTokens: 2_000_000, inputTokens: 1_000_000, cacheReadTokens: 0,
                                                   cacheWriteTokens: 0, outputTokens: 1_000_000, apiCallCount: 3)
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    /// The facts the Hermes planner writes for one new per-model row
    /// (1M input + 1M output tokens over 3 calls).
    private func hermesFacts(provider: String = "gemini", baseURL: String = studioHost, model: String = "gemini-4-neon",
                             cost: Int64? = nil, costStatus: String? = nil, costSource: String? = nil) throws -> [UsageLedgerFact] {
        let row = HermesLedgerModelObservation(
            profileID: "fixture", sessionID: "gsession", model: model,
            billingProvider: provider, billingBaseURL: baseURL, billingMode: "", task: "",
            apiCallCount: 3, inputTokens: 1_000_000, outputTokens: 1_000_000,
            cacheReadTokens: 0, cacheWriteTokens: 0, reasoningTokens: 0,
            estimatedCostMicroUSD: cost, actualCostMicroUSD: nil, costStatus: costStatus, costSource: costSource,
            firstSeenMs: Self.observedAtMs - 600_000, lastSeenMs: Self.observedAtMs - 60_000
        )
        let sweep = HermesLedgerSweep(
            profileID: "fixture", origin: .fresh, observedAtMs: Self.observedAtMs,
            schemaEpoch: "epoch", modelSchemaEpoch: "model-epoch", sessions: [], modelRows: [row], warnings: []
        )
        return try HermesLedgerIngestion.plan(
            sweep: sweep, installationID: "local", attributesFirstObservation: true,
            cursorLookup: { _ in nil }, factLookup: { _ in nil }
        ).facts
    }

    private func spend(_ facts: [UsageLedgerFact]) -> [UsageLedgerMoneyAmount] {
        facts.flatMap(\.money).filter { Self.spendKinds.contains($0.kind) }
    }

    // MARK: Finding 1: a free-tier key on the Gemini API-key profile

    func testTheGeminiListPriceIsAnEquivalentNeverSpend() throws {
        // Free-eligible Flash-Lite (the reviewed case) and paid-only Neon are
        // treated alike: the tier is unknowable, so neither becomes spend.
        for (model, price) in [("gemini-2.5-flash-lite", Int64(500_000)), ("gemini-4-neon", Int64(18_000_000))] {
            let facts = try hermesFacts(model: model)
            XCTAssertFalse(facts.isEmpty, model)
            XCTAssertTrue(facts.allSatisfy { $0.billingClass == .meteredAPI }, model)
            XCTAssertEqual(spend(facts), [], model)
            XCTAssertEqual(facts.flatMap(\.money).map(\.kind), [.subscriptionAPIEquivalent], model)
            XCTAssertEqual(facts.flatMap(\.money).map(\.amount.value).reduce(0, +), price, model)
            XCTAssertTrue(facts.allSatisfy { $0.pricingSnapshotID != nil }, model)
            // The read-time resolver adds no spend for the stored fact either.
            XCTAssertNil(UsagePricingResolution.estimate(provider: "gemini", billing: .meteredAPI, model: model,
                                                         counts: Self.million), model)
        }
        // A recorded zero never becomes spend.
        let zero = try hermesFacts(model: "gemini-2.5-flash-lite", cost: 0, costStatus: "estimated",
                                   costSource: "official_docs_snapshot")
        XCTAssertEqual(spend(zero), [])
        // Vertex Express through the same profile keeps the release route
        // (metered `gemini`, no price lane) and gets no list price.
        let vertex = try hermesFacts(baseURL: Self.vertexHost)
        XCTAssertEqual(vertex.map(\.provider), ["gemini"])
        XCTAssertEqual(vertex.flatMap(\.money), [])
        XCTAssertNil(UsageBillingRouteRules.route(provider: "gemini", baseURL: Self.vertexHost).pricingLane)
    }

    func testAnAmountHermesReportedKeepsItsReleaseMeaningAndIsNeverDoubled() throws {
        // Earlier releases booked a reported amount on this metered route as
        // estimated API spend; budgets saved on `gemini` read it. Unchanged,
        // and no list-price equivalent is added beside it.
        let reported = try hermesFacts(cost: 2_000_000, costStatus: "estimated", costSource: "official_docs_snapshot")
        XCTAssertEqual(reported.flatMap(\.money).map(\.kind), [.estimatedAPI])
        XCTAssertEqual(reported.flatMap(\.money).map(\.amount.value), [2_000_000])
        XCTAssertTrue(reported.allSatisfy { $0.pricingSnapshotID == nil })

        let combined = UsageRouteMoney.combine(
            source: [UsageLedgerMoneyAmount(kind: .estimatedAPI, amount: try MicroUSD(2_000_000))],
            estimate: UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(18_000_000))
        )
        XCTAssertEqual(combined.money.map(\.kind), [.estimatedAPI])
        XCTAssertFalse(combined.estimateApplied)
    }

    // MARK: Finding 2: the day's equivalent is recomputed, never frozen

    func testTheDaysEquivalentIsReplacedOnTheNextTick() throws {
        let kind = UsageRouteMoney.estimateKind(billingClass: .meteredAPI, pricingLane: UsageBillingRouteRules.googlePricingLane)
        XCTAssertEqual(kind, .subscriptionAPIEquivalent)
        XCTAssertEqual(UsageRouteMoney.estimateKind(billingClass: .meteredAPI, pricingLane: "openAI"), .estimatedAPI)
        let accrued = HermesLedgerIngestion.accruedMoney(
            stored: [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(10))],
            storedEstimateKind: kind,
            tick: nil,
            visualizer: UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(25))
        )
        XCTAssertEqual(accrued.money.map(\.amount.value), [25], "replaced, not frozen at 10 or summed to 35")
        XCTAssertTrue(accrued.estimateApplied)
    }

    // MARK: Finding 3: route ids stay as earlier releases stored them

    func testRouteIdsStayAsEarlierReleasesStoredThem() {
        for provider in ["gemini", "google", "google-gemini", "google-ai-studio"] {
            let route = UsageBillingRouteRules.route(provider: provider, baseURL: Self.studioHost)
            XCTAssertEqual(route.billingClass, .meteredAPI, provider)
            XCTAssertEqual(route.providerID, provider, "a saved budget on \(provider) keeps matching")
            XCTAssertEqual(route.pricingLane, UsageBillingRouteRules.googlePricingLane, provider)
            XCTAssertTrue(UsageBillingRouteRules.isEquivalentOnly(billingClass: route.billingClass, pricingLane: route.pricingLane))
        }
        // Vertex AI keeps the general public-host rule.
        let vertex = UsageBillingRouteRules.route(provider: "vertex", baseURL: "https://europe-west4-aiplatform.googleapis.com/v1")
        XCTAssertEqual(vertex.billingClass, .meteredAPI)
        XCTAssertEqual(vertex.providerID, "vertex")
        XCTAssertNil(vertex.pricingLane)
        // No new route ids exist.
        for id in ["google-ai-studio-api", "google-vertex-api"] {
            XCTAssertEqual(UsageBillingRouteRules.displayName(providerID: id), id)
        }
    }

    // MARK: The ledger and the hourly chart

    func testTheLedgerShowsAnEquivalentAndNoPayPerUse() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
            .resolvingSymlinksInPath().appendingPathComponent("vz10r2-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        roots.append(root)
        let store = try UsageLedgerStore(path: root.appendingPathComponent("usage-ledger.db").path)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "machine", createdAtMs: 1)
        let facts = try hermesFacts()
        _ = try store.apply(facts: facts)

        let day = try XCTUnwrap(facts.first?.dayKey)
        let filter = UsageLedgerFilter(periodFrom: day, periodTo: day,
                                       measurementSources: [HermesLedgerMeasurementSource.sessionModelUsage])
        let rows = try store.query(filter, grouping: [.provider], limit: 100).aggregates
        let gemini = try XCTUnwrap(rows.first { $0.groupKey.first == "gemini" })
        XCTAssertEqual(gemini.money.subscriptionAPIEquivalent.value, 18_000_000)
        XCTAssertEqual(gemini.money.estimatedAPI.value, 0)
        XCTAssertEqual(gemini.money.actualAPI.value, 0)
        XCTAssertEqual(gemini.pricingGaps, [:])

        // The hourly chart reads stored money: an API price, no pay-per-use.
        let figures = UsageLedgerHourly.Figures(counts: facts[0].counts, money: facts[0].money, billing: .meteredAPI)
        XCTAssertEqual(figures.apiPrice, 18_000_000)
        XCTAssertEqual(figures.payPerUse, 0)
        XCTAssertEqual(figures.payPerUseEstimated, 0)
    }
}
