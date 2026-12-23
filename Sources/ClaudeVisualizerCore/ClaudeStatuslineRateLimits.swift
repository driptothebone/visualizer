import Foundation

/// Reads Claude's per-session statusline snapshots
/// (`~/Library/Application Support/visualizer/rate-limits-<session>.json`) into rate-limit windows.
///
/// **A file's modification date is not when its reading was taken (s127).**
/// Claude Code re-runs the statusline command without making an API call — when
/// the prompt cache expires (exactly one TTL after the last request), when a
/// window resets, on UI events — and each run rewrites the file with the
/// session's CACHED `rate_limits`. On the owner's disk a file was rewritten
/// 5.5 h after its session's last call, another 16 min later still holding
/// 12% while a sibling session had already read 29% in the same window.
/// `RateLimits.merged` breaks a same-window tie on `observedAt`, so stamping the
/// mtime let an idle session's old reading beat a newer one whenever its
/// statusline happened to re-render: on 2026-09-24 the Claude 5-hour bar sat at
/// 100% (limit hit, resets 18:20), flipped to an older 51% reading, then back.
///
/// `ObservationClock` therefore dates each file's reading from the write where
/// its CONTENT changed: a rewrite whose reading fingerprint is unchanged keeps
/// the earlier date. The fingerprint is the `rate_limits` block plus the
/// session's `cost.total_api_duration_ms`, which only a real API call advances,
/// so a new call at an unchanged percentage still counts as a fresh reading.
/// A genuine mid-window reset (a fresh call at a LOWER percentage) changes the
/// fingerprint and still wins, which is why the tie-break stays on
/// `observedAt` rather than becoming "highest wins".
public enum ClaudeStatuslineRateLimits {

    /// Per-file memory of when each reading was first seen. In-memory only: on
    /// the first sighting after launch the modification date is all there is.
    public struct ObservationClock: Sendable {
        private var entries: [String: (fingerprint: String, observedAt: Date)] = [:]
        private var windowHistory: [String: [RateLimits.RateWindow.WindowType: WindowMemory]] = [:]

        /// The last window this file reported for one window type.
        private struct WindowMemory: Sendable {
            var resetsAt: Date
            var percentage: Int
            /// This file was seen crossing into this window with a CHANGED
            /// percentage, so its readings here are not pre-reset carryover.
            var crossedReset: Bool
        }

        public init() {}

        /// The date to stamp on `path`'s reading.
        public mutating func observedAt(path: String, fingerprint: String?, modificationDate: Date) -> Date {
            guard let fingerprint else {
                entries.removeValue(forKey: path)
                return modificationDate
            }
            if let entry = entries[path], entry.fingerprint == fingerprint {
                let date = min(entry.observedAt, modificationDate)
                entries[path] = (fingerprint, date)
                return date
            }
            entries[path] = (fingerprint, modificationDate)
            return modificationDate
        }

        /// Whether `path`'s reading for `type` is proven to belong to its window
        /// (F-120). Right after a reset the carryover filter cannot tell a fresh
        /// "2%" from the previous window's number wearing the new `resets_at`, so
        /// it hides both for ~10 minutes. This file itself can: when it was seen
        /// holding an EARLIER window and now reports a later one at a DIFFERENT
        /// percentage, the reset really moved its counter. The same percentage
        /// across the reset, or a first sighting (nothing to compare), stays under
        /// the carryover filter.
        public mutating func provesWindow(
            path: String,
            type: RateLimits.RateWindow.WindowType,
            resetsAt: Date,
            percentage: Int
        ) -> Bool {
            let tolerance = DomainTiming.RateWindow.sameWindowResetTolerance
            var memory = WindowMemory(resetsAt: resetsAt, percentage: percentage, crossedReset: false)
            if let previous = windowHistory[path]?[type] {
                if abs(resetsAt.timeIntervalSince(previous.resetsAt)) <= tolerance {
                    memory.crossedReset = previous.crossedReset
                } else if resetsAt > previous.resetsAt {
                    memory.crossedReset = percentage != previous.percentage
                }
            }
            windowHistory[path, default: [:]][type] = memory
            return memory.crossedReset
        }

        /// Forget files that are no longer in the polled set.
        public mutating func retain(paths: Set<String>) {
            entries = entries.filter { paths.contains($0.key) }
            windowHistory = windowHistory.filter { paths.contains($0.key) }
        }

        public var trackedPathCount: Int { entries.count }
    }

    /// Identity of the reading a statusline payload carries, or nil when it
    /// carries no `rate_limits` block.
    public static func readingFingerprint(_ payload: [String: Any]) -> String? {
        guard let rateLimits = payload["rate_limits"] as? [String: Any] else { return nil }
        var identity: [String: Any] = ["rate_limits": rateLimits]
        if let cost = payload["cost"] as? [String: Any],
           let apiDuration = cost["total_api_duration_ms"] {
            identity["total_api_duration_ms"] = apiDuration
        }
        guard JSONSerialization.isValidJSONObject(identity),
              let data = try? JSONSerialization.data(withJSONObject: identity, options: [.sortedKeys]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// The five-hour and seven-day windows of one statusline payload.
    public static func windows(from payload: [String: Any], observedAt: Date?) -> RateLimits? {
        guard let json = payload["rate_limits"] as? [String: Any] else { return nil }
        var result = RateLimits()
        if let window = window(json["five_hour"], type: .fiveHour, observedAt: observedAt) {
            result.fiveHour = window
        }
        if let window = window(json["seven_day"], type: .sevenDay, observedAt: observedAt) {
            result.sevenDay = window
        }
        return result
    }

    /// The merged reading of the statusline files in `files` (path →
    /// modification date), each dated by `clock` (when its content last
    /// changed), not by its modification date (s127). Readings observed
    /// before `readingsCountFrom` (this Mac's last account switch, issue #4)
    /// are dropped before they can win the merge. The caller passes only the
    /// files that count for the primary account (`ClaudeCapturePoll`, #194).
    public static func load(
        files: [String: Date],
        clock: inout ObservationClock,
        readingsCountFrom: Date? = nil,
        now: Date = Date(),
        contents: (String) -> Data? = { FileManager.default.contents(atPath: $0) }
    ) -> RateLimits? {
        clock.retain(paths: Set(files.keys))
        var result: RateLimits?
        for (path, modificationDate) in files.sorted(by: { $0.key < $1.key }) {
            guard let data = contents(path),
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

    /// Reads one statusline file's bytes, dating its reading through `clock`.
    public static func reading(
        data: Data,
        path: String,
        modificationDate: Date,
        clock: inout ObservationClock
    ) -> RateLimits? {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              payload["rate_limits"] is [String: Any] else {
            return nil
        }
        let observedAt = clock.observedAt(
            path: path,
            fingerprint: readingFingerprint(payload),
            modificationDate: modificationDate
        )
        guard var result = windows(from: payload, observedAt: observedAt) else { return nil }
        result.fiveHour = provenIfCrossedReset(result.fiveHour, path: path, clock: &clock)
        result.sevenDay = provenIfCrossedReset(result.sevenDay, path: path, clock: &clock)
        return result
    }

    private static func provenIfCrossedReset(
        _ window: RateLimits.RateWindow?,
        path: String,
        clock: inout ObservationClock
    ) -> RateLimits.RateWindow? {
        guard let window else { return nil }
        let proven = clock.provesWindow(
            path: path,
            type: window.windowType,
            resetsAt: window.resetsAt,
            percentage: window.usedPercentage
        )
        guard proven else { return window }
        return RateLimits.RateWindow(
            usedPercentage: window.usedPercentage,
            resetsAt: window.resetsAt,
            windowType: window.windowType,
            canBeStaleImmediatelyAfterReset: false,
            observedAt: window.observedAt,
            maximumObservationAge: window.maximumObservationAge
        )
    }

    private static func window(
        _ value: Any?,
        type: RateLimits.RateWindow.WindowType,
        observedAt: Date?
    ) -> RateLimits.RateWindow? {
        guard let json = value as? [String: Any],
              let percentage = percentage(json["used_percentage"]),
              let resets = (json["resets_at"] as? NSNumber)?.doubleValue else {
            return nil
        }
        return RateLimits.RateWindow(
            usedPercentage: percentage,
            resetsAt: Date(timeIntervalSince1970: resets),
            windowType: type,
            observedAt: observedAt
        )
    }

    /// Percentage as Int from a JSON value that may be Int or Double.
    private static func percentage(_ value: Any?) -> Int? {
        if let intValue = value as? Int { return intValue }
        if let doubleValue = value as? Double { return Int(doubleValue.rounded()) }
        return nil
    }
}
