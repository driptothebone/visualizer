import XCTest
import Observation
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// #177 D review pass 1 (finding 2): a recent-event label (`23:57`) must read
/// `Yesterday 23:57` after midnight and the date after the next one, with no
/// other input changing and no repeating clock. These drive the production
/// `SessionDisplayClockSource.run` loop (the leaf's task) with a stand-in wall
/// clock and sleep, and count the publications the leaf would re-evaluate for.
/// The Core rule that picks each wake is Linux-tested in
/// `LinuxSettledUIPublicationTests`.
@MainActor
final class SettledDayLabelClockTests: XCTestCase {
    private enum End: Error { case limit }
    private final class Count: @unchecked Sendable { var value = 0 }

    private func calendar(_ zone: String = "America/New_York") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private func text(_ event: Date, _ now: Date, _ calendar: Calendar) -> String {
        RecentEventTimestampFormatter.string(event, now: now, calendar: calendar,
                                             locale: Locale(identifier: "en_GB"), yesterday: "Yesterday")
    }

    /// Runs the loop from `start`: each sleep jumps the wall clock to its
    /// deadline. Returns the wakes slept for and what the leaf showed after
    /// each publication.
    private func run(_ clock: SessionDisplayClockSource, plan: SessionDisplayClockPlan, calendar: Calendar,
                     event: Date, from start: Date, days: Double) async -> (wakes: [Date], shown: [String], publications: Int) {
        var wall = start
        let limit = start.addingTimeInterval(days * 86_400)
        var wakes: [Date] = []
        var shown: [String] = []
        var publications = 0
        var seen = clock.now
        func observe() {
            if clock.now != seen {
                publications += 1
                seen = clock.now
                shown.append(text(event, clock.evaluationTime(wall: wall), calendar))
            }
        }
        await clock.run(plan, date: { wall }, sleepUntil: { deadline in
            observe()
            guard deadline <= limit else { throw End.limit }
            wakes.append(deadline)
            wall = deadline
        }, calendar: { calendar }, idleUntilCancelled: { observe(); throw End.limit })
        observe()
        return (wakes, shown, publications)
    }

    func testTheCompactCapsuleReadsYesterdayThenTheDateWithNoOtherInput() async {
        let newYork = calendar()
        let event = newYork.date(from: DateComponents(year: 2026, month: 10, day: 28, hour: 23, minute: 57))!
        let start = event.addingTimeInterval(120)
        let clock = SessionDisplayClockSource(now: start)
        XCTAssertEqual(text(event, clock.evaluationTime(wall: start), newYork), "23:57")
        let result = await run(clock, plan: .init(dayLabels: [event]), calendar: newYork, event: event, from: start, days: 5)
        XCTAssertEqual(result.wakes, [newYork.date(from: DateComponents(year: 2026, month: 10, day: 29))!,
                                      newYork.date(from: DateComponents(year: 2026, month: 10, day: 30))!],
                       "exactly the two local midnights, and then nothing for days")
        XCTAssertEqual(result.shown, ["Yesterday 23:57", "28 Oct 23:57"])
        XCTAssertEqual(result.publications, 2)
    }

    func testAnOldLabelAndAnUnchangedDayHaveNoWakesAndNoPublications() async {
        let newYork = calendar()
        let old = newYork.date(from: DateComponents(year: 2026, month: 10, day: 1, hour: 9, minute: 15))!
        let start = old.addingTimeInterval(20 * 86_400)
        let clock = SessionDisplayClockSource(now: start)
        let idle = await run(clock, plan: .init(dayLabels: [old]), calendar: newYork, event: old, from: start, days: 30)
        XCTAssertEqual(idle.wakes, [])
        XCTAssertEqual(idle.publications, 0)
        // And a plan with no day label and no interval is as idle as before.
        XCTAssertNil(SessionDisplayClockPlan().nextWake(after: start, calendar: newYork))
        // Within one day nothing wakes before midnight: no minute or scan tick.
        let event = newYork.date(from: DateComponents(year: 2026, month: 10, day: 28, hour: 8))!
        let morning = event.addingTimeInterval(60)
        let midnight = newYork.date(from: DateComponents(year: 2026, month: 10, day: 29))!
        XCTAssertEqual(SessionDisplayClockPlan(dayLabels: [event]).nextWake(after: morning, calendar: newYork), midnight)
    }

    /// The task starts after midnight passed with the leaf last evaluated
    /// before it (a sleeping Mac): one catch-up publication.
    func testALateStartCatchesUpAMidnightCrossedAfterTheLastEvaluation() async {
        let newYork = calendar()
        let event = newYork.date(from: DateComponents(year: 2026, month: 10, day: 28, hour: 23, minute: 57))!
        let evaluatedAt = event.addingTimeInterval(120)
        let clock = SessionDisplayClockSource(now: evaluatedAt)
        _ = clock.evaluationTime(wall: evaluatedAt)
        let after = newYork.date(from: DateComponents(year: 2026, month: 10, day: 29, hour: 7))!
        let result = await run(clock, plan: .init(dayLabels: [event]), calendar: newYork, event: event, from: after, days: 5)
        XCTAssertEqual(result.shown.first, "Yesterday 23:57")
        XCTAssertEqual(result.publications, 2, "the catch-up, then the second midnight")
    }

    /// A time-zone or clock change moves the epoch and `now`: the leaf is
    /// evaluated again at once, and its plan differs, so the sleeping task
    /// restarts with boundaries of the new zone.
    func testACalendarChangePublishesOnceAndChangesThePlan() {
        let newYork = calendar()
        let event = newYork.date(from: DateComponents(year: 2026, month: 10, day: 28, hour: 23, minute: 57))!
        let start = event.addingTimeInterval(120)
        let clock = SessionDisplayClockSource(now: start)
        let before = SessionDisplayClockPlan(dayLabels: [event], calendarEpoch: clock.calendarEpoch)
        let publications = Count()
        withObservationTracking({ _ = clock.now; _ = clock.calendarEpoch }, onChange: { publications.value += 1 })
        clock.calendarChanged(wall: start.addingTimeInterval(5))
        XCTAssertEqual(publications.value, 1)
        let after = SessionDisplayClockPlan(dayLabels: [event], calendarEpoch: clock.calendarEpoch)
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(SessionDisplayClockPlan(dayLabels: [event]), SessionDisplayClockPlan(dayLabels: [event]),
                       "an unchanged leaf keeps its plan: no restart")
        // In Tokyo the same event has a different next midnight.
        let tokyo = calendar("Asia/Tokyo")
        XCTAssertNotEqual(after.nextWake(after: start, calendar: newYork), after.nextWake(after: start, calendar: tokyo))
        XCTAssertEqual(after.nextWake(after: start, calendar: tokyo),
                       tokyo.date(from: DateComponents(year: 2026, month: 10, day: 30)))
        XCTAssertEqual(SessionDisplayClockSource.calendarChangeNotifications.count, 4)
    }

    /// Unrelated leaves keep their plans exactly: no day label means no epoch.
    func testLeavesWithoutDayLabelsAreUnchanged() {
        let plan = SessionDisplayClockPlan(interval: 3)
        XCTAssertTrue(plan.dayLabels.isEmpty)
        XCTAssertEqual(plan.calendarEpoch, 0)
        let start = Date(timeIntervalSince1970: 1_794_550_000)
        XCTAssertEqual(plan.nextWake(after: start), start.addingTimeInterval(3))
    }
}
