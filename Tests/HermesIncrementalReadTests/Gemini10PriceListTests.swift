@testable import ClaudeVisualizerCore
import XCTest

/// Issue #10: Google Gemini prices, exact model ids, display names and price
/// lanes. Pure rules only: no tool file or ledger is opened. It runs in the
/// macOS CI target and on Linux.
final class Gemini10PriceListTests: XCTestCase {
    /// Hermes' Gemini API-key profile on Google's Gemini API host: the only
    /// route the Google price lane answers for.
    private let studio = UsageBillingRouteRules.route(provider: "gemini",
                                                      baseURL: "https://generativelanguage.googleapis.com/v1beta")

    // MARK: Prices and routes

    private func counts(input: Int64 = 0, output: Int64 = 0, cacheRead: Int64 = 0, calls: Int64? = 1) -> UsageLedgerCounts {
        UsageLedgerCounts(totalTokens: input + output + cacheRead, inputTokens: input, cacheReadTokens: cacheRead,
                          cacheWriteTokens: 0, outputTokens: output, apiCallCount: calls)
    }

    /// The Visualizer's list-price estimate on the AI Studio route (an
    /// API-price equivalent, never spend; see GeminiRoutes10Round2Tests).
    private func amount(_ model: String, _ counts: UsageLedgerCounts) -> Int64? {
        UsageRouteMoney.estimate(route: studio, model: model, counts: counts)?.amount.value
    }

    func testGooglePricesAreExactIdsFromTheOfficialList() {
        let million = counts(input: 1_000_000, output: 1_000_000)
        // Gemini 4 Neon: $3 in + $15 out; cached input $0.15.
        XCTAssertEqual(amount("gemini-4-neon", million), 18_000_000)
        XCTAssertEqual(amount("gemini-4-neon", counts(input: 0, output: 1, cacheRead: 1_000_000)), 150_015)
        XCTAssertEqual(amount("google/gemini-4-neon", million), 18_000_000, "a namespace is harmless")
        XCTAssertEqual(amount("models/gemini-4-carbon", million), 24_000_000)
        XCTAssertEqual(amount("gemini-4-hydrogen", million), 9_000_000)
        XCTAssertEqual(amount("gemini-2.5-flash-lite", million), 500_000)
        // Enumerated effort variants share the base price; other suffixes do not.
        for variant in ["gemini-4-neon-high", "gemini-4-neon-extra-low", "gemini-4-neon-low", "gemini-4-neon-medium", "gemini-4-neon-tiered"] {
            XCTAssertEqual(amount(variant, million), 18_000_000, variant)
        }
        for unpriced in ["gemini-4-neon-preview-x", "gemini-4-neon-2", "gemini-4", "gemini-4-neo", "gemini-pro-orchestrator-neon",
                         "gemini-3.8-flash", "gemini-3.6-flash", "gemini-3.8-flash-low", "xgemini-4-neon"] {
            XCTAssertNil(amount(unpriced, million), unpriced)
        }
        XCTAssertEqual(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-3.8-flash"), "List price changes on 2027-01-01")
        XCTAssertEqual(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-3.6-flash-high"), "List price changes on 2027-01-01")
        XCTAssertNotNil(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-pro-orchestrator-neon"))
        XCTAssertNil(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-4-neon"))
        // 3.1 Pro: a single request over 200K prompt tokens is the long tier
        // ($4 in instead of $2), for the whole request.
        XCTAssertEqual(amount("gemini-3.1-pro-preview", counts(input: 100_000, output: 1)), 200_012)
        XCTAssertEqual(amount("gemini-3.1-pro-preview", counts(input: 300_000, output: 1)), 1_200_018)
        XCTAssertEqual(PricingProvenance.currentEntry(provider: "google", model: "gemini-4-neon")?.sourceURL,
                       "https://ai.google.dev/gemini-api/docs/pricing")
        XCTAssertEqual(PricingProvenance.currentEntry(provider: "google", model: "gemini-4-neon")?.verifiedDate, "2026-12-10")
    }

    func testRoutesNeverBorrowAGooglePrice() {
        let million = counts(input: 1_000_000, output: 1_000_000)
        // Gateways keep their own amounts (lane nil); Vertex has no verified list.
        for provider in ["nous", "openrouter", "vertex", "vertex-ai", "google-vertex", "gemini", "google"] {
            XCTAssertNil(UsagePricingResolution.estimate(provider: provider, billing: .meteredAPI, model: "google/gemini-4-neon",
                                                         counts: million), provider)
        }
        for (provider, host) in [("vertex", "https://europe-west4-aiplatform.googleapis.com/v1"),
                                 ("gemini", "https://aiplatform.googleapis.com/v1"),
                                 ("openrouter", "https://openrouter.ai/api/v1")] {
            XCTAssertNil(UsageBillingRouteRules.route(provider: provider, baseURL: host).pricingLane, provider)
        }
        XCTAssertNil(UsageBillingRouteRules.route(provider: "nous", baseURL: nil).pricingLane)
        // Only Hermes' Gemini API-key profile on Google's Gemini API host takes
        // the Google lane.
        XCTAssertEqual(studio.pricingLane, "google")
        XCTAssertEqual(amount("gemini-4-neon", million), 18_000_000)

        // No plan route here (part 3 decides Antigravity): an unknown route
        // never takes a Google price, and no Google plan id exists.
        XCTAssertNil(UsagePricingResolution.estimate(provider: "unknown", billing: .unknown, model: "gemini-4-neon", counts: million))
        XCTAssertEqual(UsagePricingResolution.gap(provider: "unknown", billing: .unknown, model: "gemini-4-neon", counts: million),
                       .routeMissing)
        for planID in ["google-antigravity", "antigravity"] {
            XCTAssertEqual(UsageBillingRouteRules.route(provider: planID, baseURL: nil).billingClass, .unknown, planID)
        }
        // A self-hosted route never borrows a Google price for a Gemini id.
        XCTAssertNil(UsageBillingRouteRules.pricingLane(forModel: "gemini-4-neon"))
    }

    func testGeminiDisplayNames() {
        XCTAssertEqual(ModelDisplayName.shortName(for: "google/gemini-4-neon-high"), "Gemini 4 Neon High")
        XCTAssertEqual(ModelDisplayName.shortName(for: "gemini-3.1-pro-preview"), "Gemini 3.1 Pro Preview")
        XCTAssertEqual(ModelDisplayName.shortName(for: "gemini-4-neon"), "Gemini 4 Neon")
        XCTAssertEqual(ModelDisplayName.shortName(for: "models/gemini-2.5-flash-lite"), "Gemini 2.5 Flash Lite")
        XCTAssertEqual(ModelDisplayName.shortName(for: "gemini-4-neon-extra-low"), "Gemini 4 Neon Extra Low")
        // Not a Gemini id: unchanged.
        XCTAssertEqual(ModelDisplayName.shortName(for: "gemma-4"), "gemma-4")
    }

    func testGeminiModelIDKeepsOnlyEnumeratedEffortSuffixes() {
        XCTAssertEqual(GeminiModelID.pricedBase(of: " Google/Gemini-4-Neon-High "), "gemini-4-neon")
        XCTAssertEqual(GeminiModelID.pricedBase(of: "gemini-4-neon-extra-low"), "gemini-4-neon", "never read as -low")
        XCTAssertEqual(GeminiModelID.pricedBase(of: "gemini-4-neon-preview-x"), "gemini-4-neon-preview-x")
        XCTAssertEqual(GeminiModelID.pricedBase(of: "gemini-pro-orchestrator-neon"), "gemini-pro-orchestrator-neon")
        XCTAssertEqual(GeminiModelID.pricedBase(of: "gemini-high"), "gemini-high", "a suffix alone is not a base model")
        XCTAssertNil(GeminiModelID.pricedBase(of: "xgemini-4-neon"))
        XCTAssertNil(GeminiModelID.pricedBase(of: "claude-opus-5-5"))
        XCTAssertFalse(GeminiModelID.isGemini("gemma-4"))
        // Every Google price row is an exact Gemini base id.
        for row in PricingProvenance.current.rows where row.provider == "google" {
            XCTAssertEqual(GeminiModelID.pricedBase(of: row.modelMatcher), row.modelMatcher, row.entryID)
        }
    }

    func testGoogleEntriesMatchTheRegistryInOrder() {
        let registry = ModelPricingRegistry.apiEquivalentEntries.filter { $0.lane == "google" }
        let rows = PricingProvenance.current.rows.filter { $0.provider == "google" }
        XCTAssertEqual(registry.map(\.entryID).first, "google.gemini-4-neon", "Gemini 4 Neon is listed first")
        XCTAssertEqual(rows.map(\.entryID), registry.map(\.entryID))
        XCTAssertEqual(rows.map(\.entryOrdinal), Array(0..<registry.count))
        func micro(_ dollars: Double) -> Int64 { Int64((dollars * 1_000_000).rounded()) }
        for (row, entry) in zip(rows, registry) {
            XCTAssertEqual(row.modelMatcher, entry.modelMatchers.first, entry.entryID)
            XCTAssertEqual(row.inputRate.microUSDPerMillionTokens, micro(entry.inputPerMTok), entry.entryID)
            XCTAssertEqual(row.outputRate.microUSDPerMillionTokens, micro(entry.outputPerMTok), entry.entryID)
            XCTAssertEqual(row.cacheReadRate?.microUSDPerMillionTokens, micro(entry.cacheReadPerMTok), entry.entryID)
            XCTAssertEqual(row.cacheWriteRate?.microUSDPerMillionTokens, micro(entry.cacheWritePerMTok), entry.entryID)
            XCTAssertEqual(row.cacheWriteRate, row.inputRate, "no write surcharge: \(entry.entryID)")
            XCTAssertEqual(row.contextWindowLimitTokens, entry.contextWindowLimit.map(Int64.init), entry.entryID)
            XCTAssertNil(row.effectiveFromMs, entry.entryID)
            XCTAssertNil(row.effectiveUntilMs, entry.entryID)
            XCTAssertEqual(row.sourceURL, ModelPricingRegistry.googlePricingSourceURL)
            XCTAssertEqual(row.verifiedDate, ModelPricingRegistry.googlePricingVerifiedDate)
        }
    }
}
