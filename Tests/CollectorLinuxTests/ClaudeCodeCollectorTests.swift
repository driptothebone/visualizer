import ClaudeVisualizerCore
import Foundation
import VisualizerCollectorKit
import XCTest

/// P3: Claude Code sessions from a fixture `~/.claude` and a fake process
/// table (docs/LINUX-COLLECTOR-PLAN.md, P3 row).
final class ClaudeCodeCollectorTests: XCTestCase {
    private var home: ToolHome!

    override func setUpWithError() throws {
        home = try ToolHome()
    }

    override func tearDown() {
        home?.remove()
        home = nil
    }

    private func collector() -> ClaudeCodeCollector {
        ClaudeCodeCollector(claudeRoot: home.claudeRoot, timeZone: ToolHome.utc)
    }

    func testReadsSavedStatusLineQuotaWithoutRenewingUnchangedCapture() throws {
        let processes = try home.buildClaudeHome()
        let now = ToolHome.now
        let reset = now.addingTimeInterval(86_400)
        let capture = home.claudeRoot.appendingPathComponent("rate-limits-fixture.json")
        let data = try JSONSerialization.data(withJSONObject: [
            "rate_limits": ["seven_day": ["used_percentage": 37, "resets_at": reset.timeIntervalSince1970]]
        ])
        try data.write(to: capture)
        let fm = FileManager.default
        try fm.setAttributes([.modificationDate: now], ofItemAtPath: capture.path)
        let reader = collector()
        let first = try reader.collect(processes: processes, now: now)
        XCTAssertEqual(first.rateLimits?.weekly?.usagePercent, 37)
        XCTAssertEqual(first.rateLimits?.weekly?.observedAt, now)
        let later = now.addingTimeInterval(120)
        try fm.setAttributes([.modificationDate: later], ofItemAtPath: capture.path)
        let repeated = try reader.collect(processes: processes, now: later)
        XCTAssertEqual(repeated.rateLimits?.weekly?.observedAt, now)
    }

    func testGoldenRows() throws {
        let processes = try home.buildClaudeHome()
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        try GoldenRows.assertMatches(reading, "claude-rows")
    }

    func testOnlyLiveSessionsAreRows() throws {
        let processes = try home.buildClaudeHome()
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        // Alpha (with its same-cwd headless child and the SDK one-shot
        // folded in) and beta. Not the session whose process is gone, not the
        // one whose pid a newer process now holds, not the malformed file.
        XCTAssertEqual(Set(reading.sessions.map(\.id)), [ToolHome.alphaSession, ToolHome.betaSession])
        let alpha = try XCTUnwrap(reading.sessions.first { $0.id == ToolHome.alphaSession })
        XCTAssertEqual(alpha.displayName, "alpha-project")
        XCTAssertEqual(alpha.status, "available")
        XCTAssertEqual(alpha.provider, "claude")
        XCTAssertEqual(alpha.model, "claude-opus-5-5")
        XCTAssertNil(alpha.backendProvider, "Claude Code's backend is not in its files: unknown, never derived")
        XCTAssertNil(alpha.route)
        let headless = try XCTUnwrap(alpha.children.first { $0.id == ToolHome.headlessSession })
        XCTAssertEqual(headless.role, "process")
        XCTAssertEqual(headless.displayName, "Headless agent 1")
        XCTAssertEqual(headless.model, "claude-opus-4-6")
        let sdk = try XCTUnwrap(alpha.children.first { $0.id == ToolHome.sdkSession })
        XCTAssertEqual(sdk.displayName, "SDK agent 1")
        XCTAssertNil(sdk.model, "the one-shot wrote no transcript: no model")
        XCTAssertNil(sdk.tokens, "the one-shot wrote no transcript: no token count, not 0")
        XCTAssertNil(sdk.costs)
        let agent = try XCTUnwrap(alpha.children.first { $0.id == "scout01" })
        XCTAssertEqual(agent.model, "claude-sonnet-5")
        XCTAssertEqual(agent.status, "dead")
    }

    func testUnknownModelStaysUnknown() throws {
        let processes = try home.buildClaudeHome()
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        let beta = try XCTUnwrap(reading.sessions.first { $0.id == ToolHome.betaSession })
        XCTAssertNil(beta.model, "the transcript names no model")
        XCTAssertNil(beta.costs, "an unpriced model has no cost (the registry fallback is not a price)")
        XCTAssertNil(beta.contextLimit, "no catalogued limit for an unknown model")
        XCTAssertNil(beta.contextFraction, "no fraction against a display fallback limit")
        XCTAssertNil(beta.backendProvider)
        XCTAssertEqual(beta.contextUsed, 40, "what was read stays")
        XCTAssertEqual(beta.tokens?.total, 52)
    }

    func testClaudeHasNoRateLimits() throws {
        let processes = try home.buildClaudeHome()
        let claude = collector()
        XCTAssertNil(try claude.collect(processes: processes, now: ToolHome.now).rateLimits)
        let state = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now, collectors: [claude],
                                           processes: processes)
        let document = try LinuxFixtures.jsonObject(try state.encoded())
        XCTAssertNil(document["rateLimits"], "no rateLimits block at all, not a zero-filled one")
        XCTAssertNil(document["unreadProviders"])
        XCTAssertEqual((document["providerCounts"] as? [String: [String: Int]])?["claude"]?["total"], 2)
    }

    func testToolFilesAreUnchanged() throws {
        let processes = try home.buildClaudeHome()
        let before = try FileTreeSnapshot(home.home)
        let claude = collector()
        _ = try claude.collect(processes: processes, now: ToolHome.now)
        _ = try claude.collect(processes: processes, now: ToolHome.now.addingTimeInterval(5))
        XCTAssertEqual(try FileTreeSnapshot(home.home), before, "no Claude file was written, replaced or touched")
    }

    func testMissingClaudeFolderIsEmptyNotUnread() throws {
        let reading = try collector().collect(processes: FixedProcessTable([]), now: ToolHome.now)
        XCTAssertEqual(reading.sessions, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.claudeRoot.path), "nothing was created")
    }

    func testUnreadableSessionsFolderIsUnread() throws {
        try XCTSkipIf(getuid() == 0, "root reads a 0000 folder")
        let processes = try home.buildClaudeHome()
        let sessions = home.claudeRoot.appendingPathComponent("sessions")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sessions.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sessions.path) }
        XCTAssertThrowsError(try collector().collect(processes: processes, now: ToolHome.now))
        let state = CollectorState.collect(machineName: nil, now: ToolHome.now, collectors: [collector()],
                                           processes: processes)
        XCTAssertEqual(state.unreadProviders, ["claude"])
    }

    func testWorkingSessionAgainstTheWallClock() throws {
        let now = Date()
        let folder = try home.makeWorkFolder("live-project")
        let id = "a1b2c3d4-0000-4000-8000-000000000100"
        try home.writeClaudeSession(pid: 7001, sessionId: id, cwd: folder,
                                    startedAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(-60)),
                                    status: nil)
        let transcript = home.claudeTranscript(cwd: folder, sessionId: id)
        let start = ISO8601DateFormatter().string(from: now.addingTimeInterval(-20))
        let call = ISO8601DateFormatter().string(from: now.addingTimeInterval(-10))
        try home.write("""
            {"type":"user","timestamp":"\(start)","message":{"content":"run build"}}
            {"type":"assistant","timestamp":"\(call)","message":{"model":"claude-opus-4-6","usage":{"input_tokens":100,"cache_creation_input_tokens":10,"cache_read_input_tokens":20,"output_tokens":5},"content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"swift build"}}]}}

            """, to: transcript, modified: now.addingTimeInterval(-5))
        let processes = FixedProcessTable([CollectorProcess(pid: 7001, startedAt: now.addingTimeInterval(-61))])
        let reading = try collector().collect(processes: processes, now: now)
        let row = try XCTUnwrap(reading.sessions.first)
        XCTAssertEqual(row.status, "working")
        XCTAssertEqual(row.operationalState, "working")
        XCTAssertNotNil(row.timestamps?.currentTaskStartedAt)
        XCTAssertEqual(row.contextUsed, 130)
    }

    // MARK: Fixtures for the review-pass-1 regressions

    private static let known = "claude-opus-4-6"
    private static let unknown = "mystery-model-9"

    private func assistant(_ response: String, model: String, at stamp: String,
                           input: Int = 1_000, output: Int = 100) -> String {
        "{\"type\":\"assistant\",\"timestamp\":\"\(stamp)\",\"message\":{\"id\":\"\(response)\",\"model\":\"\(model)\",\"usage\":{\"input_tokens\":\(input),\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":\(output)},\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}}\n"
    }

    private func user(at stamp: String) -> String {
        "{\"type\":\"user\",\"timestamp\":\"\(stamp)\",\"message\":{\"role\":\"user\",\"content\":\"go\"}}\n"
    }

    /// One live session with the given transcript text; returns what a test
    /// needs to add agents, children or break files.
    private func liveSession(pid: Int32 = 8001, id: String = "a1b2c3d4-0000-4000-8000-000000000200",
                             work: String = "live-project", startedAt: String = "2026-09-22T10:00:00Z",
                             transcript: String) throws -> (cwd: String, file: URL, process: CollectorProcess, id: String) {
        let cwd = try home.makeWorkFolder(work)
        try home.writeClaudeSession(pid: pid, sessionId: id, cwd: cwd, startedAt: startedAt, status: nil)
        let file = home.claudeTranscript(cwd: cwd, sessionId: id)
        try home.write(transcript, to: file)
        let started = ToolHome.date(startedAt).addingTimeInterval(-1)
        return (cwd, file, CollectorProcess(pid: pid, startedAt: started), id)
    }

    private func agentFile(_ session: (cwd: String, file: URL, process: CollectorProcess, id: String),
                           _ name: String) -> URL {
        session.file.deletingPathExtension().appendingPathComponent("subagents/agent-\(name).jsonl")
    }

    // MARK: Unpriced usage in a priced total (review pass 1, finding 3)

    func testUnpricedUsageBeforeAPricedModelWithholdsTheCost() throws {
        let session = try liveSession(transcript: user(at: "2026-09-22T10:00:01Z")
            + assistant("msg_1", model: Self.unknown, at: "2026-09-22T10:00:10Z")
            + assistant("msg_2", model: Self.known, at: "2026-09-22T10:00:20Z"))
        let row = try XCTUnwrap(try collector().collect(processes: FixedProcessTable([session.process]),
                                                        now: ToolHome.now).sessions.first)
        XCTAssertEqual(row.model, Self.known, "the latest model is priced")
        XCTAssertEqual(row.tokens, CollectorTokens(total: 2_200, weekly: 2_200), "what was read stays")
        XCTAssertNil(row.costs, "half of the total was priced at the registry's fallback: not a price")
    }

    func testPricedUsageOnlyKeepsItsCost() throws {
        // Control for the withholding above.
        let session = try liveSession(transcript: user(at: "2026-09-22T10:00:01Z")
            + assistant("msg_1", model: Self.known, at: "2026-09-22T10:00:10Z")
            + assistant("msg_2", model: Self.known, at: "2026-09-22T10:00:20Z"))
        let row = try XCTUnwrap(try collector().collect(processes: FixedProcessTable([session.process]),
                                                        now: ToolHome.now).sessions.first)
        XCTAssertNotNil(row.costs?.totalUSD)
        XCTAssertNotNil(row.costs?.weeklyUSD)
        XCTAssertGreaterThan(row.costs?.totalUSD ?? 0, 0)
    }

    func testTotalAndWeekAreJudgedOnTheirOwnUsage() throws {
        // The unpriced usage is from the week before: this week's cost is a
        // price, the total is not.
        let session = try liveSession(transcript: user(at: "2026-09-10T10:00:01Z")
            + assistant("msg_1", model: Self.unknown, at: "2026-09-10T10:00:10Z")
            + assistant("msg_2", model: Self.known, at: "2026-09-22T10:00:20Z"))
        let row = try XCTUnwrap(try collector().collect(processes: FixedProcessTable([session.process]),
                                                        now: ToolHome.now).sessions.first)
        XCTAssertEqual(row.tokens, CollectorTokens(total: 2_200, weekly: 1_100))
        XCTAssertNil(row.costs?.totalUSD)
        XCTAssertNotNil(row.costs?.weeklyUSD, "this week's usage was all in a priced model")
        XCTAssertGreaterThan(try XCTUnwrap(row.costs?.weeklyUSD), 0)
    }

    func testUnpricedUsageAppendedLaterWithholdsTheCost() throws {
        let session = try liveSession(transcript: user(at: "2026-09-22T10:00:01Z")
            + assistant("msg_1", model: Self.known, at: "2026-09-22T10:00:10Z"))
        let claude = collector()
        let table = FixedProcessTable([session.process])
        XCTAssertNotNil(try claude.collect(processes: table, now: ToolHome.now).sessions.first?.costs?.totalUSD)
        let handle = try FileHandle(forWritingTo: session.file)
        handle.seekToEndOfFile()
        handle.write(Data(assistant("msg_2", model: Self.unknown, at: "2026-09-22T10:00:30Z").utf8))
        handle.write(Data(assistant("msg_3", model: Self.known, at: "2026-09-22T10:00:40Z").utf8))
        try handle.close()
        try home.setModified(session.file, ToolHome.writtenAt)
        let row = try XCTUnwrap(try claude.collect(processes: table, now: ToolHome.now).sessions.first)
        XCTAssertEqual(row.tokens?.total, 3_300)
        XCTAssertNil(row.costs, "the cached pass priced everything; the appended unpriced usage must still count")
    }

    func testAgentWithUnpricedUsageHasNoCostAndTheWeekIsWithheld() throws {
        let session = try liveSession(transcript: user(at: "2026-09-22T10:00:01Z")
            + assistant("msg_1", model: Self.known, at: "2026-09-22T10:00:10Z"))
        try home.write(user(at: "2026-09-22T10:01:00Z")
            + assistant("msg_a1", model: Self.unknown, at: "2026-09-22T10:01:10Z")
            + assistant("msg_a2", model: Self.known, at: "2026-09-22T10:01:20Z"),
                       to: agentFile(session, "mix01"))
        try home.write(user(at: "2026-09-22T10:02:00Z")
            + assistant("msg_b1", model: Self.known, at: "2026-09-22T10:02:10Z"),
                       to: agentFile(session, "good01"))
        let row = try XCTUnwrap(try collector().collect(processes: FixedProcessTable([session.process]),
                                                        now: ToolHome.now).sessions.first)
        let mixed = try XCTUnwrap(row.children.first { $0.id == "mix01" })
        XCTAssertEqual(mixed.model, Self.known)
        XCTAssertEqual(mixed.tokens?.total, 2_200)
        XCTAssertNil(mixed.costs, "an agent whose usage was partly unpriced has no cost")
        let good = try XCTUnwrap(row.children.first { $0.id == "good01" })
        XCTAssertNotNil(good.costs?.totalUSD, "control: a fully priced agent keeps its cost")
        // The session's own total never contained its agents; its week does.
        XCTAssertNotNil(row.costs?.totalUSD)
        XCTAssertNil(row.costs?.weeklyUSD, "the week contains the mixed agent's unpriced usage")
        XCTAssertEqual(row.tokens?.weekly, 1_100 + 2_200 + 1_100, "all of the week's tokens are still known")
    }

    func testAbsorbedHeadlessChildWithUnpricedUsageWithholdsTheRootCost() throws {
        let root = try liveSession(pid: 8001, id: "a1b2c3d4-0000-4000-8000-000000000201", work: "shared-project",
                                   transcript: user(at: "2026-09-22T10:00:01Z")
                                    + assistant("msg_r1", model: Self.known, at: "2026-09-22T10:00:10Z"))
        let childId = "a1b2c3d4-0000-4000-8000-000000000202"
        try home.writeClaudeSession(pid: 8002, sessionId: childId, cwd: root.cwd, startedAt: "2026-09-22T10:05:00Z",
                                    status: nil)
        try home.write(user(at: "2026-09-22T10:05:01Z")
            + assistant("msg_c1", model: Self.unknown, at: "2026-09-22T10:05:10Z")
            + assistant("msg_c2", model: Self.known, at: "2026-09-22T10:05:20Z"),
                       to: home.claudeTranscript(cwd: root.cwd, sessionId: childId))
        let table = FixedProcessTable([root.process,
                                       CollectorProcess(pid: 8002, startedAt: ToolHome.date("2026-09-22T10:04:59Z"))])
        let row = try XCTUnwrap(try collector().collect(processes: table, now: ToolHome.now).sessions.first)
        XCTAssertEqual(row.id, root.id)
        XCTAssertEqual(row.tokens?.total, 1_100 + 2_200, "the child's usage counts in the root's tokens")
        XCTAssertNil(row.costs, "the child's unpriced usage is inside the root's sums")
        let child = try XCTUnwrap(row.children.first { $0.id == childId })
        XCTAssertEqual(child.tokens?.total, 2_200)
        XCTAssertNil(child.costs)
    }

    func testAbsorbedHeadlessChildFullyPricedKeepsTheRootCost() throws {
        let root = try liveSession(pid: 8001, id: "a1b2c3d4-0000-4000-8000-000000000201", work: "shared-project",
                                   transcript: user(at: "2026-09-22T10:00:01Z")
                                    + assistant("msg_r1", model: Self.known, at: "2026-09-22T10:00:10Z"))
        let childId = "a1b2c3d4-0000-4000-8000-000000000202"
        try home.writeClaudeSession(pid: 8002, sessionId: childId, cwd: root.cwd, startedAt: "2026-09-22T10:05:00Z",
                                    status: nil)
        try home.write(user(at: "2026-09-22T10:05:01Z")
            + assistant("msg_c1", model: Self.known, at: "2026-09-22T10:05:10Z"),
                       to: home.claudeTranscript(cwd: root.cwd, sessionId: childId))
        let table = FixedProcessTable([root.process,
                                       CollectorProcess(pid: 8002, startedAt: ToolHome.date("2026-09-22T10:04:59Z"))])
        let row = try XCTUnwrap(try collector().collect(processes: table, now: ToolHome.now).sessions.first)
        XCTAssertNotNil(row.costs?.totalUSD)
        XCTAssertNotNil(row.costs?.weeklyUSD)
        XCTAssertNotNil(row.children.first { $0.id == childId }?.costs?.totalUSD)
    }

    // MARK: Unread transcripts (review pass 1, finding 2)

    func testUnreadableTranscriptIsUnreadNotZero() throws {
        try XCTSkipIf(getuid() == 0, "root reads a 0000 file")
        let session = try liveSession(transcript: user(at: "2026-09-22T10:00:01Z")
            + assistant("msg_1", model: Self.known, at: "2026-09-22T10:00:10Z"))
        let table = FixedProcessTable([session.process])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: session.file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: session.file.path) }
        XCTAssertThrowsError(try collector().collect(processes: table, now: ToolHome.now)) {
            XCTAssertTrue($0 is ToolFilesUnreadable)
        }
        let state = CollectorState.collect(machineName: nil, now: ToolHome.now, collectors: [collector()],
                                           processes: table)
        XCTAssertEqual(state.unreadProviders, ["claude"])
        XCTAssertEqual(state.sessions.count, 0)
    }

    func testTranscriptThatTurnsUnreadableAfterAGoodReadIsUnreadNotStale() throws {
        try XCTSkipIf(getuid() == 0, "root reads a 0000 file")
        let session = try liveSession(transcript: user(at: "2026-09-22T10:00:01Z")
            + assistant("msg_1", model: Self.known, at: "2026-09-22T10:00:10Z"))
        let table = FixedProcessTable([session.process])
        let claude = collector()
        XCTAssertEqual(try claude.collect(processes: table, now: ToolHome.now).sessions.first?.tokens?.total, 1_100,
                       "control: the file reads while it is readable")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: session.file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: session.file.path) }
        XCTAssertThrowsError(try claude.collect(processes: table, now: ToolHome.now.addingTimeInterval(5)),
                             "the cached parse is not a current reading")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: session.file.path)
        XCTAssertEqual(try claude.collect(processes: table, now: ToolHome.now.addingTimeInterval(10))
                        .sessions.first?.tokens?.total, 1_100, "readable again: back to a reading")
    }

    func testUnreadableAgentTranscriptIsUnread() throws {
        try XCTSkipIf(getuid() == 0, "root reads a 0000 file")
        let session = try liveSession(transcript: user(at: "2026-09-22T10:00:01Z")
            + assistant("msg_1", model: Self.known, at: "2026-09-22T10:00:10Z"))
        let agent = agentFile(session, "scout02")
        try home.write(user(at: "2026-09-22T10:01:00Z")
            + assistant("msg_a1", model: Self.known, at: "2026-09-22T10:01:10Z"), to: agent)
        let table = FixedProcessTable([session.process])
        let claude = collector()
        XCTAssertEqual(try claude.collect(processes: table, now: ToolHome.now).sessions.first?.children.first?.tokens?.total,
                       1_100, "control: the agent reads while it is readable")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: agent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: agent.path) }
        XCTAssertThrowsError(try claude.collect(processes: table, now: ToolHome.now.addingTimeInterval(5)))
    }

    func testUnreadableWorkflowAgentAndJournalAreUnread() throws {
        try XCTSkipIf(getuid() == 0, "root reads a 0000 file")
        let session = try liveSession(transcript: user(at: "2026-09-22T10:00:01Z")
            + assistant("msg_1", model: Self.known, at: "2026-09-22T10:00:10Z"))
        let workflow = session.file.deletingPathExtension().appendingPathComponent("subagents/workflows/wf1")
        let agent = workflow.appendingPathComponent("agent-w01.jsonl")
        let journal = workflow.appendingPathComponent("journal.jsonl")
        try home.write(user(at: "2026-09-22T10:01:00Z")
            + assistant("msg_w1", model: Self.known, at: "2026-09-22T10:01:10Z"), to: agent)
        let table = FixedProcessTable([session.process])
        XCTAssertNoThrow(try collector().collect(processes: table, now: ToolHome.now),
                         "control: a workflow without a journal reads")
        try home.write("", to: journal)
        for broken in [agent, journal] {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: broken.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: broken.path) }
            XCTAssertThrowsError(try collector().collect(processes: table, now: ToolHome.now),
                                 "\(broken.lastPathComponent) is there but unreadable")
        }
    }

    func testMissingTranscriptIsStillNoTranscriptYet() throws {
        // Control: only a transcript that is not there is "no usage yet".
        let cwd = try home.makeWorkFolder("fresh-project")
        let id = "a1b2c3d4-0000-4000-8000-000000000300"
        try home.writeClaudeSession(pid: 8101, sessionId: id, cwd: cwd, startedAt: "2026-09-22T10:00:00Z", status: nil)
        let table = FixedProcessTable([CollectorProcess(pid: 8101, startedAt: ToolHome.date("2026-09-22T09:59:59Z"))])
        let row = try XCTUnwrap(try collector().collect(processes: table, now: ToolHome.now).sessions.first)
        XCTAssertEqual(row.id, id)
        XCTAssertNil(row.tokens)
        XCTAssertNil(row.costs)
    }

    func testTitleAndUsageResumeAfterCancellationInAMultibyteCharacter() throws {
        let title = "Révision"
        let line = "{\"type\":\"custom-title\",\"customTitle\":\"\(title)\"}\n"
        let prefix = line[..<(try XCTUnwrap(line.firstIndex(of: "é")))].utf8.count
        let padding = JSONLChunkReader.defaultChunkBytes - prefix - 2
        let transcript = String(repeating: " ", count: padding) + "\n" + line
            + assistant("msg_1", model: Self.known, at: "2026-09-22T10:00:10Z")
        let file = try liveSession(transcript: transcript).file
        let state = IncrementalParserState()
        ConversationParser.parseIncremental(from: file.path, into: state, isCancelled: { state.byteOffset > 0 })
        XCTAssertEqual(state.trailingBytes, Data("é".utf8.prefix(1)))
        XCTAssertNil(state.toolTitle)
        ConversationParser.parseIncremental(from: file.path, into: state)
        ConversationParser.parseIncremental(from: file.path, into: state)
        XCTAssertEqual(state.toolTitle, title)
        XCTAssertEqual(state.cumulativeTokens, 1_100)
        XCTAssertEqual(state.byteOffset, transcript.utf8.count)
    }

    func testAppendedLinesAreReadIncrementally() throws {
        let processes = try home.buildClaudeHome()
        let claude = collector()
        let first = try claude.collect(processes: processes, now: ToolHome.now)
        let beta = home.claudeTranscript(cwd: home.work.appendingPathComponent("beta-project").path,
                                         sessionId: ToolHome.betaSession)
        // Claude appends a turn (the test plays Claude here, not the collector).
        let handle = try FileHandle(forWritingTo: beta)
        handle.seekToEndOfFile()
        handle.write(Data("""
            {"type":"assistant","timestamp":"2026-09-22T10:02:00.000Z","message":{"id":"msg_V","model":"claude-opus-4-6","usage":{"input_tokens":60,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":8},"content":[{"type":"text","text":"More."}]}}

            """.utf8))
        try handle.close()
        try home.setModified(beta, ToolHome.writtenAt)
        let second = try claude.collect(processes: processes, now: ToolHome.now)
        func row(_ reading: CollectorReading) -> CollectorSession? {
            reading.sessions.first { $0.id == ToolHome.betaSession }
        }
        XCTAssertEqual(row(first)?.tokens?.total, 52)
        XCTAssertEqual(row(second)?.tokens?.total, 120)
        XCTAssertEqual(row(second)?.model, "claude-opus-4-6")
        // The first 52 tokens were in a transcript line that names no model,
        // so the total still holds unpriced usage: no cost, though the
        // latest model is priced (a total is not priced by its latest line).
        XCTAssertNil(row(second)?.costs)
    }
}
