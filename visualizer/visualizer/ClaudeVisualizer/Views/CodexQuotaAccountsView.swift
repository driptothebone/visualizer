import SwiftUI
import ClaudeVisualizerCore

/// Pure display of Core's account/window verdict. Never starts a collector.
/// Both compact and wide callers use the same row as Claude, including history.
struct CodexQuotaAccountsView: View {
    let values: [QuotaAccountProjection.Value]
    var visibilityOverride: RateLimitRowVisibility.Decision? = nil
    /// The other machine's account wording ("MacBook's account"), for the tooltip.
    var peerLabel: String = "Other machine"
    /// This Mac's own Codex accounts: a peer reading of one of them is the
    /// same account and names no machine (#115).
    var localAccounts: Set<String> = []
    private var selection: RateLimitRowVisibility.Decision { visibilityOverride ?? DisplayPreferences.shared.rateLimitSelection(for: .codex) }

    var body: some View {
        let visibleValues = values.filter { visible($0, now: Date()) }
        return SessionDisplayClock(deadlines: visibleValues.flatMap { QuotaDisplayDeadlines.edges(of: $0) },
                                   quotaLabels: QuotaLabelClockPlan(
                                       relativeAgeStarts: visibleValues.map { $0.isCurrent ? $0.validUntil : .distantPast },
                                       calendarResets: visibleValues.filter(\.isCurrent).map(\.resetsAt))) { now in
            content(now: now)
        }
    }

    private func content(now: Date) -> some View {
        let multipleAccounts = Set(values.map(\.account)).count > 1
        return VStack(spacing: 6) {
            ForEach(values.filter { visible($0, now: now) }) { value in
                let current = value.isCurrent && value.validUntil > now
                let label = Self.rowLabel(value, multipleAccounts: multipleAccounts)
                let prefix = current ? "" : "Last known "
                let resetDescription = current
                    ? SharedQuotaLimitRow.formatResetTime(value.resetsAt, isStale: false, now: now)
                    : "Current unknown"
                let spokenLabel = "\(label) · \(prefix)\(value.percentage)% · \(resetDescription)"
                SharedQuotaLimitRow(label: label, percentage: value.percentage,
                                    resetsAt: value.resetsAt, observedAt: current ? value.observedAt : nil, historical: !current)
                    .help(Self.readingHelp(value, peerLabel: peerLabel, localAccounts: localAccounts, now: now))
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(spokenLabel)
                if !current {
                    Text(Self.historyStatus(value, now: now)).font(.caption2).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    static func rowLabel(_ value: QuotaAccountProjection.Value, multipleAccounts: Bool) -> String {
        let window = value.windowID == "fiveHour" ? "5-hour" : VisualizerLocalization.text("Weekly")
        return multipleAccounts ? value.label + " · " + window : window
    }

    static func historyStatus(_ value: QuotaAccountProjection.Value, now: Date = Date()) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        let age = formatter.localizedString(for: value.observedAt, relativeTo: now)
        return VisualizerLocalization.format("Last known %@", age)
            + (value.resetsAt <= now ? " · " + VisualizerLocalization.text("reset passed") : "")
            + " · " + VisualizerLocalization.text("Current unknown")
    }

    /// A current reading names only where it came from; its age adds nothing
    /// because readings refresh every few seconds (owner, 1.5.15). A retained
    /// reading still says how old it is. A same-account reading the other
    /// Mac supplied is one account value: no machine is named (#115).
    static func readingHelp(_ value: QuotaAccountProjection.Value, peerLabel: String = "Other machine",
                            localAccounts: Set<String> = [], now: Date = Date()) -> String {
        let sameAccountPeer = value.source == "peer"
            && !QuotaAccountProjection.isPeerOnlyAccount(value, localAccounts: localAccounts)
        let accountLabel = value.label.isEmpty || value.label == "Codex" ? peerLabel : value.label
        let source = sameAccountPeer ? nil
            : value.source == "peer" ? accountLabel : value.source == "account-api" ? "account API" : VisualizerLocalization.text("This Mac")
        let current = value.isCurrent && value.validUntil > now
        guard !current else { return source ?? "" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        let age = formatter.localizedString(for: value.observedAt, relativeTo: now)
        return "Last known " + age + (source.map { " · " + $0 } ?? "") + " · Current value unknown · " + value.reason.rawValue
    }

    private func visible(_ value: QuotaAccountProjection.Value, now: Date) -> Bool {
        Self.isVisible(value, selection: selection, now: now)
    }

    /// Shared with the compact dashboard lines so both densities hide and
    /// force-show (alert floor) exactly the same Codex rows.
    static func isVisible(_ value: QuotaAccountProjection.Value, selection: RateLimitRowVisibility.Decision, now: Date) -> Bool {
        QuotaAccountProjection.isVisible(value, selection: selection, now: now)
    }

    /// Compact-density label: the same "5-hour" / "Weekly" column as Claude's
    /// compact lines, prefixed with the account only when several exist.
    static func compactLabel(_ value: QuotaAccountProjection.Value, multipleAccounts: Bool) -> String {
        let window = value.windowID == "fiveHour" ? VisualizerLocalization.text("5-hour") : VisualizerLocalization.text("Weekly (compact)")
        return multipleAccounts ? value.label + " · " + window : window
    }
}
