import XCTest
import ClaudeVisualizerCore

/// Issue #10 (PR #13, review 1): where Gemini usage may become pay-per-use
/// spend. Google serves its Gemini API-key path and plan sign-ins from one
/// host, a Google provider name alone proves no paid tier, and usage an earlier
/// release recorded must never be repriced at AI Studio rates. Public Core API
/// only, so it runs in the macOS CI target and on Linux, and it also builds on
/// the head before the fix.
final class GeminiRoutes10Round1Tests: XCTestCase {
    private static let observedAtMs: Int64 = 1_796_900_000_000
    private static let studioHost = "https://generativelanguage.googleapis.com/v1beta"
    private static let vertexHost = "https://aiplatform.googleapis.com/v1"
    /// The kinds that count as pay-per-use spend.
    private static let spendKinds: Set<MoneyKind> = [.estimatedAPI, .actualAPI]
    private static let million = UsageLedgerCounts(totalTokens: 2_000_000, inputTokens: 1_000_000, cacheReadTokens: 0,
                                                   cacheWriteTokens: 0, outputTokens: 1_000_000, apiCallCount: 3)
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    // MARK: Fixtures

    /// The facts the Hermes planner writes for one new per-model row
    /// (gemini-4-neon, 1M input + 1M output tokens over 3 calls).
    private func hermesFacts(provider: String, baseURL: String, billingMode: String, cost: Int64? = nil,
                             costStatus: String? = nil, costSource: String? = nil) throws -> [UsageLedgerFact] {
        let row = HermesLedgerModelObservation(
            profileID: "fixture", sessionID: "gsession", model: "gemini-4-neon",
            billingProvider: provider, billingBaseURL: baseURL, billingMode: billingMode, task: "",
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

    /// The facts the OpenCode planner writes for one assistant message
    /// (gemini-4-hydrogen, 1M input + 1M output tokens).
    private func openCodeFacts(provider: String, cost: Int64?) throws -> [UsageLedgerFact] {
        let created = Self.observedAtMs - 120_000
        let day = AccountingCalendar.dayKey(forMs: created)
        let metadata = OpenCodeMessageMetadata(
            providerID: provider, modelID: "gemini-4-hydrogen", input: 1_000_000, output: 1_000_000, reasoning: 0,
            cacheRead: 0, cacheWrite: 0, reportedTotal: 2_000_000, costMicroUSD: cost, hasTokens: true
        )
        let sweep = OpenCodeLedgerSweep(
            origin: .fresh, observedAtMs: Self.observedAtMs, databaseFingerprint: "fixture",
            fromDayKey: day, throughDayKey: day,
            sessions: [OpenCodeLedgerSessionObservation(sessionID: "ses_fixture")],
            messages: [OpenCodeLedgerMessageObservation(sessionID: "ses_fixture", messageID: "msg_fixture",
                                                        createdAtMs: created, parse: .usage(metadata))]
        )
        return try OpenCodeLedgerIngestion.plan(sweep: sweep, installationID: "local", factLookup: { _, _ in nil }).facts
    }

    private func spend(_ facts: [UsageLedgerFact]) -> [UsageLedgerMoneyAmount] {
        facts.flatMap(\.money).filter { Self.spendKinds.contains($0.kind) }
    }

    // MARK: Finding 1: a plan sign-in on the shared host

    func testAPlanSignInOnTheSharedGeminiHostIsNeverPayPerUse() throws {
        // Control: Hermes' Gemini API-key profile on the same host is the
        // paid AI Studio route, priced from the list (proves facts are planned).
        let paid = try hermesFacts(provider: "gemini", baseURL: Self.studioHost, billingMode: "official_docs_snapshot")
        XCTAssertFalse(paid.isEmpty)
        XCTAssertTrue(paid.allSatisfy { $0.billingClass == .meteredAPI })
        XCTAssertEqual(spend(paid).map(\.amount.value).reduce(0, +), 18_000_000)

        // Hermes' Google AI Ultra plan (stock plugin id and its aliases), the
        // in-tree `solstice` plan, and a custom provider on the same host.
        for provider in ["google-ai-ultra", "google-account", "solstice", "solstice-oauth", "custom", "my-gemini-proxy"] {
            let route = UsageBillingRouteRules.route(provider: provider, baseURL: Self.studioHost, billingMode: "subscription_included")
            XCTAssertNotEqual(route.billingClass, .meteredAPI, provider)
            XCTAssertNil(route.pricingLane, provider)

            // The reviewed case: an included observation with a zero cost.
            let included = try hermesFacts(provider: provider, baseURL: Self.studioHost, billingMode: "subscription_included",
                                           cost: 0, costStatus: "included", costSource: "none")
            XCTAssertFalse(included.isEmpty, provider)
            XCTAssertFalse(included.contains { $0.billingClass == .meteredAPI }, provider)
            XCTAssertEqual(spend(included), [], provider)
            XCTAssertTrue(included.allSatisfy { $0.pricingSnapshotID == nil }, "no list-price estimate: \(provider)")

            // A reported included amount stays an API-price equivalent, never spend.
            let reported = try hermesFacts(provider: provider, baseURL: Self.studioHost, billingMode: "subscription_included",
                                           cost: 5_000_000, costStatus: "included", costSource: "none")
            XCTAssertEqual(spend(reported), [], provider)
            XCTAssertEqual(reported.flatMap(\.money).map(\.kind), [.subscriptionAPIEquivalent], provider)
        }
    }

    // MARK: Finding 2: usage recorded by an earlier release

    /// A ledger fact exactly as the release before #10 wrote a Hermes Gemini
    /// API-key call on EITHER Google host (AI Studio or Vertex Express): the
    /// bare provider id, metered, no amount (Hermes reported none).
    private func releaseFact(provider: String) -> UsageLedgerFact {
        let day = "2026-12-01"
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.addingTimeInterval(43_200).timeIntervalSince1970 * 1000)
        return UsageLedgerFact(
            installationID: "local", measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
            sourceEventID: "release-\(provider)", sourceRevision: 1, harness: UsageHarness(rawValue: "hermes")!,
            profileID: "fixture", childSessionID: "rsession-\(provider)", provider: provider, model: "gemini-4-neon",
            billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
            counts: Self.million, money: [], sourceAtMs: at, observedAtMs: at
        )
    }

    /// Ids the release stored for Gemini and Vertex calls (Hermes profile
    /// names and aliases, OpenCode's ids).
    private static let releaseProviders = ["gemini", "google", "google-gemini", "google-ai-studio",
                                           "vertex", "vertex-ai", "google-vertex"]

    func testUsageAnEarlierReleaseRecordedIsNeverRepricedAtAIStudioRates() throws {
        for provider in Self.releaseProviders {
            // The read-time resolver the ledger SQL calls (`vis_pricing_*`).
            XCTAssertNil(UsagePricingResolution.estimate(provider: provider, billing: .meteredAPI,
                                                         model: "gemini-4-neon", counts: Self.million), provider)
            XCTAssertNil(UsagePricingResolution.apiEquivalent(provider: provider, billing: .meteredAPI,
                                                              model: "gemini-4-neon", counts: Self.million), provider)
            XCTAssertEqual(UsagePricingResolution.gap(provider: provider, billing: .meteredAPI,
                                                      model: "gemini-4-neon", counts: Self.million), .rateMissing, provider)

            // The history rebuild's re-classification of a fact it cannot
            // re-derive from a source row.
            let fact = releaseFact(provider: provider)
            let rehomed = HermesLedgerHistoryPlanner.rehomed(fact, localInstallationID: "local").fact ?? fact
            XCTAssertEqual(spend([rehomed]), [], provider)
            XCTAssertNil(rehomed.pricingSnapshotID, provider)
        }
    }

    func testAReleaseLedgerReadsNoAIStudioSpendForItsGeminiFacts() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
            .resolvingSymlinksInPath().appendingPathComponent("vz10r1-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        roots.append(root)
        let store = try UsageLedgerStore(path: root.appendingPathComponent("usage-ledger.db").path)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "machine", createdAtMs: 1)
        // Control: a fresh host-proven AI Studio fact as this head records it.
        let studioRoute = UsageBillingRouteRules.route(provider: "gemini", baseURL: Self.studioHost)
        var control = releaseFact(provider: studioRoute.providerID)
        control.sourceEventID = "fresh-studio"
        _ = try store.apply(facts: Self.releaseProviders.map(releaseFact(provider:)) + [control])

        let filter = UsageLedgerFilter(periodFrom: "2026-12-01", periodTo: "2026-12-01",
                                       measurementSources: [HermesLedgerMeasurementSource.sessionModelUsage])
        let rows = try store.query(filter, grouping: [.provider], limit: 100).aggregates
        var byProvider: [String: UsageLedgerAggregate] = [:]
        for row in rows { byProvider[(row.groupKey.first ?? nil) ?? ""] = row }
        XCTAssertEqual(byProvider[studioRoute.providerID]?.money.estimatedAPI.value, 18_000_000, "control: AI Studio is priced")
        for provider in Self.releaseProviders {
            XCTAssertEqual(byProvider[provider]?.factCount, 1, provider)
            XCTAssertEqual(byProvider[provider]?.money.estimatedAPI.value, 0, provider)
            XCTAssertEqual(byProvider[provider]?.money.actualAPI.value, 0, provider)
            XCTAssertEqual(byProvider[provider]?.pricingGaps, [UsagePricingResolution.Gap.rateMissing.rawValue: 1], provider)
        }
    }

    // MARK: Finding 3: a Google provider name is not a paid tier

    func testOpenCodesGoogleProvidersAreNeverPaidTierEvidence() throws {
        for provider in ["google", "google-vertex"] {
            // A recorded zero (a free-tier key) stays zero.
            let zero = try openCodeFacts(provider: provider, cost: 0)
            XCTAssertEqual(zero.count, 1, provider)
            XCTAssertNotEqual(zero.first?.billingClass, .meteredAPI, provider)
            XCTAssertEqual(zero.first?.money, [], "a recorded zero never becomes a paid-tier estimate: \(provider)")
            XCTAssertNil(zero.first?.pricingSnapshotID, provider)

            // OpenCode's catalogue amount keeps its reported semantics.
            let catalogue = try openCodeFacts(provider: provider, cost: 9_000_000)
            XCTAssertEqual(catalogue.count, 1, provider)
            XCTAssertNotEqual(catalogue.first?.billingClass, .meteredAPI, provider)
            XCTAssertEqual(catalogue.first?.money.map(\.kind), [.sourceReportedUnknown], provider)
            XCTAssertEqual(spend(catalogue), [], provider)
        }
        // A Google provider name with no endpoint is no route evidence for any tool.
        for provider in ["google", "gemini", "google-gemini", "google-ai-studio", "vertex", "google-vertex"] {
            let route = UsageBillingRouteRules.route(provider: provider, baseURL: nil)
            XCTAssertEqual(route.billingClass, .unknown, provider)
            XCTAssertNil(route.pricingLane, provider)
        }
    }
}
