import Foundation
import ClaudeVisualizerCore
import VisualizerTestSupport

func testDashboardLocalHTTPBoundary() {
    let privatePath = "/Users/canary/secret-project"
    let source = #"{"schemaVersion":1,"sessions":[{"id":"/Users/canary/secret-project","provider":"claude","status":"working","goalObjective":"a private goal","cwd":"/Users/canary/secret-project","apiKey":"sk-secret","children":[]}],"transcript":"private transcript"}"#
    let state = Data(source.utf8)
    var stateReads = 0
    func request(_ line: String, host: String = "127.0.0.1:8077", extra: String = "", local: Bool = true) -> DashboardLocalHTTP.Response {
        let headers = extra.isEmpty ? "" : "\r\n" + String(extra.dropLast(2))
        return DashboardLocalHTTP.respond(to: Data("\(line)\r\nHost: \(host)\(headers)".utf8),
            peerIsLoopback: local, page: { _ in Data("dashboard".utf8) },
            blobAsset: { key in Data("asset:\(key)".utf8) },
            legacyState: { stateReads += 1; return state })
    }
    for path in ["/", "/index.html"] {
        let get = request("GET \(path) HTTP/1.1")
        precondition(get.status == 200 && get.body == Data("dashboard".utf8))
        precondition(get.bytes.contains(Data("Content-Length: 9\r\n".utf8)))
        let head = request("HEAD \(path) HTTP/1.1", host: "[::1]:8077")
        precondition(head.status == 200 && head.bytes.suffix(4) == Data("\r\n\r\n".utf8))
    }
    precondition(request("GET /blobworld HTTP/1.1").status == 200)
    precondition(request("GET /blobworld/scenes/layout.js?v=1 HTTP/1.1").body == Data("asset:scenes/layout.js".utf8))
    precondition(request("HEAD /blobworld/main.js HTTP/1.1").bytes.suffix(4) == Data("\r\n\r\n".utf8))
    for path in ["/server.py", "/blobworld/vendor/README.md", "/blobworld/unknown.js"] {
        precondition(request("GET \(path) HTTP/1.1").status == 404)
    }
    for path in ["/blobworld/../server.py", "/blobworld/%2e%2e/server.py", "/blobworld/scenes/%2e%2e/main.js", "/blobworld/%252e%252e/main.js", "/blobworld//main.js", "/blobworld/%5csecret", "/blobworld/main.js/../main.js"] {
        precondition(request("GET \(path) HTTP/1.1").status == 403, "traversal: \(path)")
    }
    precondition(request("GET http://127.0.0.1:8077/ HTTP/1.1").status == 400)
    precondition(request("GET //evil/ HTTP/1.1").status == 400)
    precondition(request("GET / HTTP/1.1", host: "evil.test:8077").status == 403)
    precondition(request("GET / HTTP/1.1", host: "127.0.0.1:8078").status == 403)
    precondition(request("GET / HTTP/1.1", host: "localhost:8077", local: false).status == 403)
    precondition(request("GET / HTTP/1.1", extra: "hOst: localhost:8077\r\n").status == 400)
    precondition(request("GET / HTTP/1.1", extra: "Transfer-Encoding: chunked\r\n").status == 400)
    precondition(request("POST /state HTTP/1.1").status == 405)
    precondition(request("POST /state HTTP/1.1").bytes.contains(Data("Allow: GET, HEAD".utf8)))
    precondition(stateReads == 0, "untrusted routes must not read state")
    let get = request("GET /state HTTP/1.1")
    precondition(get.status == 200 && get.contentType == "application/json")
    let body = String(decoding: get.body, as: UTF8.self)
    for secret in [privatePath, "goalObjective", "a private goal", "sk-secret", "private transcript", "cwd", "apiKey"] {
        precondition(!body.contains(secret), "state exposed private input")
    }
    precondition(body.contains("\"schemaVersion\":2"))
    let head = request("HEAD /state HTTP/1.1")
    precondition(head.status == 200 && head.bytes.suffix(4) == Data("\r\n\r\n".utf8))
    precondition(stateReads == 2)
    let absent = DashboardLocalHTTP.respond(to: Data("GET /state HTTP/1.1\r\nHost: localhost:8077".utf8),
        peerIsLoopback: true, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil })
    precondition(absent.status == 404 && String(decoding: absent.body, as: UTF8.self).contains("not found"))
    let huge = Data(repeating: 65, count: DashboardLocalHTTP.maximumHeaderBytes + 1)
    precondition(DashboardLocalHTTP.respond(to: huge, peerIsLoopback: true, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil }).status == 431)
}

func testDashboardTwoMacAccountCorrelation() {
    func state(_ name: String, account: String) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "machineName": name, "generatedAt": "2999-01-02T00:00:00Z", "sessions": [],
            "rateLimits": ["claude": ["weeklyAccountFingerprint": account]]
        ])
    }
    for sameAccount in [true, false] {
        let local = state("Fixture Desk", account: "fixture-account-a")
        let peer = state("Fixture Travel machine", account: sameAccount ? "fixture-account-a" : "fixture-account-b")
        let response = DashboardLocalHTTP.respond(
            to: Data("GET /api/dashboard-state HTTP/1.1\r\nHost: localhost:8077".utf8),
            peerIsLoopback: true, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { local },
            peerSnapshot: { (true, "live", peer) }, correlatorKey: Data(repeating: 7, count: 32))
        precondition(response.status == 200)
        let body = try! JSONSerialization.jsonObject(with: response.body) as! [String: Any]
        let machines = body["machines"] as! [[String: Any]]
        precondition(machines.count == 2)
        let accounts = machines.map { machine -> String in
            let state = machine["state"] as! [String: Any]
            let limits = state["rateLimits"] as! [String: [String: Any]]
            return limits["claude"]!["weeklyAccountCorrelator"] as! String
        }
        precondition((accounts[0] == accounts[1]) == sameAccount)
        precondition(!String(decoding: response.body, as: UTF8.self).contains("fixture-account-"))
    }
}

func testDashboardSlice3Routes() {
    testDashboardTwoMacAccountCorrelation()
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let fixture = try! JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/dashboard/python-wire-v1.json"))) as! [String: [String: [String: Any]]]
    let canary = "/Users/canary/private/path sk-secret transcript secret goal prose"
    let state = Data("{\"schemaVersion\":1,\"generatedAt\":\"2999-01-01T00:00:00Z\",\"sessions\":[{\"id\":\"\(canary)\",\"provider\":\"claude\",\"status\":\"working\",\"displayName\":\"\(canary)\",\"contextFraction\":0.42,\"contextLimit\":200000,\"goalObjective\":\"\(canary)\",\"children\":[]}],\"rateLimits\":{\"claude\":{\"weeklyAccountFingerprint\":\"\(canary)\",\"fiveHour\":{\"usagePercent\":40,\"resetsAt\":\"2999-01-01T01:00:00Z\",\"isStale\":false}}},\"weekly\":{\"claude\":{\"tokens\":10,\"weekId\":\"2999-W01\"}}}".utf8)
    let usage = Data("{\"schemaVersion\":1,\"apiKey\":\"\(canary)\",\"periods\":[{\"label\":\"\(canary)\",\"totals\":{\"totalTokens\":42}}]}".utf8)
    let history = Data("{\"schemaVersion\":1,\"generator\":\"visualizer.usage-history\",\"days\":[{\"day\":\"2026-09-29\",\"total\":[42],\"label\":\"\(canary)\"}],\"dimensions\":{\"model\":{\"series\":[{\"key\":\"\(canary)\",\"label\":\"\(canary)\"}]}}}".utf8)
    func request(_ path: String, method: String = "GET", stateInput: DashboardLocalHTTP.Snapshot,
                 usageInput: DashboardLocalHTTP.Snapshot = .data(usage), historyInput: DashboardLocalHTTP.Snapshot = .data(history),
                 peer: (enabled: Bool, status: String, state: Data?) = (false, "off", nil), at: Date = Date()) -> DashboardLocalHTTP.Response {
        DashboardLocalHTTP.respond(to: Data("\(method) \(path) HTTP/1.1\r\nHost: localhost:8077".utf8),
            peerIsLoopback: true, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil },
            stateSnapshot: { stateInput }, usageSnapshot: { usageInput }, historySnapshot: { historyInput },
            peerSnapshot: { peer }, now: at)
    }
    for path in ["/state", "/api/state", "/api/dashboard-state", "/api/usage", "/api/usage-history"] {
        let response = request(path, stateInput: .data(state))
        precondition(response.status == fixture["normal"]?["GET \(path)"]?["status"] as? Int)
        precondition(response.bytes.contains(Data("Cache-Control: no-cache\r\n".utf8)))
        let text = String(decoding: response.body, as: UTF8.self)
        for secret in [canary, "/Users/", "sk-secret", "transcript secret", "goal prose", "weeklyAccountFingerprint"] {
            precondition(!text.contains(secret), "\(path) exposed private data")
        }
        if path == "/state" {
            let object = (try! JSONSerialization.jsonObject(with: response.body)) as! [String: Any]
            let session = (object["sessions"] as! [[String: Any]])[0]
            precondition(object["schemaTooNew"] as? Bool == false && abs((session["contextFraction"] as! Double) - 0.42) < 0.0001)
        }
        if path == "/api/state" {
            precondition(text.contains("\"fiveHour\"") && text.contains("\"weekly\""))
            let object = (try! JSONSerialization.jsonObject(with: response.body)) as! [String: Any]
            let limits = (object["rateLimits"] as! [String: [String: Any]])["claude"]!
            precondition((limits["weeklyAccountCorrelator"] as? String)?.count == 32)
        }
        if path == "/api/dashboard-state" { precondition(text.contains("\"machines\"")) }
        if path != "/api/dashboard-state" {
            let head = request(path, method: "HEAD", stateInput: .data(state))
            precondition(head.status == response.status && head.bytes.suffix(4) == Data("\r\n\r\n".utf8))
            precondition(head.bytes.contains(Data("Content-Length: \(head.body.count)\r\n".utf8)))
        }
    }
    precondition(request("/api/dashboard-state", method: "HEAD", stateInput: .data(state)).status == 404)
    for path in ["/state", "/api/state", "/api/dashboard-state", "/api/usage", "/api/usage-history"] {
        let missing = request(path, stateInput: .missing, usageInput: .missing, historyInput: .missing)
        precondition(missing.status == fixture["missing"]?["GET \(path)"]?["status"] as? Int)
        precondition(String(decoding: missing.body, as: UTF8.self).contains("not found"))
        let malformed = request(path, stateInput: .data(Data("[]".utf8)), usageInput: .data(Data("[]".utf8)), historyInput: .data(Data("[]".utf8)))
        precondition(malformed.status == fixture["malformed"]?["GET \(path)"]?["status"] as? Int)
        precondition(String(decoding: malformed.body, as: UTF8.self).contains("unavailable"))
        precondition(request(path, stateInput: .invalid, usageInput: .invalid, historyInput: .invalid).status == 503)
    }
    let old = Data(#"{"schemaVersion":1,"generatedAt":"2000-01-01T00:00:00Z","sessions":[]}"#.utf8)
    precondition(String(decoding: request("/state", stateInput: .data(old)).body, as: UTF8.self).contains("\"stale\":true"))
    precondition(request("/api/state", stateInput: .data(old)).status == 200)
    // Reports have no freshness expiry in the Python contract: a stale export
    // remains a 200 report rather than a fabricated zero or a false live claim.
    let oldUsage = Data(#"{"schemaVersion":1,"generatedAt":"2000-01-01T00:00:00Z","periods":[]}"#.utf8)
    let oldHistory = Data(#"{"schemaVersion":1,"generator":"visualizer.usage-history","generatedAt":"2000-01-01T00:00:00Z","days":[],"dimensions":{}}"#.utf8)
    precondition(request("/api/usage", stateInput: .data(old), usageInput: .data(oldUsage)).status == 200)
    precondition(request("/api/usage-history", stateInput: .data(old), historyInput: .data(oldHistory)).status == 200)
    let tracker = DashboardSnapshotFreshness()
    let start = Date(timeIntervalSince1970: 1_000)
    precondition(tracker.observe("local", marker: "future", now: start))
    precondition(!tracker.observe("local", marker: "future", now: start.addingTimeInterval(181)))
    precondition(tracker.observe("local", marker: "new", now: start.addingTimeInterval(182)))
    let remote = request("/api/dashboard-state", stateInput: .data(state), peer: (true, "live", state))
    let remoteText = String(decoding: remote.body, as: UTF8.self)
    precondition(remoteText.contains("\"origin\":\"peer\"") && !remoteText.contains(canary))
    let unreachable = request("/api/dashboard-state", stateInput: .data(state), peer: (true, "unreachable", nil))
    precondition(String(decoding: unreachable.body, as: UTF8.self).contains("\"status\":\"unreachable\""))
    precondition(request("/api/state", stateInput: .data(Data(repeating: 65, count: DashboardLocalHTTP.maximumStateBytes + 1))).status == 503)
    precondition(request("/api/usage", stateInput: .data(state), usageInput: .data(Data(repeating: 65, count: DashboardLocalHTTP.maximumUsageBytes + 1))).status == 503)
    precondition(request("/api/usage-history", stateInput: .data(state), historyInput: .data(Data(repeating: 65, count: DashboardLocalHTTP.maximumHistoryBytes + 1))).status == 503)
}

func testDashboardSlice4Lifecycle() {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let scratch = IsolatedDefaults("dashboard-slice4")
    defer { scratch.remove() }
    let defaults = scratch.defaults
    let first = DashboardSwitchLifecycle(defaults: defaults)
    precondition(!first.enabled && first.state == .stopped, "first launch is off")
    defaults.set(true, forKey: DashboardSwitchLifecycle.oldConnectOnlyKey)
    let upgraded = DashboardSwitchLifecycle(defaults: defaults)
    precondition(!upgraded.enabled && defaults.object(forKey: DashboardSwitchLifecycle.oldConnectOnlyKey) == nil, "upgrade is off")
    var starts = 0
    var stops = 0
    upgraded.setEnabled(true, start: { starts += 1; return .ready }, stop: { stops += 1 })
    precondition(upgraded.enabled && upgraded.state == .ready && starts == 1)
    upgraded.setEnabled(false, start: { starts += 1; return .ready }, stop: { stops += 1 })
    precondition(upgraded.state == .stopped && stops == 1 && !upgraded.enabled)
    upgraded.setEnabled(true, start: { .unavailable("Port 8077 is in use by another program") }, stop: { stops += 1 })
    precondition(upgraded.state == .unavailable("Port 8077 is in use by another program"))
    upgraded.shutdown { stops += 1 }
    precondition(upgraded.state == .stopped && stops == 2)

    // This is a wiring contract, not a socket test: the only network fetch is
    // PeerStateClient's existing bounded poll and its path rounds (#139:
    // LAN, then Tailscale; the legacy dashboard port within the same round).
    let client = try! sourceText(contentsOf: root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/Services/PeerStateClient.swift"), encoding: .utf8)
    let app = try! sourceText(contentsOf: root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer/App.swift"), encoding: .utf8)
    let service = try! sourceText(contentsOf: root.appendingPathComponent("Sources/ClaudeVisualizerCore/DashboardLocalHTTPServer.swift"), encoding: .utf8)
    let paths = try! sourceText(contentsOf: root.appendingPathComponent("Sources/ClaudeVisualizerCore/PeerPathRules.swift"), encoding: .utf8)
    precondition(client.contains("Fetched(state: try PeerState.decode(data), raw: data)"))
    precondition(client.contains("self.dashboardRawState = fetched.raw") && client.contains("self.publishDashboardSnapshot()"))
    precondition(client.contains("PeerPathRules.runRound(order") && client.contains("PeerPathRules.paths(lan: lanAddress, tailscale: address)"))
    precondition(paths.contains("PeerRules.portCandidates(forPeerAddress: address)"))
    precondition(app.contains("peer.onDashboardSnapshot") && app.contains("services?.updateDashboardPeer"))
    precondition(service.contains("Date().timeIntervalSince(at) <= DomainTiming.Peer.snapshotStaleAfter"))
}

func testDashboardNetworkScopesAndAuth() {
    let scratch = IsolatedDefaults("dashboard-network")
    defer { scratch.remove() }
    let defaults = scratch.defaults
    defaults.set(true, forKey: DashboardSwitchLifecycle.oldConnectOnlyKey)
    defaults.set(true, forKey: "server.allowLAN")
    defaults.set("network", forKey: "server.bindScope")
    precondition(DashboardNetworkSettings(defaults: defaults) == .init())
    precondition(!DashboardSwitchLifecycle(defaults: defaults).enabled)
    var settings = DashboardNetworkSettings(lan: true, requireKeyOnLAN: true)
    settings.save(defaults: defaults)
    precondition(DashboardNetworkSettings(defaults: defaults) == settings)
    for address in ["127.0.0.1", "::1", "127.4.5.6"] {
        precondition(DashboardNetworkScope.classify(address) == .loopback)
    }
    for address in ["10.0.0.5", "172.31.0.2", "192.168.1.3", "fc01::2", "fd70::1"] {
        precondition(DashboardNetworkScope.classify(address) == .lan, address)
    }
    for address in ["100.64.0.1", "100.127.255.254", "fd7a:115c:a1e0::2", "::ffff:100.101.1.4"] {
        precondition(DashboardNetworkScope.classify(address) == .tailscale, address)
    }
    for address in ["100.63.1.2", "100.128.1.2", "8.8.8.8", "169.254.1.1", "fe80::1", "fd7a:115c:a1e1::1", "host.example", "fe80::1%en0"] {
        precondition(DashboardNetworkScope.classify(address) == nil ||
                     (address == "fd7a:115c:a1e1::1" && DashboardNetworkScope.classify(address) == .lan), address)
    }
    let active: Set<String> = ["192.168.1.3", "100.101.1.4", "fd7a:115c:a1e0::2", "8.8.8.8"]
    let old = settings.addresses(from: active)
    precondition(old == ["127.0.0.1", "::1", "192.168.1.3"])
    precondition(settings.authorizedAddresses(from: active, token: nil) == ["127.0.0.1", "::1"])
    precondition(settings.authorizedAddresses(from: active, token: " ") == ["127.0.0.1", "::1"])
    precondition(settings.authorizedAddresses(from: active, token: "secret") == old)
    settings = DashboardNetworkSettings(tailscale: true)
    let new = settings.addresses(from: active)
    let plan = DashboardNetworkSettings.rebind(from: old, to: new)
    precondition(plan.close == ["192.168.1.3"] && plan.open == ["100.101.1.4", "fd7a:115c:a1e0::2"])
    let token = "my private token"
    let session = "one-time-session"
    func request(_ path: String, method: String = "GET", listener: String = "192.168.1.3",
                 peer: String = "192.168.1.4", host: String? = nil,
                 policy: DashboardNetworkSettings = .init(lan: true), cookie: String? = nil,
                 secret: String? = token, body: String = "", origin: String? = nil) -> DashboardLocalHTTP.Response {
        let host = host ?? (listener.contains(":") ? "[\(listener)]:8077" : "\(listener):8077")
        var head = "\(method) \(path) HTTP/1.1\r\nHost: \(host)"
        if let cookie { head += "\r\nCookie: \(cookie)" }
        if let origin { head += "\r\nOrigin: \(origin)" }
        if method == "POST" { head += "\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: \(body.utf8.count)" }
        return DashboardLocalHTTP.respond(to: Data(head.utf8), peerIsLoopback: DashboardNetworkScope.classify(peer) == .loopback,
            listenerAddress: listener, peerAddress: peer, network: policy, accessToken: secret, session: session,
            requestBody: Data(body.utf8), page: { _ in Data("page".utf8) }, blobAsset: { _ in nil }, legacyState: { nil })
    }
    precondition(request("/").status == 303 && request("/").bytes.contains(Data("Location: /login".utf8)))
    precondition(request("/api/state").status == 403)
    precondition(request("/login").status == 200)
    precondition(request("/", secret: nil).status == 403)
    precondition(request("/index.html", secret: nil).status == 403)
    precondition(request("/blobworld/main.js", secret: nil).status == 403)
    precondition(request("/login", secret: nil).status == 403)
    precondition(request("/api/usage", secret: nil).status == 403)
    precondition(request("/", secret: " ").status == 403)
    precondition(request("/", policy: .init(tailscale: true), secret: nil).status == 403)
    // PWA install files: an admitted network peer gets them before sign-in
    // (browsers fetch the manifest without cookies); a closed network never.
    for path in DashboardLocalHTTP.pwaAssets.keys {
        let open = request(path)
        precondition(open.status == 200, path)
        precondition(open.bytes.contains(Data("Content-Type: \(DashboardLocalHTTP.pwaAssets[path]!.type)".utf8)), path)
        precondition(request(path, method: "HEAD").status == 200, path)
        precondition(request(path, secret: nil).status == 403, path)
        precondition(request(path, method: "POST").status != 200, path)
    }
    for path in ["/pwa/", "/pwa/server.py", "/pwa/../index.html", "/pwa/icon-999.png", "/pwa/manifest.webmanifest?x=1", "/server.py"] {
        precondition(request(path).status != 200, path)
    }
    precondition(request("/", peer: "100.101.1.4", secret: nil).status == 403)
    precondition(request("/", host: "localhost:8077", secret: nil).status == 403)
    precondition(request("/", host: "192.168.1.4:8077", secret: nil).status == 403)
    precondition(request("/", host: "192.168.1.3:8078", secret: nil).status == 403)
    precondition(request("/api/fleet", secret: nil).status == 403)
    precondition(request("/", listener: "100.101.1.4", peer: "100.101.1.5", policy: .init(tailscale: true), secret: nil).status == 403)
    precondition(request("/", listener: "fd7a:115c:a1e0::2", peer: "fd7a:115c:a1e0::3", policy: .init(tailscale: true), secret: nil).status == 403)
    precondition(request("/", listener: "fc01::2", peer: "fc01::3", secret: nil).status == 403)
    precondition(request("/", listener: "100.101.1.4", peer: "100.101.1.5", policy: .init(tailscale: true)).status == 303)
    let loopback = request("/", listener: "127.0.0.1", peer: "127.0.0.1", policy: .init(), secret: token)
    precondition(loopback.status == 200)
    precondition(request("/", listener: "127.0.0.1", peer: "127.0.0.1", policy: .init(), secret: nil).status == 200)
    precondition(request("/login", method: "POST", body: "token=wrong", origin: "http://192.168.1.3:8077").status == 403)
    precondition(request("/login", method: "POST", body: "token=my+private+token", origin: "http://evil.example").status == 403)
    let login = request("/login", method: "POST", body: "token=my+private+token", origin: "http://192.168.1.3:8077")
    precondition(login.status == 303 && login.bytes.contains(Data("HttpOnly; SameSite=Strict; Path=/".utf8)))
    precondition(!login.bytes.contains(Data(token.utf8)))
    precondition(request("/", cookie: "visualizer_dashboard=\(session)").status == 200)
    precondition(request("/", cookie: "visualizer_dashboard=wrong").status == 303)
    precondition(request("/", cookie: "visualizer_dashboard=\(session); visualizer_dashboard=wrong").status == 303)
    precondition(request("/", policy: .init(), cookie: "visualizer_dashboard=\(session)").status == 403)
    precondition(!DashboardRemoteAuthorization.equal("my private tokex", token))
    precondition(DashboardLocalHTTP.routeClass("/api/state") == "state_or_report")
    precondition(DashboardLocalHTTP.routeClass("/blobworld/main.js") == "asset")
    precondition(DashboardLocalHTTP.routeClass("/login") == "page")
    precondition(DashboardLocalHTTP.routeClass("/private/canary?token=secret") == "other")
}

func testDashboardPageIsInAppResources() {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func text(_ path: String) -> String { try! sourceText(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
    let project = text("visualizer/visualizer.xcodeproj/project.pbxproj")
    precondition(project.contains("path = ../dashboard/index.html;"))
    precondition(project.contains("AA0000000000000000000013 /* Dashboard index.html in Resources */,"))
    precondition(project.contains("fileRef = AA0000000000000000000012 /* Dashboard index.html */"))
    let page = text("dashboard/index.html")
    precondition(page.contains("/api/dashboard-state") && page.contains("/blobworld"))
}
