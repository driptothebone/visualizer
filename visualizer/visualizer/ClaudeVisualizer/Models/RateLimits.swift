import Foundation
import ClaudeVisualizerCore

typealias RateLimits = ClaudeVisualizerCore.RateLimits

extension RateLimits {
    /// Load rate limits from the provider actor's bounded recent-file index,
    /// picking the most current data. Legacy single-file names remain valid.
    ///
    /// Claude CLI writes `rate-limits-{sessionId}.json` per session and never
    /// cleans them up, so the directory accumulates indefinitely (hundreds of
    /// files after a few months). Files older than `loadRecencyWindow` have
    /// both their 5h and 7d `resets_at` long past — `effectivePercentage`
    /// zeros them out — so they cannot contribute anything to the merge.
    /// Skip them up front to keep load cost bounded.
    static let loadRecencyWindow: TimeInterval = 14 * 24 * 60 * 60

    /// Each file's reading is dated by `clock` (when its content last changed),
    /// NOT by the file's modification date: Claude Code rewrites the statusline
    /// with a cached reading long after the call that produced it, and the mtime
    /// let that old reading win the same-window tie-break (s127).
    ///
    /// Readings observed before `readingsCountFrom` (this Mac's last account
    /// switch, issue #4) are dropped before they can win the merge.
    nonisolated static func load(
        files: [String: Date],
        clock: inout ClaudeStatuslineRateLimits.ObservationClock,
        readingsCountFrom: Date? = nil
    ) -> RateLimits? {
        // The loop lives in ClaudeVisualizerCore so the Linux tests cover it
        // (#194); only the files that count for the primary account reach it.
        ClaudeStatuslineRateLimits.load(files: files, clock: &clock, readingsCountFrom: readingsCountFrom)
    }
}

extension RateLimits {
    /// Plan 5: the official app-server capacity lane, expressed as the legacy
    /// positional windows the existing views, merge rules, external-state export
    /// and peer payloads already understand.
    ///
    /// This is an ADAPTER, not a second source of truth: nothing here invents a
    /// window, and an observation with no explicit-duration account window maps
    /// to `nil` rather than to a fabricated slot.
    nonisolated static func fromConnector(
        _ observation: SubscriptionCapacityObservation,
        now: Date
    ) -> RateLimits? {
        ClaudeVisualizerCore.RateLimits.compatible(observation, now: now)
    }
}
