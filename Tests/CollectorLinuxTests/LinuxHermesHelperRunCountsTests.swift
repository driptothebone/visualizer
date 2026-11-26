import ClaudeVisualizerCore
import Foundation
import VisualizerCollectorKit
import XCTest

/// #157: one rule decides, on the Mac and in the Linux collector, whether a
/// Claude run is listed, counted or announced: `ScannerDecisionRules
/// .isClaudeOneShotRun`. A Hermes helper run (`claude-directsdk-cwd-<uid>`,
/// #148) is never a session: across its whole life (busy, idle, gone) it adds
/// no row and no Claude Code count, and the real sessions next to it keep
/// theirs. The Linux collector has no Recent Events or notifications of its
/// own; its rows and `providerCounts` are what a Mac or the web page lists.
final class LinuxHermesHelperRunCountsTests: XCTestCase {
    private var home: ToolHome!

    override func setUpWithError() throws {
        home = try ToolHome()
    }

    override func tearDown() {
        home?.remove()
        home = nil
    }

    private static let workerPid: Int32 = 9000
    private static let helperPid: Int32 = 9157
    private static let helperId = "a1b2c3d4-0000-4000-8000-000000000157"

    private func helperFolder() throws -> String {
        try home.makeWorkFolder("profiles/alpha-builder/cache/scratch/claude-directsdk-cwd-1000")
    }

    private struct Observation: Equatable {
        let rowIds: Set<String>
        let rowStatuses: [String: String]
        let toolCounts: [String: Int]
    }

    private func observe(_ collector: ClaudeCodeCollector, _ processes: FixedProcessTable) throws -> Observation {
        let state = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now,
                                           collectors: [collector], processes: processes)
        var ids = Set<String>()
        var statuses: [String: String] = [:]
        func visit(_ session: CollectorSession) {
            ids.insert(session.id)
            statuses[session.id] = session.status ?? "none"
            session.children.forEach(visit)
        }
        state.sessions.forEach(visit)
        let document = try LinuxFixtures.jsonObject(try state.encoded())
        let counts = (document["providerCounts"] as? [String: [String: Int]])?["claude"] ?? [:]
        return Observation(rowIds: ids, rowStatuses: statuses, toolCounts: counts)
    }

    func testAHelperRunNeverReachesRowsOrCountsOverItsLife() throws {
        // One collector across scans, as the daemon runs it.
        let base = try home.buildClaudeHome()
        let collector = home.collectorForClaude()
        let before = try observe(collector, base)
        XCTAssertEqual(before.toolCounts["total"], 2, "the fixture's two Claude Code sessions")

        let folder = try helperFolder()
        let worker = CollectorProcess(pid: Self.workerPid, parentPID: 1, startedAt: ToolHome.date("2026-09-22T09:00:00Z"))
        let helper = CollectorProcess(pid: Self.helperPid, parentPID: Self.workerPid,
                                      startedAt: ToolHome.date("2026-09-22T10:28:59Z"))
        let withHelper = FixedProcessTable(base.rows + [worker, helper])

        // The helper run starts and works.
        try home.writeClaudeSession(pid: Self.helperPid, sessionId: Self.helperId, cwd: folder,
                                    startedAt: "2026-09-22T10:29:00Z", entrypoint: "hermes-agent",
                                    status: "busy", updatedAt: "2026-09-22T10:29:01Z")
        let working = try observe(collector, withHelper)
        XCTAssertEqual(working, before, "a working helper run adds no row and no count")

        // It finishes its one model request (idle), then its process exits.
        try home.writeClaudeSession(pid: Self.helperPid, sessionId: Self.helperId, cwd: folder,
                                    startedAt: "2026-09-22T10:29:00Z", entrypoint: "hermes-agent",
                                    status: "idle", updatedAt: "2026-09-22T10:29:40Z")
        let idle = try observe(collector, withHelper)
        XCTAssertEqual(idle, before, "an idle helper run is not a ready Claude Code session")

        let gone = try observe(collector, base)
        XCTAssertEqual(gone, before, "its exit takes nothing away and announces nothing")
        XCTAssertFalse(working.rowIds.contains(Self.helperId) || idle.rowIds.contains(Self.helperId))
    }

    func testAPluginBuildWithoutTheEntrypointIsTheSameHelperRun() throws {
        // Older plugin builds leave Claude's own `sdk-cli`; the folder is the
        // profile's scratch folder, not a system temp folder.
        let base = try home.buildClaudeHome()
        let collector = home.collectorForClaude()
        let before = try observe(collector, base)
        try home.writeClaudeSession(pid: Self.helperPid, sessionId: Self.helperId, cwd: try helperFolder(),
                                    startedAt: "2026-09-22T10:29:00Z", entrypoint: "sdk-cli", status: "idle")
        let processes = FixedProcessTable(base.rows + [
            CollectorProcess(pid: Self.workerPid, parentPID: 1, startedAt: ToolHome.date("2026-09-22T09:00:00Z")),
            CollectorProcess(pid: Self.helperPid, parentPID: Self.workerPid,
                             startedAt: ToolHome.date("2026-09-22T10:28:59Z")),
        ])
        XCTAssertEqual(try observe(collector, processes), before)
    }

    // MARK: The shared rules (the Mac scanner calls the same three)

    func testOneShotRule() {
        let rule = ScannerDecisionRules.isClaudeOneShotRun
        let scratch = "/srv/accounts/a/profiles/p/cache/scratch/claude-directsdk-cwd-1000"
        let macTemp = "/" + "var/folders/xy/abc123/T/claude-directsdk-cwd-501"
        XCTAssertTrue(rule(scratch, "hermes-agent"), "a Hermes helper run in a profile scratch folder")
        XCTAssertTrue(rule(macTemp, "hermes-agent"), "a Mac's helper run (issue #157)")
        XCTAssertTrue(rule(scratch, "sdk-cli"), "a helper run of a plugin build without the entrypoint")
        XCTAssertTrue(rule("/" + "tmp/claude-sdk-fixture", "sdk-cli"), "an SDK one-shot in a temp folder")
        XCTAssertFalse(rule(scratch, "cli"), "a session the user started is listed, whatever its folder")
        XCTAssertFalse(rule("/srv/accounts/a/work/alpha-project", "cli"))
        XCTAssertFalse(rule("/srv/accounts/a/work/alpha-project", "sdk-cli"), "SDK call outside a temp folder")
        XCTAssertFalse(rule("/srv/accounts/a/work/alpha-project", nil))
    }

    func testOnlyAnUnownedHermesHelperRunTakesNoAgentNumber() {
        let takes = ScannerDecisionRules.oneShotRunTakesAgentNumber
        let scratch = "/srv/accounts/a/profiles/p/cache/scratch/claude-directsdk-cwd-1000"
        let sdkTemp = "/" + "tmp/claude-sdk-fixture"
        XCTAssertFalse(takes(false, scratch, "hermes-agent"), "an unowned helper run is left out unnumbered")
        XCTAssertTrue(takes(true, scratch, "hermes-agent"), "a helper run a Claude session started is its SDK agent")
        XCTAssertTrue(takes(false, sdkTemp, "sdk-cli"), "the Mac numbers every SDK one-shot, unowned ones included")
        XCTAssertTrue(takes(false, "/" + "tmp/claude-directsdk-cwd-1000", "sdk-cli"),
                      "an SDK one-shot the Mac rule already counted keeps its number")
        XCTAssertTrue(takes(false, "", nil), "a live Claude process without a record")
    }

    func testAHelperRunNeverFollowsTranscriptRotation() {
        let follows = ScannerDecisionRules.runFollowsTranscriptRotation
        let scratch = "/srv/accounts/a/profiles/p/cache/scratch/claude-directsdk-cwd-1000"
        XCTAssertFalse(follows(scratch, "hermes-agent"))
        XCTAssertFalse(follows(scratch, "sdk-cli"))
        XCTAssertTrue(follows(scratch, "cli"))
        XCTAssertTrue(follows("/srv/accounts/a/work/alpha-project", "cli"))
        XCTAssertTrue(follows("/" + "tmp/claude-sdk-fixture", "sdk-cli"), "unchanged for SDK one-shots")
    }
}
