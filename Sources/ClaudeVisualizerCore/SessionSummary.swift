import Foundation

/// Per-session snapshot stored for weekly report generation.
///
/// Fields are `var` deliberately: reconciliation passes update a summary by
/// mutating a COPY, never by field-by-field reconstruction — a reconstruction
/// silently drops any field added later (the s109 `SubagentInfo` lesson; see
/// `WeeklySummaryReconciliation.reconciled`).
public struct SessionSummary: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var displayName: String
    public var startedAt: Date
    public var finishedAt: Date?              // when session died (nil for live/legacy)
    public var tokens: Int
    public var cost: Double
    public var activeTime: TimeInterval
    public var cacheCreation: Int
    public var cacheRead: Int
    public var inputTokens: Int?
    public var hookBlocks: Int
    public var subagentsSpawned: Int? = nil
    public var compactions: Int
    public var toolCounts: [String: Int]
    public var turnCount: Int
    public var peakContextUsed: Int?
    public var peakContextTotal: Int?
    /// Hermes only: week-to-date token deltas attributed per model, so a
    /// delegating profile's per-child-model split survives into the archive.
    /// Optional with a default so older archive JSON keeps decoding.
    public var modelTokens: [String: Int]? = nil
    /// Claude Code only (#26): the session this one was started by as a
    /// subprocess. Weekly history lists it under that session's entry and does
    /// not count it as a session (`WeeklySubprocessChildren`). Set at exit to
    /// the row it was listed under, else the parent its transcript names.
    /// Optional so older JSON keeps decoding.
    public var subprocessParentId: String? = nil

    public init(
        id: String,
        displayName: String,
        startedAt: Date,
        finishedAt: Date?,
        tokens: Int,
        cost: Double,
        activeTime: TimeInterval,
        cacheCreation: Int,
        cacheRead: Int,
        inputTokens: Int?,
        hookBlocks: Int,
        subagentsSpawned: Int? = nil,
        compactions: Int,
        toolCounts: [String: Int],
        turnCount: Int,
        peakContextUsed: Int?,
        peakContextTotal: Int?,
        modelTokens: [String: Int]? = nil,
        subprocessParentId: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.tokens = tokens
        self.cost = cost
        self.activeTime = activeTime
        self.cacheCreation = cacheCreation
        self.cacheRead = cacheRead
        self.inputTokens = inputTokens
        self.hookBlocks = hookBlocks
        self.subagentsSpawned = subagentsSpawned
        self.compactions = compactions
        self.toolCounts = toolCounts
        self.turnCount = turnCount
        self.peakContextUsed = peakContextUsed
        self.peakContextTotal = peakContextTotal
        self.modelTokens = modelTokens
        self.subprocessParentId = subprocessParentId
    }
}

public extension SessionSummary {
    /// One Hermes profile's week bucket as a summary row. Shared by the live
    /// weekly browser and the scanner's week-rollover close-out so the archived
    /// row and the live row can never disagree about the mapping.
    init(
        hermesProfile profileName: String,
        week: HermesWeeklyLedger.ProfileWeek,
        weekStart: Date,
        peakContextUsed: Int? = nil,
        peakContextTotal: Int? = nil
    ) {
        self.init(
            id: "hermes-\(profileName)",
            displayName: week.displayName,
            startedAt: week.firstActivityAt ?? weekStart,
            finishedAt: nil,
            tokens: week.tokens,
            cost: week.estimatedCostUSD,
            activeTime: week.activeSeconds,
            cacheCreation: week.cacheWriteTokens,
            cacheRead: week.cacheReadTokens,
            inputTokens: week.inputTokens,
            hookBlocks: 0,
            subagentsSpawned: week.delegations,
            compactions: week.compactions,
            toolCounts: week.toolCounts,
            turnCount: week.turns ?? 0,
            peakContextUsed: peakContextUsed,
            peakContextTotal: peakContextTotal,
            modelTokens: week.modelTokens.isEmpty ? nil : week.modelTokens
        )
    }
}

// MARK: - Anomaly / velocity derived metrics

public extension SessionSummary {
    /// The name stored for a session that ended while the app was closed: only
    /// its usage is read back. The weekly list does not show such an entry.
    static let missingDisplayName = "unknown"

    var hasNoDisplayName: Bool { displayName == Self.missingDisplayName }

    var isSyntheticClaudeSdkTemporarySummary: Bool {
        ScannerDecisionRules.isSyntheticClaudeSdkTemporarySummary(
            turnCount: turnCount,
            activeTime: activeTime,
            toolCounts: toolCounts,
            hookBlocks: hookBlocks
        )
    }

    /// Peak context fill as a percentage (0-100), or nil if unknown
    var contextFillPercent: Int? {
        guard let used = peakContextUsed, let total = peakContextTotal, total > 0 else { return nil }
        return Int(Double(used) / Double(total) * 100)
    }

    /// True if context was filled high enough to flag as a notable load anomaly
    var isHighContextFill: Bool {
        guard let pct = contextFillPercent else { return false }
        return pct > 85
    }

    /// Share of all Claude input served from a read cache (0-100).
    var sessionCacheReadShare: Double {
        (CacheMetrics.readShare(
            uncachedInput: inputTokens ?? 0,
            cacheCreation: cacheCreation,
            cacheRead: cacheRead
        ) ?? 0) * 100
    }

    /// For Codex, cached_input_tokens as a share of total input tokens.
    var cachedInputShare: Double? {
        guard let inputTokens, inputTokens > 0 else { return nil }
        return Double(cacheRead) / Double(inputTokens) * 100
    }

    /// Tokens consumed per minute of active time
    var tokensPerMinute: Double? {
        guard activeTime > 30 else { return nil } // need at least 30s of data
        return Double(tokens) / (activeTime / 60.0)
    }

    /// API cost per minute of active time
    var costPerMinute: Double? {
        guard activeTime > 30 else { return nil }
        return cost / (activeTime / 60.0)
    }

    /// Average tokens per turn
    var tokensPerTurn: Int? {
        guard turnCount > 0 else { return nil }
        return tokens / turnCount
    }

    /// Average cost per turn
    var costPerTurn: Double? {
        guard turnCount > 0 else { return nil }
        return cost / Double(turnCount)
    }
}
