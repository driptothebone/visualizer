import Foundation

/// Pure markdown weekly-report generation (F-097 item 3). The accumulator's
/// `writeWeeklyReport` mixed this ~150-line provider-branching string builder
/// with the file IO, which left the report content untestable — it only runs
/// once a week, at rollover, on real data. The accumulator now only writes
/// what this returns.
public enum WeeklyReportBuilder {

    public static func fileName(weekStart: Date) -> String {
        let identifier = WeeklyCalendar.weekIdentifier(for: weekStart)
        return "\(identifier.year)-W\(String(format: "%02d", identifier.week)).md"
    }

    public static func markdown(
        provider: SessionProvider,
        weekStart: Date,
        tokens: Int,
        activeTime: TimeInterval,
        cost: Double,
        totalSessionCount: Int,
        peakConcurrentSessions: Int,
        totalHookBlocks: Int,
        totalSubagentsSpawned: Int,
        totalCompactions: Int,
        totalCacheCreation: Int,
        totalCacheRead: Int,
        toolCountsAggregate: [String: Int],
        summaries unsortedSummaries: [SessionSummary]
    ) -> String {
        let calendar = WeeklyCalendar.isoCalendar()
        let weekIdentifier = WeeklyCalendar.weekIdentifier(for: weekStart)
        let weekNumber = weekIdentifier.week
        let year = weekIdentifier.year

        let endDate = calendar.date(byAdding: .day, value: 6, to: weekStart) ?? weekStart
        let dateFmt = DateFormatter()
        dateFmt.dateFormat = "MMM d"
        let startStr = dateFmt.string(from: weekStart)
        let endStr = dateFmt.string(from: endDate)

        let inputTotal = unsortedSummaries.compactMap(\.inputTokens).reduce(0, +)
        let cacheHitRatio = (CacheMetrics.readShare(
            uncachedInput: inputTotal,
            cacheCreation: totalCacheCreation,
            cacheRead: totalCacheRead
        ) ?? 0) * 100
        let costLabel = provider == .claude ? "API cost" : "Est. cost"
        let cacheSection: String
        if provider == .claude {
            cacheSection = """

            ## Cache Performance
            - Cache creation: \(formatTokens(totalCacheCreation)) tokens
            - Cache read: \(formatTokens(totalCacheRead)) tokens
            - Cache read share: \(String(format: "%.1f%%", cacheHitRatio))
            """
        } else {
            let cachedInputShare = inputTotal > 0 ? Double(totalCacheRead) / Double(inputTotal) * 100 : 0
            let note: String
            switch provider {
            case .hermes:
                note = "Hermes usage is read from profile databases; costs are API-equivalent estimates (subscription billing is separate)."
            case .opencode:
                note = "OpenCode usage is read from its local SQLite session store; costs are the estimates OpenCode itself records."
            default:
                note = "Codex exposes cached input, but not separate cache creation/write tokens."
            }
            cacheSection = """

            ## Cached Input
            - Cached input: \(formatTokens(totalCacheRead)) tokens
            - Cached input share: \(inputTotal > 0 ? String(format: "%.1f%%", cachedInputShare) : "unknown")
            - Note: \(note)
            """
        }

        let toolLines = toolCountsAggregate
            .sorted(by: { $0.value > $1.value })
            .map { "| \($0.key) | \($0.value) |" }
            .joined(separator: "\n")

        var content = """
        # Week \(weekNumber) — \(startStr)–\(endStr), \(year)

        ## Summary
        - **Sessions**: \(totalSessionCount) total (peak: \(peakConcurrentSessions) concurrent)
        - **Tokens consumed**: \(formatTokens(tokens))
        - **Active time**: \(formatDuration(activeTime))
        - **\(costLabel)**: \(formatCost(cost))
        - **Hook blocks**: \(totalHookBlocks)
        - **Subagents spawned**: \(totalSubagentsSpawned)
        - **Compactions**: \(totalCompactions)

        \(cacheSection)

        ## Tool Usage
        | Tool | Calls |
        |------|-------|
        \(toolLines)
        """

        // Per-session breakdown
        let summaries = unsortedSummaries.sorted {
            if $0.cost != $1.cost { return $0.cost > $1.cost }
            if $0.tokens != $1.tokens { return $0.tokens > $1.tokens }
            return $0.activeTime > $1.activeTime
        }
        if !summaries.isEmpty {
            let timeFmt = DateFormatter()
            timeFmt.dateFormat = "EEE HH:mm"

            content += "\n\n"
            content += provider == .claude ? "## Sessions (by cost)\n" : "## Sessions\n"
            let cacheHeader = provider == .claude ? "Cache Read Share" : "Cached Input Share"
            content += "| # | Project | Start | Active Time | Tokens | Cost | Hooks | \(cacheHeader) | Compactions |\n"
            content += "|---|---------|-------|-------------|--------|------|-------|-----------|-------------|\n"

            for (idx, s) in summaries.enumerated() {
                let startTime = timeFmt.string(from: s.startedAt)
                let dur = formatDuration(s.activeTime)
                let tok = formatTokens(s.tokens)
                let c = formatCost(s.cost)
                let cRatio: String
                if provider == .claude {
                    let ratio = CacheMetrics.readShare(
                        uncachedInput: s.inputTokens ?? 0,
                        cacheCreation: s.cacheCreation,
                        cacheRead: s.cacheRead
                    )
                    cRatio = ratio.map { String(format: "%.0f%%", $0 * 100) } ?? "—"
                } else if let share = s.cachedInputShare {
                    cRatio = String(format: "%.0f%%", share)
                } else {
                    cRatio = "—"
                }
                content += "| \(idx + 1) | \(s.displayName) | \(startTime) | \(dur) | \(tok) | \(c) | \(s.hookBlocks) | \(cRatio) | \(s.compactions) |\n"
            }

            // Top session details (top 5 by cost)
            let topN = summaries.prefix(5)
            content += "\n## Top Session Details\n"

            for s in topN {
                content += "\n### \(s.displayName) — \(formatCost(s.cost))\n"
                let timeFmt2 = DateFormatter()
                timeFmt2.dateFormat = "EEE MMM d, HH:mm"
                content += "- **Started**: \(timeFmt2.string(from: s.startedAt))\n"
                content += "- **Active time**: \(formatDuration(s.activeTime))\n"
                content += "- **Tokens**: \(formatTokens(s.tokens))\n"

                if let peak = s.peakContextUsed, let total = s.peakContextTotal, total > 0 {
                    let pct = Int(Double(peak) / Double(total) * 100)
                    content += "- **Context fill**: \(formatTokens(peak)) / \(formatTokens(total)) (\(pct)%)\n"
                }

                content += "- **Turns**: \(s.turnCount)\n"
                if provider == .claude {
                    content += "- **Cache**: \(formatTokens(s.cacheCreation)) created, \(formatTokens(s.cacheRead)) read\n"
                } else {
                    let share = s.cachedInputShare.map { String(format: "%.1f%%", $0) } ?? "unknown"
                    content += "- **Cached input**: \(formatTokens(s.cacheRead)) tokens (\(share) of input)\n"
                }

                if s.hookBlocks > 0 {
                    content += "- **Hook blocks**: \(s.hookBlocks)\n"
                }
                if s.compactions > 0 {
                    content += "- **Compactions**: \(s.compactions)\n"
                }

                if !s.toolCounts.isEmpty {
                    let topTools = s.toolCounts.sorted { $0.value > $1.value }.prefix(8)
                    content += "- **Top tools**: " + topTools.map { "\($0.key) (\($0.value))" }.joined(separator: ", ") + "\n"
                }

                if let modelTokens = s.modelTokens, !modelTokens.isEmpty {
                    let models = modelTokens.sorted { $0.value > $1.value }
                    content += "- **Models**: " + models.map { "\($0.key) (\(formatTokens($0.value)))" }.joined(separator: ", ") + "\n"
                }
            }
        }

        content += "\n---\n*Generated by visualizer*\n"
        return content
    }

    private static func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.0fK", Double(count) / 1_000) }
        return "\(count)"
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }

    private static func formatCost(_ cost: Double) -> String {
        String(format: "$%.2f", cost)
    }
}
