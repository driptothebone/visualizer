import Darwin
import Foundation
import ClaudeVisualizerCore
import VisualizerTestSupport

/// agent-cli lane: the keyed listeners. The web dashboard and the Other Mac
/// listener judge named access keys; network addresses open
/// only while a key of the listener's scope is valid; every request leaves a
/// key NAME and an outcome in the access log, never a secret.
///
/// Real sockets run on loopback with kernel-chosen ports (port 0), isolated key
/// lists and access logs in `visualizer-agentcli-listener-<UUID>` folders. The
/// network (local network / Tailscale) paths are covered through the pure
/// request policy and an injected interface list, so no test ever listens on a
/// real network address (which could also raise the macOS firewall prompt).
func runAgentCLIListenerTests() {
    testListenerAccessHelpers()
    testDashboardSessionsAreBoundedAndScoped()
    testDashboardTailscaleKeyless()
    testDashboardRemoteKeyPolicy()
    testDashboardSignInAndHeaderBackoff()
    testDashboardBackoffWatchesRotatingIPv6()
    testDashboardSignedInBrowserIsNeverHeldOff()
    testDashboardRealListenerKeys()
    testPeerKeyRules()
    testPeerRealListenerKeys()
    testRemoteBindsFollowKeys()
    testAccessLogKeysOutcomesAndPresentation()
    print("Agent CLI listener checks passed")
}

// MARK: - Helpers

private func listenerExpect(_ condition: @autoclosure () -> Bool, _ reason: String,
                            file: StaticString = #fileID, line: UInt = #line) {
    if !condition() {
        print("FAIL: agent-cli listeners (\(file):\(line)): \(reason)")
        exit(1)
    }
}

private func listenerScratch() -> URL {
    let root = AgentCLITemporaryEntries.folder("listener")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    return root
}

/// A clock the key store reads, so expiry is tested without waiting.
private final class ListenerClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date()
    var now: Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }
    func advance(_ seconds: TimeInterval) {
        lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock()
    }
}

/// Runs a socket test in a fresh scratch folder, and removes the folder only
/// once the key list the test made has been released. A key list writes its
/// last-use stamps two seconds after a granted request; one still alive after
/// the folder is gone would create the folder again. Waiting for the release
/// also checks that a stopped listener lets go of its key list.
private func inListenerScratch(_ body: (URL) -> AccessKeyStore) {
    let root = listenerScratch()
    weak var store: AccessKeyStore?
    store = body(root)
    let deadline = Date().addingTimeInterval(3)
    while store != nil && Date() < deadline { usleep(10_000) }
    listenerExpect(store == nil, "a stopped listener releases its key list")
    try? FileManager.default.removeItem(at: root)
}

private func makeStore(_ root: URL, clock: ListenerClock) -> AccessKeyStore {
    AccessKeyStore(directory: root.appendingPathComponent("keys", isDirectory: true), now: { clock.now })
}

private func freshSecret() -> String {
    guard let secret = AccessKeySecret.generate() else {
        listenerExpect(false, "the system random source must produce a key")
        return ""
    }
    return secret
}

/// Every spelling of a secret that must never reach a log or an answer.
private func spellings(_ secret: String) -> [String] {
    let canonical = AccessKeySecret.canonical(secret) ?? secret
    return [secret, canonical, String(canonical.dropFirst(AccessKeySecret.prefix.count))]
}

private struct ListenerReply {
    let status: Int
    let headers: [String: String]
    let body: Data

    var text: String { String(decoding: body, as: UTF8.self) }
    func header(_ name: String) -> String? { headers[name.lowercased()] }

    /// `visualizer_dashboard=<id>` from a Set-Cookie header.
    var sessionCookie: String? {
        header("set-cookie")?.split(separator: ";").first.map(String.init)
    }

    init?(_ data: Data) {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[..<end.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        self.status = status
        self.headers = headers
        self.body = Data(data[end.upperBound...])
    }
}

/// One HTTP exchange over a real socket: connect, send, read to EOF.
private func listenerHTTP(_ request: String, host: String = "127.0.0.1", port: UInt16) -> ListenerReply? {
    let isV6 = host.contains(":")
    let fd = socket(isV6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    let connected: Int32
    if isV6 {
        var addr = sockaddr_in6()
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET6, $0, &addr.sin6_addr) }) == 1 else { return nil }
        connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
    } else {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else { return nil }
        connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }
    guard connected == 0 else { return nil }
    let bytes = Array(request.utf8)
    var sent = 0
    while sent < bytes.count {
        let count = bytes[sent...].withUnsafeBufferPointer { send(fd, $0.baseAddress, $0.count, 0) }
        guard count > 0 else { return nil }
        sent += count
    }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 8192)
    while true {
        let count = recv(fd, &buffer, buffer.count, 0)
        if count <= 0 { break }
        data.append(contentsOf: buffer[0..<count])
    }
    return ListenerReply(data)
}

/// A request to the dashboard. `key` goes in an `Authorization` header;
/// `form` is a sign-in body (Origin and form headers added).
private func dashboardRequest(_ path: String, method: String = "GET", authority: String,
                              key: String? = nil, cookie: String? = nil, form: String? = nil) -> String {
    var lines = ["\(method) \(path) HTTP/1.1", "Host: \(authority)"]
    if let key { lines.append("Authorization: " + ListenerAccess.authorizationValue(for: key)) }
    if let cookie { lines.append("Cookie: \(cookie)") }
    if let form {
        lines += ["Origin: http://\(authority)", "Content-Type: application/x-www-form-urlencoded",
                  "Content-Length: \(form.utf8.count)"]
    }
    return lines.joined(separator: "\r\n") + "\r\n\r\n" + (form ?? "")
}

private func persistedLog(_ log: ServerAccessLog, _ url: URL) -> (text: String, events: [[String: Any]]) {
    log.flush()
    let data = (try? Data(contentsOf: url)) ?? Data()
    let events = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
    return (String(decoding: data, as: UTF8.self), events)
}

private func hasEvent(_ events: [[String: Any]], listener: String, key: String?, auth: String, status: Int? = nil) -> Bool {
    events.contains { event in
        event["listener"] as? String == listener && event["key"] as? String == key &&
            event["auth"] as? String == auth && (status == nil || event["status"] as? Int == status)
    }
}

// MARK: - Shared rules

private func testListenerAccessHelpers() {
    let key = freshSecret()
    let header = ListenerAccess.authorizationValue(for: key)
    listenerExpect(ListenerAccess.credential(fromAuthorization: header) == key, "a key round-trips through its header")
    listenerExpect(ListenerAccess.credential(fromAuthorization: header.lowercased()) == key.lowercased(),
                   "the scheme compares case-insensitively")
    listenerExpect(ListenerAccess.credential(fromAuthorization: "Basic " + key) == nil, "another scheme carries no key")
    listenerExpect(ListenerAccess.credential(fromAuthorization: ListenerAccess.authorizationScheme) == nil,
                   "a scheme with no credential carries no key")
    listenerExpect(ListenerAccess.credential(fromAuthorization: ListenerAccess.authorizationValue(
        for: String(repeating: "a", count: AccessKeySecret.maximumPresentedBytes + 1))) == nil,
                   "an oversized credential is not read")
    listenerExpect(ListenerAccess.isSendableKey(key) && !ListenerAccess.isSendableKey("one\r\nX-Injected: two")
                   && !ListenerAccess.isSendableKey(""), "a key with a line break can never be sent")
    listenerExpect(ListenerAccess.keyRequired(listenerScope: .lan, requireKeyOnThisMac: false)
                   && ListenerAccess.keyRequired(listenerScope: .tailscale, requireKeyOnThisMac: false)
                   && !ListenerAccess.keyRequired(listenerScope: .loopback, requireKeyOnThisMac: false)
                   && ListenerAccess.keyRequired(listenerScope: .loopback, requireKeyOnThisMac: true),
                   "a network address always needs a key; this Mac only when it asks itself for one")
    let requirement = LocalKeyRequirement(false)
    let reader = requirement.reader
    listenerExpect(!reader(), "the switch starts as given")
    requirement.isOn = true
    listenerExpect(reader(), "a reader sees a change at once, without a restart")
    listenerExpect(ListenerClosedReason.noKey.rawValue == "no_key" && ListenerClosedReason.noKey.message == "Create a key first.",
                   "the no-key reason is the documented code and plain words")

    func status(running: Bool = true, wanted: Bool = true, store: Bool = true, key: Bool = true,
                active: Set<String> = ["10.254.253.252"], bound: Set<String> = [], failed: Set<String> = [])
        -> ListenerNetworkStatus {
        ListenerNetworkStatus.evaluate(network: .lan, listenerRunning: running, wanted: wanted, keyStoreAvailable: store,
                                       hasValidKey: key, activeAddresses: active, boundAddresses: bound,
                                       failedAddresses: failed)
    }
    listenerExpect(status(running: false, wanted: false, key: false).closedReason == .listenerOff,
                   "an off listener says so first")
    listenerExpect(status(wanted: false, key: false).closedReason == .switchOff, "then an off network switch")
    listenerExpect(status(store: false).closedReason == .keyStoreUnavailable, "then an unreadable key list")
    listenerExpect(status(key: false).closedReason == .noKey, "then a missing key")
    listenerExpect(status(active: []).closedReason == .noAddress, "then a missing address")
    listenerExpect(status(failed: ["10.254.253.252"]).closedReason == .bindFailed, "then a refused bind")
    let open = status(bound: ["127.0.0.1", "10.254.253.252", "100.100.254.253"])
    listenerExpect(open.open && open.closedReason == nil && open.addresses == ["10.254.253.252"],
                   "an open network lists only its own addresses")
    let urls = ListenerURL.dashboard(addresses: ["192.168.1.3", "fd7a:115c:a1e0::2", "127.0.0.1"], port: 8077)
    listenerExpect(urls.map(\.url.absoluteString) == ["http://192.168.1.3:8077/", "http://[fd7a:115c:a1e0::2]:8077/"]
                   && urls.map(\.network) == [.lan, .tailscale], "dashboard URLs name each network address, never loopback")
}

// MARK: - Dashboard

private func testDashboardSessionsAreBoundedAndScoped() {
    let sessions = DashboardAccessSessions(capacity: 3)
    let phone = AccessKeyIdentity(id: "id-phone", name: "phone")
    var issued: [String] = []
    for _ in 0..<4 {
        guard let id = sessions.issue(for: phone, scope: .lan) else {
            listenerExpect(false, "a session id is issued")
            return
        }
        issued.append(id)
    }
    listenerExpect(sessions.count == 3, "the table is bounded")
    listenerExpect(sessions.identity(forSession: issued[0], scope: .lan) == nil, "the oldest session is dropped first")
    listenerExpect(sessions.identity(forSession: issued[3], scope: .lan) == phone, "the newest session answers")
    listenerExpect(sessions.identity(forSession: issued[3], scope: .tailscale) == nil,
                   "a session answers only on the network it was issued for")
    listenerExpect(Set(issued).count == 4 && issued.allSatisfy { $0.count == 64 }, "ids are 32 random bytes, hex")
    let cookie = DashboardAccessSessions.setCookieValue(issued[3])
    listenerExpect(cookie.hasSuffix("; HttpOnly; SameSite=Strict; Path=/") && cookie.hasPrefix("visualizer_dashboard="),
                   "the cookie keeps its 1.3.26 name and attributes")
    listenerExpect(DashboardAccessSessions.sessionID(fromCookieHeader: "a=1; visualizer_dashboard=\(issued[3])") == issued[3],
                   "the session id is read from among other cookies")
    listenerExpect(DashboardAccessSessions.sessionID(fromCookieHeader:
        "visualizer_dashboard=\(issued[3]); visualizer_dashboard=\(issued[2])") == nil, "two session cookies grant nothing")
    listenerExpect(DashboardAccessSessions.sessionID(fromCookieHeader: "visualizer_dashboard=short") == nil,
                   "a malformed id is not looked up")
    sessions.end(issued[3])
    listenerExpect(sessions.identity(forSession: issued[3], scope: .lan) == nil && sessions.count == 2, "end removes one session")
    sessions.removeAll()
    listenerExpect(sessions.count == 0, "removeAll clears the table")
    let full = DashboardAccessSessions()
    for _ in 0..<(DashboardAccessSessions.capacity + 5) { _ = full.issue(for: phone, scope: .tailscale) }
    listenerExpect(full.count == 256, "the default bound is 256")
}

private func testDashboardTailscaleKeyless() {
    let root = listenerScratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeStore(root, clock: ListenerClock())
    let log = ServerAccessLog(url: root.appendingPathComponent("events.json"))
    defer { log.clear() }
    let scratch = IsolatedDefaults("dashboard-tailscale")
    defer { scratch.remove() }
    let defaults = scratch.defaults
    defaults.set(true, forKey: DashboardNetworkSettings.lanKey)
    defaults.set(true, forKey: DashboardNetworkSettings.tailscaleKey)
    func response(listener: String = "100.64.0.2", peer: String = "100.64.0.3", extra: String = "",
                  localKey: Bool = false, path: String = "/") -> DashboardLocalHTTP.Response {
        let head = "GET \(path) HTTP/1.1\r\nHost: \(DashboardLocalHTTP.authority(listener, port: 18077))" + extra
        let answer = DashboardLocalHTTP.respond(to: Data(head.utf8),
            peerIsLoopback: DashboardNetworkScope.classify(peer) == .loopback,
            listenerAddress: listener, peerAddress: peer, network: DashboardNetworkSettings(defaults: defaults), port: 18077,
            keyAccess: DashboardKeyAccess(store: store, sessions: DashboardAccessSessions(), requireKeyOnThisMac: localKey),
            page: { _ in Data("page".utf8) }, blobAsset: { _ in nil }, legacyState: { nil })
        log.record(listener: "dashboard", client: peer, route: "page", status: answer.status,
                   key: answer.accessKeyName, auth: answer.accessOutcome)
        return answer
    }
    listenerExpect(!DashboardNetworkSettings(defaults: defaults).requireKeyOnTailscale,
                   "the new persisted setting defaults off")
    for (address, interface, allowed) in [("100.64.0.2", "utun7", true), ("fd7a:115c:a1e0::2", "utun7", true),
                                          ("100.64.0.2", "en0", false), ("fd7a:115c:a1e0::2", "en0", false),
                                          ("192.168.1.2", "en0", true), ("192.168.1.2", "utun7", false)] {
        listenerExpect(DashboardLocalHTTPServer.permitsInterface(address: address, name: interface) == allowed,
                       "only a tunnel interface can supply a Tailscale listener")
    }
    let active: Set<String> = ["192.168.1.2", "100.64.0.2", "fd7a:115c:a1e0::2"]
    listenerExpect(DashboardNetworkSettings(defaults: defaults).authorizedAddresses(from: active, hasValidKey: false)
                   == ["127.0.0.1", "::1", "100.64.0.2", "fd7a:115c:a1e0::2"],
                   "zero keys bind Tailscale only, never LAN")
    let oldLogin = response(path: "/login")
    listenerExpect(oldLogin.status == 303 && oldLogin.additionalHeaders.contains { $0 == ("Location", "/") }
                   && oldLogin.accessOutcome?.rawValue == "keyless", "a bookmarked sign-in page bypasses login on keyless Tailscale")
    let answer = response()
    listenerExpect(answer.status == 200 && answer.accessOutcome?.rawValue == "keyless",
                   "Tailscale needs no dashboard key by default, even with zero keys")
    listenerExpect(log.recent().first?.networkKind == "tailscale" && log.recent().first?.auth == "keyless"
                   && log.recent().first?.key == nil, "keyless reads log Tailscale/keyless, never a fake key name")
    listenerExpect(ServerAccessLogPresentation.headline(log.recent()[0]).contains("Tailscale/keyless"),
                   "the Settings access log names keyless Tailscale")
    log.flush()
    listenerExpect(ServerAccessLog(url: root.appendingPathComponent("events.json")).recent().first?.auth == "keyless",
                   "keyless log metadata survives persistence")
    listenerExpect(response(listener: "fd7a:115c:a1e0::2", peer: "fd7a:115c:a1e0::3").status == 200,
                   "Tailscale IPv6 also needs no key")
    listenerExpect(response(listener: "192.168.1.2", peer: "192.168.1.3").status == 403,
                   "LAN stays closed without keys")
    let phone = try! store.create(name: "phone", scopes: [.dashboard], expiresAt: nil)
    let otherMac = try! store.create(name: "other-mac", scopes: [.peer], expiresAt: nil)
    listenerExpect(response(listener: "192.168.1.2", peer: "192.168.1.3").status == 303,
                   "LAN still requires sign-in when a key exists")
    listenerExpect(response(listener: "192.168.1.2", peer: "192.168.1.3",
                   extra: "\r\nX-Forwarded-For: 100.64.0.3\r\nForwarded: for=100.64.0.3\r\nX-Real-IP: 100.64.0.3").status == 303,
                   "spoofed forwarding headers never make a LAN caller Tailscale")
    listenerExpect(response(peer: "192.168.1.3").status == 403,
                   "a LAN peer cannot borrow the Tailscale listener")
    listenerExpect(response(listener: "192.168.1.2", peer: "100.64.0.3").status == 403,
                   "a Tailscale-range peer cannot borrow the LAN listener")
    defaults.set(true, forKey: "webDashboardRequireKeyOnTailscale")
    listenerExpect(response().status == 303, "the opt-in Tailscale requirement keeps the sign-in page")
    let keyed = response(extra: "\r\nAuthorization: " + ListenerAccess.authorizationValue(for: phone.secret))
    listenerExpect(keyed.status == 200 && keyed.accessOutcome == .key && keyed.accessKeyName == "phone",
                   "key-required Tailscale accepts a named dashboard-scope key")
    let wrongScope = response(extra: "\r\nAuthorization: " + ListenerAccess.authorizationValue(for: otherMac.secret))
    listenerExpect(wrongScope.status == 303 && wrongScope.accessOutcome == .wrongScope
                   && wrongScope.additionalHeaders.contains { $0 == ("Location", "/login") },
                   "key-required Tailscale redirects an Other Mac key to sign-in")
    listenerExpect(response(listener: "192.168.1.2", peer: "192.168.1.3").status == 303,
                   "LAN without a presented key stays refused with the Tailscale requirement on too")
    let policy = DashboardNetworkSettings(defaults: defaults)
    defaults.removeObject(forKey: "webDashboardRequireKeyOnTailscale")
    policy.save(defaults: defaults)
    listenerExpect(DashboardNetworkSettings(defaults: defaults).requireKeyOnTailscale,
                   "Tailscale key requirement survives save and reload")
    listenerExpect(policy.authorizedAddresses(from: active, hasValidKey: false) == ["127.0.0.1", "::1"],
                   "requiring a key closes Tailscale when zero keys exist")
    try! store.revoke(name: "phone")
    listenerExpect(response().status == 403, "key-required Tailscale closes when the last dashboard key is revoked")
    listenerExpect(response(listener: "192.168.1.2", peer: "192.168.1.3").status == 403,
                   "LAN with zero dashboard keys stays closed with the Tailscale requirement on")
    defaults.set(false, forKey: "webDashboardRequireKeyOnTailscale")
    listenerExpect(response().status == 200, "revoking every dashboard key does not revoke keyless Tailscale")
    listenerExpect(response(listener: "127.0.0.1", peer: "127.0.0.1").accessOutcome == .sameMac,
                   "loopback remains same-Mac access")
    listenerExpect(response(listener: "127.0.0.1", peer: "127.0.0.1", localKey: true).status == 303,
                   "loopback's own key requirement is unchanged")

    // Tailscale Serve (HTTPS for the phone app) proxies from loopback with the
    // MagicDNS Host. It is judged as Tailscale, never as this Mac.
    func serve(_ path: String = "/", host: String = "office-mac.tail1234.ts.net:8445", extra: String = "",
               localKey: Bool = false, method: String = "GET", body: String = "") -> DashboardLocalHTTP.Response {
        var head = "\(method) \(path) HTTP/1.1\r\nHost: \(host)" + extra
        if method == "POST" { head += "\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: \(body.utf8.count)" }
        return DashboardLocalHTTP.respond(to: Data(head.utf8), peerIsLoopback: true,
            listenerAddress: "127.0.0.1", peerAddress: "127.0.0.1", network: DashboardNetworkSettings(defaults: defaults), port: 18077,
            keyAccess: DashboardKeyAccess(store: store, sessions: DashboardAccessSessions(), requireKeyOnThisMac: localKey),
            requestBody: Data(body.utf8),
            page: { _ in Data("page".utf8) }, blobAsset: { _ in nil }, legacyState: { nil })
    }
    for host in ["office-mac.tail1234.ts.net:8445", "OFFICE-MAC.tail1234.ts.net", "a.b.ts.net:443"] {
        listenerExpect(DashboardLocalHTTP.isTailscaleServeHost(host), "MagicDNS host \(host)")
    }
    for host in ["127.0.0.1:18077", "localhost:18077", "ts.net", "x.ts.net", "evil.ts.net.example", "a.b.ts.net:0",
                 "a.b.ts.net:99999", "a.b.ts.net:", "-a.b.ts.net", "a..ts.net", "a_b.c.ts.net", "a.b.ts.net:80x"] {
        listenerExpect(!DashboardLocalHTTP.isTailscaleServeHost(host), "not a MagicDNS host: \(host)")
    }
    let served = serve()
    listenerExpect(served.status == 200 && served.accessOutcome == .keyless,
                   "keyless Tailscale serves the phone app through Tailscale Serve")
    listenerExpect(serve("/pwa/manifest.webmanifest").status == 200, "the PWA manifest is served through Tailscale Serve")
    listenerExpect(serve(localKey: true).status == 200 && serve(localKey: true).accessOutcome == .keyless,
                   "Tailscale Serve follows the Tailscale rule, not this Mac's own key rule")
    defaults.set(false, forKey: DashboardNetworkSettings.tailscaleKey)
    listenerExpect(serve().status == 403, "Tailscale Serve is refused while Tailscale sharing is off")
    listenerExpect(response(listener: "127.0.0.1", peer: "127.0.0.1").status == 200,
                   "plain loopback still works with Tailscale sharing off")
    defaults.set(true, forKey: DashboardNetworkSettings.tailscaleKey)
    defaults.set(true, forKey: "webDashboardRequireKeyOnTailscale")
    listenerExpect(serve().status == 403, "key-required Tailscale with no dashboard key closes Tailscale Serve")
    let phone2 = try! store.create(name: "phone2", scopes: [.dashboard], expiresAt: nil)
    let signIn = serve()
    listenerExpect(signIn.status == 303 && signIn.additionalHeaders.contains { $0 == ("Location", "/login") },
                   "key-required Tailscale Serve sends a loopback-proxied visitor to sign-in, never same-Mac access")
    listenerExpect(serve("/login").status == 200, "the sign-in page is served through Tailscale Serve")
    let posted = serve("/login", extra: "\r\nOrigin: https://office-mac.tail1234.ts.net:8445", method: "POST",
                       body: "token=" + (phone2.secret.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""))
    listenerExpect(posted.status == 303 && posted.accessOutcome == .key, "HTTPS sign-in works through Tailscale Serve")
    let plainOrigin = serve("/login", extra: "\r\nOrigin: http://office-mac.tail1234.ts.net:8445", method: "POST",
                            body: "token=" + (phone2.secret.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""))
    listenerExpect(plainOrigin.status == 403, "a non-HTTPS origin cannot sign in through Tailscale Serve")
    try! store.revoke(name: "phone2")
    defaults.set(false, forKey: "webDashboardRequireKeyOnTailscale")
}

private func testDashboardRemoteKeyPolicy() {
    let root = listenerScratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let clock = ListenerClock()
    let store = makeStore(root, clock: clock)
    let sessions = DashboardAccessSessions()
    func keys(requireKey: Bool = false) -> DashboardKeyAccess {
        DashboardKeyAccess(store: store, sessions: sessions, requireKeyOnThisMac: requireKey, backoff: DashboardLoginBackoff())
    }
    func remote(_ path: String, method: String = "GET", listener: String = "192.168.1.3", peer: String = "192.168.1.4",
                network: DashboardNetworkSettings = .init(lan: true, tailscale: true, requireKeyOnLAN: true, requireKeyOnTailscale: true), port: UInt16 = DashboardLocalHTTP.port,
                host: String? = nil, key: String? = nil, cookie: String? = nil, form: String? = nil,
                access: DashboardKeyAccess? = nil) -> DashboardLocalHTTP.Response {
        let authority = host ?? DashboardLocalHTTP.authority(listener, port: port)
        let request = dashboardRequest(path, method: method, authority: authority, key: key, cookie: cookie, form: form)
        let head = String(request[..<request.range(of: "\r\n\r\n")!.lowerBound])
        return DashboardLocalHTTP.respond(to: Data(head.utf8), peerIsLoopback: false, listenerAddress: listener,
            peerAddress: peer, network: network, port: port, keyAccess: access ?? keys(),
            requestBody: Data((form ?? "").utf8), page: { _ in Data("page".utf8) }, blobAsset: { _ in nil },
            legacyState: { nil })
    }

    // No key yet: a network address answers nothing, the sign-in page included.
    for path in ["/", "/login", "/api/state", "/blobworld/main.js"] {
        listenerExpect(remote(path).status == 403, "zero keys: \(path) is refused on a network address")
    }

    let phone = try! store.create(name: "phone", scopes: [.dashboard], expiresAt: nil)
    let laptop = try! store.create(name: "laptop", scopes: [.peer], expiresAt: nil)
    let tablet = try! store.create(name: "tablet", scopes: [.dashboard], expiresAt: clock.now.addingTimeInterval(600))
    let old = try! store.create(name: "old-phone", scopes: [.dashboard], expiresAt: nil)
    try! store.revoke(name: "old-phone")
    // Keeps the network address open while other keys are revoked or expire.
    _ = try! store.create(name: "spare", scopes: [.dashboard], expiresAt: nil)

    let page = remote("/")
    listenerExpect(page.status == 303 && page.additionalHeaders.contains { $0 == ("Location", "/login") }
                   && page.accessOutcome == .missing, "no credential: the page sends the browser to /login")
    listenerExpect(remote("/api/state").status == 403, "no credential: data is refused")
    let form = remote("/login")
    let formText = String(decoding: form.body, as: UTF8.self)
    listenerExpect(form.status == 200 && formText.contains("Access key") && formText.contains("name=\"token\"")
                   && formText.contains("type=\"password\"") && formText.contains("autocapitalize=\"off\"")
                   && formText.contains("autocorrect=\"off\"") && formText.contains("spellcheck=\"false\"")
                   && !formText.contains("Access token"),
                   "the sign-in form asks for an access key in a password field named token")

    // A key in an Authorization header, judged with the dashboard scope.
    let granted = remote("/", key: phone.secret)
    listenerExpect(granted.status == 200 && granted.accessOutcome == .key && granted.accessKeyName == "phone"
                   && granted.accessIdentity?.name == "phone", "a valid dashboard key is served and named")
    listenerExpect(remote("/", listener: "100.101.1.4", peer: "100.101.1.5", key: phone.secret).status == 200,
                   "the same key opens the Tailscale address")
    let wrong = remote("/api/state", key: freshSecret())
    listenerExpect(wrong.status == 403 && wrong.accessOutcome == .wrong && wrong.accessKeyName == nil,
                   "an unknown key is refused as wrong")
    let scope = remote("/api/state", key: laptop.secret)
    listenerExpect(scope.status == 403 && scope.accessOutcome == .wrongScope && scope.accessKeyName == "laptop",
                   "an Other Mac key does not open the dashboard")
    let revoked = remote("/api/state", key: old.secret)
    listenerExpect(revoked.status == 403 && revoked.accessOutcome == .revoked && revoked.accessKeyName == "old-phone",
                   "a revoked key is refused and named")
    listenerExpect(remote("/", key: freshSecret()).status == 303, "a wrong key on the page still points at /login")

    // Sign-in: a per-key session bound to the network it arrived on.
    let refusedLogin = remote("/login", method: "POST", form: "token=" + freshSecret())
    listenerExpect(refusedLogin.status == 403 && refusedLogin.accessOutcome == .wrong, "a wrong key cannot sign in")
    let login = remote("/login", method: "POST", form: "token=" + phone.secret)
    let setCookie = login.additionalHeaders.first { $0.0 == "Set-Cookie" }?.1 ?? ""
    let cookie = setCookie.split(separator: ";").first.map(String.init) ?? ""
    listenerExpect(login.status == 303 && login.accessOutcome == .key && login.accessKeyName == "phone"
                   && setCookie.hasSuffix("; HttpOnly; SameSite=Strict; Path=/") && cookie.hasPrefix("visualizer_dashboard="),
                   "a valid key signs in with the unchanged cookie")
    listenerExpect(!login.bytes.contains(Data(phone.secret.utf8)), "the key never comes back in the answer")
    let spaced = remote("/login", method: "POST", form: "token=+" + phone.secret + "+")
    listenerExpect(spaced.status == 303, "a pasted base64 key accepts surrounding spaces")
    let changedCase = remote("/login", method: "POST", form: "token=" + phone.secret.uppercased())
    listenerExpect(changedCase.status == 403, "a base64 key is case-sensitive")
    let session = remote("/", cookie: cookie)
    listenerExpect(session.status == 200 && session.accessOutcome == .session && session.accessKeyName == "phone",
                   "the session cookie opens the page and names its key")
    listenerExpect(remote("/", listener: "100.101.1.4", peer: "100.101.1.5", cookie: cookie).status == 303,
                   "a local-network session does not open the Tailscale address")
    listenerExpect(remote("/", cookie: "visualizer_dashboard=" + String(repeating: "ab", count: 32)).accessOutcome == .missing,
                   "a cookie this listener never issued reads as no key")

    // Revoking the key ends its session at the next request.
    try! store.revoke(name: "phone")
    let ended = remote("/", cookie: cookie)
    listenerExpect(ended.status == 303 && ended.accessOutcome == .revoked && ended.accessKeyName == "phone",
                   "a revoked key's session is refused")
    listenerExpect(remote("/", cookie: cookie).accessOutcome == .missing, "and the session is gone afterwards")

    // Expiry is judged per request too.
    let tabletLogin = remote("/login", method: "POST", form: "token=" + tablet.secret)
    let tabletCookie = (tabletLogin.additionalHeaders.first { $0.0 == "Set-Cookie" }?.1 ?? "")
        .split(separator: ";").first.map(String.init) ?? ""
    listenerExpect(remote("/", cookie: tabletCookie).status == 200, "a key valid now signs in")
    clock.advance(601)
    let expiredSession = remote("/", cookie: tabletCookie)
    listenerExpect(expiredSession.status == 303 && expiredSession.accessOutcome == .expired
                   && expiredSession.accessKeyName == "tablet", "an expired key's session is refused")
    listenerExpect(remote("/api/state", key: tablet.secret).accessOutcome == .expired, "an expired key is refused")
    try! store.revoke(name: "spare")
    listenerExpect(remote("/").status == 403 && remote("/login").status == 403,
                   "with no valid dashboard key left, the network address answers nothing")

    // An imported 1.3.26 token signs in at /login but gets no header door.
    let legacyToken = "an-old-shared-dashboard-token"
    listenerExpect((try? store.importLegacy(token: legacyToken, kind: .dashboard)) == true, "the old token imports once")
    let legacyLogin = remote("/login", method: "POST", form: "token=" + legacyToken.replacingOccurrences(of: "-", with: "%2D"))
    listenerExpect(legacyLogin.status == 303 && legacyLogin.accessKeyName == AccessKeyStore.legacyDashboardKeyName,
                   "the imported token still signs in")
    let legacyHeader = remote("/api/state", key: legacyToken)
    listenerExpect(legacyHeader.status == 403 && legacyHeader.accessOutcome == .wrong,
                   "the imported token is never accepted in an Authorization header")

    // The listener's own port is the only one its Host may name.
    let fresh = try! store.create(name: "fresh", scopes: [.dashboard], expiresAt: nil)
    listenerExpect(remote("/", port: 18077, key: fresh.secret).status == 200, "an injected port is the port Host must name")
    listenerExpect(remote("/", port: 18077, host: "192.168.1.3:8077", key: fresh.secret).status == 403,
                   "the default port is refused when another port was injected")

    // Loopback: this Mac needs no key unless it asks itself for one.
    func local(_ path: String, port: UInt16 = DashboardLocalHTTP.port, host: String? = nil, key: String? = nil,
               cookie: String? = nil, form: String? = nil, requireKey: Bool) -> DashboardLocalHTTP.Response {
        let authority = host ?? "127.0.0.1:\(port)"
        let request = dashboardRequest(path, method: form == nil ? "GET" : "POST", authority: authority, key: key, cookie: cookie, form: form)
        let head = String(request[..<request.range(of: "\r\n\r\n")!.lowerBound])
        return DashboardLocalHTTP.respond(to: Data(head.utf8), peerIsLoopback: true, listenerAddress: "127.0.0.1",
            peerAddress: "127.0.0.1", port: port, keyAccess: keys(requireKey: requireKey),
            requestBody: Data((form ?? "").utf8), page: { _ in Data("page".utf8) }, blobAsset: { _ in nil }, legacyState: { nil })
    }
    let sameMac = local("/", requireKey: false)
    listenerExpect(sameMac.status == 200 && sameMac.accessOutcome == .sameMac, "this Mac needs no key by default")
    let ignored = local("/", key: freshSecret(), requireKey: false)
    listenerExpect(ignored.status == 200 && ignored.accessOutcome == .sameMac,
                   "without the requirement a credential sent from this Mac is ignored, never a reason to refuse")
    listenerExpect(local("/login", requireKey: false).status == 404, "this Mac has no sign-in page unless it asks for a key")
    listenerExpect(local("/", requireKey: true).status == 303, "asking itself for a key, loopback behaves like a network address")
    listenerExpect(local("/", key: fresh.secret, requireKey: true).accessOutcome == .key, "and accepts a key")
    listenerExpect(local("/", port: 18077, requireKey: false).status == 200, "an injected loopback port answers its own Host")
    listenerExpect(local("/", port: 18077, host: "localhost:18077", requireKey: false).status == 200,
                   "localhost with the injected port is this Mac")
    listenerExpect(local("/", port: 18077, host: "127.0.0.1:8077", requireKey: false).status == 403,
                   "the default port is refused when another port was injected")
}

private func testDashboardSignInAndHeaderBackoff() {
    let root = listenerScratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let clock = ListenerClock()
    let store = makeStore(root, clock: clock)
    let phone = try! store.create(name: "phone", scopes: [.dashboard], expiresAt: nil)
    func respond(_ backoff: DashboardLoginBackoff, peer: String = "192.168.1.4", key: String? = nil,
                 form: String? = nil, path: String = "/api/state") -> DashboardLocalHTTP.Response {
        let request = dashboardRequest(form == nil ? path : "/login", method: form == nil ? "GET" : "POST",
                                       authority: "192.168.1.3:8077", key: key, form: form)
        let head = String(request[..<request.range(of: "\r\n\r\n")!.lowerBound])
        return DashboardLocalHTTP.respond(to: Data(head.utf8), peerIsLoopback: false, listenerAddress: "192.168.1.3",
            peerAddress: peer, network: .init(lan: true, requireKeyOnLAN: true),
            keyAccess: DashboardKeyAccess(store: store, sessions: DashboardAccessSessions(), requireKeyOnThisMac: false,
                                          backoff: backoff),
            requestBody: Data((form ?? "").utf8), page: { _ in Data("page".utf8) }, blobAsset: { _ in nil }, legacyState: { nil })
    }

    let signIn = DashboardLoginBackoff()
    for attempt in 1...5 {
        listenerExpect(respond(signIn, form: "token=" + freshSecret()).status == 403, "failed sign-in \(attempt) is refused")
    }
    let held = respond(signIn, form: "token=" + phone.secret)
    listenerExpect(held.status == 429 && held.accessOutcome == nil,
                   "after five failures even the right key waits, and nothing is judged")
    listenerExpect(respond(signIn, peer: "192.168.1.9", form: "token=" + phone.secret).status == 303,
                   "another address is not held back")

    let header = DashboardLoginBackoff()
    for attempt in 1...5 {
        listenerExpect(respond(header, key: freshSecret()).status == 403, "wrong header key \(attempt) is refused")
    }
    listenerExpect(respond(header, key: phone.secret).status == 429, "header keys share the sign-in throttle")

    let missing = DashboardLoginBackoff()
    for _ in 0..<12 { _ = respond(missing) }
    listenerExpect(respond(missing, key: phone.secret, path: "/").status == 200,
                   "requests with no credential never count toward the throttle")
    let recovered = DashboardLoginBackoff()
    for _ in 1...4 { _ = respond(recovered, key: freshSecret()) }
    listenerExpect(respond(recovered, key: phone.secret, path: "/").status == 200, "a grant before the threshold is served")
    for _ in 1...4 { _ = respond(recovered, key: freshSecret()) }
    listenerExpect(respond(recovered, key: phone.secret, path: "/").status == 200, "and a grant resets the failure count")

    // A guess is reserved before it is judged and counts as a failure until
    // it ends. Checking first and counting afterwards let every guess that
    // arrived together be judged before the first failure was counted.
    let judging = DashboardLoginBackoff()
    for guess in 1...5 {
        listenerExpect(judging.begin("192.168.1.4"), "guess \(guess), still being judged, holds a place")
    }
    listenerExpect(!judging.begin("192.168.1.4"), "a sixth guess gets no place while five are being judged")
    let waiting = respond(judging, key: phone.secret, path: "/")
    listenerExpect(waiting.status == 429 && waiting.accessOutcome == nil,
                   "with five guesses still being judged, the next request waits and nothing is judged")
    listenerExpect(respond(judging, peer: "192.168.1.9", key: phone.secret, path: "/").status == 200,
                   "another client is not held back")
    for _ in 1...5 { judging.abandoned("192.168.1.4") }
    listenerExpect(respond(judging, key: phone.secret, path: "/").status == 200,
                   "guesses that tested nothing free their places and count for nothing")
    let signInJudging = DashboardLoginBackoff()
    for _ in 1...5 { _ = signInJudging.begin("192.168.1.4") }
    listenerExpect(respond(signInJudging, form: "token=" + phone.secret).status == 429, "sign-in shares the reservation rule")

    // Sixteen wrong guesses at once (the listener's connection limit): only
    // the five a client may make one after another are judged.
    let parallel = DashboardLoginBackoff()
    let statuses = ListenerStatusBox()
    DispatchQueue.concurrentPerform(iterations: 16) { _ in
        statuses.append(respond(parallel, key: freshSecret()).status)
    }
    listenerExpect(statuses.count(of: 403) == 5 && statuses.count(of: 429) == 11,
                   "sixteen parallel guesses: five judged and refused, eleven held off (got \(statuses.all.sorted()))")

    // Every client counts by its FULL address. A tailnet hands all its
    // devices addresses inside one shared prefix, and a home LAN with ULA
    // addresses gives all its devices one /64: counting by /64 made one Pi
    // with a stale key lock every phone out, and let any client that signed
    // in clear an attacker's count.
    listenerExpect(DashboardLoginBackoff.clientKey("fd00::10") == DashboardLoginBackoff.clientKey("fd00:0:0:0::10")
                   && DashboardLoginBackoff.clientKey("FD00::10") == DashboardLoginBackoff.clientKey("fd00::10")
                   && DashboardLoginBackoff.clientKey("fd00::10") != DashboardLoginBackoff.clientKey("fd00::11"),
                   "one IPv6 address is one client however it is spelled; its neighbour in the /64 is another")
    listenerExpect(DashboardLoginBackoff.clientKey("192.168.1.4") == "192.168.1.4"
                   && DashboardLoginBackoff.clientKey("192.168.1.4") != DashboardLoginBackoff.clientKey("192.168.1.5")
                   && DashboardLoginBackoff.clientKey("::ffff:192.168.1.4") == "192.168.1.4",
                   "IPv4 counts by address, also when written in IPv6 form")
    func respondV6(_ backoff: DashboardLoginBackoff, listener: String, network: DashboardNetworkSettings,
                   peer: String, key: String? = nil, form: String? = nil, path: String = "/api/state") -> Int {
        let request = dashboardRequest(form == nil ? path : "/login", method: form == nil ? "GET" : "POST",
                                       authority: "[\(listener)]:8077", key: key, form: form)
        let head = String(request[..<request.range(of: "\r\n\r\n")!.lowerBound])
        return DashboardLocalHTTP.respond(to: Data(head.utf8), peerIsLoopback: false, listenerAddress: listener,
            peerAddress: peer, network: network,
            keyAccess: DashboardKeyAccess(store: store, sessions: DashboardAccessSessions(), requireKeyOnThisMac: false,
                                          backoff: backoff),
            requestBody: Data((form ?? "").utf8), page: { _ in Data("page".utf8) }, blobAsset: { _ in nil },
            legacyState: { nil }).status
    }
    let networks: [(name: String, listener: String, network: DashboardNetworkSettings, pi: String, phone: String,
                    attacker: String, friend: String)] = [
        ("Tailscale", "fd7a:115c:a1e0:ab12:4843:cd96:6258:b201", .init(tailscale: true, requireKeyOnTailscale: true),
         "fd7a:115c:a1e0:ab12:4843:cd96:6258:b240", "fd7a:115c:a1e0:ab12:4843:cd96:6258:b241",
         "fd7a:115c:a1e0::50", "fd7a:115c:a1e0::51"),
        ("ULA home network", "fd00::1", .init(lan: true, requireKeyOnLAN: true), "fd00::a", "fd00::b", "fd00::c", "fd00::d"),
    ]
    for net in networks {
        // A Pi whose key went stale keeps polling with it.
        let shared = DashboardLoginBackoff()
        for poll in 1...5 {
            listenerExpect(respondV6(shared, listener: net.listener, network: net.network, peer: net.pi,
                                     key: freshSecret()) == 403, "\(net.name): the Pi's stale key \(poll) is refused")
        }
        listenerExpect(respondV6(shared, listener: net.listener, network: net.network, peer: net.pi,
                                 key: phone.secret, path: "/") == 429, "\(net.name): the Pi itself is now held off")
        listenerExpect(respondV6(shared, listener: net.listener, network: net.network, peer: net.phone,
                                 key: phone.secret, path: "/") == 200,
                       "\(net.name): a phone next to the Pi is not locked out by the Pi's failures")
        listenerExpect(respondV6(shared, listener: net.listener, network: net.network, peer: net.phone,
                                 form: "token=" + phone.secret) == 303,
                       "\(net.name): and can still sign in")

        // A success clears only its own address.
        let separate = DashboardLoginBackoff()
        for guess in 1...4 {
            listenerExpect(respondV6(separate, listener: net.listener, network: net.network, peer: net.attacker,
                                     form: "token=" + freshSecret()) == 403, "\(net.name): wrong guess \(guess)")
        }
        listenerExpect(respondV6(separate, listener: net.listener, network: net.network, peer: net.friend,
                                 key: phone.secret, path: "/") == 200, "\(net.name): a neighbour's key is served")
        listenerExpect(respondV6(separate, listener: net.listener, network: net.network, peer: net.attacker,
                                 form: "token=" + freshSecret()) == 403, "\(net.name): wrong guess 5")
        listenerExpect(respondV6(separate, listener: net.listener, network: net.network, peer: net.attacker,
                                 form: "token=" + phone.secret) == 429,
                       "\(net.name): a neighbour signing in did not wipe the guesser's count")
    }
}

/// R2 (wave 4): a device on a home network can give itself any number of
/// addresses inside its /64, and each new address got its own five guesses —
/// unlimited guessing at the sign-in page (the imported legacy dashboard token
/// may be short). Outside Tailscale, the /64 is watched too; one stale Pi
/// still never locks a phone out, and a success never clears the hold.
private func testDashboardBackoffWatchesRotatingIPv6() {
    let root = listenerScratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeStore(root, clock: ListenerClock())
    let phone = try! store.create(name: "phone", scopes: [.dashboard], expiresAt: nil)
    func respond(_ backoff: DashboardLoginBackoff, listener: String, network: DashboardNetworkSettings,
                 peer: String, key: String? = nil, form: String? = nil, path: String = "/api/state") -> Int {
        let authority = listener.contains(":") ? "[\(listener)]:8077" : "\(listener):8077"
        let request = dashboardRequest(form == nil ? path : "/login", method: form == nil ? "GET" : "POST",
                                       authority: authority, key: key, form: form)
        let head = String(request[..<request.range(of: "\r\n\r\n")!.lowerBound])
        return DashboardLocalHTTP.respond(to: Data(head.utf8), peerIsLoopback: false, listenerAddress: listener,
            peerAddress: peer, network: network,
            keyAccess: DashboardKeyAccess(store: store, sessions: DashboardAccessSessions(), requireKeyOnThisMac: false,
                                          backoff: backoff),
            requestBody: Data((form ?? "").utf8), page: { _ in Data("page".utf8) }, blobAsset: { _ in nil },
            legacyState: { nil }).status
    }

    // Which clients share a /64 that is watched.
    listenerExpect(DashboardLoginBackoff.subnetKey("fd00::a") == DashboardLoginBackoff.subnetKey("fd00:0:0:0:ffff::b")
                   && DashboardLoginBackoff.subnetKey("fd00::a") != nil
                   && DashboardLoginBackoff.subnetKey("fd00::a") != DashboardLoginBackoff.subnetKey("fd00:0:0:1::a"),
                   "a ULA /64 is one watched prefix; the next /64 is another")
    for client in ["fd7a:115c:a1e0:ab12:4843:cd96:6258:b240", "fd7a:115c:a1e0::50", "192.168.1.4", "::ffff:192.168.1.4",
                   "100.101.102.103", "not an address"] {
        listenerExpect(DashboardLoginBackoff.subnetKey(client) == nil, "\(client) counts by its address alone")
    }

    // Ten rotating addresses in one ULA /64, five wrong sign-ins each: the
    // first four are judged (and each held off after its fifth); from the
    // fifth address on, every guess waits and nothing is judged.
    let rotating = DashboardLoginBackoff()
    for index in 1...10 {
        let address = String(format: "fd00::%x:%x", 0x4000 + index * 37, 0x1000 + index * 101)
        for guess in 1...5 {
            let status = respond(rotating, listener: "fd00::1", network: .init(lan: true, requireKeyOnLAN: true), peer: address,
                                 form: "token=" + freshSecret())
            let expected = index <= DashboardLoginBackoff.subnetLockouts ? 403 : 429
            listenerExpect(status == expected,
                           "rotating address \(index), wrong guess \(guess): \(expected) (got \(status))")
        }
    }
    listenerExpect(respond(rotating, listener: "fd00::1", network: .init(lan: true, requireKeyOnLAN: true), peer: "fd00::77",
                           form: "token=" + phone.secret) == 429,
                   "while the /64 is held off, even the right key from a new address there waits")
    listenerExpect(respond(rotating, listener: "fd00::1", network: .init(lan: true, requireKeyOnLAN: true), peer: "fd00:0:0:1::77",
                           form: "token=" + phone.secret) == 303, "the next /64 is not held off")
    listenerExpect(respond(rotating, listener: "192.168.1.3", network: .init(lan: true, requireKeyOnLAN: true), peer: "192.168.1.77",
                           form: "token=" + phone.secret) == 303, "nor an IPv4 client")

    // Round robin: the same guesses spread one or two per address trip it
    // just as soon (twenty failures), not after five per address.
    let roundRobin = DashboardLoginBackoff()
    var judged = 0
    for _ in 1...3 {
        for index in 1...30 {
            let status = respond(roundRobin, listener: "fd00::1", network: .init(lan: true, requireKeyOnLAN: true),
                                 peer: "fd00::\(String(0x2000 + index, radix: 16))", form: "token=" + freshSecret())
            if status == 403 { judged += 1 } else { listenerExpect(status == 429, "a held-off guess waits (got \(status))") }
        }
    }
    listenerExpect(judged == DashboardLoginBackoff.subnetLockouts * 5,
                   "ninety guesses over thirty addresses: twenty judged, then the /64 waits (judged \(judged))")

    // Tailscale addresses cannot rotate: ten of them, five wrong guesses
    // each, every guess judged.
    let tailnet = DashboardLoginBackoff()
    for index in 1...10 {
        for guess in 1...5 {
            let status = respond(tailnet, listener: "fd7a:115c:a1e0::1", network: .init(tailscale: true, requireKeyOnTailscale: true),
                                 peer: "fd7a:115c:a1e0::\(String(0x100 + index, radix: 16))", form: "token=" + freshSecret())
            listenerExpect(status == 403, "Tailscale peer \(index), guess \(guess) is judged (got \(status))")
        }
    }
    listenerExpect(respond(tailnet, listener: "fd7a:115c:a1e0::1", network: .init(tailscale: true, requireKeyOnTailscale: true),
                           peer: "fd7a:115c:a1e0::999", key: phone.secret, path: "/") == 200,
                   "and another Tailscale peer is served")

    // One stale Pi (or three) on a ULA /64, polling for hours: the phone
    // next to it is never held off.
    let home = DashboardLoginBackoff()
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    let pis = ["fd00::31", "fd00::32", "fd00::33"]
    var moment = start
    while moment < start.addingTimeInterval(6 * 3600) {
        for pi in pis where home.begin(pi, at: moment) { home.failed(pi, at: moment) }
        listenerExpect(home.allowed("fd00::40", at: moment), "a phone next to three stale Pis is never held off")
        moment.addTimeInterval(15)
    }

    // A success clears only its own address — never the /64's count or hold.
    let hold = DashboardLoginBackoff()
    for index in 1...DashboardLoginBackoff.subnetLockouts {
        for _ in 1...5 {
            let attacker = "fd00::\(String(0x600 + index, radix: 16))"
            listenerExpect(hold.begin(attacker, at: start), "attacker \(index) guesses")
            hold.failed(attacker, at: start)
        }
    }
    listenerExpect(!hold.allowed("fd00::50", at: start.addingTimeInterval(29)),
                   "the /64 is held off for 30 seconds, a neighbour too")
    // After the first hold, the /64 gets one guess at a time. The neighbour
    // signs in with the right key...
    let later = start.addingTimeInterval(31)
    listenerExpect(hold.begin("fd00::50", at: later), "after 30 seconds the neighbour may guess")
    listenerExpect(!hold.begin("fd00::51", at: later), "one guess at a time from a /64 that tripped")
    hold.succeeded("fd00::50")
    // ...which clears the neighbour's own address, not the attackers' count:
    // the next failure trips the /64 again, and for longer.
    listenerExpect(hold.begin("fd00::52", at: later), "the next guess")
    hold.failed("fd00::52", at: later)
    listenerExpect(!hold.allowed("fd00::50", at: later.addingTimeInterval(31)),
                   "one more failure holds the /64 off again, longer than 30 seconds: the success reset nothing")
    listenerExpect(hold.allowed("fd00::50", at: later.addingTimeInterval(61)), "60 seconds the second time")
    // Thirty quiet minutes later the /64 has forgotten.
    let quiet = later.addingTimeInterval(1800 + 61)
    for index in 1...4 {
        listenerExpect(hold.begin("fd00::\(String(0x700 + index, radix: 16))", at: quiet),
                       "after half an hour without guesses, new addresses guess freely (\(index))")
    }
}

/// W5-4 (wave 5): the /64 hold is for guesses — sign-ins and `Authorization`
/// headers. A browser that already signed in carries a session cookie, and
/// no hold ever blocks it: not while its /64 is held off, not after it moved
/// to a new privacy address in that /64, not even from an address held off
/// itself. Its requests also never clear the hold for the guessers.
private func testDashboardSignedInBrowserIsNeverHeldOff() {
    let root = listenerScratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = makeStore(root, clock: ListenerClock())
    let phone = try! store.create(name: "phone", scopes: [.dashboard], expiresAt: nil)
    let tablet = try! store.create(name: "tablet", scopes: [.dashboard], expiresAt: nil)
    let sessions = DashboardAccessSessions()
    let backoff = DashboardLoginBackoff()
    func respond(peer: String, path: String = "/api/state", key: String? = nil, cookie: String? = nil,
                 form: String? = nil) -> DashboardLocalHTTP.Response {
        let request = dashboardRequest(form == nil ? path : "/login", method: form == nil ? "GET" : "POST",
                                       authority: "[fd00::1]:8077", key: key, cookie: cookie, form: form)
        let head = String(request[..<request.range(of: "\r\n\r\n")!.lowerBound])
        return DashboardLocalHTTP.respond(to: Data(head.utf8), peerIsLoopback: false, listenerAddress: "fd00::1",
            peerAddress: peer, network: .init(lan: true, requireKeyOnLAN: true),
            keyAccess: DashboardKeyAccess(store: store, sessions: sessions, requireKeyOnThisMac: false, backoff: backoff),
            requestBody: Data((form ?? "").utf8), page: { _ in Data("page".utf8) }, blobAsset: { _ in nil },
            legacyState: { nil },
            stateSnapshot: { .data(Data(#"{"schemaVersion":1,"machineName":"This Mac","generatedAt":"2999-01-02T00:00:00Z","sessions":[]}"#.utf8)) })
    }
    func cookie(_ login: DashboardLocalHTTP.Response) -> String {
        let header = login.additionalHeaders.first { $0.0 == "Set-Cookie" }?.1 ?? ""
        return header.split(separator: ";").first.map(String.init) ?? ""
    }

    // The phone and the tablet sign in on a ULA home network (one /64).
    let phoneLogin = respond(peer: "fd00::b", form: "token=" + phone.secret)
    let tabletLogin = respond(peer: "fd00::e", form: "token=" + tablet.secret)
    listenerExpect(phoneLogin.status == 303 && tabletLogin.status == 303, "both sign in")
    let phoneCookie = cookie(phoneLogin)
    let tabletCookie = cookie(tabletLogin)

    // Then four rotating addresses in that /64 guess five times each: the
    // whole /64 is held off.
    for index in 1...DashboardLoginBackoff.subnetLockouts {
        for _ in 1...5 {
            _ = respond(peer: "fd00::\(String(0x900 + index, radix: 16))", form: "token=" + freshSecret())
        }
    }
    let attacker = "fd00::\(String(0x901, radix: 16))"
    listenerExpect(respond(peer: "fd00::77", form: "token=" + phone.secret).status == 429
                   && respond(peer: "fd00::77", key: phone.secret).status == 429
                   && !backoff.allowed("fd00::b") && !backoff.allowed(attacker),
                   "the /64 is held off: a new sign-in or a key in a header from it waits")

    // The signed-in browsers are served all the same.
    for (name, peer, browser) in [("the phone", "fd00::b", phoneCookie), ("the tablet", "fd00::e", tabletCookie),
                                  ("the phone on a new privacy address", "fd00::c0de", phoneCookie),
                                  ("a signed-in browser at an address held off itself", attacker, tabletCookie)] {
        for path in ["/api/state", "/"] {
            let answer = respond(peer: peer, path: path, cookie: browser)
            listenerExpect(answer.status == 200 && answer.accessOutcome == .session,
                           "\(name): \(path) is served with its session cookie while the /64 is held off (got \(answer.status))")
        }
    }

    // Serving them changed nothing for the guessers.
    listenerExpect(respond(peer: "fd00::78", form: "token=" + phone.secret).status == 429 && !backoff.allowed(attacker),
                   "a signed-in browser's requests never clear the hold")
    // A cookie that is no session is no key: refused as before, not held.
    let stale = respond(peer: "fd00::b", cookie: "visualizer_dashboard=" + String(repeating: "ab", count: 32))
    listenerExpect(stale.status == 403 && stale.accessOutcome == .missing, "a cookie this listener never issued opens nothing")
    // A session whose key was revoked is refused at its next request.
    try! store.revoke(name: "tablet")
    let ended = respond(peer: "fd00::e", cookie: tabletCookie)
    listenerExpect(ended.status == 403 && ended.accessOutcome == .revoked, "a revoked key's session is refused, not held")
}

/// Statuses collected from parallel requests.
private final class ListenerStatusBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int] = []
    func append(_ status: Int) { lock.lock(); items.append(status); lock.unlock() }
    var all: [Int] { lock.lock(); defer { lock.unlock() }; return items }
    func count(of status: Int) -> Int { all.filter { $0 == status }.count }
}

private func testDashboardRealListenerKeys() {
    inListenerScratch { root in
        let clock = ListenerClock()
        let store = makeStore(root, clock: clock)
        let logURL = root.appendingPathComponent("access-log/events.json")
        let log = ServerAccessLog(url: logURL)
        // Cancels the log's delayed write, which would otherwise recreate the
        // folder after it is removed.
        defer { log.clear() }
        let pageFolder = root.appendingPathComponent("page", isDirectory: true)
        try? FileManager.default.createDirectory(at: pageFolder, withIntermediateDirectories: true)
        try? Data("dashboard-page".utf8).write(to: pageFolder.appendingPathComponent("index.html"))
        let requirement = LocalKeyRequirement(false)
        var rebinds = 0
        let server = DashboardLocalHTTPServer(onAddressesChanged: { rebinds += 1 }, port: 0, keyStore: store,
            requireKeyOnThisMac: requirement.reader,
            statePath: root.appendingPathComponent("state.json"),
            usagePath: root.appendingPathComponent("usage-summary.json"),
            historyPath: root.appendingPathComponent("usage-history.json"),
            page: pageFolder.appendingPathComponent("index.html"), blobRoot: nil,
            accessLog: log, interfaceAddresses: { [] })
        defer { server.stop() }
        listenerExpect(server.start() == .ready, "the dashboard starts on an ephemeral port")
        guard let port = server.boundPort, port != 0 else {
            listenerExpect(false, "the kernel-chosen port is reported")
            return store
        }
        listenerExpect(port != DashboardLocalHTTP.port && rebinds >= 1, "a test never takes 8077, and starting rebinds once")
        let authority = "127.0.0.1:\(port)"
        func get(_ path: String, key: String? = nil, cookie: String? = nil) -> ListenerReply? {
            listenerHTTP(dashboardRequest(path, authority: authority, key: key, cookie: cookie), port: port)
        }

        // Same-Mac default: no key needed, and IPv6 loopback shares the port.
        listenerExpect(get("/")?.status == 200 && get("/")?.text == "dashboard-page", "this Mac reads its dashboard without a key")
        listenerExpect(listenerHTTP(dashboardRequest("/", authority: "[::1]:\(port)"), host: "::1", port: port)?.status == 200,
                       "::1 listens on the same kernel-chosen port")
        listenerExpect(get("/", key: freshSecret())?.status == 200, "a credential this Mac does not need is ignored")

        // "Require a key from this Mac too": the full set of outcomes.
        let phone = try! store.create(name: "phone", scopes: [.dashboard], expiresAt: nil)
        let laptop = try! store.create(name: "laptop", scopes: [.peer], expiresAt: nil)
        let tablet = try! store.create(name: "tablet", scopes: [.dashboard], expiresAt: clock.now.addingTimeInterval(60))
        let old = try! store.create(name: "old-phone", scopes: [.dashboard], expiresAt: nil)
        try! store.revoke(name: "old-phone")
        clock.advance(120)
        requirement.isOn = true
        let none = get("/")
        listenerExpect(none?.status == 303 && none?.header("location") == "/login", "no key: sent to sign in")
        listenerExpect(get("/api/state")?.status == 403, "no key: data refused")
        listenerExpect(get("/api/state", key: freshSecret())?.status == 403, "wrong key refused")
        listenerExpect(get("/api/state", key: tablet.secret)?.status == 403, "expired key refused")
        listenerExpect(get("/api/state", key: old.secret)?.status == 403, "revoked key refused")
        listenerExpect(get("/api/state", key: laptop.secret)?.status == 403, "a key for another listener refused")
        let valid = get("/", key: phone.secret)
        listenerExpect(valid?.status == 200 && valid?.text == "dashboard-page", "a valid dashboard key is served")
        listenerExpect(get("/api/state", key: phone.secret)?.status == 404, "and reaches the data routes (no export yet: 404)")

        // Sign in over the socket, then revoke: the session ends at once.
        let form = "token=" + phone.secret
        func signIn() -> String? {
            let login = listenerHTTP(dashboardRequest("/login", method: "POST", authority: authority, form: form), port: port)
            return login?.status == 303 ? login?.sessionCookie : nil
        }
        guard let firstCookie = signIn() else {
            listenerExpect(false, "a valid key signs in over the socket")
            return store
        }
        listenerExpect(server.sessionCount == 1 && get("/", cookie: firstCookie)?.status == 200, "the session cookie opens the page")

        // A session belongs to the network settings it was issued under:
        // changing them ends every session; re-applying the same ones does not.
        server.update(network: DashboardNetworkSettings())
        listenerExpect(server.sessionCount == 1 && get("/", cookie: firstCookie)?.status == 200,
                       "unchanged network settings keep the sessions")
        server.update(network: DashboardNetworkSettings(lan: true, requireKeyOnLAN: true))
        listenerExpect(server.sessionCount == 0, "changing the network settings ends every sign-in session")
        let afterChange = get("/", cookie: firstCookie)
        listenerExpect(afterChange?.status == 303 && afterChange?.header("location") == "/login",
                       "and the old cookie is sent back to sign in")
        guard let cookie = signIn() else {
            listenerExpect(false, "the key signs in again after the change")
            return store
        }
        listenerExpect(server.sessionCount == 1 && get("/", cookie: cookie)?.status == 200, "a new session works")
        try! store.revoke(name: "phone")
        listenerExpect(get("/", cookie: cookie)?.status == 303, "after the revoke the session is refused")
        listenerExpect(get("/", key: phone.secret)?.status == 303, "and so is the key itself")

        // The access log names keys and outcomes and never holds a secret.
        let (text, events) = persistedLog(log, logURL)
        listenerExpect(hasEvent(events, listener: "dashboard", key: nil, auth: "same_mac", status: 200), "same-Mac reads are logged")
        listenerExpect(hasEvent(events, listener: "dashboard", key: nil, auth: "missing"), "a missing key is logged")
        listenerExpect(hasEvent(events, listener: "dashboard", key: nil, auth: "wrong", status: 403), "a wrong key is logged")
        listenerExpect(hasEvent(events, listener: "dashboard", key: "tablet", auth: "expired"), "an expired key is logged by name")
        listenerExpect(hasEvent(events, listener: "dashboard", key: "old-phone", auth: "revoked"), "a revoked key is logged by name")
        listenerExpect(hasEvent(events, listener: "dashboard", key: "laptop", auth: "wrong_scope"), "a wrong-scope key is logged by name")
        listenerExpect(hasEvent(events, listener: "dashboard", key: "phone", auth: "key", status: 200), "a granted key is logged by name")
        listenerExpect(hasEvent(events, listener: "dashboard", key: "phone", auth: "session", status: 200), "a session is logged by key name")
        listenerExpect(hasEvent(events, listener: "dashboard", key: "phone", auth: "revoked", status: 303),
                       "the refused session after the revoke is logged")
        for secret in [phone, laptop, tablet, old].map(\.secret) {
            for spelling in spellings(secret) {
                listenerExpect(!text.contains(spelling), "the persisted access log never holds a key")
            }
        }
        listenerExpect(!text.lowercased().contains("authorization") && !text.contains("visualizer_dashboard"),
                       "no header or cookie reaches the log")
        listenerExpect(store.list().first { $0.name == "laptop" }?.lastUsedAt == nil, "a refused key gets no last-use stamp")
        listenerExpect(store.list(includeRevoked: true).first { $0.name == "phone" }?.lastClientKind == "loopback",
                       "a granted key's last use is stamped with its network kind")
        server.stop()
        listenerExpect(server.status == .stopped && server.boundPort == nil && server.sessionCount == 0,
                       "stopping closes the listener and ends every session")
        listenerExpect(listenerHTTP(dashboardRequest("/", authority: authority), port: port) == nil, "nothing answers after stop")
        return store
    }
}

// MARK: - Other Mac

/// Pure isolated-key-store checks only; never starts a listener or reads a live key.
func runClaudePeerKeyRulesTests() { testPeerKeyRules() }

private func testPeerKeyRules() {
    let root = listenerScratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let clock = ListenerClock()
    let store = makeStore(root, clock: clock)
    let laptop = try! store.create(name: "laptop", scopes: [.peer], expiresAt: nil)
    let phone = try! store.create(name: "phone", scopes: [.dashboard], expiresAt: nil)
    func decide(_ headers: [String], listener: String = "100.64.0.2", requireKey: Bool = false) -> PeerServingRules.KeyDecision {
        PeerServingRules.authorizesKey(headers, listenerHost: listener, requireKeyOnThisMac: requireKey) {
            store.verify($0, scope: .peer)
        }
    }
    listenerExpect(PeerServingRules.keyHeader == "x-visualizer-peer-token", "the header name is unchanged for older Macs")
    let none = decide([])
    listenerExpect(!none.granted && none.outcome == .missing, "a Tailscale request with no key is refused")
    let granted = decide([laptop.secret])
    listenerExpect(granted.granted && granted.outcome == .key && granted.keyName == "laptop" && granted.identity?.name == "laptop",
                   "a peer key opens the Tailscale listener")
    listenerExpect(decide([laptop.secret], listener: "192.168.1.5").granted, "and the local-network listener")
    let scope = decide([phone.secret])
    listenerExpect(!scope.granted && scope.outcome == .wrongScope && scope.keyName == "phone",
                   "a dashboard key does not open the Other Mac listener")
    listenerExpect(decide([freshSecret()]).outcome == .wrong, "an unknown key is wrong")
    listenerExpect(decide([laptop.secret, laptop.secret]).outcome == .wrong, "two key headers are refused as ambiguous")
    let sameMac = decide([], listener: "127.0.0.1")
    listenerExpect(sameMac.granted && sameMac.outcome == .sameMac && sameMac.identity == nil, "this Mac reads itself without a key")
    listenerExpect(decide([freshSecret()], listener: "::1").outcome == .sameMac, "and a key it sends along is ignored")
    listenerExpect(decide([], listener: "127.0.0.1", requireKey: true).outcome == .missing,
                   "asking itself for a key, loopback needs one")
    listenerExpect(decide([laptop.secret], listener: "127.0.0.1", requireKey: true).granted, "and accepts one")
    listenerExpect(decide([laptop.secret], listener: "8.8.8.8").outcome == .missing, "a public listener address is never served")
    // The 1.3.26 shared-token rule is kept for its own checks.
    listenerExpect(PeerServingRules.authorizesToken(["shared-secret"], expected: "shared-secret", listenerHost: "192.168.1.5"),
                   "the legacy rule still answers")
}

private func testPeerRealListenerKeys() {
    inListenerScratch { root in
        let clock = ListenerClock()
        let store = makeStore(root, clock: clock)
        let statePath = root.appendingPathComponent("state.json")
        let privatePath = "/Users/" + "fixture/private-session"
        let state: [String: Any] = ["schemaVersion": 1, "generatedAt": "2026-10-03T00:00:00Z",
            "sessions": [["id": "fixture-codex", "provider": "codex", "displayName": "notes-app",
                          "status": "available", "operationalState": "free", "cwd": privatePath,
                          "children": [["id": "fixture-child", "provider": "codex",
                                        "displayName": privatePath, "status": "available", "children": []]]]]]
        try! JSONSerialization.data(withJSONObject: state).write(to: statePath)
        let logURL = root.appendingPathComponent("access-log/events.json")
        let log = ServerAccessLog(url: logURL)
        defer { log.clear() }
        let requirement = LocalKeyRequirement(false)
        let shareNames = LocalKeyRequirement(false)
        let server = PeerStateHTTPServer(port: 0, statePath: statePath, keyStore: store,
                                         requireKeyOnThisMac: requirement.reader,
                                         shareSessionNames: shareNames.reader, accessLog: log, interfaceAddresses: { [] })
        defer { server.stop() }
        var failed = false
        server.start(network: .init(), onReady: {}, onFailure: { _ in failed = true })
        guard !failed, let port = server.boundPort, port != 0 else {
            listenerExpect(false, "the Other Mac listener starts on an ephemeral port")
            return store
        }
        listenerExpect(port != UInt16(PeerRules.appStatePort), "a test never takes the Other Mac port")
        func get(_ key: String? = nil, host: String = "127.0.0.1") -> Int? {
            var request = "GET /api/state HTTP/1.1\r\nHost: \(DashboardLocalHTTP.authority(host, port: port))"
            if let key { request += "\r\nX-Visualizer-Peer-Token: \(key)" }
            return listenerHTTP(request + "\r\n\r\n", host: host, port: port)?.status
        }

        listenerExpect(get() == 200, "this Mac reads its own state without a key")
        listenerExpect(get(host: "::1") == 200, "on both loopback addresses")
        listenerExpect(get(freshSecret()) == 200, "a key this Mac does not need is ignored")

        func names() -> (root: String?, child: String?, text: String) {
            let request = "GET /api/state HTTP/1.1\r\nHost: \(DashboardLocalHTTP.authority("127.0.0.1", port: port))\r\n\r\n"
            guard let reply = listenerHTTP(request, host: "127.0.0.1", port: port), reply.status == 200,
                  let payload = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
                  let row = (payload["sessions"] as? [[String: Any]])?.first else {
                listenerExpect(false, "the real peer listener serves a valid projected session")
                return (nil, nil, "")
            }
            let child = (row["children"] as? [[String: Any]])?.first
            return (row["displayName"] as? String, child?["displayName"] as? String, reply.text)
        }
        listenerExpect(names().root == "Codex session", "names stay generic without explicit opt-in")
        let initialBinds = server.networkBindAttempts
        shareNames.isOn = true
        let shared = names()
        listenerExpect(shared.root == "notes-app", "the next request shares a safe opted-in session label")
        listenerExpect(shared.child == "Codex session" && !shared.text.contains(privatePath)
                       && !shared.text.contains("cwd"), "opt-in never exposes private paths or private fields")
        listenerExpect(server.boundPort == port && server.networkBindAttempts == initialBinds,
                       "sharing names changes projection only, not listener binds")
        shareNames.isOn = false
        listenerExpect(names().root == "Codex session", "turning opt-in off removes names without restart")

        let laptop = try! store.create(name: "laptop", scopes: [.peer], expiresAt: nil)
        let phone = try! store.create(name: "phone", scopes: [.dashboard], expiresAt: nil)
        let spare = try! store.create(name: "spare", scopes: [.peer], expiresAt: clock.now.addingTimeInterval(60))
        let gone = try! store.create(name: "gone", scopes: [.peer], expiresAt: nil)
        try! store.revoke(name: "gone")
        let legacyToken = "an-old-shared-peer-token-16"
        listenerExpect((try? store.importLegacy(token: legacyToken, kind: .peer)) == true, "the old shared token imports once")
        clock.advance(120)
        requirement.isOn = true
        listenerExpect(get() == 403, "no key refused")
        listenerExpect(get(freshSecret()) == 403, "wrong key refused")
        listenerExpect(get(spare.secret) == 403, "expired key refused")
        listenerExpect(get(gone.secret) == 403, "revoked key refused")
        listenerExpect(get(phone.secret) == 403, "a dashboard key refused")
        listenerExpect(get(laptop.secret) == 200, "a peer key is served")
        listenerExpect(get(legacyToken) == 200, "an older Mac sending the imported shared token keeps working")

        let (text, events) = persistedLog(log, logURL)
        listenerExpect(hasEvent(events, listener: "peer", key: nil, auth: "same_mac", status: 200), "same-Mac reads are logged")
        listenerExpect(hasEvent(events, listener: "peer", key: nil, auth: "missing", status: 403), "a missing key is logged")
        listenerExpect(hasEvent(events, listener: "peer", key: nil, auth: "wrong", status: 403), "a wrong key is logged")
        listenerExpect(hasEvent(events, listener: "peer", key: "spare", auth: "expired"), "an expired key is logged by name")
        listenerExpect(hasEvent(events, listener: "peer", key: "gone", auth: "revoked"), "a revoked key is logged by name")
        listenerExpect(hasEvent(events, listener: "peer", key: "phone", auth: "wrong_scope"), "a wrong-scope key is logged by name")
        listenerExpect(hasEvent(events, listener: "peer", key: "laptop", auth: "key", status: 200), "a granted key is logged by name")
        listenerExpect(hasEvent(events, listener: "peer", key: AccessKeyStore.legacyPeerKeyName, auth: "key", status: 200),
                       "the imported token is logged under its key name")
        for secret in [laptop, phone, spare, gone].map(\.secret) + [legacyToken] {
            for spelling in spellings(secret) {
                listenerExpect(!text.contains(spelling), "the persisted access log never holds a key")
            }
        }
        listenerExpect(!text.lowercased().contains("x-visualizer-peer-token"), "no header reaches the log")
        return store
    }
}

// MARK: - Network addresses follow the keys

private func testRemoteBindsFollowKeys() {
    // The pure rule: a switch alone opens nothing.
    let active: Set<String> = ["10.254.253.252", "100.100.254.253"]
    let both = DashboardNetworkSettings(lan: true, tailscale: true, requireKeyOnLAN: true, requireKeyOnTailscale: true)
    listenerExpect(both.authorizedAddresses(from: active, hasValidKey: false) == ["127.0.0.1", "::1"],
                   "no valid key: the dashboard stays on loopback")
    listenerExpect(both.authorizedAddresses(from: active, hasValidKey: true) == ["127.0.0.1", "::1", "10.254.253.252", "100.100.254.253"],
                   "a valid key opens every network whose switch is on")
    listenerExpect(DashboardNetworkSettings(lan: true, requireKeyOnLAN: true).authorizedAddresses(from: active, hasValidKey: true) == ["127.0.0.1", "::1", "10.254.253.252"],
                   "and only those")
    let peerBoth = PeerNetworkSettings(lan: true, tailscale: true, requireKeyOnLAN: true, requireKeyOnTailscale: true)
    listenerExpect(peerBoth.authorizedAddresses(from: active, hasValidKey: false) == ["127.0.0.1", "::1"]
                   && peerBoth.authorizedAddresses(from: active, hasValidKey: true).count == 4,
                   "the Other Mac listener follows the same rule")

    inListenerScratch(dashboardKeylessBindPolicy)
    inListenerScratch(listenersFollowKeys)
    inListenerScratch(listenersReportAnUnavailableKeyList)
}

/// The listeners, with an injected interface list. These literals are not
/// this Mac's, so a bind is attempted and refused by macOS: the attempt is
/// what shows the key opened the network, and nothing listens beyond
/// loopback. Both run on a private owner queue (the runner's async entry point
/// keeps the main queue busy, so a main-queue timer could not tick).
private func dashboardKeylessBindPolicy(_ root: URL) -> AccessKeyStore {
    let store = makeStore(root, clock: ListenerClock())
    let owner = DispatchQueue(label: "visualizer.agentcli.keyless-owner")
    let log = ServerAccessLog(url: root.appendingPathComponent("events.json"))
    defer { log.clear() }
    let server = DashboardLocalHTTPServer(port: 0, keyStore: store,
        statePath: root.appendingPathComponent("state.json"), accessLog: log,
        interfaceAddresses: { ["100.100.254.253", "10.254.253.252"] }, ownerQueue: owner)
    defer { owner.sync { server.stop() } }
    owner.sync {
        listenerExpect(server.start(network: .init(lan: true, tailscale: true, requireKeyOnLAN: true)) == .ready, "keyless dashboard starts")
        listenerExpect(server.networkBindAttempts > 0 && server.networkStatus(.tailscale).closedReason == .bindFailed,
                       "no key: Tailscale bind is attempted, not reported as no_key")
        listenerExpect(server.networkStatus(.lan).closedReason == .noKey, "no key: LAN is never attempted")
        _ = try! store.create(name: "phone", scopes: [.dashboard], expiresAt: nil)
        try! store.revoke(name: "phone")
        listenerExpect(server.networkStatus(.tailscale).closedReason == .bindFailed,
                       "revocation leaves the keyless Tailscale bind eligible")
        server.update(network: .init(lan: true, tailscale: true, requireKeyOnLAN: true, requireKeyOnTailscale: true))
        listenerExpect(server.networkStatus(.tailscale).closedReason == .noKey,
                       "turning the requirement on closes Tailscale with zero keys")
        server.update(network: .init(lan: true, tailscale: true, requireKeyOnLAN: true))
        listenerExpect(server.networkStatus(.tailscale).closedReason == .bindFailed,
                       "turning it off immediately retries Tailscale without a key")
    }
    return store
}

private func listenersFollowKeys(_ root: URL) -> AccessKeyStore {
    let clock = ListenerClock()
    let store = makeStore(root, clock: clock)
    let log = ServerAccessLog(url: root.appendingPathComponent("access-log/events.json"))
    let owner = DispatchQueue(label: "visualizer.agentcli.listener-owner")
    var dashboardRebinds = 0
    var peerRebinds = 0
    let dashboard = DashboardLocalHTTPServer(onAddressesChanged: { dashboardRebinds += 1 }, port: 0, keyStore: store,
        statePath: root.appendingPathComponent("state.json"),
        usagePath: root.appendingPathComponent("usage-summary.json"),
        historyPath: root.appendingPathComponent("usage-history.json"),
        accessLog: log, interfaceAddresses: { ["10.254.253.252"] }, ownerQueue: owner)
    let peer = PeerStateHTTPServer(port: 0, statePath: root.appendingPathComponent("state.json"), keyStore: store,
                                   accessLog: log, interfaceAddresses: { ["100.100.254.253"] },
                                   onAddressesChanged: { peerRebinds += 1 }, ownerQueue: owner)
    defer { owner.sync { dashboard.stop(); peer.stop() } }
    owner.sync {
        listenerExpect(dashboard.start(network: DashboardNetworkSettings(lan: true, requireKeyOnLAN: true)) == .ready, "the dashboard starts")
        peer.start(network: PeerNetworkSettings(tailscale: true, requireKeyOnTailscale: true), onReady: {}, onFailure: { _ in })
        listenerExpect(dashboard.networkStatus(.lan).closedReason == .noKey && dashboard.networkFailure == nil,
                       "no key: the dashboard's local network stays closed, untried")
        listenerExpect(dashboard.networkStatus(.tailscale).closedReason == .switchOff, "an off switch says so")
        listenerExpect(peer.networkStatus(.tailscale).closedReason == .noKey && peer.networkFailure == nil,
                       "no key: the Other Mac listener's Tailscale stays closed, untried")
        listenerExpect(peer.networkStatus(.lan).closedReason == .switchOff, "its local network switch is off")

        // Creating a key rebinds before `create` returns, through the key
        // list's observer.
        let before = dashboardRebinds
        _ = try! store.create(name: "everywhere", scopes: [.dashboard, .peer], expiresAt: nil)
        listenerExpect(dashboardRebinds > before, "creating a key rebinds the dashboard immediately")
        listenerExpect(dashboard.networkFailure?.contains("10.254.253.252") == true
                       && dashboard.networkStatus(.lan).closedReason == .bindFailed,
                       "the dashboard tried its local-network address the moment the key existed")
        listenerExpect(peer.networkFailure?.contains("100.100.254.253") == true
                       && peer.networkStatus(.tailscale).closedReason == .bindFailed,
                       "and so did the Other Mac listener")
        listenerExpect(dashboard.addresses.isEmpty && peer.addresses.isEmpty, "a refused bind never reports an open address")
        listenerExpect(peerRebinds >= 1, "the Other Mac listener reports its rebinds")

        // Revoking the last key closes again at once.
        try! store.revoke(name: "everywhere")
        listenerExpect(dashboard.networkFailure == nil && dashboard.networkStatus(.lan).closedReason == .noKey,
                       "revoking the last key closes the dashboard's networks immediately")
        listenerExpect(peer.networkFailure == nil && peer.networkStatus(.tailscale).closedReason == .noKey,
                       "and the Other Mac listener's")
    }

    // A key made on another thread rebinds on the owner queue.
    _ = try! store.create(name: "expiring", scopes: [.dashboard, .peer], expiresAt: clock.now.addingTimeInterval(60))
    owner.sync {
        listenerExpect(dashboard.networkFailure != nil && peer.networkFailure != nil,
                       "a key made on another thread rebinds both listeners on their own queue")
    }

    // Expiry has no event of its own: the 2-second tick notices it. The tick
    // runs on the owner queue, so moving the clock and looking in the same
    // block cannot race it.
    owner.sync {
        clock.advance(120)
        listenerExpect(dashboard.networkFailure != nil && peer.networkFailure != nil,
                       "until the tick, nothing has re-checked")
    }
    let closedByTick = listenerWait(upTo: 8) {
        owner.sync {
            dashboard.networkFailure == nil && dashboard.networkStatus(.lan).closedReason == .noKey
                && peer.networkFailure == nil && peer.networkStatus(.tailscale).closedReason == .noKey
        }
    }
    listenerExpect(closedByTick, "the 2-second tick closes both listeners' networks when the last key expires")
    return store
}

/// Polls until `condition` holds or the time is up, so a slow machine is not a flake.
private func listenerWait(upTo seconds: TimeInterval, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        usleep(50_000)
    }
    return condition()
}

/// A key list that could not be opened is not "no key": both listeners say
/// the list is unavailable, so the fix offered is never "create a key first"
/// when creating one would fail.
private func listenersReportAnUnavailableKeyList(_ root: URL) -> AccessKeyStore {
    let folder = root.appendingPathComponent("keys", isDirectory: true)
    listenerExpect(mkdir(folder.path, 0o700) == 0 && chmod(folder.path, 0o777) == 0, "a key folder others can write")
    let store = AccessKeyStore(directory: folder)
    listenerExpect(!store.isAvailable && store.recoveryNote != nil, "the store says its list is unavailable")
    var refusal: AccessKeyError?
    do { _ = try store.create(name: "phone", scopes: [.dashboard, .peer], expiresAt: nil) } catch {
        refusal = error as? AccessKeyError
    }
    listenerExpect(refusal == .storeUnavailable, "creating a key fails with key_store_unavailable (got \(String(describing: refusal)))")
    let log = ServerAccessLog(url: root.appendingPathComponent("access-log/events.json"))
    let owner = DispatchQueue(label: "visualizer.agentcli.listener-unavailable")
    let dashboard = DashboardLocalHTTPServer(port: 0, keyStore: store,
        statePath: root.appendingPathComponent("state.json"),
        usagePath: root.appendingPathComponent("usage-summary.json"),
        historyPath: root.appendingPathComponent("usage-history.json"),
        accessLog: log, interfaceAddresses: { ["10.254.253.252", "100.100.254.253"] }, ownerQueue: owner)
    let peer = PeerStateHTTPServer(port: 0, statePath: root.appendingPathComponent("state.json"), keyStore: store,
                                   accessLog: log, interfaceAddresses: { ["10.254.253.252", "100.100.254.253"] },
                                   ownerQueue: owner)
    owner.sync {
        listenerExpect(dashboard.start(network: DashboardNetworkSettings(lan: true, requireKeyOnLAN: true)) == .ready, "the dashboard starts on loopback")
        peer.start(network: PeerNetworkSettings(tailscale: true, requireKeyOnTailscale: true), onReady: {}, onFailure: { _ in })
        listenerExpect(dashboard.networkStatus(.lan).closedReason == .keyStoreUnavailable,
                       "the dashboard's local network says the key list is unavailable (got \(String(describing: dashboard.networkStatus(.lan).closedReason)))")
        listenerExpect(peer.networkStatus(.tailscale).closedReason == .keyStoreUnavailable,
                       "and so does the Other Mac listener's Tailscale")
        listenerExpect(dashboard.networkStatus(.tailscale).closedReason == .switchOff
                       && peer.networkStatus(.lan).closedReason == .switchOff, "an off switch still says so first")
        listenerExpect(dashboard.addresses.isEmpty && peer.addresses.isEmpty && dashboard.networkFailure == nil,
                       "nothing beyond loopback is tried")
        dashboard.stop()
        peer.stop()
    }
    listenerExpect(chmod(folder.path, 0o700) == 0, "the folder is made private again for cleanup")
    return store
}

// MARK: - Access log

private func testAccessLogKeysOutcomesAndPresentation() {
    let root = listenerScratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("access-log/events.json")
    let log = ServerAccessLog(url: url)
    defer { log.clear() }
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    log.record(listener: "dashboard", client: "192.168.1.3", route: "page", status: 200, key: "phone", auth: .key, now: start)
    log.record(listener: "dashboard", client: "192.168.1.3", route: "page", status: 200, key: "phone", auth: .key,
               now: start.addingTimeInterval(1))
    log.record(listener: "dashboard", client: "192.168.1.3", route: "page", status: 200, key: "phone", auth: .session,
               now: start.addingTimeInterval(2))
    log.record(listener: "dashboard", client: "192.168.1.3", route: "page", status: 303, auth: .missing,
               now: start.addingTimeInterval(3))
    log.record(listener: "peer", client: "100.75.1.2", route: "request", status: 403, key: "old-laptop", auth: .revoked,
               now: start.addingTimeInterval(4))
    log.record(listener: "dashboard", client: "127.0.0.1", route: "request", status: 200, auth: .sameMac,
               now: start.addingTimeInterval(5))
    log.record(listener: "api", client: "127.0.0.1", route: "request", status: 200, auth: .sameMac,
               now: start.addingTimeInterval(5))
    log.record(listener: "dashboard", client: "192.168.1.3", route: "page", status: 403, key: "Not A Key Name!", auth: .wrong,
               now: start.addingTimeInterval(6))
    log.record(listener: "dashboard", client: "192.168.1.3", route: "login", status: 429, now: start.addingTimeInterval(7))
    log.flush()
    let events = log.recent()
    listenerExpect(events.count == 7, "a different key or outcome is its own row; the same one coalesces")
    listenerExpect(events.first { $0.auth == "key" }?.count == 2, "repeated grants for one key coalesce")
    listenerExpect(events.first { $0.auth == "wrong" }?.key == nil, "anything that is not a key name is dropped, never stored")
    let reloaded = ServerAccessLog(url: url).recent()
    listenerExpect(reloaded == events, "key and outcome survive a reload")

    func headline(_ auth: String?) -> String {
        events.first { $0.auth == auth }.map(ServerAccessLogPresentation.headline) ?? ""
    }
    listenerExpect(headline("key") == "Web dashboard · Allowed · phone", "a granted key reads with its name")
    listenerExpect(headline("session") == "Web dashboard · Allowed · phone", "a session reads with its key's name")
    listenerExpect(headline("missing") == "Web dashboard · Refused · no key", "a redirect to sign in reads as refused")
    listenerExpect(headline("revoked") == "Other machines · Refused · revoked key (old-laptop)", "a refusal says why and which key")
    listenerExpect(headline("same_mac") == "Web dashboard · Allowed", "this Mac reads plainly")
    listenerExpect(!events.contains { $0.listener == "api" }, "the retired agent API's listener is not recorded (#192)")
    listenerExpect(headline("wrong") == "Web dashboard · Refused · wrong key", "a wrong key says so")
    listenerExpect(headline(nil) == "Web dashboard · Too many attempts", "events without an outcome read as before")
    listenerExpect(ServerAccessLogPresentation.refusalReason(.wrongScope) == "key not allowed here"
                   && ServerAccessLogPresentation.refusalReason(.expired) == "expired key",
                   "every refusal has plain words")

    // Older events (no key, no outcome) load; tampered fields do not.
    let oldFormat = #"""
    [{"time":700000000,"listener":"dashboard","networkKind":"lan","client":"192.168.1.3","route":"page","status":200,"count":3},
     {"time":700000001,"listener":"peer","networkKind":"tailscale","client":"100.75.1.2","route":"request","status":403,"count":1,"key":"Bad Name","auth":"key"},
     {"time":700000002,"listener":"api","networkKind":"loopback","client":"127.0.0.1","route":"request","status":200,"count":1,"auth":"superuser"},
     {"time":700000003,"listener":"dashboard","networkKind":"loopback","client":"127.0.0.1","route":"request","status":200,"count":1,"key":"agent","auth":"key"}]
    """#
    let oldURL = root.appendingPathComponent("old-log/events.json")
    try? FileManager.default.createDirectory(at: oldURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? Data(oldFormat.utf8).write(to: oldURL)
    let loaded = ServerAccessLog(url: oldURL).recent()
    listenerExpect(loaded.count == 2, "old events load and tampered key or outcome fields are dropped")
    listenerExpect(loaded.contains { $0.key == nil && $0.auth == nil && $0.count == 3 }, "an old event loads unchanged")
    listenerExpect(loaded.contains { $0.key == "agent" && $0.outcome == .key }, "a new event loads with its fields")
    listenerExpect(ServerAccessLogPresentation.headline(loaded.first { $0.key == nil }!) == "Web dashboard · Allowed",
                   "an old event reads exactly as before")
}
