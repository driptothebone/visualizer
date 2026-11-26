import SwiftUI
import ClaudeVisualizerCore

/// Keep the date on its own line so a long session title cannot squeeze it out.
struct ReportSessionLabelView: View {
    let label: UsageReportDashboard.SessionLabel
    let sourceAtMs: Int64?
    private var date: String { UsageReportDashboard.sessionDateLabel(label: label, sourceAtMs: sourceAtMs) }
    private var title: String { label.title.replacingOccurrences(of: " · " + date, with: "") }
    private var owner: String {
        (label.subtitle ?? "").replacingOccurrences(of: date, with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ·"))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 6) {
                Text(date).fixedSize(horizontal: true, vertical: false)
                if !owner.isEmpty { Text(owner).lineLimit(1).truncationMode(.middle) }
            }.font(.caption2).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
