import Foundation

public enum SubagentStatusRules {
    public static let regularCompletionFileAge: TimeInterval = DomainTiming.Subagent.regularCompletionFileAge

    /// Retained completed history per parent. Live agents have a separate high
    /// safety ceiling; a small history budget must never hide a live fan-out.
    public static let workflowDisplayCap = 24
    public static let liveChildSafetyCap = 200

    /// Slack between an agent's last transcript write and the parent recording
    /// its completion notification (the notification lands just AFTER the
    /// agent's final line; this only absorbs clock/ordering jitter).
    public static let resumedAfterCompletionGrace: TimeInterval = 5

    /// Whether a recorded completion still describes the agent (s127). An agent
    /// resumed with SendMessage writes into the SAME transcript after its first
    /// completion notification; honoring that stale notification showed a
    /// running agent as finished ("1 agent" while three were working). The
    /// completion holds unless the transcript moved on past it; the next
    /// notification re-closes the agent with a newer date, and the file-age
    /// safety net still bounds a resumed agent that dies silently.
    public static func completionIsCurrent(completedAt: Date?, lastWrite: Date?) -> Bool {
        guard let completedAt, let lastWrite else { return true }
        return lastWrite <= completedAt.addingTimeInterval(resumedAfterCompletionGrace)
    }

    /// A regular file-based subagent is done when the parent has recorded its
    /// tool_result, or when the JSONL has gone stale past the safety net.
    ///
    /// `end_turn` / `stop_sequence` deliberately do NOT count: those are the
    /// normal terminal states for any successful subagent transcript and fire
    /// 1-3 seconds before the parent records the tool_result. Treating them as
    /// completion signals causes short-lived parallel agents (e.g. session
    /// close runs) to flash from spawn straight to dead without ever being
    /// shown as `working`.
    ///
    /// While the agent has a foreground tool call open (s130) the net is the
    /// bounded `openForegroundToolFileAge` instead: a running command writes no
    /// transcript lines, and the 300s net dropped working agents mid-command.
    public static func didCompleteRegularSubagent(
        parentResolved: Bool,
        fileAge: TimeInterval,
        hasOpenForegroundToolUse: Bool
    ) -> Bool {
        parentResolved || fileAge >= staleFileAge(hasOpenForegroundToolUse: hasOpenForegroundToolUse)
    }

    /// The file-age safety net for a regular or workflow subagent (s130).
    public static func staleFileAge(hasOpenForegroundToolUse: Bool) -> TimeInterval {
        hasOpenForegroundToolUse
            ? max(regularCompletionFileAge, DomainTiming.Subagent.openForegroundToolFileAge)
            : regularCompletionFileAge
    }

    /// Merge regular file-based subagents found from multiple possible parent
    /// session directories during Claude transcript rotation.
    public static func normalizeRegularSubagents(_ agents: [SubagentInfo]) -> [SubagentInfo] {
        var byId: [String: SubagentInfo] = [:]
        for agent in agents {
            if let existing = byId[agent.id] {
                if shouldReplace(existing: existing, candidate: agent) {
                    byId[agent.id] = agent
                }
            } else {
                byId[agent.id] = agent
            }
        }

        // Sort by (startDate, id) so labels reflect spawn order. After byId
        // dedup the ids are unique, so the previous `id`-first comparator
        // turned the `startDate` tie-breaker into dead code and rendered
        // "Agent 1/2/3" in arbitrary UUID-string order. Matches the
        // `(startedAt, id)` convention in `SameCwdGrouping.nameClaudeChildren`
        // / `nameCodexChildren`.
        return byId.values.sorted { lhs, rhs in
            let lhsStart = lhs.startDate ?? .distantPast
            let rhsStart = rhs.startDate ?? .distantPast
            if lhsStart != rhsStart { return lhsStart < rhsStart }
            return lhs.id < rhs.id
        }.enumerated().map { idx, agent in
            // Relabel a COPY: rebuilding field by field silently dropped
            // `effort` and `toolUseCount` (s109) and would drop any field added
            // later.
            var copy = agent
            copy.displayName = "Agent \(idx + 1)"
            return copy
        }
    }

    /// Workflow-tool subagents live under `subagents/workflows/<wfid>/` and are
    /// NOT spawned via the parent's `Agent` tool, so there is no parent
    /// `tool_result` to mark them done. Each `Workflow` run writes a
    /// `journal.jsonl` whose `{"type":"result","agentId":...}` line is recorded
    /// when an agent finishes — that is the authoritative completion signal,
    /// playing the same role for workflow agents that `parentResolved` plays for
    /// regular file-based subagents. Returns the set of agentIds that have a
    /// recorded `result`.
    public static func workflowCompletedAgentIds(journalLines: [String]) -> Set<String> {
        var completed: Set<String> = []
        for line in journalLines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["type"] as? String == "result",
                  let agentId = obj["agentId"] as? String,
                  !agentId.isEmpty else { continue }
            completed.insert(agentId)
        }
        return completed
    }

    /// Hermes parents accrue unbounded dead delegations; keep 24 historical
    /// children plus up to 200 live ones. Peer children are nested inside a
    /// root, not counted against the 56-root publication budget.
    public static let hermesChildDisplayCap = workflowDisplayCap

    /// Chooses up to 200 active children plus `cap` most-recent dead children.
    /// Callers render survivors in spawn order, not priority order.
    public static func surfacedChildIDs(
        candidates: [(id: String, isActive: Bool, lastActiveAt: Date?)],
        cap: Int = hermesChildDisplayCap
    ) -> Set<String> {
        let prioritized = candidates.sorted { lhs, rhs in
            if lhs.isActive != rhs.isActive { return lhs.isActive }
            let lhsLast = lhs.lastActiveAt ?? .distantPast
            let rhsLast = rhs.lastActiveAt ?? .distantPast
            if lhsLast != rhsLast { return lhsLast > rhsLast }
            return lhs.id < rhs.id
        }
        let active = prioritized.filter(\.isActive).prefix(liveChildSafetyCap)
        let history = prioritized.filter { !$0.isActive }.prefix(cap)
        return Set((active + history).map(\.id))
    }

    /// Dedup, order, cap retained history (not live agents), and label
    /// workflow-tool subagents. Numbering follows spawn order among survivors.
    public static func normalizeWorkflowSubagents(
        _ agents: [SubagentInfo],
        cap: Int = workflowDisplayCap
    ) -> [SubagentInfo] {
        var byId: [String: SubagentInfo] = [:]
        for agent in agents {
            if let existing = byId[agent.id] {
                if shouldReplace(existing: existing, candidate: agent) {
                    byId[agent.id] = agent
                }
            } else {
                byId[agent.id] = agent
            }
        }

        let spawnOrdered = byId.values.sorted { lhs, rhs in
            let lhsStart = lhs.startDate ?? .distantPast
            let rhsStart = rhs.startDate ?? .distantPast
            if lhsStart != rhsStart { return lhsStart < rhsStart }
            return lhs.id < rhs.id
        }

        let keep = surfacedChildIDs(
            candidates: spawnOrdered.map { (id: $0.id, isActive: $0.isActive, lastActiveAt: $0.lastActiveDate) },
            cap: cap
        )
        let surfaced = spawnOrdered.filter { keep.contains($0.id) }

        return surfaced.enumerated().map { idx, agent in
            // Relabel a COPY. Rebuilding the value field by field silently
            // dropped `effort` and `toolUseCount` (s109): the initializer's
            // defaulted parameters make every forgotten field a data loss.
            var copy = agent
            copy.displayName = "Workflow agent \(idx + 1)"
            return copy
        }
    }

    /// Week-window count of workflow-tool agent spawns. Workflow agents are
    /// never spawned via the parent's `Agent` tool, so the transcript parser's
    /// `weeklySubagentsSpawned` cannot see them; the spawn date comes from the
    /// agent's own file instead (the workflow journal carries no per-event
    /// timestamps). Dates must cover the FULL discovered set, not the
    /// `workflowDisplayCap`-capped displayed set. `weekEnd == nil` means
    /// open-ended (the live current week), matching the parser's `isInWeek`.
    public static func workflowWeeklySpawnCount(
        agentStartDates: [Date],
        weekStart: Date,
        weekEnd: Date? = nil
    ) -> Int {
        agentStartDates.filter { date in
            date >= weekStart && (weekEnd.map { date < $0 } ?? true)
        }.count
    }

    private static func shouldReplace(existing: SubagentInfo, candidate: SubagentInfo) -> Bool {
        if candidate.isActive != existing.isActive {
            return candidate.isActive
        }
        if candidate.didComplete != existing.didComplete {
            return !candidate.didComplete
        }
        let candidateLast = candidate.lastActiveDate ?? .distantPast
        let existingLast = existing.lastActiveDate ?? .distantPast
        if candidateLast != existingLast {
            return candidateLast > existingLast
        }
        return candidate.tokenCount > existing.tokenCount
    }
}
