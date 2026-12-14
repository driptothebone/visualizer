import Foundation

let now = Date(timeIntervalSince1970: 1_800_000_000)
let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["QUOTA_TEST_SCRATCH"]!)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
let url = root.appendingPathComponent("history-\(UUID().uuidString).json")
defer { try? FileManager.default.removeItem(at: url) }
let scope = QuotaHistoryScope(provider: "claude", source: "usage-api", profile: "local")
let owner = String(repeating: "a", count: 20)
let row = QuotaHistoryRecord(scope: scope, account: owner, windowID: "weekly", durationMinutes: 10080,
    percentage: 30, observedAt: now, resetsAt: now.addingTimeInterval(600))
let store = QuotaHistoryStore(url: url, now: now)
try store.record([row], now: now)
let restored = QuotaHistoryStore(url: url, now: now.addingTimeInterval(86400))
let history = restored.read(scope: scope, account: owner, since: nil, now: now.addingTimeInterval(86400))
assert(history.count == 1 && history[0].record.percentage == 30)
assert(history[0].record.observedAt == now && history[0].currentUnknown)
assert(history[0].ownershipVerified)
print("PASS reboot preserves 30%, original observedAt, reset passed -> current unknown")
let otherOwner = String(repeating: "b", count: 20)
assert(restored.read(scope: scope, account: otherOwner, since: nil, now: now).isEmpty)
assert(restored.read(scope: scope, account: owner, since: now.addingTimeInterval(1), now: now).isEmpty)
let otherProfile = QuotaHistoryScope(provider: "claude", source: "usage-api", profile: otherOwner)
assert(restored.read(scope: otherProfile, account: owner, since: nil, now: now).isEmpty)
let unverified = restored.read(scope: scope, account: nil, since: nil, now: now)
assert(unverified.count == 1 && !unverified[0].ownershipVerified)
print("PASS account/profile isolation, switch cutoff, missing identity explicitly unverified")
let model = QuotaHistoryRecord(scope: scope, account: owner, windowID: "model_weekly", durationMinutes: 10080,
    percentage: 74, observedAt: now.addingTimeInterval(2), resetsAt: now.addingTimeInterval(600))
try restored.record([model], now: now.addingTimeInterval(2))
try restored.record([], now: now.addingTimeInterval(3)) // failed refresh does not replace success
assert(restored.read(scope: scope, account: owner, since: nil, now: now.addingTimeInterval(3)).count == 2)
let zero = QuotaHistoryRecord(scope: scope, account: owner, windowID: "weekly", durationMinutes: 10080,
    percentage: 0, observedAt: now.addingTimeInterval(4), resetsAt: now.addingTimeInterval(700))
try restored.record([zero], now: now.addingTimeInterval(4))
let sparse = restored.read(scope: scope, account: owner, since: nil, now: now.addingTimeInterval(4))
assert(sparse.first(where: { $0.record.windowID == "weekly" })?.record.percentage == 0)
assert(sparse.first(where: { $0.record.windowID == "model_weekly" })?.record.percentage == 74)
print("PASS failure and sparse/model updates retain independent windows, genuine zero replaces 30")
let future = QuotaHistoryRecord(scope: scope, account: owner, windowID: "future", durationMinutes: 300,
    percentage: 99, observedAt: now.addingTimeInterval(100), resetsAt: now.addingTimeInterval(600))
try restored.record([future], now: now)
assert(restored.read(scope: scope, account: owner, since: nil, now: now.addingTimeInterval(100)).count == 2)
let clockBack = QuotaHistoryStore(url: url, now: now.addingTimeInterval(-1))
assert(clockBack.read(scope: scope, account: owner, since: nil, now: now).isEmpty)
try Data("not JSON".utf8).write(to: url)
assert(QuotaHistoryStore(url: url, now: now).read(scope: scope, account: owner, since: nil, now: now).isEmpty)
print("PASS future clock and corrupt file fail closed")
// Safe presentation is a separate type: no account/profile correlator can leave it.
let presentation = QuotaHistoryPresentation(unverified[0])
let encoded = String(decoding: try JSONEncoder().encode(presentation), as: UTF8.self)
assert(!encoded.contains(owner) && !encoded.contains("account\""))
assert(presentation.percentage == 30 && presentation.currentUnknown && !presentation.ownershipVerified)
print("PASS historical export cannot leak account/profile and never becomes current")
let identity = QuotaHistoryWindowIdentity(provider: "claude", windowID: "weekly", durationMinutes: 10080)
assert(QuotaHistoryPolicy.select([unverified[0]], current: [identity]).isEmpty) // genuine current zero is evidence too
assert(QuotaHistoryPolicy.select([unverified[0]], current: []).first?.percentage == 30)
assert(QuotaHistoryWindowIdentity(provider: "codex", windowID: "codex", durationMinutes: 10080)
    == QuotaHistoryWindowIdentity(provider: "codex", windowID: "weekly", durationMinutes: 10080))
assert(QuotaHistoryWindowIdentity(provider: "codex", windowID: "modelA", durationMinutes: 10080)
    != QuotaHistoryWindowIdentity(provider: "codex", windowID: "weekly", durationMinutes: 10080))
print("PASS pure history policy never masks genuine current zero; model identities stay independent")
let providersURL = root.appendingPathComponent("providers-\(UUID().uuidString).json")
defer { try? FileManager.default.removeItem(at: providersURL) }
let providersStore = QuotaHistoryStore(url: providersURL, now: now)
for provider in ["claude", "codex", "glm", "kimi"] {
    let source = provider == "claude" ? "usage-api" : "connector"
    let scope = QuotaHistoryScope(provider: provider, source: source, profile: "local")
    try providersStore.record([QuotaHistoryRecord(scope: scope, account: owner, windowID: "modelA", durationMinutes: 300,
        percentage: 30, observedAt: now, resetsAt: now.addingTimeInterval(300))], now: now)
}
let providersRestart = QuotaHistoryStore(url: providersURL, now: now.addingTimeInterval(86400))
for provider in ["claude", "codex", "glm", "kimi"] {
    let scope = QuotaHistoryScope(provider: provider, source: provider == "claude" ? "usage-api" : "connector", profile: "local")
    let retained = providersRestart.read(scope: scope, account: owner, since: nil, now: now.addingTimeInterval(86400))
    assert(retained.count == 1 && retained[0].record.percentage == 30 && retained[0].record.observedAt == now)
}
let permissions = try FileManager.default.attributesOfItem(atPath: providersURL.path)[.posixPermissions] as! NSNumber
assert(permissions.intValue & 0o777 == 0o600)
let ambiguousScope = QuotaHistoryScope(provider: "glm", source: "connector", profile: "local")
try providersStore.record([QuotaHistoryRecord(scope: ambiguousScope, account: otherOwner, windowID: "modelA", durationMinutes: 300,
    percentage: 44, observedAt: now.addingTimeInterval(1), resetsAt: nil)], now: now.addingTimeInterval(1))
assert(providersStore.read(scope: ambiguousScope, account: nil, since: nil, now: now.addingTimeInterval(1)).isEmpty)
print("PASS all four providers survive overnight/restart, file is owner-only, ambiguous ownership withheld")
let boundedURL = root.appendingPathComponent("bounded-\(UUID().uuidString).json")
defer { try? FileManager.default.removeItem(at: boundedURL) }
let bounded = QuotaHistoryStore(url: boundedURL, now: now)
let many = (0..<300).map { index in
    QuotaHistoryRecord(scope: ambiguousScope, account: owner, windowID: "model_\(index)", durationMinutes: 300,
        percentage: 30, observedAt: now, resetsAt: nil)
}
try bounded.record(many, now: now)
assert(bounded.read(scope: ambiguousScope, account: owner, since: nil, now: now).count == QuotaHistoryStore.maximumRecords)
assert(QuotaHistoryStore(url: boundedURL, now: now).read(scope: ambiguousScope, account: owner, since: nil, now: now).count == QuotaHistoryStore.maximumRecords)
let bytes = try Data(contentsOf: boundedURL)
assert(bytes.count <= QuotaHistoryStore.maximumBytes)
try Data("{\"version\":2,\"records\":[]}".utf8).write(to: boundedURL)
assert(QuotaHistoryStore(url: boundedURL, now: now).read(scope: ambiguousScope, account: owner, since: nil, now: now).isEmpty)
print("PASS persisted store is bounded and unknown schema fails closed")
let mixed = [unverified[0], QuotaHistoryValue(record: QuotaHistoryRecord(
    scope: QuotaHistoryScope(provider: "claude", source: "statusline", profile: "local"),
    account: otherOwner, windowID: "fiveHour", durationMinutes: 300,
    percentage: 45, observedAt: now, resetsAt: nil), ownershipVerified: false, currentUnknown: true)]
assert(QuotaHistoryPolicy.select(mixed, current: []).isEmpty)
print("PASS mixed source ownership withheld at provider boundary")

// Peer snapshot -> production proof/freshness validator -> durable store -> restart.
let peerID = QuotaHistoryCapture.peerScope(enabled: true, lan: "", tailscale: "100.64.0.42",
    authenticationRefused: false, credentialBlocked: false)!
let peerScope = QuotaHistoryScope(provider: "claude", source: "peer", profile: peerID)
let peerURL = root.appendingPathComponent("peer-\(UUID().uuidString).json")
defer { try? FileManager.default.removeItem(at: peerURL) }
let peerStore = QuotaHistoryStore(url: peerURL, now: now)
let peerProof = NetworkStateProjection.accountPseudonym(owner)
let peerWindow = PeerRateWindow(usagePercent: 61, reportedPercent: 61,
    resetsAt: now.addingTimeInterval(600), observedAt: now, isStale: false)
let peerReading = PeerRateLimits(weekly: peerWindow, weeklyAccountFingerprint: peerProof)
let captured = QuotaHistoryCapture.peer(peerReading, provider: "claude", peerID: peerID,
    localAccount: owner, local: nil, now: now)
assert(captured.count == 1 && captured[0].observedAt == now && captured[0].percentage == 61)
try peerStore.record(captured, now: now)
try peerStore.record(QuotaHistoryCapture.peer(nil, provider: "claude", peerID: peerID,
    localAccount: owner, local: nil, now: now.addingTimeInterval(86400)), now: now.addingTimeInterval(86400))
let peerRestart = QuotaHistoryStore(url: peerURL, now: now.addingTimeInterval(86400))
let retainedPeer = peerRestart.read(scope: peerScope, account: owner, since: nil, now: now.addingTimeInterval(86400))
assert(retainedPeer.count == 1 && retainedPeer[0].record.percentage == 61
    && retainedPeer[0].record.observedAt == now && retainedPeer[0].record.resetsAt == now.addingTimeInterval(600))
let peerPresentation = QuotaHistoryPolicy.select(retainedPeer, current: [])
assert(peerPresentation.count == 1 && peerPresentation[0].source == "peer")
assert(!peerPresentation[0].currentUnknown && peerPresentation[0].weeklyPercentage(now: now) == 61)
assert(peerPresentation[0].weeklyPercentage(now: now.addingTimeInterval(600)) == 0)
assert(QuotaHistoryPolicy.select(retainedPeer, current: [identity]).isEmpty)
assert(peerRestart.read(scope: peerScope, account: otherOwner, since: nil, now: now).isEmpty)
let unverifiedPeer = peerRestart.read(scope: peerScope, account: nil, since: nil, now: now)
assert(unverifiedPeer.count == 1 && !unverifiedPeer[0].ownershipVerified)
let unknownPeer = QuotaHistoryPolicy.select(unverifiedPeer, current: [])
assert(unknownPeer.count == 1 && unknownPeer[0].currentUnknown && unknownPeer[0].source == "peer")
assert(unknownPeer[0].weeklyPercentage(now: now) == nil)
assert(QuotaHistoryCapture.peer(peerReading, provider: "claude", peerID: peerID,
    localAccount: otherOwner, local: nil, now: now).isEmpty)
assert(QuotaHistoryCapture.peer(PeerRateLimits(weekly: peerWindow), provider: "claude", peerID: peerID,
    localAccount: nil, local: nil, now: now).isEmpty)
assert(QuotaHistoryCapture.peer(peerReading, provider: "claude", peerID: peerID,
    localAccount: nil, local: RateLimits(sevenDay: .init(usedPercentage: 1, resetsAt: now,
        windowType: .sevenDay, observedAt: now)), now: now).isEmpty)
assert(QuotaHistoryCapture.peer(peerReading, provider: "claude", peerID: peerID,
    localAccount: nil, local: nil, now: now).count == 1)
// Late delivery preserves history without making the old percentage current again.
let tomorrow = now.addingTimeInterval(86400)
assert(QuotaHistoryCapture.peer(peerReading, provider: "claude", peerID: peerID,
    localAccount: owner, local: nil, now: tomorrow) == captured)
assert(PeerRules.rateLimits(from: peerReading, now: tomorrow)?.sevenDay?.effectivePercentage(now: tomorrow) == 0)
assert(QuotaHistoryCapture.peer(peerReading, provider: "claude", peerID: peerID,
    localAccount: owner, local: nil, now: now.addingTimeInterval(-1)).isEmpty)
for (enabled, refused, blocked) in [(false, false, false), (true, true, false), (true, false, true)] {
    assert(QuotaHistoryCapture.peerScope(enabled: enabled, lan: "", tailscale: "100.64.0.42",
        authenticationRefused: refused, credentialBlocked: blocked) == nil)
}
let changedPeerID = QuotaHistoryCapture.peerScope(enabled: true, lan: "", tailscale: "100.64.0.43",
    authenticationRefused: false, credentialBlocked: false)!
assert(peerID != changedPeerID)
assert(peerRestart.read(scope: .init(provider: "claude", source: "peer", profile: changedPeerID),
    account: owner, since: nil, now: now).isEmpty)
let peerZero = PeerRateLimits(weekly: PeerRateWindow(usagePercent: 0, reportedPercent: 0,
    resetsAt: now.addingTimeInterval(700), observedAt: now.addingTimeInterval(1), isStale: false),
    weeklyAccountFingerprint: peerProof)
try peerStore.record(QuotaHistoryCapture.peer(peerZero, provider: "claude", peerID: peerID,
    localAccount: owner, local: nil, now: now.addingTimeInterval(1)), now: now.addingTimeInterval(1))
assert(peerStore.read(scope: peerScope, account: owner, since: nil, now: now.addingTimeInterval(1))[0].record.percentage == 0)
try peerStore.revokePeer(peerID)
let revokedRestart = QuotaHistoryStore(url: peerURL, now: now.addingTimeInterval(86400))
assert(revokedRestart.read(scope: peerScope, account: owner, since: nil, now: now.addingTimeInterval(86400)).isEmpty)
print("PASS peer original observation survives failure, overnight/reset and restart; zero and proof/config/auth isolation; refusal durable revocation")

// Actual lane publication: display copies age to unavailable while the committed
// successful observation remains suitable for last-success persistence.
let success = SubscriptionCapacityObservation(providerID: .codex, state: .fresh,
    accountFingerprint: .init(digest: owner), accountConfidence: .identified,
    windows: [.init(limitID: "codex", durationMinutes: 10080, usedPercent: 32,
        resetsAt: now.addingTimeInterval(600), observedAt: now),
        .init(limitID: "modelA", durationMinutes: 10080, usedPercent: 74, observedAt: now)],
    sourceAuthority: .officialAppServer, observedAt: now,
    refreshPolicy: .init(cacheTTL: 10, unavailableAfter: 20))
var lane = SubscriptionLaneBookkeeping()
lane.commit(state: .fresh, observation: success, receipt: nil, now: now)
assert(lane.displayObservation(now: now.addingTimeInterval(86400))?.state == .unavailable)
let lateCapture = QuotaHistoryCapture.capacity(lane.observation!, now: now.addingTimeInterval(86400))
assert(lateCapture.count == 2 && lateCapture.allSatisfy { $0.observedAt == now })
let sparseSuccess = SubscriptionCapacityObservation(providerID: .codex, state: .partial,
    accountFingerprint: .init(digest: owner), accountConfidence: .identified,
    windows: [.init(limitID: "codex", durationMinutes: 10080, usedPercent: 0, observedAt: now.addingTimeInterval(1))],
    sourceAuthority: .officialAppServer, observedAt: now.addingTimeInterval(1), refreshPolicy: .codexAppServer)
try providersStore.record(lateCapture, now: now.addingTimeInterval(86400))
lane.commit(state: .partial, observation: sparseSuccess, receipt: nil, now: now.addingTimeInterval(1))
try providersStore.record(QuotaHistoryCapture.capacity(lane.observation!, now: now.addingTimeInterval(1)), now: now.addingTimeInterval(1))
lane.commit(state: .failed, observation: success.withState(.failed), receipt: nil, now: now.addingTimeInterval(2))
assert(QuotaHistoryCapture.capacity(lane.observation!, now: now.addingTimeInterval(2)).isEmpty)
let afterFailure = providersStore.read(scope: .init(provider: "codex", source: "connector", profile: "local"),
    account: owner, since: nil, now: now.addingTimeInterval(86400))
assert(afterFailure.contains { $0.record.windowID == "modelA" && $0.record.percentage == 74 })
assert(afterFailure.contains { $0.record.windowID == "codex" && $0.record.percentage == 0 })
print("PASS actual lane publication preserves sparse/model successes despite unavailable display and failed latest attempt")

// Real DTO/projection pipeline, not a JavaScript fixture inserted after privacy.
let wallNow = Date().addingTimeInterval(-86400)
let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
let localRecord = QuotaHistoryRecord(scope: scope, account: owner,
    windowID: "weekly", durationMinutes: 10080, percentage: 30, observedAt: wallNow,
    resetsAt: wallNow.addingTimeInterval(600))
// Only the unverified weekly row belongs on the history-only wire channel.
let safeLocal = QuotaHistoryPresentation(.init(record: localRecord, ownershipVerified: false, currentUnknown: true))
let verifiedLocal = QuotaHistoryPresentation(.init(record: localRecord, ownershipVerified: true, currentUnknown: true))
let safeRow = try JSONSerialization.jsonObject(with: encoder.encode(safeLocal)) as! [String: Any]
let verifiedRow = try JSONSerialization.jsonObject(with: encoder.encode(verifiedLocal)) as! [String: Any]
var poison = safeRow; poison["account"] = owner; poison["profile"] = "private-profile"; poison["unknownMetadata"] = "private-data"
let raw = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "sessions": [], "quotaHistory": [poison, verifiedRow]])
let projected = try NetworkStateProjection.encode(raw)
let projectedObject = try JSONSerialization.jsonObject(with: projected) as! [String: Any]
let projectedRows = projectedObject["quotaHistory"] as! [[String: Any]]
assert(projectedRows.count == 1 && projectedRows[0]["percentage"] as? Int == 30)
assert(projectedRows[0]["ownershipVerified"] as? Bool == false)
assert(Set(projectedRows[0].keys) == Set(safeRow.keys))
assert(projectedRows[0]["observedAt"] as? String == safeRow["observedAt"] as? String)
assert(!String(decoding: projected, as: UTF8.self).contains(owner))
let secondDTO = try JSONEncoder().encode(DashboardStateDTO(legacyExport: projected))
let dashboardRows = (try JSONSerialization.jsonObject(with: secondDTO) as! [String: Any])["quotaHistory"] as! [[String: Any]]
assert(dashboardRows.count == 1 && dashboardRows[0]["currentUnknown"] as? Bool == true)
let decodedHistoryOnly = try PeerState.decode(projected)
assert(decodedHistoryOnly.rateLimits?.isEmpty != false)
assert(QuotaHistoryCapture.peer(decodedHistoryOnly.rateLimits?["claude"], provider: "claude", peerID: peerID,
    localAccount: owner, local: nil, now: now).isEmpty)
// Peer-origin records stay visible on the receiving machine's local dashboard,
// but cannot make a forwarding loop through the peer network export.
var remoteRow = safeRow; remoteRow["source"] = "peer"
let receivedExport = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "sessions": [], "quotaHistory": [remoteRow]])
let localDTO = try JSONEncoder().encode(DashboardStateDTO(legacyExport: receivedExport))
let localHistoryRows = (try JSONSerialization.jsonObject(with: localDTO) as! [String: Any])["quotaHistory"] as! [[String: Any]]
assert(localHistoryRows.count == 1)
let noLoop = try NetworkStateProjection.encode(receivedExport)
let noLoopRows = (try JSONSerialization.jsonObject(with: noLoop) as! [String: Any])["quotaHistory"] as! [[String: Any]]
assert(noLoopRows.isEmpty)
let correlatorRaw = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "sessions": [], "rateLimits": ["claude": [
    "weeklyAccountFingerprint": owner, "weekly": ["usagePercent": 30, "reportedPercent": 30, "isStale": false,
        "resetsAt": ISO8601DateFormatter().string(from: now.addingTimeInterval(600)),
        "observedAt": ISO8601DateFormatter().string(from: now)]]]])
let correlatorOnly = try PeerState.decode(JSONEncoder().encode(DashboardStateDTO(legacyExport: correlatorRaw)))
assert(QuotaHistoryCapture.peer(correlatorOnly.rateLimits?["claude"], provider: "claude", peerID: peerID,
    localAccount: owner, local: nil, now: now).isEmpty)
let peerWire = try PeerState.decode(NetworkStateProjection.encode(correlatorRaw))
let wireCapture = QuotaHistoryCapture.peer(peerWire.rateLimits?["claude"], provider: "claude", peerID: peerID,
    localAccount: owner, local: nil, now: now)
assert(wireCapture.count == 1 && wireCapture[0].percentage == 30 && wireCapture[0].observedAt == now)
var invalidRow = safeRow; invalidRow["percentage"] = 101
var invalidSource = safeRow; invalidSource["source"] = "private-profile"
let invalidExport = try JSONSerialization.data(withJSONObject: ["sessions": [], "quotaHistory": [invalidRow, invalidSource]])
let invalidNetwork = try JSONSerialization.jsonObject(with: NetworkStateProjection.encode(invalidExport)) as! [String: Any]
assert((invalidNetwork["quotaHistory"] as! [[String: Any]]).isEmpty)
let largeExport = try JSONSerialization.data(withJSONObject: ["sessions": [], "quotaHistory": Array(repeating: safeRow, count: 300)])
let boundedNetwork = try JSONSerialization.jsonObject(with: NetworkStateProjection.encode(largeExport)) as! [String: Any]
assert((boundedNetwork["quotaHistory"] as! [[String: Any]]).count == 256)
let roundtripFile = root.appendingPathComponent("history-projection.json")
try secondDTO.write(to: roundtripFile)
print("PASS real network/dashboard projection roundtrip preserves sanitized origin-only history, strips identifiers, and cannot grant quota proof")
