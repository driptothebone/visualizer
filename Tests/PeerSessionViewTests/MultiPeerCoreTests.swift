import Foundation
import XCTest
import ClaudeVisualizerCore

/// #94: the Mac reads several other machines at once. These checks need only
/// Core: the stored peer list and its migration from the single-peer keys,
/// two machines with different names in the web dashboard, one machine down,
/// per-machine usage import (a reimport replaces), Blob World row identity,
/// and the non-wire row tag. `MultiPeerConnectionTests` drives the real app
/// clients against fake machines.
final class MultiPeerCoreTests: XCTestCase {
    private let primary = PeerConnectionList.primaryID

    private static func peerKeys(_ defaults: UserDefaults) -> [String: String] {
        defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("peer") }.mapValues { "\($0)" }
    }

    // MARK: - The stored list

    func testSinglePeerKeysAreTheFirstMachineAndAreNeverRewritten() throws {
        let defaults = isolatedDefaults("multi-peer-core-migration")
        defaults.set(true, forKey: "peerStateEnabled")
        defaults.set("100.64.0.42", forKey: "peerStateAddress")
        defaults.set("192.168.1.20", forKey: "peerLANAddress")
        defaults.set("Fixture laptop", forKey: PeerMachineName.defaultsKey)
        let before = Self.peerKeys(defaults)

        XCTAssertEqual(PeerConnectionList.connectionIDs(defaults), [primary], "an existing setup is one machine")
        XCTAssertEqual(PeerConnectionList.keys(for: primary),
                       .init(enabled: "peerStateEnabled", address: "peerStateAddress",
                             lanAddress: "peerLANAddress", localName: "peerViewedMachineName"),
                       "the first machine reads the exact single-peer keys")
        XCTAssertEqual(PeerConnectionList.keychainAccount(for: primary), "shared-token", "and the same Keychain item")
        XCTAssertEqual(Self.peerKeys(defaults), before, "reading the list writes nothing")

        let id = try XCTUnwrap(PeerConnectionList.addAdditional(defaults))
        XCTAssertTrue(PeerConnectionList.isValidAdditionalID(id))
        XCTAssertEqual(PeerConnectionList.connectionIDs(defaults), [primary, id])
        let keys = PeerConnectionList.keys(for: id)
        XCTAssertEqual(keys.address, "peerStateAddress." + id)
        XCTAssertTrue(defaults.bool(forKey: keys.enabled), "a machine the owner adds starts on")
        XCTAssertNil(defaults.object(forKey: keys.address), "but has no address, so nothing is dialled")
        XCTAssertNotEqual(PeerConnectionList.keychainAccount(for: id), "shared-token", "its key has its own item")
        XCTAssertEqual(Self.peerKeys(defaults).filter { before.keys.contains($0.key) }, before,
                       "adding a machine leaves the first machine's keys alone")
        defaults.set("100.64.0.43", forKey: keys.address)

        PeerConnectionList.removeAdditional(defaults, id: id)
        XCTAssertEqual(Self.peerKeys(defaults), before, "removing it leaves exactly the single-peer setup")
        PeerConnectionList.removeAdditional(defaults, id: primary)
        XCTAssertEqual(Self.peerKeys(defaults), before, "the first machine is never removed this way")
    }

    func testStoredListIgnoresUnusableIDsAndHasNoCountCap() throws {
        let defaults = isolatedDefaults("multi-peer-core-bounds")
        let valid = "m0123456789ab"
        defaults.set([valid, valid, "../x", "primary", "mZZZZZZZZZZZZ", "m0123"], forKey: PeerConnectionList.additionalIDsDefaultsKey)
        XCTAssertEqual(PeerConnectionList.additionalIDs(defaults), [valid], "only valid ids, once")
        // #125: the old cap was three besides the first. Seven more go in,
        // each kept, in the order added, with its own keys and Keychain account.
        var added = [valid]
        for _ in 0..<7 { added.append(try XCTUnwrap(PeerConnectionList.addAdditional(defaults), "the list is never full")) }
        XCTAssertEqual(PeerConnectionList.additionalIDs(defaults), added)
        XCTAssertEqual(PeerConnectionList.connectionIDs(defaults), [primary] + added, "a relaunch reads every one of them")
        XCTAssertEqual(Set(added.map { PeerConnectionList.keys(for: $0).address }).count, added.count)
        XCTAssertEqual(Set(added.map(PeerConnectionList.keychainAccount(for:))).count, added.count)
        XCTAssertTrue(added.dropFirst().allSatisfy { defaults.bool(forKey: PeerConnectionList.keys(for: $0).enabled) },
                      "each machine added starts on")
        XCTAssertNil(PeerConnectionList.addAdditional(defaults, id: added[3]), "an id already listed is still refused")
        XCTAssertNil(PeerConnectionList.addAdditional(defaults, id: "../x"), "and so is an unusable one")
        PeerConnectionList.removeAdditional(defaults, id: added[2])
        XCTAssertEqual(PeerConnectionList.additionalIDs(defaults), added.filter { $0 != added[2] }, "removing one keeps the rest in order")
    }

    /// #125: each machine is bounded on its own instead of a count cap. The
    /// values are the ones the single Other Mac always had.
    func testEveryMachineHasItsOwnBoundsInsteadOfACountCap() {
        let bounds = PeerConnectionList.perMachine
        XCTAssertEqual(bounds.requestsInFlight, 1, "one request at a time per machine")
        XCTAssertEqual(bounds.requestTimeout, DomainTiming.Peer.requestTimeout)
        XCTAssertEqual(bounds.requestResourceTimeout, DomainTiming.Peer.requestResourceTimeout)
        XCTAssertGreaterThanOrEqual(bounds.requestResourceTimeout, bounds.requestTimeout, "a whole request is capped, not only its gaps")
        XCTAssertEqual(bounds.maxPayloadBytes, DomainTiming.Peer.maxPayloadBytes)
        XCTAssertEqual(bounds.maxDecodedSessions, DomainTiming.Peer.maxDecodedSessions)
        XCTAssertEqual(bounds.openPollInterval, DomainTiming.Peer.pollInterval)
        XCTAssertEqual(bounds.idlePollInterval, DomainTiming.Peer.idlePollInterval)
        XCTAssertGreaterThanOrEqual(bounds.idlePollInterval, bounds.openPollInterval)
        XCTAssertGreaterThan(DomainTiming.Peer.snapshotStaleAfter, bounds.idlePollInterval * 2,
                             "a machine read at the idle cadence still stays live between polls")
        XCTAssertLessThan(bounds.requestResourceTimeout, bounds.openPollInterval,
                          "a hanging machine gives its slot back before its next poll is due")
        XCTAssertEqual(bounds.usageSyncInterval, DomainTiming.Peer.usageSyncInterval)
        XCTAssertEqual(bounds.usageResourceTimeout, DomainTiming.Peer.usageResourceTimeout)
        XCTAssertEqual(bounds.maxUsageBytes, PeerUsageExchange.maximumCompressedBytes)
    }

    // MARK: - Rows keep their machine

    func testRowsAreGroupedPerMachineInOrderAndTheTagIsNeverOnTheWire() throws {
        let wire = Data(#"{"sessions":[{"id":"fixture-row","provider":"claude","status":"working","peerConnectionID":"m0123456789ab"}]}"#.utf8)
        let decoded = try PeerState.decode(wire).sessions
        XCTAssertNil(decoded.first?.peerConnectionID, "a peer can never name the machine its rows came from")

        let first = [PeerSession(id: "row-a", provider: "hermes"), PeerSession(id: "row-b", provider: "hermes")]
        let linuxPeer = PeerConnectionList.tagged([PeerSession(id: "row-a", provider: "hermes")], connectionID: "m0123456789ab")
        let groups = PeerConnectionList.groups(first + linuxPeer)
        XCTAssertEqual(groups.map(\.id), [primary, "m0123456789ab"])
        XCTAssertEqual(groups.map { $0.sessions.map(\.id) }, [["row-a", "row-b"], ["row-a"]],
                       "the same id on two machines stays two rows, each with its own machine")
        XCTAssertEqual(PeerConnectionList.groups(first).map(\.id), [primary], "one machine is one group")
    }

    func testAdditionalMachineNamesFollowTheViewerThenTheLinuxHostname() {
        XCTAssertEqual(PeerConnectionList.machineLabel(viewerName: "Fixture Linux", platform: "linux", reportedName: "linux-fixture"), "Fixture Linux")
        XCTAssertEqual(PeerConnectionList.machineLabel(viewerName: " ", platform: "linux", reportedName: "linux-fixture"), "linux-fixture")
        XCTAssertEqual(PeerConnectionList.machineLabel(viewerName: "Fixture laptop", platform: nil, reportedName: "Other Mac"), "Fixture laptop",
                       "a second Mac is named here")
        XCTAssertNil(PeerConnectionList.machineLabel(viewerName: nil, platform: nil, reportedName: "Fixture Mac"),
                     "a Mac's own report never names it")
        XCTAssertNil(PeerConnectionList.machineLabel(viewerName: nil, platform: "linux", reportedName: "Other Mac"))
    }

    // MARK: - Web dashboard

    private static func wire(machineName: String, platform: String?, rows: Int, provider: String = "claude") throws -> Data {
        let now = ISO8601DateFormatter().string(from: Date())
        let sessions: [[String: Any]] = (0..<rows).map { index in
            ["id": "fixture-\(machineName)-\(index)", "provider": provider, "status": "working",
             "displayName": "Fixture row \(index)", "timestamps": ["startedAt": now, "lastActiveAt": now]]
        }
        let export: [String: Any] = ["schemaVersion": 1, "machineName": machineName, "generatedAt": now,
                                     "updatedAt": now, "sessions": sessions]
        return try NetworkStateProjection.encode(try JSONSerialization.data(withJSONObject: export), platform: platform)
    }

    private func dashboardMachines(primary: (enabled: Bool, status: String, state: Data?), viewerLabel: String?,
                                   additional: [DashboardLocalHTTP.AdditionalPeerSnapshot]) throws -> (payload: [String: Any], machines: [[String: Any]]) {
        let now = ISO8601DateFormatter().string(from: Date())
        let local = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "machineName": "This Mac",
                                                                "generatedAt": now, "sessions": []] as [String: Any])
        let head = "GET /api/dashboard-state HTTP/1.1\r\nHost: 127.0.0.1:18077"
        let response = DashboardLocalHTTP.respond(
            to: Data(head.utf8), peerIsLoopback: true, listenerAddress: "127.0.0.1", peerAddress: "127.0.0.1",
            port: 18077, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil },
            stateSnapshot: { .data(local) }, peerSnapshot: { primary }, peerViewerLabel: { viewerLabel },
            additionalPeers: { additional })
        XCTAssertEqual(response.status, 200)
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        return (payload, try XCTUnwrap(payload["machines"] as? [[String: Any]]))
    }

    func testDashboardListsTwoMachinesUnderTheirOwnNames() throws {
        let laptop = try Self.wire(machineName: "fixture-laptop", platform: nil, rows: 2)
        let linuxPeer = try Self.wire(machineName: "linux-fixture", platform: "linux", rows: 1)
        let second = try Self.wire(machineName: "fixture-second-mac", platform: nil, rows: 1)
        let (payload, machines) = try dashboardMachines(primary: (true, "live", laptop), viewerLabel: "Fixture laptop", additional: [
            .init(id: "m0000000000a1", enabled: true, status: "live", state: linuxPeer, viewerLabel: ""),
            .init(id: "m0000000000a2", enabled: true, status: "live", state: second, viewerLabel: "Fixture studio"),
        ])
        XCTAssertEqual(machines.map { $0["name"] as? String }, ["This Mac", "Fixture laptop", "linux-fixture", "Fixture studio"],
                       "#138: every machine, the first included, is shown under its own name")
        XCTAssertEqual(machines.map { $0["origin"] as? String }, ["local", "peer", "peer", "peer"])
        XCTAssertEqual(payload["machineIDs"] as? [String], ["local", "peer", "peer:m0000000000a1", "peer:m0000000000a2"],
                       "a stable identity per machine, parallel to the list, so the page does not select by list position")
        XCTAssertFalse(machines.contains { $0["id"] != nil }, "the machine entries themselves are unchanged")
        XCTAssertEqual(machines.map { (($0["state"] as? [String: Any])?["sessions"] as? [Any])?.count }, [0, 2, 1, 1],
                       "each machine carries only its own rows")
        XCTAssertEqual((machines[2]["state"] as? [String: Any])?["machineName"] as? String, "linux-fixture")
        XCTAssertEqual((machines[3]["state"] as? [String: Any])?["machineName"] as? String, "Fixture studio")
        XCTAssertEqual((payload["peer"] as? [String: Any])?["status"] as? String, "live")
    }

    func testDashboardOneMachineDownNeverHidesAnother() throws {
        let linuxPeer = try Self.wire(machineName: "linux-fixture", platform: "linux", rows: 1)
        // The first machine down: the other machine is still listed.
        var result = try dashboardMachines(primary: (true, "unreachable", nil), viewerLabel: nil, additional: [
            .init(id: "m0000000000b1", enabled: true, status: "live", state: linuxPeer, viewerLabel: nil),
        ])
        XCTAssertEqual(result.machines.map { $0["name"] as? String }, ["This Mac", "linux-fixture"])
        XCTAssertEqual((result.payload["peer"] as? [String: Any])?["status"] as? String, "unreachable")
        // An additional machine down, refused, stale or off: the others stay.
        let laptop = try Self.wire(machineName: "fixture-laptop", platform: nil, rows: 1)
        result = try dashboardMachines(primary: (true, "live", laptop), viewerLabel: nil, additional: [
            .init(id: "m0000000000b2", enabled: true, status: "unreachable", state: nil, viewerLabel: "Fixture down"),
            .init(id: "m0000000000b3", enabled: true, status: "auth_refused", state: nil, viewerLabel: "Fixture refused"),
            .init(id: "m0000000000b4", enabled: false, status: "off", state: nil, viewerLabel: "Fixture off"),
            .init(id: "m0000000000b5", enabled: true, status: "live", state: linuxPeer, viewerLabel: nil),
        ])
        XCTAssertEqual(result.machines.map { $0["name"] as? String }, ["This Mac", "Other machine", "linux-fixture"])
        // A machine going down moves the others up the list but never changes their ids.
        XCTAssertEqual(result.payload["machineIDs"] as? [String], ["local", "peer", "peer:m0000000000b5"])
        let earlierBack = try dashboardMachines(primary: (true, "live", laptop), viewerLabel: nil, additional: [
            .init(id: "m0000000000b2", enabled: true, status: "live", state: laptop, viewerLabel: "Fixture back"),
            .init(id: "m0000000000b5", enabled: true, status: "live", state: linuxPeer, viewerLabel: nil),
        ])
        XCTAssertEqual(earlierBack.payload["machineIDs"] as? [String], ["local", "peer", "peer:m0000000000b2", "peer:m0000000000b5"])
        // The first machine down: this Mac and the added one keep their identities.
        let firstDown = try dashboardMachines(primary: (true, "unreachable", nil), viewerLabel: nil, additional: [
            .init(id: "m0000000000b5", enabled: true, status: "live", state: linuxPeer, viewerLabel: nil),
        ])
        XCTAssertEqual(firstDown.payload["machineIDs"] as? [String], ["local", "peer:m0000000000b5"])
        XCTAssertEqual(firstDown.machines.count, 2, "ids stay parallel to the machines")
    }

    /// #125: eight other machines (the first plus seven added), one of them
    /// unreachable and one over the size ceiling. Every other machine is listed
    /// under its own name with its own rows and identity; those two are absent.
    func testDashboardListsManyMachinesAndOneUnreachableHidesNone() throws {
        let laptop = try Self.wire(machineName: "fixture-laptop", platform: nil, rows: 2)
        let names = ["linux-fixture", "fixture-collector-b", "fixture-collector-c", "fixture-collector-d"]
        var additional: [DashboardLocalHTTP.AdditionalPeerSnapshot] = []
        for (index, name) in names.enumerated() {
            additional.append(.init(id: "m00000000010\(index)", enabled: true, status: "live",
                                    state: try Self.wire(machineName: name, platform: "linux", rows: index + 1), viewerLabel: nil))
        }
        // The third added machine is down: polled, never answered.
        additional.insert(.init(id: "m0000000001ff", enabled: true, status: "unreachable", state: nil, viewerLabel: "Fixture down"), at: 2)
        additional.append(.init(id: "m0000000001fe", enabled: true, status: "live",
                                state: try Self.wire(machineName: "Other Mac", platform: nil, rows: 1), viewerLabel: "Fixture studio"))
        // One answers with more than one machine's size ceiling: only it is left out.
        additional.insert(.init(id: "m0000000001fd", enabled: true, status: "live",
                                state: Data(count: DashboardLocalHTTP.maximumStateBytes + 1), viewerLabel: "Fixture oversized"), at: 4)
        XCTAssertEqual(additional.count, 7, "seven machines besides the first")
        let (payload, machines) = try dashboardMachines(primary: (true, "live", laptop), viewerLabel: "Fixture laptop", additional: additional)
        XCTAssertEqual(machines.map { $0["name"] as? String },
                       ["This Mac", "Fixture laptop", "linux-fixture", "fixture-collector-b", "fixture-collector-c", "fixture-collector-d", "Fixture studio"],
                       "every reachable machine under its own name; the unreachable one is simply absent")
        XCTAssertEqual(payload["machineIDs"] as? [String],
                       ["local", "peer", "peer:m000000000100", "peer:m000000000101", "peer:m000000000102", "peer:m000000000103", "peer:m0000000001fe"])
        XCTAssertEqual(machines.map { (($0["state"] as? [String: Any])?["sessions"] as? [Any])?.count }, [0, 2, 1, 2, 3, 4, 1],
                       "each machine carries only its own rows")
        XCTAssertFalse(machines.contains { ["Fixture down", "Fixture oversized"].contains($0["name"] as? String) })

        // The same set with the first machine down too: the five others stay.
        let firstDown = try dashboardMachines(primary: (true, "unreachable", nil), viewerLabel: "Fixture laptop", additional: additional)
        XCTAssertEqual(firstDown.machines.count, 6, "this Mac and five reachable added machines")
        XCTAssertEqual((firstDown.payload["peer"] as? [String: Any])?["status"] as? String, "unreachable")
    }

    func testDashboardWithOneMachineIsUnchanged() throws {
        let laptop = try Self.wire(machineName: "fixture-laptop", platform: nil, rows: 1)
        let (payload, machines) = try dashboardMachines(primary: (true, "live", laptop), viewerLabel: "Fixture laptop", additional: [])
        XCTAssertEqual(Set(payload.keys), ["machines", "local", "peer", "generatedAt"], "no new top-level keys without an added machine")
        XCTAssertEqual(machines.map { $0["name"] as? String }, ["This Mac", "Fixture laptop"], "#138: the first machine by its name")
    }

    // MARK: - Usage facts per machine

    private static func usageBody(installation: String, machine: String, tokens: [Int]) throws -> Data {
        let timestamp = Int64(ISO8601DateFormatter().date(from: "2026-10-20T12:00:00Z")!.timeIntervalSince1970 * 1000)
        let facts = tokens.enumerated().map { index, count in
            UsageLedgerFact(installationID: installation, measurementSource: CLILedgerMeasurementSource.codexCLI,
                sourceEventID: "fixture-\(installation)-event-\(index)", sourceRevision: 1, harness: .hermes,
                profileID: "fixture-profile", childSessionID: "fixture-\(installation)-session-\(index)",
                provider: "fixture-provider", model: "fixture-model", billingClass: .meteredAPI, quality: .reconstructed,
                periodGrain: .day, dayKey: "2026-10-20", counts: .init(totalTokens: Int64(count)),
                sourceAtMs: timestamp, observedAtMs: timestamp)
        }
        return try PeerUsageExchange.encode(.init(installationID: installation, machineID: machine, machineName: nil,
                                                  ledgerSchema: UsageLedgerStore.currentSchemaVersion, facts: facts))
    }

    func testUsageImportsPerMachineAndAReimportReplaces() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("multi-peer-usage-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try UsageLedgerStore(path: directory.appendingPathComponent("ledger.db").path)
        defer { store.close() }
        func totals() throws -> [Int64] {
            let filter = UsageLedgerFilter(grain: .day, periodFrom: "2026-10-20", periodTo: "2026-10-20",
                                           measurementSources: [CLILedgerMeasurementSource.codexCLI])
            return try store.query(filter, grouping: [.machine], limit: 10).aggregates
                .map { $0.counters.totalTokens ?? 0 }.sorted()
        }
        let laptop = try Self.usageBody(installation: "fixture-install-laptop", machine: "fixture-machine-laptop", tokens: [100, 200])
        let linuxPeer = try Self.usageBody(installation: "fixture-install-linux", machine: "fixture-machine-linux", tokens: [500])

        XCTAssertEqual(PeerUsageExchange.importDocument(body: laptop, store: store, localMachineID: "fixture-local", nowMs: 1),
                       .imported(factCount: 2, label: "Other Mac"), "the first machine keeps the document's name")
        XCTAssertEqual(PeerUsageExchange.importDocument(body: linuxPeer, store: store, localMachineID: "fixture-local", nowMs: 2,
                                                        machineLabel: "Fixture Linux"),
                       .imported(factCount: 1, label: "Fixture Linux"), "another machine is imported under its own name")
        XCTAssertEqual(try totals(), [300, 500], "two machines, each its own")
        XCTAssertEqual(Set(try UsageLedgerMachineImport.importedMachineNames(store: store).values), ["Other Mac", "Fixture Linux"])

        let smaller = try Self.usageBody(installation: "fixture-install-laptop", machine: "fixture-machine-laptop", tokens: [100])
        XCTAssertEqual(PeerUsageExchange.importDocument(body: smaller, store: store, localMachineID: "fixture-local", nowMs: 3),
                       .imported(factCount: 1, label: "Other Mac"))
        XCTAssertEqual(try totals(), [100, 500], "a reimport replaces that machine's facts and leaves the other alone")
        XCTAssertEqual(PeerUsageExchange.importDocument(body: linuxPeer, store: store, localMachineID: "fixture-local", nowMs: 4,
                                                        machineLabel: "Fixture Linux"),
                       .unchanged(label: "Fixture Linux"), "the same document again adds nothing")
        XCTAssertEqual(try totals(), [100, 500])
    }

    // MARK: - Blob World

    func testBlobRowsOfAnotherMachineKeepTheirOwnIdsAndName() throws {
        let state = try PeerState.decode(Data(#"{"generatedAt":"2026-10-16T12:00:00Z","machineName":"Other Mac","sessions":[{"id":"fixture-row","provider":"claude","status":"working"}]}"#.utf8))
        let first = PeerBlobFeed.sessions(from: state, viewerLabel: "Fixture laptop")
        let second = PeerBlobFeed.sessions(from: state, viewerLabel: "Fixture studio", connectionID: "m0000000000c1")
        XCTAssertEqual(first.map(\.id), ["peer:fixture-row"], "the first machine's rows are unchanged")
        XCTAssertEqual(first.map(\.machine), ["Fixture laptop"], "#138: the first machine is named like the others")
        XCTAssertEqual(first.first?.viewerNamed, true)
        XCTAssertEqual(second.map(\.id), ["peer:m0000000000c1:fixture-row"], "never the same id as another machine's row")
        XCTAssertEqual(second.map(\.machine), ["Fixture studio"])

        // The loopback Blob projection keeps each name (#138: the first machine's too).
        let rows = try JSONSerialization.jsonObject(with: JSONEncoder().encode(first + second))
        let scene = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "generatedAt": "2026-11-12T08:00:00Z",
                                                                 "sessions": rows] as [String: Any])
        func machines(_ projected: Data) throws -> [String?] {
            let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: projected) as? [String: Any])
            return (root["sessions"] as? [[String: Any]] ?? []).map { $0["machine"] as? String }
        }
        let named = try machines(NetworkStateProjection.encode(scene, machineName: "This Mac", keepDisplayNames: true, platform: nil))
        XCTAssertEqual(named.count, 2)
        XCTAssertEqual(Set(named), ["Fixture laptop", "Fixture studio"])
        let shared = try machines(NetworkStateProjection.encode(scene, machineName: "This Mac", platform: nil))
        XCTAssertEqual(Set(shared), ["Other Mac"], "names never leave this Mac's own Blob scene")
    }

    /// One disconnected machine's publication is 179 s old and the healthy
    /// one's is current: two seconds on, the healthy machine's rows must stay.
    func testBlobRowsExpirePerMachineBetweenPublications() {
        let window = DomainTiming.Peer.snapshotStaleAfter
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        func rows(_ id: String) -> [[String: Any]] { [["id": id]] }
        func ids(_ groups: [PeerBlobFeedGroup], at now: Date) -> [String] {
            PeerBlobFeedGroup.fresh(groups, now: now, staleAfter: window).rows.compactMap { $0["id"] as? String }
        }
        let silent = PeerBlobFeedGroup(key: PeerBlobFeedGroup.primaryKey, rows: rows("peer:silent"), at: t0.addingTimeInterval(-179))
        let healthy = PeerBlobFeedGroup(key: "m0000000000d1", rows: rows("peer:m0000000000d1:healthy"), at: t0)
        let groups = [silent, healthy]

        XCTAssertEqual(ids(groups, at: t0), ["peer:silent", "peer:m0000000000d1:healthy"])
        XCTAssertEqual(ids(groups, at: t0.addingTimeInterval(1)), ["peer:silent", "peer:m0000000000d1:healthy"],
                       "still inside the silent machine's last second")
        // No publication in between: the silent machine ages out alone.
        XCTAssertEqual(ids(groups, at: t0.addingTimeInterval(2)), ["peer:m0000000000d1:healthy"],
                       "the healthy machine is only 2 s old and stays")
        XCTAssertEqual(ids(groups, at: t0.addingTimeInterval(window - 1)), ["peer:m0000000000d1:healthy"])
        XCTAssertEqual(ids(groups, at: t0.addingTimeInterval(window + 1)), [], "and it expires on its own clock")

        // The order of the groups does not matter, and the live keys follow the rows.
        let reversed = PeerBlobFeedGroup.fresh([healthy, silent], now: t0.addingTimeInterval(2), staleAfter: window)
        XCTAssertEqual(reversed.keys, ["m0000000000d1"])
        XCTAssertEqual(PeerBlobFeedGroup.fresh(groups, now: t0, staleAfter: window).keys, [PeerBlobFeedGroup.primaryKey, "m0000000000d1"])

        // #125: five machines, one silent for longer than the window: the four
        // publishing ones stay, in order, each under its own key.
        let five = ["m0000000000f1", "m0000000000f2", "m0000000000f3", "m0000000000f4"].map {
            PeerBlobFeedGroup(key: $0, rows: rows("peer:\($0):row"), at: t0)
        }
        let silentLong = PeerBlobFeedGroup(key: "m0000000000f0", rows: rows("peer:m0000000000f0:row"), at: t0.addingTimeInterval(-window - 1))
        let many = PeerBlobFeedGroup.fresh([silentLong] + five, now: t0, staleAfter: window)
        XCTAssertEqual(many.keys, five.map(\.key))
        XCTAssertEqual(many.rows.count, 4)

        // A machine that published nothing contributes nothing and hides no other.
        let empty = PeerBlobFeedGroup(key: "m0000000000d2", rows: [], at: t0)
        XCTAssertEqual(ids([empty, healthy], at: t0), ["peer:m0000000000d1:healthy"])
    }
}
