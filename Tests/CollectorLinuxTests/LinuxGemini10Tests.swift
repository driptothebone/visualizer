@testable import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

/// Issue #10: Google Gemini prices, exact model ids, display names and
/// billing routes. Pure rules only: no tool file or ledger is opened.
final class LinuxGemini10Tests: XCTestCase {
    /// The stored route id of a host-proven AI Studio call (the only id the
    /// Google price lane answers for).
    private let studio = UsageBillingRouteRules.googleAIStudioRouteID

    // MARK: Prices and routes

    private func counts(input: Int64 = 0, output: Int64 = 0, cacheRead: Int64 = 0, calls: Int64? = 1) -> UsageLedgerCounts {
        UsageLedgerCounts(totalTokens: input + output + cacheRead, inputTokens: input, cacheReadTokens: cacheRead,
                          cacheWriteTokens: 0, outputTokens: output, apiCallCount: calls)
    }

    private func amount(_ provider: String, _ billing: BillingClass, _ model: String,
                        _ counts: UsageLedgerCounts) -> Int64? {
        UsagePricingResolution.estimate(provider: provider, billing: billing, model: model, counts: counts)?.amount.value
    }

    func testGooglePricesAreExactIdsFromTheOfficialList() {
        let million = counts(input: 1_000_000, output: 1_000_000)
        // Gemini 4 Neon: $3 in + $15 out; cached input $0.15.
        XCTAssertEqual(amount(studio, .meteredAPI, "gemini-4-neon", million), 18_000_000)
        XCTAssertEqual(amount(studio, .meteredAPI, "gemini-4-neon", counts(input: 0, output: 1, cacheRead: 1_000_000)), 150_015)
        XCTAssertEqual(amount(studio, .meteredAPI, "google/gemini-4-neon", million), 18_000_000, "a namespace is harmless")
        XCTAssertEqual(amount(studio, .meteredAPI, "models/gemini-4-carbon", million), 24_000_000)
        XCTAssertEqual(amount(studio, .meteredAPI, "gemini-4-hydrogen", million), 9_000_000)
        XCTAssertEqual(amount(studio, .meteredAPI, "gemini-2.5-flash-lite", million), 500_000)
        // Enumerated effort variants share the base price; other suffixes do not.
        for variant in ["gemini-4-neon-high", "gemini-4-neon-extra-low", "gemini-4-neon-low", "gemini-4-neon-medium", "gemini-4-neon-tiered"] {
            XCTAssertEqual(amount(studio, .meteredAPI, variant, million), 18_000_000, variant)
        }
        for unpriced in ["gemini-4-neon-preview-x", "gemini-4-neon-2", "gemini-4", "gemini-4-neo", "gemini-pro-orchestrator-neon",
                         "gemini-3.8-flash", "gemini-3.6-flash", "gemini-3.8-flash-low", "xgemini-4-neon"] {
            XCTAssertNil(amount(studio, .meteredAPI, unpriced, million), unpriced)
            XCTAssertEqual(UsagePricingResolution.gap(provider: studio, billing: .meteredAPI, model: unpriced, counts: million),
                           .rateMissing, unpriced)
        }
        XCTAssertEqual(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-3.8-flash"), "List price changes on 2027-01-01")
        XCTAssertEqual(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-3.6-flash-high"), "List price changes on 2027-01-01")
        XCTAssertNotNil(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-pro-orchestrator-neon"))
        XCTAssertNil(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-4-neon"))
        // 3.1 Pro: a single request over 200K prompt tokens is the long tier
        // ($4 in instead of $2), for the whole request.
        XCTAssertEqual(amount(studio, .meteredAPI, "gemini-3.1-pro-preview", counts(input: 100_000, output: 1)), 200_012)
        XCTAssertEqual(amount(studio, .meteredAPI, "gemini-3.1-pro-preview", counts(input: 300_000, output: 1)), 1_200_018)
        XCTAssertEqual(PricingProvenance.currentEntry(provider: "google", model: "gemini-4-neon")?.sourceURL,
                       "https://ai.google.dev/gemini-api/docs/pricing")
        XCTAssertEqual(PricingProvenance.currentEntry(provider: "google", model: "gemini-4-neon")?.verifiedDate, "2026-12-10")
    }

    func testRoutesNeverBorrowAGooglePrice() {
        let million = counts(input: 1_000_000, output: 1_000_000)
        // Gateways keep their own amounts (lane nil); Vertex has no verified list.
        for provider in ["nous", "openrouter", "vertex", "vertex-ai", "google-vertex"] {
            XCTAssertNil(amount(provider, .meteredAPI, "google/gemini-4-neon", million), provider)
        }
        let vertexID = UsageBillingRouteRules.googleVertexRouteID
        let vertexHost = UsageBillingRouteRules.route(provider: "vertex", baseURL: "https://europe-west4-aiplatform.googleapis.com/v1")
        XCTAssertEqual([vertexHost.billingClass.rawValue, vertexHost.providerID], [BillingClass.meteredAPI.rawValue, vertexID])
        XCTAssertNil(vertexHost.pricingLane)
        let globalVertex = UsageBillingRouteRules.route(provider: "custom", baseURL: "https://aiplatform.googleapis.com/v1")
        XCTAssertEqual([globalVertex.billingClass.rawValue, globalVertex.providerID],
                       [BillingClass.meteredAPI.rawValue, vertexID])
        XCTAssertNil(globalVertex.pricingLane)
        // Vertex Express through Hermes' Gemini API-key profile is Vertex too.
        XCTAssertEqual(UsageBillingRouteRules.route(provider: "gemini", baseURL: "https://aiplatform.googleapis.com/v1").providerID, vertexID)

        // AI Studio: Hermes' Gemini API-key profile on Google's Gemini API host
        // is metered on the Google lane, under the new stored route id.
        for provider in ["google", "gemini", "google-gemini", "google-ai-studio", studio] {
            let route = UsageBillingRouteRules.route(provider: provider, baseURL: "https://generativelanguage.googleapis.com/v1beta")
            XCTAssertEqual([route.billingClass.rawValue, route.providerID, route.pricingLane],
                           [BillingClass.meteredAPI.rawValue, studio, "google"], provider)
        }
        // The stored ids classify to themselves.
        let stored = UsageBillingRouteRules.route(provider: studio, baseURL: nil)
        XCTAssertEqual([stored.billingClass.rawValue, stored.providerID, stored.pricingLane],
                       [BillingClass.meteredAPI.rawValue, studio, "google"])
        XCTAssertEqual(amount(studio, .meteredAPI, "gemini-4-neon", million), 18_000_000)
        let storedVertex = UsageBillingRouteRules.route(provider: vertexID, baseURL: nil)
        XCTAssertEqual([storedVertex.billingClass.rawValue, storedVertex.providerID], [BillingClass.meteredAPI.rawValue, vertexID])
        XCTAssertNil(storedVertex.pricingLane)
        XCTAssertEqual(UsageBillingRouteRules.displayName(providerID: studio), "Google AI Studio API")
        XCTAssertEqual(UsageBillingRouteRules.displayName(providerID: vertexID), "Google Vertex AI")

        // Gateways keep their own route and source-reported amounts.
        XCTAssertNil(UsageBillingRouteRules.route(provider: "openrouter", baseURL: "https://openrouter.ai/api/v1").pricingLane)
        XCTAssertNil(UsageBillingRouteRules.route(provider: "nous", baseURL: nil).pricingLane)

        // No plan route here (part 3 decides Antigravity): an unknown route
        // never takes a Google price, and no Google plan id exists.
        XCTAssertNil(amount("unknown", .unknown, "gemini-4-neon", million))
        XCTAssertEqual(UsagePricingResolution.gap(provider: "unknown", billing: .unknown, model: "gemini-4-neon", counts: million),
                       .routeMissing)
        for planID in ["google-antigravity", "antigravity"] {
            XCTAssertEqual(UsageBillingRouteRules.route(provider: planID, baseURL: nil).billingClass, .unknown, planID)
        }
        // A self-hosted route never borrows a Google price for a Gemini id.
        XCTAssertNil(UsageBillingRouteRules.pricingLane(forModel: "gemini-4-neon"))
    }

    func testCollectorStrictPricingKeepsEveryGoogleRow() {
        let mac = PricingProvenance.current.rows.filter { $0.provider == "google" }
        let linux = CollectorUsageLedger.strictPricing.rows.filter { $0.provider == "google" }
        XCTAssertEqual(mac.count, 9)
        XCTAssertEqual(linux.map(\.entryID), mac.map(\.entryID), "Google has no catch-all row to strip")
        XCTAssertFalse(mac.contains { $0.entryID == PricingProvenance.fallbackEntryID(provider: "google") })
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
