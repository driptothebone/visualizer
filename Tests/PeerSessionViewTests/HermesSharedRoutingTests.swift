import Foundation
import XCTest
import ClaudeVisualizerCore

/// 1.5.2: the shared fleet gateway keeps live routing in the ROOT state.db.
/// One profile's own table still routed Telegram to an empty chat from the day
/// before, so the live chat read as unrouted and the old one as routed.
final class HermesSharedRoutingTests: XCTestCase {
    private let rows = #"""
    [{"sessionKey":"agent:alpha:telegram:dm:1000000001","sessionID":"20260101_100001_aaaa0001"},
     {"sessionKey":"agent:alpha:local:dm:20260101_100002_aaaa02","sessionID":"20260101_100002_aaaa02"},
     {"sessionKey":"agent:main:telegram:dm:1000000001","sessionID":"20260101_100003_aaaa0003"},
     {"sessionKey":"agent:beta:telegram:dm:1000000001","sessionID":"20260101_100004_aaaa0004"},
     {"sessionKey":"notanagent:x","sessionID":"ignored"},
     {"sessionKey":"agent::telegram","sessionID":"ignored"}]
    """#

    func testSharedIndexGroupsByAgent() throws {
        let map = try XCTUnwrap(HermesSessionRules.sharedRoutedSessionIDs(fromSQLiteJSON: Data(rows.utf8)))
        XCTAssertEqual(map["alpha"], ["20260101_100001_aaaa0001", "20260101_100002_aaaa02"])
        XCTAssertEqual(map["beta"], ["20260101_100004_aaaa0004"])
        XCTAssertEqual(map["main"], ["20260101_100003_aaaa0003"])
        XCTAssertEqual(Set(map.keys), ["alpha", "beta", "main"])
        XCTAssertNil(HermesSessionRules.sharedRoutedSessionIDs(fromSQLiteJSON: Data("nope".utf8)))
    }

    func testSharedIndexWinsOverStaleLegacyTable() throws {
        let map = try XCTUnwrap(HermesSessionRules.sharedRoutedSessionIDs(fromSQLiteJSON: Data(rows.utf8)))
        var legacyRead = false
        let routed = HermesSessionRules.effectiveRoutedSessionIDs(profileName: "alpha", shared: map) {
            legacyRead = true
            return ["20261101_124605_09715c23"]
        }
        XCTAssertEqual(routed, ["20260101_100001_aaaa0001", "20260101_100002_aaaa02"])
        XCTAssertFalse(legacyRead)
        // A profile absent from a readable shared index is unrouted, not legacy.
        XCTAssertEqual(HermesSessionRules.effectiveRoutedSessionIDs(profileName: "delta", shared: map) { ["old"] }, [])
        // The default profile is the gateway's `main` agent.
        XCTAssertEqual(HermesSessionRules.effectiveRoutedSessionIDs(profileName: "default", shared: map) { nil },
                       ["20260101_100003_aaaa0003"])
    }

    func testUnreadableSharedIndexFallsBackToLegacy() {
        XCTAssertEqual(HermesSessionRules.effectiveRoutedSessionIDs(profileName: "alpha", shared: nil) { ["legacy"] },
                       ["legacy"])
        XCTAssertEqual(HermesSessionRules.effectiveRoutedSessionIDs(profileName: "alpha", shared: nil) { nil }, [])
    }

    /// End to end through profileRows: with the shared route, the live reset
    /// continuation is one idle (available) row, and the empty stale chat is
    /// not a second row.
    func testLiveTelegramChatIsAvailableNotGrey() throws {
        let now = Date(timeIntervalSince1970: 1_793_652_000)
        func record(_ id: String, parent: String?, started: TimeInterval, ended: TimeInterval? = nil,
                    reason: String? = nil, messages: Int) -> HermesSessionRules.SessionRecord {
            var r = HermesSessionRules.SessionRecord(
                id: id, profileName: "alpha", title: id, source: "telegram",
                startedAt: now.addingTimeInterval(-started),
                endedAt: ended.map { now.addingTimeInterval(-$0) },
                lastActivityAt: now.addingTimeInterval(-(ended ?? 600)),
                activityDescription: nil, parentSessionID: parent,
                model: nil, effort: nil, billingProvider: nil, billingBaseURL: nil, billingMode: nil,
                fallbackActive: nil, apiCallCount: nil, toolCallCount: nil, compactionCount: nil,
                inputTokens: nil, outputTokens: nil, cacheReadTokens: nil, cacheWriteTokens: nil,
                estimatedCostUSD: nil)
            r.endReason = reason
            r.messageCount = messages
            return r
        }
        let sessions = [
            record("old-reset", parent: nil, started: 200_000, ended: 120_000, reason: "session_reset", messages: 900),
            record("stale-empty", parent: "old-reset", started: 120_000, messages: 0),
            record("prior", parent: nil, started: 100_000, ended: 900, reason: "session_reset", messages: 3600),
            record("live", parent: "prior", started: 900, messages: 38),
        ]
        let rows = HermesSessionRules.profileRows(
            profileName: "alpha", gatewayRunning: true, sessions: sessions, now: now,
            trackedProfiles: ["alpha"],
            routedSessionIDs: HermesSessionRules.effectiveRoutedSessionIDs(
                profileName: "alpha", shared: ["alpha": ["live"]]) { ["stale-empty"] })
        XCTAssertEqual(rows.map(\.sessionID), ["live"])
        XCTAssertEqual(rows.first?.status, .idle)
        XCTAssertNil(rows.first?.displayOrdinal)
    }
}
