import ClaudeVisualizerCore
import Foundation
import XCTest

/// P6 (docs/LINUX-COLLECTOR-PLAN.md): the Mac shows a Linux machine.
///
/// End to end on the shared golden fixture
/// (`Tests/Fixtures/linux-collector/collector-state.json`): collector document
/// → `NetworkStateProjection` (what the collector's peer listener serves) →
/// `PeerState.decode` (what the Mac's Other Mac client reads) → the Mac's web
/// dashboard re-export (`/api/dashboard-state`), whose peer machine is
/// committed as `dashboard-peer-machine.json` for `dashboard/test_peer_details.mjs`.
/// The native peer row view is checked on the Mac by `PeerSessionViewTests`.
///
/// Where it ran, the tool, the model and its backend must arrive as four
/// separate values, and anything the collector did not read stays unknown.
final class LinuxPeerDisplayTests: XCTestCase {
    private static func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    private func golden() throws -> Data { try Data(contentsOf: LinuxFixtures.collectorState) }

    /// What the collector's listener serves on Linux.
    private func projected() throws -> Data { try NetworkStateProjection.encode(try golden()) }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func rows(_ document: [String: Any]) throws -> [[String: Any]] {
        try XCTUnwrap(document["sessions"] as? [[String: Any]])
    }

    // MARK: - Collector → projection → PeerState

    func testUnreadProvidersAreValidatedIndependentlyOnSendAndReceive() throws {
        var document = try object(try golden())
        document["platform"] = "linux"
        let mixed: [Any] = ["opencode", "codex", "codex", "future-tool", "Claude", " codex",
                            "/fixture/private", "read denied", ["provider": "hermes"], NSNull(), 1, true]
        let oversized = Array(repeating: "codex", count: DomainTiming.Peer.maxDecodedProviderEntries + 1)
        let cases: [(Any, [String])] = [
            (mixed, ["codex", "opencode"]), (oversized, []), ("codex", []), (["id": "codex"], []),
            (["unknown", "otherPlans", "glm", "codex\n"], []), (NSNull(), []), ([], [])
        ]
        for (value, expected) in cases {
            document["unreadProviders"] = value
            document["readingProviders"] = ["codex", "hermes", "codex", "unknown", "/fixture/private"]
            let pending = expected.filter { $0 == "codex" }
            let raw = try JSONSerialization.data(withJSONObject: document)
            let wire = try NetworkStateProjection.encode(raw)
            let projected = try object(wire)
            if expected.isEmpty {
                XCTAssertNil(projected["unreadProviders"])
                XCTAssertNil(projected["readingProviders"])
            } else {
                XCTAssertEqual(projected["unreadProviders"] as? [String], expected)
                XCTAssertEqual(projected["readingProviders"] as? [String], pending)
                XCTAssertNil(projected["counts"])
            }
            for payload in [raw, wire] {
                let peer = try PeerState.decode(payload)
                XCTAssertEqual(peer.unreadProviders, expected)
                XCTAssertEqual(peer.readingProviders, pending)
                XCTAssertEqual(peer.sessions.count, 2)
            }
        }
    }

    func testUnreadProvidersRequireLinuxOnBothSides() throws {
        var document = try object(try golden())
        document["unreadProviders"] = ["codex"]
        document["readingProviders"] = ["codex"]
        document["platform"] = "linux"
        let linux = try JSONSerialization.data(withJSONObject: document)
        for platform: String? in [nil, "macos", "unknown"] {
            let projected = try NetworkStateProjection.encode(linux, platform: platform)
            XCTAssertNil(try object(projected)["unreadProviders"], "a document cannot override its serving platform")
            XCTAssertNil(try object(projected)["readingProviders"])
            document["platform"] = platform
            let raw = try JSONSerialization.data(withJSONObject: document)
            XCTAssertTrue(try PeerState.decode(raw).unreadProviders.isEmpty)
            XCTAssertTrue(try PeerState.decode(raw).readingProviders.isEmpty)
        }
    }

    func testGoldenSessionArrivesAsFourDistinctValues() throws {
        XCTAssertEqual(NetworkStateProjection.servingPlatform, "linux")
        let state = try PeerState.decode(try projected())
        let session = try XCTUnwrap(state.sessions.first { $0.provider == "hermes" })
        let machine = try XCTUnwrap(state.reportedMachineLabel)
        let tool = try XCTUnwrap(session.provider)
        let model = try XCTUnwrap(session.model)
        let backend = try XCTUnwrap(session.backendProvider)
        XCTAssertEqual([machine, tool, model, backend],
                       ["linux-fixture", "hermes", "fixture-model-alpha", "fixture-backend-beta"])
        XCTAssertEqual(Set([machine, tool, model, backend]).count, 4, "four separate values, none derived from another")
        XCTAssertEqual(session.route, "Fixture Route")
        XCTAssertEqual(state.platform, "linux")
    }

    func testRowWithoutBackendStaysUnknown() throws {
        let state = try PeerState.decode(try projected())
        let unknown = try XCTUnwrap(state.sessions.first { $0.provider == "opencode" })
        XCTAssertNil(unknown.backendProvider, "no fallback to the tool or the model")
        XCTAssertEqual(unknown.model, "fixture-model-gamma")
        XCTAssertNil(unknown.route)
        XCTAssertNil(unknown.routing)
        let wire = try rows(try object(try projected())).first { $0["provider"] as? String == "opencode" }
        XCTAssertNil(try XCTUnwrap(wire)["backendProvider"], "the wire never invents a backend")
        XCTAssertNil(try XCTUnwrap(wire)["route"])
    }

    /// A Mac's listener projects with no platform: the fixed label, no
    /// `platform`, and no name the viewing Mac would show.
    func testMacProjectionKeepsTheFixedLabelAndNoPlatform() throws {
        let mac = try object(try NetworkStateProjection.encode(try golden(), platform: nil))
        XCTAssertEqual(mac["machineName"] as? String, "Other Mac")
        XCTAssertNil(mac["platform"])
        let state = try PeerState.decode(try NetworkStateProjection.encode(try golden(), platform: nil))
        XCTAssertNil(state.platform)
        XCTAssertNil(state.reportedMachineLabel, "a Mac peer is named on the viewing Mac only")
        // An explicit label still wins on both platforms (Blob World passes one).
        let named = try object(try NetworkStateProjection.encode(try golden(), machineName: "This Mac"))
        XCTAssertEqual(named["machineName"] as? String, "This Mac")
        XCTAssertEqual(named["platform"] as? String, "linux")
    }

    func testUnsafeOrMissingHostnameFallsBackToTheNeutralLabel() throws {
        for name in ["~/fixture-home", "fixture\u{0}name", "   "] {
            var document = try object(try golden())
            document["machineName"] = name
            let wire = try object(try NetworkStateProjection.encode(try JSONSerialization.data(withJSONObject: document)))
            XCTAssertEqual(wire["machineName"] as? String, "Other Mac", "unsafe hostname \(name.prefix(16)) is not sent")
            XCTAssertNil(try PeerState.decode(try JSONSerialization.data(withJSONObject: wire)).reportedMachineLabel)
        }
        var document = try object(try golden())
        document.removeValue(forKey: "machineName")
        let wire = try object(try NetworkStateProjection.encode(try JSONSerialization.data(withJSONObject: document)))
        XCTAssertEqual(wire["machineName"] as? String, "Other Mac", "an unread hostname stays unknown")
    }

    // MARK: - Compatibility both ways

    /// An older peer document (any Mac peer today) decodes exactly as before:
    /// the new fields are simply absent.
    func testOlderPeerDocumentDecodesUnchanged() throws {
        let old: [String: Any] = [
            "schemaVersion": 2, "machineName": "Other Mac", "generatedAt": "2026-11-12T08:00:00Z",
            "sessions": [["id": "fixture-old-1", "provider": "codex", "model": "fixture-model-alpha",
                          "status": "available", "role": "session"]],
        ]
        let state = try PeerState.decode(try JSONSerialization.data(withJSONObject: old))
        let expected = PeerState(
            schemaVersion: 2, machineName: "Other Mac", generatedAt: Self.date("2026-11-12T08:00:00Z"),
            sessions: [PeerSession(id: "fixture-old-1", provider: "codex", role: "session", status: "available",
                                   model: "fixture-model-alpha")])
        XCTAssertEqual(state, expected)
        XCTAssertNil(state.platform)
        XCTAssertNil(state.reportedMachineLabel)
        XCTAssertNil(state.sessions[0].backendProvider)
    }

    /// The additions are purely additive: removing every P6 key from the new
    /// document changes nothing but those fields. A Mac that predates P6
    /// ignores unknown keys, so it reads the rest exactly the same.
    func testNewDocumentWithoutTheAdditionsReadsTheSame() throws {
        let document = try object(try projected())
        var stripped = document
        stripped.removeValue(forKey: "platform")
        stripped["sessions"] = try rows(document).map { row in
            row.filter { !["backendProvider", "route", "routing"].contains($0.key) }
        }
        let full = try PeerState.decode(try JSONSerialization.data(withJSONObject: document))
        let old = try PeerState.decode(try JSONSerialization.data(withJSONObject: stripped))
        let rebuilt = PeerState(
            schemaVersion: full.schemaVersion, machineName: full.machineName, generatedAt: full.generatedAt,
            sessions: full.sessions.map { session in
                var copy = session
                copy.backendProvider = nil
                copy.route = nil
                copy.routing = nil
                copy.onLinuxPeer = false
                return copy
            },
            rateLimits: full.rateLimits, weekly: full.weekly, capacity: full.capacity,
            balances: full.balances, nousUsageWindow: full.nousUsageWindow)
        XCTAssertEqual(rebuilt, old)
        XCTAssertEqual(old.sessions.count, 2)
    }

    func testNewFieldsDecodeLeniently() throws {
        var document = try object(try projected())
        document["platform"] = "fixture-os"
        var sessions = try rows(document)
        sessions[0]["backendProvider"] = 42
        sessions[1]["backendProvider"] = ["fixture": "object"]
        document["sessions"] = sessions
        var state = try PeerState.decode(try JSONSerialization.data(withJSONObject: document))
        XCTAssertNil(state.platform, "an unknown platform is unknown")
        XCTAssertEqual(state.sessions.count, 2, "a bad backend costs itself, never the row")
        XCTAssertTrue(state.sessions.allSatisfy { $0.backendProvider == nil })

        document["platform"] = 7
        sessions[0]["backendProvider"] = "   "
        document["sessions"] = sessions
        state = try PeerState.decode(try JSONSerialization.data(withJSONObject: document))
        XCTAssertNil(state.platform)
        XCTAssertNil(state.sessions[0].backendProvider, "a blank backend is unknown")
        XCTAssertEqual(state.sessions.count, 2)
    }

    /// The native row shows the route and backend lines for a Linux peer's
    /// rows only; the mark follows the document's own platform.
    func testRowsAreMarkedAsLinuxOnlyForALinuxDocument() throws {
        let linux = try PeerState.decode(try projected())
        XCTAssertTrue(linux.sessions.allSatisfy(\.onLinuxPeer))
        let mac = try PeerState.decode(try NetworkStateProjection.encode(try golden(), platform: nil))
        XCTAssertTrue(mac.sessions.allSatisfy { !$0.onLinuxPeer })
        // A hand-built Mac document that carries a backend still is not marked.
        var document = try object(try projected())
        document.removeValue(forKey: "platform")
        let unmarked = try PeerState.decode(try JSONSerialization.data(withJSONObject: document))
        XCTAssertTrue(unmarked.sessions.allSatisfy { !$0.onLinuxPeer })
    }

    func testReportedNameNeedsALinuxPeer() {
        XCTAssertEqual(PeerState.linuxPeerLabel(viewerName: "Locally named Linux", reportedName: "linux-fixture"), "Locally named Linux")
        XCTAssertEqual(PeerState.linuxPeerLabel(viewerName: " ", reportedName: "linux-fixture"), "linux-fixture")
        XCTAssertNil(PeerState.linuxPeerLabel(viewerName: nil, reportedName: "Other Mac"))
        XCTAssertNil(PeerState.linuxPeerLabel(viewerName: nil, reportedName: "~/fixture-home"))
        XCTAssertNil(PeerState(machineName: "Fixture Studio").reportedMachineLabel, "no platform: never shown")
        XCTAssertNil(PeerState(machineName: "Fixture Studio", platform: "macos").reportedMachineLabel)
        XCTAssertEqual(PeerState(machineName: " linux-fixture ", platform: "linux").reportedMachineLabel, "linux-fixture")
        XCTAssertNil(PeerState(machineName: "Other Mac", platform: "linux").reportedMachineLabel)
        XCTAssertNil(PeerState(machineName: "fixture\u{7}bell", platform: "linux").reportedMachineLabel)
        XCTAssertNil(PeerState(machineName: nil, platform: "linux").reportedMachineLabel)
        XCTAssertNil(PeerState(machineName: "linux-fixture", platform: "fixture-os").platform)
    }

    // MARK: - Route and routing on the wire

    func testRoutingIsTypedFieldByField() throws {
        var document = try object(try golden())
        var sessions = try rows(document)
        sessions[0]["routing"] = ["onFallback": true, "position": 1, "chainLength": 2,
                                  "servedRoute": "Fixture Fallback Route", "servedModel": "fixture-model-delta",
                                  "primaryModel": 5, "fixtureExtra": "dropped"] as [String: Any]
        document["sessions"] = sessions
        let wire = try object(try NetworkStateProjection.encode(try JSONSerialization.data(withJSONObject: document)))
        let row = try XCTUnwrap(try rows(wire).first { $0["provider"] as? String == "hermes" })
        let routing = try XCTUnwrap(row["routing"] as? [String: Any])
        XCTAssertEqual(Set(routing.keys), ["onFallback", "position", "chainLength", "servedRoute", "servedModel"])
        let state = try PeerState.decode(try JSONSerialization.data(withJSONObject: wire))
        let session = try XCTUnwrap(state.sessions.first { $0.provider == "hermes" })
        XCTAssertEqual(session.routing?.summary, "Fallback · Fixture Fallback Route · fixture-model-delta")
        XCTAssertNil(session.routing?.primaryModel, "a wrong-typed field is dropped, not coerced")
        // The Mac's web dashboard re-export keeps it for `routeLabel`.
        let dto = try object(try JSONEncoder().encode(
            try DashboardStateDTO(legacyExport: try JSONSerialization.data(withJSONObject: wire))))
        let dashboardRow = try XCTUnwrap(try rows(dto).first { $0["provider"] as? String == "hermes" })
        let dashboardRouting = try XCTUnwrap(dashboardRow["routing"] as? [String: Any])
        XCTAssertEqual(dashboardRouting["servedRoute"] as? String, "Fixture Fallback Route")
        XCTAssertEqual(dashboardRouting["onFallback"] as? Bool, true)
    }

    /// JSON types are strict: Foundation would bridge 1 to true and true to 1,
    /// and that would invent a routing fact. A wrong-typed field is absent;
    /// the valid false / zero / integer controls survive.
    func testRoutingRejectsBoolNumberMismatches() throws {
        func routing(_ block: [String: Any], platform: String? = "linux") throws -> [String: Any]? {
            var document = try object(try golden())
            var sessions = try rows(document)
            sessions[0]["routing"] = block
            document["sessions"] = sessions
            let wire = try object(try NetworkStateProjection.encode(try JSONSerialization.data(withJSONObject: document),
                                                                     platform: platform))
            return try rows(wire).first { $0["provider"] as? String == "hermes" }?["routing"] as? [String: Any]
        }
        // Malformed: numbers where a Bool belongs, Bools where an integer belongs.
        XCTAssertNil(try routing(["onFallback": 1, "position": true, "chainLength": true]),
                     "nothing is invented from the wrong types")
        XCTAssertNil(try routing(["onFallback": 0, "position": false, "chainLength": false]))
        XCTAssertNil(try routing(["onFallback": "true", "position": "1", "chainLength": 1.5]))
        XCTAssertNil(try routing(["onFallback": 2, "position": 65, "chainLength": -1]))
        // Mixed: each field is judged alone.
        let mixed = try XCTUnwrap(try routing(["onFallback": true, "position": true, "chainLength": 3]))
        XCTAssertEqual(mixed["onFallback"] as? Bool, true)
        XCTAssertNil(mixed["position"])
        XCTAssertEqual(mixed["chainLength"] as? Int, 3)
        let mixed2 = try XCTUnwrap(try routing(["onFallback": 1, "position": 2, "chainLength": 3]))
        XCTAssertNil(mixed2["onFallback"])
        XCTAssertEqual(mixed2["position"] as? Int, 2)
        // Valid controls, including the falsy values.
        let valid = try XCTUnwrap(try routing(["onFallback": false, "position": 0, "chainLength": 1]))
        XCTAssertEqual(valid["onFallback"] as? Bool, false)
        XCTAssertEqual(valid["position"] as? Int, 0)
        XCTAssertEqual(valid["chainLength"] as? Int, 1)
        // A Mac projection (no platform) carries no routing at all.
        XCTAssertNil(try routing(["onFallback": false, "position": 0, "chainLength": 1], platform: nil))
    }

    /// Blob World's peer blobs (loopback scene only) keep the label their feed
    /// chose, for a Linux peer's rows only; the peer service keeps the fixed
    /// one, and a Mac peer's rows are "Other Mac" on every path.
    func testRemoteRowMachineLabelOnlyOnTheLoopbackScene() throws {
        func machine(_ label: String, keepNames: Bool, peerPlatform: String?) throws -> String? {
            var row: [String: Any] = ["id": "fixture-remote", "provider": "hermes", "status": "working",
                                      "remote": true, "machine": label]
            if let peerPlatform { row["peerPlatform"] = peerPlatform }
            let document: [String: Any] = ["schemaVersion": 1, "generatedAt": "2026-11-12T08:00:00Z", "sessions": [row]]
            let wire = try object(try NetworkStateProjection.encode(try JSONSerialization.data(withJSONObject: document),
                                                                     machineName: "This Mac", keepDisplayNames: keepNames,
                                                                     platform: nil))
            return try rows(wire).first?["machine"] as? String
        }
        XCTAssertEqual(try machine("linux-fixture", keepNames: true, peerPlatform: "linux"), "linux-fixture")
        XCTAssertEqual(try machine("linux-fixture", keepNames: false, peerPlatform: "linux"), "Other Mac")
        XCTAssertEqual(try machine("~/fixture-home", keepNames: true, peerPlatform: "linux"), "Other machine")
        XCTAssertEqual(try machine("linux-fixture", keepNames: true, peerPlatform: nil), "Other machine",
                       "a Mac peer's blob row keeps no feed label it was not named with; #138: neutral, never Other Mac")
        XCTAssertEqual(try machine("linux-fixture", keepNames: true, peerPlatform: "macos"), "Other machine")
    }

    // MARK: - Naming a Linux peer on this Mac: viewer label > hostname > neutral

    private func linuxState(hostname: String?) throws -> PeerState {
        var document = try object(try golden())
        if let hostname { document["machineName"] = hostname } else { document.removeValue(forKey: "machineName") }
        return try PeerState.decode(try NetworkStateProjection.encode(try JSONSerialization.data(withJSONObject: document)))
    }

    /// The real Blob feed, not only the native tag: a different local name
    /// wins over the reported hostname, and survives the loopback scene.
    func testBlobFeedNamesALinuxPeerByViewerLabelThenHostnameThenNeutral() throws {
        let named = PeerBlobFeed.sessions(from: try linuxState(hostname: "linux-fixture"), viewerLabel: "Locally named Linux")
        XCTAssertEqual(Set(named.map(\.machine)), ["Locally named Linux"])
        XCTAssertTrue(named.allSatisfy { $0.peerPlatform == "linux" })
        let hostname = PeerBlobFeed.sessions(from: try linuxState(hostname: "linux-fixture"), viewerLabel: nil)
        XCTAssertEqual(Set(hostname.map(\.machine)), ["linux-fixture"])
        XCTAssertEqual(Set(PeerBlobFeed.sessions(from: try linuxState(hostname: "linux-fixture"), viewerLabel: "  ").map(\.machine)),
                       ["linux-fixture"], "a blank local name is no name")
        let neutral = PeerBlobFeed.sessions(from: try linuxState(hostname: "~/fixture-home"), viewerLabel: nil)
        XCTAssertEqual(Set(neutral.map(\.machine)), ["Other machine"])
        XCTAssertEqual(Set(PeerBlobFeed.sessions(from: try linuxState(hostname: nil), viewerLabel: nil).map(\.machine)), ["Other machine"])

        // Through the loopback Blob scene projection, as the app does.
        let feed = try JSONSerialization.jsonObject(with: JSONEncoder().encode(named))
        let scene = try object(try NetworkStateProjection.encode(
            try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "generatedAt": "2026-11-12T08:00:00Z", "sessions": feed]),
            machineName: "This Mac", keepDisplayNames: true, platform: nil))
        XCTAssertEqual(Set(try rows(scene).map { $0["machine"] as? String }), ["Locally named Linux"])
    }

    // MARK: - A Mac peer is byte-identical to the base code

    private func baseFixture() throws -> [String: Any] {
        try XCTUnwrap(LinuxFixtures.jsonObject(try Data(contentsOf: LinuxFixtures.root.appendingPathComponent("mac-peer-base.json")))
            as? [String: Any])
    }

    /// Session ids are salted per process: replace them by position.
    private static func positional(_ rows: [[String: Any]]) -> [[String: Any]] {
        rows.enumerated().map { index, row in
            var row = row
            if row["id"] is String { row["id"] = "id-\(index)" }
            return row
        }
    }

    /// `mac-peer-base.json` is the exact output of the code before P6 (97b8fb3)
    /// for a Mac peer. With no platform, the wire, the Blob feed and the web
    /// dashboard's peer machine must still equal it, value for value.
    func testMacProjectionIsExactlyTheBaseOutput() throws {
        let base = try baseFixture()
        var wire = try object(try NetworkStateProjection.encode(try golden(), platform: nil))
        wire["sessions"] = Self.positional(try rows(wire))
        XCTAssertEqual(NSDictionary(dictionary: wire), try XCTUnwrap(base["projection"] as? NSDictionary),
                       "a Mac's projection gained nothing (no platform, route or routing)")
        for row in try rows(wire) {
            XCTAssertNil(row["route"])
            XCTAssertNil(row["routing"])
        }
    }

    /// #138: a Mac peer is now named like every other machine: the name given
    /// on this Mac, else the neutral "Other machine". Apart from that one
    /// label (and `viewerNamed` once a name is given), the feed is still the
    /// pre-P6 base output, value for value.
    func testMacPeerBlobFeedIsTheBaseOutputApartFromItsName() throws {
        let base = try XCTUnwrap(try baseFixture()["blobFeed"] as? [[String: Any]])
        let state = try PeerState.decode(try NetworkStateProjection.encode(try golden(), platform: nil))
        for label in [nil, "Locally named Linux"] as [String?] {
            let feed = PeerBlobFeed.sessions(from: state, viewerLabel: label)
            XCTAssertTrue(feed.allSatisfy { $0.peerPlatform == nil })
            let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(feed)) as? [[String: Any]])
            let expected = base.map { row -> [String: Any] in
                XCTAssertEqual(row["machine"] as? String, "Other Mac", "the base used the wire label")
                var row = row
                row["machine"] = label ?? "Other machine"
                if label != nil { row["viewerNamed"] = true }
                return row
            }
            XCTAssertEqual(NSArray(array: Self.positional(encoded)), NSArray(array: expected),
                           "only the name changed (#138)")
        }
    }

    func testMacPeerDashboardMachineIsTheBaseOutputApartFromItsName() throws {
        let base = try XCTUnwrap(try baseFixture()["dashboardPeerMachine"] as? [String: Any])
        XCTAssertEqual(base["name"] as? String, "Other Mac", "the base used the wire label")
        let mac = try NetworkStateProjection.encode(try golden(), platform: nil)
        for label in [nil, "Locally named Linux"] as [String?] {
            var machine = try dashboardPeerMachine(peer: mac, viewerLabel: label)
            machine.removeValue(forKey: "origin")
            if var state = machine["state"] as? [String: Any], let sessions = state["sessions"] as? [[String: Any]] {
                state["sessions"] = Self.positional(sessions)
                machine["state"] = state
            }
            var expected = base
            expected["name"] = label ?? "Other machine"
            // #138 (PR #219 round 2): the entry also names its connection, so
            // the page picks this machine's usage history by it.
            expected["source"] = "first"
            if var state = expected["state"] as? [String: Any] {
                state["machineName"] = label ?? "Other machine"
                expected["state"] = state
            }
            XCTAssertEqual(NSDictionary(dictionary: machine), NSDictionary(dictionary: expected),
                           "only the name and the connection changed (#138)")
        }
    }


    func testDashboardNamesALinuxPeerByViewerLabelThenHostnameThenNeutral() throws {
        let linux = try projected()
        let named = try dashboardPeerMachine(peer: linux, viewerLabel: "Locally named Linux")
        XCTAssertEqual(named["name"] as? String, "Locally named Linux")
        XCTAssertEqual((named["state"] as? [String: Any])?["machineName"] as? String, "Locally named Linux")
        XCTAssertEqual(try dashboardPeerMachine(peer: linux, viewerLabel: nil)["name"] as? String, "linux-fixture")
        XCTAssertEqual(try dashboardPeerMachine(peer: linux, viewerLabel: "   ")["name"] as? String, "linux-fixture")
        XCTAssertEqual(try dashboardPeerMachine(peer: linux, viewerLabel: "~/fixture-home")["name"] as? String, "linux-fixture",
                       "an unsafe local name is no name")
        var document = try object(try golden())
        document["machineName"] = "~/fixture-home"
        let unsafe = try NetworkStateProjection.encode(try JSONSerialization.data(withJSONObject: document))
        XCTAssertEqual(try dashboardPeerMachine(peer: unsafe, viewerLabel: nil)["name"] as? String, "Other machine")
    }

    // MARK: - The Mac's web dashboard re-export

    /// The Mac's `/api/dashboard-state` built from the collector's projected
    /// bytes, exactly as `DashboardLocalHTTP` serves it on the Mac.
    private func dashboardPeerMachine() throws -> [String: Any] {
        try dashboardPeerMachine(peer: try projected(), viewerLabel: nil)
    }

    private func dashboardPeerMachine(peer: Data, viewerLabel: String?) throws -> [String: Any] {
        let local: [String: Any] = ["schemaVersion": 1, "machineName": "This Mac",
                                    "generatedAt": ISO8601DateFormatter().string(from: Date()), "sessions": []]
        let localData = try JSONSerialization.data(withJSONObject: local)
        let head = "GET /api/dashboard-state HTTP/1.1\r\nHost: 127.0.0.1:18077"
        let response = DashboardLocalHTTP.respond(
            to: Data(head.utf8), peerIsLoopback: true, listenerAddress: "127.0.0.1", peerAddress: "127.0.0.1",
            port: 18077, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil },
            stateSnapshot: { .data(localData) }, peerSnapshot: { (true, "live", peer) },
            peerViewerLabel: { viewerLabel })
        XCTAssertEqual(response.status, 200)
        let payload = try object(response.body)
        let machines = try XCTUnwrap(payload["machines"] as? [[String: Any]])
        XCTAssertEqual(machines.map { $0["origin"] as? String }, ["local", "peer"])
        return try XCTUnwrap(machines.first { $0["origin"] as? String == "peer" })
    }

    /// Session ids are salted per process; the fixture keeps them stable.
    /// `origin` (asserted above) is left out: the release privacy scan reads
    /// an `origin` value as an installation pseudonym.
    private static func normalized(_ machine: [String: Any]) -> [String: Any] {
        var machine = machine
        machine.removeValue(forKey: "origin")
        guard var state = machine["state"] as? [String: Any],
              let sessions = state["sessions"] as? [[String: Any]] else { return machine }
        state["sessions"] = sessions.enumerated().map { index, row in
            var row = row
            if let id = row["id"] as? String, id.hasPrefix("dashboard-") { row["id"] = "dashboard-fixture-\(index + 1)" }
            return row
        }
        machine["state"] = state
        return machine
    }

    func testDashboardReExportCarriesTheLinuxMachine() throws {
        let machine = try dashboardPeerMachine()
        XCTAssertEqual(machine["name"] as? String, "linux-fixture", "where it ran")
        XCTAssertEqual(machine["status"] as? String, "live")
        let state = try XCTUnwrap(machine["state"] as? [String: Any])
        XCTAssertEqual(state["platform"] as? String, "linux")
        let sessions = try rows(state)
        let known = try XCTUnwrap(sessions.first { $0["provider"] as? String == "hermes" })
        XCTAssertEqual(known["model"] as? String, "fixture-model-alpha")
        XCTAssertEqual(known["backendProvider"] as? String, "fixture-backend-beta")
        XCTAssertEqual(known["route"] as? String, "Fixture Route")
        let unknown = try XCTUnwrap(sessions.first { $0["provider"] as? String == "opencode" })
        XCTAssertNil(unknown["backendProvider"], "the re-export never invents a backend")
        XCTAssertEqual(unknown["model"] as? String, "fixture-model-gamma")

        // The committed copy the web dashboard test renders.
        let url = LinuxFixtures.root.appendingPathComponent("dashboard-peer-machine.json")
        let current = Self.normalized(machine)
        if ProcessInfo.processInfo.environment["UPDATE_LINUX_COLLECTOR_FIXTURES"] == "1" {
            let bytes = try JSONSerialization.data(withJSONObject: current, options: [.prettyPrinted, .sortedKeys])
            try (bytes + Data("\n".utf8)).write(to: url)
        }
        let committed = try LinuxFixtures.jsonObject(try Data(contentsOf: url))
        XCTAssertEqual(NSDictionary(dictionary: current), committed,
                       "dashboard-peer-machine.json is stale: rerun with UPDATE_LINUX_COLLECTOR_FIXTURES=1")
    }

    /// #65: reader status is for the native Other machines row only, after
    /// `PeerState` validates it. The dashboard re-exports the bytes a peer
    /// answered with, so neither a valid nor a forged value reaches it, for
    /// the first machine, an added one, or a document served as this Mac's.
    func testDashboardNeverPassesOnReaderStatus() throws {
        var document = try object(try golden())
        document["platform"] = "linux"
        let forged: [Any] = ["codex", "read denied", "/fixture/private", "future-tool", ["provider": "hermes"]]
        for value in [forged, ["codex"], "read denied"] as [Any] {
            document["unreadProviders"] = value
            document["readingProviders"] = value
            let raw = try JSONSerialization.data(withJSONObject: document)
            for peer in [raw, try NetworkStateProjection.encode(raw)] {
                let first = try dashboardPeerMachine(peer: peer, viewerLabel: nil)
                let state = try XCTUnwrap(first["state"] as? [String: Any])
                XCTAssertNil(state["unreadProviders"])
                XCTAssertNil(state["readingProviders"])
                XCTAssertEqual(try rows(state).count, 2, "the machine itself is still shown")
                let added = try dashboardAddedPeerState(peer)
                XCTAssertNil(added["unreadProviders"])
                XCTAssertNil(added["readingProviders"])
                let dto = try object(try JSONEncoder().encode(try DashboardStateDTO(legacyExport: peer)))
                XCTAssertNil(dto["unreadProviders"])
                XCTAssertNil(dto["readingProviders"])
                for body in [try JSONSerialization.data(withJSONObject: first), try JSONSerialization.data(withJSONObject: added)] {
                    let text = String(decoding: body, as: UTF8.self)
                    XCTAssertFalse(text.contains("read denied") || text.contains("/fixture/private") || text.contains("future-tool"))
                }
            }
        }
    }

    /// An added machine's state in `/api/dashboard-state` (#94 list).
    private func dashboardAddedPeerState(_ peer: Data) throws -> [String: Any] {
        let local: [String: Any] = ["schemaVersion": 1, "machineName": "This Mac",
                                    "generatedAt": ISO8601DateFormatter().string(from: Date()), "sessions": []]
        let localData = try JSONSerialization.data(withJSONObject: local)
        let head = "GET /api/dashboard-state HTTP/1.1\r\nHost: 127.0.0.1:18077"
        let response = DashboardLocalHTTP.respond(
            to: Data(head.utf8), peerIsLoopback: true, listenerAddress: "127.0.0.1", peerAddress: "127.0.0.1",
            port: 18077, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil },
            stateSnapshot: { .data(localData) }, peerSnapshot: { (false, "off", nil) },
            additionalPeers: { [.init(id: "fixture-added", enabled: true, status: "live", state: peer, viewerLabel: nil)] })
        XCTAssertEqual(response.status, 200)
        let machines = try XCTUnwrap(try object(response.body)["machines"] as? [[String: Any]])
        let machine = try XCTUnwrap(machines.first { $0["origin"] as? String == "peer" })
        return try XCTUnwrap(machine["state"] as? [String: Any])
    }
}
