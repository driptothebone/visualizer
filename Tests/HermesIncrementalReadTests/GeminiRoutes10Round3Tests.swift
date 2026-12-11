import XCTest
@testable import ClaudeVisualizerCore

/// Issue #10 (PR #13, review 3). A Hermes custom provider on Google's
/// OpenAI-compatible Gemini endpoint is an API-key route. The released app
/// (v1.5.38) stored it as metered under its own route id with Hermes' price
/// estimate, and a saved budget counts it. This head bills it exactly the same
/// way; only a call with no reported cost gains a list-price equivalent, which
/// is never spend. Plan sign-ins and ambiguous usage are not turned into spend.
/// Runs in the macOS CI target.
final class GeminiRoutes10Round3Tests: XCTestCase {
    private static let observedAtMs: Int64 = 1_796_900_000_000
    private static let compatHost = "https://generativelanguage.googleapis.com/v1beta/openai"
    private static let nativeHost = "https://generativelanguage.googleapis.com/v1beta"
    private static let hostID = "generativelanguage.googleapis.com"
    private static let spendKinds: Set<MoneyKind> = [.estimatedAPI, .actualAPI]
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    /// One Hermes sweep holding one cumulative per-model row of a session:
    /// `calls` Neon calls of 10,000 input + 2,000 output tokens each ($0.06 at
    /// list price), with Hermes' own estimate `costPerCall` per call, or none.
    private func sweep(provider: String, baseURL: String, calls: Int64, costPerCall: Int64?,
                       billingMode: String = "", costStatus: String? = "estimated",
                       costSource: String? = "official_docs_snapshot") -> HermesLedgerSweep {
        let observedAt = Self.observedAtMs + calls * 600_000
        let row = HermesLedgerModelObservation(
            profileID: "fixture", sessionID: "gsession", model: "gemini-4-neon",
            billingProvider: provider, billingBaseURL: baseURL, billingMode: billingMode, task: "",
            apiCallCount: calls, inputTokens: 10_000 * calls, outputTokens: 2_000 * calls,
            cacheReadTokens: 0, cacheWriteTokens: 0, reasoningTokens: 0,
            estimatedCostMicroUSD: costPerCall.map { $0 * calls }, actualCostMicroUSD: nil,
            costStatus: costPerCall == nil ? nil : costStatus, costSource: costPerCall == nil ? nil : costSource,
            firstSeenMs: Self.observedAtMs - 600_000, lastSeenMs: observedAt - 60_000
        )
        return HermesLedgerSweep(
            profileID: "fixture", origin: .fresh, observedAtMs: observedAt,
            schemaEpoch: "epoch", modelSchemaEpoch: "model-epoch", sessions: [], modelRows: [row], warnings: []
        )
    }

    private func facts(provider: String, baseURL: String, costPerCall: Int64?, billingMode: String = "",
                       costStatus: String? = "estimated", costSource: String? = "official_docs_snapshot") throws -> [UsageLedgerFact] {
        try HermesLedgerIngestion.plan(
            sweep: sweep(provider: provider, baseURL: baseURL, calls: 1, costPerCall: costPerCall,
                         billingMode: billingMode, costStatus: costStatus, costSource: costSource),
            installationID: "local", attributesFirstObservation: true,
            cursorLookup: { _ in nil }, factLookup: { _ in nil }
        ).facts
    }

    /// Plans one sweep against the ledger's own baselines and commits it the
    /// way `HermesLedgerIngestion.ingest` does (one transaction, hourly rows).
    private func ingest(_ sweep: HermesLedgerSweep, into store: UsageLedgerStore) throws {
        let plan = try HermesLedgerIngestion.plan(
            sweep: sweep, installationID: "local", attributesFirstObservation: true,
            cursorLookup: { try store.cursor(adapterID: HermesLedgerCursorKey.adapterID, cursorID: $0) },
            factLookup: { identity in
                try store.factState(installationID: "local", measurementSource: identity.measurementSource,
                                    sourceEventID: identity.sourceEventID, grain: identity.grain)
            }
        )
        _ = try store.apply(facts: plan.facts, cursors: plan.cursors, coverageEvents: plan.coverage, hours: .atSourceInstant)
    }

    private func spend(_ facts: [UsageLedgerFact]) -> [UsageLedgerMoneyAmount] {
        facts.flatMap(\.money).filter { Self.spendKinds.contains($0.kind) }
    }

    // MARK: The route

    func testTheCompatibilityRouteIsBilledAsTheReleaseBilledIt() throws {
        // Stock Hermes names a custom provider `custom` (the route id is then
        // the host) or by its own name; both were metered in v1.5.38.
        for (provider, routeID) in [("custom", Self.hostID), ("my-gemini", "my-gemini")] {
            let route = UsageBillingRouteRules.route(provider: provider, baseURL: Self.compatHost)
            XCTAssertEqual(route.billingClass, .meteredAPI, provider)
            XCTAssertEqual(route.providerID, routeID, "a saved budget on \(routeID) keeps matching")

            // Hermes' own estimate stays as the release stored it: estimated
            // API money, with no list-price amount beside it.
            let reported = try facts(provider: provider, baseURL: Self.compatHost, costPerCall: 60_000)
            XCTAssertEqual(reported.map(\.provider), [routeID], provider)
            XCTAssertEqual(reported.map(\.billingClass), [.meteredAPI], provider)
            XCTAssertEqual(reported.flatMap(\.money).map(\.kind), [.estimatedAPI], provider)
            XCTAssertEqual(reported.flatMap(\.money).map(\.amount.value), [60_000], provider)
            XCTAssertTrue(reported.allSatisfy { $0.pricingSnapshotID == nil }, provider)

            // No reported cost: the list price fills in, as an equivalent only.
            let unreported = try facts(provider: provider, baseURL: Self.compatHost, costPerCall: nil)
            XCTAssertEqual(unreported.map(\.billingClass), [.meteredAPI], provider)
            XCTAssertEqual(spend(unreported), [], provider)
            XCTAssertEqual(unreported.flatMap(\.money).map(\.kind), [.subscriptionAPIEquivalent], provider)
            XCTAssertEqual(unreported.flatMap(\.money).map(\.amount.value), [60_000], provider)
        }
    }

    func testPlanAndAmbiguousUsageIsStillNeverSpend() throws {
        // A plan sign-in is never an API-key route, whatever the path.
        for provider in ["google-ai-ultra", "google-account", "solstice", "solstice-oauth"] {
            for host in [Self.compatHost, Self.nativeHost] {
                let route = UsageBillingRouteRules.route(provider: provider, baseURL: host, billingMode: "subscription_included")
                XCTAssertEqual(route.billingClass, .unknown, "\(provider) \(host)")
                XCTAssertNil(route.pricingLane, "\(provider) \(host)")
                let included = try facts(provider: provider, baseURL: host, costPerCall: 60_000,
                                         billingMode: "subscription_included", costStatus: "included", costSource: "none")
                XCTAssertEqual(spend(included), [], "\(provider) \(host)")
            }
        }
        // A custom or unknown provider on the native path stays unknown.
        for provider in ["custom", "my-gemini"] {
            let route = UsageBillingRouteRules.route(provider: provider, baseURL: Self.nativeHost)
            XCTAssertEqual(route.billingClass, .unknown, provider)
            XCTAssertNil(route.pricingLane, provider)
        }
    }

    // MARK: Release to head: a saved budget across the upgrade

    func testASavedCompatibilityRouteBudgetStillCountsBothCallsAfterTheUpgrade() throws {
        for (provider, routeID) in [("custom", Self.hostID), ("my-gemini", "my-gemini")] {
            let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
                .resolvingSymlinksInPath().appendingPathComponent("vz10r3-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            roots.append(root)
            let ledgerPath = root.appendingPathComponent("usage-ledger.db").path
            let store = try UsageLedgerStore(path: ledgerPath)
            defer { store.close() }
            _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "machine", createdAtMs: 1)

            // Before the upgrade: the first call, stored exactly as the v1.5.38
            // planner stores it (metered, this route id, Hermes' own estimate).
            try ingest(sweep(provider: provider, baseURL: Self.compatHost, calls: 1, costPerCall: 60_000), into: store)
            let now = Date(timeIntervalSince1970: TimeInterval(Self.observedAtMs + 3_600_000) / 1000)
            let filter = UsageLedgerFilter(periodFrom: AccountingCalendar.dayKey(for: now), periodTo: AccountingCalendar.dayKey(for: now),
                                           measurementSources: HermesLedgerMeasurementSource.all)
            let released = try store.query(filter, grouping: [.provider, .billingClass], limit: 100).aggregates
            XCTAssertEqual(released.map(\.groupKey), [[routeID, BillingClass.meteredAPI.rawValue]], provider)
            XCTAssertEqual(released.first?.money.estimatedAPI.value, 60_000, provider)
            XCTAssertEqual(released.first?.money.subscriptionAPIEquivalent.value, 0, provider)

            // The budget, saved and read back through the budget store.
            let budgetURL = root.appendingPathComponent(UsageProviderBudgetStore.fileName)
            try UsageProviderBudgetStore.write(
                try UsageProviderBudgetSettings().replacing(providerRouteID: routeID, monthlyLimitMicroUSD: 10_000_000), to: budgetURL)
            let budgets = try XCTUnwrap(UsageProviderBudgetStore.load(from: budgetURL).settings).budgets

            // The API-only monthly report and budget match the app reads.
            func apiReport() throws -> (rows: [UsageReportRow], matches: [UsageReportsPresentation.BudgetRow]) {
                let source = UsageReportLedgerSource(ledgerPath: ledgerPath, measurementSources: HermesLedgerMeasurementSource.all,
                                                     billing: UsageBillingSelection(scope: .api, includesUnknownBucket: false))
                let model = try source.readModel(scope: .local(installation: UsageReportScopeToken.token(from: "installation:machine")),
                                                 period: try XCTUnwrap(UsageReportPeriod.containing(now, grain: .month)), now: now)
                let rows = model.sections.first { $0.dimension == .provider }?.rows ?? []
                return (rows, UsageReportsPresentation.budgetRows(budgets: budgets, providerRows: rows))
            }
            let before = try apiReport()
            XCTAssertEqual(before.rows.map(\.key), [routeID], provider)
            XCTAssertEqual(before.rows.first?.totals.apiCalls, 1, provider)
            XCTAssertEqual(before.rows.first?.totals.moneyByKind[.estimatedAPI]?.value, 60_000, provider)
            XCTAssertEqual(before.matches.map(\.providerRouteID), [routeID], provider)

            // After the upgrade: a second message in the same session.
            try ingest(sweep(provider: provider, baseURL: Self.compatHost, calls: 2, costPerCall: 60_000), into: store)
            let after = try apiReport()
            XCTAssertEqual(after.rows.map(\.key), [routeID], "the API report still shows the route: \(provider)")
            XCTAssertEqual(after.rows.first?.totals.apiCalls, 2, "both calls: \(provider)")
            XCTAssertEqual(after.rows.first?.totals.moneyByKind[.estimatedAPI]?.value, 120_000, provider)
            XCTAssertEqual(after.rows.first?.totals.moneyByKind[.subscriptionAPIEquivalent]?.value ?? 0, 0, provider)
            XCTAssertEqual(after.matches.map(\.providerRouteID), [routeID], "one budget match: \(provider)")
        }
    }

    // MARK: A history rebuild

    func testAStoredHostRouteFactKeepsItsClassAndMoneyInARebuild() throws {
        // v1.5.38 stored a `custom` provider on the Gemini API host under the
        // host's id. The stored fact has no endpoint path, so a rebuild that
        // cannot re-derive it leaves it as stored.
        let stored = try facts(provider: "custom", baseURL: Self.compatHost, costPerCall: 60_000)[0]
        XCTAssertEqual(stored.provider, Self.hostID)
        let moved = HermesLedgerHistoryPlanner.rehomed(stored, localInstallationID: "local")
        XCTAssertNil(moved.fact)
        XCTAssertNil(moved.deleted)
        let elsewhere = try XCTUnwrap(HermesLedgerHistoryPlanner.rehomed(stored, localInstallationID: "other").fact)
        XCTAssertEqual(elsewhere.billingClass, .meteredAPI)
        XCTAssertEqual(elsewhere.money, stored.money)
    }
}
