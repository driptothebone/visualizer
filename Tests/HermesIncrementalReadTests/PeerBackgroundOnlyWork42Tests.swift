import XCTest
import ClaudeVisualizerCore

/// #42 review 1: a peer row that reads `agentsWorking` only because it holds
/// open background shells or monitors keeps its badge but is no active work,
/// as `OperationalRules.hasActiveWork` decides for a local row.
final class PeerBackgroundOnlyWork42Tests: XCTestCase {
    private func row(_ state: String, shells: Int? = nil, monitors: Int? = nil,
                     children: [PeerChild]? = [], tasks: [PeerBackgroundTask]? = nil,
                     provider: String? = "claude", contextUsed: Int? = nil) -> PeerSession {
        PeerSession(id: "row", provider: provider, status: state == "working" ? "working" : "available",
                    operationalState: state, shellCount: shells, monitorCount: monitors,
                    contextUsed: contextUsed, children: children, backgroundTasks: tasks)
    }

    func testBackgroundShellsOrMonitorsAloneAreNoActiveWork() {
        // The local rule this mirrors: the badge says busy, the task list does not.
        XCTAssertEqual(OperationalRules.badge(isAlive: true, currentTaskIsActive: false, activeChildAgentCount: 0,
                                              openBackgroundTaskCount: 1), .availableWorkersWorking)
        XCTAssertFalse(OperationalRules.hasActiveWork(currentTaskIsActive: false, activeChildAgentCount: 0))

        let idleChild = [PeerChild(id: "c1", status: "available")]
        for session in [row("agentsWorking", shells: 1, monitors: 0),
                        row("agentsWorking", shells: 0, monitors: 2),
                        row("agentsWorking", shells: 1, monitors: 0, children: idleChild),
                        // A sender that lists only its task records.
                        row("agentsWorking", tasks: [PeerBackgroundTask(id: "work-1", kind: "shell", process: "running")]),
                        row(" AgentsWorking ", shells: 1)] {
            XCTAssertFalse(PeerRules.hasActiveWork(session), "\(session)")
            XCTAssertEqual(PeerRules.operationalAvailability(session), .available, "the row stays Available")
        }
    }

    func testAWorkingAgentOrOwnTurnStaysActiveWorkBesideBackgroundWork() {
        let working = [PeerChild(id: "c1", status: "working")]
        XCTAssertTrue(PeerRules.hasActiveWork(row("agentsWorking", shells: 1, children: working)))
        XCTAssertTrue(PeerRules.hasActiveWork(row("free", children: working)), "a working agent is work")
        XCTAssertTrue(PeerRules.hasActiveWork(row("working", shells: 3)), "its own turn is work")
        XCTAssertFalse(PeerRules.hasActiveWork(row("free")))
        XCTAssertFalse(PeerRules.hasActiveWork(row("future-state", shells: 1, children: working)),
                       "an unknown state stays unknown")
    }

    func testARowThatReportsNoBackgroundWorkKeepsItsDeclaration() {
        // Older senders, and a declaration the row cannot explain by
        // background work, stay work as before: unknown is never made free.
        XCTAssertTrue(PeerRules.hasActiveWork(row("agentsWorking")))
        XCTAssertTrue(PeerRules.hasActiveWork(row("agentsWorking", children: nil)))
        XCTAssertTrue(PeerRules.hasActiveWork(row("agentsWorking", shells: 2, children: nil)),
                      "without its agents listed the row cannot be read as background-only")
        XCTAssertTrue(PeerRules.hasActiveWork(row("agentsWorking", shells: 0, monitors: 0)))
        XCTAssertTrue(PeerRules.hasActiveWork(row("agentsWorking",
            tasks: [PeerBackgroundTask(id: "work-1", kind: "shell", process: "exited")])),
            "an exited task explains nothing")
    }

    func testCountsAndRecordsAgreeOnTheOpenTaskCount() {
        XCTAssertEqual(PeerRules.openBackgroundTaskCount(row("agentsWorking", shells: 2, monitors: 1)), 3)
        XCTAssertEqual(PeerRules.openBackgroundTaskCount(row("agentsWorking", shells: -4, monitors: 1)), 1)
        let tasks = [PeerBackgroundTask(id: "a", kind: "shell", process: "running"),
                     PeerBackgroundTask(id: "b", kind: "monitor", process: "unobserved"),
                     PeerBackgroundTask(id: "c", kind: "shell", process: "exited")]
        XCTAssertEqual(PeerRules.openBackgroundTaskCount(row("agentsWorking", shells: 1, tasks: tasks)), 2)
    }

    /// Same root cause in compact mode: a Hermes profile busy only with a
    /// background command is not engaged, exactly as the local predicate.
    func testAHermesProfileWithOnlyABackgroundCommandIsNotEngaged() {
        let backgroundOnly = row("agentsWorking", shells: 1, provider: "hermes")
        XCTAssertFalse(PeerRules.isEngagedHermesProfile(backgroundOnly))
        XCTAssertFalse(HermesRosterRules.isEngaged(hasActiveWork: false, isAlive: true, contextUsed: nil, endedAt: nil),
                       "the local predicate for the same row")
        XCTAssertTrue(PeerRules.isEngagedHermesProfile(row("agentsWorking", shells: 1, provider: "hermes",
                                                          contextUsed: 12_000)), "context still engages it")
        XCTAssertTrue(PeerRules.isEngagedHermesProfile(row("agentsWorking", provider: "hermes")),
                      "an agents-only phase still engages it")
    }
}
