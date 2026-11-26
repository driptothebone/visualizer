import WidgetKit
import SwiftUI
import ClaudeVisualizerCore

// Reads the live snapshot the app writes to the shared App Group container
// (WidgetSnapshot / WidgetSnapshotStore live in ClaudeVisualizerCore).

struct VisualizerEntry: TimelineEntry, Sendable {
    let date: Date
    let snapshot: WidgetSnapshot?

    static let preview = VisualizerEntry(
        date: Date(),
        snapshot: WidgetSnapshot(
            generatedAt: Date(),
            claudeFiveHourPercent: 72,
            claudeWeeklyPercent: 31,
            codexFiveHourPercent: nil,
            codexWeeklyPercent: nil,
            activeClaudeSessions: 2,
            activeCodexSessions: 1,
            activeHermesSessions: 1,
            agentSessions: 1,
            liveSessions: 5
        )
    )
}

struct VisualizerProvider: TimelineProvider {
    func placeholder(in context: Context) -> VisualizerEntry { .preview }

    func getSnapshot(in context: Context, completion: @escaping (VisualizerEntry) -> Void) {
        completion(context.isPreview ? .preview : loadEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<VisualizerEntry>) -> Void) {
        let next = Calendar.current.date(byAdding: .minute, value: 5, to: Date())
            ?? Date().addingTimeInterval(300)
        completion(Timeline(entries: [loadEntry()], policy: .after(next)))
    }

    private func loadEntry() -> VisualizerEntry {
        guard let url = WidgetSnapshotStore.containerURL()?
                .appendingPathComponent(WidgetSnapshotStore.fileName) else {
            return VisualizerEntry(date: Date(), snapshot: nil)
        }
        return VisualizerEntry(date: Date(), snapshot: WidgetSnapshotStore.read(from: url))
    }
}

private struct RateBar: View {
    let label: String
    let percent: Int?

    private var color: Color {
        // Unified app-wide rate thresholds (mirrors OperationalStyle.usageSeverity):
        // <60 green · 60–80 yellow · 80–90 orange · ≥90 red.
        switch percent ?? 0 {
        case ..<60: return .green
        case 60..<80: return .yellow
        case 80..<90: return .orange
        default: return .red
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(color)
                        .frame(width: geo.size.width * CGFloat(min(max(percent ?? 0, 0), 100)) / 100)
                }
            }
            .frame(height: 5)
            Text(percent.map { "\($0)%" } ?? "—")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
    }
}

struct VisualizerWidgetEntryView: View {
    var entry: VisualizerProvider.Entry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "brain")
                    .font(.caption)
                    .foregroundStyle(.tint)
                Text("visualizer")
                    .font(.caption.weight(.semibold))
                Spacer()
            }

            if let snap = entry.snapshot {
                VStack(spacing: 5) {
                    RateBar(label: "5h", percent: snap.claudeFiveHourPercent)
                    RateBar(label: "wk", percent: snap.claudeWeeklyPercent)
                }
                Spacer(minLength: 0)
                operationalLine(snap)
            } else {
                Spacer()
                Text("No data yet — open the app.")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }

    @ViewBuilder
    private func operationalLine(_ snap: WidgetSnapshot) -> some View {
        let working = snap.activeClaudeSessions + snap.activeCodexSessions + (snap.activeHermesSessions ?? 0)
        let agents = snap.agentSessions ?? 0
        let live = snap.liveSessions ?? (working + agents)
        let free = max(0, live - working - agents)
        // Operational dot: blue=working, cyan=agents, green=free, gray=none.
        let dot: Color = working > 0 ? .blue : (agents > 0 ? .cyan : (live > 0 ? .green : .secondary))
        HStack(spacing: 4) {
            Circle().fill(dot).frame(width: 6, height: 6)
            Text(operationalSummary(working: working, agents: agents, free: free, live: live))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private func operationalSummary(working: Int, agents: Int, free: Int, live: Int) -> String {
        if live == 0 { return "no live sessions" }
        var parts: [String] = []
        if working > 0 { parts.append("\(working) working") }
        if agents > 0 { parts.append("\(agents) agents") }
        if free > 0 { parts.append("\(free) free") }
        return parts.isEmpty ? "\(live) live" : parts.joined(separator: " · ")
    }
}

struct VisualizerWidget: Widget {
    let kind = "VisualizerWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: VisualizerProvider()) { entry in
            VisualizerWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("visualizer")
        .description("Rate limits and active sessions at a glance.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
