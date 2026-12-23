import Foundation

/// Result of parsing a conversation log
public struct ConversationStats {
    public let usage: TokenUsage?
    public let activeTime: TimeInterval       // total seconds Claude worked across all turns
    public let currentTaskStart: Date?        // if Claude is currently working, when the task started
    public let currentTaskIsActive: Bool      // true if Claude is actively processing right now
    public let hasPendingToolCall: Bool       // true if last assistant message had tool_use (waiting for result)
    public let activeTools: [String]          // pending tool_use names waiting for tool_result
    public let estimatedCostUSD: Double       // approximate API cost based on token usage
    public let totalTokensConsumed: Int       // cumulative tokens across all API calls in session
    public let totalCacheCreation: Int        // Claude cache_creation_input_tokens; zero for Codex
    public let totalCacheRead: Int            // Claude cache_read_input_tokens; Codex cached_input_tokens
    public let totalInputTokens: Int          // Claude raw input tokens; Codex total input tokens
    public let turns: [TurnInfo]              // completed turns with durations
    public let toolCounts: [String: Int]      // tool call counts by tool name
    public let compactionCount: Int           // number of context compactions
    public let longestTaskDuration: TimeInterval? // longest task active time aggregated across turns
    public let lastResponseWasFinal: Bool     // last assistant turn ended cleanly (not awaiting tool_result / interrupted)
    public let lastEntryDate: Date?           // timestamp of the last *timestamped* JSONL entry (real turn activity); NOT advanced by untimestamped meta lines (mode/last-prompt/ai-title/file-history-snapshot). Use this — not the file mtime — for "finished at" times, since the live CLI rewrites meta lines long after work ends.

    // Week-filtered stats (only entries after weekStart)
    public let weeklyActiveTime: TimeInterval
    public let weeklyTokensConsumed: Int
    public let weeklyCostUSD: Double
    public let weeklyCacheCreation: Int
    public let weeklyCacheRead: Int
    public let weeklyInputTokens: Int
    public let weeklyToolCounts: [String: Int]
    public let weeklyCompactionCount: Int
    public let weeklySubagentsSpawned: Int

    /// Codex only: `estimatedCostUSD` by line, each event priced at its own
    /// model and day (#22). Zero for Claude.
    public var codexCostParts = CodexCostParts()
    public var claudeCacheCosts = ClaudeCacheCosts()
    /// The contribution without a verified rate, even after another model
    /// takes over. The covered share is still useful for aggregation.
    public var unpricedTokens = 0
    public var weeklyUnpricedTokens = 0

    /// Claude only: the session the transcript's `derived-from` record names
    /// as having started it as a subprocess (#15, #26).
    public var subprocessParentSessionId: String? = nil
}

/// Parses Claude Code JSONL conversation logs to extract token usage, timing, and task state
public enum ConversationParser {

    private static func parseISO8601(_ value: String) -> Date? {
        try? Date(value, strategy: .iso8601)
    }

    // MARK: - Incremental Parsing

    /// Read only new bytes appended since the last parse and update state in-place.
    /// Call `snapshot()` afterward to produce a ConversationStats from the accumulated state.
    public static func parseIncremental(
        from jsonlPath: String,
        into state: IncrementalParserState,
        weekStart: Date? = nil,
        weekEnd: Date? = nil
    ) {
        let fm = FileManager.default

        // Check file size — if file was truncated, reset and re-parse from 0.
        // A FAILED stat is not a truncation: defaulting it to 0 wiped the
        // accumulated state on any transient FS error and read the session as
        // zero tokens/turns for a scan cycle (then paid a full re-parse).
        guard let fileSize = (try? fm.attributesOfItem(atPath: jsonlPath))?[.size] as? Int else { return }
        if state.byteOffset > fileSize {
            state.reset()
        }

        // Nothing new to read
        guard state.byteOffset < fileSize else { return }

        guard let fh = FileHandle(forReadingAtPath: jsonlPath) else { return }
        defer { try? fh.close() }

        // Seek to where we left off, then read in bounded chunks (F-111): a
        // whole-file read held ~5 copies of a 100+ MB transcript at launch.
        fh.seek(toFileOffset: UInt64(state.byteOffset))
        JSONLChunkReader.forEachChunk(fh) { newData in
            guard let chunk = IncrementalJSONLBuffer.split(
                newData: newData,
                trailingFragment: state.trailingFragment,
                trailingBytes: state.trailingBytes
            ) else { return false }

            state.byteOffset += newData.count
            state.trailingFragment = chunk.trailingFragment
            state.trailingBytes = chunk.trailingBytes

            // Process each complete line
            for line in chunk.lines {
                processLine(line, state: state, weekStart: weekStart, weekEnd: weekEnd)
            }
            return true
        }
    }

    /// Produce an immutable ConversationStats snapshot from accumulated state.
    /// Handles "last turn" / active-task logic that depends on wall-clock time.
    /// Does NOT mutate state — last turn's active time is added transiently.
    public static func snapshot(
        from state: IncrementalParserState,
        jsonlPath: String,
        weekStart: Date? = nil,
        weekEnd: Date? = nil,
        forceFinalizeOpenTurn: Bool = false
    ) -> ConversationStats {
        let fm = FileManager.default
        let now = Date()

        let fileModDate: Date? = {
            guard let attrs = try? fm.attributesOfItem(atPath: jsonlPath),
                  let mod = attrs[.modificationDate] as? Date else { return nil }
            return mod
        }()

        let fileAge = fileModDate.map { now.timeIntervalSince($0) } ?? .infinity
        let baseWindow: TimeInterval = (state.lastAssistantHasToolUse || state.awaitingAssistantAfterToolResult || state.lastAssistantWasThinkingOnly)
            ? DomainTiming.Claude.activeToolWindow
            : DomainTiming.Claude.activeNoToolWindow
        // A blocking foreground tool (long build / slow shell / slow MCP call)
        // emits no JSONL while it runs, so extend the active window while a
        // foreground tool_use is open — otherwise a >300s silent command flips
        // to Available mid-run (F-054). The extension is BOUNDED
        // (`openForegroundToolWindow`, 15 min): an orphaned/hung/abandoned
        // foreground tool that never resolves falls back to the normal window
        // and goes Available rather than pinning "working" for hours (the F-053
        // vector_09 allergy). Background launches are excluded — a permanent
        // background shell must NOT keep a finished turn active
        // (see `hasOpenForegroundToolUse`).
        let activityWindow = state.hasOpenForegroundToolUse
            ? max(baseWindow, DomainTiming.Claude.openForegroundToolWindow)
            : baseWindow
        let isFileActive = fileAge < activityWindow

        // Grace period: don't declare "final" if the file was just modified.
        // The assistant may still be generating the next tool_use.
        let lastResponseWasFinal = ClaudeJSONLHeuristics.lastResponseWasFinal(
            lastAssistantHasToolUse: state.lastAssistantHasToolUse,
            awaitingAssistantAfterToolResult: state.awaitingAssistantAfterToolResult,
            lastAssistantWasThinkingOnly: state.lastAssistantWasThinkingOnly,
            turnEndDate: state.turnEndDate,
            fileAge: fileAge
        )

        // Transient: add last turn time WITHOUT mutating state
        var snapshotActiveTime = state.totalActiveTime
        var snapshotWeeklyActiveTime = state.weeklyActiveTime

        if forceFinalizeOpenTurn || state.turnCompleted || !isFileActive || lastResponseWasFinal {
            if let start = state.turnStartDate, let end = state.turnEndDate {
                let turnTime = end.timeIntervalSince(start)
                snapshotActiveTime += turnTime

                if let ws = weekStart, end > ws {
                    let effectiveEnd = weekEnd.map { min(end, $0) } ?? end
                    let effectiveStart = max(start, ws)
                    if effectiveEnd > effectiveStart {
                        snapshotWeeklyActiveTime += effectiveEnd.timeIntervalSince(effectiveStart)
                    }
                }
            }
        }

        // Active task: file is being written to, last response wasn't final, and a turn started.
        // Don't gate on turnCompleted — system durationMs entries fire after each API call,
        // not at task end. Automated sessions never get a human message to reset it.
        let taskIsActive = !forceFinalizeOpenTurn && isFileActive && !lastResponseWasFinal && state.realTurnStart != nil

        var longestTaskDuration = state.completedTaskDurations.max()
        if state.currentTaskActiveTime > 0 {
            longestTaskDuration = max(longestTaskDuration ?? 0, state.currentTaskActiveTime)
        }

        return ConversationStats(
            usage: state.latestUsage,
            activeTime: snapshotActiveTime,
            currentTaskStart: taskIsActive ? (state.currentTaskStartDate ?? state.realTurnStart) : nil,
            currentTaskIsActive: taskIsActive,
            hasPendingToolCall: state.lastAssistantHasToolUse,
            activeTools: state.activeTools,
            estimatedCostUSD: state.totalCost,
            totalTokensConsumed: state.cumulativeTokens,
            totalCacheCreation: state.cumulativeCacheCreation,
            totalCacheRead: state.cumulativeCacheRead,
            totalInputTokens: state.cumulativeInputTokens,
            turns: state.turns,
            toolCounts: state.toolCounts,
            compactionCount: state.compactionCount,
            longestTaskDuration: longestTaskDuration,
            lastResponseWasFinal: lastResponseWasFinal,
            lastEntryDate: state.previousEntryDate,
            weeklyActiveTime: snapshotWeeklyActiveTime,
            weeklyTokensConsumed: state.weeklyTokens,
            weeklyCostUSD: state.weeklyCost,
            weeklyCacheCreation: state.weeklyCacheCreation,
            weeklyCacheRead: state.weeklyCacheRead,
            weeklyInputTokens: state.weeklyInputTokens,
            weeklyToolCounts: state.weeklyToolCounts,
            weeklyCompactionCount: state.weeklyCompactionCount,
            weeklySubagentsSpawned: state.weeklySubagentsSpawned,
            claudeCacheCosts: state.cacheCosts,
            unpricedTokens: state.unpricedTokens,
            weeklyUnpricedTokens: state.weeklyUnpricedTokens,
            subprocessParentSessionId: state.subprocessParentSessionId
        )
    }

    // MARK: - Full Parse (convenience wrapper)

    /// Full parse — reads entire file from byte 0.
    /// Used for: dead sessions at bootstrap, previous-week stats, one-time parses.
    public static func parse(
        from jsonlPath: String,
        weekStart: Date? = nil,
        weekEnd: Date? = nil,
        forceFinalizeOpenTurn: Bool = false
    ) -> ConversationStats {
        let state = IncrementalParserState()
        parseIncremental(from: jsonlPath, into: state, weekStart: weekStart, weekEnd: weekEnd)
        return snapshot(
            from: state,
            jsonlPath: jsonlPath,
            weekStart: weekStart,
            weekEnd: weekEnd,
            forceFinalizeOpenTurn: forceFinalizeOpenTurn
        )
    }

    // MARK: - Line Processing

    /// Process a single JSONL line, updating state accumulators.
    /// Logic is identical to the original parse() loop body.
    /// Best-effort plain text of a user message (handles string content and
    /// arrays of text blocks). Used for goal-marker detection.
    static func userMessageText(_ json: [String: Any]) -> String {
        guard let message = json["message"] as? [String: Any] else { return "" }
        if let s = message["content"] as? String { return s }
        if let arr = message["content"] as? [[String: Any]] {
            return arr.compactMap { block -> String? in
                if let t = block["text"] as? String { return t }
                if let t = block["content"] as? String { return t }
                return nil
            }.joined(separator: " ")
        }
        return ""
    }

    /// Plain text of a tool_result block (string or array of text blocks).
    static func toolResultText(_ block: [String: Any]) -> String {
        if let s = block["content"] as? String { return s }
        if let arr = block["content"] as? [[String: Any]] {
            return arr.compactMap { $0["text"] as? String }.joined(separator: " ")
        }
        return ""
    }

    static func agentId(fromToolResultText text: String) -> String? {
        guard let range = text.range(of: "agentId: ") else { return nil }
        let afterPrefix = text[range.upperBound...]
        let agentId = String(afterPrefix.prefix(while: { !$0.isWhitespace && $0 != ")" }))
        return agentId.isEmpty ? nil : agentId
    }

    static func isAsyncAgentLaunch(json: [String: Any], resultText: String) -> Bool {
        if let toolUseResult = json["toolUseResult"] as? [String: Any],
           let status = toolUseResult["status"] as? String,
           status.lowercased() == "async_launched" {
            return true
        }
        return resultText.localizedCaseInsensitiveContains("async agent launched successfully")
            || resultText.localizedCaseInsensitiveContains("working in the background")
    }

    private static func processLine(
        _ line: String,
        state: IncrementalParserState,
        weekStart: Date?,
        weekEnd: Date?
    ) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return }

        guard let lineData = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
            return
        }

        let type = json["type"] as? String ?? ""
        // #15: which Claude Code session started this one as a subprocess.
        // The newest record holds the whole list, so it replaces the last.
        if type == SubprocessChildRules.recordType {
            state.subprocessParentSessionId = SubprocessChildRules.parentSessionId(derivedFrom: json)
            return
        }
        // #206: the session's own titles, for a row whose folder is no name.
        if type == "custom-title" {
            state.customTitle = UsageSessionMetadata.cleanTitle(json["customTitle"])
        } else if type == "ai-title" {
            state.generatedTitle = UsageSessionMetadata.cleanTitle(json["aiTitle"]) ?? state.generatedTitle
        }
        if let branch = json["gitBranch"] as? String, !branch.isEmpty, branch != "HEAD" { state.gitBranch = branch }
        let isAutomatedUser = type == "user" && ClaudeJSONLHeuristics.isAutomatedUserEntry(json)
        let isContinuationUser = type == "user" && ClaudeJSONLHeuristics.isContinuationUserEntry(json)
        let timestamp = json["timestamp"] as? String
        let lineDate = timestamp.flatMap(parseISO8601)

        // Goal signal: a session-scoped Stop-hook goal appears only as isMeta
        // user messages. The isMeta gate rejects conversation noise that merely
        // mentions goals. SET marks it active; the hook's "Stop hook feedback"
        // re-block proves it's STILL active+unmet (and recovers the objective if
        // the SET marker scrolled out of the incremental window). There is NO
        // clear marker — end-detection happens in the scanner once the session
        // reaches genuine idle (see GoalRules.claudeGoalResolution / F-046).
        if type == "user", (json["isMeta"] as? Bool) == true {
            let metaText = userMessageText(json)
            if let objective = GoalRules.claudeGoalSet(isMeta: true, text: metaText) {
                state.goalActive = true
                if !objective.isEmpty { state.goalObjective = objective }
            } else if let condition = GoalRules.claudeGoalBlockFeedback(isMeta: true, text: metaText) {
                state.goalActive = true
                if !condition.isEmpty { state.goalObjective = condition }
            }
        }

        // `/clear` keeps appending to the same JSONL, so explicitly reset the
        // live conversation context instead of carrying forward the prior usage.
        if type == "user" && ClaudeJSONLHeuristics.isClearCommandEntry(json) {
            finalizeOpenTurnBeforeReset(
                state,
                weekStart: weekStart,
                weekEnd: weekEnd
            )
            state.resetConversationState()
            return
        }

        if let date = lineDate {
            // Task boundary detection — human message closes previous task
            if type == "user" {
                if ClaudeJSONLHeuristics.shouldStartNewTaskForUser(
                    isAutomatedUser: isAutomatedUser,
                    isContinuationUser: isContinuationUser,
                    hasCurrentTaskStart: state.currentTaskStartDate != nil
                ) {
                    // Human message — close the previous task using accumulated
                    // `durationMs` time across all API calls in that task.
                    if state.currentTaskActiveTime > 0 {
                        state.completedTaskDurations.append(state.currentTaskActiveTime)
                    }
                    state.currentTaskStartDate = date
                    state.currentTaskActiveTime = 0
                }
            }

            if type == "user" && ClaudeJSONLHeuristics.shouldStartRealTurnForUser(
                isAutomatedUser: isAutomatedUser,
                isContinuationUser: isContinuationUser,
                hasRealTurnStart: state.realTurnStart != nil
            ) {
                // Close previous turn
                if let start = state.turnStartDate, let end = state.turnEndDate {
                    let turnTime = end.timeIntervalSince(start)
                    state.totalActiveTime += turnTime

                    if let ws = weekStart, end > ws {
                        let effectiveEnd = weekEnd.map { min(end, $0) } ?? end
                        let effectiveStart = max(start, ws)
                        if effectiveEnd > effectiveStart {
                            state.weeklyActiveTime += effectiveEnd.timeIntervalSince(effectiveStart)
                        }
                    }
                }

                let gap = state.previousEntryDate.map { date.timeIntervalSince($0) } ?? .infinity
                if state.turnCompleted || gap > DomainTiming.Claude.turnGapThreshold || state.realTurnStart == nil {
                    state.realTurnStart = date
                }

                state.turnStartDate = date
                state.turnEndDate = nil
                state.turnCompleted = false
            } else if type == "assistant" || type == "progress" {
                if state.turnStartDate != nil {
                    state.turnEndDate = date
                }
            } else if type == "system" {
                if let durationMs = json["durationMs"] as? Int {
                    let turnStart = date.addingTimeInterval(-Double(durationMs) / 1000.0)
                    state.turns.append(TurnInfo(startDate: turnStart, durationMs: durationMs))
                    if state.currentTaskStartDate != nil || state.realTurnStart != nil {
                        state.currentTaskActiveTime += Double(durationMs) / 1000.0
                    }
                    if state.turnStartDate != nil {
                        state.turnEndDate = date
                    }
                    state.turnCompleted = true
                    // Don't clear realTurnStart — durationMs fires per API call,
                    // not at task end. Clearing it breaks active detection for
                    // automated sessions that never get another human message.
                }
                if let subtype = json["subtype"] as? String, subtype == "compact" {
                    state.compactionCount += 1
                    if isInWeek(lineDate, weekStart: weekStart, weekEnd: weekEnd) {
                        state.weeklyCompactionCount += 1
                    }
                }
            }

            state.previousEntryDate = date
        }

        // Tool call counting + lastAssistantHasToolUse tracking
        if type == "assistant",
           let message = json["message"] as? [String: Any],
           let contentArr = message["content"] as? [[String: Any]] {
            state.awaitingAssistantAfterToolResult = false
            var hasToolUse = false
            var hasText = false
            var hasThinking = false
            for block in contentArr {
                switch block["type"] as? String {
                case "tool_use":
                    if let name = block["name"] as? String {
                        state.toolCounts[name, default: 0] += 1
                        if isInWeek(lineDate, weekStart: weekStart, weekEnd: weekEnd) {
                            state.weeklyToolCounts[name, default: 0] += 1
                            if name == "Agent" {
                                state.weeklySubagentsSpawned += 1
                            }
                        }
                        hasToolUse = true
                        if let toolUseId = block["id"] as? String {
                            state.recordPendingToolUse(id: toolUseId, name: name)
                            // Note background-task starts so their result can open them.
                            let input = block["input"] as? [String: Any]
                            let backgroundKind: String?
                            if name == "Bash", (input?["run_in_background"] as? Bool) == true {
                                backgroundKind = "shell"
                            } else if name == "Monitor" {
                                backgroundKind = "monitor"
                            } else {
                                backgroundKind = nil
                            }
                            if let backgroundKind {
                                state.pendingBackgroundToolUses[toolUseId] = backgroundKind
                                state.pendingBackgroundToolDetails[toolUseId] = BackgroundProcessRules.detail(
                                    kind: backgroundKind, input: input, startedAt: lineDate
                                )
                            }
                            if let target = BackgroundTaskRules.stopTargetId(toolName: name, input: input) {
                                state.pendingBackgroundStopToolUses[toolUseId] = target
                            }
                        }
                    }
                case "text":
                    hasText = true
                case "thinking", "redacted_thinking":
                    hasThinking = true
                default:
                    break
                }
            }
            state.lastAssistantHasToolUse = hasToolUse || !state.activeTools.isEmpty
            // A trailing thinking-only assistant line means the model is still
            // mid-response (it always emits text/tool_use next). Re-derived on
            // every assistant line, so a later text/tool_use line clears it.
            state.lastAssistantWasThinkingOnly = hasThinking && !hasText && !hasToolUse
        }
        if type == "user",
           let message = json["message"] as? [String: Any],
           let contentArr = message["content"] as? [[String: Any]] {
            for block in contentArr where block["type"] as? String == "tool_result" {
                if let toolUseId = block["tool_use_id"] as? String {
                    state.resolvePendingToolUse(id: toolUseId)
                    // A background-task start result reveals the task id to track.
                    let detail = state.pendingBackgroundToolDetails.removeValue(forKey: toolUseId)
                    if let kind = state.pendingBackgroundToolUses.removeValue(forKey: toolUseId),
                       let bgId = BackgroundTaskRules.backgroundId(fromStartText: toolResultText(block)) {
                        state.openBackgroundTasks[bgId] = kind
                        state.openBackgroundTaskDetails[bgId] = detail
                    }
                    // A successful TaskStop closes its task; no notification follows.
                    if let target = state.pendingBackgroundStopToolUses.removeValue(forKey: toolUseId),
                       (block["is_error"] as? Bool) != true {
                        state.openBackgroundTasks.removeValue(forKey: target)
                        state.openBackgroundTaskDetails.removeValue(forKey: target)
                    }
                }
            }
        }
        // Completion notifications close their background task (shell/monitor).
        // `<task-notification>` blocks are written under SEVERAL entry shapes, not
        // just `user` — a Monitor's completion only ever lands as `queue-operation`
        // (top-level `content`) and `attachment` (`attachment.prompt`), never as a
        // user message. Scanning `user` alone therefore left every monitor open
        // forever once F-077 made them countable at all. The same notification
        // repeats across shapes, which is harmless: removal and Set insertion are
        // both idempotent. Deliberately separate from the `type == "user"` block
        // below so automated-user/pending-tool handling is untouched.
        let notificationText = BackgroundTaskRules.notificationText(
            json,
            userMessageText: type == "user" ? userMessageText(json) : nil
        )
        if !notificationText.isEmpty {
            let completedTaskIds = BackgroundTaskRules.completedTaskIds(fromNotificationText: notificationText)
            if !state.openBackgroundTasks.isEmpty {
                for id in completedTaskIds {
                    state.openBackgroundTasks.removeValue(forKey: id)
                    state.openBackgroundTaskDetails.removeValue(forKey: id)
                }
            }
            for id in completedTaskIds {
                state.completedAgentIds.insert(id)
                if let lineDate, lineDate > (state.agentCompletionDates[id] ?? .distantPast) {
                    state.agentCompletionDates[id] = lineDate
                }
            }
        }

        if type == "user" {
            if isAutomatedUser {
                state.lastAssistantHasToolUse = !state.activeTools.isEmpty
            } else {
                state.clearPendingToolUses()
            }
        }

        // Token/cost tracking. A synthetic placeholder (API error / limit
        // notice) is not an API call: it must not replace the model, context
        // reading or effort with `<synthetic>` / zero (s127).
        if type == "assistant",
           !ClaudeJSONLHeuristics.isSyntheticAssistantEntry(json),
           let message = json["message"] as? [String: Any],
           let usage = message["usage"] as? [String: Any],
           let inputTokens = usage["input_tokens"] as? Int {

            let model = message["model"] as? String ?? "unknown"
            // Reasoning effort is a TOP-LEVEL entry field (sibling of "type"),
            // not part of message.usage. Carry the previous value forward when an
            // entry omits it so one field-less line can't blank the tag.
            let effort = json["effort"] as? String ?? state.latestUsage?.effort
            let cacheCreation = usage["cache_creation_input_tokens"] as? Int ?? 0
            let cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
            let outputTokens = usage["output_tokens"] as? Int ?? 0

            state.latestUsage = TokenUsage(
                inputTokens: inputTokens,
                cacheCreationInputTokens: cacheCreation,
                cacheReadInputTokens: cacheRead,
                outputTokens: outputTokens,
                model: model,
                effort: effort
            )

            // Totals count each RESPONSE once (s127): every content-block line
            // of one response repeats its usage, so add only what this line
            // grew the response's counters by. `latestUsage` above stays the
            // line's own reading — the context window is per call, not summed.
            let added = state.responseUsage.record(
                responseID: ClaudeResponseUsage.responseIdentity(message: message, entry: json),
                observed: .init(
                    input: Int64(inputTokens),
                    cacheWrite: Int64(cacheCreation),
                    cacheRead: Int64(cacheRead),
                    output: Int64(outputTokens)
                )
            )
            let addedInput = Int(added.input)
            let addedCacheCreation = Int(added.cacheWrite)
            let addedCacheRead = Int(added.cacheRead)
            let tokenCount = Int(added.total)
            state.cumulativeTokens += tokenCount
            state.cumulativeCacheCreation += addedCacheCreation
            state.cumulativeCacheRead += addedCacheRead
            state.cumulativeInputTokens += addedInput

            let priced = ModelPricingRegistry.isPriced(provider: "claude", model: model)
            let rate = priced ? ModelPricing.forModel(model) : nil
            if let rate {
                state.cacheCosts.record(rate, input: addedInput, creation: addedCacheCreation, read: addedCacheRead)
            }
            let lineCost = rate?.cost(
                inputTokens: addedInput,
                cacheCreationTokens: addedCacheCreation,
                cacheReadTokens: addedCacheRead,
                outputTokens: Int(added.output)
            ) ?? 0

            state.totalCost += lineCost
            if !priced { state.unpricedTokens += tokenCount }

            if isInWeek(lineDate, weekStart: weekStart, weekEnd: weekEnd) {
                state.weeklyTokens += tokenCount
                state.weeklyCost += lineCost
                if !priced { state.weeklyUnpricedTokens += tokenCount }
                state.weeklyCacheCreation += addedCacheCreation
                state.weeklyCacheRead += addedCacheRead
                state.weeklyInputTokens += addedInput
            }
        }

        // Agent description extraction (merged from extractAgentDescriptions)
        if type == "assistant",
           let message = json["message"] as? [String: Any],
           let contentArr = message["content"] as? [[String: Any]] {
            for block in contentArr {
                guard block["type"] as? String == "tool_use",
                      block["name"] as? String == "Agent",
                      let input = block["input"] as? [String: Any],
                      let desc = input["description"] as? String else { continue }
                let subType = input["subagent_type"] as? String ?? ""
                let toolUseId = block["id"] as? String ?? ""
                state.pendingAgentToolUses[toolUseId] = (desc, subType)
            }
        }
        if type == "user",
           let message = json["message"] as? [String: Any],
           let contentArr = message["content"] as? [[String: Any]] {
            for block in contentArr {
                guard block["type"] as? String == "tool_result",
                      let toolUseId = block["tool_use_id"] as? String,
                      let info = state.pendingAgentToolUses[toolUseId] else { continue }
                let resultText = toolResultText(block)
                if let agentId = agentId(fromToolResultText: resultText) {
                    state.resolvedAgentDescriptions[agentId] = info
                    if !isAsyncAgentLaunch(json: json, resultText: resultText) {
                        state.completedAgentIds.insert(agentId)
                    }
                }
            }
        }
    }

    private static func isInWeek(_ date: Date?, weekStart: Date?, weekEnd: Date?) -> Bool {
        guard let date, let weekStart, date >= weekStart else { return false }
        return weekEnd.map { date < $0 } ?? true
    }

    private static func finalizeOpenTurnBeforeReset(
        _ state: IncrementalParserState,
        weekStart: Date?,
        weekEnd: Date?
    ) {
        if let start = state.turnStartDate, let end = state.turnEndDate {
            let turnTime = end.timeIntervalSince(start)
            state.totalActiveTime += turnTime

            if let ws = weekStart, end > ws {
                let effectiveEnd = weekEnd.map { min(end, $0) } ?? end
                let effectiveStart = max(start, ws)
                if effectiveEnd > effectiveStart {
                    state.weeklyActiveTime += effectiveEnd.timeIntervalSince(effectiveStart)
                }
            }
        }

        if state.currentTaskActiveTime > 0 {
            state.completedTaskDurations.append(state.currentTaskActiveTime)
        }
    }

    // MARK: - Subagent Parsing

    /// Parse a subagent JSONL file for summary info.
    public static func parseSubagent(from jsonlPath: String) -> SubagentInfo? {
        let state = SubagentParserState()
        parseSubagentIncremental(from: jsonlPath, into: state)
        return subagentSnapshot(from: state, jsonlPath: jsonlPath)
    }

    /// Read only new bytes appended to a subagent JSONL file and update summary state.
    /// With `weekStart`, also accumulates the in-week usage (`state.weekly*`).
    /// A state must always be fed the same week window.
    public static func parseSubagentIncremental(
        from jsonlPath: String,
        into state: SubagentParserState,
        weekStart: Date? = nil,
        weekEnd: Date? = nil
    ) {
        let fm = FileManager.default
        // A failed stat must not read as size 0 — that fakes a truncation.
        guard let fileSize = (try? fm.attributesOfItem(atPath: jsonlPath))?[.size] as? Int else { return }
        if state.byteOffset > fileSize {
            state.reset()
        }

        guard state.byteOffset < fileSize,
              let fh = FileHandle(forReadingAtPath: jsonlPath) else { return }
        defer { try? fh.close() }

        fh.seek(toFileOffset: UInt64(state.byteOffset))
        JSONLChunkReader.forEachChunk(fh) { newData in
            guard let chunk = IncrementalJSONLBuffer.split(
                newData: newData,
                trailingFragment: state.trailingFragment,
                trailingBytes: state.trailingBytes
            ) else { return false }

            state.byteOffset += newData.count
            state.trailingFragment = chunk.trailingFragment
            state.trailingBytes = chunk.trailingBytes

            for line in chunk.lines {
                processSubagentLine(line, state: state, weekStart: weekStart, weekEnd: weekEnd)
            }
            return true
        }
    }

    /// Produce an immutable subagent summary from incremental state.
    public static func subagentSnapshot(from state: SubagentParserState, jsonlPath: String) -> SubagentInfo? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: jsonlPath) else { return nil }
        let filename = (jsonlPath as NSString).lastPathComponent
        let agentId = String(filename.dropFirst(6).dropLast(6))

        let fileModDate: Date? = {
            guard let attrs = try? fm.attributesOfItem(atPath: jsonlPath),
                  let mod = attrs[.modificationDate] as? Date else { return nil }
            return mod
        }()
        let fileAge = fileModDate.map { Date().timeIntervalSince($0) } ?? .infinity
        let didComplete = SubagentStatusRules.didCompleteRegularSubagent(
            parentResolved: false,
            fileAge: fileAge,
            hasOpenForegroundToolUse: state.hasOpenForegroundToolUse
        )
        let isActive = !didComplete
            && fileAge < SubagentStatusRules.staleFileAge(hasOpenForegroundToolUse: state.hasOpenForegroundToolUse)

        return SubagentInfo(
            id: agentId,
            displayName: "",
            description: state.description,
            subagentType: state.subagentType,
            model: state.model,
            tokenCount: state.cumulativeTokens,
            estimatedCostUSD: state.totalCost,
            unpricedTokens: state.unpricedTokens,
            isActive: isActive,
            startDate: state.firstDate,
            lastActiveDate: state.lastDate,
            didComplete: didComplete
        )
    }

    /// s130: open/close the agent's pending tool calls (see
    /// `SubagentParserState.hasOpenForegroundToolUse`). Runs before the usage
    /// guard, because Claude Code writes each tool_use block as its own line.
    private static func trackSubagentToolCalls(_ json: [String: Any], type: String, state: SubagentParserState) {
        guard let message = json["message"] as? [String: Any] else { return }
        if type == "assistant", let blocks = message["content"] as? [[String: Any]] {
            for block in blocks where block["type"] as? String == "tool_use" {
                guard let id = block["id"] as? String else { continue }
                let name = block["name"] as? String ?? ""
                let input = block["input"] as? [String: Any]
                let isBackground = (name == "Bash" && (input?["run_in_background"] as? Bool) == true)
                    || name == "Monitor"
                state.recordPendingToolUse(id: id, isBackground: isBackground)
            }
        } else if type == "user" {
            if let blocks = message["content"] as? [[String: Any]] {
                for block in blocks where block["type"] as? String == "tool_result" {
                    if let id = block["tool_use_id"] as? String {
                        state.resolvePendingToolUse(id: id)
                    }
                }
            } else if message["content"] is String {
                // A plain message (the prompt, a SendMessage continuation, an
                // interrupt) starts fresh: nothing earlier is still running.
                state.clearPendingToolUses()
            }
        }
    }

    private static func processSubagentLine(
        _ line: String,
        state: SubagentParserState,
        weekStart: Date?,
        weekEnd: Date?
    ) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return }

        guard let lineData = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
            return
        }
        let type = json["type"] as? String ?? ""

        let lineDate = (json["timestamp"] as? String).flatMap(parseISO8601)
        if let date = lineDate {
            if state.firstDate == nil { state.firstDate = date }
            state.lastDate = date
        }

        trackSubagentToolCalls(json, type: type, state: state)

        if type == "user" && state.description.isEmpty {
            if let message = json["message"] as? [String: Any],
               let content = message["content"] as? String {
                state.description = String(content.prefix(80))
            } else if let message = json["message"] as? [String: Any],
                      let contentArr = message["content"] as? [[String: Any]] {
                for block in contentArr {
                    if block["type"] as? String == "text",
                       let text = block["text"] as? String {
                        state.description = String(text.prefix(80))
                        break
                    }
                }
            }
            state.subagentType = json["subagentType"] as? String ?? ""
        }

        // A synthetic placeholder is not an API call (s127): a subagent cut off
        // by the session limit keeps its real model.
        if type == "assistant",
           !ClaudeJSONLHeuristics.isSyntheticAssistantEntry(json),
           let message = json["message"] as? [String: Any] {
            guard let usage = message["usage"] as? [String: Any],
                  let inputTokens = usage["input_tokens"] as? Int else {
                return
            }

            state.model = message["model"] as? String ?? state.model
            let cacheCreation = usage["cache_creation_input_tokens"] as? Int ?? 0
            let cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
            let outputTokens = usage["output_tokens"] as? Int ?? 0

            // Each response once (s127) — same rule as the main transcript.
            let added = state.responseUsage.record(
                responseID: ClaudeResponseUsage.responseIdentity(message: message, entry: json),
                observed: .init(
                    input: Int64(inputTokens),
                    cacheWrite: Int64(cacheCreation),
                    cacheRead: Int64(cacheRead),
                    output: Int64(outputTokens)
                )
            )
            let tokenCount = Int(added.total)
            state.cumulativeTokens += tokenCount

            let priced = ModelPricingRegistry.isPriced(provider: "claude", model: state.model)
            let lineCost = priced ? ModelPricing.forModel(state.model).cost(
                inputTokens: Int(added.input),
                cacheCreationTokens: Int(added.cacheWrite),
                cacheReadTokens: Int(added.cacheRead),
                outputTokens: Int(added.output)
            ) : 0
            state.totalCost += lineCost
            if !priced { state.unpricedTokens += tokenCount }

            if isInWeek(lineDate, weekStart: weekStart, weekEnd: weekEnd) {
                state.weeklyTokens += tokenCount
                state.weeklyCost += lineCost
                if !priced { state.weeklyUnpricedTokens += tokenCount }
                state.weeklyCacheCreation += Int(added.cacheWrite)
                state.weeklyCacheRead += Int(added.cacheRead)
                state.weeklyInputTokens += Int(added.input)
            }
        }
    }
}
