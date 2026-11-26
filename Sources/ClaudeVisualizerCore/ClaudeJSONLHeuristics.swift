import Foundation

/// Pure classifiers for Claude JSONL entries that affect task and context state.
///
/// These helpers operate on already-decoded JSON dictionaries so parser tests can
/// exercise domain behavior without touching the filesystem or app runtime.
public enum ClaudeJSONLHeuristics {
    /// Check if a "user" JSONL entry is automated (tool result or system
    /// notification) versus a genuine human-typed message.
    public static func isAutomatedUserEntry(_ json: [String: Any]) -> Bool {
        // System-injected meta entries (Stop-hook feedback, goal markers,
        // command echoes) are never human-typed. Real transcripts carry them as
        // plain-string user entries with `isMeta: true`, and before this gate a
        // goal Stop hook's re-block on every stop attempt split one continuous
        // autonomous task at each re-block: timer reset, purple-best fragmented,
        // pending tool-use maps cleared (s111). Goal parsing has its own isMeta
        // gate in the parser and does not depend on this classification.
        if json["isMeta"] as? Bool == true { return true }
        guard let message = json["message"] as? [String: Any] else { return false }
        let content = message["content"]

        // Array content is always automated (tool_results, system blocks, etc.).
        if content is [[String: Any]] { return true }

        // String content: task-notification -> automated.
        if let text = content as? String {
            return text.hasPrefix("<task-notification>")
        }

        return false
    }

    /// Internal orchestration/relaunch prompts can be plain-string `user`
    /// entries, but they should not split one autonomous task into several.
    public static func isContinuationUserEntry(_ json: [String: Any]) -> Bool {
        guard let message = json["message"] as? [String: Any],
              let content = message["content"] as? String else {
            return false
        }

        return content.contains("There is no human at the keyboard.")
            || (content.hasPrefix("cd ") && content.contains("&& claude --dangerously-skip-permissions"))
    }

    /// Detect in-band slash commands that reset Claude's live conversation
    /// context while preserving cumulative session totals.
    public static func isClearCommandEntry(_ json: [String: Any]) -> Bool {
        guard let message = json["message"] as? [String: Any],
              let content = message["content"] as? String else {
            return false
        }

        return content.contains("<command-name>/clear</command-name>")
            || content.contains("<command-message>clear</command-message>")
    }

    /// Returns whether a user entry should establish a new displayed task.
    ///
    /// Automated entries never start tasks. Continuation prompts keep the
    /// existing task together, but can create task state when none exists yet.
    public static func shouldStartNewTaskForUser(
        isAutomatedUser: Bool,
        isContinuationUser: Bool,
        hasCurrentTaskStart: Bool
    ) -> Bool {
        !isAutomatedUser && (!isContinuationUser || !hasCurrentTaskStart)
    }

    /// Returns whether a user entry should establish a new human-visible turn.
    ///
    /// This mirrors task-start logic for the parser's turn-duration state:
    /// automated entries are ignored, and continuation prompts do not split an
    /// already-open turn.
    public static func shouldStartRealTurnForUser(
        isAutomatedUser: Bool,
        isContinuationUser: Bool,
        hasRealTurnStart: Bool
    ) -> Bool {
        !isAutomatedUser && (!isContinuationUser || !hasRealTurnStart)
    }

    /// Returns whether the latest assistant response should be treated as final.
    ///
    /// A response is final only after pending tool-use and post-tool assistant
    /// wait states are clear, the last assistant line was not a thinking-only
    /// block (the model is still mid-response after one), there is an assistant
    /// turn end date, and the file has been quiet long enough to pass the
    /// final-response grace window.
    public static func lastResponseWasFinal(
        lastAssistantHasToolUse: Bool,
        awaitingAssistantAfterToolResult: Bool,
        lastAssistantWasThinkingOnly: Bool = false,
        turnEndDate: Date?,
        fileAge: TimeInterval
    ) -> Bool {
        !lastAssistantHasToolUse
            && !awaitingAssistantAfterToolResult
            && !lastAssistantWasThinkingOnly
            && turnEndDate != nil
            && fileAge > DomainTiming.Claude.finalResponseGrace
    }

    /// The model name Claude Code stamps on its own placeholder assistant entries.
    public static let syntheticModel = "<synthetic>"

    /// Whether an `assistant` entry is Claude Code's own placeholder rather than
    /// a model response: an API error or limit notice ("You've hit your session
    /// limit · resets 6:20pm"), written with model `<synthetic>`, all-zero usage
    /// and `isApiErrorMessage: true`. It is not an API call, so it must never
    /// replace the latest model, context reading, context limit or effort, nor
    /// count as a response. Before s127 it did, and a 450K / 1M Opus row read
    /// "0 / 200K · 0% · <synthetic>" until the owner resumed after the reset.
    /// Its text still ends the turn (the session really did stop), so callers
    /// skip only the usage/model bookkeeping.
    public static func isSyntheticAssistantEntry(_ json: [String: Any]) -> Bool {
        guard json["type"] as? String == "assistant" else { return false }
        if (json["isApiErrorMessage"] as? Bool) == true { return true }
        let model = (json["message"] as? [String: Any])?["model"] as? String
        return model == syntheticModel
    }
}
