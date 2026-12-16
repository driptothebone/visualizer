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
        let process = Self.python([script.path, home.path, instanceID])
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

    /// How the fixture answered one identify request.
    public struct Reply: Decodable, Equatable {
        /// A queued commit was made before this reply was sent.
        public let committed: Bool
        /// The scanner read the whole reply. False when it gave up first,
        /// as it does when a loaded machine answers after its deadline.
        public let delivered: Bool
    }

    /// Every request the fixture has finished, oldest first.
    public var replies: [Reply] {
        guard let data = try? Data(contentsOf: home.appendingPathComponent("identify-fixture-replies.json")) else { return [] }
        return (try? JSONDecoder().decode([Reply].self, from: data)) ?? []
    }

    /// Waits for the fixture to finish its `number`th request (from 1). A
    /// scan returns as soon as it stops waiting, which can be before the
    /// fixture has answered.
    public func reply(_ number: Int, timeout: TimeInterval = 10) throws -> Reply {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            let replies = replies
            if replies.count >= number { return replies[number - 1] }
            Thread.sleep(forTimeInterval: 0.01)
        } while process.isRunning && Date() < end
        throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "identify fixture did not answer request \(number)"])
    }

    /// Commit `sql` at once from another process, as Hermes does. Once the
    /// fixture has committed, a writer the test process holds can be writing
    /// to a WAL that is gone: a scan in the test process reads the database
    /// header through a plain file handle, closing it drops every POSIX lock
    /// the process holds on that file, so the fixture's connection closed as
    /// if it were the last one and removed the WAL.
    public func commitNow(database: URL, sql: String) throws {
        let script = "import sqlite3, sys\ndb = sqlite3.connect(sys.argv[1])\ndb.execute(sys.argv[2])\ndb.commit()\ndb.close()\n"
        let process = Self.python(["-c", script, database.path, sql])
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "fixture commit failed"])
        }
    }

    private static func python(_ arguments: [String]) -> Process {
        let process = Process()
        #if os(macOS)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["python3", "-I"] + arguments
        #else
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I"] + arguments
        #endif
        return process
    }

    /// Hold the next `count` replies back by `seconds`, before any queued
    /// commit, as a loaded machine can.
    public func delayNextReplies(_ count: Int, by seconds: TimeInterval) throws {
        try JSONSerialization.data(withJSONObject: ["count": count, "seconds": seconds])
            .write(to: home.appendingPathComponent("identify-fixture-delay.json"), options: .atomic)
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
