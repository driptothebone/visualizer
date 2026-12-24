import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// The label column every compact limit line of one dashboard shares (#228):
/// as wide as the widest label shown, so every bar starts at the same place
/// and has the same width.
enum CompactLimitLabelColumn {
    /// The column's width while every label fits it ("5-hour", "Weekly").
    static let minimumWidth: CGFloat = 52
    /// Room for "MacBook Pro's account · Weekly" in Retro's monospaced type.
    /// A longer account or plan name is cut in its middle, which keeps the
    /// window name at its end, and the bar is never narrower than 120 points.
    static let maximumWidth: CGFloat = 184

    static func width(widestLabel: CGFloat) -> CGFloat {
        min(max(widestLabel.rounded(.up), minimumWidth), maximumWidth)
    }
}

/// The natural width of the widest compact limit label under a container.
struct CompactLimitLabelWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct CompactLimitLabelWidthEnvironmentKey: EnvironmentKey {
    static let defaultValue = CompactLimitLabelColumn.minimumWidth
}

extension EnvironmentValues {
    var compactLimitLabelWidth: CGFloat {
        get { self[CompactLimitLabelWidthEnvironmentKey.self] }
        set { self[CompactLimitLabelWidthEnvironmentKey.self] = newValue }
    }
}

private struct CompactLimitLabelColumnModifier: ViewModifier {
    @State private var width = CompactLimitLabelColumn.minimumWidth

    func body(content: Content) -> some View {
        content
            .environment(\.compactLimitLabelWidth, width)
            .onPreferenceChange(CompactLimitLabelWidthKey.self) { widest in
                let next = CompactLimitLabelColumn.width(widestLabel: widest)
                guard next != width else { return }
                // The column takes its place at once: a width never animates.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { width = next }
            }
    }
}

extension View {
    /// Gives every `CompactLimitLine` inside this view one label column.
    func compactLimitLabelColumn() -> some View {
        modifier(CompactLimitLabelColumnModifier())
    }
}

/// One compact limit line: label · bar · percentage · reset. The label
/// column's width comes from the container (`compactLimitLabelColumn`), never
/// from the line's own label.
struct CompactLimitLine: View {
    let label: String
    let percentage: Int?
    let trailing: String
    var waiting = false
    var historical = false
    @Environment(\.visualTheme) private var visualTheme
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.compactLimitLabelWidth) private var labelWidth

    var body: some View {
        let displayColor = historical ? Color.secondary : (percentage.map { rateLimitColor(percent: Double($0)) } ?? Color.secondary)

        HStack(spacing: 8) {
            labelText
                .foregroundStyle(.secondary)
                .truncationMode(.middle)
                .frame(width: labelWidth, alignment: .leading)
                .background(alignment: .leading) {
                    // The label's natural width, reported to the container.
                    labelText
                        .fixedSize()
                        .hidden()
                        .background(GeometryReader { geo in
                            Color.clear.preference(key: CompactLimitLabelWidthKey.self, value: geo.size.width)
                        })
                }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    ThemedBarShape(retro: visualTheme.isRetro)
                        .fill(Color.secondary.opacity(0.18))
                    // Same unfocused desaturation as RateLimitsView's bars —
                    // compact mode's rate lines staying colored while the
                    // detailed mode's fade was the F-048-style inconsistency.
                    ThemedBarShape(retro: visualTheme.isRetro)
                        .fill(controlActiveState == .key ? displayColor : Color.secondary.opacity(0.5))
                        .retroMeterFill(glow: controlActiveState == .key && !historical ? displayColor : .clear)
                        .frame(width: max(0, geo.size.width * CGFloat(min(max(percentage ?? 0, 0), 100)) / 100.0))
                }
                // 1.3.30: a Claude line waiting for its sign-in shows the state
                // where the empty bar was (same slot, so nothing jumps).
                .opacity(waiting ? 0 : 1)
            }
            .frame(height: 4)
            .overlay(alignment: .leading) {
                Text(waiting ? ClaudeQuotaLoginRules.waitingText : "")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            Text(waiting ? "" : (percentage.map { "\($0)%" } ?? "—"))
                .font(.system(.caption2, design: .monospaced))
                .fontWeight(.medium)
                .foregroundStyle(displayColor)
                .frame(width: 36, alignment: .trailing)
            // Owner (1.5.2): "· resets …" like the full row. The dot hugs the
            // right-aligned reset text; its few points come from the flexible bar.
            HStack(spacing: 3) {
                if !waiting && !trailing.isEmpty {
                    Text("·").font(.caption2).foregroundStyle(.secondary)
                }
                Text(waiting ? "" : trailing)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 124, alignment: .trailing)
        }
    }

    private var labelText: some View {
        Text(label)
            .font(.caption2)
            .fontWeight(.medium)
            .lineLimit(1)
    }
}
