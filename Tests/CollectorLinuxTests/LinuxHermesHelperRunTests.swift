import ClaudeVisualizerCore
import Foundation
import VisualizerCollectorKit
import XCTest

/// #148: Hermes' Claude-subscription backend runs `claude -p` for each Hermes
/// turn, in a private `claude-directsdk-cwd-<uid>` folder under the Hermes
/// process's temp folder, with `CLAUDE_CODE_ENTRYPOINT=hermes-agent` and no
/// transcript. Claude Code registers such a run in `sessions/<pid>.json` like
/// any other. It is the Hermes session's helper, not a Claude Code session:
/// the collector must not publish it as its own row (no name, model or
/// context), and real Claude Code sessions keep their model and context.
final class LinuxHermesHelperRunTests: XCTestCase {
    private var home: ToolHome!

    override func setUpWithError() throws {
        home = try ToolHome()
    }

    override func tearDown() {
        home?.remove()
        home = nil
    }

    private func collector() -> ClaudeCodeCollector {
        home.collectorForClaude()
    }

    /// The Hermes worker process that starts the helper runs (not Claude).
    private static let workerPid: Int32 = 9000
    private static let helperIds = [
        "a1b2c3d4-0000-4000-8000-000000000148",
        "a1b2c3d4-0000-4000-8000-000000000149",
        "a1b2c3d4-0000-4000-8000-000000000150",
    ]

    /// A profile's scratch folder, as a Linux Hermes runtime sets `TMPDIR`.
    private func helperFolder(profile: String, create: Bool = true) throws -> String {
        let relative = "profiles/\(profile)/cache/scratch/claude-directsdk-cwd-1000"
        if create { return try home.makeWorkFolder(relative) }
        return home.work.appendingPathComponent(relative).path
    }

    /// Three live helper runs (two profiles, one of them busy), as found on
    /// Linux: registered, no transcript, started by a Hermes process.
    private func addHelperRuns() throws -> [CollectorProcess] {
        let first = try helperFolder(profile: "alpha-builder")
        let second = try helperFolder(profile: "beta-builder")
        let runs: [(pid: Int32, id: String, cwd: String, startedAt: String, status: String)] = [
            (9101, Self.helperIds[0], first, "2026-09-22T10:10:00Z", "idle"),
            (9102, Self.helperIds[1], first, "2026-09-22T10:12:00Z", "busy"),
            (9103, Self.helperIds[2], second, "2026-09-22T10:14:00Z", "busy"),
        ]
        var processes = [CollectorProcess(pid: Self.workerPid, parentPID: 1,
                                          startedAt: ToolHome.date("2026-09-22T09:00:00Z"))]
        for run in runs {
            try home.writeClaudeSession(pid: run.pid, sessionId: run.id, cwd: run.cwd, startedAt: run.startedAt,
                                        entrypoint: "hermes-agent", status: run.status,
                                        updatedAt: run.startedAt)
            processes.append(CollectorProcess(pid: run.pid, parentPID: Self.workerPid,
                                              startedAt: ToolHome.date(run.startedAt).addingTimeInterval(-1)))
        }
        return processes
    }

    private func standardHomeWithHelpers() throws -> FixedProcessTable {
        let base = try home.buildClaudeHome()
        return FixedProcessTable(base.rows + (try addHelperRuns()))
    }

    private func allIds(_ sessions: [CollectorSession]) -> Set<String> {
        var ids = Set<String>()
        func visit(_ session: CollectorSession) {
            ids.insert(session.id)
            session.children.forEach(visit)
        }
        sessions.forEach(visit)
        return ids
    }

    // MARK: Helper runs are not sessions

    func testHelperRunsAreNotPublishedAsSessions() throws {
        let processes = try standardHomeWithHelpers()
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        XCTAssertEqual(Set(reading.sessions.map(\.id)), [ToolHome.alphaSession, ToolHome.betaSession],
                       "only the two Claude Code sessions are rows")
        XCTAssertFalse(reading.sessions.contains { ($0.displayName ?? "").hasPrefix("claude-directsdk-cwd-") },
                       "no row named after the helper folder")
        XCTAssertTrue(allIds(reading.sessions).isDisjoint(with: Self.helperIds),
                      "no helper run is a row or an agent: no Claude session started them")

        let state = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now, collectors: [collector()],
                                           processes: processes)
        let document = try LinuxFixtures.jsonObject(try state.encoded())
        XCTAssertEqual((document["providerCounts"] as? [String: [String: Int]])?["claude"]?["total"], 2)
    }

    func testHelperRunsChangeNothingInTheRows() throws {
        // The same golden document as without the helper runs.
        let processes = try standardHomeWithHelpers()
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        try GoldenRows.assertMatches(reading, "claude-rows")
    }

    func testHelperRunStartedUnderAClaudeSessionIsItsSdkAgent() throws {
        // The Mac's SDK rule: a one-shot whose parent-pid chain reaches a
        // Claude session is that session's process agent, unnamed and
        // without a model, tokens or cost (it wrote no transcript). Its
        // folder may already be gone (`mkdtemp` folders are removed).
        let base = try home.buildClaudeHome()
        let folder = try helperFolder(profile: "alpha-builder", create: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
        try home.writeClaudeSession(pid: 9201, sessionId: Self.helperIds[0], cwd: folder,
                                    startedAt: "2026-09-22T10:25:00Z", entrypoint: "hermes-agent", status: "busy")
        let processes = FixedProcessTable(base.rows + [
            // alpha's Claude process (4242) -> Hermes (9200) -> helper (9201).
            CollectorProcess(pid: 9200, parentPID: 4242, startedAt: ToolHome.date("2026-09-22T10:24:00Z")),
            CollectorProcess(pid: 9201, parentPID: 9200, startedAt: ToolHome.date("2026-09-22T10:24:59Z")),
        ])
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        XCTAssertEqual(Set(reading.sessions.map(\.id)), [ToolHome.alphaSession, ToolHome.betaSession])
        let alpha = try XCTUnwrap(reading.sessions.first { $0.id == ToolHome.alphaSession })
        let helper = try XCTUnwrap(alpha.children.first { $0.id == Self.helperIds[0] })
        XCTAssertEqual(helper.role, "process")
        XCTAssertEqual(helper.displayName, "SDK agent 2", "after the fixture's own SDK one-shot (10:20)")
        XCTAssertNil(helper.model, "no transcript: unknown, not invented")
        XCTAssertNil(helper.tokens)
        XCTAssertNil(helper.costs)
        XCTAssertNil(helper.contextUsed)
        XCTAssertNil(helper.contextLimit)
    }

    func testAUserSessionInALookalikeFolderIsStillASession() throws {
        // A Claude Code session the user started (`cli`) is never a helper
        // run, whatever its folder is called.
        let cwd = try home.makeWorkFolder("claude-directsdk-cwd-1000")
        let id = "a1b2c3d4-0000-4000-8000-000000000151"
        try home.writeClaudeSession(pid: 9301, sessionId: id, cwd: cwd, startedAt: "2026-09-22T10:00:00Z",
                                    entrypoint: "cli", status: nil)
        try home.write("""
            {"type":"user","timestamp":"2026-09-22T10:00:01Z","message":{"role":"user","content":"go"}}
            {"type":"assistant","timestamp":"2026-09-22T10:00:10Z","message":{"id":"msg_1","model":"claude-opus-4-6","usage":{"input_tokens":1000,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":100},"content":[{"type":"text","text":"ok"}]}}

            """, to: home.transcriptFile(cwd: cwd, sessionId: id))
        let processes = FixedProcessTable([
            CollectorProcess(pid: 9301, parentPID: 100, startedAt: ToolHome.date("2026-09-22T09:59:59Z")),
        ])
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        let row = try XCTUnwrap(reading.sessions.first)
        XCTAssertEqual(reading.sessions.count, 1)
        XCTAssertEqual(row.id, id)
        XCTAssertEqual(row.displayName, "claude-directsdk-cwd-1000")
        XCTAssertEqual(row.model, "claude-opus-4-6")
        XCTAssertEqual(row.contextUsed, 1000)
        XCTAssertNotNil(row.contextLimit)
    }

    // MARK: Real Claude Code sessions keep model and context

    func testRealSessionsKeepModelAndContextNextToHelperRuns() throws {
        let processes = try standardHomeWithHelpers()
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        let alpha = try XCTUnwrap(reading.sessions.first { $0.id == ToolHome.alphaSession })
        XCTAssertEqual(alpha.displayName, "alpha-project")
        XCTAssertEqual(alpha.model, "claude-opus-5-5")
        XCTAssertEqual(alpha.contextUsed, 200_020)
        XCTAssertEqual(alpha.contextLimit, 1_000_000, "the catalogued limit of the transcript's model")
        XCTAssertEqual(alpha.contextFraction, 0.2)

        // Unknown stays unknown: a transcript that names no model gets no
        // model, no limit and no fraction; what was read stays.
        let beta = try XCTUnwrap(reading.sessions.first { $0.id == ToolHome.betaSession })
        XCTAssertNil(beta.model)
        XCTAssertNil(beta.contextLimit)
        XCTAssertNil(beta.contextFraction)
        XCTAssertEqual(beta.contextUsed, 40)
    }

    // MARK: A helper never rotates onto another session's transcript

    private static let closedSession = "a1b2c3d4-0000-4000-8000-000000000153"

    /// A closed, unowned interactive transcript in the helper's own folder,
    /// recent enough for the `/clear` rotation rule to want it.
    private func writeClosedInteractiveTranscript(cwd: String) throws {
        try home.write("""
        {"type":"user","entrypoint":"cli","cwd":"\(cwd)","timestamp":"2026-09-22T10:00:01Z","message":{"role":"user","content":"synthetic"}}
        {"type":"assistant","timestamp":"2026-09-22T10:00:10Z","message":{"id":"msg_1","model":"claude-opus-4-6","usage":{"input_tokens":1000,"output_tokens":100},"content":[{"type":"text","text":"synthetic"}]}}

        """, to: home.transcriptFile(cwd: cwd, sessionId: Self.closedSession))
    }

    func testHelperDoesNotReviveAClosedUnownedTranscriptInItsFolder() throws {
        // Reviewer finding (pass 1): the helper's own record says
        // `hermes-agent`, but the `/clear` rotation swapped it to the closed
        // `cli` transcript, which then published as a Claude root with its
        // old model.
        let cwd = try home.makeWorkFolder("claude-directsdk-cwd-1000")
        try writeClosedInteractiveTranscript(cwd: cwd)
        try home.writeClaudeSession(pid: 9301, sessionId: Self.helperIds[0], cwd: cwd,
                                    startedAt: "2026-09-22T10:25:00Z", entrypoint: "hermes-agent", status: "busy")
        let processes = FixedProcessTable([
            CollectorProcess(pid: 9301, parentPID: 9000, startedAt: ToolHome.date("2026-09-22T10:24:59Z")),
            CollectorProcess(pid: 9000, parentPID: 1, startedAt: ToolHome.date("2026-09-22T09:00:00Z")),
        ])
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        XCTAssertEqual(reading.sessions.map(\.id), [],
                       "observed: \(reading.sessions.map { "\($0.id) \($0.model ?? "unknown")" })")
    }

    func testHelperUnderAClaudeSessionStaysItsModellessAgentNextToAClosedTranscript() throws {
        // Same folder state, but the helper was started by a Claude session:
        // it is that session's SDK agent, still without the old session's
        // model, tokens or id.
        let base = try home.buildClaudeHome()
        let cwd = try home.makeWorkFolder("claude-directsdk-cwd-1000")
        try writeClosedInteractiveTranscript(cwd: cwd)
        try home.writeClaudeSession(pid: 9201, sessionId: Self.helperIds[0], cwd: cwd,
                                    startedAt: "2026-09-22T10:25:00Z", entrypoint: "hermes-agent", status: "busy")
        let processes = FixedProcessTable(base.rows + [
            CollectorProcess(pid: 9200, parentPID: 4242, startedAt: ToolHome.date("2026-09-22T10:24:00Z")),
            CollectorProcess(pid: 9201, parentPID: 9200, startedAt: ToolHome.date("2026-09-22T10:24:59Z")),
        ])
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        XCTAssertEqual(Set(reading.sessions.map(\.id)), [ToolHome.alphaSession, ToolHome.betaSession])
        XCTAssertFalse(allIds(reading.sessions).contains(Self.closedSession), "the closed session is not revived")
        let alpha = try XCTUnwrap(reading.sessions.first { $0.id == ToolHome.alphaSession })
        let helper = try XCTUnwrap(alpha.children.first { $0.id == Self.helperIds[0] })
        XCTAssertEqual(helper.role, "process")
        XCTAssertNil(helper.model)
        XCTAssertNil(helper.tokens)
    }

    // MARK: The shared rule

    func testHelperRunRule() {
        // The folder follows the Hermes process's TMPDIR (on Linux a
        // profile's scratch folder, not a system temp folder). The collector
        // tests' folders are all under the system temp folder, so a plugin
        // build that leaves Claude's own `sdk-cli` is checked here.
        let rule = ScannerDecisionRules.isHermesClaudeHelperRun
        let profileScratch = "/srv/accounts/a/profiles/p/cache/scratch/claude-directsdk-cwd-1000"
        XCTAssertTrue(rule(profileScratch, "hermes-agent"))
        XCTAssertTrue(rule(profileScratch, "sdk-cli"), "a plugin build that does not set the entrypoint")
        XCTAssertTrue(rule("/srv/accounts/a/T/claude-directsdk-cwd-k2j4x9", "hermes-agent"), "a mkdtemp folder")
        XCTAssertTrue(rule(profileScratch + "/", "hermes-agent"))
        XCTAssertFalse(rule(profileScratch, "cli"), "a session the user started")
        XCTAssertFalse(rule(profileScratch, nil))
        XCTAssertFalse(rule(profileScratch, "sdk-py"))
        XCTAssertFalse(rule("/srv/accounts/a/claude-directsdk-cwd-", "hermes-agent"), "the bare prefix")
        XCTAssertFalse(rule(profileScratch + "/project", "hermes-agent"), "a folder inside one")
        XCTAssertFalse(rule("/srv/accounts/a/work/alpha-project", "hermes-agent"))
    }

    func testTheMacSdkRuleIsUnchanged() {
        // The SDK rule's own answers do not move (#148 adds a separate rule;
        // since #157 the Mac scanner and the collector both decide with
        // `isClaudeOneShotRun`, which combines the two).
        let profileScratch = "/srv/accounts/a/profiles/p/cache/scratch/claude-directsdk-cwd-1000"
        XCTAssertFalse(ScannerDecisionRules.isClaudeSdkTemporarySession(cwd: profileScratch, entrypoint: "hermes-agent"))
        XCTAssertFalse(ScannerDecisionRules.isClaudeSdkTemporarySession(cwd: profileScratch, entrypoint: "sdk-cli"))
        XCTAssertTrue(ScannerDecisionRules.isClaudeSdkTemporarySession(
            cwd: "/" + "tmp/claude-sdk-fixture", entrypoint: "sdk-cli"))
        XCTAssertFalse(ScannerDecisionRules.isClaudeSdkTemporarySession(
            cwd: "/" + "tmp/claude-sdk-fixture", entrypoint: "hermes-agent"))
    }
}
