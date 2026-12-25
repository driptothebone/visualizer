import Foundation
import ClaudeVisualizerCore

/// Uniform model representing one week of data — either live (current week) or archived (past week).
/// The in-app weekly browser and JSON archive both consume this type.
nonisolated struct WeeklySnapshot: Codable, Identifiable {
    var id: String { weekId }
    let weekId: String                    // "2026-W14"
    let weekStart: Date

    // Aggregate stats
    let totalTokens: Int
    let totalActiveTime: TimeInterval
    let totalCost: Double
    let totalSessionCount: Int
    let peakConcurrentSessions: Int
    let totalHookBlocks: Int
    let totalSubagentsSpawned: Int
    let totalCacheCreation: Int
    let totalCacheRead: Int
    let totalCompactions: Int
    let toolCountsAggregate: [String: Int]

    // Per-session detail: every session's own entry. Subprocess children are
    // folded only for display (`sessionsSortedByCost`, #26).
    let sessionSummaries: [SessionSummary]

    // Previous week comparison (only meaningful for current week)
    let previousWeekTokens: Int?
    let previousWeekActiveTime: TimeInterval?
    let previousWeekCost: Double?

    /// Availability of `totalCost`. `false` means the ledger could not price every
    /// fact, so the number is a partial subtotal and must read as unavailable.
    /// `nil` is "no evidence" (every archive written before this field): the
    /// stored number is shown as before and never relabelled.
    var totalCostIsKnown: Bool? = nil

    /// Provenance of a saved week (#143). `true`: written at rollover by a
    /// build that counts each response once (Claude Code by `message.id`) and
    /// whose usage ledger reads the same transcripts itself. `nil` on every
    /// archive written before this field: those may hold the old per-line
    /// count. Core reads this key from the file's own bytes
    /// (`CLILedgerLegacyWeeks.isWrittenAlongsideTranscriptLedger`).
    var writtenAlongsideTranscriptLedger: Bool? = nil

    /// What checking this saved Claude Code week against the usage ledger
    /// decided (#234, Core `SavedWeekLedgerCheck`): `"ledger"` when its
    /// tokens, cost and session count are the ledger's for that week,
    /// `"unknown"` when its usage was not saved and the ledger does not hold
    /// it. `nil`: not checked, or nothing to check.
    var ledgerCheck: String? = nil

    /// The amount a surface may show, or nil when the cost is known to be unavailable.
    var knownTotalCost: Double? { totalCostIsKnown == false ? nil : totalCost }

    // MARK: - Computed Properties

    var weekEnd: Date {
        Calendar.current.date(byAdding: .day, value: 6, to: weekStart) ?? weekStart
    }

    var cacheHitRatio: Double {
        let input = sessionSummaries.compactMap(\.inputTokens).reduce(0, +)
        let ratio: Double?
        if totalCacheCreation > 0 {
            ratio = CacheMetrics.readShare(
                uncachedInput: input,
                cacheCreation: totalCacheCreation,
                cacheRead: totalCacheRead
            )
        } else {
            ratio = CacheMetrics.cachedInputShare(totalInput: input, cachedInput: totalCacheRead)
        }
        return (ratio ?? 0) * 100
    }

    /// The entries to show: a finished subprocess child is under its parent's
    /// entry (#26), in the running week and in archived ones.
    var sessionsSortedByCost: [SessionSummary] {
        WeeklySubprocessChildren.folded(sessionSummaries).sorted {
            if $0.cost != $1.cost { return $0.cost > $1.cost }
            if $0.tokens != $1.tokens { return $0.tokens > $1.tokens }
            return $0.activeTime > $1.activeTime
        }
    }

    var topTools: [(tool: String, count: Int)] {
        toolCountsAggregate
            .sorted { $0.value > $1.value }
            .map { (tool: $0.key, count: $0.value) }
    }

    var medianSessionCost: Double {
        let costs = sessionSummaries.map(\.cost).sorted()
        guard !costs.isEmpty else { return 0 }
        let mid = costs.count / 2
        return costs.count % 2 == 0 ? (costs[mid - 1] + costs[mid]) / 2 : costs[mid]
    }

    // MARK: - Week ID Helper

    static func weekId(for date: Date) -> String {
        WeeklyCalendar.weekId(for: date)
    }

    // MARK: - Factory: Live (current week from scanner)

    @MainActor
    static func fromLive(scanner: SessionScanner) -> WeeklySnapshot {
        fromLive(scanner: scanner, provider: .claude)
    }

    @MainActor
    static func fromLive(scanner: SessionScanner, provider: SessionProvider) -> WeeklySnapshot {
        if provider == .antigravity {
            // Issue #11: this Mac has no Antigravity lane of its own (its rows
            // arrive from another machine), so its week is empty here and its
            // cost is unknown, never a $0 reading or another lane's numbers.
            let start = WeeklyAccumulator.currentWeekStart()
            return WeeklySnapshot(
                weekId: weekId(for: start), weekStart: start,
                totalTokens: 0, totalActiveTime: 0, totalCost: 0, totalSessionCount: 0,
                peakConcurrentSessions: 0, totalHookBlocks: 0, totalSubagentsSpawned: 0,
                totalCacheCreation: 0, totalCacheRead: 0, totalCompactions: 0,
                toolCountsAggregate: [:], sessionSummaries: [],
                previousWeekTokens: nil, previousWeekActiveTime: nil, previousWeekCost: nil,
                totalCostIsKnown: false
            )
        }
        if provider == .hermes {
            let acc = scanner.hermesWeeklyAccumulator
            let ledger = scanner.hermesWeeklyLedger
            // Live rows come from the LEDGER, not the published sessions: a
            // profile that left the roster mid-week keeps its bucket here but
            // has no session row. Live sessions only enrich peak context.
            let liveByProfile = Dictionary(grouping: scanner.hermesSessions, by: { $0.hermesProfileName ?? "" })
            let summaries = ledger.profiles.map { profileName, week in
                let candidates = liveByProfile[profileName] ?? []
                // A profile aggregate has no single context window when
                // independent roots use different models/routes.
                let live = candidates.count == 1 ? candidates.first : nil
                return SessionSummary(
                    hermesProfile: profileName,
                    week: week,
                    weekStart: ledger.weekStart,
                    peakContextUsed: live?.usage?.contextWindowUsed,
                    peakContextTotal: live?.usage?.contextWindowLimit
                )
            }

            return WeeklySnapshot(
                weekId: weekId(for: acc.weekStart),
                weekStart: acc.weekStart,
                totalTokens: scanner.hermesWeeklyTokens,
                totalActiveTime: scanner.hermesWeeklyActiveTime,
                totalCost: scanner.hermesWeeklyCost,
                totalSessionCount: acc.totalSessionCount,
                peakConcurrentSessions: acc.peakConcurrentSessions,
                totalHookBlocks: acc.totalHookBlocks,
                totalSubagentsSpawned: acc.totalSubagentsSpawned,
                totalCacheCreation: acc.totalCacheCreation,
                totalCacheRead: acc.totalCacheRead,
                totalCompactions: acc.totalCompactions,
                toolCountsAggregate: acc.toolCountsAggregate,
                sessionSummaries: (acc.closedSessionSummaries ?? []) + summaries.sorted { $0.tokens > $1.tokens },
                previousWeekTokens: acc.previousWeekStart != nil ? acc.previousWeekTokens : nil,
                previousWeekActiveTime: acc.previousWeekStart != nil ? acc.previousWeekActiveTime : nil,
                previousWeekCost: acc.previousWeekStart != nil ? acc.previousWeekCost : nil,
                totalCostIsKnown: scanner.knownWeeklyCost(.hermes) != nil
            )
        }

        // Generic accumulator lanes. Codex and OpenCode share one shape: the
        // lane's own accumulator (closed buckets) plus its published rows.
        // Written as an exhaustive switch so a provider added later cannot
        // silently fall into the Claude lane's accumulator below.
        let genericLane: (
            accumulator: WeeklyAccumulator,
            sessions: [ClaudeSession],
            tokens: Int,
            activeTime: TimeInterval,
            cost: Double
        )?
        switch provider {
        case .codex:
            genericLane = (
                scanner.codexWeeklyAccumulator,
                scanner.codexSessions,
                scanner.codexWeeklyTokens,
                scanner.codexWeeklyActiveTime,
                scanner.codexWeeklyCost
            )
        case .opencode:
            genericLane = (
                scanner.opencodeWeeklyAccumulator,
                scanner.opencodeSessions,
                scanner.opencodeWeeklyTokens,
                scanner.opencodeWeeklyActiveTime,
                scanner.opencodeWeeklyCost
            )
        // Antigravity returned its empty week above (#11).
        case .claude, .hermes, .antigravity:
            genericLane = nil
        }

        if let lane = genericLane {
            let acc = lane.accumulator
            // OpenCode rows come from the WHOLE-week read (s127): the roster
            // holds only sessions in play right now, so mapping it left the
            // week's projects empty whenever OpenCode was closed. Live rows only
            // enrich peak context, exactly as on the Hermes branch.
            if provider == .opencode, let week = scanner.opencodeWeek {
                let liveByID = Dictionary(
                    lane.sessions.map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                let summaries = week.summaries.map { summary -> SessionSummary in
                    var copy = summary
                    if let live = liveByID[summary.id] {
                        copy.peakContextUsed = live.usage?.contextWindowUsed
                        copy.peakContextTotal = live.usage?.contextWindowLimit
                    }
                    return copy
                }
                return WeeklySnapshot(
                    weekId: weekId(for: acc.weekStart),
                    weekStart: acc.weekStart,
                    totalTokens: lane.tokens,
                    totalActiveTime: lane.activeTime,
                    totalCost: lane.cost,
                    totalSessionCount: max(acc.totalSessionCount, week.sessionsWithUsage),
                    peakConcurrentSessions: acc.peakConcurrentSessions,
                    totalHookBlocks: acc.totalHookBlocks,
                    totalSubagentsSpawned: week.childSessions,
                    totalCacheCreation: week.cacheWriteTokens,
                    totalCacheRead: week.cacheReadTokens,
                    totalCompactions: week.compactions,
                    toolCountsAggregate: week.toolCounts,
                    sessionSummaries: (acc.closedSessionSummaries ?? []) + summaries.sorted { $0.tokens > $1.tokens },
                    previousWeekTokens: acc.previousWeekStart != nil ? acc.previousWeekTokens : nil,
                    previousWeekActiveTime: acc.previousWeekStart != nil ? acc.previousWeekActiveTime : nil,
                    previousWeekCost: acc.previousWeekStart != nil ? acc.previousWeekCost : nil,
                    totalCostIsKnown: scanner.knownWeeklyCost(provider) != nil
                )
            }
            let summaries = lane.sessions.map { session in
                SessionSummary(
                    id: session.id,
                    displayName: session.displayName,
                    startedAt: session.startedAt,
                    finishedAt: nil,
                    tokens: session.weeklyTokensConsumed,
                    cost: session.weeklyCostUSD,
                    activeTime: session.weeklyActiveTime,
                    cacheCreation: session.weeklyCacheCreation,
                    cacheRead: session.weeklyCacheRead,
                    inputTokens: session.weeklyInputTokens,
                    hookBlocks: 0,
                    subagentsSpawned: session.weeklySubagentsSpawned,
                    compactions: session.weeklyCompactionCount,
                    toolCounts: session.weeklyToolCounts,
                    turnCount: session.totalTurnCount,
                    peakContextUsed: session.usage?.contextWindowUsed,
                    peakContextTotal: session.usage?.contextWindowLimit
                )
            }

            return WeeklySnapshot(
                weekId: weekId(for: acc.weekStart),
                weekStart: acc.weekStart,
                totalTokens: lane.tokens,
                totalActiveTime: lane.activeTime,
                totalCost: lane.cost,
                totalSessionCount: acc.totalSessionCount,
                peakConcurrentSessions: acc.peakConcurrentSessions,
                totalHookBlocks: acc.totalHookBlocks,
                totalSubagentsSpawned: acc.totalSubagentsSpawned,
                totalCacheCreation: acc.totalCacheCreation,
                totalCacheRead: acc.totalCacheRead,
                totalCompactions: acc.totalCompactions,
                toolCountsAggregate: acc.toolCountsAggregate,
                sessionSummaries: (acc.closedSessionSummaries ?? []) + summaries.sorted { $0.tokens > $1.tokens },
                previousWeekTokens: acc.previousWeekStart != nil ? acc.previousWeekTokens : nil,
                previousWeekActiveTime: acc.previousWeekStart != nil ? acc.previousWeekActiveTime : nil,
                previousWeekCost: acc.previousWeekStart != nil ? acc.previousWeekCost : nil,
                totalCostIsKnown: scanner.knownWeeklyCost(provider) != nil
            )
        }

        let acc = scanner.weeklyAccumulator
        var summaries = acc.closedSessionSummaries ?? []

        // Add live sessions as summaries
        for session in scanner.sessions {
            // Skip if already in closed summaries (shouldn't happen, but guard)
            guard !acc.closedSessionIds.contains(session.id) else { continue }
            summaries.append(SessionSummary(
                id: session.id,
                displayName: session.displayName,
                startedAt: session.startedAt,
                finishedAt: nil,
                tokens: session.weeklyTokensConsumed,
                cost: session.weeklyCostUSD,
                activeTime: session.weeklyActiveTime,
                cacheCreation: session.weeklyCacheCreation,
                cacheRead: session.weeklyCacheRead,
                inputTokens: session.weeklyInputTokens,
                hookBlocks: 0,
                subagentsSpawned: session.weeklySubagentsSpawned,
                compactions: session.weeklyCompactionCount,
                toolCounts: session.weeklyToolCounts,
                turnCount: session.totalTurnCount,
                peakContextUsed: session.usage?.contextWindowUsed,
                peakContextTotal: session.usage?.contextWindowLimit,
                // #26: a running child whose parent finished earlier this
                // week goes under the parent's entry too.
                subprocessParentId: scanner.weeklySubprocessParentOf[session.id]
            ))
        }

        return WeeklySnapshot(
            weekId: weekId(for: acc.weekStart),
            weekStart: acc.weekStart,
            totalTokens: scanner.weeklyTokens,
            totalActiveTime: scanner.weeklyActiveTime,
            totalCost: scanner.weeklyCost,
            totalSessionCount: acc.totalSessionCount,
            peakConcurrentSessions: acc.peakConcurrentSessions,
            totalHookBlocks: acc.totalHookBlocks,
            totalSubagentsSpawned: acc.totalSubagentsSpawned,
            totalCacheCreation: acc.totalCacheCreation,
            totalCacheRead: acc.totalCacheRead,
            totalCompactions: acc.totalCompactions,
            toolCountsAggregate: acc.toolCountsAggregate,
            sessionSummaries: WeeklySubprocessChildren.relinked(summaries, toRows: scanner.weeklyRowOf),
            previousWeekTokens: acc.previousWeekStart != nil ? acc.previousWeekTokens : nil,
            previousWeekActiveTime: acc.previousWeekStart != nil ? acc.previousWeekActiveTime : nil,
            previousWeekCost: acc.previousWeekStart != nil ? acc.previousWeekCost : nil,
            totalCostIsKnown: scanner.knownWeeklyCost(.claude) != nil
        )
    }

    // MARK: - Factory: Archive (past week from JSON file)

    static func fromArchive(data: Data) -> WeeklySnapshot? {
        let decoder = JSONDecoder()
        return try? decoder.decode(WeeklySnapshot.self, from: data)
    }

    /// An archived OpenCode week with its facts re-derived from the durable
    /// store (s127). Weeks archived before the fix hold the NEW week's first
    /// scan (0 tokens, no projects, no tools) beside a stale cached-input
    /// figure; the database still has every message of that week. The archive
    /// keeps what the store cannot know — peak concurrency and the previous-week
    /// comparison. A read that finds LESS than the archive recorded (sessions
    /// deleted since) leaves the archive alone.
    func replacingOpenCodeFacts(with week: OpenCodeWeeklyReader.Week) -> WeeklySnapshot {
        guard week.sessionsWithUsage > 0, week.tokens >= totalTokens else { return self }
        return WeeklySnapshot(
            weekId: weekId,
            weekStart: weekStart,
            totalTokens: week.tokens,
            totalActiveTime: week.activeSeconds,
            totalCost: week.costUSD,
            totalSessionCount: week.sessionsWithUsage,
            peakConcurrentSessions: peakConcurrentSessions,
            totalHookBlocks: totalHookBlocks,
            totalSubagentsSpawned: week.childSessions,
            totalCacheCreation: week.cacheWriteTokens,
            totalCacheRead: week.cacheReadTokens,
            totalCompactions: week.compactions,
            toolCountsAggregate: week.toolCounts,
            sessionSummaries: week.summaries,
            previousWeekTokens: previousWeekTokens,
            previousWeekActiveTime: previousWeekActiveTime,
            previousWeekCost: previousWeekCost,
            writtenAlongsideTranscriptLedger: writtenAlongsideTranscriptLedger
        )
    }

    /// An archived Hermes week with real turn counts filled in (s127). Every
    /// Hermes row archived before the fix says `turnCount: 0`; a row that
    /// already carries a count keeps it.
    func fillingHermesTurns(_ turnsByProfile: [String: Int]) -> WeeklySnapshot {
        let prefix = "hermes-"
        let summaries = sessionSummaries.map { summary -> SessionSummary in
            guard summary.turnCount == 0, summary.id.hasPrefix(prefix),
                  let turns = turnsByProfile[String(summary.id.dropFirst(prefix.count))] else { return summary }
            var copy = summary
            copy.turnCount = turns
            return copy
        }
        return WeeklySnapshot(
            weekId: weekId,
            weekStart: weekStart,
            totalTokens: totalTokens,
            totalActiveTime: totalActiveTime,
            totalCost: totalCost,
            totalSessionCount: totalSessionCount,
            peakConcurrentSessions: peakConcurrentSessions,
            totalHookBlocks: totalHookBlocks,
            totalSubagentsSpawned: totalSubagentsSpawned,
            totalCacheCreation: totalCacheCreation,
            totalCacheRead: totalCacheRead,
            totalCompactions: totalCompactions,
            toolCountsAggregate: toolCountsAggregate,
            sessionSummaries: summaries,
            previousWeekTokens: previousWeekTokens,
            previousWeekActiveTime: previousWeekActiveTime,
            previousWeekCost: previousWeekCost,
            writtenAlongsideTranscriptLedger: writtenAlongsideTranscriptLedger
        )
    }

    // MARK: - Available Archive Weeks

    /// Scans weekly-reports/ for .json files, returns sorted descending (newest first)
    static func availableArchiveWeeks(provider: SessionProvider = .claude) -> [(weekId: String, url: URL)] {
        let reportsDir = WeeklyAccumulator.reportsDirPath(provider: provider)
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: reportsDir) else { return [] }

        return files
            .filter { $0.hasSuffix(".json") && !$0.contains("sample") }
            .compactMap { filename -> (weekId: String, url: URL)? in
                let weekId = String(filename.dropLast(5)) // remove ".json"
                let url = URL(fileURLWithPath: "\(reportsDir)/\(filename)")
                return (weekId: weekId, url: url)
            }
            .sorted { $0.weekId > $1.weekId }
    }
}

// SessionSummary's anomaly/velocity extensions moved to ClaudeVisualizerCore
// alongside the type itself (F-097 item 1).
