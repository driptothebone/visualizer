import Foundation
import ClaudeVisualizerCore

// SessionSummary (and its Hermes-profile init + anomaly/velocity extensions)
// moved to ClaudeVisualizerCore (F-097 item 1) so the regression runner can
// reach WeeklySummaryReconciliation. The app-local name survives via
// CoreAliases.swift.

/// Persists weekly stats across session deaths.
/// Tracks contributions from closed sessions so totals survive restarts.
/// Resets at the start of each calendar week (Monday 00:00 local time).
struct WeeklyAccumulator: Codable, Equatable {
    var provider: SessionProvider = .claude
    var weekStart: Date
    var closedTokens: Int
    var closedActiveTime: TimeInterval
    var closedCost: Double
    var closedSessionIds: Set<String>

    // Enhanced weekly stats
    var totalSessionCount: Int
    var peakConcurrentSessions: Int
    var totalHookBlocks: Int
    var totalSubagentsSpawned: Int
    var totalCacheCreation: Int
    var totalCacheRead: Int
    var totalCompactions: Int
    var toolCountsAggregate: [String: Int]

    // Frozen tool counts from dead sessions (optional for backward compat)
    var closedToolCounts: [String: Int]?

    // Per-session summaries (optional for backward compat with older JSON)
    var closedSessionSummaries: [SessionSummary]?

    // Previous week snapshot (for "last week" display)
    var previousWeekTokens: Int
    var previousWeekActiveTime: TimeInterval
    var previousWeekCost: Double
    var previousWeekStart: Date?

    // Codex-only migration marker for expensive archive repair passes.
    var codexArchiveBackfillVersion: Int? = nil

    private enum CodingKeys: String, CodingKey {
        case weekStart
        case closedTokens
        case closedActiveTime
        case closedCost
        case closedSessionIds
        case totalSessionCount
        case peakConcurrentSessions
        case totalHookBlocks
        case totalSubagentsSpawned
        case totalCacheCreation
        case totalCacheRead
        case totalCompactions
        case toolCountsAggregate
        case closedToolCounts
        case closedSessionSummaries
        case previousWeekTokens
        case previousWeekActiveTime
        case previousWeekCost
        case previousWeekStart
        case codexArchiveBackfillVersion
    }

    // Provider paths are exhaustive switches, never claude-vs-else binaries: a
    // binary here silently lands a third provider's lane in the CODEX files.
    private var filePath: String {
        Self.statsFilePath(provider: provider)
    }

    private var reportsDir: String {
        Self.reportsDirPath(provider: provider)
    }

    static func statsFilePath(provider: SessionProvider) -> String {
        let dir = VisualizerPaths.liveDirectory.path
        switch provider {
        case .claude: return "\(dir)/weekly-stats.json"
        case .codex: return "\(dir)/codex-weekly-stats.json"
        case .hermes: return "\(dir)/hermes-weekly-stats.json"
        case .opencode: return "\(dir)/opencode-weekly-stats.json"
        case .antigravity: return "\(dir)/antigravity-weekly-stats.json"
        }
    }

    nonisolated static func reportsDirPath(provider: SessionProvider) -> String {
        let dir = VisualizerPaths.liveDirectory.path
        switch provider {
        case .claude: return "\(dir)/weekly-reports"
        case .codex: return "\(dir)/codex-weekly-reports"
        case .hermes: return "\(dir)/hermes-weekly-reports"
        case .opencode: return "\(dir)/opencode-weekly-reports"
        case .antigravity: return "\(dir)/antigravity-weekly-reports"
        }
    }

    /// Start of the current calendar week (Monday 00:00 local time)
    static func currentWeekStart() -> Date {
        WeeklyCalendar.mondayWeekStart()
    }

    static func load(provider: SessionProvider = .claude) -> WeeklyAccumulator {
        let path = statsFilePath(provider: provider)

        guard let data = FileManager.default.contents(atPath: path),
              var acc = try? JSONDecoder().decode(WeeklyAccumulator.self, from: data) else {
            return WeeklyAccumulator(
                provider: provider,
                weekStart: currentWeekStart(),
                closedTokens: 0,
                closedActiveTime: 0,
                closedCost: 0,
                closedSessionIds: [],
                totalSessionCount: 0,
                peakConcurrentSessions: 0,
                totalHookBlocks: 0,
                totalSubagentsSpawned: 0,
                totalCacheCreation: 0,
                totalCacheRead: 0,
                totalCompactions: 0,
                toolCountsAggregate: [:],
                closedSessionSummaries: [],
                previousWeekTokens: 0,
                previousWeekActiveTime: 0,
                previousWeekCost: 0,
                previousWeekStart: nil
            )
        }
        acc.provider = provider
        acc.weekStart = WeeklyCalendar.normalizeStoredWeekStart(acc.weekStart)
        if provider == .claude {
            acc.removeSyntheticClaudeSdkTemporarySummaries()
        }
        return acc
    }

    /// True once the calendar week this accumulator holds has ended: the next
    /// `rollOverIfNeeded` or `resetIfNeeded` saves it and starts the new week.
    var weekHasEnded: Bool {
        weekStart < Self.currentWeekStart()
    }

    /// Claude Code and Codex (#143): save the ended week and start the new
    /// one. `runningSessionSummaries` has an entry for each session still
    /// running, read over the ended week only. The saved week's totals are its
    /// entries' sum, so they are that week's own and match its entries: never
    /// the ledger's totals, which may already be the new week's, and never
    /// cache or tool totals from an earlier scan's reads.
    mutating func rollOverIfNeeded(runningSessionSummaries: [SessionSummary]) {
        let currentStart = Self.currentWeekStart()
        guard weekStart < currentStart else { return }
        let saved = WeeklyRolloverEntries.savedWeek(
            closed: closedSessionSummaries ?? [],
            running: runningSessionSummaries,
            weekEnd: currentStart,
            hookBlocks: totalHookBlocks
        )
        saveEndedWeek(saved, newWeekStart: currentStart)
    }

    /// Hermes and OpenCode: reset if we've crossed into a new week. Pass
    /// current totals (accumulator + live sessions) so they can be saved as
    /// previous week. These lanes close every live row before they call this.
    mutating func resetIfNeeded(currentTotalTokens: Int, currentTotalActiveTime: TimeInterval, currentTotalCost: Double) {
        let currentStart = Self.currentWeekStart()
        guard weekStart < currentStart else { return }
        let saved = WeeklyRolloverEntries.SavedWeek(
            entries: closedSessionSummaries ?? [],
            tokens: currentTotalTokens,
            activeTime: currentTotalActiveTime,
            cost: currentTotalCost,
            secondary: WeeklySecondaryMetrics(
                hookBlocks: totalHookBlocks,
                subagentsSpawned: totalSubagentsSpawned,
                cacheCreation: totalCacheCreation,
                cacheRead: totalCacheRead,
                compactions: totalCompactions,
                toolCounts: toolCountsAggregate
            )
        )
        saveEndedWeek(saved, newWeekStart: currentStart)
    }

    private mutating func saveEndedWeek(_ saved: WeeklyRolloverEntries.SavedWeek, newWeekStart currentStart: Date) {
        // Snapshot the saved totals as previous week
        previousWeekTokens = saved.tokens
        previousWeekActiveTime = saved.activeTime
        previousWeekCost = saved.cost
        previousWeekStart = weekStart

        // Write markdown receipt + JSON archive
        writeWeeklyReport(start: weekStart, saved: saved)
        writeWeeklyArchive(start: weekStart, saved: saved)

        // Reset for new week
        weekStart = currentStart
        closedTokens = 0
        closedActiveTime = 0
        closedCost = 0
        closedSessionIds = []
        totalSessionCount = 0
        peakConcurrentSessions = 0
        totalHookBlocks = 0
        totalSubagentsSpawned = 0
        totalCacheCreation = 0
        totalCacheRead = 0
        totalCompactions = 0
        toolCountsAggregate = [:]
        closedToolCounts = [:]
        closedSessionSummaries = []
    }

    /// Update live stats from current scan cycle. `sessionTotal`, when given,
    /// is the week's session count worked out by the caller (Claude, #26:
    /// subprocess children are not sessions); otherwise the count is the
    /// closed sessions plus the live ones, never going down.
    mutating func updateLiveStats(
        sessionCount: Int,
        sessionTotal: Int? = nil,
        hookBlocks: Int,
        subagentCount: Int,
        cacheCreation: Int,
        cacheRead: Int,
        compactions: Int,
        toolCounts: [String: Int]
    ) {
        totalSessionCount = sessionTotal ?? max(totalSessionCount, closedSessionIds.count + sessionCount)
        peakConcurrentSessions = max(peakConcurrentSessions, sessionCount)
        let closedMetrics = (closedSessionSummaries ?? []).map {
            WeeklySecondaryMetrics(
                subagentsSpawned: $0.subagentsSpawned ?? 0,
                cacheCreation: $0.cacheCreation,
                cacheRead: $0.cacheRead,
                compactions: $0.compactions,
                toolCounts: $0.toolCounts
            )
        }
        let totals = WeeklyMetricRules.totals(
            closed: closedMetrics,
            live: [
                WeeklySecondaryMetrics(
                    subagentsSpawned: subagentCount,
                    cacheCreation: cacheCreation,
                    cacheRead: cacheRead,
                    compactions: compactions,
                    toolCounts: toolCounts
                )
            ],
            authoritativeHookBlocks: hookBlocks
        )
        totalHookBlocks = totals.hookBlocks
        totalSubagentsSpawned = totals.subagentsSpawned
        totalCacheCreation = totals.cacheCreation
        totalCacheRead = totals.cacheRead
        totalCompactions = totals.compactions
        toolCountsAggregate = totals.toolCounts
    }

    /// Record a session's full summary when it dies
    mutating func addClosedSession(_ summary: SessionSummary) {
        guard !closedSessionIds.contains(summary.id) else { return }
        closedSessionIds.insert(summary.id)
        closedTokens += summary.tokens
        closedActiveTime += summary.activeTime
        closedCost += summary.cost
        if closedSessionSummaries == nil { closedSessionSummaries = [] }
        closedSessionSummaries?.append(summary)
        // Accumulate dead session tool counts for accurate weekly totals
        var toolCounts = closedToolCounts ?? [:]
        for (tool, count) in summary.toolCounts {
            toolCounts[tool, default: 0] += count
        }
        closedToolCounts = toolCounts
    }

    /// Convenience for bootstrap/legacy call sites without full session data
    mutating func addClosedSession(id: String, tokens: Int, activeTime: TimeInterval, cost: Double,
                                   subprocessParentId: String? = nil) {
        let summary = SessionSummary(
            id: id, displayName: SessionSummary.missingDisplayName, startedAt: Date(), finishedAt: nil,
            tokens: tokens, cost: cost, activeTime: activeTime,
            cacheCreation: 0, cacheRead: 0, inputTokens: nil, hookBlocks: 0, compactions: 0,
            toolCounts: [:], turnCount: 0, peakContextUsed: nil, peakContextTotal: nil,
            subprocessParentId: subprocessParentId
        )
        addClosedSession(summary)
    }

    mutating func replaceClosedSessionSummaries(_ summaries: [SessionSummary]) {
        closedSessionSummaries = summaries
        closedSessionIds = Set(summaries.map(\.id))
        // Same Core aggregation the archive backfill rewrites with — the
        // closed totals must be derived from the rows one way only (F-097).
        let totals = WeeklySummaryReconciliation.aggregateTotals(of: summaries)
        closedTokens = totals.tokens
        closedActiveTime = totals.activeTime
        closedCost = totals.cost
        closedToolCounts = totals.toolCounts
    }

    mutating func removeSyntheticClaudeSdkTemporarySummaries() {
        guard let summaries = closedSessionSummaries else { return }
        let filtered = summaries.filter { !$0.isSyntheticClaudeSdkTemporarySummary }
        guard filtered.count != summaries.count else { return }
        replaceClosedSessionSummaries(filtered)
    }

    /// True when the file now holds this value: it already did, or the write
    /// succeeded (#134: the scanner then skips re-checking an unchanged week).
    @discardableResult
    func save() -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        guard let data = try? encoder.encode(self) else { return false }
        let destination = URL(fileURLWithPath: filePath)
        if let existingData = try? Data(contentsOf: destination),
           var existing = try? JSONDecoder().decode(WeeklyAccumulator.self, from: existingData) {
            // `provider` predates persistence and is intentionally absent from
            // CodingKeys; restore it before semantic comparison.
            existing.provider = provider
            if existing == self { return true }
        }
        // Atomic write so a SIGKILL / panic / OOM mid-save can't tear the
        // file and lose the user's week-to-date totals. The non-atomic
        // `FileManager.createFile(atPath:contents:)` was called every 3s
        // from both providers' full scans, which made the failure window
        // continuous rather than per-rollover.
        return (try? SecureAtomicFileWriter.write(data, to: destination, createPrivateParent: true)) != nil
    }

    // MARK: - Weekly Archive (JSON)

    /// Write a JSON snapshot of the completed week for the in-app browser
    private func writeWeeklyArchive(start: Date, saved: WeeklyRolloverEntries.SavedWeek) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: reportsDir) {
            try? SecureAtomicFileWriter.ensurePrivateDirectory(at: URL(fileURLWithPath: reportsDir))
        }

        let snapshot = WeeklySnapshot(
            weekId: WeeklySnapshot.weekId(for: start),
            weekStart: start,
            totalTokens: saved.tokens,
            totalActiveTime: saved.activeTime,
            totalCost: saved.cost,
            totalSessionCount: totalSessionCount,
            peakConcurrentSessions: peakConcurrentSessions,
            totalHookBlocks: saved.secondary.hookBlocks,
            totalSubagentsSpawned: saved.secondary.subagentsSpawned,
            totalCacheCreation: saved.secondary.cacheCreation,
            totalCacheRead: saved.secondary.cacheRead,
            totalCompactions: saved.secondary.compactions,
            toolCountsAggregate: saved.secondary.toolCounts,
            // Every session's own entry, subprocess children included (#26),
            // and the sessions still running at rollover (#143): the ledger
            // and the importers read them. Only display folds.
            sessionSummaries: saved.entries,
            previousWeekTokens: nil,
            previousWeekActiveTime: nil,
            previousWeekCost: nil,
            // This build counts each response once and its ledger reads the
            // transcripts itself: the ledger keeps this week as a fallback
            // only, never in place of the transcripts and never corrected.
            writtenAlongsideTranscriptLedger: true
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }

        let weekId = WeeklySnapshot.weekId(for: start)
        let filePath = "\(reportsDir)/\(weekId).json"
        try? SecureAtomicFileWriter.write(data, to: URL(fileURLWithPath: filePath))
    }

    // MARK: - Weekly Report (Markdown)

    /// Write a comprehensive markdown report for a completed week. Content is
    /// built by the pure Core `WeeklyReportBuilder` (F-097 item 3) — this
    /// method only owns the file IO.
    private func writeWeeklyReport(start: Date, saved: WeeklyRolloverEntries.SavedWeek) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: reportsDir) {
            try? SecureAtomicFileWriter.ensurePrivateDirectory(at: URL(fileURLWithPath: reportsDir))
        }

        let content = WeeklyReportBuilder.markdown(
            provider: provider,
            weekStart: start,
            tokens: saved.tokens,
            activeTime: saved.activeTime,
            cost: saved.cost,
            totalSessionCount: totalSessionCount,
            peakConcurrentSessions: peakConcurrentSessions,
            totalHookBlocks: saved.secondary.hookBlocks,
            totalSubagentsSpawned: saved.secondary.subagentsSpawned,
            totalCompactions: saved.secondary.compactions,
            totalCacheCreation: saved.secondary.cacheCreation,
            totalCacheRead: saved.secondary.cacheRead,
            toolCountsAggregate: saved.secondary.toolCounts,
            summaries: WeeklySubprocessChildren.folded(saved.entries)
        )

        let filePath = "\(reportsDir)/\(WeeklyReportBuilder.fileName(weekStart: start))"
        if let data = content.data(using: .utf8) {
            try? SecureAtomicFileWriter.write(data, to: URL(fileURLWithPath: filePath))
        }
    }
}
