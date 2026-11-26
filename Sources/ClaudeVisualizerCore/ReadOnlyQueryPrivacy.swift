import Foundation

/// Plan 12's redaction pass.
///
/// Every document this surface publishes is scanned before it is serialized,
/// and a document that fails the scan is replaced by a safe error rather than
/// served. The retained rules cover forbidden field words, value shapes and
/// credential-bearing fragments. Every new field must meet the same rules.
public enum ReadOnlyQueryPrivacy {

    /// Shared privacy vocabulary plus report-archive-specific fields.
    public static let forbiddenWords: Set<String> = ReadOnlyPrivacyRules.forbiddenWords
        .union(ReadOnlyPrivacyRules.summaryForbiddenWords)
        .union(["folder", "revisionpath", "sealedby"])

    /// Keys whose VALUE is deliberately a digest or an opaque token. Everything
    /// else that looks like a raw correlator is a violation.
    public static let digestValuedKeys: Set<String> = [
        "sealDigest", "digest", "revisionDigest", "vectorDigest", "factDigest",
        "cursor", "report", "accountCorrelator",
    ]

    /// The longest string any leaf may hold. Prose, a prompt or a transcript
    /// exceeds it; a period key, a model name or an opaque token does not.
    public static let maximumStringValueBytes = ReadOnlyPrivacyRules.maximumStringValueBytes

    /// Every violation as `path:rule`, sorted. Empty means the document is clean.
    public static func scan(_ object: [String: Any]) -> [String] {
        var violations: [String] = []
        walk(object, path: "", violations: &violations)
        return violations.sorted()
    }

    static func walk(_ object: Any, path: String, violations: inout [String]) {
        switch object {
        case let dictionary as [String: Any]:
            for name in dictionary.keys.sorted() {
                let leafPath = path.isEmpty ? name : "\(path).\(name)"
                let words = ReadOnlyPrivacyRules.words(ofField: name)
                if forbiddenWords.contains(words.joined()) {
                    violations.append("\(leafPath):forbidden_word_\(words.joined())")
                } else if let hit = words.first(where: { forbiddenWords.contains($0) }) {
                    violations.append("\(leafPath):forbidden_word_\(hit)")
                }
                walk(dictionary[name] as Any, path: leafPath, violations: &violations)
            }
        case let array as [Any]:
            for (index, element) in array.enumerated() {
                walk(element, path: "\(path)[\(index)]", violations: &violations)
            }
        case let value as String:
            let leaf = path.split(separator: ".").last.map(String.init) ?? path
            if let rule = valueRule(value, key: leaf, exemptIdentifiers: digestValuedKeys.contains(leaf)) {
                violations.append("\(path):\(rule)")
            }
        default:
            return
        }
    }

    /// The value-shape rules. `exemptIdentifiers` is true only for the digest-
    /// and token-valued leaves named above.
    public static func valueRule(_ value: String, key: String, exemptIdentifiers: Bool) -> String? {
        for fragment in ReadOnlyPrivacyRules.forbiddenValueFragments where value.contains(fragment) {
            return "forbidden_fragment"
        }
        if value.hasPrefix("/") || value.contains(":\\") || value.contains("\\") {
            return "absolute_path"
        }
        if value.utf8.count > maximumStringValueBytes { return "oversize_value" }
        if value.hasPrefix("sk-") || value.hasPrefix("ghp_") || value.hasPrefix("Bearer ")
            || value.hasPrefix("-----BEGIN") || value.hasPrefix("xoxb-") {
            return "credential_shape"
        }
        if key == "accountCorrelator" {
            // The one correlator this protocol carries, and it has exactly one
            // legal shape: twenty lowercase hex characters, labelled as a
            // correlator rather than as an identity.
            return isExactlyTwentyLowercaseHex(value) ? nil : "account_correlator_shape"
        }
        if exemptIdentifiers { return nil }
        if ReadOnlyPrivacyRules.looksLikeRawIdentifier(value) { return "raw_identifier" }
        return nil
    }

    public static func isExactlyTwentyLowercaseHex(_ value: String) -> Bool {
        guard value.count == 20 else { return false }
        return value.allSatisfy { $0.isNumber || ("a"..."f").contains($0) }
    }

    /// A stable digest of one sealed report's period, used as the opaque token a
    /// caller addresses a detail read with. It is a digest of the period and the
    /// seal — never the period's text, never a path, never a raw id.
    public static func opaqueReportToken(grain: String, key: String, sealKey: String) -> String {
        let material = ["visualizer.read-only-query.report.v1", grain, key, sealKey].joined(separator: "\n")
        return ReadOnlyBase64URL.encode(Data(ReadOnlyDigest.sha256(Data(material.utf8)).prefix(18)))
    }
}

/// Plan 12's pseudonyms for the two groupings whose raw keys are identifiers.
///
/// Same construction as Plan 8's session pseudonym — a domain-separated SHA-256
/// prefix — but with its own domain and its own dimension prefix, so a machine
/// pseudonym can never collide with a session pseudonym and a reader can tell
/// which dimension a key belongs to without a second lookup.
public enum ReadOnlyPseudonym {

    /// Keep ordinary model names readable; replace a local path or secret-like
    /// model id with a stable opaque label before the final document scan.
    public static func safeModelLabel(_ raw: String) -> String {
        guard !DashboardSafeLabel.allows(raw) else { return raw }
        return "private-model-" + String(ReadOnlyDigest.hex(ReadOnlyDigest.sha256(Data(raw.utf8))).prefix(12))
    }

    public static func machine(_ raw: String) -> String { make("machine", raw: raw) }
    public static func session(_ raw: String) -> String { make("session", raw: raw) }

    public static func make(_ dimension: String, raw: String) -> String {
        let material = "visualizer.read-only-query.pseudonym.v1|\(dimension)|" + raw
        let digest = ReadOnlyDigest.sha256(Data(material.utf8))
        return "\(dimension)-" + ReadOnlyDigest.hex(digest).prefix(12)
    }

    /// The dimensions whose keys must be pseudonymized. The rest are enumerations,
    /// period keys, provider names and model names, which are already labels
    /// rather than identifiers.
    public static let pseudonymizedDimensions: Set<ReadOnlyGrouping> = [.machine, .session]

    public static func key(for grouping: ReadOnlyGrouping, raw: String?) -> String? {
        guard let raw else { return nil }
        guard pseudonymizedDimensions.contains(grouping) else { return raw }
        return make(grouping.rawValue, raw: raw)
    }
}
