import ClaudeVisualizerCore
import Foundation
import VisualizerCollectorKit
import XCTest

/// P3: Codex sessions and Codex's own rate limits from a fixture `~/.codex`
/// and a fake process table (docs/LINUX-COLLECTOR-PLAN.md, P3 row).
final class CodexCollectorTests: XCTestCase {
    private var home: ToolHome!

    override func setUpWithError() throws {
        home = try ToolHome()
    }

    override func tearDown() {
        home?.remove()
        home = nil
    }

    private func collector() -> CodexCollector {
        CodexCollector(homeDirectory: home.home, codexRoot: home.codexRoot, timeZone: ToolHome.utc)
    }

    func testGoldenRows() throws {
        let processes = try home.buildCodexHome()
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        try GoldenRows.assertMatches(reading, "codex-rows")
    }

    func testRowsAndLineage() throws {
        let processes = try home.buildCodexHome()
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        // The finished one-shot is not open (an untrusted `codex` holds it),
        // so it is no row.
        XCTAssertEqual(Set(reading.sessions.map(\.id)),
                       [ToolHome.codexRootId, ToolHome.codexSiblingId, ToolHome.codexOtherId])
        let root = try XCTUnwrap(reading.sessions.first { $0.id == ToolHome.codexRootId })
        XCTAssertEqual(root.displayName, "gamma-project")
        XCTAssertEqual(root.status, "available")
        XCTAssertEqual(root.model, "gpt-5.5")
        XCTAssertNil(root.backendProvider, "Codex's backend is not derived from the tool or the model")
        XCTAssertEqual(Set(root.children.map(\.id)), ["agent-1", ToolHome.codexHelperId])
        XCTAssertEqual(root.tokens?.total, 5_700, "the helper's usage counts in its root's totals")
        let scout = try XCTUnwrap(root.children.first { $0.id == "agent-1" })
        XCTAssertEqual(scout.role, "explorer")
        XCTAssertEqual(scout.model, "gpt-5.5")
        XCTAssertNil(scout.tokens, "a spawned agent's usage is in no file the collector read: unknown, not 0")
        XCTAssertNil(scout.costs)
        let helper = try XCTUnwrap(root.children.first { $0.id == ToolHome.codexHelperId })
        XCTAssertEqual(helper.role, "codex-session")
        XCTAssertEqual(helper.status, "available")
        XCTAssertEqual(helper.model, "gpt-5.5")
        XCTAssertNotNil(helper.costs, "gpt-5.5 is priced")
    }

    func testUnknownModelStaysUnknown() throws {
        let processes = try home.buildCodexHome()
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        let other = try XCTUnwrap(reading.sessions.first { $0.id == ToolHome.codexOtherId })
        XCTAssertNil(other.model)
        XCTAssertNil(other.costs)
        XCTAssertNil(other.contextLimit)
        XCTAssertNil(other.contextFraction)
        XCTAssertEqual(other.contextCapacitySource, .unavailable)
        let sibling = try XCTUnwrap(reading.sessions.first { $0.id == ToolHome.codexSiblingId })
        XCTAssertNil(sibling.model, "no model in the rollout: absent")
        XCTAssertNil(sibling.costs)
        XCTAssertNil(sibling.contextUsed, "no token count was read")
    }

    /// A lineage child without a model stays unknown (the Mac fills in
    /// `gpt-5.4`, which was never read).
    func testLineageChildWithoutModelStaysUnknown() throws {
        let executable = try home.installFakeCodexExecutable()
        let root = home.codexRollout("rollout-2026-09-22T10-00-00-\(ToolHome.codexRootId).jsonl")
        let child = home.codexRollout("rollout-2026-09-22T10-10-00-\(ToolHome.codexSiblingId).jsonl")
        try home.copy("codex/root.jsonl", to: root, modified: ToolHome.date("2026-09-22T10:25:30Z"))
        try home.copy("codex/same-cwd-no-model.jsonl", to: child, modified: ToolHome.date("2026-09-22T10:20:00Z"))
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                          openFiles: [5001: [root.path, child.path]])
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        XCTAssertEqual(reading.sessions.map(\.id), [ToolHome.codexRootId])
        let row = try XCTUnwrap(reading.sessions.first?.children.first { $0.id == ToolHome.codexSiblingId })
        XCTAssertEqual(row.role, "codex-session")
        XCTAssertEqual(row.displayName, "Rollout 1")
        XCTAssertNil(row.model)
        XCTAssertNil(row.costs)
    }

    func testRateLimitsFromRolloutTokenCounts() throws {
        let processes = try home.buildCodexHome()
        let limits = try XCTUnwrap(try collector().collect(processes: processes, now: ToolHome.now).rateLimits)
        XCTAssertEqual(limits.weeklySource, "Codex CLI rollout")
        XCTAssertNil(limits.weeklyAccountFingerprint, "the account is only in Codex's login file, never read")
        // The root's 10:25 reading wins the shared weekly window over the
        // finished one-shot's 08:04 reading; the model-specific window with a
        // later reset is not the account's.
        XCTAssertEqual(limits.weekly?.reportedPercent, 17)
        XCTAssertEqual(limits.weekly?.usagePercent, 17)
        XCTAssertEqual(limits.weekly?.resetsAt, ToolHome.date("2026-09-28T00:00:00Z"))
        XCTAssertEqual(limits.weeklyFetchedAt, ToolHome.date("2026-09-22T10:25:00Z"))
        XCTAssertEqual(limits.fiveHour?.usagePercent, 42)
        XCTAssertEqual(limits.fiveHour?.isStale, false)

        // An hour later the five-hour reading is too old to display; it is
        // absent, never a 0%.
        let later = try collector().collect(processes: processes, now: ToolHome.now.addingTimeInterval(3600)).rateLimits
        XCTAssertEqual(later?.fiveHour?.isStale, true)
        XCTAssertNil(later?.fiveHour?.usagePercent)
        XCTAssertEqual(later?.fiveHour?.reportedPercent, 42)
        XCTAssertEqual(later?.weekly?.usagePercent, 17)
    }

    func testNoCodexProcessKeepsTheQuotaButNoRows() throws {
        _ = try home.buildCodexHome()
        let reading = try collector().collect(processes: FixedProcessTable([]), now: ToolHome.now)
        XCTAssertEqual(reading.sessions, [])
        XCTAssertEqual(reading.rateLimits?.weekly?.reportedPercent, 17,
                       "a headless one-shot's reading is the account's freshest")
    }

    private struct NoFds: ProcessTable {
        let row: CollectorProcess
        func processes() -> [CollectorProcess] { [row] }
        func process(pid: Int32) -> CollectorProcess? { pid == row.pid ? row : nil }
        func openFilePaths(pid: Int32) -> [String]? { nil }
    }

    func testUnreadableOpenFilesOfALiveCodexAreUnread() throws {
        let executable = try home.installFakeCodexExecutable()
        try home.copy("codex/root.jsonl",
                      to: home.codexRollout("rollout-2026-09-22T10-00-00-\(ToolHome.codexRootId).jsonl"))
        let table = NoFds(row: CollectorProcess(pid: 5001, executablePath: executable))
        XCTAssertThrowsError(try collector().collect(processes: table, now: ToolHome.now))
    }

    func testToolFilesAreUnchanged() throws {
        let processes = try home.buildCodexHome()
        let before = try FileTreeSnapshot(home.home)
        let codex = collector()
        _ = try codex.collect(processes: processes, now: ToolHome.now)
        _ = try codex.collect(processes: processes, now: ToolHome.now.addingTimeInterval(5))
        XCTAssertEqual(try FileTreeSnapshot(home.home), before, "no Codex file was written, replaced or touched")
    }

    func testMissingCodexFolderIsEmptyNotUnread() throws {
        let reading = try collector().collect(processes: FixedProcessTable([]), now: ToolHome.now)
        XCTAssertEqual(reading.sessions, [])
        XCTAssertNil(reading.rateLimits)
    }

    // MARK: Stock npm install (review pass 1, finding 1)

    /// The root rollout, open by a process whose executable is `executable`.
    private func rootOpenBy(executable: String) throws -> FixedProcessTable {
        let root = home.codexRollout("rollout-2026-09-22T10-00-00-\(ToolHome.codexRootId).jsonl")
        try home.copy("codex/root.jsonl", to: root, modified: ToolHome.date("2026-09-22T10:25:30Z"))
        return FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                 openFiles: [5001: [root.path]])
    }

    func testStockNpmNativeExecutablesAreTrusted() throws {
        for layout in [ToolHome.npmPlatformPackageNested, ToolHome.npmPlatformPackageHoisted, ToolHome.npmNativeVendor]
            + ToolHome.npmLegacyLayouts {
            let fresh = try ToolHome()
            home.remove()
            home = fresh
            let executable = try fresh.installFakeNpmCodexExecutable(layout)
            let reading = try collector().collect(processes: try rootOpenBy(executable: executable), now: ToolHome.now)
            XCTAssertEqual(reading.sessions.map(\.id), [ToolHome.codexRootId], "stock npm layout \(layout)")
            XCTAssertEqual(reading.sessions.first?.status, "available", layout)
        }
    }

    func testStockNpmExecutableThroughASymlinkIsTrusted() throws {
        // `npm i -g` links the launcher in a bin folder; a process can also
        // name the native binary through a link.
        let real = try home.installFakeNpmCodexExecutable(ToolHome.npmPlatformPackageNested)
        let link = home.home.appendingPathComponent(".npm-global/bin/codex")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: real)
        let reading = try collector().collect(processes: try rootOpenBy(executable: link.path), now: ToolHome.now)
        XCTAssertEqual(reading.sessions.map(\.id), [ToolHome.codexRootId])
    }

    func testLookalikeNpmExecutablesAreRefused() throws {
        let refused: [(String, Int)] = [
            // Not the shape npm writes.
            ("@evil/codex/vendor/aarch64-unknown-linux-musl/codex/codex", 0o755),
            ("@openai/codex/vendor/aarch64-unknown-linux-musl/codex/helper", 0o755),
            ("@openai/codex/vendor/aarch64-unknown-linux-musl/extra/codex/codex", 0o755),
            ("@openai/codex/bin/codex", 0o755),
            ("@openai/codex-other/vendor/aarch64-unknown-linux-musl/codex/codex", 0o755),
            // A build for another CPU or OS than the package it sits in.
            ("@openai/codex-linux-arm64/vendor/x86_64-unknown-linux-musl/codex/codex", 0o755),
            ("@openai/codex/vendor/aarch64-apple-darwin/codex/codex", 0o755),
            // Right place, but not a safe executable.
            (ToolHome.npmNativeVendor, 0o644),
            (ToolHome.npmPlatformPackageHoisted, 0o775),
            (ToolHome.npmPlatformPackageNested, 0o757),
            // The current `bin/` layout, but not its shape.
            ("@evil/codex/vendor/aarch64-unknown-linux-musl/bin/codex", 0o755),
            ("@openai/codex/vendor/aarch64-unknown-linux-musl/bin/helper", 0o755),
            ("@openai/codex/vendor/aarch64-unknown-linux-musl/sbin/codex", 0o755),
            ("@openai/codex/vendor/aarch64-unknown-linux-musl/extra/bin/codex", 0o755),
            ("@openai/codex/vendor/bin/codex", 0o755),
            ("@openai/codex-linux-x64/vendor/aarch64-unknown-linux-musl/bin/codex", 0o755),
            ("@openai/codex/vendor/x86_64-pc-windows-msvc/bin/codex", 0o755),
            (ToolHome.npmLegacyLayouts[0], 0o757),
        ]
        for (layout, permissions) in refused {
            let fresh = try ToolHome()
            home.remove()
            home = fresh
            let executable = try fresh.installFakeNpmCodexExecutable(layout, permissions: permissions)
            let reading = try collector().collect(processes: try rootOpenBy(executable: executable), now: ToolHome.now)
            XCTAssertEqual(reading.sessions, [], "\(layout) (mode \(String(permissions, radix: 8))) is not a stock install")
        }
    }

    func testNpmShapedFolderOutsideNodeModulesIsRefused() throws {
        let url = home.work.appendingPathComponent("@openai/codex/vendor/aarch64-unknown-linux-musl/codex/codex")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        let reading = try collector().collect(processes: try rootOpenBy(executable: url.path), now: ToolHome.now)
        XCTAssertEqual(reading.sessions, [])
    }

    // MARK: Unread rollouts (review pass 1, finding 2)

    func testUnreadableRolloutIsUnreadNotZero() throws {
        try XCTSkipIf(getuid() == 0, "root reads a 0000 file")
        let executable = try home.installFakeCodexExecutable()
        let processes = try rootOpenBy(executable: executable)
        let rollout = home.codexRollout("rollout-2026-09-22T10-00-00-\(ToolHome.codexRootId).jsonl")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: rollout.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rollout.path) }
        XCTAssertThrowsError(try collector().collect(processes: processes, now: ToolHome.now)) {
            XCTAssertTrue($0 is ToolFilesUnreadable)
        }
        let state = CollectorState.collect(machineName: nil, now: ToolHome.now, collectors: [collector()],
                                           processes: processes)
        XCTAssertEqual(state.unreadProviders, ["codex"])
        XCTAssertEqual(state.sessions.count, 0)
    }

    func testRolloutThatTurnsUnreadableAfterAGoodReadIsUnreadNotStale() throws {
        try XCTSkipIf(getuid() == 0, "root reads a 0000 file")
        let executable = try home.installFakeCodexExecutable()
        let processes = try rootOpenBy(executable: executable)
        let rollout = home.codexRollout("rollout-2026-09-22T10-00-00-\(ToolHome.codexRootId).jsonl")
        let codex = collector()
        let good = try codex.collect(processes: processes, now: ToolHome.now)
        XCTAssertEqual(good.sessions.first?.tokens?.total, 1_200, "control: the file reads while it is readable")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: rollout.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rollout.path) }
        XCTAssertThrowsError(try codex.collect(processes: processes, now: ToolHome.now.addingTimeInterval(5)),
                             "the cached parse is not a current reading")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rollout.path)
        XCTAssertEqual(try codex.collect(processes: processes, now: ToolHome.now.addingTimeInterval(10))
                        .sessions.first?.tokens?.total, 1_200, "readable again: back to a reading")
    }

    func testUnreadableUnopenedRolloutOfTheQuotaHarvestIsUnread() throws {
        try XCTSkipIf(getuid() == 0, "root reads a 0000 file")
        // A finished one-shot no process holds still feeds the account quota.
        let finished = home.codexRollout("rollout-2026-09-22T08-00-00-\(ToolHome.codexFinishedId).jsonl")
        try home.copy("codex/finished-one-shot.jsonl", to: finished, modified: ToolHome.date("2026-09-22T08:05:00Z"))
        XCTAssertNotNil(try collector().collect(processes: FixedProcessTable([]), now: ToolHome.now).rateLimits,
                        "control: readable, it carries the reading")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: finished.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: finished.path) }
        XCTAssertThrowsError(try collector().collect(processes: FixedProcessTable([]), now: ToolHome.now))
    }

    func testMissingRolloutIsNotAFailure() throws {
        // Control: a rollout that vanished (a process still names it) is not
        // a read failure, and nothing cached from before is shown for it.
        let executable = try home.installFakeCodexExecutable()
        let processes = try rootOpenBy(executable: executable)
        let rollout = home.codexRollout("rollout-2026-09-22T10-00-00-\(ToolHome.codexRootId).jsonl")
        let codex = collector()
        XCTAssertEqual(try codex.collect(processes: processes, now: ToolHome.now).sessions.first?.tokens?.total, 1_200)
        try FileManager.default.removeItem(at: rollout)
        let after = try codex.collect(processes: processes, now: ToolHome.now)
        XCTAssertNil(after.sessions.first?.tokens)
        XCTAssertNil(after.sessions.first?.model)
    }

    // MARK: Token totals that were never recorded (review pass 1, finding 4)

    private func tokenCount(total: Int, at stamp: String) -> String {
        """
        {"timestamp":"\(stamp)","type":"event_msg","payload":{"type":"token_count","info":{"model_context_window":258400,"total_token_usage":{"input_tokens":\(total),"cached_input_tokens":0,"output_tokens":0,"total_tokens":\(total)},"last_token_usage":{"input_tokens":\(total),"cached_input_tokens":0,"output_tokens":0}}}}

        """
    }

    private func sessionMeta(_ id: String, cwd: String, parent: String? = nil, model: String? = "gpt-5.5") -> String {
        let parentField = parent.map { ",\"parent_thread_id\":\"\($0)\"" } ?? ""
        let modelField = model.map { ",\"model\":\"\($0)\"" } ?? ""
        return "{\"timestamp\":\"2026-09-22T10:00:00.000Z\",\"type\":\"session_meta\",\"payload\":{\"id\":\"\(id)\",\"cwd\":\"\(cwd)\",\"timestamp\":\"2026-09-22T10:00:00.000Z\"\(parentField)\(modelField)}}\n"
    }

    func testRolloutWithoutATokenCountHasNoTokenTotals() throws {
        let executable = try home.installFakeCodexExecutable()
        let rollout = home.codexRollout("rollout-2026-09-22T10-00-00-\(ToolHome.codexRootId).jsonl")
        try home.write(sessionMeta(ToolHome.codexRootId, cwd: "/work/gamma-project"), to: rollout,
                       modified: ToolHome.date("2026-09-22T10:25:30Z"))
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                          openFiles: [5001: [rollout.path]])
        let row = try XCTUnwrap(try collector().collect(processes: processes, now: ToolHome.now).sessions.first)
        XCTAssertEqual(row.id, ToolHome.codexRootId)
        XCTAssertNil(row.tokens, "no token_count was recorded: unknown, not 0")
        XCTAssertNil(row.costs)
    }

    func testExplicitZeroTokenCountIsAnObservedZero() throws {
        let executable = try home.installFakeCodexExecutable()
        let rollout = home.codexRollout("rollout-2026-09-22T10-00-00-\(ToolHome.codexRootId).jsonl")
        try home.write(sessionMeta(ToolHome.codexRootId, cwd: "/work/gamma-project")
                        + tokenCount(total: 0, at: "2026-09-22T10:00:02.000Z"),
                       to: rollout, modified: ToolHome.date("2026-09-22T10:25:30Z"))
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                          openFiles: [5001: [rollout.path]])
        let row = try XCTUnwrap(try collector().collect(processes: processes, now: ToolHome.now).sessions.first)
        XCTAssertEqual(row.tokens, CollectorTokens(total: 0, weekly: 0), "the rollout reported 0: a real zero")
    }

    func testTokenCountWithoutTotalsIsNotAnObservation() throws {
        // A `token_count` that carries only rate limits (no `info`) records
        // no token total.
        let executable = try home.installFakeCodexExecutable()
        let rollout = home.codexRollout("rollout-2026-09-22T10-00-00-\(ToolHome.codexRootId).jsonl")
        try home.write(sessionMeta(ToolHome.codexRootId, cwd: "/work/gamma-project") + """
            {"timestamp":"2026-09-22T10:00:02.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":5.0,"window_minutes":300,"resets_at":1790078400}}}}

            """, to: rollout, modified: ToolHome.date("2026-09-22T10:25:30Z"))
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                          openFiles: [5001: [rollout.path]])
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        XCTAssertNil(reading.sessions.first?.tokens)
        XCTAssertNotNil(reading.rateLimits, "the rate limits it did record still stand")
    }

    func testTokenCountAppendedLaterBecomesObserved() throws {
        let executable = try home.installFakeCodexExecutable()
        let rollout = home.codexRollout("rollout-2026-09-22T10-00-00-\(ToolHome.codexRootId).jsonl")
        try home.write(sessionMeta(ToolHome.codexRootId, cwd: "/work/gamma-project"), to: rollout,
                       modified: ToolHome.date("2026-09-22T10:25:30Z"))
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                          openFiles: [5001: [rollout.path]])
        let codex = collector()
        XCTAssertNil(try codex.collect(processes: processes, now: ToolHome.now).sessions.first?.tokens)
        // Codex appends a token count (the test plays Codex here).
        let handle = try FileHandle(forWritingTo: rollout)
        handle.seekToEndOfFile()
        handle.write(Data(tokenCount(total: 700, at: "2026-09-22T10:26:00.000Z").utf8))
        try handle.close()
        try home.setModified(rollout, ToolHome.date("2026-09-22T10:26:01Z"))
        XCTAssertEqual(try codex.collect(processes: processes, now: ToolHome.now).sessions.first?.tokens?.total, 700)
    }

    func testLineageChildWithoutATokenCountHasNoTokens() throws {
        let executable = try home.installFakeCodexExecutable()
        let root = home.codexRollout("rollout-2026-09-22T10-00-00-\(ToolHome.codexRootId).jsonl")
        let child = home.codexRollout("rollout-2026-09-22T10-12-00-\(ToolHome.codexHelperId).jsonl")
        try home.write(sessionMeta(ToolHome.codexRootId, cwd: "/work/gamma-project")
                        + tokenCount(total: 500, at: "2026-09-22T10:00:02.000Z"),
                       to: root, modified: ToolHome.date("2026-09-22T10:25:30Z"))
        try home.write(sessionMeta(ToolHome.codexHelperId, cwd: "/work/gamma-project", parent: ToolHome.codexRootId),
                       to: child, modified: ToolHome.date("2026-09-22T10:22:00Z"))
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                          openFiles: [5001: [root.path, child.path]])
        let row = try XCTUnwrap(try collector().collect(processes: processes, now: ToolHome.now).sessions.first)
        XCTAssertEqual(row.id, ToolHome.codexRootId)
        XCTAssertEqual(row.tokens?.total, 500, "the root's own observed total stands")
        let helper = try XCTUnwrap(row.children.first { $0.id == ToolHome.codexHelperId })
        XCTAssertNil(helper.tokens, "the helper recorded no token count: unknown, not 0")
        XCTAssertNil(helper.costs)

        // The same helper with an explicit zero count is an observed zero.
        try home.write(sessionMeta(ToolHome.codexHelperId, cwd: "/work/gamma-project", parent: ToolHome.codexRootId)
                        + tokenCount(total: 0, at: "2026-09-22T10:00:02.000Z"),
                       to: child, modified: ToolHome.date("2026-09-22T10:22:00Z"))
        let again = try XCTUnwrap(try collector().collect(processes: processes, now: ToolHome.now).sessions.first)
        XCTAssertEqual(again.children.first { $0.id == ToolHome.codexHelperId }?.tokens, CollectorTokens(total: 0))
    }

    func testRootWithoutATokenCountButAnObservedChildKeepsTheKnownTokens() throws {
        let executable = try home.installFakeCodexExecutable()
        let root = home.codexRollout("rollout-2026-09-22T10-00-00-\(ToolHome.codexRootId).jsonl")
        let child = home.codexRollout("rollout-2026-09-22T10-12-00-\(ToolHome.codexHelperId).jsonl")
        try home.write(sessionMeta(ToolHome.codexRootId, cwd: "/work/gamma-project"), to: root,
                       modified: ToolHome.date("2026-09-22T10:25:30Z"))
        try home.write(sessionMeta(ToolHome.codexHelperId, cwd: "/work/gamma-project", parent: ToolHome.codexRootId)
                        + tokenCount(total: 300, at: "2026-09-22T10:00:02.000Z"),
                       to: child, modified: ToolHome.date("2026-09-22T10:22:00Z"))
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                          openFiles: [5001: [root.path, child.path]])
        let row = try XCTUnwrap(try collector().collect(processes: processes, now: ToolHome.now).sessions.first)
        XCTAssertEqual(row.tokens?.total, 300, "the one recorded count is the root's known total")
        XCTAssertEqual(row.children.first { $0.id == ToolHome.codexHelperId }?.tokens?.total, 300)
    }

    // MARK: Usage in a model without a price (review pass 2, finding 2)

    private func turnContext(model: String, at stamp: String) -> String {
        "{\"timestamp\":\"\(stamp)\",\"type\":\"turn_context\",\"payload\":{\"model\":\"\(model)\"}}\n"
    }

    /// The root rollout with `body`, open by a trusted Codex.
    private func openRoot(_ body: String) throws -> (FixedProcessTable, URL) {
        let executable = try home.installFakeCodexExecutable()
        let rollout = home.codexRollout("rollout-2026-09-22T10-00-00-\(ToolHome.codexRootId).jsonl")
        try home.write(body, to: rollout, modified: ToolHome.date("2026-09-22T10:25:30Z"))
        return (FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                  openFiles: [5001: [rollout.path]]), rollout)
    }

    func testLargeRolloutKeepsItsOffsetThroughOneFailedProcessListing() throws {
        let filler = "{\"type\":\"response_item\",\"payload\":{\"type\":\"other\",\"text\":\""
            + String(repeating: "a", count: JSONLChunkReader.defaultChunkBytes) + "\"}}\n"
        let (table, file) = try openRoot(sessionMeta(ToolHome.codexRootId, cwd: "/work/fixture") + filler
            + tokenCount(total: 500, at: "2026-09-22T10:00:02Z"))
        let reader = collector()
        func total(_ processes: ProcessTable) throws -> Int? {
            try reader.collect(processes: processes, now: ToolHome.now).sessions.first?.tokens?.total
        }
        XCTAssertEqual(try total(table), 500)
        let unavailable = NoFds(row: try XCTUnwrap(table.rows.first))
        XCTAssertThrowsError(try total(unavailable), "a cached parser is never a current observation")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(tokenCount(total: 700, at: "2026-09-22T10:01:02Z").utf8))
        try handle.close()
        let before = try CollectorGrowingRolloutTests.readBytes()
        XCTAssertEqual(try total(table), 700)
        XCTAssertLessThan(try CollectorGrowingRolloutTests.readBytes() - before, 1_048_576)
        // This is a bounded grace period. An unused parser still leaves the
        // cache when the path stays out of the reader's selection.
        XCTAssertThrowsError(try total(unavailable))
        XCTAssertThrowsError(try total(unavailable))
        let afterTwoMisses = try CollectorGrowingRolloutTests.readBytes()
        XCTAssertEqual(try total(table), 700)
        XCTAssertGreaterThan(try CollectorGrowingRolloutTests.readBytes() - afterTwoMisses,
                             JSONLChunkReader.defaultChunkBytes)
    }

    func testCancelledReadResumesAcrossUTF8AndLineBoundaries() throws {
        let meta = sessionMeta(ToolHome.codexRootId, cwd: "/work/🌱")
        let start = try XCTUnwrap(meta.range(of: "🌱")).lowerBound
        // Exactly two bytes of this four-byte scalar are in the first chunk.
        let padding = JSONLChunkReader.defaultChunkBytes - meta[..<start].utf8.count - 2
        let body = String(repeating: " ", count: padding - 1) + "\n" + meta
            + "\r\nmalformed\n" + tokenCount(total: 700, at: "2026-09-22T10:01:02Z")
        let (_, file) = try openRoot(body)
        let state = CodexParserState()
        var checks = 0
        CodexParser.parseIncremental(from: file.path, into: state, isCancelled: {
            checks += 1
            return checks > 1
        })
        XCTAssertEqual(state.byteOffset, JSONLChunkReader.defaultChunkBytes)
        XCTAssertEqual(state.trailingBytes, Data("🌱".utf8.prefix(2)))
        XCTAssertNil(state.sessionId)
        XCTAssertFalse(state.recordedTokenTotal)
        CodexParser.parseIncremental(from: file.path, into: state)
        XCTAssertEqual(state.cwd, "/work/🌱")
        XCTAssertEqual(state.cumulativeTokens, 700)
        XCTAssertTrue(state.trailingFragment.isEmpty && state.trailingBytes.isEmpty)
        XCTAssertEqual(state.byteOffset, body.utf8.count)
    }

    func testAppendDuringReadWaitsForTheNextPassAndOnlyCompleteRecordsCount() throws {
        let first = sessionMeta(ToolHome.codexRootId, cwd: "/work/fixture")
            + tokenCount(total: 700, at: "2026-09-22T10:01:02Z")
        let (_, file) = try openRoot(first)
        let stream = try FileHandle(forWritingTo: file)
        defer { try? stream.close() }
        try stream.seekToEnd()
        let next = Data(tokenCount(total: 900, at: "2026-09-22T10:02:02Z").utf8.dropLast())
        let state = CodexParserState()
        var appended = false
        CodexParser.parseIncremental(from: file.path, into: state, isCancelled: {
            if !appended {
                do { try stream.write(contentsOf: next) } catch { XCTFail("Fixture append failed") }
                appended = true
            }
            return false
        })
        XCTAssertTrue(appended)
        XCTAssertEqual(state.byteOffset, first.utf8.count, "a poll never chases the writer")
        XCTAssertEqual(state.cumulativeTokens, 700)
        CodexParser.parseIncremental(from: file.path, into: state)
        XCTAssertEqual(state.byteOffset, first.utf8.count + next.count)
        XCTAssertEqual(state.cumulativeTokens, 700, "the last record has no newline yet")
        try stream.write(contentsOf: Data("\r\n".utf8))
        CodexParser.parseIncremental(from: file.path, into: state)
        CodexParser.parseIncremental(from: file.path, into: state)
        XCTAssertEqual(state.cumulativeTokens, 900)
        XCTAssertTrue(state.trailingFragment.isEmpty)
    }

    func testUsageCursorStopsAtTheSampledSizeAndNeverCommitsAShortRead() throws {
        let first = sessionMeta(ToolHome.codexRootId, cwd: "/work/fixture")
            + tokenCount(total: 700, at: "2026-09-22T10:01:02Z")
        let second = tokenCount(total: 900, at: "2026-09-22T10:02:02Z")
        let (_, url) = try openRoot(first + second)
        let available = first.utf8.count + second.utf8.count
        func read(size: Int, after previous: CLILedgerFileRead? = nil,
                  cancelled: () -> Bool = { false }) -> CLILedgerFileRead? {
            let file = CLILedgerSourceFile(lane: .codexCLI, path: url.path, cursorID: "fixture",
                                           sessionID: ToolHome.codexRootId, parentSessionID: nil,
                                           sizeBytes: Int64(size), modifiedMs: 0)
            return CLILedgerReader.read(file: file, from: previous?.position,
                                        basis: previous?.basis ?? UsageLedgerCursorBasis(),
                                        byteBudget: .max, coverage: .everything, chunkBytes: 17, isCancelled: cancelled)
        }
        // Discovery saw only part of the second line. Even though it is now
        // complete, leave it for the next round and count its delta once.
        let prefix = try XCTUnwrap(read(size: available - 1))
        XCTAssertEqual(prefix.position.byteOffset, Int64(first.utf8.count))
        XCTAssertEqual(prefix.buckets.values.reduce(0) { $0 + $1.totalTokens }, 700)
        var checks = 0
        XCTAssertNil(read(size: available, after: prefix) {
            checks += 1
            return checks >= 2
        }, "discard an interrupted import and resume from the last durable cursor")
        XCTAssertEqual(checks, 2)
        let suffix = try XCTUnwrap(read(size: available, after: prefix))
        XCTAssertEqual(suffix.position.byteOffset, Int64(available))
        XCTAssertEqual(suffix.buckets.values.reduce(0) { $0 + $1.totalTokens }, 200)
        XCTAssertNil(read(size: available + 1, after: prefix), "a shortened file must be rediscovered")
    }

    func testUnpricedThenPricedUsageHasNoCost() throws {
        // 100,000 tokens in a model without a price, then 100 in gpt-5.5:
        // the gpt-5.5 price of the last 100 is not the session's cost.
        let (processes, _) = try openRoot(
            sessionMeta(ToolHome.codexRootId, cwd: "/work/gamma-project", model: "fixture-unpriced-model")
                + tokenCount(total: 100_000, at: "2026-09-22T10:00:02.000Z")
                + turnContext(model: "gpt-5.5", at: "2026-09-22T10:01:00.000Z")
                + tokenCount(total: 100_100, at: "2026-09-22T10:01:02.000Z"))
        let row = try XCTUnwrap(try collector().collect(processes: processes, now: ToolHome.now).sessions.first)
        XCTAssertEqual(row.model, "gpt-5.5")
        XCTAssertEqual(row.tokens, CollectorTokens(total: 100_100, weekly: 100_100), "the tokens are known")
        XCTAssertNil(row.costs, "part of the usage has no price: the cost is unknown, not the priced part")
    }

    func testPricedUsageOnlyKeepsItsCost() throws {
        // Control: the same rollout all in gpt-5.5 keeps its price.
        let (processes, _) = try openRoot(
            sessionMeta(ToolHome.codexRootId, cwd: "/work/gamma-project", model: "gpt-5.5")
                + tokenCount(total: 100_000, at: "2026-09-22T10:00:02.000Z")
                + turnContext(model: "gpt-5.5", at: "2026-09-22T10:01:00.000Z")
                + tokenCount(total: 100_100, at: "2026-09-22T10:01:02.000Z"))
        let row = try XCTUnwrap(try collector().collect(processes: processes, now: ToolHome.now).sessions.first)
        let costs = try XCTUnwrap(row.costs)
        XCTAssertGreaterThan(try XCTUnwrap(costs.totalUSD), 0.0005, "all 100,100 tokens are priced")
        XCTAssertEqual(costs.totalUSD, costs.weeklyUSD)
    }

    func testUnpricedUsageBeforeTheWeekKeepsOnlyTheWeeklyCost() throws {
        // The unpriced usage is from last week; this week's is all priced.
        let (processes, _) = try openRoot(
            sessionMeta(ToolHome.codexRootId, cwd: "/work/gamma-project", model: "fixture-unpriced-model")
                + tokenCount(total: 100_000, at: "2026-09-20T10:00:02.000Z")
                + turnContext(model: "gpt-5.5", at: "2026-09-22T10:01:00.000Z")
                + tokenCount(total: 100_100, at: "2026-09-22T10:01:02.000Z"))
        let row = try XCTUnwrap(try collector().collect(processes: processes, now: ToolHome.now).sessions.first)
        XCTAssertEqual(row.tokens, CollectorTokens(total: 100_100, weekly: 100))
        let costs = try XCTUnwrap(row.costs)
        XCTAssertNil(costs.totalUSD, "the lifetime sum has unpriced usage")
        XCTAssertNotNil(costs.weeklyUSD, "this week's usage is all priced")
    }

    func testUnpricedUsageAppendedLaterWithdrawsTheCost() throws {
        let (processes, rollout) = try openRoot(
            sessionMeta(ToolHome.codexRootId, cwd: "/work/gamma-project", model: "gpt-5.5")
                + tokenCount(total: 500, at: "2026-09-22T10:00:02.000Z"))
        let codex = collector()
        XCTAssertNotNil(try codex.collect(processes: processes, now: ToolHome.now).sessions.first?.costs,
                        "control: priced so far")
        // Codex switches to an unpriced model and back (the test plays Codex).
        let handle = try FileHandle(forWritingTo: rollout)
        handle.seekToEndOfFile()
        handle.write(Data((turnContext(model: "fixture-unpriced-model", at: "2026-09-22T10:20:00.000Z")
            + tokenCount(total: 90_000, at: "2026-09-22T10:20:02.000Z")
            + turnContext(model: "gpt-5.5", at: "2026-09-22T10:21:00.000Z")
            + tokenCount(total: 90_100, at: "2026-09-22T10:21:02.000Z")).utf8))
        try handle.close()
        try home.setModified(rollout, ToolHome.date("2026-09-22T10:25:40Z"))
        let row = try XCTUnwrap(try codex.collect(processes: processes, now: ToolHome.now).sessions.first)
        XCTAssertEqual(row.tokens?.total, 90_100)
        XCTAssertNil(row.costs, "the appended unpriced usage is read incrementally too")
    }

    func testLineageChildWithUnpricedUsageWithholdsItsAndItsRootsCost() throws {
        let executable = try home.installFakeCodexExecutable()
        let root = home.codexRollout("rollout-2026-09-22T10-00-00-\(ToolHome.codexRootId).jsonl")
        let child = home.codexRollout("rollout-2026-09-22T10-12-00-\(ToolHome.codexHelperId).jsonl")
        try home.write(sessionMeta(ToolHome.codexRootId, cwd: "/work/gamma-project")
                        + tokenCount(total: 500, at: "2026-09-22T10:00:02.000Z"),
                       to: root, modified: ToolHome.date("2026-09-22T10:25:30Z"))
        try home.write(sessionMeta(ToolHome.codexHelperId, cwd: "/work/gamma-project", parent: ToolHome.codexRootId,
                                   model: "fixture-unpriced-model")
                        + tokenCount(total: 4_000, at: "2026-09-22T10:12:02.000Z")
                        + turnContext(model: "gpt-5.5", at: "2026-09-22T10:13:00.000Z")
                        + tokenCount(total: 4_100, at: "2026-09-22T10:13:02.000Z"),
                       to: child, modified: ToolHome.date("2026-09-22T10:22:00Z"))
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                          openFiles: [5001: [root.path, child.path]])
        let row = try XCTUnwrap(try collector().collect(processes: processes, now: ToolHome.now).sessions.first)
        XCTAssertEqual(row.id, ToolHome.codexRootId)
        XCTAssertEqual(row.tokens?.total, 4_600)
        XCTAssertNil(row.costs, "the root's sums include the helper's unpriced usage")
        let helper = try XCTUnwrap(row.children.first { $0.id == ToolHome.codexHelperId })
        XCTAssertEqual(helper.tokens?.total, 4_100)
        XCTAssertNil(helper.costs)
    }

    /// The reading as the Mac receives it: the collector document through
    /// `NetworkStateProjection` and `PeerState.decode`.
    func testBackgroundCommandReachesPeerAsOneShell() throws {
        let (processes, _) = try openRoot(sessionMeta(ToolHome.codexRootId, cwd: "/work/gamma-project") + #"""
            {"timestamp":"2026-09-22T10:00:02.000Z","type":"response_item","payload":{"type":"function_call","call_id":"f1","name":"exec_command","arguments":"{\"cmd\":\"sleep 300\"}"}}
            {"timestamp":"2026-09-22T10:00:03.000Z","type":"response_item","payload":{"type":"function_call_output","call_id":"f1","output":"Process running with session ID 777\nOutput:\n"}}

            """#)
        let state = CollectorState.collect(machineName: "linux-fixture", now: ToolHome.now,
                                           collectors: [collector()], processes: processes)
        let peer = try PeerState.decode(try NetworkStateProjection.encode(try state.encoded()))
        let root = try XCTUnwrap(peer.sessions.first)
        XCTAssertEqual(root.shellCount, 1)
        XCTAssertEqual(root.monitorCount, 0)
        XCTAssertEqual(root.operationalState, "agentsWorking")
        XCTAssertFalse(PeerRules.hasActiveWork(root))
    }

    func testThroughProjectionAndPeerDecode() throws {
        let codexProcesses = try home.buildCodexHome()
        let claudeProcesses = try home.buildClaudeHome()
        let processes = FixedProcessTable(codexProcesses.rows + claudeProcesses.rows,
                                          openFiles: codexProcesses.openFiles)
        let state = CollectorState.collect(
            machineName: "linux-fixture", now: ToolHome.now,
            collectors: [ClaudeCodeCollector(claudeRoot: home.claudeRoot, timeZone: ToolHome.utc), collector()],
            processes: processes)
        XCTAssertEqual(state.unreadProviders, [])
        XCTAssertNil(state.rateLimits["claude"])
        let peer = try PeerState.decode(try NetworkStateProjection.encode(try state.encoded()))
        XCTAssertEqual(Set(peer.sessions.map(\.provider)), ["claude", "codex"])
        XCTAssertEqual(peer.sessions.filter { $0.provider == "codex" }.count, 3)
        // Ids are pseudonymised by the projection; models arrive as read.
        XCTAssertEqual(Set(peer.sessions.filter { $0.provider == "codex" }.compactMap(\.model)), ["gpt-5.5"])
        XCTAssertEqual(Set(peer.sessions.filter { $0.provider == "claude" }.compactMap(\.model)), ["claude-opus-5-5"])
        XCTAssertEqual(peer.rateLimits?["codex"]?.weekly?.usagePercent, 17)
        XCTAssertEqual(peer.rateLimits?["codex"]?.weeklySource, "Codex CLI rollout")
        XCTAssertNil(peer.rateLimits?["claude"]?.weekly)
    }
}
