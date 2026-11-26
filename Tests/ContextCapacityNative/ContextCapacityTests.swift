import Foundation
import ClaudeVisualizerCore

/// Links the actual native model and exporter, with only synthetic disk state.
@main struct ContextCapacityNativeTests {
    @MainActor static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let output = root.appendingPathComponent("state.json")
        let blob = root.appendingPathComponent("blob.json")
        let exporter = ExternalStateExporter(outputURL: output, blobWorldOutputURL: blob)
        let state = CodexParserState()
        let rollout = root.appendingPathComponent("rollout.jsonl")
        try Data().write(to: rollout)
        var checks = 0
        func check(_ value: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            precondition(value(), message)
        }
        func event(_ type: String, _ payload: [String: Any]) throws {
            var bytes = try JSONSerialization.data(withJSONObject: ["type": type, "payload": payload])
            bytes.append(10)
            let handle = try FileHandle(forWritingTo: rollout)
            try handle.seekToEnd()
            try handle.write(contentsOf: bytes)
            try handle.close()
            CodexParser.parseIncremental(from: rollout.path, into: state)
        }
        func tokens(_ limit: Any? = nil, input: Int = 900, last: Bool = true) throws {
            var info: [String: Any] = ["total_token_usage": ["input_tokens": 1000, "cached_input_tokens": 800, "output_tokens": 200, "total_tokens": 1200]]
            if last { info["last_token_usage"] = ["input_tokens": input, "cached_input_tokens": 700, "output_tokens": 50] }
            if let limit { info["model_context_window"] = limit }
            try event("event_msg", ["type": "token_count", "info": info])
        }
        func session() -> ClaudeSession {
            var row = ClaudeSession(
                id: "fixture", pid: 12345, cwd: "/fixture", startedAt: Date(), provider: .codex,
                usage: state.latestUsage, activeTime: 0, currentTaskStart: nil,
                currentTaskIsActive: false, hasPendingToolCall: false,
                totalTokensConsumed: state.cumulativeTokens, estimatedCostUSD: state.totalCost,
                weeklyTokensConsumed: state.weeklyTokens, weeklyActiveTime: 0, weeklyCostUSD: state.weeklyCost,
                totalCacheCreation: 0, totalCacheRead: state.cumulativeCachedInputTokens,
                totalInputTokens: state.cumulativeInputTokens, cacheVelocity: 0,
                hookBlockCount: 0, hookBlocks: [], isAlive: true, turns: [], subagents: [],
                toolCounts: [:], compactionCount: 0, contextVelocity: 0,
                longestTaskDuration: nil, jsonlLastModifiedAt: nil, jsonlFileAge: 0)
            row.runtimeModel = state.model
            row.contextWindowLimitHint = state.contextWindowLimit
            row.subagents = [SubagentInfo(id: "child", displayName: "Child", description: "", subagentType: "collab", model: state.model ?? "unknown", tokenCount: 600, estimatedCostUSD: 0, isActive: true, startDate: nil, lastActiveDate: nil, didComplete: false, contextWindowUsed: state.latestUsage?.contextWindowUsed, contextWindowLimit: row.resolvedContextWindowLimit, contextCapacitySource: row.contextCapacitySource)]
            return row
        }
        func publish(_ limit: Int?, _ used: Int?, _ source: String) throws {
            let row = session()
            let zero = ExternalStateExporter.WeeklyAggregate(tokens: 0, costUSD: 0, activeSeconds: 0)
            exporter.export(claudeSessions: [], codexSessions: [row], claudeRateLimits: nil, codexRateLimits: nil, claudeWeekly: zero, codexWeekly: zero)
            let data = try Data(contentsOf: output)
            check(data == (try! Data(contentsOf: blob)), "disk and Blob World exports agree")
            let raw = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            let result = (raw["sessions"] as! [[String: Any]])[0]
            check(result["contextLimit"] as? Int == limit, "resolved capacity")
            check(result["contextUsed"] as? Int == used, "genuine usage remains available")
            check(result["contextCapacitySource"] as? String == source, "export preserves explicit estimate/observation/unavailable provenance")
            let child = (result["children"] as! [[String: Any]])[0]
            check(child["contextCapacitySource"] as? String == source, "child estimate cannot become exact during native serialization")
            let live = ReadOnlyLiveSnapshot(export: data)!
            check(live.sessions.first?["contextCapacitySource"] as? String == source, "read-only API retains capacity provenance")
            check((live.sessions.first?["contextPercent"] == nil) == (limit == nil || used == nil), "read-only API never manufactures zero percent")
            if let limit, let used {
                let fraction = Double(used) / Double(limit)
                check(abs((result["contextFraction"] as! Double) - fraction) < 0.001, "published context fraction")
                check(result["healthPhase"] as? String == row.healthPhase.rawValue, "health agrees with native row")
            } else {
                check(result["contextFraction"] == nil, "missing data is not 0%")
                check(result["healthPhase"] == nil && result["healthColor"] == nil, "missing data is not Fresh/green")
                check(row.healthPhase == .unavailable, "native health unavailable without fraction")
            }
            let projected = try NetworkStateProjection.encode(data)
            let network = try JSONSerialization.jsonObject(with: projected) as! [String: Any]
            let networkRow = (network["sessions"] as! [[String: Any]])[0]
            check(networkRow["contextCapacitySource"] as? String == source, "network projection retains provenance")
            check((networkRow["children"] as! [[String: Any]])[0]["contextCapacitySource"] as? String == source, "network child estimate retains provenance")
            let dto = try DashboardStateDTO(legacyExport: projected)
            check(dto.sessions[0].contextLimit == limit && dto.sessions[0].contextUsed == used, "dashboard DTO preserves counters")
            let peer = try PeerState.decode(projected)
            let peerFeed = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PeerBlobFeed.sessions(from: peer))) as! [[String: Any]]
            check(peerFeed.first?["contextCapacitySource"] as? String == source, "peer Blob World feed retains provenance")
            let totals = result["tokens"] as! [String: Any]
            check(totals["total"] as? Int == state.cumulativeTokens, "lifetime tokens unchanged by capacity policy")
            if source == "estimated", used != nil {
                check(row.healthTooltip.contains("Estimated"), "native estimate tooltip is explicit")
            }
        }
        try event("session_meta", ["id": "fixture", "model": "gpt-5.4"])
        try publish(1_000_000, nil, "estimated")
        try tokens()
        try publish(1_000_000, 900, "estimated")
        let cost = state.totalCost
        try tokens(128000)
        try publish(128000, 900, "observed")
        let observed = session()
        try event("turn_context", ["model": "gpt-5.4"])
        check(state.contextWindowLimit == 128000, "same-model metadata preserves capacity")
        try event("session_meta", ["id": "copied-parent", "model": "parent-model"])
        check(state.model == "gpt-5.4" && state.contextWindowLimit == 128000, "copied parent metadata cannot change this session")
        try tokens()
        try publish(128000, 900, "observed")
        try tokens(64000, last: false)
        try publish(64000, 900, "observed")
        try tokens(0)
        check(observed != session(), "changing observed capacity to an estimate invalidates native row equality")
        try publish(1_000_000, 900, "estimated")
        for invalid: Any in [-1, true, 1.5, "128000", NSNull(), 1e30] {
            try tokens(128000)
            try tokens(invalid)
            try publish(1_000_000, 900, "estimated")
        }
        try event("turn_context", ["model": "unknown-model"])
        try publish(nil, nil, "unavailable")
        check(state.cumulativeTokens == 1200 && state.totalCost == cost, "model switch preserves lifetime totals and cost")
        try tokens()
        try publish(nil, 900, "unavailable")
        try event("event_msg", ["type": "task_started", "model_context_window": 1800])
        try publish(1800, 900, "observed")
        check(session().healthPhase == .heavy, "observed fraction drives health")
        try tokens(input: 0)
        try publish(1800, 0, "observed")
        state.reset()
        check(state.cumulativeTokens == 1200 && state.totalCost == cost, "reset preserves lifetime accounting")
        try Data().write(to: rollout)
        try event("session_meta", ["id": "new-fixture"])
        try tokens()
        try publish(nil, 900, "unavailable")
        try tokens(64000)
        try event("turn_context", ["model": "actual-first-model"])
        try publish(64000, 900, "observed")
        check(state.latestUsage?.model == "actual-first-model", "initial model identification keeps genuine observed context")
        try Data().write(to: rollout)
        try event("session_meta", ["id": "truncated", "model": "gpt-5.4"])
        try tokens()
        try publish(1_000_000, 900, "estimated")
        check(state.sessionId == "truncated", "truncation resets model/capacity")
        check(state.cumulativeTokens == 1200 && state.totalCost == cost, "truncation/replay cannot charge the same tokens twice")
        check(ModelPricingRegistry.exactCodexContextWindowLimit(forModel: "custom-gpt-5.4-unregistered") == nil, "substring pricing matcher is not a capacity estimate")
        let legacy = try PeerState.decode(Data(#"{"sessions":[{"id":"legacy","provider":"codex","status":"available","contextFraction":0.5}]}"#.utf8))
        check(legacy.sessions[0].contextCapacitySource == nil && legacy.sessions[0].contextFraction == 0.5, "older peer payloads preserve their context display")
        let future = try PeerState.decode(Data(#"{"sessions":[{"id":"future","provider":"codex","status":"available","contextCapacitySource":"future-source"}]}"#.utf8))
        check(future.sessions[0].contextCapacitySource == .unavailable, "unrecognized provenance cannot become exact or discard the peer row")
        check(OperationalRules.healthPhase(provider: .claude, contextUsed: 250000, usageFraction: nil) == .heavy, "Claude health unchanged")
        print("PASS: \(checks) source-linked native/export/network/peer context assertions")
    }
}
