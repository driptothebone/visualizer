#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

// The app half of the local control channel (agent-cli lane, SPEC section 3
// as amended by the design review).
//
// Why it cannot be reached from a network or a browser:
//
// * it is a Unix domain socket — a file in the app's private 0700 folder —
//   never a port, so no LAN, Tailscale or loopback client can dial it whatever
//   keys exist, and no web page can (browsers cannot open Unix sockets);
// * the socket file itself is 0600, and every accepted connection's peer must
//   be the same user (getpeereid), or it is closed unanswered;
// * anything shaped like HTTP (a request line, an Origin or Host header) is
//   refused before it is parsed, as defense in depth.
//
// macOS has no bindat/connectat. Binding and dialing go through the pinned
// folder's volume route (`/.vol/<device>/<inode>/control.sock`): it is short
// (about 40 bytes, so the 104-byte sun_path limit never bites, however deep a
// test or isolated copy puts its folder) and it names the folder by inode, so
// a renamed or swapped parent path cannot redirect the bind.

/// One socket error, mapped to the CLI/app contract in one place.
public enum ControlSocketError: Error, Equatable, Sendable {
    /// The volume route does not fit in sun_path (never expected; never truncated).
    case pathTooLong
    /// The socket's folder is missing, not a folder, or not private to this user.
    case directoryUnavailable
    /// Something other than a socket sits at the socket's name.
    case notASocket
    /// A socket that belongs to another user sits at the socket's name.
    case foreignSocket
    /// Another visualizer answered on the socket.
    case alreadyRunning
    /// A system call failed; `step` names it.
    case system(step: String, code: Int32)

    public var message: String {
        switch self {
        case .pathTooLong: return "The control socket's path is too long for macOS."
        case .directoryUnavailable: return "The control socket's folder is missing or not private to this user."
        case .notASocket: return "Something that is not visualizer's control socket is in the way."
        case .foreignSocket: return "The control socket belongs to another user."
        case .alreadyRunning: return "another visualizer is already running"
        case .system(let step, let code): return "The control socket could not be opened (\(step) failed: \(code))."
        }
    }
}

/// Waiting for input under one deadline, shared by the server and the client.
enum ControlIO {
    /// True when the socket has data or end-of-stream before the deadline.
    ///
    /// poll() rather than SO_RCVTIMEO alone: macOS refuses that setsockopt
    /// (EINVAL) once the peer has closed, and a refused setsockopt must not
    /// read as "time is up" while the answer and the end of stream are
    /// sitting in the buffer. SO_RCVTIMEO is still armed as a backstop.
    static func waitReadable(_ descriptor: Int32, deadline: ConnectionDeadline) -> Bool {
        while true {
            let left = deadline.remaining()
            guard left > 0 else { return false }
            _ = deadline.prepare(descriptor)
            var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let milliseconds = Int32(min(left * 1000, Double(Int32.max - 1)).rounded(.up))
            let ready = poll(&request, 1, max(1, milliseconds))
            if ready > 0 { return true }
            if ready == 0 { return false }
            if errno != EINTR { return true }
        }
    }
}

/// A `sockaddr_un` for a path that fits; a path that does not is refused,
/// never truncated (a truncated path names a different file).
public enum ControlSocketAddress {
    public static var maximumPathBytes: Int {
        MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1
    }

    public static func make(path: String) throws -> sockaddr_un {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count <= maximumPathBytes, !bytes.contains(0) else {
            throw ControlSocketError.pathTooLong
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return address
    }
}

/// The socket's folder, pinned with `SecureDirectory`, and the short volume
/// route to the socket inside it. The server and the client both use it.
public final class ControlSocketLocation {
    public enum Entry: Equatable {
        case missing
        case ownSocket(inode: UInt64, device: UInt64, mode: UInt16)
        case foreignSocket
        case other
    }

    public let directory: SecureDirectory
    public let name: String
    /// `/.vol/<device>/<inode>/<name>`.
    public let routePath: String

    public init(socketURL: URL, create: Bool) throws {
        let name = socketURL.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", name != "/", !name.contains("/") else {
            throw ControlSocketError.notASocket
        }
        let parent = socketURL.deletingLastPathComponent()
        let pinned: SecureDirectory
        do {
            pinned = try SecureDirectory(parent, create: create)
        } catch {
            throw ControlSocketError.directoryUnavailable
        }
        // SecureDirectory also accepts root-owned system folders on the way;
        // the socket's own folder must be this user's.
        var info = stat()
        guard fstat(pinned.descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
            throw ControlSocketError.directoryUnavailable
        }
        let route: String
        do {
            route = try pinned.sqlitePath(name)
        } catch {
            throw ControlSocketError.directoryUnavailable
        }
        guard route.utf8.count <= ControlSocketAddress.maximumPathBytes else { throw ControlSocketError.pathTooLong }
        directory = pinned
        routePath = route
        self.name = name
    }

    /// The folder's permission bits.
    public var directoryMode: UInt16 {
        var info = stat()
        guard fstat(directory.descriptor, &info) == 0 else { return 0 }
        return UInt16(info.st_mode & 0o7777)
    }

    /// Makes the folder owner-only (0700). The folder was already checked to
    /// belong to this user and to be writable by nobody else.
    public func makeDirectoryPrivate() throws {
        guard directoryMode != 0o700 else { return }
        guard fchmod(directory.descriptor, 0o700) == 0 else {
            throw ControlSocketError.system(step: "fchmod", code: errno)
        }
    }

    /// What is at the socket's name now, without following a symlink.
    public func entry() throws -> Entry {
        var info = stat()
        if fstatat(directory.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return .missing }
            throw ControlSocketError.system(step: "fstatat", code: errno)
        }
        guard info.st_mode & S_IFMT == S_IFSOCK else { return .other }
        guard info.st_uid == getuid() else { return .foreignSocket }
        #if canImport(Darwin)
        return .ownSocket(inode: UInt64(info.st_ino), device: UInt64(UInt32(bitPattern: info.st_dev)),
                          mode: UInt16(info.st_mode & 0o7777))
        #else
        // Linux `dev_t` is already unsigned and 64-bit.
        return .ownSocket(inode: UInt64(info.st_ino), device: UInt64(info.st_dev),
                          mode: UInt16(info.st_mode & 0o7777))
        #endif
    }

    /// Removes the socket file, but only while it is still the very file
    /// that was inspected (same inode, same device). Returns whether it did.
    @discardableResult
    public func removeSocket(inode: UInt64, device: UInt64) -> Bool {
        guard case .ownSocket(let currentInode, let currentDevice, _)? = try? entry(),
              currentInode == inode, currentDevice == device else { return false }
        return unlinkat(directory.descriptor, name, 0) == 0
    }
}

/// What a connect to an existing socket file showed.
public enum ControlSocketProbe: Equatable, Sendable {
    /// Something accepted the connection: a live server.
    case answered
    /// The connection was refused twice: nobody listens; a stale leftover.
    case refused
    /// Any other error (the socket is not ours to use, a sandbox, ...):
    /// nothing can be said, so nothing is removed.
    case failed(Int32)
}

/// The app's control-socket server.
///
/// The accept handler only accepts: it checks the peer and hands the connection
/// to a bounded pool of workers (four by default; the next connection is told
/// `busy` at once). A worker reads one request line under a deadline, calls the
/// router off the main thread, and writes one answer under a write deadline.
/// A client that goes away, or never reads, costs one worker for at most the
/// write deadline and never the process: every accepted socket has
/// SO_NOSIGPIPE, so a write to a closed peer is an error, not a signal.
public final class ControlServer: @unchecked Sendable {
    public struct Limits: Sendable {
        public var maximumConcurrent: Int
        /// The whole request line must arrive within this.
        public var requestTimeout: TimeInterval
        /// One send that makes no progress for this long ends the connection.
        public var sendTimeout: TimeInterval
        /// The whole answer must be written within this.
        public var writeDeadline: TimeInterval
        /// A router that has not answered by then gets `app_not_responding`
        /// (a little under the client's own wait, so the client hears why).
        public var routerTimeout: TimeInterval

        public init(maximumConcurrent: Int = 4,
                    requestTimeout: TimeInterval = TimeInterval(ControlChannel.requestReadTimeoutSeconds),
                    sendTimeout: TimeInterval = 10, writeDeadline: TimeInterval = 30,
                    routerTimeout: TimeInterval = TimeInterval(ControlChannel.responseTimeoutSeconds - 5)) {
            self.maximumConcurrent = max(1, maximumConcurrent)
            self.requestTimeout = requestTimeout
            self.sendTimeout = sendTimeout
            self.writeDeadline = writeDeadline
            self.routerTimeout = routerTimeout
        }

        public static let standard = Limits()
    }

    /// Counters for diagnostics and tests.
    public struct Statistics: Equatable, Sendable {
        /// Answers written in full.
        public var answered = 0
        /// Connections closed unanswered because the peer was another user.
        public var refusedPeers = 0
        /// Connections told `busy` because every worker was taken.
        public var busy = 0
        /// Answers abandoned because the client left or stopped reading.
        public var dropped = 0
        /// Requests refused before routing (malformed, oversized, HTTP-shaped, unknown).
        public var refusedRequests = 0
    }

    public static let backlog: Int32 = 16

    public let socketURL: URL
    public let limits: Limits
    private let router: ControlRouter
    private let lock = NSLock()
    private var source: DispatchSourceRead?
    private var listeningDescriptor: Int32 = -1
    private var location: ControlSocketLocation?
    private var boundSocket: (inode: UInt64, device: UInt64)?
    private var inFlight = 0
    private var stats = Statistics()
    private let acceptQueue = DispatchQueue(label: "visualizer.control.accept")
    private let workQueue = DispatchQueue(label: "visualizer.control.work", attributes: .concurrent)

    public init(socketURL: URL = ControlChannel.defaultSocketURL(), router: ControlRouter, limits: Limits = .standard) {
        self.socketURL = socketURL
        self.router = router
        self.limits = limits
    }

    deinit { stop() }

    /// The peer-UID rule: only this user's own processes are answered. A peer
    /// whose UID could not be read is refused.
    public static func admits(peerUID: uid_t?, ownUID: uid_t = geteuid()) -> Bool {
        guard let peerUID else { return false }
        return peerUID == ownUID
    }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return source != nil
    }

    public var statistics: Statistics {
        lock.lock(); defer { lock.unlock() }
        return stats
    }

    /// The address family of the listening socket (AF_UNIX), for tests and
    /// diagnostics; nil while stopped.
    public func listeningFamily() -> Int32? {
        lock.lock(); defer { lock.unlock() }
        guard listeningDescriptor >= 0 else { return nil }
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let result = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listeningDescriptor, $0, &length) }
        }
        return result == 0 ? Int32(storage.ss_family) : nil
    }

    /// Binds and starts accepting. Throws `alreadyRunning` when another live
    /// instance answers on the socket; a socket nobody answers on is a stale
    /// leftover of a crash and is replaced.
    public func start() throws {
        lock.lock()
        let started = source != nil
        lock.unlock()
        if started { return }

        let location = try ControlSocketLocation(socketURL: socketURL, create: true)
        try location.makeDirectoryPrivate()
        try Self.clearStaleSocket(location)

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ControlSocketError.system(step: "socket", code: errno) }
        var keepDescriptor = false
        defer { if !keepDescriptor { close(descriptor) } }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var address = try ControlSocketAddress.make(path: location.routePath)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            if code == EADDRINUSE { throw ControlSocketError.alreadyRunning }
            throw ControlSocketError.system(step: "bind", code: code)
        }
        // The folder is 0700, so no other user could reach the socket even in
        // the moment before this; the file is made 0600 all the same.
        guard fchmodat(location.directory.descriptor, location.name, 0o600, AT_SYMLINK_NOFOLLOW) == 0,
              case .ownSocket(let inode, let device, let mode) = try location.entry(), mode == 0o600 else {
            let code = errno
            _ = unlinkat(location.directory.descriptor, location.name, 0)
            throw ControlSocketError.system(step: "fchmodat", code: code)
        }
        guard listen(descriptor, Self.backlog) == 0 else {
            let code = errno
            location.removeSocket(inode: inode, device: device)
            throw ControlSocketError.system(step: "listen", code: code)
        }
        let flags = fcntl(descriptor, F_GETFL)
        _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)

        let readSource = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: acceptQueue)
        readSource.setEventHandler { [weak self] in self?.acceptPending(descriptor) }
        readSource.setCancelHandler { close(descriptor) }
        keepDescriptor = true

        lock.lock()
        self.location = location
        boundSocket = (inode, device)
        listeningDescriptor = descriptor
        source = readSource
        lock.unlock()
        readSource.resume()
    }

    /// Stops accepting and removes the socket file if it is still this
    /// server's. Connections already being served finish on their own.
    public func stop() {
        lock.lock()
        let readSource = source
        let location = self.location
        let bound = boundSocket
        source = nil
        self.location = nil
        boundSocket = nil
        listeningDescriptor = -1
        lock.unlock()
        guard let readSource else { return }
        if let location, let bound { location.removeSocket(inode: bound.inode, device: bound.device) }
        readSource.cancel()
    }

    /// What is at the socket's name before binding: nothing, a stale socket
    /// (removed), a live server (`alreadyRunning`), or something that must be
    /// left alone (thrown). A stale socket is removed only when a connect was
    /// REFUSED, and only while the file is still the one inspected — a copy
    /// of the app starting at the same moment may have put its own live
    /// socket there since, and that one is never deleted.
    public static func clearStaleSocket(_ location: ControlSocketLocation,
                                        probe: (String) -> ControlSocketProbe = ControlServer.probe) throws {
        switch try location.entry() {
        case .missing:
            return
        case .ownSocket(let inode, let device, _):
            switch probe(location.routePath) {
            case .answered:
                throw ControlSocketError.alreadyRunning
            case .refused:
                // When the file changed in the meantime this removes nothing;
                // the bind that follows then finds it and reports it.
                location.removeSocket(inode: inode, device: device)
            case .failed(let code) where code == ENOENT || code == ENOTDIR:
                // The file went away between the look and the connect (a
                // copy that was stopping removed its socket): the name is
                // free, so bind. Giving up here would leave this copy without
                // a control channel for its whole life.
                return
            case .failed(let code):
                throw ControlSocketError.system(step: "connect", code: code)
            }
        case .foreignSocket:
            throw ControlSocketError.foreignSocket
        case .other:
            throw ControlSocketError.notASocket
        }
    }

    /// Whether something answers on the socket: a connect that succeeds means
    /// a live server. A refused connect is retried once, so a live server
    /// whose backlog is momentarily full is not mistaken for a stale socket.
    /// Any other error says nothing either way.
    public static func probe(_ routePath: String) -> ControlSocketProbe {
        for attempt in 0..<2 {
            if attempt > 0 { usleep(100_000) }
            let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            guard descriptor >= 0 else { return .failed(errno) }
            defer { close(descriptor) }
            var one: Int32 = 1
            _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            guard var address = try? ControlSocketAddress.make(path: routePath) else { return .failed(ENAMETOOLONG) }
            var connected: Int32
            repeat {
                connected = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
            } while connected != 0 && errno == EINTR
            if connected == 0 { return .answered }
            let code = errno
            guard code == ECONNREFUSED else { return .failed(code) }
        }
        return .refused
    }

    // MARK: - Accepting

    private func acceptPending(_ listener: Int32) {
        while true {
            let descriptor = accept(listener, nil, nil)
            if descriptor < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                return
            }
            admit(descriptor)
        }
    }

    private func count(_ update: (inout Statistics) -> Void) {
        lock.lock(); update(&stats); lock.unlock()
    }

    private func admit(_ descriptor: Int32) {
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(descriptor, F_GETFL)
        _ = fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK)
        var one: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            close(descriptor)
            return
        }
        var uid: uid_t = 0
        var gid: gid_t = 0
        let peer: uid_t? = getpeereid(descriptor, &uid, &gid) == 0 ? uid : nil
        guard Self.admits(peerUID: peer) else {
            count { $0.refusedPeers += 1 }
            close(descriptor)
            return
        }
        lock.lock()
        let admitted = inFlight < limits.maximumConcurrent
        if admitted { inFlight += 1 }
        lock.unlock()
        guard admitted else {
            count { $0.busy += 1 }
            // A short answer always fits in an empty socket buffer, so this
            // write cannot hold the accept queue; the timeout is a backstop.
            _ = write(Self.busyReply, to: descriptor, deadline: ConnectionDeadline(seconds: 1), sendTimeout: 1)
            close(descriptor)
            return
        }
        workQueue.async { [self] in
            defer {
                lock.lock(); inFlight -= 1; lock.unlock()
            }
            let pending = DispatchGroup()
            serve(descriptor, pending: pending)
            // The socket has closed, but timed-out app work still owns this
            // slot until it actually finishes (including cancelled queues).
            pending.wait()
        }
    }

    static let busyReply = ControlWire.encode(.failure(.unavailable(
        "busy", "visualizer is answering other commands. Try again in a moment."))) + Data([0x0a])

    // MARK: - One connection

    enum RequestRead {
        case line(Data, received: Data)
        case closed(received: Data)
        case tooLarge(received: Data)
        case timedOut(received: Data)
        case failed
    }

    /// Reads up to the first newline, never more than the request bound plus
    /// one byte, under one deadline for the whole line.
    func readRequest(_ descriptor: Int32) -> RequestRead {
        let deadline = ConnectionDeadline(seconds: limits.requestTimeout)
        let limit = ControlChannel.maximumRequestBytes
        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            if let newline = received.firstIndex(of: 0x0a) {
                return .line(Data(received[received.startIndex...newline]), received: received)
            }
            if received.count > limit { return .tooLarge(received: received) }
            guard ControlIO.waitReadable(descriptor, deadline: deadline) else { return .timedOut(received: received) }
            let wanted = min(chunk.count, limit + 1 - received.count)
            let count = chunk.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, wanted, 0) }
            if count > 0 {
                received.append(contentsOf: chunk[0..<count])
                continue
            }
            if count == 0 { return .closed(received: received) }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { return .timedOut(received: received) }
            return .failed
        }
    }

    private func serve(_ descriptor: Int32, pending: DispatchGroup) {
        defer { close(descriptor) }
        let reply: ControlReply
        switch readRequest(descriptor) {
        case .failed:
            return
        case .closed(let received) where received.isEmpty:
            // A connect-and-close: a liveness probe, or a client that left.
            return
        case .closed(let received):
            reply = answer(line: received, received: received, pending: pending)
        case .line(let line, let received):
            reply = answer(line: line, received: received, pending: pending)
        case .tooLarge(let received):
            count { $0.refusedRequests += 1 }
            reply = ControlWire.looksLikeHTTP(received) ? Self.browserRefusal : .failure(.usage(
                "request_too_large", "The request is larger than \(ControlChannel.maximumRequestBytes / 1024) KiB."))
        case .timedOut(let received):
            count { $0.refusedRequests += 1 }
            reply = ControlWire.looksLikeHTTP(received) ? Self.browserRefusal : .failure(.usage(
                "request_timeout", "The request did not arrive within \(Int(limits.requestTimeout)) seconds."))
        }
        let data = ControlWire.encode(reply) + Data([0x0a])
        if write(data, to: descriptor, deadline: ConnectionDeadline(seconds: limits.writeDeadline),
                 sendTimeout: limits.sendTimeout) {
            count { $0.answered += 1 }
        } else {
            count { $0.dropped += 1 }
        }
    }

    static let browserRefusal = ControlReply.failure(.refused(
        "browser_request_refused", "This socket answers the visualizer command-line tool only, never a browser or an HTTP client."))

    /// Decodes, checks and routes one request.
    func answer(line: Data, received: Data, pending: DispatchGroup) -> ControlReply {
        // The HTTP check runs over everything received, not only the first
        // line, so a header line sent after a JSON line is refused too.
        if ControlWire.looksLikeHTTP(received) {
            count { $0.refusedRequests += 1 }
            return Self.browserRefusal
        }
        let request: ControlWire.Request
        switch ControlWire.decodeRequest(line) {
        case .success(let decoded):
            request = decoded
        case .failure(let error):
            count { $0.refusedRequests += 1 }
            return .failure(Self.failure(for: error))
        }
        guard VisualizerCommands.routedIDs.contains(request.command) else {
            count { $0.refusedRequests += 1 }
            return .failure(.usage("unknown_command", "This visualizer has no command \"\(request.command.prefix(64))\"."))
        }
        return route(request, pending: pending)
    }

    static func failure(for error: ControlWire.DecodeError) -> ControlFailure {
        switch error {
        case .tooLarge:
            return .usage("request_too_large", "The request is larger than \(ControlChannel.maximumRequestBytes / 1024) KiB.")
        case .browserShaped:
            return browserRefusalFailure
        case .notJSON:
            return .usage("malformed_request", "The request is not one line of JSON.")
        case .unsupportedVersion(let version):
            return .usage("unsupported_version",
                          "This visualizer speaks control protocol \(ControlChannel.protocolVersion), not \(version). Use the visualizer command that came with this app.")
        case .missingCommand:
            return .usage("malformed_request", "The request names no command.")
        }
    }

    private static var browserRefusalFailure: ControlFailure {
        if case .failure(let failure) = browserRefusal { return failure }
        return .refused("browser_request_refused", "Refused.")
    }

    /// The router may wait for the main actor. Bound the reply wait, cancel
    /// queued dispatch, and retain the concurrency slot until actual completion.
    /// A stuck operation never holds the accept loop or permits unbounded tasks.
    private func route(_ request: ControlWire.Request, pending: DispatchGroup) -> ControlReply {
        let box = ReplyBox()
        let done = DispatchSemaphore(value: 0)
        let router = self.router
        let command = request.command
        let arguments = ArgumentsBox(request.args)
        let operation = ControlOperation()
        pending.enter()
        let task = Task.detached {
            defer { pending.leave() }
            let reply = await router.handle(command: command, args: arguments.value, operation: operation)
            box.set(reply)
            done.signal()
        }
        guard done.wait(timeout: .now() + limits.routerTimeout) == .success, let reply = box.get() else {
            if operation.cancelBeforeDispatch() {
                task.cancel()
                return .failure(ControlOperation.cancelled)
            }
            return .failure(ControlOperation.outcomeUnknown)
        }
        return reply
    }

    /// Writes everything or gives up: a send with no progress for
    /// `sendTimeout`, the overall deadline, or a client that left
    /// (EPIPE/ECONNRESET) ends the attempt. Never raises SIGPIPE.
    @discardableResult
    func write(_ data: Data, to descriptor: Int32, deadline: ConnectionDeadline, sendTimeout: TimeInterval) -> Bool {
        let watchdog = ConnectionDeadlineGuard(descriptor: descriptor, deadline: deadline)
        defer { watchdog.cancel() }
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let left = min(sendTimeout, deadline.remaining())
                guard left > 0 else { return false }
                var timeout = timeval(tv_sec: Int(left), tv_usec: .init(max(1, (left - floor(left)) * 1_000_000)))
                _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                let sent = send(descriptor, base.advanced(by: offset), raw.count - offset, 0)
                if sent > 0 {
                    offset += sent
                    continue
                }
                if sent < 0 && errno == EINTR { continue }
                return false
            }
            return true
        }
    }
}

/// Carries the router's answer from the async task back to the waiting worker.
private final class ReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var reply: ControlReply?

    func set(_ value: ControlReply) {
        lock.lock(); reply = value; lock.unlock()
    }

    func get() -> ControlReply? {
        lock.lock(); defer { lock.unlock() }
        return reply
    }
}

/// Decoded JSON arguments are plain Foundation values; this box lets them cross
/// into the router's task.
private struct ArgumentsBox: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}
