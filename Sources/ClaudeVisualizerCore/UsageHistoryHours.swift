import Foundation

/// Round 3 (owner, 2026-10-01): "when you select ... Yesterday or today ...
/// analytics go into another view. why can't we keep the same view and just
/// have a 24 hour action ... an hourly timeline with the usage of all the
/// providers".
///
/// What the ledger knows about the time of day, source by source:
/// - OpenCode (`opencode.message_usage.v1`) writes ONE fact per assistant
///   message, its `source_at_ms` the message's own creation time: exact hours.
/// - Claude Code, Codex CLI and Hermes write day facts (a running total per
///   session/profile, model and day). Since round 4 their live growth is ALSO
///   recorded by hour in the separate `usage_hour` table
///   (`UsageLedgerHourly`), from the moment a ledger first opened with it —
///   "only starting now": earlier usage keeps no hour.
/// - Legacy imports and another Mac's history are day or week totals.
/// Usage with no hour stays in the day's total and is named "not by the
/// hour", never drawn as an empty hour.
public enum UsageHistoryHours {
    /// The sources whose facts are one call each, stamped with that call's time.
    /// Antigravity (issue #12) writes one fact per model call, at its time.
    public static let factSources: [String] = [OpenCodeLedgerMeasurementSource.messageUsage,
                                               AntigravityRoots.t3MeasurementSource,
                                               AntigravityRoots.cliMeasurementSource]
    /// Every source that can be placed in an hour: one-call facts, plus the
    /// lanes recorded in the hourly table.
    public static let measurementSources: [String] = factSources + UsageLedgerHourly.measurementSources
    /// The tools those sources belong to (the history's `tool` dimension).
    public static let harnesses: [UsageHarness] = UsageHarness.allCases.filter { $0 != .unknown }
        .sorted { UsageHistoryLabels.tool($0.rawValue).label < UsageHistoryLabels.tool($1.rawValue).label }
    /// Hour-by-hour detail covers the accounting days the Today and Yesterday
    /// ranges show.
    public static let dayCount = 2

    /// UTC growth buckets are shown under the local hour of their start.
    /// A bucket crossing accounting midnight has no safe single day, so its
    /// usage stays in the original day totals as "not by the hour".
    public static func hourKey(utcHour: Int64) -> String? {
        guard utcHour >= 0, utcHour < Int64(Int32.max) else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(utcHour) * 3600)
        let calendar = AccountingCalendar.gregorian
        guard let day = calendar.dateInterval(of: .day, for: date),
              date.addingTimeInterval(3600) <= day.end else { return nil }
        return hourKey(at: date, calendar: calendar)
    }

    static func hourKey(at date: Date) -> String? {
        hourKey(at: date, calendar: AccountingCalendar.gregorian)
    }

    private static func hourKey(at date: Date, calendar: Calendar) -> String? {
        let parts = calendar.dateComponents([.year, .month, .day, .hour], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day, let hour = parts.hour else {
            return nil
        }
        return String(format: "%04d-%02d-%02dT%02d", year, month, day, hour)
    }

    /// The days the hourly section covers: `dayCount` accounting days ending
    /// on `now`'s, oldest first.
    public static func days(endingAt now: Date) -> [String] {
        let today = AccountingCalendar.dayKey(for: now)
        return (0..<dayCount).reversed().compactMap { AccountingCalendar.dayKey(today, shiftedByDays: -$0) }
    }
}

/// The hourly cells of the covered days, in the day cells' two shapes.
public struct UsageHistoryHourCollection: Equatable, Sendable {
    public var days: [String] = []
    /// When this ledger began recording Claude Code / Codex CLI / Hermes by
    /// hour (ms), if it has.
    public var recordedSinceMs: Int64?
    /// `[hour, harness, provider, model]` groups; `period` is an hour key.
    public var modelCells: [UsageHistoryCell] = []
    /// `[hour, harness, billing_class, machine]` groups.
    public var classCells: [UsageHistoryCell] = []
    public var truncated = false

    public init() {}
}

extension UsageHistoryCollector {
    /// Reads the hour-capable sources' facts of `days`, grouped by the UTC hour
    /// of their own instant, one installation at a time like the days. The
    /// other sources are never read here: their instant is not a call's time.
    public static func collectHours(
        store: UsageLedgerStore,
        measurementSources: [String],
        days: [String]
    ) throws -> UsageHistoryHourCollection {
        var collection = UsageHistoryHourCollection()
        collection.days = days
        collection.recordedSinceMs = (try? store.metadataValue(forKey: UsageLedgerHourly.startedAtKey))
            .flatMap { $0 }.flatMap { Int64($0) }
        try collectHourTable(store: store, measurementSources: measurementSources, days: days, into: &collection)
        let sources = measurementSources.filter(UsageHistoryHours.factSources.contains)
        guard let from = days.first, let to = days.last, !sources.isEmpty else { return collection }
        let limit = UsageLedgerQueryLimits.maximumLimit
        let all = UsageLedgerFilter(grain: .day, periodFrom: from, periodTo: to, measurementSources: sources)
        let installations = try store.query(all, grouping: [.installation], limit: limit)
        if installations.truncated { collection.truncated = true }
        let modelGrouping: [UsageLedgerGrouping] = [.hour, .harness, .provider, .model]
        let classGrouping: [UsageLedgerGrouping] = [.hour, .harness, .billingClass, .machine]
        let covered = Set(days)
        func hourly(_ cell: UsageHistoryCell) -> UsageHistoryCell? {
            let key = cell.period
            guard key.count == 13, covered.contains(String(key.prefix(10))) else { return nil }
            return UsageHistoryCell(period: key, tool: cell.tool, provider: cell.provider, model: cell.model,
                                    billing: cell.billing, machine: cell.machine, metrics: cell.metrics,
                                    callsFullyRecorded: cell.callsFullyRecorded, hasLowerBound: cell.hasLowerBound,
                                    isApproximate: cell.isApproximate)
        }
        for installation in installations.aggregates.compactMap({ $0.groupKey.first ?? nil }).sorted() {
            var filter = all
            filter.installationID = installation
            let models = try store.query(filter, grouping: modelGrouping, limit: limit)
            let classes = try store.query(filter, grouping: classGrouping, limit: limit)
            if models.truncated || classes.truncated { collection.truncated = true }
            let modelPrices = try apiPriceByGroup(store: store, grain: .day, from: from, to: to, sources: sources,
                                                  harness: nil, billing: nil, installationID: installation,
                                                  grouping: modelGrouping)
            let classPrices = try apiPriceByGroup(store: store, grain: .day, from: from, to: to, sources: sources,
                                                  harness: nil, billing: nil, installationID: installation,
                                                  grouping: classGrouping)
            let classCells = classes.aggregates.map { cell($0, shape: .classes, prices: classPrices) }
            let machine = classCells.first?.machine
            collection.modelCells += models.aggregates.compactMap {
                var projected = cell($0, shape: .model, prices: modelPrices)
                projected.machine = machine
                return hourly(projected)
            }
            collection.classCells += classCells.compactMap(hourly)
        }
        return collection
    }
}

extension UsageHistoryCollector {
    /// Round 4: the hourly table's rows of `days`, as cells. Its rows are
    /// already one (hour, key) each; a row's machine is its installation's.
    static func collectHourTable(
        store: UsageLedgerStore,
        measurementSources: [String],
        days: [String],
        into collection: inout UsageHistoryHourCollection
    ) throws {
        let sources = measurementSources.filter(UsageLedgerHourly.measurementSources.contains)
        guard !sources.isEmpty, let first = days.first, let last = days.last,
              let start = AccountingCalendar.date(fromDayKey: first),
              let after = AccountingCalendar.dayKey(last, shiftedByDays: 1).flatMap(AccountingCalendar.date(fromDayKey:))
        else { return }
        let fromHour = UsageLedgerHourly.utcHour(ms: Int64(start.timeIntervalSince1970 * 1000))
        let toHour = UsageLedgerHourly.utcHour(ms: Int64(after.timeIntervalSince1970 * 1000)) - 1
        let read = try store.hourRows(fromUtcHour: fromHour, toUtcHour: toHour, measurementSources: sources)
        // These are already merged growth rows, not immutable per-fact money
        // records. In particular zero cannot distinguish a stored zero from
        // missing money. Do not invent a tier or overwrite stored hourly money.
        // Read-time day corrections remain in the hourly view's "Not by hour"
        // remainder, including their appended estimate-provenance counter.
        if read.truncated { collection.truncated = true }
        let covered = Set(days)
        for row in read.rows {
            guard let key = UsageHistoryHours.hourKey(utcHour: row.utcHour), covered.contains(String(key.prefix(10))) else {
                continue
            }
            let f = row.figures
            var metrics = UsageHistoryMetrics()
            metrics.tokens = f.tokens
            metrics.input = f.input
            metrics.cacheRead = f.cacheRead
            metrics.cacheWrite = f.cacheWrite
            metrics.output = f.output
            metrics.calls = f.calls
            metrics.actualAPIMicros = f.actual
            metrics.estimatedAPIMicros = f.estimated
            metrics.subscriptionEquivalentMicros = f.subscription
            metrics.reportedUnknownMicros = f.reported
            metrics.apiPriceMicros = f.apiPrice
            metrics.payPerUseMicros = f.payPerUse
            metrics.payPerUseEstimatedMicros = f.payPerUseEstimated
            metrics.facts = 1
            collection.modelCells.append(UsageHistoryCell(
                period: key, tool: row.harness, provider: row.provider, model: row.model, billing: nil,
                machine: row.machineID, metrics: metrics, callsFullyRecorded: true, hasLowerBound: false))
            collection.classCells.append(UsageHistoryCell(
                period: key, tool: row.harness, provider: nil, model: nil, billing: row.billingClass,
                machine: row.machineID ?? "unknown", metrics: metrics, callsFullyRecorded: true, hasLowerBound: false))
        }
    }
}
