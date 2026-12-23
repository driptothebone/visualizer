@testable import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

/// #206 (with #140): every live row has its real name, every T3 conversation
/// at work is a row, and a settled or ended one leaves the list.
final class LinuxSessionTitles206Tests: XCTestCase {
    private var tools: ToolHome!
    private static let folder = "t3-0a1b2c3d"
    /// Where Linux keeps home folders: part of a path no title may show.
    private static let homes = "/" + "home"
    private static let ids = (1...6).map { String(format: "20600000-0000-4000-8000-%012d", $0) }

    override func setUpWithError() throws { tools = try ToolHome() }
    override func tearDown() { tools?.remove(); tools = nil }

    // MARK: T3's database

    private static let threads = "orchestration_v2_projection_threads"
    private static let provider = "orchestration_v2_projection_provider_threads"
    private static let attempts = "orchestration_v2_projection_run_attempts"
    private static let schema = [
        "CREATE TABLE \(threads) (thread_id TEXT PRIMARY KEY, title TEXT, deleted_at TEXT, archived_at TEXT, payload_json TEXT NOT NULL DEFAULT '{}')",
        "CREATE TABLE \(provider) (provider_thread_id TEXT PRIMARY KEY, thread_id TEXT, owner_node_id TEXT, driver TEXT, payload_json TEXT)",
        "CREATE TABLE \(attempts) (attempt_id INTEGER PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT, payload_json TEXT)",
    ]

    private static func thread(_ id: String, _ title: String, payload: String = "{}", archived: Bool = false) -> String {
        "INSERT INTO \(threads) VALUES ('\(id)', '\(title)', NULL, \(archived ? "'2026-09-22T10:00:00Z'" : "NULL"), '\(payload)')"
    }

    private static func bound(_ thread: String, _ native: String, driver: String = "claudeAgent") -> String {
        """
        INSERT INTO \(provider) VALUES ('p-\(thread)-\(driver)', '\(thread)', NULL, '\(driver)',
            '{"nativeThreadRef":{"driver":"\(driver)","nativeId":"\(native)","strength":"strong"}}')
        """
    }

    private static func attempt(_ thread: String, _ native: String, driver: String = "claudeAgent") -> String {
        """
        INSERT INTO \(attempts) (thread_id, provider_thread_id, payload_json)
            VALUES ('\(thread)', 'p-\(thread)-\(driver)', '{"nativeThreadId":"\(native)"}')
        """
    }

    private static let settled = #"{"settledOverride":"settled"}"#
    private static func subagent(of root: String) -> String {
        #"{"lineage":{"relationshipToParent":"subagent","rootThreadId":"\#(root)"}}"#
    }

    private func database(_ rows: [String]) throws -> T3ThreadTitles {
        let file = tools.home.appendingPathComponent(".t3/userdata/statev2.sqlite")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FixtureDatabases.create(file, wal: false, Self.schema + rows)
        return T3ThreadTitles(home: tools.home)
    }

    // MARK: Claude Code sessions

    /// Whether a session works is judged against the wall clock.
    private static let now = Date()
    private static func ago(_ seconds: Double) -> String {
        ISO8601DateFormatter().string(from: now.addingTimeInterval(-seconds))
    }

    /// Session `n` in `folder`: each started a minute after the one before,
    /// an hour ago; a working one wrote five seconds ago.
    private func claude(_ n: Int, folder: String = "/work/visualizer", working: Bool = false,
                        entrypoint: String = "cli", titles: [String] = []) throws {
        let id = Self.ids[n - 1], start = Self.ago(3_600 - Double(n) * 60)
        // A session whose folder is gone is not listed.
        let folder = tools.home.path + folder
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let last = working ? Self.ago(5) : start
        try tools.writeClaudeSession(pid: Int32(6000 + n), sessionId: id, cwd: folder, startedAt: start,
                                     entrypoint: entrypoint, status: working ? "busy" : "idle", updatedAt: last)
        var lines = titles
        lines.append(#"{"type":"user","uuid":"u\#(n)","timestamp":"\#(start)","cwd":"\#(folder)","gitBranch":"fixture-branch","message":{"role":"user","content":"x"}}"#)
        lines.append(#"{"type":"assistant","uuid":"a\#(n)","timestamp":"\#(last)","message":{"role":"assistant","id":"m\#(n)","model":"claude-opus-5-5","stop_reason":"\#(working ? "tool_use" : "end_turn")","content":[{"type":"\#(working ? "tool_use" : "text")","id":"t\#(n)","name":"Bash","text":"y","input":{}}],"usage":{"input_tokens":10,"output_tokens":5}}}"#)
        try tools.write(lines.joined(separator: "\n") + "\n", to: tools.transcriptFile(cwd: folder, sessionId: id),
                        modified: ToolHome.date(last))
    }

    private func claudeRows(_ titles: T3ThreadTitles, _ sessions: [Int]) throws -> [CollectorSession] {
        let base = tools.collectorForClaude {
            titles.conversations(provider: "claude", sessions: $0)
        }
        let processes = FixedProcessTable(sessions.map {
            CollectorProcess(pid: Int32(6000 + $0), startedAt: Self.now.addingTimeInterval(-3_600))
        })
        return try T3NamedCollector(base: base, titles: titles).collect(processes: processes, now: Self.now)
            .sessions.sorted { $0.id < $1.id }
    }

    // MARK: Names

    func testAnEarlierRunOfAThreadKeepsItsTitleAndTheCurrentBindingWins() throws {
        let titles = try database([
            Self.thread("a", "Resumed thread"), Self.bound("a", Self.ids[1]), Self.attempt("a", Self.ids[0]),
            // An id bound now to b was once c's: b names it.
            Self.thread("b", "Current thread"), Self.bound("b", Self.ids[2]),
            Self.thread("c", "Older thread"), Self.bound("c", Self.ids[3]), Self.attempt("c", Self.ids[2]),
            // An earlier id two threads claim names neither.
            Self.attempt("b", Self.ids[4]), Self.attempt("c", Self.ids[4]),
        ])
        XCTAssertEqual(titles.titles(provider: "claude", sessionIDs: Self.ids),
                       [Self.ids[0]: "Resumed thread", Self.ids[1]: "Resumed thread", Self.ids[2]: "Current thread",
                        Self.ids[3]: "Older thread"])
        XCTAssertTrue(titles.titles(provider: "codex", sessionIDs: Self.ids).isEmpty, "another tool's id is no match")
    }

    func testAThreadHandedToAnotherToolNamesTheRunsOfBoth() throws {
        let titles = try database([
            Self.thread("a", "Handed over"), Self.bound("a", Self.ids[0]), Self.bound("a", Self.ids[1], driver: "codex"),
        ])
        XCTAssertEqual(titles.titles(provider: "claude", sessionIDs: [Self.ids[0]]), [Self.ids[0]: "Handed over"])
        XCTAssertEqual(titles.titles(provider: "codex", sessionIDs: [Self.ids[1]]), [Self.ids[1]: "Handed over"])
    }

    func testATitleThatReadsAsAPathIsSharedWithoutThePath() {
        for (title, shared) in [
            ("Plain title", "Plain title"), ("  Spaced  ", "  Spaced  "), ("Fix and/or rules", "Fix and/or rules"),
            ("/review the parser", "review the parser"), ("Look at \(Self.homes)/acme/private.md now", "Look at…"),
            ("Open ~/secret/notes", "Open…"), ("\(Self.homes)/acme/private.md", nil), ("  \(Self.homes)/acme/private.md  ", nil),
            ("/review \(Self.homes)/acme", "review…"), ("line\nbreak", nil), (String(repeating: "x", count: 300), nil),
        ] as [(String, String?)] {
            let result = T3DashboardTitles.shareable(title)
            XCTAssertEqual(result, shared, title.debugDescription)
            if let result { XCTAssertTrue(T3DashboardTitles.allowsTitle(result), "every reader accepts it") }
        }
    }

    func testAFolderAToolMadeIsNeverAName() {
        let hex = "962feb203ff1e5ff"
        for (path, label) in [
            ("/srv/fixture/visualizer", "visualizer"), ("/srv/fixture/2026 plans", "2026 plans"), ("/srv/fixture/facade", "facade"),
            ("/srv/fixture/acceded", "acceded"), ("/srv/fixture/1234567", "1234567"),
            ("/srv/fixture/deadbeef", nil), ("/srv/fixture/DEADBEEFCAFE", nil), ("/srv/fixture/9F2A6C1", nil),
            ("/srv/fixture/.t3/scratch/2026-09-22-fixture", nil), ("/srv/fixture/.t3/scratch/words", nil),
            ("/srv/fixture/2026-09-22", nil), ("/srv/fixture/2026-09-22T10-00-00-x", nil),
            ("/srv/fixture/2026.12.21", nil), ("/srv/fixture/2026.12.21-fix", nil), ("/srv/fixture/2026_12_21", nil),
            ("/srv/fixture/2026-12.21", "2026-12.21"),
            ("/srv/worktrees/visualizer/fix-a-thing-\(hex.uppercased())", "visualizer"),
            ("/work/\(Self.folder)", nil), ("/work/\(Self.ids[0])", nil), ("/work/\(hex)", nil),
            ("/srv/fixture/.t3/worktrees/visualizer/48c34a79-\(hex)", "visualizer"),
            ("/srv/fixture/.t3/worktrees/visualizer/fix-a-thing", "visualizer"),
            ("/srv/worktrees/visualizer/fix-a-thing-\(hex)-2", "visualizer"),
            ("/srv/fixture/visualizer/.tool/worktrees/brave-otter", "visualizer"),
            (NSHomeDirectory() + "/.tool/worktrees/brave-otter", nil),
            ("/", nil), ("", nil),
        ] as [(String, String?)] {
            XCTAssertEqual(SessionFolderName.label(forWorkingDirectory: path), label, path)
        }
    }

    func testAGeneratedNameIsNoTitleButWordsAre() {
        for (title, kept) in [
            ("Fix the parser", "Fix the parser"), ("  Padded title  ", "Padded title"), ("2026-12-21 notes", "2026-12-21 notes"),
            ("visualizer", "visualizer"), ("facade", "facade"), ("1234567", "1234567"),
            ("deadbeefcafe", nil), ("DEADBEEFCAFE", nil), ("0A1B2C3D4E5F", nil), ("9f2a6c1", nil), ("T3-0A1B2C3D", nil),
            (Self.ids[0].uppercased(), nil), ("2026.12.21", nil), ("2026.12.21-fix", nil), ("2026-12-21", nil),
            ("feature-0123456789ABCDEF", nil), ("   ", nil), ("", nil),
        ] as [(String, String?)] {
            XCTAssertEqual(SessionFolderName.title(title), kept, title.debugDescription)
        }
        XCTAssertNil(SessionFolderName.title(nil))
        XCTAssertEqual(SessionFolderName.toolTitle("Look at \(Self.homes)/acme/private.md now"), "Look at…",
                       "a tool's title is cut before a private path")
    }

    func testTheToolsOwnTitleComesBeforeTheFolder() throws {
        let titles = T3ThreadTitles(home: tools.home)
        let generated = #"{"type":"ai-title","aiTitle":"Generated title"}"#
        try claude(1, folder: "/work/2026-09-22-a", titles: [generated])
        try claude(2, folder: "/work/2026-09-22-b", titles: [#"{"type":"custom-title","customTitle":"Chosen title"}"#, generated])
        try claude(3, folder: "/work/2026-09-22-c")
        try claude(4, folder: "/work/visualizer", titles: [generated])
        // A title that is only a hash or a dated folder name is none.
        try claude(5, folder: "/work/visualizer-two", titles: [#"{"type":"ai-title","aiTitle":"2026.12.21-fix"}"#])
        try claude(6, folder: "/work/2026-09-22-f", titles: [#"{"type":"custom-title","customTitle":"DEADBEEFCAFE"}"#])
        let rows = try claudeRows(titles, [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(rows.map(\.displayName), ["Generated title", "Chosen title", nil, "Generated title", "visualizer-two", nil])
        // A row with no name reads as the tool's session, never as its id.
        let raw = try CollectorState(machineName: "Fixture", generatedAt: ToolHome.now, sessions: rows.filter { $0.displayName == nil }).encoded()
        let peer = try PeerState.decode(NetworkStateProjection.encode(raw, keepDisplayNames: true, platform: "linux")).sessions
        XCTAssertEqual(peer.map(\.name), ["Claude session", "Claude session 2"], "two rows, two names (#178)")
        XCTAssertEqual(PeerSession(id: "opaque", provider: "codex", status: "working").name, "Codex session")
    }

    func testATitleT3HoldsThatIsOnlyAHashIsNoName() throws {
        let titles = try database([
            Self.thread("a", "0A1B2C3D4E5F"), Self.bound("a", Self.ids[0]),
            Self.thread("b", "2026.12.21-fix"), Self.bound("b", Self.ids[1]),
            Self.thread("c", "2026-12-21 notes"), Self.bound("c", Self.ids[2]),
        ])
        try claude(1, folder: "/work/visualizer", titles: [#"{"type":"ai-title","aiTitle":"Generated title"}"#])
        try claude(2, folder: "/work/parser")
        try claude(3, folder: "/work/notes")
        let rows = try claudeRows(titles, [1, 2, 3])
        XCTAssertEqual(rows.map(\.displayName), ["Generated title", "parser", "2026-12-21 notes"],
                       "T3's title first, then the tool's, then the folder; T3's words are never changed")
        XCTAssertEqual(rows.map(\.displayNameSource), [nil, nil, "t3"])
    }

    func testCodexNamesASessionBeforeItsFolder() throws {
        let executable = try tools.installFakeCodexExecutable()
        let stamp = "2026-09-22T10:10:00.000Z"
        let named = tools.codexRollout("rollout-2026-09-22T10-10-00-\(Self.ids[0]).jsonl")
        let hashed = tools.codexRollout("rollout-2026-09-22T10-11-00-\(Self.ids[1]).jsonl")
        // Two folders: rollouts in one folder are one row.
        for (rollout, id, folder) in [(named, Self.ids[0], "visualizer"), (hashed, Self.ids[1], "parser")] {
            try tools.write(#"{"timestamp":"\#(stamp)","type":"session_meta","payload":{"id":"\#(id)","cwd":"/work/\#(folder)","timestamp":"\#(stamp)"}}"# + "\n",
                            to: rollout, modified: ToolHome.date("2026-09-22T10:25:00Z"))
        }
        try tools.write(#"{"id":"\#(Self.ids[0])","thread_name":"Codex names it"}"# + "\n"
                        + #"{"id":"\#(Self.ids[1])","thread_name":"9f2a6c1"}"# + "\n",
                        to: tools.codexRoot.appendingPathComponent("session_index.jsonl"))
        let codex = CodexCollector(homeDirectory: tools.home, codexRoot: tools.codexRoot, timeZone: ToolHome.utc)
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable),
                                           CollectorProcess(pid: 5002, executablePath: executable)],
                                          openFiles: [5001: [named.path], 5002: [hashed.path]])
        let names = try codex.collect(processes: processes, now: ToolHome.now).sessions
            .sorted { $0.id < $1.id }.map(\.displayName)
        XCTAssertEqual(names, ["Codex names it", "parser"])
    }

    func testCodexNamesASessionWhoseFolderIsNoName() throws {
        let executable = try tools.installFakeCodexExecutable()
        let stamp = "2026-09-22T10:10:00.000Z"
        let rollout = tools.codexRollout("rollout-2026-09-22T10-10-00-\(Self.ids[0]).jsonl")
        try tools.write(#"{"timestamp":"\#(stamp)","type":"session_meta","payload":{"id":"\#(Self.ids[0])","cwd":"/work/\#(Self.folder)","timestamp":"\#(stamp)"}}"# + "\n",
                        to: rollout, modified: ToolHome.date("2026-09-22T10:25:00Z"))
        let index = tools.codexRoot.appendingPathComponent("session_index.jsonl")
        try tools.write(#"{"id":"\#(Self.ids[0])","thread_name":"Codex names it"}"# + "\n", to: index)
        let codex = CodexCollector(homeDirectory: tools.home, codexRoot: tools.codexRoot, timeZone: ToolHome.utc)
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)], openFiles: [5001: [rollout.path]])
        func names() throws -> [String?] { try codex.collect(processes: processes, now: ToolHome.now).sessions.map(\.displayName) }
        XCTAssertEqual(try names(), ["Codex names it"])
        try tools.write(#"{"id":"\#(Self.ids[0])","thread_name":"Renamed in Codex"}"# + "\n", to: index, modified: ToolHome.now)
        XCTAssertEqual(try names(), ["Renamed in Codex"])
    }

    func testAnUntitledOpenCodeSessionIsNotNamedByItsDate() {
        let date = "New session - 2026-09-22T10:00:00.000Z"
        XCTAssertEqual(OpenCodeSessionRules.displayName(title: date, directory: "/work/visualizer"), "visualizer")
        XCTAssertEqual(OpenCodeSessionRules.displayName(title: date, directory: "/work/2026-09-22"), "OpenCode session")
        XCTAssertEqual(OpenCodeSessionRules.displayName(title: "New session - plan", directory: "/x"), "New session - plan")
    }

    // MARK: Every conversation at work is a row

    func testTwoThreadsInOneFolderAreTwoRows() throws {
        let titles = try database([
            Self.thread("a", "First thread"), Self.bound("a", Self.ids[0]),
            Self.thread("b", "Second thread"), Self.bound("b", Self.ids[1]),
            // The second thread's own subagent stays under it.
            Self.thread("b2", "Its subagent", payload: Self.subagent(of: "b")), Self.bound("b2", Self.ids[2]),
        ])
        for n in 1...3 { try claude(n, working: n > 1) }
        try claude(4) // unknown to T3: under the oldest, as before
        let rows = try claudeRows(titles, [1, 2, 3, 4])
        XCTAssertEqual(rows.map(\.displayName), ["First thread", "Second thread"])
        XCTAssertEqual(rows.map(\.status), ["available", "working"])
        XCTAssertEqual(rows.map { $0.children.map(\.id) }, [[Self.ids[3]], [Self.ids[2]]])
    }

    func testAFolderWithoutSeveralConversationsGroupsAsBefore() {
        func groups(_ conversations: [String?]) -> [[String]] {
            SameCwdGrouping.conversationGroups(conversations.enumerated().map {
                .init(id: "\($0.offset)", startedAt: Date(timeIntervalSince1970: Double($0.offset)), conversation: $0.element)
            }).sorted { $0[0] < $1[0] }
        }
        XCTAssertEqual(groups([]), [])
        XCTAssertEqual(groups([nil, nil, nil]), [["0", "1", "2"]])
        XCTAssertEqual(groups([nil, "a", nil, "a"]), [["0", "1", "2", "3"]], "#140: the root takes the one thread's title")
        XCTAssertEqual(groups([nil, "a", "b", nil]), [["0", "3"], ["1"], ["2"]])
        XCTAssertEqual(groups(["a", nil, "b"]), [["0", "1"], ["2"]])
    }

    func testCodexRolloutsOfTwoThreadsAreTwoRowsAndAnExplicitParentStillHoldsItsChild() {
        func node(_ n: Int, parent: Int? = nil, _ conversation: String?) -> CodexRolloutLineageNode {
            .init(sessionId: "\(n)", parentThreadId: parent.map(String.init), cwd: "/work/visualizer",
                  startedAt: Date(timeIntervalSince1970: Double(n)), conversation: conversation)
        }
        let groups = CodexRolloutVisibility.lineageGroups(nodes: [node(1, "a"), node(2, "b"), node(3, parent: 2, "b")])
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: groups.map { ($0.rootSessionId, Set($0.memberSessionIds)) }),
                       ["1": ["1"], "2": ["2", "3"]])
    }

    // MARK: Settled threads leave

    func testIdleProcessDoesNotBringBackAnotherT3ThreadAfterItExits() throws {
        let titles = try database([
            Self.thread("a", "Settled", payload: Self.settled), Self.bound("a", Self.ids[0]),
            Self.thread("b", "Running"), Self.bound("b", Self.ids[1]),
            Self.thread("c", "Unrelated"), Self.bound("c", Self.ids[2]),
        ])
        for n in 1...3 {
            try claude(n, working: n == 2, entrypoint: "t3-code", titles: [#"{"entrypoint":"t3-code"}"#])
        }
        XCTAssertEqual(try claudeRows(titles, [1, 2, 3]).map(\.displayName), ["Running", "Unrelated"])
        // Leave the newest transcript and its session file in place. Only the PID has gone.
        let remaining = try claudeRows(titles, [1, 3])
        XCTAssertEqual(remaining.map(\.displayName), ["Unrelated"])
        XCTAssertEqual(remaining.map(\.status), ["available"])
        XCTAssertTrue(try claudeRows(titles, [1]).isEmpty)
    }

    func testASettledThreadLeavesOnlyOnceItIsIdle() throws {
        let titles = try database([
            Self.thread("a", "Settled idle", payload: Self.settled), Self.bound("a", Self.ids[0]),
            Self.thread("b", "Settled but working", payload: Self.settled), Self.bound("b", Self.ids[1]),
            Self.thread("c", "Archived", archived: true), Self.bound("c", Self.ids[2]),
            Self.thread("d", "Open"), Self.bound("d", Self.ids[3]),
        ])
        for n in 1...5 { try claude(n, folder: "/work/project-\(n)", working: n == 2) }
        let rows = try claudeRows(titles, [1, 2, 3, 4, 5])
        XCTAssertEqual(rows.map(\.displayName), ["Settled but working", "Open", "project-5"], "a session T3 does not know stays")
    }

    func testARowLeavesOnlyWhenEveryRunInItIsSettled() throws {
        let titles = try database([
            Self.thread("a", "Root", payload: Self.settled), Self.bound("a", Self.ids[0]),
            // Its subagent thread is settled with it.
            Self.thread("a2", "Subagent", payload: Self.subagent(of: "a")), Self.bound("a2", Self.ids[1]),
        ])
        try claude(1)
        try claude(2)
        XCTAssertTrue(try claudeRows(titles, [1, 2]).isEmpty)
        try claude(3) // folded into the row, and nobody settled it
        XCTAssertEqual(try claudeRows(titles, [1, 2, 3]).map(\.displayName), ["Root"])
    }

    // MARK: Sharing off

    func testNoTitleLeavesTheMachineWhileSharingIsOff() throws {
        let titles = try database([Self.thread("a", "Private thread title"), Self.bound("a", Self.ids[0])])
        try claude(1)
        let rows = try claudeRows(titles, [1])
        XCTAssertEqual(rows.map(\.displayName), ["Private thread title"])
        let raw = try CollectorState(machineName: "Fixture", generatedAt: ToolHome.now, sessions: rows).encoded()
        XCTAssertFalse(String(decoding: raw, as: UTF8.self).contains("alsoKnownAs"))
        XCTAssertFalse(String(decoding: raw, as: UTF8.self).contains("fixture-branch"), "a branch stays on its machine")
        let wire = try NetworkStateProjection.encode(raw, keepDisplayNames: false, platform: "linux")
        XCTAssertFalse(String(decoding: wire, as: UTF8.self).contains("Private thread title"))
        XCTAssertEqual(try PeerState.decode(wire).sessions.map(\.name), ["Claude session"])
    }

    // MARK: Usage reports

    func testUsageNamesASessionByItsT3Title() throws {
        _ = try database([Self.thread("a", "T3 thread title"), Self.bound("a", Self.ids[1]), Self.attempt("a", Self.ids[0])])
        let own = #"{"type":"custom-title","customTitle":"The tool's title"}"#
        try claude(1, titles: [own])
        try claude(3, titles: [own])
        let metadata = UsageSessionMetadata(home: tools.home, minimumInterval: 0)
        let named = Dictionary(uniqueKeysWithValues: metadata.directory().map { ($0.rawID, $0.title) })
        XCTAssertEqual(named, [Self.ids[0]: "T3 thread title", Self.ids[2]: "The tool's title"])
    }

    // MARK: The popover

    func testThePopoverOnlySaysWhatTheRowDoesNot() {
        XCTAssertEqual(SessionRowFacts.text(shownName: "visualizer"), "", "nothing new: no popover")
        XCTAssertEqual(SessionRowFacts.text(shownName: "visualizer", fullTitle: "visualizer", project: "visualizer"), "")
        let long = "A thread title too long for the narrowest row"
        XCTAssertEqual(SessionRowFacts.text(shownName: long, project: "visualizer", machine: "Studio", branch: "main",
                                            started: "10:00", tokens: "1,200", cost: .amount("$0.50")),
                       [long, "Project: visualizer", "Machine: Studio", "Branch: main", "Started: 10:00", "Tokens: 1,200",
                        "Cost: $0.50"].joined(separator: "\n"))
        XCTAssertEqual(SessionRowFacts.text(shownName: "x", tokens: "5", cost: .notFullyPriced), "Tokens: 5\nCost: Not fully priced")
        XCTAssertTrue(ModelPricingRegistry.isPriced(provider: "claude", model: "claude-opus-5-5"))
        XCTAssertFalse(ModelPricingRegistry.isPriced(provider: "claude", model: "fixture-model"))
        XCTAssertFalse(ModelPricingRegistry.isPriced(provider: "codex", model: nil))
    }
}
