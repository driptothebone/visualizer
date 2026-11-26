import Foundation

/// Maps account-quota snapshots fetched through Hermes' native OpenAI-Codex
/// OAuth route into the Visualizer's provider-level rate-limit model.
///
/// This source is deliberately independent of `~/.codex` rollouts: Hermes can
/// consume Codex directly through its own profile credential pool, and that
/// account usage must remain visible even when Codex CLI has never run.
public enum HermesCodexUsageRules {
    private struct Payload: Decodable {
        let ok: Bool
        let rateLimit: RateLimit?

        enum CodingKeys: String, CodingKey {
            case ok
            case rateLimit = "rate_limit"
        }
    }

    private struct RateLimit: Decodable {
        let primary: Window?
        let secondary: Window?

        enum CodingKeys: String, CodingKey {
            case primary = "primary_window"
            case secondary = "secondary_window"
        }
    }

    private struct Window: Decodable {
        let usedPercent: Double?
        let durationSeconds: Double?
        let resetAt: Double?

        enum CodingKeys: String, CodingKey {
            case usedPercent = "used_percent"
            case durationSeconds = "limit_window_seconds"
            case resetAt = "reset_at"
        }
    }

    /// Decodes the sanitized JSON emitted by `HermesCodexQuotaScanService`.
    /// Additional model-specific limits are intentionally absent from that
    /// transport and never enter the generic account quota row.
    public static func decodeRateLimits(_ data: Data, observedAt: Date) -> RateLimits? {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.ok,
              let rateLimit = payload.rateLimit else {
            return nil
        }

        var fiveHour: RateLimits.RateWindow?
        var sevenDay: RateLimits.RateWindow?

        for (candidate, fallback) in [
            (rateLimit.primary, RateLimits.RateWindow.WindowType.fiveHour),
            (rateLimit.secondary, RateLimits.RateWindow.WindowType.sevenDay)
        ] {
            guard let candidate,
                  let percentage = candidate.usedPercent,
                  percentage.isFinite,
                  (0...100).contains(percentage),
                  let reset = candidate.resetAt,
                  reset.isFinite,
                  reset > 0 else {
                continue
            }

            let windowType = classifyWindow(
                durationSeconds: candidate.durationSeconds,
                fallback: fallback
            )
            let window = RateLimits.RateWindow(
                usedPercentage: Int(percentage.rounded()),
                resetsAt: Date(timeIntervalSince1970: reset),
                windowType: windowType,
                canBeStaleImmediatelyAfterReset: false,
                observedAt: observedAt,
                maximumObservationAge: DomainTiming.Codex.hermesQuotaCacheTTL
            )
            switch windowType {
            case .fiveHour:
                fiveHour = fresher(fiveHour, window)
            case .sevenDay:
                sevenDay = fresher(sevenDay, window)
            }
        }

        guard fiveHour != nil || sevenDay != nil else { return nil }
        return RateLimits(fiveHour: fiveHour, sevenDay: sevenDay)
    }

    // `shouldShowCodexSection` was deleted in s113: the owner runs both
    // subscriptions, and auto-hiding the Codex section on a Mac with no local
    // Codex activity hid it exactly where it is opened to CHECK the shared
    // quota. Provider visibility is governed by the display preference alone.

    /// Keeps the highest-priority account fact visible while the provider section
    /// is collapsed instead of replacing it with an irrelevant `0/0` session count.
    public static func collapsedSummary(
        fallback: String,
        hermesUsesCodex: Bool,
        rateLimits: RateLimits?,
        now: Date = Date()
    ) -> String {
        if let weekly = rateLimits?.sevenDay {
            if weekly.isStale(now: now) { return "No recent weekly reading" }
            return "Weekly \(weekly.effectivePercentage(now: now))%"
        }
        if hermesUsesCodex {
            return "No weekly reading yet"
        }
        return fallback
    }

    private static func classifyWindow(
        durationSeconds: Double?,
        fallback: RateLimits.RateWindow.WindowType
    ) -> RateLimits.RateWindow.WindowType {
        guard let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 else {
            return fallback
        }
        if durationSeconds >= 24 * 60 * 60 { return .sevenDay }
        if durationSeconds <= 6 * 60 * 60 { return .fiveHour }
        return fallback
    }

    private static func fresher(
        _ existing: RateLimits.RateWindow?,
        _ candidate: RateLimits.RateWindow
    ) -> RateLimits.RateWindow {
        guard let existing else { return candidate }
        if candidate.resetsAt != existing.resetsAt {
            return candidate.resetsAt > existing.resetsAt ? candidate : existing
        }
        return candidate
    }
}
