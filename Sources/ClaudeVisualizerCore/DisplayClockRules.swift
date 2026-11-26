import Foundation

// Issue #127 — what a dashboard clock must wake for, and nothing more.
//
// The app's view clocks (`SessionDisplayClock`) wake either on a fixed
// interval (a displayed running timer) or at deadlines (a hook block's
// "recent" window ending). These rules decide which: a surface whose output
// cannot change until its inputs change gets no schedule at all, and a surface
// whose output changes at known instants gets exactly those instants.

/// The compact dashboard roster's order: risk first, then working, delegating,
/// available and ended rows; ties by context, active agents, elapsed time and
/// name. Hook recency (a risk) and elapsed time depend on the clock, so the
/// order is a function of `now` — and `deadlines` lists every instant at which
/// it can change while the rows themselves stay the same.
public enum CompactRosterOrder {
    public struct Entry: Equatable, Sendable {
        public var isAlive: Bool
        /// The row's health phase is `.critical`.
        public var isCritical: Bool
        /// `usage.usageFraction`, 0 when there is no usage.
        public var contextFraction: Double
        public var cacheVelocity: Double
        /// The newest hook block's timestamp, nil without hook blocks.
        public var latestHookAt: Date?
        public var currentTaskIsActive: Bool
        public var activeAgentCount: Int
        public var runTimerStart: Date?
        public var startedAt: Date
        public var endedAt: Date?
        public var displayName: String

        public init(isAlive: Bool, isCritical: Bool, contextFraction: Double, cacheVelocity: Double,
                    latestHookAt: Date?, currentTaskIsActive: Bool, activeAgentCount: Int,
                    runTimerStart: Date?, startedAt: Date, endedAt: Date?, displayName: String) {
            self.isAlive = isAlive
            self.isCritical = isCritical
            self.contextFraction = contextFraction
            self.cacheVelocity = cacheVelocity
            self.latestHookAt = latestHookAt
            self.currentTaskIsActive = currentTaskIsActive
            self.activeAgentCount = activeAgentCount
            self.runTimerStart = runTimerStart
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.displayName = displayName
        }

        /// When the newest hook block stops counting as recent.
        public var hookExpiry: Date? {
            latestHookAt?.addingTimeInterval(HookBlockEntry.recentThreshold)
        }
    }

    /// A deadline for an elapsed-time crossover sits just after the instant
    /// the two durations are equal, so the clock wakes into the new order and
    /// never into the momentary tie.
    static let crossoverMargin: TimeInterval = 0.001

    /// A risk row: near-full context, fast cache use or a recent hook block.
    public static func isRisk(_ entry: Entry, at now: Date) -> Bool {
        guard entry.isAlive else { return false }
        return riskWithoutHook(entry) || entry.hookExpiry.map { now < $0 } ?? false
    }

    public static func rank(_ entry: Entry, at now: Date) -> Int {
        isRisk(entry, at: now) ? 0 : baseRank(entry)
    }

    /// The running task's elapsed time, else the session's wall-clock age.
    public static func activity(_ entry: Entry, at now: Date) -> TimeInterval {
        switch activityClock(entry) {
        case .running(let since): return now.timeIntervalSince(since)
        case .fixed(let value): return value
        }
    }

    /// Indices of `entries` in display order at `now`.
    public static func order(_ entries: [Entry], at now: Date) -> [Int] {
        entries.indices.sorted { lhs, rhs in
            let left = entries[lhs], right = entries[rhs]
            let leftRank = rank(left, at: now), rightRank = rank(right, at: now)
            if leftRank != rightRank { return leftRank < rightRank }
            if left.contextFraction != right.contextFraction { return left.contextFraction > right.contextFraction }
            if left.activeAgentCount != right.activeAgentCount { return left.activeAgentCount > right.activeAgentCount }
            let leftActivity = activity(left, at: now), rightActivity = activity(right, at: now)
            if leftActivity != rightActivity { return leftActivity > rightActivity }
            return left.displayName.localizedCaseInsensitiveCompare(right.displayName) == .orderedAscending
        }
    }

    /// Every instant at which `order` can change while the entries stay the
    /// same, ascending and without repeats: a live row's hook expiry, and the
    /// moment a running duration overtakes a fixed one it is compared with.
    /// Between two deadlines the order is constant, so a clock that wakes
    /// only at these instants always shows the current order. Past instants
    /// are kept; the clock skips them.
    public static func deadlines(_ entries: [Entry]) -> [Date] {
        var dates = Set<Date>()
        for entry in entries where entry.isAlive {
            if let expiry = entry.hookExpiry { dates.insert(expiry) }
        }
        // Two running durations, or two fixed ones, never change places. A
        // running one passes a fixed one once, which matters only when both
        // can share a rank and tie on context and agents.
        for running in entries {
            guard case .running(let since) = activityClock(running) else { continue }
            for fixed in entries {
                guard case .fixed(let value) = activityClock(fixed),
                      running.contextFraction == fixed.contextFraction,
                      running.activeAgentCount == fixed.activeAgentCount,
                      !possibleRanks(running).isDisjoint(with: possibleRanks(fixed)) else { continue }
                dates.insert(since.addingTimeInterval(value + crossoverMargin))
            }
        }
        return dates.sorted()
    }

    private enum ActivityClock { case running(since: Date), fixed(TimeInterval) }

    private static func activityClock(_ entry: Entry) -> ActivityClock {
        if let start = entry.runTimerStart { return .running(since: start) }
        if let end = entry.endedAt { return .fixed(end.timeIntervalSince(entry.startedAt)) }
        return .running(since: entry.startedAt)
    }

    private static func riskWithoutHook(_ entry: Entry) -> Bool {
        entry.isCritical || entry.contextFraction >= 0.9 || entry.cacheVelocity > 200_000
    }

    private static func baseRank(_ entry: Entry) -> Int {
        if entry.isAlive && riskWithoutHook(entry) { return 0 }
        if entry.currentTaskIsActive { return 1 }
        if entry.activeAgentCount > 0 { return 2 }
        if entry.isAlive { return 3 }
        return 4
    }

    private static func possibleRanks(_ entry: Entry) -> Set<Int> {
        var ranks: Set<Int> = [baseRank(entry)]
        if entry.isAlive && entry.hookExpiry != nil { ranks.insert(0) }
        return ranks
    }
}

/// A clock task starts (or restarts for a new plan) after the leaf it serves
/// evaluated. A deadline that passed in that gap was neither displayed by the
/// leaf nor ahead of the task's schedule, so without this rule it would be
/// lost and the leaf could stay stale indefinitely. Deadlines at or before
/// the evaluation were already shown as expired and need nothing; deadlines
/// after `now` are the task's normal wakes.
public enum DisplayClockCatchUp {
    public static func crossedDeadline(_ deadlines: [Date], evaluatedAt: Date, now: Date) -> Bool {
        deadlines.contains { $0 > evaluatedAt && $0 <= now }
    }
}

/// Which peer rows display time that changes on its own. Only those get a
/// periodic clock; every other peer row (Available, Ended, Status unknown, a
/// collapsed profile showing its fixed last-active time) is redrawn only when
/// its session changes.
public enum PeerRowClockRules {
    /// The peer rows' elapsed labels show seconds.
    public static let elapsedTickInterval: TimeInterval = 1

    public static func tickInterval(showsElapsedTime: Bool) -> TimeInterval? {
        showsElapsedTime ? elapsedTickInterval : nil
    }

    /// `CompactPeerSessionRowView`: its activity column is a run timer only
    /// for a working row; a collapsed profile shows its last-active time.
    public static func compactRowShowsElapsedTime(_ session: PeerSession, profileExpanded: Bool?) -> Bool {
        if profileExpanded != nil, session.timestamps?.lastActiveAt != nil { return false }
        return session.runTimerStart != nil
    }

    /// `PeerSessionRowView`: the status line's run timer, or the header's
    /// wall-clock age since the session started (unless a profile header
    /// shows its last-active time in that place).
    public static func detailedRowShowsElapsedTime(_ session: PeerSession, profileExpanded: Bool?) -> Bool {
        if session.runTimerStart != nil { return true }
        if profileExpanded != nil, session.timestamps?.lastActiveAt != nil { return false }
        return session.timestamps?.startedAt != nil
    }
}
