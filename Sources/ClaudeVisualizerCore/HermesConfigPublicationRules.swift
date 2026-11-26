import Foundation

/// Fail-closed gate for publishing a newly parsed Hermes configuration.
/// Visualizer relies on model/provider/compression metadata as one generation;
/// a partial or malformed read must retain the previous complete generation.
public enum HermesConfigPublicationRules {
    private static let maximumContextWindowLimit = 10_000_000
    private static let maximumOutputTokens = 1_000_000

    public static func isValidCompressionThreshold(_ threshold: Double) -> Bool {
        threshold.isFinite && threshold > 0 && threshold <= 1
    }

    public static func isValidContextWindowLimit(_ value: Int) -> Bool {
        (1_024...maximumContextWindowLimit).contains(value)
    }

    public static func isValidMaxOutputTokens(_ value: Int) -> Bool {
        (1...maximumOutputTokens).contains(value)
    }

    public static func isValidCompressionTokenCap(_ value: Int) -> Bool {
        (1...maximumContextWindowLimit).contains(value)
    }

    /// The exact set of configuration keys the settings reader consumes.
    ///
    /// Only these may invalidate a whole settings generation. Everything else in
    /// the file — personas, prompts, notes — is prose this app never reads, and
    /// it is routinely written as a multi-line quoted scalar that a line-based
    /// reader cannot terminate. Letting an unread key fail the generation turned
    /// a pirate persona into a wrong context window three sections away.
    ///
    /// Keep this in step with the switch in `HermesProfileConfig.parse`: a key
    /// consumed there but missing here silently stops failing closed.
    public static func consumesKey(section: String?, key: String) -> Bool {
        switch (section, key) {
        case ("model", "default"), ("model", "provider"), ("model", "context_length"),
             ("model", "max_tokens"), ("model", "fallback"), ("model", "fallback_active"),
             ("agent", "reasoning_effort"),
             ("compression", "threshold"), ("compression", "codex_gpt55_autoraise"),
             ("compression", "threshold_tokens"):
            return true
        default:
            return false
        }
    }

    /// Hermes' own threshold when a config has no `compression:` section
    /// (`agent_init.py`: `compression_cfg.get("threshold", 0.50)`).
    public static let hermesDefaultCompressionThreshold = 0.50

    /// The threshold the settings generation publishes. A config with NO
    /// `compression:` section is a valid Hermes config that runs on Hermes'
    /// default — a headless local worker is one, and requiring the
    /// section discarded its whole generation (model, route, its 400K
    /// `context_length`), so its bar read against a generic 200K. A section that
    /// IS present but carries no threshold still returns nil and fails closed:
    /// that is the shape a truncated hand edit leaves (Hermes itself writes the
    /// file atomically).
    public static func effectiveCompressionThreshold(parsed: Double?, sawCompressionSection: Bool) -> Double? {
        if let parsed { return parsed }
        return sawCompressionSection ? nil : hermesDefaultCompressionThreshold
    }

    /// Per-model context lengths declared under
    /// `providers.<provider>.models.<model>.context_length` (for example, a local server's
    /// `bonsai: 65536` / `deepseek: 400000`), as provider → model → tokens.
    ///
    /// This is an ENRICHMENT pass and deliberately tolerant: an unreadable line
    /// or value is skipped and can never invalidate the settings generation
    /// (only `consumesKey` keys do that). Block-sequence (`- `) items and
    /// flow-style maps are not interpreted.
    public static func providerModelContextLengths(_ text: String) -> [String: [String: Int]] {
        var result: [String: [String: Int]] = [:]
        var path: [(indent: Int, key: String)] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.hasPrefix("- "), trimmed != "-" else { continue }
            let indent = line.prefix { $0 == " " }.count
            guard let (key, colon) = mappingKey(in: trimmed) else { continue }
            let rest = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            while let last = path.last, last.indent >= indent { path.removeLast() }
            if rest.isEmpty || rest.hasPrefix("#") {
                path.append((indent, key))
                continue
            }
            let keys = path.map(\.key)
            guard key == "context_length", keys.count == 4,
                  keys[0] == "providers", keys[2] == "models",
                  let scalar = yamlScalar(rest),
                  let value = Int(scalar.replacingOccurrences(of: "_", with: "")),
                  isValidContextWindowLimit(value) else { continue }
            result[keys[1], default: [:]][keys[3]] = value
        }
        return result
    }

    /// A block mapping separator ends a complete key and is followed by space
    /// or end-of-line. Colons inside quoted keys or plain model tags are data.
    private static func mappingKey(in line: String) -> (String, String.Index)? {
        for index in line.indices where line[index] == ":" {
            let next = line.index(after: index)
            guard next == line.endIndex || line[next].isWhitespace,
                  let key = yamlScalar(String(line[..<index])), !key.isEmpty else { continue }
            return (key, index)
        }
        return nil
    }

    /// Reads one YAML scalar, or nil when the text is genuinely malformed.
    ///
    /// Deliberately not a YAML parser — it covers the small configuration subset
    /// this dashboard consumes and fails closed on anything it cannot account
    /// for, because `isComplete` treats one unreadable value as a reason to
    /// retain the whole previous generation.
    ///
    /// Failing closed only works if "malformed" is judged correctly. YAML escapes
    /// a literal apostrophe inside a single-quoted scalar by DOUBLING it
    /// (`'Ye be talkin'' to Hermes'`), and reading the first half of that pair as
    /// the closing quote makes a perfectly valid line look like it has trailing
    /// junk. That is not a cosmetic misparse: one such line anywhere in the file
    /// discards the ENTIRE config generation, so a persona string buried in an
    /// unrelated section silently cost the `default` profile its route, effort,
    /// and compression policy — and with the route gone, its context window fell
    /// back to the model's 1.05M direct-API window instead of the 272K the
    /// ChatGPT Codex transport actually allows.
    public static func yamlScalar(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard let quote = trimmed.first, quote == "\"" || quote == "'" else {
            let withoutComment = raw
                .split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
                .first.map(String.init) ?? raw
            return withoutComment.trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
        }
        guard trimmed.count >= 2 else { return nil }
        var escaped = false
        var closingIndex: String.Index?
        var index = trimmed.index(after: trimmed.startIndex)
        while index < trimmed.endIndex {
            let character = trimmed[index]
            if quote == "\"", character == "\\", !escaped {
                escaped = true
                index = trimmed.index(after: index)
                continue
            }
            if quote == "'", character == quote {
                let next = trimmed.index(after: index)
                if next < trimmed.endIndex, trimmed[next] == quote {
                    // A doubled quote is an escaped apostrophe, not the terminator.
                    index = trimmed.index(after: next)
                    continue
                }
            }
            if character == quote && !escaped {
                closingIndex = index
                break
            }
            escaped = false
            index = trimmed.index(after: index)
        }
        guard let closingIndex else { return nil }
        let suffix = trimmed[trimmed.index(after: closingIndex)...]
            .trimmingCharacters(in: .whitespaces)
        guard suffix.isEmpty || suffix.hasPrefix("#") else { return nil }
        let body = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closingIndex])
        return quote == "'" ? body.replacingOccurrences(of: "''", with: "'") : body
    }

    public static func isComplete(
        model: String?,
        provider: String?,
        compressionThreshold: Double?,
        hadInvalidRecognizedValue: Bool
    ) -> Bool {
        guard !hadInvalidRecognizedValue,
              let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty,
              let provider = provider?.trimmingCharacters(in: .whitespacesAndNewlines), !provider.isEmpty,
              let threshold = compressionThreshold,
              isValidCompressionThreshold(threshold) else {
            return false
        }
        return true
    }
}
