import ClaudeVisualizerCore
import SwiftUI

/// Weekly stats summary with optional previous week comparison
struct WeeklySummaryView: View {
    let totalTokens: Int
    let totalActiveTime: TimeInterval
    let totalCost: Double?

    let previousWeekTokens: Int
    let previousWeekActiveTime: TimeInterval
    let previousWeekCost: Double
    let hasPreviousWeek: Bool
    var costLabel: String = String(localized: "API cost", bundle: VisualizerLocalization.bundle)
    /// The weekly accumulators are local-machine, Monday-based calendar windows:
    /// they describe what THIS Mac used this week, not what any subscription
    /// allows or when it resets. Rendered so the numbers above can never be read
    /// as a billing period or a provider bill. The short label says where and
    /// when; the hover explains what the week is NOT.
    var scopeLabel: String = String(localized: "This week on this Mac", bundle: VisualizerLocalization.bundle)
    var scopeHelp: String = String(localized: "Calendar week, Monday to Sunday, counted on this Mac only. This is not a subscription reset window.", bundle: VisualizerLocalization.bundle)
    var trailingValue: String? = nil
    var trailingLabel: String? = nil

    var body: some View {
        VStack(spacing: 2) {
            Text(scopeLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(scopeHelp)

            // Current week
            HStack(spacing: 0) {
                item(formatTokensShort(totalTokens), label: "tokens")
                Spacer()
                item(ClaudeSession.formatDuration(totalActiveTime), label: "active")
                Spacer()
                if let trailingValue, let trailingLabel {
                    item(trailingValue, label: trailingLabel)
                } else {
                    item(totalCost.map { formatCost($0) } ?? "—", label: costLabel)
                        .help(CostEstimateCopy.help)
                }
            }

            // Previous week (compact)
            if hasPreviousWeek {
                HStack(spacing: 0) {
                    Text(String(localized: "Last week:", bundle: VisualizerLocalization.bundle))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.trailing, 6)
                    dimItem(formatTokensShort(previousWeekTokens))
                    Spacer()
                    dimItem(ClaudeSession.formatDuration(previousWeekActiveTime))
                    Spacer()
                    if trailingValue != nil && trailingLabel != nil {
                        dimItem("—")
                    } else {
                        dimItem(formatCost(previousWeekCost))
                            .help(CostEstimateCopy.help)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private func item(_ value: String, label: String) -> some View {
        HStack(spacing: 3) {
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .fontWeight(.medium)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .fixedSize()
    }

    private func dimItem(_ value: String) -> some View {
        Text(value)
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
    }

    private func formatTokensShort(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.0fK", Double(count) / 1_000) }
        return "\(count)"
    }

    private func formatCost(_ cost: Double) -> String {
        if cost >= 1.0 { return String(format: "$%.0f", cost) }
        return String(format: "$%.2f", cost)
    }
}
