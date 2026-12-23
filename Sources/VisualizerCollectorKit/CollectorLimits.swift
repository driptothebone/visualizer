import ClaudeVisualizerCore
import Foundation

/// `visualizer limits` and the limits in `visualizer status` on a Linux
/// collector: the windows the last pass read from Codex rollouts and
/// Claude status-line captures, as the Mac's `LimitRow`s, so the command-line tool prints
/// them unchanged. Nothing new is read: no scan, sign-in, login file or
/// network request; only the collector's last in-memory snapshot.
///
/// Freshness is decided when the command runs, by the Core rules the Mac
/// applies to a Codex rollout reading (`RateLimits.RateWindow`,
/// `RateLimitDisplayValue`): a weekly window whose reset has passed reads a
/// current 0%, with the passed reset time, exactly as on the Mac. A five-hour
/// window whose reset has passed, a five-hour reading older than its maximum
/// age, and a reading dated in the future read `stale` with no percentage.
/// A window the reading did not carry is not listed.
///
/// Only the last pass is current. When it could not read Codex, Codex reads
/// `account` `unavailable`; when its state could not be written, the retained
/// older snapshot's windows read `stale`, except a weekly window past its
/// reset, which reads 0% as above. Both answers are partial (exit 5).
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
        guard let state else { return providers.contains(provider) ? nil : Answer(rows: [], partial: false) }
        var answer = providers.contains(provider)
            ? codexAnswer(state: state, writeFailed: writeFailed, now: now) : Answer(rows: [], partial: false)
        if providers.contains("claude"), let claude = state.rateLimits["claude"] {
            let windows = [(claude.fiveHour, "five_hour", RateLimits.RateWindow.WindowType.fiveHour),
                           (claude.weekly, "weekly", .sevenDay), (claude.fableWeekly, "fable_weekly", .sevenDay)]
            answer.rows += windows.compactMap { window, name, type in
                window.map { row($0, name: name, type: type, retained: writeFailed, now: now, provider: "claude") }
            }
        }
        return answer
    }

    private static func codexAnswer(state: CollectorState, writeFailed: Bool, now: Date) -> Answer {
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
                    retained: Bool, now: Date, provider: String = "codex") -> LimitRow {
        let core = RateLimits.RateWindow(
            usedPercentage: window.reportedPercent, resetsAt: window.resetsAt, windowType: type,
            canBeStaleImmediatelyAfterReset: type == .fiveHour && provider == "codex" && window.reportedPercent <= 1,
            observedAt: window.observedAt, maximumObservationAge: provider == "codex" ? DomainTiming.Codex.rolloutQuotaMaximumAge : nil)
        let display = RateLimitDisplayValue(window: core, now: now)
        // A weekly window past its reset reads a current 0%, as on the Mac:
        // the window rule keeps it fresh and its effective value becomes 0%.
        // The reset shown stays the one that passed, as the Mac shows it.
        // That holds even for a retained snapshot: once the reset has passed,
        // the weekly window is at zero however old the reading is.
        let weeklyReset = type == .sevenDay && window.resetsAt <= now
        let withheldClaudeShort = provider == "claude" && type == .fiveHour && window.isStale
        let current = !display.isStale && !withheldClaudeShort && (!retained || weeklyReset)
        return LimitRow(provider: provider, window: name,
                        usedPercent: current ? display.percentage.map(Double.init) : nil,
                        resetsAt: window.resetsAt, freshness: current ? "fresh" : "stale",
                        observedAt: window.observedAt)
    }
}
