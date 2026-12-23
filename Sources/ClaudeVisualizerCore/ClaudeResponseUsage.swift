import Foundation

/// The one rule for counting Claude usage from a transcript (s127).
///
/// Claude Code writes ONE JSONL line per content block of an assistant
/// response (thinking, text, and each tool_use on its own line), and EVERY one
/// of those lines repeats `message.usage` for the same `message.id` — early
/// lines may carry only a partial `output_tokens`. Summing usage per LINE
/// therefore counts each response two to three times (a real transcript: 343
/// assistant lines, 127 responses, 124.5M summed per line vs 44.1M per
/// response). A response is counted ONCE: keyed on `message.id` (falling back
/// to the entry's `requestId`), keeping the MAX of each counter across its
/// lines, so a later line adds only what it grew by.
///
/// Shared by the usage-ledger importer (`CLILedgerReader.ClaudeState`) and the
/// app's own parsers (`ConversationParser` main + subagent transcripts), so the
/// weekly view and the ledger cannot disagree about what one response costs.
public enum ClaudeResponseUsage {

    /// The response a transcript line belongs to: `message.id`, else the
    /// entry's `requestId`. Nil when neither is present (old/hand-written
    /// transcripts) — such a line is its own response, counted as-is.
    public static func responseIdentity(message: [String: Any], entry: [String: Any]) -> String? {
        if let id = message["id"] as? String, !id.isEmpty { return id }
        if let id = entry["requestId"] as? String, !id.isEmpty { return id }
        return nil
    }

    /// One response's token counters (`reasoning` is optional: most lines do
    /// not report it).
    public struct Counters: Equatable, Sendable {
        public var input: Int64
        public var cacheWrite: Int64
        public var cacheRead: Int64
        public var output: Int64
        public var reasoning: Int64?

        public init(input: Int64, cacheWrite: Int64, cacheRead: Int64, output: Int64, reasoning: Int64? = nil) {
            self.input = input
            self.cacheWrite = cacheWrite
            self.cacheRead = cacheRead
            self.output = output
            self.reasoning = reasoning
        }

        public static let zero = Counters(input: 0, cacheWrite: 0, cacheRead: 0, output: 0)

        /// `input + cacheWrite + cacheRead + output` — the app's "tokens".
        public var total: Int64 { input + cacheWrite + cacheRead + output }

        /// What a repeated line of an already-counted response adds (never
        /// negative), and the counters to remember for it afterwards (the max
        /// of each counter seen so far).
        public static func growth(from prior: Counters, to observed: Counters) -> (delta: Counters, merged: Counters) {
            let delta = Counters(
                input: max(0, observed.input - prior.input),
                cacheWrite: max(0, observed.cacheWrite - prior.cacheWrite),
                cacheRead: max(0, observed.cacheRead - prior.cacheRead),
                output: max(0, observed.output - prior.output),
                reasoning: observed.reasoning.map { max(0, $0 - (prior.reasoning ?? 0)) }
            )
            var merged = prior
            merged.input = max(prior.input, observed.input)
            merged.cacheWrite = max(prior.cacheWrite, observed.cacheWrite)
            merged.cacheRead = max(prior.cacheRead, observed.cacheRead)
            merged.output = max(prior.output, observed.output)
            if let reasoning = observed.reasoning { merged.reasoning = max(prior.reasoning ?? 0, reasoning) }
            return (delta, merged)
        }
    }

    /// Incremental per-response counting for a parser that reads a transcript
    /// in pieces. The lines of one response are adjacent (possibly with the
    /// tool_result of an earlier block in between), so remembering the last
    /// few responses is enough to recognise a repeat even when its lines
    /// straddle two reads. BOUNDED: only the `capacity` most recent responses
    /// are kept, oldest evicted first.
    public struct Tracker: Sendable {
        public static let defaultCapacity = 32

        public let capacity: Int
        private var counted: [String: Counters] = [:]
        private var order: [String] = []

        public init(capacity: Int = Tracker.defaultCapacity) {
            self.capacity = max(1, capacity)
        }

        /// Number of responses currently remembered (never above `capacity`).
        public var rememberedCount: Int { order.count }

        /// Record one line's counters and return what it adds to the totals:
        /// the whole line for a new (or unidentified) response, only the growth
        /// for a repeat.
        public mutating func record(responseID: String?, observed: Counters) -> Counters {
            guard let responseID else { return observed }
            if let prior = counted[responseID] {
                let step = Counters.growth(from: prior, to: observed)
                counted[responseID] = step.merged
                return step.delta
            }
            counted[responseID] = observed
            order.append(responseID)
            if order.count > capacity {
                let evicted = order.removeFirst()
                counted.removeValue(forKey: evicted)
            }
            return observed
        }

        public mutating func reset() {
            counted = [:]
            order = []
        }
    }
}

/// A week's Claude usage for one transcript tree (tokens = input + cache
/// write + cache read + output, API-equivalent cost). Used to add a session's
/// subagent transcripts to its weekly row.
public struct ClaudeUsageTotals: Equatable, Sendable {
    public var tokens: Int
    public var cost: Double
    public var unpricedTokens: Int
    public var cacheCreation: Int
    public var cacheRead: Int
    public var inputTokens: Int

    public init(tokens: Int = 0, cost: Double = 0, cacheCreation: Int = 0, cacheRead: Int = 0, inputTokens: Int = 0,
                unpricedTokens: Int = 0) {
        self.tokens = tokens
        self.cost = cost
        self.unpricedTokens = unpricedTokens
        self.cacheCreation = cacheCreation
        self.cacheRead = cacheRead
        self.inputTokens = inputTokens
    }

    public static let zero = ClaudeUsageTotals()

    public static func + (lhs: ClaudeUsageTotals, rhs: ClaudeUsageTotals) -> ClaudeUsageTotals {
        ClaudeUsageTotals(
            tokens: lhs.tokens + rhs.tokens,
            cost: lhs.cost + rhs.cost,
            cacheCreation: lhs.cacheCreation + rhs.cacheCreation,
            cacheRead: lhs.cacheRead + rhs.cacheRead,
            inputTokens: lhs.inputTokens + rhs.inputTokens,
            unpricedTokens: lhs.unpricedTokens + rhs.unpricedTokens
        )
    }

    public static func += (lhs: inout ClaudeUsageTotals, rhs: ClaudeUsageTotals) {
        lhs = lhs + rhs
    }
}

/// Subagent transcripts of one Claude session: Task-tool agents at
/// `<sessionDir>/subagents/agent-*.jsonl` and Workflow-tool agents at
/// `<sessionDir>/subagents/workflows/<wfid>/agent-*.jsonl`. They are real API
/// calls that appear in NO main transcript (verified s127: no `isSidechain`
/// assistant lines and no usage-bearing `progress` entries in current main
/// transcripts), so adding them to a session's weekly usage cannot double
/// count.
public enum ClaudeSubagentTranscripts {

    /// Every agent transcript under one session dir, sorted for stable order.
    public static func paths(sessionDir: String, fileManager fm: FileManager = .default) -> [String] {
        let subagentsDir = "\(sessionDir)/subagents"
        guard let entries = try? fm.contentsOfDirectory(atPath: subagentsDir) else { return [] }
        var paths: [String] = []
        for entry in entries where isAgentTranscript(entry) {
            paths.append("\(subagentsDir)/\(entry)")
        }
        let workflowsDir = "\(subagentsDir)/workflows"
        for wfid in (try? fm.contentsOfDirectory(atPath: workflowsDir)) ?? [] {
            let wfDir = "\(workflowsDir)/\(wfid)"
            for entry in (try? fm.contentsOfDirectory(atPath: wfDir)) ?? [] where isAgentTranscript(entry) {
                paths.append("\(wfDir)/\(entry)")
            }
        }
        return paths.sorted()
    }

    static func isAgentTranscript(_ name: String) -> Bool {
        name.hasPrefix("agent-") && name.hasSuffix(".jsonl")
    }

    /// Whether a file can hold any line inside `[weekStart, weekEnd)`: a file
    /// last written before the week starts, or created at/after it ends, cannot.
    /// Lets a whole-week re-parse skip the many long-finished agent files.
    public static func mayOverlapWeek(path: String, weekStart: Date, weekEnd: Date?, fileManager fm: FileManager = .default) -> Bool {
        guard let attrs = try? fm.attributesOfItem(atPath: path) else { return false }
        if let modified = attrs[.modificationDate] as? Date, modified < weekStart { return false }
        if let weekEnd, let created = attrs[.creationDate] as? Date, created >= weekEnd { return false }
        return true
    }

    /// One-shot week usage of every subagent transcript under the given
    /// session dirs (deduplicated), each response counted once. For whole-file
    /// passes (dead-session finalize, closed-summary reconcile, bootstrap).
    public static func weeklyUsage(sessionDirs: [String], weekStart: Date, weekEnd: Date? = nil) -> ClaudeUsageTotals {
        var total = ClaudeUsageTotals.zero
        var seen = Set<String>()
        for sessionDir in sessionDirs {
            for path in paths(sessionDir: sessionDir) where seen.insert(path).inserted {
                guard mayOverlapWeek(path: path, weekStart: weekStart, weekEnd: weekEnd) else { continue }
                autoreleasepool {
                    let state = SubagentParserState()
                    ConversationParser.parseSubagentIncremental(from: path, into: state, weekStart: weekStart, weekEnd: weekEnd)
                    total += state.weeklyUsage
                }
            }
        }
        return total
    }
}
