import Foundation

/// One Hermes profile's `config.yaml`, as visualizer reads it: the model and
/// route the profile is configured for, the context windows it declares, and
/// its compression policy.
///
/// Shared by the Mac scanner (`HermesProviderScanService`, which keeps its own
/// `ProfileSettings` copy and its last-good retention) and the Linux collector
/// (`HermesCollector`), so both machines resolve a session's context window
/// from the same reading of the same file. The parse moved here unchanged from
/// the Mac scanner (#143).
public struct HermesProfileConfig: Equatable, Sendable {
    public let model: String?
    public let provider: String?
    public let effort: String?
    public let fallbackActive: Bool
    /// `model.context_length`: the window of the profile's OWN model.
    public let contextWindowLimit: Int?
    public let maxOutputTokens: Int?
    public let compressionRatio: Double?
    public let codexGPTRouteAutoraise: Bool
    public let compressionModelThresholds: [String: Double]
    public let compressionTokenCap: Int?
    /// `providers.<p>.models.<m>.context_length`, for other models' windows.
    public let modelContextLengths: [String: [String: Int]]
    /// `model.base_url`, `fallback_providers` and `delegation` (s129) — an
    /// enrichment that can never invalidate the generation.
    public let routing: HermesFallbackRules.RoutingConfig

    public init(
        model: String?, provider: String?, effort: String?, fallbackActive: Bool,
        contextWindowLimit: Int?, maxOutputTokens: Int?, compressionRatio: Double?,
        codexGPTRouteAutoraise: Bool, compressionModelThresholds: [String: Double],
        compressionTokenCap: Int?, modelContextLengths: [String: [String: Int]] = [:],
        routing: HermesFallbackRules.RoutingConfig = HermesFallbackRules.RoutingConfig()
    ) {
        self.model = model
        self.provider = provider
        self.effort = effort
        self.fallbackActive = fallbackActive
        self.contextWindowLimit = contextWindowLimit
        self.maxOutputTokens = maxOutputTokens
        self.compressionRatio = compressionRatio
        self.codexGPTRouteAutoraise = codexGPTRouteAutoraise
        self.compressionModelThresholds = compressionModelThresholds
        self.compressionTokenCap = compressionTokenCap
        self.modelContextLengths = modelContextLengths
        self.routing = routing
    }

    /// The route the profile's own turns are configured to run on.
    public var primaryRoute: HermesFallbackRules.ConfiguredRoute? {
        guard let provider, !provider.isEmpty else { return nil }
        return .init(provider: provider, model: model, baseURL: routing.primaryBaseURL)
    }

    /// Reads one `config.yaml`, or nil when the generation is not complete:
    /// a consumed key with an unreadable value, no model or provider, or a
    /// `compression:` section without a valid threshold
    /// (`HermesConfigPublicationRules`). Nil is "not configured", never a
    /// half-read configuration.
    public static func parse(_ contents: String) -> HermesProfileConfig? {
        var section: String?
        var subsection: String?
        var model: String?
        var provider: String?
        var effort: String?
        var contextWindowLimit: Int?
        var maxOutputTokens: Int?
        var compressionRatio: Double?
        var codexGPTRouteAutoraise = true
        var compressionModelThresholds: [String: Double] = [:]
        var compressionTokenCap: Int?
        var fallbackActive = false
        var hadInvalidRecognizedValue = false
        var sawCompressionSection = false

        for rawLine in contents.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let indent = line.prefix { $0 == " " }.count
            if indent == 0, trimmed.lowercased().hasPrefix("compression:") {
                sawCompressionSection = true
            }
            if indent == 0, trimmed.hasSuffix(":") {
                section = String(trimmed.dropLast()).lowercased()
                subsection = nil
                continue
            }
            if indent == 2, trimmed.hasSuffix(":") {
                subsection = String(trimmed.dropLast()).lowercased()
                continue
            }
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
            let normalizedKey = key.lowercased()
            let isModelThresholdEntry = section == "compression"
                && subsection == "model_thresholds"
                && indent >= 4
            let isConsumedKey = isModelThresholdEntry
                || HermesConfigPublicationRules.consumesKey(section: section, key: normalizedKey)
            guard let value = HermesConfigPublicationRules.yamlScalar(String(trimmed[trimmed.index(after: colon)...])) else {
                // Unterminated/trailed quoted scalars make the YAML generation
                // malformed. Fail the whole settings publication rather than
                // stripping the quote and accepting plausible-looking fields —
                // but ONLY for a key this reader actually consumes, which is what
                // `hadInvalidRecognizedValue` has always claimed to mean.
                //
                // This file also holds long prose (agent personas) written as
                // MULTI-LINE quoted scalars. A line-based reader cannot terminate
                // those by construction, so every one of them looked malformed and
                // discarded the entire generation — costing the `default` profile
                // its route, effort and compression policy, and with the route gone
                // its context window read as the model's 1.05M direct-API figure
                // instead of the 272K the Codex transport allows. Prose in a
                // section we never read must not be able to do that.
                if isConsumedKey { hadInvalidRecognizedValue = true }
                continue
            }
            guard !value.isEmpty else { continue }

            if isModelThresholdEntry {
                if let ratio = Double(value),
                   HermesConfigPublicationRules.isValidCompressionThreshold(ratio) {
                    compressionModelThresholds[cleanedYAMLValue(String(key))] = ratio
                } else {
                    hadInvalidRecognizedValue = true
                }
                continue
            }
            if indent <= 2 { subsection = nil }

            switch (section, normalizedKey) {
            case ("model", "default"): model = value
            case ("model", "provider"): provider = value
            case ("model", "context_length"):
                if let parsed = Int(value.replacingOccurrences(of: "_", with: "")),
                   HermesConfigPublicationRules.isValidContextWindowLimit(parsed) {
                    contextWindowLimit = parsed
                } else { hadInvalidRecognizedValue = true }
            case ("model", "max_tokens"):
                if let parsed = Int(value.replacingOccurrences(of: "_", with: "")),
                   HermesConfigPublicationRules.isValidMaxOutputTokens(parsed) {
                    maxOutputTokens = parsed
                } else { hadInvalidRecognizedValue = true }
            case ("model", "fallback"), ("model", "fallback_active"):
                if let parsed = parsedYAMLBool(value) { fallbackActive = parsed }
                else { hadInvalidRecognizedValue = true }
            case ("agent", "reasoning_effort"): effort = value
            case ("compression", "threshold"):
                if let parsed = Double(value) { compressionRatio = parsed }
                else { hadInvalidRecognizedValue = true }
            case ("compression", "codex_gpt55_autoraise"):
                if let parsed = parsedYAMLBool(value) { codexGPTRouteAutoraise = parsed }
                else { hadInvalidRecognizedValue = true }
            case ("compression", "threshold_tokens"):
                if let parsed = Int(value.replacingOccurrences(of: "_", with: "")),
                   HermesConfigPublicationRules.isValidCompressionTokenCap(parsed) {
                    compressionTokenCap = parsed
                } else { hadInvalidRecognizedValue = true }
            default: break
            }
        }
        compressionRatio = HermesConfigPublicationRules.effectiveCompressionThreshold(
            parsed: compressionRatio,
            sawCompressionSection: sawCompressionSection
        )
        guard HermesConfigPublicationRules.isComplete(
            model: model,
            provider: provider,
            compressionThreshold: compressionRatio,
            hadInvalidRecognizedValue: hadInvalidRecognizedValue
        ) else { return nil }
        return HermesProfileConfig(
            model: model, provider: provider, effort: effort, fallbackActive: fallbackActive,
            contextWindowLimit: contextWindowLimit, maxOutputTokens: maxOutputTokens,
            compressionRatio: compressionRatio, codexGPTRouteAutoraise: codexGPTRouteAutoraise,
            compressionModelThresholds: compressionModelThresholds,
            compressionTokenCap: compressionTokenCap,
            modelContextLengths: HermesConfigPublicationRules.providerModelContextLengths(contents),
            routing: HermesFallbackRules.routingConfig(contents)
        )
    }

    static func cleanedYAMLValue(_ raw: String) -> String {
        let withoutComment = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? raw
        return withoutComment.trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
    }

    static func parsedYAMLBool(_ raw: String) -> Bool? {
        switch raw.lowercased() {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        default: return nil
        }
    }
}
