import Foundation

/// Whether a Hermes session is running on its PRIMARY route or on one of its
/// configured `fallback_providers` (s129, owner: fallbacks are the whole point
/// of the Hermes setup — "if Visualizer doesn't detect this, it's failing its
/// job").
///
/// What Hermes records (v0.21.5, read-only source):
/// - `session_model_usage` gets one row per (model, billing_provider,
///   billing_base_url, billing_mode, task), accumulated from EVERY API call with
///   the route active at that call (`hermes_state.update_token_counts`); the
///   main loop is `task = ''`. Its newest `last_seen` row is the route that
///   served the latest call — the only per-call truth.
/// - `sessions.billing_provider/base_url/mode` are COALESCE'd: they keep the
///   FIRST accounted route and go stale after a mid-session fallback (a P01 row
///   read `claude-subscription-…` while Kimi was answering).
/// - The gateway writes `model_config.gateway_runtime = {provider, base_url,
///   api_mode, fallback_active}` after every turn (`_sync_session_model_from_agent`).
///   `fallback_active` is Hermes' own verdict. The CLI's `/model` writes the same
///   dict WITHOUT `fallback_active` — a deliberate model choice, not a fallback.
///
/// The verdict never guesses: with no Hermes flag for the served provider, a
/// session is on a fallback only when its served route differs from the
/// configured primary AND matches an entry of the configured chain. A route
/// that matches neither (an edited config, a `/model` switch) gets no verdict.
public enum HermesFallbackRules {
    /// One route named in `config.yaml` (`model:`, a `fallback_providers` item,
    /// or `delegation:`).
    public struct ConfiguredRoute: Equatable, Sendable {
        public let provider: String
        public let model: String?
        public let baseURL: String?

        public init(provider: String, model: String?, baseURL: String? = nil) {
            self.provider = provider
            self.model = model
            self.baseURL = baseURL
        }
    }

    /// The routing half of a profile config. Read by `routingConfig(_:)` as an
    /// ENRICHMENT: nothing here can invalidate the settings generation.
    public struct RoutingConfig: Equatable, Sendable {
        public var primaryBaseURL: String?
        /// `fallback_providers` in order, then any legacy `fallback_model`
        /// entries (Hermes merges them the same way: the list stays first).
        public var fallbackChain: [ConfiguredRoute]
        public var delegation: ConfiguredRoute?

        public init(primaryBaseURL: String? = nil, fallbackChain: [ConfiguredRoute] = [], delegation: ConfiguredRoute? = nil) {
            self.primaryBaseURL = primaryBaseURL
            self.fallbackChain = fallbackChain
            self.delegation = delegation
        }
    }

    /// The route that served a session's latest call.
    public struct ServedRoute: Equatable, Sendable, Decodable {
        public let provider: String?
        public let model: String?
        public let baseURL: String?
        public let billingMode: String?

        public init(provider: String?, model: String?, baseURL: String?, billingMode: String?) {
            self.provider = provider
            self.model = model
            self.baseURL = baseURL
            self.billingMode = billingMode
        }

        /// The readable route name (`HermesRouteRules`).
        public var label: String? { label(selfHostedNames: [:]) }

        public func label(selfHostedNames: [String: String]) -> String? {
            HermesRouteRules.label(provider: provider, baseURL: baseURL, billingMode: billingMode,
                                   selfHostedNames: selfHostedNames)
        }
    }

    /// `model_config.gateway_runtime`, decoded so it can never fail the row.
    public struct GatewayRuntime: Equatable, Sendable, Decodable {
        public let provider: String?
        public let baseURL: String?
        /// Present only when the GATEWAY wrote the dict; the CLI's `/model`
        /// persist leaves it out.
        public let fallbackActive: Bool?

        public init(provider: String?, baseURL: String? = nil, fallbackActive: Bool?) {
            self.provider = provider
            self.baseURL = baseURL
            self.fallbackActive = fallbackActive
        }

        private enum CodingKeys: String, CodingKey {
            case provider, baseURL = "base_url", fallbackActive = "fallback_active"
        }

        /// Never throws: the metadata pass decodes `model_config` atomically,
        /// so a surprising shape here must cost this enrichment, not the scan.
        public init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            provider = (try? container?.decodeIfPresent(String.self, forKey: .provider)) ?? nil
            baseURL = (try? container?.decodeIfPresent(String.self, forKey: .baseURL)) ?? nil
            fallbackActive = (try? container?.decodeIfPresent(Bool.self, forKey: .fallbackActive)) ?? nil
        }
    }

    public enum Basis: String, Equatable, Sendable {
        /// Hermes' own `gateway_runtime.fallback_active` for the served provider.
        case hermesFlag
        /// `gateway_runtime` written by `/model`: the route was chosen.
        case modelSwitch
        /// Served route compared with the profile's configured routes.
        case configuredRoute
    }

    public struct Verdict: Equatable, Sendable {
        public let onFallback: Bool
        public let basis: Basis
        /// 1-based position in the configured chain, when the served route
        /// matches an entry.
        public let position: Int?
        public let chainLength: Int
        /// The configured primary's raw provider id (`openai-codex`).
        public let primaryProvider: String?
        public let primaryModel: String?
        public let primaryRoute: String?
        public let servedModel: String?
        public let servedRoute: String?

        public init(
            onFallback: Bool,
            basis: Basis,
            position: Int?,
            chainLength: Int,
            primaryProvider: String? = nil,
            primaryModel: String?,
            primaryRoute: String?,
            servedModel: String?,
            servedRoute: String?
        ) {
            self.onFallback = onFallback
            self.basis = basis
            self.position = position
            self.chainLength = chainLength
            self.primaryProvider = primaryProvider
            self.primaryModel = primaryModel
            self.primaryRoute = primaryRoute
            self.servedModel = servedModel
            self.servedRoute = servedRoute
        }

        /// "Fallback · DeepSeek API · deepseek-flash", or nil on the primary.
        public var summary: String? {
            guard onFallback else { return nil }
            return (["Fallback", servedRoute, servedModel] as [String?])
                .compactMap { $0?.nilIfBlank }
                .joined(separator: " · ")
        }

        /// "Fallback 1 of 2", "Fallback", "Primary", "Chosen with /model".
        public var servingText: String {
            if onFallback {
                if let position, chainLength > 0 { return "Fallback \(position) of \(chainLength)" }
                return "Fallback"
            }
            return basis == .modelSwitch ? "Chosen with /model" : "Primary"
        }

        /// "gpt-5.6-sol · ChatGPT Codex" — what the profile would be using.
        public var primaryText: String? {
            let parts = [primaryModel, primaryRoute].compactMap { $0?.nilIfBlank }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }

    /// The route that served the latest call: the newest main-loop usage row,
    /// else the gateway's runtime record (with the gateway-synced
    /// `sessions.model`), else the session row's own route columns.
    public static func servedRoute(
        latestUsage: ServedRoute?,
        gatewayRuntime: GatewayRuntime?,
        rowModel: String?,
        rowProvider: String?,
        rowBaseURL: String?,
        rowBillingMode: String?
    ) -> ServedRoute? {
        if let latestUsage, latestUsage.provider?.nilIfBlank != nil { return latestUsage }
        if let provider = gatewayRuntime?.provider?.nilIfBlank {
            return ServedRoute(provider: provider, model: rowModel, baseURL: gatewayRuntime?.baseURL, billingMode: nil)
        }
        guard let provider = rowProvider?.nilIfBlank else { return nil }
        return ServedRoute(provider: provider, model: rowModel, baseURL: rowBaseURL, billingMode: rowBillingMode)
    }

    /// Primary vs fallback for one session. `primary` is the route the session
    /// is configured to use and `chain` the fallbacks Hermes would walk.
    public static func verdict(
        served: ServedRoute?,
        gatewayRuntime: GatewayRuntime?,
        primary: ConfiguredRoute?,
        chain: [ConfiguredRoute],
        selfHostedNames: [String: String] = [:]
    ) -> Verdict? {
        guard let served, let servedProvider = normalized(served.provider) else { return nil }
        let position = chain.firstIndex { matches($0, served) }.map { $0 + 1 }
        func make(_ onFallback: Bool, _ basis: Basis) -> Verdict {
            Verdict(
                onFallback: onFallback,
                basis: basis,
                position: onFallback ? position : nil,
                chainLength: chain.count,
                primaryProvider: primary?.provider.nilIfBlank,
                primaryModel: primary?.model?.nilIfBlank,
                primaryRoute: primary.flatMap {
                    HermesRouteRules.label(provider: $0.provider, baseURL: $0.baseURL, billingMode: nil,
                                           selfHostedNames: selfHostedNames)
                },
                servedModel: served.model?.nilIfBlank,
                servedRoute: served.label(selfHostedNames: selfHostedNames)
            )
        }

        // Hermes' own record, but only while it describes the provider that
        // served the latest call — it is written at the END of a turn, so the
        // next turn's first calls can be ahead of it.
        if let runtime = gatewayRuntime, normalized(runtime.provider) == servedProvider {
            switch runtime.fallbackActive {
            case .some(true): return make(true, .hermesFlag)
            case .some(false): return make(false, .hermesFlag)
            case .none: return make(false, .modelSwitch)
            }
        }
        if let primary, matches(primary, served) { return make(false, .configuredRoute) }
        if position != nil { return make(true, .configuredRoute) }
        return nil
    }

    /// Reads `model.base_url`, `fallback_providers`, legacy `fallback_model` and
    /// `delegation` from a profile config. Tolerant by design, like
    /// `HermesConfigPublicationRules.providerModelContextLengths`: an unreadable
    /// line or item is skipped and can never invalidate the settings generation
    /// (only `consumesKey` keys do that). Flow-style values (`[]`, `{…}`) are
    /// not interpreted, except that `[]` is simply an empty chain.
    public static func routingConfig(_ text: String) -> RoutingConfig {
        var config = RoutingConfig()
        let routeKeys: Set<String> = ["provider", "model", "base_url"]
        var section: String?
        /// Indent of the section's own keys (its first line); deeper lines are
        /// nested maps whose `provider:`/`model:` keys mean something else.
        var sectionKeyIndent: Int?
        var delegation: [String: String] = [:]
        var items: [(legacy: Bool, route: [String: String])] = []
        var current: [String: String]?
        /// Indent of the current fallback item's keys.
        var itemKeyIndent: Int?

        func finishItem() {
            if let current { items.append((section == "fallback_model", current)) }
            current = nil
            itemKeyIndent = nil
        }

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let indent = line.prefix { $0 == " " }.count
            if indent == 0 && !trimmed.hasPrefix("- ") {
                finishItem()
                sectionKeyIndent = nil
                guard let (key, rest) = keyValue(trimmed) else {
                    section = nil
                    continue
                }
                // `fallback_providers: []` or a value on the key line itself
                // opens no block.
                section = rest.isEmpty ? key : nil
                continue
            }
            switch section {
            case "model", "delegation":
                if sectionKeyIndent == nil { sectionKeyIndent = indent }
                guard indent == sectionKeyIndent,
                      let (key, rest) = keyValue(trimmed),
                      let value = HermesConfigPublicationRules.yamlScalar(rest)?.nilIfBlank else { continue }
                if section == "model" {
                    if key == "base_url" { config.primaryBaseURL = value }
                } else if routeKeys.contains(key) {
                    delegation[key] = value
                }
            case "fallback_providers", "fallback_model":
                var body = trimmed
                if trimmed.hasPrefix("- ") || trimmed == "-" {
                    finishItem()
                    current = [:]
                    body = trimmed == "-" ? "" : String(trimmed.dropFirst(2))
                    let leading = body.prefix { $0 == " " }.count
                    itemKeyIndent = indent + 2 + leading
                    body = body.trimmingCharacters(in: .whitespaces)
                    if body.isEmpty { continue }
                } else if current == nil {
                    // A mapping directly under `fallback_model:` (legacy form).
                    current = [:]
                    itemKeyIndent = indent
                } else if indent != itemKeyIndent {
                    continue
                }
                guard let (key, rest) = keyValue(body), routeKeys.contains(key),
                      let value = HermesConfigPublicationRules.yamlScalar(rest)?.nilIfBlank else { continue }
                current?[key] = value
            default:
                continue
            }
        }
        finishItem()

        // Hermes skips an entry without both a provider and a model
        // (`try_activate_fallback`: "skip invalid, try next").
        let ordered = items.filter { !$0.legacy } + items.filter(\.legacy)
        config.fallbackChain = ordered.map(\.route).compactMap { item in
            guard item["model"]?.nilIfBlank != nil else { return nil }
            guard let provider = item["provider"]?.nilIfBlank else { return nil }
            return ConfiguredRoute(provider: provider, model: item["model"], baseURL: item["base_url"])
        }
        if let provider = delegation["provider"]?.nilIfBlank {
            config.delegation = ConfiguredRoute(provider: provider, model: delegation["model"], baseURL: delegation["base_url"])
        }
        return config
    }

    // MARK: - Matching

    static func matches(_ configured: ConfiguredRoute, _ served: ServedRoute) -> Bool {
        guard providersMatch(configured, served) else { return false }
        guard let want = normalized(configured.model) else { return true }
        guard let have = normalized(served.model) else { return true }
        return want == have || bareModel(want) == bareModel(have)
    }

    private static func providersMatch(_ configured: ConfiguredRoute, _ served: ServedRoute) -> Bool {
        let wantHost = host(configured.baseURL)
        let haveHost = host(served.baseURL)
        // Two named endpoints decide on their own: `custom` routes differ only
        // by URL (a hosted gateway vs a private server), and one provider id can front both.
        if let wantHost, let haveHost { return wantHost == haveHost }
        return normalized(configured.provider) == normalized(served.provider)
    }

    private static func host(_ url: String?) -> String? {
        guard let url = url?.nilIfBlank,
              let host = URLComponents(string: url)?.host?.lowercased(), !host.isEmpty else { return nil }
        return host
    }

    private static func bareModel(_ model: String) -> String {
        model.split(separator: "/").last.map(String.init) ?? model
    }

    private static func normalized(_ value: String?) -> String? {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfBlank
    }

    /// `key: rest` for a block-mapping line, or nil. A colon inside a quoted
    /// key or a plain value (`claude-opus-5-5[1m]`, a URL) is data.
    private static func keyValue(_ line: String) -> (String, String)? {
        for index in line.indices where line[index] == ":" {
            let next = line.index(after: index)
            guard next == line.endIndex || line[next].isWhitespace,
                  let key = HermesConfigPublicationRules.yamlScalar(String(line[..<index]))?.nilIfBlank else { continue }
            let rest = String(line[next...]).trimmingCharacters(in: .whitespaces)
            if rest.hasPrefix("#") { return (key.lowercased(), "") }
            return (key.lowercased(), rest)
        }
        return nil
    }
}

private extension String {
    var nilIfBlank: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
