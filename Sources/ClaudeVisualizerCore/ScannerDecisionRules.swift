import Foundation

/// Pure scanner decisions shared by the app coordinator and regression tests.
public enum ScannerDecisionRules {
    /// Claude's live session JSON exposes an authoritative busy/idle state.
    /// Prefer that over JSONL quiet-time inference when present; fall back to
    /// parser activity for older or missing session metadata.
    ///
    /// The CLI writes the sidecar on idle↔busy transitions, not continuously,
    /// so `updatedAt` can lag the real state by minutes. Apply the same
    /// staleness rule to every status value: trust the sidecar only when its
    /// `updatedAt` is strictly newer than the JSONL's last write — otherwise
    /// the JSONL is the more recent evidence and the parser owns the call.
    /// In particular, a stale `idle` left from a finished task must not block
    /// a freshly resumed session from being reported as working.
    public static func claudeSessionIsWorking(
        parserTaskIsActive: Bool,
        processStatus: String?,
        sessionJSONUpdatedAt: Date? = nil,
        jsonlLastWrittenAt: Date? = nil,
        now: Date = Date(),
        sidecarTrustWindow: TimeInterval = DomainTiming.Claude.sidecarTrustWindow
    ) -> Bool {
        guard let normalized = processStatus?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return parserTaskIsActive
        }
        let statusIsFresh = statusIsNewerThanJSONL(
            sessionJSONUpdatedAt: sessionJSONUpdatedAt,
            jsonlLastWrittenAt: jsonlLastWrittenAt
        )
        if normalized == "idle" {
            if statusIsFresh { return false }
            return parserTaskIsActive
        }
        if normalized == "busy" || normalized == "shell" {
            // A `busy`/`shell` status only proves work when it is genuinely
            // recent. The sidecar lands a few ms after the turn's final JSONL
            // entry, so a FINISHED session keeps a `shell`/`busy` status that is
            // marginally newer than its now-frozen JSONL — "newer than JSONL"
            // alone would pin it working forever (vector_09: a permanent jobbot
            // background `shell` shown working for 9.5h after finishing at 22:42).
            // Require the sidecar to also be recent in absolute terms; once both
            // the sidecar and the JSONL are stale, defer to the parser (which
            // reports a quiet old transcript as not-active). A real in-progress
            // turn keeps the JSONL fresh — then `statusIsFresh` is false and the
            // parser owns the call anyway — so this never clips active work.
            if statusIsFresh {
                if let updatedAt = sessionJSONUpdatedAt,
                   now.timeIntervalSince(updatedAt) > sidecarTrustWindow {
                    return parserTaskIsActive
                }
                return true
            }
            return parserTaskIsActive
        }
        return parserTaskIsActive
    }

    /// `true` when the session JSON's `updatedAt` is strictly newer than the
    /// JSONL's last write. Missing JSONL mtime counts as "no parser evidence
    /// yet" so any present session JSON wins. Missing session JSON `updatedAt`
    /// means we have no fresh status — caller falls back to the parser.
    private static func statusIsNewerThanJSONL(
        sessionJSONUpdatedAt: Date?,
        jsonlLastWrittenAt: Date?
    ) -> Bool {
        guard let updatedAt = sessionJSONUpdatedAt else { return false }
        guard let jsonlMTime = jsonlLastWrittenAt else { return true }
        return updatedAt > jsonlMTime
    }

    /// Counts active child agents. This includes SDK/process children,
    /// workflow-tool subagents, and regular file-based Agent runs.
    /// Claude async Agent launches can leave the parent's main transcript idle
    /// while the child JSONL keeps working, so every active child must keep the
    /// branch out of bare `Available` and block premature Recent Events.
    public static func activeChildAgentCount(in subagents: [SubagentInfo]) -> Int {
        subagents.reduce(0) { acc, agent in
            guard agent.isActive else { return acc }
            return acc + 1
        }
    }

    /// Lightweight parser fallback for the one-second scan. The preserved
    /// autonomous-run start is intentionally not an input: an idle parent keeps
    /// that start while child agents work, but it is not evidence that the
    /// parent's own turn remains active.
    ///
    /// `hasOpenForegroundToolUse` must mirror the full scan's F-054 window
    /// extension: a blocking foreground tool (long build / slow shell) emits no
    /// JSONL while it runs, so the full scan keeps the turn active for up to
    /// `openForegroundToolWindow` (15 min, bounded). Without the same extension
    /// here, the one-second scan flips the session to Available past 300s of
    /// quiet and the three-second full scan flips it back — a visible
    /// working↔available blink for the entire remainder of the tool run.
    public static func fastScanParserFallbackActive(
        mainTurnWasActive: Bool,
        jsonlFileAge: TimeInterval,
        activeWindow: TimeInterval = DomainTiming.Claude.activeToolWindow,
        hasOpenForegroundToolUse: Bool = false,
        openForegroundToolWindow: TimeInterval = DomainTiming.Claude.openForegroundToolWindow
    ) -> Bool {
        let window = hasOpenForegroundToolUse
            ? max(activeWindow, openForegroundToolWindow)
            : activeWindow
        return mainTurnWasActive && jsonlFileAge >= 0 && jsonlFileAge < window
    }

    /// `claude --print --no-session-persistence` processes can be live without
    /// any `~/.claude/sessions/*.json` registration. Only those unregistered
    /// PIDs should be surfaced as process agents; registered PIDs remain roots.
    public static func unregisteredClaudeProcessPids(
        livePids: [Int],
        registeredSessionPids: Set<Int>
    ) -> [Int] {
        Array(Set(livePids).subtracting(registeredSessionPids)).sorted()
    }

    /// Maximum PPID-chain depth walked by `SessionScanner` when resolving the
    /// parent session of a synthetic SDK process. Centralized so the impure
    /// walker and any regression coverage agree on the bound.
    public static let syntheticSdkParentMaxDepth: Int = 15

    /// Resolve a synthetic SDK process's parent session from its PPID chain.
    ///
    /// The caller walks the process tree (sysctl) and supplies the resulting
    /// PPID sequence — innermost ancestor first, root last — along with the
    /// set of registered Claude session PIDs. This helper returns the first
    /// PPID that matches a registered session, or `nil` when the chain
    /// reaches a non-session root.
    ///
    /// There is deliberately no "most recently started session" fallback: a
    /// PPID chain that does not contain a session PID belongs to a process
    /// outside the visualizer's scope (e.g. a `jobbot run-daemon` spawning
    /// autonomous `claude --print` SDK runs from launchd). Attaching those
    /// orphans to a coincidental "newest session" produced the F-031
    /// misattribution where idle branches surfaced a phantom `Available · 1 agent`
    /// badge driven entirely by an unrelated daemon.
    public static func syntheticSdkParentPid(
        ppidChain: [Int],
        registeredSessionPids: Set<Int>
    ) -> Int? {
        for ppid in ppidChain where registeredSessionPids.contains(ppid) {
            return ppid
        }
        return nil
    }

    /// Minimal candidate data needed to decide which duplicate live session row wins.
    public struct SessionCandidate: Equatable {
        public let pid: Int
        public let startedAt: Date
        public let jsonlLastModifiedAt: Date?
        public let isDirectMatch: Bool

        public init(
            pid: Int,
            startedAt: Date,
            jsonlLastModifiedAt: Date?,
            isDirectMatch: Bool
        ) {
            self.pid = pid
            self.startedAt = startedAt
            self.jsonlLastModifiedAt = jsonlLastModifiedAt
            self.isDirectMatch = isDirectMatch
        }
    }

    /// Prefer direct metadata matches, then newer transcript activity, then newer session starts, then larger PID.
    public static func shouldReplaceSessionCandidate(
        existing: SessionCandidate,
        candidate: SessionCandidate
    ) -> Bool {
        if candidate.isDirectMatch != existing.isDirectMatch {
            return candidate.isDirectMatch
        }
        if candidate.jsonlLastModifiedAt != existing.jsonlLastModifiedAt {
            return (candidate.jsonlLastModifiedAt ?? .distantPast) > (existing.jsonlLastModifiedAt ?? .distantPast)
        }
        if candidate.startedAt != existing.startedAt {
            return candidate.startedAt > existing.startedAt
        }
        return candidate.pid > existing.pid
    }

    /// Tight activity rule for same-CWD Claude headless child transcripts.
    public static func claudeHeadlessChildIsWorking(
        currentTaskIsActive: Bool,
        hasPendingToolCall: Bool,
        jsonlFileAge: TimeInterval
    ) -> Bool {
        if !currentTaskIsActive { return false }
        if !hasPendingToolCall && jsonlFileAge > DomainTiming.Claude.headlessChildNoToolQuietWindow {
            return false
        }
        return true
    }

    /// The kind of Claude session listed under a root as its `process`
    /// agent (a headless child).
    public enum FoldedClaudeChild: Equatable {
        /// A newer session in the root's folder (same-folder grouping).
        case sameFolder
        /// A session the root started as a subprocess (#15,
        /// `SubprocessChildRules`).
        case subprocess
    }

    /// How a Claude session listed under a root as its `process` agent reads.
    public struct FoldedClaudeChildActivity: Equatable {
        /// The child's own turn is working.
        public let turnIsWorking: Bool
        /// Agents the child started that are still working.
        public let activeAgentCount: Int

        public init(turnIsWorking: Bool, activeAgentCount: Int) {
            self.turnIsWorking = turnIsWorking
            self.activeAgentCount = activeAgentCount
        }

        /// The `process` agent is working: its own turn or work it delegated
        /// (`OperationalRules.hasActiveWork`, the rule a root follows).
        public var isWorking: Bool {
            OperationalRules.hasActiveWork(currentTaskIsActive: turnIsWorking,
                                           activeChildAgentCount: activeAgentCount)
        }
    }

    /// The one rule for a Claude headless child's activity, on the Mac and in
    /// the Linux collector (#15 review pass 1). Listing a session under a root
    /// must not lose work it shows as a root:
    ///
    /// - Its own turn: a same-folder child keeps the tight quiet cutoff
    ///   (`claudeHeadlessChildIsWorking`). A subprocess child keeps the
    ///   activity its session already resolved (`currentTaskIsActive`, from
    ///   `claudeSessionIsWorking`: the live record, then the parser), the
    ///   same answer it gives as a root. A first response or a thinking phase
    ///   can stay quiet for longer than the cutoff while the live record
    ///   still says busy.
    /// - Its agents: an agent the child started (`activeAgentCount`, the
    ///   child's own active agents) keeps the child working after its own
    ///   turn ended, as it keeps a root out of bare Available.
    public static func foldedClaudeChildActivity(
        kind: FoldedClaudeChild,
        currentTaskIsActive: Bool,
        hasPendingToolCall: Bool,
        jsonlFileAge: TimeInterval,
        activeAgentCount: Int
    ) -> FoldedClaudeChildActivity {
        let turnIsWorking: Bool
        switch kind {
        case .sameFolder:
            turnIsWorking = claudeHeadlessChildIsWorking(
                currentTaskIsActive: currentTaskIsActive,
                hasPendingToolCall: hasPendingToolCall,
                jsonlFileAge: jsonlFileAge)
        case .subprocess:
            turnIsWorking = currentTaskIsActive
        }
        return FoldedClaudeChildActivity(turnIsWorking: turnIsWorking,
                                         activeAgentCount: max(0, activeAgentCount))
    }

    /// The open background shells and monitors of a headless child that its
    /// root's background-work badge carries (#25).
    ///
    /// A subprocess child is a full session: its tasks were already kept or
    /// dropped against its own activity (`BackgroundProcessRules.shouldKeep`),
    /// as a root's are, and they stay visible on the root it is listed under.
    /// An idle root is then not free while a child's background build runs.
    /// On the root they stay badge-only, as on any session: they are not part
    /// of `OperationalRules.hasActiveWork`, so they start no main turn, no run
    /// timer and no Active Tasks entry. A same-folder child carries none
    /// (unchanged).
    public static func foldedClaudeChildBackgroundTasks(
        kind: FoldedClaudeChild,
        childTasks: [BackgroundTaskInfo]
    ) -> [BackgroundTaskInfo] {
        switch kind {
        case .sameFolder: return []
        case .subprocess: return childTasks
        }
    }

    /// A root's turn history after a headless child is listed under it.
    public struct FoldedClaudeTurns: Equatable {
        /// The turns the root's Turns section shows (Last, Best, Avg).
        public let history: [TurnInfo]
        /// Turns of listed children kept out of `history`. They still count
        /// wherever the child's usage already counts in the root's totals
        /// (the week's turn count, tokens per turn).
        public let foldedTurnCount: Int

        public init(history: [TurnInfo], foldedTurnCount: Int) {
            self.history = history
            self.foldedTurnCount = foldedTurnCount
        }

        /// Every turn the root's totals cover: its history plus listed
        /// children's turns.
        public var turnCount: Int { history.count + foldedTurnCount }
    }

    /// How a headless child's turns fold into its root's (#25). A subprocess
    /// child keeps its own history: the root's stays the root's alone, so
    /// its Last is never an older child turn shown after a newer root turn.
    /// The child's turns are counted in `foldedTurnCount`. A same-folder
    /// child's turns join the root's history (unchanged).
    public static func foldedClaudeChildTurns(
        kind: FoldedClaudeChild,
        root: FoldedClaudeTurns,
        childHistory: [TurnInfo],
        childFoldedTurnCount: Int
    ) -> FoldedClaudeTurns {
        let childFolded = max(0, childFoldedTurnCount)
        switch kind {
        case .sameFolder:
            return FoldedClaudeTurns(history: root.history + childHistory,
                                     foldedTurnCount: root.foldedTurnCount + childFolded)
        case .subprocess:
            return FoldedClaudeTurns(history: root.history,
                                     foldedTurnCount: root.foldedTurnCount + childHistory.count + childFolded)
        }
    }

    /// Claude SDK calls can create one-shot sessions under macOS temp dirs.
    /// They are implementation details of a parent app, not user-facing roots;
    /// while live, the scanner attaches them as process agents.
    public static func isClaudeSdkTemporarySession(cwd: String, entrypoint: String?) -> Bool {
        guard entrypoint == "sdk-cli" else { return false }
        return isClaudeTemporaryDirectory(cwd)
    }

    /// The prefix of the private working folder Hermes' Claude-subscription
    /// backend (the `claude-subscription-directsdk` plugin) gives each
    /// `claude` run: `claude-directsdk-cwd-<uid>`, or a `mkdtemp` folder with
    /// that prefix, under the Hermes process's temp folder (#148).
    public static let hermesClaudeHelperFolderPrefix = "claude-directsdk-cwd-"

    /// A `claude -p` run Hermes' Claude-subscription backend starts for one
    /// Hermes turn (#148). The work is the Hermes session's; this run writes no
    /// transcript (`--no-session-persistence`), so it has no name, model or
    /// context of its own. Current plugin builds set the entrypoint to
    /// `hermes-agent`; a build that does not set it gets Claude's `sdk-cli`.
    /// The folder can be anywhere (it follows the Hermes process's `TMPDIR`),
    /// so the folder name and the entrypoint decide, never a temp-path prefix.
    /// A Claude Code session the user started (`cli`) is never one, whatever
    /// its folder is called.
    public static func isHermesClaudeHelperRun(cwd: String, entrypoint: String?) -> Bool {
        guard entrypoint == "hermes-agent" || entrypoint == "sdk-cli" else { return false }
        let folder = ((cwd as NSString).standardizingPath as NSString).lastPathComponent
        return folder.hasPrefix(hermesClaudeHelperFolderPrefix)
            && folder.count > hermesClaudeHelperFolderPrefix.count
    }

    /// The one rule for every place that lists, counts or announces a Claude
    /// Code run, on the Mac and in the Linux collector (#148, #157). A
    /// one-shot run (an SDK `sdk-cli` call in a temp folder, or a run Hermes'
    /// Claude-subscription backend starts for a Hermes turn) is never a
    /// session of its own: no row, no Claude Code count, no Recent Events
    /// entry, no completion notification or sound. While it lives it is at
    /// most a `process` agent of the Claude session whose process started
    /// it. A Hermes helper run writes no transcript, so its usage is only
    /// ever its Hermes session's.
    public static func isClaudeOneShotRun(cwd: String, entrypoint: String?) -> Bool {
        isClaudeSdkTemporarySession(cwd: cwd, entrypoint: entrypoint)
            || isHermesClaudeHelperRun(cwd: cwd, entrypoint: entrypoint)
    }

    /// Whether a one-shot run takes an "SDK agent N" number. The Mac numbers
    /// every SDK one-shot, those no Claude session started included; a Hermes
    /// helper run that no Claude session started is left out without a
    /// number, so treating helper runs as one-shots (#157) never renumbers
    /// the agents that are shown.
    public static func oneShotRunTakesAgentNumber(hasOwner: Bool, cwd: String, entrypoint: String?) -> Bool {
        hasOwner
            || !isHermesClaudeHelperRun(cwd: cwd, entrypoint: entrypoint)
            || isClaudeSdkTemporarySession(cwd: cwd, entrypoint: entrypoint)
    }

    /// Whether a live Claude run may follow `/clear` onto a newer transcript
    /// in its project folder. A Hermes helper run never does (#148): it writes
    /// no transcript of its own, so a recent unowned transcript there is
    /// another, closed session, and following it would publish that session
    /// (with its old model) as a Claude Code root.
    public static func runFollowsTranscriptRotation(cwd: String, entrypoint: String?) -> Bool {
        !isHermesClaudeHelperRun(cwd: cwd, entrypoint: entrypoint)
    }

    /// Weekly summaries don't always persist cwd/entrypoint, so identify
    /// empty SDK one-shots from their shape: zero turns, minimal active time,
    /// no tools, no hooks. Any session that did literally nothing isn't worth
    /// showing regardless of its display name.
    public static func isSyntheticClaudeSdkTemporarySummary(
        turnCount: Int,
        activeTime: TimeInterval,
        toolCounts: [String: Int],
        hookBlocks: Int
    ) -> Bool {
        return turnCount == 0
            && activeTime < 60
            && toolCounts.isEmpty
            && hookBlocks == 0
    }

    private static func isClaudeTemporaryDirectory(_ cwd: String) -> Bool {
        let p = (cwd as NSString).standardizingPath
        if (p.hasPrefix("/private/var/folders/") || p.hasPrefix("/var/folders/"))
            && p.contains("/T/") {
            return true
        }
        return p.hasPrefix("/private/tmp/") || p.hasPrefix("/tmp/")
    }

    public struct VelocitySample: Equatable {
        public let tokens: Int
        public let date: Date

        public init(tokens: Int, date: Date) {
            self.tokens = tokens
            self.date = date
        }
    }

    public struct VelocityResult: Equatable {
        public let tokensPerMinute: Double
        public let nextSample: VelocitySample

        public init(tokensPerMinute: Double, nextSample: VelocitySample) {
            self.tokensPerMinute = tokensPerMinute
            self.nextSample = nextSample
        }
    }

    /// Reduces a cumulative token counter into a per-minute velocity sample.
    public static func tokenVelocity(
        previous: VelocitySample?,
        currentTokens: Int,
        now: Date,
        minimumElapsed: TimeInterval = DomainTiming.ScannerMetrics.velocitySampleInterval,
        allowNegativeDelta: Bool = false
    ) -> VelocityResult {
        guard let previous else {
            return VelocityResult(tokensPerMinute: 0, nextSample: VelocitySample(tokens: currentTokens, date: now))
        }

        let elapsed = now.timeIntervalSince(previous.date)
        guard elapsed >= minimumElapsed else {
            return VelocityResult(tokensPerMinute: 0, nextSample: previous)
        }

        let rawDelta = currentTokens - previous.tokens
        let delta = allowNegativeDelta ? rawDelta : max(rawDelta, 0)
        let velocity = elapsed > 0 ? Double(delta) / elapsed * 60 : 0
        return VelocityResult(tokensPerMinute: velocity, nextSample: VelocitySample(tokens: currentTokens, date: now))
    }

    /// Wrapper for provider rate-limit merge selection so scanner code does not encode merge policy inline.
    public static func mergeRateLimits(_ existing: RateLimits?, _ candidate: RateLimits?) -> RateLimits? {
        RateLimits.merged(existing, candidate)
    }

    /// One parsed Codex rollout's contribution to the account quota.
    ///
    /// `isDisplayable` mirrors `CodexRolloutVisibility.shouldDisplayParsedRollout`
    /// and is carried here **deliberately unused as a filter**: it exists so the
    /// harvest contract is pinned in a regression-testable place. See
    /// `harvestCodexRateLimits`.
    public struct CodexQuotaObservation {
        public let isDisplayable: Bool
        public let rateLimits: RateLimits?

        public init(isDisplayable: Bool, rateLimits: RateLimits?) {
            self.isDisplayable = isDisplayable
            self.rateLimits = rateLimits
        }
    }

    /// Folds every parsed rollout's `token_count.rate_limits` snapshot into the
    /// account quota, **regardless of whether that rollout is displayable**.
    ///
    /// A quota window is an ACCOUNT-level fact, not a session-level one. A Codex
    /// turn that has completed — and whose process has exited — is correctly
    /// dropped from the session rows by `shouldDisplayParsedRollout`, but the
    /// authoritative `rate_limits` payload it wrote is still the freshest
    /// reading the provider gave us. Gating the harvest on displayability made
    /// quota ingestion depend on the 3s full scan happening to land inside the
    /// few seconds a short turn is live, and made it *impossible* for one-shot /
    /// headless Codex runs (the other Mac's usage pattern) to ever populate
    /// `rateLimits.codex` at all (F-078).
    ///
    /// Merging a non-displayable rollout's window cannot regress a good reading:
    /// `RateLimits.merged` prefers the later `resetsAt`, then the fresher
    /// `observedAt` within the same window, so an older snapshot only ever fills
    /// a gap it would otherwise leave empty.
    ///
    /// `readingsCountFrom` is the local Codex login's last account switch
    /// (issue #4): a rollout written under the previous account would
    /// otherwise win the merge whenever its window resets later.
    public static func harvestCodexRateLimits(
        base: RateLimits?,
        observations: [CodexQuotaObservation],
        readingsCountFrom: Date? = nil
    ) -> RateLimits? {
        observations.reduce(base?.observed(since: readingsCountFrom)) { merged, observation in
            mergeRateLimits(merged, observation.rateLimits?.observed(since: readingsCountFrom))
        }
    }
}
