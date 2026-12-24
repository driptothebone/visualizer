import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

/// Use both real transports. The fixture readers control only the timing
/// and the observations, not how the daemon reports or publishes them.
final class CollectorReadinessTests: XCTestCase {
    private final class AdvancingReader: SessionCollector, @unchecked Sendable {
        let provider = "claude"
        private let lock = NSLock()
        private var calls = 0

        func collect(processes: ProcessTable, now: Date) throws -> CollectorReading {
            lock.lock(); defer { lock.unlock() }
            calls += 1
            var row = DaemonHarness.session
            row.provider = provider
            row.tokens = CollectorTokens(total: calls)
            return CollectorReading(sessions: [row])
        }
    }

    private func snapshot(_ harness: DaemonHarness) throws -> PeerState {
        let reply = try XCTUnwrap(harness.get())
        XCTAssertEqual(reply.status, 200)
        return try PeerState.decode(reply.body)
    }

    private func checkPending(_ harness: DaemonHarness) throws {
        let status = harness.cli(["status"])
        XCTAssertEqual(status.exit, .partial)
        XCTAssertTrue(status.result["sessions"] is NSNull)
        let reason = try XCTUnwrap(status.result["sessionsUnavailableReason"] as? String)
        XCTAssertTrue(reason.contains("Reading") && reason.contains("codex"))
        let checks = try XCTUnwrap(harness.cli(["doctor"]).result["checks"] as? [[String: Any]])
        XCTAssertEqual(checks.first { $0["id"] as? String == "collector.readers" }?["summary"] as? String, reason)
        let limits = harness.cli(["limits"])
        XCTAssertEqual(limits.exit, .partial)
        XCTAssertEqual(LimitsResult(json: limits.result)?.limits.map(\.freshness), ["unavailable"])
        let data = try XCTUnwrap(harness.get()?.body)
        let peer = try PeerState.decode(data)
        XCTAssertNotNil(peer.generatedAt)
        XCTAssertEqual(peer.readingProviders, ["codex"])
        XCTAssertEqual(peer.unreadProviders, ["codex"])
        XCTAssertNil(try LinuxFixtures.jsonObject(data)["counts"])
        XCTAssertFalse(peer.sessions.contains { $0.provider == "codex" })
    }

    func testFirstScanIsReachableAndReplacesThePreviousRunBeforeServing() throws {
        let folder = try LinuxFixtures.temporaryFolder()
        let directory = folder.appendingPathComponent("data", isDirectory: true)
        try CollectorDataFolder.prepare(directory)
        let url = directory.appendingPathComponent(CollectorDataFolder.stateFileName)
        let old = CollectorState(machineName: "previous-run", generatedAt: Date(), sessions: [DaemonHarness.session])
        try SecureAtomicFileWriter.write(old.encoded(), to: url)
        let gate = GatedCollector(sessionId: "new-run")
        gate.arm()
        let harness = try DaemonHarness(collectors: [gate], folder: folder, waitForInitialScan: false)
        defer { gate.release(); harness.close() }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        try checkPending(harness)
        XCTAssertTrue(try snapshot(harness).sessions.isEmpty)
        XCTAssertEqual(try snapshot(harness).machineName, "linux-fixture")
        XCTAssertEqual(DaemonHarness.mode(url), 0o600)

        gate.release()
        XCTAssertTrue(harness.daemon.sessions.waitForIdle(timeout: .now() + 3))
        let complete = try snapshot(harness)
        XCTAssertEqual(complete.sessions.map(\.provider), ["codex"])
        XCTAssertTrue(complete.unreadProviders.isEmpty && complete.readingProviders.isEmpty)
        XCTAssertEqual((harness.cli(["status"]).result["sessions"] as? [String: Any])?["total"] as? Int, 1)
    }

    func testDelayedRefreshDoesNotStopOtherReadersOrQueueMissedPasses() throws {
        let gate = GatedCollector(sessionId: "slow")
        let harness = try DaemonHarness(collectors: [gate, AdvancingReader()], collectInterval: 1)
        defer { gate.release(); harness.close() }
        XCTAssertEqual(try snapshot(harness).sessions.map(\.provider), ["codex", "claude"])
        gate.arm()
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 3), .success)
        // Hold it beyond two intervals. The healthy tool has published at
        // least twice more, and the old Codex observation has disappeared.
        let deadline = Date().addingTimeInterval(6)
        while (harness.daemon.writer.status.state?.sessions.last?.tokens?.total ?? 0) < 4, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.025)
        }
        try checkPending(harness)
        let peer = try snapshot(harness)
        XCTAssertEqual(peer.sessions.map(\.provider), ["claude"])
        XCTAssertGreaterThanOrEqual(peer.sessions.first?.tokens?.total ?? 0, 4)
        XCTAssertEqual(gate.count, 2, "only one read can be in flight for a given tool")
        gate.release()
        XCTAssertTrue(harness.daemon.sessions.waitForIdle(timeout: .now() + 3))
        XCTAssertEqual(gate.count, 3, "one catch-up from the new offset replaces the overdue reading")
        let complete = try snapshot(harness)
        XCTAssertTrue(complete.unreadProviders.isEmpty)
        XCTAssertEqual(complete.sessions.map(\.provider), ["codex", "claude"])
    }

    func testExpiredSnapshotCannotBeRenewedByARequestOrFileCopy() throws {
        let harness = try DaemonHarness()
        defer { harness.close() }
        let writer = harness.daemon.writer
        let old = Date().addingTimeInterval(-DomainTiming.Peer.snapshotStaleAfter - 10)
        let retained = try XCTUnwrap(writer.writeOnce(now: old))
        let bytes = try retained.encoded()
        // Prime the projection cache with a normally readable document.
        XCTAssertEqual(try PeerState.decode(NetworkStateProjection.encode(bytes)).sessions.count, 1)
        try SecureAtomicFileWriter.write(bytes, to: writer.stateURL)
        for _ in 0..<2 {
            let peer = try snapshot(harness)
            XCTAssertEqual(peer.machineName, "linux-fixture")
            XCTAssertNil(peer.generatedAt)
            XCTAssertTrue(peer.sessions.isEmpty)
            XCTAssertEqual(PeerRules.freshness(.init(lastSuccessAt: Date(), lastAdvanceAt: Date(),
                                                     hasTimestamp: peer.generatedAt != nil), now: Date()), .stale)
        }
        XCTAssertEqual(try Data(contentsOf: writer.stateURL), bytes)
        let status = harness.cli(["status"])
        XCTAssertTrue(status.result["sessions"] is NSNull)
        XCTAssertTrue((status.result["sessionsUnavailableReason"] as? String ?? "").contains("out of date"))
        XCTAssertEqual(harness.cli(["limits"]).errorCode, "state_unavailable")
        XCTAssertNotNil(writer.writeOnce())
        XCTAssertEqual(try snapshot(harness).sessions.count, 1)
    }

    func testStopInterruptsTheInitialReadAndLateCompletionCannotPublish() throws {
        final class Cancellable: SessionCollector, @unchecked Sendable {
            let provider = "codex"
            let entered = DispatchSemaphore(value: 0)
            let cancelled = DispatchSemaphore(value: 0)

            func collect(processes: ProcessTable, now: Date) throws -> CollectorReading {
                XCTFail("The collector should receive a cancellation check")
                return CollectorReading(sessions: [])
            }

            func collect(processes: ProcessTable, now: Date, isCancelled: () -> Bool) throws -> CollectorReading {
                entered.signal()
                let deadline = Date().addingTimeInterval(5)
                while !isCancelled(), Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
                if isCancelled() { cancelled.signal() }
                return CollectorReading(sessions: [DaemonHarness.session])
            }
        }
        let reader = Cancellable()
        let harness = try DaemonHarness(collectors: [reader], waitForInitialScan: false)
        defer { harness.close() }
        XCTAssertEqual(reader.entered.wait(timeout: .now() + 3), .success)
        let url = harness.daemon.writer.stateURL
        let pending = try Data(contentsOf: url)
        harness.daemon.stop()
        XCTAssertEqual(reader.cancelled.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(harness.daemon.sessions.waitForIdle(timeout: .now() + 2))
        XCTAssertEqual(try Data(contentsOf: url), pending)
    }
}
