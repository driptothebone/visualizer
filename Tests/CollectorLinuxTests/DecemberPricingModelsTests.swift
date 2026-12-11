import ClaudeVisualizerCore
import XCTest

/// #6: four models priced by the wrong (broader) entry or not at all, and
/// GPT-5.6 Sol's list rate after its promotion. Uses only APIs that exist
/// before #6, so every test here fails on the old price list.
/// Sources (checked 2026-12-10): platform.claude.com Mythos 5.2 overview and
/// pricing, platform.kimi.ai pricing, docs.z.ai pricing, OpenAI pricing.
final class DecemberPricingModelsTests: XCTestCase {
    /// Disjoint input + cache read + cache write = 160,000 prompt tokens.
    private let counts = UsageLedgerCounts(inputTokens: 100_000, cacheReadTokens: 50_000, cacheWriteTokens: 10_000,
                                           outputTokens: 10_000, apiCallCount: 1)

    private func estimate(provider: String, model: String) -> Int64? {
        UsageRouteMoney.estimate(route: UsageBillingRouteRules.route(provider: provider, baseURL: nil),
                                 model: model, counts: counts)?.amount.value
    }

    func testMythos52HasItsOwnRatesNotMythos5s() {
        let snapshot = PricingProvenance.current
        for model in ["claude-mythos-5-2", "anthropic/claude-mythos-5-2", "CLAUDE-MYTHOS-5-2"] {
            let row = snapshot.entry(provider: "claude", model: model)
            XCTAssertEqual(row?.entryID, "claude.mythos-5-2", model)
            XCTAssertEqual(row?.inputRate.microUSDPerMillionTokens, 8_000_000)
            XCTAssertEqual(row?.outputRate.microUSDPerMillionTokens, 40_000_000)
            XCTAssertEqual(row?.cacheReadRate?.microUSDPerMillionTokens, 200_000, "cache read is 0.025x input")
            XCTAssertEqual(row?.cacheWriteRate?.microUSDPerMillionTokens, 10_000_000, "5-minute write basis")
            XCTAssertEqual(row?.contextWindowLimitTokens, 1_000_000)
        }
        let price = ModelPricing.forModel("claude-mythos-5-2")
        XCTAssertEqual(price.inputPerMTok, 8)
        XCTAssertEqual(price.cacheReadPerMTok, 0.20)
        XCTAssertEqual(price.cacheWritePerMTok, 10)
        XCTAssertEqual(price.cacheWriteRatePerMTok(promptTokens: 400_000, oneHour: true), 16)
        XCTAssertEqual(price.outputPerMTok, 40)
        // 100K × 8 + 50K × 0.20 + 10K × 10 + 10K × 40 = $1.31
        XCTAssertEqual(estimate(provider: "anthropic", model: "claude-mythos-5-2"), 1_310_000)
        XCTAssertEqual(ModelDisplayName.shortName(for: "claude-mythos-5-2"), "Mythos 5.2")
        // Older Mythos and lookalikes keep their entries.
        XCTAssertEqual(snapshot.entry(provider: "claude", model: "claude-mythos-5")?.entryID, "claude.mythos")
        XCTAssertEqual(ModelPricing.forModel("claude-mythos-5").inputPerMTok, 10)
        XCTAssertNotEqual(snapshot.entry(provider: "claude", model: "claude-mythos-5-2-unknown")?.entryID, "claude.mythos-5-2")
    }

    func testKimiK31ProHasItsOwnRatesNotK3s() {
        let snapshot = PricingProvenance.current
        for model in ["kimi-k3.1-pro", "moonshotai/kimi-k3.1-pro"] {
            let row = snapshot.entry(provider: "moonshot", model: model)
            XCTAssertEqual(row?.entryID, "moonshot.kimi-k3.1-pro", model)
            XCTAssertEqual(row?.inputRate.microUSDPerMillionTokens, 2_000_000)
            XCTAssertEqual(row?.outputRate.microUSDPerMillionTokens, 10_000_000)
            XCTAssertEqual(row?.cacheReadRate?.microUSDPerMillionTokens, 200_000)
            XCTAssertEqual(row?.cacheWriteRate?.microUSDPerMillionTokens, 2_000_000, "5-minute write")
            XCTAssertEqual(row?.contextWindowLimitTokens, 1_048_576)
        }
        // 100K × 2 + 50K × 0.20 + 10K × 2 + 10K × 10 = $0.33 (K3 would be $0.495)
        XCTAssertEqual(estimate(provider: "moonshot", model: "kimi-k3.1-pro"), 330_000)
        XCTAssertEqual(snapshot.entry(provider: "moonshot", model: "kimi-k3")?.entryID, "moonshot.kimi-k3")
        XCTAssertEqual(snapshot.entry(provider: "moonshot", model: "k3")?.entryID, "moonshot.kimi-k3")
    }

    func testGLM54IsPriced() {
        let row = PricingProvenance.current.entry(provider: "zai", model: "z-ai/glm-5.4")
        XCTAssertEqual(row?.entryID, "zai.glm-5.4")
        XCTAssertEqual(row?.inputRate.microUSDPerMillionTokens, 1_400_000)
        XCTAssertEqual(row?.outputRate.microUSDPerMillionTokens, 4_400_000)
        XCTAssertEqual(row?.cacheReadRate?.microUSDPerMillionTokens, 260_000)
        XCTAssertEqual(row?.cacheWriteRate?.microUSDPerMillionTokens, 1_400_000, "cache write billed as input")
        // 100K × 1.40 + 50K × 0.26 + 10K × 1.40 + 10K × 4.40 = $0.211
        XCTAssertEqual(estimate(provider: "zai", model: "glm-5.4"), 211_000)
        XCTAssertNil(PricingProvenance.current.entry(provider: "zai", model: "glm-5.4-unknown"),
                     "a lookalike stays unpriced (the lane has no catch-all)")
    }

    func testGLM53FlashXHasItsOwnRatesNotFlashs() {
        let snapshot = PricingProvenance.current
        let row = snapshot.entry(provider: "zai", model: "glm-5.3-flashx")
        XCTAssertEqual(row?.entryID, "zai.glm-5.3-flashx")
        XCTAssertEqual(row?.inputRate.microUSDPerMillionTokens, 370_000)
        XCTAssertEqual(row?.outputRate.microUSDPerMillionTokens, 1_250_000)
        XCTAssertEqual(row?.cacheReadRate?.microUSDPerMillionTokens, 75_000)
        XCTAssertEqual(row?.cacheWriteRate?.microUSDPerMillionTokens, 370_000, "cache write billed as input")
        // 100K × 0.37 + 50K × 0.075 + 10K × 0.37 + 10K × 1.25 = $0.05695
        XCTAssertEqual(estimate(provider: "zai", model: "glm-5.3-flashx"), 56_950)
        XCTAssertEqual(snapshot.entry(provider: "zai", model: "z-ai/glm-5.3-flash")?.entryID, "zai.glm-5.3-flash")
        XCTAssertEqual(snapshot.entry(provider: "zai", model: "glm-5.3")?.entryID, "zai.glm-5.3")
    }

    /// Gateways never borrow these vendor prices (unchanged rule).
    func testGatewayRoutesNeverBorrowTheNewPrices() {
        for model in ["anthropic/claude-mythos-5-2", "moonshotai/kimi-k3.1-pro", "z-ai/glm-5.4", "z-ai/glm-5.3-flashx",
                      "openai/gpt-5.6-sol"] {
            for provider in ["nous", "openrouter"] {
                XCTAssertNil(UsagePricingResolution.estimate(provider: provider, billing: .meteredAPI, model: model,
                                                             counts: counts), "\(provider) \(model)")
            }
        }
    }

    /// Undated lookups (live readouts, today's usage) use the list rate now
    /// that the promotion has ended.
    func testGPT56SolAndDaybreakBlueUseTheListRateToday() {
        for model in ["gpt-5.6-sol", "gpt-daybreak-blue-latest"] {
            let price = CodexModelPricing.forModel(model)
            XCTAssertEqual(price.inputPerMTok, 5, model)
            XCTAssertEqual(price.cachedInputPerMTok, 0.5, model)
            XCTAssertEqual(price.cacheWritePerMTok, 6.25, model)
            XCTAssertEqual(price.outputPerMTok, 30, model)
            XCTAssertEqual(price.longContextThreshold, 272_000, model)
            let row = PricingProvenance.current.entry(provider: "openAI", model: model)
            XCTAssertEqual(row?.inputRate.microUSDPerMillionTokens, 5_000_000, model)
            XCTAssertEqual(row?.outputRate.microUSDPerMillionTokens, 30_000_000, model)
            XCTAssertNil(row?.promotion, "\(model): the list rate is not promotional")
        }
    }

    /// A Codex token count observed on 1 December is priced at the list
    /// rate; one observed on 30 November keeps the promotional rate.
    func testCodexTokenCountIsPricedOnItsOwnDay() throws {
        let payload: [String: Any] = ["info": ["total_token_usage": [
            "input_tokens": 200_000, "cached_input_tokens": 0, "output_tokens": 10_000, "total_tokens": 210_000,
        ]]]
        func cost(on day: String) throws -> Double {
            let start = try XCTUnwrap(AccountingCalendar.date(fromDayKey: day))
            return CodexTokenCountReducer.reduce(payload: payload, previousTotals: CodexTokenCountTotals(),
                                                 model: "gpt-5.6-sol", observedAt: start.addingTimeInterval(12 * 3600)).deltaCostUSD
        }
        XCTAssertEqual(try cost(on: "2026-11-30"), 1.0, accuracy: 1e-9, "200K × 4 + 10K × 20")
        XCTAssertEqual(try cost(on: "2026-12-01"), 1.3, accuracy: 1e-9, "200K × 5 + 10K × 30")
    }
}
