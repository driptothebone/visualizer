import Foundation
import ClaudeVisualizerCore

// Hostile local and peer exports still cross a privacy boundary. Bounded public
// names and new telemetry fields are allowed; paths, credentials and prose are not.
func testDashboardDTOExcludesPrivateCanaries() {
    let path = "/Users/canary/secret-project/.claude/transcript.jsonl"
    let token = "sk-test-dashboard-private-token"
    let prose = "transcript canary: " + String(repeating: "p", count: 5 * 1024)
    let source: [String: Any] = [
        "schemaVersion": 1, "machineName": path, "generatedAt": "2026-09-29T10:00:00Z",
        "counts": ["total": 1, "active": 1, "available": 0, "dead": 0],
        "sessions": [[
            "id": path, "provider": "claude", "displayName": prose,
            "role": token, "status": "working", "operationalState": "agentsWorking",
            "cwd": path, "goalObjective": prose, "goalActive": true,
            "model": token, "route": path, "activeTool": prose,
            "activeTools": [prose], "tokens": ["total": 123],
            "backgroundTasks": [["description": prose, "label": token]],
            "children": [["id": token, "provider": "hermes", "displayName": path,
                           "role": prose, "status": "available", "cwd": path, "children": []]]
        ]],
        "apiKey": token, "transcript": prose,
        "rateLimits": ["claude": ["weeklyAccountFingerprint": token]]
    ]
    let raw = try! JSONSerialization.data(withJSONObject: source)
    let dto = try! DashboardStateDTO(legacyExport: raw)
    let data = try! JSONEncoder().encode(dto)
    let text = String(decoding: data, as: UTF8.self)
    for forbidden in [path, token, prose, "cwd", "goalObjective", "apiKey", "transcript", "backgroundTasks", "weeklyAccountFingerprint"] {
        precondition(!text.contains(forbidden), "dashboard DTO leaked \(forbidden)")
    }
    precondition(dto.schemaVersion == 2)
    precondition(dto.sessions.count == 1 && dto.sessions[0].children.count == 1)
    precondition(dto.sessions[0].goalActive && dto.sessions[0].status == "working")
    precondition(dto.sessions[0].tokens.total == 123)
    precondition(dto.sessions[0].displayName == "Claude session")
    let reordered = source.merging(["sessions": [[
        "id": "another", "provider": "codex", "status": "available", "children": []
    ], (source["sessions"]! as! [[String: Any]])[0]]]) { _, new in new }
    let second = try! DashboardStateDTO(legacyExport: try! JSONSerialization.data(withJSONObject: reordered))
    precondition(dto.sessions[0].id == second.sessions[1].id, "opaque ID must survive roster reordering")
    precondition(!dto.sessions[0].id.contains("/Users/") && dto.sessions[0].id != path)
}

func testDashboardSafeLabelsAndAccountCorrelation() {
    precondition(ModelPricingRegistry.knownContextWindowLimit(forModel: "claude-opus-4-6") == 1_000_000)
    precondition(ModelPricingRegistry.knownContextWindowLimit(forModel: "gpt-5.6-sol") == 1_050_000)
    precondition(ModelPricingRegistry.knownContextWindowLimit(forModel: "unknown-model") == nil)
    precondition(ModelPricingRegistry.knownContextWindowLimit(forModel: "default") == nil)
    precondition(ModelPricingRegistry.knownContextWindowLimit(forModel: "unknown-model", observedLimit: 128_000) == 128_000)
    precondition(ModelPricingRegistry.knownContextWindowLimit(forModel: "gpt-5.6-sol", observedLimit: 272_000) == 272_000)
    precondition(ModelPricingRegistry.knownContextWindowLimit(forModel: "unknown-model", observedLimit: 0) == nil)

    for name in ["claude-opus-4-5", "gpt-5.1-codex", "glm-4.6", "deepseek-chat",
                 "Robin’s office Mac", "claude-opus-5-5[1m]", "ChatGPT Codex (subscription)", "S01", "America/New_York"] {
        precondition(DashboardSafeLabel.label(name, dimension: "model") == name, "model label lost: \(name)")
    }
    let path = "/Users/x/private-model.gguf"
    let keyLike = "sk-example-secret"
    let input: [String: Any] = [
        "schemaVersion": 1, "machineName": "Robin’s office Mac",
        "sessions": [["id": "a", "provider": "hermes", "model": "claude-opus-4-5",
                      "backendProvider": "deepseek-chat", "route": "ChatGPT Codex (subscription)", "displayName": "S01",
                      "children": []],
                     ["id": "b", "provider": "claude", "model": path, "route": keyLike, "children": []],
                     ["id": "c", "provider": "claude", "model": keyLike, "children": []]],
        "rateLimits": ["claude": ["weeklyAccountFingerprint": "account-example"]]
    ]
    let source = try! JSONSerialization.data(withJSONObject: input)
    let key = Data(repeating: 7, count: 32)
    let dto = try! DashboardStateDTO(legacyExport: source, correlatorKey: key)
    precondition(dto.machineName == "Robin’s office Mac" && dto.sessions[0].model == "claude-opus-4-5")
    precondition(dto.sessions[0].backendProvider == "deepseek-chat" && dto.sessions[0].route == "ChatGPT Codex (subscription)")
    precondition(dto.sessions[0].displayName == "S01")
    precondition(dto.sessions[1].model?.hasPrefix("private-model-") == true)
    precondition(dto.sessions[2].model?.hasPrefix("private-model-") == true)
    precondition(dto.sessions[1].route?.hasPrefix("private-route-") == true)
    let fingerprint = dto.rateLimits["claude"]?.weeklyAccountCorrelator
    precondition(fingerprint?.count == 32 && fingerprint != "account-example")
    precondition(DashboardAccountCorrelator.correlate("account-example", key: key) == fingerprint)
    precondition(DashboardAccountCorrelator.correlate("different-account", key: key) != fingerprint)
    precondition(DashboardAccountCorrelator.correlate("account-example", key: Data(repeating: 8, count: 32)) != fingerprint)
    let encoded = String(decoding: try! JSONEncoder().encode(dto), as: UTF8.self)
    precondition(!encoded.contains(path) && !encoded.contains(keyLike) && !encoded.contains("account-example"))
    let privateMachine = try! DashboardStateDTO(legacyExport: try! JSONSerialization.data(withJSONObject: input.merging(["machineName": path]) { _, new in new }))
    precondition(privateMachine.machineName.hasPrefix("private-machine-"))

    let report: [String: Any] = ["schemaVersion": 1, "periods": [["sections": [
        ["dimension": "model", "dimensionLabel": "Model", "rows": [
            ["key": "glm-4.6", "label": "glm-4.6"], ["key": path, "label": path],
            ["key": keyLike, "label": keyLike]]],
        ["dimension": "provider", "rows": [["key": "deepseek-chat", "label": "deepseek-chat"]]],
        ["dimension": "billing_class", "rows": [["label": "subscription-included"]]],
        ["dimension": "harness", "rows": [["label": "hermes"]]],
        ["dimension": "profile", "rows": [["label": "s01"], ["label": path]]],
        ["dimension": "machine", "rows": [["label": "Studio-Mac"]]]
    ]]]]
    let reduced = DashboardReportDTO.project(try! JSONSerialization.data(withJSONObject: report), kind: .usage)!
    let text = String(decoding: reduced, as: UTF8.self)
    for safe in ["glm-4.6", "deepseek-chat", "subscription-included", "hermes", "s01", "Studio-Mac"] {
        precondition(text.contains(safe), "report label lost: \(safe)")
    }
    precondition(text.contains("private-model-") && text.contains("private-profile-"))
    precondition(!text.contains(path) && !text.contains(keyLike))

    // Forward real report fields, including safe fields unknown to this build.
    let canaries = ["/Users/x/private", "~/.hermes/private", "sk-" + "canary-secret",
                    "ghp_" + "canary-secret", "Bearer " + "canary-secret",
                    "01234567-89ab-cdef-0123-456789abcdef", String(repeating: "a", count: 40),
                    String(repeating: "p", count: 5 * 1024)]
    for value in canaries {
        precondition(!DashboardSafeLabel.allows(value), "private label accepted")
        precondition(ReadOnlyPseudonym.safeModelLabel(value).hasPrefix("private-model-"))
    }
    let history: [String: Any] = [
        "schemaVersion": 1, "generator": "visualizer.usage-history", "accountingZone": "America/New_York",
        "firstDay": "2026-09-22", "metrics": ["tokens", "input", "cacheRead"],
        "days": [["day": "2026-09-22", "total": [12, 3, 7], "billing": [[0, 12, 3, 7]], "tool": [[0, 12, 3, 7]]]],
        "dimensions": ["billing": ["series": [["key": "subscription-included", "label": "Subscription included"]]],
                       "tool": ["series": [["key": "hermes", "label": "Hermes"]]]],
        "machines": ["machine-example": ["days": [["total": [12, 3, 7]]]]],
        "sourceVersions": ["hermesScanner": "visualizer-hermes/3"],
        "coverage": ["state": "partial", "completenessLabel": "Some sources are lower bounds", "reasons": ["calls_not_recorded_by_every_source"]],
        "futureSafeMetric": 42, "canaries": canaries,
        "prompt": "short private prompt", "apiKey": "short credential", "cwd": "private cwd", "sessionID": "short-session",
        "/Users/x/dynamic-key": "safe label", String(repeating: "b", count: 40): "safe label"
    ]
    let clean = DashboardReportDTO.project(try! JSONSerialization.data(withJSONObject: history), kind: .history)!
    let projected = try! JSONSerialization.jsonObject(with: clean) as! [String: Any]
    for key in ["accountingZone", "firstDay", "metrics", "days", "dimensions", "machines", "sourceVersions", "coverage", "futureSafeMetric"] {
        precondition(NSDictionary(dictionary: ["v": projected[key]!]).isEqual(to: ["v": history[key]!]), "report field changed: \(key)")
    }
    let cleanText = String(decoding: clean, as: UTF8.self)
    for value in canaries + ["short private prompt", "short credential", "private cwd", "short-session", "/Users/x/dynamic-key", String(repeating: "b", count: 40)] {
        precondition(!cleanText.contains(value), "report leaked private canary")
    }
    var tooMany = history
    tooMany["days"] = Array(repeating: 0, count: 1_101)
    precondition(DashboardReportDTO.project(try! JSONSerialization.data(withJSONObject: tooMany), kind: .history) == nil)
    var nested: Any = "safe"
    for _ in 0..<34 { nested = [nested] }
    tooMany = history; tooMany["deep"] = nested
    precondition(DashboardReportDTO.project(try! JSONSerialization.data(withJSONObject: tooMany), kind: .history) == nil)

    // A peer uses the identical projection and preserves safe additional telemetry.
    let publicState: [String: Any] = ["schemaVersion": 1, "machineName": "Robin’s office Mac", "capacity": ["provider": "kimi"],
        "generatedAt": ISO8601DateFormatter().string(from: Date()),
        "sessions": [["id": "raw-session", "provider": "hermes", "displayName": "S01", "healthColor": "green",
                      "reasoningEffort": "high", "activeTools": ["Read", "Shell"], "routing": ["servedRoute": "ChatGPT Codex (subscription)"],
                      "apiCallCount": 18, "futureSafeMetric": 42, "prompt": "short private prompt", "children": []]]]
    let peerRaw = try! JSONSerialization.data(withJSONObject: publicState)
    let response = DashboardLocalHTTP.respond(to: Data("GET /api/dashboard-state HTTP/1.1\r\nHost: localhost:8077".utf8), peerIsLoopback: true,
        page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { peerRaw }, peerSnapshot: { (true, "live", peerRaw) })
    precondition(response.status == 200)
    let body = try! JSONSerialization.jsonObject(with: response.body) as! [String: Any]
    let machines = body["machines"] as! [[String: Any]]
    // #138: this Mac keeps its own name; the peer (a Mac, no name given here)
    // shows the neutral label, never the name it reports.
    precondition(machines.count == 2 && machines[0]["name"] as? String == "Robin’s office Mac"
        && machines[1]["name"] as? String == "Other machine")
    for machine in machines {
        let state = machine["state"] as! [String: Any]
        let session = (state["sessions"] as! [[String: Any]])[0]
        precondition(session["displayName"] as? String == "S01" && session["healthColor"] as? String == "green")
        precondition(session["apiCallCount"] as? Int == 18 && session["futureSafeMetric"] as? Int == 42)
        precondition(session["prompt"] == nil && state["capacity"] != nil)
    }

    // Persistence is tested in an owned temporary directory, never the real state directory.
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let scratch = root.appendingPathComponent(".bounded-dashboard-account-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: scratch) }
    let first = try! DashboardAccountCorrelator.installationKey(in: scratch)
    let again = try! DashboardAccountCorrelator.installationKey(in: scratch)
    precondition(first == again && first.count == 32)
    precondition(DashboardAccountCorrelator.correlate("account-example", key: first)
                 == DashboardAccountCorrelator.correlate("account-example", key: again))
}

func testDashboardDTORejectsMalformedAndNormalizesUnknownStrings() {
    for input in [Data("[]".utf8), Data("{\"sessions\":\"bad\"}".utf8)] {
        precondition((try? DashboardStateDTO(legacyExport: input)) == nil)
    }
    let raw = Data(#"{"sessions":[{"provider":"/Users/private","status":"sk-secret","operationalState":"transcript secret","goalActive":true,"tokens":{"total":-3},"children":[]}]}"#.utf8)
    let dto = try! DashboardStateDTO(legacyExport: raw)
    precondition(dto.sessions[0].provider == "unknown")
    precondition(dto.sessions[0].status == "unknown")
    precondition(dto.sessions[0].operationalState == "unknown")
    precondition(dto.sessions[0].tokens.total == nil)
    let text = String(decoding: try! JSONEncoder().encode(dto), as: UTF8.self)
    precondition(!text.contains("/Users/") && !text.contains("sk-secret") && !text.contains("transcript secret"))
}

/// A SYNTHETIC usage history with the producer's real shape: `days` rows carrying
/// a metric vector per active dimension series, plus per-machine days, weeks and
/// hours. No real names, keys or figures — only the shape and roughly the
/// owner's density (~250 values a day, mostly small numbers and zeros).
func syntheticFullSizeUsageHistory(days dayCount: Int, machines machineCount: Int = 2,
                                   magnitude: Int = 1_000) -> [String: Any] {
    let metrics = (0..<21).map { "metric\($0)" }
    let widths = [("billing", 4), ("machine", machineCount), ("model", 22), ("provider", 8), ("tool", 4)]
    func vector(_ seed: Int) -> [Int] {
        (0..<metrics.count).map { ($0 + seed) % 3 == 0 ? 0 : (seed &* 7_919 &+ $0 &* 104_729) % magnitude }
    }
    func breakdown(_ seed: Int) -> [String: Any] {
        var row: [String: Any] = ["total": vector(seed)]
        for (offset, (dimension, width)) in widths.enumerated() {
            let active = min(width, 1 + (seed + offset) % 3)
            row[dimension] = (0..<active).map { slot in [(seed + slot) % width] + vector(seed &+ slot) }
        }
        return row
    }
    let calendar = Calendar(identifier: .gregorian)
    let utc = TimeZone(identifier: "UTC")!
    let start = DateComponents(calendar: calendar, timeZone: utc, year: 2025, month: 1, day: 1).date!
    let formatter = DateFormatter()
    formatter.calendar = calendar; formatter.timeZone = utc; formatter.dateFormat = "yyyy-MM-dd"
    let dayKeys = (0..<dayCount).map { formatter.string(from: calendar.date(byAdding: .day, value: $0, to: start)!) }
    let days: [[String: Any]] = dayKeys.enumerated().map { index, key in breakdown(index).merging(["day": key]) { $1 } }
    let hours: [[String: Any]] = (0..<18).map { hour in breakdown(hour).merging(["hour": "\(dayKeys.last!)T\(hour)"]) { $1 } }
    var dimensions: [String: Any] = [:]
    for (dimension, width) in widths {
        dimensions[dimension] = ["label": dimension.capitalized, "series": (0..<width).map {
            ["key": "\(dimension)-series-\($0)", "label": "Series \($0)", "slot": $0]
        }]
    }
    var machines: [String: Any] = [:]
    for machine in 0..<machineCount {
        machines["machine-synthetic\(machine)"] = [
            "days": days.enumerated().filter { $0.offset % machineCount == machine }.map(\.element),
            "weeks": stride(from: 0, to: dayCount, by: 7).map { index -> [String: Any] in
                breakdown(index).merging(["week": "W\(index / 7 + 1)", "start": dayKeys[index],
                                          "approximate": false, "weekOnly": false]) { $1 }
            },
            "hours": machine == 0 ? hours : []
        ]
    }
    return [
        "schemaVersion": 1, "generator": "visualizer.usage-history", "accountingZone": "America/New_York",
        "generatedAt": "2026-10-04T00:00:00Z", "firstDay": dayKeys.first!, "lastDay": dayKeys.last!,
        "metrics": metrics, "days": days, "dimensions": dimensions, "machines": machines,
        "bounds": ["bytesMaximum": 4 * 1024 * 1024, "daysMaximum": 1_100, "modelSeriesFolded": false, "seriesMaximum": 7],
        "coverage": ["state": "partial", "reasons": ["calls_not_recorded_by_every_source"]],
        "hours": ["days": [dayKeys.last!], "entries": hours, "recordedSince": "\(dayKeys.last!)T00",
                  "tools": [["key": "tool-series-0", "label": "Series 0"]]]
    ]
}

/// The history route served 503 once the owner's history passed 65,536 JSON
/// values (168 days ≈ 104,000 values in ≈ 423 KB). The value budget now follows
/// each report's own byte cap, so a document the byte cap admits is projected
/// WHOLE — every day, every value — and is never truncated to fit.
func testDashboardReportsProjectFullSizeHistoryWithinTheByteCap() {
    func valueCount(_ value: Any) -> Int {
        if let rows = value as? [Any] { return 1 + rows.reduce(0) { $0 + valueCount($1) } }
        if let object = value as? [String: Any] { return 1 + object.values.reduce(0) { $0 + valueCount($1) } }
        return 1
    }
    for dayCount in [200, 1_100] {
        let history = syntheticFullSizeUsageHistory(days: dayCount)
        let raw = try! JSONSerialization.data(withJSONObject: history, options: [.sortedKeys])
        precondition(raw.count <= 4 * 1024 * 1024, "synthetic history must fit the 4 MiB history cap")
        precondition(valueCount(history) > 65_536, "synthetic history must exceed the old fixed value budget")
        guard let projected = DashboardReportDTO.project(raw, kind: .history) else {
            preconditionFailure("a \(dayCount)-day history within the byte cap must not answer 503")
        }
        let document = try! JSONSerialization.jsonObject(with: projected) as! [String: Any]
        precondition(valueCount(document) == valueCount(history), "history values were dropped, not projected")
        precondition(NSDictionary(dictionary: ["v": document["days"]!]).isEqual(to: ["v": history["days"]!]),
                     "every day row must survive the projection unchanged")
        precondition(NSDictionary(dictionary: ["v": document["machines"]!]).isEqual(to: ["v": history["machines"]!]))

        // The same rule over the live route: 200 with the whole document.
        let response = DashboardLocalHTTP.respond(
            to: Data("GET /api/usage-history HTTP/1.1\r\nHost: localhost:8077".utf8), peerIsLoopback: true,
            page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil }, historySnapshot: { .data(raw) })
        precondition(response.status == 200 && response.body == projected)
    }

    // The usage summary follows its own 2 MiB cap the same way.
    let rows: [[String: Any]] = (0..<4_000).map { ["key": "row-\($0)", "label": "Row \($0)",
                                                   "totals": ["totalTokens": $0, "inputTokens": $0, "outputTokens": $0,
                                                              "cacheReadTokens": $0, "cacheWriteTokens": $0, "factCount": 1,
                                                              "apiCalls": $0, "toolCalls": $0, "activeMilliseconds": $0,
                                                              "reasoningTokens": $0, "counterCoverage": ["total_tokens": 1]]] }
    let usage: [String: Any] = ["schemaVersion": 1, "periods": (0..<6).map { index in
        ["period": ["grain": "day", "key": "2026-10-0\(index + 1)"],
         "sections": (0..<2).map { ["dimension": "profile", "rows": Array(rows[($0 * 600)..<($0 * 600 + 600)])] }]
    }]
    let usageRaw = try! JSONSerialization.data(withJSONObject: usage)
    precondition(usageRaw.count <= 2 * 1024 * 1024 && valueCount(usage) > 65_536)
    precondition(DashboardReportDTO.project(usageRaw, kind: .usage) != nil, "a usage summary within its byte cap must be served")

    // Bounds still hold: an over-cap document is refused, never cut down.
    let tooLarge = try! JSONSerialization.data(withJSONObject: syntheticFullSizeUsageHistory(days: 1_100, machines: 6, magnitude: 1_000_000_000))
    precondition(tooLarge.count > 4 * 1024 * 1024 && DashboardReportDTO.project(tooLarge, kind: .history) == nil)
}
