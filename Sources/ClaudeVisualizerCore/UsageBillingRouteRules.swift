import Foundation

/// Where one measured call was billed, decided from the ROUTE it took (s127,
/// owner rules). Used by every ledger lane that knows a route — Hermes
/// (`billing_provider` + `billing_base_url`) and OpenCode (`providerID`) — so
/// one provider is classified the same way whichever tool called it.
public struct UsageBillingRoute: Equatable, Sendable {
    public let billingClass: BillingClass
    /// Stable, lowercase route id stored as the fact's `provider` (for example
    /// `nous-portal`, `self-hosted`). Budgets are keyed by it, so it never changes
    /// with a label edit; `UsageBillingRouteRules.displayName` names it.
    public let providerID: String
    /// The pricing-snapshot lane that prices a model on this route, or nil when
    /// the route has no published list price the Visualizer carries (Nous,
    /// OpenRouter and xAI report their own cost). Local routes resolve the lane
    /// from the model family instead (see `pricingLane(forModel:)`).
    public let pricingLane: String?

    public init(billingClass: BillingClass, providerID: String, pricingLane: String?) {
        self.billingClass = billingClass
        self.providerID = providerID
        self.pricingLane = pricingLane
    }
}

/// The ONE route rule (owner-confirmed, s127). The route decides the class;
/// Hermes' own `billing_mode` label never overrides it (Hermes marks some
/// DeepSeek and OpenRouter calls `subscription_included`, and both are
/// pay-per-use APIs). Only the scheme, host, port and path of a base URL are
/// read — never userinfo or a query — and the URL itself is never stored.
///
/// - Subscription: ChatGPT/Codex (`chatgpt.com`, any provider id), Anthropic
///   (`api.anthropic.com` and the Claude subscription SDK route), GLM through
///   the Z.ai CODING plan (a `/coding` path; OpenCode `zai-coding-plan`), Kimi
///   through the coding plan (`api.kimi.com/coding`; OpenCode
///   `kimi-code-plan-global`).
/// - Metered API: DeepSeek, Nous Portal, OpenRouter, xAI, OpenAI's API, Z.ai
///   and Kimi/Moonshot outside their coding plans, and any other public host.
/// - Local: a private-network host: free, but its
///   tokens are counted and priced at the equivalent API list price.
/// - Unknown: only when there is no route evidence at all.
public enum UsageBillingRouteRules {
    public static let unknownProviderID = "unknown"

    /// No machine address is compiled in. Provider identity can label a local
    /// route; all other private hosts remain generic self-hosted routes.

    /// Provider ids that carry no route evidence by themselves.
    static let nonEvidenceProviders: Set<String> = ["", "auto", "main", "custom", "default", "none", "null"]

    /// Provider-id-only rules (no usable host). A bare `kimi` is deliberately
    /// absent: without an endpoint it cannot say coding plan or API, so it
    /// stays `unknown` (its endpoint decides when there is one).
    static let providerRules: [String: (BillingClass, String)] = [
        "openai-codex": (.subscriptionIncluded, "openai-codex"),
        "codex": (.subscriptionIncluded, "openai-codex"),
        "anthropic": (.subscriptionIncluded, "anthropic"),
        "claude": (.subscriptionIncluded, "anthropic"),
        "zai-coding-plan": (.subscriptionIncluded, "zai-coding-plan"),
        "kimi-code-plan-global": (.subscriptionIncluded, "kimi-code-plan-global"),
        "kimi-coding": (.subscriptionIncluded, "kimi-code-plan-global"),
        "kimi-for-coding": (.subscriptionIncluded, "kimi-code-plan-global"),
        "deepseek": (.meteredAPI, "deepseek"),
        "nous": (.meteredAPI, "nous-portal"),
        "nous-portal": (.meteredAPI, "nous-portal"),
        "openrouter": (.meteredAPI, "openrouter"),
        "xai": (.meteredAPI, "xai"),
        "zai": (.meteredAPI, "zai"),
        "moonshot": (.meteredAPI, "moonshot"),
        "moonshotai": (.meteredAPI, "moonshot"),
        "openai": (.meteredAPI, "openai"),
        "openai-api": (.meteredAPI, "openai"),
        // The rule's own ids, so a stored route id classifies to itself.
        "self-hosted": (.localSelfHosted, "self-hosted"),
    ]

    /// Issue #10: Hermes' Gemini API-key provider and its aliases (the stock
    /// `gemini` profile). These ids are kept exactly as earlier releases
    /// stored them, so a budget saved on the route keeps matching.
    static let geminiAPIKeyProviders: Set<String> = ["gemini", "google", "google-gemini", "google-ai-studio"]

    /// Hermes' Google plan sign-ins (Google AI Ultra and the in-tree
    /// `solstice` plan). They run on Google's Gemini API host too, and are
    /// never an API-key route, whatever the endpoint path.
    static let googlePlanProviders: Set<String> = ["google-ai-ultra", "google-account", "solstice", "solstice-oauth"]

    /// Google's Gemini API host. It serves the Gemini API-key path, the
    /// OpenAI-compatible API-key path (`/openai`) and plan sign-ins.
    public static let geminiAPIHost = "generativelanguage.googleapis.com"

    /// The Google price-list lane. It answers only for an API-key call on
    /// Google's Gemini API host, and its amounts are always an API-price
    /// equivalent, never spend.
    public static let googlePricingLane = "google"

    /// Issue #10: a metered route on the Google price lane. The Visualizer's
    /// own list-price estimate there is an API-price equivalent, never
    /// pay-per-use spend: the key's tier is unknowable (a free-tier key runs on
    /// the same host), so the Visualizer never turns a list price into spend.
    /// An amount the tool itself reported keeps the meaning earlier releases
    /// gave it, so budgets saved on the route read what they read before. The
    /// route id and billing class stay as earlier releases stored them.
    public static func isEquivalentOnly(billingClass: BillingClass, pricingLane: String?) -> Bool {
        billingClass == .meteredAPI && pricingLane == googlePricingLane
    }

    /// Readable names for the stable route ids. Surfaces show these; the id is
    /// what is stored and what budgets key on.
    public static let displayNames: [String: String] = [
        "openai-codex": "ChatGPT Codex",
        "openai": "OpenAI API",
        "anthropic": "Anthropic (Claude)",
        "zai-coding-plan": "GLM coding plan",
        "zai": "Z.ai API",
        "kimi-code-plan-global": "Kimi coding plan",
        "moonshot": "Kimi API",
        "deepseek": "DeepSeek API",
        "nous-portal": "Nous Portal",
        "openrouter": "OpenRouter",
        "xai": "xAI API",
        "self-hosted": "Self-hosted",
        "unknown": "Unknown route",
    ]

    public static func displayName(providerID: String, ownerMapping: OwnerHistoryMapping = .current) -> String {
        let key = providerID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ownerMapping.routeID(for: key).flatMap { ownerMapping.routes[$0]?.displayName } ?? displayNames[key] ?? providerID
    }

    /// Classifies one route. `baseURL` may be absent (OpenCode, the Hermes
    /// session lane); `billingMode` is consulted ONLY when the route itself
    /// carries no evidence at all.
    public static func route(provider: String?, baseURL: String?, billingMode: String? = nil, ownerMapping: OwnerHistoryMapping = .current) -> UsageBillingRoute {
        let providerID = normalizedProvider(provider)
        let endpoint = endpoint(baseURL)

        if let host = endpoint?.host, !host.isEmpty {
            if let route = hostRoute(host: host, path: endpoint?.path ?? "", providerID: providerID, ownerMapping: ownerMapping) {
                return route
            }
        }
        // A non-URL base such as `claude-subscription-directsdk-experimental`
        // names the Claude subscription SDK route.
        if let label = endpoint?.opaqueLabel, label.hasPrefix("claude-subscription") {
            return make(.subscriptionIncluded, "anthropic")
        }
        if providerID.hasPrefix("claude-subscription") {
            return make(.subscriptionIncluded, "anthropic")
        }
        if let id = ownerMapping.routeID(for: providerID) { return make(.localSelfHosted, id) }
        if let rule = providerRules[providerID] {
            return make(rule.0, rule.1)
        }
        // A stored route id that is itself a host (an unknown public API the
        // rule named by its host) classifies the way that host does.
        if providerID.contains("."), !providerID.contains("/"),
           let route = hostRoute(host: providerID, path: "", providerID: "", ownerMapping: ownerMapping) {
            return route
        }
        if !nonEvidenceProviders.contains(providerID) {
            // A provider id this rule does not know: it names the route, but
            // proves no billing class.
            return UsageBillingRoute(billingClass: .unknown, providerID: providerID, pricingLane: nil)
        }
        let mode = (billingMode ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if mode == "subscription_included" {
            return UsageBillingRoute(billingClass: .subscriptionIncluded, providerID: unknownProviderID, pricingLane: nil)
        }
        return UsageBillingRoute(billingClass: .unknown, providerID: unknownProviderID, pricingLane: nil)
    }

    static func hostRoute(host: String, path: String, providerID: String, ownerMapping: OwnerHistoryMapping = .current) -> UsageBillingRoute? {
        func matches(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        let isCodingPath = path.contains("/coding")
        // Hermes records the Claude subscription SDK route as a pseudo host.
        if host.hasPrefix("claude-subscription") || providerID.hasPrefix("claude-subscription") {
            return make(.subscriptionIncluded, "anthropic")
        }
        if matches("chatgpt.com") { return make(.subscriptionIncluded, "openai-codex") }
        if matches("anthropic.com") { return make(.subscriptionIncluded, "anthropic") }
        if matches("z.ai") || matches("bigmodel.cn") {
            return isCodingPath ? make(.subscriptionIncluded, "zai-coding-plan") : make(.meteredAPI, "zai")
        }
        if matches("kimi.com") {
            return isCodingPath ? make(.subscriptionIncluded, "kimi-code-plan-global") : make(.meteredAPI, "moonshot")
        }
        if matches("moonshot.ai") || matches("moonshot.cn") { return make(.meteredAPI, "moonshot") }
        if matches("deepseek.com") { return make(.meteredAPI, "deepseek") }
        if matches("nousresearch.com") { return make(.meteredAPI, "nous-portal") }
        if matches("openrouter.ai") { return make(.meteredAPI, "openrouter") }
        if matches("x.ai") { return make(.meteredAPI, "xai") }
        if matches("openai.com") { return make(.meteredAPI, "openai") }
        if let route = googleHostRoute(host: host, path: path, providerID: providerID, matches: matches) { return route }
        if isPrivateHost(host) {
            // Explicit owner data may retain a private route identity.
            if let id = ownerMapping.routeID(for: providerID) { return make(.localSelfHosted, id) }
            return make(.localSelfHosted, "self-hosted")
        }
        // A public host this rule does not know: a KNOWN provider id still
        // names the service (a proxy in front of it); otherwise it is
        // somebody's pay-per-use API.
        if let rule = providerRules[providerID] { return make(rule.0, rule.1) }
        let id = nonEvidenceProviders.contains(providerID) ? host : providerID
        return UsageBillingRoute(billingClass: .meteredAPI, providerID: id, pricingLane: nil)
    }

    /// Issue #10: Google serves its Gemini API-key path, its OpenAI-compatible
    /// API-key path (`/openai`), its plan sign-ins (Google AI Ultra) and
    /// anything a custom provider points there from the SAME Gemini API host.
    /// The host proves Google; the provider id and the path say which profile
    /// called it.
    /// - Hermes' Gemini API-key profile, and any provider on the
    ///   OpenAI-compatible path (an API-key endpoint; a Hermes custom provider),
    ///   are billed exactly as earlier releases billed them: metered, under the
    ///   same route id (the provider id, or the host for an id that is no
    ///   evidence), so a saved budget keeps matching. They take the Google
    ///   price lane, whose amounts are an API-price equivalent only
    ///   (`isEquivalentOnly`).
    /// - A plan sign-in, and any other id on the native path (a custom or
    ///   unknown provider), stay `unknown` with no price lane.
    /// Every other Google host (Vertex AI) keeps the general public-host rule:
    /// metered, no price lane.
    static func googleHostRoute(host: String, path: String, providerID: String, matches: (String) -> Bool) -> UsageBillingRoute? {
        guard matches(geminiAPIHost) else { return nil }
        let routeID = nonEvidenceProviders.contains(providerID) ? host : providerID
        let isAPIKeyRoute = geminiAPIKeyProviders.contains(providerID)
            || (isOpenAICompatiblePath(path) && !googlePlanProviders.contains(providerID))
        guard isAPIKeyRoute else {
            return UsageBillingRoute(billingClass: .unknown, providerID: routeID, pricingLane: nil)
        }
        return UsageBillingRoute(billingClass: .meteredAPI, providerID: routeID, pricingLane: googlePricingLane)
    }

    /// Google's OpenAI-compatible Gemini endpoint (`/v1beta/openai/...`).
    static func isOpenAICompatiblePath(_ path: String) -> Bool {
        path.split(separator: "/").contains("openai")
    }

    /// A stored route id that is the Gemini API host itself. Only the endpoint
    /// path tells that host's billing paths apart, and a stored fact has no
    /// path, so such a fact is never re-classified from its route id alone.
    public static func isGeminiAPIHostRouteID(_ providerID: String) -> Bool {
        let id = normalizedProvider(providerID)
        return id == geminiAPIHost || id.hasSuffix("." + geminiAPIHost)
    }

    static func isPrivateHost(_ host: String) -> Bool {
        if host == "localhost" || host == "::1" || host.hasSuffix(".local") || host.hasSuffix(".home")
            || host.hasSuffix(".lan") || host.hasSuffix(".internal") || host.hasSuffix(".ts.net") {
            return true
        }
        // A single-label name is a LAN machine, not a public API.
        if !host.contains("."), !host.contains(":") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        switch (parts[0], parts[1]) {
        case (10, _), (127, _), (192, 168): return true
        case (172, 16...31): return true
        case (100, 64...127): return true  // Tailscale CGNAT
        default: return false
        }
    }

    static func make(_ billingClass: BillingClass, _ providerID: String) -> UsageBillingRoute {
        UsageBillingRoute(billingClass: billingClass, providerID: providerID, pricingLane: lane(forProviderID: providerID))
    }

    /// The pricing lane that carries a route's list prices.
    static func lane(forProviderID providerID: String) -> String? {
        switch providerID {
        case "openai-codex", "openai": return "openAI"
        case "anthropic": return "claude"
        case "zai-coding-plan", "zai": return "zai"
        case "kimi-code-plan-global", "moonshot": return "moonshot"
        case "deepseek": return "deepseek"
        case "xai": return "xai"
        default: return nil
        }
    }

    /// The lane a model FAMILY is priced in. Used for local inference, where the
    /// route itself has no price: self-hosted GLM usage is priced at the GLM API price.
    public static func pricingLane(forModel model: String) -> String? {
        let lowered = model.lowercased()
        if lowered.contains("qwen3.8-flash") || lowered.contains("qwen3.6-35b-a3b") { return "qwen-local-equivalent" }
        if lowered.contains("glm") { return "zai" }
        if lowered.contains("deepseek") { return "deepseek" }
        if lowered.contains("kimi") { return "moonshot" }
        if lowered.contains("gpt-") { return "openAI" }
        if lowered.contains("claude") || lowered.contains("opus") || lowered.contains("sonnet")
            || lowered.contains("fable") || lowered.contains("haiku") || lowered.contains("mythos") {
            return "claude"
        }
        return nil
    }

    static func normalizedProvider(_ raw: String?) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Opaque key material (an oversized source value the reader refused to
        // retain) is not evidence.
        if trimmed.hasPrefix(HermesLedgerDimensions.opaqueKeyMaterialPrefix) { return "" }
        return trimmed
    }

    struct Endpoint: Equatable {
        var host: String?
        var path: String
        var opaqueLabel: String?
    }

    /// Scheme/host/port/path only. Userinfo, query and fragment are never read.
    static func endpoint(_ raw: String?) -> Endpoint? {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix(HermesLedgerDimensions.opaqueKeyMaterialPrefix) else { return nil }
        var candidate = trimmed
        if !candidate.contains("://") {
            let head = candidate.split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
            guard head.contains(".") || head.contains(":") else {
                return Endpoint(host: nil, path: "", opaqueLabel: trimmed.lowercased())
            }
            candidate = "http://" + candidate
        }
        guard let components = URLComponents(string: candidate) else { return nil }
        return Endpoint(
            host: components.host?.lowercased(),
            path: components.path.lowercased(),
            opaqueLabel: nil
        )
    }
}

/// Money semantics that follow the route's billing class.
///
/// A metered route's reported amount is what that usage costs on the API
/// (`estimatedAPI`; never `actualAPI`, because no source proves a charge). A
/// subscription or local route's amount is only what the usage WOULD cost on
/// the API (`subscriptionAPIEquivalent`, never spend — the billing class says
/// whether it was subscription or local). An unknown route keeps its source
/// semantics. On a metered route on the Google price lane
/// (`UsageBillingRouteRules.isEquivalentOnly`) the Visualizer's own list-price
/// estimate is an API-price equivalent, never spend; an amount the tool
/// reported keeps the metered meaning above.
public enum UsageRouteMoney {
    public static func reportedKind(billingClass: BillingClass, sourceKind: MoneyKind) -> MoneyKind {
        switch billingClass {
        case .meteredAPI: return .estimatedAPI
        case .subscriptionIncluded, .localSelfHosted: return .subscriptionAPIEquivalent
        case .unknown: return sourceKind
        }
    }

    /// The kind the Visualizer's own list-price estimate takes on a route.
    public static func estimateKind(billingClass: BillingClass, pricingLane: String? = nil) -> MoneyKind {
        if UsageBillingRouteRules.isEquivalentOnly(billingClass: billingClass, pricingLane: pricingLane) {
            return .subscriptionAPIEquivalent
        }
        switch billingClass {
        case .subscriptionIncluded, .localSelfHosted: return .subscriptionAPIEquivalent
        case .meteredAPI, .unknown: return .estimatedAPI
        }
    }

    /// The kind of the Visualizer's own estimate on a STORED fact that carries
    /// one. A stored fact has no price lane, but a metered fact's API-price
    /// equivalent can only be the Visualizer's own (a reported amount on a
    /// metered route is always `estimatedAPI`).
    public static func storedEstimateKind(billingClass: BillingClass, money: [UsageLedgerMoneyAmount]) -> MoneyKind {
        if billingClass == .meteredAPI, money.contains(where: { $0.kind == .subscriptionAPIEquivalent }) {
            return .subscriptionAPIEquivalent
        }
        return estimateKind(billingClass: billingClass)
    }

    /// One money row per kind. Source amounts of a kind ADD; the Visualizer's
    /// estimate fills its kind only when no source amount already owns it (the
    /// source's own number wins). An API-price-equivalent estimate is also
    /// skipped when the source already reported the fact's API price (actual or
    /// estimated API): one fact carries one price (issue #10, the Google price
    /// lane). Zero and non-attachable amounts are dropped.
    public static func combine(
        source: [UsageLedgerMoneyAmount],
        estimate: UsageLedgerMoneyAmount?
    ) -> (money: [UsageLedgerMoneyAmount], estimateApplied: Bool) {
        var byKind: [MoneyKind: Int64] = [:]
        for row in source where MoneyKind.factAttachableKinds.contains(row.kind) && row.amount.value > 0 {
            let (sum, overflow) = byKind[row.kind, default: 0].addingReportingOverflow(row.amount.value)
            byKind[row.kind] = overflow ? byKind[row.kind, default: 0] : sum
        }
        var applied = false
        let sourcePriced = byKind[.actualAPI] != nil || byKind[.estimatedAPI] != nil
        if let estimate, byKind[estimate.kind] == nil, estimate.amount.value > 0,
           MoneyKind.factAttachableKinds.contains(estimate.kind),
           !(estimate.kind == .subscriptionAPIEquivalent && sourcePriced) {
            byKind[estimate.kind] = estimate.amount.value
            applied = true
        }
        let money = byKind.keys.sorted { $0.rawValue < $1.rawValue }.compactMap { kind -> UsageLedgerMoneyAmount? in
            guard let amount = byKind[kind], let micro = try? MicroUSD(amount) else { return nil }
            return UsageLedgerMoneyAmount(kind: kind, amount: micro)
        }
        return (money, applied)
    }

    /// The lane that prices `model` on `route`, or nil when no list price
    /// applies.
    public static func pricingLane(route: UsageBillingRoute, model: String) -> String? {
        if route.billingClass == .localSelfHosted { return UsageBillingRouteRules.pricingLane(forModel: model) }
        return route.pricingLane
    }

    /// A list-price estimate of `counts` for `model` on `route`, or nil when the
    /// model has no published rate here. Reasoning is never priced (it is part
    /// of output). A local route never falls back to a lane's catch-all rate:
    /// an unrecognized local model stays unpriced rather than borrowing one.
    /// `date` is the usage's day: it picks the rate of a dated change (#6).
    /// `.current` (the default) is the latest published rate.
    public static func estimate(
        route: UsageBillingRoute,
        model: String,
        counts: UsageLedgerCounts,
        snapshot: UsageLedgerPricingSnapshot = PricingProvenance.current,
        on date: UsagePricingDate = .current
    ) -> UsageLedgerMoneyAmount? {
        estimate(route: route, model: model, counts: counts, snapshot: snapshot, date: date, publishedBaseRate: false)
    }

    /// Only the read-time nominal API-equivalent projection may use this.
    /// It is not ingestion, reported spend, or evidence of a short request.
    static func publishedBaseEstimate(route: UsageBillingRoute, model: String, counts: UsageLedgerCounts,
                                      on date: UsagePricingDate = .current) -> UsageLedgerMoneyAmount? {
        estimate(route: route, model: model, counts: counts, snapshot: PricingProvenance.current, date: date, publishedBaseRate: true)
    }

    private static func estimate(route: UsageBillingRoute, model: String, counts: UsageLedgerCounts,
                                 snapshot: UsageLedgerPricingSnapshot, date: UsagePricingDate,
                                 publishedBaseRate: Bool) -> UsageLedgerMoneyAmount? {
        guard model != HermesLedgerDimensions.unspecifiedModel,
              let lane = pricingLane(route: route, model: model),
              let row = (snapshot.isBuildCurrentTable ? PricingProvenance.currentEntry(provider: lane, model: model, on: date)
                : snapshot.entry(provider: lane, model: model, on: date)) else { return nil }
        if lane == "openAI", ModelPricingRegistry.knownCodexPricing(forModel: model) == nil { return nil }
        if (lane == "openAI" || route.billingClass == .localSelfHosted),
           row.entryID == PricingProvenance.fallbackEntryID(provider: lane) {
            return nil
        }
        // Counts are already disjoint. Cache reads/writes contribute to the
        // prompt tier; never subtract them from input a second time.
        let long = !publishedBaseRate && usesLongContext(row: row, counts: counts)
        guard publishedBaseRate || !requestTierMissing(row: row, counts: counts) else { return nil }
        let inputMultiplier = long ? (row.longContextInputMultiplierMicroUnits ?? PricingProvenance.multiplierOneMicroUnits)
            : PricingProvenance.multiplierOneMicroUnits
        let outputMultiplier = long ? (row.longContextOutputMultiplierMicroUnits ?? PricingProvenance.multiplierOneMicroUnits)
            : PricingProvenance.multiplierOneMicroUnits
        // Scale rates exactly BEFORE the one fact-boundary rounding. An
        // unrepresentable rate or overflow fails closed, never through Double.
        func scaled(_ rate: MicroUSDRatePerMillionTokens, _ multiplier: Int64) -> MicroUSDRatePerMillionTokens? {
            let (product, overflow) = rate.microUSDPerMillionTokens.multipliedReportingOverflow(by: multiplier)
            guard !overflow, product % PricingProvenance.multiplierOneMicroUnits == 0 else { return nil }
            return try? MicroUSDRatePerMillionTokens(microUSDPerMillionTokens: product / PricingProvenance.multiplierOneMicroUnits)
        }
        var components: [UsageLedgerMoneyMath.Component] = []
        if let tokens = counts.inputTokens, tokens > 0 {
            guard let rate = scaled(row.inputRate, inputMultiplier) else { return nil }
            components.append((tokens: tokens, rate: rate))
        }
        if let tokens = counts.outputTokens, tokens > 0 {
            guard let rate = scaled(row.outputRate, outputMultiplier) else { return nil }
            components.append((tokens: tokens, rate: rate))
        }
        if let tokens = counts.cacheReadTokens, tokens > 0 {
            guard let rate = row.cacheReadRate else { return nil }
            guard let rate = scaled(rate, inputMultiplier) else { return nil }
            components.append((tokens: tokens, rate: rate))
        }
        if let rate = row.cacheWriteRate, let tokens = counts.cacheWriteTokens, tokens > 0 {
            guard let rate = scaled(rate, inputMultiplier) else { return nil }
            components.append((tokens: tokens, rate: rate))
        }
        guard !components.isEmpty,
              let amount = try? UsageLedgerMoneyMath.amount(components: components),
              amount.value > 0 else { return nil }
        return UsageLedgerMoneyAmount(kind: estimateKind(billingClass: route.billingClass, pricingLane: route.pricingLane), amount: amount)
    }

    static func usesLongContext(row: UsageLedgerPricingRow, counts: UsageLedgerCounts) -> Bool {
        guard let threshold = row.longContextThresholdTokens else { return false }
        let prompt = [counts.inputTokens, counts.cacheReadTokens, counts.cacheWriteTokens].compactMap { $0 }
            .reduce(Int64(0)) { UsageHistoryMetrics.add($0, $1) }
        // xAI's stored threshold is 199,999, preserving its >=200,000 rule.
        return prompt > threshold
    }

    static func requestTierMissing(row: UsageLedgerPricingRow, counts: UsageLedgerCounts) -> Bool {
        usesLongContext(row: row, counts: counts) && counts.apiCallCount != 1
    }
}
