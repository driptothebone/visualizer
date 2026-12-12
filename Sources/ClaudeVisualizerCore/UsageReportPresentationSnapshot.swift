import Foundation

/// Values that used to be merged and sorted on every SwiftUI render. Build this
/// beside the ledger read, then publish it with the matching model.
public struct UsageReportPresentationSnapshot: Sendable {
    public struct Table: Sendable {
        public let dimension: UsageReportDimension
        public let rows: [UsageReportDashboard.TableRow]
        public let labels: [String: UsageReportDashboard.SessionLabel]
        public let truncated: Bool
        public let byCost: Bool
        public let title: String
        public let summary: String?
    }

    public let summary: UsageReportDashboard.Summary
    public let delta: UsageReportDashboard.Delta?
    public let tables: [Table]
    public let allTables: [Table]
    public func visibleTables(includeArchived: Bool = false, archivedProfiles: Set<String> = UsageProfileArchive.load()) -> [Table] {
        Self.visible(allTables, includeArchived: includeArchived, archived: archivedProfiles)
    }
    private static func visible(_ tables: [Table], includeArchived: Bool, archived: Set<String>) -> [Table] {
        tables.compactMap { table in
            guard table.dimension == .profile && !includeArchived else { return table }
            let rows = table.rows.filter { !archived.contains(($0.key ?? "").lowercased()) }
            guard !rows.isEmpty else { return nil }
            return Table(dimension: table.dimension, rows: rows, labels: table.labels, truncated: table.truncated,
                         byCost: table.byCost, title: table.title, summary: nil)
        }
    }

    public init(
        model: UsageReportReadModel,
        details: UsageReportDetails?,
        previousSummary: UsageReportDashboard.Summary?,
        sessionLabels: [String: UsageReportDashboard.SessionLabel],
        machineLabels: [String: String],
        localMachineID: String
    ) {
        let summary = UsageReportDashboard.summary(model: model, details: details)
        self.summary = summary
        delta = UsageReportDashboard.delta(current: summary, previous: previousSummary)
        let allTables: [Table] = UsageReportsPresentation.orderedSections(model)
            .filter { UsageReportDetails.breakdownDimensions.contains($0.dimension) }
            .compactMap { ordered in
                let rows = UsageReportDashboard.tableRows(ordered.section)
                    .filter { $0.totals.totalTokens > 0 || $0.apiPrice.isPresent }
                    .filter { ordered.dimension != .profile || $0.key != nil }
                guard !rows.isEmpty else { return nil }
                let dimension = ordered.dimension
                let labels = Self.labels(
                    rows, dimension: dimension, details: details,
                    sessionLabels: model.sessionLabels.merging(sessionLabels) { _, live in live }, machineLabels: machineLabels,
                    localMachineID: localMachineID
                )
                let top = rows[0]
                let name = labels[top.id]?.title ?? top.coreLabel
                let share = top.share * 100
                let percent = share > 0 && share < 1 ? "<1%" : "\(Int(share.rounded()))%"
                let summary = rows.count == 1 ? name : "\(name) · \(percent)"
                return Table(
                    dimension: dimension, rows: rows, labels: labels,
                    truncated: ordered.section.truncated,
                    byCost: rows.contains { $0.apiPrice.isPresent },
                    title: UsageReportDashboard.tableTitle(dimension), summary: summary
                )
            }
        self.allTables = allTables
        self.tables = Self.visible(allTables, includeArchived: false, archived: UsageLedgerSettings.archived())
    }

    private static func labels(
        _ rows: [UsageReportDashboard.TableRow],
        dimension: UsageReportDimension,
        details: UsageReportDetails?,
        sessionLabels: [String: UsageReportDashboard.SessionLabel],
        machineLabels: [String: String],
        localMachineID: String
    ) -> [String: UsageReportDashboard.SessionLabel] {
        var labels: [String: UsageReportDashboard.SessionLabel] = [:]
        let profileNames = UsageReportDashboard.profileDisplayNames(rows.compactMap(\.key))
        for row in rows {
            guard let key = row.key else {
                labels[row.id] = .init(title: UsageReportDashboard.unattributedRowLabel(dimension), subtitle: nil)
                continue
            }
            switch dimension {
            case .childSession, .parentSession:
                let label = sessionLabels[key] ?? UsageReportDashboard.fallbackSessionLabel(
                    pseudonym: key, profile: details?.profileBySession[key],
                    harness: details?.harnessBySession[key]
                )
                labels[row.id] = UsageReportDashboard.datedSessionLabel(label, sourceAtMs: details?.sessionDates[key])
            case .machine:
                labels[row.id] = .init(title: machineLabels[key] ?? PeerMachineNaming.fallbackLabel,
                                       subtitle: key == localMachineID ? "this Mac" : nil)
            case .model:
                let short = ModelDisplayName.shortName(for: key)
                labels[row.id] = .init(title: short.isEmpty ? key : short, subtitle: nil)
            case .provider:
                labels[row.id] = .init(title: Self.providerName(key), subtitle: nil)
            case .profile:
                labels[row.id] = .init(title: profileNames[key] ?? UsageReportDashboard.profileDisplayName(key), subtitle: nil)
            case .project:
                labels[row.id] = .init(title: UsageProjectAssignments.projectLabel(key), subtitle: nil)
            case .harness:
                labels[row.id] = .init(title: UsageReportDashboard.harnessTitle(key), subtitle: nil)
            default:
                labels[row.id] = .init(title: key, subtitle: nil)
            }
        }
        if dimension == .model {
            var counts: [String: Int] = [:]
            for label in labels.values { counts[label.title, default: 0] += 1 }
            for row in rows where (counts[labels[row.id]?.title ?? ""] ?? 0) > 1 {
                if let key = row.key { labels[row.id] = .init(title: key, subtitle: nil) }
            }
        }
        return labels
    }

    private static func providerName(_ key: String) -> String {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let known = [
            "openai": "OpenAI", "openrouter": "OpenRouter", "kimi-code-plan-global": "Kimi",
            "zai-coding-plan": "GLM", "anthropic": "Anthropic", "deepseek": "DeepSeek",
            "nous-portal": "Nous Portal",
        ]
        if let name = known[normalized] { return name }
        return normalized.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}
