import XCTest
import Observation
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// #194 Energy saver: the real `SessionDisplayClockSource.run` loop (every
/// live clock, deadline clock, sort and count leaf) with a paused plan sleeps
/// for nothing and publishes nothing; the same plan unpaused ticks as before,
/// and resuming after a crossed deadline catches up exactly once.
@MainActor
final class EnergySaverClockTests: XCTestCase {
    private final class Count: @unchecked Sendable { var value = 0 }
    private enum SimulationEnd: Error { case reachedLimit }

    private func simulate(_ clock: SessionDisplayClockSource, plan: SessionDisplayClockPlan, from start: Date,
                          seconds: TimeInterval) async -> (wakes: Int, publications: Int) {
        var now = start
        let limit = start.addingTimeInterval(seconds)
        var wakes = 0
        let publications = Count()
        withObservationTracking { _ = clock.now } onChange: { publications.value += 1 }
        await clock.run(plan, date: { now }, sleepUntil: { deadline in
            guard deadline <= limit else { throw SimulationEnd.reachedLimit }
            wakes += 1
            now = deadline
        }, idleUntilCancelled: { throw SimulationEnd.reachedLimit })
        return (wakes, publications.value)
    }

    private let start = Date(timeIntervalSince1970: 1_794_550_000)

    func testPausedLeavesNeitherWakeNorPublishOverTenMinutes() async {
        let plans: [SessionDisplayClockPlan] = [
            .init(interval: 1, paused: true),
            .init(interval: 3, paused: true),
            .init(deadlines: [start.addingTimeInterval(30), start.addingTimeInterval(400)], paused: true),
            .init(quotaLabels: QuotaLabelClockPlan(relativeAgeStarts: [start.addingTimeInterval(-90)]), paused: true),
            .init(dayLabels: [start.addingTimeInterval(-3_600)], paused: true),
        ]
        for plan in plans {
            let clock = SessionDisplayClockSource(now: start)
            let result = await simulate(clock, plan: plan, from: start, seconds: 600)
            XCTAssertEqual(result.wakes, 0, "no timer fires for \(plan)")
            XCTAssertEqual(result.publications, 0, "no re-evaluation for \(plan)")
            XCTAssertNil(plan.nextWake(after: start))
        }
    }

    func testTheSamePlansTickWhenNotPaused() async {
        let clock = SessionDisplayClockSource(now: start)
        let result = await simulate(clock, plan: .init(interval: 1), from: start, seconds: 10)
        XCTAssertEqual(result.wakes, 10)
        XCTAssertGreaterThanOrEqual(result.publications, 1)
    }

    func testResumingAfterACrossedDeadlineCatchesUpOnce() async {
        let deadline = start.addingTimeInterval(30)
        let clock = SessionDisplayClockSource(now: start)
        _ = clock.evaluationTime(wall: start) // the leaf drew before the pause
        let paused = SessionDisplayClockPlan(deadlines: [deadline], paused: true)
        XCTAssertFalse(paused.crossedDeadline(evaluatedAt: start, now: start.addingTimeInterval(60)), "paused: no catch-up")
        let resumed = SessionDisplayClockPlan(deadlines: [deadline])
        XCTAssertNotEqual(paused, resumed, "resuming is a new plan, so SwiftUI restarts the leaf's task")
        let result = await simulate(clock, plan: resumed, from: start.addingTimeInterval(60), seconds: 60)
        XCTAssertEqual(result.publications, 1, "the missed deadline is shown once on the next look")
        XCTAssertEqual(result.wakes, 0, "and nothing else is scheduled")
    }
}
