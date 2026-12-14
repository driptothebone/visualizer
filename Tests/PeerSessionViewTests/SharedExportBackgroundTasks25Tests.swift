import Foundation
import XCTest
@testable import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// #25 review 2: an app-only upgrade must not make an already installed
/// dashboard service serve a grouped subprocess child's background-task
/// identity. That service reads the shared `state.json` and serves it as-is
/// (it predates the dashboard's own task projection), and updating the app
/// does not replace it. So the file itself carries background tasks only in
/// the peer projection's shape; Blob World's own snapshot keeps the full rows.
final class SharedExportBackgroundTasks25Tests: XCTestCase {
    private let childTaskID = "bq7childrawtask"
    private let childTaskPID = 48_213
    private let rootTaskID = "bq7rootrawtask"
    private let rootTaskPID = 48_377
    private let command = "swift build --fixture-private-command"

    private func idleParentWithFoldedSubprocessChild() -> ClaudeSession {
        var parent = goldenNativeSession(.init(id: "12345678-abcd-4234-8234-123456789025", provider: "claude",
            displayName: "Fixture parent", status: "available", contextFraction: 0.2))
        parent.provider = .claude
        parent.displayNameOverride = nil
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let childTasks = [BackgroundTaskInfo(id: childTaskID, kind: "shell", label: "fixlabelshell", description: command,
                                             startedAt: started, processState: .running, pid: childTaskPID,
                                             cpuPercent: 37.5, memoryBytes: 52_428_800)]
        // The same Core rule the scanner uses to put a subprocess child's kept
        // tasks on its parent.
        parent.backgroundTasks = [BackgroundTaskInfo(id: rootTaskID, kind: "monitor", label: "fixlabelmonitor", description: command,
                                                     startedAt: started, processState: .running, pid: rootTaskPID)]
            + ScannerDecisionRules.foldedClaudeChildBackgroundTasks(kind: .subprocess, childTasks: childTasks)
        parent.shellCount = 1
        parent.monitorCount = 1
        return parent
    }

    @MainActor
    private func export(_ session: ClaudeSession, into folder: URL) -> (state: URL, blob: URL) {
        let state = folder.appendingPathComponent("state.json")
        let blob = folder.appendingPathComponent("blob.json")
        let weekly = ExternalStateExporter.WeeklyAggregate(tokens: 0, costUSD: 0, activeSeconds: 0)
        ExternalStateExporter(outputURL: state, blobWorldOutputURL: blob).export(
            claudeSessions: [session], codexSessions: [], claudeRateLimits: nil, codexRateLimits: nil,
            claudeWeekly: weekly, codexWeekly: weekly)
        return (state, blob)
    }

    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shared-export-25-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func tasks(in url: URL) throws -> [[String: Any]] {
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let sessions = try XCTUnwrap(doc["sessions"] as? [[String: Any]])
        return try XCTUnwrap(sessions.first?["backgroundTasks"] as? [[String: Any]])
    }

    private func assertNoTaskIdentity(_ text: String, _ where_: String, file: StaticString = #filePath, line: UInt = #line) {
        for secret in [childTaskID, rootTaskID, String(childTaskPID), String(rootTaskPID), command, "fixlabelshell", "fixlabelmonitor"] {
            XCTAssertFalse(text.contains(secret), "\(where_) carries \(secret)", file: file, line: line)
        }
    }

    @MainActor
    func testSharedExportCarriesOnlyTheProjectedTaskShape() throws {
        let (state, blob) = export(idleParentWithFoldedSubprocessChild(), into: try scratch())

        let shared = try tasks(in: state)
        XCTAssertEqual(shared.count, 2, "both the root's and the folded child's task still count")
        XCTAssertEqual(shared.compactMap { $0["kind"] as? String }.sorted(), ["monitor", "shell"])
        for task in shared {
            XCTAssertTrue(Set(task.keys).isSubset(of: ["id", "kind", "label", "process", "cpuPercent", "memoryBytes"]),
                          "\(task.keys.sorted())")
            XCTAssertTrue((task["id"] as? String)?.hasPrefix("work-") == true)
            XCTAssertEqual(task["process"] as? String, "running")
        }
        XCTAssertEqual(shared.first { $0["kind"] as? String == "shell" }?["cpuPercent"] as? Double, 37.5)
        assertNoTaskIdentity(try String(contentsOf: state, encoding: .utf8), "state.json")

        // Blob World's own snapshot (loopback, this app only) keeps the full rows.
        let local = try tasks(in: blob)
        XCTAssertEqual(Set(local.compactMap { $0["id"] as? String }), [childTaskID, rootTaskID])
        XCTAssertEqual(Set(local.compactMap { $0["pid"] as? Int }), [childTaskPID, rootTaskPID])
    }

    /// #42: exercise the scanner's actual grouping and both sides of the
    /// export without constructing a scanner or starting a listener.
    @MainActor
    func testSameFolderChildKeepsBackgroundBadgeAndSeparateTurnHistory() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func session(_ id: String, pid: Int, offset: TimeInterval) -> ClaudeSession {
            ClaudeSession(id: id, pid: pid, cwd: "/fixture", startedAt: start.addingTimeInterval(offset),
                usage: nil, activeTime: 0, currentTaskStart: nil, currentTaskIsActive: false,
                hasPendingToolCall: false, totalTokensConsumed: 150, estimatedCostUSD: 0,
                weeklyTokensConsumed: 150, weeklyActiveTime: 0, weeklyCostUSD: 0,
                totalCacheCreation: 0, totalCacheRead: 0, totalInputTokens: 0, cacheVelocity: 0,
                hookBlockCount: 0, hookBlocks: [], isAlive: true, turns: [], subagents: [],
                toolCounts: [:], compactionCount: 0, contextVelocity: 0, longestTaskDuration: nil,
                jsonlLastModifiedAt: nil, jsonlFileAge: 8)
        }
        var parent = session("parent", pid: 1201, offset: 0)
        parent.turns = [TurnInfo(startDate: start, durationMs: 3_000),
                        TurnInfo(startDate: start.addingTimeInterval(600), durationMs: 5_000)]
        var child = session("child", pid: 1202, offset: 100)
        child.turns = [TurnInfo(startDate: start.addingTimeInterval(300), durationMs: 9_000)]
        let shell = BackgroundTaskInfo(id: childTaskID, kind: "shell", label: "fixlabelshell", description: command,
                                       startedAt: start, processState: .running, pid: childTaskPID)
        let monitor = BackgroundTaskInfo(id: "m42", kind: "monitor", label: "watch", description: nil,
                                         startedAt: start, processState: .running)
        let scans = [([shell], false), ([shell, monitor], false), ([monitor], false), ([], false), ([shell], true)]
        for (tasks, exited) in scans {
            child.backgroundTasks = tasks
            child.alignBackgroundTaskCounts()
            let roots = SessionScanner.groupSameCwdSessions(exited ? [parent] : [child, parent])
            XCTAssertEqual(roots.map(\.id), [parent.id])
            let root = try XCTUnwrap(roots.first)
            XCTAssertEqual(root.turns, parent.turns)
            XCTAssertEqual(root.lastTurnDuration, 5)
            XCTAssertEqual(root.longestTurnDuration, 5)
            XCTAssertEqual(root.averageTurnDuration, 4)
            XCTAssertEqual(root.totalTurnCount, exited ? 2 : 3)
            XCTAssertEqual(root.tokensPerTurn, exited ? 75 : 100)
            XCTAssertEqual(root.weeklyTokensConsumed, exited ? 150 : 300)
            let expected = exited ? [] : tasks
            XCTAssertEqual(root.backgroundTasks, expected)
            XCTAssertEqual(root.operationalBadge, expected.isEmpty ? .available : .availableWorkersWorking)
            XCTAssertEqual(root.shellCount, expected.contains(shell) ? 1 : 0)
            XCTAssertEqual(root.monitorCount, expected.contains(monitor) ? 1 : 0)
            XCTAssertFalse(root.hasActiveWork)
            XCTAssertNil(root.runTimerStart)

            let state = export(root, into: try scratch()).state
            let sharedTasks = try self.tasks(in: state)
            XCTAssertEqual(sharedTasks.count, expected.count)
            for task in sharedTasks {
                XCTAssertTrue((task["id"] as? String)?.hasPrefix("work-") == true)
                XCTAssertNil(task["pid"])
                XCTAssertNil(task["description"])
                XCTAssertNil(task["startedAt"])
            }
            let peer = try PeerState.decode(NetworkStateProjection.encode(Data(contentsOf: state), platform: nil))
            let row = try XCTUnwrap(peer.sessions.first)
            XCTAssertEqual(row.status, "available")
            XCTAssertEqual(row.operationalState, expected.isEmpty ? "free" : "agentsWorking")
            XCTAssertEqual(row.shellCount, root.shellCount)
            XCTAssertEqual(row.monitorCount, root.monitorCount)
            XCTAssertEqual((row.children ?? []).map(\.status), exited ? [] : ["available"])
            XCTAssertNil(row.runTimerStart)
            // Review 1: the badge on another Mac is no Active Tasks entry there.
            XCTAssertFalse(PeerRules.hasActiveWork(row))
            let overview = DashboardOverviewActivity(local: [root], visiblePeerSessions: [row],
                                                     peerIdentity: "fixture-peer", peerLabel: "Fixture Mac")
            XCTAssertEqual(overview.entries.count, 2)
            XCTAssertTrue(overview.tasks.isEmpty, "neither the local row nor the peer row is a task")
        }
    }

    @MainActor
    func testMacExportCapKeepsWorkingChildInPeerActiveTasks() throws {
        let limit = BlobWorldLiveBudget.limit
        var parent = idleParentWithFoldedSubprocessChild()
        parent.subagents = (0...limit).map { index in
            SubagentInfo(id: "child-\(index)", displayName: "", description: "", subagentType: "process",
                         model: "", tokenCount: 0, estimatedCostUSD: 0, isActive: index == limit,
                         startDate: nil, lastActiveDate: nil, didComplete: false)
        }
        for tasks in [parent.backgroundTasks, []] {
            parent.backgroundTasks = tasks
            parent.alignBackgroundTaskCounts()
            let state = export(parent, into: try scratch()).state
            let peer = try PeerState.decode(NetworkStateProjection.encode(Data(contentsOf: state), platform: nil))
            let row = try XCTUnwrap(peer.sessions.first)
            XCTAssertEqual(row.shellCount, parent.shellCount)
            XCTAssertEqual(row.children?.count, limit)
            XCTAssertEqual(row.children?.last?.status, "working")
            let overview = DashboardOverviewActivity(local: [], visiblePeerSessions: [row],
                                                     peerIdentity: "fixture-peer", peerLabel: "Fixture Mac")
            XCTAssertEqual(overview.tasks.map(\.activeAgents), [1])
            XCTAssertNil(row.runTimerStart)
        }
    }

    @MainActor
    func testTheOpaqueIDIsStableAcrossExports() throws {
        let folder = try scratch()
        let first = try tasks(in: export(idleParentWithFoldedSubprocessChild(), into: folder).state)
        let second = try tasks(in: export(idleParentWithFoldedSubprocessChild(), into: folder).state)
        XCTAssertEqual(first.compactMap { $0["id"] as? String }, second.compactMap { $0["id"] as? String })
    }

    /// The upgrade path itself: a new app's file, served by the dashboard
    /// service as installed before it projected tasks (the same reader without
    /// `_project_served_telemetry`, left unchanged).
    @MainActor
    func testAnAlreadyInstalledDashboardServesNoTaskIdentityAfterAnAppOnlyUpgrade() throws {
        let (state, _) = export(idleParentWithFoldedSubprocessChild(), into: try scratch())
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let script = """
        import sys
        sys.path.insert(0, sys.argv[1])
        import dashboard.server as server
        server._project_served_telemetry = lambda state: False  # the reader as installed before it projected tasks
        data, _ = server._read_local_state(sys.argv[2], with_local_titles=True)
        sys.stdout.buffer.write(data)
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-B", "-c", script, repository.path, state.path]
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let served = out.fileHandleForReading.readDataToEndOfFile()
        let problem = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, problem)

        let text = String(decoding: served, as: UTF8.self)
        assertNoTaskIdentity(text, "the legacy dashboard response")
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: served) as? [String: Any])
        let row = try XCTUnwrap((doc["sessions"] as? [[String: Any]])?.first)
        XCTAssertEqual((row["backgroundTasks"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(row["shellCount"] as? Int, 1)
    }
}
