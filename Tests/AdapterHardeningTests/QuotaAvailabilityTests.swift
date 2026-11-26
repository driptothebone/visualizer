import Foundation
import ClaudeVisualizerCore

private actor AuthenticationFallbackTransport: HermesCodexQuotaTransport {
    var calls = 0
    var budgets: [TimeInterval] = []
    var failure: HermesCodexQuotaFailure = .signInRequired
    func setFailure(_ value: HermesCodexQuotaFailure) { failure = value }
    func snapshot() -> (Int, [TimeInterval]) { (calls, budgets) }
    func fetch(_ request: URLRequest, timeout: TimeInterval) async throws -> Data {
        calls += 1
        budgets.append(timeout)
        if request.value(forHTTPHeaderField: "Authorization")?.hasSuffix("rejected") == true {
            try await Task.sleep(nanoseconds: 20_000_000)
            throw failure
        }
        return Data(#"{"rate_limit":{"secondary_window":{"used_percent":37,"limit_window_seconds":604800,"reset_at":1800432000}}}"#.utf8)
    }
}

func quotaAuthenticationFallbackTracer() async throws {
    let root = try fixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let token = try syntheticToken("synthetic-account-a")
    let rejected: [String: Any] = ["providers": ["openai-codex": ["tokens": ["access_token": token + "-rejected"]]]]
    try writeStore(rejected, root: root, profile: "target")
    try writeStore(rejected, root: root, profile: "duplicate")
    try writeStore(try syntheticStore("synthetic-account-b"), root: root, profile: "different")
    try writeStore(try syntheticStore("synthetic-account-a"), root: root, profile: "sibling")
    let transport = AuthenticationFallbackTransport()
    let result = await HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
        .scanIfNeeded(orderedProfileNames: ["target", "duplicate", "different", "sibling"], now: now)
    check(result.observation?.targetProfileName == "target" && result.failure == nil,
          "rejected target token may use a different token for the proven same account")
    let (count, budgets) = await transport.snapshot()
    check(count == 2, "duplicate tokens and different accounts are never fallback attempts")
    check(budgets.count == 2 && budgets[0] <= 5 && budgets[1] < budgets[0] && budgets[1] > 0,
          "fallback shares the original aggregate deadline")
    let unavailable = AuthenticationFallbackTransport()
    await unavailable.setFailure(.providerUnavailable)
    let refused = await HermesCodexQuotaScanService(hermesRootURL: root, transport: unavailable)
        .scanIfNeeded(orderedProfileNames: ["target", "sibling"], now: now)
    let refusedCount = await unavailable.snapshot().0
    check(refused.failure == .providerUnavailable && refusedCount == 1,
          "network/provider failures do not fan out credential retries")
    let different = await HermesCodexQuotaScanService(hermesRootURL: root, transport: AuthenticationFallbackTransport())
        .scanIfNeeded(orderedProfileNames: ["target", "different"], now: now)
    check(different.observation == nil && different.failure == .signInRequired,
          "rejected target cannot borrow a different account")
}

func quotaIndependentLocalTracer() async throws {
    let root = try fixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    try Data("not-json".utf8).write(to: root.appendingPathComponent("auth.json"))
    let token = try syntheticToken("synthetic-account-a")
    var local = try syntheticStore("synthetic-account-a")
    local["credential_pool"] = ["openai-codex": [["access_token": token]]]
    try writeStore(local, root: root, profile: "independent")
    let transport = FixtureTransport()
    let result = await HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
        .scanIfNeeded(orderedProfileNames: ["independent", "default"], now: now)
    check(result.observation?.targetProfileName == "independent" && result.failure == nil,
          "complete local override survives malformed unrelated global state, including post-fetch proof")
    try writeStore(try syntheticStore("synthetic-account-a"), root: root, profile: "inherits-pool")
    let inherited = await HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
        .scanIfNeeded(orderedProfileNames: ["inherits-pool"], now: now)
    check(inherited.observation == nil && inherited.failure == .localSourceUnavailable,
          "an unreadable inherited pool still fails closed")
    let global = await HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
        .scanIfNeeded(orderedProfileNames: ["default"], now: now)
    check(global.observation == nil && global.failure == .localSourceUnavailable,
          "malformed intended global account remains unavailable")
}
