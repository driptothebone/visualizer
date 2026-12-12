import Foundation
import XCTest
import ClaudeVisualizerCore

/// #25: a Claude Code session another one started as a subprocess (#15) is
/// listed under that session. It is still a full session: only where it is
/// shown (under its parent) and how it is counted (not a top-level task)
/// change. Review 2 of #21 found two things a one-line summary lost:
///
/// - a child's running background shell: an idle parent read as free while
///   the child's build ran;
/// - the Mac's Turns → Last could show an older child turn after the parent
///   finished a newer one, because child turns were merged into the
///   parent's history.
///
/// These tests pin the Core rules the Mac scanner and the Linux collector
/// share. The collector side, with the peer payload the Mac reads, is in
/// `CollectorLinuxTests/LinuxSubprocessChildrenTests`. Synthetic data only.
final class SubprocessChildStatus25Tests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_790_000_000)

    private static func shell(_ id: String, startedMinutesAgo: Double) -> BackgroundTaskInfo {
        BackgroundTaskInfo(id: id, kind: "shell", label: "make", description: nil,
                           startedAt: now.addingTimeInterval(-startedMinutesAgo * 60))
    }

    private static func turn(_ secondsAfterStart: TimeInterval, lasting seconds: Int) -> TurnInfo {
        TurnInfo(startDate: now.addingTimeInterval(-3_600 + secondsAfterStart), durationMs: seconds * 1000)
    }

    // MARK: Background work

    func testASubprocessChildsBackgroundShellStaysOnItsIdleRootsBadgeOnly() {
        let build = Self.shell("bshell25", startedMinutesAgo: 2)
        let carried = ScannerDecisionRules.foldedClaudeChildBackgroundTasks(kind: .subprocess, childTasks: [build])
        XCTAssertEqual(carried, [build], "a subprocess child's open background task stays visible on its root")

        // The idle root with no agent of its own, as the Mac row and the
        // export read it once the child's task is on it.
        XCTAssertEqual(OperationalRules.badge(isAlive: true, currentTaskIsActive: false, activeChildAgentCount: 0,
                                              openBackgroundTaskCount: carried.count),
                       .availableWorkersWorking, "the idle root is not free while the child's build runs")
        XCTAssertEqual(OperationalRules.availableBusyDetail(activeChildAgentCount: 0, shellCount: carried.count,
                                                            monitorCount: 0),
                       "1 background task")
        XCTAssertEqual(ExternalStateRules.operationalState(rosterStatus: "available", activeChildAgentCount: 0,
                                                           backgroundTaskCount: carried.count),
                       "agentsWorking")
        XCTAssertFalse(OperationalRules.hasActiveWork(currentTaskIsActive: false, activeChildAgentCount: 0),
                       "badge only: no main turn, run timer or Active Tasks entry")
        // The child's own process row stays idle: the build is not its turn.
        let child = ScannerDecisionRules.foldedClaudeChildActivity(
            kind: .subprocess, currentTaskIsActive: false, hasPendingToolCall: false, jsonlFileAge: 90,
            activeAgentCount: 0)
        XCTAssertFalse(child.isWorking)

        // Control: without the child's task the idle root is free.
        XCTAssertEqual(OperationalRules.badge(isAlive: true, currentTaskIsActive: false, activeChildAgentCount: 0,
                                              openBackgroundTaskCount: 0), .available)
        XCTAssertEqual(ExternalStateRules.operationalState(rosterStatus: "available", activeChildAgentCount: 0,
                                                           backgroundTaskCount: 0), "free")
    }

    /// A child's tasks are kept or dropped against the CHILD's activity, as
    /// they would be if it were a root; the Mac does this before it lists the
    /// child under its parent. Judged against an idle parent instead, a
    /// working child's long build would be dropped.
    func testAChildsTasksAreJudgedAgainstItsOwnActivity() {
        let longBuild = Self.shell("blong25", startedMinutesAgo: 15)
        XCTAssertTrue(BackgroundProcessRules.shouldKeep(longBuild, sessionWorking: true, now: Self.now),
                      "a working child keeps its long build, as it does as a root")
        XCTAssertFalse(BackgroundProcessRules.shouldKeep(longBuild, sessionWorking: false, now: Self.now),
                       "control: the idle parent's activity would drop it")
    }

    func testSameFolderChildCarriesKeptShellAndMonitorWithoutStartingATurn() {
        let build = Self.shell("bshell42", startedMinutesAgo: 15)
        let monitor = BackgroundTaskInfo(id: "m42", kind: "monitor", label: "watch", description: nil,
                                         startedAt: Self.now, processState: .running)
        let kept = [build, monitor].filter {
            BackgroundProcessRules.shouldKeep($0, sessionWorking: true, now: Self.now)
        }
        let child = ScannerDecisionRules.foldedClaudeChildActivity(
            kind: .sameFolder, currentTaskIsActive: true, hasPendingToolCall: false,
            jsonlFileAge: 8, activeAgentCount: 0)
        XCTAssertFalse(child.isWorking, "the quiet cutoff still applies to the process row")
        let carried = ScannerDecisionRules.foldedClaudeChildBackgroundTasks(kind: .sameFolder, childTasks: kept)
        XCTAssertEqual(carried, [build, monitor])
        XCTAssertEqual(OperationalRules.badge(isAlive: true, currentTaskIsActive: false, activeChildAgentCount: 0,
                                              openBackgroundTaskCount: carried.count), .availableWorkersWorking)
    }

    // MARK: Turn history

    /// Review 2 of #21, finding 2: the parent finished a newer turn (5 s)
    /// after its subprocess child's older one (2 s). Its Turns → Last must
    /// read the parent's 5 s.
    func testANewerParentTurnStaysLastAfterAChildIsListedUnderIt() {
        let parent = ScannerDecisionRules.FoldedClaudeTurns(
            history: [Self.turn(0, lasting: 3), Self.turn(600, lasting: 5)], foldedTurnCount: 0)
        let childTurns = [Self.turn(300, lasting: 2)]
        let folded = ScannerDecisionRules.foldedClaudeChildTurns(
            kind: .subprocess, root: parent, childHistory: childTurns, childFoldedTurnCount: 0)
        XCTAssertEqual(folded.history, parent.history, "the parent's history stays its own")
        XCTAssertEqual(folded.history.last?.durationSeconds, 5, "Last is the parent's newer turn")
        XCTAssertEqual(folded.history.map(\.durationSeconds).max(), 5)
        XCTAssertEqual(folded.foldedTurnCount, 1, "the child's turn still counts where its usage counts")
        XCTAssertEqual(folded.turnCount, 3)

        let sameFolder = ScannerDecisionRules.foldedClaudeChildTurns(
            kind: .sameFolder, root: parent, childHistory: childTurns, childFoldedTurnCount: 0)
        XCTAssertEqual(sameFolder, folded, "both kinds keep the newer parent turn last and count the child once")
    }

    func testSeveralChildrenAreCountedAcrossBothKindsOfGrouping() {
        var root = ScannerDecisionRules.FoldedClaudeTurns(history: [Self.turn(0, lasting: 4)], foldedTurnCount: 0)
        for n in 1...3 {
            root = ScannerDecisionRules.foldedClaudeChildTurns(
                kind: .subprocess, root: root,
                childHistory: (0..<n).map { Self.turn(Double(100 * $0), lasting: 1) }, childFoldedTurnCount: 0)
        }
        XCTAssertEqual(root.history.count, 1)
        XCTAssertEqual(root.foldedTurnCount, 1 + 2 + 3)
        XCTAssertEqual(root.turnCount, 7)

        let negative = ScannerDecisionRules.foldedClaudeChildTurns(
            kind: .subprocess, root: root, childHistory: [], childFoldedTurnCount: -4)
        XCTAssertEqual(negative.foldedTurnCount, root.foldedTurnCount, "a count never goes down")

        let sameFolder = ScannerDecisionRules.foldedClaudeChildTurns(
            kind: .sameFolder, root: root,
            childHistory: [Self.turn(10, lasting: 1)], childFoldedTurnCount: 2)
        XCTAssertEqual(sameFolder.history, root.history)
        XCTAssertEqual(sameFolder.foldedTurnCount, 9)
        XCTAssertEqual(sameFolder.turnCount, 10)
    }
}
