import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// One historical presentation and visibility policy for both native surfaces.
struct QuotaHistoryRowsView: View {
    let rows: [QuotaHistoryPresentation]

    static func visibleRows(_ rows: [QuotaHistoryPresentation], provider: String, prefs: DisplayPreferences) -> [QuotaHistoryPresentation] {
        if let connector = SubscriptionConnectorProviderID(rawValue: provider),
           provider != "codex", !prefs.connectorRowVisible(for: connector) { return [] }
        return rows.filter { row in
            guard row.provider == provider else { return false }
            if provider == "claude" || provider == "codex" {
                let selection = prefs.rateLimitSelection(for: provider == "claude" ? .claude : .codex)
                let identity = QuotaHistoryWindowIdentity(provider: row.provider, windowID: row.windowID, durationMinutes: row.durationMinutes)
                switch identity.windowID {
                // A 5-hour reading that is no longer current is never shown,
                // even with the row on: only weekly keeps a last-known value.
                case "fiveHour": return false
                case "weekly": return selection.showWeekly
                case "fableWeekly": return selection.showFable
                default: break
                }
            }
            return true
        }
    }

    /// Both densities share one compact historical presentation: a single
    /// "Other Mac · last known 5 min ago" line per source, then each window as a
    /// grey, dimmed bar with its percentage. Grey (never the live green/amber/
    /// red) keeps a retained reading from passing for a current one; the
    /// original observation time is never replaced by render time.
    var body: some View {
        // #134: a retained weekly reading reads 0% from its reset, and its
        // header says "reset passed" from then. Those rows are equal values
        // between scans, so the leaf wakes at each row's own reset.
        SessionDisplayClock(deadlines: rows.flatMap { QuotaDisplayDeadlines.edges(of: $0) }) { now in
            content(now: now)
        }
    }

    private func content(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Self.groups(rows), id: \.source) { group in
                let historical = group.rows.filter { $0.weeklyPercentage(now: now) == nil }
                if !historical.isEmpty {
                    SessionDisplayClock(quotaLabels: QuotaLabelClockPlan(relativeAgeStarts: [.distantPast])) { labelNow in
                        Text(Self.headerText(Group(source: group.source, rows: historical), now: labelNow))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                ForEach(Array(group.rows.enumerated()), id: \.offset) { _, row in
                    historyRow(row, now: now)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, rows.isEmpty ? 0 : 6)
    }


    struct Group { let source: String; let rows: [QuotaHistoryPresentation] }

    static func groups(_ rows: [QuotaHistoryPresentation]) -> [Group] {
        var order: [String] = []
        var bySource: [String: [QuotaHistoryPresentation]] = [:]
        for row in rows {
            if bySource[row.source] == nil { order.append(row.source) }
            bySource[row.source, default: []].append(row)
        }
        return order.map { Group(source: $0, rows: bySource[$0] ?? []) }
    }

    static func windowLabel(_ row: QuotaHistoryPresentation) -> String {
        switch QuotaHistoryWindowIdentity(provider: row.provider, windowID: row.windowID, durationMinutes: row.durationMinutes).windowID {
        case "fiveHour": return "5-hour"
        case "weekly": return VisualizerLocalization.text("Weekly")
        case "fableWeekly": return "Fable · weekly"
        default: return "\(row.provider.uppercased()) · \(row.windowID)"
        }
    }

    /// One line per source; the oldest reading's age, so nothing is overstated as fresher.
    static func headerText(_ group: Group, now: Date = Date()) -> String {
        let oldest = group.rows.map(\.observedAt).min() ?? now
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        let age = formatter.localizedString(for: oldest, relativeTo: now)
        let source = group.source == "peer" ? VisualizerLocalization.text("Other machine") : VisualizerLocalization.text("This Mac")
        let resetPassed = group.rows.contains { $0.resetsAt.map { $0 <= now } == true }
        return VisualizerLocalization.format("%@ · last known %@", source, age)
            + (resetPassed ? " · " + VisualizerLocalization.text("reset passed · current unknown") : "")
    }

    @Environment(\.visualTheme) private var theme

    private func historyRow(_ row: QuotaHistoryPresentation, now: Date) -> some View {
        SessionDisplayClock(quotaLabels: QuotaLabelClockPlan(
            relativeAgeStarts: row.weeklyPercentage(now: now) == nil ? [.distantPast] : [])) { labelNow in
            historyRowContent(row, now: labelNow)
        }
    }

    private func historyRowContent(_ row: QuotaHistoryPresentation, now: Date) -> some View {
        let weekly = row.weeklyPercentage(now: now)
        return SharedQuotaLimitRow(label: Self.windowLabel(row), percentage: weekly ?? row.percentage,
                            historical: weekly == nil, ownershipUnverified: !row.ownershipVerified)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(weekly.map { "\(Self.windowLabel(row)) · \($0)%" } ?? VisualizerLocalization.format("%@ · Last known %@%% · observed %@ · Current unknown",
            (row.source == "peer" ? VisualizerLocalization.text("Other machine") + " · " : "") + Self.windowLabel(row),
            VisualizerLocalization.argument(row.percentage),
            RelativeDateTimeFormatter().localizedString(for: row.observedAt, relativeTo: now)))
    }
}

/// Displays account-level rate limits as linear progress bars
struct RateLimitsView: View {
    let rateLimits: RateLimits?
    let provider: SessionProvider
    var providerLabel: String? = nil
    var barHeight: CGFloat = 4
    /// A provider capacity observation, when the caller has one. Only fresh,
    /// trustworthy percentages reach the primary surface; source diagnostics
    /// stay out of the everyday limit list.
    var connector: SubscriptionCapacityObservation? = nil
    /// 1.3.30 — Claude only: the usage probe reports no usable Claude Code
    /// sign-in. A row with no reading of its own then says "Waiting for Claude
    /// login" in place of an empty bar and "—" (`ClaudeQuotaLoginRules`).
    var signedOut = false
    /// Only the windows actually selected from the other Mac.
    var peerRateLimits: RateLimits? = nil
    var peerLabel: String = VisualizerLocalization.text("Other machine")
    var history: [QuotaHistoryPresentation] = []
    var visibilityOverride: RateLimitRowVisibility.Decision? = nil

    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.visualTheme) private var theme

    var body: some View {
        // #134: an unchanged reading no longer redraws this row on each scan,
        // so the row owns the clock for the instants at which what it shows
        // changes by itself: the reset, the freshness edge and the end of
        // pre-reset carryover. One wake per instant; none while nothing is
        // pending, and no modifier is added to the content itself.
        SessionDisplayClock(deadlines: QuotaDisplayDeadlines.edges(of: rateLimits)
                                + QuotaDisplayDeadlines.edges(of: peerRateLimits)
                                + history.flatMap { QuotaDisplayDeadlines.edges(of: $0) }) { now in
            content(now: now)
        }
    }

    private func content(now: Date) -> some View {
        // Customizable limit rows (P1): the user chooses which windows appear.
        // A hidden row is force-shown at/above the alert floor so hiding can
        // never suppress an at-limit warning (decision lives in Core so it is
        // regression-tested without SwiftUI). Reading the shared @Observable
        // preference here makes the surface update live when a toggle changes.
        let requested = visibilityOverride ?? DisplayPreferences.shared.rateLimitSelection(for: provider)
        let fiveValue = RateLimitDisplayValue(window: rateLimits?.fiveHour, now: now)
        let weeklyValue = RateLimitDisplayValue(window: rateLimits?.sevenDay, now: now)
        let fableValue = RateLimitDisplayValue(window: rateLimits?.fableWeekly, now: now)
        let visibility = RateLimitRowVisibility.decide(
            showFiveHour: requested.showFiveHour,
            showWeekly: requested.showWeekly,
            showFable: requested.showFable,
            fiveHourPercent: fiveValue.percentage,
            weeklyPercent: weeklyValue.percentage,
            fablePercent: fableValue.percentage
        )
        return VStack(spacing: 6) {
            if let providerLabel, !visibility.isEmpty {
                HStack {
                    Text(providerLabel)
                        .font(.caption2)
                        .fontWeight(.medium)
                        .foregroundStyle(.tertiary)
                    QuotaPeerTag(label: peerLabel, rateLimits: rateLimits, peerRateLimits: peerRateLimits, quotaClock: now)
                    Spacer()
                }
            }
            // One vocabulary on every surface: "5-hour" and "Weekly", matching
            // the alert rows ("Claude 5-hour limit at 85%").
            let shownRows = [
                visibility.showFiveHour ? ("fiveHour", "5-hour", rateLimits?.fiveHour, fiveValue, peerRateLimits?.fiveHour) : nil,
                visibility.showWeekly ? ("weekly", VisualizerLocalization.text("Weekly"), rateLimits?.sevenDay, weeklyValue, peerRateLimits?.sevenDay) : nil,
                visibility.showFable ? ("fableWeekly", VisualizerLocalization.text("Fable · weekly"), rateLimits?.fableWeekly, fableValue, peerRateLimits?.fableWeekly) : nil,
            ].compactMap { $0 }
            let waitingRows = shownRows.map { (label: $0.1, value: $0.3) }
            if history.isEmpty, let waitingLabel = ClaudeQuotaLoginRules.combinedWaitingLabel(signedOut: signedOut, rows: waitingRows) {
                rateLimitBar(label: waitingLabel, value: RateLimitDisplayValue(window: nil, now: now))
            } else {
                ForEach(Array(shownRows.enumerated()), id: \.offset) { _, row in
                    if row.3.percentage == nil, let saved = Self.savedWindow(history, id: row.0, now: now) {
                        SharedQuotaLimitRow(label: row.1, percentage: saved.weeklyPercentage(now: now) ?? saved.percentage,
                                            resetsAt: saved.resetsAt, observedAt: saved.observedAt, barHeight: barHeight,
                                            historical: saved.weeklyPercentage(now: now) == nil,
                                            ownershipUnverified: !saved.ownershipVerified)
                    } else {
                        rateLimitBar(label: row.1, value: row.3, window: row.2, peerWindow: row.4)
                    }
                }
            }
            // Primary UI shows usable limits, never connector diagnostics. A
            // signed-out, drifted or unsupported reader belongs in Diagnostics;
            // surfacing it here turns an implementation failure into a fake
            // provider limit row (the old "app-server unsupported" problem).
            if let connector,
               DisplayPreferences.shared.connectorRowVisible(for: connector.providerID),
               connector.rendersAnyPercentage(now: now) {
                connectorRows(connector, now: now)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }


    /// Provider-defined windows, shortest first so 5-hour sits above weekly,
    /// matching the Claude/Codex rows. A window with no declared duration sorts last.
    @ViewBuilder
    private func connectorRows(_ observation: SubscriptionCapacityObservation, now: Date) -> some View {
        let visible = Self.visibleConnectorWindows(observation, now: now)
        VStack(alignment: .leading, spacing: 6) {
            // The provider name alone. The old right-edge "experimental" /
            // "account limits" tags were source diagnostics; GLM's experimental
            // status is stated where it is switched on (Settings).
            Text(observation.providerID.connectorDisplayName)
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(.primary)
                .lineLimit(1)
            ForEach(Array(visible.enumerated()), id: \.offset) { _, window in
                connectorWindowRow(window)
            }
        }
    }

    /// The windows a connector row shows, shortest first (5-hour above
    /// Weekly). Shared with the dashboard's compact lines (s131) so the two
    /// densities can never show different windows.
    static func visibleConnectorWindows(_ observation: SubscriptionCapacityObservation, now: Date) -> [SubscriptionCapacityWindow] {
        let decision = RateLimitRowVisibility.decideOrdered(
            windows: observation.windows,
            rowVisible: true,
            accountVisible: true,
            now: now
        )
        return decision.visible.filter {
            observation.state.rendersCapacityPercentage && !$0.isStale(now: now)
        }.sorted {
            ($0.durationMinutes ?? Int.max) < ($1.durationMinutes ?? Int.max)
        }
    }

    /// One already-validated capacity window.
    @ViewBuilder
    private func connectorWindowRow(_ window: SubscriptionCapacityWindow) -> some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    ThemedBarShape(retro: theme.isRetro).fill(Color.secondary.opacity(0.2))
                    ThemedBarShape(retro: theme.isRetro)
                        .fill(controlActiveState == .key
                              ? barColor(for: window.usedPercent)
                              : Color.secondary.opacity(0.5))
                        .retroMeterFill(glow: controlActiveState == .key ? barColor(for: window.usedPercent) : .clear)
                        .frame(width: max(0, geo.size.width * CGFloat(window.usedPercent) / 100))
                }
            }
            .frame(height: barHeight)
            HStack(spacing: 4) {
                Text(limitLabel(window))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                Spacer(minLength: 4)
                Text("\(window.usedPercent)%")
                    .font(.system(.caption2, design: .monospaced))
                    .fontWeight(.medium)
                    .foregroundStyle(barColor(for: window.usedPercent))
                if let resetsAt = window.resetsAt {
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    SessionDisplayClock(quotaLabels: QuotaLabelClockPlan(calendarResets: [resetsAt])) { now in
                        Text(SharedQuotaLimitRow.formatResetTime(resetsAt, isStale: false, now: now))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            // Credits keep their own unit and their own line, so the label and
            // the reset time never have to share the row with them.
            if let totals = window.creditTotals {
                HStack {
                    Text(VisualizerLocalization.format("%@ credits left", VisualizerLocalization.argument(totals.remaining)))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
    }

    private func limitLabel(_ window: SubscriptionCapacityWindow) -> String {
        let label = window.limitName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return label.isEmpty ? String(localized: "Usage limit", bundle: VisualizerLocalization.bundle) : label
    }

    static func savedWindow(_ history: [QuotaHistoryPresentation], id: String, now: Date) -> QuotaHistoryPresentation? {
        history.filter { $0.windowID == id && $0.observedAt <= now }
            .max { $0.observedAt < $1.observedAt }
    }

    private func rateLimitBar(label: String, value: RateLimitDisplayValue, window: RateLimits.RateWindow? = nil,
                              peerWindow: RateLimits.RateWindow? = nil) -> some View {
        SharedQuotaLimitRow(label: label, percentage: value.percentage, resetsAt: window?.resetsAt,
                            observedAt: window?.observedAt, barHeight: barHeight, unavailable: value.isStale,
                            waiting: ClaudeQuotaLoginRules.showsWaiting(signedOut: signedOut, value: value))
        .help(QuotaPeerTag.readingHelp(label: peerLabel, window: value.percentage == nil ? nil : peerWindow) ?? "")
    }

    private func barColor(for percentage: Int) -> Color {
        // Unified app-wide severity thresholds (OperationalStyle):
        // <60 green · 60–80 yellow · 80–90 orange · ≥90 red.
        rateLimitColor(percent: Double(percentage))
    }
}
