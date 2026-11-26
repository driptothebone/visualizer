import Foundation

/// Scheduling for visible quota labels, separate from scanner verdict edges.
/// Countdown text floors minutes below 24h; above that it shows a fixed weekday.
/// Relative ages are refreshed at minute cadence only while they are displayed.
public struct QuotaLabelClockPlan: Equatable {
    public var resets: [Date]
    public var relativeAgeStarts: [Date]
    public var calendarResets: [Date]

    public init(resets: [Date] = [], relativeAgeStarts: [Date] = [], calendarResets: [Date] = []) {
        self.resets = resets
        self.relativeAgeStarts = relativeAgeStarts
        self.calendarResets = calendarResets
    }

    public func nextWake(after now: Date) -> Date? {
        let countdown = resets.compactMap { Self.nextResetLabelBoundary(reset: $0, after: now) }.min()
        let age = relativeAgeStarts.map { $0 > now ? $0 : now.addingTimeInterval(60) }.min()
        let day = calendarResets.compactMap { Self.nextCalendarLabelBoundary(reset: $0, after: now) }.min()
        return [countdown, age, day].compactMap { $0 }.min()
    }

    /// "tomorrow" / "today" in expanded reset labels change at local midnight.
    public static func nextCalendarLabelBoundary(reset: Date, after now: Date,
                                                 calendar: Calendar = .current) -> Date? {
        let resetDay = calendar.startOfDay(for: reset)
        guard let tomorrowFrom = calendar.date(byAdding: .day, value: -1, to: resetDay),
              let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)),
              let fixedFrom = calendar.date(byAdding: .day, value: 1, to: resetDay) else { return nil }
        if now < tomorrowFrom { return tomorrowFrom }
        return midnight <= fixedFrom ? midnight : nil
    }

    public static func nextResetLabelBoundary(reset: Date, after now: Date) -> Date? {
        let remaining = reset.timeIntervalSince(now)
        guard remaining > 0 else { return nil }
        // The label changes just AFTER an exact minute / 24-hour boundary,
        // because it floors the remaining minutes and uses a strict < 24h.
        let settle = QuotaDisplayDeadlines.settle
        if remaining >= 86_400 { return reset.addingTimeInterval(-86_400 + settle) }
        return min(reset, reset.addingTimeInterval(-floor(remaining / 60) * 60 + settle))
    }
}
