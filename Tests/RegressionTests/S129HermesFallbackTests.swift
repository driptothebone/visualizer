import ClaudeVisualizerCore
import Foundation

// s129 — Hermes fallbacks (owner: "if Visualizer doesn't detect this, it's
// failing its job"). Fixture shapes copy the owner's real config.yaml blocks and
// state.db rows (ids and values made up where they would identify anything):
// - j001: gpt-5.6-sol on openai-codex, fallback deepseek/deepseek-flash, children
//   pinned to deepseek. On 2026-09-24 its cron runs went straight to DeepSeek
//   ("gpt-5.6-sol via openai-codex unavailable (rate limit)") — the session row
//   then carries the fallback route from its FIRST accounted call.
// - p01: the gateway recorded `gateway_runtime.fallback_active: true` with
//   provider kimi-coding while the row's COALESCE'd billing column still named
//   the primary it started on.

private func s129Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private let s129JeffConfig = """
model:
  default: gpt-5.6-sol
  provider: openai-codex
agent:
  reasoning_effort: high
delegation:
  model: deepseek-flash
  provider: deepseek
fallback_providers:
  - provider: deepseek
    model: deepseek-flash
compression:
  threshold: 0.75
"""

private let s129PamConfig = """
model:
  default: claude-opus-5-5[1m]
  provider: claude-subscription-directsdk-experimental
fallback_providers:
  - provider: kimi-coding
    model: k3
  - provider: zai
    model: glm-5.3
    request_overrides:
      provider: nested-not-a-route
  - provider: deepseek
    model: deepseek-v4-pro
delegation:
  model: deepseek/deepseek-v4.1-flash
  provider: custom
  base_url: https://inference-api.nousresearch.com/v1
personas:
  pirate: 'Ye be talkin'' to Hermes
    and this line never ends
"""

func runS129HermesFallbackTests() {
    // MARK: config — the chain is read, and nothing in it can fail a generation

    let j001 = HermesFallbackRules.routingConfig(s129JeffConfig)
    s129Expect(j001.fallbackChain == [.init(provider: "deepseek", model: "deepseek-flash")],
               "j001's fallback chain is read (\(j001.fallbackChain))")
    s129Expect(j001.delegation == .init(provider: "deepseek", model: "deepseek-flash"),
               "j001's pinned delegation route is read")

    let p01 = HermesFallbackRules.routingConfig(s129PamConfig)
    s129Expect(p01.fallbackChain.map(\.provider) == ["kimi-coding", "zai", "deepseek"]
               && p01.fallbackChain.map(\.model) == ["k3", "glm-5.3", "deepseek-v4-pro"],
               "p01's three-step chain keeps its order and ignores nested maps (\(p01.fallbackChain))")
    s129Expect(p01.delegation?.baseURL == "https://inference-api.nousresearch.com/v1",
               "a custom delegation keeps its endpoint")

    let root = HermesFallbackRules.routingConfig("""
    model:
      base_url: https://chatgpt.com/backend-api/codex
      default: gpt-5.6-sol
      provider: openai-codex
    fallback_providers: []
    """)
    s129Expect(root.fallbackChain.isEmpty && root.primaryBaseURL == "https://chatgpt.com/backend-api/codex",
               "`fallback_providers: []` is an empty chain and model.base_url is kept")
    s129Expect(HermesFallbackRules.routingConfig("model:\n  default: x\n  provider: y\n") == .init(),
               "a config without fallback_providers parses to an empty routing block")

    let malformed = HermesFallbackRules.routingConfig("""
    fallback_providers:
      - provider: 'deepseek
        model: deepseek-flash
      - {provider: kimi-coding, model: k3}
      - provider: zai
      - model: orphan-model
      - provider: openrouter
        model: z-ai/glm-5.3
    fallback_model:
      provider: nous
      model: legacy-model
    """)
    s129Expect(malformed.fallbackChain == [
        .init(provider: "openrouter", model: "z-ai/glm-5.3"),
        .init(provider: "nous", model: "legacy-model"),
    ], "unreadable, flow-style and incomplete entries are skipped; legacy fallback_model follows the list (\(malformed.fallbackChain))")

    // The generation gate: only consumed keys fail a settings generation, and
    // no key of these blocks is consumed — a broken chain costs the chain only.
    for (section, key) in [("fallback_providers", "- provider"), ("fallback_providers", "provider"),
                           ("fallback_providers", "model"), ("fallback_providers", "base_url"),
                           ("fallback_model", "provider"), ("delegation", "provider"),
                           ("delegation", "model"), ("delegation", "base_url"), ("model", "base_url")] {
        s129Expect(!HermesConfigPublicationRules.consumesKey(section: section, key: key),
                   "\(section).\(key) must never invalidate the settings generation")
    }
    // #143: the parse is Core's `HermesProfileConfig`, which the Mac maps.
    let scan = s129Source("visualizer/visualizer/ClaudeVisualizer/Services/HermesProviderScanService.swift")
    s129Expect(s129Source("Sources/ClaudeVisualizerCore/HermesProfileConfig.swift")
                .contains("routing: HermesFallbackRules.routingConfig(contents)")
                && scan.contains("routing: config.routing"),
               "the settings generation carries the routing enrichment")

    // MARK: verdicts

    let jeffPrimary = HermesFallbackRules.ConfiguredRoute(provider: "openai-codex", model: "gpt-5.6-sol")
    let deepseekFlash = HermesFallbackRules.ServedRoute(
        provider: "deepseek", model: "deepseek-flash", baseURL: "https://api.deepseek.com/v1", billingMode: nil
    )
    let codexSol = HermesFallbackRules.ServedRoute(
        provider: "openai-codex", model: "gpt-5.6-sol",
        baseURL: "https://chatgpt.com/backend-api/codex", billingMode: "subscription_included"
    )

    let onPrimary = HermesFallbackRules.verdict(served: codexSol, gatewayRuntime: nil,
                                                primary: jeffPrimary, chain: j001.fallbackChain)
    s129Expect(onPrimary?.onFallback == false && onPrimary?.summary == nil && onPrimary?.servingText == "Primary",
               "the primary route is not a fallback")

    let onFallback = HermesFallbackRules.verdict(served: deepseekFlash, gatewayRuntime: nil,
                                                 primary: jeffPrimary, chain: j001.fallbackChain)
    s129Expect(onFallback?.onFallback == true && onFallback?.position == 1 && onFallback?.chainLength == 1,
               "the served fallback provider is detected from the configured chain")
    s129Expect(onFallback?.summary == "Fallback · DeepSeek API · deepseek-flash",
               "the fallback names its route and model (\(onFallback?.summary ?? "nil"))")
    s129Expect(onFallback?.primaryText == "gpt-5.6-sol · ChatGPT Codex" && onFallback?.primaryProvider == "openai-codex",
               "the fallback still names the primary it replaced (\(onFallback?.primaryText ?? "nil"))")

    s129Expect(HermesFallbackRules.verdict(
        served: .init(provider: "openai-codex", model: "gpt-6-sol", baseURL: nil, billingMode: nil),
        gatewayRuntime: nil, primary: jeffPrimary, chain: j001.fallbackChain) == nil,
               "a route matching neither the primary nor the chain makes no claim")

    // Hermes' own flag wins while it describes the served provider...
    let pamPrimary = HermesFallbackRules.ConfiguredRoute(provider: "claude-subscription-directsdk-experimental",
                                                         model: "claude-opus-5-5[1m]")
    let kimi = HermesFallbackRules.ServedRoute(provider: "kimi-coding", model: "k3",
                                               baseURL: "https://api.kimi.com/coding", billingMode: nil)
    let flagged = HermesFallbackRules.verdict(
        served: kimi, gatewayRuntime: .init(provider: "kimi-coding", fallbackActive: true),
        primary: pamPrimary, chain: p01.fallbackChain)
    s129Expect(flagged?.onFallback == true && flagged?.basis == .hermesFlag && flagged?.position == 1,
               "gateway_runtime.fallback_active is Hermes' own verdict")
    // ...a /model choice (no flag) is not a fallback even onto a chain entry...
    let chosen = HermesFallbackRules.verdict(
        served: deepseekFlash, gatewayRuntime: .init(provider: "deepseek", fallbackActive: nil),
        primary: jeffPrimary, chain: j001.fallbackChain)
    s129Expect(chosen?.onFallback == false && chosen?.basis == .modelSwitch && chosen?.servingText == "Chosen with /model",
               "a /model switch is a choice, not a fallback")
    // ...and a stale flag for another provider yields to the served route.
    let restored = HermesFallbackRules.verdict(
        served: codexSol, gatewayRuntime: .init(provider: "deepseek", fallbackActive: true),
        primary: jeffPrimary, chain: j001.fallbackChain)
    s129Expect(restored?.onFallback == false && restored?.basis == .configuredRoute,
               "a turn back on the primary is not held on the fallback by a stale end-of-turn flag")

    // `custom` routes are told apart by endpoint host.
    let nousChain = [HermesFallbackRules.ConfiguredRoute(
        provider: "custom", model: "deepseek-flash", baseURL: "https://inference-api.nousresearch.com/v1")]
    s129Expect(HermesFallbackRules.verdict(
        served: .init(provider: "custom", model: "deepseek-flash", baseURL: "http://100.64.0.42:8000/v1", billingMode: nil),
        gatewayRuntime: nil, primary: jeffPrimary, chain: nousChain) == nil,
               "a custom route on another host is not the configured custom fallback")

    // A pinned delegation runs children on it with no chain: never a fallback.
    let child = HermesFallbackRules.verdict(served: deepseekFlash, gatewayRuntime: nil,
                                            primary: j001.delegation, chain: [])
    s129Expect(child?.onFallback == false, "a child on its pinned delegation route is on its primary")

    // MARK: what Hermes recorded → the served route

    let rows: [[String: Any]] = [
        // j001's 09-24 cron run: the first accounted call was already DeepSeek.
        ["id": "cron", "source": "cron", "startedAt": 1_790_000_000.0,
         "model": "deepseek-flash", "billingProvider": "deepseek", "billingBaseURL": "https://api.deepseek.com/v1"],
        // p01: stale billing column, gateway runtime on Kimi with the flag.
        ["id": "p01", "source": "telegram", "startedAt": 1_790_000_100.0,
         "model": "k3", "billingProvider": "claude-subscription-directsdk-experimental",
         "billingBaseURL": "claude-subscription-directsdk-experimental",
         "modelConfig": #"{"_reset_from": "x", "gateway_runtime": {"provider": "kimi-coding", "base_url": "https://api.kimi.com/coding", "api_mode": "anthropic_messages", "fallback_active": true}}"#],
        // Drift: a wrong-typed gateway_runtime costs itself, never the row.
        ["id": "drift", "source": "telegram", "startedAt": 1_790_000_200.0,
         "modelConfig": #"{"reasoning_config": {"effort": "high"}, "gateway_runtime": "oops"}"#],
        ["id": "drift2", "source": "telegram", "startedAt": 1_790_000_300.0,
         "modelConfig": #"{"gateway_runtime": {"provider": 7, "fallback_active": "yes"}}"#],
    ]
    let data = try! JSONSerialization.data(withJSONObject: rows)
    guard let records = HermesSessionRules.decodeSQLiteSessionRows(data, fallbackProfileName: "j001") else {
        s129Expect(false, "rows carrying a drifted gateway_runtime still decode")
        return
    }
    let byID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
    s129Expect(byID["drift"]?.effort == "high" && byID["drift"]?.gatewayRuntime == .init(provider: nil, fallbackActive: nil)
               && byID["drift2"]?.gatewayRuntime == .init(provider: nil, fallbackActive: nil),
               "a drifted gateway_runtime reads as empty and the rest of model_config survives")

    let cronVerdict = HermesFallbackRules.verdict(served: byID["cron"]?.servedRoute, gatewayRuntime: nil,
                                                  primary: jeffPrimary, chain: j001.fallbackChain)
    s129Expect(cronVerdict?.onFallback == true && cronVerdict?.servedRoute == "DeepSeek API",
               "a session whose first call went to the fallback is on the fallback")

    s129Expect(byID["p01"]?.servedRoute?.provider == "kimi-coding"
               && byID["p01"]?.servedRoute?.label == "Kimi",
               "the gateway runtime outranks the stale COALESCE'd billing column")
    let pamVerdict = HermesFallbackRules.verdict(served: byID["p01"]?.servedRoute, gatewayRuntime: byID["p01"]?.gatewayRuntime,
                                                 primary: pamPrimary, chain: p01.fallbackChain)
    s129Expect(pamVerdict?.summary == "Fallback · Kimi · k3", "p01 reads as on its first fallback (\(pamVerdict?.summary ?? "nil"))")

    // The newest main-loop usage row is the per-call truth, and outranks both.
    let details: [[String: Any]] = [
        ["id": "p01", "compactionCount": 0, "toolCountsJSON": "{}", "turnCandidatesJSON": "[]",
         "servedRouteJSON": #"{"provider": "deepseek", "baseURL": "https://api.deepseek.com/v1", "model": "deepseek-v4-pro", "billingMode": null}"#],
        ["id": "cron", "compactionCount": 0, "toolCountsJSON": "{}", "turnCandidatesJSON": "[]",
         "servedRouteJSON": "not json"],
        // The retry without the column (an older Hermes schema).
        ["id": "drift", "compactionCount": 0, "toolCountsJSON": "{}", "turnCandidatesJSON": "[]"],
    ]
    guard let decodedDetails = HermesSessionRules.decodeSQLiteSessionDetails(
        try! JSONSerialization.data(withJSONObject: details)) else {
        s129Expect(false, "detail rows decode")
        return
    }
    s129Expect(decodedDetails.count == 3 && decodedDetails["cron"]?.latestUsageRoute == nil
               && decodedDetails["drift"]?.latestUsageRoute == nil,
               "an unreadable or absent served route costs only itself")
    let pamMerged = byID["p01"]!.mergingDetail(decodedDetails["p01"]!)
    s129Expect(pamMerged.servedRoute?.model == "deepseek-v4-pro" && pamMerged.gatewayRuntime == byID["p01"]?.gatewayRuntime,
               "merging detail keeps the gateway runtime and adds the usage route")
    let later = HermesFallbackRules.verdict(served: pamMerged.servedRoute, gatewayRuntime: pamMerged.gatewayRuntime,
                                            primary: pamPrimary, chain: p01.fallbackChain)
    s129Expect(later?.onFallback == true && later?.position == 3 && later?.basis == .configuredRoute,
               "a later call further down the chain is read from the usage row, not the older flag")
    s129Expect(scan.contains("u.task=''") && scan.contains("ORDER BY u.last_seen DESC")
               && scan.contains("details(includeServedRoute: true) ?? details(includeServedRoute: false)"),
               "the detail pass reads the newest main-loop usage row and survives an older schema")

    // MARK: peers decode the block tolerantly

    let peerJSON = #"""
    {"schemaVersion": 1, "sessions": [
      {"id": "hermes-j001", "provider": "hermes", "status": "available", "model": "deepseek-flash",
       "route": "DeepSeek API",
       "routing": {"onFallback": true, "basis": "configuredRoute", "position": 1, "chainLength": 1,
                   "primaryModel": "gpt-5.6-sol", "primaryRoute": "ChatGPT Codex",
                   "servedModel": "deepseek-flash", "servedRoute": "DeepSeek API"}},
      {"id": "hermes-p01", "provider": "hermes", "status": "available", "routing": "garbled"},
      {"id": "hermes-s01", "provider": "hermes", "status": "available", "routing": {"onFallback": "yes", "position": "one"}}
    ]}
    """#
    guard let peer = try? PeerState.decode(Data(peerJSON.utf8)) else {
        s129Expect(false, "a peer snapshot with routing blocks decodes")
        return
    }
    let peerByID = Dictionary(uniqueKeysWithValues: peer.sessions.map { ($0.id, $0) })
    s129Expect(peer.sessions.count == 3, "a drifted routing block never drops its row")
    s129Expect(peerByID["hermes-j001"]?.routing?.summary == "Fallback · DeepSeek API · deepseek-flash"
               && peerByID["hermes-j001"]?.route == "DeepSeek API",
               "the peer row carries the fallback")
    s129Expect(peerByID["hermes-p01"]?.routing?.onFallback == nil && peerByID["hermes-s01"]?.routing?.summary == nil,
               "a malformed block claims nothing")

    // MARK: surfaces

    let exporter = s129Source("visualizer/visualizer/ClaudeVisualizer/Services/ExternalStateExporter.swift")
    s129Expect(exporter.contains("routing: ExportRouting(session.runtimeRouting)")
               && exporter.contains("routing: ExportRouting(child.routing)"),
               "state.json exports routing for roots and children")
    let scanner = s129Source("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
    s129Expect(scanner.contains("session.runtimeRouting?.primaryProvider"),
               "a Codex-primary profile on its fallback still counts as using Codex (its limit is why)")
    let detail = s129Source("visualizer/visualizer/ClaudeVisualizer/Views/DetailSessionRowView.swift")
    s129Expect(detail.contains("runtimeRow(\"Serving\", routing.servingText)")
               && detail.contains("agent.routing?.onFallback == true ? \"Fallback\" : nil"),
               "the Hermes runtime rows and the agents table name the fallback")
}

private func s129Source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let text = try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8) else {
        fputs("FAIL: could not read source \(relative)\n", stderr)
        exit(1)
    }
    return text
}
