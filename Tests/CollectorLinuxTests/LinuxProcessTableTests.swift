import Foundation
import Glibc
@testable import VisualizerCollectorKit
import XCTest

/// The `/proc` process table: a fake tree with exact values, then the real
/// `/proc` with a child process this test starts.
final class LinuxProcessTableTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = try LinuxFixtures.temporaryFolder()
    }

    override func tearDownWithError() throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private func write(_ text: String, _ path: String, in root: URL) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func link(_ path: String, to target: String, in root: URL) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
    }

    /// `stat` with the given name, parent and start time (other fields 0).
    private func statLine(pid: Int32, name: String, parent: Int32, startTicks: UInt64) -> String {
        let middle = Array(repeating: "0", count: 17).joined(separator: " ")  // fields 5-21
        return "\(pid) (\(name)) S \(parent) \(middle) \(startTicks) 0 0\n"
    }

    func testFakeProcTree() throws {
        let root = folder.appendingPathComponent("proc", isDirectory: true)
        try write("cpu  1 2 3\nbtime 1800000000\nprocesses 9\n", "stat", in: root)
        try write(statLine(pid: 100, name: "claude", parent: 1, startTicks: 250), "100/stat", in: root)
        try link("100/exe", to: "/usr/local/bin/claude", in: root)
        try link("100/cwd", to: "/srv/fixture/project", in: root)
        try link("100/fd/0", to: "/dev/null", in: root)
        try link("100/fd/3", to: "/srv/fixture/tool-data/p/session.jsonl", in: root)
        try link("100/fd/4", to: "socket:[12345]", in: root)
        try link("100/fd/5", to: "pipe:[777]", in: root)
        try link("100/fd/6", to: "/srv/fixture/old.log (deleted)", in: root)
        // A name with spaces and parentheses; no exe/cwd/fd readable.
        try write(statLine(pid: 200, name: "odd (name) x", parent: 100, startTicks: 1_000), "200/stat", in: root)
        // Gone mid-read (no stat), a non-numeric entry and a self link.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("300"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sys"), withIntermediateDirectories: true)
        try link("self", to: "100", in: root)
        try write("garbage without a closing paren", "400/stat", in: root)

        let table = LinuxProcessTable(root: root, ticksPerSecond: 100)
        XCTAssertEqual(table.processes().map(\.pid), [100, 200], "only readable numeric entries are processes")
        let claude = try XCTUnwrap(table.process(pid: 100))
        XCTAssertEqual(claude, CollectorProcess(pid: 100, parentPID: 1, startedAt: Date(timeIntervalSince1970: 1_800_000_002.5),
                                                executablePath: "/usr/local/bin/claude", workingDirectory: "/srv/fixture/project"))
        XCTAssertEqual(table.openFilePaths(pid: 100), ["/dev/null", "/srv/fixture/tool-data/p/session.jsonl"],
                       "files only: no sockets, pipes or deleted files")
        let odd = try XCTUnwrap(table.process(pid: 200))
        XCTAssertEqual(odd.parentPID, 100, "the split starts after the last parenthesis")
        XCTAssertEqual(odd.startedAt, Date(timeIntervalSince1970: 1_800_000_010))
        XCTAssertNil(odd.executablePath, "unreadable stays unknown")
        XCTAssertNil(odd.workingDirectory)
        XCTAssertNil(table.openFilePaths(pid: 200), "an unreadable descriptor folder is unknown, not empty")
        XCTAssertNil(table.process(pid: 300))
        XCTAssertNil(table.process(pid: 400))
        XCTAssertNil(table.process(pid: 0))

        // Without btime the start time is unknown, never guessed.
        try write("cpu 1 2 3\n", "stat", in: root)
        XCTAssertNil(table.process(pid: 100)?.startedAt)
        XCTAssertEqual(table.process(pid: 100)?.executablePath, "/usr/local/bin/claude")
    }

    func testRealProcWithAChildProcess() throws {
        let workingDirectory = folder.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: false)
        let input = workingDirectory.appendingPathComponent("input.txt")
        try Data("fixture\n".utf8).write(to: input)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        child.currentDirectoryURL = workingDirectory
        child.standardInput = try FileHandle(forReadingFrom: input)
        let before = Date()
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
        }
        let pid = child.processIdentifier
        let table = LinuxProcessTable()

        let row = try XCTUnwrap(table.process(pid: pid))
        XCTAssertEqual(row.parentPID, getpid())
        XCTAssertEqual(row.workingDirectory, workingDirectory.resolvingSymlinksInPath().path)
        XCTAssertEqual(row.executablePath, URL(fileURLWithPath: "/bin/sleep").resolvingSymlinksInPath().path)
        let started = try XCTUnwrap(row.startedAt)
        // btime has whole-second precision; clock ticks are 10 ms.
        XCTAssertEqual(started.timeIntervalSince1970, before.timeIntervalSince1970, accuracy: 3)
        XCTAssertTrue(table.openFilePaths(pid: pid)?.contains(input.resolvingSymlinksInPath().path) == true,
                      "the child's open file is listed: \(table.openFilePaths(pid: pid) ?? [])")
        XCTAssertTrue(table.processes().contains { $0.pid == pid })
        XCTAssertEqual(table.process(pid: getpid())?.pid, getpid())

        child.terminate()
        child.waitUntilExit()
        XCTAssertNil(table.process(pid: pid), "an ended (reaped) process is gone")
        XCTAssertNil(table.openFilePaths(pid: pid))
    }
}
