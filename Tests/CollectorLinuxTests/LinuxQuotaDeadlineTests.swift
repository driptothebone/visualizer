@testable import ClaudeVisualizerCore
import Foundation
import Observation
import XCTest

// Named to sort AFTER LinuxCompatTests.swift (see LinuxIdleWorkRulesTests.swift).

/// #134 review pass 2: an unchanged limits publication no longer notifies, so a
/// retained reading must still change what it shows at its own deadlines: the
/// reset, the freshness edge and the end of pre-reset carryover. These tests
/// cover the Core rules and the one-shot wake with no session and no new
/// reading. The SwiftUI leaves that consume them (alert clocks, limit rows, the
/// peer tag) are Mac-only and only parsed here.
@MainActor
final class LinuxQuotaDeadlineTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_794_560_000)

    // MARK: Windows

    /// Codex weekly: the last success is kept until its reset.
    private func weekly(percent: Int = 90, resetsIn: TimeInterval = 3_600) -> RateLimits.RateWindow {
        .init(usedPercentage: percent, resetsAt: t0.addingTimeInterval(resetsIn), windowType: .sevenDay,
              canBeStaleImmediatelyAfterReset: false, observedAt: t0.addingTimeInterval(-60))
    }

    /// Five-hour window that is withheld once its reading is 10 minutes old.
    private func fiveHourWithAge(resetsIn: TimeInterval = 7_200, maximumAge: TimeInterval = 600) -> RateLimits.RateWindow {
        .init(usedPercentage: 60, resetsAt: t0.addingTimeInterval(resetsIn), windowType: .fiveHour,
              canBeStaleImmediatelyAfterReset: false, observedAt: t0.addingTimeInterval(-60), maximumObservationAge: maximumAge)
    }

    /// Claude-style five-hour reading that is hidden as suspected carryover
    /// while more than 4h50m remain.
    private func carryover() -> RateLimits.RateWindow {
        .init(usedPercentage: 40, resetsAt: t0.addingTimeInterval(5 * 3_600), windowType: .fiveHour,
              canBeStaleImmediatelyAfterReset: true, observedAt: t0)
    }

    private func verdict(_ window: RateLimits.RateWindow, at now: Date) -> [String] {
        let value = RateLimitDisplayValue(window: window, now: now)
        return [String(describing: value.percentage), "\(value.isStale)", "\(value.resetsAt != nil)",
                "\(window.effectivePercentage(now: now))"]
    }

    // MARK: Rules

    func testAReadingChangesAtItsResetAndTheDeadlineSaysWhen() {
        let window = weekly()
        let reset = window.resetsAt
        XCTAssertTrue(QuotaDisplayDeadlines.edges(of: window).contains(reset))
        XCTAssertEqual(window.effectivePercentage(now: reset.addingTimeInterval(-1)), 90)
        XCTAssertEqual(window.effectivePercentage(now: reset), 0, "the reading is 0% AT the deadline, not after it")
        XCTAssertEqual(QuotaDisplayDeadlines.next(limits: [RateLimits(sevenDay: window)], after: t0), reset)
    }

    func testAFreshnessEdgeIsStrictlyAfterTheMaximumAge() throws {
        let window = fiveHourWithAge()
        let observed = try XCTUnwrap(window.observedAt)
        let edge = observed.addingTimeInterval(600 + QuotaDisplayDeadlines.settle)
        XCTAssertTrue(QuotaDisplayDeadlines.edges(of: window).contains(edge))
        XCTAssertFalse(window.isStale(now: observed.addingTimeInterval(600)), "exactly at the age bound it still shows")
        XCTAssertTrue(window.isStale(now: edge), "a wake at the deadline sees the withheld reading, never the old one")
    }

    func testTheCarryoverEdgeIsWhenTheRemainingTimeFallsToTheThreshold() {
        let window = carryover()
        let edge = window.resetsAt.addingTimeInterval(-RateLimits.RateWindow.WindowType.fiveHour.stalenessThreshold)
        XCTAssertTrue(QuotaDisplayDeadlines.edges(of: window).contains(edge))
        XCTAssertTrue(window.isSuspectedCarryover(now: edge.addingTimeInterval(-1)))
        XCTAssertFalse(window.isSuspectedCarryover(now: edge))
        XCTAssertEqual(RateLimitDisplayValue(window: window, now: edge.addingTimeInterval(-1)).percentage, nil)
        XCTAssertEqual(RateLimitDisplayValue(window: window, now: edge).percentage, 40)
        // A weekly window and a reading of 0% have no carryover edge.
        XCTAssertEqual(QuotaDisplayDeadlines.edges(of: weekly()).count, 2, "reset and the observation time")
        let zero = RateLimits.RateWindow(usedPercentage: 0, resetsAt: window.resetsAt, windowType: .fiveHour,
                                         canBeStaleImmediatelyAfterReset: true, observedAt: t0)
        XCTAssertFalse(QuotaDisplayDeadlines.edges(of: zero).contains(edge))
    }

    /// The property the clocks rely on: between two consecutive deadlines the
    /// displayed verdict never changes, so a sleep to each deadline is enough.
    func testTheDisplayedVerdictChangesOnlyAtADeadline() {
        let windows = [weekly(), fiveHourWithAge(), fiveHourWithAge(resetsIn: 300), carryover(),
                       weekly(percent: 0, resetsIn: 30),
                       RateLimits.RateWindow(usedPercentage: 70, resetsAt: t0.addingTimeInterval(900), windowType: .sevenDay,
                                             canBeStaleImmediatelyAfterReset: false, observedAt: t0.addingTimeInterval(120))]
        for window in windows {
            let edges = Array(Set(QuotaDisplayDeadlines.edges(of: window))).sorted()
            let first = edges[0]
            XCTAssertEqual(verdict(window, at: first.addingTimeInterval(-3_600)), verdict(window, at: first.addingTimeInterval(-0.0001)),
                           "constant before the first deadline: \(window)")
            for (index, edge) in edges.enumerated() {
                let next = index + 1 < edges.count ? edges[index + 1] : edge.addingTimeInterval(86_400)
                let atEdge = verdict(window, at: edge)
                XCTAssertEqual(atEdge, verdict(window, at: edge.addingTimeInterval((next.timeIntervalSince(edge)) / 2)),
                               "constant after \(edge): \(window)")
                XCTAssertEqual(atEdge, verdict(window, at: next.addingTimeInterval(-0.0001)),
                               "constant until \(next): \(window)")
            }
        }
    }

    func testTheNextDeadlineIgnoresThePastAndIsNilWhenNothingIsPending() {
        let limits = RateLimits(fiveHour: fiveHourWithAge(), sevenDay: weekly())
        let all = Set(QuotaDisplayDeadlines.edges(of: limits))
        let last = all.max()!
        XCTAssertEqual(QuotaDisplayDeadlines.next(limits: [limits], after: t0.addingTimeInterval(-86_400)), all.min())
        XCTAssertNil(QuotaDisplayDeadlines.next(limits: [limits], after: last))
        XCTAssertNil(QuotaDisplayDeadlines.next(limits: [nil, RateLimits()], after: t0), "no window, no deadline, no wake")
    }

    func testACodexAccountRowChangesAtItsResetToo() throws {
        let reset = t0.addingTimeInterval(3_600)
        let candidate = QuotaAccountProjection.Candidate(
            account: "acct-a", label: "Codex", source: "rollout", percentage: 90, observedAt: t0.addingTimeInterval(-60),
            resetsAt: reset, windowID: "weekly", duration: 604_800, currentReadSucceeded: true, maximumAge: 600)
        let before = try XCTUnwrap(QuotaAccountProjection.select([candidate], now: t0).first)
        XCTAssertEqual(before.percentage, 90)
        XCTAssertTrue(QuotaDisplayDeadlines.edges(of: before).contains(reset))
        XCTAssertEqual(QuotaDisplayDeadlines.next(limits: [], accounts: [before], after: t0), reset)
        // Re-selecting at the deadline gives what the row must show then.
        let after = try XCTUnwrap(QuotaAccountProjection.select([candidate], now: reset).first)
        XCTAssertEqual(after.percentage, 0)
        XCTAssertNil(QuotaDisplayDeadlines.next(limits: [], accounts: [after], after: reset))
    }

    func testARetainedWeeklyHistoryRowReadsZeroFromItsResetAndSaysSo() {
        let reset = t0.addingTimeInterval(3_600)
        let record = QuotaHistoryRecord(scope: QuotaHistoryScope(provider: "claude", source: "usage-api", profile: "local"),
                                        account: "acct", windowID: "weekly", durationMinutes: 10_080, percentage: 88,
                                        observedAt: t0.addingTimeInterval(-60), resetsAt: reset)
        let row = QuotaHistoryPresentation(QuotaHistoryValue(record: record, ownershipVerified: true, currentUnknown: false))
        XCTAssertTrue(QuotaDisplayDeadlines.edges(of: row).contains(reset))
        XCTAssertEqual(row.weeklyPercentage(now: reset.addingTimeInterval(-1)), 88)
        XCTAssertEqual(row.weeklyPercentage(now: reset), 0, "the retained 88% reads 0% at the reset, with no new reading")
        XCTAssertEqual(QuotaDisplayDeadlines.edges(of: QuotaHistoryPresentation(
            QuotaHistoryValue(record: QuotaHistoryRecord(scope: record.scope, account: "acct", windowID: "weekly",
                                                         durationMinutes: 10_080, percentage: 1, observedAt: t0, resetsAt: nil),
                              ownershipVerified: true, currentUnknown: false))), [t0], "no reset time, no reset deadline")
    }

    // MARK: Visible quota label boundaries

    func testCountdownWakesAtMinuteBoundaryRatherThanEverySecond() throws {
        let reset = t0.addingTimeInterval(5_430) // 1h 30m 30s remaining
        let plan = QuotaLabelClockPlan(resets: [reset])
        let first = try XCTUnwrap(plan.nextWake(after: t0))
        XCTAssertEqual(first.timeIntervalSince(t0), 30 + QuotaDisplayDeadlines.settle, accuracy: 0.00001)
        XCTAssertEqual(Int(reset.timeIntervalSince(t0)) / 60, 90)
        XCTAssertEqual(Int(reset.timeIntervalSince(first)) / 60, 89)
        let second = try XCTUnwrap(plan.nextWake(after: first))
        XCTAssertEqual(second.timeIntervalSince(first), 60, accuracy: 0.00001)
    }

    func testDayLabelSleepsUntilDayToCountdownTransition() throws {
        let reset = t0.addingTimeInterval(3 * 86_400)
        let next = try XCTUnwrap(QuotaLabelClockPlan(resets: [reset]).nextWake(after: t0))
        XCTAssertEqual(next, reset.addingTimeInterval(-86_400 + QuotaDisplayDeadlines.settle))
        XCTAssertLessThan(reset.timeIntervalSince(next), 86_400)
    }

    func testExactMinuteAndDayBoundariesAdvanceStrictlyAndStopAtReset() throws {
        for remaining in [60.0, 3_600, 86_400] {
            let reset = t0.addingTimeInterval(remaining)
            let plan = QuotaLabelClockPlan(resets: [reset])
            let next = try XCTUnwrap(plan.nextWake(after: t0))
            XCTAssertGreaterThan(next, t0)
            XCTAssertLessThan(next.timeIntervalSince(t0), 0.001)
            XCTAssertGreaterThan(try XCTUnwrap(plan.nextWake(after: next)), next)
            XCTAssertNil(plan.nextWake(after: reset))
        }
        XCTAssertNil(QuotaLabelClockPlan().nextWake(after: t0), "no label, no periodic task")
    }

    func testRetainedAgeHasMinuteCadenceOnlyAfterItBecomesVisible() {
        let start = t0.addingTimeInterval(3_600)
        let plan = QuotaLabelClockPlan(relativeAgeStarts: [start])
        XCTAssertEqual(plan.nextWake(after: t0), start)
        XCTAssertEqual(plan.nextWake(after: start), start.addingTimeInterval(60))
        XCTAssertEqual(plan.nextWake(after: start.addingTimeInterval(60)), start.addingTimeInterval(120))
    }

    func testLabelPlanChoosesEarliestOfCountdownAndRetainedAge() {
        let plan = QuotaLabelClockPlan(resets: [t0.addingTimeInterval(90)], relativeAgeStarts: [.distantPast])
        XCTAssertEqual(plan.nextWake(after: t0), t0.addingTimeInterval(30 + QuotaDisplayDeadlines.settle))
        XCTAssertEqual(plan.nextWake(after: t0.addingTimeInterval(90)), t0.addingTimeInterval(150))
    }

    func testCalendarResetLabelSleepsToTomorrowThenTodayAcrossDST() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        // New York springs forward on March 8, 2026, the day before the reset.
        let reset = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 12)))
        let before = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 5, hour: 12)))
        let tomorrow = try XCTUnwrap(QuotaLabelClockPlan.nextCalendarLabelBoundary(reset: reset, after: before, calendar: calendar))
        XCTAssertEqual(calendar.component(.day, from: tomorrow), 8)
        XCTAssertEqual(calendar.component(.hour, from: tomorrow), 0)
        let today = try XCTUnwrap(QuotaLabelClockPlan.nextCalendarLabelBoundary(reset: reset, after: tomorrow, calendar: calendar))
        XCTAssertEqual(today, calendar.startOfDay(for: reset))
        XCTAssertEqual(today.timeIntervalSince(tomorrow), 23 * 3_600, "local midnight, not a fixed 24h timer")
        let fixed = try XCTUnwrap(QuotaLabelClockPlan.nextCalendarLabelBoundary(reset: reset, after: today, calendar: calendar))
        XCTAssertEqual(calendar.component(.day, from: fixed), 10)
        XCTAssertNil(QuotaLabelClockPlan.nextCalendarLabelBoundary(reset: reset, after: fixed, calendar: calendar))
    }

    // MARK: Per-test timeout

    /// corelibs XCTest has no `executionTimeAllowance`, and an await that is
    /// never resumed cannot be failed from outside. So a test still running
    /// after this long stops the runner with its name (and, through the Swift
    /// backtracer, every thread's stack) instead of blocking the suite
    /// forever (#154). The tests take milliseconds.
    nonisolated static let perTestTimeout: TimeInterval = 60
    private nonisolated(unsafe) var watchdog: DispatchWorkItem?

    nonisolated override func setUp() {
        super.setUp()
        let name = self.name
        let item = DispatchWorkItem {
            fatalError("\(name) timed out: still running after \(Int(Self.perTestTimeout)) s (per-test timeout, #154)")
        }
        watchdog = item
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.perTestTimeout, execute: item)
    }

    nonisolated override func tearDown() {
        watchdog?.cancel()
        watchdog = nil
        super.tearDown()
    }

    // MARK: The one-shot wake

    /// The clock the wake sleeps on. It is main-actor isolated like the wake
    /// and the tests (#154): as a plain class its async `sleep` and
    /// `waitForSleeps` ran on the global executor, so the wake's sleep
    /// appended to `requested`/`waiting` on one worker thread while the test
    /// read them on another and `advance` rewrote them on the main thread.
    /// The runner crashed in `Array.append`, or a sleep's continuation was
    /// lost from `waiting`, `advance` resumed nothing and `settled()` waited
    /// forever.
    @MainActor
    private final class FakeTime {
        var now: Date
        private(set) var requested: [Date] = []
        /// One entry per sleep: whether it was requested on the main thread.
        private(set) var sleptOnMainThread: [Bool] = []
        private var waiting: [(deadline: Date, continuation: CheckedContinuation<Void, Error>)] = []
        init(_ now: Date) { self.now = now }

        func sleep(until deadline: Date) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                sleptOnMainThread.append(Thread.isMainThread)
                requested.append(deadline)
                waiting.append((deadline, continuation))
            }
        }

        func advance(to time: Date) {
            now = time
            let due = waiting.filter { $0.deadline <= time }
            waiting.removeAll { $0.deadline <= time }
            for entry in due { entry.continuation.resume() }
        }

        /// Yields until `count` sleeps were requested. A sleep that never
        /// comes fails the test here rather than as a hang further on.
        func waitForSleeps(_ count: Int, within limit: TimeInterval = 5,
                           file: StaticString = #file, line: UInt = #line) async {
            let giveUp = Date().addingTimeInterval(limit)
            while requested.count < count {
                if Date() >= giveUp {
                    XCTFail("\(requested.count) of \(count) sleeps requested after \(limit) s", file: file, line: line)
                    return
                }
                await Task.yield()
            }
        }
    }

    // `wake.settled()` stays a direct await: it must read the armed task at
    // the call, before the released sleeper re-arms the next one. Wrapping
    // it in another task reads the NEXT sleeper and waits forever. The
    // per-test timeout bounds it instead.

    private func makeWake(_ time: FakeTime, limits: @escaping () -> [RateLimits?], fired: @escaping () -> Void)
        -> QuotaDeadlineWake {
        QuotaDeadlineWake(now: { time.now },
                          sleepUntil: { deadline in try await time.sleep(until: deadline) },
                          nextDeadline: { QuotaDisplayDeadlines.next(limits: limits(), after: $0) },
                          fire: fired)
    }

    /// The reviewed hole: no sessions, no new provider reading, a retained 90%
    /// reading whose reset passes. The wake fires once at the reset, the value
    /// read then is 0%, and nothing is armed afterwards.
    func testAResetPassingWithNoSessionsAndNoNewReadingFiresOnceAndStops() async throws {
        let time = FakeTime(t0)
        let window = weekly()
        let limits = RateLimits(sevenDay: window)
        var shown: [Int] = []
        let wake = makeWake(time, limits: { [limits] in [limits] }, fired: {
            shown.append(limits.sevenDay?.effectivePercentage(now: time.now) ?? -1)
        })

        // A scan every three seconds for a quiet minute: one sleep, no re-arming.
        for _ in 0..<20 { wake.refresh() }
        await time.waitForSleeps(1)
        XCTAssertEqual(time.requested, [try XCTUnwrap(QuotaDisplayDeadlines.edges(of: limits).filter { $0 > t0 }.min())],
                       "the wake sleeps to the first pending deadline")
        XCTAssertEqual(wake.armedFor, window.resetsAt)
        XCTAssertEqual(wake.wakeCount, 0, "nothing wakes between deadlines")
        XCTAssertEqual(window.effectivePercentage(now: time.now), 90)

        time.advance(to: window.resetsAt)
        await wake.settled()
        XCTAssertEqual(wake.wakeCount, 1)
        XCTAssertEqual(shown, [0], "the view's invalidation sees the reset reading, not the retained 90%")
        XCTAssertNil(wake.armedFor, "no deadline left, so no timer and no periodic churn")
        for _ in 0..<20 { wake.refresh() }
        XCTAssertNil(wake.armedFor)
        XCTAssertEqual(time.requested.count, 1)
    }

    func testFreshnessAndResetAreTwoWakesInOrderAndNeverMore() async throws {
        let time = FakeTime(t0)
        let limits = RateLimits(fiveHour: fiveHourWithAge(resetsIn: 7_200, maximumAge: 600), sevenDay: weekly(resetsIn: 90_000))
        var fired: [Date] = []
        let wake = makeWake(time, limits: { [limits] in [limits] }, fired: { fired.append(time.now) })
        wake.refresh()
        var expected = Array(Set(QuotaDisplayDeadlines.edges(of: limits).filter { $0 > t0 })).sorted()
        for (index, deadline) in expected.enumerated() {
            await time.waitForSleeps(index + 1)
            XCTAssertEqual(wake.armedFor, deadline)
            time.advance(to: deadline)
            await wake.settled()
        }
        XCTAssertEqual(fired, expected, "one wake per deadline, in order")
        expected.removeAll()
        XCTAssertNil(wake.armedFor)
        XCTAssertEqual(time.requested.count, fired.count)
    }

    /// #154: the fake clock must share the wake's actor. Off the main thread
    /// its arrays race with `advance` (lost sleepers, crashes in
    /// `Array.append`), which hung or crashed about one run in five.
    func testTheFakeClockIsDrivenOnTheMainThreadLikeTheWake() async {
        let time = FakeTime(t0)
        var limits = RateLimits(sevenDay: weekly(resetsIn: 7_200))
        let wake = makeWake(time, limits: { [limits] }, fired: {})
        wake.refresh()
        await time.waitForSleeps(1)
        limits = RateLimits(sevenDay: weekly(resetsIn: 1_800))
        wake.refresh()
        await time.waitForSleeps(2)
        XCTAssertEqual(time.sleptOnMainThread, [true, true], "every sleep is requested on the main actor")
        time.advance(to: .distantFuture)
        await wake.settled()
        XCTAssertEqual(wake.wakeCount, 1)
    }

    /// A new reading with an earlier deadline replaces the armed one; the stale
    /// sleeper then does nothing when it returns.
    func testAnEarlierDeadlineReplacesTheArmedOneAndTheOldSleeperIsInert() async {
        let time = FakeTime(t0)
        var limits = RateLimits(sevenDay: weekly(resetsIn: 7_200))
        var fired = 0
        let wake = makeWake(time, limits: { [limits] }, fired: { fired += 1 })
        wake.refresh()
        await time.waitForSleeps(1)
        let late = wake.armedFor
        limits = RateLimits(sevenDay: weekly(resetsIn: 1_800))
        wake.refresh()
        await time.waitForSleeps(2)
        XCTAssertNotEqual(wake.armedFor, late)
        XCTAssertEqual(wake.armedFor, t0.addingTimeInterval(1_800))
        time.advance(to: .distantFuture)
        await wake.settled()
        XCTAssertEqual(fired, 1, "only the current deadline fires")
    }

    /// A scan can run after the deadline while its sleeper is still queued.
    /// Refresh must deliver that invalidation, not discard it while finding
    /// the next strictly-future deadline. Releasing the old sleeper is inert.
    func testRefreshAfterDeadlineBeforeDeliveryInvalidatesExactlyOnce() async {
        let time = FakeTime(t0)
        let shell = ScannerShell()
        shell.limits = RateLimits(sevenDay: weekly(resetsIn: 60))
        let wake = makeWake(time, limits: { [shell.limits] }, fired: { shell.fire(time.now) })
        wake.refresh()
        await time.waitForSleeps(1)
        XCTAssertEqual(time.requested.count, 1)
        time.now = t0.addingTimeInterval(61) // deliberately hold the sleeper
        XCTAssertEqual(invalidations(shell) { wake.refresh() }, 1,
                       "refresh must publish the overdue reset before discarding its sleeper")
        XCTAssertEqual(wake.wakeCount, 1)
        XCTAssertNil(wake.armedFor)
        time.advance(to: time.now) // release the canceled, held delivery
        for _ in 0..<20 { await Task.yield(); wake.refresh() }
        XCTAssertEqual(wake.wakeCount, 1, "the held delivery must not fire twice")
        XCTAssertEqual(time.requested.count, 1, "no periodic work after the last edge")
        XCTAssertEqual(shell.limits?.sevenDay?.effectivePercentage(now: time.now), 0)
    }

    func testRefreshServesOverdueEdgeBeforeArmingALaterDeadline() async {
        let time = FakeTime(t0)
        let limits = RateLimits(fiveHour: fiveHourWithAge(resetsIn: 7_200), sevenDay: weekly(resetsIn: 60))
        var fired = 0
        let wake = makeWake(time, limits: { [limits] }, fired: { fired += 1 })
        wake.refresh()
        await time.waitForSleeps(1)
        time.now = t0.addingTimeInterval(61)
        wake.refresh()
        await time.waitForSleeps(2)
        XCTAssertEqual(fired, 1, "serve the overdue reset even when another edge is pending")
        XCTAssertEqual(wake.armedFor, t0.addingTimeInterval(540 + QuotaDisplayDeadlines.settle))
        time.advance(to: time.now)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(fired, 1)
        time.advance(to: .distantFuture)
        await wake.settled()
        XCTAssertEqual(fired, 2)
        XCTAssertNil(wake.armedFor)
    }

    // MARK: Observation

    @Observable
    final class ScannerShell {
        private var storedLimits: RateLimits?
        private(set) var tick = Date.distantPast
        /// The scanner's shape: the getter reads the tick.
        var limits: RateLimits? {
            get { _ = tick; return storedLimits }
            set { storedLimits = newValue }
        }
        func fire(_ now: Date) { tick = now }
    }

    func invalidations(_ shell: ScannerShell, _ act: () -> Void) -> Int {
        var count = 0
        withObservationTracking({ _ = shell.limits }, onChange: { count += 1 })
        act()
        return count
    }

    /// The review's replay, with the tick: assigning an equal value is
    /// suppressed (the reason the tick exists), and the tick invalidates a
    /// reader of the property. This replays the pattern with the real Core
    /// `RateLimits`; it is not the Mac scanner.
    func testAnObservedReaderIsInvalidatedByTheTickEvenWhenTheLimitsAreEqual() {
        let shell = ScannerShell()
        shell.limits = RateLimits(sevenDay: weekly())
        XCTAssertEqual(invalidations(shell) { shell.limits = RateLimits(sevenDay: weekly()) }, 0,
                       "an equal publication notifies nobody (Equatable suppression)")
        XCTAssertEqual(invalidations(shell) { shell.fire(t0.addingTimeInterval(3_600)) }, 1,
                       "the deadline tick re-evaluates the reader")
    }
}
