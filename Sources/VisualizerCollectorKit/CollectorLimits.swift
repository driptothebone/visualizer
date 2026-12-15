import ClaudeVisualizerCore
import Foundation

/// `visualizer limits` and the limits in `visualizer status` on a Linux
/// collector (#122): the Codex windows the last pass read from Codex's own
/// rollout files, as the Mac's `LimitRow`s, so the command-line tool prints
/// them unchanged. Nothing new is read: no scan, sign-in, login file or
/// network request; only the collector's last in-memory snapshot.
///
/// Freshness is decided when the command runs, by the Core rules the Mac
/// applies to a Codex rollout reading (`RateLimits.RateWindow`,
/// `RateLimitDisplayValue`): a five-hour reading older than its maximum age,
/// a reading dated in the future, and any window whose reset has passed read
/// `stale` with no percentage, never as a 0% reading. A genuine 0% stays 0%.
/// A window the reading did not carry is not listed.
///
/// Only the last pass is current. When it could not read Codex, Codex reads
/// `account` `unavailable`; when its state could not be written, the retained
/// older snapshot's windows read `stale`. Both answers are partial (exit 5).
/// A row carries the provider, window, percentage, reset, freshness and
/// observation time only: never an account fingerprint, path or source id.
enum CollectorLimits {
    struct Answer: Equatable {
        var rows: [LimitRow]
        var partial: Bool
    }

    static let provider = "codex"

    /// The answer for the last pass, or nil when no pass has produced a
    /// snapshot yet (the limits command then fails as the Mac's does before
    /// its first scan). A build without the Codex reader has none to report.
    static func answer(state: CollectorState?, providers: [String], writeFailed: Bool, now: Date) -> Answer? {
        guard providers.contains(provider) else { return Answer(rows: [], partial: false) }
        guard let state else { return nil }
        if state.unreadProviders.contains(provider) {
            return Answer(rows: [LimitRow(provider: provider, window: "account", usedPercent: nil, resetsAt: nil,
                                          freshness: "unavailable", observedAt: nil)],
                          partial: true)
        }
        guard let limits = state.rateLimits[provider] else { return Answer(rows: [], partial: writeFailed) }
        let rows = [(limits.fiveHour, "five_hour", RateLimits.RateWindow.WindowType.fiveHour),
                    (limits.weekly, "weekly", .sevenDay)].compactMap { window, name, type in
            window.map { row($0, name: name, type: type, retained: writeFailed, now: now) }
        }
        return Answer(rows: rows, partial: writeFailed)
    }

    static func answer(_ daemon: CollectorDaemon, now: Date) -> Answer? {
        let written = daemon.writer.status
        return answer(state: written.state, providers: daemon.writer.providers,
                      writeFailed: written.problem != nil, now: now)
    }

    /// One window, judged at `now`. The Core window is rebuilt as the Codex
    /// reader builds it (`CodexTokenCountReducer`): a five-hour reading of at
    /// most 1% may be the previous window's floor carried over.
    static func row(_ window: CollectorRateWindow, name: String, type: RateLimits.RateWindow.WindowType,
                    retained: Bool, now: Date) -> LimitRow {
        let core = RateLimits.RateWindow(
            usedPercentage: window.reportedPercent, resetsAt: window.resetsAt, windowType: type,
            canBeStaleImmediatelyAfterReset: type == .fiveHour && window.reportedPercent <= 1,
            observedAt: window.observedAt, maximumObservationAge: DomainTiming.Codex.rolloutQuotaMaximumAge)
        let display = RateLimitDisplayValue(window: core, now: now)
        // A weekly window past its reset is not stale by the window rule
        // (its effective value becomes 0%), but nothing has been read since
        // the reset, so it is not shown as a current 0%.
        let current = !retained && !display.isStale && window.resetsAt > now
        return LimitRow(provider: provider, window: name,
                        usedPercent: current ? display.percentage.map(Double.init) : nil,
                        resetsAt: window.resetsAt, freshness: current ? "fresh" : "stale",
                        observedAt: window.observedAt)
    }
}
