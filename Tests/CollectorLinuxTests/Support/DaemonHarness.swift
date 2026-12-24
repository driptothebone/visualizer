import ClaudeVisualizerCore
import Foundation
import Glibc
@testable import VisualizerCollectorKit
import XCTest

/// One tool's reader, fixed in memory.
struct FakeCollector: SessionCollector {
    struct Failure: Error {}
    let provider: String
    var sessions: [CollectorSession] = []
    var fails = false
    var rateLimits: CollectorRateLimits?

    func collect(processes: ProcessTable, now: Date) throws -> CollectorReading {
        if fails { throw Failure() }
        return CollectorReading(sessions: sessions, rateLimits: rateLimits)
    }
}

/// A collector daemon in its own temporary data folder, on a kernel-chosen
/// port, with an injected interface list (literals that are not this
/// machine's, so a network bind is attempted and refused: the attempt shows
/// the network opened, and nothing listens beyond loopback). It never uses
/// the real data folder, port 8078 or this machine's real addresses.
final class DaemonHarness {
    static let lanLiteral = "10.254.253.252"
    static let tailscaleLiteral = "100.100.254.253"

    static let session = CollectorSession(
        id: "linux-codex-fixture", provider: "codex", displayName: "notes-app", role: "session", status: "working",
        operationalState: "working", model: "gpt-fixture-model", backendProvider: "fixture-backend")

    let folder: URL
    let interfaces: Set<String>
    let collectors: [SessionCollector]
    let processes: ProcessTable
    let usageLedger: CollectorUsageLedger.Configuration?
    let collectInterval: TimeInterval
    let waitForInitialScan: Bool
    private(set) var daemon: CollectorDaemon!

    /// `usageLedger` (P7) runs the ledger in the daemon: a round right after
    /// start, then hourly (tests drive further rounds themselves).
    init(interfaces: Set<String> = [lanLiteral, tailscaleLiteral],
         collectors: [SessionCollector] = [FakeCollector(provider: "codex", sessions: [DaemonHarness.session])],
         processes: ProcessTable = FixedProcessTable([]), usageLedger: CollectorUsageLedger.Configuration? = nil,
         folder: URL? = nil, collectInterval: TimeInterval = 3_600, waitForInitialScan: Bool = true) throws {
        signal(SIGPIPE, SIG_IGN)
        self.folder = try folder ?? LinuxFixtures.temporaryFolder()
        self.interfaces = interfaces
        self.collectors = collectors
        self.processes = processes
        self.usageLedger = usageLedger
        self.collectInterval = collectInterval
        self.waitForInitialScan = waitForInitialScan
        try start()
    }

    var dataFolder: URL { folder.appendingPathComponent("data", isDirectory: true) }

    func start() throws {
        let interfaces = self.interfaces
        daemon = try CollectorDaemon(.init(dataDirectory: dataFolder, peerPort: 0, machineName: "linux-fixture",
                                           collectors: collectors, processes: processes,
                                           interfaceAddresses: { interfaces }, collectInterval: collectInterval,
                                           usageLedger: usageLedger, ledgerInterval: 3_600))
        try daemon.start()
        // Most tests exercise a completed snapshot. Only the test harness
        // waits for it. Startup tests ask for the sockets immediately.
        if waitForInitialScan {
            XCTAssertTrue(daemon.sessions.waitForIdle(timeout: .now() + 20))
        }
    }

    /// Waits until the daemon's ledger has finished its first round.
    func waitForLedgerRound(timeout: TimeInterval = 60) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if daemon.ledger?.status.finishedAt != nil { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    func restart() throws {
        daemon.stop()
        daemon = nil
        try start()
    }

    func close() {
        daemon?.stop()
        daemon = nil
        try? FileManager.default.removeItem(at: folder)
    }

    var port: UInt16 { daemon.boundPeerPort ?? 0 }

    /// Reads owner-queue state the way the router does.
    func onOwner<T>(_ body: (CollectorDaemon) -> T) -> T {
        daemon.owner.sync { body(daemon) }
    }

    // MARK: - The real command-line tool, in process

    struct CLIAnswer {
        let exit: VisualizerExit
        let object: [String: Any]
        var result: [String: Any] { object["result"] as? [String: Any] ?? [:] }
        var errorCode: String? { (object["error"] as? [String: Any])?["code"] as? String }
    }

    /// `visualizer <words> --json --socket <this daemon's socket>`.
    func cli(_ words: [String], file: StaticString = #filePath, line: UInt = #line) -> CLIAnswer {
        let context = VisualizerCLIContext(
            environment: ["PATH": "/usr/bin:/bin"], stdinIsTerminal: false, stdoutIsTerminal: false,
            readConfirmation: { nil }, readHiddenSecret: { _ in nil }, readStandardInput: { _ in Data() },
            writePrompt: { _ in },
            transport: { ControlClient(socketURL: $0, responseTimeout: min($1, 20)) }, local: .live)
        let outcome = VisualizerCLI.run(words + ["--json", "--socket", daemon.socketURL.path], context: context)
        let object = (try? JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8))) as? [String: Any]
        XCTAssertNotNil(object, "visualizer \(words.joined(separator: " ")) answers JSON: \(outcome.stdout.prefix(300)) \(outcome.stderr.prefix(300))",
                        file: file, line: line)
        return CLIAnswer(exit: outcome.exit, object: object ?? [:])
    }

    /// The Other Mac listener's two networks, by name, from `network status`.
    func networks(file: StaticString = #filePath, line: UInt = #line) -> [String: [String: Any]] {
        let answer = cli(["network", "status"], file: file, line: line)
        XCTAssertEqual(answer.exit, .ok, file: file, line: line)
        let listeners = answer.result["listeners"] as? [[String: Any]] ?? []
        XCTAssertEqual(listeners.map { $0["name"] as? String }, ["otherMac"], "only the Other Mac listener runs", file: file, line: line)
        var byName: [String: [String: Any]] = [:]
        for network in listeners.first?["networks"] as? [[String: Any]] ?? [] {
            if let name = network["network"] as? String { byName[name] = network }
        }
        return byName
    }

    func setting(_ id: String) -> Bool? {
        cli(["settings", "get", id]).result["setting"].flatMap { ($0 as? [String: Any])?["value"] as? Bool }
    }

    func createPeerKey(_ name: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        let answer = cli(["keys", "create", name, "--scope", "peer", "--yes"], file: file, line: line)
        XCTAssertEqual(answer.exit, .ok, "keys create answers ok", file: file, line: line)
        let secret = answer.result["secret"] as? String ?? ""
        XCTAssertNotNil(AccessKeySecret.canonical(secret), "keys create shows the new secret once", file: file, line: line)
        return secret
    }

    // MARK: - HTTP over loopback

    struct HTTPReply {
        let status: Int
        let body: Data
        /// Response headers, names lowercased.
        var headers: [String: String] = [:]
    }

    func get(_ path: String = "/api/state", host: String = "127.0.0.1", key: String? = nil,
             ifNoneMatch: String? = nil) -> HTTPReply? {
        var request = "GET \(path) HTTP/1.1\r\nHost: \(DashboardLocalHTTP.authority(host, port: port))\r\n"
        if let key { request += "X-Visualizer-Peer-Token: \(key)\r\n" }
        if let ifNoneMatch { request += "If-None-Match: \(ifNoneMatch)\r\n" }
        return Self.http(request + "Connection: close\r\n\r\n", host: host, port: port)
    }

    static func http(_ request: String, host: String, port: UInt16) -> HTTPReply? {
        let family = host.contains(":") ? AF_INET6 : AF_INET
        let fd = socket(family, Int32(SOCK_STREAM.rawValue), 0)
        guard fd >= 0 else { return nil }
        defer { Glibc.close(fd) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = Glibc.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let connected: Int32
        if family == AF_INET {
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            inet_pton(AF_INET, host, &address.sin_addr)
            connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        } else {
            var address = sockaddr_in6()
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            inet_pton(AF_INET6, host, &address.sin6_addr)
            connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        }
        guard connected == 0 else { return nil }
        let bytes = Array(request.utf8)
        guard send(fd, bytes, bytes.count, Int32(MSG_NOSIGNAL)) == bytes.count else { return nil }
        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = recv(fd, &chunk, chunk.count, 0)
            guard count > 0 else { break }
            response.append(contentsOf: chunk[0..<count])
        }
        guard let end = response.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: response[..<end.lowerBound], encoding: .utf8),
              let status = head.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) else { return nil }
        var headers: [String: String] = [:]
        for line in head.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return HTTPReply(status: status, body: Data(response[end.upperBound...]), headers: headers)
    }

    // MARK: - Files

    static func mode(_ url: URL) -> Int? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return Int(info.st_mode & 0o7777)
    }
}
