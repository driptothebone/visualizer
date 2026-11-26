import Foundation
import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// #139: a fake machine answering per address. A host in `down` refuses the
/// connection; one in `refusing` answers 403; any other host with a document
/// serves it on every port. Every request is recorded as host and port.
final class PathFallbackFixtureProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    static var documents: [String: Data] = [:]
    static var down: Set<String> = []
    static var refusing: Set<String> = []
    static var requests: [(host: String, port: Int)] = []

    static func reset() {
        lock.lock()
        documents = [:]
        down = []
        refusing = []
        requests = []
        lock.unlock()
    }

    static func update(_ change: () -> Void) {
        lock.lock()
        change()
        lock.unlock()
    }

    static var dialled: [String] {
        lock.lock(); defer { lock.unlock() }
        return requests.map { "\($0.host):\($0.port)" }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let host = url.host ?? ""
        Self.lock.lock()
        Self.requests.append((host, url.port ?? 0))
        let body = url.path == "/api/state" ? Self.documents[host] : nil
        let isDown = Self.down.contains(host)
        let isRefusing = Self.refusing.contains(host)
        Self.lock.unlock()
        if isDown {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let status = isRefusing ? 403 : (body == nil ? 404 : 200)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if status == 200, let body { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class PeerPathFallbackTests: XCTestCase {
    private let lan = "192.168.1.20"
    private let tailscale = "100.64.0.42"

    override func setUp() {
        super.setUp()
        PathFallbackFixtureProtocol.reset()
    }

    private func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PathFallbackFixtureProtocol.self]
        return configuration
    }

    /// One machine's document, projected exactly as on the wire. Both
    /// addresses belong to the same machine, so both serve it.
    private func serveOnBothPaths() throws {
        let now = ISO8601DateFormatter().string(from: Date())
        let export: [String: Any] = ["schemaVersion": 1, "machineName": "fixture-machine", "generatedAt": now, "updatedAt": now,
            "sessions": [["id": "path-row", "provider": "claude", "status": "working", "displayName": "Fixture path row",
                          "timestamps": ["startedAt": now, "lastActiveAt": now]]]]
        let document = try NetworkStateProjection.encode(try JSONSerialization.data(withJSONObject: export), platform: "linux")
        PathFallbackFixtureProtocol.update {
            PathFallbackFixtureProtocol.documents[lan] = document
            PathFallbackFixtureProtocol.documents[tailscale] = document
        }
    }

    /// The first machine (legacy keys) or an added one (its own keys).
    @MainActor
    private func makeClient(_ label: String, connectionID: String = PeerConnectionList.primaryID) -> PeerStateClient {
        let defaults = isolatedDefaults(label)
        let keys = PeerConnectionList.keys(for: connectionID)
        defaults.set(true, forKey: keys.enabled)
        defaults.set(tailscale, forKey: keys.address)
        defaults.set(lan, forKey: keys.lanAddress)
        return PeerStateClient(defaults: defaults, configuration: configuration(), automaticallyPoll: false,
                               connectionID: connectionID)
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
    func testLANDownTailscaleUpConnectsViaTailscaleInOnePollWithNoError() async throws {
        try serveOnBothPaths()
        PathFallbackFixtureProtocol.update { PathFallbackFixtureProtocol.down = [lan] }
        for id in [PeerConnectionList.primaryID, "m0123456789ab"] {
            PathFallbackFixtureProtocol.update { PathFallbackFixtureProtocol.requests = [] }
            let client = makeClient("path-lan-down-\(id)", connectionID: id)
            XCTAssertFalse(client.hasFinishedRound, "before the first round: checking, not an error")
            client.fetchNow()
            try await waitUntil { client.hasFinishedRound }
            XCTAssertEqual(client.freshness, .live, "\(id): connected in the first poll")
            XCTAssertEqual(PathFallbackFixtureProtocol.dialled, ["\(lan):8078", "\(tailscale):8078"], "\(id): LAN, then Tailscale")
            XCTAssertEqual(client.activeNetwork, .tailscale)
            XCTAssertEqual(client.activeAddress, tailscale)
            XCTAssertNil(client.lastError, "\(id): no error while Tailscale answers")
            XCTAssertEqual(client.pathNote, "LAN: no answer, using Tailscale")
            XCTAssertEqual(client.visibleSessions.count, 1)
            XCTAssertEqual(client.dashboardSnapshot.status, "live")
            XCTAssertEqual(PeerPathRules.connectedText(via: client.activeNetwork), "Connected via Tailscale")
        }
    }

    @MainActor
    func testLANUpIsPreferred() async throws {
        try serveOnBothPaths()
        let client = makeClient("path-lan-up")
        client.fetchNow()
        try await waitUntil { client.freshness == .live }
        client.fetchNow()
        try await waitUntil { PathFallbackFixtureProtocol.dialled.count == 2 }
        XCTAssertEqual(PathFallbackFixtureProtocol.dialled, ["\(lan):8078", "\(lan):8078"], "Tailscale is never dialled")
        XCTAssertEqual(client.activeNetwork, .lan)
        XCTAssertNil(client.pathNote)
    }

    @MainActor
    func testBothDownGivesOneErrorAfterTheRound() async throws {
        PathFallbackFixtureProtocol.update { PathFallbackFixtureProtocol.down = [lan, tailscale] }
        let client = makeClient("path-both-down")
        client.fetchNow()
        try await waitUntil { client.hasFinishedRound }
        XCTAssertEqual(PathFallbackFixtureProtocol.dialled,
                       ["\(lan):8078", "\(tailscale):8078", "\(lan):8077", "\(tailscale):8077"], "every path once")
        XCTAssertEqual(client.freshness, .unreachable)
        XCTAssertEqual(client.lastError, "Could not connect to that machine.", "one error")
        XCTAssertFalse(client.authenticationRefused)
        XCTAssertEqual(client.dashboardSnapshot.status, "unreachable")
    }

    @MainActor
    func testLANRefusedTailscaleKeylessConnects() async throws {
        try serveOnBothPaths()
        PathFallbackFixtureProtocol.update { PathFallbackFixtureProtocol.refusing = [lan] }
        let client = makeClient("path-lan-refused")
        client.fetchNow()
        try await waitUntil { client.hasFinishedRound }
        XCTAssertEqual(client.freshness, .live)
        XCTAssertFalse(client.authenticationRefused, "the machine answered, so it is not a refused machine")
        XCTAssertEqual(client.pathNote, "LAN: key refused, using Tailscale")
        XCTAssertFalse(PathFallbackFixtureProtocol.dialled.contains("\(lan):8077"), "a refusal never downgrades to the dashboard")
    }

    /// The machine's rows stay published while it moves from LAN to
    /// Tailscale: no nil snapshot reaches Blob World, and the identity the
    /// Overview keys rows by does not change (#137).
    @MainActor
    func testSwitchingPathsKeepsTheMachinesRows() async throws {
        try serveOnBothPaths()
        let client = makeClient("path-switch")
        var published: [Bool] = []
        client.onSnapshot = { published.append($0 != nil) }
        client.fetchNow()
        try await waitUntil { client.freshness == .live }
        let identity = client.machineIdentity
        XCTAssertEqual(client.activeNetwork, .lan)

        PathFallbackFixtureProtocol.update { PathFallbackFixtureProtocol.down = [lan] }
        client.fetchNow()
        try await waitUntil { client.activeNetwork == .tailscale }
        XCTAssertEqual(client.freshness, .live)
        XCTAssertEqual(client.visibleSessions.count, 1)
        XCTAssertEqual(client.machineIdentity, identity, "the Overview keeps the same machine identity")
        XCTAssertEqual(published, [true, true], "every publication carried the rows; none revoked them")
    }
}
