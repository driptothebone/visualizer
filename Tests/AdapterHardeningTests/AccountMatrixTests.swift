import Foundation
import ClaudeVisualizerCore

func accountMatrix() async throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let root = try fixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let transport = FixtureTransport()
    try writeStore(try syntheticStore("synthetic-account-a"), root: root)
    // Empty store falls back; an explicit empty provider dictionary shadows.
    try writeStore([:], root: root, profile: "empty")
    var result = await HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
        .scanIfNeeded(orderedProfileNames: ["empty"], now: now)
    check(result.observation != nil, "empty profile store uses explicit global fallback")
    try writeStore(["providers": ["openai-codex": [:]]], root: root, profile: "empty")
    result = await HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
        .scanIfNeeded(orderedProfileNames: ["empty", "default"], now: now)
    check(result.observation == nil && result.failure == .signInRequired, "empty provider shadows global and cannot retarget to default")
    // A pool proves every rotation candidate, including cooled but not dead entries.
    let a = try syntheticToken("synthetic-account-a")
    let b = try syntheticToken("synthetic-account-b")
    let pool: [String: Any] = ["providers": ["openai-codex": [:]], "credential_pool": ["openai-codex": [
        ["access_token": a, "priority": 0], ["access_token": b, "last_error_reset_at": now.timeIntervalSince1970 + 10_000]
    ]]]
    try writeStore(pool, root: root, profile: "ambiguous")
    let before = await transport.count()
    result = await HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
        .scanIfNeeded(orderedProfileNames: ["ambiguous", "default"], now: now)
    check(result.failure == .ambiguousAccount && result.observation == nil, "cooled different account remains ambiguous")
    let after = await transport.count()
    check(after == before, "ambiguous intended account makes no network request")
    try writeStore(["credential_pool": ["openai-codex": [["access_token": b, "last_status": "dead"]]]], root: root, profile: "dead")
    result = await HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
        .scanIfNeeded(orderedProfileNames: ["dead"], now: now)
    check(result.observation?.accountFingerprint == AccountFingerprintRules.fingerprint(forStableIdentity: "synthetic-account-a"), "dead pool entry excluded while singleton global fallback remains")
    try writeStore(["providers": ["openai-codex": [:]], "credential_pool": ["openai-codex": [["access_token": a, "last_error_reset_at": now.timeIntervalSince1970 + 10_000]]]], root: root, profile: "cooled")
    result = await HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
        .scanIfNeeded(orderedProfileNames: ["cooled", "default"], now: now)
    check(result.observation?.targetProfileName == "cooled", "same-account sibling supplies quota to uniquely identified cooled target")
    try writeStore(try syntheticStore("synthetic-account-b"), root: root, profile: "different")
    await transport.fail(.providerUnavailable)
    result = await HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
        .scanIfNeeded(orderedProfileNames: ["cooled", "different"], now: now)
    check(result.observation == nil && result.failure == .signInRequired, "different-account sibling cannot supply cooled target")
    await transport.fail(nil)
    await transport.setPayload(Data(#"{"rate_limit":{"secondary_window":{"used_percent":999,"reset_at":1800432000}}}"#.utf8))
    result = await HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
        .scanIfNeeded(orderedProfileNames: ["default"], now: now)
    check(result.failure == .incompatiblePayload && result.observation == nil, "malformed provider percentages fail closed")
    await transport.setPayload(Data("synthetic-private-body-not-json".utf8))
    result = await HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
        .scanIfNeeded(orderedProfileNames: ["default"], now: now)
    check(result.failure == .incompatiblePayload, "malformed JSON classified as incompatible, never raw error text")
    let local = root.appendingPathComponent("profiles/broken")
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    try Data(repeating: 65, count: HermesCodexQuotaReader.maximumBytes + 1).write(to: local.appendingPathComponent("auth.json"))
    result = await HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
        .scanIfNeeded(orderedProfileNames: ["broken"], now: now)
    check(result.failure == .localSourceUnavailable, "local read byte cap and diagnostic")
    result = await HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
        .scanIfNeeded(orderedProfileNames: ["../outside"], now: now)
    check(result.failure == .localSourceUnavailable, "profile path traversal rejected before read")
    let siblingTransport = FixtureTransport()
    result = await HermesCodexQuotaScanService(hermesRootURL: root, transport: siblingTransport)
        .scanIfNeeded(orderedProfileNames: ["default", "broken"], now: now)
    check(result.observation != nil && result.failure == nil,
          "an unreadable unrelated sibling must not block the valid intended account")
    let oldWindow = RateLimits.RateWindow(usedPercentage: 37, resetsAt: now.addingTimeInterval(86_400),
        windowType: .sevenDay, canBeStaleImmediatelyAfterReset: false,
        observedAt: now.addingTimeInterval(-601), maximumObservationAge: 600)
    let freshWindow = RateLimits.RateWindow(usedPercentage: 39, resetsAt: now.addingTimeInterval(86_400),
        windowType: .sevenDay, canBeStaleImmediatelyAfterReset: false,
        observedAt: now, maximumObservationAge: 600)
    let chosen = HermesCodexAccountSelectionRules.selectLocalRateLimits(
        rollout: RateLimits(sevenDay: freshWindow), hermes: RateLimits(sevenDay: oldWindow),
        hermesAccountFingerprint: "synthetic-account", rolloutAccountFingerprint: "synthetic-account", now: now)
    check(chosen?.source == .rollout && chosen?.rateLimits.sevenDay?.usedPercentage == 39,
          "stale retained Hermes quota must not mask a fresh proven-same-account rollout")
    for otherFingerprint in [nil, "other-account"] as [String?] {
        let different = HermesCodexAccountSelectionRules.selectLocalRateLimits(
            rollout: RateLimits(sevenDay: freshWindow), hermes: RateLimits(sevenDay: oldWindow),
            hermesAccountFingerprint: "synthetic-account", rolloutAccountFingerprint: otherFingerprint, now: now)
        check(different?.source == .hermes, "freshness never permits substitution from an unproved or different account")
    }
    for failure in [HermesCodexQuotaFailure.timeout, .providerUnavailable, .signInRequired, .cancelled] {
        await transport.fail(failure)
        result = await HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
            .scanIfNeeded(orderedProfileNames: ["default"], now: now)
        check(result.failure == failure && result.observation == nil, "bounded typed failure \(failure.rawValue)")
    }
}

func surfaceTracer() throws {
    let source: [String: Any] = ["schemaVersion": 1, "generatedAt": "2027-01-15T08:00:00Z", "sessions": [],
        "rateLimits": ["codex": ["failureCode": "timeout", "weeklySource": "Hermes Codex account API",
            "weeklyFetchedAt": "2027-01-15T07:00:00Z", "weekly": ["reportedPercent": 37,
                "resetsAt": "2027-01-20T08:00:00Z", "observedAt": "2027-01-15T07:00:00Z", "isStale": true]]]]
    let data = try JSONSerialization.data(withJSONObject: source)
    let projected = try JSONSerialization.jsonObject(with: NetworkStateProjection.encode(data)) as! [String: Any]
    let limits = (projected["rateLimits"] as! [String: [String: Any]])["codex"]!
    check(limits["failureCode"] as? String == "timeout", "web/peer projection preserves sanitized source diagnostic")
    check(limits["weeklySource"] as? String == "Hermes Codex account API", "web/peer projection preserves known provenance")
    check(limits["weeklyFetchedAt"] as? String == "2027-01-15T07:00:00Z", "projection never re-ages original observation")
    let window = limits["weekly"] as! [String: Any]
    check(window["usagePercent"] == nil && window["isStale"] as? Bool == true, "projected stale reading never fresh zero")
    let peer = PeerRateWindow(usagePercent: 37, reportedPercent: 37,
        resetsAt: Date(timeIntervalSince1970: 1_800_432_000), observedAt: Date(timeIntervalSince1970: 1_800_000_000), isStale: false)
    let adapted = PeerRules.rateLimits(from: PeerRateLimits(weekly: peer), now: Date(timeIntervalSince1970: 1_800_000_601))
    check(adapted?.sevenDay == nil, "advancing peer export cannot re-age expired account observation")
    let snapshot = ReadOnlyLiveSnapshot(export: data)!
    check(snapshot.capacity.first?.usedPercent == nil && snapshot.capacity.first?.freshness == "stale", "CLI projection preserves stale, not zero/fresh")
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let query = try String(contentsOf: root.appendingPathComponent("Sources/ClaudeVisualizerCore/ReadOnlyQueryService.swift"))
    check(query.contains("state.failureCode"), "CLI capacity response must carry safe source failure")
    check(snapshot.capacity.first?.failureCode == "timeout" && snapshot.capacity.first?.source == "Hermes Codex account API", "CLI model carries source diagnostic and provenance")
    let response = ReadOnlyQueryService(sources: .init(liveSnapshot: snapshot))
        .handle(.init(route: .capacity), caller: .loopback())
    check(response.status == 200, "real capacity handler accepts safe source diagnostics")
    let document = try JSONSerialization.jsonObject(with: response.body) as! [String: Any]
    let state = (document["states"] as? [[String: Any]])?.first
    check(state?["failureCode"] as? String == "timeout" && state?["freshness"] as? String == "stale",
          "actual CLI/API capacity response preserves diagnostic and stale state")
    check(state?["usedPercent"] == nil && state?["observedAtMs"] != nil, "capacity response retains age, never stale zero")
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let peerLimits = try decoder.decode(PeerRateLimits.self, from: JSONSerialization.data(withJSONObject: limits))
    check(peerLimits.failureCode == "timeout" && peerLimits.weeklyFetchedAt != nil, "actual peer decoder carries original provenance and source failure")
    let freshRow = ReadOnlyCapacityState(provider: "codex", window: "weekly", freshness: "fresh",
        observedAtMs: 1_800_000_000_000, usedPercent: 37)
    let expiredResponse = ReadOnlyQueryService(sources: .init(localCapacity: [freshRow]))
        .handle(.init(route: .capacity), caller: .loopback(), now: Date(timeIntervalSince1970: 1_800_000_601))
    let expiredDocument = try JSONSerialization.jsonObject(with: expiredResponse.body) as! [String: Any]
    let expiredState = (expiredDocument["states"] as? [[String: Any]])?.first
    check(expiredState?["freshness"] as? String == "stale" && expiredState?["usedPercent"] == nil,
          "new API request time cannot re-age a frozen Codex observation")
}
