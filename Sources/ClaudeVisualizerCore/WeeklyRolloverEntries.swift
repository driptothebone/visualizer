import Foundation

/// The saved week at rollover (#143).
///
/// When a week ends, its archive and Markdown report keep an entry for every
/// session the week counted: the finished ones and the ones still running at
/// that moment. A running session's entry holds only the ended week's usage,
/// read with the week's end as its bound, so its usage after the boundary
/// counts in the new week only, where the session ends later (finalize reads
/// from the new week's start). The entry names the parent the live list uses,
/// so a subprocess child that finished during the week folds under it (#26).
///
/// The saved week's totals are its entries' sum (`savedWeek`): totals and
/// entries come from the same reads, so the entries never add up to more
/// than the week they are in. The ledger's fallback to a saved week rejects
/// a week whose entries add up to more tokens than its total, and gives no
/// project to any of its usage when they add up to more of anything else.
public enum WeeklyRolloverEntries {
    /// What the ended week saves: its entries and the totals they add up to.
    public struct SavedWeek: Equatable {
        public var entries: [SessionSummary]
        public var tokens: Int
        public var activeTime: TimeInterval
        public var cost: Double
        /// The entries' cache, tool, subagent and compaction totals, and the
        /// week's hook blocks (from the hook log: entries carry none).
        public var secondary: WeeklySecondaryMetrics

        public init(entries: [SessionSummary], tokens: Int, activeTime: TimeInterval, cost: Double,
                    secondary: WeeklySecondaryMetrics) {
            self.entries = entries
            self.tokens = tokens
            self.activeTime = activeTime
            self.cost = cost
            self.secondary = secondary
        }
    }

    /// The ended week as a lane with running sessions saves it (Claude Code
    /// and Codex): `endedWeek`'s entries, with totals that are their sum.
    /// `hookBlocks` is the week's count from the hook log.
    public static func savedWeek(closed: [SessionSummary], running: [SessionSummary],
                                 weekEnd: Date, hookBlocks: Int) -> SavedWeek {
        let entries = endedWeek(closed: closed, running: running, weekEnd: weekEnd)
        let totals = WeeklySummaryReconciliation.aggregateTotals(of: entries)
        return SavedWeek(
            entries: entries,
            tokens: totals.tokens,
            activeTime: totals.activeTime,
            cost: totals.cost,
            secondary: WeeklySecondaryMetrics(
                hookBlocks: hookBlocks,
                subagentsSpawned: totals.subagentsSpawned,
                cacheCreation: totals.cacheCreation,
                cacheRead: totals.cacheRead,
                compactions: totals.compactions,
                toolCounts: totals.toolCounts
            )
        )
    }

    /// The ended week's entries: every finished session's entry, then one for
    /// each running session that has none, in order, once each.
    ///
    /// A session that finished and was then resumed is in both lists. Its
    /// running entry reads the same transcript again over the whole ended
    /// week, so it holds the finished part and the work after the resume; it
    /// takes the finished entry's place (`resumed`). Adding both would count
    /// the finished part twice, and keeping the finished entry only would
    /// lose the resumed work. A session started at or after `weekEnd` (the
    /// computer slept through the boundary) was never part of the ended week
    /// and gets no entry there.
    public static func endedWeek(closed: [SessionSummary], running: [SessionSummary],
                                 weekEnd: Date) -> [SessionSummary] {
        var reads: [String: SessionSummary] = [:]
        for entry in running where reads[entry.id] == nil { reads[entry.id] = entry }
        var seen = Set<String>()
        var entries: [SessionSummary] = closed.map { finished in
            guard seen.insert(finished.id).inserted, let read = reads[finished.id] else { return finished }
            return resumed(finished: finished, read: read)
        }
        for entry in running where entry.startedAt < weekEnd && seen.insert(entry.id).inserted {
            entries.append(entry)
        }
        return entries
    }

    /// The entry of a session that finished during the week and was running
    /// again when it ended. `read` is its transcript read again over the
    /// ended week. When that holds more usage than the finished entry, it is
    /// the session's week (the finished part plus the resumed work), still
    /// running, with the finished entry's start and hook blocks kept. When it
    /// holds no more (nothing was added, or the transcript is no longer all
    /// there), the finished entry stays as it was saved.
    public static func resumed(finished: SessionSummary, read: SessionSummary) -> SessionSummary {
        guard read.tokens > finished.tokens else { return finished }
        var entry = read
        entry.startedAt = min(finished.startedAt, read.startedAt)
        entry.finishedAt = nil
        entry.hookBlocks = max(finished.hookBlocks, read.hookBlocks)
        if entry.hasNoDisplayName { entry.displayName = finished.displayName }
        if entry.subprocessParentId == nil { entry.subprocessParentId = finished.subprocessParentId }
        return entry
    }

    /// A running session's entry for the week that ended. `stats` is its
    /// transcript read over `[weekStart, weekEnd)` with the open turn closed
    /// at the bound; `subagents` its Task and Workflow agent transcripts over
    /// the same week. The fields match a finished session's entry, with no
    /// finish time.
    public static func runningEntry(
        id: String,
        displayName: String,
        startedAt: Date,
        stats: ConversationStats,
        subagents: ClaudeUsageTotals = .zero,
        workflowSpawned: Int = 0,
        peakContextUsed: Int?,
        peakContextTotal: Int?,
        subprocessParentId: String? = nil
    ) -> SessionSummary {
        SessionSummary(
            id: id,
            displayName: displayName,
            startedAt: startedAt,
            finishedAt: nil,
            tokens: stats.weeklyTokensConsumed + subagents.tokens,
            cost: stats.weeklyCostUSD + subagents.cost,
            activeTime: stats.weeklyActiveTime,
            cacheCreation: stats.weeklyCacheCreation + subagents.cacheCreation,
            cacheRead: stats.weeklyCacheRead + subagents.cacheRead,
            inputTokens: stats.weeklyInputTokens + subagents.inputTokens,
            hookBlocks: 0,
            subagentsSpawned: stats.weeklySubagentsSpawned + workflowSpawned,
            compactions: stats.weeklyCompactionCount,
            toolCounts: stats.weeklyToolCounts,
            turnCount: stats.turns.count,
            peakContextUsed: peakContextUsed,
            peakContextTotal: peakContextTotal,
            subprocessParentId: subprocessParentId
        )
    }
}
