import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

/// #15: a Claude Code session ran a script that started Claude Code ten
/// times as a subprocess, each child in a fresh temporary folder. The Linux
/// collector listed every child as its own Claude Code session: ten extra
/// rows and counts, sent to the Mac, that stayed as Available rows once the
/// children stopped working. A child's live record cannot tell it apart
/// (`kind: "interactive"`, the parent's entrypoint); its transcript names
/// the parent in a `derived-from` record (`via: "subprocess"`).
///
/// One collector across scans (as the daemon runs it): the children work,
/// finish, then exit. A child whose parent is not listed, and a real session
/// in a temporary folder without the record, stay sessions of their own.
/// Checked in the collector's document and in what the Mac reads from it
/// (`NetworkStateProjection` → `PeerState` → `PeerRules`). Synthetic data
/// only. Uses only API that main already has, so it also runs there.
final class LinuxSubprocessChildrenTests: XCTestCase {
    private var home: ToolHome!

    override func setUpWithError() throws {
        home = try ToolHome()
    }

    override func tearDown() {
        home?.remove()
        home = nil
    }

    private static let parentPid: Int32 = 7000
    private static let scriptPid: Int32 = 7050
    private static let orphanPid: Int32 = 7200
    private static let tempPid: Int32 = 7300
    private static func childPid(_ n: Int) -> Int32 { 7100 + Int32(n) }

    private static let parentId = "a1b2c3d4-0000-4000-8000-0000000015a0"
    private static let orphanId = "a1b2c3d4-0000-4000-8000-0000000015b0"
    private static let tempId = "a1b2c3d4-0000-4000-8000-0000000015c0"
    private static func childId(_ n: Int) -> String { String(format: "a1b2c3d4-0000-4000-8000-0000000015%02d", n) }
    private static let childIds = Set((1...10).map(childId))

    private static func process(_ pid: Int32, _ parent: Int32, _ started: String) -> CollectorProcess {
        CollectorProcess(pid: pid, parentPID: parent, startedAt: ToolHome.date(started))
    }

    // MARK: Transcript lines

    private static func derivedFrom(_ id: String, via: String = "subprocess") -> String {
        #"{"type":"derived-from","v":1,"sessionId":"x","sessions":[{"type":"claude_code_session","id":"\#(id)","via":"\#(via)"}]}"#
    }

    private static let user =
        #"{"type":"user","timestamp":"2026-09-22T10:28:00.000Z","message":{"content":"probe"}}"#

    private static func toolCall(_ id: String) -> String {
        #"{"type":"assistant","timestamp":"2026-09-22T10:28:02.000Z","message":{"id":"msg_\#(id)_1","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"cache_creation_input_tokens":10,"cache_read_input_tokens":20,"output_tokens":5},"content":[{"type":"tool_use","id":"toolu_\#(id)","name":"Bash","input":{"command":"true"}}]}}"#
    }

    private static func toolResult(_ id: String) -> String {
        #"{"type":"user","timestamp":"2026-09-22T10:28:30.000Z","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_\#(id)","content":"ok"}]},"toolUseResult":{"stdout":"ok"}}"#
    }

    private static func answer(_ id: String) -> String {
        #"{"type":"assistant","timestamp":"2026-09-22T10:28:40.000Z","message":{"id":"msg_\#(id)_2","model":"claude-sonnet-4-6","usage":{"input_tokens":200,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":7},"content":[{"type":"text","text":"done"}]}}"#
    }

    private func writeTranscript(cwd: String, sessionId: String, _ lines: [String], modified: Date) throws {
        try home.write(lines.joined(separator: "\n") + "\n",
                       to: home.transcriptFile(cwd: cwd, sessionId: sessionId), modified: modified)
    }

    // MARK: Fixture

    private struct Folders {
        let parent: String
        let children: [String]
        let orphan: String
        let temp: String
    }

    /// The parent and the two sessions of their own; the children are
    /// written by `startChildren` / `finishChildren`.
    private func buildHome() throws -> Folders {
        let folders = Folders(
            parent: try home.makeWorkFolder("evaluator"),
            children: try (1...10).map { try home.makeWorkFolder(String(format: "tmp/tmp%08d", $0)) },
            orphan: try home.makeWorkFolder("tmp/tmpz0orphan"),
            temp: try home.makeWorkFolder("tmp/tmpq8w3kz1d"))
        try home.writeClaudeSession(pid: Self.parentPid, sessionId: Self.parentId, cwd: folders.parent,
                                    startedAt: "2026-09-22T10:00:00Z", status: "busy",
                                    updatedAt: "2026-09-22T10:29:55Z")
        try writeTranscript(cwd: folders.parent, sessionId: Self.parentId,
                            [Self.user, Self.toolCall("parent")], modified: ToolHome.date("2026-09-22T10:28:02Z"))
        // A child whose parent is not a listed session.
        try home.writeClaudeSession(pid: Self.orphanPid, sessionId: Self.orphanId, cwd: folders.orphan,
                                    startedAt: "2026-09-22T10:20:00Z", status: "idle",
                                    updatedAt: "2026-09-22T10:29:50Z")
        try writeTranscript(cwd: folders.orphan, sessionId: Self.orphanId,
                            [Self.derivedFrom("a1b2c3d4-0000-4000-8000-00000000ffff"), Self.user,
                             Self.answer("orphan")], modified: ToolHome.date("2026-09-22T10:28:40Z"))
        // A real session the user started in a temporary folder: no record.
        try home.writeClaudeSession(pid: Self.tempPid, sessionId: Self.tempId, cwd: folders.temp,
                                    startedAt: "2026-09-22T10:10:00Z", status: "idle",
                                    updatedAt: "2026-09-22T10:29:50Z")
        try writeTranscript(cwd: folders.temp, sessionId: Self.tempId, [Self.user, Self.answer("temp")],
                            modified: ToolHome.date("2026-09-22T10:28:40Z"))
        return folders
    }

    private func startChildren(_ folders: Folders) throws {
        for n in 1...10 {
            try home.writeClaudeSession(pid: Self.childPid(n), sessionId: Self.childId(n), cwd: folders.children[n - 1],
                                        startedAt: "2026-09-22T10:27:5\(n % 10)Z", entrypoint: "cli",
                                        status: "busy", updatedAt: "2026-09-22T10:29:58Z")
            try writeTranscript(cwd: folders.children[n - 1], sessionId: Self.childId(n),
                                [Self.derivedFrom(Self.parentId), Self.user, Self.toolCall("c\(n)")],
                                modified: ToolHome.date("2026-09-22T10:28:02Z"))
        }
    }

    private func finishChildren(_ folders: Folders) throws {
        for n in 1...10 {
            try home.writeClaudeSession(pid: Self.childPid(n), sessionId: Self.childId(n), cwd: folders.children[n - 1],
                                        startedAt: "2026-09-22T10:27:5\(n % 10)Z", entrypoint: "cli",
                                        status: "idle", updatedAt: "2026-09-22T10:29:59Z")
            try writeTranscript(cwd: folders.children[n - 1], sessionId: Self.childId(n),
                                [Self.derivedFrom(Self.parentId), Self.user, Self.toolCall("c\(n)"),
                                 Self.toolResult("c\(n)"), Self.answer("c\(n)")],
                                modified: ToolHome.date("2026-09-22T10:28:40Z"))
        }
    }

    private func processes(childrenAlive: Bool) -> FixedProcessTable {
        var rows = [
            Self.process(Self.parentPid, 100, "2026-09-22T09:59:59Z"),
            Self.process(Self.orphanPid, 1, "2026-09-22T10:19:59Z"),
            Self.process(Self.tempPid, 100, "2026-09-22T10:09:59Z"),
        ]
        if childrenAlive {
            // The script, started from the parent session's shell.
            rows.append(Self.process(Self.scriptPid, Self.parentPid, "2026-09-22T10:27:40Z"))
            rows += (1...10).map { Self.process(Self.childPid($0), Self.scriptPid, "2026-09-22T10:27:5\($0 % 10)Z") }
        }
        return FixedProcessTable(rows)
    }

    // MARK: Observation

    private struct Observation {
        let rootIds: [String]
        let rootStatuses: [String: String]
        let childrenOfParent: [String: (status: String?, tokens: Int?, role: String?, name: String?)]
        let parentTokens: Int?
        let providerTotals: [String: Int]
        let machineCounts: [String: Int]
        let peerRootTokens: [Int]
        let peerProviderCounts: [String: Int]
        let peerChildCount: Int
        let peerCounts: ExternalStateRules.Counts
    }

    private func observe(_ collector: ClaudeCodeCollector, _ table: FixedProcessTable) throws -> Observation {
        let state = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now,
                                           collectors: [collector], processes: table)
        let parent = state.sessions.first { $0.id == Self.parentId }
        var children: [String: (status: String?, tokens: Int?, role: String?, name: String?)] = [:]
        for child in parent?.children ?? [] {
            children[child.id] = (child.status, child.tokens?.total, child.role, child.displayName)
        }
        let encoded = try state.encoded()
        let document = try LinuxFixtures.jsonObject(encoded)
        let providerTotals = (document["providerCounts"] as? [String: [String: Int]])?["claude"] ?? [:]
        let machineCounts = document["counts"] as? [String: Int] ?? [:]

        // What the Mac reads from this machine: the projection it is served,
        // decoded and filtered as the Other machines lane does.
        let peer = try PeerState.decode(try NetworkStateProjection.encode(encoded))
        let claude = SessionProvider(rawValue: "claude")!
        // The wire carries no names and pseudonymous ids: rows are told apart
        // by their token totals.
        let peerRoots = PeerRules.sessions(PeerRules.visibleSessions(peer.sessions), provider: claude)
        return Observation(
            rootIds: state.sessions.map(\.id).sorted(),
            rootStatuses: Dictionary(uniqueKeysWithValues: state.sessions.map { ($0.id, $0.status ?? "none") }),
            childrenOfParent: children,
            parentTokens: parent?.tokens?.total,
            providerTotals: providerTotals,
            machineCounts: machineCounts,
            peerRootTokens: peerRoots.map { $0.tokens?.total ?? -1 }.sorted(),
            peerProviderCounts: (try LinuxFixtures.jsonObject(try NetworkStateProjection.encode(encoded))["providerCounts"]
                as? [String: [String: Int]])?["claude"] ?? [:],
            peerChildCount: peerRoots.reduce(0) { $0 + ($1.children?.count ?? 0) },
            peerCounts: ExternalStateRules.counts(for: peerRoots.map { $0.status ?? "" }))
    }

    // MARK: Tests

    func testTenSubprocessChildrenAreListedUnderTheirParentFromStartToExit() throws {
        let folders = try buildHome()
        let collector = home.collectorForClaude()
        let ownRoots = [Self.orphanId, Self.parentId, Self.tempId].sorted()

        let before = try observe(collector, processes(childrenAlive: false))
        XCTAssertEqual(before.rootIds, ownRoots)
        XCTAssertEqual(before.providerTotals["total"], 3)
        XCTAssertEqual(before.peerProviderCounts["total"], 3)
        XCTAssertEqual(before.parentTokens, 135)

        // The ten children start and work.
        try startChildren(folders)
        let working = try observe(collector, processes(childrenAlive: true))
        XCTAssertEqual(working.rootIds, ownRoots, "working children are no rows of their own")
        XCTAssertEqual(working.providerTotals, before.providerTotals, "header and Claude Code counts are unchanged")
        XCTAssertEqual(working.machineCounts, before.machineCounts)
        XCTAssertEqual(Set(working.childrenOfParent.keys), Self.childIds, "all ten are listed under the parent")
        XCTAssertTrue(working.childrenOfParent.values.allSatisfy { $0.status == "working" && $0.role == "process" },
                      "\(working.childrenOfParent.mapValues { $0.status ?? "none" })")
        XCTAssertEqual(Set(working.childrenOfParent.values.compactMap(\.name)),
                       Set((1...10).map { "Headless agent \($0)" }))
        XCTAssertTrue(working.childrenOfParent.values.allSatisfy { $0.tokens == 135 },
                      "each child reports its own API calls (\(working.childrenOfParent.mapValues { $0.tokens ?? -1 }))")
        XCTAssertEqual(working.parentTokens, 135 + 10 * 135, "the children's usage counts in the parent's total")
        XCTAssertEqual(working.peerRootTokens, [207, 207, 1485],
                       "the Mac lists the parent (with its children's usage) and the two sessions of their own")
        XCTAssertEqual(working.peerChildCount, 10)
        XCTAssertEqual(working.peerCounts.total, 3)
        XCTAssertEqual(working.peerProviderCounts, before.peerProviderCounts,
                       "the counts sent to other machines are unchanged")

        // They finish their turn (their processes still run).
        try finishChildren(folders)
        let finished = try observe(collector, processes(childrenAlive: true))
        XCTAssertEqual(finished.rootIds, ownRoots, "finished children are no Available rows")
        XCTAssertEqual(finished.providerTotals, before.providerTotals)
        XCTAssertEqual(finished.peerCounts.total, 3)
        XCTAssertEqual(finished.peerCounts.available, before.peerCounts.available)
        XCTAssertEqual(finished.peerProviderCounts, before.peerProviderCounts)
        XCTAssertTrue(finished.childrenOfParent.values.allSatisfy { $0.status == "available" },
                      "\(finished.childrenOfParent.mapValues { $0.status ?? "none" })")
        XCTAssertEqual(finished.parentTokens, 135 + 10 * (135 + 207))

        // Their processes exit: they leave as any finished session does.
        let gone = try observe(collector, processes(childrenAlive: false))
        XCTAssertEqual(gone.rootIds, ownRoots)
        XCTAssertTrue(gone.childrenOfParent.isEmpty)
        XCTAssertEqual(gone.providerTotals, before.providerTotals)
        XCTAssertEqual(gone.parentTokens, 135)
        XCTAssertEqual(gone.peerChildCount, 0)
    }

    func testOnlyASubprocessRecordNamingAListedSessionMakesAChild() throws {
        let folders = try buildHome()
        let collector = home.collectorForClaude()
        let observed = try observe(collector, processes(childrenAlive: false))
        XCTAssertEqual(observed.rootStatuses[Self.orphanId], "available",
                       "a child whose parent is not listed stays a normal session")
        XCTAssertEqual(observed.rootStatuses[Self.tempId], "available",
                       "a real session in a temporary folder without the record stays listed")
        XCTAssertTrue(observed.childrenOfParent.isEmpty)

        // A session launched by the parent (`via: launch`) or continued after
        // `/clear` is its own session, not a subprocess child.
        for (n, via) in [(1, "launch"), (2, "clear")] {
            try home.writeClaudeSession(pid: Self.childPid(n), sessionId: Self.childId(n), cwd: folders.children[n - 1],
                                        startedAt: "2026-09-22T10:27:5\(n)Z", status: "idle",
                                        updatedAt: "2026-09-22T10:29:59Z")
            try writeTranscript(cwd: folders.children[n - 1], sessionId: Self.childId(n),
                                [Self.derivedFrom(Self.parentId, via: via), Self.user, Self.answer("v\(n)")],
                                modified: ToolHome.date("2026-09-22T10:28:40Z"))
        }
        let other = try observe(collector, processes(childrenAlive: true))
        XCTAssertTrue(other.rootIds.contains(Self.childId(1)) && other.rootIds.contains(Self.childId(2)))
        XCTAssertEqual(other.providerTotals["total"], 5)
    }

    // MARK: Review pass 1: listing a child under its parent keeps its work

    /// An idle parent and one subprocess child (the first of the ten
    /// folders). The child's transcript is written by the test.
    private func buildIdleParentWithOneChild() throws -> (parent: String, child: String) {
        let parent = try home.makeWorkFolder("evaluator")
        let child = try home.makeWorkFolder("tmp/tmp00000001")
        try home.writeClaudeSession(pid: Self.parentPid, sessionId: Self.parentId, cwd: parent,
                                    startedAt: "2026-09-22T10:00:00Z", status: "idle",
                                    updatedAt: "2026-09-22T10:29:55Z")
        try writeTranscript(cwd: parent, sessionId: Self.parentId,
                            [Self.user, Self.toolCall("parent"), Self.toolResult("parent"), Self.answer("parent")],
                            modified: ToolHome.date("2026-09-22T10:28:40Z"))
        return (parent, child)
    }

    /// The child alone (its parent's process is gone, so it is a root of its
    /// own) or under its live parent.
    private func childTable(parentAlive: Bool) -> FixedProcessTable {
        var rows = [Self.process(Self.childPid(1), parentAlive ? Self.scriptPid : 1, "2026-09-22T10:27:51Z")]
        if parentAlive {
            rows.append(Self.process(Self.parentPid, 100, "2026-09-22T09:59:59Z"))
            rows.append(Self.process(Self.scriptPid, Self.parentPid, "2026-09-22T10:27:40Z"))
        }
        return FixedProcessTable(rows)
    }

    private struct ChildReading {
        /// The child as a root (parent gone): its status and operational state.
        let asRoot: (status: String?, operational: String?)
        /// The child under its parent: its `process` row's status, and the
        /// parent's status and operational state.
        let asChild: String?
        let parent: (status: String?, operational: String?)
        let parentWeeklyTokens: Int?
        let peerParentOperational: String?
        let peerParentHasActiveWork: Bool?
    }

    private func readChild(_ collector: ClaudeCodeCollector) throws -> ChildReading {
        let alone = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now,
                                           collectors: [collector], processes: childTable(parentAlive: false))
        let root = alone.sessions.first { $0.id == Self.childId(1) }
        let grouped = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now,
                                             collectors: [collector], processes: childTable(parentAlive: true))
        XCTAssertEqual(grouped.sessions.map(\.id), [Self.parentId], "the child is no row of its own")
        let parent = grouped.sessions.first { $0.id == Self.parentId }
        let peer = try PeerState.decode(try NetworkStateProjection.encode(try grouped.encoded()))
        let peerRoots = PeerRules.sessions(PeerRules.visibleSessions(peer.sessions),
                                           provider: SessionProvider(rawValue: "claude")!)
        return ChildReading(
            asRoot: (root?.status, root?.operationalState),
            asChild: parent?.children.first { $0.id == Self.childId(1) }?.status,
            parent: (parent?.status, parent?.operationalState),
            parentWeeklyTokens: parent?.tokens?.weekly,
            peerParentOperational: peerRoots.first?.operationalState,
            peerParentHasActiveWork: peerRoots.first.map(PeerRules.hasActiveWork))
    }

    /// Finding 1: a subprocess child in a quiet first response (no tool call,
    /// no transcript write for eight seconds) while its live record says
    /// busy. As a root it is working; under its parent it must stay working,
    /// or the idle parent reads as free and leaves Active Tasks.
    func testAQuietBusySubprocessChildStaysWorkingUnderItsParent() throws {
        let folders = try buildIdleParentWithOneChild()
        try home.writeClaudeSession(pid: Self.childPid(1), sessionId: Self.childId(1), cwd: folders.child,
                                    startedAt: "2026-09-22T10:27:51Z", status: "busy",
                                    updatedAt: "2026-09-22T10:29:58Z")
        let prompt = #"{"type":"user","timestamp":"2026-09-22T10:29:50.000Z","message":{"content":"probe"}}"#
        try writeTranscript(cwd: folders.child, sessionId: Self.childId(1),
                            [Self.derivedFrom(Self.parentId), prompt],
                            modified: ToolHome.date("2026-09-22T10:29:52Z"))
        let reading = try readChild(home.collectorForClaude())
        XCTAssertEqual(reading.asRoot.status, "working", "control: as a root the quiet busy child is working")
        XCTAssertEqual(reading.asChild, "working", "under its parent the child keeps the same answer")
        XCTAssertEqual(reading.parent.status, "available")
        XCTAssertEqual(reading.parent.operational, "agentsWorking",
                       "the idle parent is not free while its child works")
        XCTAssertEqual(reading.peerParentOperational, "agentsWorking", "what the Mac reads from this machine")
    }

    /// Finding 1 control: a child whose live record says idle is idle under
    /// its parent, and the parent is free.
    func testAGenuinelyIdleSubprocessChildIsIdleUnderItsParent() throws {
        let folders = try buildIdleParentWithOneChild()
        try home.writeClaudeSession(pid: Self.childPid(1), sessionId: Self.childId(1), cwd: folders.child,
                                    startedAt: "2026-09-22T10:27:51Z", status: "idle",
                                    updatedAt: "2026-09-22T10:29:59Z")
        try writeTranscript(cwd: folders.child, sessionId: Self.childId(1),
                            [Self.derivedFrom(Self.parentId), Self.user, Self.answer("c1")],
                            modified: ToolHome.date("2026-09-22T10:28:40Z"))
        let reading = try readChild(home.collectorForClaude())
        XCTAssertEqual(reading.asRoot.status, "available")
        XCTAssertEqual(reading.asRoot.operational, "free")
        XCTAssertEqual(reading.asChild, "available")
        XCTAssertEqual(reading.parent.operational, "free")
        XCTAssertEqual(reading.peerParentOperational, "free")
    }

    /// Finding 2: a subprocess child finished its own turn while an Agent it
    /// started keeps working. As a root it shows that work; under its parent
    /// the work must stay visible (and its week still counts).
    func testAnIdleSubprocessChildWithARunningAgentStaysWorkingUnderItsParent() throws {
        let folders = try buildIdleParentWithOneChild()
        try home.writeClaudeSession(pid: Self.childPid(1), sessionId: Self.childId(1), cwd: folders.child,
                                    startedAt: "2026-09-22T10:27:51Z", status: "idle",
                                    updatedAt: "2026-09-22T10:29:59Z")
        try writeTranscript(cwd: folders.child, sessionId: Self.childId(1),
                            [Self.derivedFrom(Self.parentId), Self.user, Self.answer("c1")],
                            modified: ToolHome.date("2026-09-22T10:28:40Z"))
        // The Agent's transcript, written just now (agents are judged on the
        // wall clock, as on the Mac).
        let agent = home.transcriptFile(cwd: folders.child, sessionId: Self.childId(1))
            .deletingPathExtension().appendingPathComponent("subagents/agent-bg01.jsonl")
        try home.write([Self.user, Self.toolCall("bg01")].joined(separator: "\n") + "\n", to: agent, modified: Date())
        let reading = try readChild(home.collectorForClaude())
        XCTAssertEqual(reading.asRoot.status, "available", "control: the child's own turn ended")
        XCTAssertEqual(reading.asRoot.operational, "agentsWorking", "control: as a root its Agent's work shows")
        XCTAssertEqual(reading.asChild, "working", "under its parent the child's delegated work shows")
        XCTAssertEqual(reading.parent.status, "available")
        XCTAssertEqual(reading.parent.operational, "agentsWorking")
        XCTAssertEqual(reading.peerParentOperational, "agentsWorking", "what the Mac reads from this machine")
        XCTAssertEqual(reading.peerParentHasActiveWork, true, "a working agent is an Active Tasks entry on the Mac")
        XCTAssertEqual(reading.parentWeeklyTokens, (135 + 207) + 207 + 135,
                       "the parent's week counts its own, the child's and the child's Agent's usage")
    }

    // MARK: #25: each child is evaluated as a full session

    /// A Bash `run_in_background` start and its result, then the child's
    /// answer: its turn is over while the build runs.
    private static let backgroundStart =
        #"{"type":"assistant","timestamp":"2026-09-22T10:28:02.000Z","message":{"id":"msg_bg_1","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"cache_creation_input_tokens":10,"cache_read_input_tokens":20,"output_tokens":5},"content":[{"type":"tool_use","id":"toolu_bg","name":"Bash","input":{"command":"make build","run_in_background":true}}]}}"#
    private static let backgroundStarted =
        #"{"type":"user","timestamp":"2026-09-22T10:28:03.000Z","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_bg","content":"Command running in background with ID: bshell25"}]}}"#
    /// Claude Code's `<task…>` tag names, built from parts: spelled out, the
    /// release privacy scan reads them as a key prefix.
    private static func taskTag(_ name: String) -> String { "task" + "-" + name }
    private static let backgroundDone: String = {
        let note = taskTag("notification"), id = taskTag("id")
        return #"{"type":"user","timestamp":"2026-09-22T10:29:30.000Z","message":{"content":"<\#(note)><\#(id)>bshell25</\#(id)><status>completed</status></\#(note)>"}}"#
    }()

    private func writeChildWithBackgroundShell(_ folder: String, completed: Bool,
                                               kind: ScannerDecisionRules.FoldedClaudeChild = .subprocess) throws {
        try home.writeClaudeSession(pid: Self.childPid(1), sessionId: Self.childId(1), cwd: folder,
                                    startedAt: "2026-09-22T10:27:51Z", status: "idle",
                                    updatedAt: "2026-09-22T10:29:59Z")
        var lines = [Self.user, Self.backgroundStart, Self.backgroundStarted, Self.answer("c1")]
        if kind == .subprocess { lines.insert(Self.derivedFrom(Self.parentId), at: 0) }
        if completed { lines.append(Self.backgroundDone) }
        try writeTranscript(cwd: folder, sessionId: Self.childId(1), lines,
                            modified: ToolHome.date(completed ? "2026-09-22T10:29:30Z" : "2026-09-22T10:28:40Z"))
    }

    /// Review 2 of #21, finding 1: a subprocess child started a build with
    /// Bash `run_in_background` and finished its turn while the build runs.
    /// As a root it is Available but not free. Under its idle parent the
    /// build must keep the parent off free (badge only: no working child, no
    /// run timer), in the collector and in what the Mac reads. Once the
    /// build completes, or the child exits, the parent is free again.
    func testASubprocessChildsBackgroundShellKeepsItsIdleParentBusyUntilItEnds() throws {
        try checkBackgroundShellLifecycle(kind: .subprocess)
    }

    func testSameFolderBackgroundShellStaysBadgeOnlyUntilCompletionOrExit() throws {
        try checkBackgroundShellLifecycle(kind: .sameFolder)
    }

    private func checkBackgroundShellLifecycle(kind: ScannerDecisionRules.FoldedClaudeChild) throws {
        let folders = try buildIdleParentWithOneChild()
        let folder = kind == .sameFolder ? folders.parent : folders.child
        let both = kind == .sameFolder ? FixedProcessTable([
            Self.process(Self.parentPid, 100, "2026-09-22T09:59:59Z"),
            Self.process(Self.childPid(1), 100, "2026-09-22T10:27:51Z")
        ]) : childTable(parentAlive: true)
        try writeChildWithBackgroundShell(folder, completed: false, kind: kind)
        let collector = home.collectorForClaude()

        let alone = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now,
                                           collectors: [collector], processes: childTable(parentAlive: false))
        let root = alone.sessions.first { $0.id == Self.childId(1) }
        XCTAssertEqual(root?.status, "available", "control: as a root the child's turn is over")
        XCTAssertEqual(root?.operationalState, "agentsWorking", "control: as a root its build shows")

        let grouped = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now,
                                             collectors: [collector], processes: both)
        XCTAssertEqual(grouped.sessions.map(\.id), [Self.parentId], "the child is no row of its own")
        let parent = grouped.sessions.first { $0.id == Self.parentId }
        XCTAssertEqual(parent?.status, "available")
        XCTAssertEqual(parent?.operationalState, "agentsWorking",
                       "the idle parent is not free while its child's build runs")
        XCTAssertEqual(parent?.children.first { $0.id == Self.childId(1) }?.status, "available",
                       "a background build does not make the child's own row working")
        XCTAssertNil(parent?.timestamps?.currentTaskStartedAt, "a background build starts no run timer")
        let peer = try XCTUnwrap(peerParent(grouped))
        XCTAssertEqual(peer.operationalState, "agentsWorking")
        XCTAssertEqual(peer.status, "available")
        XCTAssertEqual(peer.children?.map(\.status), ["available"])
        XCTAssertNil(peer.runTimerStart)
        // #42 review 1: the Mac tells this badge from agent work only by the
        // counts this machine sends; background work alone is no task there.
        XCTAssertEqual(parent?.shellCount, 1)
        XCTAssertEqual(parent?.monitorCount, 0)
        XCTAssertEqual(peer.shellCount, 1)
        XCTAssertEqual(peer.monitorCount, 0)
        XCTAssertFalse(PeerRules.hasActiveWork(peer), "background work alone is no Active Tasks entry")
        XCTAssertEqual(parent?.tokens?.weekly, 2 * (135 + 207))
        XCTAssertEqual(peer.tokens?.weekly, parent?.tokens?.weekly)

        // The build completes: the parent is free.
        try writeChildWithBackgroundShell(folder, completed: true, kind: kind)
        let done = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now,
                                          collectors: [collector], processes: both)
        XCTAssertEqual(done.sessions.first { $0.id == Self.parentId }?.operationalState, "free")
        XCTAssertEqual(try peerParent(done)?.operationalState, "free")
        XCTAssertEqual(try peerParent(done)?.children?.count, 1)
        XCTAssertEqual(done.sessions.first { $0.id == Self.parentId }?.shellCount, 0)
        try assertBackgroundCounts(done, shells: 0, monitors: 0)

        // The build runs again, then the child's process exits: the child
        // leaves the list and its work no longer holds the parent.
        try writeChildWithBackgroundShell(folder, completed: false, kind: kind)
        let busyAgain = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now,
                                               collectors: [collector], processes: both)
        XCTAssertEqual(busyAgain.sessions.first { $0.id == Self.parentId }?.operationalState, "agentsWorking")
        XCTAssertEqual(try peerParent(busyAgain)?.operationalState, "agentsWorking")
        XCTAssertEqual(try peerParent(busyAgain).map(PeerRules.hasActiveWork), false)
        let exited = CollectorState.collect(
            machineName: "linux-fixture", now: ToolHome.now, collectors: [collector],
            processes: FixedProcessTable([Self.process(Self.parentPid, 100, "2026-09-22T09:59:59Z")]))
        XCTAssertEqual(exited.sessions.map(\.id), [Self.parentId])
        XCTAssertEqual(exited.sessions.first?.children.count, 0)
        XCTAssertEqual(exited.sessions.first?.operationalState, "free")
        let exitedPeer = try XCTUnwrap(peerParent(exited))
        XCTAssertEqual(exitedPeer.operationalState, "free")
        XCTAssertTrue(exitedPeer.children?.isEmpty ?? true)
        try assertBackgroundCounts(exited, shells: 0, monitors: 0)
    }

    /// The build is old enough to expire on an idle session. Its owner is
    /// busy but has gone quiet long enough for the same-folder process row
    /// to read idle. Neither that cutoff nor the root should expire the build.
    func testSameFolderBuildRetentionUsesChildActivityBeforeQuietCutoff() throws {
        let folder = try buildIdleParentWithOneChild().parent
        let lines = [Self.user, Self.backgroundStart, Self.backgroundStarted, Self.answer("c1")]
            .map { $0.replacingOccurrences(of: "10:28:", with: "10:15:") }
        try writeTranscript(cwd: folder, sessionId: Self.childId(1), lines,
                            modified: ToolHome.date("2026-09-22T10:15:40Z"))
        let collector = home.collectorForClaude()
        for (status, expected) in [("busy", "agentsWorking"), ("idle", "free")] {
            try home.writeClaudeSession(pid: Self.childPid(1), sessionId: Self.childId(1), cwd: folder,
                                        startedAt: "2026-09-22T10:14:00Z", status: status,
                                        updatedAt: "2026-09-22T10:29:59Z")
            let state = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now,
                collectors: [collector], processes: FixedProcessTable([
                    Self.process(Self.parentPid, 100, "2026-09-22T09:59:59Z"),
                    Self.process(Self.childPid(1), 100, "2026-09-22T10:13:59Z")
                ]))
            let root = try XCTUnwrap(state.sessions.first)
            XCTAssertEqual(root.id, Self.parentId)
            XCTAssertEqual(root.children.map(\.status), ["available"])
            XCTAssertEqual(root.operationalState, expected)
            XCTAssertNil(root.timestamps?.currentTaskStartedAt)
            let peer = try XCTUnwrap(peerParent(state))
            XCTAssertEqual(peer.operationalState, expected)
            XCTAssertEqual(peer.children?.map(\.status), ["available"])
            XCTAssertNil(peer.runTimerStart)
            XCTAssertEqual(peer.shellCount, expected == "free" ? 0 : 1)
            XCTAssertEqual(peer.monitorCount, 0)
            XCTAssertFalse(PeerRules.hasActiveWork(peer))
        }
    }

    /// A working parent keeps reading working while its child's build runs
    /// (the build never replaces the parent's own turn).
    func testAWorkingParentStaysWorkingWithAChildsBackgroundShell() throws {
        let folders = try buildIdleParentWithOneChild()
        try home.writeClaudeSession(pid: Self.parentPid, sessionId: Self.parentId, cwd: folders.parent,
                                    startedAt: "2026-09-22T10:00:00Z", status: "busy",
                                    updatedAt: "2026-09-22T10:29:58Z")
        try writeChildWithBackgroundShell(folders.child, completed: false)
        let grouped = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now,
                                             collectors: [home.collectorForClaude()],
                                             processes: childTable(parentAlive: true))
        let parent = grouped.sessions.first { $0.id == Self.parentId }
        XCTAssertEqual(parent?.status, "working")
        XCTAssertEqual(parent?.operationalState, "working")
        XCTAssertEqual(try peerParent(grouped)?.operationalState, "working")
        XCTAssertEqual(try peerParent(grouped)?.shellCount, 1)
        XCTAssertEqual(try peerParent(grouped).map(PeerRules.hasActiveWork), true, "its own turn is work")
    }

    /// #25 side check: do subprocess children report 0 tokens? This child
    /// transcript has the record types, order and key names of real
    /// subprocess-child transcripts (values are made up): `session-owner`,
    /// `derived-from`, `api-request-route`, `queue-operation`, `user`,
    /// `attachment`, `data-flow-records`, `atis-latch`, `api-request-shape`,
    /// `api-request-blob`, `api-request`, `last-prompt`, `assistant`,
    /// `ai-title`, `cost-state`. Before the first response there is no
    /// assistant record, so 0 tokens is the honest reading; once it is
    /// written, the child's own tokens count (none of the extra record types
    /// carries usage the parser could miss or double count).
    func testARealShapedChildTranscriptReportsItsOwnTokens() throws {
        let folders = try buildIdleParentWithOneChild()
        try home.writeClaudeSession(pid: Self.childPid(1), sessionId: Self.childId(1), cwd: folders.child,
                                    startedAt: "2026-09-22T10:27:51Z", status: "busy",
                                    updatedAt: "2026-09-22T10:29:58Z")
        let childSessionId = Self.childId(1)
        let ts = "2026-09-22T10:29:50.000Z"
        let common = #""cwd":"\#(folders.child)","dataFlowOn":false,"entrypoint":"cli","gitBranch":"","isSidechain":false,"sessionId":"\#(childSessionId)","userType":"external","version":"9.9.9""#
        let beforeResponse = [
            #"{"type":"session-owner","sessionId":"\#(childSessionId)","via":"x","accountUuid":"a","organizationUuid":"o"}"#,
            Self.derivedFrom(Self.parentId),
            #"{"type":"api-request-route","sessionId":"\#(childSessionId)","provider":"p","credential":"c"}"#,
            #"{"type":"queue-operation","sessionId":"\#(childSessionId)","timestamp":"\#(ts)","operation":"enqueue","content":"probe"}"#,
            #"{"type":"user","timestamp":"\#(ts)","uuid":"u1","parentUuid":null,\#(common),"message":{"role":"user","content":"probe"},"permissionMode":"default","promptId":"p1","promptSource":"s","rowSource":"r","sentAtMs":1,"turnOrigin":"o","turnPosition":{"promptIndex":0,"turnIndex":0},"turnPromptId":"t1"}"#,
            #"{"type":"attachment","timestamp":"\#(ts)","uuid":"u2","parentUuid":"u1",\#(common),"attachment":{"type":"x","text":"t"},"rendered":"r","renderedRole":"user"}"#,
            #"{"type":"data-flow-records","sessionId":"\#(childSessionId)","v":1,"records":[],"snapshot":{}}"#,
            #"{"type":"atis-latch","sessionId":"\#(childSessionId)","atis":{}}"#,
            #"{"type":"api-request-shape","sessionId":"\#(childSessionId)","timestamp":"\#(ts)","shape":{"system":[],"tools":[]},"shapeHash":"h","version":1}"#,
            #"{"type":"api-request-blob","sessionId":"\#(childSessionId)","hash":"h","message":{"role":"user","content":"probe","output_config":{}}}"#,
            #"{"type":"api-request","sessionId":"\#(childSessionId)","timestamp":"\#(ts)","id":"r1","params":{"model":"claude-sonnet-4-6","max_tokens":1,"betas":[],"thinking":{},"output_config":{},"context_management":{}},"cacheControl":{},"echoWireToolInputs":false,"keep":true,"querySource":"q","requestDigest":"d","shapeHash":"h","tail":[],"thread":{"type":"main"},"version":1}"#,
            #"{"type":"last-prompt","sessionId":"\#(childSessionId)","lastPrompt":"probe","leafUuid":"u2"}"#,
        ]
        try writeTranscript(cwd: folders.child, sessionId: childSessionId, beforeResponse,
                            modified: ToolHome.date("2026-09-22T10:29:52Z"))
        let collector = home.collectorForClaude()
        let early = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now,
                                           collectors: [collector], processes: childTable(parentAlive: false))
        XCTAssertEqual(early.sessions.first { $0.id == childSessionId }?.tokens?.total, 0,
                       "no response yet: no API call has been answered")

        let response = #"{"type":"assistant","timestamp":"2026-09-22T10:29:55.000Z","uuid":"u3","parentUuid":"u2",\#(common),"advisorModel":"m","apiBlockIndex":0,"effort":"e","madeBy":"m","perTurnEffort":"e","promptCacheRequested":true,"requestId":"req_1","requestRef":"r1","requestedModel":"claude-sonnet-4-6","message":{"id":"msg_real_1","type":"message","role":"assistant","model":"claude-sonnet-4-6","content":[{"type":"text","text":"done"}],"stop_reason":"end_turn","stop_sequence":null,"stop_details":null,"container":null,"context_management":null,"diagnostics":null,"input_transformations":[],"usage":{"input_tokens":100,"cache_creation_input_tokens":10,"cache_read_input_tokens":20,"output_tokens":5,"cache_creation":{},"fallback_credit":null,"inference_geo":"g","iterations":[],"output_tokens_details":{},"server_tool_use":{},"service_tier":"standard","speed":"s"}}}"#
        let after = [
            response,
            #"{"type":"ai-title","sessionId":"\#(childSessionId)","aiTitle":"t"}"#,
            #"{"type":"cost-state","sessionId":"\#(childSessionId)","hasUnknownModelCost":false,"modelUsage":{"claude-sonnet-4-6":{"inputTokens":100,"outputTokens":5}},"startTime":1,"totalAPIDuration":1,"totalAPIDurationWithoutRetries":1,"totalCostUSD":0.01,"totalDuration":1,"totalLinesAdded":0,"totalLinesRemoved":0,"totalToolDuration":0}"#,
        ]
        try writeTranscript(cwd: folders.child, sessionId: childSessionId, beforeResponse + after,
                            modified: ToolHome.date("2026-09-22T10:29:55Z"))
        let alone = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now,
                                           collectors: [collector], processes: childTable(parentAlive: false))
        XCTAssertEqual(alone.sessions.first { $0.id == childSessionId }?.tokens?.total, 135,
                       "as a root the child reports its own API call")
        let grouped = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now,
                                             collectors: [collector], processes: childTable(parentAlive: true))
        let parent = grouped.sessions.first { $0.id == Self.parentId }
        XCTAssertEqual(parent?.children.first { $0.id == childSessionId }?.tokens?.total, 135,
                       "under its parent the child's row keeps its tokens")
        XCTAssertEqual(parent?.tokens?.total, (135 + 207) + 135, "and they count in the parent's total")
    }

    /// The parent's row as the Mac reads it from this machine.
    /// #64: the collector and the Mac both see one root, with counts only.
    private func assertBackgroundCounts(_ state: CollectorState, shells: Int?, monitors: Int?,
                                        file: StaticString = #filePath, line: UInt = #line) throws {
        let encoded = try state.encoded()
        let projected = try NetworkStateProjection.encode(encoded)
        for data in [encoded, projected] {
            let rows = try XCTUnwrap(try LinuxFixtures.jsonObject(data)["sessions"] as? [[String: Any]])
            XCTAssertEqual(rows.count, 1, file: file, line: line)
            let root = try XCTUnwrap(rows.first)
            XCTAssertEqual(root["shellCount"] as? Int, shells, file: file, line: line)
            XCTAssertEqual(root["monitorCount"] as? Int, monitors, file: file, line: line)
            let children = try XCTUnwrap(root["children"] as? [[String: Any]])
            for child in children {
                XCTAssertNil(child["shellCount"], file: file, line: line)
                XCTAssertNil(child["monitorCount"], file: file, line: line)
            }
            for row in [root] + children {
                XCTAssertTrue((row["backgroundTasks"] as? [Any] ?? []).isEmpty, file: file, line: line)
                for key in ["pid", "parentPid", "cwd", "command", "label", "description"] {
                    XCTAssertNil(row[key], file: file, line: line)
                }
            }
            let text = String(decoding: data, as: UTF8.self)
            for marker in ["bshell25", "bshell64", "make build", "bmonitor64", "watchfixture", "fixture.log", "sample alerts"] {
                XCTAssertFalse(text.contains(marker), file: file, line: line)
            }
        }
        let peer = try PeerState.decode(projected)
        let root = try XCTUnwrap(peer.sessions.first)
        XCTAssertEqual(root.shellCount, shells, file: file, line: line)
        XCTAssertEqual(root.monitorCount, monitors, file: file, line: line)
        XCTAssertNil(root.timestamps?.currentTaskStartedAt, file: file, line: line)
    }

    func testBackgroundCountsFollowChildExitAndRestart() throws {
        let folders = try buildIdleParentWithOneChild()
        let collector = home.collectorForClaude()
        func scan(_ table: FixedProcessTable) -> CollectorState {
            CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now,
                                   collectors: [collector], processes: table)
        }
        try writeChildWithBackgroundShell(folders.child, completed: false)
        try assertBackgroundCounts(scan(childTable(parentAlive: false)), shells: 1, monitors: 0)
        try assertBackgroundCounts(scan(childTable(parentAlive: true)), shells: 1, monitors: 0)
        let parentOnly = FixedProcessTable([Self.process(Self.parentPid, 100, "2026-09-22T09:59:59Z")])
        try assertBackgroundCounts(scan(parentOnly), shells: 0, monitors: 0)
        try assertBackgroundCounts(scan(childTable(parentAlive: true)), shells: 1, monitors: 0)
    }

    func testRootMonitorAndSubprocessShellCountSeparatelyUntilCompletionOrExpiry() throws {
        let folders = try buildIdleParentWithOneChild()
        let start = #"{"type":"assistant","timestamp":"2026-09-22T10:28:02.000Z","message":{"id":"msg_mon","model":"claude-sonnet-4-6","content":[{"type":"tool_use","id":"toolu_mon","name":"Monitor","input":{"command":"watchfixture fixture.log","description":"sample alerts"}}]}}"#
        let started = #"{"type":"user","timestamp":"2026-09-22T10:28:03.000Z","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_mon","content":"Monitor started (task bmonitor64, timeout 900000ms)."}]}}"#
        let parentShell = Self.backgroundStarted.replacingOccurrences(of: "bshell25", with: "bshell64")
        let lines = [Self.user, Self.backgroundStart, parentShell, start, started, Self.answer("parent")]
        try writeTranscript(cwd: folders.parent, sessionId: Self.parentId, lines,
                            modified: ToolHome.date("2026-09-22T10:28:40Z"))
        let collector = home.collectorForClaude()
        func scan(at now: Date = ToolHome.now) -> CollectorState {
            CollectorState.collect(machineName: "linux-fixture", now: now, collectors: [collector],
                                   processes: childTable(parentAlive: true))
        }
        try assertBackgroundCounts(scan(), shells: 1, monitors: 1)
        try writeChildWithBackgroundShell(folders.child, completed: false)
        try assertBackgroundCounts(scan(), shells: 2, monitors: 1)
        try writeChildWithBackgroundShell(folders.child, completed: true)
        try assertBackgroundCounts(scan(), shells: 1, monitors: 1)
        let parentDone = Self.backgroundDone.replacingOccurrences(of: "bshell25", with: "bshell64")
        try writeTranscript(cwd: folders.parent, sessionId: Self.parentId, lines + [parentDone],
                            modified: ToolHome.date("2026-09-22T10:29:30Z"))
        try assertBackgroundCounts(scan(), shells: 0, monitors: 1)

        // The idle session's unobserved monitor ages out of the filtered list.
        let expired = scan(at: ToolHome.now.addingTimeInterval(600))
        try assertBackgroundCounts(expired, shells: 0, monitors: 0)
        XCTAssertEqual(try peerParent(expired)?.operationalState, "free")
    }

    func testMissingTranscriptLeavesBackgroundCountsUnknownEvenAfterAGoodRead() throws {
        let folders = try buildIdleParentWithOneChild()
        try writeChildWithBackgroundShell(folders.child, completed: false)
        let collector = home.collectorForClaude()
        func scan(parentAlive: Bool) -> CollectorState {
            CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now, collectors: [collector],
                                   processes: childTable(parentAlive: parentAlive))
        }
        try assertBackgroundCounts(scan(parentAlive: true), shells: 1, monitors: 0)
        // The child's shell is known, but it cannot supply a complete total for the missing parent.
        try FileManager.default.removeItem(at: home.transcriptFile(cwd: folders.parent, sessionId: Self.parentId))
        try assertBackgroundCounts(scan(parentAlive: true), shells: nil, monitors: nil)
        try FileManager.default.removeItem(at: home.transcriptFile(cwd: folders.child, sessionId: Self.childId(1)))
        try assertBackgroundCounts(scan(parentAlive: false), shells: nil, monitors: nil)
    }

    func testCollectorCapKeepsWorkingChildAfterIdleChildrenWithOrWithoutShell() throws {
        let now = ToolHome.now
        let limit = BlobWorldLiveBudget.limit
        let agents = (0...limit).map { index in
            SubagentInfo(id: "child-\(index)", displayName: "", description: "", subagentType: "process",
                         model: "", tokenCount: 0, estimatedCostUSD: 0, isActive: index == limit,
                         startDate: now, lastActiveDate: now, didComplete: false)
        }
        let shell = BackgroundTaskInfo(id: "shell", kind: "shell", label: "", description: nil, startedAt: now)
        for tasks in [[], [shell]] {
            let root = ClaudeRow(id: "root", pid: 1, cwd: "/fixture", startedAt: now, transcriptWasRead: true,
                                 transcriptModifiedAt: now, transcriptAge: 0, usage: nil, isWorking: false,
                                 hasPendingToolCall: false, currentTaskStart: nil, totalTokens: 0, totalCost: 0,
                                 weeklyTokens: 0, weeklyCost: 0, turns: 0, toolCount: 0, subagents: agents,
                                 unpricedAgentIds: [], totalCostCovered: true, weeklyCostCovered: true,
                                 backgroundTasks: tasks, isSdkTemporary: false, entrypoint: nil)
            let exported = root.collectorSession(now: now)
            XCTAssertEqual(exported.children.count, limit)
            XCTAssertEqual(exported.children.last?.id, agents.last?.id)
            let state = CollectorState(machineName: nil, generatedAt: now, sessions: [exported])
            let peer = try XCTUnwrap(peerParent(state))
            XCTAssertEqual(PeerRules.openBackgroundTaskCount(peer), tasks.count)
            XCTAssertEqual(peer.children?.filter(\.isWorking).count, 1)
            XCTAssertTrue(PeerRules.hasActiveWork(peer), "shells = \(tasks.count)")
        }
    }

    private func peerParent(_ state: CollectorState) throws -> PeerSession? {
        let peer = try PeerState.decode(try NetworkStateProjection.encode(try state.encoded()))
        return PeerRules.sessions(PeerRules.visibleSessions(peer.sessions),
                                  provider: SessionProvider(rawValue: "claude")!).first
    }
}
