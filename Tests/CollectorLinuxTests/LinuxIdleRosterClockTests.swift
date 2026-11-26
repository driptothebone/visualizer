@testable import ClaudeVisualizerCore
import Foundation
import XCTest

// Named to sort after LinuxCompatTests.swift (see LinuxIdleWorkRulesTests.swift).

/// #127, PR #128 review 3. The dashboard's clocks wake only for what they
/// display. These tests replay the review's two cases against the production
/// rules: the compact roster's order after a hook expires when nothing but
/// the roster's own deadline clock invalidates it, and how many idle peer rows
/// keep a periodic clock.
final class LinuxIdleRosterClockTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_794_560_000)

    private func entry(_ name: String, alive: Bool = true, working: Bool = false, agents: Int = 0,
                       context: Double = 0.4, critical: Bool = false, velocity: Double = 0,
                       hookAgo: TimeInterval? = nil, startedAgo: TimeInterval = 3_600,
                       runningFor: TimeInterval? = nil, endedAfter: TimeInterval? = nil) -> CompactRosterOrder.Entry {
        let started = t0.addingTimeInterval(-startedAgo)
        return CompactRosterOrder.Entry(
            isAlive: alive, isCritical: critical, contextFraction: context, cacheVelocity: velocity,
            latestHookAt: hookAgo.map { t0.addingTimeInterval(-$0) },
            currentTaskIsActive: working, activeAgentCount: agents,
            runTimerStart: runningFor.map { t0.addingTimeInterval(-$0) },
            startedAt: started, endedAt: endedAfter.map { started.addingTimeInterval($0) },
            displayName: name)
    }

    private func names(_ entries: [CompactRosterOrder.Entry], at now: Date) -> [String] {
        CompactRosterOrder.order(entries, at: now).map { entries[$0].displayName }
    }

    /// What the roster shows when the ONLY invalidation is its own deadline
    /// clock (no scan republishes the unchanged rows, the parent is not
    /// re-evaluated): the order evaluated at the last wake. Samples sit at
    /// quarter seconds, so none falls on a duration tie.
    private func replay(_ entries: [CompactRosterOrder.Entry], seconds: Int)
        -> (mismatches: [String], wakes: Int, distinctOrders: Int) {
        let deadlines = CompactRosterOrder.deadlines(entries)
        var shown = names(entries, at: t0)
        var lastEvaluation = t0
        var wakes = 0
        var mismatches: [String] = []
        var orders: Set<[String]> = [shown]
        for step in 0..<(seconds * 2) {
            let t = t0.addingTimeInterval(Double(step) / 2 + 0.25)
            for deadline in deadlines where deadline > lastEvaluation && deadline <= t {
                wakes += 1
                lastEvaluation = deadline
                shown = names(entries, at: deadline)
            }
            let fresh = names(entries, at: t)
            orders.insert(fresh)
            if shown != fresh, mismatches.count < 3 {
                mismatches.append("at +\(t.timeIntervalSince(t0)) s shown \(shown), fresh sort \(fresh)")
            }
        }
        return (mismatches, wakes, orders.count)
    }

    /// The review's case: two unchanged live sessions, one available whose
    /// only risk is a hook about to expire, one working.
    func testHookExpiryReordersTheCompactRosterWithoutAScan() {
        let roster = [entry("hook", hookAgo: HookBlockEntry.recentThreshold - 10),
                      entry("working", working: true, runningFor: 60)]
        XCTAssertEqual(names(roster, at: t0), ["hook", "working"], "a recent hook puts its row first")
        XCTAssertEqual(CompactRosterOrder.deadlines(roster), [t0.addingTimeInterval(10)],
                       "the roster's clock wakes exactly once, when the hook stops counting as recent")
        XCTAssertEqual(names(roster, at: t0.addingTimeInterval(10)), ["working", "hook"],
                       "at the expiry instant itself the hook row is no longer a risk")

        let result = replay(roster, seconds: 15 * 60)
        XCTAssertEqual(result.mismatches, [], "the displayed order is always the fresh production order")
        XCTAssertEqual(result.wakes, 1, "one evaluation in fifteen minutes, at the expiry")
        XCTAssertEqual(result.distinctOrders, 2)
    }

    /// Every risk/rank/tie-break input over two hours: hooks expiring at
    /// different times (one on an ended session, which never ranks as a
    /// risk), critical context, hot cache, delegating and ended rows, and an
    /// ended row whose growing age overtakes a fixed one on the same rank.
    func testCompactRosterOrderOnlyChangesAtItsDeadlines() {
        let roster = [
            entry("hook-soon", hookAgo: HookBlockEntry.recentThreshold - 30),
            // Working for less time than "working": once its hook expires it
            // drops from the risk group to below that row.
            entry("hook-later", working: true, hookAgo: 60, runningFor: 60),
            entry("critical", critical: true),
            entry("hot", velocity: 250_000),
            entry("full", context: 0.95),
            entry("delegating", agents: 2),
            entry("working", working: true, runningFor: 120),
            entry("available", startedAgo: 7_200),
            entry("ended-hook", alive: false, context: 0, hookAgo: 10),
            // Ended at 30 min old vs. a dead session still aging from 20 min:
            // the second passes the first 10 min (+1 ms) from now.
            entry("ended-fixed", alive: false, context: 0, startedAgo: 7_200, endedAfter: 1_800),
            entry("dead-aging", alive: false, context: 0, startedAgo: 1_200),
        ]
        let deadlines = CompactRosterOrder.deadlines(roster)
        func scheduled(_ offset: TimeInterval) -> Bool {
            deadlines.contains { abs($0.timeIntervalSince(t0) - offset) < 0.0005 }
        }
        XCTAssertTrue(scheduled(30), "hook-soon expires")
        XCTAssertTrue(scheduled(HookBlockEntry.recentThreshold - 60), "hook-later expires")
        XCTAssertTrue(scheduled(600 + CompactRosterOrder.crossoverMargin), "dead-aging passes ended-fixed")
        XCTAssertFalse(scheduled(HookBlockEntry.recentThreshold - 10),
                       "an ended session's hook never ranks it, so it schedules nothing")
        XCTAssertEqual(deadlines.filter { $0 > t0 }.count, 3,
                       "two expiries and one crossover ahead; past instants are kept and skipped")
        XCTAssertEqual(deadlines, deadlines.sorted())
        XCTAssertEqual(Set(deadlines).count, deadlines.count)

        let result = replay(roster, seconds: 2 * 60 * 60)
        XCTAssertEqual(result.mismatches, [])
        XCTAssertEqual(result.wakes, 3)
        XCTAssertEqual(result.distinctOrders, 4, "both expiries and the crossover really change the order")
    }

    func testAnIdleRosterSchedulesNothing() {
        let roster = [
            entry("available"), entry("working", working: true, runningFor: 30),
            entry("delegating", agents: 1), entry("critical", critical: true),
            entry("old-hook", hookAgo: HookBlockEntry.recentThreshold + 1),
            entry("ended", alive: false, context: 0.1, endedAfter: 60),
        ]
        XCTAssertEqual(CompactRosterOrder.deadlines(roster).filter { $0 > t0 }, [],
                       "no hook expiry or duration crossover ahead: the roster clock never wakes")
        XCTAssertEqual(replay(roster, seconds: 600).wakes, 0)
    }

    /// PR #128 review 4: the roster rendered at t0 with a hook expiring at
    /// t0 + 1 s, and the clock task starting after that. The rule that
    /// decides whether the task owes one catch-up publication, replayed
    /// against the real order: the rendered order is stale exactly when it
    /// says a deadline was crossed.
    func testACrossedDeadlineIsCaughtUpExactlyWhenTheRenderedOrderIsStale() {
        let roster = [entry("hook", hookAgo: HookBlockEntry.recentThreshold - 1),
                      entry("working", working: true, runningFor: 60)]
        let deadlines = CompactRosterOrder.deadlines(roster)
        XCTAssertEqual(deadlines, [t0.addingTimeInterval(1)])
        let rendered = names(roster, at: t0)
        let start = t0.addingTimeInterval(1.01)
        XCTAssertEqual(rendered, ["hook", "working"])
        XCTAssertNotEqual(rendered, names(roster, at: start), "the case is a real staleness")
        XCTAssertTrue(DisplayClockCatchUp.crossedDeadline(deadlines, evaluatedAt: t0, now: start),
                      "delayed start or restart: one catch-up publication")

        // Controls.
        XCTAssertFalse(DisplayClockCatchUp.crossedDeadline([], evaluatedAt: t0, now: start.addingTimeInterval(3_600)),
                       "an idle clock publishes nothing however late it starts")
        let late = t0.addingTimeInterval(2)
        XCTAssertEqual(names(roster, at: late), names(roster, at: start))
        XCTAssertFalse(DisplayClockCatchUp.crossedDeadline(deadlines, evaluatedAt: late, now: late.addingTimeInterval(1)),
                       "already expired when the leaf evaluated: it showed the fresh order")
        XCTAssertFalse(DisplayClockCatchUp.crossedDeadline(deadlines, evaluatedAt: t0, now: t0.addingTimeInterval(0.5)),
                       "a deadline still ahead is the task's normal wake, not a catch-up")
        XCTAssertTrue(DisplayClockCatchUp.crossedDeadline(deadlines, evaluatedAt: t0, now: t0.addingTimeInterval(1)),
                      "a deadline at the start instant is not in nextWake's future, so the catch-up owns it")
        XCTAssertFalse(DisplayClockCatchUp.crossedDeadline(deadlines, evaluatedAt: t0.addingTimeInterval(1), now: start),
                       "a deadline at the evaluation instant was evaluated as expired")
        XCTAssertTrue(DisplayClockCatchUp.crossedDeadline([t0.addingTimeInterval(-5), t0.addingTimeInterval(1), t0.addingTimeInterval(90)],
                                                          evaluatedAt: t0, now: start),
                      "only the deadline between the evaluation and the start counts")
        XCTAssertFalse(DisplayClockCatchUp.crossedDeadline([t0.addingTimeInterval(-5), t0.addingTimeInterval(90)],
                                                           evaluatedAt: t0, now: start))
    }

    // MARK: Peer rows

    private func peer(_ id: String, status: String?, state: String? = nil, startedAgo: TimeInterval? = 3_600,
                      lastActiveAgo: TimeInterval? = 60, runningFor: TimeInterval? = nil) -> PeerSession {
        PeerSession(id: id, provider: "claude", displayName: id, status: status, operationalState: state,
                    contextFraction: 0.2,
                    timestamps: PeerTimestamps(startedAt: startedAgo.map { t0.addingTimeInterval(-$0) },
                                               lastActiveAt: lastActiveAgo.map { t0.addingTimeInterval(-$0) },
                                               currentTaskStartedAt: runningFor.map { t0.addingTimeInterval(-$0) }))
    }

    /// The review's case: compact mode with 16 unchanged Available peer rows
    /// kept 16 one-second clocks. Only a row that shows a running timer ticks.
    func testOnlyCompactPeerRowsShowingARunTimerTick() {
        let available = (0..<16).map { peer("available-\($0)", status: "idle", state: "free") }
        let clocks = available.compactMap {
            PeerRowClockRules.tickInterval(showsElapsedTime: PeerRowClockRules.compactRowShowsElapsedTime($0, profileExpanded: nil))
        }
        XCTAssertEqual(clocks, [], "16 Available compact rows: no periodic clock")

        let working = peer("working", status: "working", state: "working", runningFor: 30)
        XCTAssertNotNil(working.runTimerStart)
        let cases: [(String, PeerSession, Bool?, Bool)] = [
            ("working row", working, nil, true),
            ("agents working", peer("agents", status: "idle", state: "agentsWorking", runningFor: 30), nil, false),
            ("ended", peer("ended", status: "dead"), nil, false),
            ("status unknown", peer("unknown", status: nil), nil, false),
            ("collapsed working profile", working, false, false),
            ("expanded working profile", working, true, false),
            ("profile without a last-active time", peer("p", status: "working", state: "working", lastActiveAgo: nil, runningFor: 30), false, true),
        ]
        for (name, session, expanded, ticks) in cases {
            XCTAssertEqual(PeerRowClockRules.compactRowShowsElapsedTime(session, profileExpanded: expanded), ticks, name)
            XCTAssertEqual(PeerRowClockRules.tickInterval(showsElapsedTime: ticks), ticks ? 1 : nil, name)
        }
    }

    /// The detailed peer row shows a live wall-clock age, so it keeps ticking
    /// while it does; a row with neither a run timer nor a start time, or a
    /// profile header showing its last-active time, does not.
    func testDetailedPeerRowsTickOnlyForARunTimerOrWallClock() {
        let cases: [(String, PeerSession, Bool?, Bool)] = [
            ("working", peer("w", status: "working", state: "working", runningFor: 30), nil, true),
            ("available with a start time", peer("a", status: "idle", state: "free"), nil, true),
            ("available without a start time", peer("a", status: "idle", state: "free", startedAgo: nil), nil, false),
            ("idle profile header", peer("a", status: "idle", state: "free"), false, false),
            ("working profile header", peer("w", status: "working", state: "working", runningFor: 30), true, true),
        ]
        for (name, session, expanded, ticks) in cases {
            XCTAssertEqual(PeerRowClockRules.detailedRowShowsElapsedTime(session, profileExpanded: expanded), ticks, name)
        }
    }
}
