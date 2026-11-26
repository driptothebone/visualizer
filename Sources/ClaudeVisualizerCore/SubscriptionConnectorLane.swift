import Foundation

/// The ONE bookkeeping implementation every subscription-capacity lane uses.
///
/// Both lanes — the Plan 5 Codex app-server lane and the Plan 6 experimental
/// GLM probe — drive exactly one of these values, so the attempt floor, the
/// failure ladder and the "never commit a partial observation" rule are stated
/// once instead of once per lane. The lanes differ only in their connector and
/// their `SubscriptionRefreshPolicy`; the accounting below is shared verbatim.
///
/// It deliberately owns no timer and no task, and it is a `Sendable` value
/// type: scheduling belongs to the lane that runs the async cycle, and the
/// accounting itself stays a pure, directly testable transition. `RegressionTests`
/// exercises it without a clock, a child process or a provider.
public struct SubscriptionLaneBookkeeping: Sendable, Equatable {
    /// The last committed observation, if any. `nil` means this lane has never
    /// committed one (or was never allowed to run).
    public private(set) var observation: SubscriptionCapacityObservation?
    /// The redacted receipt that belongs to `observation`.
    public private(set) var receipt: SubscriptionConnectorReceipt?
    /// When the last attempt STARTED — the instant the attempt floor measures
    /// from, whether or not that attempt produced anything.
    public private(set) var lastAttemptAt: Date?
    /// When the last failure was RECORDED, if the lane is inside a backoff.
    public private(set) var lastFailureAt: Date?
    /// How many failures happened in a row. The lane owns the real count, so
    /// the backoff ladder escalates 15 → 30 → 60 instead of guessing the rung
    /// from two timestamps.
    public private(set) var consecutiveFailures = 0
    /// Whether a cycle is running right now.
    public private(set) var isInFlight = false

    public init() {}

    /// The observation a display layer should render, with freshness resolved
    /// against the caller's clock.
    public func displayObservation(now: Date) -> SubscriptionCapacityObservation? {
        guard let observation else { return nil }
        return observation.withState(observation.refreshedState(now: now))
    }

    /// Records the start of one attempt, before the child is started.
    public mutating func beginAttempt(now: Date) {
        lastAttemptAt = now
        isInFlight = true
    }

    /// Commits the outcome of one finished cycle.
    ///
    /// A cycle that may not publish passes `observation: nil` (a cancelled
    /// cycle), and then NOTHING changes: the previous observation, the previous
    /// receipt and the failure count all stand, so a cancel can never leave a
    /// partial read behind. Only `fresh`/`partial`/`stale` clear the failure
    /// ladder; `unsupported`, `authenticationRequired`, `unavailable` and
    /// `failed` escalate it; `disabled`/`starting` are neutral. (`partial` is an
    /// observed outcome, not a failure, so a lane that keeps seeing a harmless
    /// extra entry does not back off into hiding its real windows.)
    public mutating func commit(
        state: SubscriptionConnectorState,
        observation newObservation: SubscriptionCapacityObservation?,
        receipt newReceipt: SubscriptionConnectorReceipt?,
        now: Date
    ) {
        isInFlight = false
        if let newObservation {
            observation = newObservation
            receipt = newReceipt
        }
        switch state {
        case .fresh, .partial, .stale:
            consecutiveFailures = 0
            lastFailureAt = nil
        case .disabled, .starting:
            break
        case .unsupported, .authenticationRequired, .unavailable, .failed:
            consecutiveFailures += 1
            lastFailureAt = now
        }
    }

    /// Marks the lane idle again without touching anything that was retained.
    /// The scheduler calls this when it tears down an in-flight cycle whose
    /// result may not be committed.
    public mutating func endInFlight() {
        isInFlight = false
    }
}
