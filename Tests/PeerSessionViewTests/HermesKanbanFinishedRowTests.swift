import Foundation
import XCTest
import ClaudeVisualizerCore

/// A finished kanban worker leaves the roster within ~90 s of its last
/// activity, even before Hermes stamps `ended_at` (websocket-orphan reaps
/// stamp it ~5.5 min late) and even while its websocket route lingers (1.5.9).
final class HermesKanbanFinishedRowTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_652_000)

    private func record(source: String, idleFor: TimeInterval, ended: Bool = false,
                        activity: String? = nil) -> HermesSessionRules.SessionRecord {
        var r = HermesSessionRules.SessionRecord(
            id: "w1", profileName: "alpha", title: "job", source: source,
            startedAt: now.addingTimeInterval(-900),
            endedAt: ended ? now.addingTimeInterval(-idleFor + 30) : nil,
            lastActivityAt: now.addingTimeInterval(-idleFor),
            activityDescription: activity, parentSessionID: nil,
            model: nil, effort: nil, billingProvider: nil, billingBaseURL: nil, billingMode: nil,
            fallbackActive: nil, apiCallCount: nil, toolCallCount: nil, compactionCount: nil,
            inputTokens: nil, outputTokens: nil, cacheReadTokens: nil, cacheWriteTokens: nil,
            estimatedCostUSD: nil)
        r.messageCount = 40
        return r
    }

    private func rows(_ r: HermesSessionRules.SessionRecord, routed: Bool = true) -> [HermesSessionRules.ProfileRow] {
        HermesSessionRules.profileRows(profileName: "alpha", gatewayRunning: true, sessions: [r], now: now,
                                       trackedProfiles: ["alpha"], routedSessionIDs: routed ? ["w1"] : [])
    }

    func testFinishedKanbanWorkerDisappearsBeforeHermesStampsTheEnd() {
        XCTAssertTrue(rows(record(source: "kanban", idleFor: 240)).isEmpty,
                      "4 min idle, not yet reaped: the job is done, no Available row")
    }

    func testKanbanWorkerBetweenStepsStaysVisible() {
        XCTAssertEqual(rows(record(source: "kanban", idleFor: 30)).count, 1)
    }

    func testWorkingKanbanWorkerStaysVisible() {
        XCTAssertEqual(rows(record(source: "kanban", idleFor: 10, activity: "running terminal")).count, 1)
    }

    func testHumanChatStillKeepsItsAvailableRow() {
        XCTAssertEqual(rows(record(source: "telegram", idleFor: 240)).first?.status, .idle,
                       "a chat waiting for its human is unaffected")
    }
}
