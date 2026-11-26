import Foundation
import ClaudeVisualizerCore

/// Synthetic token events only; no installed app or provider state.
func runCodexContextCapacityTests() {
    let state = CodexParserState()
    precondition(state.contextWindowLimit == nil, "Codex capacity starts unobserved, not an arbitrary transport default")
    let reduction = CodexTokenCountReducer.reduce(
        payload: ["info": ["last_token_usage": ["input_tokens": 900, "cached_input_tokens": 700, "output_tokens": 50]]],
        previousTotals: CodexTokenCountTotals(), model: "unknown-fixture-model")
    precondition(reduction.latestUsage?.contextWindowLimitOverride == nil, "unknown model cannot inherit a guessed limit")
    let estimate = CodexTokenCountReducer.reduce(
        payload: ["info": ["last_token_usage": ["input_tokens": 900, "cached_input_tokens": 700]]],
        previousTotals: CodexTokenCountTotals(), model: "gpt-5.4")
    precondition(estimate.latestUsage?.knownContextWindowLimit == 1_000_000, "registered exact model supplies an estimate when observation is missing")
    precondition(estimate.latestUsage?.contextUsageFraction == 0.0009, "estimate uses genuine input, not cached-input double counting")
    state.cumulativeTokens = 1200
    state.totalCost = 0.25
    state.contextWindowLimit = 128000
    state.latestUsage = estimate.latestUsage
    state.reset()
    precondition(state.contextWindowLimit == nil && state.latestUsage == nil, "reset invalidates the current context")
    precondition(state.cumulativeTokens == 1200 && state.totalCost == 0.25, "context reset cannot discard genuine lifetime token/cost totals")
    let baseline = CodexTokenCountTotals(inputTokens: 1000, cachedInputTokens: 800, outputTokens: 200, totalTokens: 1200)
    let replay = CodexTokenCountReducer.reduce(payload: ["info": ["total_token_usage": ["input_tokens": 300, "cached_input_tokens": 100, "output_tokens": 50, "total_tokens": 350]]], previousTotals: baseline, model: "gpt-5.4")
    precondition(replay.totals == baseline && replay.deltaCostUSD == 0, "older replay counters cannot regress lifetime high-water marks")
    for invalid: Any in [-1, 0, true, 1.5, "128000", NSNull(), 1e30] {
        precondition(CodexTokenCountReducer.observedContextWindowLimit(invalid) == nil, "invalid runtime capacity is not observed")
    }
    precondition(CodexTokenCountReducer.observedContextWindowLimit(128000.0) == 128000, "integer-valued runtime capacity is observed")
    precondition(estimate.latestUsage?.contextCapacitySource == .estimated && reduction.latestUsage?.contextCapacitySource == .unavailable, "estimates and unavailable readings are distinct")
    for invalidUsage: [String: Any] in [[:], ["input_tokens": NSNull()], ["input_tokens": -1], ["input_tokens": true], ["input_tokens": 1.5]] {
        let missingInput = CodexTokenCountReducer.reduce(payload: ["info": ["last_token_usage": invalidUsage, "model_context_window": 128000]], previousTotals: CodexTokenCountTotals(), model: "gpt-5.4")
        precondition(missingInput.latestUsage == nil, "missing or malformed current input cannot become a fabricated zero-percent reading")
    }
    let genuineZero = CodexTokenCountReducer.reduce(payload: ["info": ["last_token_usage": ["input_tokens": 0]]], previousTotals: CodexTokenCountTotals(), model: "gpt-5.4")
    precondition(genuineZero.latestUsage?.contextWindowUsed == 0, "an explicit genuine zero remains measurable")
    print("PASS: Codex capacity starts unobserved and exact registered model estimates")
}
