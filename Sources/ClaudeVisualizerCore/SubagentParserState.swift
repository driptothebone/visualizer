import Foundation

/// Incremental summary state for regular Claude subagent JSONL files.
public final class SubagentParserState {
    public init() {}

    public var byteOffset: Int = 0
    public var trailingFragment: String = ""
    public var trailingBytes: Data = Data()
    public var description: String = ""
    public var subagentType: String = ""
    public var model: String = "unknown"
    public var cumulativeTokens: Int = 0
    public var totalCost: Double = 0
    public var unpricedTokens = 0
    public var firstDate: Date?
    public var lastDate: Date?
    /// Per-response usage memory (s127) — see `ClaudeResponseUsage`.
    public var responseUsage = ClaudeResponseUsage.Tracker()

    /// Tool calls this agent started whose `tool_result` has not arrived yet
    /// (s130). A foreground tool (a slow test run, a `gh run watch`, an
    /// `until … sleep` wait) writes NOTHING to the transcript while it runs, so
    /// without this the 300s file-age safety net dropped a working agent from
    /// every surface ~5 min into the command and brought it back when the
    /// command ended (j0000 "A16" blinking in Blob World). Background launches
    /// (`run_in_background` Bash, `Monitor`) resolve in ms and are excluded, as
    /// in the main parser's F-054 rule. Cleared by the result, or by a plain
    /// user message (a SendMessage continuation / interrupt).
    public var pendingToolUseIds: Set<String> = []
    public var pendingBackgroundToolUseIds: Set<String> = []

    /// Bound on remembered open tool calls; results always pair with their
    /// calls, so only a corrupt transcript could grow past it.
    public static let maxPendingToolUses = 256

    /// True while a foreground tool call is open. Consumers extend the
    /// staleness net to `DomainTiming.Subagent.openForegroundToolFileAge`
    /// (BOUNDED, 15 min) — never indefinitely, so a hung tool still ends.
    public var hasOpenForegroundToolUse: Bool {
        pendingToolUseIds.contains { !pendingBackgroundToolUseIds.contains($0) }
    }

    public func recordPendingToolUse(id: String, isBackground: Bool) {
        if pendingToolUseIds.count >= Self.maxPendingToolUses {
            clearPendingToolUses()
        }
        pendingToolUseIds.insert(id)
        if isBackground { pendingBackgroundToolUseIds.insert(id) }
    }

    public func resolvePendingToolUse(id: String) {
        pendingToolUseIds.remove(id)
        pendingBackgroundToolUseIds.remove(id)
    }

    public func clearPendingToolUses() {
        pendingToolUseIds.removeAll()
        pendingBackgroundToolUseIds.removeAll()
    }

    // Week-filtered usage (only lines inside the week the parse was asked
    // for; zero when no week was given). Feeds the session's weekly row.
    public var weeklyTokens: Int = 0
    public var weeklyCost: Double = 0
    public var weeklyUnpricedTokens = 0
    public var weeklyCacheCreation: Int = 0
    public var weeklyCacheRead: Int = 0
    public var weeklyInputTokens: Int = 0

    public var weeklyUsage: ClaudeUsageTotals {
        ClaudeUsageTotals(
            tokens: weeklyTokens,
            cost: weeklyCost,
            cacheCreation: weeklyCacheCreation,
            cacheRead: weeklyCacheRead,
            inputTokens: weeklyInputTokens,
            unpricedTokens: weeklyUnpricedTokens
        )
    }

    public func reset() {
        byteOffset = 0
        trailingFragment = ""
        trailingBytes = Data()
        description = ""
        subagentType = ""
        model = "unknown"
        cumulativeTokens = 0
        totalCost = 0
        unpricedTokens = 0
        firstDate = nil
        lastDate = nil
        responseUsage.reset()
        clearPendingToolUses()
        weeklyTokens = 0
        weeklyCost = 0
        weeklyUnpricedTokens = 0
        weeklyCacheCreation = 0
        weeklyCacheRead = 0
        weeklyInputTokens = 0
    }
}
