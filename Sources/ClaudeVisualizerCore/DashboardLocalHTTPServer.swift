#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Opt-in in-process web dashboard. Construction never binds a socket.
///
/// It lives in Core (agent-cli) so the real sockets can be exercised by the
/// regression suite on an injected port, with an isolated key list and access
/// log, instead of only through the app.
///
/// Who may read it:
///
/// * this Mac's loopback address needs no key, unless the owner turned on
///   "Require a key from this Mac too" — then loopback behaves exactly like a
///   network address;
/// * local network needs a dashboard key; Tailscale trusts the tailnet unless
///   "Require a key on Tailscale too" is on. Each exposure switch is opt-in.
///   Tailscale sockets are bound to the tunnel interface as well as its IP,
///   and the peer address must match its scope. Headers cannot grant access.
///   Key changes/expiry re-evaluate key-required binds, not keyless access;
/// * a client on a key-required network signs in at `/login` (a per-key session
///   cookie) or sends the key in an `Authorization` header on read routes.
///   Every presented credential from a network client goes through the
///   per-client sign-in throttle (each client counts by its full address;
///   rotating IPv6 addresses outside Tailscale also count by their /64).
///
/// It never takes its port over from another program already listening there
/// (for example a dashboard service on 0.0.0.0): see `ListenerSocket`.
public final class DashboardLocalHTTPServer {
    public enum Status: Equatable {
        case stopped
        case ready
        case unavailable(String)
    }

    public private(set) var status: Status = .stopped
    private let queue = DispatchQueue(label: "com.local.dashboard.accept", qos: .utility)
    private let workers = DispatchQueue(label: "com.local.dashboard.requests", qos: .utility, attributes: .concurrent)
    private let lock = NSLock()
    private var inFlight = 0
    /// Listening descriptors by literal address; stopping one returns once
    /// it is closed.
    private lazy var listening = ListenerDescriptors(queue: queue)
    private var network = DashboardNetworkSettings()
    private let loginBackoff = DashboardLoginBackoff()
    private let sessions = DashboardAccessSessions()
    private var authorizationGeneration: UInt64 = 0
    /// The network (non-loopback) addresses listening now, sorted.
    public private(set) var addresses: [String] = []
    public private(set) var networkFailure: String?
    private var addressTimer: DispatchSourceTimer?
    private var pendingAddresses: Set<String>?
    private var pendingSince: Date?
    /// The interface addresses seen at the last rebind, and those macOS
    /// refused, for the per-network closed reason.
    private var lastActive: Set<String> = []
    private var failedAddresses: Set<String> = []
    /// Whether a dashboard key was valid at the last rebind; the timer
    /// compares against it to notice an expiry.
    private var remoteKeyValid = false
    private var keyObserver: UUID?
    private let onAddressesChanged: () -> Void
    private let configuredPort: UInt16
    private var listeningPort: UInt16?
    private let keyStore: AccessKeyStore
    private let requireKeyOnThisMac: @Sendable () -> Bool
    private let accessLog: ServerAccessLog
    private let interfaceAddresses: () -> Set<String>
    private let ownerQueue: DispatchQueue
    private let statePath: URL
    private let shareSessionNames: @Sendable () -> Bool
    private let usagePath: URL
    private let historyPath: URL
    /// #170: reads one Analytics choice's history for `/api/usage-history/filter/...`.
    private let historyFilter: UsageHistoryFilterReader?
    private let page: URL?
    private let blobRoot: URL?
    /// #188: the app's one Blob World document (this machine plus the other
    /// machines' fresh rows), served on `/state` so the web Blob World shows
    /// the same machines as the app's. Nil keeps `/state` local-only.
    private let blobWorldScene: BlobWorldSceneState?
    /// #188: where `/state` reads Blob World's export. The app passes its
    /// launch-owned snapshot (the file its own Blob World reads), so both
    /// serve the same document. Nil reads `statePath`. Used only with a scene.
    private let blobWorldStatePath: URL?
    /// #194: notes each answered request, so the energy saver counts a
    /// connected web-dashboard client as someone looking.
    private let clientActivity: DashboardClientActivity?
    private var correlatorKey: Data?
    // Snapshot expires even if the peer stops answering and sends no callback.
    private var peer: (enabled: Bool, status: String, state: Data?, receivedAt: Date?) = (false, "off", nil, nil)
    // The name the owner gave the other machine on this Mac (P6). Only a Linux
    // peer is shown by it; it is sanitized when used.
    private var peerViewerName: String?
    public func updatePeer(enabled: Bool, status: String, rawState: Data?, viewerLabel: String? = nil) {
        lock.lock()
        let accepted = rawState.flatMap { $0.count <= DashboardLocalHTTP.maximumStateBytes ? $0 : nil }
        peer = (enabled, status, accepted, accepted == nil ? nil : Date())
        peerViewerName = viewerLabel
        lock.unlock()
    }
    private func peerViewerLabel() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return peerViewerName
    }
    private func peerSnapshot() -> (enabled: Bool, status: String, state: Data?) {
        lock.lock()
        defer { lock.unlock() }
        guard peer.enabled else { return (false, "off", nil) }
        guard peer.status == "live", let at = peer.receivedAt,
              Date().timeIntervalSince(at) <= DomainTiming.Peer.snapshotStaleAfter else {
            return (true, peer.status == "live" ? "stale" : peer.status, nil)
        }
        return (true, "live", peer.state)
    }

    // #94: the other machines this Mac reads besides the first, by peer
    // connection id, in the order they were first pushed. Each expires on its
    // own clock exactly like the first machine's snapshot.
    private var additionalPeers: [String: (enabled: Bool, status: String, state: Data?, receivedAt: Date?, viewerName: String?)] = [:]
    private var additionalPeerOrder: [String] = []
    public func updatePeer(id: String, enabled: Bool, status: String, rawState: Data?, viewerLabel: String? = nil) {
        lock.lock()
        let accepted = rawState.flatMap { $0.count <= DashboardLocalHTTP.maximumStateBytes ? $0 : nil }
        if additionalPeers[id] == nil { additionalPeerOrder.append(id) }
        additionalPeers[id] = (enabled, status, accepted, accepted == nil ? nil : Date(), viewerLabel)
        lock.unlock()
    }
    public func removePeer(id: String) {
        lock.lock()
        additionalPeers[id] = nil
        additionalPeerOrder.removeAll { $0 == id }
        lock.unlock()
    }
    private func additionalPeerSnapshots() -> [DashboardLocalHTTP.AdditionalPeerSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        return additionalPeerOrder.compactMap { id in
            guard let entry = additionalPeers[id] else { return nil }
            guard entry.enabled else {
                return .init(id: id, enabled: false, status: "off", state: nil, viewerLabel: entry.viewerName)
            }
            guard entry.status == "live", let at = entry.receivedAt,
                  now.timeIntervalSince(at) <= DomainTiming.Peer.snapshotStaleAfter else {
                return .init(id: id, enabled: true, status: entry.status == "live" ? "stale" : entry.status,
                             state: nil, viewerLabel: entry.viewerName)
            }
            return .init(id: id, enabled: true, status: "live", state: entry.state, viewerLabel: entry.viewerName)
        }
    }

    /// - Parameters:
    ///   - onAddressesChanged: called on the owner queue after every rebind.
    ///   - port: the listening port; `0` asks the kernel for one (tests). The
    ///     loopback IPv4 address binds first and every other address reuses
    ///     the port it got, read back through `boundPort`.
    ///   - keyStore: the key list that decides network access.
    ///   - requireKeyOnThisMac: read per request, from any thread.
    ///   - shareSessionNames: the same per-request switch used by the peer server.
    ///   - page, blobRoot: the bundled dashboard page and Blob World folder.
    ///   - interfaceAddresses: this Mac's network addresses (a seam for tests).
    ///   - ownerQueue: where start/stop/update are called and the address
    ///     timer runs; the main queue in the app.
    public init(onAddressesChanged: @escaping () -> Void = {},
                port: UInt16 = DashboardLocalHTTP.port,
                keyStore: AccessKeyStore,
                requireKeyOnThisMac: @escaping @Sendable () -> Bool = { false },
                shareSessionNames: @escaping @Sendable () -> Bool = { false },
                statePath: URL = VisualizerPaths.file("state.json"),
                usagePath: URL = VisualizerPaths.file("usage-summary.json"),
                historyPath: URL = VisualizerPaths.file("usage-history.json"),
                historyFilter: UsageHistoryFilterReader? = nil,
                page: URL? = nil,
                blobRoot: URL? = nil,
                blobWorldScene: BlobWorldSceneState? = nil,
                blobWorldStatePath: URL? = nil,
                accessLog: ServerAccessLog = .shared,
                interfaceAddresses: @escaping () -> Set<String> = DashboardLocalHTTPServer.activeInterfaceAddresses,
                ownerQueue: DispatchQueue = .main,
                clientActivity: DashboardClientActivity? = nil) {
        self.onAddressesChanged = onAddressesChanged
        self.clientActivity = clientActivity
        self.ownerQueue = ownerQueue
        ListenerOwnerQueue.adopt(ownerQueue)
        self.configuredPort = port
        self.keyStore = keyStore
        self.requireKeyOnThisMac = requireKeyOnThisMac
        self.statePath = statePath
        self.shareSessionNames = shareSessionNames
        self.usagePath = usagePath
        self.historyPath = historyPath
        self.historyFilter = historyFilter
        self.page = page
        self.blobRoot = blobRoot
        self.blobWorldScene = blobWorldScene
        self.blobWorldStatePath = blobWorldStatePath
        self.accessLog = accessLog
        self.interfaceAddresses = interfaceAddresses
    }

    /// The port actually listening (the kernel's choice for an injected 0).
    public var boundPort: UInt16? {
        lock.lock(); defer { lock.unlock() }
        return listeningPort
    }

    /// Open sign-in sessions (tests and diagnostics).
    public var sessionCount: Int { sessions.count }

    /// Synchronous loopback bind is mandatory. Remote address failures stay visible
    /// but cannot take the local dashboard away. Every socket binds a literal IP.
    @discardableResult public func start(network: DashboardNetworkSettings = .init()) -> Status {
        guard listening.isEmpty else { return status }
        do {
            correlatorKey = try DashboardAccountCorrelator.installationKey(in: statePath.deletingLastPathComponent())
        } catch {
            status = .unavailable("Dashboard account privacy key is unavailable")
            return status
        }
        lock.lock()
        self.network = network
        authorizationGeneration &+= 1
        lock.unlock()
        sessions.removeAll()
        if let failure = bindLoopback() {
            stop()
            status = .unavailable(failure)
            return status
        }
        status = .ready
        keyObserver = keyStore.addObserver { [weak self] in self?.keysChanged() }
        refreshAddresses()
        let timer = DispatchSource.makeTimerSource(queue: ownerQueue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in self?.observeAddresses() }
        addressTimer = timer
        timer.resume()
        return status
    }

    /// Binds 127.0.0.1 then ::1 on one port. With an injected port 0 the
    /// kernel's choice for IPv4 may be taken on IPv6; a few fresh tries make
    /// that collision harmless. Returns a failure sentence, or nil.
    private func bindLoopback() -> String? {
        let attempts = configuredPort == 0 ? 5 : 1
        var lastCode: Int32 = 0
        for _ in 0..<attempts {
            guard let (v4, port) = openSocket("127.0.0.1", port: configuredPort) else {
                lastCode = errno
                break
            }
            guard let (v6, _) = openSocket("::1", port: port) else {
                lastCode = errno
                close(v4)
                if configuredPort == 0 && lastCode == EADDRINUSE { continue }
                break
            }
            lock.lock(); listeningPort = port; lock.unlock()
            watch(v4, address: "127.0.0.1")
            watch(v6, address: "::1")
            return nil
        }
        return lastCode == EADDRINUSE
            ? "Port \(configuredPort) is in use by another program"
            : "Dashboard cannot listen on port \(configuredPort) (error \(lastCode))"
    }

    public func update(network: DashboardNetworkSettings) {
        lock.lock()
        let changed = self.network != network
        self.network = network
        if changed { authorizationGeneration &+= 1 }
        lock.unlock()
        // A session belongs to the settings it was issued under.
        if changed { sessions.removeAll() }
        if changed && status == .ready { refreshAddresses() }
    }

    /// Re-evaluates the network binds now: the key list or "Require a key
    /// from this Mac too" changed. Safe to call when stopped.
    public func refreshAccess() {
        guard status == .ready else { return }
        refreshAddresses()
    }

    public func stop() {
        lock.lock()
        authorizationGeneration &+= 1
        network = .init()
        listeningPort = nil
        lock.unlock()
        sessions.removeAll()
        if let keyObserver { keyStore.removeObserver(keyObserver) }
        keyObserver = nil
        addressTimer?.cancel()
        addressTimer = nil
        // Returns once every descriptor is closed, so switching the dashboard
        // on again binds a port nothing of this listener holds any more
        // (#54). No polling timer survives an off switch.
        listening.stopAll()
        addresses = []
        lastActive = []
        failedAddresses = []
        remoteKeyValid = false
        status = .stopped
    }
    deinit { stop() }

    /// Why one network is open or closed, for Settings and `network status`.
    public func networkStatus(_ scope: DashboardNetworkScope) -> ListenerNetworkStatus {
        lock.lock()
        let policy = network
        lock.unlock()
        return ListenerNetworkStatus.evaluate(
            network: scope, listenerRunning: status == .ready, wanted: policy.allows(scope),
            keyStoreAvailable: policy.permitsKeyless(scope) || keyStore.isAvailable,
            hasValidKey: policy.permitsKeyless(scope) || keyStore.hasValidKey(for: .dashboard),
            activeAddresses: lastActive, boundAddresses: listening.addresses, failedAddresses: failedAddresses)
    }

    /// The key list changed. Rebinding touches the descriptor table, which
    /// belongs to the owner queue: a change made there rebinds before the
    /// change returns; one made elsewhere hops there.
    private func keysChanged() {
        ListenerOwnerQueue.perform(on: ownerQueue) { [weak self] in self?.refreshAccess() }
    }

    /// Opens, binds and listens one literal address. Returns the descriptor
    /// and the port it is bound to (the kernel's choice for port 0), or nil
    /// with `errno` set — EADDRINUSE when another program holds the port.
    private func openSocket(_ address: String, port: UInt16) -> (Int32, UInt16)? {
        guard let socket = ListenerSocket.open(address, port: port, backlog: 8) else { return nil }
        if DashboardNetworkScope.classify(address) == .tailscale {
            // Restrict ingress as well as the local IP: a LAN packet addressed
            // to the tailnet IP must never inherit the tailnet trust boundary.
            guard let name = Self.activeInterfaceNames()[address] else {
                close(socket.0); errno = EADDRNOTAVAIL; return nil
            }
            #if canImport(Darwin)
            var index = if_nametoindex(name)
            let v6 = address.contains(":")
            guard index != 0, setsockopt(socket.0, v6 ? IPPROTO_IPV6 : IPPROTO_IP,
                v6 ? IPV6_BOUND_IF : IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
                let code = errno
                close(socket.0); errno = code; return nil
            }
            #else
            guard if_nametoindex(name) != 0, LinuxCompat.bindToInterface(socket.0, name: name) == 0 else {
                let code = errno
                close(socket.0); errno = code; return nil
            }
            #endif
        }
        return socket
    }

    private func watch(_ fd: Int32, address: String) {
        listening.add(fd, address: address) { [weak self] in self?.acceptPending(fd, address: address) }
    }

    static func localPort(_ fd: Int32) -> UInt16? {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let result = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard result == 0 else { return nil }
        if Int32(storage.ss_family) == AF_INET {
            return withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
            }
        }
        if Int32(storage.ss_family) == AF_INET6 {
            return withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin6_port) }
            }
        }
        return nil
    }

    /// This Mac's local-network and Tailscale addresses (never loopback, never
    /// a public address). A LAN-range literal on a `utun` interface is a VPN,
    /// not the local network, and is skipped.
    public static func activeInterfaceAddresses() -> Set<String> {
        Set(activeInterfaceNames().keys)
    }

    /// A Tailscale-range address on Ethernet/Wi-Fi is NOT a tailnet identity.
    public static func permitsInterface(address: String, name: String) -> Bool {
        switch DashboardNetworkScope.classify(address) {
        case .tailscale: return name.hasPrefix("utun")
        case .lan: return !name.hasPrefix("utun")
        default: return false
        }
    }

    private static func activeInterfaceNames() -> [String: String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [:] }
        defer { freeifaddrs(list) }
        var addresses: [String: String] = [:]
        var item = list
        while let interface = item?.pointee {
            defer { item = interface.ifa_next }
            guard interface.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  interface.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let addr = interface.ifa_addr,
                  [AF_INET, AF_INET6].contains(Int32(addr.pointee.sa_family)) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if Int32(addr.pointee.sa_family) == AF_INET {
                let sin = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self)
                var ip = sin.pointee.sin_addr
                if inet_ntop(AF_INET, &ip, &buffer, socklen_t(buffer.count)) != nil {
                    let literal = String(cString: buffer)
                    let name = String(cString: interface.ifa_name)
                    if permitsInterface(address: literal, name: name) {
                        addresses[literal] = name
                    }
                }
            } else {
                let sin = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in6.self)
                var ip = sin.pointee.sin6_addr
                if inet_ntop(AF_INET6, &ip, &buffer, socklen_t(buffer.count)) != nil {
                    let literal = String(cString: buffer)
                    let name = String(cString: interface.ifa_name)
                    if permitsInterface(address: literal, name: name) {
                        addresses[literal] = name
                    }
                }
            }
        }
        return addresses
    }

    /// How many times a network (non-loopback) address was tried, opened or
    /// refused (tests and diagnostics: a refused address is tried again on
    /// every tick).
    public private(set) var networkBindAttempts = 0

    /// The 2-second tick: a key expiring (or one becoming valid) rebinds at
    /// once; an interface change rebinds after it has held for half a second;
    /// and an address macOS refused is tried again. Before, a refused address
    /// stayed closed until an interface changed, so a key created right after
    /// the last revoke could leave Tailscale closed indefinitely.
    private func observeAddresses() {
        if keyStore.hasValidKey(for: .dashboard) != remoteKeyValid {
            refreshAddresses()
            return
        }
        let discovered = interfaceAddresses()
        if pendingAddresses != discovered { pendingAddresses = discovered; pendingSince = Date(); return }
        if let since = pendingSince {
            guard Date().timeIntervalSince(since) >= 0.5 else { return }
            pendingSince = nil
            refreshAddresses(active: discovered)
            return
        }
        if !failedAddresses.isEmpty { refreshAddresses(active: discovered, reportOnlyChanges: true) }
    }

    /// - Parameter reportOnlyChanges: the tick's retry of a refused address
    ///   tells `onAddressesChanged` only when something visible changed, so
    ///   an address that keeps failing does not redraw Settings every tick.
    private func refreshAddresses(active: Set<String>? = nil, reportOnlyChanges: Bool = false) {
        guard status == .ready, let port = boundPort else { return }
        let active = active ?? interfaceAddresses()
        lock.lock()
        let policy = network
        lock.unlock()
        let hasKey = keyStore.hasValidKey(for: .dashboard)
        remoteKeyValid = hasKey
        lastActive = active
        let before = (addresses, failedAddresses, networkFailure)
        let wanted = policy.authorizedAddresses(from: active, hasValidKey: hasKey)
        let plan = DashboardNetworkSettings.rebind(from: listening.addresses, to: wanted)
        // Returns once the old descriptors are closed, before binding rotated
        // addresses (or the same ones again, after a revoke and a new key).
        listening.stop(plan.close)
        networkFailure = nil
        failedAddresses = []
        for address in plan.open.sorted() {
            networkBindAttempts += 1
            if let (fd, _) = openSocket(address, port: port) {
                watch(fd, address: address)
            } else {
                let code = errno
                failedAddresses.insert(address)
                networkFailure = ListenerSocket.failure(address: address, port: port, code: code)
            }
        }
        addresses = listening.addresses.filter { DashboardNetworkScope.classify($0) != .loopback }.sorted()
        let changed = before.0 != addresses || before.1 != failedAddresses || before.2 != networkFailure
        if !reportOnlyChanges || changed || !plan.close.isEmpty { onAddressesChanged() }
    }

    private func acceptPending(_ fd: Int32, address: String) {
        while true {
            var addr = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let client = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &length) }
            }
            guard client >= 0 else { return }
            let peer = Self.literal(addr)
            let listenerScope = DashboardNetworkScope.classify(address)
            // Repeat the bind policy at admission, including keyless networks,
            // to close the gap between a revoke and its rebind.
            let hasKey = keyStore.hasValidKey(for: .dashboard)
            lock.lock()
            let remoteOpen = listenerScope == .loopback || hasKey || listenerScope.map(network.permitsKeyless) == true
            let admitted = inFlight < 16 && (listenerScope == .loopback ||
                (remoteOpen &&
                 peer.flatMap(DashboardNetworkScope.classify) == listenerScope &&
                 listenerScope.map(network.allows) == true))
            if admitted { inFlight += 1 }
            let generation = authorizationGeneration
            lock.unlock()
            if !admitted { close(client); continue }
            workers.async { [weak self] in
                defer { close(client) }
                guard let self else { return }
                defer { self.lock.lock(); self.inFlight -= 1; self.lock.unlock() }
                self.serve(client, listener: address, peer: peer, generation: generation)
            }
        }
    }

    private static func literal(_ addr: sockaddr_storage) -> String? {
        var copy = addr
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if Int32(copy.ss_family) == AF_INET {
            let result = withUnsafePointer(to: &copy) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin -> Bool in
                    var ip = sin.pointee.sin_addr
                    return inet_ntop(AF_INET, &ip, &buffer, socklen_t(buffer.count)) != nil
                }
            }
            return result ? String(cString: buffer) : nil
        }
        if Int32(copy.ss_family) == AF_INET6 {
            let result = withUnsafePointer(to: &copy) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin -> Bool in
                    var ip = sin.pointee.sin6_addr
                    return inet_ntop(AF_INET6, &ip, &buffer, socklen_t(buffer.count)) != nil
                }
            }
            return result ? String(cString: buffer) : nil
        }
        return nil
    }

    private func record(peer: String?, route: String, status: Int, response: DashboardLocalHTTP.Response? = nil) {
        accessLog.record(listener: ListenerAccess.dashboardListener, client: peer, route: route, status: status,
                         key: response?.accessKeyName, auth: response?.accessOutcome)
    }

    private func serve(_ fd: Int32, listener: String, peer: String?, generation: UInt64) {
        guard let correlatorKey else { return }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(2)
        let terminator = Data("\r\n\r\n".utf8)
        while Date() < deadline {
            if let end = buffer.range(of: terminator) {
                let head = buffer.subdata(in: 0..<end.lowerBound)
                let headerText = String(data: head, encoding: .utf8) ?? ""
                let path = headerText.components(separatedBy: "\r\n").first?
                    .split(separator: " ", maxSplits: 2).dropFirst().first.map(String.init) ?? ""
                let route = path == "/login" ? "login" : DashboardLocalHTTP.routeClass(path)
                let loginPOST = headerText.hasPrefix("POST /login HTTP/1.1\r\n")
                let lengths = headerText.components(separatedBy: "\r\n").dropFirst().compactMap { line -> Int? in
                    guard line.lowercased().hasPrefix("content-length:") else { return nil }
                    let raw = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                    return Int(raw)
                }
                let length = loginPOST && lengths.count == 1 ? lengths[0] : 0
                guard length >= 0 && length <= 1024, buffer.count <= end.upperBound + length else {
                    record(peer: peer, route: route, status: 400)
                    write(fd, DashboardLocalHTTP.Response(status: 400, contentType: "text/plain", body: Data("Bad Request".utf8), headOnly: false, allow: nil).bytes)
                    return
                }
                if buffer.count < end.upperBound + length {
                    let needed = end.upperBound + length - buffer.count
                    let count = recv(fd, &chunk, min(chunk.count, needed), 0)
                    if count > 0 { buffer.append(contentsOf: chunk[0..<count]) }
                    else if count == 0 { return }
                    else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { return }
                    continue
                }
                lock.lock()
                let scope = DashboardNetworkScope.classify(listener)
                let enabled = generation == authorizationGeneration &&
                    (scope == .loopback || (scope.map(network.allows) == true && peer.flatMap(DashboardNetworkScope.classify) == scope))
                let policy = network
                let port = listeningPort ?? configuredPort
                lock.unlock()
                guard enabled else {
                    record(peer: peer, route: route, status: 403)
                    write(fd, DashboardLocalHTTP.Response(status: 403, contentType: "text/plain", body: Data("Forbidden".utf8), headOnly: false, allow: nil).bytes)
                    return
                }
                let keys = DashboardKeyAccess(store: keyStore, sessions: sessions,
                                              requireKeyOnThisMac: requireKeyOnThisMac(), backoff: loginBackoff)
                let response = DashboardLocalHTTP.respond(to: head,
                    peerIsLoopback: peer.flatMap(DashboardNetworkScope.classify) == .loopback,
                    listenerAddress: listener, peerAddress: peer, network: policy, port: port,
                    keyAccess: keys,
                    requestBody: buffer.subdata(in: end.upperBound..<buffer.count),
                    page: { [page] key in
                        let root = page?.deletingLastPathComponent()
                        // index.html, or one fixed PWA file confined beside it.
                        let url = key == "index.html" ? page : root?.appendingPathComponent(key)
                        return Self.readAsset(url, root: root) },
                    blobAsset: { [blobRoot] key in Self.readAsset(blobRoot?.appendingPathComponent(key), root: blobRoot) },
                    legacyState: { nil },
                    stateSnapshot: { [statePath] in Self.readSnapshot(statePath, limit: DashboardLocalHTTP.maximumStateBytes) },
                    localSessionTitles: { [statePath] in
                        let path = statePath.deletingLastPathComponent().appendingPathComponent(T3DashboardTitles.fileName)
                        guard case .data(let bytes) = Self.readSnapshot(path, limit: T3DashboardTitles.maximumBytes) else { return nil }
                        return try? JSONDecoder().decode(T3DashboardTitles.self, from: bytes)
                    },
                    shareSessionNames: shareSessionNames(),
                    usageSnapshot: { [usagePath] in Self.readSnapshot(usagePath, limit: DashboardLocalHTTP.maximumUsageBytes) },
                    historySnapshot: { [historyPath] in Self.readHistorySnapshot(historyPath) },
                    historyFilter: historyFilter.map { reader in
                        // This Mac's own browser (a loopback peer on the
                        // loopback listener, from the socket, never a
                        // header) has its own line; every other reader is
                        // counted by its address.
                        let caller: UsageHistoryFilterReader.Caller =
                            scope == .loopback && peer.flatMap(DashboardNetworkScope.classify) == .loopback
                            ? .thisMac : .remote(peer ?? "unknown")
                        return { choice in
                            // A web reader never waits for another read, and
                            // its read stops once the client has hung up.
                            do { return .success(try reader.document(for: choice, caller: caller,
                                                                     isCancelled: { Self.clientHasGone(fd) })) }
                            catch { return .failure(error as? UsageHistoryFilterReader.Failure ?? .unavailable) }
                        }
                    },
                    peerSnapshot: { self.peerSnapshot() }, peerViewerLabel: { self.peerViewerLabel() },
                    additionalPeers: { self.additionalPeerSnapshots() },
                    blobWorldState: self.blobWorldScene?.dashboardStateBuilder,
                    blobWorldSnapshot: self.blobWorldStatePath.map { path in
                        { Self.readSnapshot(path, limit: DashboardLocalHTTP.maximumStateBytes) } },
                    correlatorKey: correlatorKey)
                lock.lock()
                let stillEnabled = authorizationGeneration == generation
                lock.unlock()
                guard stillEnabled else { return }
                if let identity = response.accessIdentity, let scope {
                    keyStore.recordUse(identity, clientKind: ListenerAccess.clientKind(scope),
                                       listener: ListenerAccess.dashboardListener)
                }
                record(peer: peer, route: route, status: response.status, response: response)
                clientActivity?.record(status: response.status)
                write(fd, response.bytes)
                return
            }
            if buffer.count >= DashboardLocalHTTP.maximumHeaderBytes {
                record(peer: peer, route: "request", status: 431)
                write(fd, DashboardLocalHTTP.Response(status: 431, contentType: "text/plain", body: Data("Request Header Fields Too Large".utf8), headOnly: false, allow: nil).bytes)
                return
            }
            let count = recv(fd, &chunk, min(chunk.count, DashboardLocalHTTP.maximumHeaderBytes + 1 - buffer.count), 0)
            if count > 0 { buffer.append(contentsOf: chunk[0..<count]) }
            else if count == 0 { return }
            else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { return }
        }
    }

    /// Secure, bounded local Hub export: no symlink or group-readable file.


    public static func readHistorySnapshot(_ url: URL) -> DashboardLocalHTTP.Snapshot {
        let snapshot = readSnapshot(url, limit: DashboardLocalHTTP.maximumHistoryBytes)
        guard case .data(let data) = snapshot else { return snapshot }
        do {
            return .data(try UsageHistoryPublication.annotated(data,
                ledgerURL: url.deletingLastPathComponent().appendingPathComponent("usage-ledger.db"), historyURL: url))
        } catch { return .invalid }
    }

    private static func readSnapshot(_ url: URL, limit: Int) -> DashboardLocalHTTP.Snapshot {
        let root = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(root.path + "/") else { return .invalid }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return FileManager.default.fileExists(atPath: url.path) ? .invalid : .missing
        }
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber, size.intValue <= limit,
              let data = try? Data(contentsOf: url), data.count <= limit else { return .invalid }
        return .data(data)
    }

    private static func readAsset(_ url: URL?, root: URL?, limit: Int = DashboardLocalHTTP.maximumAssetBytes) -> Data? {
        guard let url, let root else { return nil }
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(resolvedRoot.path + "/"),
              let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber, size.intValue <= limit,
              let data = try? Data(contentsOf: resolved), data.count <= limit else { return nil }
        return data
    }

    /// True once the client closed its end: a non-blocking peek reads the
    /// end of the stream (or an error other than "no data yet").
    static func clientHasGone(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        let count = recv(fd, &byte, 1, Int32(MSG_PEEK | MSG_DONTWAIT))
        return count == 0 || (count < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
    }

    private func write(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard var cursor = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let sent = send(fd, cursor, remaining, 0)
                guard sent > 0 else { return }
                cursor += sent
                remaining -= sent
            }
        }
    }
}
