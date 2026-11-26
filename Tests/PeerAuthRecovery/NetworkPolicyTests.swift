import Foundation
import ClaudeVisualizerCore

@main struct NetworkPolicyTests {
    static func main() {
        var failures = 0
        var checks = 0
        func expect(_ value: Bool, _ message: String) {
            checks += 1
            if !value { failures += 1; print("FAIL: \(message)") }
        }
        let active: Set<String> = ["192.168.1.2", "100.64.0.2"]
        let loopback: Set<String> = ["127.0.0.1", "::1"]
        // IsolatedDefaults.swift is compiled into this fixture by scripts/test_peer_auth_recovery.py.
        let scratch = IsolatedDefaults("network-policy-fixture")
        defer { scratch.remove() }
        let defaults = scratch.defaults
        expect(PeerNetworkSettings(defaults: defaults).authorizedAddresses(from: active, hasValidKey: false) == loopback, "fresh peer listeners off")
        expect(DashboardNetworkSettings(defaults: defaults).authorizedAddresses(from: active, hasValidKey: false) == loopback, "fresh dashboard listeners off")
        expect(PeerNetworkSettings(lan: true, tailscale: true).authorizedAddresses(from: active, hasValidKey: false) == loopback.union(active), "new peer setup reads keyless on both networks")
        expect(DashboardNetworkSettings(lan: true, tailscale: true).authorizedAddresses(from: active, hasValidKey: false) == loopback.union(active), "new dashboard setup reads keyless on both networks")
        defaults.set(true, forKey: PeerNetworkSettings.legacyPairingKey)
        expect(PeerNetworkSettings(defaults: defaults).authorizedAddresses(from: active, hasValidKey: false) == loopback, "legacy paired peer remains protected")
        defaults.set(true, forKey: DashboardNetworkSettings.lanKey)
        expect(DashboardNetworkSettings(defaults: defaults).authorizedAddresses(from: active, hasValidKey: false) == loopback, "legacy LAN dashboard remains protected")
        defaults.set(true, forKey: DashboardNetworkSettings.tailscaleKey)
        expect(DashboardNetworkSettings(defaults: defaults).authorizedAddresses(from: active, hasValidKey: false) == loopback.union(["100.64.0.2"]), "legacy keyless Tailscale remains keyless")
        defaults.set(true, forKey: DashboardNetworkSettings.requireKeyOnTailscaleKey)
        expect(DashboardNetworkSettings(defaults: defaults).authorizedAddresses(from: active, hasValidKey: false) == loopback, "explicit legacy Tailscale protection retained")
        for requireLAN in [false, true] {
            for requireTailscale in [false, true] {
                let peer = PeerNetworkSettings(lan: true, tailscale: true, requireKeyOnLAN: requireLAN, requireKeyOnTailscale: requireTailscale)
                let dashboard = DashboardNetworkSettings(lan: true, tailscale: true, requireKeyOnLAN: requireLAN, requireKeyOnTailscale: requireTailscale)
                let expected = loopback.union(requireLAN ? [] : ["192.168.1.2"]).union(requireTailscale ? [] : ["100.64.0.2"])
                expect(peer.authorizedAddresses(from: active, hasValidKey: false) == expected, "independent peer protection")
                expect(dashboard.authorizedAddresses(from: active, hasValidKey: false) == expected, "independent dashboard protection")
                expect(peer.authorizedAddresses(from: active, hasValidKey: true) == loopback.union(active), "valid peer key reopens only enabled networks")
                expect(dashboard.authorizedAddresses(from: active, hasValidKey: true) == loopback.union(active), "valid dashboard key reopens only enabled networks")
                peer.save(defaults: defaults)
                dashboard.save(defaults: defaults)
                expect(PeerNetworkSettings(defaults: defaults) == peer, "explicit peer requirements round trip")
                expect(DashboardNetworkSettings(defaults: defaults) == dashboard, "explicit dashboard requirements round trip")
            }
        }
        scratch.reset()
        for lan in [false, true] {
            for tailscale in [false, true] {
                let expected = loopback.union(lan ? ["192.168.1.2"] : []).union(tailscale ? ["100.64.0.2"] : [])
                expect(PeerNetworkSettings(lan: lan, tailscale: tailscale).authorizedAddresses(from: active, hasValidKey: false) == expected, "independent peer exposure")
                expect(DashboardNetworkSettings(lan: lan, tailscale: tailscale).authorizedAddresses(from: active, hasValidKey: false) == expected, "independent dashboard exposure")
            }
        }
        defaults.set(true, forKey: PeerNetworkSettings.lanKey)
        let migratedLAN = PeerNetworkSettings(defaults: defaults)
        expect(migratedLAN.requireKeyOnLAN && !migratedLAN.requireKeyOnTailscale, "existing peer LAN migrates protected independently")
        migratedLAN.save(defaults: defaults)
        expect(PeerNetworkSettings(defaults: defaults) == migratedLAN, "protected peer migration survives restart")
        scratch.reset()
        PeerNetworkSettings(defaults: defaults).save(defaults: defaults)
        DashboardNetworkSettings(defaults: defaults).save(defaults: defaults)
        defaults.set(true, forKey: PeerNetworkSettings.lanKey)
        defaults.set(true, forKey: DashboardNetworkSettings.lanKey)
        expect(!PeerNetworkSettings(defaults: defaults).requireKeyOnLAN, "new peer opt-in after migration remains keyless")
        expect(!DashboardNetworkSettings(defaults: defaults).requireKeyOnLAN, "new dashboard opt-in after migration remains keyless")
        print("Network policy: \(checks) checks, \(failures) failures")
        if failures != 0 { scratch.remove(); exit(1) }
    }
}
