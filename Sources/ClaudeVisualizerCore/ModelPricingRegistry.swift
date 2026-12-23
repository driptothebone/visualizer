import Foundation

/// Provider owning a model-pricing registry entry.
public enum ModelPricingProvider: String, Sendable {
    case claude
    case openAI
}

/// A published promotion guarantee is a minimum duration, NOT an expiry.
public struct ModelPricingPromotion: Equatable, Sendable {
    public let label: String
    public let guaranteedThroughDate: String

    public init(label: String, guaranteedThroughDate: String) {
        self.label = label
        self.guaranteedThroughDate = guaranteedThroughDate
    }
}

/// Source-backed pricing and context metadata for one model family.
public struct ModelPricingRegistryEntry: Sendable {
    public let provider: ModelPricingProvider
    public let modelMatchers: [String]
    public let claudePricing: ModelPricing?
    public let codexPricing: CodexModelPricing?
    public let contextWindowLimit: Int?
    public let sourceURL: String
    public let lastVerifiedDate: String
    public let promotion: ModelPricingPromotion?
    /// A dated rate (#6): the first accounting-calendar day (`YYYY-MM-DD`) it
    /// applies to, and the first day it no longer applies to (exclusive).
    /// Undated entries (both nil) apply on every day. Entries sharing a
    /// matcher and carrying windows are one dated change: the ledger picks
    /// the one whose window holds the usage's day, never a broader matcher.
    public let effectiveFromDay: String?
    public let effectiveUntilDay: String?

    public init(
        provider: ModelPricingProvider,
        modelMatchers: [String],
        claudePricing: ModelPricing? = nil,
        codexPricing: CodexModelPricing? = nil,
        contextWindowLimit: Int? = nil,
        sourceURL: String,
        lastVerifiedDate: String,
        promotion: ModelPricingPromotion? = nil,
        effectiveFromDay: String? = nil,
        effectiveUntilDay: String? = nil
    ) {
        self.provider = provider
        self.modelMatchers = modelMatchers
        self.claudePricing = claudePricing
        self.codexPricing = codexPricing
        self.contextWindowLimit = contextWindowLimit
        self.sourceURL = sourceURL
        self.lastVerifiedDate = lastVerifiedDate
        self.promotion = promotion
        self.effectiveFromDay = effectiveFromDay
        self.effectiveUntilDay = effectiveUntilDay
    }

    /// Whether this entry prices usage on `day` (nil = today's published
    /// rate, i.e. the entry with no end). Undated entries price every day.
    public func applies(onDay day: String?) -> Bool {
        guard let day else { return effectiveUntilDay == nil }
        if let from = effectiveFromDay, day < from { return false }
        if let until = effectiveUntilDay, day >= until { return false }
        return true
    }

    func matches(_ normalizedModel: String) -> Bool {
        modelMatchers.contains { ModelPricingRegistry.matches(model: normalizedModel, matcher: $0) }
    }
}

/// One API-price-equivalent entry (s127): a published list price the LEDGER
/// uses to show what subscription or local usage would cost on the API. It is
/// deliberately a separate type from `ModelPricingRegistryEntry`, so no display
/// cost path (`ModelPricing.forModel`, `CodexModelPricing.forModel`) can pick
/// it up.
public struct ModelPricingAPIEquivalentEntry: Sendable {
    public let lane: String
    public let entryID: String
    public let modelMatchers: [String]
    public let inputPerMTok: Double
    public let cacheReadPerMTok: Double
    public let cacheWritePerMTok: Double
    public let outputPerMTok: Double
    public let contextWindowLimit: Int?
    public let sourceURL: String
    public let lastVerifiedDate: String

    public init(
        lane: String,
        entryID: String,
        modelMatchers: [String],
        inputPerMTok: Double,
        cacheReadPerMTok: Double,
        cacheWritePerMTok: Double,
        outputPerMTok: Double,
        contextWindowLimit: Int?,
        sourceURL: String,
        lastVerifiedDate: String
    ) {
        self.lane = lane
        self.entryID = entryID
        self.modelMatchers = modelMatchers
        self.inputPerMTok = inputPerMTok
        self.cacheReadPerMTok = cacheReadPerMTok
        self.cacheWritePerMTok = cacheWritePerMTok
        self.outputPerMTok = outputPerMTok
        self.contextWindowLimit = contextWindowLimit
        self.sourceURL = sourceURL
        self.lastVerifiedDate = lastVerifiedDate
    }
}

/// Central source for model pricing, context limits, and source provenance.
public enum ModelPricingRegistry {
    public static let pricingCorrectionsVerifiedDate = "2026-10-15"
    public static let anthropicCorrectionsSourceURL = "https://platform.claude.com/docs/en/about-claude/pricing.md"
    public static let openAICorrectionsSourceURL = "https://developers.openai.com/api/docs/pricing.md"
    public static let gpt56SolPromotion = ModelPricingPromotion(
        label: "Promotional pricing guaranteed at least through November 21, 2026",
        guaranteedThroughDate: "2026-11-21"
    )
    /// #6: OpenAI's pricing page said GPT-5.6 Sol's promotional pricing was
    /// "available until November 30, 2026" and listed the list rates from
    /// 1 December 2026. Promotional rows end before this accounting day; list
    /// rows start on it. Stored day facts are priced by their own day.
    public static let gpt56SolListPricingFromDay = "2026-12-01"
    public static let gpt56SolPricingSourceURL = "https://developers.openai.com/api/docs/pricing"
    public static let decemberPricingVerifiedDate = "2026-12-10"
    public static let claudeMythos52SourceURL = "https://platform.claude.com/docs/en/models/mythos-5-2/overview"

    /// Only verified full model identifiers earn these tiers/promotion.
    /// A provider namespace is harmless, but an unknown suffix is not evidence.
    static func matches(model: String, matcher: String) -> Bool {
        switch matcher {
        case "claude-opus-5-6", "claude-opus-5-6[1m]", "gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra",
             "gpt-5.4", "gpt-5.5", "gpt-5.6", "gpt-5.6-sol", "gpt-daybreak-blue-latest",
             "claude-fable-5-2", "claude-mythos-5-2", "kimi-k3.1-pro", "glm-5.3-flashx", "glm-5.4":
            return model.split(separator: "/").last.map(String.init) == matcher
        default:
            // Google ids are exact (issue #5): `gemini-4-neon` must never price
            // `gemini-4-neon-preview-x` or an orchestrator id by substring.
            if matcher.hasPrefix("gemini-") { return GeminiModelID.pricedBase(of: model) == matcher }
            return model.contains(matcher)
        }
    }

    public static let lastVerifiedDate = "2026-07-15"
    public static let anthropicPricingSourceURL = "https://platform.claude.com/docs/en/about-claude/pricing"
    public static let openAIPricingSourceURL = "https://openai.com/api/pricing/"
    public static let openAIModelSourceURL = "https://developers.openai.com/api/docs/models"
    public static let openAINanoModelSourceURL = "https://developers.openai.com/api/docs/models/gpt-5.4-nano/"
    public static let openAIGPT56ModelSourceURL = "https://developers.openai.com/api/docs/models/gpt-5.6/"
    public static let openAIGPT56TerraModelSourceURL = "https://developers.openai.com/api/docs/models/gpt-5.6-terra/"
    public static let openAIGPT56LunaModelSourceURL = "https://developers.openai.com/api/docs/models/gpt-5.6-luna/"
    public static let openAIGPT6AstraModelSourceURL = "https://developers.openai.com/api/docs/models/gpt-6-astra/"
    public static let openAIGPT6SolModelSourceURL = "https://developers.openai.com/api/docs/models/gpt-6-sol/"
    public static let openAIGPT6LunaModelSourceURL = "https://developers.openai.com/api/docs/models/gpt-6-luna/"
    public static let openAIGPT61SolModelSourceURL = "https://developers.openai.com/api/docs/models/gpt-6.1-sol/"
    /// This mutable alias points to GPT-5.6 Sol at this verification date.
    /// Keep its pricing identity separate from the underlying model and do not
    /// infer an effective runtime/transport context limit from this catalogue.
    public static let daybreakBlueAliasSourceURL = "https://developers.openai.com/api/docs/models/gpt-daybreak-blue-latest"
    public static let daybreakBluePricingSourceURL = "https://developers.openai.com/api/docs/models/gpt-5.6-sol"
    public static let daybreakBlueVerifiedDate = "2026-10-26"
    public static let gpt62SolSourceURL = "https://developers.openai.com/api/docs/models/gpt-6.2-sol"
    public static let gpt62AstraSourceURL = "https://developers.openai.com/api/docs/models/gpt-6.2-astra"
    public static let gpt63AstraSourceURL = "https://developers.openai.com/api/docs/models/gpt-6.3-astra"
    public static let gpt63AstraVerifiedDate = "2026-12-14"
    public static let december23PricingVerifiedDate = "2026-12-23"
    public static let claudeOpus56SourceURL = "https://platform.claude.com/docs/en/models/opus-5-6/overview"
    public static let claudeFable52SourceURL = "https://platform.claude.com/docs/en/models/fable-5-2/overview"
    public static let novemberPricingVerifiedDate = "2026-11-26"
    public static let claudeSonnet55ModelSourceURL = "https://platform.claude.com/docs/en/models/sonnet-5-5/overview"
    public static let newModelsVerifiedDate = "2026-09-30"
    /// GPT-6 entries were verified separately (s125) against their model pages;
    /// the shared `lastVerifiedDate` still describes the rest of the registry.
    public static let gpt6LastVerifiedDate = "2026-09-23"
    /// Claude entries added or re-checked in s125 against the official pricing
    /// page (Opus 5.5, Opus 5, Fable 5.1, Mythos 5.1, Sonnet 5 now standard).
    public static let claudeS125VerifiedDate = "2026-09-23"
    /// GPT-5.6 Terra/Luna re-checked in s125 after the models.dev catalogue
    /// disagreed: OpenAI's pages list $2/$0.20/$12 and $0.20/$0.02/$1.20.
    public static let openAIS125RecheckedDate = "2026-09-23"

    private static let claudeFallback = ModelPricingRegistryEntry(
        provider: .claude,
        modelMatchers: ["sonnet"],
        claudePricing: ModelPricing(inputPerMTok: 3.0, cacheWritePerMTok: 3.75, cacheReadPerMTok: 0.30, outputPerMTok: 15.0),
        contextWindowLimit: 200_000,
        sourceURL: anthropicPricingSourceURL,
        lastVerifiedDate: lastVerifiedDate
    )

    private static let codexFallback = ModelPricingRegistryEntry(
        provider: .openAI,
        modelMatchers: ["gpt-5.4", "default"],
        codexPricing: CodexModelPricing(inputPerMTok: 2.50, cachedInputPerMTok: 0.25, outputPerMTok: 15.00),
        contextWindowLimit: 1_000_000,
        sourceURL: openAIPricingSourceURL,
        lastVerifiedDate: lastVerifiedDate
    )

    /// The published fallback entries. They are part of the pricing contract —
    /// they are what the registry returns when nothing matches — so they are
    /// exposed by identity instead of every consumer re-deriving their matchers
    /// and rates from the array tail.
    public static var claudeFallbackEntry: ModelPricingRegistryEntry { claudeFallback }
    public static var codexFallbackEntry: ModelPricingRegistryEntry { codexFallback }

    public static let claudeEntries: [ModelPricingRegistryEntry] = [
        // Mythos 5.1 caches read at 0.025x input ($0.25), unlike Mythos 5; listed before "mythos".
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["mythos-5-1"],
            claudePricing: ModelPricing(inputPerMTok: 10.0, cacheWritePerMTok: 12.50, cacheReadPerMTok: 0.25, outputPerMTok: 50.0),
            contextWindowLimit: 1_000_000,
            sourceURL: anthropicPricingSourceURL,
            lastVerifiedDate: claudeS125VerifiedDate
        ),
        // Mythos 5.2 (#6): $8/$40, 5m write $10, 1h write $16, cache read
        // 0.025x input ($0.20); before this entry the "mythos" matcher priced
        // it as Mythos 5. Exact identifier, like Fable 5.2 (the same model).
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["claude-mythos-5-2"],
            claudePricing: ModelPricing(inputPerMTok: 8, cacheWritePerMTok: 10, cacheReadPerMTok: 0.20,
                                        outputPerMTok: 40, cacheWriteOneHourPerMTok: 16),
            contextWindowLimit: 1_000_000,
            sourceURL: claudeMythos52SourceURL,
            lastVerifiedDate: decemberPricingVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["mythos", "mythos-5"],
            claudePricing: ModelPricing(inputPerMTok: 10.0, cacheWritePerMTok: 12.50, cacheReadPerMTok: 1.0, outputPerMTok: 50.0),
            contextWindowLimit: 1_000_000,
            sourceURL: anthropicPricingSourceURL,
            lastVerifiedDate: lastVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["sonnet-5-5"],
            claudePricing: ModelPricing(inputPerMTok: 2.0, cacheWritePerMTok: 2.50, cacheReadPerMTok: 0.10, outputPerMTok: 10.0, cacheWriteOneHourPerMTok: 4.0),
            contextWindowLimit: 1_000_000,
            sourceURL: anthropicCorrectionsSourceURL,
            lastVerifiedDate: pricingCorrectionsVerifiedDate
        ),
        // Sonnet 5's $2/$10 launch pricing became its standard price (the
        // scheduled Sept 1, 2026 increase was cancelled; verified s125).
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["sonnet-5"],
            claudePricing: ModelPricing(inputPerMTok: 2.0, cacheWritePerMTok: 2.50, cacheReadPerMTok: 0.20, outputPerMTok: 10.0),
            contextWindowLimit: 1_000_000,
            sourceURL: anthropicPricingSourceURL,
            lastVerifiedDate: lastVerifiedDate
        ),
        // Fable 5.1 caches read at 0.025x input ($0.25); must precede the "fable" (Fable 5) entry.
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["fable-5-1"],
            claudePricing: ModelPricing(inputPerMTok: 10.0, cacheWritePerMTok: 12.50, cacheReadPerMTok: 0.25, outputPerMTok: 50.0),
            contextWindowLimit: 1_000_000,
            sourceURL: anthropicPricingSourceURL,
            lastVerifiedDate: claudeS125VerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["claude-fable-5-2"],
            claudePricing: ModelPricing(inputPerMTok: 8, cacheWritePerMTok: 10, cacheReadPerMTok: 0.20,
                                        outputPerMTok: 40, cacheWriteOneHourPerMTok: 16),
            contextWindowLimit: 1_000_000,
            sourceURL: claudeFable52SourceURL,
            lastVerifiedDate: december23PricingVerifiedDate
        ),
        // Fable 5 is a new tier above Opus: 1M context, $10/$50 per MTok with
        // the standard 1.25x cache-write / 0.1x cache-read multipliers. The
        // "fable" matcher also covers the `claude-fable-5[1m]` CLI variant.
        // Before this entry existed, fable fell to the Sonnet fallback pricing
        // and the 200K default context window (both wrong).
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["fable", "fable-5"],
            claudePricing: ModelPricing(inputPerMTok: 10.0, cacheWritePerMTok: 12.50, cacheReadPerMTok: 1.0, outputPerMTok: 50.0),
            contextWindowLimit: 1_000_000,
            sourceURL: anthropicPricingSourceURL,
            lastVerifiedDate: "2026-06-10"
        ),
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["claude-opus-5-6", "claude-opus-5-6[1m]"],
            claudePricing: ModelPricing(inputPerMTok: 4, cacheWritePerMTok: 5, cacheReadPerMTok: 0.20,
                                        outputPerMTok: 20, cacheWriteOneHourPerMTok: 8),
            contextWindowLimit: 1_000_000,
            sourceURL: claudeOpus56SourceURL,
            lastVerifiedDate: december23PricingVerifiedDate
        ),
        // Opus 5.5: $4/$20, cache read 0.05x input ($0.20). Before s125 it fell to the generic "opus" entry at $15/$75; listed before "opus-5".
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["opus-5-5"],
            claudePricing: ModelPricing(inputPerMTok: 4.0, cacheWritePerMTok: 5.00, cacheReadPerMTok: 0.20, outputPerMTok: 20.0, cacheWriteOneHourPerMTok: 8),
            contextWindowLimit: 1_000_000,
            sourceURL: anthropicPricingSourceURL,
            lastVerifiedDate: december23PricingVerifiedDate
        ),
        // Opus 5: $5/$25, standard cache multipliers.
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["opus-5"],
            claudePricing: ModelPricing(inputPerMTok: 5.0, cacheWritePerMTok: 6.25, cacheReadPerMTok: 0.50, outputPerMTok: 25.0),
            contextWindowLimit: 1_000_000,
            sourceURL: anthropicPricingSourceURL,
            lastVerifiedDate: claudeS125VerifiedDate
        ),
        // opus-4-8 must be listed here: the legacy ["opus-4-1", "opus-4"] entry
        // below would otherwise capture it at $15/$75.
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["opus-4-8", "opus-4-7", "opus-4-6", "opus-4-5"],
            claudePricing: ModelPricing(inputPerMTok: 5.0, cacheWritePerMTok: 6.25, cacheReadPerMTok: 0.50, outputPerMTok: 25.0),
            contextWindowLimit: 1_000_000,
            sourceURL: anthropicPricingSourceURL,
            lastVerifiedDate: lastVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["opus-4-1", "opus-4"],
            claudePricing: ModelPricing(inputPerMTok: 15.0, cacheWritePerMTok: 18.75, cacheReadPerMTok: 1.50, outputPerMTok: 75.0),
            sourceURL: anthropicPricingSourceURL,
            lastVerifiedDate: lastVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["opus"],
            claudePricing: ModelPricing(inputPerMTok: 15.0, cacheWritePerMTok: 18.75, cacheReadPerMTok: 1.50, outputPerMTok: 75.0),
            sourceURL: anthropicPricingSourceURL,
            lastVerifiedDate: lastVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["sonnet-4-6"],
            claudePricing: ModelPricing(inputPerMTok: 3.0, cacheWritePerMTok: 3.75, cacheReadPerMTok: 0.30, outputPerMTok: 15.0),
            contextWindowLimit: 1_000_000,
            sourceURL: anthropicPricingSourceURL,
            lastVerifiedDate: lastVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["haiku-5-5"],
            claudePricing: ModelPricing(
                inputPerMTok: 0.10, cacheWritePerMTok: 0.125, cacheReadPerMTok: 0.01, outputPerMTok: 0.50,
                cacheWriteOneHourPerMTok: 0.20,
                longContextThreshold: 100_000, longContextInputMultiplier: 5, longContextOutputMultiplier: 5
            ),
            // Official Haiku 5.5 overview: 1M context (verified 2026-10-15).
            contextWindowLimit: 1_000_000,
            sourceURL: anthropicCorrectionsSourceURL,
            lastVerifiedDate: pricingCorrectionsVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["haiku-4-5"],
            claudePricing: ModelPricing(inputPerMTok: 1.0, cacheWritePerMTok: 1.25, cacheReadPerMTok: 0.10, outputPerMTok: 5.0),
            contextWindowLimit: 200_000,
            sourceURL: anthropicPricingSourceURL,
            lastVerifiedDate: lastVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["haiku-3-5"],
            claudePricing: ModelPricing(inputPerMTok: 0.8, cacheWritePerMTok: 1.0, cacheReadPerMTok: 0.08, outputPerMTok: 4.0),
            contextWindowLimit: 200_000,
            sourceURL: anthropicPricingSourceURL,
            lastVerifiedDate: lastVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .claude,
            modelMatchers: ["haiku"],
            claudePricing: ModelPricing(inputPerMTok: 0.25, cacheWritePerMTok: 0.30, cacheReadPerMTok: 0.03, outputPerMTok: 1.25),
            contextWindowLimit: 200_000,
            sourceURL: anthropicPricingSourceURL,
            lastVerifiedDate: lastVerifiedDate
        ),
        claudeFallback
    ]

    // Official developer pricing table, Short and Long selections verified
    // 2026-10-30. No model context limit is inferred from pricing.
    public static let terra61PricingDate = "2026-10-30"
    public static let codexEntries: [ModelPricingRegistryEntry] = [
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-6.1-terra"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 1, cachedInputPerMTok: 0.05, outputPerMTok: 5,
                cacheWritePerMTok: 1.25, cacheWriteTTLMinutes: 30, longContextCacheWriteKnown: true,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            sourceURL: openAIPricingSourceURL,
            lastVerifiedDate: december23PricingVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-6.1-sol"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 2.00, cachedInputPerMTok: 0.10, outputPerMTok: 10.00,
                cacheWritePerMTok: 2.50,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            contextWindowLimit: 1_050_000,
            sourceURL: openAIGPT61SolModelSourceURL,
            lastVerifiedDate: newModelsVerifiedDate
        ),
        // GPT-6 family (official model pages, verified 2026-09-23). No bare
        // "gpt-6" id exists, so every matcher carries its suffix.
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-6-astra"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 10.00, cachedInputPerMTok: 1.00, outputPerMTok: 50.00,
                cacheWritePerMTok: 12.50,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            contextWindowLimit: 1_050_000,
            sourceURL: openAICorrectionsSourceURL,
            lastVerifiedDate: pricingCorrectionsVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-6-sol"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 2.00, cachedInputPerMTok: 0.20, outputPerMTok: 10.00,
                cacheWritePerMTok: 2.50,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            contextWindowLimit: 1_050_000,
            sourceURL: openAICorrectionsSourceURL,
            lastVerifiedDate: december23PricingVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-6-luna"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 0.10, cachedInputPerMTok: 0.01, outputPerMTok: 0.50,
                cacheWritePerMTok: 0.125,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            contextWindowLimit: 1_050_000,
            sourceURL: openAICorrectionsSourceURL,
            lastVerifiedDate: pricingCorrectionsVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-5.6-terra"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 2.00, cachedInputPerMTok: 0.20, outputPerMTok: 12.00,
                cacheWritePerMTok: 2.50,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            contextWindowLimit: 1_050_000,
            sourceURL: openAICorrectionsSourceURL,
            lastVerifiedDate: pricingCorrectionsVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-5.6-luna"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 0.20, cachedInputPerMTok: 0.02, outputPerMTok: 1.20,
                cacheWritePerMTok: 0.25,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            contextWindowLimit: 1_050_000,
            sourceURL: openAICorrectionsSourceURL,
            lastVerifiedDate: pricingCorrectionsVerifiedDate
        ),
        // GPT-5.6 Sol is one dated change (#6): list rates from 1 December
        // 2026, the promotional rates before it. The list entry comes first,
        // so undated lookups (live readouts) get today's list price.
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-5.6-sol"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 5.00, cachedInputPerMTok: 0.50, outputPerMTok: 30.00,
                cacheWritePerMTok: 6.25,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            contextWindowLimit: 1_050_000,
            sourceURL: gpt56SolPricingSourceURL,
            lastVerifiedDate: december23PricingVerifiedDate,
            effectiveFromDay: gpt56SolListPricingFromDay
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-5.6-sol"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 4.00, cachedInputPerMTok: 0.40, outputPerMTok: 20.00,
                cacheWritePerMTok: 5.00,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            contextWindowLimit: 1_050_000,
            sourceURL: openAICorrectionsSourceURL,
            lastVerifiedDate: pricingCorrectionsVerifiedDate,
            promotion: gpt56SolPromotion,
            effectiveUntilDay: gpt56SolListPricingFromDay
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-5.6"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 5.00, cachedInputPerMTok: 0.50, outputPerMTok: 30.00,
                cacheWritePerMTok: 6.25, cacheWriteTTLMinutes: 30,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            contextWindowLimit: 1_050_000,
            sourceURL: openAIGPT56ModelSourceURL,
            lastVerifiedDate: december23PricingVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-5.6-codex"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 5.00, cachedInputPerMTok: 0.50, outputPerMTok: 30.00,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            contextWindowLimit: 1_050_000,
            sourceURL: openAIGPT56ModelSourceURL,
            lastVerifiedDate: lastVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-5.5"],
            codexPricing: CodexModelPricing(inputPerMTok: 5.00, cachedInputPerMTok: 0.50, outputPerMTok: 30.00,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5),
            contextWindowLimit: 1_000_000,
            sourceURL: openAICorrectionsSourceURL,
            lastVerifiedDate: pricingCorrectionsVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-5.4-mini"],
            codexPricing: CodexModelPricing(inputPerMTok: 0.75, cachedInputPerMTok: 0.075, outputPerMTok: 4.50),
            contextWindowLimit: 400_000,
            sourceURL: openAIPricingSourceURL,
            lastVerifiedDate: lastVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-5.4-nano"],
            codexPricing: CodexModelPricing(inputPerMTok: 0.20, cachedInputPerMTok: 0.02, outputPerMTok: 1.25),
            contextWindowLimit: 400_000,
            sourceURL: openAINanoModelSourceURL,
            lastVerifiedDate: lastVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-5.4"],
            codexPricing: CodexModelPricing(inputPerMTok: 2.50, cachedInputPerMTok: 0.25, outputPerMTok: 15.00,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5),
            contextWindowLimit: 1_000_000,
            sourceURL: openAICorrectionsSourceURL,
            lastVerifiedDate: pricingCorrectionsVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-5.2", "gpt-5.3-codex"],
            codexPricing: CodexModelPricing(inputPerMTok: 1.75, cachedInputPerMTok: 0.175, outputPerMTok: 14.00),
            contextWindowLimit: 258_400,
            sourceURL: openAIPricingSourceURL,
            lastVerifiedDate: lastVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-5-mini"],
            codexPricing: CodexModelPricing(inputPerMTok: 0.25, cachedInputPerMTok: 0.025, outputPerMTok: 2.00),
            contextWindowLimit: 400_000,
            sourceURL: openAIPricingSourceURL,
            lastVerifiedDate: lastVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-5-nano", "nano"],
            codexPricing: CodexModelPricing(inputPerMTok: 0.05, cachedInputPerMTok: 0.005, outputPerMTok: 0.40),
            contextWindowLimit: 400_000,
            sourceURL: openAIPricingSourceURL,
            lastVerifiedDate: lastVerifiedDate
        ),
        // Official alias mapping + underlying snapshot rates checked together.
        // The alias still maps to `gpt-5.6-sol` (re-checked 2026-12-10), so it
        // follows the same dated change.
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-daybreak-blue-latest"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 5.00, cachedInputPerMTok: 0.50, outputPerMTok: 30.00,
                cacheWritePerMTok: 6.25,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            contextWindowLimit: 1_050_000,
            sourceURL: daybreakBluePricingSourceURL,
            lastVerifiedDate: decemberPricingVerifiedDate,
            effectiveFromDay: gpt56SolListPricingFromDay
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-daybreak-blue-latest"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 4.00, cachedInputPerMTok: 0.40, outputPerMTok: 20.00,
                cacheWritePerMTok: 5.00,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            contextWindowLimit: 1_050_000,
            sourceURL: daybreakBluePricingSourceURL,
            lastVerifiedDate: daybreakBlueVerifiedDate,
            promotion: gpt56SolPromotion,
            effectiveUntilDay: gpt56SolListPricingFromDay
        ),
        // Standard pricing. The per-request price threshold is not a Codex
        // or Hermes route capacity; leave live context resolution untouched.
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-6.2-sol"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 2, cachedInputPerMTok: 0.10, outputPerMTok: 10,
                cacheWritePerMTok: 2.50, cacheWriteTTLMinutes: 30,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            sourceURL: gpt62SolSourceURL,
            lastVerifiedDate: december23PricingVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-6.2-astra"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 8, cachedInputPerMTok: 0.40, outputPerMTok: 40,
                cacheWritePerMTok: 10, cacheWriteTTLMinutes: 30,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            sourceURL: gpt62AstraSourceURL,
            lastVerifiedDate: novemberPricingVerifiedDate
        ),
        ModelPricingRegistryEntry(
            provider: .openAI,
            modelMatchers: ["gpt-6.3-astra"],
            codexPricing: CodexModelPricing(
                inputPerMTok: 8, cachedInputPerMTok: 0.40, outputPerMTok: 40,
                cacheWritePerMTok: 10, cacheWriteTTLMinutes: 30,
                longContextThreshold: 272_000, longContextInputMultiplier: 2, longContextOutputMultiplier: 1.5
            ),
            sourceURL: gpt63AstraSourceURL,
            lastVerifiedDate: december23PricingVerifiedDate
        ),
        codexFallback
    ]

    // MARK: API-price equivalents (s127, ledger only)

    /// Official list-price pages for the three providers whose usage the
    /// ledger prices only to show "what this would cost on the API" (GLM and
    /// Kimi coding-plan subscriptions, and local self-hosted inference of those
    /// families). Display costs still come from Hermes/OpenCode themselves;
    /// these entries feed ONLY the ledger's pricing snapshot.
    public static let zaiPricingSourceURL = "https://docs.z.ai/guides/overview/pricing"
    public static let kimiPricingSourceURL = "https://platform.kimi.ai/docs/pricing/chat"
    public static let deepSeekPricingSourceURL = "https://api-docs.deepseek.com/quick_start/pricing"
    public static let apiEquivalentVerifiedDate = "2026-09-24"

    /// Ordered per lane, first match wins, and NO lane has a catch-all: a model
    /// no matcher names stays unpriced. Where a provider does not charge cache
    /// writes separately (Z.ai, DeepSeek), a written token is billed as ordinary
    /// input, so the cache-write rate is the input rate. DeepSeek publishes a
    /// peak and a 50%-off off-peak price; the peak (undiscounted) price is used.
    /// Kimi's 5-minute cache write equals its input price.
    public static let apiEquivalentEntries: [ModelPricingAPIEquivalentEntry] = [
        // Local-only equivalents from the reviewed mapping (docs/USAGE-LEDGER.md).
        // Qwen3.8 Flash-Next uses the closest API SKU, Frankfurt global list
        // pricing; 3.6 uses OpenRouter's displayed input/output list price,
        // without assuming a provider-specific cache discount.
        ModelPricingAPIEquivalentEntry(
            lane: "qwen-local-equivalent", entryID: "qwen-local.3.8-flash", modelMatchers: ["qwen3.8-flash"],
            inputPerMTok: 0.113, cacheReadPerMTok: 0.014, cacheWritePerMTok: 0.177, outputPerMTok: 0.382,
            contextWindowLimit: 1_000_000, sourceURL: "https://www.alibabacloud.com/help/en/model-studio/qwen3-8-flash", lastVerifiedDate: "2026-10-02"
        ),
        ModelPricingAPIEquivalentEntry(
            lane: "qwen-local-equivalent", entryID: "qwen-local.3.6-35b", modelMatchers: ["qwen3.6-35b-a3b"],
            inputPerMTok: 0.05, cacheReadPerMTok: 0.05, cacheWritePerMTok: 0.05, outputPerMTok: 0.70,
            contextWindowLimit: 262_144, sourceURL: "https://openrouter.ai/qwen/qwen3.6-35b-a3b", lastVerifiedDate: "2026-10-02"
        ),
        // Official global token prices checked 2026-10-02. xAI doubles every
        // token rate at >=200K prompt tokens; UsagePricingResolution handles
        // that only when the source proves the request tier.
        ModelPricingAPIEquivalentEntry(
            lane: "xai", entryID: "xai.grok-4.3", modelMatchers: ["grok-4.3"],
            inputPerMTok: 1.25, cacheReadPerMTok: 0.20, cacheWritePerMTok: 1.25, outputPerMTok: 2.50,
            contextWindowLimit: 1_000_000, sourceURL: "https://docs.x.ai/developers/pricing", lastVerifiedDate: "2026-10-02"
        ),
        ModelPricingAPIEquivalentEntry(
            lane: "zai", entryID: "zai.glm-4.6", modelMatchers: ["glm-4.6"],
            inputPerMTok: 0.60, cacheReadPerMTok: 0.11, cacheWritePerMTok: 0.60, outputPerMTok: 2.20,
            contextWindowLimit: 200_000, sourceURL: zaiPricingSourceURL, lastVerifiedDate: "2026-10-02"
        ),
        // #6, official page checked 2026-12-10. Exact identifiers, listed
        // before the "glm-5.3-flash" matcher that used to catch FlashX.
        ModelPricingAPIEquivalentEntry(
            lane: "zai", entryID: "zai.glm-5.4", modelMatchers: ["glm-5.4"],
            inputPerMTok: 1.40, cacheReadPerMTok: 0.26, cacheWritePerMTok: 1.40, outputPerMTok: 4.40,
            contextWindowLimit: 1_000_000, sourceURL: zaiPricingSourceURL, lastVerifiedDate: decemberPricingVerifiedDate
        ),
        ModelPricingAPIEquivalentEntry(
            lane: "zai", entryID: "zai.glm-5.3-flashx", modelMatchers: ["glm-5.3-flashx"],
            inputPerMTok: 0.37, cacheReadPerMTok: 0.075, cacheWritePerMTok: 0.37, outputPerMTok: 1.25,
            contextWindowLimit: 1_000_000, sourceURL: zaiPricingSourceURL, lastVerifiedDate: decemberPricingVerifiedDate
        ),
        ModelPricingAPIEquivalentEntry(
            lane: "zai", entryID: "zai.glm-5.3-flash", modelMatchers: ["glm-5.3-flash"],
            inputPerMTok: 0.15, cacheReadPerMTok: 0.03, cacheWritePerMTok: 0.15, outputPerMTok: 0.50,
            contextWindowLimit: 1_000_000, sourceURL: zaiPricingSourceURL, lastVerifiedDate: apiEquivalentVerifiedDate
        ),
        ModelPricingAPIEquivalentEntry(
            lane: "zai", entryID: "zai.glm-5.3", modelMatchers: ["glm-5.3"],
            inputPerMTok: 1.40, cacheReadPerMTok: 0.26, cacheWritePerMTok: 1.40, outputPerMTok: 4.40,
            contextWindowLimit: 1_000_000, sourceURL: zaiPricingSourceURL, lastVerifiedDate: apiEquivalentVerifiedDate
        ),
        // #6: K3.1 Pro, exact identifier before the "kimi-k3"/"k3" matchers
        // that used to price it as K3. 5-minute write = input, as for K3.
        ModelPricingAPIEquivalentEntry(
            lane: "moonshot", entryID: "moonshot.kimi-k3.1-pro", modelMatchers: ["kimi-k3.1-pro"],
            inputPerMTok: 2.00, cacheReadPerMTok: 0.20, cacheWritePerMTok: 2.00, outputPerMTok: 10.00,
            contextWindowLimit: 1_048_576, sourceURL: kimiPricingSourceURL, lastVerifiedDate: decemberPricingVerifiedDate
        ),
        ModelPricingAPIEquivalentEntry(
            lane: "moonshot", entryID: "moonshot.kimi-k3", modelMatchers: ["kimi-k3", "k3"],
            inputPerMTok: 3.00, cacheReadPerMTok: 0.30, cacheWritePerMTok: 3.00, outputPerMTok: 15.00,
            contextWindowLimit: 1_048_576, sourceURL: kimiPricingSourceURL, lastVerifiedDate: apiEquivalentVerifiedDate
        ),
        ModelPricingAPIEquivalentEntry(
            lane: "deepseek", entryID: "deepseek.v4-pro", modelMatchers: ["deepseek-v4-pro"],
            inputPerMTok: 1.32, cacheReadPerMTok: 0.044, cacheWritePerMTok: 1.32, outputPerMTok: 3.96,
            contextWindowLimit: 1_000_000, sourceURL: deepSeekPricingSourceURL, lastVerifiedDate: apiEquivalentVerifiedDate
        ),
        // `deepseek-v4-flash` is retired and billed at the Flash price (per the
        // same page), so it and the V4.1 name share the `deepseek-flash` entry.
        ModelPricingAPIEquivalentEntry(
            lane: "deepseek", entryID: "deepseek.flash",
            modelMatchers: ["deepseek-flash", "deepseek-v4-flash", "deepseek-v4.1-flash"],
            inputPerMTok: 0.30, cacheReadPerMTok: 0.006, cacheWritePerMTok: 0.30, outputPerMTok: 1.20,
            contextWindowLimit: 1_000_000, sourceURL: deepSeekPricingSourceURL, lastVerifiedDate: apiEquivalentVerifiedDate
        ),
        // Google Gemini Developer API, Standard paid tier (issue #10). Gemini 4
        // caches implicitly only (no storage fee); no model has a write
        // surcharge, so a written token is billed as input, and explicit-cache
        // storage fees are not reconstructed. Exact ids
        // only (`GeminiModelID`); 3.1 Pro's >200K prompt tier applies to the
        // whole request (input and cache x2, output x1.5).
        ModelPricingAPIEquivalentEntry(
            lane: "google", entryID: "google.gemini-4-neon", modelMatchers: ["gemini-4-neon"],
            inputPerMTok: 3.00, cacheReadPerMTok: 0.15, cacheWritePerMTok: 3.00, outputPerMTok: 15.00,
            contextWindowLimit: 1_048_576, sourceURL: googlePricingSourceURL, lastVerifiedDate: googlePricingVerifiedDate
        ),
        ModelPricingAPIEquivalentEntry(
            lane: "google", entryID: "google.gemini-4-carbon", modelMatchers: ["gemini-4-carbon"],
            inputPerMTok: 4.00, cacheReadPerMTok: 0.20, cacheWritePerMTok: 4.00, outputPerMTok: 20.00,
            contextWindowLimit: nil, sourceURL: googlePricingSourceURL, lastVerifiedDate: googlePricingVerifiedDate
        ),
        ModelPricingAPIEquivalentEntry(
            lane: "google", entryID: "google.gemini-4-hydrogen", modelMatchers: ["gemini-4-hydrogen"],
            inputPerMTok: 1.50, cacheReadPerMTok: 0.075, cacheWritePerMTok: 1.50, outputPerMTok: 7.50,
            contextWindowLimit: nil, sourceURL: googlePricingSourceURL, lastVerifiedDate: googlePricingVerifiedDate
        ),
        // Deprecated; from 2026-12-15 Google routes it to Carbon at Carbon's
        // rates, which are the same numbers.
        ModelPricingAPIEquivalentEntry(
            lane: "google", entryID: "google.gemini-4-argon", modelMatchers: ["gemini-4-argon"],
            inputPerMTok: 4.00, cacheReadPerMTok: 0.20, cacheWritePerMTok: 4.00, outputPerMTok: 20.00,
            contextWindowLimit: nil, sourceURL: googlePricingSourceURL, lastVerifiedDate: googlePricingVerifiedDate
        ),
        ModelPricingAPIEquivalentEntry(
            lane: "google", entryID: "google.gemini-3.1-pro-preview", modelMatchers: ["gemini-3.1-pro-preview"],
            inputPerMTok: 2.00, cacheReadPerMTok: 0.20, cacheWritePerMTok: 2.00, outputPerMTok: 12.00,
            contextWindowLimit: nil, sourceURL: googlePricingSourceURL, lastVerifiedDate: googlePricingVerifiedDate
        ),
        ModelPricingAPIEquivalentEntry(
            lane: "google", entryID: "google.gemini-3.5-flash-lite", modelMatchers: ["gemini-3.5-flash-lite"],
            inputPerMTok: 0.30, cacheReadPerMTok: 0.03, cacheWritePerMTok: 0.30, outputPerMTok: 2.50,
            contextWindowLimit: nil, sourceURL: googlePricingSourceURL, lastVerifiedDate: googlePricingVerifiedDate
        ),
        ModelPricingAPIEquivalentEntry(
            lane: "google", entryID: "google.gemini-3.1-flash-lite", modelMatchers: ["gemini-3.1-flash-lite"],
            inputPerMTok: 0.25, cacheReadPerMTok: 0.025, cacheWritePerMTok: 0.25, outputPerMTok: 1.50,
            contextWindowLimit: nil, sourceURL: googlePricingSourceURL, lastVerifiedDate: googlePricingVerifiedDate
        ),
        ModelPricingAPIEquivalentEntry(
            lane: "google", entryID: "google.gemini-3-flash-preview", modelMatchers: ["gemini-3-flash-preview"],
            inputPerMTok: 0.50, cacheReadPerMTok: 0.05, cacheWritePerMTok: 0.50, outputPerMTok: 3.00,
            contextWindowLimit: nil, sourceURL: googlePricingSourceURL, lastVerifiedDate: googlePricingVerifiedDate
        ),
        ModelPricingAPIEquivalentEntry(
            lane: "google", entryID: "google.gemini-2.5-flash-lite", modelMatchers: ["gemini-2.5-flash-lite"],
            inputPerMTok: 0.10, cacheReadPerMTok: 0.01, cacheWritePerMTok: 0.10, outputPerMTok: 0.40,
            contextWindowLimit: nil, sourceURL: googlePricingSourceURL, lastVerifiedDate: googlePricingVerifiedDate
        ),
    ]

    /// Google's official Gemini Developer API pricing page (it redirects to
    /// `aistudio.google.com/docs/pricing`), checked for issue #5.
    public static let googlePricingSourceURL = "https://ai.google.dev/gemini-api/docs/pricing"
    public static let googlePricingVerifiedDate = "2026-12-10"

    /// Why a Gemini model the price list knows about stays unpriced, or nil.
    /// Kept beside the entries so the reason travels with the list (docs:
    /// PRICING-MAINTENANCE.md); the ledger's gap stays `rateMissing`, and the
    /// usage report's note adds this reason (`Gap.explanation(forModel:)`, #31).
    public static func googleUnpricedReason(forModel model: String) -> String? {
        guard let base = GeminiModelID.pricedBase(of: model) else { return nil }
        if ["gemini-3.8-flash", "gemini-3.6-flash"].contains(base) {
            return "List price changes on 2027-01-01"
        }
        if base.contains("orchestrator") {
            return "Antigravity routing model: Google publishes no price for it"
        }
        return nil
    }

    /// Whether this app's price list knows the model, for the tools whose
    /// cost it computes; the other tools report their own amount.
    public static func isPriced(provider: String, model: String?) -> Bool {
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else { return false }
        switch provider {
        case "claude":
            guard let row = PricingProvenance.currentEntry(provider: "claude", model: model) else { return false }
            return PricingProvenance.hasNamedRate(row, for: model)
        case "codex": return knownCodexPricing(forModel: model) != nil
        default: return true
        }
    }

    public static func claudeEntry(forModel model: String) -> ModelPricingRegistryEntry {
        let normalized = model.lowercased()
        return claudeEntries.first { $0.matches(normalized) } ?? claudeFallback
    }

    public static func codexEntry(forModel model: String) -> ModelPricingRegistryEntry {
        let normalized = model.lowercased()
        return codexEntries.first { $0.matches(normalized) } ?? codexFallback
    }

    public static func claudePricing(forModel model: String) -> ModelPricing {
        claudeEntry(forModel: model).claudePricing ?? claudeFallback.claudePricing!
    }

    /// The latest published rate (a dated change's open-ended entry, #6).
    public static func knownCodexPricing(forModel model: String) -> CodexModelPricing? {
        knownCodexPricing(forModel: model, onDay: nil)
    }

    /// `day` is the usage's accounting-calendar day (`YYYY-MM-DD`): a dated
    /// change (#6) prices it with the entry whose window holds it. Nil means
    /// the latest published rate.
    public static func knownCodexPricing(forModel model: String, onDay day: String?) -> CodexModelPricing? {
        let name = model.lowercased().split(separator: "/").last.map(String.init) ?? ""
        return codexEntries.first {
            $0.modelMatchers != codexFallback.modelMatchers && $0.modelMatchers.contains(name) && $0.applies(onDay: day)
        }?.codexPricing
    }

    public static func codexPricing(forModel model: String) -> CodexModelPricing {
        codexEntry(forModel: model).codexPricing ?? codexFallback.codexPricing!
    }

    /// Export only an observed or catalogued limit; display fallbacks are not
    /// evidence of a model's maximum context window.
    public static func knownContextWindowLimit(forModel model: String, observedLimit: Int? = nil) -> Int? {
        if let observedLimit, observedLimit > 0 { return observedLimit }
        let normalized = model.lowercased()
        return (codexEntries + claudeEntries).first { entry in
            entry.modelMatchers.contains { matcher in
                guard matcher != "default" else { return false }
                // Exact model rows must not lend context metadata to lookalikes.
                if ["gpt-daybreak-blue-latest", "claude-fable-5-2", "claude-mythos-5-2", "claude-opus-5-6", "claude-opus-5-6[1m]",
                    "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.3-astra"].contains(matcher) {
                    return matches(model: normalized, matcher: matcher)
                }
                return normalized.contains(matcher)
            }
        }?.contextWindowLimit
    }

    /// Codex estimates require a registered exact identifier, never a pricing
    /// substring match or the registry's generic fallback.
    public static func exactCodexContextWindowLimit(forModel model: String) -> Int? {
        let normalized = model.lowercased()
        return codexEntries.first { entry in
            entry.modelMatchers.contains { $0 != "default" && $0 == normalized }
        }?.contextWindowLimit.flatMap { $0 > 0 ? $0 : nil }
    }

    public static func contextWindowLimit(forModel model: String) -> Int {
        let normalized = model.lowercased()
        if let limit = codexEntries.first(where: { $0.matches(normalized) })?.contextWindowLimit {
            return limit
        }
        if let limit = claudeEntries.first(where: { $0.matches(normalized) })?.contextWindowLimit {
            return limit
        }
        if normalized.contains("opus") { return 1_000_000 }
        if normalized.contains("gpt-4") { return 128_000 }
        return 200_000
    }
}
