import Darwin
import Foundation
import ClaudeVisualizerCore

// agent-cli lane — the local control channel (SPEC section 3, design review).
//
// Every check runs a real ControlServer on a socket inside a private temp
// folder (`visualizer-agentcli-control-<UUID>`), never the live app's socket,
// and talks to it with raw AF_UNIX connections or the real ControlClient.

private func acExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: [agent-cli control] \(message)\n", stderr)
        exit(1)
    }
}

private let acRepositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// A private folder for one check; removed by the caller's defer.
private func acTemporaryFolder(_ family: String = "control") -> URL {
    let folder = AgentCLITemporaryEntries.folder(family)
    acExpect(mkdir(folder.path, 0o700) == 0, "the temp folder is created")
    return folder
}

private func acRemove(_ folder: URL) {
    try? FileManager.default.removeItem(at: folder)
}

/// A router that records what reached it and can be told to hold, sleep or
/// answer a large document.
private final class ACControlRouter: ControlRouter, @unchecked Sendable {
    private let lock = NSLock()
    private var commands: [String] = []
    private var lastArguments: [String: Any] = [:]
    private var holding = 0
    private var released = false
    private(set) var sawMainThread = false
    var holdCommands: Set<String> = []
    var sleepSeconds: TimeInterval = 0
    var largeReplyBytes = 0

    var calls: [String] {
        lock.lock(); defer { lock.unlock() }
        return commands
    }

    var arguments: [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return lastArguments
    }

    var held: Int {
        lock.lock(); defer { lock.unlock() }
        return holding
    }

    func release() {
        lock.lock(); released = true; lock.unlock()
    }

    private var isReleased: Bool {
        lock.lock(); defer { lock.unlock() }
        return released
    }

    /// Records one call; returns whether it must be held.
    private func record(_ command: String, _ args: [String: Any]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        commands.append(command)
        lastArguments = args
        if pthread_main_np() != 0 { sawMainThread = true }
        let hold = holdCommands.contains(command)
        if hold { holding += 1 }
        return hold
    }

    private func endHold() {
        lock.lock(); holding -= 1; lock.unlock()
    }

    func handle(command: String, args: [String: Any]) async -> ControlReply {
        if record(command, args) {
            while !isReleased { try? await Task.sleep(nanoseconds: 5_000_000) }
            endHold()
        }
        if sleepSeconds > 0 { try? await Task.sleep(nanoseconds: UInt64(sleepSeconds * 1_000_000_000)) }
        if largeReplyBytes > 0 { return .ok(["blob": String(repeating: "x", count: largeReplyBytes)]) }
        return .ok(["command": command, "echo": args])
    }
}

/// A raw AF_UNIX connection to the server, without ControlClient's checks.
private func acConnect(_ socketURL: URL) -> Int32? {
    guard let location = try? ControlSocketLocation(socketURL: socketURL, create: false),
          var address = try? ControlSocketAddress.make(path: location.routePath) else { return nil }
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return nil }
    var one: Int32 = 1
    _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0 else {
        close(descriptor)
        return nil
    }
    return descriptor
}

private func acSend(_ descriptor: Int32, _ bytes: Data) {
    bytes.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let sent = send(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
            if sent <= 0 { break }
            offset += sent
        }
    }
}

/// Connects without any of ControlClient's checks, writes `bytes`, and reads
/// until the server closes (bounded by `timeout`).
private func acRaw(_ socketURL: URL, _ bytes: Data, timeout: TimeInterval = 5) -> Data? {
    guard let descriptor = acConnect(socketURL) else { return nil }
    defer { close(descriptor) }
    acSend(descriptor, bytes)
    var timeoutValue = timeval(tv_sec: Int(timeout), tv_usec: 0)
    _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeoutValue, socklen_t(MemoryLayout<timeval>.size))
    var received = Data()
    var chunk = [UInt8](repeating: 0, count: 65_536)
    while true {
        let count = chunk.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
        if count <= 0 { break }
        received.append(contentsOf: chunk[0..<count])
    }
    return received
}

private func acRequest(_ command: String, _ args: [String: Any] = [:]) -> Data {
    (try? ControlWire.encode(ControlWire.Request(command: command, args: args))) ?? Data()
}

private func acFailure(_ data: Data?) -> ControlFailure? {
    guard let data, case .failure(let failure)? = ControlWire.decodeReply(data) else { return nil }
    return failure
}

private func acStartServer(_ socketURL: URL, router: ControlRouter, limits: ControlServer.Limits = .standard) -> ControlServer {
    let server = ControlServer(socketURL: socketURL, router: router, limits: limits)
    do {
        try server.start()
    } catch {
        acExpect(false, "the control server starts at \(socketURL.path): \(error)")
    }
    return server
}

private func acWait(_ seconds: TimeInterval, until condition: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if condition() { return true }
        usleep(10_000)
    }
    return condition()
}

func runAgentCLIControlTests() {
    testControlSocketIsPrivateAndUnixOnly()
    testControlPeerUIDDecision()
    testControlRoutesOffMainAndRoundTrips()
    testControlRefusesBrowserShapedAndMalformedRequests()
    testControlRecoversStaleSocketAndRefusesSecondServer()
    testControlRemovesOnlyARefusedStaleSocket()
    testControlBoundsConcurrency()
    testControlSurvivesClientsThatLeaveOrNeverRead()
    testControlWorksThroughLongPaths()
    testControlClientMapsEveryFailure()
    testControlTimeoutsAnswerInsteadOfHanging()
    testTimedOutRestoreKeepsItsConcurrencySlot()
    testQueuedRestoreIsCancelledBeforeDispatch()
}

/// 0600 socket, 0700 folder, AF_UNIX listener, and no IP family anywhere in
/// the server's source.
private func testControlSocketIsPrivateAndUnixOnly() {
    let folder = acTemporaryFolder()
    defer { acRemove(folder) }
    // A folder that starts out readable by others is made owner-only.
    acExpect(chmod(folder.path, 0o755) == 0, "the folder can be loosened for the check")
    let socketURL = folder.appendingPathComponent(ControlChannel.socketFileName)
    let server = acStartServer(socketURL, router: ACControlRouter())
    defer { server.stop() }

    var socketInfo = stat()
    acExpect(lstat(socketURL.path, &socketInfo) == 0, "the socket file exists")
    acExpect(socketInfo.st_mode & S_IFMT == S_IFSOCK, "it is a socket, not a regular file")
    acExpect(socketInfo.st_mode & 0o777 == 0o600, "the socket is mode 0600 (got \(String(socketInfo.st_mode & 0o777, radix: 8)))")
    acExpect(socketInfo.st_uid == getuid(), "and owned by this user")
    var folderInfo = stat()
    acExpect(stat(folder.path, &folderInfo) == 0 && folderInfo.st_mode & 0o777 == 0o700,
             "the socket's folder is mode 0700 (got \(String(folderInfo.st_mode & 0o777, radix: 8)))")
    acExpect(server.listeningFamily() == AF_UNIX, "the listening descriptor's family is AF_UNIX")

    let source = (try? sourceText(contentsOf: acRepositoryRoot.appendingPathComponent("Sources/ClaudeVisualizerCore/ControlServer.swift"),
                              encoding: .utf8)) ?? ""
    acExpect(!source.isEmpty, "ControlServer.swift is readable")
    acExpect(!source.contains("AF_INET"), "ControlServer.swift never names an IP address family")
    acExpect(!source.contains("NWListener") && !source.contains("import Network"), "and uses no Network-framework listener")

    server.stop()
    acExpect(lstat(socketURL.path, &socketInfo) != 0, "stopping removes the socket file")
}

private func testControlPeerUIDDecision() {
    acExpect(ControlServer.admits(peerUID: 501, ownUID: 501), "the same user is answered")
    acExpect(!ControlServer.admits(peerUID: 0, ownUID: 501), "root is another user and is refused")
    acExpect(!ControlServer.admits(peerUID: 502, ownUID: 501), "another account is refused")
    acExpect(!ControlServer.admits(peerUID: nil, ownUID: 501), "an unreadable peer is refused")
    acExpect(ControlServer.admits(peerUID: geteuid()), "this process's own user is answered by default")
}

private func testControlRoutesOffMainAndRoundTrips() {
    let folder = acTemporaryFolder()
    defer { acRemove(folder) }
    let socketURL = folder.appendingPathComponent(ControlChannel.socketFileName)
    let router = ACControlRouter()
    let server = acStartServer(socketURL, router: router)
    defer { server.stop() }

    let client = ControlClient(socketURL: socketURL, responseTimeout: 10)
    let reply = client.send(command: "keys.create", args: ["name": "phone", "scope": ["dashboard", "peer"], "confirmed": true])
    guard case .ok(let result, let partial) = reply else {
        acExpect(false, "a routed command answers ok (got \(reply))")
        return
    }
    acExpect(!partial, "and not partial")
    acExpect(result["command"] as? String == "keys.create", "the router saw the command id")
    let echo = result["echo"] as? [String: Any] ?? [:]
    acExpect(echo["name"] as? String == "phone" && echo["scope"] as? [String] == ["dashboard", "peer"]
             && echo["confirmed"] as? Bool == true, "arguments survive the wire with their types")
    acExpect(!router.sawMainThread, "the router is called off the main thread")
    acExpect(server.statistics.answered >= 1, "the answer was written")
}

private func testControlRefusesBrowserShapedAndMalformedRequests() {
    let folder = acTemporaryFolder()
    defer { acRemove(folder) }
    let socketURL = folder.appendingPathComponent(ControlChannel.socketFileName)
    let router = ACControlRouter()
    let server = acStartServer(socketURL, router: router)
    defer { server.stop() }

    let browserShaped: [(String, String)] = [
        ("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n", "a GET request line"),
        ("POST /keys HTTP/1.1\r\nOrigin: http://example.invalid\r\nContent-Length: 2\r\n\r\n{}", "a POST with an Origin header"),
        ("Origin: http://example.invalid\n", "a bare Origin header line"),
        ("{\"v\":1,\"command\":\"status\",\"args\":{}}\nOrigin: http://example.invalid\n", "a JSON line followed by an Origin header"),
        ("{\"v\":1,\"command\":\"status\",\"args\":{}}\nHost: 127.0.0.1\n", "a JSON line followed by a Host header"),
    ]
    for (request, label) in browserShaped {
        let failure = acFailure(acRaw(socketURL, Data(request.utf8)))
        acExpect(failure?.code == "browser_request_refused", "\(label) is refused as browser-shaped (got \(failure?.code ?? "nothing"))")
        acExpect(failure?.exit == .refused, "with exit 4")
    }

    var oversized = Data(repeating: UInt8(ascii: "a"), count: ControlChannel.maximumRequestBytes + 64 * 1024)
    let tooLarge = acFailure(acRaw(socketURL, oversized))
    acExpect(tooLarge?.code == "request_too_large" && tooLarge?.exit == .usage, "an oversized request is refused (got \(tooLarge?.code ?? "nothing"))")
    oversized.append(0x0a)
    acExpect(acFailure(acRaw(socketURL, oversized))?.code == "request_too_large", "even with a newline at the end")

    let notJSON = acFailure(acRaw(socketURL, Data("this is not json\n".utf8)))
    acExpect(notJSON?.code == "malformed_request" && notJSON?.exit == .usage, "malformed JSON exits 2 (got \(notJSON?.code ?? "nothing"))")
    let wrongVersion = acFailure(acRaw(socketURL, Data("{\"v\":2,\"command\":\"status\"}\n".utf8)))
    acExpect(wrongVersion?.code == "unsupported_version" && wrongVersion?.exit == .usage, "another protocol version exits 2")
    let noCommand = acFailure(acRaw(socketURL, Data("{\"v\":1}\n".utf8)))
    acExpect(noCommand?.code == "malformed_request", "a request without a command is malformed")
    let unknown = acFailure(acRaw(socketURL, acRequest("settings.delete-everything")))
    acExpect(unknown?.code == "unknown_command" && unknown?.exit == .usage, "an unknown command exits 2 (got \(unknown?.code ?? "nothing"))")
    let clientOnly = acFailure(acRaw(socketURL, acRequest("app.launch")))
    acExpect(clientOnly?.code == "unknown_command", "a client-only command never reaches the router")

    acExpect(router.calls.isEmpty, "nothing refused ever reached the router (got \(router.calls))")
    acExpect(server.statistics.refusedRequests >= browserShaped.count + 5, "refusals are counted")

    // The same server still answers a proper request afterwards.
    let ok = ControlWire.decodeReply(acRaw(socketURL, acRequest("status")) ?? Data())
    if case .ok? = ok {} else { acExpect(false, "a proper request is still answered after the refusals") }
}

private func testControlRecoversStaleSocketAndRefusesSecondServer() {
    let folder = acTemporaryFolder()
    defer { acRemove(folder) }
    let socketURL = folder.appendingPathComponent(ControlChannel.socketFileName)

    // A crashed app leaves its socket file behind: bound, then closed unlinked.
    guard let location = try? ControlSocketLocation(socketURL: socketURL, create: false),
          var address = try? ControlSocketAddress.make(path: location.routePath) else {
        acExpect(false, "the stale-socket fixture can be prepared")
        return
    }
    let stale = socket(AF_UNIX, SOCK_STREAM, 0)
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(stale, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    acExpect(bound == 0, "the stale socket fixture binds")
    close(stale)
    if case .ownSocket? = try? location.entry() {} else { acExpect(false, "a stale socket file is left behind") }

    let first = acStartServer(socketURL, router: ACControlRouter())
    defer { first.stop() }
    acExpect(first.isRunning, "a stale socket nobody answers on is replaced")
    if case .ok? = ControlWire.decodeReply(acRaw(socketURL, acRequest("status")) ?? Data()) {} else {
        acExpect(false, "and the new server answers on it")
    }

    let second = ControlServer(socketURL: socketURL, router: ACControlRouter())
    do {
        try second.start()
        acExpect(false, "a second server on a live socket must refuse to start")
    } catch let error as ControlSocketError {
        acExpect(error == .alreadyRunning, "the second server reports another visualizer is running (got \(error))")
        acExpect(error.message == "another visualizer is already running", "in plain words")
    } catch {
        acExpect(false, "unexpected error \(error)")
    }
    acExpect(!second.isRunning, "the second server is not running")
    if case .ok? = ControlWire.decodeReply(acRaw(socketURL, acRequest("status")) ?? Data()) {} else {
        acExpect(false, "the first server keeps answering")
    }

    first.stop()
    do {
        try second.start()
    } catch {
        acExpect(false, "once the first stops, the socket is free again (\(error))")
    }
    second.stop()

    // Something that is not a socket is never deleted to make room.
    let regular = folder.appendingPathComponent("not-a-socket")
    acExpect(FileManager.default.createFile(atPath: regular.path, contents: Data("keep".utf8)), "a regular file fixture")
    let blocked = ControlServer(socketURL: regular, router: ACControlRouter())
    do {
        try blocked.start()
        acExpect(false, "a regular file at the socket name refuses the start")
    } catch let error as ControlSocketError {
        acExpect(error == .notASocket, "and says something else is in the way (got \(error))")
    } catch {
        acExpect(false, "unexpected error \(error)")
    }
    acExpect((try? sourceText(contentsOf: regular, encoding: .utf8)) == "keep", "the file in the way is left untouched")
}

/// Binds a socket at the location's route; listening or (closed) stale.
private func acBindSocket(_ location: ControlSocketLocation, listening: Bool) -> Int32? {
    guard var address = try? ControlSocketAddress.make(path: location.routePath) else { return nil }
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return nil }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard bound == 0, !listening || listen(descriptor, 4) == 0 else {
        close(descriptor)
        return nil
    }
    if !listening {
        close(descriptor)
        return -1
    }
    return descriptor
}

/// A stale socket is removed only when a connect was REFUSED, and only while
/// it is still the file that was inspected. Any other connect error leaves
/// the file alone and stops the start; a live socket that appears in the
/// meantime (a second copy starting at the same moment) is never deleted.
private func testControlRemovesOnlyARefusedStaleSocket() {
    let folder = acTemporaryFolder()
    defer { acRemove(folder) }
    let socketURL = folder.appendingPathComponent(ControlChannel.socketFileName)
    guard let location = try? ControlSocketLocation(socketURL: socketURL, create: false) else {
        acExpect(false, "the socket location is prepared")
        return
    }

    // A socket this user may not connect to (no write permission): EACCES,
    // not ECONNREFUSED. Nothing can be said about it, so it stays.
    acExpect(acBindSocket(location, listening: false) != nil, "a stale socket fixture binds")
    acExpect(chmod(socketURL.path, 0) == 0, "and is made unusable")
    acExpect(ControlServer.probe(location.routePath) == .failed(EACCES),
             "a connect refused for permission is reported as such (got \(ControlServer.probe(location.routePath)))")
    let blocked = ControlServer(socketURL: socketURL, router: ACControlRouter())
    do {
        try blocked.start()
        acExpect(false, "a socket that cannot be probed must stop the start")
    } catch let error as ControlSocketError {
        acExpect(error == .system(step: "connect", code: EACCES), "the start says the connect failed (got \(error))")
    } catch {
        acExpect(false, "unexpected error \(error)")
    }
    acExpect(!blocked.isRunning, "nothing is listening")
    if case .ownSocket? = try? location.entry() {} else { acExpect(false, "and the socket file was left in place") }
    _ = unlink(socketURL.path)

    // Refused, then a live socket replaces the stale one before the removal:
    // the live one is kept.
    acExpect(acBindSocket(location, listening: false) != nil, "a stale socket fixture binds again")
    acExpect(ControlServer.probe(location.routePath) == .refused, "a socket nobody listens on is refused")
    var live: Int32 = -1
    do {
        try ControlServer.clearStaleSocket(location) { path in
            let verdict = ControlServer.probe(path)
            _ = unlink(socketURL.path)
            live = acBindSocket(location, listening: true) ?? -1
            return verdict
        }
    } catch {
        acExpect(false, "a refused socket is not an error (\(error))")
    }
    defer { if live >= 0 { close(live) } }
    acExpect(live >= 0, "a second copy's live socket took the name in the meantime")
    if case .ownSocket? = try? location.entry() {} else { acExpect(false, "the newer live socket was not deleted") }
    acExpect(ControlServer.probe(location.routePath) == .answered, "and still answers")
    let late = ControlServer(socketURL: socketURL, router: ACControlRouter())
    do {
        try late.start()
        acExpect(false, "a start beside a live socket must refuse")
    } catch let error as ControlSocketError {
        acExpect(error == .alreadyRunning, "it reports another visualizer is running (got \(error))")
    } catch {
        acExpect(false, "unexpected error \(error)")
    }
    close(live)
    live = -1

    // The socket vanishes between the look and the connect (a copy that was
    // stopping removed it): the name is free, so the start goes on to bind.
    // Throwing here left the new copy without a control channel for life.
    for vanished in [ENOENT, ENOTDIR] {
        acExpect(ControlServer.probe(location.routePath) == .refused, "the closed socket is stale (\(vanished))")
        var seen: ControlSocketProbe?
        do {
            try ControlServer.clearStaleSocket(location) { path in
                _ = unlink(socketURL.path)
                let verdict = ControlServer.probe(path)
                seen = verdict
                return vanished == ENOENT ? verdict : .failed(ENOTDIR)
            }
        } catch {
            acExpect(false, "a socket that went away before the connect is not an error (errno \(vanished), got \(error))")
        }
        acExpect(seen == .failed(ENOENT), "the connect found no file (got \(String(describing: seen)))")
        acExpect((try? location.entry()) == .missing, "and the name is free to bind")
        acExpect(acBindSocket(location, listening: false) != nil, "a stale socket fixture binds for the next case")
    }
    do {
        try ControlServer.clearStaleSocket(location) { _ in .failed(EACCES) }
        acExpect(false, "any other connect error still stops the start")
    } catch let error as ControlSocketError {
        acExpect(error == .system(step: "connect", code: EACCES), "and says the connect failed (got \(error))")
    } catch {
        acExpect(false, "unexpected error \(error)")
    }

    // The plain case: the stale file it inspected is removed and replaced.
    acExpect(ControlServer.probe(location.routePath) == .refused, "the closed socket is stale now")
    let server = acStartServer(socketURL, router: ACControlRouter())
    defer { server.stop() }
    acExpect(server.isRunning && ControlServer.probe(location.routePath) == .answered, "a refused stale socket is replaced")
}

private func testControlBoundsConcurrency() {
    let folder = acTemporaryFolder()
    defer { acRemove(folder) }
    let socketURL = folder.appendingPathComponent(ControlChannel.socketFileName)
    let router = ACControlRouter()
    router.holdCommands = ["status"]
    let server = acStartServer(socketURL, router: router, limits: ControlServer.Limits(maximumConcurrent: 4))
    defer { server.stop() }

    let group = DispatchGroup()
    let lock = NSLock()
    var answers: [ControlReply] = []
    for _ in 0..<4 {
        group.enter()
        DispatchQueue.global().async {
            let reply = ControlClient(socketURL: socketURL, responseTimeout: 20).send(command: "status", args: [:])
            lock.lock(); answers.append(reply); lock.unlock()
            group.leave()
        }
    }
    acExpect(acWait(5) { router.held == 4 }, "four requests are being served at once (held \(router.held))")
    let fifth = ControlClient(socketURL: socketURL, responseTimeout: 5).send(command: "status", args: [:])
    guard case .failure(let busy) = fifth else {
        acExpect(false, "a fifth concurrent request is refused, not queued (got \(fifth))")
        return
    }
    acExpect(busy.code == "busy" && busy.exit == .unavailable, "it is told busy, exit 3 (got \(busy.code))")
    acExpect(server.statistics.busy >= 1, "the refusal is counted")
    acExpect(router.calls.count == 4, "the busy request never reached the router")

    router.release()
    acExpect(group.wait(timeout: .now() + 10) == .success, "the held requests finish once released")
    acExpect(answers.count == 4 && answers.allSatisfy { if case .ok = $0 { return true } else { return false } },
             "all four held requests are answered")
    if case .ok = ControlClient(socketURL: socketURL, responseTimeout: 5).send(command: "status", args: [:]) {} else {
        acExpect(false, "a worker is free again afterwards")
    }
}

private func testControlSurvivesClientsThatLeaveOrNeverRead() {
    let folder = acTemporaryFolder()
    defer { acRemove(folder) }
    let socketURL = folder.appendingPathComponent(ControlChannel.socketFileName)

    // A client that sends and closes before the answer: the write hits a
    // closed peer. Without SO_NOSIGPIPE this would kill this test process.
    let router = ACControlRouter()
    router.sleepSeconds = 0.3
    router.largeReplyBytes = 512 * 1024
    let server = acStartServer(socketURL, router: router)
    guard let leaving = acConnect(socketURL) else {
        acExpect(false, "the departing client connects")
        return
    }
    acSend(leaving, acRequest("status"))
    acExpect(acWait(5) { router.calls.count == 1 }, "the request reaches the router")
    close(leaving)
    acExpect(acWait(5) { server.statistics.dropped >= 1 },
             "the answer to a departed client is dropped, not fatal (\(server.statistics))")
    if case .ok = ControlClient(socketURL: socketURL, responseTimeout: 10).send(command: "status", args: [:]) {} else {
        acExpect(false, "the server keeps answering after a client left early")
    }
    server.stop()

    // A client that sends and never reads a large answer holds its worker
    // only until the write deadline.
    let stuckRouter = ACControlRouter()
    stuckRouter.largeReplyBytes = 2 * 1024 * 1024
    let stuckServer = acStartServer(socketURL, router: stuckRouter,
                                    limits: ControlServer.Limits(maximumConcurrent: 1, sendTimeout: 0.3, writeDeadline: 1))
    defer { stuckServer.stop() }
    guard let stuck = acConnect(socketURL) else {
        acExpect(false, "the stuck client connects")
        return
    }
    defer { close(stuck) }
    acSend(stuck, acRequest("status"))
    let started = Date()
    acExpect(acWait(6) { stuckServer.statistics.dropped >= 1 }, "the server gives up on a client that never reads")
    acExpect(Date().timeIntervalSince(started) < 5, "within its write deadline")
    stuckRouter.largeReplyBytes = 0
    if case .ok = ControlClient(socketURL: socketURL, responseTimeout: 10).send(command: "status", args: [:]) {} else {
        acExpect(false, "and serves the next connection with its only worker")
    }
}

private func testControlWorksThroughLongPaths() {
    let base = acTemporaryFolder()
    defer { acRemove(base) }
    var folder = base
    for _ in 0..<3 {
        folder.appendPathComponent(String(repeating: "deep-folder-", count: 4), isDirectory: true)
        acExpect(mkdir(folder.path, 0o700) == 0, "a nested folder is created")
    }
    let socketURL = folder.appendingPathComponent(ControlChannel.socketFileName)
    acExpect(socketURL.path.utf8.count > ControlSocketAddress.maximumPathBytes,
             "the socket path is longer than sun_path holds (\(socketURL.path.utf8.count) bytes)")
    let server = acStartServer(socketURL, router: ACControlRouter())
    defer { server.stop() }
    if case .ok = ControlClient(socketURL: socketURL, responseTimeout: 10).send(command: "status", args: [:]) {} else {
        acExpect(false, "the client reaches a server whose path exceeds sun_path, through the volume route")
    }

    do {
        _ = try ControlSocketAddress.make(path: "/" + String(repeating: "a", count: ControlSocketAddress.maximumPathBytes))
        acExpect(false, "an address longer than sun_path is refused")
    } catch {
        acExpect(error as? ControlSocketError == .pathTooLong, "as too long, never truncated")
    }
    acExpect((try? ControlSocketAddress.make(path: "/" + String(repeating: "a", count: ControlSocketAddress.maximumPathBytes - 1))) != nil,
             "an address that just fits is accepted")
}

private func testControlClientMapsEveryFailure() {
    let folder = acTemporaryFolder()
    defer { acRemove(folder) }

    func failure(_ url: URL) -> ControlFailure? {
        if case .failure(let failure) = ControlClient(socketURL: url, responseTimeout: 5).send(command: "status", args: [:]) {
            return failure
        }
        return nil
    }

    let missingFolder = failure(folder.appendingPathComponent("missing/\(ControlChannel.socketFileName)"))
    acExpect(missingFolder?.code == ControlClientError.notRunning && missingFolder?.exit == .unavailable,
             "a missing folder means not running, exit 3")
    acExpect(missingFolder?.message == "visualizer is not running. Start it with: visualizer launch",
             "with the exact sentence (got \(missingFolder?.message ?? ""))")
    acExpect(failure(folder.appendingPathComponent(ControlChannel.socketFileName))?.code == ControlClientError.notRunning,
             "a missing socket means not running")

    let regular = folder.appendingPathComponent("plain-file")
    acExpect(FileManager.default.createFile(atPath: regular.path, contents: Data()), "a plain-file fixture")
    let notSocket = failure(regular)
    acExpect(notSocket?.code == ControlClientError.socketPathInvalid && notSocket?.exit == .usage,
             "a file that is not a socket is an invalid socket path, exit 2 (got \(notSocket?.code ?? ""))")

    let shared = folder.appendingPathComponent("shared", isDirectory: true)
    acExpect(mkdir(shared.path, 0o700) == 0 && chmod(shared.path, 0o777) == 0, "a world-writable folder fixture")
    let denied = failure(shared.appendingPathComponent(ControlChannel.socketFileName))
    acExpect(denied?.code == ControlClientError.socketDenied && denied?.exit == .unavailable,
             "a socket in a folder others can write is never dialed (got \(denied?.code ?? ""))")

    // A stale socket: the file is there, nobody answers.
    let staleURL = folder.appendingPathComponent(ControlChannel.socketFileName)
    let server = acStartServer(staleURL, router: ACControlRouter())
    server.stop()
    acExpect(failure(staleURL)?.code == ControlClientError.notRunning, "a stopped server means not running")
}

/// A suspended actor-hop analogue: cancellation cannot release the barrier.
/// Restoring swaps the current value and safety backup, so a duplicate undoes it.
private final class ACQueuedRestoreRouter: ControlRouter, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private var current = "before"
    private var backup = "restored"
    private var mutations = 0

    var state: (String, Int) {
        lock.lock(); defer { lock.unlock() }
        return (current, mutations)
    }

    private func park(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if released { lock.unlock(); continuation.resume() }
        else { self.continuation = continuation; lock.unlock() }
    }

    func release() {
        lock.lock()
        released = true
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume()
    }

    func handle(command: String, args: [String: Any]) async -> ControlReply {
        await handle(command: command, args: args, operation: ControlOperation())
    }

    func handle(command: String, args: [String: Any], operation: ControlOperation) async -> ControlReply {
        await withCheckedContinuation { park($0) }
        guard operation.beginDispatch() else { return .failure(ControlOperation.cancelled) }
        return dispatch(command)
    }

    private func dispatch(_ command: String) -> ControlReply {
        lock.lock(); defer { lock.unlock() }
        if command == "backups.restore" {
            swap(&current, &backup)
            mutations += 1
        }
        return .ok(["state": current])
    }
}

private func testQueuedRestoreIsCancelledBeforeDispatch() {
    let folder = acTemporaryFolder()
    defer { acRemove(folder) }
    let router = ACQueuedRestoreRouter()
    let socketURL = folder.appendingPathComponent(ControlChannel.socketFileName)
    let server = acStartServer(socketURL, router: router,
                               limits: ControlServer.Limits(maximumConcurrent: 1, routerTimeout: 0.05))
    defer { router.release(); server.stop() }
    let client = ControlClient(socketURL: socketURL, responseTimeout: 5)
    guard case .failure(let failure) = client.send(command: "backups.restore", args: ["confirmed": true]) else {
        acExpect(false, "queued restore times out")
        return
    }
    acExpect(failure.message.contains("cancelled before dispatch"), "queued timeout guarantees no mutation")
    for _ in 0..<5 {
        guard case .failure(let retry) = client.send(command: "backups.restore", args: ["confirmed": true]) else {
            acExpect(false, "queued retry is refused"); return
        }
        acExpect(retry.code == "busy", "even cancelled tasks occupy their slot until they finish")
    }
    router.release()
    acExpect(acWait(2) {
        if case .ok = client.send(command: "status", args: [:]) { return true }
        return false
    }, "cancelled queue drains")
    acExpect(router.state == ("before", 0), "released timed-out mutation never runs")
    guard case .ok = client.send(command: "backups.restore", args: ["confirmed": true]) else {
        acExpect(false, "an explicit restore after confirmed cancellation succeeds"); return
    }
    acExpect(router.state == ("restored", 1), "restore runs once, not twice undoing itself via its safety backup")

    let source = (try? sourceText(contentsOf: acRepositoryRoot.appendingPathComponent(
        "visualizer/visualizer/ClaudeVisualizer/Services/AppControlRouter.swift"))) ?? ""
    let host = source.components(separatedBy: "// MARK: - Dispatch").last ?? ""
    acExpect(host.range(of: "guard operation.beginDispatch()")?.lowerBound ?? host.endIndex <
             host.range(of: "switch command")?.lowerBound ?? host.startIndex,
             "the actual main-actor host gates every dispatch before its command switch")
}

private func testTimedOutRestoreKeepsItsConcurrencySlot() {
    let folder = acTemporaryFolder()
    defer { acRemove(folder) }
    let socketURL = folder.appendingPathComponent(ControlChannel.socketFileName)
    let router = ACControlRouter()
    router.holdCommands = ["backups.restore"]
    let server = acStartServer(socketURL, router: router,
                               limits: ControlServer.Limits(maximumConcurrent: 1, routerTimeout: 0.05))
    defer { router.release(); server.stop() }
    let client = ControlClient(socketURL: socketURL, responseTimeout: 5)
    guard case .failure(let failure) = client.send(command: "backups.restore", args: ["confirmed": true]) else {
        acExpect(false, "held restore times out")
        return
    }
    acExpect(failure.message.lowercased().contains("outcome unknown") &&
             !failure.message.lowercased().contains("try again"),
             "started restore timeout warns outcome unknown, never recommends a retry")
    for _ in 0..<5 {
        guard case .failure(let retry) = client.send(command: "backups.restore", args: ["confirmed": true]) else {
            acExpect(false, "restore retry is refused while first operation is outstanding")
            return
        }
        acExpect(retry.code == "busy", "timed-out work still occupies the outstanding-operation limit")
    }
    acExpect(router.calls == ["backups.restore"], "a retry cannot restore the newly created safety backup")
    router.release()
    acExpect(acWait(2) { router.held == 0 }, "outstanding restore finishes after release")
    acExpect(acWait(2) {
        if case .ok = client.send(command: "status", args: [:]) { return true }
        return false
    }, "the concurrency slot is released on completion")
}

private func testControlTimeoutsAnswerInsteadOfHanging() {
    let folder = acTemporaryFolder()
    defer { acRemove(folder) }
    let socketURL = folder.appendingPathComponent(ControlChannel.socketFileName)
    let router = ACControlRouter()
    router.sleepSeconds = 1
    let server = acStartServer(socketURL, router: router,
                               limits: ControlServer.Limits(requestTimeout: 0.3, routerTimeout: 0.3))
    defer { server.stop() }

    let slow = ControlClient(socketURL: socketURL, responseTimeout: 10).send(command: "status", args: [:])
    guard case .failure(let notResponding) = slow else {
        acExpect(false, "a router that does not answer in time yields a refusal (got \(slow))")
        return
    }
    acExpect(notResponding.code == "app_not_responding" && notResponding.exit == .unavailable,
             "app_not_responding, exit 3 (got \(notResponding.code))")

    let partial = acFailure(acRaw(socketURL, Data("{\"v\":1,".utf8)))
    acExpect(partial?.code == "request_timeout", "a request line that never finishes times out (got \(partial?.code ?? "nothing"))")

    router.sleepSeconds = 2
    let impatient = ControlClient(socketURL: socketURL, responseTimeout: 0.1).send(command: "status", args: [:])
    if case .failure(let timeout) = impatient {
        acExpect(timeout.code == ControlClientError.timeout && timeout.exit == .unavailable,
                 "the client's own wait ends with timeout, exit 3 (got \(timeout.code))")
    } else {
        acExpect(false, "the client gives up after its response timeout")
    }
}
