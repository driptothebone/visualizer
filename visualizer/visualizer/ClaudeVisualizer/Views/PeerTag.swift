import SwiftUI
import ClaudeVisualizerCore

/// Neutral origin marker; machine identity is not an activity or risk state.
/// One rule everywhere (1.5.16): compact mode shows the icon with the name in
/// the tooltip; expanded mode shows the icon and the name.
struct PeerTag: View {
    let label: String
    /// nil follows the dashboard's compact/expanded mode.
    var compact: Bool? = nil
    var helpText: String? = nil
    /// VoiceOver text; nil reads "on <machine>" (where a session ran). A
    /// limit badge passes its account wording instead (#115).
    var accessibilityText: String? = nil
    @AppStorage("dashboardCompactMode") private var dashboardCompactMode = false

    private var iconOnly: Bool { compact ?? dashboardCompactMode }

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "laptopcomputer").font(.caption2)
            if !iconOnly {
                Text(label)
                    .font(.caption2)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background(Capsule().fill(Color.secondary.opacity(0.15)))
        .fixedSize(horizontal: true, vertical: false)
        // The expanded tag already says the name; only the icon needs a tooltip.
        .help(iconOnly ? (helpText ?? label) : "")
        .accessibilityLabel(accessibilityText ?? "on \(label)")
    }
}

/// One marker for the account, with per-window provenance only in help.
/// A mixed local/peer account lists only the visible peer-winning windows.
/// #115: callers pass only windows of an account this Mac does not have
/// (`SharedQuotaSelection.peerAccountRateLimits`) and the account wording
/// (`PeerRules.peerAccountLabel`), so a same-account reading has no marker.
struct QuotaPeerTag: View {
    let label: String
    let rateLimits: RateLimits?
    let peerRateLimits: RateLimits?
    /// Each provider's own row choices (1.5.15: Codex used Claude's).
    var provider: SessionProvider = .claude
    /// nil follows the dashboard's compact/expanded mode.
    var compact: Bool? = nil
    /// #134: changes whenever a quota deadline passes (the scanner's
    /// `quotaClockTick`, or the clock of the row that holds this tag). The tag
    /// reads the time itself, and its readings are equal values between
    /// deadlines, so without a changing input SwiftUI has no reason to
    /// evaluate it again when a reading expires. Nothing else uses it.
    var quotaClock: Date = .distantPast

    static func observationDate(window: RateLimits.RateWindow?, now: Date) -> Date? {
        guard RateLimitDisplayValue(window: window, now: now).percentage != nil else { return nil }
        return window?.observedAt
    }

    static func readingHelp(label: String, window: RateLimits.RateWindow?, now: Date = Date()) -> String? {
        guard observationDate(window: window, now: now) != nil else { return nil }
        return label
    }

    static func sourceReadings(rateLimits: RateLimits?, peerRateLimits: RateLimits?,
                               visibility: RateLimitRowVisibility.Decision, now: Date) -> [(label: String, window: RateLimits.RateWindow)] {
        let slots: [(String, Bool, RateLimits.RateWindow?, RateLimits.RateWindow?)] = [
            (VisualizerLocalization.text("5-hour"), visibility.showFiveHour, rateLimits?.fiveHour, peerRateLimits?.fiveHour),
            (VisualizerLocalization.text("Weekly"), visibility.showWeekly, rateLimits?.sevenDay, peerRateLimits?.sevenDay),
            ("Fable · weekly", visibility.showFable, rateLimits?.fableWeekly, peerRateLimits?.fableWeekly)
        ]
        return slots.compactMap { name, visible, selected, peer in
            guard visible, let selected, let peer,
                  observationDate(window: peer, now: now) != nil,
                  RateLimitDisplayValue(window: selected, now: now).percentage != nil,
                  selected.usedPercentage == peer.usedPercentage,
                  selected.observedAt == peer.observedAt,
                  selected.resetsAt == peer.resetsAt else { return nil }
            return (name, peer)
        }
    }

    var body: some View {
        let now = Date()
        let requested = DisplayPreferences.shared.rateLimitSelection(for: provider)
        let visibility = RateLimitRowVisibility.decide(
            showFiveHour: requested.showFiveHour, showWeekly: requested.showWeekly, showFable: requested.showFable,
            fiveHourPercent: RateLimitDisplayValue(window: rateLimits?.fiveHour, now: now).percentage,
            weeklyPercent: RateLimitDisplayValue(window: rateLimits?.sevenDay, now: now).percentage,
            fablePercent: RateLimitDisplayValue(window: rateLimits?.fableWeekly, now: now).percentage)
        let readings = Self.sourceReadings(rateLimits: rateLimits, peerRateLimits: peerRateLimits, visibility: visibility, now: now)
        if !readings.isEmpty {
            PeerTag(label: label, compact: compact, helpText: label, accessibilityText: label)
                .accessibilityHint(label)
        }
    }
}
