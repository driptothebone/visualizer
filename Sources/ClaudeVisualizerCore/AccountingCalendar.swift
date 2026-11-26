import Foundation

/// The ledger's accounting calendar.
///
/// All persisted period keys use the zone pinned by the local ledger. A new
/// ledger records the machine's zone; reopening it must not move any history.
///
/// Grains:
///   - `day`:  `YYYY-MM-DD` local calendar day
///   - `week`: `YYYY-Www` ISO-8601 Monday week, numbered by the week-numbering
///             year (a December 31st can belong to the next year's W01)
///   - `month`: `YYYY-MM` calendar month (derived, never persisted directly)
public enum AccountingCalendar {
    // The app, CLI and collector each own one local ledger. Configure this
    // once from the verified database, including for read-only commands.
    // Until then, non-ledger UI can use the machine's zone.
    final class Configuration: @unchecked Sendable {
        private let fixtureZone: TimeZone?
        var machineZone: TimeZone { fixtureZone ?? .current }
        private let lock = NSLock()
        private var recorded: (id: String, zone: TimeZone)?

        init(machineZone: TimeZone? = nil) { fixtureZone = machineZone }

        var zone: (id: String, zone: TimeZone) {
            lock.lock(); defer { lock.unlock() }
            return recorded ?? (machineZone.identifier, machineZone)
        }

        static let missingOrInvalidZone = "missing or invalid ledger accounting zone"

        func pin(_ identifier: String?) throws {
            guard let identifier, let zone = TimeZone(identifier: identifier) else {
                throw UsageLedgerError.invalidArgument(Self.missingOrInvalidZone)
            }
            lock.lock(); defer { lock.unlock() }
            if let recorded {
                guard recorded.zone == zone else {
                    throw UsageLedgerError.invalidArgument("ledger accounting zone differs from the open process ledger")
                }
            } else {
                recorded = (identifier, zone)
            }
        }
    }

    private static let process = Configuration()
    // A temporary source ledger (or a test) must not reconfigure the local
    // process calendar. Scope every use of that store to its own calendar.
    @TaskLocal static var isolatedConfiguration: Configuration?
    static var configuration: Configuration { isolatedConfiguration ?? process }

    /// Whether `identifier` names a time zone this build can compute keys in.
    static func isKnownZone(_ identifier: String) -> Bool { TimeZone(identifier: identifier) != nil }

    /// Runs `body` with period keys computed in another ledger's recorded
    /// zone (an imported machine's facts keep their own labels). The process
    /// calendar is never re-pinned; nil runs `body` in the current calendar
    /// (a source that recorded no zone, as builds before 1.5.38 sent).
    /// Synchronous only: detached tasks and GCD hops do not inherit it.
    static func withRecordedZone<T>(_ identifier: String?, _ body: () throws -> T) throws -> T {
        guard let identifier else { return try body() }
        let source = Configuration()
        try source.pin(identifier)
        return try $isolatedConfiguration.withValue(source, operation: body)
    }

    public static var identifier: String { configuration.zone.id }
    public static var timeZone: TimeZone { configuration.zone.zone }

    /// Bounds on accepted period keys: far outside any real accounting window,
    /// but wide enough to keep a corrupt source from minting absurd keys.
    public static let minimumYear = 1970
    public static let maximumYear = 2100

    private static let gregorianBase = Calendar(identifier: .gregorian)
    static var gregorian: Calendar {
        var calendar = gregorianBase
        calendar.timeZone = timeZone
        return calendar
    }

    private static var iso: Calendar {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timeZone
        return calendar
    }

    // MARK: - Derivation

    public static func dayKey(for date: Date) -> String {
        let components = gregorian.dateComponents([.year, .month, .day], from: date)
        guard let year = components.year,
              let month = components.month,
              let day = components.day else { return "" }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    public static func weekKey(for date: Date) -> String {
        let calendar = iso
        let year = calendar.component(.yearForWeekOfYear, from: date)
        let week = calendar.component(.weekOfYear, from: date)
        return String(format: "%04d-W%02d", year, week)
    }

    public static func monthKey(for date: Date) -> String {
        let components = gregorian.dateComponents([.year, .month], from: date)
        guard let year = components.year, let month = components.month else { return "" }
        return String(format: "%04d-%02d", year, month)
    }

    public static func dayKey(forMs milliseconds: Int64) -> String {
        dayKey(for: Date(timeIntervalSince1970: Double(milliseconds) / 1000))
    }

    public static func weekKey(forMs milliseconds: Int64) -> String {
        weekKey(for: Date(timeIntervalSince1970: Double(milliseconds) / 1000))
    }

    public static func monthKey(forMs milliseconds: Int64) -> String {
        monthKey(for: Date(timeIntervalSince1970: Double(milliseconds) / 1000))
    }

    /// Start of the accounting-zone local day containing `date`.
    public static func startOfLocalDay(for date: Date) -> Date {
        gregorian.startOfDay(for: date)
    }

    static func endOfLocalDayMs(containing milliseconds: Int64) -> Int64? {
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        return gregorian.dateInterval(of: .day, for: date).map { Int64($0.end.timeIntervalSince1970 * 1000) }
    }

    /// Start of the accounting-zone ISO Monday week containing `date`.
    public static func mondayStart(ofWeekContaining date: Date) -> Date {
        let calendar = iso
        return calendar.dateInterval(of: .weekOfYear, for: date)?.start ?? startOfLocalDay(for: date)
    }

    public static func isSameLocalDay(_ lhs: Date, _ rhs: Date) -> Bool {
        dayKey(for: lhs) == dayKey(for: rhs)
    }

    // MARK: - Validation

    /// Strict `YYYY-MM-DD`. Rejects unpadded keys, impossible dates (Feb 30),
    /// times, and years outside the accounting window.
    public static func isValidDayKey(_ value: String) -> Bool {
        guard let parts = splitFixedWidth(value, widths: [4, 2, 2], separator: "-") else { return false }
        guard let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else { return false }
        guard (minimumYear...maximumYear).contains(year) else { return false }
        var components = DateComponents()
        components.timeZone = timeZone
        components.year = year
        components.month = month
        components.day = day
        components.hour = 0
        guard let date = gregorian.date(from: components) else { return false }
        // Round-trip: a normalized Feb 30 would come back as Mar 02.
        return dayKey(for: date) == value
    }

    /// Strict `YYYY-Www`, and the week must actually exist in that ISO year
    /// (2022 has 52 ISO weeks, 2026 has 53).
    public static func isValidWeekKey(_ value: String) -> Bool {
        guard let parsed = parseWeekKey(value) else { return false }
        return (minimumYear...maximumYear).contains(parsed.year)
    }

    /// Strict `YYYY-MM`.
    public static func isValidMonthKey(_ value: String) -> Bool {
        guard let parts = splitFixedWidth(value, widths: [4, 2], separator: "-") else { return false }
        guard let year = Int(parts[0]), let month = Int(parts[1]) else { return false }
        guard (minimumYear...maximumYear).contains(year), (1...12).contains(month) else { return false }
        guard let date = date(fromDayKey: String(format: "%04d-%02d-01", year, month)) else { return false }
        return monthKey(for: date) == value
    }

    /// Monday 00:00 accounting-zone start of an ISO week key, or nil when the
    /// key is malformed or names a week that does not exist.
    public static func mondayStart(forWeekKey value: String) -> Date? {
        parseWeekKey(value)?.start
    }

    public static func date(fromDayKey value: String) -> Date? {
        guard isValidDayKey(value) else { return nil }
        let parts = value.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var components = DateComponents()
        components.timeZone = timeZone
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        components.hour = 0
        return gregorian.date(from: components)
    }

    // MARK: - Ranges

    /// Signed day distance between two valid day keys (`to - from`).
    public static func dayKeyDistance(from start: String, to end: String) -> Int? {
        guard let startDate = date(fromDayKey: start), let endDate = date(fromDayKey: end) else { return nil }
        return gregorian.dateComponents([.day], from: gregorian.startOfDay(for: startDate),
                                        to: gregorian.startOfDay(for: endDate)).day
    }

    /// Inclusive enumeration of every accounting-zone local day in the closed
    /// range. Returns nil when either key is invalid, the range runs backwards,
    /// or it exceeds `maximumDays` — callers must not silently truncate.
    public static func dayKeys(from start: String, to end: String, maximumDays: Int) -> [String]? {
        guard let distance = dayKeyDistance(from: start, to: end), distance >= 0 else { return nil }
        let count = distance + 1
        guard count <= maximumDays else { return nil }
        guard let startDate = date(fromDayKey: start) else { return nil }
        var keys: [String] = []
        keys.reserveCapacity(count)
        var cursor = startDate
        for _ in 0..<count {
            keys.append(dayKey(for: cursor))
            guard let next = gregorian.date(byAdding: .day, value: 1, to: cursor) else { return nil }
            cursor = next
        }
        return keys
    }

    // MARK: - Month ranges (Plan 8)

    /// First local day of a validated `YYYY-MM` key.
    public static func firstDayKey(ofMonthKey value: String) -> String? {
        guard isValidMonthKey(value) else { return nil }
        return "\(value)-01"
    }

    /// Every local day of a validated `YYYY-MM` key, in order. Bounded by the
    /// calendar itself (28-31), so a caller never has to guess a length.
    public static func dayKeys(ofMonthKey value: String) -> [String]? {
        guard let first = firstDayKey(ofMonthKey: value),
              let start = date(fromDayKey: first),
              let interval = gregorian.dateInterval(of: .month, for: start) else { return nil }
        let days = gregorian.dateComponents([.day], from: interval.start, to: interval.end).day ?? 0
        return dayKeys(from: first, to: dayKey(for: interval.end.addingTimeInterval(-1)), maximumDays: max(31, days))
    }

    /// Midnight at the start of a validated month key.
    public static func startOfMonth(forMonthKey value: String) -> Date? {
        guard let first = firstDayKey(ofMonthKey: value) else { return nil }
        return date(fromDayKey: first)
    }

    /// Midnight at the start of the month FOLLOWING a validated month key.
    public static func startOfNextMonth(forMonthKey value: String) -> Date? {
        guard let start = startOfMonth(forMonthKey: value),
              let next = gregorian.date(byAdding: .month, value: 1, to: start) else { return nil }
        return next
    }

    /// Shifts a validated month key by whole months, keeping the key valid.
    public static func monthKey(_ value: String, shiftedByMonths delta: Int) -> String? {
        guard let start = startOfMonth(forMonthKey: value),
              let shifted = gregorian.date(byAdding: .month, value: delta, to: start) else { return nil }
        let candidate = monthKey(for: shifted)
        return isValidMonthKey(candidate) ? candidate : nil
    }

    /// Start of the ISO Monday week following a validated week key.
    public static func startOfNextWeek(forWeekKey value: String) -> Date? {
        guard let start = mondayStart(forWeekKey: value) else { return nil }
        return iso.date(byAdding: .weekOfYear, value: 1, to: start)
    }

    /// Signed calendar-week distance, not elapsed 168-hour chunks (a week
    /// containing a clock change may be shorter or longer).
    static func weekKeyDistance(from: String, to: String) -> Int? {
        guard let start = mondayStart(forWeekKey: from), let end = mondayStart(forWeekKey: to) else { return nil }
        return iso.dateComponents([.weekOfYear], from: start, to: end).weekOfYear
    }

    /// Shifts a validated week key by whole ISO weeks.
    public static func weekKey(_ value: String, shiftedByWeeks delta: Int) -> String? {
        guard let start = mondayStart(forWeekKey: value),
              let shifted = iso.date(byAdding: .weekOfYear, value: delta, to: start) else { return nil }
        let candidate = weekKey(for: shifted)
        return isValidWeekKey(candidate) ? candidate : nil
    }

    /// Shifts a validated day key by whole local days.
    public static func dayKey(_ value: String, shiftedByDays delta: Int) -> String? {
        guard let start = date(fromDayKey: value),
              let shifted = gregorian.date(byAdding: .day, value: delta, to: start) else { return nil }
        let candidate = dayKey(for: shifted)
        return isValidDayKey(candidate) ? candidate : nil
    }

    // MARK: - Internals

    private static func splitFixedWidth(
        _ value: String,
        widths: [Int],
        separator: Character
    ) -> [Substring]? {
        let rawSeparators = widths.count - 1
        guard value.filter({ $0 == separator }).count == rawSeparators else { return nil }
        let parts = value.split(separator: separator, omittingEmptySubsequences: false)
        guard parts.count == widths.count else { return nil }
        for (part, width) in zip(parts, widths) {
            guard part.count == width, part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        }
        return parts
    }

    private static func parseWeekKey(_ value: String) -> (year: Int, week: Int, start: Date)? {
        guard value.count == 8 else { return nil }
        let yearPart = value.prefix(4)
        let separator = value[value.index(value.startIndex, offsetBy: 4)]
        let weekPart = value.suffix(3)
        guard separator == "-" else { return nil }
        guard yearPart.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        guard weekPart.first == "W" else { return nil }
        let weekDigits = weekPart.dropFirst()
        guard weekDigits.count == 2, weekDigits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        guard let year = Int(yearPart), let week = Int(weekDigits) else { return nil }
        guard (1...53).contains(week) else { return nil }
        let calendar = iso
        var components = DateComponents()
        components.timeZone = timeZone
        components.yearForWeekOfYear = year
        components.weekOfYear = week
        components.hour = 0
        guard let start = calendar.date(from: components) else { return nil }
        // Round-trip rejects weeks that do not exist in that ISO year: an
        // impossible W53 resolves to the following year's W01.
        let resolvedYear = calendar.component(.yearForWeekOfYear, from: start)
        let resolvedWeek = calendar.component(.weekOfYear, from: start)
        guard resolvedYear == year, resolvedWeek == week else { return nil }
        return (year, week, start)
    }
}
