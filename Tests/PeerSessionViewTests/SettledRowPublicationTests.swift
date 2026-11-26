import XCTest
import Observation
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// #177 D review pass 1 (finding 1), with the real `ClaudeSession` (its `==`
/// leaves out tokens, cost and display-name overrides) and the scanner's real
/// gate configuration: every change the gate admits notifies a reader of the
/// rows and a reader of the rows plus the Recent Events feed exactly once, and
/// an unchanged round notifies none. The scanner's own properties are the same
/// `PublishedRows` shape (pinned in `LinuxSettledUIPublicationTests`); the Linux
/// twin there runs on a stand-in row with the same partial `==`.
@MainActor
final class SettledRowPublicationTests: XCTestCase {
    private final class Count: @unchecked Sendable { var value = 0 }

    @Observable
    final class Feed {
        private var publication = PublishedRows<ClaudeSession>()
        var rows: [ClaudeSession] {
            get { publication.rows }
            set { ObservedAssignment.publish(self, \.publication, newValue) }
        }
        var recentSessionEvents: [RecentSessionEvent] = []
        @ObservationIgnored var gate = ScanPublicationGate(ignoring: SessionScanner.scanVolatileFields)

        @discardableResult
        func scan(_ found: [ClaudeSession]) -> Bool {
            let admitted = gate.admit(found)
            if admitted { rows = found }
            return admitted
        }
    }

    private func row(second: Int = 0) -> ClaudeSession {
        let started = Date(timeIntervalSince1970: 1_794_550_000)
        var session = ClaudeSession(
            id: "settled-fixture", pid: 4242, cwd: "/fixture/project", startedAt: started,
            usage: nil, activeTime: 0, currentTaskStart: nil,
            currentTaskIsActive: false, hasPendingToolCall: false,
            totalTokensConsumed: 1200, estimatedCostUSD: 0.01,
            weeklyTokensConsumed: 300, weeklyActiveTime: 0, weeklyCostUSD: 0.002,
            totalCacheCreation: 0, totalCacheRead: 0, totalInputTokens: 900, cacheVelocity: 0,
            hookBlockCount: 0, hookBlocks: [], isAlive: true, turns: [], subagents: [],
            toolCounts: [:], compactionCount: 0, contextVelocity: 0,
            longestTaskDuration: nil, jsonlLastModifiedAt: nil, jsonlFileAge: Double(second))
        session.sourceObservedAt = started.addingTimeInterval(TimeInterval(second))
        return session
    }

    private func invalidations(_ feed: Feed, readsEvents: Bool, _ change: () -> Void) -> Int {
        let box = Count()
        withObservationTracking({
            _ = feed.rows
            if readsEvents { _ = feed.recentSessionEvents }
        }, onChange: { box.value += 1 })
        change()
        return box.value
    }

    func testTokenCostAndNameChangesPublishOnceAndAreStored() {
        let edits: [(String, (inout ClaudeSession) -> Void)] = [
            ("tokens", { $0.totalTokensConsumed += 100 }),
            ("cost", { $0.estimatedCostUSD += 0.25 }),
            ("display name", { $0.displayNameOverride = "renamed" }),
            ("compared flag (control)", { $0.currentTaskIsActive.toggle() }),
        ]
        for (name, edit) in edits {
            var next = row()
            edit(&next)
            XCTAssertEqual(name == "compared flag (control)", next != row(),
                           "\(name): only the compared flag is visible to ClaudeSession's ==")
            for readsEvents in [true, false] {
                let feed = Feed()
                feed.scan([row()])
                var admitted = false
                XCTAssertEqual(invalidations(feed, readsEvents: readsEvents) { admitted = feed.scan([next]) }, 1,
                               "\(name), readsEvents \(readsEvents)")
                XCTAssertTrue(admitted)
                XCTAssertEqual(feed.rows[0].totalTokensConsumed, next.totalTokensConsumed)
                XCTAssertEqual(feed.rows[0].estimatedCostUSD, next.estimatedCostUSD)
                XCTAssertEqual(feed.rows[0].displayNameOverride, next.displayNameOverride)
            }
        }
    }

    func testUnchangedRoundsWithFreshStampsPublishNothing() {
        let feed = Feed()
        feed.scan([row()])
        var total = 0
        for second in 1...60 {
            total += invalidations(feed, readsEvents: true) { XCTAssertFalse(feed.scan([row(second: second)])) }
        }
        XCTAssertEqual(total, 0)
        XCTAssertEqual(feed.gate.skippedCount, 60)
    }
}
