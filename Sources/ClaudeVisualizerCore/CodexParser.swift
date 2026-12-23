import Foundation

/// Parses Codex CLI JSONL session logs to extract token usage, timing, and task state.
/// Event types: session_meta, turn_context, event_msg (task_started, task_complete,
/// token_count, exec_command_end, patch_apply_end, collab_*, etc.), response_item.
public enum CodexParser {

    private static func parseISO8601(_ value: String) -> Date? {
        try? Date(value, strategy: .iso8601)
    }

    // MARK: - Incremental Parsing

    public static func parseIncremental(
        from jsonlPath: String,
        into state: CodexParserState,
        weekStart: Date? = nil,
        weekEnd: Date? = nil
    ) {
        let fm = FileManager.default
        // A failed stat must not read as size 0 — that fakes a truncation.
        guard let fileSize = (try? fm.attributesOfItem(atPath: jsonlPath))?[.size] as? Int else { return }

        if state.byteOffset > fileSize {
            state.reset()
        }
        guard state.byteOffset < fileSize else { return }
        guard let fh = FileHandle(forReadingAtPath: jsonlPath) else { return }
        defer { try? fh.close() }

        fh.seek(toFileOffset: UInt64(state.byteOffset))
        // Bounded chunks (F-111): see JSONLChunkReader.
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
                processLine(line, state: state, weekStart: weekStart, weekEnd: weekEnd)
            }
            return true
        }
    }

    public static func snapshot(
        from state: CodexParserState,
        jsonlPath: String,
        weekStart: Date? = nil
    ) -> ConversationStats {
        let fm = FileManager.default
        let now = Date()

        let fileModDate: Date? = {
            guard let attrs = try? fm.attributesOfItem(atPath: jsonlPath),
                  let mod = attrs[.modificationDate] as? Date else { return nil }
            return mod
        }()
        let fileAge = fileModDate.map { now.timeIntervalSince($0) } ?? .infinity

        let taskIsActive = CodexActivityRules.taskIsActive(
            taskIsOpen: state.taskIsOpen,
            fileAge: fileAge,
            hasActiveTools: !state.activeTools.isEmpty
        )

        var longestTaskDuration = state.completedTaskDurations.max()
        if state.currentTaskActiveTime > 0 {
            longestTaskDuration = max(longestTaskDuration ?? 0, state.currentTaskActiveTime)
        }

        return ConversationStats(
            usage: state.latestUsage,
            activeTime: state.totalActiveTime,
            currentTaskStart: taskIsActive ? state.currentTurnStartedAt : nil,
            currentTaskIsActive: taskIsActive,
            hasPendingToolCall: false,
            activeTools: taskIsActive ? state.activeTools : [],
            estimatedCostUSD: state.totalCost,
            totalTokensConsumed: state.cumulativeTokens,
            totalCacheCreation: 0,
            totalCacheRead: state.cumulativeCachedInputTokens,
            totalInputTokens: state.cumulativeInputTokens,
            turns: state.turns,
            toolCounts: state.toolCounts,
            compactionCount: 0,
            longestTaskDuration: longestTaskDuration,
            // Codex goals come from the structured sqlite store, not transcript
            // idle-resolution, so this Claude-only signal is irrelevant here.
            lastResponseWasFinal: false,
            lastEntryDate: state.lastEventDate,
            weeklyActiveTime: state.weeklyActiveTime,
            weeklyTokensConsumed: state.weeklyTokens,
            weeklyCostUSD: state.weeklyCost,
            weeklyCacheCreation: 0,
            weeklyCacheRead: state.weeklyCacheRead,
            weeklyInputTokens: state.weeklyInputTokens,
            weeklyToolCounts: state.weeklyToolCounts,
            weeklyCompactionCount: 0,
            weeklySubagentsSpawned: state.weeklySubagentsSpawned,
            codexCostParts: state.totalCostParts,
            unpricedTokens: state.unpricedTokens,
            weeklyUnpricedTokens: state.weeklyUnpricedTokens
        )
    }

    // MARK: - Line Processing

    private static func processLine(
        _ line: String,
        state: CodexParserState,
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
        let timestamp = json["timestamp"] as? String
        let lineDate = timestamp.flatMap(parseISO8601)

        if let date = lineDate {
            state.lastEventDate = date
        }

        switch type {
        case "session_meta":
            processSessionMeta(json, state: state)
        case "turn_context":
            processTurnContext(json, state: state)
        case "event_msg":
            processEventMsg(json, state: state, lineDate: lineDate, weekStart: weekStart, weekEnd: weekEnd)
        case "response_item":
            processBackgroundCommandItem(json, state: state, lineDate: lineDate)
        default:
            break
        }
    }

    /// Tracks commands that keep running after their first yield (robots).
    private static func processBackgroundCommandItem(
        _ json: [String: Any],
        state: CodexParserState,
        lineDate: Date?
    ) {
        guard let payload = json["payload"] as? [String: Any],
              let type = payload["type"] as? String,
              let callID = payload["call_id"] as? String else { return }
        switch type {
        case "custom_tool_call", "function_call":
            let input = (payload["input"] as? String) ?? (payload["arguments"] as? String) ?? ""
            guard let label = CodexBackgroundCommandRules.label(fromCallInput: input) else { return }
            if state.pendingCommandLabels.count >= 64 { state.pendingCommandLabels.removeAll() }
            state.pendingCommandLabels[callID] = label
        case "custom_tool_call_output", "function_call_output":
            guard let label = state.pendingCommandLabels.removeValue(forKey: callID),
                  let handle = CodexBackgroundCommandRules.runningHandle(fromToolOutput: payload["output"]),
                  !state.openBackgroundCommands.contains(where: { $0.handle == handle }) else { return }
            if state.openBackgroundCommands.count >= CodexBackgroundCommandRules.maxOpenPerRollout {
                state.openBackgroundCommands.removeFirst()
            }
            state.openBackgroundCommands.append(.init(handle: handle, label: label, startedAt: lineDate))
        default:
            break
        }
    }

    private static func processSessionMeta(
        _ json: [String: Any],
        state: CodexParserState
    ) {
        guard let payload = json["payload"] as? [String: Any] else { return }
        // The FIRST session_meta of a rollout is its own identity. Codex
        // multi-agent v2 helper rollouts follow it with a copy of the PARENT's
        // session_meta (no parent_thread_id) as inherited history. Letting that
        // copy win erased the helper's lineage and start time, so every helper
        // with a guardian surfaced as a separate top-level session.
        guard state.sessionId == nil else { return }
        state.sessionId = payload["id"] as? String
        state.parentThreadId = payload["parent_thread_id"] as? String
        state.gitBranch = ((payload["git"] as? [String: Any])?["branch"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if let source = payload["source"] as? String {
            state.sourceKind = source
        } else if let source = payload["source"] as? [String: Any], source["subagent"] != nil {
            state.sourceKind = "subagent"
        }
        state.cwd = payload["cwd"] as? String
        if let ts = payload["timestamp"] as? String {
            state.startedAt = parseISO8601(ts)
        }
        if let model = payload["model"] as? String {
            state.updateModel(model)
        }
    }

    private static func processTurnContext(
        _ json: [String: Any],
        state: CodexParserState
    ) {
        guard let payload = json["payload"] as? [String: Any] else { return }
        if let model = payload["model"] as? String {
            state.updateModel(model)
        }
    }

    private static func processEventMsg(
        _ json: [String: Any],
        state: CodexParserState,
        lineDate: Date?,
        weekStart: Date?,
        weekEnd: Date?
    ) {
        guard let payload = json["payload"] as? [String: Any] else { return }
        let subtype = payload["type"] as? String ?? ""

        if subtype == "item_completed",
           let item = payload["item"] as? [String: Any],
           let handle = CodexBackgroundCommandRules.completedHandle(fromItem: item) {
            state.openBackgroundCommands.removeAll { $0.handle == handle }
        }

        switch subtype {
        case "task_started":
            if state.taskIsOpen {
                closeTaskState(state)
            }
            if let startedAt = payload["started_at"] as? Double {
                state.currentTurnStartedAt = Date(timeIntervalSince1970: startedAt)
            } else {
                state.currentTurnStartedAt = lineDate
            }
            if payload.keys.contains("model_context_window") {
                state.updateContextWindowLimit(CodexTokenCountReducer.observedContextWindowLimit(payload["model_context_window"]))
            }
            state.taskIsOpen = true
            if state.currentTaskActiveTime > 0 {
                state.completedTaskDurations.append(state.currentTaskActiveTime)
                state.currentTaskActiveTime = 0
            }

        case "task_complete":
            if let durationMs = payload["duration_ms"] as? Int {
                let durationSec = Double(durationMs) / 1000.0
                state.totalActiveTime += durationSec
                state.currentTaskActiveTime += durationSec
                let startDate = state.currentTurnStartedAt ?? lineDate ?? Date()
                state.turns.append(TurnInfo(startDate: startDate, durationMs: durationMs))
                if let weekStart, let completedAt = lineDate {
                    state.weeklyActiveTime += activeTimeInWindow(
                        duration: durationSec,
                        completedAt: completedAt,
                        weekStart: weekStart,
                        weekEnd: weekEnd
                    )
                }
            }
            closeTaskState(state)

        case "turn_aborted":
            closeTaskState(state)

        case "token_count":
            processTokenCount(payload, state: state, lineDate: lineDate, weekStart: weekStart, weekEnd: weekEnd)

        case "exec_command_end":
            let tool: String
            if let cmdArr = payload["command"] as? [String], cmdArr.count >= 3 {
                tool = categorizeCommand(cmdArr.last ?? "shell")
            } else {
                tool = "shell"
            }
            if let status = payload["status"] as? String, status == "completed" {
                state.toolCounts[tool, default: 0] += 1
                if isInWeek(lineDate, weekStart: weekStart, weekEnd: weekEnd) {
                    state.weeklyToolCounts[tool, default: 0] += 1
                }
            }
            state.removeActiveTool(tool)

        case "exec_command_begin", "exec_command_start":
            if let cmdArr = payload["command"] as? [String], cmdArr.count >= 3 {
                state.addActiveTool(categorizeCommand(cmdArr.last ?? "shell"))
            } else {
                state.addActiveTool("shell")
            }

        case "patch_apply_end":
            if let success = payload["success"] as? Bool, success {
                state.toolCounts["patch", default: 0] += 1
                if isInWeek(lineDate, weekStart: weekStart, weekEnd: weekEnd) {
                    state.weeklyToolCounts["patch", default: 0] += 1
                }
            }
            state.removeActiveTool("patch")

        case "patch_apply_begin", "patch_apply_start":
            state.addActiveTool("patch")

        case "collab_agent_spawn_end":
            processAgentSpawn(payload, state: state, lineDate: lineDate)
            if isInWeek(lineDate, weekStart: weekStart, weekEnd: weekEnd) {
                state.weeklySubagentsSpawned += 1
            }

        case "collab_close_end":
            if let threadId = payload["receiver_thread_id"] as? String {
                state.spawnedAgents[threadId]?.isCompleted = true
            }

        case "collab_waiting_end":
            if let statuses = payload["agent_statuses"] as? [[String: Any]] {
                for s in statuses {
                    if let tid = s["thread_id"] as? String,
                       let status = s["status"] as? [String: Any],
                       status["completed"] != nil {
                        state.spawnedAgents[tid]?.isCompleted = true
                    }
                }
            }

        default:
            break
        }
    }

    private static func closeTaskState(_ state: CodexParserState) {
        state.taskIsOpen = false
        state.currentTurnStartedAt = nil
        state.clearActiveTools()
        state.markAllSpawnedAgentsCompleted()
    }

    private static func processTokenCount(
        _ payload: [String: Any],
        state: CodexParserState,
        lineDate: Date?,
        weekStart: Date?,
        weekEnd: Date?
    ) {
        let reduction = CodexTokenCountReducer.reduce(
            payload: payload,
            previousTotals: CodexTokenCountTotals(
                inputTokens: state.cumulativeInputTokens,
                cachedInputTokens: state.cumulativeCachedInputTokens,
                outputTokens: state.cumulativeOutputTokens,
                totalTokens: state.cumulativeTokens
            ),
            model: state.model ?? "unknown",
            contextWindowLimit: state.contextWindowLimit,
            observedAt: lineDate
        )

        if let rateLimits = reduction.rateLimits {
            state.latestRateLimits = rateLimits
        }

        state.cumulativeInputTokens = reduction.totals.inputTokens
        state.cumulativeCachedInputTokens = reduction.totals.cachedInputTokens
        state.cumulativeOutputTokens = reduction.totals.outputTokens
        state.cumulativeTokens = reduction.totals.totalTokens
        state.updateContextWindowLimit(reduction.contextWindowLimit)
        state.latestUsage = reduction.latestUsage ?? state.latestUsage

        state.recordedTokenTotal = state.recordedTokenTotal || reduction.recordedTokenTotal
        state.unpricedTokens += reduction.deltaUnpricedTokens
        state.totalCost += reduction.deltaCostUSD
        state.totalCostParts += reduction.deltaCostParts
        if isInWeek(lineDate, weekStart: weekStart, weekEnd: weekEnd) {
            state.weeklyTokens += reduction.deltaTotalTokens
            state.weeklyCost += reduction.deltaCostUSD
            state.weeklyUnpricedTokens += reduction.deltaUnpricedTokens
            state.weeklyInputTokens += reduction.deltaInputTokens
            state.weeklyCacheRead += reduction.deltaCachedInputTokens
        }
    }

    private static func isInWeek(_ date: Date?, weekStart: Date?, weekEnd: Date?) -> Bool {
        guard let date, let weekStart, date >= weekStart else { return false }
        return weekEnd.map { date < $0 } ?? true
    }

    private static func activeTimeInWindow(
        duration: TimeInterval,
        completedAt: Date,
        weekStart: Date,
        weekEnd: Date?
    ) -> TimeInterval {
        let start = completedAt.addingTimeInterval(-duration)
        let end = weekEnd.map { min(completedAt, $0) } ?? completedAt
        let clippedStart = max(start, weekStart)
        return max(0, end.timeIntervalSince(clippedStart))
    }

    private static func processAgentSpawn(
        _ payload: [String: Any],
        state: CodexParserState,
        lineDate: Date?
    ) {
        guard let threadId = payload["new_thread_id"] as? String else { return }
        state.spawnedAgents[threadId] = CodexParserState.SpawnedAgent(
            threadId: threadId,
            nickname: payload["new_agent_nickname"] as? String ?? "",
            role: payload["new_agent_role"] as? String ?? "",
            prompt: payload["prompt"] as? String ?? "",
            model: payload["model"] as? String ?? "unknown",
            spawnedAt: lineDate
        )
    }

    private static func categorizeCommand(_ cmd: String) -> String {
        let lowered = cmd.lowercased()
        if lowered.hasPrefix("git ") { return "git" }
        if lowered.hasPrefix("rg ") || lowered.hasPrefix("grep ") { return "grep" }
        if lowered.hasPrefix("cat ") || lowered.hasPrefix("head ") || lowered.hasPrefix("tail ") { return "read" }
        if lowered.hasPrefix("ls ") || lowered.hasPrefix("find ") { return "ls" }
        if lowered.hasPrefix("python") { return "python" }
        if lowered.hasPrefix("node ") || lowered.hasPrefix("npm ") { return "node" }
        if lowered.hasPrefix("swift ") { return "swift" }
        if lowered.hasPrefix("test ") || lowered.hasPrefix("[") { return "test" }
        return "shell"
    }
}
