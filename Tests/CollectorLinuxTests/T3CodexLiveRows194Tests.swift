@testable import ClaudeVisualizerCore
import Foundation
import Glibc
@testable import VisualizerCollectorKit
import XCTest

/// #194 (review of #197): live Codex rows from T3 Code's own Codex folders
/// that hold sessions of their own. Their rollouts are rows like the primary
/// folder's, one per session, but never feed the account's limits; the trust
/// rule for the Codex executable is unchanged. Synthetic homes only.
final class T3CodexLiveRows194Tests: XCTestCase {
    private var home: ToolHome!
    private var codexWork: URL { home.home.appendingPathComponent("codex-work", isDirectory: true) }
    private var settings: URL { home.home.appendingPathComponent(".t3/userdata/settings.json") }
    private let t3Id = "00000000-0000-4000-8000-0000000c0194"
    private let t3ChildId = "00000000-0000-4000-8000-0000000c0195"

    override func setUpWithError() throws {
        home = try ToolHome()
    }

    override func tearDown() {
        home?.remove()
        home = nil
    }

    private func t3Rollout(_ name: String, in folder: URL? = nil) -> URL {
        (folder ?? codexWork).appendingPathComponent("sessions/2026/09/22/\(name)")
    }

    /// T3 Code's settings name `~/codex-work` for a Codex instance.
    private func declareCodexWork() throws {
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["providerInstances": [
            "codex-work": ["driver": "codex", "config": ["homePath": "~/codex-work"]]]]).write(to: settings)
        try FileManager.default.createDirectory(at: codexWork.appendingPathComponent("sessions"), withIntermediateDirectories: true)
    }

    private func registry(environment: [String: String] = [:]) -> SourceRegistry {
        SourceRegistry(environment: environment, homeURL: home.home)
    }

    private func collector(_ registry: SourceRegistry? = nil) -> CodexCollector {
        CodexCollector(sources: registry ?? self.registry(), timeZone: ToolHome.utc)
    }

    private func plainCollector() -> CodexCollector {
        CodexCollector(homeDirectory: home.home, codexRoot: home.codexRoot, timeZone: ToolHome.utc)
    }

    // MARK: Without T3 Code's Codex folders nothing changes

    func testWithoutT3CodexFoldersTheReadingIsUnchanged() throws {
        let processes = try home.buildCodexHome()
        XCTAssertEqual(try collector().collect(processes: processes, now: ToolHome.now),
                       try plainCollector().collect(processes: processes, now: ToolHome.now))
        // A T3 Code shadow home whose sessions link back is the same folder.
        let shadow = home.home.appendingPathComponent(".t3/userdata/providers/codex/work/shadow", isDirectory: true)
        try FileManager.default.createDirectory(at: shadow, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: shadow.appendingPathComponent("sessions"),
                                                   withDestinationURL: home.codexRoot.appendingPathComponent("sessions"))
        let inherited = registry(environment: ["CODEX_HOME": shadow.path])
        XCTAssertEqual(CodexSessionRoots(registry: inherited).additional, [])
        XCTAssertEqual(try collector(inherited).collect(processes: processes, now: ToolHome.now),
                       try plainCollector().collect(processes: processes, now: ToolHome.now))
    }

    // MARK: Rows from T3 Code's own Codex folder

    func testARolloutInAT3CodexFolderIsARowOnce() throws {
        let primaryProcesses = try home.buildCodexHome()
        let baseline = try plainCollector().collect(processes: primaryProcesses, now: ToolHome.now)
        try declareCodexWork()
        let own = t3Rollout("rollout-2026-09-22T10-16-00-\(t3Id).jsonl")
        // A session of its own, in another project.
        let text = try String(contentsOf: ToolHome.sources.appendingPathComponent("codex/other-unknown-model.jsonl"), encoding: .utf8)
            .replacingOccurrences(of: ToolHome.codexOtherId, with: t3Id)
            .replacingOccurrences(of: "/work/delta-project", with: "/work/t3-project")
        try home.write(text, to: own, modified: ToolHome.date("2026-09-22T10:24:00Z"))
        // The same rollout copied into T3 Code's folder too: one row.
        let copied = t3Rollout("rollout-2026-09-22T10-15-00-\(ToolHome.codexOtherId).jsonl")
        try home.copy("codex/other-unknown-model.jsonl", to: copied, modified: ToolHome.date("2026-09-22T10:24:00Z"))
        let executable = try home.installFakeCodexExecutable()
        let processes = FixedProcessTable(primaryProcesses.rows + [CollectorProcess(pid: 5194, executablePath: executable)],
                                          openFiles: primaryProcesses.openFiles.merging([5194: [own.path, copied.path]]) { $1 })
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        XCTAssertEqual(reading.sessions.map(\.id).sorted(),
                       [ToolHome.codexRootId, ToolHome.codexSiblingId, ToolHome.codexOtherId, t3Id].sorted())
        XCTAssertEqual(reading.sessions.filter { $0.id == ToolHome.codexOtherId }.count, 1, "one row per session")
        // The account's reading is the primary folder's, unchanged.
        XCTAssertEqual(reading.rateLimits, baseline.rateLimits)
    }

    func testLineageWorksAcrossFolders() throws {
        let executable = try home.installFakeCodexExecutable()
        try declareCodexWork()
        let root = home.codexRollout("rollout-2026-09-22T10-00-00-\(ToolHome.codexRootId).jsonl")
        let helper = t3Rollout("rollout-2026-09-22T10-12-00-\(ToolHome.codexHelperId).jsonl")
        try home.copy("codex/root.jsonl", to: root, modified: ToolHome.date("2026-09-22T10:25:30Z"))
        try home.copy("codex/helper-child.jsonl", to: helper, modified: ToolHome.date("2026-09-22T10:22:00Z"))
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                          openFiles: [5001: [root.path, helper.path]])
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        XCTAssertEqual(reading.sessions.map(\.id), [ToolHome.codexRootId])
        let row = try XCTUnwrap(reading.sessions.first)
        XCTAssertTrue(row.children.contains { $0.id == ToolHome.codexHelperId }, "the helper is its root's child")
    }

    // MARK: Never the account's limits

    func testAVisibleT3RolloutNeverFeedsTheLimits() throws {
        let executable = try home.installFakeCodexExecutable()
        try FileManager.default.createDirectory(at: home.codexRoot.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        try declareCodexWork()
        // root.jsonl carries rate_limits (17% weekly).
        let own = t3Rollout("rollout-2026-09-22T10-00-00-\(t3Id).jsonl")
        try home.copy("codex/root.jsonl", to: own, modified: ToolHome.date("2026-09-22T10:25:30Z"))
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                          openFiles: [5001: [own.path]])
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        XCTAssertEqual(reading.sessions.map(\.id), [t3Id], "a row")
        XCTAssertNil(reading.rateLimits, "another account's reading is not this account's")
    }

    func testAHarvestedT3RolloutNeverFeedsTheLimits() throws {
        try FileManager.default.createDirectory(at: home.codexRoot.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        try declareCodexWork()
        // A finished one-shot (rate_limits, open by no process).
        let finished = t3Rollout("rollout-2026-09-22T08-00-00-\(t3Id).jsonl")
        try home.copy("codex/finished-one-shot.jsonl", to: finished, modified: ToolHome.date("2026-09-22T08:05:00Z"))
        XCTAssertNil(try collector().collect(processes: FixedProcessTable([]), now: ToolHome.now).rateLimits)
        // The same rollout in the primary folder is the account's.
        let primary = home.codexRollout("rollout-2026-09-22T08-00-00-\(ToolHome.codexFinishedId).jsonl")
        try home.copy("codex/finished-one-shot.jsonl", to: primary, modified: ToolHome.date("2026-09-22T08:05:00Z"))
        XCTAssertNotNil(try collector().collect(processes: FixedProcessTable([]), now: ToolHome.now).rateLimits)
    }

    func testAT3CodexFolderIsNeverATrustedInstall() throws {
        try FileManager.default.createDirectory(at: home.codexRoot.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        try declareCodexWork()
        let own = t3Rollout("rollout-2026-09-22T10-00-00-\(t3Id).jsonl")
        try home.copy("codex/root.jsonl", to: own, modified: ToolHome.date("2026-09-22T10:25:30Z"))
        // A `codex` where the primary folder's own install would be trusted.
        let planted = codexWork.appendingPathComponent("packages/standalone/current/bin/codex")
        try FileManager.default.createDirectory(at: planted.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: planted)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: planted.path)
        XCTAssertFalse(CodexProcessIdentityRules.isTrustedExecutablePath(
            planted.path, homeDirectory: home.home.path, codexHome: registry().primary(.codex).root.path))
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: planted.path)],
                                          openFiles: [5001: [own.path]])
        XCTAssertEqual(try collector().collect(processes: processes, now: ToolHome.now).sessions, [])
    }

    // MARK: Folders that are missing, unreadable, linked or new

    func testAMissingPrimarySessionsFolderIsEmptyWithT3Folders() throws {
        let executable = try home.installFakeCodexExecutable()
        try declareCodexWork()
        let own = t3Rollout("rollout-2026-09-22T10-00-00-\(t3Id).jsonl")
        try home.copy("codex/other-unknown-model.jsonl", to: own, modified: ToolHome.date("2026-09-22T10:24:00Z"))
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                          openFiles: [5001: [own.path]])
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.codexRoot.path))
        XCTAssertEqual(try collector().collect(processes: processes, now: ToolHome.now).sessions.map(\.id), [t3Id])
        // Without T3 Code's folders: no rows, as before.
        XCTAssertEqual(try plainCollector().collect(processes: processes, now: ToolHome.now), CollectorReading(sessions: []))
    }

    func testAnUnreadablePrimaryFolderIsStillUnreadAndAnUnreadableT3FolderIsLeftOut() throws {
        try XCTSkipIf(geteuid() == 0, "root reads every folder")
        let processes = try home.buildCodexHome()
        try declareCodexWork()
        let t3Sessions = codexWork.appendingPathComponent("sessions/2026/09/22")
        try FileManager.default.createDirectory(at: t3Sessions, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: t3Sessions.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: t3Sessions.path) }
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        XCTAssertEqual(reading, try plainCollector().collect(processes: processes, now: ToolHome.now),
                       "T3 Code's folder is left out on its own")
        let primaryDay = home.codexRoot.appendingPathComponent("sessions/2026/09/22")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: primaryDay.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: primaryDay.path) }
        XCTAssertThrowsError(try collector().collect(processes: processes, now: ToolHome.now), "the tool is unread, as before")
    }

    func testAFolderReachedThroughALinkIsMatchedOnItsRealPath() throws {
        let executable = try home.installFakeCodexExecutable()
        try FileManager.default.createDirectory(at: home.codexRoot.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        // T3 Code's settings name a link; the process reports the real path.
        let real = home.root.appendingPathComponent("disk/codex-work", isDirectory: true)
        try FileManager.default.createDirectory(at: real.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: codexWork, withDestinationURL: real)
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["providerInstances": [
            "codex-work": ["driver": "codex", "config": ["homePath": "~/codex-work"]]]]).write(to: settings)
        let own = t3Rollout("rollout-2026-09-22T10-00-00-\(t3Id).jsonl", in: real)
        try home.copy("codex/other-unknown-model.jsonl", to: own, modified: ToolHome.date("2026-09-22T10:24:00Z"))
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                          openFiles: [5001: [own.path]])
        let reading = try collector().collect(processes: processes, now: ToolHome.now)
        XCTAssertEqual(reading.sessions.map(\.id), [t3Id])
        let roots = CodexSessionRoots(registry: registry())
        XCTAssertEqual(roots.additional, [codexWork.appendingPathComponent("sessions").path], "the configured spelling")
    }

    func testANewT3CodexFolderIsSeenWithoutARestart() throws {
        let executable = try home.installFakeCodexExecutable()
        try FileManager.default.createDirectory(at: home.codexRoot.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        let collector = self.collector()
        let own = t3Rollout("rollout-2026-09-22T10-00-00-\(t3Id).jsonl")
        let processes = FixedProcessTable([CollectorProcess(pid: 5001, executablePath: executable)],
                                          openFiles: [5001: [own.path]])
        XCTAssertEqual(try collector.collect(processes: processes, now: ToolHome.now).sessions, [])
        try declareCodexWork()
        try home.copy("codex/other-unknown-model.jsonl", to: own, modified: ToolHome.date("2026-09-22T10:24:00Z"))
        XCTAssertEqual(try collector.collect(processes: processes, now: ToolHome.now.addingTimeInterval(1)).sessions, [],
                       "between refreshes no folder is looked for")
        let later = ToolHome.now.addingTimeInterval(CodexCollector.additionalRootsRefreshInterval)
        XCTAssertEqual(try collector.collect(processes: processes, now: later).sessions.map(\.id), [t3Id])
    }

    // MARK: The shared rules

    func testTheSharedRules() {
        let roots = CodexSessionRoots(primary: "/h/.codex/sessions", additional: ["/h/work/sessions", "/h/.codex/sessions/"],
                                      canonical: { $0 })
        XCTAssertEqual(roots.all, ["/h/.codex/sessions", "/h/work/sessions"], "a folder twice is listed once")
        XCTAssertTrue(roots.feedsAccount("/h/.codex/sessions/2026/09/22/rollout-a.jsonl"))
        XCTAssertFalse(roots.feedsAccount("/h/work/sessions/2026/09/22/rollout-a.jsonl"))
        XCTAssertFalse(roots.feedsAccount("/h/.codex/sessions-other/rollout-a.jsonl"))
        let nested = CodexSessionRoots(primary: "/h/.codex/sessions", additional: ["/h/.codex/sessions/x/sessions"], canonical: { $0 })
        XCTAssertFalse(nested.feedsAccount("/h/.codex/sessions/x/sessions/2026/09/22/rollout-a.jsonl"), "the longest folder wins")
        let matcher = roots.openFileMatcher(listed: roots.all, realPath: { $0 == "/h/work/sessions" ? "/disk/work/sessions" : $0 })
        XCTAssertEqual(matcher?.configuredPath(forOpenPath: "/disk/work/sessions/2026/09/22/rollout-b.jsonl"),
                       "/h/work/sessions/2026/09/22/rollout-b.jsonl", "published in the configured spelling")
        XCTAssertNil(matcher?.configuredPath(forOpenPath: "/disk/work/sessions/2026/09/22/notes.txt"))
        XCTAssertNil(matcher?.configuredPath(forOpenPath: "/elsewhere/rollout-c.jsonl"))
        XCTAssertNil(roots.openFileMatcher(listed: roots.all, realPath: { $0 == roots.primary ? nil : $0 }),
                     "the primary folder unresolvable: unread, as before")
        XCTAssertNotNil(roots.openFileMatcher(listed: roots.all, realPath: { $0 == roots.primary ? $0 : nil }),
                        "another folder unresolvable is left out")
        XCTAssertEqual(CodexSessionRoots.distinctByFileName(["/a/x/rollout-1.jsonl", "/b/y/rollout-1.jsonl", "/b/y/rollout-2.jsonl"],
                                                            path: { $0 }),
                       ["/a/x/rollout-1.jsonl", "/b/y/rollout-2.jsonl"])
    }
}
