import Foundation
import ClaudeVisualizerCore

// No migration, app lifecycle or ledger import/storage in this fixture.

final class FixtureProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    static var status = 403
    static var transportFailure = false
    static var ports: [Int] = []
    static var keylessRequests = 0
    static var keylessUsageRequests = 0
    static var legacyPayload: Data?
    static var payload = Data(#"{"generatedAt":"2026-10-16T12:00:00Z","sessions":[{"id":"fixture-peer-session","provider":"claude","status":"working"}],"rateLimits":{"claude":{"weeklyAccountFingerprint":"fixture-account-a","fiveHour":{"usagePercent":90}}}}"#.utf8)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self.ports.append(request.url!.port!)
        if request.value(forHTTPHeaderField: "X-Visualizer-Peer-Token") == nil { Self.keylessRequests += 1 }
        if request.url?.path == "/api/usage-facts", request.value(forHTTPHeaderField: "X-Visualizer-Peer-Token") == nil { Self.keylessUsageRequests += 1 }
        let status = Self.status, failure = Self.transportFailure
        let payload = request.url!.port == 8077 ? (Self.legacyPayload ?? Self.payload) : Self.payload
        Self.lock.unlock()
        if failure && request.url!.port == 8078 {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: request.url!.port == 8077 ? 200 : status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private var checks = 0
private var failures = 0
private func expect(_ value: @autoclosure () -> Bool, _ message: String) {
    checks += 1
    if !value() { failures += 1; print("FAIL: \(message)") }
}
@main struct PeerAuthRecoveryTests {
    @MainActor static func main() async throws {
        credentialRecoveryChecks { expect($0, $1) }
        try accountBoundaryChecks { expect($0, $1) }
        // IsolatedDefaults.swift is compiled into this fixture by scripts/test_peer_auth_recovery.py.
        let scratch = IsolatedDefaults("peer-auth-fixture")
        defer { scratch.remove() }
        let defaults = scratch.defaults
        defaults.set(true, forKey: "peerStateEnabled")
        defaults.set("100.64.0.42", forKey: "peerStateAddress")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureProtocol.self]
        let client = PeerStateClient(defaults: defaults, configuration: configuration, automaticallyPoll: false)
        FixtureProtocol.status = 200
        client.fetchNow()
        try await Task.sleep(for: .milliseconds(100))
        expect(client.freshness == .live && FixtureProtocol.keylessRequests == 1, "new client reads keyless without a saved key")
        FixtureProtocol.ports = []
        FixtureProtocol.status = 403
        client.credentialProblemProvider = { nil }
        client.tokenProvider = { "synthetic-peer-key-only" }
        client.fetchNow()
        try await Task.sleep(for: .milliseconds(100))
        expect(client.lastError != nil, "HTTP refusal is observed")
        client.fetchNow()
        try await Task.sleep(for: .milliseconds(100))
        expect(FixtureProtocol.ports == [8078, 8078], "403 must not rotate to the dashboard")
        expect(client.state == nil, "403 must not be laundered into dashboard success")
        // A refusal after an earlier live snapshot revokes every publication.
        client.setAddress("100.64.0.43")
        try await Task.sleep(for: .milliseconds(100))
        FixtureProtocol.status = 200
        client.fetchNow()
        try await Task.sleep(for: .milliseconds(100))
        expect(client.freshness == .live && client.visibleSessions.count == 1 && client.rateLimits(provider: "claude") != nil,
               "fixture establishes prior live sessions and quota")
        FixtureProtocol.transportFailure = true
        client.fetchNow()
        try await Task.sleep(for: .milliseconds(100))
        expect(client.freshness == .live, "transient transport loss retains recent successful data")
        // Reset target to return to the peer endpoint, not a scheduled legacy fallback.
        FixtureProtocol.transportFailure = false
        client.setAddress("100.64.0.44")
        try await Task.sleep(for: .milliseconds(100))
        FixtureProtocol.status = 401
        var revoked = false
        client.onSnapshot = { if $0 == nil { revoked = true } }
        client.fetchNow()
        try await Task.sleep(for: .milliseconds(100))
        expect(client.state == nil && client.visibleSessions.isEmpty, "401 clears prior successful state")
        expect(client.rateLimits(provider: "claude") == nil && revoked, "auth refusal revokes downstream snapshots and quota")
        expect(client.dashboardSnapshot.status == "auth_refused" && client.dashboardSnapshot.rawState == nil, "dashboard status reports authentication, not unreachable")
        FixtureProtocol.transportFailure = true
        client.fetchNow()
        try await Task.sleep(for: .milliseconds(100))
        client.fetchNow()
        try await Task.sleep(for: .milliseconds(100))
        expect(client.state == nil && client.dashboardSnapshot.status == "auth_refused", "packet loss after refusal cannot reopen dashboard fallback")
        client.credentialsDidChange()
        try await Task.sleep(for: .milliseconds(100))
        client.fetchNow()
        try await Task.sleep(for: .milliseconds(100))
        expect(client.state == nil && client.dashboardSnapshot.status == "auth_refused", "explicit key retry must not erase an unproven authentication refusal")
        FixtureProtocol.transportFailure = false
        FixtureProtocol.status = 200
        client.credentialsDidChange()
        try await Task.sleep(for: .milliseconds(100))
        expect(client.freshness == .live && !client.authenticationRefused && FixtureProtocol.ports.last == 8078,
               "successful authenticated retry clears refusal at the original peer endpoint")
        // A genuinely unavailable legacy peer may still use the old port.
        FixtureProtocol.transportFailure = true
        client.setAddress("100.64.0.45")
        try await Task.sleep(for: .milliseconds(100))
        client.fetchNow()
        try await Task.sleep(for: .milliseconds(100))
        expect(client.freshness == .live && FixtureProtocol.ports.last == 8077, "network failure preserves genuine legacy dashboard fallback")
        var localProblem: (status: String, message: String)? = ("key_approval_needed", "Approve this item in Keychain Access, then Retry saved key.")
        client.credentialProblemProvider = { localProblem }
        client.tokenProvider = { nil }
        FixtureProtocol.transportFailure = false
        FixtureProtocol.status = 200
        client.setAddress("100.64.0.49")
        client.credentialsDidChange()
        client.fetchNow()
        try await Task.sleep(for: .milliseconds(100))
        expect(client.freshness == .live && client.credentialProblem == nil, "denied saved key does not block keyless reads")
        expect(FixtureProtocol.keylessRequests > 1, "unavailable key is omitted, never sent or reread")
        var usageImports = 0
        let usage = PeerUsageSync(peer: client, configuration: configuration, automaticallyPoll: false) { bytes in
            expect(bytes == FixtureProtocol.payload, "usage transport passes the exact response bytes to its importer")
            usageImports += 1
            return .init(result: .imported(factCount: 1, label: "fixture-peer"))
        }
        let usageNow = Date().addingTimeInterval(100)
        usage.tick(now: usageNow)
        try await Task.sleep(for: .milliseconds(100))
        expect(usageImports == 1 && FixtureProtocol.keylessUsageRequests == 1, "production usage client reads keyless despite unavailable saved key")
        FixtureProtocol.status = 403
        usage.tick(now: usageNow.addingTimeInterval(1000))
        try await Task.sleep(for: .milliseconds(100))
        expect(usageImports == 1 && usage.status == .failed("HTTP 403"), "usage HTTP refusal cannot import data")
        FixtureProtocol.status = 200
        usage.tick(now: usageNow.addingTimeInterval(2000))
        client.credentialsDidChange()
        try await Task.sleep(for: .milliseconds(100))
        expect(usageImports == 1 && usage.status == .waitingForPeer, "usage response from superseded credential generation is discarded")
        localProblem = nil
        FixtureProtocol.transportFailure = false
        FixtureProtocol.status = 200
        client.tokenProvider = { "synthetic-peer-key-only" }
        client.credentialsDidChange()
        try await Task.sleep(for: .milliseconds(100))
        expect(client.freshness == .live && FixtureProtocol.ports.last == 8078, "successful key retry immediately rechecks real peer, not legacy fallback")
        FixtureProtocol.status = 404
        client.setAddress("100.64.0.46")
        try await Task.sleep(for: .milliseconds(100))
        client.fetchNow()
        try await Task.sleep(for: .milliseconds(100))
        expect(client.freshness == .live && FixtureProtocol.ports.last == 8077, "missing legacy peer endpoint still permits dashboard fallback")
        // A temporary outage must not pin a same-address peer to the dashboard
        // forever. Dashboard sessions survive, but its scoped account correlator
        // cannot prove the Claude identity needed to replace stale local quota.
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let iso = ISO8601DateFormatter()
        let raw = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "generatedAt": iso.string(from: now),
            "sessions": [["id": "quota-recovery-session", "provider": "hermes", "status": "working", "model": "fixture-model"]],
            "rateLimits": ["claude": ["weeklyAccountFingerprint": "fixture-account-a", "weekly": [
                "usagePercent": 77, "reportedPercent": 77, "observedAt": iso.string(from: now),
                "resetsAt": iso.string(from: now.addingTimeInterval(86400)), "isStale": false
            ]]]
        ])
        FixtureProtocol.payload = try NetworkStateProjection.encode(raw)
        FixtureProtocol.legacyPayload = try JSONEncoder().encode(
            DashboardStateDTO(legacyExport: raw, correlatorKey: Data(repeating: 7, count: 32)))
        FixtureProtocol.status = 200
        FixtureProtocol.transportFailure = true
        client.setAddress("100.64.0.50")
        try await Task.sleep(for: .milliseconds(100))
        client.fetchNow()
        try await Task.sleep(for: .milliseconds(100))

        expect(client.freshness == .live && client.visibleSessions.count == 1 && FixtureProtocol.ports.last == 8077,
               "temporary peer outage still shows dashboard sessions")
        let staleLocal = RateLimits(sevenDay: .init(usedPercentage: 45, resetsAt: now.addingTimeInterval(-86400),
            windowType: .sevenDay, canBeStaleImmediatelyAfterReset: false, observedAt: now.addingTimeInterval(-172800)))
        let fallbackQuota = PeerRules.sharedRateLimits(local: staleLocal, localAccountFingerprint: "fixture-account-a",
            peer: client.rateLimits(provider: "claude"), peerFreshness: client.freshness, now: now)
        // The peer's 77% must not replace the local window. The local weekly
        // reading stays the shown value until its reset; past the reset it reads
        // 0% (owner's weekly-limit rule, 342737fa), never the peer's number.
        expect(fallbackQuota?.sevenDay?.usedPercentage == 45
                && RateLimitDisplayValue(window: fallbackQuota?.sevenDay, now: now).percentage == 0,
               "dashboard correlator must not masquerade as Claude account proof")
        FixtureProtocol.transportFailure = false
        for _ in 0..<12 {
            client.fetchNow()
            try await Task.sleep(for: .milliseconds(100))
        }
        expect(FixtureProtocol.ports.last == 8078,
               "same-address dashboard fallback periodically retries preferred peer endpoint")
        let recoveredQuota = PeerRules.sharedRateLimits(local: staleLocal, localAccountFingerprint: "fixture-account-a",
            peer: client.rateLimits(provider: "claude"), peerFreshness: client.freshness, now: now)
        expect(RateLimitDisplayValue(window: recoveredQuota?.sevenDay, now: now).percentage == 77,
               "preferred endpoint recovery restores same-account Claude quota without new login or key")
        FixtureProtocol.legacyPayload = nil
        FixtureProtocol.status = 500
        client.setAddress("100.64.0.47")
        try await Task.sleep(for: .milliseconds(100))
        client.fetchNow()
        try await Task.sleep(for: .milliseconds(100))
        expect(client.state == nil && Array(FixtureProtocol.ports.suffix(2)) == [8078, 8078], "arbitrary HTTP failure must not trigger downgrade")
        FixtureProtocol.status = 200
        FixtureProtocol.payload = Data("not peer state".utf8)
        client.setAddress("100.64.0.48")
        try await Task.sleep(for: .milliseconds(100))
        client.fetchNow()
        try await Task.sleep(for: .milliseconds(100))
        expect(client.state == nil && Array(FixtureProtocol.ports.suffix(2)) == [8078, 8078], "invalid peer payload must not trigger downgrade")
        expect(FixtureProtocol.keylessRequests > 0, "keyless reads exercised alongside protected refusal checks")
        print("Peer auth: \(checks) checks, \(failures) failures")
        if failures != 0 { scratch.remove(); exit(1) }
    }
}
