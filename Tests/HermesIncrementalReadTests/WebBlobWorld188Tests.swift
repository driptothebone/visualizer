import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import ClaudeVisualizerCore

/// #188: the web dashboard's Blob World (`/state` on the dashboard listener)
/// shows the same machines as the app's own Blob World: this machine plus
/// every other machine's fresh rows, through the peer wire's projection, one
/// document serialized per change, behind the dashboard's key/network rules.
final class WebBlobWorld188Tests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let canaries = ["/srv/accounts/fixture/private-project", "fixture private goal", "fixture transcript text",
                            "fixture-secret-value", "fixture secret command", "fixture-label-text"]

    private func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private func json(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func object(_ data: Data?) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
    }

    /// A session row as an export holds it, private fields included.
    private func row(_ id: String, name: String, at: Date) -> [String: Any] {
        [
            "id": id, "provider": "claude", "status": "working", "displayName": name, "model": "fixture-model",
            "contextFraction": 0.25, "timestamps": ["startedAt": iso(at.addingTimeInterval(-600)), "lastActiveAt": iso(at)],
            "cwd": canaries[0], "goalObjective": canaries[1], "transcript": canaries[2], "apiToken": canaries[3],
            "backgroundTasks": [["id": "shell-1", "kind": "shell", "label": canaries[5], "process": "running",
                                 "command": canaries[4]]],
            "children": [["id": id + "-child", "provider": "claude", "status": "working", "displayName": name + " helper",
                          "cwd": canaries[0], "children": []]],
        ]
    }

    private func localExport(generatedAt: Date, name: String = "local task") throws -> Data {
        try json(["schemaVersion": 1, "machineName": "This Mac", "generatedAt": iso(generatedAt),
                  "sessions": [row("local-a", name: name, at: generatedAt)]])
    }

    /// What another machine's export holds before it serves it.
    private func peerExport(machineName: String, names: [String]) throws -> Data {
        try json(["schemaVersion": 1, "machineName": machineName, "generatedAt": iso(now),
                  "sessions": names.enumerated().map { index, name in row("peer-row-\(index)", name: name, at: now) }])
    }

    /// The peer wire the other machine serves (session names shared, its most
    /// open setting), decoded and mapped into feed rows exactly as the app
    /// does (`PeerBlobFeed.sessions`, then JSON).
    private func feedRows(_ export: Data, platform: String?, viewerLabel: String?,
                          connectionID: String?) throws -> (wire: Data, rows: [[String: Any]]) {
        let wire = try NetworkStateProjection.encode(export, keepDisplayNames: true, platform: platform)
        let state = try PeerState.decode(wire)
        let sessions = PeerBlobFeed.sessions(from: state, viewerLabel: viewerLabel, connectionID: connectionID)
        let rows = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(sessions)) as? [[String: Any]])
        return (wire, rows)
    }

    private func linuxGroup(at: Date) throws -> (wire: Data, group: PeerBlobFeedGroup) {
        let feed = try feedRows(try peerExport(machineName: "linux-fixture", names: ["linux one", "linux two"]),
                                platform: "linux", viewerLabel: nil, connectionID: nil)
        XCTAssertEqual(feed.rows.count, 2, "both fixture rows count as observed peer rows")
        return (feed.wire, PeerBlobFeedGroup(key: PeerBlobFeedGroup.primaryKey, rows: feed.rows, at: at))
    }

    private func laptopGroup(at: Date) throws -> (wire: Data, group: PeerBlobFeedGroup) {
        let feed = try feedRows(try peerExport(machineName: "Other Mac", names: ["laptop one"]),
                                platform: nil, viewerLabel: "Fixture laptop", connectionID: "conn-b")
        XCTAssertEqual(feed.rows.count, 1)
        return (feed.wire, PeerBlobFeedGroup(key: "conn-b", rows: feed.rows, at: at))
    }

    private final class Calls { var count = 0 }

    private func get(_ path: String, local: Data, scene: BlobWorldSceneState?, at: Date,
                     peerIsLoopback: Bool = true, listener: String? = nil, peer: String? = nil,
                     host: String = "localhost:8077", headers: [String] = [],
                     network: DashboardNetworkSettings = .init(), keyAccess: DashboardKeyAccess? = nil,
                     calls: Calls = Calls()) -> DashboardLocalHTTP.Response {
        let head = (["GET \(path) HTTP/1.1", "Host: \(host)"] + headers).joined(separator: "\r\n")
        let builder: DashboardLocalHTTP.BlobWorldStateBuilder? = scene.map { scene in
            let build = scene.dashboardStateBuilder
            return { data, date in calls.count += 1; return build(data, date) }
        }
        return DashboardLocalHTTP.respond(to: Data(head.utf8), peerIsLoopback: peerIsLoopback,
            listenerAddress: listener, peerAddress: peer, network: network, keyAccess: keyAccess,
            page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil },
            stateSnapshot: { .data(local) }, blobWorldState: builder, now: at)
    }

    private func sessions(_ body: Data) throws -> [[String: Any]] {
        try XCTUnwrap(try object(body)["sessions"] as? [[String: Any]])
    }

    func testPeerBlobProjectionKeepsExactDuplicateT3TitlesOnlyWhenShared() throws {
        let title = "  Same exact T3 <title>  "
        let raw = try json(["schemaVersion": 1, "sessions": ["one", "two"].map { id -> [String: Any] in
            ["id": id, "provider": "claude", "role": "session", "status": "working",
             "operationalState": "working", "displayName": title, "displayNameSource": "t3"]
        }])
        let local = try localExport(generatedAt: now)
        for sharing in [true, false] {
            let wire = try NetworkStateProjection.encode(raw, keepDisplayNames: sharing, platform: "linux")
            let state = try PeerState.decode(wire)
            let feed = PeerBlobFeed.sessions(from: state, viewerLabel: "Fixture peer")
            let peerRows = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(feed)) as? [[String: Any]])
            let scene = BlobWorldSceneState(peerFeedStaleAfter: 180)
            scene.setPeerFeed(groups: [.init(key: PeerBlobFeedGroup.primaryKey, rows: peerRows, at: now)])
            let response = get("/state", local: local, scene: scene, at: now)
            XCTAssertEqual(response.status, 200)
            let remote = try sessions(response.body).filter { $0["machine"] as? String == "Fixture peer" }
            XCTAssertEqual(remote.count, 2)
            XCTAssertEqual(Set(remote.compactMap { $0["id"] as? String }).count, 2)
            if sharing {
                XCTAssertEqual(remote.compactMap { $0["displayName"] as? String }, [title, title])
                XCTAssertEqual(remote.compactMap { $0["displayNameSource"] as? String }, ["t3", "t3"])
            } else {
                XCTAssertFalse(remote.contains { $0["displayName"] as? String == title || $0["displayNameSource"] != nil })
            }
        }
    }

    func testWebStateIncludesAFreshPeerGroupAndDropsAStaleOne() throws {
        let scene = BlobWorldSceneState(peerFeedStaleAfter: 180)
        let local = try localExport(generatedAt: now.addingTimeInterval(-5))
        scene.setPeerFeed(groups: [try linuxGroup(at: now.addingTimeInterval(-10)).group,
                                   try laptopGroup(at: now.addingTimeInterval(-181)).group])
        let response = get("/state", local: local, scene: scene, at: now)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.contentType, "application/json")
        let document = try object(response.body)
        XCTAssertEqual(document["schemaVersion"] as? Int, 1, "the Blob World scene contract")
        XCTAssertEqual(document["stale"] as? Bool, false)
        XCTAssertEqual(document["schemaTooNew"] as? Bool, false)
        XCTAssertEqual(document["machineCount"] as? Int, 2, "this machine plus the fresh Linux machine only")
        let rows = try sessions(response.body)
        XCTAssertEqual(rows.count, 3, "one local row and the two fresh peer rows; the stale laptop row is gone")
        XCTAssertEqual(rows.first?["displayName"] as? String, "local task")
        XCTAssertEqual(rows.first?["remote"] as? Bool, false, "this machine's row comes first and is local")
        let remote = rows.filter { $0["remote"] as? Bool == true }
        XCTAssertEqual(remote.map { $0["machine"] as? String }, ["linux-fixture", "linux-fixture"],
                       "a Linux machine's rows carry its hostname, as in the app's Blob World")
        XCTAssertEqual(Set(remote.compactMap { $0["displayName"] as? String }), ["linux one", "linux two"])
        XCTAssertFalse(String(decoding: response.body, as: UTF8.self).contains("Fixture laptop"),
                       "a machine silent for more than 180 s is not in the picture")

        // The same laptop group, fresh: three machines, each under its own label.
        scene.setPeerFeed(groups: [try linuxGroup(at: now.addingTimeInterval(-10)).group,
                                   try laptopGroup(at: now.addingTimeInterval(-60)).group])
        let both = get("/state", local: local, scene: scene, at: now)
        XCTAssertEqual(try object(both.body)["machineCount"] as? Int, 3)
        XCTAssertEqual(try sessions(both.body).compactMap { $0["machine"] as? String },
                       ["linux-fixture", "linux-fixture", "Fixture laptop"],
                       "each machine keeps its own label (the laptop by the name given on this Mac)")

        // HEAD answers with the same length and no body.
        let head = DashboardLocalHTTP.respond(to: Data("HEAD /state HTTP/1.1\r\nHost: localhost:8077".utf8),
            peerIsLoopback: true, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil },
            stateSnapshot: { .data(local) }, blobWorldState: scene.dashboardStateBuilder, now: now)
        XCTAssertEqual(head.status, 200)
        XCTAssertNotNil(head.bytes.range(of: Data("Content-Length: \(both.body.count)\r\n".utf8)))
        XCTAssertEqual(head.bytes.suffix(4), Data("\r\n\r\n".utf8))
    }

    func testWebStateIsTheAppsBlobWorldDocumentAndNeverReachesThePeerRoutes() throws {
        let scene = BlobWorldSceneState(peerFeedStaleAfter: 180)
        let local = try localExport(generatedAt: now.addingTimeInterval(-5))
        scene.setPeerFeed(groups: [try linuxGroup(at: now.addingTimeInterval(-10)).group])
        let web = get("/state", local: local, scene: scene, at: now)
        XCTAssertEqual(web.body, scene.document(local: local, now: now).body,
                       "the web Blob World gets the very bytes the app's Blob World serves")

        // Other machines read this port's /api/state (the legacy path), and
        // the page reads /api/dashboard-state: neither may carry peer rows,
        // or two machines would echo each other's sessions back and forth.
        for path in ["/api/state", "/api/dashboard-state"] {
            let with = get(path, local: local, scene: scene, at: now)
            let without = get(path, local: local, scene: nil, at: now)
            XCTAssertEqual(with.status, 200, path)
            let text = String(decoding: with.body, as: UTF8.self)
            XCTAssertFalse(text.contains("linux-fixture") || text.contains("linux one"), "\(path) carries no peer rows")
            if path == "/api/state" { XCTAssertEqual(with.body, without.body, "/api/state is unchanged by the scene") }
        }

        // Without a scene (the Linux control host, older wiring) /state stays
        // the local dashboard projection it was.
        let plain = get("/state", local: local, scene: nil, at: now)
        XCTAssertEqual(try object(plain.body)["schemaVersion"] as? Int, 2)
        XCTAssertNil(try object(plain.body)["machineCount"])
    }

    func testWebStateNeverCarriesFieldsThePeerWireStrips() throws {
        let scene = BlobWorldSceneState(peerFeedStaleAfter: 180)
        let local = try localExport(generatedAt: now.addingTimeInterval(-5))
        let linux = try linuxGroup(at: now.addingTimeInterval(-10))
        let laptop = try laptopGroup(at: now.addingTimeInterval(-10))
        scene.setPeerFeed(groups: [linux.group, laptop.group])
        let response = get("/state", local: local, scene: scene, at: now)
        XCTAssertEqual(response.status, 200)
        let text = String(decoding: response.body, as: UTF8.self)
        for canary in canaries {
            XCTAssertFalse(text.contains(canary), "private input never reaches the web Blob World: \(canary)")
        }
        for field in ["peerPlatform", "viewerNamed", "cwd", "goalObjective", "transcript", "apiToken", "command"] {
            XCTAssertFalse(text.contains("\"\(field)\""), "feed-internal or private field \(field) is never served")
        }

        // Every field of a peer row is one the peer wire itself carries,
        // plus the scene's own machine tag.
        func keys(_ rows: [[String: Any]]) -> Set<String> {
            rows.reduce(into: Set<String>()) { all, row in
                all.formUnion(row.keys)
                all.formUnion(keys(row["children"] as? [[String: Any]] ?? []))
            }
        }
        var wireKeys = Set<String>()
        var wireTaskKeys = Set<String>()
        for wire in [linux.wire, laptop.wire] {
            let rows = try sessions(wire)
            wireKeys.formUnion(keys(rows))
            for task in rows.flatMap({ $0["backgroundTasks"] as? [[String: Any]] ?? [] }) { wireTaskKeys.formUnion(task.keys) }
        }
        let remote = try sessions(response.body).filter { $0["remote"] as? Bool == true }
        XCTAssertEqual(remote.count, 3)
        XCTAssertTrue(keys(remote).isSubset(of: wireKeys.union(["machine"])),
                      "fields beyond the peer wire: \(keys(remote).subtracting(wireKeys.union(["machine"])).sorted())")
        let tasks = remote.flatMap { $0["backgroundTasks"] as? [[String: Any]] ?? [] }
        XCTAssertFalse(tasks.isEmpty, "the background shell is still drawn")
        for task in tasks {
            XCTAssertTrue(Set(task.keys).isSubset(of: wireTaskKeys), "task fields beyond the peer wire: \(task.keys.sorted())")
            XCTAssertEqual(task["label"] as? String, "Background shell", "a task's label is the fixed kind name")
        }
    }

    func testOneDocumentIsSerializedPerChange() throws {
        let scene = BlobWorldSceneState(peerFeedStaleAfter: 180)
        let local = try localExport(generatedAt: now.addingTimeInterval(-5))
        scene.setPeerFeed(groups: [try linuxGroup(at: now.addingTimeInterval(-10)).group])
        let first = get("/state", local: local, scene: scene, at: now)
        XCTAssertEqual(scene.documentsBuilt, 1)
        for second in 1...5 {
            XCTAssertEqual(get("/state", local: local, scene: scene, at: now.addingTimeInterval(Double(second))).body, first.body)
        }
        // The app's own Blob World asks the same scene: no second serialization.
        XCTAssertEqual(scene.document(local: local, now: now.addingTimeInterval(6)).body, first.body)
        XCTAssertEqual(scene.documentsBuilt, 1, "unchanged polls, from either listener, reuse one document")

        scene.setPeerFeed(groups: [try linuxGroup(at: now.addingTimeInterval(-1)).group])
        _ = get("/state", local: local, scene: scene, at: now.addingTimeInterval(7))
        _ = get("/state", local: local, scene: scene, at: now.addingTimeInterval(8))
        XCTAssertEqual(scene.documentsBuilt, 2, "a published feed is one change")

        // Local export goes stale (> 30 s after generatedAt): one change.
        let stale = get("/state", local: local, scene: scene, at: now.addingTimeInterval(40))
        XCTAssertEqual(try object(stale.body)["stale"] as? Bool, true)
        XCTAssertEqual(scene.documentsBuilt, 3)

        // The peer group ages out with no publication: one change, and the
        // count follows.
        let aged = get("/state", local: local, scene: scene, at: now.addingTimeInterval(200))
        XCTAssertEqual(try object(aged.body)["machineCount"] as? Int, 1)
        XCTAssertEqual(try sessions(aged.body).count, 1)
        XCTAssertEqual(scene.documentsBuilt, 4)
        _ = get("/state", local: local, scene: scene, at: now.addingTimeInterval(201))
        XCTAssertEqual(scene.documentsBuilt, 4)

        // A new export is one change.
        let next = try localExport(generatedAt: now.addingTimeInterval(199), name: "local renamed")
        let renamed = get("/state", local: next, scene: scene, at: now.addingTimeInterval(202))
        XCTAssertEqual(try sessions(renamed.body).first?["displayName"] as? String, "local renamed")
        XCTAssertEqual(scene.documentsBuilt, 5)

        // Clearing the feed (the peer-blobs toggle off) is one change.
        scene.setPeerFeed(groups: [try linuxGroup(at: now.addingTimeInterval(200)).group])
        XCTAssertEqual(try object(get("/state", local: next, scene: scene, at: now.addingTimeInterval(203)).body)["machineCount"] as? Int, 2)
        scene.clearPeerFeed()
        XCTAssertEqual(try object(get("/state", local: next, scene: scene, at: now.addingTimeInterval(204)).body)["machineCount"] as? Int, 1)
        XCTAssertEqual(scene.documentsBuilt, 7)
    }

    func testBrokenExportsAreRefusedLikeTheAppsBlobWorld() throws {
        let scene = BlobWorldSceneState(peerFeedStaleAfter: 180)
        scene.setPeerFeed(groups: [try linuxGroup(at: now).group])
        for broken in [Data("[]".utf8), Data("not json".utf8), Data(#"{"schemaVersion":0,"sessions":[]}"#.utf8)] {
            let response = get("/state", local: broken, scene: scene, at: now)
            XCTAssertEqual(response.status, 503)
            XCTAssertEqual(String(decoding: response.body, as: UTF8.self), #"{"error":"state unavailable"}"#)
            XCTAssertNil(scene.document(local: broken, now: now).body)
        }
        XCTAssertEqual(scene.documentsBuilt, 0, "a refused export is never kept")
        let tooNew = scene.document(local: Data(#"{"schemaVersion":2,"generatedAt":"2027-01-15T08:00:00Z","sessions":[]}"#.utf8), now: now)
        guard case .served(_, _, let flagged) = tooNew else { return XCTFail("a newer schema is shown, flagged") }
        XCTAssertTrue(flagged)
        let missing = DashboardLocalHTTP.respond(to: Data("GET /state HTTP/1.1\r\nHost: localhost:8077".utf8),
            peerIsLoopback: true, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil },
            stateSnapshot: { .missing }, blobWorldState: scene.dashboardStateBuilder, now: now)
        XCTAssertEqual(missing.status, 404)
    }

    func testWebStateFollowsTheDashboardsKeyAndNetworkRules() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vz188-keys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = AccessKeyStore(directory: folder)
        let sessions = DashboardAccessSessions()
        let scene = BlobWorldSceneState(peerFeedStaleAfter: 180)
        let local = try localExport(generatedAt: now.addingTimeInterval(-5))
        scene.setPeerFeed(groups: [try linuxGroup(at: now.addingTimeInterval(-10)).group])
        let lan = "192.168.77.3", visitor = "192.168.77.9", host = "192.168.77.3:8077"
        let calls = Calls()

        // A LAN network that needs a key, with no key presented: refused,
        // and the document is never built for the request.
        let protected = DashboardNetworkSettings(lan: true, requireKeyOnLAN: true)
        let keys = DashboardKeyAccess(store: store, sessions: sessions, requireKeyOnThisMac: false)
        _ = try store.create(name: "phone", scopes: [.dashboard], expiresAt: nil)
        let refused = get("/state", local: local, scene: scene, at: now, peerIsLoopback: false, listener: lan, peer: visitor,
                          host: host, network: protected, keyAccess: keys, calls: calls)
        XCTAssertEqual(refused.status, 403)
        XCTAssertEqual(calls.count, 0)
        XCTAssertFalse(String(decoding: refused.body, as: UTF8.self).contains("linux"))

        // A key of another scope does not open it either.
        let peerKey = try store.create(name: "other-machine", scopes: [.peer], expiresAt: nil)
        let wrongScope = get("/state", local: local, scene: scene, at: now, peerIsLoopback: false, listener: lan, peer: visitor,
                             host: host, headers: ["Authorization: \(ListenerAccess.authorizationScheme) \(peerKey.secret)"],
                             network: protected, keyAccess: keys, calls: calls)
        XCTAssertEqual(wrongScope.status, 403)
        XCTAssertEqual(calls.count, 0)

        // The dashboard key opens it: the visitor sees the same machines.
        let dashboardKey = try store.create(name: "tablet", scopes: [.dashboard], expiresAt: nil)
        let granted = get("/state", local: local, scene: scene, at: now, peerIsLoopback: false, listener: lan, peer: visitor,
                          host: host, headers: ["Authorization: \(ListenerAccess.authorizationScheme) \(dashboardKey.secret)"],
                          network: protected, keyAccess: keys, calls: calls)
        XCTAssertEqual(granted.status, 200)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(try object(granted.body)["machineCount"] as? Int, 2)

        // A network that is not shared is closed whatever is presented.
        let closed = get("/state", local: local, scene: scene, at: now, peerIsLoopback: false, listener: lan, peer: visitor,
                         host: host, headers: ["Authorization: \(ListenerAccess.authorizationScheme) \(dashboardKey.secret)"],
                         network: .init(), keyAccess: keys, calls: calls)
        XCTAssertEqual(closed.status, 403)
        XCTAssertEqual(calls.count, 1)

        // "Require a key from this Mac too": loopback needs the key as well.
        let strict = DashboardKeyAccess(store: store, sessions: sessions, requireKeyOnThisMac: true)
        let loopbackRefused = get("/state", local: local, scene: scene, at: now, keyAccess: strict, calls: calls)
        XCTAssertEqual(loopbackRefused.status, 403)
        XCTAssertEqual(calls.count, 1)
        let loopbackKeyless = get("/state", local: local, scene: scene, at: now,
                                  keyAccess: DashboardKeyAccess(store: store, sessions: sessions, requireKeyOnThisMac: false),
                                  calls: calls)
        XCTAssertEqual(loopbackKeyless.status, 200, "this Mac needs no key by default")
        XCTAssertEqual(calls.count, 2)
    }

    /// The real listener, end to end: the scene handed to
    /// `DashboardLocalHTTPServer` is what its `/state` serves.
    func testTheDashboardListenerServesTheSharedScene() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vz188-listener-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let statePath = folder.appendingPathComponent("state.json")
        try localExport(generatedAt: Date()).write(to: statePath)
        let scene = BlobWorldSceneState(peerFeedStaleAfter: 180)
        scene.setPeerFeed(groups: [try linuxGroup(at: Date()).group])
        let owner = DispatchQueue(label: "visualizer.tests.web-blobworld-188")
        let log = ServerAccessLog(url: folder.appendingPathComponent("events.json"))
        let server = DashboardLocalHTTPServer(port: 0, keyStore: AccessKeyStore(directory: folder), statePath: statePath,
                                              blobWorldScene: scene, accessLog: log,
                                              interfaceAddresses: { [] }, ownerQueue: owner)
        defer { owner.sync { server.stop() } }
        let status = owner.sync { server.start() }
        guard status == .ready, let port = owner.sync(execute: { server.boundPort }) else {
            return XCTFail("the dashboard listener starts on loopback: \(status)")
        }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/state"))
        final class Answer: @unchecked Sendable { var data: Data?; var status: Int? }
        let done = DispatchSemaphore(value: 0)
        let answer = Answer()
        URLSession(configuration: .ephemeral).dataTask(with: url) { data, response, _ in
            answer.data = data
            answer.status = (response as? HTTPURLResponse)?.statusCode
            done.signal()
        }.resume()
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(answer.status, 200)
        let document = try object(answer.data)
        XCTAssertEqual(document["machineCount"] as? Int, 2)
        XCTAssertEqual(try sessions(XCTUnwrap(answer.data)).compactMap { $0["machine"] as? String }, ["linux-fixture", "linux-fixture"])
        XCTAssertEqual(scene.documentsBuilt, 1)
    }

    // MARK: Same local source as the app's Blob World (review pass 1, finding 1)

    /// One loopback GET against a running dashboard listener.
    private func fetch(_ port: UInt16, _ path: String) throws -> (status: Int?, body: Data?) {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)"))
        final class Answer: @unchecked Sendable { var data: Data?; var status: Int? }
        let done = DispatchSemaphore(value: 0)
        let answer = Answer()
        URLSession(configuration: .ephemeral).dataTask(with: url) { data, response, _ in
            answer.data = data
            answer.status = (response as? HTTPURLResponse)?.statusCode
            done.signal()
        }.resume()
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        return (answer.status, answer.data)
    }

    private func displayNames(_ body: Data?) throws -> [String] {
        try sessions(XCTUnwrap(body)).compactMap { $0["displayName"] as? String }
    }

    /// Two supported side-by-side apps: the shared `state.json` (replaced by
    /// whichever app wrote last) and this launch's private snapshot, which the
    /// app's own Blob World reads. The web `/state` follows the launch file.
    func testWebStateReadsTheLaunchOwnedSnapshotNotTheSharedExport() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vz188-distinct-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let sharedPath = folder.appendingPathComponent("state.json")
        let launchPath = folder.appendingPathComponent("visualizer-blob-world-launch.json")
        let launch = try localExport(generatedAt: Date(), name: "This running app")
        try launch.write(to: launchPath)
        try localExport(generatedAt: Date(), name: "Other running app").write(to: sharedPath)

        let scene = BlobWorldSceneState(peerFeedStaleAfter: 180)
        scene.setPeerFeed(groups: [try linuxGroup(at: Date()).group])
        let owner = DispatchQueue(label: "visualizer.tests.web-blobworld-188-distinct")
        let log = ServerAccessLog(url: folder.appendingPathComponent("events.json"))
        let server = DashboardLocalHTTPServer(port: 0, keyStore: AccessKeyStore(directory: folder), statePath: sharedPath,
                                              blobWorldScene: scene, blobWorldStatePath: launchPath, accessLog: log,
                                              interfaceAddresses: { [] }, ownerQueue: owner)
        defer { owner.sync { server.stop() } }
        guard owner.sync(execute: { server.start() }) == .ready, let port = owner.sync(execute: { server.boundPort }) else {
            return XCTFail("the dashboard listener starts on loopback")
        }

        let before = try fetch(port, "/state")
        XCTAssertEqual(before.status, 200)
        XCTAssertEqual(try displayNames(before.body).first, "This running app", "web /state starts from the launch-owned snapshot")
        // The desktop Blob World asks the same scene with the same launch bytes.
        let desktop = scene.document(local: launch).body
        XCTAssertEqual(before.body, desktop, "web and desktop serve the same document")

        // Another app version replaces ONLY the shared export, as it would.
        try localExport(generatedAt: Date(), name: "Replaced by another app").write(to: sharedPath)
        let after = try fetch(port, "/state")
        XCTAssertEqual(after.body, before.body, "another app overwriting state.json must not change web /state")
        XCTAssertEqual(try displayNames(after.body).first, "This running app")
        XCTAssertEqual(scene.document(local: launch).body, after.body)

        // The other dashboard routes keep the shared export (contracts unchanged).
        let api = try fetch(port, "/api/state")
        XCTAssertEqual(api.status, 200)
        XCTAssertEqual(try displayNames(api.body), ["Claude session"], "/api/state reads the shared export but uses generic names by default")
        XCTAssertEqual(try fetch(port, "/api/dashboard-state").status, 200)

        // A launch snapshot that is not there is its own failure, not a
        // silent fall back to the other app's rows.
        try FileManager.default.removeItem(at: launchPath)
        XCTAssertEqual(try fetch(port, "/state").status, 404, "a missing launch snapshot is not replaced by state.json")
    }

    /// Alternating desktop and web reads over unchanged inputs: one document
    /// serialized in total (the single cache entry is not evicted by the
    /// other listener), where distinct sources used to serialize one per read.
    func testInterleavedDesktopAndWebReadersSerializeOncePerChange() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vz188-interleave-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let sharedPath = folder.appendingPathComponent("state.json")
        let launchPath = folder.appendingPathComponent("visualizer-blob-world-launch.json")
        let launch = try localExport(generatedAt: Date(), name: "This running app")
        try launch.write(to: launchPath)
        try localExport(generatedAt: Date(), name: "Other running app").write(to: sharedPath)

        let scene = BlobWorldSceneState(peerFeedStaleAfter: 180)
        scene.setPeerFeed(groups: [try linuxGroup(at: Date()).group])
        let owner = DispatchQueue(label: "visualizer.tests.web-blobworld-188-interleave")
        let log = ServerAccessLog(url: folder.appendingPathComponent("events.json"))
        let server = DashboardLocalHTTPServer(port: 0, keyStore: AccessKeyStore(directory: folder), statePath: sharedPath,
                                              blobWorldScene: scene, blobWorldStatePath: launchPath, accessLog: log,
                                              interfaceAddresses: { [] }, ownerQueue: owner)
        defer { owner.sync { server.stop() } }
        guard owner.sync(execute: { server.start() }) == .ready, let port = owner.sync(execute: { server.boundPort }) else {
            return XCTFail("the dashboard listener starts on loopback")
        }

        var bodies = Set<Data>()
        for _ in 1...6 {
            bodies.insert(try XCTUnwrap(try fetch(port, "/state").body))   // web, :8077's route
            bodies.insert(try XCTUnwrap(scene.document(local: launch).body)) // desktop, :7777's reader
        }
        XCTAssertEqual(bodies.count, 1, "both listeners serve one document")
        XCTAssertEqual(scene.documentsBuilt, 1, "12 interleaved reads over unchanged inputs serialize once")

        // One change (a new launch snapshot) is one more serialization, however
        // the two readers interleave afterwards.
        let next = try localExport(generatedAt: Date(), name: "This running app, renamed")
        try next.write(to: launchPath)
        for _ in 1...3 {
            _ = try fetch(port, "/state")
            _ = scene.document(local: next)
        }
        XCTAssertEqual(scene.documentsBuilt, 2)
    }

    /// Request level: only `/state` takes the launch snapshot; admission is
    /// decided before either snapshot is read.
    func testLaunchSnapshotIsUsedForTheStateRouteOnly() throws {
        let scene = BlobWorldSceneState(peerFeedStaleAfter: 180)
        let launch = try localExport(generatedAt: now.addingTimeInterval(-1), name: "This running app")
        let shared = try localExport(generatedAt: now.addingTimeInterval(-1), name: "Other running app")
        let head = { (path: String) in Data("GET \(path) HTTP/1.1\r\nHost: localhost:8077".utf8) }
        func respond(_ path: String, peerIsLoopback: Bool = true, network: DashboardNetworkSettings = .init(),
                     listener: String? = nil, peer: String? = nil) -> DashboardLocalHTTP.Response {
            DashboardLocalHTTP.respond(to: head(path), peerIsLoopback: peerIsLoopback, listenerAddress: listener,
                peerAddress: peer, network: network, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil },
                stateSnapshot: { .data(shared) }, blobWorldState: scene.dashboardStateBuilder,
                blobWorldSnapshot: { .data(launch) }, now: now)
        }
        XCTAssertEqual(try displayNames(respond("/state").body), ["This running app"])
        XCTAssertEqual(try displayNames(respond("/api/state").body), ["Claude session"])
        let dashboardState = respond("/api/dashboard-state")
        XCTAssertEqual(dashboardState.status, 200)
        XCTAssertFalse(String(decoding: dashboardState.body, as: UTF8.self).contains("This running app"),
                       "/api/dashboard-state never reads the launch snapshot")
        // A remote peer without LAN access is still refused, snapshot or not.
        let refused = respond("/state", peerIsLoopback: false, listener: "192.168.1.5", peer: "192.168.1.9")
        XCTAssertNotEqual(refused.status, 200)
        XCTAssertEqual(scene.documentsBuilt, 1, "a refused request builds nothing")
    }
}
