@testable import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

/// Issue #5, part A: Google Gemini prices and billing routes. Prices are the
/// exact ids on Google's official list; gateways and Vertex never borrow them.
final class LinuxGeminiPricesTests: XCTestCase {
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
        XCTAssertEqual(amount("google", .meteredAPI, "gemini-4-neon", million), 18_000_000)
        XCTAssertEqual(amount("google", .meteredAPI, "gemini-4-neon", counts(input: 0, output: 1, cacheRead: 1_000_000)), 150_015)
        XCTAssertEqual(amount("google", .meteredAPI, "google/gemini-4-neon", million), 18_000_000, "a namespace is harmless")
        XCTAssertEqual(amount("gemini", .meteredAPI, "models/gemini-4-carbon", million), 24_000_000)
        XCTAssertEqual(amount("google-ai-studio", .meteredAPI, "gemini-4-hydrogen", million), 9_000_000)
        XCTAssertEqual(amount("google", .meteredAPI, "gemini-2.5-flash-lite", million), 500_000)
        // Enumerated effort variants share the base price; other suffixes do not.
        for variant in ["gemini-4-neon-high", "gemini-4-neon-extra-low", "gemini-4-neon-low", "gemini-4-neon-medium", "gemini-4-neon-tiered"] {
            XCTAssertEqual(amount("google", .meteredAPI, variant, million), 18_000_000, variant)
        }
        for unpriced in ["gemini-4-neon-preview-x", "gemini-4-neon-2", "gemini-4", "gemini-4-neo", "gemini-pro-orchestrator-neon",
                         "gemini-3.8-flash", "gemini-3.6-flash", "gemini-3.8-flash-low", "xgemini-4-neon"] {
            XCTAssertNil(amount("google", .meteredAPI, unpriced, million), unpriced)
            XCTAssertEqual(UsagePricingResolution.gap(provider: "google", billing: .meteredAPI, model: unpriced, counts: million),
                           .rateMissing, unpriced)
        }
        XCTAssertEqual(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-3.8-flash"), "List price changes on 2027-01-01")
        XCTAssertEqual(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-3.6-flash-high"), "List price changes on 2027-01-01")
        XCTAssertNotNil(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-pro-orchestrator-neon"))
        XCTAssertNil(ModelPricingRegistry.googleUnpricedReason(forModel: "gemini-4-neon"))
        // 3.1 Pro: a single request over 200K prompt tokens is the long tier
        // ($4 in instead of $2), for the whole request.
        XCTAssertEqual(amount("google", .meteredAPI, "gemini-3.1-pro-preview", counts(input: 100_000, output: 1)), 200_012)
        XCTAssertEqual(amount("google", .meteredAPI, "gemini-3.1-pro-preview", counts(input: 300_000, output: 1)), 1_200_018)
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
        XCTAssertEqual(UsageBillingRouteRules.route(provider: "vertex", baseURL: nil).providerID, "google-vertex")
        let host = UsageBillingRouteRules.route(provider: "custom", baseURL: "https://generativelanguage.googleapis.com/v1beta")
        XCTAssertEqual([host.billingClass.rawValue, host.providerID, host.pricingLane],
                       [BillingClass.meteredAPI.rawValue, "google-ai-studio", "google"])
        let vertexHost = UsageBillingRouteRules.route(provider: "custom", baseURL: "https://europe-west4-aiplatform.googleapis.com/v1")
        XCTAssertEqual(vertexHost.providerID, "google-vertex")
        XCTAssertNil(vertexHost.pricingLane)

        // Antigravity's plan route: only an API equivalent, priced by MODEL
        // family (it also serves Claude), never from the route alone.
        let plan = UsageBillingRouteRules.antigravityPlanProviderID
        XCTAssertEqual(UsagePricingResolution.estimate(provider: plan, billing: .subscriptionIncluded, model: "gemini-4-neon-high",
                                                       counts: million)?.kind, .subscriptionAPIEquivalent)
        XCTAssertEqual(amount(plan, .subscriptionIncluded, "gemini-4-neon-high", million), 18_000_000)
        XCTAssertNotNil(amount(plan, .subscriptionIncluded, "claude-opus-5-5", million))
        XCTAssertNil(amount(plan, .subscriptionIncluded, "gemini-pro-orchestrator-neon", million))
        XCTAssertNil(amount(plan, .subscriptionIncluded, "mystery-model", million))
        XCTAssertNil(amount(plan, .meteredAPI, "gemini-4-neon", million), "the plan id never proves a metered price")
        XCTAssertEqual(UsageBillingRouteRules.route(provider: plan, baseURL: nil).billingClass, .unknown,
                       "a bare plan id proves no billing class")
        XCTAssertNil(amount("antigravity", .unknown, "gemini-4-neon", million), "an unknown route has no amount")
        XCTAssertEqual(UsagePricingResolution.gap(provider: "antigravity", billing: .unknown,
                                                  model: "gemini-4-neon", counts: million), .routeMissing)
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
    }
}
