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

    func testPeerCapKeepsWorkingChildAfterIdleChildrenWithOrWithoutShell() throws {
        let limit = BlobWorldLiveBudget.limit
        let idle = (0..<limit).map { ["id": "idle-\($0)", "status": "available"] }
        let children = idle + [["id": "worker", "status": "working"]]
        for shells in [0, 1] {
            let root: [String: Any] = ["id": "root", "status": "available", "operationalState": "agentsWorking",
                                       "shellCount": shells, "children": children]
            let data = try JSONSerialization.data(withJSONObject: ["sessions": [root]])
            let session = try XCTUnwrap(PeerState.decode(data).sessions.first)
            XCTAssertEqual(session.children?.map(\.id), idle.dropLast().compactMap { $0["id"] } + ["worker"])
            XCTAssertTrue(PeerRules.hasActiveWork(session), "shells = \(shells)")
            XCTAssertNil(session.runTimerStart)
        }
    }

    func testPeerProjectionUsesSeparateRootAndChildBounds() throws {
        func project(roots: Int, children: Int) throws -> PeerState {
            let childRows = (0..<children).map { ["id": "child-\($0)", "status": "dead"] }
            let sessions: [[String: Any]] = (0..<roots).map { ["id": "root-\($0)", "children": childRows] }
            let data = try JSONSerialization.data(withJSONObject: ["sessions": sessions])
            return try PeerState.decode(NetworkStateProjection.encode(data))
        }

        let limit = DomainTiming.Peer.maxDecodedChildrenPerSession
        XCTAssertEqual(try project(roots: 1, children: limit).sessions.first?.children?.count, limit)
        XCTAssertThrowsError(try project(roots: 1, children: limit + 1))
        XCTAssertThrowsError(try project(roots: DomainTiming.Peer.maxDecodedSessions + 1, children: 0))
        XCTAssertThrowsError(try project(roots: 3, children: BlobWorldLiveBudget.limit))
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

    /// #42 security: another machine's extreme or malformed counts are
    /// absent at decode and can never trap the receiving app.
    func testExtremeOrMalformedPeerCountsDecodeAbsentAndNeverTrap() throws {
        func decoded(_ shells: String, _ monitors: String) throws -> PeerSession {
            let json = #"{"generatedAt":"2026-12-12T12:00:00Z","sessions":[{"id":"row","provider":"claude","#
                + #""status":"available","operationalState":"agentsWorking","children":[],"#
                + #""shellCount":\#(shells),"monitorCount":\#(monitors)}]}"#
            return try XCTUnwrap(try PeerState.decode(Data(json.utf8)).sessions.first)
        }
        // The security review's probe: the extreme count is absent, the sane one kept.
        let probe = try decoded("9223372036854775807", "1")
        XCTAssertNil(probe.shellCount)
        XCTAssertEqual(probe.monitorCount, 1)
        XCTAssertEqual(PeerRules.openBackgroundTaskCount(probe), 1)
        XCTAssertFalse(PeerRules.hasActiveWork(probe), "the monitor alone is the badge only")

        for (shells, monitors) in [("9223372036854775807", "9223372036854775807"),
                                   ("-9223372036854775808", "-1"), ("201", "201"),
                                   ("99999999999999999999", "1.5"), ("\"3\"", "null")] {
            let session = try decoded(shells, monitors)
            XCTAssertNil(session.shellCount, shells)
            XCTAssertNil(session.monitorCount, monitors)
            XCTAssertEqual(PeerRules.openBackgroundTaskCount(session), 0)
            XCTAssertTrue(PeerRules.hasActiveWork(session), "no usable count explains the declaration")
        }
        let bounded = try decoded("200", "0")
        XCTAssertEqual(bounded.shellCount, 200)
        XCTAssertEqual(bounded.monitorCount, 0)
        XCTAssertFalse(PeerRules.hasActiveWork(bounded), "an in-range count is still the badge only")

        // A row built in code, past the decoder, saturates instead of trapping.
        let extreme = row("agentsWorking", shells: Int.max, monitors: Int.max)
        XCTAssertEqual(PeerRules.reportedBackgroundCount(extreme), Int.max)
        XCTAssertEqual(PeerRules.openBackgroundTaskCount(extreme), Int.max)
        XCTAssertFalse(PeerRules.hasActiveWork(extreme))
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
