import Foundation

// #134 — the instants at which a retained quota reading changes what it shows
// without any new provider reading.
//
// A scan that publishes the same limits no longer notifies (an unchanged
// `RateLimits` assignment is skipped, and `RateLimits` is `Equatable`, so
// Observation skips it too). The views still compute "now" themselves
// (`effectivePercentage(now:)`, `isStale(now:)`, `RateLimitDisplayValue`): a
// 90% reading must read 0% once its window resets, and a short-window reading
// must stop showing once it is too old, with no scan and no session to cause a
// redraw. These rules list exactly those instants, so a clock sleeps to each
// one once and never repeats on its own.

public enum QuotaDisplayDeadlines {
    /// A strict `age > maximum` comparison only flips just after the bound; a
    /// wake at the bound itself would still see the old verdict.
    public static let settle: TimeInterval = 0.000_001

    /// Every instant at which this window's displayed verdict can change:
    ///
    /// - `resetsAt`: the percentage reads 0, the reset label goes, and a short
    ///   window is stale.
    /// - A reading dated in the future (clock skew) is stale until its own
    ///   `observedAt`.
    /// - A window with a maximum observation age is stale just after
    ///   `observedAt + maximumObservationAge` (the freshness edge).
    /// - A short window that can carry over a pre-reset percentage is hidden
    ///   while more than the staleness threshold remains, and shows once the
    ///   remaining time falls to the threshold (the carryover edge).
    ///
    /// Not filtered by the current time, so the list is stable between
    /// evaluations (a view clock keeps its task); a past instant is never
    /// waited for.
    public static func edges(of window: RateLimits.RateWindow?) -> [Date] {
        guard let window else { return [] }
        var edges = [window.resetsAt]
        if let observedAt = window.observedAt {
            if window.windowType == .sevenDay {
                edges.append(observedAt)
            } else if let maximumAge = window.maximumObservationAge {
                edges.append(observedAt)
                edges.append(observedAt.addingTimeInterval(maximumAge + settle))
            }
        }
        if window.windowType != .sevenDay, window.canBeStaleImmediatelyAfterReset, window.usedPercentage > 0 {
            edges.append(window.resetsAt.addingTimeInterval(-window.windowType.stalenessThreshold))
        }
        return edges
    }

    public static func edges(of limits: RateLimits?) -> [Date] {
        guard let limits else { return [] }
        return edges(of: limits.fiveHour) + edges(of: limits.sevenDay) + edges(of: limits.fableWeekly)
    }

    /// An account/window row: reset, the end of its validity, and a reading
    /// dated in the future.
    public static func edges(of value: QuotaAccountProjection.Value) -> [Date] {
        [value.resetsAt, value.validUntil, value.observedAt]
    }

    /// A retained (last-known) row: a weekly reading reads 0% from its reset
    /// (`weeklyPercentage(now:)`), the header says "reset passed" from then,
    /// and a row dated in the future is hidden until its observation time.
    public static func edges(of row: QuotaHistoryPresentation) -> [Date] {
        [row.observedAt] + (row.resetsAt.map { [$0] } ?? [])
    }

    /// The first instant strictly after `now` at which any of these changes;
    /// nil when nothing is pending (no wake is armed then).
    public static func next(limits: [RateLimits?], accounts: [QuotaAccountProjection.Value] = [],
                            after now: Date) -> Date? {
        let all = limits.flatMap { edges(of: $0) } + accounts.flatMap { edges(of: $0) }
        return all.filter { $0 > now }.min()
    }
}
