import Foundation

/// Pure rules for detecting "goal" signals from both providers (session 82,
/// re-modeled session 84).
///
/// - Codex has a first-class, STRUCTURED goal store (`~/.codex/goals_1.sqlite`,
///   table `thread_goals`) with a `status` enum — reliable in both directions.
/// - Claude has NO goal store. The goal exists only as transcript text:
///     SET  — a user message with `isMeta == true` beginning with a fixed
///            harness prefix ("A session-scoped Stop hook is now active …").
///     LIVE — every time Claude tries to stop while the condition is NOT met,
///            the goal Stop hook re-injects an isMeta "Stop hook feedback:\n
///            [<condition>]: <why unmet>" block and Claude keeps going.
///     END  — there is NO clear/met marker. Confirmed by sweeping every local
///            transcript (session 84): when the condition is met the hook simply
///            STOPS re-blocking and Claude is allowed to go idle. The SET marker
///            itself says "It auto-clears once the condition is met — do not tell
///            the user to run `/goal clear`". So end-detection cannot match a
///            phrase; it is inferred from the session reaching genuine idle (see
///            `claudeGoalResolution`).
public enum GoalRules {

    // MARK: - Claude (transcript isMeta markers)

    /// The exact harness sentence injected when a session-scoped goal is set.
    public static let claudeSetPrefix = "A session-scoped Stop hook is now active with condition:"

    /// If `text` (an isMeta user message) is a goal-SET marker, returns the
    /// objective string (may be empty if present-but-unparseable); else nil.
    public static func claudeGoalSet(isMeta: Bool, text: String) -> String? {
        guard isMeta, text.contains(claudeSetPrefix) else { return nil }
        // Objective is the first double-quoted span after "condition:".
        guard let condRange = text.range(of: "condition:") else { return "" }
        let after = text[condRange.upperBound...]
        guard let open = after.firstIndex(of: "\"") else { return "" }
        let rest = after[after.index(after: open)...]
        guard let close = rest.firstIndex(of: "\"") else { return "" }
        return String(rest[..<close])
    }

    /// The goal Stop hook re-injects this block every time Claude tries to stop
    /// while the condition is unmet:
    ///   "Stop hook feedback:\n[<condition>]: <why the condition isn't satisfied>"
    ///
    /// Other Stop hooks (e.g. channel-integrity) also emit "Stop hook feedback:"
    /// but WITHOUT the leading `[<condition>]:` bracket, so we gate on the bracket
    /// plus the word "condition". Seeing one proves the goal is STILL active and
    /// unmet, and lets us recover the objective when the SET marker has scrolled
    /// out of the incremental parser's window (transcript rotation).
    ///
    /// Returns the bracketed condition (objective) if this is a goal block; nil
    /// otherwise. (Note: the SET marker also mentions "`/goal clear`" in prose,
    /// so a text scan for `/goal clear` would false-match every SET — there is no
    /// reliable manual-clear marker to match either.)
    public static func claudeGoalBlockFeedback(isMeta: Bool, text: String) -> String? {
        guard isMeta else { return nil }
        guard text.contains("Stop hook feedback:") else { return nil }
        guard text.lowercased().contains("condition") else { return nil }
        // Don't mistake the SET marker (which contains "condition:") for a block.
        guard !text.contains(claudeSetPrefix) else { return nil }
        // The objective is the first `[...]` span.
        guard let open = text.firstIndex(of: "[") else { return nil }
        let afterOpen = text.index(after: open)
        guard afterOpen < text.endIndex,
              let close = text[afterOpen...].firstIndex(of: "]") else { return nil }
        return String(text[afterOpen..<close])
    }

    /// How a Claude goal resolves once its session is no longer working. There is
    /// no transcript clear-marker (see type docs), so a goal resolves the instant
    /// its session reaches genuine idle, and we tell accomplished from abandoned
    /// by HOW it idled:
    ///   - `accomplished` — the last assistant turn ended cleanly
    ///     (`lastResponseWasFinal`): the goal Stop hook ALLOWED the stop, which it
    ///     only does when the condition is met → fire the golden event.
    ///   - `abandoned` — the session parked mid-turn (awaiting a tool_result, an
    ///     interrupt, a thinking-only tail): the goal was dropped, not met → clear
    ///     it (so it doesn't stay sticky-active forever) but DON'T celebrate.
    ///   - `active` — still working.
    ///
    /// The post-SET-before-work window needs no special guard: a freshly-set goal
    /// keeps its JSONL fresh, so the session reads as `working` (sessionWorking ==
    /// true) until the agent actually pauses; and because finality requires the
    /// file to be quiet past the grace window, the hook's re-block (which fires in
    /// milliseconds and rewrites the file) keeps `lastResponseWasFinal` false
    /// throughout active pursuit — it only goes true once the hook STOPS blocking.
    /// A rare premature `abandoned` (e.g. a goal set as a session's very first
    /// message with a stale sidecar) self-heals: the next block-feedback re-sets
    /// `goalActive`. Crucially, this is also restart-safe — a parked goal session
    /// re-read after an app relaunch resolves from its transcript tail rather than
    /// staying stuck active forever.
    public enum ClaudeGoalResolution { case active, accomplished, abandoned }

    public static func claudeGoalResolution(
        sessionWorking: Bool,
        lastResponseWasFinal: Bool
    ) -> ClaudeGoalResolution {
        if sessionWorking { return .active }
        return lastResponseWasFinal ? .accomplished : .abandoned
    }

    // MARK: - Codex (sqlite thread_goals.status)

    /// Codex `thread_goals.status` values. Anything other than `complete` is a
    /// still-pending goal that keeps the branch "not done".
    public static func codexGoalIsActive(status: String) -> Bool {
        status.lowercased() != "complete"
    }

    public static func codexGoalIsComplete(status: String) -> Bool {
        status.lowercased() == "complete"
    }

    // MARK: - Golden "accomplished" transition (shared)

    /// A golden event fires when a goal we previously observed as ACTIVE is now
    /// gone/complete, while the session is still alive (so a plain session death
    /// doesn't masquerade as an accomplishment). `previouslyActive` must be a
    /// real prior observation (nil = first scan, never fires).
    ///
    /// For Claude, the caller pre-clears `previouslyActive` for an ABANDONED goal
    /// (via `claudeGoalResolution`) so only genuine accomplishments reach here.
    public static func goalJustAccomplished(
        previouslyActive: Bool?,
        nowActive: Bool,
        sessionAlive: Bool
    ) -> Bool {
        previouslyActive == true && !nowActive && sessionAlive
    }
}
