import Foundation

/// Optional on older payloads and other providers; never infer exactness from a percentage.
public enum ContextCapacitySource: String, Codable, Sendable {
    case observed, estimated, unavailable

    public init(from decoder: Decoder) throws {
        let value = try? decoder.singleValueContainer().decode(String.self)
        self = value.flatMap(Self.init(rawValue:)) ?? .unavailable
    }
}

public struct ModelPricing: Sendable {
    public let inputPerMTok: Double
    /// Scalar write estimates use the 5-minute basis, not an inferred TTL.
    public let cacheWritePerMTok: Double
    public let cacheReadPerMTok: Double
    public let outputPerMTok: Double
    public let cacheWriteOneHourPerMTok: Double?
    public let longContextThreshold: Int?
    public let longContextInputMultiplier: Double
    public let longContextOutputMultiplier: Double

    public init(
        inputPerMTok: Double,
        cacheWritePerMTok: Double,
        cacheReadPerMTok: Double,
        outputPerMTok: Double,
        cacheWriteOneHourPerMTok: Double? = nil,
        longContextThreshold: Int? = nil,
        longContextInputMultiplier: Double = 1,
        longContextOutputMultiplier: Double = 1
    ) {
        self.inputPerMTok = inputPerMTok
        self.cacheWritePerMTok = cacheWritePerMTok
        self.cacheReadPerMTok = cacheReadPerMTok
        self.outputPerMTok = outputPerMTok
        self.cacheWriteOneHourPerMTok = cacheWriteOneHourPerMTok
        self.longContextThreshold = longContextThreshold
        self.longContextInputMultiplier = longContextInputMultiplier
        self.longContextOutputMultiplier = longContextOutputMultiplier
    }

    public static func forModel(_ model: String) -> ModelPricing {
        ModelPricingRegistry.claudePricing(forModel: model)
    }

    public func cost(inputTokens: Int, cacheCreationTokens: Int, cacheReadTokens: Int, outputTokens: Int) -> Double {
        let prompt = Double(inputTokens) + Double(cacheCreationTokens) + Double(cacheReadTokens)
        let long = longContextThreshold.map { prompt > Double($0) } ?? false
        let inputMultiplier = long ? longContextInputMultiplier : 1
        let outputMultiplier = long ? longContextOutputMultiplier : 1
        return (Double(inputTokens) * inputPerMTok
            + Double(cacheCreationTokens) * cacheWritePerMTok
            + Double(cacheReadTokens) * cacheReadPerMTok) / 1_000_000 * inputMultiplier
            + Double(outputTokens) / 1_000_000 * outputPerMTok * outputMultiplier
    }

    /// Select the published 1-hour rate only when the caller knows the TTL.
    public func cacheWriteRatePerMTok(promptTokens: Int, oneHour: Bool = false) -> Double? {
        let base: Double?
        if oneHour { base = cacheWriteOneHourPerMTok } else { base = cacheWritePerMTok }
        guard let base else { return nil }
        let long = longContextThreshold.map { promptTokens > $0 } ?? false
        return base * (long ? longContextInputMultiplier : 1)
    }
}

/// Native Claude cache detail, accumulated at each response's own rate.
/// Re-pricing a whole conversation with its last model loses model switches.
public struct ClaudeCacheCosts: Equatable, Sendable {
    public private(set) var creationUSD = 0.0
    public private(set) var readUSD = 0.0

    public init() {}

    mutating func record(_ rate: ModelPricing, input: Int, creation: Int, read: Int) {
        let prompt = Double(input) + Double(creation) + Double(read)
        let long = rate.longContextThreshold.map { prompt > Double($0) } ?? false
        let scale = (long ? rate.longContextInputMultiplier : 1) / 1_000_000
        creationUSD += Double(creation) * rate.cacheWritePerMTok * scale
        readUSD += Double(read) * rate.cacheReadPerMTok * scale
    }

    public static func += (lhs: inout Self, rhs: Self) {
        lhs.creationUSD += rhs.creationUSD
        lhs.readUSD += rhs.readUSD
    }
}

public struct CodexModelPricing: Sendable {
    public let inputPerMTok: Double
    public let cachedInputPerMTok: Double
    public let cacheWriteTTLMinutes: Int?
    public let longContextCacheWriteKnown: Bool
    /// Published cache-write rate, when available. Codex rollouts do not
    /// report cache-write tokens, so `cost` cannot apply this rate yet.
    public let cacheWritePerMTok: Double?
    public let outputPerMTok: Double
    public let longContextThreshold: Int?
    public let longContextInputMultiplier: Double
    public let longContextOutputMultiplier: Double

    public init(
        inputPerMTok: Double,
        cachedInputPerMTok: Double,
        outputPerMTok: Double,
        cacheWritePerMTok: Double? = nil,
        cacheWriteTTLMinutes: Int? = nil,
        longContextCacheWriteKnown: Bool = true,
        longContextThreshold: Int? = nil,
        longContextInputMultiplier: Double = 1,
        longContextOutputMultiplier: Double = 1
    ) {
        self.inputPerMTok = inputPerMTok
        self.cachedInputPerMTok = cachedInputPerMTok
        self.cacheWriteTTLMinutes = cacheWriteTTLMinutes
        self.longContextCacheWriteKnown = longContextCacheWriteKnown
        self.cacheWritePerMTok = cacheWritePerMTok
        self.outputPerMTok = outputPerMTok
        self.longContextThreshold = longContextThreshold
        self.longContextInputMultiplier = longContextInputMultiplier
        self.longContextOutputMultiplier = longContextOutputMultiplier
    }

    public static func forModel(_ model: String) -> CodexModelPricing {
        ModelPricingRegistry.codexPricing(forModel: model)
    }

    /// Apply a long-context write multiplier only when verified by the source.
    /// GPT-6.1 Terra uses the explicitly published 30-minute table.
    public func cacheWriteRatePerMTok(promptTokens: Int) -> Double? {
        if !longContextCacheWriteKnown, let threshold = longContextThreshold, promptTokens > threshold { return nil }
        return cacheWritePerMTok.map { $0 * ((longContextThreshold.map { promptTokens > $0 } ?? false) ? longContextInputMultiplier : 1) }
    }

    public func cost(inputTokens: Int, cachedInputTokens: Int, outputTokens: Int) -> Double {
        costParts(inputTokens: inputTokens, cachedInputTokens: cachedInputTokens, outputTokens: outputTokens).totalUSD
    }

    /// `cost` split by line. The parts add up to `cost` exactly (same terms,
    /// same order).
    public func costParts(inputTokens: Int, cachedInputTokens: Int, outputTokens: Int) -> CodexCostParts {
        let uncachedInput = max(inputTokens - cachedInputTokens, 0)
        let usesLongContext = longContextThreshold.map { inputTokens > $0 } ?? false
        let inputMultiplier = usesLongContext ? longContextInputMultiplier : 1
        let outputMultiplier = usesLongContext ? longContextOutputMultiplier : 1
        return CodexCostParts(
            uncachedInputUSD: Double(uncachedInput) / 1_000_000 * inputPerMTok * inputMultiplier,
            cachedInputUSD: Double(cachedInputTokens) / 1_000_000 * cachedInputPerMTok * inputMultiplier,
            outputUSD: Double(outputTokens) / 1_000_000 * outputPerMTok * outputMultiplier
        )
    }
}

/// A Codex API-equivalent estimate split into its uncached input, cached
/// input and output lines (#22). A session accrues the parts event by event,
/// each priced at its own model and accounting day, exactly like the total,
/// so the session detail's breakdown never re-prices old usage at today's
/// rate.
public struct CodexCostParts: Equatable, Sendable {
    public var uncachedInputUSD: Double
    public var cachedInputUSD: Double
    public var outputUSD: Double

    public init(uncachedInputUSD: Double = 0, cachedInputUSD: Double = 0, outputUSD: Double = 0) {
        self.uncachedInputUSD = uncachedInputUSD
        self.cachedInputUSD = cachedInputUSD
        self.outputUSD = outputUSD
    }

    public var totalUSD: Double { uncachedInputUSD + cachedInputUSD + outputUSD }

    public static func += (lhs: inout CodexCostParts, rhs: CodexCostParts) {
        lhs.uncachedInputUSD += rhs.uncachedInputUSD
        lhs.cachedInputUSD += rhs.cachedInputUSD
        lhs.outputUSD += rhs.outputUSD
    }

    /// Dollar amounts for a Codex session detail's "Input" and "Cached
    /// input" lines: the accrued parts, so they use the same dated rates as
    /// the session total. Both are nil (shown unpriced) exactly when the
    /// session total is shown unpriced: no verified rate for `model`.
    public static func detailLines(model: String, parts: CodexCostParts) -> (input: Double?, cachedInput: Double?) {
        guard ModelPricingRegistry.knownCodexPricing(forModel: model) != nil else { return (nil, nil) }
        return (parts.uncachedInputUSD, parts.cachedInputUSD)
    }
}

/// Represents the token usage from a single API response.
/// The "context window" is how many tokens were sent TO the API,
/// which equals input + cache_creation + cache_read for Claude.
/// Codex reports cached input separately, but its input_tokens already include
/// those cached tokens, so Codex callers should set contextWindowUsedOverride.
public struct TokenUsage: Sendable {
    public let inputTokens: Int
    public let cacheCreationInputTokens: Int
    public let cacheReadInputTokens: Int
    public let outputTokens: Int
    public let model: String
    /// Reasoning effort of the latest API call ("low"/"medium"/"high"/…), read
    /// from the top-level `effort` field Claude Code stamps on each `assistant`
    /// JSONL entry. Nil for providers/transcripts that don't report one (Codex,
    /// pre-effort Claude logs) — the UI then shows the bare model tag.
    public let effort: String?
    public var contextWindowUsedOverride: Int?
    public var contextWindowLimitOverride: Int?
    /// Codex context uses observed limits or explicitly labelled exact-model estimates.
    public let usesCodexContextPolicy: Bool
    /// The window comes only from the source or a registered model, never the
    /// generic guess: an unknown window shows no percentage (Hermes, #235).
    public let requiresKnownContextWindow: Bool

    public init(
        inputTokens: Int,
        cacheCreationInputTokens: Int,
        cacheReadInputTokens: Int,
        outputTokens: Int,
        model: String,
        effort: String? = nil,
        contextWindowUsedOverride: Int? = nil,
        contextWindowLimitOverride: Int? = nil,
        usesCodexContextPolicy: Bool = false,
        requiresKnownContextWindow: Bool = false
    ) {
        self.inputTokens = inputTokens
        self.cacheCreationInputTokens = cacheCreationInputTokens
        self.cacheReadInputTokens = cacheReadInputTokens
        self.outputTokens = outputTokens
        self.model = model
        self.effort = effort
        self.contextWindowUsedOverride = contextWindowUsedOverride
        self.contextWindowLimitOverride = contextWindowLimitOverride
        self.usesCodexContextPolicy = usesCodexContextPolicy
        self.requiresKnownContextWindow = requiresKnownContextWindow
    }

    /// Total tokens in the context window for this request
    public var contextWindowUsed: Int {
        if let contextWindowUsedOverride { return contextWindowUsedOverride }
        return inputTokens + cacheCreationInputTokens + cacheReadInputTokens
    }

    /// The model's context window limit
    public var contextWindowLimit: Int {
        if usesCodexContextPolicy || requiresKnownContextWindow { return knownContextWindowLimit ?? 0 }
        if let contextWindowLimitOverride { return contextWindowLimitOverride }
        return ModelPricingRegistry.contextWindowLimit(forModel: model)
    }

    /// A usable capacity, separate from legacy numeric display fallbacks.
    public var knownContextWindowLimit: Int? {
        if usesCodexContextPolicy {
            return contextWindowLimitOverride.flatMap { $0 > 0 ? $0 : nil }
                ?? ModelPricingRegistry.exactCodexContextWindowLimit(forModel: model)
        }
        return ModelPricingRegistry.knownContextWindowLimit(forModel: model, observedLimit: contextWindowLimitOverride)
    }

    /// Nil means unavailable, not an empty/healthy context window.
    public var contextUsageFraction: Double? {
        // Preserve other providers' existing display policy.
        if !usesCodexContextPolicy && !requiresKnownContextWindow { return usageFraction }
        guard let limit = knownContextWindowLimit else { return nil }
        return min(max(Double(contextWindowUsed) / Double(limit), 0), 1)
    }

    public var contextCapacitySource: ContextCapacitySource? {
        guard usesCodexContextPolicy else { return nil }
        if let limit = contextWindowLimitOverride, limit > 0 { return .observed }
        return knownContextWindowLimit == nil ? .unavailable : .estimated
    }

    /// Fraction of context window used (0.0 to 1.0)
    public var usageFraction: Double {
        guard contextWindowLimit > 0 else { return 0 }
        return min(Double(contextWindowUsed) / Double(contextWindowLimit), 1.0)
    }
}
