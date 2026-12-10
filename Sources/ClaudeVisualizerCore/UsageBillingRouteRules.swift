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
        // Issue #10: Google routes are decided by their HOST (`googleHostRoute`).
        // A Google provider id alone (`google`, `gemini`, `vertex`, ...) proves
        // neither the endpoint nor a paid tier, so it is deliberately absent
        // and stays `unknown`, as it did before. Only the two stored route ids
        // below, which no tool and no earlier release ever wrote, classify to
        // themselves.
        googleAIStudioRouteID: (.meteredAPI, googleAIStudioRouteID),
        googleVertexRouteID: (.meteredAPI, googleVertexRouteID),
    ]

    /// Issue #10: the stored route id of a Gemini API-key call on Google's
    /// Gemini API host (AI Studio, Standard paid tier, priced on the `google`
    /// lane). New on purpose: a release before #10 stored the bare provider id
    /// (`gemini`, `google-ai-studio`, ...) for AI Studio AND Vertex Express
    /// calls alike, so only this id proves the AI Studio route.
    public static let googleAIStudioRouteID = "google-ai-studio-api"
    /// Issue #10: the stored route id of a call to Vertex AI's host. Metered,
    /// with no price list (Vertex rates were not verified).
    public static let googleVertexRouteID = "google-vertex-api"

    /// Hermes' Gemini API-key provider and its aliases (stock `gemini`
    /// profile). That profile refuses a free-tier key at setup, so on Google's
    /// Gemini API host it is the paid AI Studio route. The same host also
    /// serves plan sign-ins (Google AI Ultra: `google-ai-ultra`, `solstice`),
    /// which are not this route.
    static let geminiAPIKeyProviders: Set<String> = [
        "gemini", "google", "google-gemini", "google-ai-studio", googleAIStudioRouteID,
    ]
    /// Hermes' Vertex provider and its aliases.
    static let vertexProviders: Set<String> = [
        "vertex", "google-vertex", "vertex-ai", "gcp-vertex", "vertexai", googleVertexRouteID,
    ]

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
        googleAIStudioRouteID: "Google AI Studio API",
        googleVertexRouteID: "Google Vertex AI",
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
        if let route = googleHostRoute(host: host, providerID: providerID, matches: matches) { return route }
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

    /// Issue #10: Google serves its Gemini API-key path, its plan sign-ins
    /// (Google AI Ultra) and anything a custom provider points there from the
    /// SAME Gemini API host. The host proves Google; only the provider id
    /// proves which account paid. So the provider id is honoured before the
    /// host: Hermes' Gemini API-key profile is the paid AI Studio route; any
    /// other id (a plan, a custom provider, an unknown one) stays `unknown`
    /// with no price lane, never pay-per-use spend. Vertex AI's host is
    /// metered with no lane for Hermes' Vertex and Gemini (Vertex Express)
    /// profiles and custom providers; any other id stays `unknown` too.
    static func googleHostRoute(host: String, providerID: String, matches: (String) -> Bool) -> UsageBillingRoute? {
        let unproven = UsageBillingRoute(
            billingClass: .unknown,
            providerID: nonEvidenceProviders.contains(providerID) ? host : providerID,
            pricingLane: nil
        )
        if matches("generativelanguage.googleapis.com") {
            return geminiAPIKeyProviders.contains(providerID) ? make(.meteredAPI, googleAIStudioRouteID) : unproven
        }
        if matches("aiplatform.googleapis.com") || host.hasSuffix("-aiplatform.googleapis.com") {
            // Vertex AI, global or regional (`<region>-aiplatform...`).
            let known = vertexProviders.contains(providerID) || geminiAPIKeyProviders.contains(providerID)
                || nonEvidenceProviders.contains(providerID)
            return known ? make(.meteredAPI, googleVertexRouteID) : unproven
        }
        return nil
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
        case googleAIStudioRouteID: return "google"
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
/// semantics.
public enum UsageRouteMoney {
    public static func reportedKind(billingClass: BillingClass, sourceKind: MoneyKind) -> MoneyKind {
        switch billingClass {
        case .meteredAPI: return .estimatedAPI
        case .subscriptionIncluded, .localSelfHosted: return .subscriptionAPIEquivalent
        case .unknown: return sourceKind
        }
    }

    /// The kind the Visualizer's own list-price estimate takes on a route.
    public static func estimateKind(billingClass: BillingClass) -> MoneyKind {
        switch billingClass {
        case .subscriptionIncluded, .localSelfHosted: return .subscriptionAPIEquivalent
        case .meteredAPI, .unknown: return .estimatedAPI
        }
    }

    /// One money row per kind. Source amounts of a kind ADD; the Visualizer's
    /// estimate fills its kind only when no source amount already owns it (the
    /// source's own number wins). Zero and non-attachable amounts are dropped.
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
        if let estimate, byKind[estimate.kind] == nil, estimate.amount.value > 0,
           MoneyKind.factAttachableKinds.contains(estimate.kind) {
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
    public static func estimate(
        route: UsageBillingRoute,
        model: String,
        counts: UsageLedgerCounts,
        snapshot: UsageLedgerPricingSnapshot = PricingProvenance.current
    ) -> UsageLedgerMoneyAmount? {
        estimate(route: route, model: model, counts: counts, snapshot: snapshot, publishedBaseRate: false)
    }

    /// Only the read-time nominal API-equivalent projection may use this.
    /// It is not ingestion, reported spend, or evidence of a short request.
    static func publishedBaseEstimate(route: UsageBillingRoute, model: String, counts: UsageLedgerCounts) -> UsageLedgerMoneyAmount? {
        estimate(route: route, model: model, counts: counts, snapshot: PricingProvenance.current, publishedBaseRate: true)
    }

    private static func estimate(route: UsageBillingRoute, model: String, counts: UsageLedgerCounts,
                                 snapshot: UsageLedgerPricingSnapshot, publishedBaseRate: Bool) -> UsageLedgerMoneyAmount? {
        guard model != HermesLedgerDimensions.unspecifiedModel,
              let lane = pricingLane(route: route, model: model),
              let row = (snapshot.isBuildCurrentTable ? PricingProvenance.currentEntry(provider: lane, model: model) : snapshot.entry(provider: lane, model: model)) else { return nil }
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
        return UsageLedgerMoneyAmount(kind: estimateKind(billingClass: route.billingClass), amount: amount)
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
