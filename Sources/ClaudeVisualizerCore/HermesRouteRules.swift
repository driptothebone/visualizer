import Foundation

/// A readable name for the ROUTE a Hermes session actually took (s125, owner
/// ask): "is this gpt-6-sol call going through my ChatGPT subscription, the
/// OpenAI API, or OpenRouter?". Hermes records it per session as
/// `billing_provider` + `billing_base_url` + `billing_mode`, but the provider is
/// often just `custom` (every Nous portal child read "custom"), so the endpoint
/// HOST decides the name and the provider id is the fallback. Only the host is
/// ever used — never a path, query or credential from the URL.
public enum HermesRouteRules {
    private static let knownHosts: [(suffix: String, name: String)] = [
        ("chatgpt.com", "ChatGPT Codex"),
        ("api.openai.com", "OpenAI API"),
        ("openrouter.ai", "OpenRouter"),
        ("nousresearch.com", "Nous Portal"),
        ("api.deepseek.com", "DeepSeek API"),
        ("api.z.ai", "Z.ai"),
        ("bigmodel.cn", "Z.ai"),
        ("api.kimi.com", "Kimi"),
        ("moonshot.ai", "Kimi"),
        ("moonshot.cn", "Kimi"),
        ("api.anthropic.com", "Anthropic API"),
        ("generativelanguage.googleapis.com", "Google AI"),
    ]

    private static let knownProviders: [String: String] = [
        "openai-codex": "ChatGPT Codex",
        "openai": "OpenAI API",
        "openrouter": "OpenRouter",
        "nous": "Nous Portal",
        "deepseek": "DeepSeek API",
        "zai": "Z.ai",
        "zai-coding-plan": "Z.ai coding plan",
        "kimi-coding": "Kimi",
        "kimi-code-plan-global": "Kimi code plan",
        "anthropic": "Anthropic API",
    ]

    public static func label(provider: String?, baseURL: String?, billingMode: String?, selfHostedNames: [String: String] = [:]) -> String? {
        let providerID = provider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let host = baseURL
            .flatMap { URLComponents(string: $0.trimmingCharacters(in: .whitespacesAndNewlines))?.host }?
            .lowercased()
        var name: String?
        if let host, !host.isEmpty {
            if let known = knownHosts.first(where: { host == $0.suffix || host.hasSuffix("." + $0.suffix) }) {
                name = known.name
            } else if UsageBillingRouteRules.isPrivateHost(host) {
                name = OwnerHistoryMapping.current.routeID(for: providerID).flatMap { OwnerHistoryMapping.current.routes[$0]?.sessionLabel }
                    ?? SelfHostedNameRules.resolve(autoDetected: nil, endpoint: baseURL, mappings: selfHostedNames)
            }
        }
        if name == nil, !providerID.isEmpty {
            name = knownProviders[providerID] ?? (providerID == "custom" ? host : providerID)
        }
        guard var route = name, !route.isEmpty else { return nil }
        if billingMode?.lowercased().contains("subscription") == true {
            route += " (subscription)"
        }
        return route
    }
}
