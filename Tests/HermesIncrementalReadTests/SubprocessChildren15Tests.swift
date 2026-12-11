import Foundation
import XCTest
import ClaudeVisualizerCore

/// #15: a Claude Code session ran a script that started Claude Code about ten
/// times as a subprocess, each in a fresh temporary folder. Every child was
/// listed as its own Claude Code session (a row, a count, Recent Events) and
/// stayed as an Available row. Each child's transcript names its parent in a
/// `derived-from` record (`via: "subprocess"`); its live record cannot tell it
/// apart (`kind: "interactive"`, the parent's entrypoint). These tests pin the
/// Core rule the Mac scanner and the Linux collector share, the parser's
/// reading of the record, and what the Mac's event, notification and count
/// rules see when the scanner lists such children under their parent.
/// Synthetic data only.
final class SubprocessChildren15Tests: XCTestCase {
    private static let parent = "a1b2c3d4-0000-4000-8000-0000000015a0"
    private static func child(_ n: Int) -> String { String(format: "a1b2c3d4-0000-4000-8000-0000000015%02d", n) }

    private static func record(_ sessions: [[String: Any]]) -> [String: Any] {
        ["type": "derived-from", "v": 1, "sessionId": "x", "sessions": sessions]
    }

    // MARK: The record

    func testOnlyAClaudeCodeSessionThatStartedItAsASubprocessIsAParent() {
        let read = SubprocessChildRules.parentSessionId(derivedFrom:)
        XCTAssertEqual(read(Self.record([["type": "claude_code_session", "id": Self.parent, "via": "subprocess"]])),
                       Self.parent)
        XCTAssertNil(read(Self.record([["type": "claude_code_session", "id": Self.parent, "via": "launch"]])),
                     "a session launched by another one is its own session")
        XCTAssertNil(read(Self.record([["type": "claude_code_session", "id": Self.parent, "via": "clear"]])),
                     "a session continued after /clear is its own session")
        XCTAssertNil(read(Self.record([["type": "unknown", "id": NSNull(), "via": "subprocess"]])),
                     "a subprocess whose parent is unknown names no parent")
        XCTAssertNil(read(Self.record([["type": "claude_code_session", "id": "  ", "via": "subprocess"]])))
        XCTAssertNil(read(Self.record([])))
        XCTAssertNil(read(["type": "custom-title", "sessions": [["type": "claude_code_session", "id": Self.parent,
                                                                 "via": "subprocess"]]]),
                     "only a derived-from record counts")
        XCTAssertEqual(read(Self.record([
            ["type": "claude_code_session", "id": "launcher", "via": "launch"],
            ["type": "claude_code_session", "id": Self.parent, "via": "subprocess"],
        ])), Self.parent, "the subprocess entry wins over a launch entry in the same list")
    }

    func testTheParserReadsTheNewestRecordAndKeepsItAcrossClear() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("child.jsonl").path
        let derived = #"{"type":"derived-from","v":1,"sessionId":"c","sessions":[{"type":"claude_code_session","id":"\#(Self.parent)","via":"subprocess"}]}"#
        try write([derived, Self.userLine, Self.assistantLine(id: "msg_1")], to: path)
        let state = IncrementalParserState()
        ConversationParser.parseIncremental(from: path, into: state)
        XCTAssertEqual(state.subprocessParentSessionId, Self.parent)
        XCTAssertEqual(state.cumulativeTokens, 135, "the child's own API calls are its tokens")
        XCTAssertEqual(state.latestUsage?.model, "claude-sonnet-4-6")

        // `/clear` keeps how the process started.
        let clear = #"{"type":"user","timestamp":"2026-09-22T10:01:00.000Z","message":{"content":"<command-name>/clear</command-name>"}}"#
        try append([clear], to: path)
        ConversationParser.parseIncremental(from: path, into: state)
        XCTAssertEqual(state.subprocessParentSessionId, Self.parent)

        // A newer record replaces the older one (it holds the whole list).
        let launchedOnly = #"{"type":"derived-from","v":1,"sessionId":"c","sessions":[{"type":"claude_code_session","id":"other","via":"launch"}]}"#
        try append([launchedOnly], to: path)
        ConversationParser.parseIncremental(from: path, into: state)
        XCTAssertNil(state.subprocessParentSessionId)

        state.reset()
        XCTAssertNil(state.subprocessParentSessionId)
    }

    func testASessionWithoutTheRecordHasNoParentWhateverItsFolder() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("tmpk3v9q2xw.jsonl").path
        try write([Self.userLine, Self.assistantLine(id: "msg_1")], to: path)
        let state = IncrementalParserState()
        ConversationParser.parseIncremental(from: path, into: state)
        XCTAssertNil(state.subprocessParentSessionId)
        XCTAssertEqual(state.cumulativeTokens, 135)
    }

    // MARK: Who is listed under whom

    func testTenChildrenGoUnderTheirListedParentAndAnUnlistedParentKeepsAChildARoot() {
        var runs = [SubprocessChildRules.Run(id: Self.parent, parentSessionId: nil)]
        runs += (1...10).map { SubprocessChildRules.Run(id: Self.child($0), parentSessionId: Self.parent) }
        runs.append(.init(id: "orphan", parentSessionId: "a-session-that-is-not-listed"))
        runs.append(.init(id: "tmp-named-real-session", parentSessionId: nil))
        let owners = SubprocessChildRules.owners(runs)
        XCTAssertEqual(owners.count, 10)
        for n in 1...10 { XCTAssertEqual(owners[Self.child(n)], Self.parent) }
        XCTAssertNil(owners["orphan"], "a child whose parent is not listed stays a normal session")
        XCTAssertNil(owners["tmp-named-real-session"])
        XCTAssertNil(owners[Self.parent])
    }

    func testChainsAliasesSelfAndLoops() {
        // A grandchild goes under the first ancestor that is not a child.
        XCTAssertEqual(SubprocessChildRules.owners([
            .init(id: "root", parentSessionId: nil),
            .init(id: "kid", parentSessionId: "root"),
            .init(id: "grandkid", parentSessionId: "kid"),
        ]), ["kid": "root", "grandkid": "root"])
        // The record may name the parent's earlier session id (its live
        // record's, before `/clear` rotated the row onto a newer transcript).
        XCTAssertEqual(SubprocessChildRules.owners([
            .init(id: "root-now", knownAs: ["root-before"], parentSessionId: nil),
            .init(id: "kid", parentSessionId: "root-before"),
        ]), ["kid": "root-now"])
        // A row's own id wins over another row's alias.
        XCTAssertEqual(SubprocessChildRules.owners([
            .init(id: "a", parentSessionId: nil),
            .init(id: "b", knownAs: ["a"], parentSessionId: nil),
            .init(id: "kid", parentSessionId: "a"),
        ]), ["kid": "a"])
        XCTAssertEqual(SubprocessChildRules.owners([.init(id: "self", parentSessionId: "self")]), [:])
        XCTAssertEqual(SubprocessChildRules.owners([
            .init(id: "x", parentSessionId: "y"),
            .init(id: "y", parentSessionId: "x"),
            .init(id: "z", parentSessionId: "x"),
        ]), [:], "a loop has no root: every run in it stays listed")
    }

    func testChildNamesContinueTheParentsHeadlessNumbering() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let names = SubprocessChildRules.childNames([
            (id: "late", pid: 3, startedAt: start.addingTimeInterval(2)),
            (id: "early", pid: 2, startedAt: start),
        ], after: 1)
        XCTAssertEqual(names, ["early": "Headless agent 2", "late": "Headless agent 3"])
    }

    // MARK: What the Mac's rules see

    /// The scanner's roots per scan: the parent, a real session in a
    /// temporary folder without a record, a child whose parent is not
    /// listed, and (while they live) ten children, working then idle.
    private struct Scan {
        let runs: [(id: String, folder: String, parent: String?, working: Bool)]
    }

    private func roots(_ scan: Scan, rule: ([SubprocessChildRules.Run]) -> [String: String])
        -> [(id: String, folder: String, working: Bool)] {
        let owners = rule(scan.runs.map { .init(id: $0.id, parentSessionId: $0.parent) })
        return scan.runs.filter { owners[$0.id] == nil }.map { ($0.id, $0.folder, $0.working) }
    }

    private struct Replay {
        var events: [RecentSessionEvent] = []
        var notifications: [NotificationDecisionRules.Candidate] = []
        var totals: [Int] = []
        var ready: [Int] = []
        var rowNames: [[String]] = []
    }

    private func replay(rule: ([SubprocessChildRules.Run]) -> [String: String]) -> Replay {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let temp = "/" + "tmp"
        func scan(childrenAlive: Bool, childrenWorking: Bool) -> Scan {
            var runs: [(id: String, folder: String, parent: String?, working: Bool)] = [
                (Self.parent, "/srv/accounts/a/work/evaluator", nil, true),
                ("real-temp-session", "\(temp)/tmpq8w3kz1d", nil, false),
                ("orphan-child", "\(temp)/tmpz0orphan", "a-session-that-is-not-listed", false),
            ]
            if childrenAlive {
                runs += (1...10).map { (Self.child($0), "\(temp)/tmp\(String(format: "%08d", $0))", Self.parent, childrenWorking) }
            }
            return Scan(runs: runs)
        }
        let scans = [scan(childrenAlive: true, childrenWorking: true),
                     scan(childrenAlive: true, childrenWorking: false),
                     scan(childrenAlive: false, childrenWorking: false)]
        var result = Replay()
        var store = RecentSessionEventStore()
        var previousEvents: [String: RecentSessionEventStore.SessionSnapshot] = [:]
        var previousNotes: [String: NotificationDecisionRules.SessionSnapshot] = [:]
        let claude = SessionProvider(rawValue: "claude")!
        for (index, scan) in scans.enumerated() {
            let now = start.addingTimeInterval(Double(60 * (index + 1)))
            let current = roots(scan, rule: rule)
            let name: (String) -> String = { ($0 as NSString).lastPathComponent }
            let events = current.map {
                RecentSessionEventStore.SessionSnapshot(id: $0.id, provider: "claude", displayName: name($0.folder),
                                                        logicalKey: $0.folder, isActive: $0.working)
            }
            let notes = current.map {
                NotificationDecisionRules.SessionSnapshot(id: $0.id, displayName: name($0.folder),
                                                          currentTaskIsActive: $0.working,
                                                          currentTaskStart: $0.working ? start : nil,
                                                          lastEntryDate: start.addingTimeInterval(30), turnCount: 1)
            }
            store.reconcile(previous: previousEvents, current: events, provider: "claude",
                            activeBlockers: RecentSessionEventStore.canonicalBlockers(
                                replacingProvider: "claude", current: events, claude: events, codex: [], hermes: []),
                            now: now)
            result.notifications += NotificationDecisionRules.candidates(
                sessions: notes, previousSessions: previousNotes, rateLimits: nil, latestHookBlock: nil,
                previousHookBlockKey: nil, provider: claude, settings: NotificationDecisionRules.Settings(), now: now,
                resetTimeText: { _ in "" }, hasBaseline: index > 0)
            previousEvents = Dictionary(uniqueKeysWithValues: events.map { ($0.id, $0) })
            previousNotes = Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0) })
            let counts = ExternalStateRules.counts(for: current.map { $0.working ? "working" : "available" })
            result.totals.append(counts.total)
            result.ready.append(counts.available)
            result.rowNames.append(current.map { name($0.folder) })
        }
        result.events = store.events
        return result
    }

    func testTheMacListsCountsAndAnnouncesOnlyTheParentAndTheRealSessions() {
        let fixed = replay(rule: SubprocessChildRules.owners)
        let childIds = Set((1...10).map(Self.child))
        let mentionsChild: (String) -> Bool = { text in childIds.contains { text.contains($0) } || text.contains("tmp000000") }
        XCTAssertEqual(fixed.totals, [3, 3, 3], "the parent, the real temp-folder session and the orphan, every scan")
        XCTAssertEqual(fixed.ready, [2, 2, 2])
        XCTAssertFalse(fixed.rowNames.flatMap { $0 }.contains { mentionsChild($0) })
        XCTAssertTrue(fixed.rowNames.allSatisfy { $0.contains("tmpq8w3kz1d") && $0.contains("tmpz0orphan") },
                      "a real session in a temporary folder, and a child whose parent is unknown, stay listed")
        XCTAssertFalse(fixed.events.contains { mentionsChild($0.sessionId) || mentionsChild($0.sessionName) },
                       "no Recent Events entry for a child")
        XCTAssertFalse(fixed.notifications.contains { mentionsChild($0.id) || mentionsChild($0.title) },
                       "no completion or session-ended notification for a child")

        // Control: before #15 every child was a root of its own.
        let before = replay(rule: { _ in [:] })
        XCTAssertEqual(before.totals, [13, 13, 3])
        XCTAssertEqual(before.ready, [2, 12, 2], "ten Available rows once the children stopped working")
        XCTAssertTrue(before.events.contains { mentionsChild($0.sessionId) })
    }

    // MARK: Review pass 1: a child under its parent keeps its work

    /// The idle parent's label on the Mac when its one headless child reads
    /// `isActive` (the child's `process` agent is the parent's only agent).
    private func parentLabel(childIsActive: Bool) -> String {
        let agent = SubagentInfo(id: Self.child(1), displayName: "Headless agent 1", description: "",
                                 subagentType: "process", model: "claude-sonnet-4-6", tokenCount: 0,
                                 estimatedCostUSD: 0, isActive: childIsActive, startDate: nil,
                                 lastActiveDate: nil, didComplete: false)
        let active = ScannerDecisionRules.activeChildAgentCount(in: [agent])
        let state = ExternalStateRules.operationalState(rosterStatus: "available", activeChildAgentCount: active)
        return ExternalStateRules.availabilityLabel(status: "available", operationalState: state, activeAgents: active)
    }

    /// Finding 1: a subprocess child whose session resolved to working (its
    /// live record says busy) in a quiet first response or thinking phase:
    /// no tool call, no transcript write for eight seconds.
    func testAQuietBusySubprocessChildStaysWorkingAndKeepsItsParentBusy() {
        let quiet: TimeInterval = 8
        XCTAssertGreaterThan(quiet, DomainTiming.`Claude`.headlessChildNoToolQuietWindow)
        let child = ScannerDecisionRules.foldedClaudeChildActivity(
            kind: .subprocess, currentTaskIsActive: true, hasPendingToolCall: false,
            jsonlFileAge: quiet, activeAgentCount: 0)
        XCTAssertTrue(child.turnIsWorking)
        XCTAssertTrue(child.isWorking, "as a root it is working; under its parent it stays working")
        XCTAssertEqual(parentLabel(childIsActive: child.isWorking), "Available · 1 agent working",
                       "the idle parent is not free while its child works")

        // A genuinely idle child is idle (its live record says idle).
        let idle = ScannerDecisionRules.foldedClaudeChildActivity(
            kind: .subprocess, currentTaskIsActive: false, hasPendingToolCall: false,
            jsonlFileAge: quiet, activeAgentCount: 0)
        XCTAssertFalse(idle.isWorking)
        XCTAssertEqual(parentLabel(childIsActive: idle.isWorking), "Available")

        // A same-folder child keeps its tight quiet cutoff (unchanged).
        XCTAssertFalse(ScannerDecisionRules.foldedClaudeChildActivity(
            kind: .sameFolder, currentTaskIsActive: true, hasPendingToolCall: false,
            jsonlFileAge: quiet, activeAgentCount: 0).isWorking)
        XCTAssertTrue(ScannerDecisionRules.foldedClaudeChildActivity(
            kind: .sameFolder, currentTaskIsActive: true, hasPendingToolCall: true,
            jsonlFileAge: quiet, activeAgentCount: 0).isWorking)

        // Control: the rule the reviewed head applied to subprocess children.
        XCTAssertFalse(ScannerDecisionRules.`claudeHeadlessChildIsWorking`(
            currentTaskIsActive: true, hasPendingToolCall: false, jsonlFileAge: quiet))
    }

    /// Finding 2: the child's own turn ended while an Agent it started keeps
    /// working. Either kind of headless child keeps that work visible.
    func testAnIdleChildWithARunningAgentStaysWorking() {
        for kind in [ScannerDecisionRules.FoldedClaudeChild.subprocess, .sameFolder] {
            let child = ScannerDecisionRules.foldedClaudeChildActivity(
                kind: kind, currentTaskIsActive: false, hasPendingToolCall: false,
                jsonlFileAge: 60, activeAgentCount: 1)
            XCTAssertFalse(child.turnIsWorking, "\(kind)")
            XCTAssertEqual(child.activeAgentCount, 1, "\(kind)")
            XCTAssertTrue(child.isWorking, "\(kind): its Agent's work keeps it working")
            XCTAssertEqual(parentLabel(childIsActive: child.isWorking), "Available · 1 agent working", "\(kind)")
        }
        XCTAssertEqual(ScannerDecisionRules.foldedClaudeChildActivity(
            kind: .subprocess, currentTaskIsActive: false, hasPendingToolCall: false,
            jsonlFileAge: 60, activeAgentCount: -1).activeAgentCount, 0)
    }

    // MARK: Fixture helpers

    private static let userLine =
        #"{"type":"user","timestamp":"2026-09-22T10:00:00.000Z","message":{"content":"probe"}}"#

    private static func assistantLine(id: String) -> String {
        #"{"type":"assistant","timestamp":"2026-09-22T10:00:02.000Z","message":{"id":"\#(id)","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"cache_creation_input_tokens":10,"cache_read_input_tokens":20,"output_tokens":5},"content":[{"type":"text","text":"done"}]}}"#
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("subprocess-children-15-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    private func write(_ lines: [String], to path: String) throws {
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: path))
    }

    private func append(_ lines: [String], to path: String) throws {
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        handle.write(Data((lines.joined(separator: "\n") + "\n").utf8))
    }
}
