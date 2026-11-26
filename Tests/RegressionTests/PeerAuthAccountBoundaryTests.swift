import Foundation
import ClaudeVisualizerCore

func accountBoundaryChecks(_ expect: (Bool, String) -> Void) throws {
    // Match wire timestamp precision so the fixture tests identity, not the
    // separate observedAt tie-break in RateLimits.merged.
    let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    let iso = ISO8601DateFormatter()
    let raw = try JSONSerialization.data(withJSONObject: [
        "schemaVersion": 1, "generatedAt": iso.string(from: now), "sessions": [],
        "rateLimits": ["claude": ["weeklyAccountFingerprint": "fixture-account-a", "fiveHour": [
            "usagePercent": 90, "reportedPercent": 90, "observedAt": iso.string(from: now),
            "resetsAt": iso.string(from: now.addingTimeInterval(3600)), "isStale": false
        ]]]
    ])
    let realPeer = try PeerState.decode(NetworkStateProjection.encode(raw))
    let peer = realPeer.rateLimits?["claude"]
    expect(PeerRules.accountMatches(localFingerprint: "fixture-account-a", peer: peer), "real peer pseudonym still proves same account")
    expect(PeerRules.accountsDiffer(localFingerprint: "fixture-account-b", peer: peer), "real peer mismatched account remains different")
    let local = RateLimits(fiveHour: .init(usedPercentage: 25, resetsAt: now.addingTimeInterval(3600), windowType: .fiveHour, canBeStaleImmediatelyAfterReset: false, observedAt: now))
    let same = PeerRules.sharedRateLimits(local: local, localAccountFingerprint: "fixture-account-a", peer: peer, peerFreshness: .live, now: now)
    expect(same?.fiveHour?.usedPercentage == 90, "same-account true peer reconciles quota")
    let different = PeerRules.sharedRateLimits(local: local, localAccountFingerprint: "fixture-account-b", peer: peer, peerFreshness: .live, now: now)
    expect(different?.fiveHour?.usedPercentage == 25, "mismatched-account peer never overrides local quota")

    // Produce real dashboard bytes rather than inventing a correlator fixture.
    let dto = try DashboardStateDTO(legacyExport: raw, correlatorKey: Data(repeating: 7, count: 32))
    let dashboard = try JSONEncoder().encode(dto)
    let object = try JSONSerialization.jsonObject(with: dashboard) as! [String: Any]
    let limits = (object["rateLimits"] as! [String: [String: Any]])["claude"]!
    expect(limits["weeklyAccountCorrelator"] != nil && limits["weeklyAccountFingerprint"] == nil,
           "modern dashboard has a scoped correlator, not peer account proof")
    let fallback = try PeerState.decode(dashboard).rateLimits?["claude"]
    expect(fallback?.weeklyAccountFingerprint == nil, "decoder must not reinterpret dashboard correlator as account fingerprint")
    expect(!PeerRules.accountMatches(localFingerprint: "fixture-account-a", peer: fallback), "same underlying dashboard account still cannot prove peer identity")
    let unproven = PeerRules.sharedRateLimits(local: local, localAccountFingerprint: "fixture-account-a", peer: fallback, peerFreshness: .live, now: now)
    expect(unproven?.fiveHour?.usedPercentage == 25, "dashboard fallback cannot launder account identity into a quota merge")
}
