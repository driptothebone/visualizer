import Foundation

/// Shared by compact and wide recent-event capsules.
public enum RecentEventTimestampFormatter {
    /// #177 D: the text depends only on the timestamp, the DAY `now` falls in
    /// (today, yesterday or an older date), the calendar (time zone included),
    /// the locale and the "Yesterday" word. Every body pass of a row asked for
    /// it again and built a fresh `DateFormatter`; the answer is now kept per
    /// key, so each event is formatted once per day.
    struct Key: Hashable {
        let timestamp: Date
        let day: Date
        let calendar: Calendar
        let locale: Locale
        let yesterday: String
    }

    /// A few hundred entries cover every row on screen across a day; past the
    /// bound the memo starts over (entries are recomputable).
    static let memo = BoundedMemo<Key, String>(capacity: 512)

    public static func string(_ timestamp: Date, now: Date = Date(), calendar: Calendar = .current,
                              locale: Locale = .current, yesterday: String = "Yesterday") -> String {
        let key = Key(timestamp: timestamp, day: calendar.startOfDay(for: now), calendar: calendar,
                      locale: locale, yesterday: yesterday)
        return memo.value(for: key) {
            format(timestamp, now: now, calendar: calendar, locale: locale, yesterday: yesterday)
        }
    }

    /// #177 D review pass 1 (finding 2): the next instant after `now` at which
    /// the text for `timestamp` changes with nothing else changing, or nil when
    /// it never will. The text depends on `now` only through which day it falls
    /// in relative to the event's day: the time alone while `now` is on that
    /// day, "Yesterday <time>" on the next, the date after that. A label
    /// therefore needs a wake at local midnight twice, and none after that.
    /// (An event stamped later than `now`, clock skew, reads as a date until
    /// `now` reaches its day.) Every wake is computed with the calendar given,
    /// so a time-zone or calendar change is picked up by asking again.
    public static func nextTextChange(of timestamp: Date, after now: Date,
                                      calendar: Calendar = .current) -> Date? {
        let eventDay = calendar.startOfDay(for: timestamp)
        let boundaries = [Date?.some(eventDay),
                          calendar.date(byAdding: .day, value: 1, to: eventDay),
                          calendar.date(byAdding: .day, value: 2, to: eventDay)]
        return boundaries.compactMap { $0 }.filter { $0 > now }.min()
    }

    /// The soonest change among several labels (nil when none will change).
    public static func nextTextChange(of timestamps: [Date], after now: Date,
                                      calendar: Calendar = .current) -> Date? {
        timestamps.compactMap { nextTextChange(of: $0, after: now, calendar: calendar) }.min()
    }

    static func format(_ timestamp: Date, now: Date, calendar: Calendar,
                       locale: Locale, yesterday: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "HH:mm"
        let time = formatter.string(from: timestamp)
        if calendar.isDate(timestamp, inSameDayAs: now) { return time }
        if let previous = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(timestamp, inSameDayAs: previous) { return "\(yesterday) \(time)" }
        formatter.dateFormat = "d MMM"
        return "\(formatter.string(from: timestamp)) \(time)"
    }
}
