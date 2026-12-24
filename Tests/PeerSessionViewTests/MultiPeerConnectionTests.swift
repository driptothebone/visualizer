import Foundation
import AppKit
import SwiftUI
import TicToolsTheme
import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// #94: fake machines answering by address. A machine in `down` refuses
/// connections; one in `hanging` (#125) accepts the request and never answers,
/// like a sleeping or blackholed machine; one without a document answers 404.
final class MultiPeerFixtureProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    static var documents: [String: Data] = [:]
    static var protectedHosts: Set<String> = []
    static var down: Set<String> = []
    static var hanging: Set<String> = []
    static var requests: [(host: String, token: String?)] = []
    /// Requests to a hanging machine that were cancelled by the app.
    static var cancelledHanging = 0

    static func reset() {
        lock.lock()
        documents = [:]
        protectedHosts = []
        down = []
        hanging = []
        requests = []
        cancelledHanging = 0
        lock.unlock()
    }

    static func requestCount(host: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return requests.filter { $0.host == host }.count
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let host = url.host ?? ""
        Self.lock.lock()
        Self.requests.append((host, request.value(forHTTPHeaderField: "X-Visualizer-Peer-Token")))
        let body = url.path == "/api/state" ? Self.documents[host] : nil
        let isDown = Self.down.contains(host)
        let isHanging = Self.hanging.contains(host)
        let refused = Self.protectedHosts.contains(host) &&
            request.value(forHTTPHeaderField: "X-Visualizer-Peer-Token") != "fixture-readable-peer-key"
        Self.lock.unlock()
        if isHanging { return } // never answers; only a cancel ends it
        if isDown {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: refused ? 403 : (body == nil ? 404 : 200), httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !refused, let body { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        let host = request.url?.host ?? ""
        Self.lock.lock()
        if Self.hanging.contains(host) { Self.cancelledHanging += 1 }
        Self.lock.unlock()
    }
}

/// A local update left this saved item visible but denied. Only the test
/// simulates the owner changing its access while the app stays open.
final class PeerRetryFixture: SecretItemBackend, @unchecked Sendable {
    var status = PeerCredentialRecovery.Status.approvalNeeded
    private(set) var reads = 0
    func itemExists() throws -> Bool { status != .missing }
    func readSecret() throws -> String? {
        reads += 1
        switch status {
        case .approvalNeeded: throw SecretStoreError.notAllowed(keyName: SecretStoreError.peerKeyName)
        case .ready: return "fixture-readable-peer-key"
        case .missing: XCTFail("No data read for a missing item"); return nil
        case .unavailable: throw SecretStoreError.status(-25291)
        }
    }
    func writeSecret(_ value: String) throws { XCTFail("Retry cannot replace a key") }
    func deleteSecret() throws { XCTFail("Retry cannot delete a key") }
}

/// An in-memory key item: no Keychain is touched.
final class MultiPeerMemorySecret: SecretItemBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func itemExists() throws -> Bool { lock.lock(); defer { lock.unlock() }; return value != nil }
    func readSecret() throws -> String? { lock.lock(); defer { lock.unlock() }; return value }
    func writeSecret(_ newValue: String) throws { lock.lock(); value = newValue; lock.unlock() }
    func deleteSecret() throws { lock.lock(); value = nil; lock.unlock() }
}

/// An in-memory key item whose deletion can be made to fail.
final class MultiPeerFlakySecret: SecretItemBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    private var failingDelete = false
    private var deletes = 0
    var failDelete: Bool {
        get { lock.lock(); defer { lock.unlock() }; return failingDelete }
        set { lock.lock(); failingDelete = newValue; lock.unlock() }
    }
    var deleteCalls: Int { lock.lock(); defer { lock.unlock() }; return deletes }
    var isHeld: Bool { lock.lock(); defer { lock.unlock() }; return value != nil }
    func itemExists() throws -> Bool { lock.lock(); defer { lock.unlock() }; return value != nil }
    func readSecret() throws -> String? { lock.lock(); defer { lock.unlock() }; return value }
    func writeSecret(_ newValue: String) throws { lock.lock(); value = newValue; lock.unlock() }
    func deleteSecret() throws {
        lock.lock(); defer { lock.unlock() }
        deletes += 1
        if failingDelete { throw SecretStoreError.status(-25293) }
        value = nil
    }
}

/// An in-memory key item with the one Keychain rule #231 depends on: the
/// data is readable only when the running build created the item. A save
/// removes the old item and adds a new one; either step can be made to fail.
final class MultiPeerOwnedSecret: SecretItemBackend, @unchecked Sendable {
    enum SaveFailure { case none, removal, add }
    private let lock = NSLock()
    private var value: String?
    private var createdByRunningBuild = false
    private var failure = SaveFailure.none
    var saveFailure: SaveFailure {
        get { lock.lock(); defer { lock.unlock() }; return failure }
        set { lock.lock(); failure = newValue; lock.unlock() }
    }
    var heldValue: String? { lock.lock(); defer { lock.unlock() }; return value }

    init(blockedValue: String) { value = blockedValue }

    func itemExists() throws -> Bool { lock.lock(); defer { lock.unlock() }; return value != nil }
    func readSecret() throws -> String? {
        lock.lock(); defer { lock.unlock() }
        guard value == nil || createdByRunningBuild else {
            throw SecretStoreError.notAllowed(keyName: SecretStoreError.peerKeyName)
        }
        return value
    }
    func writeSecret(_ newValue: String) throws {
        lock.lock(); defer { lock.unlock() }
        if failure == .removal { throw SecretStoreError.status(-61) }
        value = nil
        if failure == .add { throw SecretStoreError.status(-61) }
        value = newValue
        createdByRunningBuild = true
    }
    func deleteSecret() throws { lock.lock(); value = nil; lock.unlock() }
}

final class MultiPeerConnectionTests: XCTestCase {
    private let laptopAddress = "100.64.0.41"
    private let gxAddress = "100.64.0.42"

    override func setUp() {
        super.setUp()
        MultiPeerFixtureProtocol.reset()
    }

    private func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MultiPeerFixtureProtocol.self]
        return configuration
    }

    /// What a peer serves: a Mac (no platform, fixed "Other Mac") or the
    /// Linux collector (its hostname), projected exactly as on the wire.
    private func wire(machineName: String, platform: String?, rowID: String) throws -> Data {
        let now = ISO8601DateFormatter().string(from: Date())
        let export: [String: Any] = ["schemaVersion": 1, "machineName": machineName, "generatedAt": now, "updatedAt": now,
            "sessions": [["id": rowID, "provider": "claude", "status": "working", "displayName": "Fixture " + rowID,
                          "timestamps": ["startedAt": now, "lastActiveAt": now]]]]
        return try NetworkStateProjection.encode(try JSONSerialization.data(withJSONObject: export), platform: platform)
    }

    /// The session IDs a peer actually serves. The wire projection keeps only
    /// canonical IDs and turns every other one into an opaque `dashboard-<hex>`
    /// ID, so a test reads them from the encoded document, not from the fixture row.
    private func servedSessionIDs(_ document: Data?) throws -> [String] {
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(document)) as? [String: Any])
        let sessions = try XCTUnwrap(root["sessions"] as? [[String: Any]])
        return try sessions.map { try XCTUnwrap($0["id"] as? String) }
    }

    @MainActor
    private func makePeers(_ label: String) -> (UserDefaults, PeerStateClient, PeerConnections) {
        let defaults = isolatedDefaults(label)
        defaults.set(true, forKey: "peerStateEnabled")
        defaults.set(laptopAddress, forKey: "peerStateAddress")
        defaults.set("Fixture laptop", forKey: PeerMachineName.defaultsKey)
        let primary = PeerStateClient(defaults: defaults, configuration: configuration(), automaticallyPoll: false)
        let peers = PeerConnections(primary: primary, defaults: defaults, configuration: configuration(),
                                    automaticallyPoll: false, credentialStore: { _ in CachedSecretStore(backend: MultiPeerMemorySecret()) })
        return (defaults, primary, peers)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<50 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTFail("timed out", file: file, line: line)
    }

    // MARK: - Saved key recovery

    @MainActor
    func testProtectedMachineRetryReportsEachDenialThenReconnectsWithoutRestart() async throws {
        let backend = PeerRetryFixture()
        let (defaults, primary, _) = makePeers("peer-retry")
        let peers = PeerConnections(primary: primary, defaults: defaults, configuration: configuration(),
                                    automaticallyPoll: false, credentialStore: { _ in CachedSecretStore(backend: backend) })
        let machine = try XCTUnwrap(peers.addMachine())
        defer { machine.client.stop() }
        MultiPeerFixtureProtocol.documents[gxAddress] = try wire(machineName: "fixture-linux", platform: "linux", rowID: "retry-row")
        MultiPeerFixtureProtocol.protectedHosts = [gxAddress]
        machine.client.setAddress(gxAddress)
        if !machine.client.enabled { machine.client.toggle() }
        try await waitUntil { machine.client.authenticationRefused }
        XCTAssertEqual(machine.client.dashboardSnapshot.status, "key_approval_needed")
        XCTAssertNil(machine.tokenNote)
        XCTAssertTrue(machine.tokenError?.contains("Keychain Access") == true)
        XCTAssertFalse(machine.saveToken("bad"))
        XCTAssertNotNil(machine.tokenNote, "Validation errors still appear while waiting for approval")
        let requests = MultiPeerFixtureProtocol.requestCount(host: gxAddress)
        for n in 1...2 {
            XCTAssertEqual(machine.retrySavedToken(), .approvalNeeded)
            XCTAssertNil(machine.tokenNote)
            XCTAssertEqual(backend.reads, n + 1)
            XCTAssertTrue(machine.tokenStored)
            XCTAssertEqual(machine.client.dashboardSnapshot.status, "key_approval_needed")
        }
        backend.status = .unavailable
        XCTAssertEqual(machine.retrySavedToken(), .unavailable)
        XCTAssertTrue(machine.tokenNote?.contains("-25291") == true)
        XCTAssertEqual(machine.client.dashboardSnapshot.status, "key_unavailable")
        XCTAssertEqual(backend.reads, 4)
        XCTAssertEqual(MultiPeerFixtureProtocol.requestCount(host: gxAddress), requests)
        backend.status = .ready
        XCTAssertEqual(machine.retrySavedToken(), .ready)
        XCTAssertEqual(machine.client.dashboardSnapshot.status, "auth_refused", "Reading a key is not proof the machine accepted it")
        try await waitUntil { machine.client.freshness == .live }
        XCTAssertEqual(machine.client.visibleSessions.count, 1)
        XCTAssertEqual(backend.reads, 5)
        XCTAssertEqual(MultiPeerFixtureProtocol.requestCount(host: gxAddress), requests + 1)
    }

    @MainActor
    func testRetryDeniedKeyPreservesLiveKeylessSessions() async throws {
        let backend = PeerRetryFixture()
        let (defaults, primary, _) = makePeers("peer-retry-keyless")
        let peers = PeerConnections(primary: primary, defaults: defaults, configuration: configuration(),
                                    automaticallyPoll: false, credentialStore: { _ in CachedSecretStore(backend: backend) })
        let machine = try XCTUnwrap(peers.addMachine())
        defer { machine.client.stop() }
        MultiPeerFixtureProtocol.documents[gxAddress] = try wire(machineName: "fixture-linux", platform: "linux", rowID: "keyless-row")
        machine.client.setAddress(gxAddress)
        if !machine.client.enabled { machine.client.toggle() }
        try await waitUntil { machine.client.freshness == .live }
        let before = machine.client.authorizationGeneration
        XCTAssertEqual(machine.retrySavedToken(), .approvalNeeded)
        XCTAssertEqual(machine.client.authorizationGeneration, before)
        XCTAssertEqual(machine.client.dashboardSnapshot.status, "live")
        XCTAssertEqual(machine.client.visibleSessions.count, 1)
        XCTAssertEqual(backend.reads, 2)
        backend.status = .missing
        XCTAssertEqual(machine.retrySavedToken(), .missing)
        XCTAssertFalse(machine.tokenStored)
        XCTAssertEqual(backend.reads, 2, "The disappeared key is never read")
        XCTAssertEqual(machine.client.dashboardSnapshot.status, "live")
        XCTAssertEqual(machine.client.visibleSessions.count, 1)
    }

    // #231: saving over a key the Keychain blocks must hold after a restart,
    // and a save that fails must say what is really stored.
    @MainActor
    func testSavingOverABlockedKeyIsReadyAfterARestartAndFailedSavesAreTruthful() throws {
        let backend = MultiPeerOwnedSecret(blockedValue: "fixture-key-from-an-older-build")
        let (defaults, primary, _) = makePeers("peer-save-over-blocked")
        // Each `PeerConnections` is one launch: a new store with nothing in memory.
        func launch() -> PeerConnections {
            PeerConnections(primary: primary, defaults: defaults, configuration: configuration(),
                            automaticallyPoll: false, credentialStore: { _ in CachedSecretStore(backend: backend) })
        }
        let machine = try XCTUnwrap(launch().addMachine())
        XCTAssertEqual(machine.tokenReadStatus, .approvalNeeded)
        XCTAssertTrue(machine.tokenStored)

        // The removal fails: not saved, and the old item is still there, still blocked.
        backend.saveFailure = .removal
        XCTAssertFalse(machine.saveToken("fixture-replacement-key"))
        XCTAssertTrue(machine.tokenNote?.contains("-61") == true)
        XCTAssertTrue(machine.tokenStored)
        XCTAssertEqual(machine.credentialProblem?.status, "key_unavailable")
        XCTAssertEqual(backend.heldValue, "fixture-key-from-an-older-build")
        XCTAssertEqual(try XCTUnwrap(launch().additional.first).tokenReadStatus, .approvalNeeded)

        // The add fails after the removal: not saved, and no key is stored any more.
        backend.saveFailure = .add
        XCTAssertFalse(machine.saveToken("fixture-replacement-key"))
        XCTAssertTrue(machine.tokenNote?.contains("-61") == true)
        XCTAssertFalse(machine.tokenStored, "a key that is gone is not reported as stored")
        XCTAssertEqual(machine.tokenReadStatus, .missing)
        XCTAssertEqual(machine.credentialProblem?.status, "missing_key")
        XCTAssertNil(backend.heldValue)

        // The save works: ready now, and ready after a restart with no in-memory copy.
        backend.saveFailure = .none
        XCTAssertTrue(machine.saveToken("fixture-replacement-key"))
        XCTAssertEqual(machine.tokenReadStatus, .ready)
        XCTAssertNil(machine.credentialProblem)
        let restarted = try XCTUnwrap(launch().additional.first)
        XCTAssertEqual(restarted.id, machine.id)
        XCTAssertEqual(restarted.tokenReadStatus, .ready)
        XCTAssertTrue(restarted.tokenStored)
        XCTAssertEqual(backend.heldValue, "fixture-replacement-key")
    }

    // MARK: - Migration from the single-peer keys

    @MainActor
    func testSinglePeerSettingsMigrateUnchangedAndKeepWorking() async throws {
        MultiPeerFixtureProtocol.documents[laptopAddress] = try wire(machineName: "fixture-laptop", platform: nil, rowID: "laptop-row")
        let (defaults, primary, peers) = makePeers("multi-peer-migration")
        let before = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("peer") }.mapValues { "\($0)" }

        XCTAssertEqual(primary.connectionID, PeerConnectionList.primaryID)
        XCTAssertTrue(primary.enabled)
        XCTAssertEqual(primary.address, laptopAddress)
        XCTAssertEqual(primary.displayLabel, "Fixture laptop")
        XCTAssertTrue(peers.additional.isEmpty, "a single-peer setup gains no machine")
        primary.fetchNow()
        try await waitUntil { primary.freshness == .live }
        XCTAssertEqual(primary.visibleSessions.count, 1, "and keeps reading its peer")
        XCTAssertNil(primary.visibleSessions.first?.peerConnectionID, "the first machine's rows stay unmarked")

        // A relaunch with a second machine restores both, from their own keys.
        let added = try XCTUnwrap(peers.addMachine())
        added.client.setAddress(gxAddress)
        added.client.setLocalName("Fixture Linux")
        let relaunchedPrimary = PeerStateClient(defaults: defaults, configuration: configuration(), automaticallyPoll: false)
        let relaunched = PeerConnections(primary: relaunchedPrimary, defaults: defaults, configuration: configuration(),
                                         automaticallyPoll: false, credentialStore: { _ in CachedSecretStore(backend: MultiPeerMemorySecret()) })
        XCTAssertEqual(relaunched.additional.map(\.id), [added.id])
        XCTAssertEqual(relaunched.additional.first?.client.address, gxAddress)
        XCTAssertEqual(relaunched.additional.first?.client.localName, "Fixture Linux")
        XCTAssertEqual(relaunchedPrimary.address, laptopAddress)
        XCTAssertEqual(relaunchedPrimary.displayLabel, "Fixture laptop")

        peers.removeMachine(id: added.id)
        XCTAssertTrue(peers.additional.isEmpty)
        XCTAssertEqual(defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("peer") }.mapValues { "\($0)" }, before,
                       "removing the second machine leaves exactly the single-peer settings")
    }

    // MARK: - Two machines, two names

    @MainActor
    func testCollectorStartsReadingThenPublishesAndExpiresWhileStillReachable() async throws {
        _ = NSApplication.shared
        let now = ISO8601DateFormatter().string(from: Date())
        let pending: [String: Any] = ["schemaVersion": 1, "generatedAt": now, "sessions": [],
                                      "unreadProviders": ["codex"], "readingProviders": ["codex"]]
        MultiPeerFixtureProtocol.documents[laptopAddress] = try NetworkStateProjection.encode(
            JSONSerialization.data(withJSONObject: pending), platform: "linux")
        let (_, client, _) = makePeers("multi-peer-pending")
        var delivered: PeerState?
        client.onSnapshot = { delivered = $0 }
        client.fetchNow()
        try await waitUntil { client.freshness == .live && client.state?.readingProviders == ["codex"] }
        XCTAssertNil(client.lastError)
        let note = PeerReadWarning(client: client)
        XCTAssertEqual(note.message, VisualizerLocalization.format("Reading %@ sessions…", "Codex"))
        for theme in VisualTheme.allCases {
            let host = NSHostingView(rootView: note.frame(width: 320).fixedSize(horizontal: false, vertical: true)
                .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false))
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 1)
        }

        let healthy = try wire(machineName: "fixture", platform: "linux", rowID: "visible")
        MultiPeerFixtureProtocol.documents[laptopAddress] = healthy
        client.fetchNow()
        try await waitUntil { client.visibleSessions.count == 1 }
        XCTAssertNil(note.message)
        XCTAssertEqual(delivered?.sessions.count, 1)
        XCTAssertNotNil(client.dashboardSnapshot.rawState)

        let old: [String: Any] = ["schemaVersion": 1, "generatedAt": "2020-01-01T00:00:00Z", "sessions": []]
        MultiPeerFixtureProtocol.documents[laptopAddress] = try NetworkStateProjection.encode(
            JSONSerialization.data(withJSONObject: old), platform: "linux", maximumAge: 30)
        client.fetchNow()
        try await waitUntil { client.freshness == .stale }
        XCTAssertNil(client.lastError)
        XCTAssertTrue(client.visibleSessions.isEmpty)
        XCTAssertNil(delivered, "a reachable but late collector cannot keep working blobs on screen")
        XCTAssertNil(client.dashboardSnapshot.rawState)
        XCTAssertEqual(client.dashboardSnapshot.status, "stale")

        MultiPeerFixtureProtocol.documents[laptopAddress] = healthy
        client.fetchNow()
        try await waitUntil { client.freshness == .live && client.visibleSessions.count == 1 }
    }

    @MainActor
    func testLinuxReadWarningFollowsOnlyTheAffectedLiveMachine() async throws {
        _ = NSApplication.shared
        let now = ISO8601DateFormatter().string(from: Date())
        func snapshot(_ unread: [String]) throws -> Data {
            var document: [String: Any] = ["schemaVersion": 1, "generatedAt": now, "updatedAt": now, "sessions": []]
            if !unread.isEmpty { document["unreadProviders"] = unread }
            return try NetworkStateProjection.encode(JSONSerialization.data(withJSONObject: document), platform: "linux")
        }
        let empty = try snapshot([])
        MultiPeerFixtureProtocol.documents[laptopAddress] = empty
        MultiPeerFixtureProtocol.documents[gxAddress] = try snapshot(["codex", "opencode"])
        let (_, primary, peers) = makePeers("multi-peer-read-warning")
        let added = try XCTUnwrap(peers.addMachine()).client
        added.setAddress(gxAddress)
        primary.fetchNow()
        try await waitUntil { primary.freshness == .live && added.freshness == .live }

        let first = PeerReadWarning(client: primary)
        let second = PeerReadWarning(client: added)
        XCTAssertNil(first.message)
        XCTAssertEqual(second.message, VisualizerLocalization.format("Session data unavailable for %@.", "Codex, OpenCode"))
        XCTAssertNil(added.lastError)
        for theme in VisualTheme.allCases {
            func height(_ warning: PeerReadWarning) -> CGFloat {
                let host = NSHostingView(rootView: VStack(spacing: 0) {
                    Color.clear.frame(height: 1)
                    warning
                }.frame(width: 320).fixedSize(horizontal: false, vertical: true)
                    .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false))
                host.layoutSubtreeIfNeeded()
                return host.fittingSize.height
            }
            XCTAssertGreaterThan(height(second), height(first))
        }

        MultiPeerFixtureProtocol.documents[gxAddress] = empty
        MultiPeerFixtureProtocol.documents[laptopAddress] = try snapshot(["hermes"])
        added.fetchNow()
        primary.fetchNow()
        try await waitUntil { added.state?.unreadProviders == [] && primary.state?.unreadProviders == ["hermes"] }
        XCTAssertNil(second.message)
        XCTAssertEqual(first.message, VisualizerLocalization.format("Session data unavailable for %@.", "Hermes"))
        XCTAssertEqual(primary.freshness, .live)
        XCTAssertEqual(added.freshness, .live)
        primary.toggle()
        XCTAssertNil(first.message)
    }

    @MainActor
    func testTwoPeersWithDifferentMachineNamesEachKeepTheirOwnTag() async throws {
        MultiPeerFixtureProtocol.documents[laptopAddress] = try wire(machineName: "fixture-laptop", platform: nil, rowID: "laptop-row")
        MultiPeerFixtureProtocol.documents[gxAddress] = try wire(machineName: "linux-fixture", platform: "linux", rowID: "linux-row")
        let (_, primary, peers) = makePeers("multi-peer-two")
        let linuxPeer = try XCTUnwrap(peers.addMachine())
        linuxPeer.client.setAddress(gxAddress)
        primary.fetchNow()
        try await waitUntil { primary.freshness == .live && linuxPeer.client.freshness == .live }

        let rows = peers.liveSessions(provider: .claude)
        XCTAssertEqual(rows.count, 2)
        let groups = PeerConnectionList.groups(rows)
        XCTAssertEqual(groups.map(\.id), [PeerConnectionList.primaryID, linuxPeer.id])
        XCTAssertEqual(groups.map { peers.displayLabel(connectionID: $0.id) }, ["Fixture laptop", "linux-fixture"],
                       "the first Mac by the name given here, the Linux machine by the hostname it reports")
        XCTAssertEqual(rows.map { peers.displayLabel(for: $0) }, ["Fixture laptop", "linux-fixture"])
        linuxPeer.client.setLocalName("Fixture Linux")
        try await waitUntil { linuxPeer.client.freshness == .live }
        XCTAssertEqual(peers.displayLabel(connectionID: linuxPeer.id), "Fixture Linux", "a name given here wins")
        XCTAssertEqual(linuxPeer.usageLabel, "Fixture Linux", "and names its imported usage")

        let activity = DashboardOverviewActivity(local: [], visiblePeerSessions: primary.visibleSessions,
            peerIdentity: primary.activeAddress, peerLabel: primary.displayLabel,
            additionalPeers: [.init(identity: linuxPeer.id + "@" + linuxPeer.client.activeAddress, label: linuxPeer.client.displayLabel,
                                    sessions: linuxPeer.client.visibleSessions)])
        XCTAssertEqual(activity.entries.compactMap(\.machineLabel).sorted(), ["Fixture Linux", "Fixture laptop"])
        XCTAssertEqual(Set(activity.entries.map(\.id.machine)).count, 2, "two machines, never merged")

        // Each machine's key goes to that machine only.
        XCTAssertTrue(linuxPeer.saveToken("fixture-linux-peer-key-0123456789"))
        MultiPeerFixtureProtocol.lock.lock()
        MultiPeerFixtureProtocol.requests = []
        MultiPeerFixtureProtocol.lock.unlock()
        primary.fetchNow()
        linuxPeer.client.fetchNow()
        try await waitUntil {
            MultiPeerFixtureProtocol.lock.lock(); defer { MultiPeerFixtureProtocol.lock.unlock() }
            return Set(MultiPeerFixtureProtocol.requests.map { $0.host }) == [laptopAddress, gxAddress]
        }
        MultiPeerFixtureProtocol.lock.lock()
        let requests = MultiPeerFixtureProtocol.requests
        MultiPeerFixtureProtocol.lock.unlock()
        XCTAssertTrue(requests.filter { $0.host == gxAddress }.allSatisfy { $0.token == "fixture-linux-peer-key-0123456789" })
        XCTAssertTrue(requests.filter { $0.host == laptopAddress }.allSatisfy { $0.token == nil })
    }

    @MainActor
    func testEachToolGetsItsOwnCapOnEveryMachine() async throws {
        let cap = DomainTiming.Peer.displayCap
        let formatter = ISO8601DateFormatter()
        let now = formatter.string(from: Date())
        let earlier = formatter.string(from: Date().addingTimeInterval(-60))
        var rows: [[String: Any]] = []
        for n in 0...cap {
            rows.append(["id": "recent-\(n)", "provider": "claude", "status": "working",
                         "timestamps": ["lastActiveAt": now]])
            rows.append(["id": "older-\(n)", "provider": "codex", "status": "working",
                         "timestamps": ["lastActiveAt": earlier]])
        }
        rows.append(["id": "ended", "provider": "hermes", "status": "dead", "lifecycle": "ended"])
        rows.append(["id": "stopped", "provider": "antigravity", "status": "dead", "lifecycle": "ended"])
        let export: [String: Any] = ["schemaVersion": 1, "generatedAt": now, "sessions": rows]
        let wire = try NetworkStateProjection.encode(JSONSerialization.data(withJSONObject: export), platform: "linux")
        MultiPeerFixtureProtocol.documents = [laptopAddress: wire, gxAddress: wire]
        let (_, primary, peers) = makePeers("multi-peer-section-caps")
        let added = try XCTUnwrap(peers.addMachine())
        added.client.setAddress(gxAddress)
        primary.fetchNow()
        try await waitUntil { primary.freshness == .live && added.client.freshness == .live }

        for tool in ["claude", "codex"] {
            let provider = try XCTUnwrap(SessionProvider(rawValue: tool))
            let groups = PeerConnectionList.groups(peers.liveSessions(provider: provider))
            XCTAssertEqual(groups.map(\.id), [PeerConnectionList.primaryID, added.id])
            XCTAssertEqual(groups.map { $0.sessions.count }, [cap, cap])
            XCTAssertTrue(groups.flatMap(\.sessions).allSatisfy { $0.provider == tool })
        }
        let hermes = try XCTUnwrap(SessionProvider(rawValue: "hermes"))
        XCTAssertTrue(peers.liveSessions(provider: hermes).isEmpty)
        XCTAssertTrue(peers.liveSessions(provider: .antigravity).isEmpty, "a stopped thread leaves like any ended session")
        let global = primary.visibleSessions + peers.additionalVisibleSessions
        XCTAssertEqual(global.count, 2 * cap)
        XCTAssertTrue(global.allSatisfy { $0.provider == "claude" && !$0.isDead })
    }

    // MARK: - One machine down

    @MainActor
    func testOnePeerDownDoesNotHideTheOther() async throws {
        MultiPeerFixtureProtocol.documents[gxAddress] = try wire(machineName: "linux-fixture", platform: "linux", rowID: "linux-row")
        MultiPeerFixtureProtocol.down = [laptopAddress]
        let (_, primary, peers) = makePeers("multi-peer-down")
        let linuxPeer = try XCTUnwrap(peers.addMachine())
        linuxPeer.client.setAddress(gxAddress)
        primary.fetchNow()
        try await waitUntil { linuxPeer.client.freshness == .live && primary.lastError != nil }

        XCTAssertEqual(primary.freshness, .unreachable)
        XCTAssertTrue(primary.visibleSessions.isEmpty)
        XCTAssertEqual(peers.liveSessions(provider: .claude).count, 1, "the Linux machine's row is still shown")
        XCTAssertEqual(peers.additionalVisibleSessions.map { peers.displayLabel(for: $0) }, ["linux-fixture"])
        XCTAssertEqual(primary.dashboardSnapshot.status, "unreachable")
        XCTAssertEqual(linuxPeer.client.dashboardSnapshot.status, "live")

        // A second added machine with no address yet changes neither.
        let empty = try XCTUnwrap(peers.addMachine())
        XCTAssertEqual(empty.client.freshness, .unreachable)
        XCTAssertEqual(linuxPeer.client.freshness, .live)
        XCTAssertEqual(peers.additionalVisibleSessions.count, 1)

        // The web dashboard lists the live machine; the down ones are absent.
        let local = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "machineName": "This Mac",
            "generatedAt": ISO8601DateFormatter().string(from: Date()), "sessions": []] as [String: Any])
        let first = primary.dashboardSnapshot
        let extras = peers.additional.map { connection -> DashboardLocalHTTP.AdditionalPeerSnapshot in
            let snapshot = connection.client.dashboardSnapshot
            return .init(id: connection.id, enabled: snapshot.enabled, status: snapshot.status,
                         state: snapshot.rawState, viewerLabel: connection.client.localName)
        }
        let response = DashboardLocalHTTP.respond(
            to: Data("GET /api/dashboard-state HTTP/1.1\r\nHost: 127.0.0.1:18077".utf8), peerIsLoopback: true,
            listenerAddress: "127.0.0.1", peerAddress: "127.0.0.1", port: 18077, page: { _ in nil }, blobAsset: { _ in nil },
            legacyState: { nil }, stateSnapshot: { .data(local) }, peerSnapshot: { (first.enabled, first.status, first.rawState) },
            peerViewerLabel: { primary.localName }, additionalPeers: { extras })
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        let machines = try XCTUnwrap(payload["machines"] as? [[String: Any]])
        XCTAssertEqual(machines.map { $0["name"] as? String }, ["This Mac", "linux-fixture"])
        XCTAssertEqual((payload["peer"] as? [String: Any])?["status"] as? String, "unreachable")

        // Removing the down machine's neighbour never stops the live one.
        peers.removeMachine(id: empty.id)
        XCTAssertEqual(linuxPeer.client.freshness, .live)
    }

    // MARK: - Any number of machines, one unreachable (#125)

    /// Five machines besides the first (the old cap was three). The third
    /// never answers. The others are each read, named and shown at once; the
    /// hanging one holds only its own single request slot.
    @MainActor
    func testFiveAddedMachinesAreEachReadAndNamedAndAHangingOneDelaysNone() async throws {
        let hosts = ["100.64.0.51", "100.64.0.52", "100.64.0.53", "100.64.0.54", "100.64.0.55"]
        let hangingHost = hosts[2]
        MultiPeerFixtureProtocol.documents[laptopAddress] = try wire(machineName: "fixture-laptop", platform: nil, rowID: "laptop-row")
        for (index, host) in hosts.enumerated() where host != hangingHost {
            MultiPeerFixtureProtocol.documents[host] = try wire(machineName: "fixture-collector-\(index)", platform: "linux",
                                                                rowID: "collector-row-\(index)")
        }
        MultiPeerFixtureProtocol.hanging = [hangingHost]
        let (defaults, primary, peers) = makePeers("multi-peer-many")

        // Added in order, the hanging one before the last two: its request
        // goes out first and stays open while the later machines are read.
        var machines: [AdditionalPeerConnection] = []
        for host in hosts {
            let machine = try XCTUnwrap(peers.addMachine(), "there is no count cap")
            machine.client.setAddress(host)
            machines.append(machine)
        }
        XCTAssertEqual(peers.additional.count, 5)
        let hanging = machines[2]
        let answering = machines.enumerated().filter { $0.offset != 2 }.map(\.element)
        primary.fetchNow()
        let started = Date()
        try await waitUntil { primary.freshness == .live && answering.allSatisfy { $0.client.freshness == .live } }
        XCTAssertLessThan(Date().timeIntervalSince(started), PeerConnectionList.perMachine.requestTimeout,
                          "no machine waited for the hanging one's timeout")

        // The hanging machine is still on its one request and shows nothing.
        try await waitUntil { MultiPeerFixtureProtocol.requestCount(host: hangingHost) == 1 }
        XCTAssertEqual(hanging.client.freshness, .unreachable)
        XCTAssertTrue(hanging.client.visibleSessions.isEmpty)
        // Another poll of it sends no second request, while the others keep polling.
        hanging.client.fetchNow()
        let lastHost = hosts[4]
        let before = MultiPeerFixtureProtocol.requestCount(host: lastHost)
        machines[4].client.fetchNow()
        try await waitUntil { MultiPeerFixtureProtocol.requestCount(host: lastHost) == before + 1 }
        XCTAssertEqual(MultiPeerFixtureProtocol.requestCount(host: hangingHost), 1, "one request in flight per machine")

        // Every answering machine under its own name, with its own rows.
        let tool = try XCTUnwrap(SessionProvider(rawValue: "claude"))
        let rows = peers.liveSessions(provider: tool)
        XCTAssertEqual(rows.count, 5, "the first machine's row and one from each answering added machine")
        let groups = PeerConnectionList.groups(rows)
        XCTAssertEqual(groups.map(\.id), [PeerConnectionList.primaryID] + answering.map(\.id))
        XCTAssertEqual(groups.map { peers.displayLabel(connectionID: $0.id) },
                       ["Fixture laptop", "fixture-collector-0", "fixture-collector-1", "fixture-collector-3", "fixture-collector-4"])
        // Expected IDs come from the encoded wire fixtures (see servedSessionIDs).
        let expectedIDs = try ([laptopAddress] + hosts.filter { $0 != hangingHost })
            .map { try servedSessionIDs(MultiPeerFixtureProtocol.documents[$0]) }
        XCTAssertEqual(expectedIDs.map(\.count), [1, 1, 1, 1, 1])
        XCTAssertEqual(Set(expectedIDs.flatMap { $0 }).count, 5, "each machine serves a distinct row")
        XCTAssertEqual(groups.map { $0.sessions.map(\.id) }, expectedIDs)
        answering[1].client.setLocalName("Fixture rack")
        XCTAssertEqual(peers.displayLabel(connectionID: answering[1].id), "Fixture rack", "a name given here wins, for that machine only")
        XCTAssertEqual(peers.displayLabel(connectionID: answering[2].id), "fixture-collector-3")

        // The Overview keeps every machine apart.
        let activity = DashboardOverviewActivity(local: [], visiblePeerSessions: primary.visibleSessions,
            peerIdentity: primary.activeAddress, peerLabel: primary.displayLabel,
            additionalPeers: peers.additional.map {
                DashboardOverviewActivity.PeerMachine(identity: $0.id + "@" + $0.client.activeAddress,
                                                      label: $0.client.displayLabel, sessions: $0.client.visibleSessions)
            })
        XCTAssertEqual(Set(activity.entries.map(\.id.machine)).count, 5, "five machines with rows, never merged")

        // The web dashboard lists this Mac and the five answering machines.
        let local = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "machineName": "This Mac",
            "generatedAt": ISO8601DateFormatter().string(from: Date()), "sessions": []] as [String: Any])
        let first = primary.dashboardSnapshot
        let extras = peers.additional.map { connection -> DashboardLocalHTTP.AdditionalPeerSnapshot in
            let snapshot = connection.client.dashboardSnapshot
            return .init(id: connection.id, enabled: snapshot.enabled, status: snapshot.status,
                         state: snapshot.rawState, viewerLabel: connection.client.localName)
        }
        XCTAssertEqual(extras.map(\.status), ["live", "live", "unreachable", "live", "live"])
        let response = DashboardLocalHTTP.respond(
            to: Data("GET /api/dashboard-state HTTP/1.1\r\nHost: 127.0.0.1:18077".utf8), peerIsLoopback: true,
            listenerAddress: "127.0.0.1", peerAddress: "127.0.0.1", port: 18077, page: { _ in nil }, blobAsset: { _ in nil },
            legacyState: { nil }, stateSnapshot: { .data(local) }, peerSnapshot: { (first.enabled, first.status, first.rawState) },
            peerViewerLabel: { primary.localName }, additionalPeers: { extras })
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        let listed = try XCTUnwrap(payload["machines"] as? [[String: Any]])
        XCTAssertEqual(listed.map { $0["name"] as? String },
                       ["This Mac", "Fixture laptop", "fixture-collector-0", "Fixture rack", "fixture-collector-3", "fixture-collector-4"],
                       "the first machine shows the name given to it here, like every other machine")
        // With no name given here, the same first machine shows the neutral label, never its own report.
        let unnamedResponse = DashboardLocalHTTP.respond(
            to: Data("GET /api/dashboard-state HTTP/1.1\r\nHost: 127.0.0.1:18077".utf8), peerIsLoopback: true,
            listenerAddress: "127.0.0.1", peerAddress: "127.0.0.1", port: 18077, page: { _ in nil }, blobAsset: { _ in nil },
            legacyState: { nil }, stateSnapshot: { .data(local) }, peerSnapshot: { (first.enabled, first.status, first.rawState) },
            peerViewerLabel: { nil }, additionalPeers: { extras })
        let unnamedPayload = try XCTUnwrap(try JSONSerialization.jsonObject(with: unnamedResponse.body) as? [String: Any])
        let unnamedListed = try XCTUnwrap(unnamedPayload["machines"] as? [[String: Any]])
        XCTAssertEqual(unnamedListed.dropFirst().first?["name"] as? String, "Other machine")

        // Each machine is read with its own bounds and the window's cadence.
        peers.setDashboardOpen(true)
        XCTAssertTrue(peers.additional.allSatisfy { $0.client.pollInterval == PeerConnectionList.perMachine.openPollInterval })
        peers.setDashboardOpen(false)
        XCTAssertTrue(peers.additional.allSatisfy { $0.client.pollInterval == PeerConnectionList.perMachine.idlePollInterval })
        let bounded = PeerStateClient(defaults: defaults, automaticallyPoll: false, connectionID: hanging.id).sessionConfiguration
        XCTAssertEqual(bounded.timeoutIntervalForRequest, PeerConnectionList.perMachine.requestTimeout)
        XCTAssertEqual(bounded.timeoutIntervalForResource, PeerConnectionList.perMachine.requestResourceTimeout,
                       "a real machine's session gives a hanging request up after its own resource timeout")

        // A relaunch restores all five, in order, with their addresses.
        let relaunched = PeerConnections(primary: primary, defaults: defaults, configuration: configuration(),
                                         automaticallyPoll: false, credentialStore: { _ in CachedSecretStore(backend: MultiPeerMemorySecret()) })
        XCTAssertEqual(relaunched.additional.map(\.id), machines.map(\.id))
        XCTAssertEqual(relaunched.additional.map(\.client.address), hosts)

        // Removing the hanging machine cancels its request; the others stay live.
        XCTAssertTrue(peers.removeMachine(id: hanging.id))
        try await waitUntil {
            MultiPeerFixtureProtocol.lock.lock(); defer { MultiPeerFixtureProtocol.lock.unlock() }
            return MultiPeerFixtureProtocol.cancelledHanging == 1
        }
        XCTAssertEqual(peers.additional.map(\.id), answering.map(\.id))
        XCTAssertTrue(answering.allSatisfy { $0.client.freshness == .live })
    }

    // MARK: - A machine added while the dashboard window is open or closed

    @MainActor
    func testMachineAddedWhileTheDashboardIsOpenStartsAtTheOpenCadence() {
        let (defaults, primary, peers) = makePeers("multi-peer-cadence-open")
        peers.setDashboardOpen(true)
        let whileOpen = peers.addMachine()
        XCTAssertEqual(primary.dashboardIsOpen, true)
        XCTAssertEqual(whileOpen?.client.dashboardIsOpen, true, "polls at the open rate from its first poll, not after a reopen")

        peers.setDashboardOpen(false)
        XCTAssertEqual(whileOpen?.client.dashboardIsOpen, false)
        let whileClosed = peers.addMachine()
        XCTAssertEqual(whileClosed?.client.dashboardIsOpen, false, "a machine added while the window is closed stays idle")

        peers.setDashboardOpen(true)
        XCTAssertEqual(whileOpen?.client.dashboardIsOpen, true)
        XCTAssertEqual(whileClosed?.client.dashboardIsOpen, true, "opening the window still reaches every machine")

        // A relaunch restores saved machines at the cadence the window has by then.
        primary.dashboardIsOpen = true
        let relaunched = PeerConnections(primary: primary, defaults: defaults, configuration: configuration(),
                                         automaticallyPoll: false, credentialStore: { _ in CachedSecretStore(backend: MultiPeerMemorySecret()) })
        XCTAssertEqual(relaunched.additional.map { $0.client.dashboardIsOpen }, [true, true])
    }

    // MARK: - Removing a machine whose saved key cannot be deleted

    @MainActor
    func testFailedKeyDeletionKeepsTheMachineAndItsRetryHandle() throws {
        var backends: [String: MultiPeerFlakySecret] = [:]
        let defaults = isolatedDefaults("multi-peer-failed-delete")
        defaults.set(true, forKey: "peerStateEnabled")
        defaults.set(laptopAddress, forKey: "peerStateAddress")
        let primary = PeerStateClient(defaults: defaults, configuration: configuration(), automaticallyPoll: false)
        let peers = PeerConnections(primary: primary, defaults: defaults, configuration: configuration(), automaticallyPoll: false,
                                    credentialStore: { id in
                                        let backend = backends[id] ?? MultiPeerFlakySecret()
                                        backends[id] = backend
                                        return CachedSecretStore(backend: backend)
                                    })
        var removedIDs: [String] = []
        peers.wire(connect: { _ in }, remove: { removedIDs.append($0) })
        let added = try XCTUnwrap(peers.addMachine())
        let backend = try XCTUnwrap(backends[added.id])
        XCTAssertTrue(added.saveToken("fixture-linux-peer-key-0123456789"))
        XCTAssertTrue(backend.isHeld)

        // The Keychain refuses: nothing is forgotten, the failure is shown.
        backend.failDelete = true
        XCTAssertFalse(peers.removeMachine(id: added.id))
        XCTAssertTrue(backend.isHeld, "the saved key is still there")
        XCTAssertEqual(peers.additional.map(\.id), [added.id], "so the machine is still listed, with its account")
        XCTAssertEqual(PeerConnectionList.additionalIDs(defaults), [added.id], "and its stored id is kept")
        XCTAssertNotNil(added.removalError, "the failure is surfaced")
        XCTAssertTrue(removedIDs.isEmpty, "no part of the app was told it is gone")
        XCTAssertEqual(backend.deleteCalls, 1)

        // Retrying while it still fails changes nothing and tries again.
        XCTAssertFalse(peers.removeMachine(id: added.id))
        XCTAssertEqual(backend.deleteCalls, 2)
        XCTAssertEqual(PeerConnectionList.additionalIDs(defaults), [added.id])

        // The Keychain recovers: the same retry now removes the key and the machine.
        backend.failDelete = false
        XCTAssertTrue(peers.removeMachine(id: added.id))
        XCTAssertFalse(backend.isHeld, "the saved key is deleted")
        XCTAssertTrue(peers.additional.isEmpty)
        XCTAssertTrue(PeerConnectionList.additionalIDs(defaults).isEmpty)
        XCTAssertEqual(removedIDs, [added.id])
        XCTAssertNil(defaults.object(forKey: PeerConnectionList.keys(for: added.id).address), "its settings are forgotten only now")
    }

    @MainActor
    func testRemovingAMachineWithoutASavedKeyNeedsNoDeletion() throws {
        var backends: [String: MultiPeerFlakySecret] = [:]
        let defaults = isolatedDefaults("multi-peer-no-key-remove")
        let primary = PeerStateClient(defaults: defaults, configuration: configuration(), automaticallyPoll: false)
        let peers = PeerConnections(primary: primary, defaults: defaults, configuration: configuration(), automaticallyPoll: false,
                                    credentialStore: { id in
                                        let backend = backends[id] ?? MultiPeerFlakySecret()
                                        backends[id] = backend
                                        return CachedSecretStore(backend: backend)
                                    })
        let added = try XCTUnwrap(peers.addMachine())
        backends[added.id]?.failDelete = true
        XCTAssertTrue(peers.removeMachine(id: added.id), "no key, nothing to fail")
        XCTAssertEqual(backends[added.id]?.deleteCalls, 0)
        XCTAssertTrue(PeerConnectionList.additionalIDs(defaults).isEmpty)
    }
}
