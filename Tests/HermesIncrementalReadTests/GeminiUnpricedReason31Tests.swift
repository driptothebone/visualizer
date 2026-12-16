import XCTest
@_spi(LedgerOracle) import ClaudeVisualizerCore
import VisualizerTestSupport

/// Issue #31: a Gemini model the price list deliberately leaves unpriced (a
/// dated Flash id, an Antigravity orchestrator id) says why in the usage
/// report, instead of only the generic "no verified price" gap. The ledger's
/// gap stays `rateMissing`; only the report's text gains the catalogue's
/// reason. Runs in the macOS CI target and on Linux.
final class GeminiUnpricedReason31Tests: XCTestCase {
    private static let day = "2026-12-01"
    private static let counts = UsageLedgerCounts(totalTokens: 12_000, inputTokens: 10_000, cacheReadTokens: 0,
                                                  cacheWriteTokens: 0, outputTokens: 2_000, apiCallCount: 1)

    func testTheGapItselfStaysRateMissing() {
        for model in ["gemini-3.8-flash", "gemini-3.6-flash-high", "gemini-pro-orchestrator-neon", "unpriced-model", "gemini-4-neon"] {
            XCTAssertEqual(UsagePricingResolution.gap(provider: "gemini", billing: .meteredAPI, model: model, counts: Self.counts),
                           .rateMissing, model)
        }
    }

    func testTheExplanationNamesTheCataloguesReasonForThatModel() {
        let generic = UsagePricingResolution.Gap.rateMissing.explanation
        XCTAssertEqual(UsagePricingResolution.Gap.rateMissing.explanation(forModel: "gemini-3.8-flash"),
                       generic + " — List price changes on 2027-01-01")
        XCTAssertEqual(UsagePricingResolution.Gap.rateMissing.explanation(forModel: "google/gemini-3.6-flash-low"),
                       generic + " — List price changes on 2027-01-01")
        XCTAssertEqual(UsagePricingResolution.Gap.rateMissing.explanation(forModel: "gemini-pro-orchestrator-neon"),
                       generic + " — Antigravity routing model: Google publishes no price for it")
        // Any other model, and any other gap, keeps the generic text.
        XCTAssertEqual(UsagePricingResolution.Gap.rateMissing.explanation(forModel: "gemini-4-neon"), generic)
        XCTAssertEqual(UsagePricingResolution.Gap.rateMissing.explanation(forModel: "unpriced-model"), generic)
        for gap in UsagePricingResolution.Gap.allCases where gap != .rateMissing {
            XCTAssertEqual(gap.explanation(forModel: "gemini-3.8-flash"), gap.explanation, gap.rawValue)
        }
    }

    private func fact(_ id: String, _ model: String, billing: BillingClass = .meteredAPI,
                      counts: UsageLedgerCounts = GeminiUnpricedReason31Tests.counts,
                      money: [UsageLedgerMoneyAmount] = [], day: String = GeminiUnpricedReason31Tests.day) -> UsageLedgerFact {
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
        return .init(installationID: "fixture", measurementSource: "fixture", sourceEventID: id, sourceRevision: 1,
                     harness: UsageHarness(rawValue: "hermes")!, provider: "gemini", model: model,
                     billingClass: billing, quality: .exactSourceRecorded,
                     periodGrain: .day, dayKey: day, counts: counts, money: money, sourceAtMs: at, observedAtMs: at)
    }

    private func withLedger(_ facts: [UsageLedgerFact], check: (String, IsolatedDefaults, Date) throws -> Void) throws {
        let scratch = IsolatedDefaults("gemini-report")
        defer { scratch.remove() }
        try UsageLedgerRollupControl.$settings.withValue(.init(scratch.defaults)) {
            let path = scratch.folder.appendingPathComponent("ledger.db").path
            let store = try UsageLedgerStore(path: path, selfHostedDefaults: scratch.defaults)
            try store.registerInstallation(installationID: "fixture", machineID: "fixture-machine", createdAtMs: 1)
            _ = try store.apply(facts: facts)
            store.close()
            try check(path, scratch, XCTUnwrap(AccountingCalendar.date(fromDayKey: Self.day)))
        }
    }

    func testNativeReportModelRowsExplainOnlyInScopeMissingRates() throws {
        let flash = "gemini-3.8-flash"
        let routing = "gemini-pro-orchestrator-neon"
        let effort = "google/gemini-3.6-flash-low"
        try withLedger([
            fact("reported", flash, money: [.init(kind: .actualAPI, amount: try MicroUSD(12_345))]),
            fact("previous-day", flash, day: "2026-11-30"),
            fact("included", flash, billing: .subscriptionIncluded),
            fact("api", routing), fact("plan", routing, billing: .subscriptionIncluded),
            fact("effort", effort), fact("generic", "unpriced-model"),
            fact("zero", "gemini-3.6-flash", money: [.init(kind: .actualAPI, amount: .zero)]),
            fact("missing", "gemini-3.8-flash-high", counts: .init(totalTokens: 100))
        ]) { path, scratch, now in
            func rows(_ scope: UsageBillingScope) throws -> [String: UsageReportDashboard.TableRow] {
                var source = UsageReportLedgerSource(ledgerPath: path, measurementSources: ["fixture"], billing: .init(scope: scope))
                source.sessionMetadata = UsageSessionMetadata(home: scratch.folder)
                source.selfHostedDefaults = scratch.defaults
                let model = try source.readModel(scope: .local(installation: UsageReportScopeToken.token(from: "fixture")),
                                                 period: .day(Self.day), now: now)
                let snapshot = UsageReportPresentationSnapshot(model: model, details: nil, previousSummary: nil,
                                                               sessionLabels: [:], machineLabels: [:], localMachineID: "fixture-machine")
                let tables = snapshot.visibleTables(archivedProfiles: [])
                XCTAssertTrue(tables.filter { $0.dimension != .model }.flatMap(\.rows).allSatisfy { $0.modelPricingNote() == nil })
                let table = try XCTUnwrap(tables.first { $0.dimension == .model })
                XCTAssertEqual(table.byCost, scope != .subscription)
                return Dictionary(uniqueKeysWithValues: try table.rows.map { (try XCTUnwrap($0.key), $0) })
            }
            func bundle(_ language: String) throws -> Bundle {
                let url = try XCTUnwrap(VisualizerLocalization.bundle.url(forResource: language, withExtension: "lproj"))
                return try XCTUnwrap(Bundle(url: url))
            }
            let en = try bundle("en"), fr = try bundle("fr")
            let both = try rows(.both)
            let note = "No verified price for this model on this route — List price changes on 2027-01-01. 1 record excluded from priced totals."
            XCTAssertEqual(both[flash]?.modelPricingNote(bundle: en), note)
            XCTAssertEqual(both[flash]?.apiPrice.microUSD, 12_345)
            XCTAssertEqual(both[flash]?.totals.totalTokens, 24_000)
            XCTAssertEqual(both[effort]?.modelPricingNote(bundle: en), note)
            XCTAssertEqual(both[routing]?.modelPricingNote(bundle: en),
                           "No verified price for this model on this route — Antigravity routing model: Google publishes no price for it. 2 records excluded from priced totals.")
            XCTAssertEqual(both[flash]?.modelPricingNote(bundle: fr),
                           "Aucun tarif vérifié pour ce modèle sur cette route — Le tarif catalogue change le 1er janvier 2027. 1 enregistrement exclu des totaux chiffrés.")
            XCTAssertEqual(both[routing]?.modelPricingNote(bundle: fr),
                           "Aucun tarif vérifié pour ce modèle sur cette route — Google ne publie aucun tarif pour ce modèle de routage Antigravity. 2 enregistrements exclus des totaux chiffrés.")
            for key in ["unpriced-model", "gemini-3.6-flash", "gemini-3.8-flash-high"] {
                let row = try XCTUnwrap(both[key])
                XCTAssertNil(row.modelPricingNote(), key)
            }
            let api = try rows(.api)
            XCTAssertNil(try XCTUnwrap(api[flash]).modelPricingNote())
            let plan = try rows(.subscription)
            XCTAssertEqual(plan[flash]?.modelPricingNote(bundle: en), note)
            XCTAssertEqual(plan[routing]?.totals.rateMissingFacts, 1)
            XCTAssertNil(plan[effort])
        }
    }

    func testAnalyticsNotesKeepTheModelSpecificReason() throws {
        try withLedger([
            fact("flash", "gemini-3.8-flash"), fact("orchestrator", "gemini-pro-orchestrator-neon"),
            fact("other", "unpriced-model"), fact("priced", "gemini-4-neon")
        ]) { path, scratch, now in
            let reader = try UsageLedgerStore.openReadOnly(path: path, selfHostedDefaults: scratch.defaults)
            defer { reader.close() }
            let document = try UsageHistoryDocument.build(store: reader, measurementSources: ["fixture"], localMachineID: nil, now: now)
            let notes = try DesktopUsageAnalytics(data: document.json).present(.init(range: .all), now: now).notes
            let generic = UsagePricingResolution.Gap.rateMissing.explanation

            XCTAssertTrue(notes.contains("gemini-3.8-flash: \(generic) — List price changes on 2027-01-01 (1 record); excluded from priced totals."),
                          notes.joined(separator: "\n"))
            XCTAssertTrue(notes.contains("gemini-pro-orchestrator-neon: \(generic) — Antigravity routing model: Google publishes no price for it (1 record); excluded from priced totals."),
                          notes.joined(separator: "\n"))
            // A model without a catalogue reason keeps the generic note. Neon has
            // a list price, but a bare `gemini` route with no host takes none, so
            // its note stays generic rather than borrowing another model's reason.
            XCTAssertTrue(notes.contains("unpriced-model: \(generic) (1 record); excluded from priced totals."),
                          notes.joined(separator: "\n"))
            XCTAssertTrue(notes.contains("gemini-4-neon: \(generic) (1 record); excluded from priced totals."),
                          notes.joined(separator: "\n"))
        }
    }
}
