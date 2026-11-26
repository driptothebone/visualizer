import Foundation
import ClaudeVisualizerCore

// All tokens/state below are synthetic. No provider, CLI, profiles or app ports.
func syntheticToken(_ account: String) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: ["https://api.openai.com/auth": ["chatgpt_account_id": account]])
    let body = data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    return "synthetic.\(body).not-a-signature"
}
func syntheticStore(_ account: String) throws -> [String: Any] {
    ["providers": ["openai-codex": ["tokens": ["access_token": try syntheticToken(account)]]]]
}
func fixtureRoot() throws -> URL {
    guard let directory = ProcessInfo.processInfo.environment["VISUALIZER_ADAPTER_FIXTURE_ROOT"] else {
        fatalError("explicit synthetic fixture root required")
    }
    let root = URL(fileURLWithPath: directory).appendingPathComponent("synthetic-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}
func writeStore(_ store: [String: Any], root: URL, profile: String = "default") throws {
    let home = profile == "default" ? root : root.appendingPathComponent("profiles").appendingPathComponent(profile)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: store).write(to: home.appendingPathComponent("auth.json"))
}
actor FixtureTransport: HermesCodexQuotaTransport {
    var calls = 0
    var failure: HermesCodexQuotaFailure?
    var payload = Data(#"{"rate_limit":{"secondary_window":{"used_percent":37,"limit_window_seconds":604800,"reset_at":1800432000}},"ignored":"synthetic-private-value"}"#.utf8)
    func fail(_ failure: HermesCodexQuotaFailure?) { self.failure = failure }
    func setPayload(_ data: Data) { payload = data }
    func count() -> Int { calls }
    func fetch(_ request: URLRequest, timeout: TimeInterval) async throws -> Data {
        calls += 1
        check(request.url?.absoluteString == "https://chatgpt.com/backend-api/wham/usage", "fixed HTTPS origin")
        check(request.httpMethod == "GET" && timeout <= 5, "bounded read-only request")
        check(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer synthetic.") == true, "synthetic credentials only")
        check(request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "synthetic-account-a"
                || request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "synthetic-account-b", "selected account header")
        if let failure { throw failure }
        return payload
    }
}

func nativeTracer() async throws {
    let root = try fixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    try writeStore(try syntheticStore("synthetic-account-a"), root: root)
    let originalAuth = try Data(contentsOf: root.appendingPathComponent("auth.json"))
    let transport = FixtureTransport()
    let service = HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
    let result = await service.scanIfNeeded(orderedProfileNames: ["configured-global-only", "default"], now: now)
    check(!FileManager.default.fileExists(atPath: root.appendingPathComponent("hermes-agent").path), "no checkout/interpreter fixture")
    check(result.observation?.rateLimits.sevenDay?.usedPercentage == 37 && result.failure == nil, "actual app actor succeeds with missing profile file and explicit global fallback")
    check(result.observation?.targetProfileName == "configured-global-only", "global fallback preserves intended profile")
    check(result.observation?.accountFingerprint == AccountFingerprintRules.fingerprint(forStableIdentity: "synthetic-account-a"), "native SHA256 correlator parity")
    let afterAuth = try Data(contentsOf: root.appendingPathComponent("auth.json"))
    check(afterAuth == originalAuth, "native production service never writes source auth")
    check(!String(reflecting: result).contains("synthetic.") && !String(reflecting: result).contains(root.path), "result exposes no credentials or private paths")
    let count = await transport.count()
    check(count == 1, "same-account multi-profile request is deduplicated")
    await transport.fail(.timeout)
    let retained = await service.scanIfNeeded(orderedProfileNames: ["configured-global-only", "default"], now: now.addingTimeInterval(301))
    check(retained.failure == .timeout && retained.observation?.fetchedAt == now, "transient failure retains original timestamp and typed error")
    let stale = await service.scanIfNeeded(orderedProfileNames: ["configured-global-only", "default"], now: now.addingTimeInterval(901))
    check(stale.observation?.rateLimits.sevenDay?.isStale(now: now.addingTimeInterval(901)) == true, "last-good expires without being erased or re-aged")
    try writeStore(try syntheticStore("synthetic-account-b"), root: root)
    let switched = await service.scanIfNeeded(orderedProfileNames: ["configured-global-only", "default"], now: now.addingTimeInterval(902))
    check(switched.observation == nil && switched.failure == .timeout, "account switch immediately invalidates previous account last-good")
    let retryTransport = FixtureTransport()
    await retryTransport.fail(.providerUnavailable)
    let retryService = HermesCodexQuotaScanService(hermesRootURL: root, transport: retryTransport)
    _ = await retryService.scanIfNeeded(orderedProfileNames: ["default"], now: now)
    _ = await retryService.scanIfNeeded(orderedProfileNames: ["default"], now: now.addingTimeInterval(1))
    let retryCount = await retryTransport.count()
    check(retryCount == 1, "unavailable account request must respect thirty-second retry throttle without a cached value")
}
