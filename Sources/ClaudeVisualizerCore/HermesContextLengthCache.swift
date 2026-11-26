import Foundation

/// The context windows stock Hermes resolved for itself (#235), read from the
/// profile's `context_length_cache.yaml`. Hermes keys each row
/// `model@base_url` (trailing slash stripped) and writes one only from an
/// authoritative source: a live provider catalog or endpoint, never a static
/// fallback table. That makes it the window Hermes actually works with, and a
/// better source than any table Visualizer could keep for new models.
///
/// Bedrock rows count only when `bedrock_confirmed_v1` carries the same value
/// for the same key, as in Hermes (`get_cached_context_length(...,
/// bedrock_confirmed=True)`): older Hermes wrote unconfirmed Bedrock guesses.
public struct HermesContextLengthCache: Equatable, Sendable {
    public static let fileName = "context_length_cache.yaml"
    public static let empty = HermesContextLengthCache(lengths: [:])
    /// Hermes' own file is a few hundred bytes; anything over 1 MiB is not it.
    public static let maximumBytes = 1024 * 1024

    public let lengths: [String: Int]
    public let bedrockConfirmed: [String: Int]

    public init(lengths: [String: Int], bedrockConfirmed: [String: Int] = [:]) {
        self.lengths = lengths
        self.bedrockConfirmed = bedrockConfirmed
    }

    /// Reads the `context_lengths:` and `bedrock_confirmed_v1:` sections, in
    /// the block style PyYAML's `safe_dump` writes: `  key: 123`, or for a key
    /// longer than 128 characters `  ? key` followed by `  : 123`. Anything
    /// else is ignored; an unreadable file is empty.
    public static func parse(_ contents: String) -> HermesContextLengthCache {
        var sections: [String: [String: Int]] = [:]
        var section: String?
        var pendingKey: String?
        func store(_ key: String, _ value: Substring) {
            let value = value.trimmingCharacters(in: .whitespaces)
            guard let section, !key.isEmpty, key.contains("@"),
                  !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let length = Int(value), HermesConfigPublicationRules.isValidContextWindowLimit(length)
            else { return }
            sections[section, default: [:]][key] = length
        }
        for rawLine in contents.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if line.first != " " && line.first != "\t" {
                let name = trimmed.hasSuffix(":") ? String(trimmed.dropLast()) : ""
                section = ["context_lengths", "bedrock_confirmed_v1"].contains(name) ? name : nil
                pendingKey = nil
                continue
            }
            guard section != nil else { continue }
            if trimmed.hasPrefix("? ") {
                pendingKey = unquoted(String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
                continue
            }
            if trimmed.hasPrefix(": "), let key = pendingKey {
                store(key, trimmed.dropFirst(2))
                pendingKey = nil
                continue
            }
            pendingKey = nil
            guard let separator = trimmed.range(of: ": ", options: .backwards) else { continue }
            store(unquoted(String(trimmed[..<separator.lowerBound])), trimmed[separator.upperBound...])
        }
        return HermesContextLengthCache(lengths: sections["context_lengths"] ?? [:],
                                        bedrockConfirmed: sections["bedrock_confirmed_v1"] ?? [:])
    }

    public static func read(profileDirectory: URL) -> HermesContextLengthCache {
        let url = profileDirectory.appendingPathComponent(fileName)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? NSNumber)?.intValue ?? .max <= maximumBytes,
              let data = FileManager.default.contents(atPath: url.path), data.count <= maximumBytes,
              let contents = String(data: data, encoding: .utf8) else { return .empty }
        return parse(contents)
    }

    /// Same lookup as Hermes' `get_cached_context_length`: the canonical key,
    /// then the literal URL, then the canonical key with a trailing slash.
    /// No base URL means no answer (a model alone names no route), except on
    /// Bedrock, which Hermes keys `bedrock://` when it has no endpoint.
    public func length(model: String?, baseURL: String?, provider: String? = nil) -> Int? {
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else { return nil }
        let given = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bedrock = Self.isBedrock(baseURL: given, provider: provider)
        let route = given.isEmpty && bedrock ? "bedrock://" : given
        guard !route.isEmpty else { return nil }
        var stripped = Substring(route)
        while stripped.hasSuffix("/") { stripped = stripped.dropLast() }
        let canonical = "\(model)@\(stripped)"
        guard let key = [canonical, "\(model)@\(route)", canonical + "/"].first(where: { lengths[$0] != nil }),
              let length = lengths[key] else { return nil }
        if bedrock { return bedrockConfirmed[key] == length ? length : nil }
        return length
    }

    /// Hermes' `_is_bedrock_context`: the `bedrock` provider (any endpoint,
    /// Mantle included), or a `bedrock-runtime.` host under amazonaws.com.
    /// The `bedrock://` placeholder only ever names a Bedrock route.
    static func isBedrock(baseURL: String, provider: String?) -> Bool {
        if provider?.trimmingCharacters(in: .whitespaces).lowercased() == "bedrock" { return true }
        if baseURL.lowercased().hasPrefix("bedrock://") { return true }
        let parsed = URLComponents(string: baseURL.contains("://") ? baseURL : "https://" + baseURL)
        guard var host = parsed?.host?.lowercased(), !host.isEmpty else { return false }
        while host.hasSuffix(".") { host.removeLast() }
        return host.hasPrefix("bedrock-runtime.") && (host == "amazonaws.com" || host.hasSuffix(".amazonaws.com"))
    }

    private static func unquoted(_ value: String) -> String {
        for quote in ["\"", "'"] where value.count >= 2 && value.hasPrefix(quote) && value.hasSuffix(quote) {
            return String(value.dropFirst().dropLast())
        }
        return value
    }
}
