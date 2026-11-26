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
        let fm = FileManager.default
        clock.retain(paths: Set(files.keys))

        let now = Date()
        var result: RateLimits?
        for (path, modificationDate) in files.sorted(by: { $0.key < $1.key }) {
            guard let data = fm.contents(atPath: path),
                  let reading = ClaudeStatuslineRateLimits.reading(
                      data: data,
                      path: path,
                      modificationDate: modificationDate,
                      clock: &clock
                  ) else {
                continue
            }
            result = RateLimits.merged(result, reading.observed(since: readingsCountFrom), now: now)
        }

        guard result?.fiveHour != nil || result?.sevenDay != nil else { return nil }
        return result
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
