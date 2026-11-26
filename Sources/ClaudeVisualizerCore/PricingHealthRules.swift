import Foundation

/// Keeps the pricing registry honest without an AI or a pricing API (s125).
///
/// Two checks, both deterministic:
///
/// 1. **Unpriced models (offline).** A model the owner actually uses is only
///    "verified" when the registry carries an entry whose matcher is EXACTLY
///    that model's canonical id. Everything else is priced by a substring
///    catch-all or the fallback — which is how `claude-opus-5-5` was billed at
///    legacy Opus 4 rates and `gpt-6-sol` at GPT-5.4 rates for weeks (s125).
/// 2. **Catalogue drift.** The public models.dev catalogue — which OpenCode
///    already caches locally — is compared with the registry for the two lanes
///    the registry prices (Anthropic, OpenAI): a differing price, or a recently
///    released model with no entry, becomes a flag. The catalogue can lag or
///    carry a promotion, so a flag asks for a human/agent check; it never
///    changes a price.
public enum PricingHealthRules {
    public enum Lane: String, Sendable, Codable, CaseIterable {
        case anthropic
        case openai
    }

    public enum IssueKind: String, Sendable, Codable {
        /// A model in use has no exact registry entry.
        case unpricedModel = "unpriced_model"
        /// The catalogue lists a different price for a registry model.
        case catalogPriceMismatch = "catalog_price_mismatch"
        /// The catalogue lists a recently released model the registry lacks.
        case catalogNewModel = "catalog_new_model"
    }

    /// Input / cached-input (cache read) / output, USD per million tokens.
    public struct Price: Equatable, Sendable, Codable {
        public let input: Double
        public let cacheRead: Double?
        public let output: Double

        public init(input: Double, cacheRead: Double?, output: Double) {
            self.input = input
            self.cacheRead = cacheRead
            self.output = output
        }
    }

    public struct Issue: Equatable, Sendable, Codable, Identifiable {
        public let kind: IssueKind
        public let lane: Lane
        public let model: String
        /// The registry's price (mismatch) or the price actually applied (unpriced).
        public let registryPrice: Price?
        /// The catalogue's price (mismatch / new model).
        public let catalogPrice: Price?
        public let releaseDate: String?

        public var id: String { "\(kind.rawValue):\(lane.rawValue):\(model)" }

        public init(kind: IssueKind, lane: Lane, model: String, registryPrice: Price? = nil, catalogPrice: Price? = nil, releaseDate: String? = nil) {
            self.kind = kind
            self.lane = lane
            self.model = model
            self.registryPrice = registryPrice
            self.catalogPrice = catalogPrice
            self.releaseDate = releaseDate
        }

        /// One plain sentence for the Diagnostics page and notifications.
        public var summary: String {
            switch kind {
            case .unpricedModel:
                let applied = registryPrice.map { " — costs use a guessed \(PricingHealthRules.format($0))" } ?? ""
                return "\(model) has no verified price\(applied)."
            case .catalogPriceMismatch:
                let ours = registryPrice.map(PricingHealthRules.format) ?? "?"
                let theirs = catalogPrice.map(PricingHealthRules.format) ?? "?"
                return "\(model): Visualizer uses \(ours), the models.dev catalogue lists \(theirs) (may be a promotion)."
            case .catalogNewModel:
                let when = releaseDate.map { " (released \($0))" } ?? ""
                return "\(model) is in the models.dev catalogue\(when) but Visualizer has no price for it."
            }
        }
    }

    public static func format(_ price: Price) -> String {
        func money(_ value: Double) -> String {
            if value == value.rounded() { return "$\(Int(value))" }
            var text = String(format: "%.3f", value)
            while text.hasSuffix("0") { text.removeLast() }
            return "$" + text
        }
        return "\(money(price.input))/\(money(price.output))"
    }

    // MARK: - Canonical ids

    /// The id the registry's exact matchers are written in: lowercased, without
    /// the `claude-` / `openai/` prefix, a `[1m]` context suffix, or a trailing
    /// date snapshot (`-20251001`, `-2026-03-05`).
    public static func canonical(model: String) -> (lane: Lane, slug: String)? {
        var slug = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let bracket = slug.firstIndex(of: "[") { slug = String(slug[..<bracket]) }
        if let slash = slug.lastIndex(of: "/") { slug = String(slug[slash...].dropFirst()) }
        slug = slug.replacingOccurrences(of: #"-\d{4}-\d{2}-\d{2}$"#, with: "", options: .regularExpression)
        slug = slug.replacingOccurrences(of: #"-\d{8}$"#, with: "", options: .regularExpression)
        if slug.hasPrefix("claude-") {
            slug = String(slug.dropFirst("claude-".count))
            return slug.isEmpty ? nil : (.anthropic, slug)
        }
        if ["fable", "mythos", "opus", "sonnet", "haiku"].contains(where: { slug.hasPrefix($0) }) {
            return (.anthropic, slug)
        }
        if slug.hasPrefix("gpt-") || slug.hasPrefix("codex-") || slug.hasPrefix("o1") || slug.hasPrefix("o3") || slug.hasPrefix("o4") {
            return (.openai, slug)
        }
        return nil
    }

    private static func entries(for lane: Lane) -> [ModelPricingRegistryEntry] {
        switch lane {
        case .anthropic: return ModelPricingRegistry.claudeEntries
        case .openai: return ModelPricingRegistry.codexEntries
        }
    }

    private static func fallbackMatchers(for lane: Lane) -> [String] {
        switch lane {
        case .anthropic: return ModelPricingRegistry.claudeFallbackEntry.modelMatchers
        case .openai: return ModelPricingRegistry.codexFallbackEntry.modelMatchers
        }
    }

    /// The registry entry whose matcher IS this slug (fallback excluded).
    public static func exactEntry(lane: Lane, slug: String) -> ModelPricingRegistryEntry? {
        let fallback = fallbackMatchers(for: lane)
        return entries(for: lane).first { entry in
            entry.modelMatchers != fallback && (entry.modelMatchers.contains(slug)
                || (lane == .anthropic && entry.modelMatchers.contains("claude-" + slug)))
        }
    }

    public static func registryPrice(lane: Lane, model: String) -> Price? {
        guard let canonical = canonical(model: model), canonical.lane == lane,
              let entry = exactEntry(lane: lane, slug: canonical.slug) else { return nil }
        switch lane {
        case .anthropic:
            guard let p = entry.claudePricing else { return nil }
            return Price(input: p.inputPerMTok, cacheRead: p.cacheReadPerMTok, output: p.outputPerMTok)
        case .openai:
            guard let p = entry.codexPricing else { return nil }
            return Price(input: p.inputPerMTok, cacheRead: p.cachedInputPerMTok, output: p.outputPerMTok)
        }
    }

    // MARK: - Check 1: models in use without a verified price

    public static func unpricedIssues(observedModels: [String]) -> [Issue] {
        var seen = Set<String>()
        var issues: [Issue] = []
        for model in observedModels {
            guard let (lane, slug) = canonical(model: model), seen.insert("\(lane.rawValue):\(slug)").inserted else { continue }
            if exactEntry(lane: lane, slug: slug) != nil { continue }
            issues.append(Issue(kind: .unpricedModel, lane: lane, model: slug, registryPrice: nil))
        }
        return issues.sorted { $0.id < $1.id }
    }

    // MARK: - Check 2: catalogue drift

    public struct CatalogModel: Equatable, Sendable {
        public let lane: Lane
        public let slug: String
        public let price: Price
        public let releaseDate: String?
    }

    /// Anthropic + OpenAI chat models from a models.dev catalogue document (the
    /// same shape OpenCode caches at `~/.cache/opencode/models.json`). Tolerant:
    /// an unreadable entry is skipped, never fatal. Non-chat OpenAI models
    /// (image, audio, embeddings, …) are excluded — the registry prices chat
    /// models only.
    public static func catalogModels(modelsJSON: Data) -> [CatalogModel] {
        guard let root = (try? JSONSerialization.jsonObject(with: modelsJSON)) as? [String: Any] else { return [] }
        var result: [String: CatalogModel] = [:]
        for (providerKey, lane) in [("anthropic", Lane.anthropic), ("openai", Lane.openai)] {
            guard let provider = root[providerKey] as? [String: Any],
                  let models = provider["models"] as? [String: Any] else { continue }
            for (key, value) in models {
                guard let model = value as? [String: Any],
                      let cost = model["cost"] as? [String: Any],
                      let input = number(cost["input"]), let output = number(cost["output"]),
                      let (modelLane, slug) = canonical(model: key), modelLane == lane,
                      isChatModel(slug) else { continue }
                let entry = CatalogModel(
                    lane: lane,
                    slug: slug,
                    price: Price(input: input, cacheRead: number(cost["cache_read"]), output: output),
                    releaseDate: model["release_date"] as? String
                )
                // A dated snapshot and its alias collapse to one slug; keep the first.
                if result["\(lane.rawValue):\(slug)"] == nil { result["\(lane.rawValue):\(slug)"] = entry }
            }
        }
        return result.values.sorted { ($0.lane.rawValue, $0.slug) < ($1.lane.rawValue, $1.slug) }
    }

    private static func isChatModel(_ slug: String) -> Bool {
        let excluded = ["image", "audio", "realtime", "tts", "transcribe", "embedding", "search", "moderation", "dall-e", "whisper", "computer-use"]
        return !excluded.contains { slug.contains($0) }
    }

    private static func number(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        return nil
    }

    private static func same(_ a: Double?, _ b: Double?) -> Bool {
        guard let a, let b else { return true }  // a missing side is not a disagreement
        return abs(a - b) <= max(0.000_001, 0.005 * max(abs(a), abs(b)))
    }

    /// Price mismatches for registry models the catalogue knows (one flag per
    /// registry entry), and catalogue models released within
    /// `newModelWindowDays` that the registry has no exact entry for.
    public static func catalogIssues(
        catalog: [CatalogModel],
        now: Date,
        newModelWindowDays: Int = 90
    ) -> [Issue] {
        var issues: [Issue] = []
        let bySlug = Dictionary(catalog.map { ("\($0.lane.rawValue):\($0.slug)", $0) }, uniquingKeysWith: { first, _ in first })
        for lane in Lane.allCases {
            let fallback = fallbackMatchers(for: lane)
            for entry in entries(for: lane) where entry.modelMatchers != fallback {
                guard let match = entry.modelMatchers.lazy.compactMap({ bySlug["\(lane.rawValue):\($0)"] }).first else { continue }
                guard let ours = registryPrice(lane: lane, model: match.slug) else { continue }
                if !same(ours.input, match.price.input) || !same(ours.output, match.price.output) || !same(ours.cacheRead, match.price.cacheRead) {
                    issues.append(Issue(kind: .catalogPriceMismatch, lane: lane, model: match.slug, registryPrice: ours, catalogPrice: match.price, releaseDate: match.releaseDate))
                }
            }
        }
        let cutoff = Calendar(identifier: .gregorian).date(byAdding: .day, value: -newModelWindowDays, to: now) ?? now
        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.timeZone = TimeZone(identifier: "UTC")
        dayFormatter.dateFormat = "yyyy-MM-dd"
        for model in catalog where exactEntry(lane: model.lane, slug: model.slug) == nil {
            guard let released = model.releaseDate.flatMap({ dayFormatter.date(from: String($0.prefix(10))) }),
                  released >= cutoff else { continue }
            issues.append(Issue(kind: .catalogNewModel, lane: model.lane, model: model.slug, catalogPrice: model.price, releaseDate: model.releaseDate))
        }
        return issues.sorted { $0.id < $1.id }
    }
}
