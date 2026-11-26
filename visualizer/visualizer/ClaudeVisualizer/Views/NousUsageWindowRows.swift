import SwiftUI
import ClaudeVisualizerCore

/// Stateless fixture-renderable rows shared by both native dashboard layouts.
/// Past resets and retained observations are grey history, not fresh allowance.
struct NousUsageWindowRows: View {
    let observation: NousUsageWindowObservation
    let enabled: Bool
    let now: Date
    var source: String? = nil
    var sourceCurrent = true

    private var display: NousUsageWindowObservation {
        var value = observation
        if !sourceCurrent { value.currentUnknown = true }
        return value
    }

    var body: some View {
        let rows = display.visibleGauges(enabled: enabled, now: now)
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(source.map { "Nous Portal · \($0)" } ?? "Nous Portal")
                    .font(.caption).fontWeight(.medium)
                Text((display.isCurrent(now: now)
                    ? VisualizerLocalization.text("Observed") : VisualizerLocalization.text("Last known · current unknown"))
                    + " · " + display.observedAt.formatted(.relative(presentation: .numeric)))
                    .font(.caption2).foregroundStyle(.secondary)
                if enabled, let reason = display.pausedReason {
                    Text(VisualizerLocalization.text(reason == "payment_past_due"
                        ? "Included usage paused · payment past due" : "Included usage paused"))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                ForEach(rows) { gauge in
                    let current = display.isCurrent(gauge, now: now)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(gauge.displayLabel).lineLimit(2)
                            Spacer(minLength: 8)
                            Text(gauge.usedPercent.formatted(.number.precision(.fractionLength(0...2))) + "% "
                                 + VisualizerLocalization.text("used"))
                                .monospacedDigit().fixedSize()
                        }
                        ProgressView(value: gauge.usedPercent, total: 100)
                            .tint(current ? (gauge.usedBP >= 8000 ? .orange : .accentColor) : .gray)
                        Text(resetText(gauge) + (gauge.scope == "top_tier"
                            ? " · " + VisualizerLocalization.text("Top-tier models") : "")
                            + (!current ? " · " + VisualizerLocalization.text("Current unknown") : ""))
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption2)
                }
            }
        }
    }

    private func resetText(_ gauge: NousUsageGauge) -> String {
        guard let reset = gauge.resetsAt else { return VisualizerLocalization.text("Reset time unknown") }
        if reset <= now { return VisualizerLocalization.text("Reset passed") }
        return VisualizerLocalization.text("Resets") + " " + reset.formatted(date: .abbreviated, time: .shortened)
    }
}
