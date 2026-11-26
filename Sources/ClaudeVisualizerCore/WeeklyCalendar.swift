import Foundation

/// ISO-week calendar helpers used by weekly accumulators and archives.
///
/// The app promises Monday-based weeks regardless of the user's locale
/// `firstWeekday`, so all week starts and identifiers are derived from an
/// ISO-8601 calendar in the requested time zone.
public enum WeeklyCalendar {
    /// Returns an ISO-8601 calendar configured for the supplied time zone.
    public static func isoCalendar(timeZone: TimeZone = .current) -> Calendar {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timeZone
        return calendar
    }

    /// Returns the local Monday start of the ISO week containing `date`.
    public static func mondayWeekStart(
        containing date: Date = Date(),
        timeZone: TimeZone = .current
    ) -> Date {
        let calendar = isoCalendar(timeZone: timeZone)
        return calendar.dateInterval(of: .weekOfYear, for: date)?.start ?? calendar.startOfDay(for: date)
    }

    /// Migrates a locale-derived current-week start to the current ISO Monday.
    ///
    /// Saved starts between the previous ISO Monday and current ISO Monday are
    /// treated as old Sunday-based current-week values and normalized forward.
    /// Older archived starts are preserved.
    public static func normalizeStoredWeekStart(
        _ storedWeekStart: Date,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> Date {
        let calendar = isoCalendar(timeZone: timeZone)
        let currentStart = mondayWeekStart(containing: now, timeZone: timeZone)
        let previousStart = calendar.date(byAdding: .day, value: -7, to: currentStart)
            ?? currentStart.addingTimeInterval(-7 * 24 * 60 * 60)

        if storedWeekStart > previousStart && storedWeekStart < currentStart {
            return currentStart
        }
        return storedWeekStart
    }

    /// Returns the ISO week-numbering year and week for `date`.
    public static func weekIdentifier(
        for date: Date,
        timeZone: TimeZone = .current
    ) -> (year: Int, week: Int) {
        let calendar = isoCalendar(timeZone: timeZone)
        return (
            calendar.component(.yearForWeekOfYear, from: date),
            calendar.component(.weekOfYear, from: date)
        )
    }

    /// Returns a stable ISO week id formatted as `YYYY-Www`.
    public static func weekId(for date: Date, timeZone: TimeZone = .current) -> String {
        let identifier = weekIdentifier(for: date, timeZone: timeZone)
        return String(format: "%04d-W%02d", identifier.year, identifier.week)
    }
}
