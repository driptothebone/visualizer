import Foundation
import XCTest
#if canImport(Glibc)
import Glibc
#endif

/// The tool that owns a database, as a SEPARATE PROCESS: SQLite and POSIX
/// locks only constrain another process, so a test that wants the real
/// owner-close behaviour (not an in-process stand-in) needs one. It is a
/// stdlib `python3` script written into the test's own folder; the test is
/// skipped where `python3` is not installed. It writes only to the database it
/// is given, which is a fixture in the test's own temporary folder.
final class ExternalSQLiteOwner {
    private static let script = """
    import sqlite3, sys
    connection = sqlite3.connect(sys.argv[1], isolation_level=None)
    connection.execute("PRAGMA wal_autocheckpoint=0")
    for statement in sys.argv[2:]:
        connection.execute(statement)
    print("ready", flush=True)
    for line in sys.stdin:
        if line.strip() == "close":
            connection.close()
            print("closed", flush=True)
            break
    """

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var finished = false

    /// Starts the owner on `database` (opening it read-write and running
    /// `statements` without closing it). Waits until it reports ready.
    init(database: URL, statements: [String], scriptFolder: URL) throws {
        let python = ["/usr/bin/python3", "/usr/local/bin/python3"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
        guard let python else { throw XCTSkip("python3 is not installed, so there is no separate-process owner") }
        let scriptURL = scriptFolder.appendingPathComponent("owner.py")
        try Data(Self.script.utf8).write(to: scriptURL)
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-I", scriptURL.path, database.path] + statements
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        guard readLine() == "ready" else {
            terminate()
            throw XCTSkip("the python3 here could not start the separate-process owner")
        }
    }

    /// Asks the owner to close its connection (what the tool does when it
    /// exits) and waits until it has.
    @discardableResult
    func close() -> Bool {
        guard !finished else { return true }
        try? input.fileHandleForWriting.write(contentsOf: Data("close\n".utf8))
        let reply = readLine()
        finish()
        return reply == "closed"
    }

    func terminate() {
        finish()
    }

    deinit { finish() }

    private func finish() {
        guard !finished else { return }
        finished = true
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }

    /// One line from the owner, or nil after ten seconds.
    private func readLine() -> String? {
        let descriptor = output.fileHandleForReading.fileDescriptor
        var bytes: [UInt8] = []
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&entry, 1, 200) >= 0 else { return nil }
            guard entry.revents & Int16(POLLIN | POLLHUP) != 0 else { continue }
            var byte: UInt8 = 0
            guard read(descriptor, &byte, 1) == 1 else { return nil }
            if byte == 10 { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(byte)
        }
        return nil
    }
}
