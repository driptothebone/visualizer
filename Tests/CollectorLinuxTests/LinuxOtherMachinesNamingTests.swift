import XCTest
import Foundation
@testable import ClaudeVisualizerCore

/// #138: the machines a Mac views can be Macs or Linux collectors, so nothing
/// a person reads says "Other Mac" any more, while the wire, the stored labels
/// and the old CLI spellings keep working. Core-only, so it runs on Linux.
/// (Named to sort after `LinuxCompat*`; see the visualizer-linux-build notes.)
final class LinuxOtherMachinesNamingTests: XCTestCase {

    // MARK: - Names and platforms

    func testPlatformLabelIsKnownOnlyFromASnapshot() {
        XCTAssertEqual(PeerMachineNaming.platformLabel(platform: "linux", hasSnapshot: true), "Linux")
        XCTAssertEqual(PeerMachineNaming.platformLabel(platform: "linux", hasSnapshot: false), "Linux")
        XCTAssertEqual(PeerMachineNaming.platformLabel(platform: "macos", hasSnapshot: true), "macOS")
        XCTAssertEqual(PeerMachineNaming.platformLabel(platform: nil, hasSnapshot: true), "macOS",
                       "a document without `platform` comes from a Mac")
        XCTAssertNil(PeerMachineNaming.platformLabel(platform: nil, hasSnapshot: false), "unknown before the first snapshot")
        XCTAssertEqual(PeerMachineNaming.listTitle(name: "Studio fixture", platform: nil, hasSnapshot: true), "Studio fixture · macOS")
        XCTAssertEqual(PeerMachineNaming.listTitle(name: "linux-fixture", platform: "linux", hasSnapshot: true), "linux-fixture · Linux")
        XCTAssertEqual(PeerMachineNaming.listTitle(name: "Other machine", platform: nil, hasSnapshot: false), "Other machine")
    }

    func testOneNamingRuleForEveryMachineTheFirstIncluded() {
        XCTAssertEqual(PeerMachineNaming.label(viewerName: "Studio fixture", platform: nil, reportedName: "Other Mac"), "Studio fixture")
        XCTAssertNil(PeerMachineNaming.label(viewerName: nil, platform: nil, reportedName: "Other Mac"),
                     "a Mac's fixed wire label is never its name")
        XCTAssertNil(PeerMachineNaming.label(viewerName: nil, platform: nil, reportedName: "linux-fixture"),
                     "a Mac peer's self-report is never shown")
        XCTAssertEqual(PeerMachineNaming.label(viewerName: nil, platform: "linux", reportedName: "linux-fixture"), "linux-fixture")
        for placeholder in ["Other Mac", "Other machine", "Other machines", "This Mac"] {
            XCTAssertNil(PeerMachineNaming.label(viewerName: nil, platform: "linux", reportedName: placeholder),
                         "\(placeholder) is a placeholder, not a hostname")
        }
        XCTAssertEqual(PeerMachineNaming.displayLabel("Other Mac"), "Other machine")
        XCTAssertEqual(PeerMachineNaming.displayLabel(nil), "Other machine")
        XCTAssertEqual(PeerMachineNaming.displayLabel("Travel Mac"), "Travel Mac")
        XCTAssertEqual(PeerMachineNaming.wireLabel, "Other Mac", "the wire value is unchanged")
    }

    // MARK: - Web dashboard: the first machine is named like the others

    private func macPeerDocument() throws -> Data {
        let document: [String: Any] = [
            "schemaVersion": 2, "generatedAt": ISO8601DateFormatter().string(from: Date()),
            "sessions": [["id": "fixture-row", "provider": "claude", "status": "working"]],
        ]
        // As a Mac's listener sends it: no platform, the fixed "Other Mac".
        return try NetworkStateProjection.encode(try JSONSerialization.data(withJSONObject: document), platform: nil)
    }

    private func dashboardMachines(peer: Data, viewerLabel: String?) throws -> [[String: Any]] {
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
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        return try XCTUnwrap(payload["machines"] as? [[String: Any]])
    }

    func testDashboardNamesAMacPeerByItsViewerNameNeverOtherMac() throws {
        let wire = try macPeerDocument()
        XCTAssertEqual((try JSONSerialization.jsonObject(with: wire) as? [String: Any])?["machineName"] as? String, "Other Mac",
                       "the Mac's wire label is unchanged")
        let named = try XCTUnwrap(try dashboardMachines(peer: wire, viewerLabel: "Studio fixture").last)
        XCTAssertEqual(named["origin"] as? String, "peer")
        XCTAssertEqual(named["name"] as? String, "Studio fixture")
        XCTAssertEqual((named["state"] as? [String: Any])?["machineName"] as? String, "Studio fixture")
        for viewerLabel in [nil, "", "   "] as [String?] {
            let unnamed = try XCTUnwrap(try dashboardMachines(peer: wire, viewerLabel: viewerLabel).last)
            XCTAssertEqual(unnamed["name"] as? String, "Other machine")
            XCTAssertEqual((unnamed["state"] as? [String: Any])?["machineName"] as? String, "Other machine")
        }
    }

    // MARK: - Blob World: the first machine too

    func testBlobFeedNamesTheFirstMacPeerAndKeepsTheWireNeutral() throws {
        // A Mac peer's document as decoded on this Mac: the wire label, no platform.
        let state = try PeerState.decode(Data(#"{"generatedAt":"2026-11-13T08:00:00Z","machineName":"Other Mac","sessions":[{"id":"fixture-row","provider":"claude","status":"working"}]}"#.utf8))
        XCTAssertNil(state.platform)
        let unnamed = PeerBlobFeed.sessions(from: state)
        XCTAssertEqual(Set(unnamed.map(\.machine)), ["Other machine"])
        XCTAssertTrue(unnamed.allSatisfy { $0.viewerNamed != true }, "no name given here, nothing to keep")
        let named = PeerBlobFeed.sessions(from: state, viewerLabel: "Studio fixture")
        XCTAssertEqual(Set(named.map(\.machine)), ["Studio fixture"])
        XCTAssertTrue(named.allSatisfy { $0.viewerNamed == true })
        XCTAssertTrue(named.allSatisfy { $0.id.hasPrefix(PeerBlobFeed.idPrefix) && !$0.id.contains("primary:") },
                      "the first machine's ids are unchanged")

        func machines(_ rows: [PeerBlobFeed.Session], keepNames: Bool) throws -> Set<String?> {
            let feed = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rows))
            let projected = try NetworkStateProjection.encode(
                try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "generatedAt": "2026-11-13T08:00:00Z", "sessions": feed]),
                machineName: "This Mac", keepDisplayNames: keepNames, platform: nil)
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: projected) as? [String: Any])
            let sessions = try XCTUnwrap(object["sessions"] as? [[String: Any]])
            return Set(sessions.map { $0["machine"] as? String })
        }
        // This Mac's own loopback Blob scene shows the name, else "Other machine".
        XCTAssertEqual(try machines(named, keepNames: true), ["Studio fixture"])
        XCTAssertEqual(try machines(unnamed, keepNames: true), ["Other machine"])
        // The peer wire never carries a name and keeps its fixed value.
        XCTAssertEqual(try machines(named, keepNames: false), ["Other Mac"])
        XCTAssertEqual(try machines(unnamed, keepNames: false), ["Other Mac"])
    }

    // MARK: - Usage reports

    func testReportMachineLabelsShowStoredOtherMacAsTheNeutralLabel() {
        let local = "mac-local"
        let one = UsageReportDashboard.machineLabels(keys: [local, "mac-a"], localMachineID: local, localName: nil,
                                                     importedNames: ["mac-a": "Other Mac"])
        XCTAssertEqual(one["mac-a"], "Other machine", "a live import stored the wire label: no name")
        let several = UsageReportDashboard.machineLabels(keys: [local, "mac-a", "mac-b", "mac-c"], localMachineID: local, localName: nil,
                                                         importedNames: ["mac-a": "Other Mac", "mac-c": "Travel Mac"])
        XCTAssertEqual(several["mac-a"], "Other machine 1")
        XCTAssertEqual(several["mac-b"], "Other machine 2")
        XCTAssertEqual(several["mac-c"], "Travel Mac", "a real imported name is kept")
        XCTAssertFalse(several.values.contains { $0.contains("Other Mac") })
        XCTAssertEqual(UsageProjectAssignments.projectLabel("Other Mac project"), "Other machine project",
                       "the stored key is unchanged; only its display is")
        let code = String(repeating: "a", count: 64)
        XCTAssertEqual(UsageReportDashboard.profileDisplayName("pu2-" + code), "Other machine · profile aaaaaaaa")
    }

    // MARK: - Shared usage line (installed 1.5.31 still said "Other Mac's usage")

    func testSharedUsageLineSaysTheMachinesOwnNameNeverOtherMac() throws {
        // The first machine's usage is imported under the wire's fixed
        // "Other Mac" (its document names no machine). That label is no name.
        XCTAssertEqual(PeerMachineNaming.usageSharedText(machine: "Other Mac", entries: nil, time: "12:00"),
                       "Other machine's usage is up to date in reports · checked 12:00")
        XCTAssertEqual(PeerMachineNaming.usageSharedText(machine: nil, entries: "42", time: "12:00"),
                       "Other machine's usage added to reports · 42 entries · 12:00")
        XCTAssertEqual(PeerMachineNaming.usageSharedText(machine: "", entries: nil, time: "12:00"),
                       "Other machine's usage is up to date in reports · checked 12:00")
        // A named machine (the name given on this Mac, or a Linux collector's hostname) says its name.
        XCTAssertEqual(PeerMachineNaming.usageSharedText(machine: "Studio fixture", entries: nil, time: "12:00"),
                       "Studio fixture's usage is up to date in reports · checked 12:00")
        XCTAssertEqual(PeerMachineNaming.usageSharedText(machine: "linux-fixture", entries: "7", time: "09:30"),
                       "linux-fixture's usage added to reports · 7 entries · 09:30")

        // The CLI line a user saw (`visualizer peer status`, "Shared usage:").
        let listener = ListenerStatus(name: "otherMac", enabled: true, port: 8078, running: true, loopbackAddresses: ["127.0.0.1"],
                                      networks: [], acceptedKeys: 1, failure: nil)
        for (machine, name) in [("Other Mac", "Other machine"), ("Studio fixture", "Studio fixture")] {
            let line = PeerMachineNaming.usageSharedText(machine: machine, entries: nil, time: "12:00")
            let status = PeerStatus(enabled: true, lanAddress: "", tailscaleAddress: "100.101.102.103", activeAddress: "100.101.102.103",
                                    connection: "live", machineName: name, lastError: nil, usageSharing: line,
                                    outboundKeyStored: true, sharing: listener, acceptedKeys: 1)
            let rendered = try XCTUnwrap(VisualizerCLIRender.human(commandID: "peer.status", result: status.json, style: style))
            XCTAssertTrue(rendered.contains("Shared usage:  \(name)'s usage is up to date in reports"), rendered)
            XCTAssertNil(rendered.range(of: "\\bother mac(?!hine)", options: [.regularExpression, .caseInsensitive]), rendered)
        }
    }

    /// The app's shared-usage row and the CLI field come from
    /// `PeerUsageSync.statusText` (Mac-only file): it must name the machine
    /// through the Core rule above, by the machine's own display name, and
    /// never interpolate the import label.
    func testPeerUsageSyncNamesTheMachineThroughTheCoreRule() throws {
        let sync = try appSource("Services/PeerUsageSync.swift")
        XCTAssertTrue(sync.contains("PeerMachineNaming.usageSharedText(machine: peer?.displayLabel ?? label,"), "uses the machine's own name")
        XCTAssertFalse(sync.contains("\\(label)'s usage"), "the import label is never printed raw")
    }

    func testSavedKeyFromAnotherMachineIsNotCalledOtherMac() throws {
        XCTAssertEqual(SecretStoreError.peerKeyName, "Other machine access key")
        let message = try XCTUnwrap(SecretStoreError.notAllowed(keyName: SecretStoreError.peerKeyName).errorDescription)
        XCTAssertTrue(message.contains("Keychain approval is needed for the Other machine access key."), message)
        XCTAssertTrue(message.contains("Settings → Connections, select the machine by name and click Retry saved key"),
                      "the machine name opens its retry button, not the Other machines switch")
        XCTAssertTrue(try XCTUnwrap(SecretStoreError.notAllowed(keyName: "DeepSeek API key").errorDescription).contains("restart visualizer"))
        // Both the first machine's key and the added machines' keys use it.
        XCTAssertTrue(try appSource("Services/ExternalServices.swift").contains(
            "account: \"shared-token\", keyName: SecretStoreError.peerKeyName)"))
        XCTAssertTrue(try appSource("Services/PeerConnections.swift").contains("keyName: SecretStoreError.peerKeyName))"))
    }

    /// No string literal in the macOS app's sources says "Other Mac" (code
    /// comments may: they explain the wire value). "another Mac" is not
    /// matched: it is used only where a Mac is meant (a backup moves to a
    /// Mac; "another Mac or a Linux collector").
    func testNoAppStringLiteralSaysOtherMac() throws {
        let root = appRoot()
        let files = try XCTUnwrap(FileManager.default.enumerator(atPath: root.path)).compactMap { $0 as? String }
            .filter { $0.hasSuffix(".swift") }
        XCTAssertGreaterThan(files.count, 50, "the app sources were found")
        let literal = try NSRegularExpression(pattern: #""(?:[^"\\\n]|\\.)*""#)
        var found: [String] = []
        for file in files {
            let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let code = String(line).trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//") else { continue }
                let range = NSRange(code.startIndex..., in: code)
                for match in literal.matches(in: code, range: range) {
                    let value = (code as NSString).substring(with: match.range)
                    if value.range(of: "\\bother mac(?!hine)", options: [.regularExpression, .caseInsensitive]) != nil {
                        found.append("\(file): \(value)")
                    }
                }
            }
        }
        XCTAssertEqual(found, [], "user-visible app strings must not say Other Mac")
    }

    private func appRoot() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("visualizer/visualizer/ClaudeVisualizer")
    }

    private func appSource(_ path: String) throws -> String {
        try String(contentsOf: appRoot().appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: - CLI: new words, old words kept as aliases

    private func invocation(_ words: [String], file: StaticString = #filePath, line: UInt = #line) -> VisualizerInvocation? {
        guard case .run(let invocation) = VisualizerCLIParser.parse(words) else {
            XCTFail("\(words.joined(separator: " ")) parses", file: file, line: line)
            return nil
        }
        return invocation
    }

    func testNetworkOtherMachinesWordsAndTheOldOtherMacAlias() throws {
        let cases: [([String], String)] = [
            (["network", "other-machines", "on"], "network.other-mac"),
            (["network", "other-machines", "lan", "on"], "network.other-mac.share-lan"),
            (["network", "other-machines", "tailscale", "on"], "network.other-mac.share-tailscale"),
            (["network", "other-machines", "lan-require-key", "off"], "network.other-mac.lan-require-key"),
            (["network", "other-machines", "tailscale-require-key", "off"], "network.other-mac.tailscale-require-key"),
        ]
        for (words, setting) in cases {
            let current = try XCTUnwrap(invocation(words))
            XCTAssertEqual(current.spec.words, Array(words.dropLast()), "\(words) is the current spelling")
            XCTAssertEqual(current.requestArgs["id"] as? String, setting, "setting ids keep their stored spelling")
            var old = words
            old[1] = "other-mac"
            let aliased = try XCTUnwrap(invocation(old))
            XCTAssertEqual(aliased.spec.words, current.spec.words, "\(old) still works as an alias")
            XCTAssertEqual(aliased.requestArgs["id"] as? String, setting)
            XCTAssertEqual(aliased.requestArgs["value"] as? String, words.last)
        }
    }

    func testSessionsOtherMachinesOptionAndTheOldSpelling() throws {
        for spelling in ["--other-machines", "--other-mac"] {
            let parsed = try XCTUnwrap(invocation(["sessions", spelling]))
            XCTAssertEqual(parsed.options["other-machines"] as? Bool, true, "\(spelling) is filed under the current name")
            XCTAssertNil(parsed.options["other-mac"])
        }
        let both = try XCTUnwrap(invocation(["sessions", "--other-mac", "--other-machines"]))
        XCTAssertEqual(both.options.count, 1, "the two spellings are one option")
        guard case .failure = VisualizerCLIParser.parse(["sessions", "--other-machine"]) else {
            return XCTFail("only the two listed spellings are accepted")
        }
    }

    func testHelpAndCommandTableSayOtherMachines() throws {
        let overview = VisualizerCLIRender.helpText(.overview)
        XCTAssertTrue(overview.contains("OTHER MACHINES"))
        XCTAssertTrue(overview.contains("network other-machines"))
        XCTAssertFalse(overview.contains("Other Mac"), "no command summary says Other Mac")
        XCTAssertFalse(overview.contains("other Mac"))
        let sessions = try XCTUnwrap(VisualizerCommands.all.first { $0.id == "sessions.list" })
        let help = VisualizerCLIRender.helpText(.command(sessions))
        XCTAssertTrue(help.contains("--other-machines") && help.contains("(also --other-mac)"))
        let descriptor = VisualizerCLIRender.commandDescriptor(sessions)
        let options = try XCTUnwrap(descriptor["options"] as? [[String: Any]])
        let option = try XCTUnwrap(options.first { $0["name"] as? String == "other-machines" })
        XCTAssertEqual(option["aliases"] as? [String], ["other-mac"])
        XCTAssertNil(options.first { $0["name"] as? String == "all" }?["aliases"], "additive: only an aliased option has the key")
        let network = try XCTUnwrap(VisualizerCommands.all.first { $0.words == ["network", "other-machines"] })
        XCTAssertEqual(network.aliases, [["network", "other-mac"]])
        for spec in VisualizerCommands.all {
            XCTAssertFalse(spec.summary.contains("Other Mac") || spec.summary.contains("other Mac"), spec.displayName)
            XCTAssertFalse(spec.words.contains("other-mac"), "\(spec.displayName): other-mac is only an alias now")
        }
        XCTAssertEqual(CLICommandSpec.Group.otherMac.rawValue, "Other machines")
    }

    func testKeyScopeAndSettingsCatalogueWording() {
        XCTAssertEqual(AccessKeyScope.peer.title, "Other machines")
        for spelling in ["peer", "other-machines", "other-machine", "othermachines", "other-mac", "othermac", "mac"] {
            XCTAssertEqual(AccessKeyScope.parse(spelling), .peer, spelling)
        }
        XCTAssertEqual(AccessKeyScope.peer.rawValue, "peer", "the stored scope is unchanged")
        for spec in SettingsCatalog.all {
            XCTAssertFalse(spec.title.contains("Other Mac") || spec.title.contains("other Mac"), spec.id)
            XCTAssertFalse(spec.description.contains("Other Mac") || spec.description.contains("other Mac"), spec.id)
        }
        XCTAssertNotNil(SettingsCatalog.spec("network.other-mac"), "setting ids keep their stored spelling")
    }

    // MARK: - #144 review pass 1

    /// Parser -> control request -> the router's check (`AppControlArgs`, the
    /// one the app's `sessions` method calls). Both spellings must reach the
    /// other machines' rows, with the request key an older app also reads.
    func testBothSessionsSpellingsReachTheRoutersOtherMachinesCheck() throws {
        for spelling in ["--other-machines", "--other-mac"] {
            let request = try XCTUnwrap(invocation(["sessions", spelling])).requestArgs
            XCTAssertEqual(request["other-mac"] as? Bool, true, "\(spelling) travels under the existing request key")
            XCTAssertNil(request["other-machines"], "\(spelling): the request key is not renamed")
            XCTAssertTrue(AppControlArgs.includesOtherMachines(request), "\(spelling) lists the other machines")
        }
        let plain = try XCTUnwrap(invocation(["sessions"])).requestArgs
        XCTAssertFalse(AppControlArgs.includesOtherMachines(plain), "plain `sessions` stays local")
        let withAll = try XCTUnwrap(invocation(["sessions", "--all", "--other-machines"])).requestArgs
        XCTAssertEqual(withAll["all"] as? Bool, true, "other options are forwarded unchanged")
        XCTAssertTrue(AppControlArgs.includesOtherMachines(withAll))
        // A request from an older CLI, or one that names the current option.
        XCTAssertTrue(AppControlArgs.includesOtherMachines(["other-mac": true]))
        XCTAssertTrue(AppControlArgs.includesOtherMachines(["other-machines": true]))
        XCTAssertFalse(AppControlArgs.includesOtherMachines(["other-mac": "yes", "other-machines": 1]), "only a real true counts")
        XCTAssertFalse(AppControlArgs.includesOtherMachines([:]))
    }

    private let style = VisualizerCLIRender.Style(now: Date(timeIntervalSince1970: 1_800_000_000), timeZone: TimeZone(identifier: "UTC")!)

    private func collectorShapedNetworkStatus(requireKey: Bool) -> [String: Any] {
        NetworkStatusResult(requireKeyOnThisMac: requireKey, listeners: [
            ListenerStatus(name: "otherMac", enabled: true, port: 8078, running: true,
                           loopbackAddresses: ["127.0.0.1", "::1"],
                           networks: [NetworkReach(network: "lan", wanted: true, open: false, addresses: [], closedReason: "no_address"),
                                      NetworkReach(network: "tailscale", wanted: false, open: false, addresses: [], closedReason: nil)],
                           acceptedKeys: 0, failure: nil)
        ]).json
    }

    func testLinuxNetworkStatusIsRenderedWithNeutralWording() throws {
        for requireKey in [false, true] {
            let text = try XCTUnwrap(VisualizerCLIRender.human(commandID: "network.status",
                                                               result: collectorShapedNetworkStatus(requireKey: requireKey), style: style))
            #if os(Linux)
            XCTAssertEqual(text, """
            Other machines: on · port 8078 · running
              This machine:  127.0.0.1, ::1
              Local network: closed — this machine has no address on that network
              Tailscale:     off
              Keys:          0 accepted
            Require a key from this machine too: \(requireKey ? "on" : "off")
            """)
            #endif
            XCTAssertFalse(text.contains("Other Mac"), text)
            #if os(Linux)
            XCTAssertFalse(text.contains("this Mac") || text.contains("This Mac"), "Linux says this machine: \(text)")
            #endif
        }
    }

    func testLinuxCatalogueAndHelpUseNeutralWordingAndKeepIds() throws {
        #if os(Linux)
        let require = try XCTUnwrap(SettingsCatalog.spec("network.require-key-on-this-mac"), "the stored id is unchanged")
        XCTAssertEqual(require.title, "Require a key from this machine too")
        XCTAssertEqual(try XCTUnwrap(SettingsCatalog.spec("network.other-mac.share-lan")).title,
                       "Share this machine over the local network")
        for spec in SettingsCatalog.all {
            XCTAssertFalse(spec.title.contains("this Mac") || spec.description.contains("this Mac"), spec.id)
            XCTAssertFalse(spec.title.contains("This Mac") || spec.description.contains("This Mac"), spec.id)
        }
        let network = try XCTUnwrap(VisualizerCommands.all.first { $0.id == "network.status" })
        let overview = VisualizerCLIRender.helpText(.overview)
        XCTAssertFalse(overview.contains("this Mac") || overview.contains("This Mac"), overview)
        XCTAssertTrue(overview.contains("Require a key from this machine too"))
        XCTAssertFalse(VisualizerCLIRender.helpText(.command(network)).contains("this Mac"))
        let sessions = try XCTUnwrap(VisualizerCommands.all.first { $0.id == "sessions.list" })
        XCTAssertTrue(VisualizerCLIRender.helpText(.command(sessions)).contains("machines this machine views"))
        let keys = try XCTUnwrap(KeysResult(json: KeysResult(keys: [], requireKeyOnThisMac: true, recoveryNote: nil).json))
        XCTAssertEqual(keys.json["requireKeyOnThisMac"] as? Bool, true, "the JSON field keeps its name")
        let rendered = try XCTUnwrap(VisualizerCLIRender.human(commandID: "keys.list", result: keys.json, style: style))
        XCTAssertTrue(rendered.contains("Require a key from this machine too: on"), rendered)
        #endif
        let json = NetworkStatusResult(requireKeyOnThisMac: true, listeners: []).json
        XCTAssertEqual(json["requireKeyOnThisMac"] as? Bool, true, "JSON field names are not wording")
    }
}
