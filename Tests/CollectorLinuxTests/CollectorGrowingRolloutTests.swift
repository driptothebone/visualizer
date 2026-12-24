import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

final class CollectorGrowingRolloutTests: XCTestCase {
    /// Defaults to several parser chunks. Set VISUALIZER_TEST_ROLLOUT_MIB=1544
    /// for the large-file check. Never read a real transcript or process table.
    func testGrowingRolloutAnswersImmediatelyThenReadsOnlyTheAppend() throws {
        let requested = ProcessInfo.processInfo.environment["VISUALIZER_TEST_ROLLOUT_MIB"]
        let mib = try XCTUnwrap(Int(requested ?? "10"))
        guard (10...2_048).contains(mib) else { return XCTFail("Use a size from 10 through 2048 MiB") }
        let home = try ToolHome()
        defer { home.remove() }
        let exe = try home.installFakeCodexExecutable()
        let stamp = ISO8601DateFormatter().string(from: Date())
        let day = stamp.prefix(10).replacingOccurrences(of: "-", with: "/")
        let id = ToolHome.codexRootId
        let date = stamp.prefix(19).replacingOccurrences(of: ":", with: "-")
        let rollout = home.codexRollout("rollout-\(date)-\(id).jsonl", day: day)
        func count(_ n: Int) -> Data {
            Data("""
            {"timestamp":"\(stamp)","type":"event_msg","payload":{"type":"token_count","info":{"model_context_window":258400,"total_token_usage":{"input_tokens":\(n),"cached_input_tokens":0,"output_tokens":0,"total_tokens":\(n)},"last_token_usage":{"input_tokens":100,"cached_input_tokens":0,"output_tokens":0}}}}

            """.utf8)
        }
        try home.write("{\"timestamp\":\"\(stamp)\",\"type\":\"session_meta\",\"payload\":{\"id\":\"\(id)\",\"cwd\":\"/work/alpha\",\"timestamp\":\"\(stamp)\",\"model\":\"gpt-5.5\"}}\n",
                       to: rollout, modified: Date())
        let handle = try FileHandle(forWritingTo: rollout)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let text = String(repeating: "a", count: 512 * 1024)
        let row = Data("""
        {"timestamp":"\(stamp)","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"\(text)"}]}}

        """.utf8)
        for _ in 0..<(mib * 2) { try handle.write(contentsOf: row) }
        try handle.write(contentsOf: count(700))
        let table = FixedProcessTable([CollectorProcess(pid: 5761, executablePath: exe)], openFiles: [5761: [rollout.path]])
        let readers = CollectorReaders.standard(environment: [:], homeURL: home.home, machineID: "fixture", timeZone: ToolHome.utc)
        func clock() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
        let start = clock()
        let harness = try DaemonHarness(interfaces: [], collectors: readers, processes: table,
                                        collectInterval: 1, waitForInitialScan: false)
        defer { harness.close() }
        let reply = try XCTUnwrap(harness.get())
        XCTAssertEqual(reply.status, 200)
        let first = try PeerState.decode(reply.body)
        if first.readingProviders.contains("codex") {
            XCTAssertNil(try LinuxFixtures.jsonObject(reply.body)["counts"])
        } else {
            XCTAssertEqual(first.sessions.first { $0.provider == "codex" }?.tokens?.total, 700)
        }
        XCTAssertEqual(harness.cli(["status"]).exit, .partial)
        let ready = clock() - start
        XCTAssertLessThan(ready, 2, "both sockets must answer independently of the file size")
        func awaitTokens(_ n: Int) throws {
            let deadline = clock() + (requested == nil ? 10 : 120)
            while harness.daemon.writer.status.state?.sessions.first(where: { $0.provider == "codex" })?.tokens?.total != n {
                if clock() >= deadline { throw ReadTimeout.missingTotal(n) }
                Thread.sleep(forTimeInterval: 0.025)
            }
            let peer = try PeerState.decode(XCTUnwrap(harness.get()?.body))
            XCTAssertEqual(peer.sessions.first { $0.provider == "codex" }?.tokens?.total, n)
        }
        try awaitTokens(700)
        let warm = clock()
        let before = try Self.readBytes()
        try handle.write(contentsOf: count(800))
        try awaitTokens(800)
        let suffix = try Self.readBytes() - before
        if requested != nil {
            print("Rollout \(mib) MiB: both sockets \(ready)s, first tokens \(warm - start)s, append \(clock() - warm)s, \(suffix) bytes read")
        }
        XCTAssertLessThan(suffix, 1_048_576, "appending one event must not replay the rollout")
    }

    private enum ReadTimeout: Error { case missingTotal(Int) }

    /// rchar counts even cached reads. The metric includes all of this test
    /// process's small fixture files and loopback replies during the poll.
    static func readBytes() throws -> Int {
        let io = try String(contentsOfFile: "/proc/self/io", encoding: .utf8)
        let field = try XCTUnwrap(io.split(separator: "\n").first { $0.hasPrefix("rchar: ") })
        return try XCTUnwrap(Int(field.dropFirst("rchar: ".count)))
    }
}
