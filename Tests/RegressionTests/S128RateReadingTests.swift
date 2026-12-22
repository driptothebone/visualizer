import ClaudeVisualizerCore
import Foundation

// s128 — F-120: the Claude 5-hour bar read "No recent reading" for the first
// ~10 minutes of every window. The reset-carryover filter hides any nonzero
// reading while more than 4h50m remain, because it cannot tell a fresh "5%"
// from the previous window's number carried past the reset. Being the newest
// reading, that hidden 5% also beat the account API's good value.
//
// Fix: a statusline file seen crossing the reset with a CHANGED percentage is
// proven fresh; the same percentage across the reset, or a first sighting,
// stays under the filter; and a merge never lets a suspected-carryover reading
// beat a live one for the same window.

private func s128Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func s128Local(_ hour: Int, _ minute: Int) -> Date {
    // 2026-09-24 in CEST (UTC+2).
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 2 * 3600)!
    return calendar.date(from: DateComponents(year: 2026, month: 9, day: 24, hour: hour, minute: minute))!
}

private let s128OldReset = 1_790_266_800 // 18:20 CEST
private let s128NewReset = 1_790_284_800 // 23:20 CEST, the next 5-hour window

private func s128Statusline(fiveHour: Int, resetsAt: Int, apiDurationMs: Int) -> Data {
    let payload: [String: Any] = [
        "session_id": "00000000-0000-4000-8000-000000000000",
        "cost": ["total_api_duration_ms": apiDurationMs],
        "rate_limits": [
            "five_hour": ["used_percentage": fiveHour, "resets_at": resetsAt],
            "seven_day": ["used_percentage": 45, "resets_at": 1_790_733_600],
        ],
    ]
    return try! JSONSerialization.data(withJSONObject: payload)
}

private func s128Read(
    _ percentage: Int,
    resetsAt: Int,
    api: Int,
    at date: Date,
    path: String = "/tmp/rate-limits-a.json",
    clock: inout ClaudeStatuslineRateLimits.ObservationClock
) -> RateLimits? {
    ClaudeStatuslineRateLimits.reading(
        data: s128Statusline(fiveHour: percentage, resetsAt: resetsAt, apiDurationMs: api),
        path: path, modificationDate: date, clock: &clock
    )
}

private func s128Source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let text = try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8) else {
        fputs("FAIL: could not read source \(relative)\n", stderr)
        exit(1)
    }
    return text
}

func runS128RateReadingTests() {
    testS128ReadingSeenCrossingTheResetDisplaysAtOnce()
    testS128CarryoverAndFirstSightingsStayFiltered()
    testS128SuspectedCarryoverNeverBeatsALiveReading()
}

private func testS128ReadingSeenCrossingTheResetDisplaysAtOnce() {
    var clock = ClaudeStatuslineRateLimits.ObservationClock()
    _ = s128Read(100, resetsAt: s128OldReset, api: 19_000_000, at: s128Local(18, 10), clock: &clock)
    let fresh = s128Read(5, resetsAt: s128NewReset, api: 19_050_000, at: s128Local(18, 25), clock: &clock)
    let now = s128Local(18, 26)
    s128Expect(fresh?.fiveHour?.isStale(now: now) == false,
               "a file seen crossing the reset at a changed percentage is a fresh reading")
    s128Expect(RateLimitDisplayValue(window: fresh?.fiveHour, now: now).percentage == 5,
               "the 5-hour bar shows 5% four minutes into the window, not 'No recent reading'")

    // Later readings of the same window from the same file stay proven, and so
    // do unchanged re-reads of it on later polls.
    let later = s128Read(7, resetsAt: s128NewReset, api: 19_090_000, at: s128Local(18, 28), clock: &clock)
    let reread = s128Read(7, resetsAt: s128NewReset, api: 19_090_000, at: s128Local(18, 28), clock: &clock)
    s128Expect(later?.fiveHour?.isStale(now: s128Local(18, 29)) == false
               && reread?.fiveHour?.isStale(now: s128Local(18, 29)) == false,
               "the file stays proven for the rest of the window")

    // A window the file did not cross (weekly, unchanged) keeps its own rules.
    s128Expect(fresh?.sevenDay?.canBeStaleImmediatelyAfterReset == false,
               "weekly observations never use the carryover greying heuristic")
}

private func testS128CarryoverAndFirstSightingsStayFiltered() {
    var clock = ClaudeStatuslineRateLimits.ObservationClock()
    _ = s128Read(62, resetsAt: s128OldReset, api: 1_000, at: s128Local(18, 10), clock: &clock)
    let carried = s128Read(62, resetsAt: s128NewReset, api: 1_000, at: s128Local(18, 22), clock: &clock)
    s128Expect(carried?.fiveHour?.isStale(now: s128Local(18, 23)) == true,
               "the previous window's percentage under the new resets_at is still hidden as carryover")

    var launched = ClaudeStatuslineRateLimits.ObservationClock()
    let firstSighting = s128Read(5, resetsAt: s128NewReset, api: 1_000, at: s128Local(18, 25), clock: &launched)
    s128Expect(firstSighting?.fiveHour?.isStale(now: s128Local(18, 26)) == true,
               "a first sighting in the window's first minutes has nothing to compare, so the filter stays")
    s128Expect(firstSighting?.fiveHour?.isStale(now: s128Local(18, 31)) == false,
               "and it displays once the carryover zone has passed, as before")

    // Forgetting a file forgets its history: a later reading is a first sighting.
    var forgetful = ClaudeStatuslineRateLimits.ObservationClock()
    _ = s128Read(100, resetsAt: s128OldReset, api: 1_000, at: s128Local(18, 10), clock: &forgetful)
    forgetful.retain(paths: [])
    let afterForget = s128Read(5, resetsAt: s128NewReset, api: 2_000, at: s128Local(18, 25), clock: &forgetful)
    s128Expect(afterForget?.fiveHour?.isStale(now: s128Local(18, 26)) == true,
               "a file dropped from the polled set loses its crossing history")
}

private func testS128SuspectedCarryoverNeverBeatsALiveReading() {
    var clock = ClaudeStatuslineRateLimits.ObservationClock()
    let file = s128Read(5, resetsAt: s128NewReset, api: 1_000, at: s128Local(18, 25), clock: &clock)
    let api = RateLimits(fiveHour: RateLimits.RateWindow(
        usedPercentage: 4,
        resetsAt: Date(timeIntervalSince1970: TimeInterval(s128NewReset)),
        windowType: .fiveHour,
        canBeStaleImmediatelyAfterReset: false,
        observedAt: s128Local(18, 23),
        maximumObservationAge: DomainTiming.Claude.quotaCacheTTL
    ))
    let now = s128Local(18, 26)
    s128Expect(RateLimits.merged(file, api)?.fiveHour?.usedPercentage == 5,
               "precondition: without `now` the newer hidden reading wins the tie-break")
    let merged = RateLimits.merged(file, api, now: now)
    s128Expect(RateLimitDisplayValue(window: merged?.fiveHour, now: now).percentage == 4,
               "a suspected-carryover reading does not blank the bar over the account API's live value")
    s128Expect(RateLimits.merged(api, file, now: now)?.fiveHour?.usedPercentage == 4,
               "the preference holds in either argument order")

    // An EXPIRED reading is not live, so an ordinary tie-break decides; the
    // rule never resurrects an old value over a newer one.
    let expired = RateLimits(fiveHour: RateLimits.RateWindow(
        usedPercentage: 4,
        resetsAt: Date(timeIntervalSince1970: TimeInterval(s128NewReset)),
        windowType: .fiveHour,
        canBeStaleImmediatelyAfterReset: false,
        observedAt: s128Local(18, 14),
        maximumObservationAge: DomainTiming.Claude.quotaCacheTTL
    ))
    s128Expect(expired.fiveHour?.isStale(now: now) == true && file?.fiveHour?.isSuspectedCarryover(now: now) == true,
               "precondition: the other reading has expired while the file is still suspect")
    s128Expect(RateLimits.merged(file, expired, now: now)?.fiveHour?.usedPercentage == 5,
               "an expired reading does not win just because the other one is suspect")

    let scanner = s128Source("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
    // #194: the loader's loop lives in ClaudeVisualizerCore.
    let loader = s128Source("Sources/ClaudeVisualizerCore/ClaudeStatuslineRateLimits.swift")
    s128Expect(scanner.contains("RateLimits.merged(claudeFileRateLimits, claudeAPIRateLimits?.observed(since: readingsCountFrom), now: Date())"),
               "the scanner merges the statusline and API readings with the live-reading preference")
    s128Expect(loader.contains("RateLimits.merged(result, reading.observed(since: readingsCountFrom), now: now)"),
               "the statusline loader merges files with the live-reading preference")
}
