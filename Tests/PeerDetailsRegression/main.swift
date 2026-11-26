import Foundation
import ClaudeVisualizerCore

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

// Decode the real on-wire child shape, rather than replacing the peer decoder.
// Reflection permits this regression to run against the old public type too:
// the old decoder silently discards the exported model instead of failing JSON.
func optionalString(_ value: Any, property: String) -> String? {
    guard let member = Mirror(reflecting: value).children.first(where: { $0.label == property })?.value else {
        return nil
    }
    return member as? String ?? Mirror(reflecting: member).children.first?.value as? String
}

let payload = Data(#"{"id":"fixture-root","provider":"hermes","children":[{"id":"fixture-child","displayName":"Fixture helper","role":"agent","status":"dead","model":"fixture-child-model"}]}"#.utf8)
let session = try JSONDecoder().decode(PeerSession.self, from: payload)
expect(session.children?.count == 1, "valid child remains available")
expect(optionalString(session.children![0], property: "model") == "fixture-child-model",
       "peer child preserves model already sent by the source Mac")
let toolsPayload = Data(#"{"id":"fixture-tools","provider":"hermes","toolCounts":{"Bash":7,"Read":3},"toolCallCount":10}"#.utf8)
let toolsSession = try JSONDecoder().decode(PeerSession.self, from: toolsPayload)
let toolMember = Mirror(reflecting: toolsSession).children.first(where: { $0.label == "toolCounts" })?.value
let toolCounts = toolMember.flatMap { $0 as? [String: Int] ?? Mirror(reflecting: $0).children.first?.value as? [String: Int] }
expect(toolCounts == ["Bash": 7, "Read": 3], "peer session preserves exported per-tool breakdown, not only aggregate calls")
let peerProfile = PeerUsageExchange.pseudonym("profile", "synthetic-peer-profile")
let profileLabel = UsageReportDashboard.profileDisplayName(peerProfile)
expect(profileLabel == "Other machine · profile " + peerProfile.dropFirst(4).prefix(8),
       "private peer profile must have a compact human label, not a 68-character digest")
expect(UsageReportDashboard.profileDisplayName("c001") == "C001", "ordinary local profile names stay unchanged")
expect(UsageReportDashboard.profileDisplayName("pu2-not-a-pseudonym") == "Pu2-not-a-pseudonym",
       "a malformed opaque token is not silently normalized into a valid private identity")
let peerSessionID = PeerUsageExchange.pseudonym("session", "synthetic-peer-session")
let peerSessionLabel = UsageReportDashboard.fallbackSessionLabel(pseudonym: peerSessionID, profile: nil, harness: "hermes")
expect(peerSessionLabel.title == "Other machine · Hermes session " + peerSessionID.dropFirst(4).prefix(8) && peerSessionLabel.subtitle == nil,
       "a private peer session code uses digest characters, not a shared pu2- prefix")
let childStatsPayload = Data(#"{"id":"fixture-stats-root","provider":"hermes","children":[{"id":"fixture-stats-child","tokens":{"total":128},"toolCallCount":9}]}"#.utf8)
let statsChild = try JSONDecoder().decode(PeerSession.self, from: childStatsPayload).children![0]
func optionalMember<T>(_ value: Any, property: String, as type: T.Type) -> T? {
    guard let member = Mirror(reflecting: value).children.first(where: { $0.label == property })?.value else { return nil }
    return member as? T ?? Mirror(reflecting: member).children.first?.value as? T
}
expect(optionalMember(statsChild, property: "toolCallCount", as: Int.self) == 9 &&
       optionalMember(statsChild, property: "tokens", as: PeerTokens.self)?.total == 128,
       "already-exported child calls/tokens must survive actual peer decoding")
let legacyChild = try JSONDecoder().decode(PeerChild.self, from: Data(#"{"id":"legacy"}"#.utf8))
expect(legacyChild.model == nil && legacyChild.tokens == nil && legacyChild.toolCallCount == nil,
       "older child payloads remain compatible")
let drift = try JSONDecoder().decode(PeerChild.self, from: Data(#"{"id":"drift","model":42,"tokens":{"total":"unknown"},"toolCallCount":"unknown","children":[{"id":"ignored-grandchild"}]}"#.utf8))
expect(drift.id == "drift" && drift.model == nil && drift.tokens == nil && drift.toolCallCount == nil,
       "new optional schema drift degrades the field, not the child/session; descendants remain leaf-only")
let negative = try JSONDecoder().decode(PeerChild.self, from: Data(#"{"id":"negative","tokens":{"total":-1},"toolCallCount":-1}"#.utf8))
expect(negative.tokens == nil && negative.toolCallCount == nil, "negative child metrics are unavailable, never rendered as facts")
let oversizedModel = PeerChild(id: "bounded", model: String(repeating: "x", count: DomainTiming.Peer.maxDecodedStringBytes + 1))
expect(oversizedModel.model == nil, "child model respects existing peer string bound")
let candidates = (0..<30).map { (id: "live-\($0)", isActive: true, lastActiveAt: Optional(Date(timeIntervalSince1970: Double($0)))) }
    + (0..<30).map { (id: "history-\($0)", isActive: false, lastActiveAt: Optional(Date(timeIntervalSince1970: Double($0)))) }
let kept = SubagentStatusRules.surfacedChildIDs(candidates: candidates)
expect(kept.filter { $0.hasPrefix("live-") }.count == 30,
       "more than24 working children remain visible under producer policy")
expect(kept.filter { $0.hasPrefix("history-") }.count == SubagentStatusRules.hermesChildDisplayCap,
       "the24 limit is retained inactive history, not live fan-out")
let manyPayload = try JSONSerialization.data(withJSONObject: ["id": "many", "provider": "hermes",
    "children": kept.sorted().map { ["id": $0, "status": $0.hasPrefix("live-") ? "working" : "dead"] }])
let many = try JSONDecoder().decode(PeerSession.self, from: manyPayload)
expect(many.children?.count == kept.count && many.children!.filter(\.isWorking).count == 30,
       "the actual wire child decoder preserves a producer roster above24")
print("Peer details regression passed")
