import Foundation
import ClaudeVisualizerCore

// Session 127 — an agent resumed with SendMessage writes into the SAME
// transcript after its first completion notification. Honoring that stale
// notification showed running agents as finished ("1 agent" while three were
// working). Completion now holds only while the transcript has not moved past
// the latest notification.

private func s127ResumedExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

func runS127ResumedAgentTests() {
    let completedAt = Date(timeIntervalSince1970: 1_790_000_000)

    s127ResumedExpect(
        SubagentStatusRules.completionIsCurrent(completedAt: completedAt, lastWrite: completedAt.addingTimeInterval(-3)),
        "an agent whose last write precedes its completion notification is finished"
    )
    s127ResumedExpect(
        SubagentStatusRules.completionIsCurrent(completedAt: completedAt, lastWrite: completedAt.addingTimeInterval(2)),
        "a write within the grace window of the notification is ordering jitter, not a resume"
    )
    s127ResumedExpect(
        !SubagentStatusRules.completionIsCurrent(completedAt: completedAt, lastWrite: completedAt.addingTimeInterval(60)),
        "an agent that kept writing after its completion notification was resumed and is not finished"
    )
    s127ResumedExpect(
        SubagentStatusRules.completionIsCurrent(completedAt: nil, lastWrite: completedAt),
        "a completion without a recorded date (legacy shape) still holds"
    )

    // Parser: the LATEST notification date is kept, so a resumed agent's second
    // completion re-closes it.
    let path = NSTemporaryDirectory() + "s127-resumed-\(UUID().uuidString).jsonl"
    let first = #"{"timestamp":"2026-09-24T11:00:00.000Z","type":"user","message":{"role":"user","content":"<task-notification>\n<task-id>aresumed01</task-id>\n<status>completed</status>\n</task-notification>"}}"#
    let second = #"{"timestamp":"2026-09-24T11:30:00.000Z","type":"queue-operation","content":"<task-notification>\n<task-id>aresumed01</task-id>\n<status>completed</status>\n</task-notification>"}"#
    try? (first + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    let state = IncrementalParserState()
    ConversationParser.parseIncremental(from: path, into: state)
    let firstDate = state.agentCompletionDates["aresumed01"]
    s127ResumedExpect(state.completedAgentIds.contains("aresumed01") && firstDate != nil,
                      "a completion notification records the agent and its date")
    if let handle = FileHandle(forWritingAtPath: path) {
        handle.seekToEndOfFile()
        handle.write(Data((second + "\n").utf8))
        try? handle.close()
    }
    ConversationParser.parseIncremental(from: path, into: state)
    if let firstDate, let latest = state.agentCompletionDates["aresumed01"] {
        s127ResumedExpect(latest.timeIntervalSince(firstDate) == 1800,
                          "a later notification (resumed agent finishing again) advances the completion date")
    } else {
        s127ResumedExpect(false, "completion date must survive a second notification")
    }
    try? FileManager.default.removeItem(atPath: path)
}

// The Lab node box and other self-hosted routes chart as "Local", not a raw "lab-node".
func runS127LocalProviderLabelTests() {
    for raw in ["lab-node", "lab-node-local", "self-hosted"] {
        s127ResumedExpect(UsageHistoryLabels.provider(raw).key == "local",
                          "\(raw) must chart as the Local provider")
    }
    s127ResumedExpect(UsageHistoryLabels.provider("deepseek").key == "deepseek",
                      "a hosted provider keeps its own family")
}
