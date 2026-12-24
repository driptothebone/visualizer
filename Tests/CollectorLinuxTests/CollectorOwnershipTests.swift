import ClaudeVisualizerCore
import Foundation
import Glibc
@testable import VisualizerCollectorKit
import XCTest

/// A reader that can be held in the middle of a pass, so a test decides
/// exactly when another daemon starts, stops or publishes.
final class GatedCollector: SessionCollector, @unchecked Sendable {
    let provider = "codex"
    private let session: CollectorSession
    private let lock = NSLock()
    private var armed = false
    private var calls = 0
    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return calls
    }
    let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)

    init(sessionId: String) {
        session = CollectorSession(
            id: sessionId, provider: "codex", displayName: sessionId, role: "session", status: "working",
            operationalState: "working", model: "gpt-fixture-model", backendProvider: "fixture-backend")
    }

    /// The next pass stops inside `collect` until `release()`.
    func arm() {
        lock.lock(); armed = true; lock.unlock()
    }

    func release() {
        released.signal()
    }

    func collect(processes: ProcessTable, now: Date) throws -> CollectorReading {
        lock.lock()
        let hold = armed
        calls += 1
        armed = false
        lock.unlock()
        if hold {
            entered.signal()
            if released.wait(timeout: .now() + 20) == .timedOut {
                XCTFail("A session read was never released")
            }
        }
        return CollectorReading(sessions: [session])
    }
}

/// Who owns the data folder, and what a daemon that does not (or no longer
/// does) may touch: review pass 1, findings 1 and 2.
final class CollectorOwnershipTests: XCTestCase {
    private var folder: URL!
    private var daemons: [CollectorDaemon] = []

    override func setUpWithError() throws {
        signal(SIGPIPE, SIG_IGN)
        folder = try LinuxFixtures.temporaryFolder()
    }

    override func tearDownWithError() throws {
        for daemon in daemons { daemon.stop() }
        daemons = []
        if let folder {
            _ = chmod(folder.appendingPathComponent("data").path, 0o700)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private var dataFolder: URL { folder.appendingPathComponent("data", isDirectory: true) }
    private var stateURL: URL { dataFolder.appendingPathComponent(CollectorDataFolder.stateFileName) }

    private func make(_ collector: SessionCollector, interval: TimeInterval = 3_600) throws -> CollectorDaemon {
        let daemon = try CollectorDaemon(.init(
            dataDirectory: dataFolder, peerPort: 0, machineName: "linux-fixture", collectors: [collector],
            processes: FixedProcessTable([]), interfaceAddresses: { [] }, collectInterval: interval))
        daemons.append(daemon)
        return daemon
    }

    private func sessionIds(_ data: Data) throws -> [String] {
        let object = try LinuxFixtures.jsonObject(data)
        return (object["sessions"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }

    private func wait(_ semaphore: DispatchSemaphore, _ what: String, seconds: Double = 10) {
        XCTAssertEqual(semaphore.wait(timeout: .now() + seconds), .success, what)
    }

    // MARK: - Finding 1: startup ownership

    func testSecondStartWhileTheFirstIsStillCollectingMakesNoChange() throws {
        let gate = GatedCollector(sessionId: "linux-first")
        gate.arm()
        let first = try make(gate)
        let started = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var firstResult: Result<Void, Error> = .success(())
        DispatchQueue.global().async {
            firstResult = Result { try first.start() }
            started.signal()
        }
        wait(gate.entered, "the first copy is inside its initial pass")

        wait(started, "both sockets start before the first read finishes", seconds: 2)
        XCTAssertNoThrow(try firstResult.get())
        XCTAssertNotNil(first.boundPeerPort)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.socketURL.path))
        let pending = try Data(contentsOf: stateURL)
        let initial = try LinuxFixtures.jsonObject(pending)
        XCTAssertEqual(initial["readingProviders"] as? [String], ["codex"])
        XCTAssertNil(initial["counts"])
        XCTAssertTrue(try sessionIds(pending).isEmpty)

        // The second copy must leave the winner's partial document and
        // owner socket intact, even while the first reader is blocked.
        let second = try make(FakeCollector(provider: "codex", sessions: [
            CollectorSession(id: "linux-second", provider: "codex", displayName: "second", role: "session", status: "working",
                             operationalState: "working", model: "gpt-fixture-model", backendProvider: "fixture-backend")]))
        XCTAssertThrowsError(try second.start()) { error in
            XCTAssertEqual((error as? CollectorDaemon.StartError)?.message,
                           "another visualizer-collector is already running on this data folder")
        }
        XCTAssertEqual(try Data(contentsOf: stateURL), pending, "the losing copy published nothing")
        XCTAssertNil(second.boundPeerPort, "and bound no listener")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.socketURL.path))

        gate.release()
        XCTAssertTrue(first.sessions.waitForIdle(timeout: .now() + 5))
        XCTAssertEqual(try sessionIds(Data(contentsOf: stateURL)), ["linux-first"], "the winner's state is the one on disk")
        XCTAssertNotNil(first.boundPeerPort)
        XCTAssertNil(second.boundPeerPort)

        // The loser stopping must not give up the winner's folder.
        second.stop()
        XCTAssertThrowsError(try make(FakeCollector(provider: "codex")).start(), "the folder is still the winner's")
        XCTAssertEqual(try sessionIds(Data(contentsOf: stateURL)), ["linux-first"])
    }

    func testAFailedStartReleasesTheFolder() throws {
        // Port 8078-style clash: a listener already bound to the port.
        let blocker = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        XCTAssertGreaterThanOrEqual(blocker, 0)
        defer { Glibc.close(blocker) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(blocker, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(bound, 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(blocker, $0, &length) }
        }
        _ = listen(blocker, 1)
        let taken = UInt16(bigEndian: address.sin_port)

        let failing = try CollectorDaemon(.init(
            dataDirectory: dataFolder, peerPort: taken, machineName: nil, collectors: [FakeCollector(provider: "codex")],
            processes: FixedProcessTable([]), interfaceAddresses: { [] }, collectInterval: 3_600))
        daemons.append(failing)
        XCTAssertThrowsError(try failing.start())

        let next = try make(FakeCollector(provider: "codex", sessions: [DaemonHarness.session]))
        XCTAssertNoThrow(try next.start(), "a start that failed left the folder free")
    }

    // MARK: - Finding 2: nothing is published after stop

    func testAPassStillCollectingWhenStopReturnsPublishesNothingOverTheReplacement() throws {
        let gate = GatedCollector(sessionId: "linux-old")
        let old = try make(gate, interval: 1)
        try old.start()
        XCTAssertTrue(old.sessions.waitForIdle(timeout: .now() + 5))
        XCTAssertEqual(try sessionIds(Data(contentsOf: stateURL)), ["linux-old"])

        gate.arm()
        wait(gate.entered, "the periodic pass is inside the reader", seconds: 15)
        old.stop()   // returns although the pass is still collecting

        let replacement = try make(FakeCollector(provider: "codex", sessions: [
            CollectorSession(id: "linux-new", provider: "codex", displayName: "new", role: "session", status: "working",
                             operationalState: "working", model: "gpt-fixture-model", backendProvider: "fixture-backend")]))
        try replacement.start()
        XCTAssertTrue(replacement.sessions.waitForIdle(timeout: .now() + 5))
        XCTAssertEqual(try sessionIds(Data(contentsOf: stateURL)), ["linux-new"])
        let written = try Data(contentsOf: stateURL)

        gate.release()
        XCTAssertTrue(old.sessions.waitForIdle(timeout: .now() + 5))
        XCTAssertEqual(try Data(contentsOf: stateURL), written, "the old pass wrote nothing over the replacement's state")
        XCTAssertNil(old.writer.writeOnce(), "and nothing can be published after stop")
        XCTAssertEqual(try Data(contentsOf: stateURL), written)
    }

    func testAnOrdinaryStopThenStartPublishesTheNewStateAndReleasesTheFolder() throws {
        let first = try make(FakeCollector(provider: "codex", sessions: [DaemonHarness.session]))
        try first.start()
        XCTAssertTrue(first.sessions.waitForIdle(timeout: .now() + 5))
        XCTAssertEqual(try sessionIds(Data(contentsOf: stateURL)), ["linux-codex-fixture"])
        first.stop()

        let second = try make(GatedCollector(sessionId: "linux-second"))
        try second.start()
        XCTAssertTrue(second.sessions.waitForIdle(timeout: .now() + 5))
        XCTAssertEqual(try sessionIds(Data(contentsOf: stateURL)), ["linux-second"])
        XCTAssertNotNil(second.boundPeerPort)
        let reply = DaemonHarness.http("GET /api/state HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
                                       host: "127.0.0.1", port: second.boundPeerPort ?? 0)
        XCTAssertEqual(reply?.status, 200, "the replacement answers")
        XCTAssertNil(first.writer.writeOnce(), "the stopped copy publishes nothing")
        XCTAssertEqual(try sessionIds(Data(contentsOf: stateURL)), ["linux-second"])
        // Stopping twice is harmless and does not release someone else's folder.
        first.stop()
        XCTAssertThrowsError(try make(FakeCollector(provider: "codex")).start())
    }

    func testClosedWriterNeitherWritesNorRemoves() throws {
        let url = folder.appendingPathComponent("state.json")
        let writer = CollectorStateWriter(
            stateURL: url, machineName: nil, collectors: [FakeCollector(provider: "codex", sessions: [DaemonHarness.session])],
            processes: FixedProcessTable([]))
        XCTAssertNotNil(writer.writeOnce())
        let before = try Data(contentsOf: url)
        writer.close()
        writer.discardPrevious()
        XCTAssertNil(writer.writeOnce())
        XCTAssertEqual(try Data(contentsOf: url), before, "a closed writer leaves the file alone")

        let empty = CollectorStateWriter(stateURL: url, machineName: nil, collectors: [], processes: FixedProcessTable([]))
        empty.close()
        XCTAssertNil(empty.writeOnce())
        XCTAssertEqual(try Data(contentsOf: url), before, "even with no readers a closed writer removes nothing")
    }

    // MARK: - Finding 3: the latest write problem is what doctor says

    func testDoctorReportsAFailedWriteEvenWhenAnOlderOneSucceeded() throws {
        let harness = try DaemonHarness(folder: folder)
        defer { harness.close() }
        func readers() -> (status: String, summary: String) {
            let doctor = harness.cli(["doctor"])
            let check = (doctor.result["checks"] as? [[String: Any]] ?? []).first { $0["id"] as? String == "collector.readers" }
            return (check?["status"] as? String ?? "", check?["summary"] as? String ?? "")
        }
        XCTAssertEqual(readers().status, "ok")
        XCTAssertNotNil(harness.daemon.writer.status.writtenAt)

        // A folder that cannot take a new file: the next pass cannot publish.
        XCTAssertEqual(chmod(harness.dataFolder.path, 0o500), 0)
        XCTAssertNil(harness.daemon.writer.writeOnce())
        _ = chmod(harness.dataFolder.path, 0o700)
        var failed = readers()
        XCTAssertEqual(failed.status, "warning", "the failure is not hidden by the older good write")
        XCTAssertTrue(failed.summary.contains("state.json could not be written."), failed.summary)
        XCTAssertTrue(failed.summary.contains("last successful snapshot"), "the retained file is labeled: \(failed.summary)")
        XCTAssertNotNil(harness.daemon.writer.status.writtenAt, "the last good write is still remembered")

        // Still failing on the next pass: still reported.
        XCTAssertEqual(chmod(harness.dataFolder.path, 0o500), 0)
        XCTAssertNil(harness.daemon.writer.writeOnce())
        _ = chmod(harness.dataFolder.path, 0o700)
        failed = readers()
        XCTAssertEqual(failed.status, "warning")
        XCTAssertTrue(failed.summary.contains("state.json could not be written."))

        // Recovery: the next good pass clears it.
        XCTAssertNotNil(harness.daemon.writer.writeOnce())
        let recovered = readers()
        XCTAssertEqual(recovered.status, "ok")
        XCTAssertFalse(recovered.summary.contains("could not be written"), recovered.summary)
    }

    func testDoctorReportsAFirstFailedWriteWithoutASnapshot() throws {
        let harness = try DaemonHarness(folder: folder)
        defer { harness.close() }
        // A writer whose very first pass fails has no snapshot to retain.
        XCTAssertEqual(chmod(harness.dataFolder.path, 0o500), 0)
        let writer = CollectorStateWriter(
            stateURL: harness.dataFolder.appendingPathComponent("other-state.json"), machineName: nil,
            collectors: [FakeCollector(provider: "codex", sessions: [DaemonHarness.session])], processes: FixedProcessTable([]))
        XCTAssertNil(writer.writeOnce())
        _ = chmod(harness.dataFolder.path, 0o700)
        XCTAssertNil(writer.status.writtenAt)
        XCTAssertEqual(writer.status.problem, "state.json could not be written.")
    }
}
