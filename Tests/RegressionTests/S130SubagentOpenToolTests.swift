import Foundation
import ClaudeVisualizerCore

// Session 130 — a Claude Code agent waiting on a long foreground command (a
// test run, `gh run watch`, an `until … sleep` loop) writes nothing to its
// transcript until the command ends. The 300s file-age safety net then counted
// it finished: j0000's "A16" disappeared from the counts and Blob World at
// ~12:40 while Claude Code still reported one agent pending, and came back
// when the command returned. The agent's open foreground tool call now
// stretches the net to the main turn's BOUNDED 15 min (F-054), so a hung
// agent still ends.

private func s130Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func s130Source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let text = try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8) else {
        fputs("FAIL: could not read source \(relative)\n", stderr)
        exit(1)
    }
    return text
}

private let s130Prompt = #"{"timestamp":"2026-09-25T10:20:07.000Z","type":"user","message":{"role":"user","content":"Rework PR 91"}}"#

private func s130ToolUse(_ id: String, name: String = "Bash", background: Bool = false) -> String {
    let input = name == "Bash"
        ? (background ? #"{"command":"make test","run_in_background":true}"# : #"{"command":"until tail -1 log | grep -q done; do sleep 5; done"}"#)
        : #"{"command":"tail -f log"}"#
    return #"{"timestamp":"2026-09-25T10:35:16.000Z","type":"assistant","message":{"model":"claude-opus-5-5","id":"msg_\#(id)","role":"assistant","content":[{"type":"tool_use","id":"\#(id)","name":"\#(name)","input":\#(input)}],"usage":{"input_tokens":2,"output_tokens":40}}}"#
}

private func s130ToolResult(_ id: String) -> String {
    #"{"timestamp":"2026-09-25T10:45:00.000Z","type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(id)","content":"done"}]}}"#
}

private func s130Write(_ lines: [String], to path: String) {
    try? (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
}

private func s130Append(_ lines: [String], to path: String) {
    guard let handle = FileHandle(forWritingAtPath: path) else { return }
    handle.seekToEndOfFile()
    handle.write(Data((lines.joined(separator: "\n") + "\n").utf8))
    try? handle.close()
}

private func s130Age(_ path: String, seconds: TimeInterval) {
    try? FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(-seconds)], ofItemAtPath: path
    )
}

func runS130SubagentOpenToolTests() {
    let regular = SubagentStatusRules.regularCompletionFileAge
    let extended = SubagentStatusRules.staleFileAge(hasOpenForegroundToolUse: true)

    // Rule: bounded extension.
    s130Expect(extended > regular, "an open foreground tool stretches the agent's staleness net")
    s130Expect(extended == DomainTiming.Claude.openForegroundToolWindow,
               "agents get the same bounded window as the main turn (F-054)")
    s130Expect(extended.isFinite && extended <= 30 * 60, "the stretch is bounded, never indefinite")
    s130Expect(SubagentStatusRules.staleFileAge(hasOpenForegroundToolUse: false) == regular,
               "with no open tool the net is unchanged")
    s130Expect(!SubagentStatusRules.didCompleteRegularSubagent(parentResolved: false, fileAge: regular + 100, hasOpenForegroundToolUse: true),
               "an agent quiet past 5 min inside an open command is still working")
    s130Expect(SubagentStatusRules.didCompleteRegularSubagent(parentResolved: false, fileAge: regular + 100, hasOpenForegroundToolUse: false),
               "an agent quiet past 5 min with nothing open is still finished by the safety net")
    s130Expect(SubagentStatusRules.didCompleteRegularSubagent(parentResolved: false, fileAge: extended + 1, hasOpenForegroundToolUse: true),
               "a hung command still ends the agent after the bounded window")
    s130Expect(SubagentStatusRules.didCompleteRegularSubagent(parentResolved: true, fileAge: 1, hasOpenForegroundToolUse: true),
               "the parent's completion notification always wins")

    // Parser: open / close across incremental reads.
    let path = NSTemporaryDirectory() + "s130-agent-\(UUID().uuidString).jsonl"
    defer { try? FileManager.default.removeItem(atPath: path) }
    s130Write([s130Prompt, s130ToolUse("toolu_fg")], to: path)
    let state = SubagentParserState()
    ConversationParser.parseSubagentIncremental(from: path, into: state)
    s130Expect(state.hasOpenForegroundToolUse, "a foreground tool_use without its result is open")

    // Snapshot: the real j0000 shape, 6.5 min quiet inside the command.
    s130Age(path, seconds: regular + 90)
    if let info = ConversationParser.subagentSnapshot(from: state, jsonlPath: path) {
        s130Expect(info.isActive && !info.didComplete,
                   "an agent quiet for 6.5 min inside an open command stays active (j0000 A16)")
    } else {
        s130Expect(false, "snapshot must exist for the agent transcript")
    }
    s130Age(path, seconds: extended + 60)
    if let info = ConversationParser.subagentSnapshot(from: state, jsonlPath: path) {
        s130Expect(!info.isActive && info.didComplete, "past the bounded window the open command no longer keeps it alive")
    }

    s130Append([s130ToolResult("toolu_fg")], to: path)
    ConversationParser.parseSubagentIncremental(from: path, into: state)
    s130Expect(!state.hasOpenForegroundToolUse, "the tool_result closes the call (read in a later increment)")
    s130Age(path, seconds: regular + 90)
    if let info = ConversationParser.subagentSnapshot(from: state, jsonlPath: path) {
        s130Expect(!info.isActive && info.didComplete, "with nothing open the 300s net applies as before")
    }

    // Background launches never extend.
    s130Append([s130ToolUse("toolu_bg", background: true), s130ToolUse("toolu_mon", name: "Monitor")], to: path)
    ConversationParser.parseSubagentIncremental(from: path, into: state)
    s130Expect(!state.hasOpenForegroundToolUse, "a background Bash or Monitor launch is not an open foreground call")

    // A plain message (SendMessage continuation / interrupt) clears stale calls.
    s130Append([s130ToolUse("toolu_orphan"), s130Prompt], to: path)
    ConversationParser.parseSubagentIncremental(from: path, into: state)
    s130Expect(!state.hasOpenForegroundToolUse, "a plain user message clears calls that never resolved")

    // Bounded memory.
    let bounded = SubagentParserState()
    for index in 0..<(SubagentParserState.maxPendingToolUses + 10) {
        bounded.recordPendingToolUse(id: "t\(index)", isBackground: false)
    }
    s130Expect(bounded.pendingToolUseIds.count <= SubagentParserState.maxPendingToolUses,
               "remembered open calls stay bounded")
    bounded.reset()
    s130Expect(bounded.pendingToolUseIds.isEmpty && bounded.pendingBackgroundToolUseIds.isEmpty,
               "reset clears open calls (a truncated transcript restarts from zero)")

    // Every path that applies the net passes the open-tool state.
    let scanner = s130Source("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
    s130Expect(scanner.contains("hasOpenForegroundToolUse: hasOpenTool"),
               "the 1-second fast scan honours the open-tool stretch (else it flips the agent off every second)")
    s130Expect(scanner.contains("hasOpenForegroundToolUse: state.hasOpenForegroundToolUse"),
               "workflow agents honour the open-tool stretch")
    s130Expect(!scanner.contains("< SubagentStatusRules.regularCompletionFileAge"),
               "no agent liveness check uses the bare 300s net any more")
}
