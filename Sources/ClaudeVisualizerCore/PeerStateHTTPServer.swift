// Visualizer's OWN peer-state listener (s113).
//
// Serves the already-exported ~/Library/Application Support/visualizer/state.json at /api/state on
// PeerRules.appStatePort so the "Other Mac" pane works app-to-app with no
// external service installed on either machine. Before this, peering depended
// on the separate Python dashboard service (:8077) running on the peer — a
// dependency that silently died with a reboot and read as a Visualizer
// regression.
//
// TRANSPORT IS A PLAIN BSD SOCKET, NOT Network.framework — deliberately.
// NWListener never delivers connections that arrive over the Tailscale utun
// interface: verified empirically (s113) with three side-by-side
// listeners — plain NWListener answered loopback but timed out on the Mac's
// 100.x tailnet address, while the old wildcard BSD socket answered both.
// This implementation uses explicit BSD binds per selected local
// IP instead of wildcard exposure; verify utun reachability on both Macs.
//
// Policy lives in Core (`PeerServingRules`, regression-tested). Contracts:
//   - loopback binds remain local; LAN and Tailscale addresses bind only when
//     their independent switches are on AND a valid key with the peer scope
//     exists (agent-cli). The remote/listener/Host scopes and the key in
//     X-Visualizer-Peer-Token are rechecked per request; public IPs are refused.
//   - loopback needs no key (this Mac reading itself) unless the owner turned
//     on "Require a key from this Mac too".
//   - GET/HEAD /api/state (and /state) only; no static files, no siblings.
//   - serves an explicit privacy projection. Peer data is never spliced in —
//     state.json is local-only by contract, so no A↔B echo loop can form.
//   - s128 (F-121): also GET/HEAD PeerUsageExchange.route — this Mac's own
//     usage document (peer-usage.bin, written by UsageHistoryPublisher from
//     the pinned installation only, never an imported fact), projected v2 bytes with an
//     ETag; a matching If-None-Match gets 304 and no body.
//
// It lives in Core (agent-cli) so its real sockets are tested on an injected
// port with an isolated key list and access log.
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

public final class PeerStateHTTPServer {
    private static let maximumHeaderBytes = 16 * 1024
    private static let maximumFileBytes = 8 * 1024 * 1024
    /// Socket-level read/write timeout. Blocking I/O bounded by SO_RCVTIMEO /
    /// SO_SNDTIMEO keeps the per-connection code straight-line while still
    /// guaranteeing a stalled client cannot hold a worker forever.
    private static let ioTimeout = timeval(tv_sec: 2, tv_usec: 0)
    /// Hard ceiling on concurrent connections. The only legitimate clients are
    /// two Macs polling every 15-60s; anything past this is dropped unread.
    private static let maximumConcurrentConnections = 16

    /// The configured port; `0` asks the kernel for one (tests).
    public let port: UInt16
    public let statePath: URL
    /// Set by a periodic collector. A Mac can deliberately keep a settled
    /// export unchanged and does not opt into this additional deadline.
    private let maximumStateAge: TimeInterval?
    public let usageFactsPath: URL?

    /// Listening descriptors by literal address; stopping one returns once
    /// it is closed.
    private lazy var listening = ListenerDescriptors(queue: acceptQueue)
    private let policyLock = NSLock()
    private var network = PeerNetworkSettings()
    private var listeningPort: UInt16?
    private var addressTimer: DispatchSourceTimer?
    /// The network (non-loopback) addresses listening now, sorted.
    public private(set) var addresses: [String] = []
    public private(set) var networkFailure: String?
    private var lastActive: Set<String> = []
    private var failedAddresses: Set<String> = []
    private var keyObserver: UUID?
    private var running = false
    private let keyStore: AccessKeyStore
    private let requireKeyOnThisMac: @Sendable () -> Bool
    private let shareSessionNames: @Sendable () -> Bool
    private let accessLog: ServerAccessLog
    private let interfaceAddresses: () -> Set<String>
    private let onAddressesChanged: () -> Void
    /// Where start/stop/update are called and the address timer runs; the
    /// main queue in the app.
    private let ownerQueue: DispatchQueue
    private let acceptQueue = DispatchQueue(label: "com.local.peer-state.accept", qos: .utility)
    private let connectionQueue = DispatchQueue(
        label: "com.local.peer-state.connections",
        qos: .utility,
        attributes: .concurrent
    )
    private let connectionCountLock = NSLock()
    private var connectionCount = 0
    /// The usage document is re-projected (decode + re-encode) before it may
    /// leave this Mac. For a large ledger that takes seconds, far past the
    /// 2-second connection deadline, so it is prepared here off the request
    /// path whenever the published file changes, and requests serve the last
    /// prepared copy. A superseded copy is still a whole, valid document.
    /// #177 C5: `usageServing` skips the projection when the file is verified
    /// output or an input it already projected (never serving that input).
    private struct PreparedUsage { let size: Int; let modified: Date; let wire: Data; let tag: String }
    private let usageLock = NSLock()
    private var preparedUsage: PreparedUsage?
    /// The stamp of a file that could not be projected; retried on the next change.
    private var failedUsageStamp: (size: Int, modified: Date)?
    private var preparingUsage = false
    private let usageQueue = DispatchQueue(label: "com.local.peer-state.usage", qos: .utility)
    public let usageServing: PeerUsageServing

    public init(port: UInt16 = UInt16(PeerRules.appStatePort), statePath: URL, usageFactsPath: URL? = nil,
                keyStore: AccessKeyStore, requireKeyOnThisMac: @escaping @Sendable () -> Bool = { false },
                shareSessionNames: @escaping @Sendable () -> Bool = { false },
                accessLog: ServerAccessLog = .shared,
                interfaceAddresses: @escaping () -> Set<String> = DashboardLocalHTTPServer.activeInterfaceAddresses,
                onAddressesChanged: @escaping () -> Void = {},
                ownerQueue: DispatchQueue = .main,
                verifiedUsageBytes: PeerUsageVerifiedBytes = .shared,
                maximumStateAge: TimeInterval? = nil) {
        self.usageServing = PeerUsageServing(verifiedBytes: verifiedUsageBytes)
        self.ownerQueue = ownerQueue
        ListenerOwnerQueue.adopt(ownerQueue)
        self.port = port
        self.statePath = statePath
        self.maximumStateAge = maximumStateAge
        self.usageFactsPath = usageFactsPath
        self.keyStore = keyStore
        self.requireKeyOnThisMac = requireKeyOnThisMac
        self.shareSessionNames = shareSessionNames
        self.accessLog = accessLog
        self.interfaceAddresses = interfaceAddresses
        self.onAddressesChanged = onAddressesChanged
    }

    /// The port actually listening (the kernel's choice for an injected 0).
    public var boundPort: UInt16? {
        policyLock.lock(); defer { policyLock.unlock() }
        return listeningPort
    }

    /// Every descriptor binds a literal address, never the wildcard. A network
    /// change revokes old descriptors; request admission also rechecks the switch.
    public func start(network: PeerNetworkSettings, onReady: @escaping () -> Void,
                      onFailure: @escaping (Error) -> Void) {
        guard listening.isEmpty else { return }
        policyLock.lock(); self.network = network; policyLock.unlock()
        let attempts = port == 0 ? 5 : 1
        var bound = false
        var lastCode: Int32 = 0
        for _ in 0..<attempts {
            guard let (v4, chosen) = openSocket("127.0.0.1", port: port) else { lastCode = errno; break }
            guard let (v6, _) = openSocket("::1", port: chosen) else {
                lastCode = errno
                close(v4)
                if port == 0 && lastCode == EADDRINUSE { continue }
                break
            }
            policyLock.lock(); listeningPort = chosen; policyLock.unlock()
            watch(v4, listener: "127.0.0.1")
            watch(v6, listener: "::1")
            bound = true
            break
        }
        guard bound else {
            let error = Self.startError(port: port, code: lastCode)
            stop(); onFailure(error); return
        }
        running = true
        keyObserver = keyStore.addObserver { [weak self] in self?.keysChanged() }
        refreshAddresses()
        // Every 2 seconds: interface changes, and a key expiring.
        let timer = DispatchSource.makeTimerSource(queue: ownerQueue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            self?.refreshAddresses()
            self?.prepareUsageFactsIfChanged()
        }
        addressTimer = timer
        timer.resume()
        prepareUsageFactsIfChanged()
        onReady()
    }

    public func update(network: PeerNetworkSettings) {
        policyLock.lock(); self.network = network; policyLock.unlock()
        refreshAddresses()
    }

    /// Re-evaluates the network binds now: the key list or "Require a key
    /// from this Mac too" changed. Safe to call when stopped.
    public func refreshAccess() {
        refreshAddresses()
    }

    public func stop() {
        policyLock.lock(); network = .init(); listeningPort = nil; policyLock.unlock()
        running = false
        if let keyObserver { keyStore.removeObserver(keyObserver) }
        keyObserver = nil
        addressTimer?.cancel(); addressTimer = nil
        // Returns once every descriptor is closed, so starting again binds a
        // port nothing of this listener holds any more (#54).
        listening.stopAll()
        addresses = []
        lastActive = []
        failedAddresses = []
    }
    deinit { stop() }

    /// Why one network is open or closed, for Settings and `network status`.
    public func networkStatus(_ scope: DashboardNetworkScope) -> ListenerNetworkStatus {
        policyLock.lock(); let policy = network; policyLock.unlock()
        return ListenerNetworkStatus.evaluate(
            network: scope, listenerRunning: running, wanted: policy.allows(scope),
            keyStoreAvailable: policy.permitsKeyless(scope) || keyStore.isAvailable,
            hasValidKey: policy.permitsKeyless(scope) || keyStore.hasValidKey(for: .peer),
            activeAddresses: lastActive, boundAddresses: listening.addresses, failedAddresses: failedAddresses)
    }

    /// A key-list change rebinds on the owner queue: at once when made there.
    private func keysChanged() {
        ListenerOwnerQueue.perform(on: ownerQueue) { [weak self] in self?.refreshAccess() }
    }

    /// Opens, binds and listens one literal address; returns the descriptor
    /// and the port it is bound to, or nil with `errno` set — EADDRINUSE when
    /// another program holds the port. It never takes over another program's
    /// port, and still rebinds one only TIME_WAIT holds (`ListenerSocket`).
    private func openSocket(_ address: String, port: UInt16) -> (Int32, UInt16)? {
        ListenerSocket.open(address, port: port, backlog: 16)
    }

    private func watch(_ fd: Int32, listener address: String) {
        listening.add(fd, address: address) { [weak self] in self?.acceptPending(fd, listener: address) }
    }

    /// How many times a network (non-loopback) address was tried, opened or
    /// refused (tests and diagnostics).
    public private(set) var networkBindAttempts = 0

    /// Rebinds the network addresses: interface changes, the switches, and
    /// the key list (no valid peer key means loopback only). The 2-second
    /// tick runs this too, so an address macOS refused (a port still held by
    /// a connection in TIME_WAIT, an interface not ready yet) is tried again
    /// on every tick, never left closed until an interface changes.
    private func refreshAddresses() {
        guard running, let port = boundPort else { return }
        policyLock.lock(); let policy = network; policyLock.unlock()
        let previousFailure = networkFailure
        let active = interfaceAddresses()
        lastActive = active
        let wanted = policy.authorizedAddresses(from: active, hasValidKey: keyStore.hasValidKey(for: .peer))
        let closing = listening.addresses.subtracting(wanted)
        // Returns once those descriptors are closed, before any address is
        // bound again (a revoke and a new key rebind the same one).
        listening.stop(closing)
        networkFailure = nil
        failedAddresses = []
        for address in wanted.subtracting(listening.addresses).sorted() {
            networkBindAttempts += 1
            if let (fd, _) = openSocket(address, port: port) {
                watch(fd, listener: address)
            } else {
                let code = errno
                failedAddresses.insert(address)
                networkFailure = ListenerSocket.failure(address: address, port: port, code: code)
            }
        }
        let current = listening.addresses.filter { DashboardNetworkScope.classify($0) != .loopback }.sorted()
        let changed = current != addresses || previousFailure != networkFailure
        addresses = current
        // The 2-second tick runs this too; only a visible change is reported.
        if changed || !closing.isEmpty { onAddressesChanged() }
    }

    // MARK: - Accept loop

    private func acceptPending(_ fd: Int32, listener: String) {
        while true {
            var addr = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let client = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &len) }
            }
            guard client >= 0 else { return }
            let deadline = ConnectionDeadline(seconds: 2)
            connectionCountLock.lock()
            let overloaded = connectionCount >= Self.maximumConcurrentConnections
            if !overloaded { connectionCount += 1 }
            connectionCountLock.unlock()
            if overloaded { close(client); continue }
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            var yes: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            var timeout = Self.ioTimeout
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let remote = Self.remoteLiteral(addr)
            connectionQueue.async { [weak self] in
                guard let self else { close(client); return }
                self.serve(client: client, remoteHost: remote, listener: listener, deadline: deadline)
                close(client)
                self.connectionCountLock.lock()
                self.connectionCount -= 1
                self.connectionCountLock.unlock()
            }
        }
    }

    private static func remoteLiteral(_ addr: sockaddr_storage) -> String? {
        var storage = addr
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        switch Int32(storage.ss_family) {
        case AF_INET6:
            let ok = withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                    var address = sin6.pointee.sin6_addr
                    return inet_ntop(AF_INET6, &address, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil
                }
            }
            return ok ? String(cString: buffer) : nil
        case AF_INET:
            let ok = withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    var address = sin.pointee.sin_addr
                    return inet_ntop(AF_INET, &address, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil
                }
            }
            return ok ? String(cString: buffer) : nil
        default:
            return nil
        }
    }

    // MARK: - Per-connection handling (blocking I/O, timeout-bounded)

    /// One answer plus what the access log needs to say about it.
    private struct Answer {
        let bytes: Data
        var keyName: String? = nil
        var outcome: AccessKeyOutcome? = nil
    }

    private func serve(client: Int32, remoteHost: String?, listener: String, deadline: ConnectionDeadline) {
        let watchdog = ConnectionDeadlineGuard(descriptor: client, deadline: deadline)
        defer { watchdog.cancel() }
        func write(_ fd: Int32, _ data: Data) { self.write(fd, data, deadline: deadline) }
        policyLock.lock(); let policy = network; policyLock.unlock()
        guard let remote = remoteHost,
              PeerServingRules.allows(remoteHost: remote, listenerHost: listener, network: policy) else {
            accessLog.record(listener: ListenerAccess.peerListener, client: remoteHost, route: "refused", status: 403)
            write(client, httpResponse(status: 403, body: Data("Forbidden".utf8), contentType: "text/plain"))
            return
        }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !buffer.suffixContainsHeaderEnd() {
            guard deadline.prepare(client) else { return }
            let count = recv(client, &chunk, chunk.count, 0)
            guard count > 0 else { return }  // EOF, timeout, or error → drop
            buffer.append(contentsOf: chunk[0..<count])
            if buffer.count > Self.maximumHeaderBytes {
                write(client, httpResponse(
                    status: 431,
                    body: Data("Request Header Fields Too Large".utf8),
                    contentType: "text/plain"
                ))
                return
            }
        }
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return }
        let answer = respond(
            toRequestHead: buffer.subdata(in: 0..<headerEnd.lowerBound),
            remoteHost: remote, listener: listener
        )
        accessLog.record(listener: ListenerAccess.peerListener, client: remote, route: "request",
                         status: Self.statusCode(of: answer.bytes), key: answer.keyName, auth: answer.outcome)
        write(client, answer.bytes)
    }

    /// Status from "HTTP/1.1 NNN" for the access log; never reads headers or body.
    private static func statusCode(of response: Data) -> Int {
        guard response.count >= 12,
              let code = Int(String(decoding: response[response.startIndex + 9 ..< response.startIndex + 12], as: UTF8.self))
        else { return 0 }
        return code
    }

    private func write(_ fd: Int32, _ data: Data, deadline: ConnectionDeadline) {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard var cursor = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                guard deadline.prepare(fd, writing: true) else { return }
                let sent = send(fd, cursor, remaining, 0)
                guard sent > 0 else { return }
                cursor += sent
                remaining -= sent
            }
        }
    }

    /// Why the loopback bind failed. Another program on the port reads like
    /// the dashboard's refusal: "Port 8078 is in use by another program".
    private static func startError(port: UInt16, code: Int32) -> Error {
        let message = code == EADDRINUSE
            ? inUseSentence(port: port)
            : "bind/listen on loopback:\(port): \(String(cString: strerror(code)))"
        return NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: message])
    }

    static func inUseSentence(port: UInt16) -> String {
        "Port \(port) is in use by another program"
    }

    /// What Settings and `network status` say when the listener could not
    /// start on `port`. "Port 8078 is in use by another program" is already
    /// a whole sentence and is shown as it is; any other failure says which
    /// port it was about.
    public static func startFailureSentence(_ error: Error, port: UInt16) -> String {
        let message = error.localizedDescription
        return message == inUseSentence(port: port) ? message : "Could not listen on port \(port): \(message)"
    }

    // MARK: - Request → response

    private func respond(toRequestHead headerData: Data, remoteHost: String, listener: String) -> Answer {
        policyLock.lock(); let policy = network; policyLock.unlock()
        guard PeerServingRules.allows(remoteHost: remoteHost, listenerHost: listener, network: policy) else {
            return Answer(bytes: httpResponse(status: 403, body: Data("Forbidden".utf8), contentType: "text/plain"))
        }
        guard let head = String(data: headerData, encoding: .utf8) else {
            return Answer(bytes: httpResponse(status: 400, body: Data("Bad Request".utf8), contentType: "text/plain"))
        }
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").components(separatedBy: " ")
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty }),
              parts[2] == "HTTP/1.1", parts[1].hasPrefix("/") else {
            return Answer(bytes: httpResponse(status: 400, body: Data("Bad Request".utf8), contentType: "text/plain"))
        }
        var hostHeaders: [String] = []
        var tokenHeaders: [String] = []
        var ifNoneMatch: String?
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else {
                return Answer(bytes: httpResponse(status: 400, body: Data("Bad Request".utf8), contentType: "text/plain"))
            }
            let name = line[..<colon].lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if name == "host" {
                hostHeaders.append(value)
            } else if name == "x-visualizer-peer-token" {
                tokenHeaders.append(value)
            } else if name == "if-none-match" {
                ifNoneMatch = value
            }
        }
        guard hostHeaders.count == 1, let hostHeader = hostHeaders.first,
              PeerServingRules.isAllowedHostHeader(hostHeader, listenerHost: listener, network: policy) else {
            return Answer(bytes: httpResponse(status: 403, body: Data("Forbidden".utf8), contentType: "text/plain"))
        }

        policyLock.lock(); let currentPolicy = network; policyLock.unlock()
        let store = keyStore
        let key = PeerServingRules.authorizesKey(tokenHeaders, listenerHost: listener,
                                                 requireKeyOnThisMac: requireKeyOnThisMac(), network: currentPolicy) { presented in
            store.verify(presented, scope: .peer)
        }
        guard PeerServingRules.allows(remoteHost: remoteHost, listenerHost: listener, network: currentPolicy),
              key.granted else {
            return Answer(bytes: httpResponse(status: 403, body: Data("Forbidden".utf8), contentType: "text/plain"),
                          keyName: key.keyName, outcome: key.outcome)
        }
        if let identity = key.identity, let scope = DashboardNetworkScope.classify(listener) {
            keyStore.recordUse(identity, clientKind: ListenerAccess.clientKind(scope), listener: ListenerAccess.peerListener)
        }
        func granted(_ bytes: Data) -> Answer { Answer(bytes: bytes, keyName: key.keyName, outcome: key.outcome) }

        switch PeerServingRules.decision(method: parts[0], path: parts[1], remoteHost: remoteHost,
                                         listenerHost: listener, network: currentPolicy) {
        case .forbidden:
            return granted(httpResponse(status: 403, body: Data("Forbidden".utf8), contentType: "text/plain"))
        case .methodNotAllowed:
            return granted(httpResponse(
                status: 405,
                body: Data("Method Not Allowed".utf8),
                contentType: "text/plain",
                additionalHeaders: [("Allow", "GET, HEAD")]
            ))
        case .notFound:
            return granted(httpResponse(status: 404, body: Data("Not Found".utf8), contentType: "text/plain"))
        case .state:
            return granted(stateResponse())
        case .stateHeadersOnly:
            return granted(headersOnly(from: stateResponse()))
        case .usageFacts:
            return granted(usageFactsResponse(ifNoneMatch: ifNoneMatch))
        case .usageFactsHeadersOnly:
            return granted(headersOnly(from: usageFactsResponse(ifNoneMatch: ifNoneMatch)))
        }
    }

    /// Cheap stamp check; the projection itself runs on `usageQueue`, one at a time.
    public func prepareUsageFactsIfChanged() {
        guard let usageFactsPath,
              let attributes = try? FileManager.default.attributesOfItem(atPath: usageFactsPath.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              let modified = attributes[.modificationDate] as? Date else { return }
        usageLock.lock()
        let current = preparedUsage.map { $0.size == size && $0.modified == modified } ?? false
        let failed = failedUsageStamp.map { $0.size == size && $0.modified == modified } ?? false
        let busy = preparingUsage
        if !current && !failed && !busy { preparingUsage = true }
        usageLock.unlock()
        guard !current, !failed, !busy else { return }
        let serving = usageServing
        usageQueue.async { [weak self] in
            var unprojectable = false
            let prepared: PreparedUsage? = {
                guard size > 0, size <= PeerUsageExchange.maximumCompressedBytes,
                      let raw = try? Data(contentsOf: usageFactsPath),
                      raw.count == size else { return nil }
                guard let answer = serving.prepare(raw) else { unprojectable = true; return nil }
                return PreparedUsage(size: size, modified: modified, wire: answer.wire, tag: answer.tag)
            }()
            guard let self else { return }
            self.usageLock.lock()
            if let prepared {
                self.preparedUsage = prepared
                self.failedUsageStamp = nil
            } else if unprojectable {
                // A read that failed is tried again on the next tick; bytes
                // that cannot be projected wait for the file to change.
                self.failedUsageStamp = (size, modified)
            }
            self.preparingUsage = false
            self.usageLock.unlock()
        }
    }

    /// Waits briefly for a projection in flight (tests and first launch).
    public func waitForPreparedUsageFacts(timeout: TimeInterval = 30) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            usageLock.lock(); let done = !preparingUsage && preparedUsage != nil; usageLock.unlock()
            if done { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    private func usageFactsResponse(ifNoneMatch: String?) -> Data {
        prepareUsageFactsIfChanged()
        usageLock.lock(); let prepared = preparedUsage; usageLock.unlock()
        guard let prepared else {
            let body = Data("{\"detail\":\"usage document is not published yet\"}".utf8)
            return httpResponse(status: 503, body: body, contentType: "application/json")
        }
        let data = prepared.wire
        let tag = prepared.tag
        if let ifNoneMatch, ifNoneMatch == tag {
            return httpResponse(status: 304, body: Data(), contentType: "application/octet-stream",
                                additionalHeaders: [("ETag", tag)])
        }
        return httpResponse(status: 200, body: data, contentType: "application/octet-stream",
                            additionalHeaders: [("ETag", tag)])
    }

    private func stateResponse() -> Data {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: statePath.path),
              let size = attributes[.size] as? NSNumber, size.intValue <= Self.maximumFileBytes,
              let data = try? Data(contentsOf: statePath), data.count <= Self.maximumFileBytes,
              !data.isEmpty else {
            let body = Data("{\"detail\":\"state file is missing or unreadable\"}".utf8)
            return httpResponse(status: 503, body: body, contentType: "application/json")
        }
        // Names are an explicit opt-in for this listener only. The projection
        // still rejects private paths, credentials and unknown fields.
        guard let safe = try? NetworkStateProjection.encode(data, keepDisplayNames: shareSessionNames(),
                                                            maximumAge: maximumStateAge) else {
            return httpResponse(status: 503, body: Data("{\"detail\":\"state unavailable\"}".utf8), contentType: "application/json")
        }
        return httpResponse(status: 200, body: safe, contentType: "application/json")
    }

    // MARK: - Response framing

    private func headersOnly(from response: Data) -> Data {
        guard let headerEnd = response.range(of: Data("\r\n\r\n".utf8)) else { return response }
        return response.subdata(in: 0..<headerEnd.upperBound)
    }

    private func httpResponse(
        status: Int,
        body: Data,
        contentType: String,
        additionalHeaders: [(String, String)] = []
    ) -> Data {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 304: reason = "Not Modified"
        case 400: reason = "Bad Request"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 431: reason = "Request Header Fields Too Large"
        case 503: reason = "Service Unavailable"
        default:  reason = "OK"
        }
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store, no-cache, must-revalidate, max-age=0\r\n"
        for (name, value) in additionalHeaders {
            head += "\(name): \(value)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }
}

private extension Data {
    /// True once the buffered request contains the end-of-headers marker.
    func suffixContainsHeaderEnd() -> Bool {
        range(of: Data("\r\n\r\n".utf8)) != nil
    }
}

/// How the two keyed listeners (the web dashboard and the Other Mac
/// listener) bind one literal address.
///
/// On macOS the first bind runs WITHOUT SO_REUSEADDR. That option lets a bind
/// to 127.0.0.1:P succeed while another program listens on 0.0.0.0:P, and the
/// more specific socket then takes that program's connections — the app's
/// dashboard would quietly take over the port of a dashboard service already
/// running on this Mac. When the plain bind reports "address in use", binds
/// decide what holds the port, never a connection attempt (wave 5): this
/// Mac's own Tailscale IPv6 address does not answer a connection to a closed
/// port at all, so closed connections in TIME_WAIT there read as "in use"
/// for half a minute, and every 2-second retry waited on the owner queue
/// (the main queue in the app).
///
/// * A throwaway socket of the same family, with SO_REUSEADDR (and IPv6 only,
///   for IPv6), binds the family's wildcard — 0.0.0.0:P or [::]:P — without
///   listening, and is closed again. When that bind fails, another program
///   holds the wildcard (a dual-stack [::] socket holds it for IPv4 too): the
///   port is "in use" (errno EADDRINUSE) and nothing is taken over.
/// * Otherwise the real bind is retried WITH SO_REUSEADDR. Closed connections
///   in TIME_WAIT (this listener served there a moment ago and was switched
///   off, or its last key was revoked) no longer block it; a program bound to
///   the very same address still does, so that is "in use" as well.
public enum ListenerSocket {
    /// Opens, binds and listens one literal address, non-blocking. Returns the
    /// descriptor and the port it is bound to (the kernel's choice for port
    /// 0), or nil with `errno` set — EADDRINUSE when another program holds
    /// the port. The caller owns the descriptor and closes it.
    public static func open(_ address: String, port: UInt16, backlog: Int32) -> (Int32, UInt16)? {
        #if os(Linux)
        // Linux needs SO_REUSEADDR on both the socket that served the
        // connection now in TIME_WAIT and its replacement (#55). A live
        // TCP listener still blocks an overlapping bind, including a wildcard.
        return bindAndListen(address, port: port, backlog: backlog, reuseAddress: true)
        #else
        if let opened = bindAndListen(address, port: port, backlog: backlog, reuseAddress: false) { return opened }
        let code = errno
        guard code == EADDRINUSE, port != 0 else { errno = code; return nil }
        guard let (family, _, _) = socketAddress(address, port: port),
              !wildcardIsHeld(family: family, port: port) else {
            errno = EADDRINUSE
            return nil
        }
        return bindAndListen(address, port: port, backlog: backlog, reuseAddress: true)
        #endif
    }

    /// The sentence for a network address that could not be opened.
    static func failure(address: String, port: UInt16, code: Int32) -> String {
        code == EADDRINUSE
            ? "Could not listen on \(address): port \(port) is in use by another program"
            : "Could not listen on \(address):\(port) (error \(code))"
    }

    /// Whether another program holds the family's wildcard address on
    /// `port`: a throwaway socket with SO_REUSEADDR (IPv6 only, for IPv6)
    /// cannot bind it. It never listens and is closed at once, so it takes
    /// nothing over and waits for nothing. Failing even to ask counts as held.
    static func wildcardIsHeld(family: Int32, port: UInt16) -> Bool {
        guard let (_, storage, length) = socketAddress(family == AF_INET6 ? "::" : "0.0.0.0", port: port) else {
            return true
        }
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        var one: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, size) == 0 else { return true }
        if family == AF_INET6 {
            guard setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &one, size) == 0 else { return true }
        }
        var target = storage
        let bound = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        return bound != 0
    }

    private static func bindAndListen(_ address: String, port: UInt16, backlog: Int32,
                                      reuseAddress: Bool) -> (Int32, UInt16)? {
        guard let (family, storage, length) = socketAddress(address, port: port) else { errno = EINVAL; return nil }
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        if reuseAddress {
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        if family == AF_INET6 {
            _ = setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        var target = storage
        let bound = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        guard bound == 0, listen(fd, backlog) == 0, let actual = DashboardLocalHTTPServer.localPort(fd) else {
            let code = errno; close(fd); errno = code; return nil
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        return (fd, actual)
    }

    /// A literal IPv4 or IPv6 address and a port, as a socket address.
    private static func socketAddress(_ address: String, port: UInt16) -> (Int32, sockaddr_storage, socklen_t)? {
        var storage = sockaddr_storage()
        if address.contains(":") {
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = port.bigEndian
            guard address.withCString({ inet_pton(AF_INET6, $0, &addr.sin6_addr) }) == 1 else { return nil }
            withUnsafeMutableBytes(of: &storage) { raw in
                withUnsafeBytes(of: &addr) { raw.copyMemory(from: $0) }
            }
            return (AF_INET6, storage, socklen_t(MemoryLayout<sockaddr_in6>.size))
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard address.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else { return nil }
        withUnsafeMutableBytes(of: &storage) { raw in
            withUnsafeBytes(of: &addr) { raw.copyMemory(from: $0) }
        }
        return (AF_INET, storage, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
}

/// 1.5.16 — the name the owner gives the OTHER Mac on this Mac ("Studio",
/// "build-box"). It stays on this Mac; nothing is sent. Empty means "Other Mac".
public enum PeerMachineName {
    public static let defaultsKey = "peerViewedMachineName"
    /// 1.5.15 stored a sender-side name here. Owners typed the name of the Mac
    /// they were VIEWING, so it is adopted once as the viewer-side name.
    public static let legacySenderKey = "peerMachineName"
    public static let maximumLength = 32

    public static func sanitized(_ raw: String?) -> String? {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        let name = String(trimmed.prefix(maximumLength))
        return DashboardSafeLabel.allows(name) ? name : nil
    }

    public static func stored(_ defaults: UserDefaults = .standard) -> String? {
        sanitized(defaults.string(forKey: defaultsKey))
    }

    /// The viewer-side name, adopting a 1.5.15 value once and removing it.
    public static func migrated(_ defaults: UserDefaults = .standard) -> String? {
        if defaults.object(forKey: defaultsKey) == nil, let legacy = sanitized(defaults.string(forKey: legacySenderKey)) {
            defaults.set(legacy, forKey: defaultsKey)
        }
        defaults.removeObject(forKey: legacySenderKey)
        return stored(defaults)
    }
}
