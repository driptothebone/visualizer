import Foundation

/// Explicit local data, never a built-in deployment calendar. Place an imported
/// JSON file at Application Support/visualizer/owner-history-mapping.json before
/// launching, or select a file with VISUALIZER_OWNER_HISTORY_MAPPING. No source
/// facts or stored money are rewritten. Missing/invalid files leave generic rules.
public struct OwnerHistoryMapping: Codable, Equatable, Sendable {
    public struct Route: Codable, Equatable, Sendable {
        public let displayName: String
        public let sessionLabel: String
        public let historyKey: String
        public let historyLabel: String
    }
    public struct Alias: Codable, Equatable, Sendable {
        public let provider: String
        public let alias: String
        public let fromDay: String
        public let untilDay: String?
        public let model: String
    }
    public let schemaVersion: Int
    public let routes: [String: Route]
    public let providerAliases: [String: String]
    public let providerPrefixes: [String: String]
    public let modelAliases: [Alias]
    public let artifactSuffixes: [String: String]

    public static let empty = Self(schemaVersion: 1, routes: [:], providerAliases: [:], providerPrefixes: [:], modelAliases: [], artifactSuffixes: [:])
    public static let current: Self = {
        let selected = ProcessInfo.processInfo.environment["VISUALIZER_OWNER_HISTORY_MAPPING"]
        let url = selected.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("visualizer/owner-history-mapping.json")
        return url.map { read(from: $0) } ?? .empty
    }()

    public enum ImportError: Error { case invalidMapping }

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= 256 * 1024 else { throw ImportError.invalidMapping }
        let value = try JSONDecoder().decode(Self.self, from: data)
        func safe(_ s: String) -> Bool {
            !s.isEmpty && s.utf8.count <= 256 && !s.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        }
        func token(_ s: String) -> Bool { safe(s) && s.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) } }
        guard value.schemaVersion == 1, value.routes.count <= 256, value.modelAliases.count <= 1024,
              value.providerAliases.count <= 256, value.providerPrefixes.count <= 256, value.artifactSuffixes.count <= 256,
              value.routes.allSatisfy({ token($0.key) && safe($0.value.displayName) && safe($0.value.sessionLabel) && token($0.value.historyKey) && safe($0.value.historyLabel) }),
              value.providerAliases.allSatisfy({ token($0.key) && value.routes[$0.value] != nil }),
              value.providerPrefixes.allSatisfy({ token($0.key) && value.routes[$0.value] != nil }),
              value.artifactSuffixes.allSatisfy({ safe($0.key) && safe($0.value) }),
              value.modelAliases.allSatisfy({ alias in
                  value.routes[alias.provider] != nil && token(alias.alias) && safe(alias.model)
                  && AccountingCalendar.date(fromDayKey: alias.fromDay) != nil
                  && (alias.untilDay.map { AccountingCalendar.date(fromDayKey: $0) != nil && $0 > alias.fromDay } ?? true)
              }) else { throw ImportError.invalidMapping }
        for (index, alias) in value.modelAliases.enumerated() {
            for other in value.modelAliases.dropFirst(index + 1) where alias.provider == other.provider && alias.alias == other.alias {
                if alias.fromDay < (other.untilDay ?? "9999-12-31") && other.fromDay < (alias.untilDay ?? "9999-12-31") {
                    throw ImportError.invalidMapping
                }
            }
        }
        return value
    }

    public static func read(from url: URL) -> Self {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber, size.intValue <= 256 * 1024,
              let data = try? Data(contentsOf: url), let mapping = try? decode(data) else { return .empty }
        return mapping
    }

    public func routeID(for provider: String) -> String? {
        if routes[provider] != nil { return provider }
        if let id = providerAliases[provider] { return id }
        // Longest prefix wins; dictionary iteration never decides attribution.
        return providerPrefixes.keys.sorted { $0.count == $1.count ? $0 < $1 : $0.count > $1.count }
            .first { provider.hasPrefix($0) }.flatMap { providerPrefixes[$0] }
    }

    public func model(_ raw: String, provider: String, billing: BillingClass, day: String?) -> String {
        let lower = raw.lowercased()
        if let suffix = artifactSuffixes.keys.sorted().first(where: { lower.hasSuffix($0.lowercased()) }) {
            return artifactSuffixes[suffix]!
        }
        guard billing == .localSelfHosted, let day,
              let alias = modelAliases.first(where: { $0.provider == provider && $0.alias == lower && day >= $0.fromDay && ($0.untilDay.map { day < $0 } ?? true) }) else { return raw }
        return alias.model
    }

    public func isAmbiguousAlias(_ model: String) -> Bool {
        modelAliases.contains { $0.alias == model.lowercased() }
    }
}
