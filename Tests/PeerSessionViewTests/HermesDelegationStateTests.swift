import Foundation
import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

final class HermesDelegationStateTests: XCTestCase {
    private func root(working: Bool) -> ClaudeSession {
        var session = goldenNativeSession(.init(id: "delegation-root", provider: "hermes", displayName: "Fixture conversation",
            status: working ? "working" : "available", operationalState: working ? "working" : "agentsWorking"))
        session.hermesConversation = .make(machineID: "fixture", profileName: "fixture", profileLabel: "Fixture", kind: .conversation, ordinal: 1)
        session.currentTaskStart = Date(timeIntervalSince1970: 1_800_000_000)
        session.subagents = [.init(id: "delegation-child", displayName: "Fixture helper", description: "", subagentType: "agent",
            model: "fixture-model", tokenCount: 12, estimatedCostUSD: 0, isActive: true,
            startDate: Date(timeIntervalSince1970: 1_799_999_000), lastActiveDate: Date(timeIntervalSince1970: 1_800_000_000), didComplete: false)]
        return session
    }

    @MainActor
    func testIdleRootKeepsAvailableAgentsWorkingButNeverInheritsChildRunTimer() throws {
        let session = root(working: false)
        XCTAssertEqual(session.liveRosterStatus, "available")
        XCTAssertEqual(session.liveSnapshot.operationalState, "agentsWorking")
        XCTAssertEqual(session.availableBusyDetail, "1 agent working")
        XCTAssertNil(session.runTimerStart)
        XCTAssertNil(session.currentTaskDuration)
        XCTAssertNil(HermesSessionRules.activeWorkStart(mainWorking: false, mainTurnStartedAt: session.currentTaskStart,
                                                        activeChildStarts: session.subagents.compactMap(\.startDate)))
        XCTAssertFalse(ExternalStateRules.sessionGates(isAlive: true, currentTaskIsActive: false, hasActiveWork: true).exportsRunTimer)
        let activity = DashboardOverviewActivity(local: [session], visiblePeerSessions: [], peerIdentity: "fixture", peerLabel: "Fixture Mac")
        XCTAssertEqual(activity.activeAgentCount, 1)
        XCTAssertNil(activity.entries.first?.taskStartedAt)
        let remote = try export(session)
        XCTAssertEqual(remote.status, "available")
        XCTAssertEqual(remote.operationalState, "agentsWorking")
        XCTAssertNil(remote.timestamps?.currentTaskStartedAt)
        XCTAssertNil(remote.runTimerStart)
        XCTAssertEqual(remote.children?.first?.status, "working")
        XCTAssertNotNil(remote.children?.first?.runTimerStart)
        XCTAssertEqual(PeerRules.operationalAvailability(remote), .available)
        XCTAssertEqual(ExternalStateRules.counts(for: [remote.status!]).available, 1)
        let plan = HermesProfilePresentation.plan([session, anotherRoot(session)])
        let group = try XCTUnwrap(plan.sections.first?.aggregate)
        XCTAssertEqual(group.liveRosterStatus, "available")
        XCTAssertEqual(group.liveSnapshot.operationalState, "agentsWorking")
        XCTAssertNil(group.runTimerStart)
        XCTAssertEqual(group.activeChildAgentCount, 1)
    }

    @MainActor
    func testWorkingRootKeepsOnlyItsOwnTimerAndChildrenKeepTheirTimers() throws {
        let session = root(working: true)
        XCTAssertEqual(session.liveRosterStatus, "working")
        XCTAssertEqual(session.runTimerStart, session.currentTaskStart)
        XCTAssertEqual(HermesSessionRules.activeWorkStart(mainWorking: true, mainTurnStartedAt: session.currentTaskStart,
                                                        activeChildStarts: session.subagents.compactMap(\.startDate)), session.currentTaskStart)
        let remote = try export(session)
        XCTAssertEqual(remote.status, "working")
        XCTAssertEqual(remote.operationalState, "working")
        XCTAssertEqual(remote.runTimerStart, session.currentTaskStart)
        XCTAssertEqual(remote.children?.first?.status, "working")
        XCTAssertNotNil(remote.children?.first?.runTimerStart)
    }

    private func anotherRoot(_ source: ClaudeSession) -> ClaudeSession {
        var second = goldenNativeSession(.init(id: "delegation-other-root", provider: "hermes", displayName: "Fixture other conversation", status: "available", operationalState: "free"))
        second.subagents = []
        second.hermesConversation = .make(machineID: "fixture", profileName: "fixture", profileLabel: "Fixture", kind: .conversation, ordinal: 2)
        return second
    }

    @MainActor
    private func export(_ session: ClaudeSession) throws -> PeerSession {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!).appendingPathComponent("delegation-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("state.json")
        ExternalStateExporter(outputURL: target, blobWorldOutputURL: directory.appendingPathComponent("blob.json")).export(
            claudeSessions: [], codexSessions: [], hermesSessions: [session], claudeRateLimits: nil, codexRateLimits: nil,
            claudeWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0), codexWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0))
        let bytes = try Data(contentsOf: target)
        let blob = try PeerState.decode(Data(contentsOf: directory.appendingPathComponent("blob.json")))
        XCTAssertEqual(blob.sessions.first?.status, session.liveRosterStatus)
        let projected = try PeerState.decode(NetworkStateProjection.encode(bytes))
        let decoded = try PeerState.decode(bytes)
        XCTAssertEqual(projected.sessions.first?.status, decoded.sessions.first?.status)
        XCTAssertEqual(projected.sessions.first?.operationalState, decoded.sessions.first?.operationalState)
        XCTAssertEqual(projected.sessions.first?.runTimerStart, decoded.sessions.first?.runTimerStart)
        return try XCTUnwrap(decoded.sessions.first)
    }
}
