import Foundation
import ClaudeVisualizerCore

var assertionCount = 0
func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    assertionCount += 1
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

@main struct AdapterHardeningTests {
    static func main() async throws {
        if ProcessInfo.processInfo.environment["VISUALIZER_CLAUDE_RESILIENCE_TESTS"] == "1" {
            try await claudeUsageResilienceTracer()
            print("PASS: Claude resilience, \(assertionCount) assertions")
            return
        }
        if let focused = ProcessInfo.processInfo.environment["VISUALIZER_QUOTA_REVIEW_CASE"] {
            if focused == "fallback" { try await quotaAuthenticationFallbackTracer() }
            else { try await quotaIndependentLocalTracer() }
            print("PASS: quota availability \(focused), \(assertionCount) assertions")
            return
        }
        try await quotaAuthenticationFallbackTracer()
        try await quotaIndependentLocalTracer()
        let observed = Date(timeIntervalSince1970: 1_800_000_000)
        let payload: [String: Any] = ["rate_limits": ["secondary": [
            "used_percent": 46, "window_minutes": 10_080,
            "resets_at": observed.addingTimeInterval(5 * 86_400).timeIntervalSince1970
        ]]]
        let window = CodexTokenCountReducer.reduce(payload: payload, previousTotals: .init(),
                                                   model: "synthetic-unknown-model", observedAt: observed).rateLimits!.sevenDay!
        let staleAt = observed.addingTimeInterval(19.5 * 3600)
        check(window.isStale(now: staleAt), "recorded rollout must expire before its weekly reset")
        check(window.observedAt == observed && window.usedPercentage == 46,
              "expiry preserves original source time and last reported percentage")
        check(RateLimitDisplayValue(window: window, now: staleAt).percentage == nil,
              "expired rollout is unavailable, never current zero")
        let undated = CodexTokenCountReducer.reduce(payload: payload, previousTotals: .init(), model: "synthetic").rateLimits!.sevenDay!
        check(undated.isStale(now: observed), "undated bounded-age rollout cannot be certified fresh")
        check(HermesCodexUsageRules.collapsedSummary(fallback: "0/0", hermesUsesCodex: true,
                rateLimits: RateLimits(sevenDay: window), now: staleAt) == "No recent weekly reading",
              "native collapsed view cannot label expired rollout fresh")
        print("PASS: rollout age/display tracer")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let service = try String(contentsOf: root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Services/HermesCodexQuotaScanService.swift"))
        check(service.contains("HermesCodexQuotaReader"), "production service must exercise native account orchestration without a checkout or interpreter")
        try await nativeTracer()
        print("PASS: native production account tracer")
        try await accountMatrix()
        try surfaceTracer()
        print("PASS: account matrix and source surfaces")
        try await transportMatrix()
        print("PASS: bounded native transport matrix")
        try await inFlightAccountSwitchTracer()
        print("PASS: in-flight account switch")
        print("PASS: \(assertionCount) assertions")
    }
}
