import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

/// The Mac's `AgentCLIListenerTests` cases, ported to the Linux collector
/// (docs/LINUX-COLLECTOR-PLAN.md, P2). Every case runs the real daemon:
/// port 0, its own temporary data folder, a fake collector, an injected
/// interface list, and the real `visualizer` command-line tool talking to it
/// over the control socket.
final class CollectorListenerTests: XCTestCase {
    private var harness: DaemonHarness!

    override func tearDown() {
        harness?.close()
        harness = nil
    }

    func testFreshInstallSharesNoNetworkAndBindsNoRemoteInterface() throws {
        harness = try DaemonHarness()
        XCTAssertNotEqual(harness.port, 0)
        XCTAssertNotEqual(Int(harness.port), PeerRules.appStatePort, "a test never takes the Other Mac port")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: harness.dataFolder.appendingPathComponent(CollectorDataFolder.settingsFileName).path),
                       "nothing is chosen until the owner chooses it")

        XCTAssertEqual(harness.setting("network.other-mac.share-lan"), false)
        XCTAssertEqual(harness.setting("network.other-mac.share-tailscale"), false)
        XCTAssertEqual(harness.setting("network.other-mac.lan-require-key"), true, "a key is required from day one")
        XCTAssertEqual(harness.setting("network.other-mac.tailscale-require-key"), true, "a key is required from day one")

        let networks = harness.networks()
        for name in ["lan", "tailscale"] {
            XCTAssertEqual(networks[name]?["wanted"] as? Bool, false, "\(name) is off")
            XCTAssertEqual(networks[name]?["open"] as? Bool, false, "\(name) is closed")
            XCTAssertEqual(networks[name]?["closedReason"] as? String, "switch_off", "\(name) says its switch is off")
        }
        XCTAssertEqual(harness.onOwner { $0.networkBindAttempts }, 0, "no remote interface is ever tried")
        XCTAssertEqual(harness.onOwner { $0.listeningAddresses }, [], "only loopback listens")

        // A key alone opens nothing while both switches are off.
        _ = harness.createPeerKey("desk")
        XCTAssertEqual(harness.onOwner { $0.networkBindAttempts }, 0, "a key does not open a network that is off")
        XCTAssertEqual(harness.networks()["tailscale"]?["closedReason"] as? String, "switch_off")

        XCTAssertEqual(DaemonHarness.mode(harness.dataFolder), 0o700, "the data folder is private")
        XCTAssertEqual(DaemonHarness.mode(harness.daemon.socketURL), 0o600, "the control socket is owner-only")
    }

    func testEnablingTailscaleLeavesLANOff() throws {
        harness = try DaemonHarness()
        let answer = harness.cli(["network", "other-mac", "tailscale", "on", "--yes"])
        XCTAssertEqual(answer.exit, .ok)
        XCTAssertEqual(answer.result["changed"] as? Bool, true)
        XCTAssertEqual(harness.setting("network.other-mac.share-tailscale"), true)
        XCTAssertEqual(harness.setting("network.other-mac.share-lan"), false, "enabling Tailscale never enables LAN")

        var networks = harness.networks()
        XCTAssertEqual(networks["tailscale"]?["wanted"] as? Bool, true)
        XCTAssertEqual(networks["tailscale"]?["closedReason"] as? String, "no_key", "key required, zero keys: closed")
        XCTAssertEqual(networks["lan"]?["wanted"] as? Bool, false)
        XCTAssertEqual(networks["lan"]?["closedReason"] as? String, "switch_off")
        XCTAssertEqual(harness.onOwner { $0.networkBindAttempts }, 0, "with zero keys nothing is tried")

        // A peer key opens Tailscale at once, and only Tailscale.
        _ = harness.createPeerKey("desk")
        networks = harness.networks()
        XCTAssertEqual(networks["tailscale"]?["closedReason"] as? String, "bind_failed",
                       "the Tailscale address was tried the moment a key existed")
        XCTAssertEqual(networks["lan"]?["closedReason"] as? String, "switch_off")
        let failure = harness.onOwner { $0.peerServer.networkFailure } ?? ""
        XCTAssertTrue(failure.contains(DaemonHarness.tailscaleLiteral))
        XCTAssertFalse(failure.contains(DaemonHarness.lanLiteral), "the LAN address is never tried")

        // The choice survives a restart, and still only for Tailscale.
        try harness.restart()
        XCTAssertEqual(harness.setting("network.other-mac.share-tailscale"), true)
        XCTAssertEqual(harness.setting("network.other-mac.share-lan"), false)
        let saved = CollectorSettings.load(from: harness.dataFolder.appendingPathComponent(CollectorDataFolder.settingsFileName))
        XCTAssertNil(saved.problem)
        XCTAssertTrue(saved.settings.shareTailscale && !saved.settings.shareLAN)
        XCTAssertEqual(DaemonHarness.mode(harness.dataFolder.appendingPathComponent(CollectorDataFolder.settingsFileName)), 0o600)
    }

    func testEnablingLANLeavesTailscaleOff() throws {
        harness = try DaemonHarness()
        XCTAssertEqual(harness.cli(["network", "other-mac", "lan", "on", "--yes"]).exit, .ok)
        XCTAssertEqual(harness.setting("network.other-mac.share-lan"), true)
        XCTAssertEqual(harness.setting("network.other-mac.share-tailscale"), false, "enabling LAN never enables Tailscale")
        _ = harness.createPeerKey("desk")
        let networks = harness.networks()
        XCTAssertEqual(networks["lan"]?["closedReason"] as? String, "bind_failed")
        XCTAssertEqual(networks["tailscale"]?["closedReason"] as? String, "switch_off")
        let failure = harness.onOwner { $0.peerServer.networkFailure } ?? ""
        XCTAssertTrue(failure.contains(DaemonHarness.lanLiteral))
        XCTAssertFalse(failure.contains(DaemonHarness.tailscaleLiteral), "the Tailscale address is never tried")

        // Turning it off closes it again and never touches Tailscale.
        XCTAssertEqual(harness.cli(["network", "other-mac", "lan", "off"]).exit, .ok)
        XCTAssertEqual(harness.networks()["lan"]?["closedReason"] as? String, "switch_off")
        XCTAssertEqual(harness.setting("network.other-mac.share-tailscale"), false)
    }

    func testKeyRequiredNetworkWithZeroKeysStaysClosed() throws {
        harness = try DaemonHarness()
        XCTAssertEqual(harness.cli(["network", "other-mac", "tailscale", "on", "--yes"]).exit, .ok)
        let lan = harness.cli(["network", "other-mac", "lan", "on", "--yes"])
        XCTAssertEqual(lan.exit, .ok)
        // #139: and both ways to open it, in words a person can act on.
        XCTAssertTrue((lan.result["warnings"] as? [String] ?? []).contains {
            $0.hasPrefix("Local network stays closed: Create a key first, or turn off \"Require approved device/key on LAN\" "
                         + "(visualizer network other-machines lan-require-key off).")
        }, "the answer says why the network stays closed: \(lan.result["warnings"] as? [String] ?? [])")
        var networks = harness.networks()
        XCTAssertEqual(networks["lan"]?["closedReason"] as? String, "no_key")
        XCTAssertEqual(networks["tailscale"]?["closedReason"] as? String, "no_key")
        XCTAssertEqual(harness.onOwner { $0.networkBindAttempts }, 0)
        let doctor = (harness.cli(["doctor"]).result["checks"] as? [[String: Any]] ?? [])
            .first { $0["id"] as? String == "listeners.other-mac" }
        XCTAssertEqual(doctor?["summary"] as? String,
                       "Other machines: Local network closed: create a key first, or turn off \"Require approved device/key on LAN\" "
                       + "(visualizer network other-machines lan-require-key off); Tailscale closed: create a key first, or turn off "
                       + "\"Require approved device/key on Tailscale\" (visualizer network other-machines tailscale-require-key off).",
                       "doctor names both ways to open each key-closed network")

        _ = harness.createPeerKey("desk")
        XCTAssertGreaterThan(harness.onOwner { $0.networkBindAttempts }, 0, "a key opens both enabled networks")
        // Revoking the last key closes both again at once.
        XCTAssertEqual(harness.cli(["keys", "revoke", "desk", "--yes"]).exit, .ok)
        networks = harness.networks()
        XCTAssertEqual(networks["lan"]?["closedReason"] as? String, "no_key")
        XCTAssertEqual(networks["tailscale"]?["closedReason"] as? String, "no_key")
        XCTAssertNil(harness.onOwner { $0.peerServer.networkFailure }, "nothing beyond loopback is tried without a key")

        // The pure rule the listener follows, with the collector's defaults.
        var settings = CollectorSettings()
        settings.shareLAN = true
        settings.shareTailscale = true
        let active: Set<String> = [DaemonHarness.lanLiteral, DaemonHarness.tailscaleLiteral]
        XCTAssertEqual(settings.peerNetwork.authorizedAddresses(from: active, hasValidKey: false), ["127.0.0.1", "::1"])
        XCTAssertEqual(settings.peerNetwork.authorizedAddresses(from: active, hasValidKey: true).count, 4)
        XCTAssertFalse(settings.peerNetwork.permitsKeyless(.tailscale) || settings.peerNetwork.permitsKeyless(.lan))
    }

    func testLoopbackStateReturnsTheProjectedDocument() throws {
        harness = try DaemonHarness()
        let stateURL = harness.dataFolder.appendingPathComponent(CollectorDataFolder.stateFileName)
        let written = try Data(contentsOf: stateURL)
        let expected = try NetworkStateProjection.encode(written, keepDisplayNames: false)
        for host in ["127.0.0.1", "::1"] {
            let reply = try XCTUnwrap(harness.get(host: host), "the listener answers on \(host)")
            XCTAssertEqual(reply.status, 200, "this machine reads itself without a key on \(host)")
            XCTAssertEqual(reply.body, expected, "the body is the projection of state.json, as a Mac serves it")
        }
        // Where it ran is in the collector's own document. What the
        // projection does with `machineName` on the wire is P6's (today it
        // sends a fixed label), so it is not asserted here.
        XCTAssertEqual(try LinuxFixtures.jsonObject(written)["machineName"] as? String, "linux-fixture")
        let served = try LinuxFixtures.jsonObject(expected)
        XCTAssertEqual(((served["sessions"] as? [[String: Any]])?.first)?["provider"] as? String, "codex")
        XCTAssertEqual(harness.get("/api/nothing")?.status, 404, "only the state routes are served")

        // Session names are an explicit opt-in, as on a Mac.
        XCTAssertFalse(String(decoding: expected, as: UTF8.self).contains("notes-app"))
        XCTAssertEqual(harness.cli(["settings", "set", "network.other-mac.share-session-names", "on"]).exit, .ok)
        let named = try XCTUnwrap(harness.get())
        XCTAssertEqual(named.body, try NetworkStateProjection.encode(written, keepDisplayNames: true))
    }

    func testPublicAddressIsNeverServed() throws {
        harness = try DaemonHarness(interfaces: ["8.8.8.8", "2001:4860:4860::8888", DaemonHarness.tailscaleLiteral])
        XCTAssertEqual(harness.cli(["network", "other-mac", "tailscale", "on", "--yes"]).exit, .ok)
        XCTAssertEqual(harness.cli(["network", "other-mac", "lan", "on", "--yes"]).exit, .ok)
        _ = harness.createPeerKey("desk")
        let failure = harness.onOwner { $0.peerServer.networkFailure } ?? ""
        XCTAssertTrue(failure.contains(DaemonHarness.tailscaleLiteral))
        XCTAssertFalse(failure.contains("8.8.8.8") || failure.contains("2001:4860"), "a public address is never bound")
        XCTAssertEqual(harness.onOwner { $0.networkBindAttempts }, 1, "only the Tailscale address was tried")

        let both = PeerNetworkSettings(lan: true, tailscale: true, requireKeyOnLAN: true, requireKeyOnTailscale: true)
        XCTAssertFalse(PeerServingRules.allows(remoteHost: "8.8.8.8", listenerHost: DaemonHarness.tailscaleLiteral, network: both))
        XCTAssertFalse(PeerServingRules.allows(remoteHost: "8.8.8.8", listenerHost: "8.8.8.8", network: both))
        XCTAssertFalse(PeerServingRules.allows(remoteHost: "192.168.1.9", listenerHost: DaemonHarness.tailscaleLiteral, network: both),
                       "a LAN caller cannot borrow the Tailscale listener")
        XCTAssertEqual(PeerServingRules.authorizesKey([], listenerHost: "8.8.8.8", requireKeyOnThisMac: false, network: both) { _ in
            .refused(.wrong, name: nil)
        }.outcome, .missing, "a public listener address is never served")
        XCTAssertFalse(LinuxNetworkInterfaces.permits(address: "8.8.8.8", interface: "eth0"))
    }

    /// The plan's row says "a wrong key gets 401". The shared Core listener
    /// (`PeerStateHTTPServer`, unchanged so the Mac stays byte-identical)
    /// answers every refusal with 403, and the Mac's client reads 401 and
    /// 403 alike, so the collector refuses with 403 here too.
    func testWrongKeyIsRefused() throws {
        harness = try DaemonHarness()
        XCTAssertEqual(harness.get()?.status, 200, "loopback needs no key by default")
        XCTAssertEqual(harness.cli(["network", "require-key", "on"]).exit, .ok)
        XCTAssertEqual(harness.get()?.status, 403, "no key: refused")
        let secret = harness.createPeerKey("desk")
        let wrong = try XCTUnwrap(AccessKeySecret.generate())
        XCTAssertEqual(harness.get(key: wrong)?.status, 403, "a wrong key is refused")
        XCTAssertEqual(harness.get(key: secret)?.status, 200, "the peer key is served")
        XCTAssertEqual(harness.cli(["keys", "revoke", "desk", "--yes"]).exit, .ok)
        XCTAssertEqual(harness.get(key: secret)?.status, 403, "a revoked key is refused")

        let log = harness.cli(["access-log", "--listener", "peer"])
        XCTAssertEqual(log.exit, .ok)
        let events = log.result["events"] as? [[String: Any]] ?? []
        XCTAssertTrue(events.contains { $0["auth"] as? String == "wrong" && $0["status"] as? Int == 403 }, "the wrong key is logged")
        XCTAssertTrue(events.contains { $0["auth"] as? String == "key" && $0["key"] as? String == "desk" && $0["status"] as? Int == 200 })
        XCTAssertTrue(events.contains { $0["auth"] as? String == "revoked" && $0["key"] as? String == "desk" })
        let persisted = try String(contentsOf: harness.dataFolder.appendingPathComponent(CollectorDataFolder.accessLogPath), encoding: .utf8)
        XCTAssertFalse(persisted.contains(secret) || persisted.contains(wrong), "the access log never holds a key")

        // On a key-required Tailscale listener the same rule refuses it.
        var settings = CollectorSettings()
        settings.shareTailscale = true
        let decision = PeerServingRules.authorizesKey([wrong], listenerHost: DaemonHarness.tailscaleLiteral,
                                                      requireKeyOnThisMac: false, network: settings.peerNetwork) { _ in
            .refused(.wrong, name: nil)
        }
        XCTAssertFalse(decision.granted)
        XCTAssertEqual(decision.outcome, .wrong)
    }
}
