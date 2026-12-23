import Foundation
import CoreFoundation

/// Cumulative token totals reported by Codex `token_count` events.
///
/// Codex emits running totals rather than per-event deltas. Keep the previous
/// value and subtract it from the next value to derive session deltas.
public struct CodexTokenCountTotals: Equatable {
    /// Cumulative input tokens, including cached input tokens as reported by Codex.
    public var inputTokens: Int
    /// Cumulative cached input tokens. These are a subset of `inputTokens`.
    public var cachedInputTokens: Int
    /// Cumulative output tokens.
    public var outputTokens: Int
    /// Cumulative total tokens reported by Codex.
    public var totalTokens: Int

    /// Creates a totals snapshot. Defaults represent an unseen session.
    public init(
        inputTokens: Int = 0,
        cachedInputTokens: Int = 0,
        outputTokens: Int = 0,
        totalTokens: Int = 0
    ) {
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
    }
}

/// Result of reducing one Codex `token_count` payload into app-facing state.
public struct CodexTokenCountReduction {
    /// Updated cumulative totals to persist for the next reduction.
    public let totals: CodexTokenCountTotals
    /// Non-negative total-token delta derived from the previous totals.
    public let deltaTotalTokens: Int
    /// Non-negative input-token delta derived from the previous totals.
    public let deltaInputTokens: Int
    /// Non-negative cached-input-token delta derived from the previous totals.
    public let deltaCachedInputTokens: Int
    /// Estimated API-equivalent cost for this payload's non-negative deltas.
    public let deltaCostUSD: Double
    /// `deltaCostUSD` split into uncached input, cached input and output,
    /// priced at the same model and day (#22). Zero when unpriced.
    public let deltaCostParts: CodexCostParts
    public var deltaUnpricedTokens: Int = 0
    public var recordedTokenTotal: Bool = false
    /// Latest per-call usage for the context bar, if the payload contained it.
    public let latestUsage: TokenUsage?
    /// Last known context-window limit, carried forward when the payload omits it.
    public let contextWindowLimit: Int?
    /// Parsed Codex rate-limit snapshot, if present.
    public let rateLimits: RateLimits?
}

/// Converts Codex cumulative `token_count` payloads into token deltas, cost
/// estimates, latest context usage, and optional rate-limit state.
public enum CodexTokenCountReducer {
    /// Reduces one Codex `token_count` JSON payload.
    ///
    /// - Parameters:
    ///   - payload: Parsed JSON object for a Codex `token_count` event.
    ///   - previousTotals: The cumulative totals from the preceding event.
    ///   - model: Model name used to select API-equivalent pricing.
    ///   - previousContextWindowLimit: Last known context limit, used when the
    ///     current payload omits `model_context_window`.
    /// - Returns: Updated totals plus non-negative token/cost deltas. Missing
    ///   `info` preserves previous totals while still returning rate limits.
    ///
    /// Codex `input_tokens` already includes `cached_input_tokens`; the returned
    /// `TokenUsage` therefore sets `contextWindowUsedOverride` to raw
    /// `input_tokens` to avoid double-counting cached input in the context bar.
    public static func reduce(
        payload: [String: Any],
        previousTotals: CodexTokenCountTotals,
        model: String,
        contextWindowLimit previousContextWindowLimit: Int? = nil,
        observedAt: Date? = nil
    ) -> CodexTokenCountReduction {
        let rateLimits = parseRateLimits(from: payload, observedAt: observedAt)
        guard let info = payload["info"] as? [String: Any] else {
            return CodexTokenCountReduction(
                totals: previousTotals,
                deltaTotalTokens: 0,
                deltaInputTokens: 0,
                deltaCachedInputTokens: 0,
                deltaCostUSD: 0,
                deltaCostParts: CodexCostParts(),
                latestUsage: nil,
                contextWindowLimit: previousContextWindowLimit,
                rateLimits: rateLimits
            )
        }

        let totals = parseTotals(from: info, previousTotals: previousTotals)
        let deltaInput = max(totals.inputTokens - previousTotals.inputTokens, 0)
        let deltaCached = max(totals.cachedInputTokens - previousTotals.cachedInputTokens, 0)
        let deltaOutput = max(totals.outputTokens - previousTotals.outputTokens, 0)
        let deltaTotal = max(totals.totalTokens - previousTotals.totalTokens, 0)
        // The event's own accounting day picks a dated change's rate (#6);
        // without a timestamp it is today's published rate.
        let rate = ModelPricingRegistry.knownCodexPricing(
            forModel: model, onDay: observedAt.map { AccountingCalendar.dayKey(for: $0) }
        )
        let deltaCostParts = rate?.costParts(
            inputTokens: deltaInput,
            cachedInputTokens: deltaCached,
            outputTokens: deltaOutput
        ) ?? CodexCostParts()
        let deltaCost = deltaCostParts.totalUSD
        // The total includes cached input. Changes to only the component
        // counters still establish usage when the event lacks a total.
        let components = UsageHistoryMetrics.add(Int64(max(deltaInput, deltaCached)), Int64(deltaOutput))
        let uncovered = rate == nil ? max(deltaTotal, Int(clamping: components)) : max(0, deltaTotal - Int(clamping: components))
        let totalWasRecorded = (info["total_token_usage"] as? [String: Any])?["total_tokens"] is NSNumber

        // Omission retains a real observation; explicit invalid/unknown values
        // revoke the observation. Exact-model estimates are resolved by TokenUsage.
        let contextWindowLimit = info.keys.contains("model_context_window")
            ? observedContextWindowLimit(info["model_context_window"])
            : previousContextWindowLimit.flatMap { $0 > 0 ? $0 : nil }
        let latestUsage = parseLatestUsage(
            from: info,
            model: model,
            contextWindowLimit: contextWindowLimit
        )

        return CodexTokenCountReduction(
            totals: totals,
            deltaTotalTokens: deltaTotal,
            deltaInputTokens: deltaInput,
            deltaCachedInputTokens: deltaCached,
            deltaCostUSD: deltaCost,
            deltaCostParts: deltaCostParts,
            deltaUnpricedTokens: uncovered,
            recordedTokenTotal: totalWasRecorded,
            latestUsage: latestUsage,
            contextWindowLimit: contextWindowLimit,
            rateLimits: rateLimits
        )
    }

    private static func parseTotals(
        from info: [String: Any],
        previousTotals: CodexTokenCountTotals
    ) -> CodexTokenCountTotals {
        guard let totalUsage = info["total_token_usage"] as? [String: Any] else {
            return previousTotals
        }

        let input = intValue(totalUsage["input_tokens"]) ?? previousTotals.inputTokens
        let cached = intValue(totalUsage["cached_input_tokens"]) ?? previousTotals.cachedInputTokens
        let output = intValue(totalUsage["output_tokens"]) ?? previousTotals.outputTokens
        let total = intValue(totalUsage["total_tokens"]) ?? previousTotals.totalTokens

        return CodexTokenCountTotals(
            inputTokens: max(input, previousTotals.inputTokens),
            cachedInputTokens: max(cached, previousTotals.cachedInputTokens),
            outputTokens: max(output, previousTotals.outputTokens),
            totalTokens: max(total, previousTotals.totalTokens)
        )
    }

    private static func parseLatestUsage(
        from info: [String: Any],
        model: String,
        contextWindowLimit: Int?
    ) -> TokenUsage? {
        guard let lastUsage = info["last_token_usage"] as? [String: Any] else { return nil }

        guard let lastInputNumber = lastUsage["input_tokens"] as? NSNumber,
              CFGetTypeID(lastInputNumber) != CFBooleanGetTypeID(),
              let lastInput = Int(lastInputNumber.stringValue) ?? Int(exactly: lastInputNumber.doubleValue),
              lastInput >= 0 else { return nil }
        let lastCached = intValue(lastUsage["cached_input_tokens"]) ?? 0
        let lastOutput = intValue(lastUsage["output_tokens"]) ?? 0

        return TokenUsage(
            inputTokens: lastInput,
            cacheCreationInputTokens: 0,
            cacheReadInputTokens: lastCached,
            outputTokens: lastOutput,
            model: model,
            contextWindowUsedOverride: lastInput,
            contextWindowLimitOverride: contextWindowLimit,
            usesCodexContextPolicy: true
        )
    }

    private static func parseRateLimits(from payload: [String: Any], observedAt: Date?) -> RateLimits? {
        guard let rl = payload["rate_limits"] as? [String: Any] else { return nil }

        // The generic Codex weekly row represents the account-wide quota.
        // Newer clients can emit additional model-specific limits (for
        // example `codex_bengalfox`) whose reset schedule is unrelated. If
        // those enter the account merge, a later-reset 0% model window can
        // mask the real account usage. Preserve legacy payloads with no ID,
        // but only the canonical `codex` ID is eligible once identity exists.
        if let rawLimitID = rl["limit_id"] as? String {
            let limitID = rawLimitID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard limitID.isEmpty || limitID == "codex" else { return nil }
        }

        var fiveHour: RateLimits.RateWindow?
        var sevenDay: RateLimits.RateWindow?

        for (key, fallbackType) in [
            ("primary", RateLimits.RateWindow.WindowType.fiveHour),
            ("secondary", RateLimits.RateWindow.WindowType.sevenDay)
        ] {
            // Range-guard before the Int conversion: `Int(pct.rounded())` hard-
            // traps on values beyond Int.max, and the same rollout bytes are
            // re-parsed on every scan/bootstrap/quota harvest — one corrupted
            // but valid-JSON line would otherwise crash-loop across relaunches.
            // Same policy as ClaudeUsageRules/HermesCodexUsageRules: a nonsense
            // percentage degrades to "no window", never a crash.
            guard let raw = rl[key] as? [String: Any],
                  let pct = doubleValue(raw["used_percent"]),
                  pct.isFinite, (0...100).contains(pct),
                  let resets = doubleValue(raw["resets_at"]),
                  resets.isFinite else { continue }

            // Newer Codex plans can expose only one window and put a 10,080
            // minute weekly limit in `primary`. Classify by the provider's
            // explicit duration when available; keep the historical positional
            // fallback for older events that omit `window_minutes`.
            let windowType = codexWindowType(
                windowMinutes: doubleValue(raw["window_minutes"]),
                fallback: fallbackType
            )
            let window = RateLimits.RateWindow(
                usedPercentage: Int(pct.rounded()),
                resetsAt: Date(timeIntervalSince1970: resets),
                windowType: windowType,
                // Codex Plus can emit a 1% floor with an almost-full 5h window.
                // Weekly provider snapshots remain authoritative.
                canBeStaleImmediatelyAfterReset: windowType == .fiveHour && pct <= 1,
                observedAt: observedAt,
                maximumObservationAge: DomainTiming.Codex.rolloutQuotaMaximumAge
            )
            switch windowType {
            case .fiveHour: fiveHour = window
            case .sevenDay: sevenDay = window
            }
        }

        guard fiveHour != nil || sevenDay != nil else { return nil }
        return RateLimits(fiveHour: fiveHour, sevenDay: sevenDay)
    }

    private static func codexWindowType(
        windowMinutes: Double?,
        fallback: RateLimits.RateWindow.WindowType
    ) -> RateLimits.RateWindow.WindowType {
        guard let windowMinutes else { return fallback }
        if windowMinutes >= 24 * 60 { return .sevenDay }
        if windowMinutes <= 6 * 60 { return .fiveHour }
        return fallback
    }

    /// Capacity accepts positive integer JSON numbers only (not booleans,
    /// fractional numbers, strings or overflowing NSNumber conversions).
    public static func observedContextWindowLimit(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              let limit = Int(number.stringValue) ?? Int(exactly: number.doubleValue),
              limit > 0 else { return nil }
        return limit
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        return nil
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        return nil
    }
}
