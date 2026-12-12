@testable import ClaudeVisualizerCore
import Foundation
import XCTest

/// Issue 54: a keyed listener's `stop()` returns only once its listening
/// sockets are closed. It used to wait with an empty `acceptQueue.sync {}`,
/// but the cancel handler that closes a descriptor runs some time after
/// `cancel()`, and could run after that block. Switching a listener off and
/// on again then found its own old socket still listening on the port and
/// reported "Port … is in use by another program" (a flaky CI failure on the
/// Mac; here, on Linux, the old code left the port held in most rounds).
///
/// As in the Mac's `AgentCLIHostTests`, also check immediate restarts after
/// serving a request (#55). Every listener uses loopback only and starts
/// on a kernel-chosen port.
final class ListenerStopClosesTests: XCTestCase {
    private static let rounds = 300
    private var folder: URL!

    override func setUpWithError() throws {
        folder = try LinuxFixtures.temporaryFolder()
    }

    override func tearDownWithError() throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// Binds `address:port` WITHOUT SO_REUSEADDR and closes again: 0 when
    /// nothing holds the port there any more, else the errno.
    private static func plainBindError(_ address: String, _ port: UInt16) -> Int32 {
        let v6 = address.contains(":")
        let fd = socket(v6 ? AF_INET6 : AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        guard fd >= 0 else { return errno }
        defer { close(fd) }
        let bound: Int32
        if v6 {
            var one: Int32 = 1
            _ = Glibc.setsockopt(fd, Int32(Glibc.IPPROTO_IPV6), Glibc.IPV6_V6ONLY, &one,
                                 socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in6()
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = port.bigEndian
            addr.sin6_addr = in6addr_loopback
            bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        } else {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        return bound == 0 ? 0 : errno
    }

    private func dashboard(port: UInt16, owner: DispatchQueue, store: AccessKeyStore,
                           log: ServerAccessLog) -> DashboardLocalHTTPServer {
        DashboardLocalHTTPServer(port: port, keyStore: store,
                                 statePath: folder.appendingPathComponent("state.json"),
                                 usagePath: folder.appendingPathComponent("usage-summary.json"),
                                 historyPath: folder.appendingPathComponent("usage-history.json"),
                                 accessLog: log, interfaceAddresses: { [] }, ownerQueue: owner)
    }

    /// A second listener must fail even if both sockets allow address reuse.
    /// Read through EOF so the server closes first and enters TIME_WAIT.
    private func checkExclusiveService(port: UInt16) {
        for host in ["127.0.0.1", "::1"] {
            if let (fd, _) = ListenerSocket.open(host, port: port, backlog: 1) {
                close(fd)
                XCTFail("A second listener took over \(host) on port \(port)")
            } else {
                XCTAssertEqual(errno, EADDRINUSE)
            }
            let authority = DashboardLocalHTTP.authority(host, port: port)
            let request = "GET /api/state HTTP/1.1\r\nHost: \(authority)\r\nConnection: close\r\n\r\n"
            XCTAssertEqual(DaemonHarness.http(request, host: host, port: port)?.status, 200, authority)
        }
    }

    func testListenersImmediatelyRebindAfterServingRequests() throws {
        let state = folder.appendingPathComponent("state.json")
        try FileManager.default.copyItem(at: LinuxFixtures.collectorState, to: state)
        let store = AccessKeyStore(directory: folder.appendingPathComponent("keys", isDirectory: true))
        let log = ServerAccessLog(url: folder.appendingPathComponent("access-log/events.json"))
        defer { log.clear() }
        let owner = DispatchQueue(label: "visualizer.linux.listener-rebind")

        func serveDashboard(port: UInt16) throws -> UInt16 {
            let server = dashboard(port: port, owner: owner, store: store, log: log)
            defer { owner.sync { server.stop() } }
            XCTAssertEqual(owner.sync { server.start() }, .ready)
            let bound = try XCTUnwrap(server.boundPort)
            checkExclusiveService(port: bound)
            return bound
        }

        func servePeer(port: UInt16) throws -> UInt16 {
            let server = PeerStateHTTPServer(port: port, statePath: state, keyStore: store, accessLog: log,
                                             interfaceAddresses: { [] }, ownerQueue: owner)
            defer { owner.sync { server.stop() } }
            owner.sync {
                server.start(network: .init(), onReady: {}, onFailure: { XCTFail($0.localizedDescription) })
            }
            let bound = try XCTUnwrap(server.boundPort)
            checkExclusiveService(port: bound)
            return bound
        }

        for serve in [serveDashboard, servePeer] {
            let port = try serve(0)
            for host in ["127.0.0.1", "::1"] {
                XCTAssertEqual(Self.plainBindError(host, port), EADDRINUSE, "A plain bind still sees TIME_WAIT")
            }
            XCTAssertEqual(try serve(port), port)
        }
    }

    /// Start, stop, and at once bind the port without SO_REUSEADDR: nothing
    /// may hold it any more, on 127.0.0.1 or on ::1, in any round.
    func testDashboardStopReturnsWithItsPortClosed() {
        let store = AccessKeyStore(directory: folder.appendingPathComponent("keys", isDirectory: true))
        let log = ServerAccessLog(url: folder.appendingPathComponent("access-log/events.json"))
        defer { log.clear() }
        let owner = DispatchQueue(label: "visualizer.linux.dashboard-stop")
        var held: [String] = []
        for _ in 0..<Self.rounds {
            let server = dashboard(port: 0, owner: owner, store: store, log: log)
            owner.sync {
                XCTAssertEqual(server.start(), .ready)
                let port = server.boundPort ?? 0
                XCTAssertNotEqual(port, 0)
                server.stop()
                for address in ["127.0.0.1", "::1"] {
                    let code = Self.plainBindError(address, port)
                    if code != 0 { held.append("\(address):\(port) errno \(code)") }
                }
            }
        }
        XCTAssertTrue(held.isEmpty, "stop() returned while the dashboard still held its port "
                      + "(\(held.count) of \(Self.rounds * 2) binds, first: \(held.prefix(3)))")
    }

    func testOtherMacListenerStopReturnsWithItsPortClosed() {
        let store = AccessKeyStore(directory: folder.appendingPathComponent("keys", isDirectory: true))
        let log = ServerAccessLog(url: folder.appendingPathComponent("access-log/events.json"))
        defer { log.clear() }
        let owner = DispatchQueue(label: "visualizer.linux.peer-stop")
        var held: [String] = []
        for _ in 0..<Self.rounds {
            let server = PeerStateHTTPServer(port: 0, statePath: folder.appendingPathComponent("state.json"),
                                             keyStore: store, accessLog: log, interfaceAddresses: { [] },
                                             ownerQueue: owner)
            owner.sync {
                var ready = false
                server.start(network: PeerNetworkSettings(), onReady: { ready = true }, onFailure: { _ in })
                XCTAssertTrue(ready)
                let port = server.boundPort ?? 0
                XCTAssertNotEqual(port, 0)
                server.stop()
                for address in ["127.0.0.1", "::1"] {
                    let code = Self.plainBindError(address, port)
                    if code != 0 { held.append("\(address):\(port) errno \(code)") }
                }
            }
        }
        XCTAssertTrue(held.isEmpty, "stop() returned while the Other Mac listener still held its port "
                      + "(\(held.count) of \(Self.rounds * 2) binds, first: \(held.prefix(3)))")
    }

    /// The network-address path (a revoke closes an address, a new key binds
    /// it again): stopping some descriptors returns once exactly those are
    /// closed; the others keep listening.
    func testStoppingSomeAddressesClosesExactlyThoseBeforeReturning() {
        let accept = DispatchQueue(label: "visualizer.linux.descriptors")
        for _ in 0..<Self.rounds {
            let table = ListenerDescriptors(queue: accept)
            guard let (v4, v6, port) = Self.loopbackPair() else {
                return XCTFail("127.0.0.1 and ::1 open on one kernel-chosen port")
            }
            table.add(v4, address: "127.0.0.1") {}
            table.add(v6, address: "::1") {}
            XCTAssertEqual(table.addresses, ["127.0.0.1", "::1"])

            table.stop(["::1"])
            XCTAssertEqual(table.addresses, ["127.0.0.1"])
            XCTAssertEqual(Self.plainBindError("::1", port), 0, "::1:\(port) is closed when stop returns")
            XCTAssertEqual(Self.plainBindError("127.0.0.1", port), EADDRINUSE, "127.0.0.1:\(port) still listens")

            table.stop(["::1"])
            table.stopAll()
            XCTAssertTrue(table.isEmpty)
            XCTAssertEqual(Self.plainBindError("127.0.0.1", port), 0, "127.0.0.1:\(port) is closed when stopAll returns")
        }
    }

    /// Listening sockets on 127.0.0.1 and ::1 sharing one kernel-chosen port.
    /// The kernel picks the IPv4 port; another program may hold it on ::1,
    /// so a few fresh tries, as the listeners themselves make.
    private static func loopbackPair() -> (Int32, Int32, UInt16)? {
        for _ in 0..<5 {
            guard let (v4, port) = ListenerSocket.open("127.0.0.1", port: 0, backlog: 1) else { return nil }
            if let (v6, _) = ListenerSocket.open("::1", port: port, backlog: 1) { return (v4, v6, port) }
            close(v4)
        }
        return nil
    }
}
