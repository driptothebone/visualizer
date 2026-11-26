import Foundation
import ClaudeVisualizerCore

@main struct NetworkReadAuthTests {
    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("read-auth-state")
        let store = AccessKeyStore(directory: folder)
        defer { store.close(); try? FileManager.default.removeItem(at: folder) }
        var checks = 0
        func expect(_ value: Bool, _ label: String) {
            checks += 1
            if !value { fatalError("FAIL: \(label)") }
        }
        let peers = [("192.168.1.2", "192.168.1.3"), ("100.64.0.2", "100.64.0.3")]
        let open = DashboardNetworkSettings(lan: true, tailscale: true)
        let protected = DashboardNetworkSettings(lan: true, tailscale: true, requireKeyOnLAN: true, requireKeyOnTailscale: true)
        let peerOpen = PeerNetworkSettings(lan: true, tailscale: true)
        let peerProtected = PeerNetworkSettings(lan: true, tailscale: true, requireKeyOnLAN: true, requireKeyOnTailscale: true)
        func dashboard(_ listener: String, _ remote: String, policy: DashboardNetworkSettings, path: String = "/", method: String = "GET", key: String? = nil, local: Bool = false) -> DashboardLocalHTTP.Response {
            let head = "\(method) \(path) HTTP/1.1\r\nHost: \(DashboardLocalHTTP.authority(listener, port: 18077))" + (key.map { "\r\nAuthorization: " + ListenerAccess.authorizationValue(for: $0) } ?? "")
            return DashboardLocalHTTP.respond(to: Data(head.utf8), peerIsLoopback: remote == "127.0.0.1",
                listenerAddress: listener, peerAddress: remote, network: policy, port: 18077,
                keyAccess: DashboardKeyAccess(store: store, sessions: DashboardAccessSessions(), requireKeyOnThisMac: local),
                page: { _ in Data("fixture page".utf8) }, blobAsset: { _ in nil }, legacyState: { nil })
        }
        for (listener, remote) in peers {
            let read = dashboard(listener, remote, policy: open)
            expect(read.status == 200 && read.accessOutcome == .keyless, "dashboard keyless read/log outcome")
            expect(dashboard(listener, remote, policy: protected).status == 403, "protected dashboard closed without keys")
            for path in ["/api/settings", "/api/keys", "/control", "/api/control"] {
                expect(dashboard(listener, remote, policy: open, path: path).status == 404, "no remote admin route")
                expect(dashboard(listener, remote, policy: open, path: path, method: "POST").status == 405, "no remote mutation")
            }
            expect(dashboard(listener, remote, policy: open, path: "/api/fleet").status == 404, "removed route stays absent")
            for path in ["/api/state", "/api/usage-facts"] {
                let decision = PeerServingRules.authorizesKey([], listenerHost: listener, requireKeyOnThisMac: true, network: peerOpen) { store.verify($0, scope: .peer) }
                expect(decision.granted && decision.outcome == .keyless, "peer session/usage keyless authorization")
                let route = PeerServingRules.decision(method: "GET", path: path, remoteHost: remote, listenerHost: listener, network: peerOpen)
                expect(route == (path == "/api/state" ? .state : .usageFacts), "peer read route")
            }
            expect(!PeerServingRules.authorizesKey([], listenerHost: listener, requireKeyOnThisMac: false, network: peerProtected) { store.verify($0, scope: .peer) }.granted, "protected peer refuses missing key")
        }
        let peerKey = try store.create(name: "fixture-peer", scopes: [.peer], expiresAt: nil)
        let dashboardKey = try store.create(name: "fixture-dashboard", scopes: [.dashboard], expiresAt: nil)
        let expired = try store.create(name: "fixture-expired", scopes: [.peer, .dashboard], expiresAt: Date().addingTimeInterval(0.01))
        Thread.sleep(forTimeInterval: 0.03)
        for (listener, remote) in peers {
            for (key, outcome) in [(peerKey.secret, AccessKeyOutcome.key), (dashboardKey.secret, .wrongScope), (expired.secret, .expired)] {
                expect(PeerServingRules.authorizesKey([key], listenerHost: listener, requireKeyOnThisMac: false, network: peerProtected) { store.verify($0, scope: .peer) }.outcome == outcome, "protected peer scoped/expired verdict")
            }
            expect(dashboard(listener, remote, policy: protected, key: dashboardKey.secret).status == 200, "protected dashboard accepts scoped key")
            expect(dashboard(listener, remote, policy: protected, path: "/api/state", key: expired.secret).accessOutcome == .expired, "protected dashboard refuses expired key")
            expect(dashboard(listener, remote, policy: protected, path: "/api/state", key: peerKey.secret).status == 403, "protected dashboard refuses wrong scope")
        }
        try store.revoke(name: "fixture-peer")
        try store.revoke(name: "fixture-dashboard")
        for (listener, remote) in peers {
            expect(PeerServingRules.authorizesKey([peerKey.secret], listenerHost: listener, requireKeyOnThisMac: false, network: peerProtected) { store.verify($0, scope: .peer) }.outcome == .revoked, "protected peer refuses revoked key")
            expect(dashboard(listener, remote, policy: protected, key: dashboardKey.secret).status == 403, "protected dashboard closes after revoke")
            expect(dashboard(listener, remote, policy: open).status == 200, "keyless survives key revoke")
        }
        expect(dashboard("127.0.0.1", "127.0.0.1", policy: open, local: true).status == 303, "explicit local protection unchanged")
        expect(!PeerServingRules.authorizesKey([], listenerHost: "127.0.0.1", requireKeyOnThisMac: true, network: peerOpen) { store.verify($0, scope: .peer) }.granted, "keyless network never bypasses local peer protection")
        expect(dashboard("100.64.0.2", "192.168.1.3", policy: open).status == 403, "scope mismatch refused")
        for (listener, remote) in peers {
            expect(dashboard(listener, remote, policy: .init()).status == 403, "disabled dashboard network remains closed")
            expect(!PeerServingRules.allows(remoteHost: remote, listenerHost: listener, network: .init()), "disabled peer network remains closed")
            for path in ["/api/settings", "/api/keys", "/control"] {
                expect(PeerServingRules.decision(method: "GET", path: path, remoteHost: remote, listenerHost: listener, network: peerOpen) == .notFound, "peer has no admin read routes")
                expect(PeerServingRules.decision(method: "POST", path: path, remoteHost: remote, listenerHost: listener, network: peerOpen) == .methodNotAllowed, "peer has no remote mutation")
            }
        }
        print("Network read auth: \(checks) checks, 0 failures")
    }
}
