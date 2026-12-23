import Foundation

/// Holds mutable accumulator state for incremental JSONL parsing.
/// Persists between calls — only new bytes are read each scan cycle.
///
/// The "last turn" / active-task assessment is computed at snapshot time
/// (not stored here) since it depends on wall-clock time and file mod date.
public final class IncrementalParserState {

    public init() {}

    // MARK: - Byte tracking

    /// UTF-8 byte offset up to which we have parsed. Next read starts here.
    public var byteOffset: Int = 0

    /// Partial line from the last read (file didn't end with newline).
    public var trailingFragment: String = ""

    /// Raw UTF-8 bytes deferred from the previous read because they formed an
    /// incomplete multi-byte sequence at the chunk boundary. Prepended to the
    /// next read's data so a split character (e.g. emoji split across two
    /// polls) doesn't permanently stall the parser on that file.
    public var trailingBytes: Data = Data()

    // MARK: - Accumulated stats (mirrors ConversationParser loop variables)

    public var totalActiveTime: TimeInterval = 0
    public var turnStartDate: Date?
    public var turnEndDate: Date?
    public var turnCompleted: Bool = true
    public var latestUsage: TokenUsage?
    public var totalCost: Double = 0
    public var unpricedTokens = 0
    public var cacheCosts = ClaudeCacheCosts()
    public var cumulativeTokens: Int = 0
    public var cumulativeCacheCreation: Int = 0
    public var cumulativeCacheRead: Int = 0
    public var cumulativeInputTokens: Int = 0
    /// Per-response usage memory (s127): Claude Code repeats a response's
    /// `message.usage` on every content-block line, so token/cost totals add
    /// only each response's growth. Bounded, and deliberately NOT cleared by
    /// `/clear` (`resetConversationState`) — message ids stay unique.
    public var responseUsage = ClaudeResponseUsage.Tracker()
    public var toolCounts: [String: Int] = [:]
    public var compactionCount: Int = 0
    public var previousEntryDate: Date?
    public var turns: [TurnInfo] = []
    public var lastAssistantHasToolUse: Bool = false
    public var awaitingAssistantAfterToolResult: Bool = false
    /// `true` when the most recent assistant JSONL line carried only a
    /// `thinking`/`redacted_thinking` block (no text, no tool_use). Claude Code
    /// streams each content block as its own line, so a trailing thinking-only
    /// line means the model is mid-response and WILL emit text/tool_use next —
    /// it must not be mistaken for a finished turn. Treated like
    /// `awaitingAssistantAfterToolResult` for activity-window and finality.
    public var lastAssistantWasThinkingOnly: Bool = false
    public var realTurnStart: Date?
    public var pendingToolUses: [String: String] = [:]
    public var pendingToolUseOrder: [String] = []

    // MARK: - Goal (session-scoped Stop-hook condition)
    /// Active goal objective from the latest isMeta goal-set marker, cleared on a
    /// best-effort clear marker. Survives `/clear` (goals are session-scoped), but
    /// is re-derived on a full re-parse (`reset()`).
    public var goalActive: Bool = false
    public var goalObjective: String?

    // MARK: - Subprocess child (#15)
    /// The Claude Code session that started this one as a subprocess, from
    /// the newest `derived-from` record (`SubprocessChildRules`). Survives
    /// `/clear` (it is about how the process started), re-derived on a full
    /// re-parse (`reset()`).
    public var subprocessParentSessionId: String?

    /// #206: the titles Claude Code records for the session, the latest of
    /// each kind (the user's own, then the generated one).
    public var customTitle: String?
    public var generatedTitle: String?
    public var toolTitle: String? { customTitle ?? generatedTitle }
    /// The Git branch of the latest entry that names one. Shown on this
    /// machine only.
    public var gitBranch: String?

    // MARK: - Background processes (Claude run_in_background shells + Monitors)
    /// Background-task id → kind ("shell"|"monitor"), open until a completion
    /// task-notification closes it. Counts drive the row's "shell N"/"monitor N"
    /// labels and never affect the operational dot color.
    public var openBackgroundTasks: [String: String] = [:]
    /// tool_use_id → kind, awaiting its tool_result that reveals the background id.
    public var pendingBackgroundToolUses: [String: String] = [:]
    /// Transcript detail (program label, description, start) per open task,
    /// keyed like `openBackgroundTasks`; feeds Blob World's side-script robots.
    /// MUST move with `openBackgroundTasks` (insert on promotion, remove on
    /// completion, clear on reset).
    public var openBackgroundTaskDetails: [String: BackgroundTaskDetail] = [:]
    /// tool_use_id → detail, parallel to `pendingBackgroundToolUses` (cleared
    /// with it everywhere).
    public var pendingBackgroundToolDetails: [String: BackgroundTaskDetail] = [:]
    /// tool_use_id → background-task id, for `TaskStop`/`KillShell` calls
    /// awaiting their tool_result. A successful stop closes the task: stopped
    /// tasks get no `<task-notification>` (s127). Cleared with
    /// `pendingBackgroundToolUses` everywhere.
    public var pendingBackgroundStopToolUses: [String: String] = [:]

    /// Open background tasks in start order, for display.
    public var openBackgroundTaskList: [(id: String, detail: BackgroundTaskDetail)] {
        openBackgroundTasks.map { id, kind in
            (id, openBackgroundTaskDetails[id] ?? BackgroundTaskDetail(kind: kind, label: kind, description: nil, startedAt: nil))
        }
        .sorted { lhs, rhs in
            switch (lhs.detail.startedAt, rhs.detail.startedAt) {
            case let (l?, r?) where l != r: return l < r
            case (nil, _?): return false
            case (_?, nil): return true
            default: return lhs.id < rhs.id
            }
        }
    }
    public var backgroundShellCount: Int {
        openBackgroundTasks.values.filter { $0 == "shell" }.count
    }
    public var backgroundMonitorCount: Int {
        openBackgroundTasks.values.filter { $0 == "monitor" }.count
    }

    /// `true` when at least one *foreground* tool_use is still awaiting its
    /// `tool_result`. Background launches (`run_in_background` Bash / `Monitor`)
    /// are excluded: their result returns a background id within milliseconds,
    /// after which they live in `openBackgroundTasks` (which must NOT keep the
    /// turn active — a permanent jobbot background `shell` pinning a finished
    /// session "working" for 9.5h was the F-053 vector_09 bug). A *blocking*
    /// foreground tool (a long `swift build`, a slow shell, a slow MCP call)
    /// emits NO JSONL while it runs, so the 300s `activeToolWindow` ceiling
    /// would otherwise flip the turn to Available ~5 min in even though the
    /// model is still working (F-054).
    ///
    /// The consumer (`ConversationParser.snapshot`) extends the activity window
    /// to `DomainTiming.Claude.openForegroundToolWindow` (15 min, BOUNDED) while
    /// this is true — NOT indefinitely. The bound matters: this flag clears only
    /// when the `tool_result` arrives (`resolvePendingToolUse`) or a human
    /// message arrives (`clearPendingToolUses`), so an orphaned/hung tool that
    /// never resolves would otherwise pin "working" forever. The bounded window
    /// caps that mis-pin instead of trusting the flag without limit.
    public var hasOpenForegroundToolUse: Bool {
        pendingToolUses.keys.contains { pendingBackgroundToolUses[$0] == nil }
    }

    public var activeTools: [String] {
        var names: [String] = []
        var seen = Set<String>()
        for id in pendingToolUseOrder {
            guard let name = pendingToolUses[id], !seen.contains(name) else { continue }
            names.append(name)
            seen.insert(name)
        }
        return names
    }

    // MARK: - Weekly accumulators

    public var weeklyActiveTime: TimeInterval = 0
    public var weeklyTokens: Int = 0
    public var weeklyCost: Double = 0
    public var weeklyUnpricedTokens = 0
    public var weeklyCacheCreation: Int = 0
    public var weeklyCacheRead: Int = 0
    public var weeklyInputTokens: Int = 0
    public var weeklyToolCounts: [String: Int] = [:]
    public var weeklyCompactionCount: Int = 0
    public var weeklySubagentsSpawned: Int = 0

    // MARK: - Task duration tracking (aggregated Claude work per task)
    // A "task" starts with a human message. Its duration is the sum of
    // `durationMs` across all API calls in that task, which correctly captures
    // fully autonomous runs made of multiple turns.

    /// When the current task started (human-initiated user message)
    public var currentTaskStartDate: Date?
    /// Accumulated Claude work time for the current task
    public var currentTaskActiveTime: TimeInterval = 0
    /// Accumulated Claude work time for completed tasks
    public var completedTaskDurations: [TimeInterval] = []

    // MARK: - Agent description tracking (merged from extractAgentDescriptions)

    /// tool_use_id → (description, subagentType) from assistant Agent tool_use blocks
    public var pendingAgentToolUses: [String: (description: String, subagentType: String)] = [:]

    /// agentId → (description, subagentType) resolved from user tool_result entries
    public var resolvedAgentDescriptions: [String: (description: String, subagentType: String)] = [:]

    /// Agent ids that have emitted a terminal task-notification. Async Agent
    /// launches resolve their id immediately, but completion arrives later.
    public var completedAgentIds: Set<String> = []

    /// agentId → timestamp of its LATEST completion notification. An agent
    /// resumed with SendMessage keeps writing its transcript after the first
    /// notification, so completion only holds while the transcript has not
    /// moved past it (`SubagentStatusRules.completionIsCurrent`, s127).
    public var agentCompletionDates: [String: Date] = [:]

    // MARK: - Reset

    /// Reset only the live conversation state after an in-session `/clear`.
    /// Keep cumulative session totals intact for weekly/session accounting.
    public func resetConversationState() {
        turnStartDate = nil
        turnEndDate = nil
        turnCompleted = true
        latestUsage = nil
        previousEntryDate = nil
        lastAssistantHasToolUse = false
        awaitingAssistantAfterToolResult = false
        lastAssistantWasThinkingOnly = false
        realTurnStart = nil
        currentTaskStartDate = nil
        currentTaskActiveTime = 0
        pendingToolUses = [:]
        pendingToolUseOrder = []
        // Match the full `reset()`: an in-session `/clear` must not carry an
        // un-launched background tool_use forward into the next task.
        pendingBackgroundToolUses = [:]
        pendingBackgroundToolDetails = [:]
        pendingBackgroundStopToolUses = [:]
    }

    public func recordPendingToolUse(id: String, name: String) {
        guard !id.isEmpty else { return }
        if pendingToolUses[id] == nil {
            pendingToolUseOrder.append(id)
        }
        pendingToolUses[id] = name
        lastAssistantHasToolUse = !pendingToolUses.isEmpty
    }

    public func resolvePendingToolUse(id: String) {
        guard !id.isEmpty else { return }
        pendingToolUses.removeValue(forKey: id)
        pendingToolUseOrder.removeAll { $0 == id }
        lastAssistantHasToolUse = !pendingToolUses.isEmpty
        if pendingToolUses.isEmpty {
            awaitingAssistantAfterToolResult = true
        }
    }

    public func clearPendingToolUses() {
        pendingToolUses = [:]
        pendingToolUseOrder = []
        // Clear the parallel background-launch tracking too: a background
        // tool_use whose launch result never arrived would otherwise leak a
        // stale id here once `pendingToolUses` is emptied (the keys must move
        // together). Open background tasks already promoted to
        // `openBackgroundTasks` are intentionally left running.
        pendingBackgroundToolUses = [:]
        pendingBackgroundToolDetails = [:]
        pendingBackgroundStopToolUses = [:]
        lastAssistantHasToolUse = false
        awaitingAssistantAfterToolResult = false
        lastAssistantWasThinkingOnly = false
    }

    /// Reset all state for a full re-parse (e.g. file was truncated).
    public func reset() {
        byteOffset = 0
        trailingFragment = ""
        trailingBytes = Data()
        totalActiveTime = 0
        turnStartDate = nil
        turnEndDate = nil
        turnCompleted = true
        latestUsage = nil
        totalCost = 0
        unpricedTokens = 0
        cacheCosts = ClaudeCacheCosts()
        cumulativeTokens = 0
        cumulativeCacheCreation = 0
        cumulativeCacheRead = 0
        cumulativeInputTokens = 0
        responseUsage.reset()
        toolCounts = [:]
        compactionCount = 0
        previousEntryDate = nil
        turns = []
        lastAssistantHasToolUse = false
        awaitingAssistantAfterToolResult = false
        lastAssistantWasThinkingOnly = false
        realTurnStart = nil
        pendingToolUses = [:]
        pendingToolUseOrder = []
        weeklyActiveTime = 0
        weeklyTokens = 0
        weeklyCost = 0
        weeklyUnpricedTokens = 0
        weeklyCacheCreation = 0
        weeklyCacheRead = 0
        weeklyInputTokens = 0
        weeklyToolCounts = [:]
        weeklyCompactionCount = 0
        weeklySubagentsSpawned = 0
        currentTaskStartDate = nil
        currentTaskActiveTime = 0
        completedTaskDurations = []
        pendingAgentToolUses = [:]
        resolvedAgentDescriptions = [:]
        completedAgentIds = []
        agentCompletionDates = [:]
        goalActive = false
        goalObjective = nil
        subprocessParentSessionId = nil
        customTitle = nil
        generatedTitle = nil
        gitBranch = nil
        openBackgroundTasks = [:]
        openBackgroundTaskDetails = [:]
        pendingBackgroundToolUses = [:]
        pendingBackgroundToolDetails = [:]
        pendingBackgroundStopToolUses = [:]
    }
}
