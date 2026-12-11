import XCTest
import ClaudeVisualizerCore

/// Issue #31: a Gemini model the price list deliberately leaves unpriced (a
/// dated Flash id, an Antigravity orchestrator id) says why in the usage
/// report, instead of only the generic "no verified price" gap. The ledger's
/// gap stays `rateMissing`; only the report's text gains the catalogue's
/// reason. Runs in the macOS CI target and on Linux.
final class GeminiUnpricedReason31Tests: XCTestCase {
    private static let day = "2026-12-01"
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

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

    /// The report the user reads: ledger → history document → the usage
    /// report's notes.
    func testTheReportShowsTheModelSpecificReason() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemini-unpriced-31-" + UUID().uuidString)
        roots.append(root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("ledger.db").path
        let store = try UsageLedgerStore(path: path)
        try store.registerInstallation(installationID: "gemini-31", machineID: "gemini-31-machine", createdAtMs: 1)
        let at = Int64(AccountingCalendar.date(fromDayKey: Self.day)!.timeIntervalSince1970 * 1000)
        func fact(_ id: String, _ model: String) -> UsageLedgerFact {
            .init(installationID: "gemini-31", measurementSource: "gemini-31", sourceEventID: id, sourceRevision: 1,
                  harness: UsageHarness(rawValue: "hermes")!, provider: "gemini", model: model, billingClass: .meteredAPI, quality: .exactSourceRecorded,
                  periodGrain: .day, dayKey: Self.day, counts: Self.counts, money: [], sourceAtMs: at, observedAtMs: at)
        }
        _ = try store.apply(facts: [fact("flash", "gemini-3.8-flash"), fact("orchestrator", "gemini-pro-orchestrator-neon"),
                                    fact("other", "unpriced-model"), fact("priced", "gemini-4-neon")])
        store.close()
        let reader = try UsageLedgerStore.openReadOnly(path: path)
        defer { reader.close() }
        let now = AccountingCalendar.date(fromDayKey: Self.day)!
        let document = try UsageHistoryDocument.build(store: reader, measurementSources: ["gemini-31"], localMachineID: nil, now: now)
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
