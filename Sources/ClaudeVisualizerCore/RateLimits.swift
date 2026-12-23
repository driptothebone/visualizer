import Foundation

/// Account-level rate limits from provider API snapshots.
public struct RateLimits: Sendable, Equatable {
    public enum WindowWinner: Equatable, Sendable {
        case none
        case first
        case second
    }

    public struct PreferredWindow: Sendable {
        public let window: RateWindow?
        public let winner: WindowWinner
    }

    public var fiveHour: RateWindow?
    public var sevenDay: RateWindow?
    /// Claude's model-scoped weekly allowance for Fable · weekly. This is independent
    /// from the account-wide seven-day window and must never borrow its value.
    public var fableWeekly: RateWindow?

    public init(
        fiveHour: RateWindow? = nil,
        sevenDay: RateWindow? = nil,
        fableWeekly: RateWindow? = nil
    ) {
        self.fiveHour = fiveHour
        self.sevenDay = sevenDay
        self.fableWeekly = fableWeekly
    }

    public struct RateWindow: Sendable, Equatable {
        public let usedPercentage: Int
        public let resetsAt: Date
        public let windowType: WindowType
        /// Whether a nonzero percentage with an almost-full remaining window
        /// should be treated as stale carryover from before a reset.
        ///
        /// Claude's persisted local rate-limit files can briefly retain old
        /// percentages after a reset. Codex `token_count` snapshots are live
        /// provider data and should keep their reported percentage.
        public let canBeStaleImmediatelyAfterReset: Bool
        /// When this snapshot was observed (file mod date for Claude file
        /// loads; event/scan time for Codex). Used as the freshness signal
        /// when multiple snapshots share the same `resetsAt`. `nil` falls
        /// back to legacy "highest percentage wins" tie-break.
        public let observedAt: Date?
        /// Optional maximum age for sources whose reset timestamp alone is not
        /// sufficient proof of freshness (for example, the polled Claude usage API).
        public let maximumObservationAge: TimeInterval?

        /// Creates a rate-limit window snapshot.
        public init(
            usedPercentage: Int,
            resetsAt: Date,
            windowType: WindowType,
            canBeStaleImmediatelyAfterReset: Bool = true,
            observedAt: Date? = nil,
            maximumObservationAge: TimeInterval? = nil
        ) {
            self.usedPercentage = usedPercentage
            self.resetsAt = resetsAt
            self.windowType = windowType
            // Weekly quota is the last successful account reading until reset, never age-based.
            self.canBeStaleImmediatelyAfterReset = windowType == .sevenDay ? false : canBeStaleImmediatelyAfterReset
            self.observedAt = observedAt
            self.maximumObservationAge = windowType == .sevenDay ? nil : maximumObservationAge
        }

        public enum WindowType: Sendable {
            case fiveHour
            case sevenDay

            /// If remaining time exceeds this, percentage is likely stale
            /// from before the window reset.
            public var stalenessThreshold: TimeInterval {
                switch self {
                case .fiveHour: return DomainTiming.RateWindow.fiveHourStalenessThreshold
                case .sevenDay: return DomainTiming.RateWindow.sevenDayStalenessThreshold
                }
            }
        }

        /// Returns 0 when the data is stale — either the window has
        /// rolled over, or it just reset and the percentage has not
        /// been updated by a new API response yet.
        public var effectivePercentage: Int {
            effectivePercentage(now: Date())
        }

        public func effectivePercentage(now: Date) -> Int {
            if now >= resetsAt || isStale(now: now) { return 0 }
            return usedPercentage
        }

        /// Short windows can become unavailable. Weekly retains the last success;
        /// its effective percentage becomes zero at reset.
        public var isStale: Bool {
            isStale(now: Date())
        }

        public func isStale(now: Date) -> Bool {
            if windowType == .sevenDay { return observedAt.map { $0 > now } ?? false }
            if now >= resetsAt { return true }
            if let maximumObservationAge {
                guard let observedAt else { return true }
                let age = now.timeIntervalSince(observedAt)
                if age < 0 || age > maximumObservationAge { return true }
            }
            return isSuspectedCarryover(now: now)
        }

        /// Hidden only because it might be the previous window's number carried
        /// past a reset: nonzero, from a source that can carry over, and the
        /// window has barely started.
        public func isSuspectedCarryover(now: Date) -> Bool {
            let remaining = resetsAt.timeIntervalSince(now)
            return windowType != .sevenDay && canBeStaleImmediatelyAfterReset
                && usedPercentage > 0
                && remaining > windowType.stalenessThreshold
        }
    }

    /// Preserve identity evidence and original timestamps after a failed current
    /// read, but withhold short-window percentages from current display/export.
    /// Weekly constructors deliberately ignore the age override. Retaining the
    /// object also prevents a failure from enabling anonymous peer adoption.
    public func withholdingCurrentRead() -> RateLimits {
        func withheld(_ window: RateWindow?) -> RateWindow? {
            guard let window else { return nil }
            return RateWindow(usedPercentage: window.usedPercentage, resetsAt: window.resetsAt,
                windowType: window.windowType, canBeStaleImmediatelyAfterReset: window.canBeStaleImmediatelyAfterReset,
                observedAt: window.observedAt, maximumObservationAge: 0)
        }
        return RateLimits(fiveHour: withheld(fiveHour), sevenDay: withheld(sevenDay), fableWeekly: withheld(fableWeekly))
    }

    /// Merge two RateLimits values, picking the freshest window per type.
    /// Latest resets_at wins; on tie, newer `observedAt` wins so an
    /// Anthropic mid-window reset (same resetsAt, lower percentage in a
    /// freshly written file) overrides a stale higher percentage from
    /// before the reset. Falls back to highest percentage when freshness
    /// can't distinguish (legacy behavior).
    ///
    /// With `now`, a same-window reading hidden as suspected carryover never
    /// beats one that is live, however much newer it is (F-120): right after a
    /// reset the newest statusline reading would otherwise blank the bar while
    /// the account API holds a good value for the same window.
    public static func merged(_ a: RateLimits?, _ b: RateLimits?, now: Date? = nil) -> RateLimits? {
        guard let a else { return b }
        guard let b else { return a }
        return RateLimits(
            fiveHour: preferredWindow(a.fiveHour, b.fiveHour, now: now).window,
            sevenDay: preferredWindow(a.sevenDay, b.sevenDay, now: now).window,
            fableWeekly: preferredWindow(a.fableWeekly, b.fableWeekly, now: now).window
        )
    }

    /// Selects the same winner used by `merged` while retaining which input
    /// supplied it, so provenance can move atomically with the chosen window.
    public static func preferredWindow(
        _ a: RateWindow?,
        _ b: RateWindow?,
        now: Date? = nil
    ) -> PreferredWindow {
        guard let a else {
            return PreferredWindow(window: b, winner: b == nil ? .none : .second)
        }
        guard let b else { return PreferredWindow(window: a, winner: .first) }
        // Two snapshots of the SAME logical window can disagree on `resetsAt` by a
        // second or two, because Codex re-anchors `resets_at` per request rather
        // than pinning it to the window. Comparing strictly then latches the larger
        // stamp permanently and discards every later, fresher snapshot carrying the
        // smaller one: the merged percentage stops advancing and a genuine
        // high-usage crossing is never reported. Observed in the local Codex
        // history — a weekly window frozen at 89% @ …354 while the real reading
        // climbed to 96% @ …353. Within the tolerance, fall through to the
        // `observedAt` freshness tie-break; a real rollover is a whole 5h/7d period
        // away and still wins on `resetsAt` (F-076).
        if abs(a.resetsAt.timeIntervalSince(b.resetsAt))
            > DomainTiming.RateWindow.sameWindowResetTolerance {
            return b.resetsAt > a.resetsAt
                ? PreferredWindow(window: b, winner: .second)
                : PreferredWindow(window: a, winner: .first)
        }
        if let now {
            let aHidden = a.isStale(now: now)
            let bHidden = b.isStale(now: now)
            if aHidden, !bHidden, !b.isStale(now: now) {
                return PreferredWindow(window: b, winner: .second)
            }
            if bHidden, !aHidden, !a.isStale(now: now) {
                return PreferredWindow(window: a, winner: .first)
            }
        }
        if let ao = a.observedAt, let bo = b.observedAt, ao != bo {
            return bo > ao
                ? PreferredWindow(window: b, winner: .second)
                : PreferredWindow(window: a, winner: .first)
        }
        if a.observedAt == nil, b.observedAt != nil {
            return PreferredWindow(window: b, winner: .second)
        }
        if b.observedAt == nil, a.observedAt != nil {
            return PreferredWindow(window: a, winner: .first)
        }
        return b.usedPercentage > a.usedPercentage
            ? PreferredWindow(window: b, winner: .second)
            : PreferredWindow(window: a, winner: .first)
    }
}

/// Pure display state for one provider rate-limit window.
///
/// Keeping `unavailable` distinct from a real zero prevents a provider that
/// reports only one window from looking as though it explicitly reported 0%
/// for the missing window.
public struct RateLimitDisplayValue: Equatable, Sendable {
    public let percentage: Int?
    public let resetsAt: Date?
    public let isStale: Bool

    public init(window: RateLimits.RateWindow?, now: Date = Date()) {
        guard let window else {
            percentage = nil
            resetsAt = nil
            isStale = false
            return
        }
        let stale = window.isStale(now: now)
        percentage = stale ? nil : window.effectivePercentage(now: now)
        resetsAt = window.resetsAt > now ? window.resetsAt : nil
        isStale = stale
    }
}

extension RateLimits {
    /// Plan 5 compatibility adapter entry point: the legacy positional view of a
    /// connector observation.
    ///
    /// The connector's windows are keyed by provider limit id and duration, so
    /// the mapping into the legacy five-hour/weekly slots lives in one place
    /// (`SubscriptionCapacityRules.compatibilityRateLimits`) and both compatibility
    /// layers delegate to it rather than re-deriving it.
    public static func compatible(
        _ observation: SubscriptionCapacityObservation,
        now: Date
    ) -> RateLimits? {
        SubscriptionCapacityRules.compatibilityRateLimits(observation, now: now)
    }
}
