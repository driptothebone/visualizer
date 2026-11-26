import SwiftUI
import ClaudeVisualizerCore

struct ProfileSubagentHistoryView: View {
    let entries: [UsageReportDetails.Subagent]
    /// The list hit the read limit: counts and totals are lower bounds.
    let isIncomplete: Bool
    @State private var showAll = false
    init(entries: [UsageReportDetails.Subagent], isIncomplete: Bool = false, showAll: Bool = false) {
        self.entries = entries; self.isIncomplete = isIncomplete; self._showAll = State(initialValue: showAll)
    }
    private var totals: UsageReportTotals { entries.reduce(.zero) { $0.adding($1.totals) } }
    private var models: String {
        Array(Set(entries.flatMap(\.models).compactMap(\.key))).sorted().map { ModelDisplayName.shortName(for: $0) }.joined(separator: ", ")
    }
    private func price(_ totals: UsageReportTotals) -> String {
        let value = UsageReportDashboard.apiPrice(totals)
        return value.isPresent ? String(format: "$%.2f", Double(value.microUSD) / 1_000_000) : "—"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Sub-agents").font(.caption.weight(.semibold))
            Text("\(entries.count)\(isIncomplete ? "+" : "") · \(usageReportShortCount(totals.totalTokens))\(isIncomplete ? "+" : "") tokens · \(price(totals)) at API prices")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !models.isEmpty { Text(models).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            ForEach(showAll ? entries : Array(entries.prefix(10))) { entry in
                VStack(alignment: .leading, spacing: 1) {
                    let date = entry.startedAtMs.map { UsageReportDashboard.startLabel(Date(timeIntervalSince1970: Double($0) / 1000)) } ?? "Date unavailable"
                    Text("Sub-agent · " + date).font(.caption2)
                    Text(usageReportShortCount(entry.totals.totalTokens) + " tokens · " + price(entry.totals) + " · " + entry.models.compactMap(\.key).map { ModelDisplayName.shortName(for: $0) }.joined(separator: ", "))
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 2)
            }
            if entries.count > 10 {
                Button(showAll ? "Show less" : "Show all (\(entries.count))") { showAll.toggle() }.buttonStyle(.plain).font(.caption2).foregroundStyle(.blue)
            }
        }.padding(.top, 5)
    }
}
