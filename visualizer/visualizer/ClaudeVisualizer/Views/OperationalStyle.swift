import SwiftUI
import ClaudeVisualizerCore

// MARK: - Canonical color model (single source of truth)
//
// The app's colors are organized as THREE independent channels. One color = one
// job within a channel; channels never borrow each other's colors.
//
//   ┌─────────────────────────────────────────────────────────────────────┐
//   │ Channel 1 — OPERATIONAL  (what is this branch doing? the status dot)  │
//   │   🔵 blue   = Working            (main actively processing)           │
//   │   🟦 cyan   = Agents (Available · N agents) (main idle, agents busy)  │
//   │   🟢 green  = Available          (idle & ready for input)             │
//   │   ⚪ gray   = Ended              (label "Ended"; unknown status too)  │
//   ├─────────────────────────────────────────────────────────────────────┤
//   │ Channel 2 — SEVERITY  (how hot? health band / cache heat / rate)     │
//   │   🟢 green → 🟡 yellow → 🟠 orange → 🔴 red                            │
//   │   Used ONLY on bars/alerts/heat, never on the operational dot.        │
//   ├─────────────────────────────────────────────────────────────────────┤
//   │ Channel 3 — ACCOMPLISHMENT  (a goal / task list finished)            │
//   │   🟡 gold (accomplishedGold) — distinct from severity-yellow.        │
//   └─────────────────────────────────────────────────────────────────────┘
//
// Reserved hues (outside the three channels): purple = best/longest task time
// (+ brand mark); teal/indigo/blue = agent-TYPE dots inside the Agents panel
// (worktree / workflow / regular) — a finer taxonomy, not an operational state.
//
// The web dashboard (dashboard/index.html) mirrors this exactly via CSS custom
// properties (--blue/--cyan/--green/--gold + the severity ramp). Keep them in sync.

/// Channel 1 — the operational status dot/badge color.
///
/// Goal/loop are ORTHOGONAL signals — they keep a branch "not done" and drive
/// the golden "accomplished" Recent Event, but they never change this dot color.
extension ClaudeSession.OperationalBadge {
    var tint: Color {
        switch self {
        case .working: return .blue
        case .availableWorkersWorking: return .cyan
        case .available: return .green
        }
    }
}

/// Neutral used for a dead/ended session (operationalBadge == nil).
let deadTint = Color.secondary

/// Shared muted gray for stale (non-recent) hook indicators. Replaces the
/// duplicated `.gray.opacity(0.4)` magic literal scattered across the rows.
let staleHookGray = Color.gray.opacity(0.4)

// MARK: - Channel 2: severity ramp (health / cache / rate)

/// The one severity ramp used everywhere a value runs "ok → critical".
/// The LEVELS and thresholds live in Core (`OperationalRules`, F-097 item 5);
/// this file owns only their mapping to real colors.
typealias Severity = ClaudeVisualizerCore.Severity

extension Severity {
    var color: Color {
        switch self {
        case .ok: return .green
        case .elevated: return .yellow
        case .high: return .orange
        case .critical: return .red
        }
    }
}

/// Cache-creation heat (Claude) → severity. Returns nil when cold (no pill/dot).
/// Single source for the 1M / 3M / 6M bands previously duplicated in three rows.
func cacheHeatSeverity(creationTokens: Int) -> Severity? {
    OperationalRules.cacheHeatSeverity(creationTokens: creationTokens)
}

/// Cache-heat color, or nil when cold. Drives the row "Cache" pill.
func cacheHeatColor(creationTokens: Int) -> Color? {
    cacheHeatSeverity(creationTokens: creationTokens)?.color
}

/// Unified rate-limit / usage-percent → severity. `percent` is 0...100.
/// Thresholds are app-wide (popover, dashboard, compact, widget, web all match):
///   < 60 ok · 60–80 elevated · 80–90 high · ≥ 90 critical.
func usageSeverity(percent: Double) -> Severity {
    OperationalRules.usageSeverity(percent: percent)
}

/// Rate-limit / usage bar color for a 0...100 percent.
func rateLimitColor(percent: Double) -> Color {
    usageSeverity(percent: percent).color
}

// MARK: - Channel 3: accomplishment

/// The golden tint used for "accomplished" Recent Events (goal met / task list done)
/// and the standing goal-active target icon. Deliberately distinct from
/// severity-yellow (#fbbf24) so a celebration never reads as a "warm" warning.
let accomplishedGold = Color(red: 1.0, green: 0.82, blue: 0.25) // ≈ #FFD140

// MARK: - Provider identity marks (outside the three channels)

/// Provider-identity pair, deliberately OUTSIDE the three color channels:
/// purple = Claude, brown = Codex. Codex must NOT be green — a green provider
/// mark sat directly left of the green operational "free" dot, reading as two
/// greens with two meanings in the same row (F-048). Shared so the compact row
/// and the cross-machine peer pane cannot drift apart.
let claudeMark = Color.purple
let codexMark = Color.brown

/// OpenCode's identity hue (#46CDB8, rgb(70,205,184)) — the SAME teal the
/// browser dashboard lane paints (`--teal`, `.provider-mark.opencode`), so the
/// app row, the peer row, and the dashboard sheet name one provider one way.
/// Same shared-constant reason as the pair above: the local `CompactSessionRowView`
/// and the cross-machine `CompactPeerSessionRowView` must not drift apart.
let openCodeMark = Color(red: 70.0 / 255.0, green: 205.0 / 255.0, blue: 184.0 / 255.0)

// MARK: - Recent Events palette

/// Maps a Recent Event color name to a SwiftUI Color. The event store only ever
/// emits "green" (a branch freed) and "gold" (accomplished); anything else falls
/// back to neutral. ("yellow" is kept as a legacy alias of gold.)
func recentEventColor(_ name: String) -> Color {
    switch name {
    case "green": return .green        // freed (working → available)
    case "gold", "yellow": return accomplishedGold  // accomplished
    default: return .secondary
    }
}
