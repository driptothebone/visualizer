import Foundation
import ClaudeVisualizerCore

/// Off-main home for WHOLE-FILE transcript parses: the launch bootstrap, the
/// week-boundary from-zero catch-up, dead-session finalize, and closed-summary
/// reconciliation (F-092). Steady-state incremental reads stay on the scanner —
/// they only touch newly appended bytes and are cheap.
///
/// Deliberately its own actor, NOT a method on `ClaudeProviderScanService` /
/// `CodexProviderScanService`: those sit on the 1-second fast-scan hot path,
/// and a multi-second 100+ MB parse queued on them would stall every fast tick
/// behind it (the s111 wedged-pgrep lesson, in actor-contention form).
actor TranscriptParseService {

    /// Full Claude transcript parse from byte 0.
    func parseConversation(
        at jsonlPath: String,
        weekStart: Date? = nil,
        weekEnd: Date? = nil,
        forceFinalizeOpenTurn: Bool = false
    ) -> ConversationStats {
        autoreleasepool {
            ConversationParser.parse(
                from: jsonlPath,
                weekStart: weekStart,
                weekEnd: weekEnd,
                forceFinalizeOpenTurn: forceFinalizeOpenTurn
            )
        }
    }

    /// From-zero catch-up state for a LIVE Claude transcript (relaunch, week
    /// boundary). Built entirely off-main; the caller publishes it into
    /// `parserStates` only once complete, so the 1-second fast scan can never
    /// observe a half-parsed state (a missing state already reads as
    /// not-active there).
    func bootstrapParserState(jsonlPath: String, weekStart: Date) -> IncrementalParserState {
        let state = IncrementalParserState()
        autoreleasepool {
            ConversationParser.parseIncremental(from: jsonlPath, into: state, weekStart: weekStart)
        }
        return state
    }

    /// One-shot week usage of every subagent transcript (Task + Workflow
    /// agents) under the given session dirs, each response counted once — for
    /// dead-session finalize, closed-summary reconcile and bootstrap (s127).
    func subagentWeeklyUsage(
        sessionDirs: [String],
        weekStart: Date,
        weekEnd: Date? = nil
    ) -> ClaudeUsageTotals {
        ClaudeSubagentTranscripts.weeklyUsage(sessionDirs: sessionDirs, weekStart: weekStart, weekEnd: weekEnd)
    }

    /// Incremental per-file states for LIVE sessions' subagent week usage,
    /// keyed by transcript path. Separate from the scanner's Agents-panel
    /// states on purpose: those are not week-scoped and the Workflow set is
    /// display-capped (`workflowDisplayCap`), while the weekly total must
    /// cover every agent. Only new bytes are read after the first pass, and
    /// the first pass runs here, off-main (a relaunch meets whole agent trees).
    private var liveSubagentStates: [String: SubagentParserState] = [:]
    private var liveSubagentWeekStart: Date?

    func liveSubagentWeeklyUsage(sessionDirs: [String], weekStart: Date) -> ClaudeUsageTotals {
        if liveSubagentWeekStart != weekStart {
            liveSubagentStates.removeAll()
            liveSubagentWeekStart = weekStart
        }
        var total = ClaudeUsageTotals.zero
        var seen = Set<String>()
        for sessionDir in sessionDirs {
            for path in ClaudeSubagentTranscripts.paths(sessionDir: sessionDir) where seen.insert(path).inserted {
                let state: SubagentParserState
                if let existing = liveSubagentStates[path] {
                    state = existing
                } else {
                    // A file last written before the week began holds no
                    // in-week usage; it is picked up if it is ever appended to.
                    guard ClaudeSubagentTranscripts.mayOverlapWeek(path: path, weekStart: weekStart, weekEnd: nil) else {
                        continue
                    }
                    state = SubagentParserState()
                    liveSubagentStates[path] = state
                }
                autoreleasepool {
                    ConversationParser.parseSubagentIncremental(from: path, into: state, weekStart: weekStart)
                }
                total += state.weeklyUsage
            }
        }
        return total
    }

    /// Drop cached states for session dirs no longer live, so the cache stays
    /// bounded by the live sessions' agent trees.
    func retainLiveSubagentUsage(sessionDirs: Set<String>) {
        liveSubagentStates = liveSubagentStates.filter { path, _ in
            guard let range = path.range(of: "/subagents/") else { return false }
            return sessionDirs.contains(String(path[..<range.lowerBound]))
        }
    }

    /// Full Codex rollout parse from byte 0.
    func parseFullCodexStats(
        from jsonlPath: String,
        weekStart: Date,
        weekEnd: Date? = nil
    ) -> ConversationStats {
        autoreleasepool {
            let state = CodexParserState()
            CodexParser.parseIncremental(from: jsonlPath, into: state, weekStart: weekStart, weekEnd: weekEnd)
            return CodexParser.snapshot(from: state, jsonlPath: jsonlPath, weekStart: weekStart)
        }
    }

    /// Rollout display identity (cwd basename + startedAt) for bootstrap
    /// summaries — a whole-file read, so it lives off-main with its siblings
    /// and reads the file once for both fields.
    func codexRolloutIdentity(from jsonlPath: String) -> (displayName: String?, startedAt: Date?) {
        autoreleasepool {
            let state = CodexParserState()
            CodexParser.parseIncremental(from: jsonlPath, into: state)
            let displayName: String?
            if let cwd = state.cwd, !cwd.isEmpty {
                displayName = (cwd as NSString).lastPathComponent
            } else {
                displayName = nil
            }
            return (displayName, state.startedAt)
        }
    }
}
