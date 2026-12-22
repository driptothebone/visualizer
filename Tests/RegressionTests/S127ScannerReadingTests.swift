import ClaudeVisualizerCore
import Foundation

// s127 — three Claude-side scanner readings the owner caught on 2026-09-24.
//
// 1. A session that hit the 5-hour limit read "0 / 200K · 0% · <synthetic>":
//    Claude Code's own limit notice (model `<synthetic>`, zero usage,
//    `isApiErrorMessage`) replaced the latest model/context reading.
// 2. The Claude 5-hour bar rubber-banded 100% → 51% → 100%: an idle session's
//    statusline file was rewritten with its CACHED older reading, and the file
//    mtime made that old reading look like the freshest observation.
// 3. j0000 showed two "uv run" robots while Claude Code listed one shell: the
//    other was stopped with `TaskStop`, which writes no task-notification.
//
// Fixture lines copy the real entry SHAPES (ids and paths are made up).

private func s127ReadingExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func s127ReadingTempFile(_ name: String, _ text: String) -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("s127-reading-\(name)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("s.jsonl")
    try! Data(text.utf8).write(to: url)
    return url
}

private func s127ReadingAppend(_ text: String, to url: URL) {
    let handle = try! FileHandle(forWritingTo: url)
    handle.seekToEndOfFile()
    handle.write(Data(text.utf8))
    try? handle.close()
}

private func s127ReadingSource(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let text = try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8) else {
        fputs("FAIL: could not read source \(relative)\n", stderr)
        exit(1)
    }
    return text
}

func runS127ScannerReadingTests() {
    testS127SyntheticLimitNoticeKeepsTheSessionsRealReading()
    testS127SyntheticLimitNoticeInItsOwnReadKeepsTheReading()
    testS127SyntheticNoticeNeverRenamesASubagentModel()
    testS127StatuslineRewriteKeepsItsReadingsOriginalDate()
    testS127StaleStatuslineRewriteCannotRubberBandTheFiveHourBar()
    testS127MidWindowResetAndNewCallsStillWin()
    testS127TaskStopClosesTheStoppedShellOnly()
    testS127TaskStopAcrossReadsFailuresAndLegacyKillShell()
}

// MARK: - 1. <synthetic> limit notices

private let s127RealOpusLine = #"{"type":"assistant","timestamp":"2026-09-24T13:41:40.000Z","effort":"high","message":{"id":"msg_real_1","model":"claude-opus-5-5","role":"assistant","type":"message","stop_reason":"end_turn","content":[{"type":"text","text":"Done."}],"usage":{"input_tokens":2,"cache_creation_input_tokens":1000,"cache_read_input_tokens":449000,"output_tokens":120}}}"#

/// The exact shape Claude Code wrote at 15:41 CEST: model `<synthetic>`, all
/// zero usage, `isApiErrorMessage`, `perTurnEffort` but no top-level `effort`.
private let s127SyntheticLimitLine = #"{"type":"assistant","timestamp":"2026-09-24T13:41:49.796Z","message":{"id":"f0d0da98-0000-4000-8000-000000000001","container":null,"model":"<synthetic>","role":"assistant","stop_reason":"stop_sequence","stop_sequence":"","type":"message","usage":{"input_tokens":0,"output_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"server_tool_use":{"web_search_requests":0,"web_fetch_requests":0},"service_tier":null,"cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":0}},"content":[{"type":"text","text":"You've hit your session limit · resets 6:20pm (America/New_York)"}]},"requestId":"req_s127_synthetic","quotaLimits":{"status":"rejected","resetsAt":1790266800,"rateLimitType":"five_hour"},"error":"rate_limit","isApiErrorMessage":true,"apiErrorStatus":429,"perTurnEffort":"high"}"#

private let s127ReadingPrelude = [
    #"{"type":"user","timestamp":"2026-09-24T13:40:00.000Z","message":{"role":"user","content":"keep going"}}"#,
    s127RealOpusLine,
    #"{"type":"system","subtype":"turn_duration","durationMs":100000,"timestamp":"2026-09-24T13:41:40.100Z"}"#,
].joined(separator: "\n") + "\n"

private let s127ReadingLimitTail = [
    #"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-09-24T13:41:48.419Z","content":"<task-notification>\n<task-id>aexample0001</task-id>\n<status>completed</status>\n</task-notification>"}"#,
    #"{"type":"user","timestamp":"2026-09-24T13:41:48.500Z","message":{"role":"user","content":"why did it stop?"}}"#,
    s127SyntheticLimitLine,
    #"{"type":"system","subtype":"turn_duration","durationMs":1376,"timestamp":"2026-09-24T13:41:49.801Z"}"#,
].joined(separator: "\n") + "\n"

private func testS127SyntheticLimitNoticeKeepsTheSessionsRealReading() {
    let json = try! JSONSerialization.jsonObject(with: Data(s127SyntheticLimitLine.utf8)) as! [String: Any]
    s127ReadingExpect(ClaudeJSONLHeuristics.isSyntheticAssistantEntry(json),
                      "the limit notice is recognized as a synthetic placeholder")
    let real = try! JSONSerialization.jsonObject(with: Data(s127RealOpusLine.utf8)) as! [String: Any]
    s127ReadingExpect(!ClaudeJSONLHeuristics.isSyntheticAssistantEntry(real),
                      "a real response is not synthetic")
    var errorOnly = real
    errorOnly["isApiErrorMessage"] = true
    s127ReadingExpect(ClaudeJSONLHeuristics.isSyntheticAssistantEntry(errorOnly),
                      "an API-error entry is not a call's reading whatever model it names")

    let before = ConversationParser.parse(
        from: s127ReadingTempFile("prelude", s127ReadingPrelude).path,
        forceFinalizeOpenTurn: true
    )
    let url = s127ReadingTempFile("limit", s127ReadingPrelude + s127ReadingLimitTail)
    let stats = ConversationParser.parse(from: url.path, forceFinalizeOpenTurn: true)

    s127ReadingExpect(stats.usage?.model == "claude-opus-5-5",
                      "the model stays the session's real model, not <synthetic> (got \(stats.usage?.model ?? "nil"))")
    s127ReadingExpect(stats.usage?.contextWindowUsed == 450_002,
                      "the context reading stays 450K, not 0 (got \(stats.usage?.contextWindowUsed ?? -1))")
    s127ReadingExpect(stats.usage?.contextWindowLimit == 1_000_000,
                      "the context limit stays Opus 5.5's 1M, not the 200K fallback (got \(stats.usage?.contextWindowLimit ?? -1))")
    s127ReadingExpect(stats.usage?.effort == "high", "the effort tag survives")
    s127ReadingExpect(stats.totalTokensConsumed == before.totalTokensConsumed
                      && stats.estimatedCostUSD == before.estimatedCostUSD
                      && stats.totalCacheRead == before.totalCacheRead,
                      "the notice adds no tokens or cost: it is not an API call")
    s127ReadingExpect(!stats.hasPendingToolCall && stats.activeTools.isEmpty,
                      "the notice still ends the turn (the session really stopped)")
}

/// Incremental: the notice arrives in a later read than the real reading.
private func testS127SyntheticLimitNoticeInItsOwnReadKeepsTheReading() {
    let url = s127ReadingTempFile("limit-incremental", s127ReadingPrelude)
    let state = IncrementalParserState()
    ConversationParser.parseIncremental(from: url.path, into: state)
    s127ReadingExpect(state.latestUsage?.model == "claude-opus-5-5", "first read holds the real reading")
    s127ReadingAppend(s127ReadingLimitTail, to: url)
    ConversationParser.parseIncremental(from: url.path, into: state)
    s127ReadingExpect(state.latestUsage?.model == "claude-opus-5-5"
                      && state.latestUsage?.contextWindowUsed == 450_002,
                      "a notice read on its own does not blank the live row")

    // Resuming after the reset: the next real call takes over as usual.
    s127ReadingAppend(#"{"type":"assistant","timestamp":"2026-09-24T16:21:30.000Z","effort":"high","message":{"id":"msg_real_2","model":"claude-opus-5-5","role":"assistant","type":"message","content":[{"type":"text","text":"Back."}],"usage":{"input_tokens":3,"cache_creation_input_tokens":2000,"cache_read_input_tokens":455000,"output_tokens":10}}}"# + "\n", to: url)
    ConversationParser.parseIncremental(from: url.path, into: state)
    s127ReadingExpect(state.latestUsage?.contextWindowUsed == 457_003,
                      "the next real call replaces the reading")
}

private func testS127SyntheticNoticeNeverRenamesASubagentModel() {
    let lines = [
        #"{"type":"user","timestamp":"2026-09-24T13:40:51.000Z","message":{"role":"user","content":"Audit the auth flow"}}"#,
        #"{"type":"assistant","timestamp":"2026-09-24T13:41:40.000Z","message":{"id":"msg_sub_1","model":"claude-opus-5-5","content":[{"type":"text","text":"Working"}],"usage":{"input_tokens":5,"cache_creation_input_tokens":0,"cache_read_input_tokens":40000,"output_tokens":50}}}"#,
        s127SyntheticLimitLine,
    ].joined(separator: "\n") + "\n"
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("s127-reading-sub-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("agent-aexample0002.jsonl")
    try! Data(lines.utf8).write(to: url)

    let info = ConversationParser.parseSubagent(from: url.path)
    s127ReadingExpect(info?.model == "claude-opus-5-5",
                      "a subagent cut off by the limit keeps its real model (got \(info?.model ?? "nil"))")
    s127ReadingExpect(info?.tokenCount == 40_055, "the notice adds no subagent tokens")
}

// MARK: - 2. Statusline rewrites of a cached reading

/// A statusline payload shaped like the real files (`rate_limits` plus the
/// fields Claude Code refreshes on every render).
private func s127Statusline(
    fiveHour: Int,
    resetsAt: Int,
    weekly: Int = 45,
    apiDurationMs: Int,
    cacheWarm: Bool = true
) -> Data {
    let payload: [String: Any] = [
        "session_id": "00000000-0000-4000-8000-000000000000",
        "cost": ["total_cost_usd": 12.5, "total_duration_ms": 999_999, "total_api_duration_ms": apiDurationMs],
        "context_window": ["context_window_size": 1_000_000, "used_percentage": 46],
        "prompt_cache": ["warm": cacheWarm, "ttl": "1h", "expires_at": 1_790_270_631],
        "rate_limits": [
            "five_hour": ["used_percentage": fiveHour, "resets_at": resetsAt],
            "seven_day": ["used_percentage": weekly, "resets_at": 1_790_733_600],
        ],
    ]
    return try! JSONSerialization.data(withJSONObject: payload)
}

private func s127Local(_ hour: Int, _ minute: Int) -> Date {
    // 2026-09-24 in CEST (UTC+2), matching the owner's report.
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 2 * 3600)!
    return calendar.date(from: DateComponents(year: 2026, month: 9, day: 24, hour: hour, minute: minute))!
}

private func testS127StatuslineRewriteKeepsItsReadingsOriginalDate() {
    let resets = 1_790_266_800 // 18:20 CEST
    var clock = ClaudeStatuslineRateLimits.ObservationClock()
    let path = "/tmp/rate-limits-visualizer.json"

    let first = ClaudeStatuslineRateLimits.reading(
        data: s127Statusline(fiveHour: 51, resetsAt: resets, apiDurationMs: 15_000_000),
        path: path, modificationDate: s127Local(14, 16), clock: &clock
    )
    s127ReadingExpect(first?.fiveHour?.observedAt == s127Local(14, 16), "a first sighting is dated by its write")

    // The cache went cold and the owner touched the prompt: Claude Code
    // re-rendered the statusline with its cached reading, no API call.
    let rerender = ClaudeStatuslineRateLimits.reading(
        data: s127Statusline(fiveHour: 51, resetsAt: resets, apiDurationMs: 15_000_000, cacheWarm: false),
        path: path, modificationDate: s127Local(18, 5), clock: &clock
    )
    s127ReadingExpect(rerender?.fiveHour?.usedPercentage == 51
                      && rerender?.fiveHour?.observedAt == s127Local(14, 16)
                      && rerender?.sevenDay?.observedAt == s127Local(14, 16),
                      "a rewrite of an unchanged reading keeps the date it was taken, not the rewrite's mtime")

    let a = ClaudeStatuslineRateLimits.readingFingerprint(
        try! JSONSerialization.jsonObject(with: s127Statusline(fiveHour: 51, resetsAt: resets, apiDurationMs: 1)) as! [String: Any])
    let b = ClaudeStatuslineRateLimits.readingFingerprint(
        try! JSONSerialization.jsonObject(with: s127Statusline(fiveHour: 51, resetsAt: resets, apiDurationMs: 1, cacheWarm: false)) as! [String: Any])
    let c = ClaudeStatuslineRateLimits.readingFingerprint(
        try! JSONSerialization.jsonObject(with: s127Statusline(fiveHour: 51, resetsAt: resets, apiDurationMs: 2)) as! [String: Any])
    s127ReadingExpect(a != nil && a == b, "cache warmth and other render-only fields do not make a new reading")
    s127ReadingExpect(a != c, "a new API call (api duration advanced) is a new reading")
    s127ReadingExpect(ClaudeStatuslineRateLimits.readingFingerprint(["session_id": "x"]) == nil,
                      "a payload with no rate_limits has no reading")

    clock.retain(paths: [])
    s127ReadingExpect(clock.trackedPathCount == 0, "files that leave the polled set are forgotten")
}

/// The owner's 18:05 rubber band, replayed: j0000 hit the limit (100%, window
/// resets 18:20) at 15:41; the idle visualizer session last called at 14:16
/// holding 51% for the SAME window; the account API polled 100% at 18:03; at
/// 18:05 the visualizer session's statusline re-rendered its cached 51%.
private func testS127StaleStatuslineRewriteCannotRubberBandTheFiveHourBar() {
    let resets = 1_790_266_800
    let resetsAt = Date(timeIntervalSince1970: TimeInterval(resets))
    let api = RateLimits(fiveHour: RateLimits.RateWindow(
        usedPercentage: 100, resetsAt: resetsAt, windowType: .fiveHour,
        canBeStaleImmediatelyAfterReset: false, observedAt: s127Local(18, 3),
        maximumObservationAge: DomainTiming.Claude.quotaCacheTTL
    ))

    // Before: stamping the rewrite's mtime makes the 51% the freshest reading.
    let mtimeStamped = RateLimits.merged(
        RateLimits(fiveHour: RateLimits.RateWindow(usedPercentage: 51, resetsAt: resetsAt, windowType: .fiveHour, observedAt: s127Local(18, 5))),
        api
    )
    s127ReadingExpect(mtimeStamped?.fiveHour?.usedPercentage == 51,
                      "precondition: the mtime stamp is what let the old 51% win")

    var clock = ClaudeStatuslineRateLimits.ObservationClock()
    let j0000 = "/tmp/rate-limits-j0000.json"
    let visualizer = "/tmp/rate-limits-visualizer.json"
    // The app saw both readings as they were written…
    var files = RateLimits.merged(
        ClaudeStatuslineRateLimits.reading(
            data: s127Statusline(fiveHour: 51, resetsAt: resets, apiDurationMs: 15_000_000),
            path: visualizer, modificationDate: s127Local(14, 16), clock: &clock),
        ClaudeStatuslineRateLimits.reading(
            data: s127Statusline(fiveHour: 100, resetsAt: resets, apiDurationMs: 19_000_000),
            path: j0000, modificationDate: s127Local(15, 42), clock: &clock)
    )
    s127ReadingExpect(RateLimits.merged(files, api)?.fiveHour?.usedPercentage == 100, "at 18:03 the bar reads 100%")

    // …then both files are rewritten with unchanged readings (18:05 re-render
    // of the idle session; j0000 re-renders too), and the loader re-reads all.
    files = RateLimits.merged(
        ClaudeStatuslineRateLimits.reading(
            data: s127Statusline(fiveHour: 51, resetsAt: resets, apiDurationMs: 15_000_000, cacheWarm: false),
            path: visualizer, modificationDate: s127Local(18, 5), clock: &clock),
        ClaudeStatuslineRateLimits.reading(
            data: s127Statusline(fiveHour: 100, resetsAt: resets, apiDurationMs: 19_000_000, cacheWarm: false),
            path: j0000, modificationDate: s127Local(17, 50), clock: &clock)
    )
    let merged = RateLimits.merged(files, api)
    s127ReadingExpect(merged?.fiveHour?.usedPercentage == 100,
                      "an idle session re-rendering its cached 51% no longer drags the bar down (got \(merged?.fiveHour?.usedPercentage ?? -1))")
    s127ReadingExpect(files?.fiveHour?.usedPercentage == 100,
                      "with no API source the files alone still read 100%")

    // The loader and the scan actor go through the clock, not the raw mtime.
    let loader = s127ReadingSource("visualizer/visualizer/ClaudeVisualizer/Models/RateLimits.swift")
    let actor = s127ReadingSource("visualizer/visualizer/ClaudeVisualizer/Services/ClaudeProviderScanService.swift")
    // #194: the loop moved to ClaudeVisualizerCore, where Linux tests it.
    let coreLoader = s127ReadingSource("Sources/ClaudeVisualizerCore/ClaudeStatuslineRateLimits.swift")
    s127ReadingExpect(loader.contains("ClaudeStatuslineRateLimits.load(files: files, clock: &clock, readingsCountFrom: readingsCountFrom)")
                      && coreLoader.contains("ClaudeStatuslineRateLimits.reading(") && !loader.contains("parseWindows(")
                      && !coreLoader.contains("parseWindows("),
                      "the statusline loader dates readings through the observation clock")
    s127ReadingExpect(actor.contains("RateLimits.load(files: countedFiles, clock: &rateLimitObservationClock, readingsCountFrom: readingsCountFrom)"),
                      "the scan actor keeps one clock across polls")
}

private func testS127MidWindowResetAndNewCallsStillWin() {
    let resets = 1_790_733_600
    var clock = ClaudeStatuslineRateLimits.ObservationClock()
    // Session A read 80% at 09:00 and went idle; Anthropic reset the window
    // mid-way and session B's next call read 2% at 10:00 (same resets_at).
    let a = ClaudeStatuslineRateLimits.reading(
        data: s127Statusline(fiveHour: 80, resetsAt: resets, apiDurationMs: 100),
        path: "/tmp/a.json", modificationDate: s127Local(9, 0), clock: &clock)
    let b = ClaudeStatuslineRateLimits.reading(
        data: s127Statusline(fiveHour: 2, resetsAt: resets, apiDurationMs: 200),
        path: "/tmp/b.json", modificationDate: s127Local(10, 0), clock: &clock)
    // A re-renders its stale 80% later; it must not undo the reset.
    let aRerender = ClaudeStatuslineRateLimits.reading(
        data: s127Statusline(fiveHour: 80, resetsAt: resets, apiDurationMs: 100, cacheWarm: false),
        path: "/tmp/a.json", modificationDate: s127Local(11, 0), clock: &clock)
    s127ReadingExpect(RateLimits.merged(a, b)?.fiveHour?.usedPercentage == 2,
                      "a mid-window reset (fresh lower reading) still wins")
    s127ReadingExpect(RateLimits.merged(aRerender, b)?.fiveHour?.usedPercentage == 2,
                      "a later re-render of the pre-reset reading does not undo it")

    // A session calling again at an unchanged percentage IS a fresh reading.
    let bAgain = ClaudeStatuslineRateLimits.reading(
        data: s127Statusline(fiveHour: 2, resetsAt: resets, apiDurationMs: 260),
        path: "/tmp/b.json", modificationDate: s127Local(12, 0), clock: &clock)
    s127ReadingExpect(bAgain?.fiveHour?.observedAt == s127Local(12, 0),
                      "a new call at the same percentage refreshes the observation date")
}

// MARK: - 3. TaskStop closes a background shell

private func s127BashLaunch(_ toolUseId: String, at time: String, dir: String) -> String {
    #"{"type":"assistant","timestamp":"2026-09-24T\#(time)Z","message":{"id":"msg_\#(toolUseId)","model":"claude-opus-5-5","content":[{"type":"tool_use","id":"\#(toolUseId)","name":"Bash","input":{"command":"cd /Users/example/\#(dir) && exec uv run python src/app/web.py --port 3010 > /tmp/example/marketing-local.log 2>&1","description":"Start local server on port 3010","run_in_background":true}}],"usage":{"input_tokens":1,"cache_creation_input_tokens":0,"cache_read_input_tokens":1000,"output_tokens":10}}}"#
}

private func s127BashLaunchResult(_ toolUseId: String, taskId: String, at time: String) -> String {
    #"{"type":"user","timestamp":"2026-09-24T\#(time)Z","message":{"role":"user","content":[{"tool_use_id":"\#(toolUseId)","type":"tool_result","content":"Command running in background with ID: \#(taskId). Output is being written to: /private/tmp/example/tasks/\#(taskId).output","is_error":false}]},"toolUseResult":{"backgroundTaskId":"\#(taskId)"}}"#
}

private func s127TaskStop(_ toolUseId: String, target: String, at time: String, tool: String = "TaskStop", key: String = "task_id") -> String {
    #"{"type":"assistant","timestamp":"2026-09-24T\#(time)Z","message":{"id":"msg_\#(toolUseId)","model":"claude-opus-5-5","content":[{"type":"tool_use","id":"\#(toolUseId)","name":"\#(tool)","input":{"\#(key)":"\#(target)"}}],"usage":{"input_tokens":1,"cache_creation_input_tokens":0,"cache_read_input_tokens":1000,"output_tokens":10}}}"#
}

private func s127TaskStopResult(_ toolUseId: String, target: String, at time: String, isError: Bool = false) -> String {
    let text = isError
        ? "No task found with ID: \(target)"
        : #"{\"message\":\"Successfully stopped task: \#(target) (cd /Users/example && exec uv run python src/app/web.py)\",\"task_id\":\"\#(target)\",\"task_type\":\"local_bash\"}"#
    return #"{"type":"user","timestamp":"2026-09-24T\#(time)Z","message":{"role":"user","content":[{"tool_use_id":"\#(toolUseId)","type":"tool_result","content":"\#(text)","is_error":\#(isError)}]},"toolUseResult":{"message":"Successfully stopped task: \#(target)","task_id":"\#(target)","task_type":"local_bash"}}"#
}

/// j0000's real sequence: launch the server (11:08), stop it with TaskStop
/// (11:43, no notification ever follows), relaunch it from another worktree
/// (11:44). Claude Code's shell panel lists one running shell; so must we.
private func testS127TaskStopClosesTheStoppedShellOnly() {
    s127ReadingExpect(BackgroundTaskRules.stopTargetId(toolName: "TaskStop", input: ["task_id": "b6example1"]) == "b6example1",
                      "TaskStop names its target")
    s127ReadingExpect(BackgroundTaskRules.stopTargetId(toolName: "KillShell", input: ["shell_id": "b6example1"]) == "b6example1",
                      "KillShell (older name) names its target")
    s127ReadingExpect(BackgroundTaskRules.stopTargetId(toolName: "Bash", input: ["task_id": "x"]) == nil
                      && BackgroundTaskRules.stopTargetId(toolName: "TaskStop", input: [:]) == nil,
                      "other tools and an id-less stop target nothing")

    let lines = [
        #"{"type":"user","timestamp":"2026-09-24T11:08:00.000Z","message":{"role":"user","content":"start the server"}}"#,
        s127BashLaunch("toolu_launch_1", at: "11:08:48.107", dir: "release-signin"),
        s127BashLaunchResult("toolu_launch_1", taskId: "b6example1", at: "11:09:06.079"),
        s127TaskStop("toolu_stop_1", target: "b6example1", at: "11:43:59.325"),
        s127TaskStopResult("toolu_stop_1", target: "b6example1", at: "11:43:59.383"),
        s127BashLaunch("toolu_launch_2", at: "11:44:04.625", dir: "subscription-polish"),
        s127BashLaunchResult("toolu_launch_2", taskId: "b0example2", at: "11:44:07.574"),
    ].joined(separator: "\n") + "\n"
    let url = s127ReadingTempFile("taskstop", lines)
    let state = IncrementalParserState()
    ConversationParser.parseIncremental(from: url.path, into: state)

    s127ReadingExpect(Set(state.openBackgroundTasks.keys) == ["b0example2"],
                      "the stopped shell closes, the relaunched one stays open (got \(state.openBackgroundTasks.keys.sorted()))")
    s127ReadingExpect(Set(state.openBackgroundTaskDetails.keys) == ["b0example2"],
                      "the robot details move with the open set")
    s127ReadingExpect(state.backgroundShellCount == 1 && state.openBackgroundTaskList.count == 1,
                      "one background task, one robot")
    s127ReadingExpect(state.pendingBackgroundStopToolUses.isEmpty, "the resolved stop leaves no pending entry")
}

private func testS127TaskStopAcrossReadsFailuresAndLegacyKillShell() {
    let prelude = [
        #"{"type":"user","timestamp":"2026-09-24T11:08:00.000Z","message":{"role":"user","content":"start both"}}"#,
        s127BashLaunch("toolu_l1", at: "11:08:48.000", dir: "one"),
        s127BashLaunchResult("toolu_l1", taskId: "bexample01", at: "11:08:49.000"),
        s127BashLaunch("toolu_l2", at: "11:08:50.000", dir: "two"),
        s127BashLaunchResult("toolu_l2", taskId: "bexample02", at: "11:08:51.000"),
        // The stop call lands in this read; its result arrives in the next.
        s127TaskStop("toolu_s1", target: "bexample01", at: "11:10:00.000"),
    ].joined(separator: "\n") + "\n"
    let url = s127ReadingTempFile("taskstop-split", prelude)
    let state = IncrementalParserState()
    ConversationParser.parseIncremental(from: url.path, into: state)
    s127ReadingExpect(state.openBackgroundTasks.count == 2 && state.pendingBackgroundStopToolUses["toolu_s1"] == "bexample01",
                      "a stop without its result yet closes nothing")

    s127ReadingAppend([
        s127TaskStopResult("toolu_s1", target: "bexample01", at: "11:10:00.100"),
        // A FAILED stop leaves its target open.
        s127TaskStop("toolu_s2", target: "bexample02", at: "11:11:00.000"),
        s127TaskStopResult("toolu_s2", target: "bexample02", at: "11:11:00.100", isError: true),
    ].joined(separator: "\n") + "\n", to: url)
    ConversationParser.parseIncremental(from: url.path, into: state)
    s127ReadingExpect(Set(state.openBackgroundTasks.keys) == ["bexample02"],
                      "a stop split across reads closes its task; a failed stop does not (got \(state.openBackgroundTasks.keys.sorted()))")

    s127ReadingAppend([
        s127TaskStop("toolu_s3", target: "bexample02", at: "11:12:00.000", tool: "KillShell", key: "shell_id"),
        s127TaskStopResult("toolu_s3", target: "bexample02", at: "11:12:00.100"),
    ].joined(separator: "\n") + "\n", to: url)
    ConversationParser.parseIncremental(from: url.path, into: state)
    s127ReadingExpect(state.openBackgroundTasks.isEmpty && state.openBackgroundTaskDetails.isEmpty,
                      "the older KillShell(shell_id) form closes its shell too")

    // Pending stops are cleared with the other pending background tool uses.
    state.pendingBackgroundStopToolUses["toolu_orphan"] = "bexample03"
    state.clearPendingToolUses()
    s127ReadingExpect(state.pendingBackgroundStopToolUses.isEmpty, "a human interrupt clears pending stops")
    state.pendingBackgroundStopToolUses["toolu_orphan"] = "bexample03"
    state.resetConversationState()
    s127ReadingExpect(state.pendingBackgroundStopToolUses.isEmpty, "/clear clears pending stops")
    state.pendingBackgroundStopToolUses["toolu_orphan"] = "bexample03"
    state.reset()
    s127ReadingExpect(state.pendingBackgroundStopToolUses.isEmpty, "a full reset clears pending stops")
}
