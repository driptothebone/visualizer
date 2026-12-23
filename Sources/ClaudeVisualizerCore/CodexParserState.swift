import Foundation

/// Holds mutable accumulator state for incremental Codex JSONL parsing.
/// Codex events use a different structure than Claude Code:
/// session_meta, turn_context, event_msg (with subtypes), response_item.
public final class CodexParserState {

    public init() {}

    // MARK: - Byte tracking

    public var byteOffset: Int = 0
    public var trailingFragment: String = ""
    public var trailingBytes: Data = Data()

    // MARK: - Session metadata (from session_meta)

    public var sessionId: String?
    public var parentThreadId: String?
    /// The Git branch the rollout started on (#206). Shown on this machine only.
    public var gitBranch: String?
    public var sourceKind: String?
    public var cwd: String?
    public var model: String?
    public var startedAt: Date?
    public var contextWindowLimit: Int?

    // MARK: - Token accumulators (from token_count events)

    public var latestUsage: TokenUsage?
    public var cumulativeInputTokens: Int = 0
    public var cumulativeCachedInputTokens: Int = 0
    public var cumulativeOutputTokens: Int = 0
    public var cumulativeTokens: Int = 0
    /// A fresh rollout has no count yet. A measured zero is a real reading.
    /// Keep this across a truncation along with the cumulative counters.
    public var recordedTokenTotal = false
    public var totalCost: Double = 0
    public var unpricedTokens = 0
    /// `totalCost` by line, accrued with it (#22).
    public var totalCostParts = CodexCostParts()

    // MARK: - Rate limits (from latest token_count)

    public var latestRateLimits: RateLimits?

    // MARK: - Turn / task tracking

    public var turns: [TurnInfo] = []
    public var currentTurnStartedAt: Date?
    public var totalActiveTime: TimeInterval = 0
    public var currentTaskActiveTime: TimeInterval = 0
    public var completedTaskDurations: [TimeInterval] = []
    public var taskIsOpen: Bool = false

    // MARK: - Tool counts

    public var toolCounts: [String: Int] = [:]
    private var activeToolCounts: [String: Int] = [:]
    private var activeToolOrder: [String] = []

    public var activeTools: [String] {
        activeToolOrder.filter { (activeToolCounts[$0] ?? 0) > 0 }
    }

    // MARK: - Subagent tracking (from collab_* events)

    public struct SpawnedAgent {
        public let threadId: String
        public let nickname: String
        public let role: String
        public let prompt: String
        public let model: String
        public var isCompleted: Bool
        public let spawnedAt: Date?

        public init(
            threadId: String,
            nickname: String,
            role: String,
            prompt: String,
            model: String,
            isCompleted: Bool = false,
            spawnedAt: Date?
        ) {
            self.threadId = threadId
            self.nickname = nickname
            self.role = role
            self.prompt = prompt
            self.model = model
            self.isCompleted = isCompleted
            self.spawnedAt = spawnedAt
        }
    }

    public var spawnedAgents: [String: SpawnedAgent] = [:]

    // MARK: - Weekly accumulators

    public var weeklyTokens: Int = 0
    public var weeklyActiveTime: TimeInterval = 0
    public var weeklyCost: Double = 0
    public var weeklyUnpricedTokens = 0
    public var weeklyCacheRead: Int = 0
    public var weeklyInputTokens: Int = 0
    public var weeklyToolCounts: [String: Int] = [:]
    public var weeklySubagentsSpawned: Int = 0

    // MARK: - Activity

    public var lastEventDate: Date?

    // MARK: - Background commands (robots)

    /// Program label per tool call id, until that call's output arrives.
    public var pendingCommandLabels: [String: String] = [:]
    /// Commands still running after their first yield, oldest first.
    public var openBackgroundCommands: [CodexBackgroundCommandRules.OpenCommand] = []

    /// Replay/truncation invalidates the working context, not already observed
    /// lifetime accounting. Cumulative high-water marks prevent replay charges.
    public func reset() {
        byteOffset = 0
        trailingFragment = ""
        trailingBytes = Data()
        sessionId = nil
        parentThreadId = nil
        gitBranch = nil
        sourceKind = nil
        cwd = nil
        model = nil
        startedAt = nil
        contextWindowLimit = nil
        latestUsage = nil

        latestRateLimits = nil
        turns = []
        currentTurnStartedAt = nil
        totalActiveTime = 0
        currentTaskActiveTime = 0
        completedTaskDurations = []
        taskIsOpen = false
        toolCounts = [:]
        activeToolCounts = [:]
        activeToolOrder = []
        spawnedAgents = [:]
        weeklyActiveTime = 0
        weeklyToolCounts = [:]
        weeklySubagentsSpawned = 0
        lastEventDate = nil
        pendingCommandLabels = [:]
        openBackgroundCommands = []
    }

    /// Observations belong to one runtime model in one rollout. Lifetime
    /// counters survive model switches; the preceding request's context does not.
    public func updateModel(_ newModel: String) {
        if let model, model != newModel {
            contextWindowLimit = nil
            latestUsage = nil
        } else if model == nil, let usage = latestUsage {
            // First model identification is not a model switch. Keep the
            // session's observed request counters/capacity and correct its label.
            latestUsage = TokenUsage(
                inputTokens: usage.inputTokens,
                cacheCreationInputTokens: usage.cacheCreationInputTokens,
                cacheReadInputTokens: usage.cacheReadInputTokens,
                outputTokens: usage.outputTokens,
                model: newModel,
                effort: usage.effort,
                contextWindowUsedOverride: usage.contextWindowUsedOverride,
                contextWindowLimitOverride: usage.contextWindowLimitOverride,
                usesCodexContextPolicy: true
            )
        }
        model = newModel
    }

    public func updateContextWindowLimit(_ limit: Int?) {
        contextWindowLimit = limit
        latestUsage?.contextWindowLimitOverride = limit
    }

    public func addActiveTool(_ name: String) {
        guard !name.isEmpty else { return }
        if activeToolCounts[name] == nil {
            activeToolOrder.append(name)
            activeToolCounts[name] = 0
        }
        activeToolCounts[name, default: 0] += 1
    }

    public func removeActiveTool(_ name: String) {
        guard !name.isEmpty else { return }
        guard let count = activeToolCounts[name] else { return }
        if count <= 1 {
            activeToolCounts.removeValue(forKey: name)
            activeToolOrder.removeAll { $0 == name }
        } else {
            activeToolCounts[name] = count - 1
        }
    }

    public func clearActiveTools() {
        activeToolCounts.removeAll()
        activeToolOrder.removeAll()
    }

    public func markAllSpawnedAgentsCompleted() {
        for threadId in spawnedAgents.keys {
            spawnedAgents[threadId]?.isCompleted = true
        }
    }
}
