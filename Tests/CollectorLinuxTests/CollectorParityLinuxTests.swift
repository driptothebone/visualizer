import ClaudeVisualizerCore
import Foundation
import SQLite3
import VisualizerTestSupport
@testable import VisualizerCollectorKit
import XCTest

/// #171, the Linux half: the shared sample home (`CollectorParityHome`) read
/// by the collector's own readers (`ClaudeCodeCollector`, `CodexCollector`)
/// and its usage ledger (`CollectorUsageLedger.ingest`), checked against
/// `Tests/Fixtures/collector-parity/expected.json`. The macOS half
/// (`PeerSessionViewTests/CollectorParityMacTests`) reads the same sample
/// home through the app's `SessionScanner` and checks the same file.
final class CollectorParityLinuxTests: XCTestCase {
    func testCollectorReadsTheSharedSampleAsExpected() throws {
        let parent = try LinuxFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let fixture = try CollectorParityHome(in: parent)
        defer { fixture.removeScratch() }
        try fixture.build()
        try fixture.installCodexExecutable()

        // A fixed process table: each Claude record's process (started just
        // before its session), the subprocess child under its parent, and
        // one trusted Codex process per rollout holding it open.
        var pids: [String: Int32] = [:]
        var processes: [CollectorProcess] = []
        for (index, record) in fixture.claudeRecords.enumerated() {
            let pid = Int32(17_100 + index)
            pids[record.sessionId] = pid
            processes.append(CollectorProcess(pid: pid, parentPID: 1, startedAt: record.startedAt.addingTimeInterval(-1)))
        }
        try fixture.writeClaudeRecords(pids: pids)
        var openFiles: [Int32: [String]] = [:]
        for (index, rollout) in fixture.codexRollouts.enumerated() {
            let pid = Int32(17_200 + index)
            processes.append(CollectorProcess(pid: pid, parentPID: 1, executablePath: fixture.codexExecutable.path))
            openFiles[pid] = [rollout.path]
        }
        let table = FixedProcessTable(processes, openFiles: openFiles)

        // The rows as the collector's own document lists them (`state.json`).
        let state = CollectorState.collect(
            machineName: "fixture", now: fixture.now,
            collectors: [ClaudeCodeCollector(claudeRoot: fixture.claudeRoot),
                         CodexCollector(homeDirectory: fixture.home, codexRoot: fixture.codexRoot)],
            processes: table)
        XCTAssertEqual(state.unreadProviders, [])
        let rows = state.liveSessions.map(Self.row)
        try assertPeerReadsTheSame(rows, from: state)

        let data = parent.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let defaults = IsolatedDefaults("collector-parity")
        defer { defaults.remove() }
        let ledger = CollectorUsageLedger(.init(
            dataDirectory: data, environment: ["HOME": fixture.home.path], homeURL: fixture.home,
            machineID: "fixture-machine", proposedInstallationID: "fixture-installation",
            selfHostedDefaults: defaults.defaults))
        var outcome = ledger.ingest(now: fixture.now)
        for _ in 0..<10 where outcome.hasBacklog { outcome = ledger.ingest(now: fixture.now) }
        XCTAssertNil(outcome.ledgerFailure)
        XCTAssertEqual(outcome.cliFailedFiles, 0)
        let usage = try Self.usage(ledgerPath: ledger.ledgerURL.path)

        let actual = CollectorParity.flatten(rows: rows, usage: usage)
        let expected: CollectorParity.Expected
        do { expected = try CollectorParity.load() } catch { return XCTFail("\(error)") }
        let failures = CollectorParity.failures(actual: actual, side: "linux", expected: expected)
        for failure in failures { XCTFail(failure) }
        if !failures.isEmpty {
            print("collector-parity linux reading:\n\(CollectorParity.render(actual))")
        }
    }

    /// Another machine shows the names and tokens the collector lists: the
    /// document through the projection and the peer decoder. A child without
    /// a token reading stays without one there.
    private func assertPeerReadsTheSame(_ rows: [ParityRow], from state: CollectorState) throws {
        func facts(_ name: String?, _ tokens: Int?, _ children: [(String?, Int?)]) -> String {
            let children = children.map { "\($0.0 ?? "-")=\($0.1.map(String.init) ?? "unknown")" }.sorted()
            return "\(name ?? "-")=\(tokens.map(String.init) ?? "unknown") \(children)"
        }
        let wire = try NetworkStateProjection.encode(state.encoded(), keepDisplayNames: true, platform: "linux")
        let peer = try PeerState.decode(wire).sessions
        XCTAssertEqual(
            peer.map { facts($0.name, $0.tokens?.total, ($0.children ?? []).map { ($0.displayName, $0.tokens?.total) }) }.sorted(),
            rows.map { facts($0.name, $0.totalTokens, $0.children.map { ($0.name, $0.tokens) }) }.sorted())
    }

    // MARK: The expected-answers file itself

    private func file(_ known: String, questioned: String = "") -> Data {
        Data("""
        {"expected": {"a": "1", "b": "2"}, "knownDifferences": [\(known)]\(questioned)}
        """.utf8)
    }

    private func problem(_ data: Data) -> String {
        do {
            _ = try CollectorParity.load(data)
            return ""
        } catch {
            return "\(error)"
        }
    }

    func testTheExpectedFileIsCheckedForMistakes() throws {
        XCTAssertTrue(problem(file(#"{"side": "Linux", "key": "a", "actual": "9", "issue": 1}"#))
            .contains(#"side "Linux""#), "a misspelled side is refused, not ignored")
        XCTAssertTrue(problem(file(#"{"side": "linux", "key": "a", "actual": "9", "issue": 1},"#))
            .contains("not valid JSON"), "a trailing comma names the file as invalid JSON")
        XCTAssertTrue(problem(file("", questioned: #", "questionedExpected": [{"key": "z", "issue": 5}]"#))
            .contains("questioned value z"), "a questioned key must be an expected key")
        XCTAssertEqual(problem(file("", questioned: #", "questionedExpected": [{"key": "a", "issue": 5}]"#)), "")
    }

    func testEachKnownDifferenceStandsForItsOwnValue() throws {
        let expected = try CollectorParity.load(file("""
            {"side": "linux", "key": "a", "actual": "8", "issue": 1},
            {"side": "linux", "key": "a", "actual": "9", "issue": 2}
            """, questioned: #", "questionedExpected": [{"key": "b", "issue": 7}]"#))
        let stale = CollectorParity.failures(actual: ["a": "9", "b": "2"], side: "linux", expected: expected)
        XCTAssertEqual(stale.count, 1)
        XCTAssertTrue(stale[0].contains("a = 8 (#1) no longer happens"), "the other value's entry is stale")
        let mac = CollectorParity.failures(actual: ["a": "1", "b": "3"], side: "mac", expected: expected)
        XCTAssertEqual(mac.count, 1)
        XCTAssertTrue(mac[0].contains("update this value under expected"), "Mac advice: the Mac defines expected")
        XCTAssertTrue(mac[0].contains("questioned in #7"))
    }

    private static func row(_ session: CollectorSession) -> ParityRow {
        ParityRow(tool: session.provider, id: session.id, name: session.displayName, status: session.status,
                  model: session.model, totalTokens: session.tokens?.total, weeklyTokens: session.tokens?.weekly,
                  children: session.children.map {
                      ParityChild(id: $0.id, name: $0.displayName, kind: $0.role, status: $0.status,
                                  model: $0.model, tokens: $0.tokens?.total)
                  })
    }

    /// Day facts per tool, session and model, with their project.
    static func usage(ledgerPath: String) throws -> [ParityUsage] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(ledgerPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw NSError(domain: "CollectorParityLinuxTests", code: 1)
        }
        defer { sqlite3_close(db) }
        let sql = """
        SELECT harness, COALESCE(child_session_id, parent_session_id), model, project_id, SUM(total_tokens)
        FROM usage_fact WHERE period_grain = 'day'
        GROUP BY harness, COALESCE(child_session_id, parent_session_id), model, project_id
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw NSError(domain: "CollectorParityLinuxTests", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        defer { sqlite3_finalize(statement) }
        func text(_ column: Int32) -> String? {
            sqlite3_column_text(statement, column).map { String(cString: $0) }
        }
        var result: [ParityUsage] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            result.append(ParityUsage(tool: text(0) ?? "", session: text(1), model: text(2) ?? "",
                                      project: text(3), tokens: Int(sqlite3_column_int64(statement, 4))))
        }
        return result
    }
}
