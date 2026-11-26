import XCTest
import Foundation
import Observation
@testable import ClaudeVisualizerCore

/// #177 D: what the scanner's 1 s fast tick and 3 s full scan publish to the
/// views when nothing changed. Linux twin of the Mac
/// `SettledUIPublicationTests` (PeerSessionViewTests): the Observation checks
/// run the real Core store and the scanner's one write path
/// (`ObservedAssignment`); the source checks pin the scanner to it.
final class LinuxSettledUIPublicationTests: XCTestCase {
    /// The scanner's Recent Events publication, shape for shape: the store is
    /// not observed, the published array is, and every change goes through
    /// `ObservedAssignment.assignIfChanged` (`SessionScanner.assignIfChanged`).
    @Observable
    final class Feed {
        var recentSessionEvents: [RecentSessionEvent] = []
        @ObservationIgnored var store = RecentSessionEventStore()

        /// The fast tick (`removeAvailabilityEventsForActiveSessions`).
        @discardableResult
        func fastTick(_ snapshots: [RecentSessionEventStore.SessionSnapshot]) -> Bool {
            let didChange = store.removeAvailabilityEventsForActiveSessions(snapshots)
            ObservedAssignment.assignIfChanged(self, \.recentSessionEvents, store.events)
            return didChange
        }

        /// The full scan (`recordRecentEvents`).
        func fullScan(previous: [RecentSessionEventStore.SessionSnapshot],
                      current: [RecentSessionEventStore.SessionSnapshot], now: Date) {
            store.reconcile(previous: Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) }),
                            current: current, provider: "claude", activeBlockers: current, now: now)
            ObservedAssignment.assignIfChanged(self, \.recentSessionEvents, store.events)
        }

        /// `recordAccomplishedEvent`.
        func accomplished(_ snapshot: RecentSessionEventStore.SessionSnapshot, at: Date) {
            store.appendAccomplishedEvent(for: snapshot, message: "goal accomplished", timestamp: at)
            ObservedAssignment.assignIfChanged(self, \.recentSessionEvents, store.events)
        }

        /// The dead-session departure in `fullScan`/`finalizeDeadCodexSessions`.
        func departed(_ snapshot: RecentSessionEventStore.SessionSnapshot, at: Date) {
            store.appendDepartureEvent(for: snapshot, timestamp: at)
            ObservedAssignment.assignIfChanged(self, \.recentSessionEvents, store.events)
        }
    }

    /// How many times a reader of `recentSessionEvents` (a view body) is
    /// invalidated by `change`.
    private func invalidations(_ feed: Feed, _ change: () -> Void) -> Int {
        let box = Counter()
        withObservationTracking({ _ = feed.recentSessionEvents }, onChange: { box.count += 1 })
        change()
        return box.count
    }

    private final class Counter: @unchecked Sendable { var count = 0 }

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func snapshot(_ id: String, active: Bool, finishedAt: Date? = nil) -> RecentSessionEventStore.SessionSnapshot {
        .init(id: id, displayName: "row-\(id)", logicalKey: "/srv/accounts/\(id)", isActive: active,
              availableSince: active ? nil : finishedAt)
    }

    /// One idle session with a finish event, one working session.
    private func settledFeed() -> (Feed, [RecentSessionEventStore.SessionSnapshot]) {
        let feed = Feed()
        let roster = [snapshot("alpha", active: false, finishedAt: t0.addingTimeInterval(-120)),
                      snapshot("beta", active: true)]
        feed.fullScan(previous: [], current: roster, now: t0)
        XCTAssertEqual(feed.recentSessionEvents.map(\.sessionId), ["alpha"])
        return (feed, roster)
    }

    func testUnchangedFastTicksAndFullScansInvalidateNothing() {
        let (feed, roster) = settledFeed()
        var fastTicks = 0
        var fullScans = 0
        for second in 1...60 {
            fastTicks += invalidations(feed) { XCTAssertFalse(feed.fastTick(roster)) }
            if second % 3 == 0 {
                fullScans += invalidations(feed) {
                    feed.fullScan(previous: roster, current: roster, now: t0.addingTimeInterval(Double(second)))
                }
            }
        }
        XCTAssertEqual(fastTicks, 0, "60 unchanged fast ticks invalidate no reader")
        XCTAssertEqual(fullScans, 0, "20 unchanged full scans invalidate no reader")
        XCTAssertEqual(feed.recentSessionEvents.map(\.sessionId), ["alpha"])
    }

    func testRealInsertAndRemoveStillInvalidate() {
        let (feed, roster) = settledFeed()
        let before = feed.recentSessionEvents
        // beta finishes: working -> idle inserts its finish.
        let betaIdle = [roster[0], snapshot("beta", active: false, finishedAt: t0.addingTimeInterval(5))]
        XCTAssertEqual(invalidations(feed) { feed.fullScan(previous: roster, current: betaIdle, now: t0.addingTimeInterval(6)) }, 1)
        XCTAssertEqual(feed.recentSessionEvents.map(\.sessionId), ["alpha", "beta"])
        XCTAssertNotEqual(feed.recentSessionEvents, before)
        // alpha works again: the fast tick removes its finish.
        let alphaActive = [snapshot("alpha", active: true), betaIdle[1]]
        XCTAssertEqual(invalidations(feed) { XCTAssertTrue(feed.fastTick(alphaActive)) }, 1)
        XCTAssertEqual(feed.recentSessionEvents.map(\.sessionId), ["beta"])
        // An accomplishment and a departure each publish once; repeating
        // either is no change in the store (it dedupes), so nothing.
        XCTAssertEqual(invalidations(feed) { feed.accomplished(snapshot("beta", active: false), at: t0.addingTimeInterval(7)) }, 1)
        XCTAssertEqual(invalidations(feed) { feed.accomplished(snapshot("beta", active: false), at: t0.addingTimeInterval(8)) }, 0)
        XCTAssertEqual(invalidations(feed) { feed.departed(snapshot("gamma", active: false), at: t0.addingTimeInterval(9)) }, 1)
        XCTAssertEqual(invalidations(feed) { feed.departed(snapshot("gamma", active: false), at: t0.addingTimeInterval(10)) }, 0)
        XCTAssertEqual(Set(feed.recentSessionEvents.map(\.sessionId)), ["beta", "gamma"])
        XCTAssertEqual(invalidations(feed) { XCTAssertFalse(feed.fastTick(alphaActive)) }, 0)
    }

    /// A re-created event is a new event even when every visible field is the
    /// same: `id` is part of the comparison.
    func testEventEqualityIncludesIdentity() {
        let a = RecentSessionEvent(sessionId: "s", timestamp: t0, sessionName: "n", message: "available", icon: "i", color: "green")
        let b = RecentSessionEvent(sessionId: "s", timestamp: t0, sessionName: "n", message: "available", icon: "i", color: "green")
        XCTAssertEqual(a, a)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual([a, b], [a, b])
        XCTAssertNotEqual([a], [b])
    }

    func testAssignIfChangedWritesOnlyChanges() {
        let feed = Feed()
        feed.store.appendDepartureEvent(for: snapshot("alpha", active: false), timestamp: t0)
        XCTAssertTrue(ObservedAssignment.assignIfChanged(feed, \.recentSessionEvents, feed.store.events))
        XCTAssertFalse(ObservedAssignment.assignIfChanged(feed, \.recentSessionEvents, feed.store.events))
        XCTAssertTrue(ObservedAssignment.assignIfChanged(feed, \.recentSessionEvents, []))
        XCTAssertTrue(feed.recentSessionEvents.isEmpty)
    }

    // MARK: Recent-event timestamp text (DetailWindowView, DashboardOverviewView, rows)

    private func newYork() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }

    func testTimestampTextIsFormattedOncePerEventAndDay() {
        let calendar = newYork()
        let locale = Locale(identifier: "en_GB")
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 29, hour: 18))!
        let event = calendar.date(from: DateComponents(year: 2026, month: 10, day: 29, hour: 15, minute: 42))!
        RecentEventTimestampFormatter.memo.removeAll()
        for pass in 0..<100 {
            // Body passes during the same day, seconds apart.
            XCTAssertEqual(RecentEventTimestampFormatter.string(event, now: now.addingTimeInterval(Double(pass)),
                                                                calendar: calendar, locale: locale), "15:42")
        }
        XCTAssertEqual(RecentEventTimestampFormatter.memo.misses, 1, "formatted once")
        XCTAssertEqual(RecentEventTimestampFormatter.memo.hits, 99)
        // The next day the same event reads differently: a new key.
        let tomorrow = now.addingTimeInterval(86_400)
        XCTAssertEqual(RecentEventTimestampFormatter.string(event, now: tomorrow, calendar: calendar, locale: locale), "Yesterday 15:42")
        XCTAssertEqual(RecentEventTimestampFormatter.string(event, now: tomorrow, calendar: calendar, locale: locale,
                                                            yesterday: "Gestern"), "Gestern 15:42")
        XCTAssertEqual(RecentEventTimestampFormatter.memo.misses, 3)
        // Locale and time zone are part of the key.
        let older = now.addingTimeInterval(3 * 86_400)
        XCTAssertEqual(RecentEventTimestampFormatter.string(event, now: older, calendar: calendar, locale: locale), "29 Oct 15:42")
        XCTAssertEqual(RecentEventTimestampFormatter.string(event, now: older, calendar: calendar, locale: Locale(identifier: "de_CH")),
                       RecentEventTimestampFormatter.format(event, now: older, calendar: calendar, locale: Locale(identifier: "de_CH"), yesterday: "Yesterday"))
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(RecentEventTimestampFormatter.string(event, now: now, calendar: utc, locale: locale), "19:42")
        XCTAssertEqual(RecentEventTimestampFormatter.memo.misses, 6)
    }

    /// Cached text equals freshly formatted text across midnight and both
    /// daylight-saving changes, for every (event, now) pair.
    func testCachedTextMatchesUncachedAcrossMidnightAndDST() {
        let calendar = newYork()
        let locale = Locale(identifier: "en_GB")
        RecentEventTimestampFormatter.memo.removeAll()
        for anchor in [DateComponents(year: 2026, month: 3, day: 8), DateComponents(year: 2026, month: 11, day: 1),
                       DateComponents(year: 2026, month: 11, day: 15)] {
            let start = calendar.date(from: anchor)!.addingTimeInterval(-2 * 86_400)
            let instants = stride(from: 0.0, through: 4 * 86_400, by: 3_593).map { start.addingTimeInterval($0) }
            for event in instants.prefix(40) {
                for now in instants where now >= event {
                    XCTAssertEqual(RecentEventTimestampFormatter.string(event, now: now, calendar: calendar, locale: locale),
                                   RecentEventTimestampFormatter.format(event, now: now, calendar: calendar, locale: locale, yesterday: "Yesterday"))
                }
            }
        }
        XCTAssertGreaterThan(RecentEventTimestampFormatter.memo.hits, RecentEventTimestampFormatter.memo.misses)
    }

    // MARK: Row publication by meaning (review pass 1, finding 1)

    /// A row type whose `==` is partial, as `ClaudeSession`'s is: id and the
    /// compared task flag only. Tokens, cost and the display name are stored
    /// fields the scan gate sees and `==` does not.
    struct Row: Equatable {
        var id: String
        var currentTaskIsActive = false
        var totalTokensConsumed = 1_200
        var estimatedCostUSD = 0.01
        var displayNameOverride: String?
        var sourceObservedAt = Date(timeIntervalSince1970: 0)
        static func == (lhs: Row, rhs: Row) -> Bool {
            lhs.id == rhs.id && lhs.currentTaskIsActive == rhs.currentTaskIsActive
        }
    }

    /// The scanner's published rows next to its Recent Events feed, shape for
    /// shape: rows in `PublishedRows` behind a forwarding property, the gate
    /// off to the side, and `scan` the scanner's `if gate.admit(rows) { rows = … }`.
    @Observable
    final class RowFeed {
        private var publication = PublishedRows<Row>()
        var rows: [Row] {
            get { publication.rows }
            set { ObservedAssignment.publish(self, \.publication, newValue) }
        }
        var recentSessionEvents: [RecentSessionEvent] = []
        @ObservationIgnored var gate = ScanPublicationGate(ignoring: ["sourceObservedAt"])

        @discardableResult
        func scan(_ found: [Row]) -> Bool {
            let admitted = gate.admit(found)
            if admitted { rows = found }
            return admitted
        }
    }

    /// What the scanner did before: the rows in a plain observed array.
    @Observable
    final class PlainRowFeed {
        var rows: [Row] = []
        var recentSessionEvents: [RecentSessionEvent] = []
        @ObservationIgnored var gate = ScanPublicationGate(ignoring: ["sourceObservedAt"])

        func scan(_ found: [Row]) {
            if gate.admit(found) { rows = found }
        }
    }

    private func combinedInvalidations<T: Observable>(_ feed: T, read: @escaping () -> Void, _ change: () -> Void) -> Int {
        let box = Counter()
        withObservationTracking(read, onChange: { box.count += 1 })
        change()
        return box.count
    }

    private let settledRow = Row(id: "alpha")

    func testPartialEqualityIsBlindToTokenCostAndNameChanges() {
        // The trap itself: these changes are invisible to `==`.
        var changed = settledRow
        changed.totalTokensConsumed += 1
        XCTAssertEqual(changed, settledRow)
        changed = settledRow; changed.estimatedCostUSD += 0.5
        XCTAssertEqual(changed, settledRow)
        changed = settledRow; changed.displayNameOverride = "renamed"
        XCTAssertEqual(changed, settledRow)
        // A plain observed array, with the gate admitting the change, says
        // nothing to a reader of only that array (the scanner's old shape):
        // what hid it was a second feed rewritten on every tick.
        let plain = PlainRowFeed()
        plain.scan([settledRow])
        let reader = combinedInvalidations(plain, read: { _ = plain.rows; _ = plain.recentSessionEvents }) {
            var next = settledRow; next.totalTokensConsumed += 100
            plain.scan([next])
        }
        XCTAssertEqual(reader, 0, "control: the equal-by-== write is swallowed by the setter")
        XCTAssertEqual(plain.rows[0].totalTokensConsumed, 1_300, "the row is stored, but no reader is told")
    }

    func testEveryAdmittedFieldChangeNotifiesOnceForRowAndCombinedReaders() {
        let edits: [(String, (inout Row) -> Void)] = [
            ("tokens", { $0.totalTokensConsumed += 100 }),
            ("cost", { $0.estimatedCostUSD += 0.25 }),
            ("display name", { $0.displayNameOverride = "renamed" }),
            ("compared flag (control)", { $0.currentTaskIsActive.toggle() }),
        ]
        for (name, edit) in edits {
            let feed = RowFeed()
            XCTAssertTrue(feed.scan([settledRow]))
            var next = settledRow
            edit(&next)
            var admitted = false
            let combined = combinedInvalidations(feed, read: { _ = feed.rows; _ = feed.recentSessionEvents }) {
                admitted = feed.scan([next])
            }
            XCTAssertTrue(admitted, "\(name): the gate admits the change")
            XCTAssertEqual(combined, 1, "\(name): a reader of both feeds is invalidated once")
            XCTAssertEqual(feed.rows[0].totalTokensConsumed, next.totalTokensConsumed, "\(name): the new row is what is stored")
            XCTAssertEqual(feed.rows[0].estimatedCostUSD, next.estimatedCostUSD)
            XCTAssertEqual(feed.rows[0].displayNameOverride, next.displayNameOverride)
            // A reader of the rows alone, on a fresh feed.
            let rowsOnly = RowFeed()
            rowsOnly.scan([settledRow])
            XCTAssertEqual(combinedInvalidations(rowsOnly, read: { _ = rowsOnly.rows }) { rowsOnly.scan([next]) }, 1,
                           "\(name): a reader of the rows alone is invalidated once")
        }
    }

    func testUnchangedRoundsNotifyNothingAndStampsAreNotContent() {
        let feed = RowFeed()
        feed.scan([settledRow])
        var total = 0
        for second in 1...60 {
            var again = settledRow
            again.sourceObservedAt = Date(timeIntervalSince1970: Double(second))   // re-taken every read
            total += combinedInvalidations(feed, read: { _ = feed.rows; _ = feed.recentSessionEvents }) {
                XCTAssertFalse(feed.scan([again]))
            }
        }
        XCTAssertEqual(total, 0, "60 unchanged rounds invalidate no reader")
        XCTAssertEqual(feed.gate.skippedCount, 60)
        XCTAssertEqual(feed.gate.publishedCount, 1)
        // Unchanged rounds in between do not hide a later change.
        var next = settledRow
        next.estimatedCostUSD += 1
        XCTAssertEqual(combinedInvalidations(feed, read: { _ = feed.rows }) { feed.scan([next]) }, 1)
        XCTAssertEqual(combinedInvalidations(feed, read: { _ = feed.rows }) { feed.scan([next]) }, 0)
    }

    func testClearingAndInPlaceEditsNotifyOnlyWhenTheyChangeSomething() {
        let feed = RowFeed()
        // A repeated clear of an empty list is not a publication.
        XCTAssertEqual(combinedInvalidations(feed, read: { _ = feed.rows }) { feed.rows = [] }, 0)
        feed.scan([settledRow])
        // The fast tick's in-place edit of the compared flag.
        XCTAssertEqual(combinedInvalidations(feed, read: { _ = feed.rows }) { feed.rows[0].currentTaskIsActive = true }, 1)
        XCTAssertTrue(feed.rows[0].currentTaskIsActive)
        XCTAssertEqual(combinedInvalidations(feed, read: { _ = feed.rows }) { feed.rows = [] }, 1)
        XCTAssertEqual(combinedInvalidations(feed, read: { _ = feed.rows }) { feed.rows = [] }, 0)
        XCTAssertTrue(feed.rows.isEmpty)
    }

    func testPublishedRowsEqualityIsTheRevision() {
        var a = PublishedRows<Row>()
        let b = a
        XCTAssertEqual(a, b)
        a.publish([settledRow])
        XCTAssertNotEqual(a, b)
        let before = a
        a.publish([settledRow])
        XCTAssertNotEqual(a, before, "publishing equal rows is still a publication: the caller's gate decides")
        XCTAssertEqual(before.revision + 1, a.revision)
    }

    // MARK: Recent-event text across days (review pass 1, finding 2)

    private func label(_ event: Date, _ now: Date, _ calendar: Calendar) -> String {
        RecentEventTimestampFormatter.format(event, now: now, calendar: calendar,
                                             locale: Locale(identifier: "en_GB"), yesterday: "Yesterday")
    }

    func testTheLabelChangesAtLocalMidnightTwiceAndThenNeverAgain() throws {
        let calendar = newYork()
        let event = calendar.date(from: DateComponents(year: 2026, month: 10, day: 28, hour: 23, minute: 57))!
        let midnight1 = calendar.date(from: DateComponents(year: 2026, month: 10, day: 29))!
        let midnight2 = calendar.date(from: DateComponents(year: 2026, month: 10, day: 30))!
        var now = event.addingTimeInterval(60)
        XCTAssertEqual(label(event, now, calendar), "23:57")
        // Today -> yesterday.
        let first = try XCTUnwrap(RecentEventTimestampFormatter.nextTextChange(of: event, after: now, calendar: calendar))
        XCTAssertEqual(first, midnight1)
        XCTAssertEqual(label(event, first.addingTimeInterval(-1), calendar), "23:57")
        XCTAssertEqual(label(event, first, calendar), "Yesterday 23:57")
        // Yesterday -> date.
        now = first
        let second = try XCTUnwrap(RecentEventTimestampFormatter.nextTextChange(of: event, after: now, calendar: calendar))
        XCTAssertEqual(second, midnight2)
        XCTAssertEqual(label(event, second.addingTimeInterval(-1), calendar), "Yesterday 23:57")
        XCTAssertEqual(label(event, second, calendar), "28 Oct 23:57")
        // Date: no more wakes, however long the app runs.
        XCTAssertNil(RecentEventTimestampFormatter.nextTextChange(of: event, after: second, calendar: calendar))
        XCTAssertNil(RecentEventTimestampFormatter.nextTextChange(of: event, after: second.addingTimeInterval(400 * 86_400), calendar: calendar))
        // Several labels: the soonest of them.
        let older = event.addingTimeInterval(-5 * 86_400)
        XCTAssertEqual(RecentEventTimestampFormatter.nextTextChange(of: [older, event], after: event.addingTimeInterval(60), calendar: calendar), midnight1)
        XCTAssertNil(RecentEventTimestampFormatter.nextTextChange(of: [Date](), after: now, calendar: calendar))
        // An event stamped after `now` reads as a date until `now` reaches its day.
        let future = event.addingTimeInterval(2 * 86_400)
        let futureDay = calendar.startOfDay(for: future)
        XCTAssertEqual(RecentEventTimestampFormatter.nextTextChange(of: future, after: event, calendar: calendar), futureDay)
        XCTAssertNotEqual(label(future, futureDay.addingTimeInterval(-1), calendar), label(future, futureDay, calendar))
    }

    /// For many events and time zones, across both daylight-saving changes:
    /// the text never differs between a wake and the next one, and always
    /// differs at it. This is what lets a view sleep to each wake instead of
    /// polling.
    func testTextIsConstantBetweenWakesAndChangesAtEachWake() throws {
        let zones = ["America/New_York", "America/Los_Angeles", "Asia/Kolkata", "Australia/Lord_Howe", "UTC"]
        for zone in zones {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: zone)!
            for anchor in [DateComponents(year: 2026, month: 3, day: 7), DateComponents(year: 2026, month: 10, day: 31),
                           DateComponents(year: 2026, month: 4, day: 4)] {
                let base = calendar.date(from: anchor)!
                let events = stride(from: -3_600.0, through: 3 * 86_400.0, by: 5_400).map { base.addingTimeInterval($0) }
                for event in events {
                    var now = event.addingTimeInterval(-3 * 3_600)
                    let end = event.addingTimeInterval(5 * 86_400)
                    while now < end {
                        let next = RecentEventTimestampFormatter.nextTextChange(of: event, after: now, calendar: calendar)
                        let reading = label(event, now, calendar)
                        var probe = now.addingTimeInterval(3_600)
                        while probe < (next ?? end), probe < end {
                            XCTAssertEqual(label(event, probe, calendar), reading, "\(zone): constant before the wake")
                            probe = probe.addingTimeInterval(3_600)
                        }
                        guard let wake = next else { break }
                        XCTAssertNotEqual(label(event, wake, calendar), reading, "\(zone): the wake changes the text")
                        XCTAssertEqual(label(event, wake.addingTimeInterval(-1), calendar), reading, "\(zone): a second before it has not")
                        now = wake
                    }
                }
            }
        }
    }

    /// A time-zone or calendar change moves the wake; the wake is always
    /// computed with the calendar asked, so asking again is enough.
    func testTimeZoneAndCalendarChangesMoveTheWake() throws {
        let newYorkCalendar = newYork()
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let event = newYorkCalendar.date(from: DateComponents(year: 2026, month: 10, day: 28, hour: 23, minute: 57))!
        let now = event.addingTimeInterval(60)
        let inNewYork = try XCTUnwrap(RecentEventTimestampFormatter.nextTextChange(of: event, after: now, calendar: newYorkCalendar))
        let inTokyo = try XCTUnwrap(RecentEventTimestampFormatter.nextTextChange(of: event, after: now, calendar: tokyo))
        XCTAssertNotEqual(inNewYork, inTokyo)
        XCTAssertEqual(label(event, inTokyo, tokyo) == label(event, inTokyo.addingTimeInterval(-1), tokyo), false)
        XCTAssertEqual(label(event, inNewYork, newYorkCalendar) == label(event, inNewYork.addingTimeInterval(-1), newYorkCalendar), false)
        // 23:57 in New York is 12:57 the next day in Tokyo: its own day, its
        // own midnight.
        XCTAssertEqual(label(event, now, tokyo), "12:57")
        XCTAssertEqual(inNewYork, newYorkCalendar.date(from: DateComponents(year: 2026, month: 10, day: 29)))
        XCTAssertEqual(inTokyo, tokyo.date(from: DateComponents(year: 2026, month: 10, day: 30)))
        // A Gregorian-to-Buddhist change keeps midnight boundaries (the day is
        // the same length); the wake still exists and still changes the text.
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = newYorkCalendar.timeZone
        let thai = try XCTUnwrap(RecentEventTimestampFormatter.nextTextChange(of: event, after: now, calendar: buddhist))
        XCTAssertEqual(thai, inNewYork)
    }

    // MARK: Source pins (the scanner is macOS-only)

    private func source(_ path: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// Review pass 1: the four observed row arrays are `PublishedRows`, and
    /// every recent-event text sits in a clock that wakes at local midnight.
    func testRowsAndTimestampLeavesUseTheirPublicationAndDayClock() throws {
        let scanner = try source("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
        for name in ["sessions", "codexSessions", "hermesSessions", "opencodeSessions"] {
            XCTAssertTrue(scanner.contains("private var \(name)Publication = PublishedRows<ClaudeSession>()"), name)
            XCTAssertTrue(scanner.contains("get { \(name)Publication.rows }\n        set { ObservedAssignment.publish(self, \\.\(name)Publication, newValue) }"), name)
            XCTAssertFalse(scanner.contains("var \(name): [ClaudeSession] = []"), "\(name) is no plain observed array")
        }
        for gate in ["claudeScanGate.admit(activeSessions) { sessions = activeSessions }",
                     "codexScanGate.admit(visibleSessions) { codexSessions = visibleSessions }",
                     "opencodeScanGate.admit(visibleSessions) { opencodeSessions = visibleSessions }",
                     "hermesScanGate.admit(visibleSessions) { hermesSessions = visibleSessions }"] {
            XCTAssertTrue(scanner.contains(gate), "rows are published only when the scan gate admits them")
        }
        let leaves: [(String, String)] = [
            ("DetailWindowView.swift", "SessionDisplayClock(dayLabels: [event.timestamp])"),
            ("DashboardOverviewView.swift", "SessionDisplayClock(dayLabels: [event.timestamp])"),
            ("PeerSessionsView.swift", "SessionDisplayClock(dayLabels: [time])"),
            ("CompactSessionRowView.swift", "SessionDisplayClock(dayLabels: [time])"),
            ("DetailSessionRowView.swift", "SessionDisplayClock(dayLabels: [time])"),
        ]
        for (file, clock) in leaves {
            let text = try source("visualizer/visualizer/ClaudeVisualizer/Views/\(file)")
            XCTAssertTrue(text.contains(clock), "\(file): the label is inside a day clock")
            let calls = text.components(separatedBy: "RecentEventTimestampFormatter.string(").count - 1
            let callLines = text.components(separatedBy: "\n").filter { $0.contains("RecentEventTimestampFormatter.string(") }
            XCTAssertEqual(calls, 1, "\(file): one label")
            XCTAssertTrue(callLines.allSatisfy { $0.contains(", now: now") },
                          "\(file): formatted at the clock's time, not at an unrelated Date()")
        }
        // Every consumer of the formatter is one of those five files.
        var views = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { views.deleteLastPathComponent() }
        views.appendPathComponent("visualizer/visualizer/ClaudeVisualizer")
        let enumerator = FileManager.default.enumerator(at: views, includingPropertiesForKeys: nil)
        var consumers: Set<String> = []
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            if try String(contentsOf: url, encoding: .utf8).contains("RecentEventTimestampFormatter.string(") {
                consumers.insert(url.lastPathComponent)
            }
        }
        XCTAssertEqual(consumers, Set(leaves.map(\.0)), "no other consumer of the formatter")
        let alerts = try source("visualizer/visualizer/ClaudeVisualizer/Views/DashboardAlerts.swift")
        XCTAssertTrue(alerts.contains("RecentEventTimestampFormatter.nextTextChange(of: dayLabels, after: now, calendar: calendar)"))
        XCTAssertTrue(alerts.contains("calendarEpoch: dayLabels.isEmpty ? 0 : clock.calendarEpoch"))
        for name in [".NSCalendarDayChanged", ".NSSystemTimeZoneDidChange", ".NSSystemClockDidChange", "currentLocaleDidChangeNotification"] {
            XCTAssertTrue(alerts.contains(name), "\(name) restarts a day-label sleep")
        }
    }

    func testScannerPublishesThroughTheGuardOnEveryPath() throws {
        let scanner = try source("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
        XCTAssertEqual(scanner.components(separatedBy: "assignIfChanged(\\.recentSessionEvents, recentSessionEventStore.events)").count - 1, 5,
                       "the five Recent Events publications")
        XCTAssertFalse(scanner.contains("recentSessionEvents = "), "no unguarded Recent Events write")
        XCTAssertTrue(scanner.contains("ObservedAssignment.assignIfChanged(self, keyPath, value)"))
        XCTAssertFalse(scanner.contains("lastUpdated"), "the unread 1 s clock is gone")
        for name in ["recentSessionEventStore", "fastScanTask", "claudePublicationRevision", "codexPublicationRevision",
                     "parserStates", "cacheHistory", "contextHistory", "sessionMetaCache", "previousSessions",
                     "unregisteredClaudeProcessStarts", "codexParserStates", "codexOpenSessionIds", "codexQuotaHarvestState"] {
            XCTAssertTrue(scanner.contains("@ObservationIgnored private var \(name)"), "\(name) is scan bookkeeping, never observed")
        }
        for name in ["codexAppServerRateLimits", "codexAppServerAccountFingerprint", "codexAppServerSource", "codexAppServerState",
                     "glmCapacityPublishedObservation", "kimiCapacityPublishedObservation", "quotaHistoryWriteFailed",
                     "ledgerWeeklyTotals", "weeklyLedgerFailure"] {
            let writes = scanner.components(separatedBy: "\n").filter { $0.contains("\(name) = ") && !$0.contains("var \(name)") }
            XCTAssertEqual(writes, [], "\(name) is written only through assignIfChanged")
        }
        let pricing = try source("visualizer/visualizer/ClaudeVisualizer/Services/PricingHealthMonitor.swift")
        XCTAssertTrue(pricing.contains("ObservedAssignment.assignIfChanged(self, \\.lastModels, models)"))
    }
}
