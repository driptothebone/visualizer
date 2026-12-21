import Foundation

/// Socket-independent admission and routing. Listener scope and address are supplied
/// by the accepting socket, never inferred from a request header.
public enum DashboardLocalHTTP {
    public static let port: UInt16 = 8077
    public static let maximumHeaderBytes = 16 * 1024
    public static let maximumStateBytes = 8 * 1024 * 1024
    public static let maximumUsageBytes = 2 * 1024 * 1024
    public static let maximumHistoryBytes = 4 * 1024 * 1024
    public static let maximumAssetBytes = 8 * 1024 * 1024
    public enum Snapshot { case missing, invalid, data(Data) }

    public struct Response {
        public let status: Int
        public let contentType: String
        public let body: Data
        public let headOnly: Bool
        public let allow: String?
        public let cacheControl: String
        public let additionalHeaders: [(String, String)]
        /// How the request's credential was judged, for the access log. Nil
        /// when the request was refused before any credential was looked at.
        public var accessOutcome: AccessKeyOutcome?
        /// The NAME of the key that was judged (granted or refused), never its secret.
        public var accessKeyName: String?
        /// The key that was granted, so the socket layer can stamp its last use.
        public var accessIdentity: AccessKeyIdentity?
        /// #35 hook: the socket layer has scope, normalized route class and status;
        /// never forward the request line, Host, Cookie or token to an access event.
        public init(status: Int, contentType: String, body: Data, headOnly: Bool, allow: String?, cacheControl: String = "no-store", additionalHeaders: [(String, String)] = []) {
            self.additionalHeaders = additionalHeaders
            self.status = status
            self.contentType = contentType
            self.body = body
            self.headOnly = headOnly
            self.allow = allow
            self.cacheControl = cacheControl
        }
        public var bytes: Data {
            let reason = [200: "OK", 303: "See Other", 400: "Bad Request", 403: "Forbidden", 404: "Not Found",
                          405: "Method Not Allowed", 413: "Payload Too Large", 429: "Too Many Requests",
                          431: "Request Header Fields Too Large", 503: "Service Unavailable"][status] ?? "Error"
            var header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nCache-Control: \(cacheControl)\r\nConnection: close\r\n"
            if let allow { header += "Allow: \(allow)\r\n" }
            for (name, value) in additionalHeaders { header += "\(name): \(value)\r\n" }
            header += "\r\n"
            var data = Data(header.utf8)
            if !headOnly { data.append(body) }
            return data
        }
    }

    public typealias Asset = (String) -> Data?
    /// #170: reads one Analytics choice's history (`UsageHistoryFilterReader`).
    public typealias HistoryFilterReader = (DesktopUsageAnalytics.FilterChoice) -> Result<Data, UsageHistoryFilterReader.Failure>
    public static let historyFilterRoutePrefix = "/api/usage-history/filter/"
    /// #188: Blob World's `/state` document for these export bytes at this
    /// time, or nil when it cannot be built (`BlobWorldSceneState` in the
    /// app). Plain Foundation types, so this file stays self-contained.
    public typealias BlobWorldStateBuilder = (Data, Date) -> Data?
    /// #35 hook: only this bounded class, never a query string or request line.
    public static func routeClass(_ path: String) -> String {
        if ["/", "/index.html", "/login"].contains(path) { return "page" }
        if path == "/state" || path.hasPrefix("/api/") { return "state_or_report" }
        if path == "/blobworld" || path == "/blobworld/" || path.hasPrefix("/blobworld/") { return "asset" }
        if pwaAssets[path] != nil { return "asset" }
        return "other"
    }
    /// Home-screen install files (PWA). Static, data-free, beside index.html.
    /// Browsers fetch the manifest without cookies, so these are served to an
    /// admitted network peer before sign-in; nothing else is.
    public static let pwaAssets: [String: (key: String, type: String)] = [
        "/pwa/manifest.webmanifest": ("pwa/manifest.webmanifest", "application/manifest+json"),
        "/pwa/icon-180.png": ("pwa/icon-180.png", "image/png"),
        "/pwa/icon-192.png": ("pwa/icon-192.png", "image/png"),
        "/pwa/icon-512.png": ("pwa/icon-512.png", "image/png"),
    ]
    private static let allowedAssets: Set<String> = [
        "index.html", "main.js", "idle.js", "lifecycle.js", "scenes/BlobScene.js",
        "scenes/layout.js", "scenes/motion.js", "state/Client.js",
        "vendor/PressStart2P-Regular.ttf", "vendor/phaser-3.80.1.min.js"
    ]

    private static func answer(_ status: Int, _ message: String, head: Bool = false, allow: String? = nil) -> Response {
        Response(status: status, contentType: "text/plain; charset=utf-8", body: Data(message.utf8), headOnly: head, allow: allow)
    }

    private static func json(_ status: Int, _ object: [String: Any], head: Bool) -> Response {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return Response(status: status, contentType: "application/json", body: body, headOnly: head, allow: nil, cacheControl: "no-cache")
    }
    /// A 503 that says when to ask again (the filter route's busy line).
    private static func retryLater(_ object: [String: Any], seconds: Int) -> Response {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return Response(status: 503, contentType: "application/json", body: body, headOnly: false, allow: nil,
                        cacheControl: "no-cache", additionalHeaders: [("Retry-After", String(seconds))])
    }
    private static func projectedState(_ snapshot: Snapshot, head: Bool, correlatorKey: Data, peerNameSharing: Bool?) -> (Response?, DashboardStateDTO?) {
        switch snapshot {
        case .missing: return (json(404, ["error": "state.json not found"], head: head), nil)
        case .invalid: return (json(503, ["error": "state unavailable"], head: head), nil)
        case .data(let raw):
            guard raw.count <= maximumStateBytes, let dto = try? DashboardStateDTO.memoized(legacyExport: raw, correlatorKey: correlatorKey, peerNameSharing: peerNameSharing) else {
                return (json(503, ["error": "state unavailable"], head: head), nil)
            }
            return (nil, dto)
        }
    }
    private static func stateBody(_ dto: DashboardStateDTO, stale: Bool? = nil) -> Data? {
        guard let encoded = try? JSONEncoder().encode(dto),
              var object = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any] else { return nil }
        if let stale { object["stale"] = stale; object["schemaTooNew"] = false }
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
    private static let localFreshness = DashboardSnapshotFreshness()
    private static let peerFreshness = DashboardSnapshotFreshness()

    /// One additional machine's latest poll (#94), as its own peer client
    /// published it. `viewerLabel` is the name given to it on this Mac.
    public struct AdditionalPeerSnapshot: Sendable {
        public let id: String
        public let enabled: Bool
        public let status: String
        public let state: Data?
        public let viewerLabel: String?

        public init(id: String, enabled: Bool, status: String, state: Data?, viewerLabel: String?) {
            self.id = id
            self.enabled = enabled
            self.status = status
            self.state = state
            self.viewerLabel = viewerLabel
        }
    }
    private static func freshness(_ marker: String?, seconds: TimeInterval, now: Date) -> Bool {
        guard let marker else { return false }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = formatter.date(from: marker)
        if date == nil { formatter.formatOptions = [.withInternetDateTime]; date = formatter.date(from: marker) }
        return date.map { now.timeIntervalSince($0) <= seconds } ?? false
    }
    /// The sign-in page a network client (or this Mac, when it asks itself for
    /// a key) is sent to. The field keeps the name `token`, so a password
    /// manager entry saved against 1.3.26 still fills it.
    static let loginForm = "<!doctype html><html><head><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"></head><body><h1>Dashboard sign in</h1><form method=\"post\" action=\"/login\"><label>Access key <input type=\"password\" name=\"token\" autocomplete=\"current-password\" autocapitalize=\"off\" autocorrect=\"off\" spellcheck=\"false\" required></label><button>Sign in</button></form></body></html>"

    /// A Tailscale MagicDNS name (`mac.tailnet.ts.net`, optional `:port`), as
    /// Tailscale Serve sends it. Only ever used to treat a loopback request as
    /// a Tailscale visitor; it never grants anything a loopback request lacks.
    public static func isTailscaleServeHost(_ value: String) -> Bool {
        var name = value.lowercased()
        if let colon = name.lastIndex(of: ":") {
            let port = name[name.index(after: colon)...]
            guard !port.isEmpty, port.count <= 5, port.allSatisfy(\.isNumber), let number = Int(port), (1...65535).contains(number) else { return false }
            name = String(name[..<colon])
        }
        guard name.hasSuffix(".ts.net"), name.count <= 253 else { return false }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        return labels.count >= 4 && labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63 && label.allSatisfy(allowed.contains) &&
                label.first != "-" && label.last != "-"
        }
    }

    /// The `Host` value a listener answers to: its own literal and port.
    public static func authority(_ address: String, port: UInt16) -> String {
        address.contains(":") ? "[\(address)]:\(port)" : "\(address):\(port)"
    }

    /// The address another device opens: `http://192.168.1.3:8077/`.
    public static func url(forAddress address: String, port: UInt16 = DashboardLocalHTTP.port) -> URL? {
        URL(string: "http://\(authority(address, port: port))/")
    }

    /// A refused credential that tested a secret counts toward the per-client
    /// throttle. "No credential" and a stale session cookie test nothing, so
    /// they never lock anyone out.
    static func countsAsFailedAttempt(_ outcome: AccessKeyOutcome) -> Bool {
        switch outcome {
        case .wrong, .expired, .revoked, .wrongScope: return true
        case .missing, .sameMac, .keyless, .key, .session: return false
        }
    }

    private static func tooManyAttempts() -> Response {
        answer(429, "Too many sign-in attempts. Try again later.")
    }

    /// One presented credential's place on the per-client throttle. It is
    /// reserved BEFORE the key is judged, inside the throttle's lock, so
    /// guesses sent in parallel cannot all be judged before the lockout.
    private enum Reservation {
        /// This Mac, or no client address: nothing is throttled.
        case unthrottled
        case reserved(DashboardLoginBackoff, client: String)
        /// The client is held off; nothing may be judged.
        case refused

        init(_ backoff: DashboardLoginBackoff?, client: String?) {
            guard let backoff, let client else { self = .unthrottled; return }
            self = backoff.begin(client) ? .reserved(backoff, client: client) : .refused
        }

        /// Ends the reservation by how the credential was judged; nil when
        /// nothing was tested (a malformed form or header).
        func end(_ outcome: AccessKeyOutcome?) {
            guard case .reserved(let backoff, let client) = self else { return }
            switch outcome {
            case .key?, .session?:
                backoff.succeeded(client)
            case let judged? where countsAsFailedAttempt(judged):
                backoff.failed(client)
            default:
                backoff.abandoned(client)
            }
        }
    }

    private static func tagged(_ response: Response, _ outcome: AccessKeyOutcome?, name: String? = nil,
                               identity: AccessKeyIdentity? = nil) -> Response {
        var copy = response
        copy.accessOutcome = outcome
        copy.accessKeyName = name
        copy.accessIdentity = identity
        return copy
    }

    private enum KeyJudgement {
        case granted(AccessKeyOutcome, AccessKeyIdentity)
        case refused(AccessKeyOutcome, name: String?)
        case throttled
    }

    /// Judges a read request that needs a key: an `Authorization` header with
    /// a key (dashboard scope, imported legacy tokens excluded), else the
    /// sign-in cookie. A presented header is always judged, even beside a
    /// valid cookie, so a wrong key is never silently ignored.
    private static func judge(authorization: String?, cookie: String?, scope: DashboardNetworkScope,
                              client: String?, keys: DashboardKeyAccess) -> KeyJudgement {
        if let authorization {
            let reservation = Reservation(scope != .loopback ? keys.backoff : nil, client: client)
            if case .refused = reservation { return .throttled }
            guard let credential = ListenerAccess.credential(fromAuthorization: authorization) else {
                // Another scheme, or no credential after it: nothing was tested.
                reservation.end(nil)
                return .refused(.wrong, name: nil)
            }
            // 1.3.26 accepted its token only at the throttled /login. An
            // imported legacy token may be short, so it gets no second door.
            let verdict = keys.store.verify(credential, scope: .dashboard, allowLegacy: false)
            reservation.end(verdict.outcome)
            if let identity = verdict.identity { return .granted(.key, identity) }
            return .refused(verdict.outcome, name: verdict.keyName)
        }
        guard let id = DashboardAccessSessions.sessionID(fromCookieHeader: cookie) else {
            return .refused(.missing, name: nil)
        }
        // A cookie this listener never issued (or issued before a restart or
        // a network change) is not a credential: it reads as "no key".
        guard let identity = keys.sessions.identity(forSession: id, scope: scope) else {
            return .refused(.missing, name: nil)
        }
        let verdict = keys.store.validity(of: identity, scope: .dashboard)
        if let granted = verdict.identity { return .granted(.session, granted) }
        keys.sessions.end(id)
        return .refused(verdict.outcome, name: verdict.keyName)
    }

    /// `head` excludes the final CRLFCRLF. Never accepts a request body or pipelining.
    /// Snapshot closures are injected from app-owned exports; no scans or DB reads.
    ///
    /// Two credential modes:
    ///
    /// * `keyAccess` set (the app since agent-cli): named keys. Key-required
    ///   networks answer only while a dashboard key is valid; Tailscale is
    ///   keyless by default. `/login` takes a key and issues a per-key session;
    ///   key-required read routes also take a key in an
    ///   `Authorization` header. Loopback needs nothing unless
    ///   `requireKeyOnThisMac`, and then behaves exactly like a network listener.
    /// * `keyAccess` nil: the 1.3.26 single shared token (`accessToken`) and one
    ///   session value per scope (`session`). Kept so its checks still run.
    ///
    /// `port` is the listener's own port: every `Host` comparison uses it.
    public static func respond(to head: Data, peerIsLoopback: Bool,
                               listenerAddress: String? = nil,
                               peerAddress: String? = nil,
                               network: DashboardNetworkSettings = .init(),
                               port: UInt16 = DashboardLocalHTTP.port,
                               accessToken: String? = nil,
                               session: String = "",
                               keyAccess: DashboardKeyAccess? = nil,
                               requestBody: Data = Data(),
                               page: @escaping Asset, blobAsset: @escaping Asset, legacyState: () -> Data?,
                               stateSnapshot: (() -> Snapshot)? = nil,
                               localSessionTitles: () -> T3DashboardTitles? = { nil },
                               shareSessionNames: Bool = false,
                               usageSnapshot: () -> Snapshot = { .missing },
                               historySnapshot: () -> Snapshot = { .missing },
                               historyFilter: HistoryFilterReader? = nil,
                               peerSnapshot: () -> (enabled: Bool, status: String, state: Data?) = { (false, "off", nil) },
                               peerViewerLabel: () -> String? = { nil },
                               additionalPeers: () -> [AdditionalPeerSnapshot] = { [] },
                               blobWorldState: BlobWorldStateBuilder? = nil,
                               blobWorldSnapshot: (() -> Snapshot)? = nil,
                               correlatorKey: Data = DashboardAccountCorrelator.processKey,
                               now: Date = Date()) -> Response {
        guard head.count <= maximumHeaderBytes, let text = String(data: head, encoding: .utf8),
              !text.contains("\r\n\r\n"), !text.contains("\0") else {
            return answer(head.count > maximumHeaderBytes ? 431 : 400, "Bad Request")
        }
        let lines = text.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").components(separatedBy: " ")
        guard parts.count == 3, parts[2] == "HTTP/1.1", !parts[0].isEmpty,
              parts[1].hasPrefix("/"), !parts[1].hasPrefix("//") else { return answer(400, "Bad Request") }
        var hosts: [String] = []
        var cookies: [String] = []
        var origins: [String] = []
        var contentTypes: [String] = []
        var lengths: [String] = []
        var authorizations: [String] = []
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { return answer(400, "Bad Request") }
            let name = line[..<colon]
            let value = line[line.index(after: colon)...]
            let token = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
            guard name.unicodeScalars.allSatisfy({ token.contains($0) }),
                  value.unicodeScalars.allSatisfy({ $0.value == 9 || (32...126).contains($0.value) }) else {
                return answer(400, "Bad Request")
            }
            let lower = name.lowercased()
            if lower == "host" { hosts.append(String(value.trimmingCharacters(in: .whitespaces))) }
            if lower == "cookie" { cookies.append(String(value.trimmingCharacters(in: .whitespaces))) }
            if lower == "origin" { origins.append(String(value.trimmingCharacters(in: .whitespaces))) }
            if lower == "content-type" { contentTypes.append(String(value.trimmingCharacters(in: .whitespaces))) }
            if lower == "content-length" { lengths.append(String(value.trimmingCharacters(in: .whitespaces))) }
            if lower == "authorization" { authorizations.append(String(value.trimmingCharacters(in: .whitespaces))) }
            // No transfer framing or reused connection is supported.
            if lower == "transfer-encoding" { return answer(400, "Bad Request") }
        }
        guard hosts.count == 1, cookies.count <= 1, origins.count <= 1,
              contentTypes.count <= 1, lengths.count <= 1, authorizations.count <= 1 else { return answer(400, "Bad Request") }
        guard listenerAddress == nil || listenerAddress.flatMap(DashboardNetworkScope.classify) != nil else {
            return answer(403, "Forbidden")
        }
        let socketLoopback = peerIsLoopback && (listenerAddress == nil || listenerAddress.flatMap(DashboardNetworkScope.classify) == .loopback)
        // Tailscale Serve (HTTPS for the phone app) proxies tailnet visitors from
        // this Mac's loopback with the MagicDNS name as Host. Such a request is
        // judged as Tailscale, never as this Mac: the Host can only LOWER trust.
        let tailscaleServe = socketLoopback && keyAccess != nil && isTailscaleServeHost(hosts[0])
        let isLoopback = socketLoopback && !tailscaleServe
        let scope = tailscaleServe ? .tailscale : (listenerAddress.flatMap(DashboardNetworkScope.classify) ?? .loopback)
        // The dashboard may trust opted-in LAN/Tailscale networks without keys. Its real server
        // supplies only interface-bound listener and socket peer addresses.
        // The legacy token-only seam retains its old authorization rule.
        let keylessNetwork = keyAccess != nil && network.permitsKeyless(scope)
        let remoteOpen = keylessNetwork || (keyAccess.map { $0.store.hasValidKey(for: .dashboard) } ?? DashboardRemoteAuthorization.hasToken(accessToken))
        guard scope == .loopback || remoteOpen else {
            return answer(403, "Forbidden")
        }
        let listenerHost = listenerAddress.map { authority($0, port: port) } ?? "127.0.0.1:\(port)"
        let host = hosts[0].lowercased()
        let validHost = tailscaleServe || host == listenerHost.lowercased() ||
            (isLoopback && listenerAddress == nil && ["localhost:\(port)", "[::1]:\(port)"].contains(host)) ||
            (isLoopback && host == "localhost:\(port)")
        let validPeer = tailscaleServe ? network.allows(.tailscale) : scope == .loopback ? isLoopback :
            (network.allows(scope) && peerAddress.flatMap(DashboardNetworkScope.classify) == scope)

        guard validPeer && validHost else { return answer(403, "Forbidden") }
        let method = parts[0]
        if let pwa = pwaAssets[parts[1]], ["GET", "HEAD"].contains(method), lengths.isEmpty || lengths == ["0"], requestBody.isEmpty {
            guard let data = page(pwa.key), data.count <= maximumAssetBytes else { return answer(404, "Not Found", head: method == "HEAD") }
            return Response(status: 200, contentType: pwa.type, body: data, headOnly: method == "HEAD", allow: nil,
                            cacheControl: "max-age=3600")
        }
        let keyRequired = !keylessNetwork && ListenerAccess.keyRequired(listenerScope: scope, requireKeyOnThisMac: keyAccess?.requireKeyOnThisMac ?? false)
        let login = parts[1] == "/login" && keyRequired
        if login && method == "GET" {
            return Response(status: 200, contentType: "text/html; charset=utf-8", body: Data(loginForm.utf8), headOnly: false, allow: nil)
        }
        if login && method == "POST" {
            // A network client that keeps failing is held off before anything
            // is judged; this Mac asking itself for a key is not throttled.
            let reservation = Reservation(scope != .loopback ? keyAccess?.backoff : nil, client: peerAddress)
            if case .refused = reservation { return tooManyAttempts() }
            guard lengths.count == 1, lengths[0] == String(requestBody.count), requestBody.count <= 1024,
                  contentTypes == ["application/x-www-form-urlencoded"],
                  origins == [(tailscaleServe ? "https://" : "http://") + hosts[0]],
                  let form = String(data: requestBody, encoding: .utf8),
                  form.hasPrefix("token="), !form.dropFirst(6).contains("&"),
                  let candidate = String(form.dropFirst(6)).replacingOccurrences(of: "+", with: " ").removingPercentEncoding else {
                reservation.end(nil)
                return answer(403, "Forbidden")
            }
            if let keys = keyAccess {
                let verdict = keys.store.verify(candidate, scope: .dashboard)
                guard let identity = verdict.identity else {
                    reservation.end(verdict.outcome)
                    return tagged(answer(403, "Forbidden"), verdict.outcome, name: verdict.keyName)
                }
                guard let id = keys.sessions.issue(for: identity, scope: scope) else {
                    // The key was right, but no session could be made: as before,
                    // this neither counts nor clears the client's failures.
                    reservation.end(nil)
                    return tagged(answer(503, "Service Unavailable"), .key, name: identity.name)
                }
                reservation.end(.key)
                let redirect = Response(status: 303, contentType: "text/plain", body: Data(), headOnly: false, allow: nil,
                                        additionalHeaders: [("Location", "/"), ("Set-Cookie", DashboardAccessSessions.setCookieValue(id))])
                return tagged(redirect, .key, name: identity.name, identity: identity)
            }
            guard let accessToken, DashboardRemoteAuthorization.equal(candidate, accessToken) else {
                return answer(403, "Forbidden")
            }
            return Response(status: 303, contentType: "text/plain", body: Data(), headOnly: false, allow: nil,
                            additionalHeaders: [("Location", "/"), ("Set-Cookie", DashboardAccessSessions.setCookieValue(session))])
        }
        guard lengths.isEmpty || lengths == ["0"], requestBody.isEmpty else { return answer(400, "Bad Request") }
        let signIn: () -> Response = {
            if method == "GET" && ["/", "/index.html"].contains(parts[1]) {
                return Response(status: 303, contentType: "text/plain", body: Data(), headOnly: false, allow: nil,
                                additionalHeaders: [("Location", "/login")])
            }
            return answer(403, "Sign in at /login to open this dashboard")
        }
        var outcome: AccessKeyOutcome?
        var keyName: String?
        var identity: AccessKeyIdentity?
        if let keys = keyAccess {
            if keyRequired {
                switch judge(authorization: authorizations.first, cookie: cookies.first, scope: scope,
                             client: peerAddress, keys: keys) {
                case .throttled:
                    return tooManyAttempts()
                case .refused(let refusal, let name):
                    return tagged(signIn(), refusal, name: name)
                case .granted(let grant, let granted):
                    outcome = grant
                    keyName = granted.name
                    identity = granted
                }
            } else {
                // A keyless scope ignores stale credentials; revoking a key
                // cannot turn off access granted by the network policy.
                outcome = keylessNetwork ? .keyless : .sameMac
            }
        } else if scope != .loopback,
                  !DashboardRemoteAuthorization.authorized(cookie: cookies.first, session: session) {
            return signIn()
        }
        if keylessNetwork && parts[1] == "/login" && ["GET", "HEAD"].contains(method) {
            return tagged(Response(status: 303, contentType: "text/plain", body: Data(),
                                   headOnly: method == "HEAD", allow: nil, additionalHeaders: [("Location", "/")]), .keyless)
        }
        let response = route(method: method, rawPath: parts[1], host: hosts[0], peerIsLoopback: peerIsLoopback, port: port,
                             page: page, blobAsset: blobAsset, legacyState: legacyState, stateSnapshot: stateSnapshot,
                             localSessionTitles: localSessionTitles, shareSessionNames: shareSessionNames, usageSnapshot: usageSnapshot, historySnapshot: historySnapshot,
                             historyFilter: historyFilter,
                             peerSnapshot: peerSnapshot, peerViewerLabel: peerViewerLabel,
                             additionalPeers: additionalPeers, blobWorldState: blobWorldState,
                             blobWorldSnapshot: blobWorldSnapshot, correlatorKey: correlatorKey, now: now)
        return tagged(response, outcome, name: keyName, identity: identity)
    }

    /// Serves one admitted, authorized read request.
    private static func route(method: String, rawPath: String, host: String, peerIsLoopback: Bool, port: UInt16,
                              page: @escaping Asset, blobAsset: @escaping Asset, legacyState: () -> Data?,
                              stateSnapshot: (() -> Snapshot)?,
                              localSessionTitles: () -> T3DashboardTitles?, shareSessionNames: Bool,
                              usageSnapshot: () -> Snapshot,
                              historySnapshot: () -> Snapshot,
                              historyFilter: HistoryFilterReader?,
                              peerSnapshot: () -> (enabled: Bool, status: String, state: Data?),
                              peerViewerLabel: () -> String?,
                              additionalPeers: () -> [AdditionalPeerSnapshot],
                              blobWorldState: BlobWorldStateBuilder?,
                              blobWorldSnapshot: (() -> Snapshot)?,
                              correlatorKey: Data, now: Date) -> Response {
        guard method == "GET" || method == "HEAD" else { return answer(405, "Method Not Allowed", allow: "GET, HEAD") }
        let isHead = method == "HEAD"
        guard !rawPath.contains("#"), let pathBytes = rawPath.removingPercentEncoding,
              !pathBytes.contains("\\"), !pathBytes.contains("\0"),
              !pathBytes.contains("//"), !pathBytes.split(separator: "/", omittingEmptySubsequences: false).contains(".."),
              !pathBytes.contains("?") || rawPath.hasPrefix("/blobworld?") || rawPath.hasPrefix("/blobworld/") else {
            return answer(403, "Forbidden", head: isHead)
        }
        // Only Blob World assets use cache-buster query strings. Do not permit
        // encoded separators or percent-decoding ambiguity in the asset key.
        let path = rawPath.hasPrefix("/blobworld") ? String(rawPath.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]) : rawPath
        let decoded = path.removingPercentEncoding ?? path
        guard !decoded.contains(".."), !decoded.contains("\\"), !decoded.contains("//"),
              !decoded.contains("%"), !decoded.contains("\0") else { return answer(403, "Forbidden", head: isHead) }
        if decoded == "/api/dashboard-state" && isHead { return answer(404, "Not Found", head: true) }
        if ["/state", "/api/state", "/api/dashboard-state"].contains(decoded) {
            // #188: Blob World's `/state` reads the launch-owned snapshot the
            // app's own Blob World reads (`blobWorldSnapshot`), not the shared
            // `state.json` that another running app version may replace. Only
            // that route; `/api/state` and `/api/dashboard-state` keep the
            // shared export.
            let blobWorldRoute = decoded == "/state" && blobWorldState != nil
            let source = (blobWorldRoute ? blobWorldSnapshot?() : nil)
                ?? stateSnapshot?() ?? legacyState().map(Snapshot.data) ?? .missing
            // #188: `/state` is Blob World's route. With a builder it serves
            // the same document as this Mac's own Blob World: this machine
            // plus every other machine's fresh rows (`BlobWorldSceneState`).
            // Only this route: `/api/state` is what other machines read from
            // this port, so peer rows never reach it (no echo loop).
            if decoded == "/state", let blobWorldState {
                switch source {
                case .missing: return json(404, ["error": "state.json not found"], head: isHead)
                case .invalid: return json(503, ["error": "state unavailable"], head: isHead)
                case .data(let raw):
                    guard raw.count <= maximumStateBytes, let body = blobWorldState(raw, now),
                          body.count <= maximumStateBytes else { return json(503, ["error": "state unavailable"], head: isHead) }
                    return Response(status: 200, contentType: "application/json", body: body, headOnly: isHead, allow: nil,
                                    cacheControl: "no-cache")
                }
            }
            // The legacy peer route follows the same opt-in as 8078. The
            // browser dashboard's own machine keeps its local display names.
            let peerNameSharing = decoded == "/api/state" ? shareSessionNames : nil
            var dashboardSource = source
            if (decoded == "/api/dashboard-state" || peerNameSharing == true), case .data(let raw) = source,
               let named = localSessionTitles()?.applying(to: raw), named.count <= maximumStateBytes {
                dashboardSource = .data(named)
            }
            let (error, dto) = projectedState(dashboardSource, head: isHead, correlatorKey: correlatorKey,
                                              peerNameSharing: peerNameSharing)
            if let error { return error }
            guard let dto else { return json(503, ["error": "state unavailable"], head: isHead) }
            if decoded == "/api/dashboard-state" {
                let live = localFreshness.observe("local", marker: dto.generatedAt ?? dto.updatedAt, now: now)
                let peer = peerSnapshot()
                let peerStatus = ["off", "invalid", "unreachable", "stale", "live", "auth_refused",
                                  "missing_key", "key_approval_needed", "key_unavailable"].contains(peer.status) ? peer.status : "unreachable"
                var machines: [[String: Any]] = []
                // Parallel to `machines`: each entry's stable identity (#94).
                var machineIDs: [String] = []
                if live, let state = stateBody(dto), let object = (try? JSONSerialization.jsonObject(with: state)) as? [String: Any] {
                    machines.append(["origin": "local", "name": dto.machineName, "status": "live", "state": object])
                    machineIDs.append("local")
                }
                var effectivePeerStatus = peer.enabled ? peerStatus : "off"
                if peer.enabled && peerStatus == "live", let data = peer.state,
                   data.count <= maximumStateBytes,
                   let remote = try? DashboardStateDTO.memoized(legacyExport: data, correlatorKey: correlatorKey) {
                    effectivePeerStatus = peerFreshness.observe("peer", marker: remote.generatedAt ?? remote.updatedAt, now: now) ? "live" : "stale"
                    if effectivePeerStatus == "live", let encoded = stateBody(remote),
                       var object = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any] {
                        // #138: the first machine is named like every other
                        // one: the owner's label on this Mac, else (Linux) its
                        // hostname, else the neutral "Other machine". A Mac
                        // peer's fixed wire label "Other Mac" is never shown.
                        let name = PeerMachineNaming.label(viewerName: peerViewerLabel(), platform: remote.platform,
                                                           reportedName: remote.machineName) ?? PeerMachineNaming.fallbackLabel
                        object["machineName"] = name
                        // #138 (PR #219 round 2): the connection, as its usage
                        // import records it (`PeerConnectionList.usageSource`),
                        // so the page picks this machine's usage history by
                        // connection, never by a name another machine shares.
                        var machine: [String: Any] = ["origin": "peer", "name": name, "status": "live", "state": object]
                        machine["source"] = PeerConnectionList.usageSource(connectionID: PeerConnectionList.primaryID)
                        machines.append(machine)
                        machineIDs.append("peer")
                    }
                } else if peer.enabled && peerStatus == "live" { effectivePeerStatus = "unreachable" }
                // #94: every other machine this Mac reads, each polled on its
                // own and listed under its own name after the first. One that
                // is down or stale is simply absent; it never hides another.
                // Because an absent machine moves the later ones up the list,
                // a document with added machines also carries `machineIDs`
                // (additive and optional; a one-peer document is unchanged):
                // the page selects a machine by this identity, not its list
                // position, so an earlier machine dropping out or returning
                // never moves the selection onto another machine.
                let extraPeers = additionalPeers()
                for extra in extraPeers where extra.enabled && extra.status == "live" {
                    guard let data = extra.state, data.count <= maximumStateBytes,
                          let remote = try? DashboardStateDTO.memoized(legacyExport: data, correlatorKey: correlatorKey),
                          peerFreshness.observe("peer:" + extra.id, marker: remote.generatedAt ?? remote.updatedAt, now: now),
                          let encoded = stateBody(remote),
                          var object = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any] else { continue }
                    let name = PeerMachineNaming.label(viewerName: extra.viewerLabel, platform: remote.platform,
                                                       reportedName: remote.machineName) ?? PeerMachineNaming.fallbackLabel
                    object["machineName"] = name
                    var machine: [String: Any] = ["origin": "peer", "name": name, "status": "live", "state": object]
                    if extra.id != PeerConnectionList.primaryID {
                        machine["source"] = PeerConnectionList.usageSource(connectionID: extra.id)
                    }
                    machines.append(machine)
                    machineIDs.append("peer:" + extra.id)
                }
                var payload: [String: Any] = ["machines": machines, "local": ["status": live ? "live" : "stale"],
                                               "peer": ["enabled": peer.enabled, "status": effectivePeerStatus]]
                if let marker = dto.generatedAt ?? dto.updatedAt { payload["generatedAt"] = marker }
                if !extraPeers.isEmpty { payload["machineIDs"] = machineIDs }
                return json(200, payload, head: false)
            }
            guard let body = stateBody(dto, stale: decoded == "/state" ? !freshness(dto.generatedAt ?? dto.updatedAt, seconds: 30, now: now) : nil),
                  body.count <= maximumStateBytes else { return json(503, ["error": "state unavailable"], head: isHead) }
            return Response(status: 200, contentType: "application/json", body: body, headOnly: isHead, allow: nil, cacheControl: "no-cache")
        }

        // #170: one Analytics Tool/Profile/Project choice's history, read
        // when the page asks for it. Same access as `/api/usage-history`
        // (a dashboard read); its answer goes through the same projection.
        if decoded.hasPrefix(Self.historyFilterRoutePrefix) {
            guard let choice = UsageHistoryFilterReader.choice(routePath: decoded) else {
                return json(404, ["error": "filter choice not found"], head: isHead)
            }
            guard let historyFilter else { return json(404, ["error": "filter detail unavailable"], head: isHead) }
            // A read costs a second or more of ledger work; HEAD never runs it.
            guard !isHead else { return answer(405, "Method Not Allowed", allow: "GET") }
            switch historyFilter(choice) {
            case .success(let raw):
                guard let body = DashboardReportDTO.project(raw, kind: .history) else {
                    return json(503, ["error": "filter detail unavailable"], head: isHead)
                }
                return Response(status: 200, contentType: "application/json", body: body, headOnly: isHead, allow: nil, cacheControl: "no-cache")
            case .failure(.unknownChoice): return json(404, ["error": "filter choice not found"], head: isHead)
            case .failure(.busy):
                return retryLater(["error": "filter detail busy"], seconds: UsageHistoryFilterReader.busyRetrySeconds)
            case .failure(.limited(let seconds)):
                return retryLater(["error": "filter detail limited"], seconds: seconds)
            case .failure(.unavailable), .failure(.cancelled): return json(503, ["error": "filter detail unavailable"], head: isHead)
            }
        }
        if decoded == "/api/usage" || decoded == "/api/usage-history" {
            let history = decoded == "/api/usage-history"
            let name = history ? "usage history" : "usage summary"
            let source = history ? historySnapshot() : usageSnapshot()
            switch source {
            case .missing: return json(404, ["error": "\(name) not found"], head: isHead)
            case .invalid: return json(503, ["error": "\(name) unavailable"], head: isHead)
            case .data(let raw):
                guard let body = DashboardReportDTO.project(raw, kind: history ? .history : .usage) else {
                    return json(503, ["error": "\(name) unavailable"], head: isHead)
                }
                return Response(status: 200, contentType: "application/json", body: body, headOnly: isHead, allow: nil, cacheControl: "no-cache")
            }
        }
        var key: String
        let load: Asset
        if decoded == "/" || decoded == "/index.html" {
            key = "index.html"; load = page
        } else if decoded == "/blobworld" || decoded == "/blobworld/" {
            key = "index.html"; load = blobAsset
        } else if decoded.hasPrefix("/blobworld/") {
            key = String(decoded.dropFirst("/blobworld/".count)); load = blobAsset
            guard allowedAssets.contains(key) else { return answer(404, "Not Found", head: isHead) }
        } else { return answer(404, "Not Found", head: isHead) }
        guard let data = load(key) else { return answer(404, "Not Found", head: isHead) }
        guard data.count <= maximumAssetBytes else { return answer(413, "Payload Too Large", head: isHead) }
        let type: String
        if key.hasSuffix(".html") { type = "text/html; charset=utf-8" }
        else if key.hasSuffix(".js") { type = "application/javascript; charset=utf-8" }
        else if key.hasSuffix(".ttf") { type = "font/ttf" }
        else { type = "application/octet-stream" }
        return Response(status: 200, contentType: type, body: data, headOnly: isHead, allow: nil)
    }
}
