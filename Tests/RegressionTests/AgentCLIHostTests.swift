import Darwin
import Foundation
import ClaudeVisualizerCore

/// agent-cli, waves 3 and 4: what only a listener that has really served, or
/// the isolated test host and its runtime harness, can get wrong.
///
/// * The two keyed listeners rebind an address and port they served on a
///   moment ago (the closed connections wait in TIME_WAIT: no other program
///   holds the port, so the bind is retried with SO_REUSEADDR), and their
///   2-second tick tries a refused address again. Before, revoking the last
///   dashboard key and creating a new one right away left Tailscale closed
///   until an interface changed — the very incident flow.
/// * Their `stop()` returns only once their sockets are closed (#54): it
///   used to wait on the accept queue, which the cancel handler that closes
///   a socket may reach only later, so the rebind above sometimes found the
///   listener's own old socket and read "in use by another program".
/// * They never take a port over from another program (wave 4): on 0.0.0.0,
///   on [::], or on the very same address, listening or only bound, the
///   start fails as "in use". Since wave 5 binds alone decide that, never a
///   connection that may wait for an answer that never comes.
/// * `VisualizerControlHost` is an executable target the suite cannot import,
///   so its guards are pinned in its source here and run for real by
///   `scripts/test_agent_cli.sh`, whose own shape is pinned below.
/// * Every agent-cli check removes its own temp entries, also in the focused
///   run, which returns before `RegressionTempSweep.finish()`; the check
///   looks only at the entries this process made.
///
/// The listeners under test bind loopback only, on kernel-chosen ports, with
/// private owner queues; the refused address is a literal that is not this
/// Mac's, so nothing of theirs listens beyond loopback (deciding whether a
/// port is held binds a wildcard for a moment, never listening there). The
/// other program holding a port is an Apple-signed python3 that never
/// answers (`HostPortHolder`).
func runAgentCLIHostTests() {
    testListenersCloseTheirPortBeforeStopReturns()
    testListenersRebindAPortTheyJustServedOn()
    testListenersNeverTakeOverAPortAnotherProgramHolds()
    testListenersDecideAHeldPortByBindingOnly()
    testListenersRetryARefusedAddressOnTheirTick()
    testTemporaryEntryCheckIsPerProcess()
    testHostDataFolderMustBeTemporary()
    testControlHostGuardsItself()
    testRuntimeHarnessShape()
    print("Agent CLI host checks passed")
}

// MARK: - Helpers

private func hostExpect(_ condition: @autoclosure () -> Bool, _ reason: String,
                        file: StaticString = #fileID, line: UInt = #line) {
    if !condition() {
        print("FAIL: agent-cli host (\(file):\(line)): \(reason)")
        exit(1)
    }
}

private let hostRepositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func hostSource(_ relative: String) -> String {
    (try? sourceText(contentsOf: hostRepositoryRoot.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

/// A private scratch folder the sweep knows by name; the caller removes it.
private func hostScratch() -> URL {
    let root = AgentCLITemporaryEntries.folder("host")
    hostExpect((try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                         attributes: [.posixPermissions: 0o700])) != nil,
               "the scratch folder is created")
    return root
}

private func hostWait(upTo seconds: TimeInterval, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        usleep(50_000)
    }
    return condition()
}

/// One HTTP request over loopback IPv4, read to the end. The listener
/// answers and closes first, so ITS side of the connection is the one left in
/// TIME_WAIT on 127.0.0.1:port — what blocked the rebind.
private func hostRequest(port: UInt16, path: String) -> String {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return "" }
    defer { close(fd) }
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard connected == 0 else { return "" }
    let request = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n"
    _ = request.withCString { send(fd, $0, strlen($0), 0) }
    var answer = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = recv(fd, &buffer, buffer.count, 0)
        guard count > 0 else { break }
        answer.append(contentsOf: buffer[0..<count])
    }
    return String(decoding: answer, as: UTF8.self)
}

/// Binds 127.0.0.1:port or [::1]:port WITHOUT SO_REUSEADDR and closes it
/// again: 0 when nothing holds the port there any more, else the errno.
private func hostPlainBindError(_ address: String, port: UInt16) -> Int32 {
    let ipv6 = address.contains(":")
    let fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return errno }
    defer { close(fd) }
    let bound: Int32
    if ipv6 {
        var one: Int32 = 1
        _ = setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
        var target = sockaddr_in6()
        target.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        target.sin6_family = sa_family_t(AF_INET6)
        target.sin6_port = port.bigEndian
        target.sin6_addr = in6addr_loopback
        bound = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
    } else {
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        target.sin_addr.s_addr = inet_addr("127.0.0.1")
        bound = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }
    return bound == 0 ? 0 : errno
}

/// The agent-cli checks end by looking for temp entries they left behind
/// (`runAgentCLITests`). The focused run returns before
/// `RegressionTempSweep.finish()`, so a check that forgets its folder — or a
/// delayed write that recreates one — would pile up in the owner's temp folder.
///
/// Only the entries THIS process made are checked (wave 4). Every agent-cli
/// temp-folder helper names its folder through `folder(_:)`, which records
/// it. Comparing the whole temp folder before and after the run let a suite
/// running at the same time in another worktree — or the visual harness —
/// fail this one with its own folders.
final class AgentCLITemporaryEntries {
    static let prefix = "visualizer-agentcli-"
    private static let lock = NSLock()
    private static var made: Set<String> = []

    init() {}

    /// A new temp-folder location, `visualizer-agentcli-<family>-<UUID>` (a
    /// family `RegressionTempSweep` knows), recorded as this process's. The
    /// caller creates it and removes it.
    static func folder(_ family: String) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("\(prefix)\(family)-\(UUID().uuidString)", isDirectory: true)
        lock.lock(); made.insert(url.lastPathComponent); lock.unlock()
        return url
    }

    /// The recorded entries that are still there (also a dangling link).
    func leftBehind() -> [String] {
        Self.lock.lock()
        let names = Self.made
        Self.lock.unlock()
        let root = NSTemporaryDirectory()
        return names.filter { name in
            var info = stat()
            return lstat((root as NSString).appendingPathComponent(name), &info) == 0
        }.sorted()
    }

    /// Fails when an entry this process made is still there. A short grace
    /// lets a removal still running on another queue finish.
    func expectNoneLeft() {
        var remaining = leftBehind()
        let deadline = Date().addingTimeInterval(2)
        while !remaining.isEmpty && Date() < deadline {
            usleep(100_000)
            remaining = leftBehind()
        }
        guard remaining.isEmpty else {
            print("FAIL: agent-cli: the checks left \(remaining.count) temp folder(s) behind: "
                  + remaining.joined(separator: ", ")
                  + ". Every check removes what it makes, also in the focused run.")
            exit(1)
        }
    }
}

// MARK: - Listeners

/// #54: `stop()` returns only once the listener's sockets are closed. Start
/// on a kernel-chosen loopback port, stop, and at once bind that port
/// WITHOUT SO_REUSEADDR on 127.0.0.1 and on ::1: nothing may hold it any
/// more, in any round. Before, `stop()` waited with an empty `sync` on the
/// accept queue, and the cancel handler that closes a socket may run after
/// it, so switching a listener on again right away sometimes found its own
/// old socket still listening: "Port … is in use by another program" (a
/// flaky CI run of the rebind check below). No request is served here, so
/// no connection waits in TIME_WAIT and a plain bind decides.
private func testListenersCloseTheirPortBeforeStopReturns() {
    let root = hostScratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AccessKeyStore(directory: root.appendingPathComponent("keys", isDirectory: true))
    let log = ServerAccessLog(url: root.appendingPathComponent("access-log/events.json"))
    defer { log.clear() }
    let owner = DispatchQueue(label: "visualizer.agentcli.host-stop-closes")
    let rounds = 300

    /// The binds that found the port still held, as "address:port errno".
    func held(_ port: UInt16) -> [String] {
        ["127.0.0.1", "::1"].compactMap { address in
            let code = hostPlainBindError(address, port: port)
            return code == 0 ? nil : "\(address):\(port) errno \(code)"
        }
    }

    var dashboardHeld: [String] = []
    for _ in 0..<rounds {
        let dashboard = DashboardLocalHTTPServer(port: 0, keyStore: store,
                                                 statePath: root.appendingPathComponent("state.json"),
                                                 usagePath: root.appendingPathComponent("usage-summary.json"),
                                                 historyPath: root.appendingPathComponent("usage-history.json"),
                                                 accessLog: log, interfaceAddresses: { [] }, ownerQueue: owner)
        owner.sync {
            hostExpect(dashboard.start() == .ready, "the dashboard starts on a kernel-chosen loopback port")
            let port = dashboard.boundPort ?? 0
            hostExpect(port != 0, "and reports the port")
            dashboard.stop()
            dashboardHeld += held(port)
        }
    }
    hostExpect(dashboardHeld.isEmpty, "the dashboard's stop() returns with its port closed "
               + "(\(dashboardHeld.count) of \(rounds * 2) binds found it held: \(dashboardHeld.prefix(3)))")

    var peerHeld: [String] = []
    for _ in 0..<rounds {
        let peer = PeerStateHTTPServer(port: 0, statePath: root.appendingPathComponent("state.json"), keyStore: store,
                                       accessLog: log, interfaceAddresses: { [] }, ownerQueue: owner)
        owner.sync {
            var ready = false
            peer.start(network: PeerNetworkSettings(), onReady: { ready = true }, onFailure: { _ in })
            hostExpect(ready, "the Other Mac listener starts on a kernel-chosen loopback port")
            let port = peer.boundPort ?? 0
            hostExpect(port != 0, "and reports the port")
            peer.stop()
            peerHeld += held(port)
        }
    }
    hostExpect(peerHeld.isEmpty, "the Other Mac listener's stop() returns with its port closed "
               + "(\(peerHeld.count) of \(rounds * 2) binds found it held: \(peerHeld.prefix(3)))")
}

/// Serve a request, switch the listener off, switch it on again on the same
/// port: the closed connection still holds the address and port in
/// TIME_WAIT, and a plain bind fails ("Port … is in use") for half a minute.
/// Nothing answers on the port, so the listener retries with SO_REUSEADDR.
/// The same bind runs when the last key is revoked and a new one created, on
/// the network addresses.
private func testListenersRebindAPortTheyJustServedOn() {
    let root = hostScratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AccessKeyStore(directory: root.appendingPathComponent("keys", isDirectory: true))
    let log = ServerAccessLog(url: root.appendingPathComponent("access-log/events.json"))
    defer { log.clear() }
    let owner = DispatchQueue(label: "visualizer.agentcli.host-rebind")
    func dashboard(port: UInt16) -> DashboardLocalHTTPServer {
        DashboardLocalHTTPServer(port: port, keyStore: store,
                                 statePath: root.appendingPathComponent("state.json"),
                                 usagePath: root.appendingPathComponent("usage-summary.json"),
                                 historyPath: root.appendingPathComponent("usage-history.json"),
                                 accessLog: log, interfaceAddresses: { [] }, ownerQueue: owner)
    }

    let first = dashboard(port: 0)
    let port: UInt16 = owner.sync {
        hostExpect(first.start() == .ready, "the dashboard starts on a kernel-chosen loopback port")
        return first.boundPort ?? 0
    }
    hostExpect(port != 0, "and reports the port")
    let answer = hostRequest(port: port, path: "/api/state")
    hostExpect(answer.hasPrefix("HTTP/1.1 "), "it served a request on 127.0.0.1:\(port) (got \(answer.prefix(40)))")
    owner.sync { first.stop() }
    let again = dashboard(port: port)
    owner.sync {
        let status = again.start()
        hostExpect(status == .ready,
                   "the dashboard binds the port it served on a moment ago, right after it was switched off (got \(status))")
        again.stop()
    }

    let peerState = root.appendingPathComponent("state.json")
    func peer(port: UInt16) -> PeerStateHTTPServer {
        PeerStateHTTPServer(port: port, statePath: peerState, keyStore: store, accessLog: log,
                            interfaceAddresses: { [] }, ownerQueue: owner)
    }
    let firstPeer = peer(port: 0)
    let peerPort: UInt16 = owner.sync {
        var ready = false
        firstPeer.start(network: PeerNetworkSettings(), onReady: { ready = true }, onFailure: { _ in })
        hostExpect(ready, "the Other Mac listener starts on a kernel-chosen loopback port")
        return firstPeer.boundPort ?? 0
    }
    let peerAnswer = hostRequest(port: peerPort, path: "/api/state")
    hostExpect(peerAnswer.hasPrefix("HTTP/1.1 "), "it served a request on 127.0.0.1:\(peerPort)")
    owner.sync { firstPeer.stop() }
    let peerAgain = peer(port: peerPort)
    owner.sync {
        var ready = false
        var failure: Error?
        peerAgain.start(network: PeerNetworkSettings(), onReady: { ready = true }, onFailure: { failure = $0 })
        hostExpect(ready, "the Other Mac listener binds the port it served on a moment ago (got \(String(describing: failure)))")
        peerAgain.stop()
    }
}

/// Another program holding a port, by default listening on 0.0.0.0:<port>
/// as a separate dashboard service can on 8077. It is a separate
/// `/usr/bin/python3` process: an Apple-signed program may listen on every
/// address without the macOS firewall asking about it, which the freshly
/// built test binary may not. Nothing ever answers on it; it only counts the
/// connections it accepts.
private final class HostPortHolder {
    enum Kind {
        /// 0.0.0.0, listening.
        case wildcardV4
        /// 0.0.0.0, bound but not listening (yet): a connection to the port
        /// gets no answer, and still the port is that program's.
        case boundWildcardV4
        /// [::] with IPv6-only off: IPv4 and IPv6 alike.
        case dualStack
        /// [::] with IPv6-only on.
        case wildcardV6Only
        /// One literal address, listening.
        case exact(String)

        var arguments: [String] {
            switch self {
            case .wildcardV4: return ["4", "0.0.0.0", "-", "1"]
            case .boundWildcardV4: return ["4", "0.0.0.0", "-", "0"]
            case .dualStack: return ["6", "::", "0", "1"]
            case .wildcardV6Only: return ["6", "::", "1", "1"]
            case .exact(let address): return [address.contains(":") ? "6" : "4", address, "1", "1"]
            }
        }
    }

    private static let script = """
    import select, socket, sys
    family, address, v6only, listening = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "1"
    s = socket.socket(socket.AF_INET6 if family == "6" else socket.AF_INET, socket.SOCK_STREAM)
    if family == "6":
        s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1 if v6only == "1" else 0)
    s.bind((address, 0))
    if listening:
        s.listen(16)
    s.setblocking(False)
    print(s.getsockname()[1], flush=True)
    for line in sys.stdin:
        accepted = 0
        while listening and select.select([s], [], [], 0.5)[0]:
            try:
                connection, _ = s.accept()
            except BlockingIOError:
                break
            connection.close()
            accepted += 1
        print(accepted, flush=True)
    """
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private var launched = false
    private(set) var port: UInt16 = 0

    init?(_ kind: Kind = .wildcardV4) {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", Self.script] + kind.arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // A write after the holder ended must not end the suite with SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        guard (try? process.run()) != nil else { return nil }
        launched = true
        guard let line = readLine(timeout: 15), let port = UInt16(line), port != 0 else { stop(); return nil }
        self.port = port
    }

    /// How many connections the holder accepted since it was last asked.
    func acceptedConnections() -> Int? {
        let request = Data("count\n".utf8)
        let written = request.withUnsafeBytes { Darwin.write(input.fileHandleForWriting.fileDescriptor, $0.baseAddress, $0.count) }
        guard written == request.count else { return nil }
        return readLine(timeout: 10).flatMap { Int($0) }
    }

    private func readLine(timeout: TimeInterval) -> String? {
        let fd = output.fileHandleForReading.fileDescriptor
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let newline = buffer.firstIndex(of: 0x0a) {
                let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...newline)
                return line.trimmingCharacters(in: .whitespaces)
            }
            guard Date() < deadline else { return nil }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 200) >= 0 else { return nil }
            guard poller.revents != 0 else { continue }
            var chunk = [UInt8](repeating: 0, count: 256)
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { return nil }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        guard launched else { return }
        launched = false
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }
}

/// Connects to 127.0.0.1:port (or [::1]:port) and closes again; true when
/// it connected.
private func hostConnect(port: UInt16, ipv6: Bool = false) -> Bool {
    let fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    if ipv6 {
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        address.sin6_addr = in6addr_loopback
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        } == 0
    }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    } == 0
}

/// R1 (wave 4): another program on 0.0.0.0:<port> keeps its port. With
/// SO_REUSEADDR on the first bind, macOS let the listener bind
/// 127.0.0.1:<port> anyway, and the more specific socket then took that
/// program's connections — and "Port … is in use by another program" never
/// appeared. Both listeners now bind without the option first, and use it
/// only when nothing else holds the port (TIME_WAIT,
/// `testListenersRebindAPortTheyJustServedOn`); since wave 5 binds decide
/// that, never a connection (`testListenersDecideAHeldPortByBindingOnly`).
private func testListenersNeverTakeOverAPortAnotherProgramHolds() {
    let root = hostScratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AccessKeyStore(directory: root.appendingPathComponent("keys", isDirectory: true))
    let log = ServerAccessLog(url: root.appendingPathComponent("access-log/events.json"))
    defer { log.clear() }
    let owner = DispatchQueue(label: "visualizer.agentcli.host-held-port")

    guard let holder = HostPortHolder() else {
        hostExpect(false, "/usr/bin/python3 holds a port on 0.0.0.0 for this check")
        return
    }
    defer { holder.stop() }
    let port = holder.port
    hostExpect(holder.acceptedConnections() == 0, "the other program has had no connection yet")

    let dashboard = DashboardLocalHTTPServer(port: port, keyStore: store,
                                             statePath: root.appendingPathComponent("state.json"),
                                             usagePath: root.appendingPathComponent("usage-summary.json"),
                                             historyPath: root.appendingPathComponent("usage-history.json"),
                                             accessLog: log, interfaceAddresses: { [] }, ownerQueue: owner)
    owner.sync {
        let status = dashboard.start()
        hostExpect(status == .unavailable("Port \(port) is in use by another program"),
                   "the dashboard does not start on a port another program holds on 0.0.0.0 (got \(status))")
        hostExpect(dashboard.boundPort == nil, "and listens on nothing")
        dashboard.stop()
    }
    hostExpect(holder.acceptedConnections() == 0, "deciding never connected to the port")
    hostExpect(hostConnect(port: port), "a connection to 127.0.0.1:\(port) is made")
    hostExpect((holder.acceptedConnections() ?? 0) >= 1,
               "and reaches the program holding the port, never the dashboard")

    let peer = PeerStateHTTPServer(port: port, statePath: root.appendingPathComponent("state.json"), keyStore: store,
                                   accessLog: log, interfaceAddresses: { [] }, ownerQueue: owner)
    owner.sync {
        var ready = false
        var failure: Error?
        peer.start(network: PeerNetworkSettings(), onReady: { ready = true }, onFailure: { failure = $0 })
        hostExpect(!ready && peer.boundPort == nil,
                   "the Other Mac listener does not start on a port another program holds on 0.0.0.0")
        let message = failure.map { ($0 as NSError).localizedDescription } ?? "no failure"
        hostExpect(message == "Port \(port) is in use by another program", "and says why (got \(message))")
        peer.stop()
    }
    _ = holder.acceptedConnections()
    hostExpect(hostConnect(port: port), "a connection to 127.0.0.1:\(port) is made")
    hostExpect((holder.acceptedConnections() ?? 0) >= 1,
               "and reaches the program holding the port, never the Other Mac listener")
}

/// W5-1 (wave 5): whether another program holds a port is decided by binds
/// alone. Wave 4 asked with a connect(): this Mac's own Tailscale IPv6
/// address does not answer a connection to a closed port, so after the last
/// key was revoked and a new one created, TIME_WAIT there read as "in use"
/// for half a minute, and every 2-second retry waited 150 ms on the main
/// queue. Now a throwaway socket binds the family's wildcard (no listen):
/// if that fails, another program holds the port; otherwise the real bind is
/// retried with SO_REUSEADDR, which a program on the very same address still
/// refuses. A program that has bound 0.0.0.0 but does not listen yet keeps
/// its port too; a connection there gets no answer at all, like one to the
/// Tailscale address, and deciding never waits for one (wave 4 waited 150 ms
/// each time). The holders count connections: deciding makes none.
/// And "Port P is in use by another program" reaches Settings as it is
/// (W5-5), not behind "Could not listen on port P:".
private func testListenersDecideAHeldPortByBindingOnly() {
    let root = hostScratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AccessKeyStore(directory: root.appendingPathComponent("keys", isDirectory: true))
    let log = ServerAccessLog(url: root.appendingPathComponent("access-log/events.json"))
    defer { log.clear() }
    let owner = DispatchQueue(label: "visualizer.agentcli.host-bind-only")

    /// Starts both listeners on `port`; their failure sentences (nil: it
    /// started, and was stopped again).
    func start(_ port: UInt16) -> (dashboard: String?, peer: String?, peerError: Error?) {
        owner.sync {
            let dashboard = DashboardLocalHTTPServer(port: port, keyStore: store,
                                                     statePath: root.appendingPathComponent("state.json"),
                                                     usagePath: root.appendingPathComponent("usage-summary.json"),
                                                     historyPath: root.appendingPathComponent("usage-history.json"),
                                                     accessLog: log, interfaceAddresses: { [] }, ownerQueue: owner)
            var dashboardFailure: String?
            switch dashboard.start() {
            case .ready: dashboardFailure = nil
            case .unavailable(let reason): dashboardFailure = reason
            case .stopped: dashboardFailure = "stopped"
            }
            dashboard.stop()
            let peer = PeerStateHTTPServer(port: port, statePath: root.appendingPathComponent("state.json"),
                                           keyStore: store, accessLog: log, interfaceAddresses: { [] }, ownerQueue: owner)
            var failure: Error?
            var ready = false
            peer.start(network: PeerNetworkSettings(), onReady: { ready = true }, onFailure: { failure = $0 })
            peer.stop()
            return (dashboardFailure, ready ? nil : failure.map { ($0 as NSError).localizedDescription } ?? "no answer",
                    failure)
        }
    }
    /// One literal address through the listeners' own bind; true when it
    /// opened (and is closed again), false with EADDRINUSE when held.
    func opens(_ address: String, _ port: UInt16) -> Bool {
        let started = Date()
        defer {
            hostExpect(Date().timeIntervalSince(started) < 0.1, "deciding \(address):\(port) never waits")
        }
        if let (fd, _) = ListenerSocket.open(address, port: port, backlog: 1) { close(fd); return true }
        hostExpect(errno == EADDRINUSE, "a held port reads as in use (errno \(errno))")
        return false
    }

    let cases: [(name: String, kind: HostPortHolder.Kind, v4: Bool, v6: Bool)] = [
        ("a dual-stack program on [::]", .dualStack, false, false),
        ("an IPv6-only program on [::]", .wildcardV6Only, true, false),
        ("a program on 127.0.0.1 itself", .exact("127.0.0.1"), false, true),
        ("a program on ::1 itself", .exact("::1"), true, false),
        ("a program that bound 0.0.0.0 and does not listen yet", .boundWildcardV4, false, true),
    ]
    for item in cases {
        guard let holder = HostPortHolder(item.kind) else {
            hostExpect(false, "/usr/bin/python3 holds a port for \(item.name)")
            return
        }
        defer { holder.stop() }
        let port = holder.port
        hostExpect(opens("127.0.0.1", port) == item.v4, "\(item.name): 127.0.0.1:\(port) \(item.v4 ? "opens" : "is in use")")
        hostExpect(opens("::1", port) == item.v6, "\(item.name): [::1]:\(port) \(item.v6 ? "opens" : "is in use")")
        let sentence = "Port \(port) is in use by another program"
        let result = start(port)
        hostExpect(result.dashboard == sentence, "\(item.name): the dashboard does not start (got \(result.dashboard ?? "ready"))")
        hostExpect(result.peer == sentence, "\(item.name): nor the Other Mac listener (got \(result.peer ?? "ready"))")
        if let error = result.peerError {
            hostExpect(PeerStateHTTPServer.startFailureSentence(error, port: port) == sentence,
                       "\(item.name): Settings shows the sentence as it is, not behind \"Could not listen on port\"")
        }
        // Deciding never connected; the holder's connections stay its own.
        // (A program that only bound the port accepts none: a connection
        // there would just wait, so none is tried.)
        if case .boundWildcardV4 = item.kind {
            hostExpect(result.dashboard != nil && result.peer != nil, "\(item.name): nothing of the listeners took the port")
        } else {
            hostExpect(holder.acceptedConnections() == 0, "\(item.name): deciding never connected to the port")
            // To the loopback address the program holds.
            hostExpect(hostConnect(port: port, ipv6: item.v4), "\(item.name): a connection to the port is made")
            hostExpect((holder.acceptedConnections() ?? 0) >= 1, "\(item.name): and reaches the program holding it")
        }
    }

    // Any other start failure says which port it was about.
    let other = NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES),
                        userInfo: [NSLocalizedDescriptionKey: "bind/listen on loopback:28078: Permission denied"])
    hostExpect(PeerStateHTTPServer.startFailureSentence(other, port: 28_078)
               == "Could not listen on port 28078: bind/listen on loopback:28078: Permission denied",
               "another failure keeps the port in front")
    let services = hostSource("visualizer/visualizer/ClaudeVisualizer/Services/ExternalServices.swift")
    hostExpect(services.contains("self.peerServingFailure = PeerStateHTTPServer.startFailureSentence(")
               && !services.contains("\"Could not listen on port \\(PeerRules.appStatePort): \\(error.localizedDescription)\""),
               "the app shows the Other Mac listener's start failure through that rule")

    // No connect(), no poll, no wait in the decision.
    let core = hostSource("Sources/ClaudeVisualizerCore/PeerStateHTTPServer.swift")
    let socketRule = core.range(of: "public enum ListenerSocket {").map { String(core[$0.lowerBound...]) } ?? ""
    hostExpect(!socketRule.isEmpty, "the bind rule is found")
    for word in ["connect(", "poll(", "probe", "Timeout"] {
        hostExpect(!socketRule.contains(word), "the bind rule never uses \(word)")
    }
    hostExpect(socketRule.contains("!wildcardIsHeld(family: family, port: port)")
               && socketRule.contains("SO_REUSEADDR") && socketRule.contains("IPV6_V6ONLY"),
               "a throwaway wildcard bind decides, IPv6 only for IPv6")
}

/// R3 (wave 4): the leftover check looks only at this process's entries. A
/// folder another run makes at the same moment, under the same prefix, is
/// none of its business; one of its own left behind still is.
private func testTemporaryEntryCheckIsPerProcess() {
    let checker = AgentCLITemporaryEntries()
    let elsewhere = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("\(AgentCLITemporaryEntries.prefix)elsewhere-\(UUID().uuidString)", isDirectory: true)
    hostExpect(mkdir(elsewhere.path, 0o700) == 0, "a folder as another run would make it")
    defer { try? FileManager.default.removeItem(at: elsewhere) }
    hostExpect(!checker.leftBehind().contains(elsewhere.lastPathComponent),
               "another run's folder is not this run's leftover")

    let mine = AgentCLITemporaryEntries.folder("selfcheck")
    hostExpect(mkdir(mine.path, 0o700) == 0, "a folder this run makes")
    hostExpect(checker.leftBehind().contains(mine.lastPathComponent), "is a leftover while it is there")
    try? FileManager.default.removeItem(at: mine)
    hostExpect(!checker.leftBehind().contains(mine.lastPathComponent), "and not once it is removed")
}

/// A network address macOS refused is tried again on every 2-second tick,
/// never left closed until an interface changes; a retry that changes
/// nothing is not reported as a change (Settings would redraw every tick).
/// The literal is not this Mac's, so every try is refused and nothing listens.
private func testListenersRetryARefusedAddressOnTheirTick() {
    let root = hostScratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AccessKeyStore(directory: root.appendingPathComponent("keys", isDirectory: true))
    let log = ServerAccessLog(url: root.appendingPathComponent("access-log/events.json"))
    defer { log.clear() }
    let owner = DispatchQueue(label: "visualizer.agentcli.host-retry")
    var dashboardReports = 0
    let dashboard = DashboardLocalHTTPServer(onAddressesChanged: { dashboardReports += 1 }, port: 0, keyStore: store,
        statePath: root.appendingPathComponent("state.json"),
        usagePath: root.appendingPathComponent("usage-summary.json"),
        historyPath: root.appendingPathComponent("usage-history.json"),
        accessLog: log, interfaceAddresses: { ["10.254.253.251"] }, ownerQueue: owner)
    let peer = PeerStateHTTPServer(port: 0, statePath: root.appendingPathComponent("state.json"), keyStore: store,
                                   accessLog: log, interfaceAddresses: { ["100.100.254.251"] }, ownerQueue: owner)
    defer { owner.sync { dashboard.stop(); peer.stop() } }

    var dashboardStart = 0
    var peerStart = 0
    owner.sync {
        hostExpect((try? store.create(name: "retry", scopes: [.dashboard, .peer], expiresAt: nil)) != nil, "a key for both")
        hostExpect(dashboard.start(network: DashboardNetworkSettings(lan: true, requireKeyOnLAN: true)) == .ready, "the dashboard starts")
        peer.start(network: PeerNetworkSettings(tailscale: true, requireKeyOnTailscale: true), onReady: {}, onFailure: { _ in })
        hostExpect(dashboard.networkStatus(.lan).closedReason == .bindFailed && dashboard.networkBindAttempts >= 1,
                   "the dashboard tried its local-network address and macOS refused it")
        hostExpect(peer.networkStatus(.tailscale).closedReason == .bindFailed && peer.networkBindAttempts >= 1,
                   "and so did the Other Mac listener")
        dashboardStart = dashboard.networkBindAttempts
        peerStart = peer.networkBindAttempts
    }
    // The dashboard's first tick only notes the interface list; from then on
    // every tick tries the refused address again.
    let retried = hostWait(upTo: 9) {
        owner.sync { dashboard.networkBindAttempts >= dashboardStart + 2 && peer.networkBindAttempts >= peerStart + 2 }
    }
    let counts = owner.sync { (dashboard.networkBindAttempts - dashboardStart, peer.networkBindAttempts - peerStart) }
    hostExpect(retried, "a refused address is tried again on the 2-second tick (dashboard +\(counts.0), Other Mac +\(counts.1))")

    let (reports, attempts) = owner.sync { (dashboardReports, dashboard.networkBindAttempts) }
    hostExpect(hostWait(upTo: 4) { owner.sync { dashboard.networkBindAttempts > attempts } }, "and again on the next tick")
    owner.sync {
        hostExpect(dashboardReports == reports, "a retry that changes nothing is not reported as a change")
        hostExpect(dashboard.addresses.isEmpty && peer.addresses.isEmpty, "a refused address never reads as open")
    }
}

// MARK: - The test host

/// The host keeps its data only inside this user's temporary folder, compared
/// by physical path, and never under the home folder.
private func testHostDataFolderMustBeTemporary() {
    let root = hostScratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let temporary = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    let realHome = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    func inside(_ url: URL, roots: [URL] = [temporary], home: URL = realHome) -> Bool {
        VisualizerCLILocal.isInsideTemporaryFolder(url, roots: roots, home: home)
    }
    hostExpect(inside(root.appendingPathComponent("a/not-yet-made", isDirectory: true)),
               "a folder (made or not yet) inside the temporary folder is accepted")
    hostExpect(!inside(temporary), "the temporary folder itself is not")
    hostExpect(!inside(URL(fileURLWithPath: "/", isDirectory: true)), "nor the root folder")
    hostExpect(!inside(realHome.appendingPathComponent("vz-agentcli-never-made", isDirectory: true)),
               "nor a folder under the home folder")
    hostExpect(!inside(realHome), "nor the home folder itself")
    hostExpect(!inside(root.appendingPathComponent("../../..", isDirectory: true)), "a path that climbs out is judged where it lands")
    hostExpect(!inside(URL(fileURLWithPath: "/usr/share/vz-agentcli-never-made", isDirectory: true)), "a system folder is refused")

    // A link inside the temporary folder that leads elsewhere counts where
    // it leads. (The link points at another scratch folder standing in for
    // the home folder, so nothing outside the scratch folder is touched.)
    let fakeHome = root.appendingPathComponent("home", isDirectory: true)
    hostExpect(mkdir(fakeHome.path, 0o700) == 0, "a stand-in home folder")
    let link = root.appendingPathComponent("link-to-home")
    hostExpect(symlink(fakeHome.path, link.path) == 0, "a link to it")
    hostExpect(inside(link.appendingPathComponent("data"), home: realHome),
               "(with the real home, the stand-in is just a temporary folder)")
    hostExpect(!inside(link.appendingPathComponent("data"), home: fakeHome),
               "a link inside the temporary folder that leads into the home folder is refused")
    hostExpect(!inside(fakeHome.appendingPathComponent("tmp/data"), roots: [fakeHome.appendingPathComponent("tmp")], home: fakeHome),
               "a folder under the home folder is refused even when a temporary folder is set there")
}

/// `VisualizerControlHost` cannot be imported, so its guards are pinned in
/// its source; `scripts/test_agent_cli.sh` runs each one for real (part E,
/// part A's busy port, the key-list flush).
private func testControlHostGuardsItself() {
    let main = hostSource("Sources/VisualizerControlHost/main.swift")
    let safety = hostSource("Sources/VisualizerControlHost/HostSafety.swift")
    let state = hostSource("Sources/VisualizerControlHost/HostState.swift")
    let router = hostSource("Sources/VisualizerControlHost/HostRouter.swift")
    hostExpect(!main.isEmpty && !safety.isEmpty && !state.isEmpty && !router.isEmpty, "the host's sources are readable")

    // H4: what the flush comment promises — the access log AND the key list
    // reach disk within two seconds.
    hostExpect(main.contains("flushTimer.setEventHandler {\n    accessLog.flush()\n    keyStore.flush()\n}"),
               "the host's 2-second timer flushes the key list as well as the access log")
    // H6: the host ends with the harness that started it.
    hostExpect(main.contains("case \"--parent-pid\":") && main.contains("parsed.parentPID = number"),
               "the host takes --parent-pid")
    hostExpect(main.contains("DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit"),
               "and watches that process for its exit")
    hostExpect(main.contains("if kill(parent, 0) != 0 && errno == ESRCH { stopping.signal() }"),
               "including a parent that ended before the watch began")
    // H8: only a temporary folder.
    hostExpect(safety.contains("        guard VisualizerCLILocal.isInsideTemporaryFolder(dataDirectory, roots: roots,"),
               "the host refuses a data folder outside this user's temporary folder")
    hostExpect(main.contains("if let refusal = HostSafety.refusal(dataDirectory: dataDirectory) { fail(refusal) }")
               && main.range(of: "HostSafety.refusal(dataDirectory:")!.lowerBound
                    < main.range(of: "SecureDirectory(dataDirectory, create: true)")!.lowerBound,
               "and refuses before it creates anything")
    // H9: a listener that could not start is not recorded as on.
    hostExpect(state.components(separatedBy: "settings[id] = previous").count - 1 == 2,
               "a failed dashboard or Other Mac start puts the setting back, so asking again retries")
    hostExpect(router.contains("if let failure = host.startFailure"), "and the answer says it could not start")
    // T3: `keys revoke` is safe to repeat in the host too.
    hostExpect(router.contains("host.keyStore.revokeIfNeeded(name:"), "the host's revoke is retry-safe")
    // R5 (wave 4): a request that changes nothing clears an earlier "could
    // not start", so `network.dashboard off` while off never repeats it.
    let setter = state.range(of: "func set(_ id: String, _ value: SettingValue) -> Bool {").map { String(state[$0.upperBound...]) } ?? ""
    let cleared = setter.range(of: "startFailure = nil")
    let unchanged = setter.range(of: "guard settings[id] != value else { return false }")
    hostExpect(cleared != nil && unchanged != nil && cleared!.lowerBound < unchanged!.lowerBound,
               "the host clears the last start failure before it returns for a value that did not change")
    // R12 (wave 4), W5-2 (wave 5): the host's hint to create a key is the
    // one private-file form.
    hostExpect(state.contains("until one exists. \" + AccessKeyHints.create(scope: scope.rawValue)")
               && !state.contains("until one exists: visualizer keys create"),
               "the host's require-key warning suggests keys create in the private-file form")
}

/// The runtime harness: executable, cleans up on every exit, refuses the live
/// ports, uses test ports and private data folders only, keeps every secret
/// off every command line, and fails (never merely warns) on the incident flow.
private func testRuntimeHarnessShape() {
    let path = hostRepositoryRoot.appendingPathComponent("scripts/test_agent_cli.sh")
    let script = hostSource("scripts/test_agent_cli.sh")
    hostExpect(!script.isEmpty, "the runtime harness exists")
    hostExpect(FileManager.default.isExecutableFile(atPath: path.path), "and is executable")
    let lines = script.components(separatedBy: "\n")

    // Cleanup on every exit; an interrupt exits through it.
    hostExpect(lines.contains("trap cleanup EXIT") && lines.contains("trap 'exit 130' INT TERM"),
               "the EXIT trap cleans up; INT and TERM only exit")
    hostExpect(!script.contains("trap cleanup EXIT INT TERM"), "the cleanup never runs from the interrupt trap")
    hostExpect(script.contains("kill -TERM \"$pid\""), "the cleanup stops every host by PID")
    hostExpect(script.contains("rm -rf \"$WORK\""), "and removes the work folder")

    // The work folder: mktemp, under the temp folder, a name the suite's
    // sweep never matches.
    hostExpect(script.contains("WORK=$(mktemp -d \"$TEMP_ROOT/vz-agentcli-runtime.XXXXXX\")"),
               "the work folder is made by mktemp -d in the temporary folder")
    hostExpect(!RegressionTempSweep.isSuiteEntry("vz-agentcli-runtime.Ab12Cd")
               && !RegressionTempSweep.isSuiteEntry("vz-agentcli-runtime.\(UUID().uuidString)"),
               "and the regression suite's temp sweep never matches it")
    hostExpect(!script.contains("visualizer-agentcli-runtime"), "the old, sweepable name is gone")

    // Hosts: an explicit data folder and this script as their parent.
    let hostLaunches = lines.filter { $0.contains("\"$HOST_BIN\" --") }
    hostExpect(hostLaunches.count >= 2, "the harness starts hosts (got \(hostLaunches.count) launch lines)")
    for launch in hostLaunches {
        hostExpect(launch.contains("--data-dir ") && launch.contains("--parent-pid "),
                   "every host gets --data-dir and --parent-pid: \(launch)")
    }
    hostExpect(script.contains("parent=\"${5:-$$}\""), "start_host's default parent is this script")

    // Ports: test ports only; the live ports are named only to be refused.
    let live = ["7777", "8077", "8078", "8079", "8788"]
    hostExpect(script.contains("LIVE_PORTS=\"7777 8077 8078 8079 8788\"") && script.contains("refusing test port"),
               "the harness refuses the installed apps' ports")
    let portAssignment = try! NSRegularExpression(pattern: #"^([A-Z]+_(DASH|PEER))=([0-9]+)$"#, options: [.anchorsMatchLines])
    let assigned = portAssignment.matches(in: script, range: NSRange(script.startIndex..., in: script)).compactMap {
        Range($0.range(at: 3), in: script).map { Int(script[$0]) ?? 0 }
    }
    hostExpect(assigned.count >= 7, "the test ports are named (got \(assigned))")
    for port in assigned {
        hostExpect((28_000...28_999).contains(port) || (38_000...38_999).contains(port), "\(port) is a test port")
    }
    let liveTarget = try! NSRegularExpression(
        pattern: #"(:|port[ =]|-port +|_DASH=|_PEER=)(7777|8077|8078|8079|8788)\b"#)
    let targets = liveTarget.matches(in: script, range: NSRange(script.startIndex..., in: script)).compactMap {
        Range($0.range, in: script).map { String(script[$0]) }
    }
    hostExpect(targets.isEmpty, "no live port is ever a target: \(targets)")
    for port in live {
        let mentions = script.components(separatedBy: port).count - 1
        let asTestPortPart = script.components(separatedBy: "2" + port).count - 1 + script.components(separatedBy: "3" + port).count - 1
        hostExpect(mentions - asTestPortPart <= 1, "\(port) appears only in the refusal list (\(mentions - asTestPortPart) times)")
    }

    // Secrets never reach a command line.
    hostExpect(!script.contains("--data-urlencode \"token=") && script.contains("--data-urlencode \"token@$FORM_FILE\""),
               "the sign-in form reads the key from a file")
    hostExpect(!script.contains("-H \"Authorization:") && !script.contains("-H \"Cookie:")
               && script.contains("-H \"@$PHONE_AUTH_FILE\"") && script.contains("-H \"@$PHONE_COOKIE_FILE\""),
               "keys and session cookies go to curl as header files")
    hostExpect(!script.contains("grep -qF -- \"$secret\"") && script.contains("grep -qF -f \"$PATTERNS\""),
               "the leak check reads the secrets as a pattern file")
    hostExpect(script.contains("umask 077"), "and every file the harness writes is private")
    hostExpect(script.contains("$WORK/p/access-log/events.json") && script.contains("$WORK/p/access-keys.json"),
               "the leak check covers the probe instance's access log and key list too")

    // The expiry check has room; the incident flow fails, never warns.
    hostExpect(script.contains("date -u -v+10S") && script.contains("sleep 11"),
               "the short-lived key lives at least 10 seconds and the check waits past it")
    hostExpect(!lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("warn \"") }),
               "no check is downgraded to a warning")
    hostExpect(script.contains("a new key right after the last revoke did NOT reopen"),
               "the reopen-after-revoke check fails when the address stays closed")

    // Part D's control line goes to the Other Mac port only when part C
    // started that listener.
    guard let peerLine = lines.firstIndex(where: { $0.contains("raw_tcp 127.0.0.1 \"$A_PEER\"") }) else {
        hostExpect(false, "part D still sends the control line to the Other Mac port")
        return
    }
    let opening = lines[..<peerLine].lastIndex(where: { $0.hasPrefix("if [ -n \"$REMOTE_IP\" ]; then") })
    hostExpect(opening != nil && !lines[(opening! + 1)..<peerLine].contains("fi"),
               "the Other Mac port check runs only when the listener was started (REMOTE_IP set)")
    hostExpect(script.contains("swift build --product VisualizerControlHost"), "the harness builds what it runs")
}
