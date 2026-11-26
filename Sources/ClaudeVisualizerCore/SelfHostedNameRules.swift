import Foundation

/// Local display-only names for self-hosted route endpoints. Never store a URL's
/// path, query, credentials, or scheme; a host and base URL identify one host.
public enum SelfHostedNameRules {
    public static let defaultsKey = "selfHostedEndpointNames"

    public static func host(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 512 else { return nil }
        let url = trimmed.contains("://") ? trimmed : "http://" + trimmed
        guard let parts = URLComponents(string: url),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let rawHost = parts.host?.lowercased(), !rawHost.isEmpty,
              UsageBillingRouteRules.isPrivateHost(rawHost) else { return nil }
        return rawHost
    }

    public static func name(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return trimmed
    }

    /// A real machine's reported name always wins; mapping applies only to an
    /// endpoint without that name. Keep the neutral fallback for unknown hosts.
    public static func resolve(autoDetected: String?, endpoint: String?, mappings: [String: String]) -> String {
        if let autoDetected = autoDetected.flatMap(name) { return autoDetected }
        if let endpoint, let key = host(endpoint), let mapped = mappings[key].flatMap(name) { return mapped }
        return "Self-hosted"
    }
}
