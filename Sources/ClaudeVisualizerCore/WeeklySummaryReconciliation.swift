import Foundation

/// Pure closed-summary reconciliation shared by the scanner's three whole-file
/// refresh passes (Claude current-week reconcile, Codex current-week
/// reconcile, Codex archive backfill). Before this existed each site carried
/// its own copy of the summary rebuild and the "did anything material change"
/// predicate, and the copies had already drifted: the backfill's predicate
/// silently omitted `turnCount`/`peakContext*`, so an archive whose only
/// correction was one of those fields was never rewritten.
public enum WeeklySummaryReconciliation {

    /// The refreshed weekly numbers a whole-file re-parse produced for one
    /// summary. A dedicated value (rather than `ConversationStats` directly)
    /// keeps the regression runner able to exercise the rules without running
    /// a parser over a fixture transcript.
    public struct Refresh {
        public var tokens: Int
        public var cost: Double
        public var activeTime: TimeInterval
        public var cacheCreation: Int
        public var cacheRead: Int
        public var inputTokens: Int
        public var subagentsSpawned: Int
        public var compactions: Int
        public var toolCounts: [String: Int]
        public var turnCount: Int
        public var peakContextUsed: Int?
        public var peakContextTotal: Int?
        /// The subprocess parent the transcript names (#26), if any.
        public var subprocessParentId: String? = nil

        public init(
            tokens: Int,
            cost: Double,
            activeTime: TimeInterval,
            cacheCreation: Int,
            cacheRead: Int,
            inputTokens: Int,
            subagentsSpawned: Int,
            compactions: Int,
            toolCounts: [String: Int],
            turnCount: Int,
            peakContextUsed: Int?,
            peakContextTotal: Int?,
            subprocessParentId: String? = nil
        ) {
            self.tokens = tokens
            self.cost = cost
            self.activeTime = activeTime
            self.cacheCreation = cacheCreation
            self.cacheRead = cacheRead
            self.inputTokens = inputTokens
            self.subagentsSpawned = subagentsSpawned
            self.compactions = compactions
            self.toolCounts = toolCounts
            self.turnCount = turnCount
            self.peakContextUsed = peakContextUsed
            self.peakContextTotal = peakContextTotal
            self.subprocessParentId = subprocessParentId
        }

        /// The mapping every scanner site used, verbatim: week-filtered stats
        /// plus the latest usage's context peaks. `additionalSubagentsSpawned`
        /// carries the Claude path's workflow-agent count (F-035), which lives
        /// outside the transcript parser. `subagentUsage` carries the week
        /// usage of the session's Task/Workflow subagent transcripts (s127),
        /// which no main transcript contains.
        public init(
            stats: ConversationStats,
            additionalSubagentsSpawned: Int = 0,
            subagentUsage: ClaudeUsageTotals = .zero
        ) {
            self.init(
                tokens: stats.weeklyTokensConsumed + subagentUsage.tokens,
                cost: stats.weeklyCostUSD + subagentUsage.cost,
                activeTime: stats.weeklyActiveTime,
                cacheCreation: stats.weeklyCacheCreation + subagentUsage.cacheCreation,
                cacheRead: stats.weeklyCacheRead + subagentUsage.cacheRead,
                inputTokens: stats.weeklyInputTokens + subagentUsage.inputTokens,
                subagentsSpawned: stats.weeklySubagentsSpawned + additionalSubagentsSpawned,
                compactions: stats.weeklyCompactionCount,
                toolCounts: stats.weeklyToolCounts,
                turnCount: stats.turns.count,
                peakContextUsed: stats.usage?.contextWindowUsed,
                peakContextTotal: stats.usage?.contextWindowLimit,
                subprocessParentId: stats.subprocessParentSessionId
            )
        }
    }

    /// Apply a refresh to a stored summary by MUTATING A COPY — identity
    /// fields (`id`, `displayName`, `startedAt`, `finishedAt`) and fields the
    /// refresh does not carry (`modelTokens`, anything added later) survive
    /// untouched. `hookBlocks` is forced to 0 on every pass: hook blocks are
    /// counted once from the global hook log, never per summary row.
    /// Context peaks fall back to the stored values when the re-parse saw no
    /// usage (a rotated or truncated transcript must not erase a real peak).
    public static func reconciled(_ summary: SessionSummary, with refresh: Refresh) -> SessionSummary {
        var updated = summary
        updated.tokens = refresh.tokens
        updated.cost = refresh.cost
        updated.activeTime = refresh.activeTime
        updated.cacheCreation = refresh.cacheCreation
        updated.cacheRead = refresh.cacheRead
        updated.inputTokens = refresh.inputTokens
        updated.hookBlocks = 0
        updated.subagentsSpawned = refresh.subagentsSpawned
        updated.compactions = refresh.compactions
        updated.toolCounts = refresh.toolCounts
        updated.turnCount = refresh.turnCount
        updated.peakContextUsed = refresh.peakContextUsed ?? summary.peakContextUsed
        updated.peakContextTotal = refresh.peakContextTotal ?? summary.peakContextTotal
        // #26: a parent recorded at exit (the row the child was listed under)
        // wins; the transcript's parent fills in summaries stored before.
        updated.subprocessParentId = summary.subprocessParentId ?? refresh.subprocessParentId
        return updated
    }

    /// The single 13-field change predicate: exact integer/dictionary
    /// comparison, epsilon comparison for the two floating fields (cost
    /// accrues in fractional cents, active time in sub-second parser sums —
    /// byte-identical equality would flag every re-parse as a change).
    public static func differsMaterially(_ updated: SessionSummary, from previous: SessionSummary) -> Bool {
        updated.tokens != previous.tokens
            || abs(updated.cost - previous.cost) > 0.0001
            || abs(updated.activeTime - previous.activeTime) > 0.1
            || updated.cacheCreation != previous.cacheCreation
            || updated.cacheRead != previous.cacheRead
            || updated.inputTokens != previous.inputTokens
            || updated.subagentsSpawned != previous.subagentsSpawned
            || updated.compactions != previous.compactions
            || updated.turnCount != previous.turnCount
            || updated.toolCounts != previous.toolCounts
            || updated.peakContextUsed != previous.peakContextUsed
            || updated.peakContextTotal != previous.peakContextTotal
            || updated.subprocessParentId != previous.subprocessParentId
    }

    /// Totals recomputed from a reconciled summary list, for rewriting an
    /// archived week snapshot after its rows changed.
    public struct AggregateTotals: Equatable {
        public var tokens: Int
        public var activeTime: TimeInterval
        public var cost: Double
        public var subagentsSpawned: Int
        public var cacheCreation: Int
        public var cacheRead: Int
        public var compactions: Int
        public var toolCounts: [String: Int]
    }

    public static func aggregateTotals(of summaries: [SessionSummary]) -> AggregateTotals {
        AggregateTotals(
            tokens: summaries.reduce(0) { $0 + $1.tokens },
            activeTime: summaries.reduce(0) { $0 + $1.activeTime },
            cost: summaries.reduce(0) { $0 + $1.cost },
            subagentsSpawned: summaries.reduce(0) { $0 + ($1.subagentsSpawned ?? 0) },
            cacheCreation: summaries.reduce(0) { $0 + $1.cacheCreation },
            cacheRead: summaries.reduce(0) { $0 + $1.cacheRead },
            compactions: summaries.reduce(0) { $0 + $1.compactions },
            toolCounts: summaries.reduce(into: [String: Int]()) { result, summary in
                for (tool, count) in summary.toolCounts { result[tool, default: 0] += count }
            }
        )
    }
}
