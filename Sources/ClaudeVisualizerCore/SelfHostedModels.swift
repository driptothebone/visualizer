import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Local presentation/pricing preferences, separate from immutable ledger facts.
public enum SelfHostedModels {
    private final class LiveObservations: @unchecked Sendable {
        let lock = NSLock()
        var models: [String: DetectedModel] = [:]
    }
    private static let live = LiveObservations()
    public static func observe(endpoint: String?, model: String, tokens: Int64, identity: String = "") {
        guard let endpoint, let host = SelfHostedNameRules.host(endpoint), safeModel(model) else { return }
        let row = DetectedModel(host: host, model: model, tokens: max(0, tokens))
        live.lock.lock(); defer { live.lock.unlock() }
        let key = row.id + "|" + identity
        if live.models.count < 4096 || live.models[key] != nil {
            live.models[key] = row
        }
    }
    public static func liveModels() -> [DetectedModel] {
        live.lock.lock(); defer { live.lock.unlock() }
        var totals: [String: DetectedModel] = [:]
        for row in live.models.values {
            let sum = (totals[row.id]?.tokens ?? 0).addingReportingOverflow(row.tokens)
            totals[row.id] = .init(host: row.host, model: row.model, tokens: sum.overflow ? Int64.max : sum.partialValue)
        }
        return Array(totals.values)
    }
    public static let defaultsKey = "selfHostedModelSettings"
    public static let didChange = Notification.Name("VisualizerSelfHostedModelsChanged")
    public static let userPriceMetric = "pricingEstimate_userPrice"
    public static let noPriceTokensMetric = "selfHostedNoPriceTokens"
    public enum ValidationError: Error { case invalidName, invalidPrice, invalidHost }

    public struct Configuration: Codable, Equatable, Sendable {
        public let name: String
        /// USD per million: input, output, cache read, cache write. Empty is unpriced.
        public let prices: [String]
        public init(name: String, prices: [String]) throws {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.count <= 200, DashboardSafeLabel.allows(name),
                  !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  !AccessKeyStore.nameLooksLikeSecret(name) else { throw ValidationError.invalidName }
            guard prices.count == 4 else { throw ValidationError.invalidPrice }
            let values = prices.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            for value in values where !value.isEmpty {
                guard value.range(of: "^[0-9]+(?:\\.[0-9]{1,6})?$", options: .regularExpression) != nil,
                      let number = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
                      number >= 0, number <= 1_000_000 else { throw ValidationError.invalidPrice }
            }
            self.name = name
            self.prices = values
        }
        public var hasUserPrice: Bool { prices.contains { !$0.isEmpty } }
    }

    public struct Resolution: Codable, Equatable, Sendable {
        public let name: String
        public let micros: Int64
        public let tokens: Int64
        public let provenance: String
    }

    public static func suggestions(_ query: String) -> [String] {
        let names = PricingProvenance.current.rows.map(\.modelMatcher).filter { $0 != "default" }
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return Array(Set(names)).filter { search.isEmpty || $0.lowercased().contains(search) }.sorted()
    }

    public static func catalogueRow(_ name: String) -> UsageLedgerPricingRow? {
        PricingProvenance.current.rows.first { $0.modelMatcher != "default" && $0.modelMatcher.lowercased() == name.lowercased() }
    }

    static func canonicalTokens(_ counts: UsageLedgerCounts) -> Int64 {
        if let total = counts.totalTokens { return total }
        return [counts.inputTokens, counts.outputTokens, counts.cacheReadTokens, counts.cacheWriteTokens].compactMap { $0 }.reduce(0) {
            let sum = $0.addingReportingOverflow($1)
            return sum.overflow ? Int64.max : sum.partialValue
        }
    }

    /// The name a model is priced and shown under: its saved name, else the
    /// model its server reported. `resolve` prices by it, and the CLI's model
    /// list (`SelfHostedModelSettings.row`) names its price source by it.
    public static func effectiveName(detectedModel: String, configuration: Configuration?) -> String {
        configuration?.name ?? detectedModel
    }

    public static func resolve(detectedModel: String, configuration: Configuration?, counts: UsageLedgerCounts) -> Resolution {
        let name = effectiveName(detectedModel: detectedModel, configuration: configuration)
        let tokens = canonicalTokens(counts)
        if let row = catalogueRow(name) {
            let amount = UsageRouteMoney.publishedBaseEstimate(
            route: .init(billingClass: .subscriptionIncluded, providerID: "self-hosted", pricingLane: row.provider),
            model: name, counts: counts)
            return .init(name: name, micros: amount?.amount.value ?? 0, tokens: tokens, provenance: "catalogue")
        }
        if let configuration, configuration.hasUserPrice {
            let components = [counts.inputTokens, counts.outputTokens, counts.cacheReadTokens, counts.cacheWriteTokens]
            var total = Decimal(0)
            for (rate, count) in zip(configuration.prices, components) {
                total += (Decimal(string: rate, locale: Locale(identifier: "en_US_POSIX")) ?? 0) * Decimal(count ?? 0)
            }
            var rounded = Decimal(); NSDecimalRound(&rounded, &total, 0, .plain)
            if rounded <= Decimal(Int64.max), rounded >= 0 {
                return .init(name: name, micros: NSDecimalNumber(decimal: rounded).int64Value, tokens: tokens, provenance: "your price")
            }
        }
        return .init(name: name, micros: 0, tokens: tokens, provenance: "no price")
    }

    /// The saved configurations, read from `defaults` on every call. The
    /// pricing SQL functions call this once per priced row, so the decoded
    /// answer is kept for the exact stored bytes (`StoredConfigurations`).
    public static func configurations(defaults: UserDefaults = .standard) -> [String: [String: Configuration]] {
        configurations(stored: defaults.data(forKey: defaultsKey))
    }

    /// The answer for one stored value. Nil, oversize and undecodable data
    /// answer `[:]` and are never kept.
    static func configurations(stored data: Data?) -> [String: [String: Configuration]] {
        guard let data, data.count <= StoredConfigurations.maximumBytes else { return [:] }
        if let kept = StoredConfigurations.shared.result(for: data) { return kept }
        guard let result = decodeConfigurations(data) else { return [:] }
        StoredConfigurations.shared.keep(result, for: data)
        return result
    }

    /// The decode and filter, unchanged from before the cache; nil when the
    /// data does not decode. Every step is a pure function of the bytes:
    /// `SelfHostedNameRules.host`, `safeModel` and `Configuration(name:prices:)`
    /// read no defaults, no clock and no locale state (prices parse under the
    /// fixed `en_US_POSIX` locale), so the filtered result may be kept.
    static func decodeConfigurations(_ data: Data) -> [String: [String: Configuration]]? {
        guard let stored = try? JSONDecoder().decode([String: [String: Configuration]].self, from: data) else { return nil }
        var result: [String: [String: Configuration]] = [:]
        for (host, models) in stored where SelfHostedNameRules.host(host) == host {
            for (model, value) in models where safeModel(model) {
                if let valid = try? Configuration(name: value.name, prices: value.prices) { result[host, default: [:]][model] = valid }
            }
        }
        return result
    }

    public static func configuration(host: String, model: String, defaults: UserDefaults = .standard) -> Configuration? {
        guard let host = SelfHostedNameRules.host(host) else { return nil }
        return configurations(defaults: defaults)[host]?[model]
    }

    public static func save(_ configuration: Configuration?, host: String, detectedModel: String, defaults: UserDefaults = .standard) throws {
        guard let host = SelfHostedNameRules.host(host), !AccessKeyStore.nameLooksLikeSecret(host) else { throw ValidationError.invalidHost }
        guard safeModel(detectedModel) else { throw ValidationError.invalidName }
        var current = configurations(defaults: defaults)
        current[host, default: [:]][detectedModel] = configuration
        defaults.set(try JSONEncoder().encode(current), forKey: defaultsKey)
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    public static func safeModel(_ model: String) -> Bool {
        !model.isEmpty && model.count <= 200 && !model.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
            && !AccessKeyStore.nameLooksLikeSecret(model)
    }

    /// Private route evidence, stored separately from facts. A session/model
    /// observed at multiple hosts is deliberately unattributable, never guessed.
    static func routeKey(installation: String, profile: String, session: String, model: String) -> String {
        let cacheKey = "r\u{1f}" + installation + "\u{1f}" + profile + "\u{1f}" + session + "\u{1f}" + model
        if let hit = SelfHostedKeyCache.shared.value(cacheKey) { return hit }
        let data = try! JSONEncoder().encode([installation, profile, session, model])
        let key = "self_hosted_route." + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        SelfHostedKeyCache.shared.store(cacheKey, key)
        return key
    }

    static func peerKey(installation: String, source: String, event: String) -> String {
        let cacheKey = "p\u{1f}" + installation + "\u{1f}" + source + "\u{1f}" + event
        if let hit = SelfHostedKeyCache.shared.value(cacheKey) { return hit }
        let key = "self_hosted_peer." + CLILedgerText.sha256Hex(installation + "|" + source + "|" + event)
        SelfHostedKeyCache.shared.store(cacheKey, key)
        return key
    }
    public struct DetectedModel: Identifiable, Equatable, Sendable {
        public let host: String
        public let model: String
        public var tokens: Int64
        public var id: String { host + "\n" + model }
        public init(host: String, model: String, tokens: Int64) { self.host = host; self.model = model; self.tokens = tokens }
    }
}

extension UsageLedgerStore {
    public func recordSelfHostedRoute(installation: String, profile: String, session: String, model: String, endpoint: String) throws {
        guard let host = SelfHostedNameRules.host(endpoint), SelfHostedModels.safeModel(model) else { return }
        let key = SelfHostedModels.routeKey(installation: installation, profile: profile, session: session, model: model)
        let old = try metadataValue(forKey: key)
        let value = old.map { $0 == host ? host : "" } ?? host
        guard old != value else { return }
        // #177 C2: the route prices exactly these facts; their days and
        // weeks move with the write, which then counts as explained.
        try inTransaction {
            try explainSelfHostedWrites {
                try writeMetadata(key: key, value: value)
                try markSelfHostedRoute(installation: installation, profile: profile, session: session, model: model)
            }
        }
    }

    public func detectedSelfHostedModels() throws -> [SelfHostedModels.DetectedModel] {
        try withStatement("""
            SELECT \(UsagePricingResolution.hostSQL), f.model,
                   sum(coalesce(f.total_tokens,coalesce(f.input_tokens,0)+coalesce(f.output_tokens,0)+coalesce(f.cache_read_tokens,0)+coalesce(f.cache_write_tokens,0)))
            FROM usage_fact f WHERE f.billing_class = 'localSelfHosted'
            GROUP BY 1,2 ORDER BY 1,2
            """) { statement in
            var rows: [SelfHostedModels.DetectedModel] = []
            while try stepRow(statement) {
                guard let host = columnText(statement, 0), SelfHostedNameRules.host(host) != nil,
                      let model = columnText(statement, 1) else { continue }
                rows.append(.init(host: host, model: model, tokens: columnInt64(statement, 2) ?? 0))
            }
            return rows
        }
    }
}

/// Pure memo for the two hashed lookup keys. Usage queries call them for every
/// fact several times per statement; the hash itself was most of the history
/// chart's CPU. Same inputs, same output, so caching cannot change a result.
/// Bounded: cleared whole when full, never grows past `limit` entries.
final class SelfHostedKeyCache: @unchecked Sendable {
    static let shared = SelfHostedKeyCache()
    private let lock = NSLock()
    private var entries: [String: String] = [:]
    private let limit = 50_000
    func value(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return entries[key] }
    func store(_ key: String, _ value: String) {
        lock.lock(); defer { lock.unlock() }
        if entries.count >= limit { entries.removeAll(keepingCapacity: true) }
        entries[key] = value
    }
}

/// #224: the last stored settings value `SelfHostedModels.configurations`
/// decoded, with its filtered answer. One entry for the whole process. A hit
/// needs the FULL stored bytes to be equal, and every call reads the bytes
/// from its `UserDefaults` first, so a save, an outside `defaults write` or
/// another suite simply misses and decodes as before: it can never answer
/// with prices other than the ones stored now. The lock covers only taking
/// and replacing the entry; the comparison and the decode run outside it.
/// Two threads racing on different bytes may replace each other's entry,
/// which costs a decode, never a wrong answer.
final class StoredConfigurations: @unchecked Sendable {
    typealias Answer = [String: [String: SelfHostedModels.Configuration]]
    static let shared = StoredConfigurations()
    /// The stored value's size bound, the same before and after the cache.
    static let maximumBytes = 2 * 1024 * 1024
    private let lock = NSLock()
    private var entry: (data: Data, answer: Answer)?

    func result(for data: Data) -> Answer? {
        lock.lock()
        let kept = entry
        lock.unlock()
        guard let kept, kept.data == data else { return nil }
        return kept.answer
    }

    func keep(_ answer: Answer, for data: Data) {
        guard data.count <= Self.maximumBytes else { return }
        lock.lock()
        entry = (data, answer)
        lock.unlock()
    }

    /// The bytes the entry was kept for (tests).
    var keptData: Data? {
        lock.lock(); defer { lock.unlock() }
        return entry?.data
    }
}
