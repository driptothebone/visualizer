import ClaudeVisualizerCore
import SwiftUI
import TicToolsTheme

// s127 — the weekly browser's stat / delta / bar / section building blocks,
// lifted out of `WeeklyDetailView` so the Usage reports section renders the
// same components. A narrow metric column can stack a value over its label.

/// "4.2M tokens" — a monospaced value with a secondary label.
struct ReportStatItem: View {
    let value: String
    let label: String
    var color: Color = .primary
    var icon: String? = nil
    var iconColor: Color = .secondary

    var body: some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .font(.caption2)
                    .foregroundStyle(iconColor)
            }
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .fontWeight(.medium)
                .foregroundStyle(color)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .fixedSize()
    }
}

/// "+$5 API cost" — `tint` colors the change (lower cost green, higher red);
/// nil keeps it neutral. The +/− sign already lives in `value`.
struct ReportDeltaItem: View {
    let value: String
    let label: String
    let tint: Color?

    var body: some View {
        HStack(spacing: 3) {
            Text(value)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(tint.map { AnyShapeStyle($0.opacity(0.8)) } ?? AnyShapeStyle(.secondary))
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .fixedSize()
    }
}

/// "12K turns" inside a drill-down's metric grid.
struct ReportDetailStat: View {
    let label: String
    let value: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 3) { contents }
                .fixedSize()
            VStack(alignment: .leading, spacing: 1) { contents }
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var contents: some View {
        Text(value)
            .font(.system(.caption2, design: .monospaced))
            .fontWeight(.medium)
        Text(label)
            .font(.caption2)
            .foregroundStyle(.secondary)
    }
}

/// The adaptive two-to-three column grid a drill-down's small stats flow into.
struct ReportMetricGrid<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 130), spacing: 12, alignment: .leading)],
            alignment: .leading,
            spacing: 4
        ) {
            content
        }
    }
}

/// The weekly browser's thin bar (context fill, cache reuse, tool and share
/// bars). Standard draws exactly the 2pt-rounded solid bar it always drew —
/// `track` nil means no track, as the tool and share bars had none. Retro
/// draws the app's block-segment meter (square, `retroMeterFill` blocks and
/// glow) over the same faint track `ThemedMeterBar` uses, in `retroFill`: the
/// Standard fills are pale tints, which read as dim blocks on the CRT floor.
/// Theme-dependent VALUES on unconditional shapes, so Standard is unchanged.
struct ReportMeterBar: View {
    @Environment(\.visualTheme) private var theme
    let fraction: Double
    let fill: Color
    var retroFill: Color? = nil
    var track: Color? = nil

    var body: some View {
        let retro = theme.isRetro
        let lit = retro ? (retroFill ?? fill) : fill
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: retro ? 0 : 2)
                    .fill(retro ? Color.secondary.opacity(0.18) : (track ?? .clear))
                RoundedRectangle(cornerRadius: retro ? 0 : 2)
                    .fill(lit)
                    .retroMeterFill(glow: lit)
                    .frame(width: geo.size.width * min(1, max(0, fraction)))
            }
        }
    }
}

/// One labelled share bar: "Opus 5.5 ▇▇▇▇▇▇ 2.1M" (the weekly drill-down's
/// Models and Tools bars).
struct ReportShareBarRow: View {
    let label: String
    var help: String? = nil
    let fraction: Double
    let value: String
    let fill: Color
    var retroFill: Color? = nil
    var labelWidth: CGFloat = 110
    var valueWidth: CGFloat = 44
    var truncation: Text.TruncationMode = .tail

    var body: some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption2)
                .frame(width: labelWidth, alignment: .leading)
                .lineLimit(1)
                .truncationMode(truncation)
                .help(help ?? label)
            ReportMeterBar(fraction: fraction, fill: fill, retroFill: retroFill)
                .frame(height: 4)
            Text(value)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: valueWidth, alignment: .trailing)
        }
    }
}

/// The weekly browser's collapsible section: a whole-row header button
/// (chevron, icon, title, optional summary) and its content, indented.
struct ReportCollapsibleSection<Content: View>: View {
    let title: String
    let icon: String
    @Binding var isOpen: Bool
    let summary: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button {
                withAnimation(.snappy(duration: 0.15)) {
                    isOpen.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Image(systemName: icon)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(title)
                        .themedText(.heading, standard: .panelTitle)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: 8)
                    if let summary {
                        Text(summary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isOpen ? VisualizerLocalization.format("Collapse %@", VisualizerLocalization.argument(title)) : VisualizerLocalization.format("Expand %@", VisualizerLocalization.argument(title)))

            if isOpen {
                content()
                    .padding(.leading, 12)
            }
        }
    }
}

/// Signed, compact deltas: "+$5" / "−$5" (a true minus), "+1.2M", "−3h 10m".
enum ReportDeltaFormat {
    static func signPrefix(_ isNegative: Bool) -> String {
        isNegative ? "\u{2212}" : "+"
    }

    static func cost(_ delta: Double) -> String {
        let magnitude = abs(delta)
        let sign = signPrefix(delta < 0)
        if magnitude >= 1 { return "\(sign)\(String(format: "$%.0f", magnitude))" }
        return "\(sign)\(String(format: "$%.2f", magnitude))"
    }

    static func tokens(_ delta: Int) -> String {
        let magnitude = abs(delta)
        let sign = signPrefix(delta < 0)
        if magnitude >= 1_000_000 { return "\(sign)\(String(format: "%.1fM", Double(magnitude) / 1_000_000))" }
        if magnitude >= 1_000 { return "\(sign)\(String(format: "%.0fK", Double(magnitude) / 1_000))" }
        return "\(sign)\(magnitude)"
    }

    static func time(_ delta: TimeInterval) -> String {
        "\(signPrefix(delta < 0))\(ClaudeSession.formatDuration(abs(delta)))"
    }
}
