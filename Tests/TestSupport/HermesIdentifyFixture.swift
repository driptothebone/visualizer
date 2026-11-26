import Foundation

/// Stock wire shape, real peer credentials and process fingerprint; no Hermes
/// import, provider network access, or live data. Call `stop` in a defer.
public struct HermesIdentifyFixture {
    public let pid: Int32
    public let startTime: Int
    private let home: URL
    private let process: Process

    public init(home: URL, instanceID: String, epoch: Int, served: [URL]) throws {
        self.home = home
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Self.publish(home: home, epoch: epoch, served: served)
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/hermes-identify-peer.py")
        let process = Process()
        #if os(macOS)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["python3", "-I", script.path, home.path, instanceID]
        #else
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", script.path, home.path, instanceID]
        #endif
        // TMPDIR for test DBs can exceed the Unix socket path limit. The job's
        // top-level scratch directory is short enough for the hashed path.
        var environment = ProcessInfo.processInfo.environment
        if let tmp = environment["TMPDIR"], let scratch = tmp.range(of: "/cache/scratch/") {
            environment["TMPDIR"] = String(tmp[..<scratch.upperBound].dropLast())
        } else if let scratch = environment["HERMES_TEST_SOCKET_TMPDIR"] {
            environment["TMPDIR"] = scratch
        }
        process.environment = environment
        try process.run()
        self.process = process
        struct Ready: Decodable { let pid: Int32; let start_time: Int }
        let readyFile = home.appendingPathComponent("identify-fixture-ready.json")
        let end = Date().addingTimeInterval(5)
        while process.isRunning && Date() < end {
            if let data = try? Data(contentsOf: readyFile), let ready = try? JSONDecoder().decode(Ready.self, from: data) {
                pid = ready.pid
                startTime = ready.start_time
                return
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        Self.stop(process: process, home: home)
        throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "identify fixture did not listen"])
    }

    public func publish(epoch: Int, served: [URL]) throws {
        try Self.publish(home: home, epoch: epoch, served: served)
    }

    private static func publish(home: URL, epoch: Int, served: [URL]) throws {
        let reply: [String: Any] = ["epoch": epoch, "homes": served.map(\.path)]
        try JSONSerialization.data(withJSONObject: reply)
            .write(to: home.appendingPathComponent("identify-fixture-response.json"), options: .atomic)
    }

    /// Force a single fixture DB commit between the scanner's admission read
    /// and the identify reply, without relying on thread timing.
    public func commitBeforeNextReply(database: URL, sql: String) throws {
        try JSONSerialization.data(withJSONObject: ["db": database.path, "sql": sql])
            .write(to: home.appendingPathComponent("identify-fixture-commit.json"), options: .atomic)
    }

    public var hasPendingCommit: Bool {
        FileManager.default.fileExists(atPath: home.appendingPathComponent("identify-fixture-commit.json").path)
    }

    public func stop() { Self.stop(process: process, home: home) }

    private static func stop(process: Process, home: URL) {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        if let path = try? String(contentsOf: home.appendingPathComponent("gateway.sock.path"), encoding: .utf8) {
            let url = URL(fileURLWithPath: path)
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }
}
