import Foundation

/// Session health based on context fill. RawValues are CAPITALIZED and on the
/// wire: `state.json` exports them and `PeerRules.healthBand` normalizes them
/// on the receiving side — changing a case name is a peer-protocol change.
public enum SessionHealthPhase: String, Sendable {
    case unavailable = "Unavailable"
    case fresh = "Fresh"
    case warm = "Warm"
    case heavy = "Heavy"
    case critical = "Critical"

    /// Severity-channel color NAME (the exporter ships it; views map names to
    /// real colors). Health is Channel 2, so this is the green→red ramp.
    public var color: String {
        switch self {
        case .unavailable: return "gray"
        case .fresh: return "green"
        case .warm: return "yellow"
        case .heavy: return "orange"
        case .critical: return "red"
        }
    }
}

/// The one severity ramp (Channel 2) used everywhere a value runs
/// "ok → critical": health bands, cache heat, rate limits. Views map these to
/// green/yellow/orange/red; the levels themselves are pure.
public enum Severity: Sendable {
    case ok
    case elevated
    case high
    case critical
}

/// Pure Channel-1/Channel-2 decision rules for a session row (F-097 item 5).
/// These previously lived as computed properties on the app-target
/// `ClaudeSession` and free functions in a SwiftUI file, where the regression
/// runner could not reach the thresholds the owner has tuned repeatedly
/// (F-048, F-053, F-055, F-071).
public enum OperationalRules {

    /// Claude uses ABSOLUTE token bands (tuned for the 1M window: a 250K
    /// session is Heavy even at 25% fill). Codex/Hermes use percentage of
    /// their much smaller windows, which would never reach absolute bands.
    public static func healthPhase(
        provider: SessionProvider,
        contextUsed: Int,
        usageFraction: Double?
    ) -> SessionHealthPhase {
        // An unknown window is no band at all (#235), never a green "Fresh".
        if provider == .codex || provider == .hermes || provider == .antigravity, usageFraction == nil { return .unavailable }
        let usageFraction = usageFraction ?? 0
        switch provider {
        // OpenCode publishes no context window of its own, so it shares the
        // percentage bands; rows without a usage reading never reach a band.
        // Antigravity (#11) reports no context reading at all: unavailable.
        case .codex, .hermes, .opencode, .antigravity:
            if usageFraction >= 0.75 { return .critical }
            if usageFraction >= 0.50 { return .heavy }
            if usageFraction >= 0.25 { return .warm }
            return .fresh
        case .claude:
            if contextUsed >= 300_000 { return .critical }
            if contextUsed >= 200_000 { return .heavy }
            if contextUsed >= 100_000 { return .warm }
            return .fresh
        }
    }

    /// Channel 1 — the operational dot. Goal/loop signals are ORTHOGONAL: they
    /// never change this. Open background shells/monitors map an idle turn to
    /// the cyan case (F-071) but stay badge-only — they are deliberately NOT
    /// part of `hasActiveWork`, so a permanent background shell can show a
    /// truthful cyan forever without resurrecting the F-053 eternal timer.
    public enum Badge: Sendable {
        case working
        case available
        case availableWorkersWorking
    }

    public static func badge(
        isAlive: Bool,
        currentTaskIsActive: Bool,
        activeChildAgentCount: Int,
        openBackgroundTaskCount: Int
    ) -> Badge? {
        guard isAlive else { return nil }
        if currentTaskIsActive { return .working }
        return (activeChildAgentCount > 0 || openBackgroundTaskCount > 0)
            ? .availableWorkersWorking
            : .available
    }

    /// The F-055 predicate: the branch is doing autonomous work — its own turn
    /// OR background agents/workflows. Drives Active Tasks membership, the
    /// run timer, and completion-notification suppression. Background
    /// shells/monitors are deliberately excluded (badge-only, F-071), as is
    /// goal-pending (Recent-Events stickiness only).
    public static func hasActiveWork(
        currentTaskIsActive: Bool,
        activeChildAgentCount: Int
    ) -> Bool {
        currentTaskIsActive || activeChildAgentCount > 0
    }

    /// Short label for what keeps an idle branch cyan: child agents take
    /// precedence; otherwise open background shells and monitors, named in
    /// plain words as "background tasks" (the shell/monitor split is an
    /// implementation detail the owner does not need on the status line).
    public static func availableBusyDetail(
        activeChildAgentCount: Int,
        shellCount: Int,
        monitorCount: Int
    ) -> String {
        if activeChildAgentCount > 0 {
            return "\(activeChildAgentCount) agent\(activeChildAgentCount == 1 ? "" : "s") working"
        }
        let n = shellCount + monitorCount
        return "\(n) background task\(n == 1 ? "" : "s")"
    }

    /// Cache-creation heat (Claude) → severity. Returns nil when cold (no
    /// pill/dot). Single source for the 1M / 3M / 6M bands.
    public static func cacheHeatSeverity(creationTokens: Int) -> Severity? {
        if creationTokens >= 6_000_000 { return .critical }
        if creationTokens >= 3_000_000 { return .high }
        if creationTokens >= 1_000_000 { return .elevated }
        return nil
    }

    /// Unified rate-limit / usage-percent → severity. `percent` is 0...100.
    /// Thresholds are app-wide (popover, dashboard, compact, widget, web all
    /// match): < 60 ok · 60–80 elevated · 80–90 high · ≥ 90 critical.
    public static func usageSeverity(percent: Double) -> Severity {
        if percent >= 90 { return .critical }
        if percent >= 80 { return .high }
        if percent >= 60 { return .elevated }
        return .ok
    }
}
