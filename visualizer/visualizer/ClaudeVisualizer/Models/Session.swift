import Foundation
import ClaudeVisualizerCore

typealias SessionProvider = ClaudeVisualizerCore.SessionProvider
typealias TurnInfo = ClaudeVisualizerCore.TurnInfo
typealias HookBlockEntry = ClaudeVisualizerCore.HookBlockEntry
typealias SubagentInfo = ClaudeVisualizerCore.SubagentInfo

/// Represents one active Claude Code session
struct ClaudeSession: Identifiable, Equatable {
    static func == (lhs: ClaudeSession, rhs: ClaudeSession) -> Bool {
        lhs.id == rhs.id
        && lhs.labelOrdinal == rhs.labelOrdinal
        && lhs.t3Title == rhs.t3Title
        && lhs.hidesProviderTitle == rhs.hidesProviderTitle
        && lhs.toolTitle == rhs.toolTitle
        && lhs.isSettledInT3 == rhs.isSettledInT3
        && lhs.gitBranch == rhs.gitBranch
        && lhs.project == rhs.project
        && lhs.currentTaskIsActive == rhs.currentTaskIsActive
        && lhs.currentTaskStart == rhs.currentTaskStart
        && lhs.usage?.contextWindowUsed == rhs.usage?.contextWindowUsed
        && lhs.usage?.knownContextWindowLimit == rhs.usage?.knownContextWindowLimit
        && lhs.contextCapacitySource == rhs.contextCapacitySource
        && lhs.resolvedContextWindowLimit == rhs.resolvedContextWindowLimit
        && lhs.usage?.model == rhs.usage?.model
        && lhs.subagents.count == rhs.subagents.count
        && lhs.subagents.map(\.isActive) == rhs.subagents.map(\.isActive)
        && lhs.hookBlockCount == rhs.hookBlockCount
        && lhs.totalCacheCreation == rhs.totalCacheCreation
        && lhs.turns.count == rhs.turns.count
        && lhs.foldedChildTurnCount == rhs.foldedChildTurnCount
        && lhs.activeTools == rhs.activeTools
        && lhs.runtimeModel == rhs.runtimeModel
        && lhs.runtimeProvider == rhs.runtimeProvider
        && lhs.runtimeProviderIsConfiguredOnly == rhs.runtimeProviderIsConfiguredOnly
        && lhs.runtimeEffort == rhs.runtimeEffort
        && lhs.runtimeRoute == rhs.runtimeRoute
        && lhs.runtimeRouting == rhs.runtimeRouting
        && lhs.subagents.map(\.routing) == rhs.subagents.map(\.routing)
        && lhs.contextWindowLimitHint == rhs.contextWindowLimitHint
        && lhs.contextCompressionThreshold == rhs.contextCompressionThreshold
        && lhs.reasoningTokens == rhs.reasoningTokens
        && lhs.apiCallCount == rhs.apiCallCount
        && lhs.authoritativeToolCallCount == rhs.authoritativeToolCallCount
        && lhs.hasAuthoritativeTimeline == rhs.hasAuthoritativeTimeline
        && lhs.hasAuthoritativeOperationalStatus == rhs.hasAuthoritativeOperationalStatus
        && lhs.hasAuthoritativeUsageTelemetry == rhs.hasAuthoritativeUsageTelemetry
        && lhs.hasAuthoritativeAvailabilityTimestamp == rhs.hasAuthoritativeAvailabilityTimestamp
        && lhs.endedAt == rhs.endedAt
        && lhs.sourceObservedAt == rhs.sourceObservedAt
        && lhs.activityDetail == rhs.activityDetail
    }

    let id: String        // sessionId UUID string
    var pid: Int
    let cwd: String
    let startedAt: Date
    var provider: SessionProvider = .claude
    var displayNameOverride: String? = nil
    var t3Title: String? = nil
    var hidesProviderTitle = false
    /// #206: the title the tool itself gave the session (Claude Code's
    /// custom or generated title, Codex's thread name), as a row may show it
    /// (`SessionFolderName.toolTitle`). It comes before the folder's name.
    var toolTitle: String? = nil
    /// The repository the session works in, as Usage names it. Shown here,
    /// never sent.
    var project: String? = nil
    /// The branch the tool recorded for the session. Shown here, never sent.
    var gitBranch: String? = nil
    /// Other native ids of the same session, for finding its T3 thread (#206).
    var alsoKnownAs: [String] = []
    /// T3 settled or archived every thread this row shows (#206).
    var isSettledInT3 = false
    /// Trailing ordinal ("2", "3") when another live session shows this
    /// name, assigned by SessionScanner across every provider.
    var labelOrdinal: Int? = nil
    var usage: TokenUsage?
    var activeTime: TimeInterval      // total completed work time
    var currentTaskStart: Date?       // if actively working, when the current task started
    var currentTaskIsActive: Bool     // true if Claude is currently processing
    var hasPendingToolCall: Bool      // true if last assistant message had tool_use (for adaptive timeout)
    var activeTools: [String] = []    // pending tool_use names waiting for tool_result
    var totalTokensConsumed: Int      // cumulative tokens across all API calls
    var estimatedCostUSD: Double      // approximate API cost
    /// Codex: `estimatedCostUSD` by line at each event's own dated rate, for
    /// the cache breakdown (#22). Zero for other providers.
    var codexCostParts = CodexCostParts()
    var claudeCacheCosts = ClaudeCacheCosts()
    var unpricedTokens = 0
    var weeklyUnpricedTokens = 0
    /// Codex: the rollout recorded a token total. Without one the totals are
    /// not a measured 0; the row says so once it is listed as a child (#179).
    var recordedTokenTotal = true

    private var hasModelRate: Bool {
        switch provider {
        case .claude, .codex:
            return ModelPricingRegistry.isPriced(provider: provider.rawValue, model: usage?.model ?? runtimeModel)
        default:
            return true
        }
    }

    var hasCompleteCost: Bool { unpricedTokens == 0 && hasModelRate }
    var hasCompleteWeeklyCost: Bool { weeklyUnpricedTokens == 0 && hasModelRate }


    var weeklyTokensConsumed: Int     // tokens since week start
    var weeklyActiveTime: TimeInterval // active time since week start
    var weeklyCostUSD: Double         // API cost since week start
    var weeklyCacheCreation: Int = 0
    var weeklyCacheRead: Int = 0
    var weeklyInputTokens: Int = 0
    var weeklyToolCounts: [String: Int] = [:]
    var weeklyCompactionCount: Int = 0
    var weeklySubagentsSpawned: Int = 0
    var totalCacheCreation: Int       // Claude cache_creation tokens; zero for Codex
    var totalCacheRead: Int           // Claude cache_read tokens; Codex cached input tokens
    var totalInputTokens: Int         // Claude raw input tokens; Codex total input tokens
    var cacheVelocity: Double         // cache_creation tokens per minute (last 60s)
    var hookBlockCount: Int           // number of hook blocks for this session
    var hookBlocks: [HookBlockEntry]  // detailed hook block entries for this session
    var isAlive: Bool
    var turns: [TurnInfo]             // completed turns with durations
    /// Turns of headless Claude children listed under this row (#25, #42). They are
    /// not in `turns` (this row's own history: Turns, Last, Best, Avg), but
    /// the children's usage counts in this row's totals, so they count in
    /// `totalTurnCount`.
    var foldedChildTurnCount: Int = 0
    var subagents: [SubagentInfo]     // active/recent subagents
    var toolCounts: [String: Int]     // tool call counts by name
    var compactionCount: Int          // number of context compactions
    var contextVelocity: Double       // context tokens/min growth rate
    var longestTaskDuration: TimeInterval? // longest task active time aggregated across turns
    var jsonlLastModifiedAt: Date?    // last JSONL write time
    var jsonlFileAge: TimeInterval    // seconds since JSONL was last modified
    // Timestamp of the last *timestamped* transcript entry (real turn activity).
    // Unlike `jsonlLastModifiedAt`, this is NOT advanced when the live CLI rewrites
    // untimestamped meta lines (mode/last-prompt/ai-title/file-history-snapshot)
    // long after work ends — so it is the correct source for an idle session's
    // "finished at" time. Falls back to the file mtime when unknown.
    var lastEntryDate: Date? = nil

    // Goal signal (session 82). Orthogonal to the operational dot color: a goal
    // keeps the branch "not done" (sticky-active for Recent Events) and drives
    // the golden "accomplished" event on completion, but never changes the dot.
    var goalActive: Bool = false
    var goalObjective: String? = nil
    // Background-process labels (Claude): shells (run_in_background) + monitors.
    var shellCount: Int = 0
    var monitorCount: Int = 0
    /// The same open shells/monitors with transcript detail and process
    /// metering (s125). Display-only: Blob World draws each as a side-script
    /// robot. Counts above stay the badge source of truth.
    var backgroundTasks: [BackgroundTaskInfo] = []
    // On-disk task list (Claude ~/.claude/tasks/<id>): drives the golden
    // "tasks completed" event when a non-empty list goes all-done.
    var taskListTotal: Int = 0
    var taskListCompleted: Int = 0
    var taskListAllDone: Bool { taskListTotal > 0 && taskListCompleted == taskListTotal }
    /// Set for `DomainTiming.RecentEvents.accomplishedSignalWindow` seconds after a
    /// goal/task-list completion, so consumers (Blob World) can pulse a golden
    /// "accomplished" effect. Exported to state.json; nil outside the window.
    var accomplishedAt: Date? = nil

    // Source-backed runtime metadata used by Hermes, whose durable state can
    // identify model/provider/reasoning even when current prompt usage is not
    // available. Kept separate from `usage` so unknown context is never shown
    // as zero or confused with cumulative throughput.
    var runtimeModel: String? = nil
    var runtimeProvider: String? = nil
    /// Hermes can fall back to the profile default for display. That is
    /// configuration, not evidence of which backend served the conversation.
    var runtimeProviderIsConfiguredOnly = false
    /// Readable route of the selected Hermes session (`HermesRouteRules`):
    /// provider + endpoint host + billing mode, e.g. "ChatGPT Codex
    /// (subscription)" vs "OpenRouter". nil when Hermes recorded none.
    var runtimeRoute: String? = nil
    /// Primary vs fallback for the selected Hermes session (s129,
    /// `HermesFallbackRules.verdict`). nil = no evidence either way.
    var runtimeRouting: HermesFallbackRules.Verdict? = nil
    var runtimeEffort: String? = nil
    var contextWindowLimitHint: Int? = nil
    var contextCompressionThreshold: Int? = nil
    var reasoningTokens: Int = 0
    var apiCallCount: Int = 0
    var authoritativeToolCallCount: Int? = nil
    var hasAuthoritativeTimeline: Bool = true
    var hasAuthoritativeOperationalStatus: Bool = true
    /// Whether cumulative counters/costs came from a readable provider source.
    /// Fixed-roster placeholders keep their storage defaults but surfaces must
    /// suppress those values rather than presenting unknown telemetry as zero.
    var hasAuthoritativeUsageTelemetry: Bool = true
    /// Whether this row's WEEK could be computed from an authoritative source.
    ///
    /// Separate from `hasAuthoritativeUsageTelemetry` because the two really do
    /// come from different places for OpenCode: `session` holds the lifetime
    /// rollup, while the week has to be summed from `message` rows, and a
    /// message window that cannot be parsed must publish "unavailable" instead
    /// of a zero presented as this week's usage.
    var hasAuthoritativeWeeklyTelemetry: Bool = true
    /// Whether an idle row has a real finish/last-activity timestamp suitable
    /// for Recent Events. A session start alone is not a finish observation.
    var hasAuthoritativeAvailabilityTimestamp: Bool = true
    /// Provider-reported end of this session. Keeps completed wall duration
    /// fixed instead of growing against the current clock forever.
    var endedAt: Date? = nil
    /// The context an ENDED Hermes session held when it finished. Not a live
    /// reading (no bar, not "in use" — `HermesRosterRules.carriesLiveContext`);
    /// kept for the row's runtime details.
    var contextAtEnd: Int? = nil
    /// Observation time of the source generation used to build this row.
    /// Retained last-good telemetry keeps its original value across failed scans.
    var sourceObservedAt: Date? = nil
    var activityDetail: String? = nil
    var sessionSource: String? = nil
    /// Presentation/accounting scope is explicit; never recover a profile by
    /// parsing the conversation title, CWD or opaque row ID.
    var hermesProfileName: String? = nil
    var hermesConversationTitle: String? = nil
    var hermesRootIsResolved: Bool = true
    var hermesConversation: HermesConversationMetadata? = nil

    var resolvedModel: String? { usage?.model ?? runtimeModel }
    var resolvedEffort: String? { usage?.effort ?? runtimeEffort }

    var resolvedContextWindowLimit: Int? {
        if provider == .codex {
            if let usage { return usage.knownContextWindowLimit }
            return contextWindowLimitHint.flatMap { $0 > 0 ? $0 : nil }
                ?? resolvedModel.flatMap { ModelPricingRegistry.exactCodexContextWindowLimit(forModel: $0) }
        }
        return usage?.knownContextWindowLimit ?? contextWindowLimitHint.flatMap { $0 > 0 ? $0 : nil }
    }

    var contextCapacitySource: ContextCapacitySource? {
        guard provider == .codex else { return nil }
        if let usage { return usage.contextCapacitySource }
        if let limit = contextWindowLimitHint, limit > 0 { return .observed }
        return resolvedContextWindowLimit == nil ? .unavailable : .estimated
    }

    /// Session health based on context fill. Bands live in Core
    /// (`OperationalRules.healthPhase`, F-097 item 5): Claude absolute token
    /// bands, Codex/Hermes percentage of their smaller windows.
    var healthPhase: HealthPhase {
        OperationalRules.healthPhase(
            provider: provider,
            contextUsed: usage?.contextWindowUsed ?? 0,
            usageFraction: usage?.contextUsageFraction
        )
    }

    typealias HealthPhase = SessionHealthPhase

    var healthTooltip: String {
        if contextCapacitySource == .estimated {
            return String(localized: "Estimated context capacity — registered model maximum, not an observed session limit", bundle: VisualizerLocalization.bundle)
                + "\n" + healthBandTooltip
        }
        return healthBandTooltip
    }

    private var healthBandTooltip: String {
        switch provider {
        case .claude:
            switch healthPhase {
            case .unavailable: return String(localized: "Context capacity unavailable", bundle: VisualizerLocalization.bundle)
            case .fresh: return String(localized: "Fresh — Claude context under 100K tokens", bundle: VisualizerLocalization.bundle)
            case .warm: return String(localized: "Warm — Claude context between 100K and 200K tokens", bundle: VisualizerLocalization.bundle)
            case .heavy: return String(localized: "Heavy — Claude context between 200K and 300K tokens", bundle: VisualizerLocalization.bundle)
            case .critical: return String(localized: "Critical — Claude context at 300K tokens or more", bundle: VisualizerLocalization.bundle)
            }
        case .codex:
            switch healthPhase {
            case .unavailable: return String(localized: "Context capacity unavailable", bundle: VisualizerLocalization.bundle)
            case .fresh: return String(localized: "Fresh — Codex context under 25% of the window", bundle: VisualizerLocalization.bundle)
            case .warm: return String(localized: "Warm — Codex context between 25% and 50% of the window", bundle: VisualizerLocalization.bundle)
            case .heavy: return String(localized: "Heavy — Codex context between 50% and 75% of the window", bundle: VisualizerLocalization.bundle)
            case .critical: return String(localized: "Critical — Codex context at 75% of the window or more", bundle: VisualizerLocalization.bundle)
            }
        case .hermes:
            switch healthPhase {
            case .unavailable: return String(localized: "Context capacity unavailable", bundle: VisualizerLocalization.bundle)
            case .fresh: return String(localized: "Fresh — Hermes context under 25% of the window", bundle: VisualizerLocalization.bundle)
            case .warm: return String(localized: "Warm — Hermes context between 25% and 50% of the window", bundle: VisualizerLocalization.bundle)
            case .heavy: return String(localized: "Heavy — Hermes context between 50% and 75% of the window", bundle: VisualizerLocalization.bundle)
            case .critical: return String(localized: "Critical — Hermes context at 75% of the window or more", bundle: VisualizerLocalization.bundle)
            }
        case .opencode:
            // OpenCode records no context-window reading for a stored session,
            // so the row carries token totals and no band.
            return String(localized: "OpenCode — no context window is recorded for stored sessions", bundle: VisualizerLocalization.bundle)
        case .antigravity:
            // Issue #11: no source reports an Antigravity context window.
            return String(localized: "Context capacity unavailable", bundle: VisualizerLocalization.bundle)
        }
    }

    typealias OperationalBadge = OperationalRules.Badge

    /// Every completed turn this row's totals cover: its own history plus
    /// the turns of headless Claude children listed under it.
    var totalTurnCount: Int { turns.count + foldedChildTurnCount }

    /// Average tokens per completed turn (the totals include listed
    /// children's usage, so their turns count too).
    var tokensPerTurn: Int? {
        guard totalTurnCount > 0, totalTokensConsumed > 0 else { return nil }
        return totalTokensConsumed / totalTurnCount
    }

    /// #206: a settled thread leaves the live list once idle, as on Linux.
    var leavesLiveList: Bool {
        guard isSettledInT3 else { return false }
        let snapshot = liveSnapshot
        return ExternalStateRules.settledRowLeavesLiveList(status: snapshot.status, operationalState: snapshot.operationalState)
    }

    /// Display name: T3's thread title, else `baseDisplayName`.
    var displayName: String {
        t3Title ?? (hidesProviderTitle ? "Session" : providerDisplayName)
    }

    var providerDisplayName: String {
        labelOrdinal.map { "\(baseDisplayName) \($0)" } ?? baseDisplayName
    }

    /// The name before cross-session disambiguation (#206): the tool's own
    /// title, else the folder a person named, else the tool.
    var baseDisplayName: String {
        if let displayNameOverride, !displayNameOverride.isEmpty { return displayNameOverride }
        if let toolTitle, !toolTitle.isEmpty { return toolTitle }
        // Codex rows without a recorded folder say "Unknown".
        return (cwd == "Unknown" ? nil : SessionFolderName.label(forWorkingDirectory: cwd))
            ?? SessionFolderName.generic(provider: provider.rawValue)
    }

    /// How long the session has been running (wall clock)
    var duration: TimeInterval { duration(at: Date()) }

    func duration(at now: Date) -> TimeInterval {
        (endedAt ?? now).timeIntervalSince(startedAt)
    }

    var hookExpiry: Date? {
        hookBlocks.last?.timestamp.addingTimeInterval(HookBlockEntry.recentThreshold)
    }

    func hasRecentHook(at now: Date) -> Bool {
        hookExpiry.map { now < $0 } ?? false
    }

    /// The compact roster's sort inputs (#127). Everything time-dependent is
    /// left to `CompactRosterOrder`, which takes the observed date.
    var compactRosterEntry: CompactRosterOrder.Entry {
        CompactRosterOrder.Entry(
            isAlive: isAlive,
            isCritical: healthPhase == .critical,
            contextFraction: usage?.usageFraction ?? 0,
            cacheVelocity: cacheVelocity,
            latestHookAt: hookBlocks.map(\.timestamp).max(),
            currentTaskIsActive: currentTaskIsActive,
            activeAgentCount: activeSubagentCount,
            runTimerStart: runTimerStart,
            startedAt: startedAt,
            endedAt: endedAt,
            displayName: displayName)
    }

    /// Fraction of all Claude input served from a read cache.
    var cacheHitRatio: Double? {
        if provider == .codex {
            return CacheMetrics.cachedInputShare(
                totalInput: totalInputTokens,
                cachedInput: totalCacheRead
            )
        }
        return CacheMetrics.readShare(
            uncachedInput: totalInputTokens,
            cacheCreation: totalCacheCreation,
            cacheRead: totalCacheRead
        )
    }

    /// Human-readable wall-clock duration
    var durationString: String {
        Self.formatDuration(duration)
    }

    /// Human-readable total active time (completed turns only)
    var activeTimeString: String {
        Self.formatDuration(activeTime)
    }

    // Turn history stats
    var lastTurnDuration: TimeInterval? { turns.last?.durationSeconds }
    var longestTurnDuration: TimeInterval? {
        // Prefer aggregated per-task active time when available.
        if let taskBest = longestTaskDuration, taskBest > 0 {
            return taskBest
        }
        // Fallback to longest API turn
        return turns.map(\.durationSeconds).max()
    }
    var averageTurnDuration: TimeInterval? {
        guard !turns.isEmpty else { return nil }
        return turns.map(\.durationSeconds).reduce(0, +) / Double(turns.count)
    }

    /// Number of currently active subagents
    var activeSubagentCount: Int { subagents.filter(\.isActive).count }

    /// Number of active child workloads, including regular async Agent runs.
    var activeChildAgentCount: Int {
        ScannerDecisionRules.activeChildAgentCount(in: subagents)
    }

    /// Branch is idle and ready for new input.
    var isAvailableForInput: Bool { isAlive && !currentTaskIsActive }

    /// The same presentation snapshot feeds native grouping and wire export.
    var liveSnapshot: LiveSessionSnapshot.Row {
        let status = ExternalStateRules.rosterStatus(isAlive: isAlive,
            isPlaceholder: provider == .hermes && hermesConversation?.kind == .placeholder,
            isAuthoritative: hasAuthoritativeOperationalStatus, isWorking: currentTaskIsActive)
        return .init(id: id, provider: provider.rawValue, displayName: displayName, status: status,
              profile: hermesConversation, contextFraction: usage?.contextUsageFraction,
              lastActivityAt: ExternalStateRules.lastActiveAt(lastEntryDate: lastEntryDate, startedAt: startedAt), sourceObservedAt: sourceObservedAt,
              operationalState: ExternalStateRules.operationalState(rosterStatus: status, activeChildAgentCount: activeChildAgentCount,
                backgroundTaskCount: openBackgroundTaskCount), activeAgentCount: activeChildAgentCount,
              runTimerStart: currentTaskStart)
    }
    var liveRosterStatus: String { liveSnapshot.status }
    /// A conversation placeholder stands in until the first real turn.
    var isPlaceholderConversation: Bool { hermesConversation?.kind == .placeholder }
    var runTimerStart: Date? { liveSnapshot.runTimerStart }

    /// The branch is actively doing work — its own turn is running OR background
    /// agents/workflows are still churning. Distinct from `currentTaskIsActive`
    /// (main turn only, which drives the operational dot): a branch can read
    /// "Available · N agents" (cyan — you can message it right now) yet still be one
    /// continuous active task because its workflow/agents keep working. This is
    /// the owner's mental model of an "active task": the branch has been working
    /// automatically since X with no human message. Drives the Active Tasks
    /// panel membership, the active-task timer, and completion-notification
    /// suppression so a long autonomous run (idle main turn between workflow
    /// phases) stays ONE active task instead of dropping out of Active Tasks and
    /// firing a false "completed" notification mid-run. Goal-pending is
    /// deliberately excluded here (it stays a Recent-Events-only stickiness) so
    /// a parked, agent-free goal does not show a forever-growing task timer.
    var hasActiveWork: Bool {
        OperationalRules.hasActiveWork(
            currentTaskIsActive: currentTaskIsActive,
            activeChildAgentCount: activeChildAgentCount
        )
    }

    /// A Hermes profile the owner is actually in the middle of something with:
    /// it is doing work right now (own turn or delegated children) or its
    /// selected session still carries real context. Distinct from
    /// `isAvailableForInput` — every idle-but-running gateway is available, but
    /// only a context-carrying one is a conversation in progress. Drives Hermes
    /// roster ordering (engaged profiles first, then alphabetical) and compact
    /// mode's roster filter (idle context-free profiles hidden).
    var isEngagedHermesProfile: Bool {
        HermesRosterRules.isEngaged(
            hasActiveWork: hasActiveWork,
            isAlive: isAlive,
            contextUsed: usage?.contextWindowUsed,
            endedAt: endedAt
        )
    }

    /// Open background shells + monitors (Claude `run_in_background` / `Monitor`).
    /// A branch that parks its turn behind one of these auto-resumes on the
    /// task-notification, so it is not fully free — but this must stay a
    /// BADGE-ONLY signal (F-071): it is deliberately NOT part of `hasActiveWork`,
    /// so it can never resurrect a forever-growing task timer or block Recent
    /// Events for a permanent background shell (the F-053 vector_09 allergy).
    var openBackgroundTaskCount: Int {
        shellCount + monitorCount
    }

    /// Keeps the badge counts equal to the open tasks in `backgroundTasks`.
    mutating func alignBackgroundTaskCounts() {
        shellCount = backgroundTasks.filter { $0.kind == "shell" }.count
        monitorCount = backgroundTasks.filter { $0.kind == "monitor" }.count
    }

    var operationalBadge: OperationalBadge? {
        OperationalRules.badge(
            isAlive: isAlive,
            currentTaskIsActive: currentTaskIsActive,
            activeChildAgentCount: activeChildAgentCount,
            openBackgroundTaskCount: openBackgroundTaskCount
        )
    }

    /// Short label for what keeps an idle branch cyan: child agents first,
    /// otherwise open background shells/monitors.
    var availableBusyDetail: String {
        OperationalRules.availableBusyDetail(
            activeChildAgentCount: activeChildAgentCount,
            shellCount: shellCount,
            monitorCount: monitorCount
        )
    }

    var operationalStateEventMessage: String {
        currentTaskIsActive ? "working" : "available"
    }

    var activeTool: String? {
        activeTools.first
    }

    /// Current main-turn duration. Delegating idle roots remain available and
    /// have no run timer; child rows keep their independent timers.
    var currentTaskDuration: TimeInterval? { currentTaskDuration(at: Date()) }

    func currentTaskDuration(at now: Date) -> TimeInterval? {
        guard let start = runTimerStart else { return nil }
        return now.timeIntervalSince(start)
    }

    /// Format a duration in seconds to "Xh Ym" or "Ym Xs" or "Xs"
    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        if minutes > 0 {
            return "\(minutes)m \(secs)s"
        }
        return "\(secs)s"
    }
}
