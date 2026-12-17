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
public enum WeeklyRolloverEntries {
    /// The ended week's entries: every finished session's entry, then one for
    /// each running session that has none yet. A session that finished and
    /// was resumed keeps its finished entry only, as in the running week (an
    /// id is closed once and the live list skips it): its transcript's week
    /// is already in that entry. A session started at or after `weekEnd` (the
    /// computer slept through the boundary) was never part of the ended week
    /// and gets no entry there.
    public static func endedWeek(closed: [SessionSummary], running: [SessionSummary],
                                 weekEnd: Date) -> [SessionSummary] {
        closed + keptRunning(closed: closed, running: running, weekEnd: weekEnd)
    }

    /// The running entries `endedWeek` keeps, in order. A lane whose week
    /// totals come from its own entries adds exactly these to its finished
    /// sessions' totals, so the saved week's entries add up to its totals.
    public static func keptRunning(closed: [SessionSummary], running: [SessionSummary],
                                   weekEnd: Date) -> [SessionSummary] {
        var seen = Set(closed.map(\.id))
        return running.filter { $0.startedAt < weekEnd && seen.insert($0.id).inserted }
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
