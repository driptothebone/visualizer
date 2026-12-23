import Foundation
import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// #222: fake machines serving their usage document by address. One machine
/// can answer at two addresses (LAN and Tailscale) with the same document;
/// a host in `down` refuses connections; a host without a document answers 404.
/// `states` serves `/api/state` (a live row). PR #226 round 1: the FIRST
/// request to a `host + path` in `holdFirst` is held, unanswered, until
/// `release()`; later ones answer at once.
final class PeerAddressSaveFixtureProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    static var usage: [String: Data] = [:]
    static var states: [String: Data] = [:]
    /// The entity tag a host's usage document has; asked with it, 304.
    static var tags: [String: String] = [:]
    static var down: Set<String> = []
    static var requests: [String] = []
    static var holdFirst: Set<String> = []
    static var held: [PeerAddressSaveFixtureProtocol] = []

    static func reset() {
        release()
        lock.lock()
        usage = [:]
        states = [:]
        tags = [:]
        down = []
        requests = []
        holdFirst = []
        lock.unlock()
    }

    static func update(_ change: () -> Void) {
        lock.lock()
        change()
        lock.unlock()
    }

    /// Usage-document requests only: a saved address also starts the
    /// client's own `/api/state` poll, which may land in a later test.
    static var requested: [String] {
        lock.lock(); defer { lock.unlock() }
        return requests.filter { $0.hasSuffix(PeerUsageExchange.route) }
    }

    static var heldCount: Int {
        lock.lock(); defer { lock.unlock() }
        return held.count
    }

    /// Answers every held request now, as it would have been answered.
    static func release() {
        lock.lock()
        let waiting = held
        held = []
        lock.unlock()
        for request in waiting {
            DispatchQueue.global().async { request.respond() }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let key = (url.host ?? "") + url.path
        Self.lock.lock()
        Self.requests.append(key)
        let hold = Self.holdFirst.remove(key) != nil
        if hold { Self.held.append(self) }
        Self.lock.unlock()
        if !hold { respond() }
    }

    private func respond() {
        let url = request.url!
        let host = url.host ?? ""
        Self.lock.lock()
        let body = url.path == PeerUsageExchange.route ? Self.usage[host]
            : url.path == "/api/state" ? Self.states[host] : nil
        let isDown = Self.down.contains(host)
        let tag = url.path == PeerUsageExchange.route ? Self.tags[host] : nil
        Self.lock.unlock()
        if isDown {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let unchanged = tag != nil && request.value(forHTTPHeaderField: "If-None-Match") == tag
        let response = HTTPURLResponse(url: url, statusCode: body == nil ? 404 : unchanged ? 304 : 200, httpVersion: "HTTP/1.1",
                                       headerFields: tag.map { ["ETag": $0] })!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let body, !unchanged { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Settings' **Save** (every row, the first machine's fields) and the CLI go
/// through `PeerConnections.saveAddresses`: a machine already in the list is
/// refused there and nothing is saved.
final class PeerAddressSaveTests: XCTestCase {
    private let studioTailscale = "100.64.0.41"
    private let studioLAN = "192.168.1.41"

    override func setUp() {
        super.setUp()
        PeerAddressSaveFixtureProtocol.reset()
    }

    private func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PeerAddressSaveFixtureProtocol.self]
        return configuration
    }

    /// A usage document of one installation, exactly as the wire carries it.
    private func usageDocument(installation: String) throws -> Data {
        try PeerUsageExchange.encode(PeerUsageExchange.Document(
            installationID: installation, machineID: installation + "-machine", machineName: nil,
            ledgerSchema: 4, facts: []))
    }

    /// The first machine is "Studio" at its Tailscale address, wired with a
    /// usage sync like the app (nothing polls on its own).
    @MainActor
    private func makePeers(_ label: String) -> (UserDefaults, PeerConnections, AdditionalPeerConnection) {
        let defaults = isolatedDefaults(label)
        defaults.set(true, forKey: "peerStateEnabled")
        defaults.set(studioTailscale, forKey: "peerStateAddress")
        defaults.set("Studio", forKey: PeerMachineName.defaultsKey)
        let primary = PeerStateClient(defaults: defaults, configuration: configuration(), automaticallyPoll: false)
        let peers = PeerConnections(primary: primary, defaults: defaults, configuration: configuration(),
                                    automaticallyPoll: false, credentialStore: { _ in CachedSecretStore(backend: MultiPeerMemorySecret()) })
        let importer: (Data) async -> PeerUsageExchange.ImportReceipt = { _ in .refused("fixture_no_import") }
        primary.usageSync = PeerUsageSync(peer: primary, configuration: configuration(), automaticallyPoll: false,
                                          importer: importer)
        let added = peers.addMachine()!
        added.client.usageSync = PeerUsageSync(peer: added.client, configuration: configuration(), automaticallyPoll: false,
                                               importer: importer)
        return (defaults, peers, added)
    }

    @MainActor
    func testTheSameAddressIsRefusedWithNothingSavedAndNoNetwork() async throws {
        let (defaults, peers, added) = makePeers("address-save-same-address")
        let result = await peers.saveAddresses(connectionID: added.id, lan: nil, tailscale: studioTailscale + ":8078")
        XCTAssertEqual(result, .refused("Studio is already in the list"))
        XCTAssertEqual(added.client.address, "", "nothing saved")
        XCTAssertNil(defaults.object(forKey: PeerConnectionList.keys(for: added.id).address), "nothing written")
        XCTAssertEqual(peers.addressChecks[added.id], .refused("Studio is already in the list"), "the row says why")
        XCTAssertEqual(PeerAddressSaveFixtureProtocol.requested, [], "the address rule needs no network")

        // The first machine's own fields go through the same rule.
        let other = await peers.saveAddresses(connectionID: added.id, lan: nil, tailscale: "100.64.0.60")
        XCTAssertEqual(other, .saved)
        let first = await peers.saveAddresses(connectionID: PeerConnectionList.primaryID, lan: nil, tailscale: "100.64.0.60")
        XCTAssertEqual(first, .refused("Other machine is already in the list"), "the added row has no name yet")
        XCTAssertEqual(peers.primary.address, studioTailscale)
        XCTAssertNil(peers.addressChecks[added.id], "a save that goes through clears the row's note")
    }

    @MainActor
    func testTheSameMachineUnderItsOtherAddressIsRefusedAtSave() async throws {
        let (defaults, peers, added) = makePeers("address-save-same-machine")
        let studio = try usageDocument(installation: "fixture-studio")
        PeerAddressSaveFixtureProtocol.usage = [studioTailscale: studio, studioLAN: studio]
        let result = await peers.saveAddresses(connectionID: added.id, lan: studioLAN, tailscale: nil)
        XCTAssertEqual(result, .refused("Studio is already in the list"))
        XCTAssertEqual(added.client.lanAddress, "", "nothing saved")
        XCTAssertNil(defaults.object(forKey: PeerConnectionList.keys(for: added.id).lanAddress), "nothing written")
        XCTAssertEqual(Set(PeerAddressSaveFixtureProtocol.requested),
                       [studioLAN + PeerUsageExchange.route, studioTailscale + PeerUsageExchange.route],
                       "the new address was asked, then the listed machine whose identity was not known yet")
        XCTAssertEqual(peers.primary.usageSync?.knownInstallation,
                       PeerUsageExchange.installationIdentity(studio), "kept for the next save")

        PeerAddressSaveFixtureProtocol.reset()
        PeerAddressSaveFixtureProtocol.usage = [studioLAN: studio]
        let again = await peers.saveAddresses(connectionID: added.id, lan: studioLAN, tailscale: nil)
        XCTAssertEqual(again, .refused("Studio is already in the list"))
        XCTAssertEqual(PeerAddressSaveFixtureProtocol.requested, [studioLAN + PeerUsageExchange.route],
                       "a known identity is not asked again")
    }

    @MainActor
    func testAnotherMachineOrAnUnreachableAddressIsSaved() async throws {
        let (defaults, peers, added) = makePeers("address-save-other-machine")
        PeerAddressSaveFixtureProtocol.usage = [studioTailscale: try usageDocument(installation: "fixture-studio"),
                                                "192.168.1.50": try usageDocument(installation: "fixture-box")]
        PeerAddressSaveFixtureProtocol.down = ["192.168.1.51"]
        let saved = await peers.saveAddresses(connectionID: added.id, lan: "192.168.1.50", tailscale: nil)
        XCTAssertEqual(saved, .saved)
        XCTAssertEqual(added.client.lanAddress, "192.168.1.50")
        XCTAssertEqual(defaults.string(forKey: PeerConnectionList.keys(for: added.id).lanAddress), "192.168.1.50")
        XCTAssertEqual(added.client.usageSync?.knownInstallation,
                       PeerUsageExchange.pseudonym("installation", "fixture-box"))

        let unreachable = await peers.saveAddresses(connectionID: added.id, lan: "192.168.1.51", tailscale: nil)
        XCTAssertEqual(unreachable, .saved, "we can't know it is the same machine: the save is kept")
        XCTAssertEqual(added.client.lanAddress, "192.168.1.51")
        XCTAssertNil(added.client.usageSync?.knownInstallation, "a changed address forgets the old identity")

        let noUsage = await peers.saveAddresses(connectionID: added.id, lan: "192.168.1.52", tailscale: nil)
        XCTAssertEqual(noUsage, .saved, "a machine that serves no usage document gives no identity")
        XCTAssertNil(peers.addressChecks[added.id])
    }

    @MainActor
    func testAnUnchangedSaveChangesNothingAndClearingIsNeverRefused() async throws {
        let (_, peers, added) = makePeers("address-save-unchanged")
        let unchanged = await peers.saveAddresses(connectionID: PeerConnectionList.primaryID, lan: "", tailscale: studioTailscale)
        XCTAssertEqual(unchanged, .unchanged)
        let cleared = await peers.saveAddresses(connectionID: PeerConnectionList.primaryID, lan: nil, tailscale: "")
        XCTAssertEqual(cleared, .saved)
        XCTAssertEqual(peers.primary.address, "")
        XCTAssertEqual(PeerAddressSaveFixtureProtocol.requested, [])
        let gone = await peers.saveAddresses(connectionID: "m000000000000", lan: "192.168.1.50", tailscale: nil)
        XCTAssertEqual(gone, .removed)
        XCTAssertEqual(added.client.lanAddress, "")
    }

    // MARK: PR #226 round 1: identities tied to the addresses that gave them

    override func tearDown() {
        PeerAddressSaveFixtureProtocol.release()
        super.tearDown()
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("timed out", file: file, line: line)
    }

    /// Studio's row is live at its Tailscale address (its `/api/state`
    /// answers), so its usage sync may poll.
    @MainActor
    private func makeStudioLive(_ peers: PeerConnections) async throws {
        let now = ISO8601DateFormatter().string(from: Date())
        let export: [String: Any] = ["schemaVersion": 1, "machineName": "fixture-machine", "generatedAt": now, "updatedAt": now,
                                     "sessions": [[String: Any]]()]
        let state = try NetworkStateProjection.encode(try JSONSerialization.data(withJSONObject: export))
        PeerAddressSaveFixtureProtocol.update { PeerAddressSaveFixtureProtocol.states[studioTailscale] = state }
        peers.primary.fetchNow()
        try await waitUntil { peers.primary.freshness == .live }
    }

    /// The reviewer's repro 1: the listed row's first usage poll is still
    /// running when Save reaches the same machine through its other address.
    /// The Save asks that row itself; the save is refused and nothing saved.
    @MainActor
    func testAListedRowsPollInFlightDoesNotLetTheSameMachineThrough() async throws {
        let (defaults, peers, added) = makePeers("address-save-poll-in-flight")
        let studio = try usageDocument(installation: "fixture-studio")
        let tailscaleUsage = studioTailscale + PeerUsageExchange.route
        PeerAddressSaveFixtureProtocol.update {
            PeerAddressSaveFixtureProtocol.usage = [studioTailscale: studio, studioLAN: studio]
            PeerAddressSaveFixtureProtocol.holdFirst = [tailscaleUsage]
        }
        try await makeStudioLive(peers)
        let sync = try XCTUnwrap(peers.primary.usageSync)
        sync.tick(now: Date().addingTimeInterval(1000))
        try await waitUntil { PeerAddressSaveFixtureProtocol.heldCount == 1 }
        XCTAssertNil(sync.knownInstallation, "Studio's first poll has not answered yet")

        let result = await peers.saveAddresses(connectionID: added.id, lan: studioLAN, tailscale: nil)
        XCTAssertEqual(result, .refused("Studio is already in the list"))
        XCTAssertEqual(added.client.lanAddress, "", "nothing saved")
        XCTAssertNil(defaults.object(forKey: PeerConnectionList.keys(for: added.id).lanAddress), "nothing written")
        XCTAssertEqual(PeerAddressSaveFixtureProtocol.requested.filter { $0 == tailscaleUsage }.count, 2,
                       "the Save asked Studio itself, beside the poll that is still running")
        XCTAssertEqual(PeerAddressSaveFixtureProtocol.heldCount, 1, "the poll was not waited for")

        PeerAddressSaveFixtureProtocol.release()
        try await waitUntil { sync.status != .syncing }
        XCTAssertEqual(added.client.lanAddress, "", "nothing runs after Save")
        XCTAssertEqual(sync.knownInstallation, PeerUsageExchange.installationIdentity(studio))
    }

    /// The reviewer's repro 2: while the Save's request to Studio's row is
    /// pending, that row's address is cleared through `saveAddresses`. The
    /// old answer is thrown away (it came from an address the row no longer
    /// has) and the new row is saved.
    @MainActor
    func testAnAnswerFromAddressesARowNoLongerHasIsThrownAway() async throws {
        let (defaults, peers, added) = makePeers("address-save-row-cleared")
        let studio = try usageDocument(installation: "fixture-studio")
        PeerAddressSaveFixtureProtocol.update {
            PeerAddressSaveFixtureProtocol.usage = [studioTailscale: studio, studioLAN: studio]
            PeerAddressSaveFixtureProtocol.holdFirst = [studioTailscale + PeerUsageExchange.route]
        }
        let save = Task { @MainActor in await peers.saveAddresses(connectionID: added.id, lan: studioLAN, tailscale: nil) }
        try await waitUntil { PeerAddressSaveFixtureProtocol.heldCount == 1 }
        XCTAssertEqual(peers.addressChecks[added.id], .checking, "the Save waits for Studio's answer")

        let cleared = await peers.saveAddresses(connectionID: PeerConnectionList.primaryID, lan: nil, tailscale: "")
        XCTAssertEqual(cleared, .saved, "clearing is never refused and needs no network")
        XCTAssertEqual(peers.primary.address, "")
        PeerAddressSaveFixtureProtocol.release()

        let result = await save.value
        XCTAssertEqual(result, .saved, "no row has Studio's addresses any more")
        XCTAssertEqual(added.client.lanAddress, studioLAN)
        XCTAssertEqual(defaults.string(forKey: PeerConnectionList.keys(for: added.id).lanAddress), studioLAN)
        XCTAssertNil(peers.addressChecks[added.id])
        XCTAssertNil(peers.primary.usageSync?.knownInstallation, "the cleared row keeps no identity")
        XCTAssertEqual(added.client.usageSync?.knownInstallation, PeerUsageExchange.installationIdentity(studio))
    }

    /// Control: an identity remembered from a poll at an address the row
    /// still has refuses with no new request to that row. Changing the row's
    /// addresses drops it.
    @MainActor
    func testAnIdentityFromAStillCurrentAddressRefusesWithNoNewRequest() async throws {
        let (_, peers, added) = makePeers("address-save-remembered")
        let studio = try usageDocument(installation: "fixture-studio")
        PeerAddressSaveFixtureProtocol.update {
            PeerAddressSaveFixtureProtocol.usage = [studioTailscale: studio, studioLAN: studio]
        }
        try await makeStudioLive(peers)
        let sync = try XCTUnwrap(peers.primary.usageSync)
        sync.tick(now: Date().addingTimeInterval(1000))
        try await waitUntil { sync.knownInstallation != nil }

        PeerAddressSaveFixtureProtocol.update { PeerAddressSaveFixtureProtocol.requests = [] }
        let result = await peers.saveAddresses(connectionID: added.id, lan: studioLAN, tailscale: nil)
        XCTAssertEqual(result, .refused("Studio is already in the list"))
        XCTAssertEqual(PeerAddressSaveFixtureProtocol.requested, [studioLAN + PeerUsageExchange.route],
                       "only the new address was asked")

        let moved = await peers.saveAddresses(connectionID: PeerConnectionList.primaryID, lan: "192.168.1.70", tailscale: nil)
        XCTAssertEqual(moved, .saved)
        XCTAssertNil(sync.knownInstallation, "a row whose addresses changed keeps no identity")
    }

    // MARK: PR #226 round 2: only rows still switched on count by identity

    /// The reviewer's pass-2 repro: the Save's request to Studio's Tailscale
    /// address is held while Studio's View switch is turned off. At the
    /// verdict Studio is off, so its answer is not used and the save is kept.
    @MainActor
    func testARowSwitchedOffDuringTheSaveIsNotMatchedByIdentity() async throws {
        let (defaults, peers, added) = makePeers("address-save-switched-off-during")
        let studio = try usageDocument(installation: "fixture-studio")
        let tailscaleUsage = studioTailscale + PeerUsageExchange.route
        PeerAddressSaveFixtureProtocol.update {
            PeerAddressSaveFixtureProtocol.usage = [studioTailscale: studio, studioLAN: studio]
            PeerAddressSaveFixtureProtocol.holdFirst = [tailscaleUsage]
        }
        let save = Task { @MainActor in await peers.saveAddresses(connectionID: added.id, lan: studioLAN, tailscale: nil) }
        try await waitUntil { PeerAddressSaveFixtureProtocol.heldCount == 1 }
        XCTAssertEqual(peers.addressChecks[added.id], .checking, "the Save waits for Studio's answer")

        peers.primary.toggle()
        XCTAssertFalse(peers.primary.enabled)
        XCTAssertEqual(peers.primary.address, studioTailscale, "switching off keeps the addresses")
        PeerAddressSaveFixtureProtocol.release()

        let result = await save.value
        XCTAssertEqual(result, .saved, "Studio is switched off: only the same-address rule counts it")
        XCTAssertEqual(added.client.lanAddress, studioLAN)
        XCTAssertEqual(defaults.string(forKey: PeerConnectionList.keys(for: added.id).lanAddress), studioLAN)
        XCTAssertNil(peers.addressChecks[added.id])
        XCTAssertEqual(PeerAddressSaveFixtureProtocol.requested.filter { $0 == tailscaleUsage }.count, 1,
                       "no second network round")
    }

    /// A row switched off before the Save, with an identity remembered for
    /// its current addresses: not dialled and not matched; the save is kept.
    @MainActor
    func testARowSwitchedOffBeforeTheSaveIsNeitherAskedNorMatched() async throws {
        let (_, peers, added) = makePeers("address-save-switched-off-before")
        let studio = try usageDocument(installation: "fixture-studio")
        PeerAddressSaveFixtureProtocol.update {
            PeerAddressSaveFixtureProtocol.usage = [studioTailscale: studio, studioLAN: studio]
        }
        try await makeStudioLive(peers)
        let sync = try XCTUnwrap(peers.primary.usageSync)
        sync.tick(now: Date().addingTimeInterval(1000))
        try await waitUntil { sync.knownInstallation != nil }
        peers.primary.toggle()
        XCTAssertFalse(peers.primary.enabled)
        XCTAssertNotNil(sync.knownInstallation, "remembered for its current addresses")

        PeerAddressSaveFixtureProtocol.update { PeerAddressSaveFixtureProtocol.requests = [] }
        let result = await peers.saveAddresses(connectionID: added.id, lan: studioLAN, tailscale: nil)
        XCTAssertEqual(result, .saved, "a switched-off row is not matched by identity")
        XCTAssertEqual(added.client.lanAddress, studioLAN)
        XCTAssertEqual(PeerAddressSaveFixtureProtocol.requested, [studioLAN + PeerUsageExchange.route],
                       "only the new address was asked: the off row is not dialled")
    }

    /// Control: a switched-off row that already has the exact address still
    /// refuses, with no network.
    @MainActor
    func testASwitchedOffRowWithTheSameAddressStillRefuses() async throws {
        let (defaults, peers, added) = makePeers("address-save-switched-off-same-address")
        peers.primary.toggle()
        XCTAssertFalse(peers.primary.enabled)
        PeerAddressSaveFixtureProtocol.update { PeerAddressSaveFixtureProtocol.requests = [] }
        let result = await peers.saveAddresses(connectionID: added.id, lan: nil, tailscale: studioTailscale)
        XCTAssertEqual(result, .refused("Studio is already in the list"))
        XCTAssertEqual(added.client.address, "", "nothing saved")
        XCTAssertNil(defaults.object(forKey: PeerConnectionList.keys(for: added.id).address), "nothing written")
        XCTAssertEqual(PeerAddressSaveFixtureProtocol.requested, [], "the address rule needs no network")
    }
}

// MARK: - What the last usage sync brought (#205)

/// The machine page's usage rows: kept through a 304 and a failed sync,
/// dropped when the machine's addresses, key or switch change. Same fake
/// machines; the importer's receipts are fixtures (Core tests cover them).
final class PeerUsageSyncStatusTests: XCTestCase {
    private let lan = "192.168.1.61"
    private let tailscale = "100.64.0.61"

    override func setUp() {
        super.setUp()
        PeerAddressSaveFixtureProtocol.reset()
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<50 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTFail("timed out", file: file, line: line)
    }

    @MainActor
    private final class Importer {
        var receipt = PeerUsageExchange.ImportReceipt(result: .imported(factCount: 3, label: "Other Mac"),
                                                      projectNames: .partlyReceived, profileNames: .noneReceived, skippedFacts: 2)
        var calls = 0
        var beforeAnswer: () -> Void = {}
        func answer() -> PeerUsageExchange.ImportReceipt { calls += 1; beforeAnswer(); return receipt }
    }

    @MainActor
    private func makeLive(_ label: String) async throws -> (PeerStateClient, PeerUsageSync, Importer) {
        let defaults = isolatedDefaults(label)
        defaults.set(true, forKey: "peerStateEnabled")
        defaults.set(lan, forKey: "peerLANAddress")
        defaults.set(tailscale, forKey: "peerStateAddress")
        let now = ISO8601DateFormatter().string(from: Date())
        let state = try NetworkStateProjection.encode(try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "generatedAt": now, "updatedAt": now, "sessions": [[String: Any]]()] as [String: Any]))
        PeerAddressSaveFixtureProtocol.update {
            for host in [lan, tailscale] {
                PeerAddressSaveFixtureProtocol.states[host] = state
                PeerAddressSaveFixtureProtocol.usage[host] = Data("fixture usage".utf8)
                PeerAddressSaveFixtureProtocol.tags[host] = "\"fixture-tag\""
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PeerAddressSaveFixtureProtocol.self]
        let client = PeerStateClient(defaults: defaults, configuration: configuration, automaticallyPoll: false)
        let importer = Importer()
        let sync = PeerUsageSync(peer: client, configuration: configuration, automaticallyPoll: false) { _ in await importer.answer() }
        client.usageSync = sync
        client.fetchNow()
        try await waitUntil { client.freshness == .live }
        return (client, sync, importer)
    }

    /// Ticks far enough apart that each one is due.
    private func due(_ round: Int) -> Date { Date().addingTimeInterval(Double(round) * 2_000) }

    @MainActor
    private func isSynced(_ sync: PeerUsageSync) -> Bool { if case .synced = sync.status { return true } else { return false } }

    @MainActor
    func testA304KeepsWhatTheLastDocumentHeldAndAFailureRecovers() async throws {
        let (client, sync, importer) = try await makeLive("usage-sync-304")
        defer { client.stop() }  // The sync holds only a weak reference.
        XCTAssertNil(sync.lastSync)
        sync.tick(now: due(1))
        try await waitUntil { sync.lastSync != nil }
        let first = try XCTUnwrap(sync.lastSync)
        XCTAssertEqual([first.projectNames, first.profileNames], [.partlyReceived, .noneReceived])
        XCTAssertEqual(first.skippedFacts, 2)

        sync.tick(now: due(2))
        try await waitUntil { (sync.lastSync?.at ?? .distantPast) > first.at }
        XCTAssertEqual(importer.calls, 1, "a 304 imports nothing")
        var expected = first
        expected.at = try XCTUnwrap(sync.lastSync).at
        XCTAssertEqual(sync.lastSync, expected, "only the time moves")

        // The usage request fails; the last good facts stay beside the note.
        PeerAddressSaveFixtureProtocol.update { PeerAddressSaveFixtureProtocol.down = [lan] }
        sync.tick(now: due(3))
        try await waitUntil { sync.problemText != nil }
        XCTAssertEqual(sync.lastSync, expected)
        PeerAddressSaveFixtureProtocol.update { PeerAddressSaveFixtureProtocol.down = [] }
        sync.tick(now: due(4))
        try await waitUntil { self.isSynced(sync) }
        XCTAssertNil(sync.problemText, "the next 304 clears the failure")
        XCTAssertEqual(importer.calls, 1)
        XCTAssertEqual(sync.lastSync?.projectNames, .partlyReceived)
    }

    /// #18: LAN drops while usage is fetched. Once Tailscale answers, the
    /// machine works, so its page has no orange note until the next sync.
    @MainActor
    func testAFailureOnAPathNoLongerUsedIsNotAProblem() async throws {
        let (client, sync, _) = try await makeLive("usage-sync-path")
        PeerAddressSaveFixtureProtocol.update { PeerAddressSaveFixtureProtocol.down = [lan] }
        sync.tick(now: due(1))
        try await waitUntil { sync.problemText != nil }
        client.fetchNow()
        try await waitUntil { client.activeNetwork == .tailscale }
        XCTAssertNil(sync.problemText)
        XCTAssertNil(sync.statusText)
        sync.tick(now: due(1).addingTimeInterval(30))  // next tick, not fifteen minutes later
        try await waitUntil { sync.lastSync != nil }
        XCTAssertTrue(isSynced(sync))
    }

    @MainActor
    func testAnotherAddressKeyOrSwitchDropsTheOldFactsAndAsksForAWholeDocument() async throws {
        let changes: [(String, (PeerStateClient) -> Void)] = [
            ("address", { $0.setLANAddress("") }),
            ("key", { $0.credentialsDidChange() }),
            ("switch", { $0.toggle(); $0.toggle() }),
        ]
        for (name, change) in changes {
            let (client, sync, importer) = try await makeLive("usage-sync-reset-\(name)")
            sync.tick(now: due(1))
            try await waitUntil { sync.lastSync != nil }
            change(client)
            XCTAssertNil(sync.lastSync, "\(name): nothing stale is shown")
            XCTAssertEqual(sync.status, .waitingForPeer, name)
            try await waitUntil { client.freshness == .live }
            sync.tick(now: due(1).addingTimeInterval(30))
            try await waitUntil { sync.lastSync != nil }
            XCTAssertEqual(importer.calls, 2, "\(name): the whole document again, not a 304 about facts already dropped")
        }
    }

    @MainActor
    func testAChangeWhileTheLedgerImportsIsNotReportedAsTheNewMachines() async throws {
        let (client, sync, importer) = try await makeLive("usage-sync-superseded")
        importer.beforeAnswer = { client.setLANAddress("") }
        sync.tick(now: due(1))
        try await waitUntil { importer.calls == 1 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(sync.lastSync)
        XCTAssertEqual(sync.status, .waitingForPeer)
    }
}

// MARK: - CLI (#222)

/// `peer address` and `settings set network.other-mac.*-address` answer a
/// refused save with `machine_already_listed` (exit 2), named in docs/CLI.md.
final class PeerAddressSaveCLITests: XCTestCase {
    @MainActor
    func testARefusedSaveIsAUsageErrorNamingTheMachine() {
        guard case .failure(let failure) = AppControlHost.addressSaveReply(.refused("Studio is already in the list")) else {
            return XCTFail("a refusal fails the command")
        }
        XCTAssertEqual(failure.code, "machine_already_listed")
        XCTAssertEqual(failure.exit, .usage)
        XCTAssertEqual(failure.message, "Studio is already in the list. Nothing was saved.")
        XCTAssertEqual(try AppControlHost.addressSaveReply(.saved).get(), true)
        XCTAssertEqual(try AppControlHost.addressSaveReply(.unchanged).get(), false)
        guard case .failure(let superseded) = AppControlHost.addressSaveReply(.superseded) else { return XCTFail() }
        XCTAssertEqual(superseded.code, "machine_changed")
        XCTAssertEqual(AppControlHost.firstMachineAddress("network.other-mac.lan-address", .string("192.168.1.41"))?.lan,
                       "192.168.1.41")
        XCTAssertNil(AppControlHost.firstMachineAddress("network.other-mac.name", .string("Studio")))
    }
}
