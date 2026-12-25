import Foundation
import SQLite3
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// MARK: - Usage history (s127)
//
// One bounded, privacy-reduced time series over the usage ledger, shared by
// the web chart, desktop Analytics view and `visualizer series`:
//
//  * the app's `~/Library/Application Support/visualizer/usage-history.json` (one entry per
//    accounting day since the ledger's first fact, broken down by tool,
//    provider, model, billing class and machine), read by the desktop view and
//    served by `/api/usage-history` to the web chart;
//  * `visualizer series` (day / week / month buckets over a bounded range,
//    optionally grouped by one dimension).
//
// Everything here reads through `UsageLedgerStore.query` — the ledger's own
// bounded, explicitly sourced aggregation — plus one bounded min/max read for
// the history's first day. Grains are never mixed silently: week-grain facts
// (legacy imports of old weeks that only exist as weekly totals) are carried as
// their OWN entries, flagged `weekOnly`, and are dropped for any (week, tool)
// that also has day facts, so a week is never counted twice.

/// Coalesces history rebuilds without dropping the last ledger change. Kept
/// pure so an import arriving during startup or cooldown is reproducible.
public struct UsageHistoryRefreshGate: Sendable {
    public enum Decision: Equatable, Sendable { case publish, wait(TimeInterval), inFlight }
    public let interval: TimeInterval
    private var lastAttemptAt: Date?
    private var inFlight = false
    private var pending = false
    public init(interval: TimeInterval) { self.interval = interval }
    public mutating func request(now: Date, force: Bool = false) -> Decision {
        pending = true
        guard !inFlight else { return .inFlight }
        if !force, let lastAttemptAt, now.timeIntervalSince(lastAttemptAt) < interval {
            return .wait(interval - now.timeIntervalSince(lastAttemptAt))
        }
        self.lastAttemptAt = now
        inFlight = true
        pending = false
        return .publish
    }
    public mutating func complete() -> Bool {
        inFlight = false
        return pending
    }
}

/// The dimensions a history entry is broken down by.
public enum UsageHistoryDimension: String, CaseIterable, Sendable {
    case tool
    case provider
    case model
    case billing
    case machine

    public var label: String {
        switch self {
        case .tool: return "Tool"
        case .provider: return "Provider"
        case .model: return "Model"
        case .billing: return "Billing class"
        case .machine: return "Machine"
        }
    }

    /// The read-only query grouping this dimension answers to.
    public init?(grouping: ReadOnlyGrouping) {
        switch grouping {
        case .harness: self = .tool
        case .provider: self = .provider
        case .model: self = .model
        case .billingClass: self = .billing
        case .machine: self = .machine
        case .day, .week, .quality, .session: return nil
        }
    }
}

/// Summed counters and money for one bucket. Money kinds stay separate — the
/// history never adds actual spend to an API-price equivalent.
public struct UsageHistoryMetrics: Equatable, Sendable {
    public var tokens: Int64 = 0
    public var input: Int64 = 0
    public var cacheRead: Int64 = 0
    public var cacheWrite: Int64 = 0
    public var output: Int64 = 0
    public var calls: Int64 = 0
    public var estimatedAPIMicros: Int64 = 0
    public var subscriptionEquivalentMicros: Int64 = 0
    public var actualAPIMicros: Int64 = 0
    public var reportedUnknownMicros: Int64 = 0
    public var facts: Int64 = 0
    public var pricingGaps: [String: Int64] = [:]
    /// Valued facts at published base rates, with unknown per-request tier.
    /// Not excluded gaps and never actual/reported spend.
    public static let apiUnpricedMetric = "apiUnpricedTokens"
    public static let apiEstimatedMetric = "apiEstimatedMicros"
    public var apiUnpricedTokens: Int64 = 0
    public var apiEstimatedMicros: Int64 = 0
    public var contextTierEstimatedFacts: Int64 = 0
    public var userPricedFacts: Int64 = 0
    public var noPriceTokens: Int64 = 0
    /// "Total at API prices": each fact's single best API-price figure —
    /// actual metered spend if it has one, else its published-rate estimate,
    /// else its subscription API-price equivalent. Summed PER FACT, so a fact
    /// carrying both an actual and an estimated amount counts once (the ledger
    /// allows one row per kind per fact, and kinds do co-occur). Source-reported
    /// amounts of unknown meaning are never in it.
    public var apiPriceMicros: Int64 = 0
    /// s127 (owner): pay-per-use API spend — money on facts whose billing
    /// class is `meteredAPI` ONLY, each fact counted once by its actual API
    /// amount if it has one, else its estimated API amount (Hermes records its
    /// own estimate for DeepSeek / Nous Portal / OpenRouter calls, never an
    /// actual). Subscription and local facts are never in it, whatever money
    /// kind they carry. The actual-only column (`actualAPIMicros`) stays as it
    /// was; this is the figure a person means by "what did the API keys cost".
    public var payPerUseMicros: Int64 = 0
    /// The part of `payPerUseMicros` that came from facts with NO actual
    /// amount — the estimated share, so a surface can say "est.".
    public var payPerUseEstimatedMicros: Int64 = 0

    /// The positional order the history file encodes a metric vector in.
    public static let order: [String] = [
        "tokens", "input", "cacheRead", "cacheWrite", "output", "calls",
        "estimatedAPIMicros", "subscriptionEquivalentMicros", "actualAPIMicros",
        "reportedUnknownMicros", "facts", "apiPriceMicros",
        // Appended, never reordered: a reader resolves each metric by NAME.
        "payPerUseMicros", "payPerUseEstimatedMicros",
    ] + UsagePricingResolution.Gap.allCases.map(\.metric) + [UsagePricingResolution.contextTierEstimateMetric, SelfHostedModels.userPriceMetric, SelfHostedModels.noPriceTokensMetric, apiUnpricedMetric, apiEstimatedMetric]

    public init() {}

    public init(aggregate: UsageLedgerAggregate) {
        let counters = aggregate.counters
        let components = [counters.inputTokens, counters.cacheReadTokens, counters.cacheWriteTokens, counters.outputTokens]
            .reduce(Int64(0)) { Self.add($0, $1 ?? 0) }
        // `total_tokens` is the ledger's own sum when every fact recorded it;
        // a group where some facts carry only components falls back to the
        // larger of the two rather than dropping either half.
        let totalCovered = (aggregate.counterCoverage["total_tokens"] ?? 0) == aggregate.factCount
        if let total = counters.totalTokens, totalCovered {
            tokens = total
        } else {
            tokens = max(counters.totalTokens ?? 0, components)
        }
        input = counters.inputTokens ?? 0
        cacheRead = counters.cacheReadTokens ?? 0
        cacheWrite = counters.cacheWriteTokens ?? 0
        output = counters.outputTokens ?? 0
        calls = counters.apiCallCount ?? 0
        estimatedAPIMicros = aggregate.money.estimatedAPI.value
        subscriptionEquivalentMicros = aggregate.money.subscriptionAPIEquivalent.value
        actualAPIMicros = aggregate.money.actualAPI.value
        reportedUnknownMicros = aggregate.money.sourceReportedUnknown.value
        facts = Int64(aggregate.factCount)
        pricingGaps = aggregate.pricingGaps.mapValues(Int64.init)
        userPricedFacts = aggregate.userPricedFacts
        noPriceTokens = aggregate.noPriceTokens
    }

    public var vector: [Int64] {
        [tokens, input, cacheRead, cacheWrite, output, calls, estimatedAPIMicros,
         subscriptionEquivalentMicros, actualAPIMicros, reportedUnknownMicros, facts, apiPriceMicros,
         payPerUseMicros, payPerUseEstimatedMicros]
            + UsagePricingResolution.Gap.allCases.map { pricingGaps[$0.rawValue] ?? 0 }
            + [contextTierEstimatedFacts, userPricedFacts, noPriceTokens, apiUnpricedTokens, apiEstimatedMicros]
    }

    public var isEmpty: Bool { facts == 0 }

    public mutating func add(_ other: UsageHistoryMetrics) {
        apiUnpricedTokens = Self.add(apiUnpricedTokens, other.apiUnpricedTokens)
        apiEstimatedMicros = Self.add(apiEstimatedMicros, other.apiEstimatedMicros)
        contextTierEstimatedFacts = Self.add(contextTierEstimatedFacts, other.contextTierEstimatedFacts)
        userPricedFacts = Self.add(userPricedFacts, other.userPricedFacts)
        noPriceTokens = Self.add(noPriceTokens, other.noPriceTokens)
        for (key, value) in other.pricingGaps { pricingGaps[key] = Self.add(pricingGaps[key] ?? 0, value) }
        tokens = Self.add(tokens, other.tokens)
        input = Self.add(input, other.input)
        cacheRead = Self.add(cacheRead, other.cacheRead)
        cacheWrite = Self.add(cacheWrite, other.cacheWrite)
        output = Self.add(output, other.output)
        calls = Self.add(calls, other.calls)
        estimatedAPIMicros = Self.add(estimatedAPIMicros, other.estimatedAPIMicros)
        subscriptionEquivalentMicros = Self.add(subscriptionEquivalentMicros, other.subscriptionEquivalentMicros)
        actualAPIMicros = Self.add(actualAPIMicros, other.actualAPIMicros)
        reportedUnknownMicros = Self.add(reportedUnknownMicros, other.reportedUnknownMicros)
        facts = Self.add(facts, other.facts)
        apiPriceMicros = Self.add(apiPriceMicros, other.apiPriceMicros)
        payPerUseMicros = Self.add(payPerUseMicros, other.payPerUseMicros)
        payPerUseEstimatedMicros = Self.add(payPerUseEstimatedMicros, other.payPerUseEstimatedMicros)
    }

    /// Saturating: a sum can never wrap into a negative number.
    static func add(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int64.max : sum
    }
}

// MARK: - Display labels

/// Display keys and labels for every dimension value. Raw ledger values are
/// normalized into families a person recognises ("openai-codex" and "openai"
/// are both OpenAI), and anything that is not a safe label folds into "Other".
public enum UsageHistoryLabels {
    public static let otherKey = "other"
    public static let otherLabel = "Other"

    public static func tool(_ raw: String) -> (key: String, label: String) {
        switch UsageHarness(rawValue: raw) ?? .unknown {
        case .claudeCode: return ("claudeCode", "Claude Code")
        case .codexCLI: return ("codexCLI", "Codex CLI")
        case .hermes: return ("hermes", "Hermes")
        case .opencode: return ("opencode", "OpenCode")
        case .antigravity: return ("antigravity", "Antigravity")
        case .unknown: return ("unknown", "Unknown tool")
        }
    }

    public static func billing(_ raw: String) -> (key: String, label: String) {
        switch BillingClass(rawValue: raw) ?? .unknown {
        case .meteredAPI: return ("meteredAPI", "Metered API")
        case .subscriptionIncluded: return ("subscriptionIncluded", "Subscription")
        case .localSelfHosted: return ("localSelfHosted", "Local / self-hosted")
        case .unknown: return ("unknown", "Unknown billing")
        }
    }

    /// Provider family. The ledger's `provider` is the route a tool reported
    /// (`openai-codex`, `zai-coding-plan`, `claude-subscription-…`), so the
    /// chart groups by the company behind it.
    public static func provider(_ raw: String, ownerMapping: OwnerHistoryMapping = .current) -> (key: String, label: String) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        func has(_ fragment: String) -> Bool { value.contains(fragment) }
        // A legacy weekly import records the TOOL as its provider for lanes
        // whose provider it never knew; that is an unknown provider, not a
        // company called "hermes".
        if value.isEmpty || value == "unknown" || value == "hermes" || value == "opencode" {
            return ("unknown", "Unknown provider")
        }
        if has("anthropic") || value.hasPrefix("claude") { return ("anthropic", "Anthropic") }
        if value.hasPrefix("openai") || value == "codex" || has("chatgpt") { return ("openai", "OpenAI") }
        if value.hasPrefix("zai") || value.hasPrefix("z-ai") || value.hasPrefix("z.ai") || has("zhipu")
            || has("bigmodel") || value.hasPrefix("glm") { return ("zai", "Z.ai") }
        if has("kimi") || has("moonshot") { return ("kimi", "Kimi") }
        if has("deepseek") { return ("deepseek", "DeepSeek") }
        if has("openrouter") { return ("openrouter", "OpenRouter") }
        if has("nous") { return ("nous", "Nous Portal") }
        if has("gemini") || has("google") { return ("google", "Google") }
        if value == "xai" || has("grok") { return ("xai", "xAI") }
        if let route = ownerMapping.routeID(for: value).flatMap({ ownerMapping.routes[$0] }) {
            return (route.historyKey, route.historyLabel)
        }
        if value == "self-hosted"
            || has("local") || has("ollama") || has("lmstudio") || has("llama.cpp") || has("vllm") {
            return ("local", "Local")
        }
        if value == "custom" { return ("custom", "Custom endpoint") }
        guard let safe = safeLabel(value) else { return (otherKey, otherLabel) }
        return (safe, safe)
    }

    /// A model id is already a label; one that could carry a path, a
    /// credential or a raw identifier folds into "Other" instead.
    public static func model(_ raw: String) -> (key: String, label: String) {
        let value = UsagePricingResolution.model(raw, provider: "", billing: .unknown, day: nil)
        if ["", "unknown", "unspecified"].contains(value.lowercased()) {
            return ("unspecified", "Model not recorded by source")
        }
        guard let safe = safeLabel(value) else {
            let key = ReadOnlyPseudonym.make("model", raw: raw)
            return (key, "Model name withheld for privacy (\(key.suffix(12)))")
        }
        return (safe, safe)
    }

    /// The label rule: short, a closed character set, no leading path
    /// characters, and clean under the read-only query service's redaction pass.
    public static func safeLabel(_ value: String) -> String? {
        guard !value.isEmpty, value.count <= 80 else { return nil }
        guard let first = value.first, first != "/", first != "~", first != "." else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-[]/+@ ")
        guard value.unicodeScalars.allSatisfy({ allowed.contains($0) }), !value.contains("//") else { return nil }
        guard ReadOnlyQueryPrivacy.valueRule(value, key: "label", exemptIdentifiers: false) == nil else { return nil }
        return value
    }
}

// MARK: - Series selection and the palette slot contract

/// One series of a dimension, in rank order.
public struct UsageHistorySeries: Equatable, Sendable {
    public let key: String
    public let label: String
    /// Index into the page's validated seven-color series palette, or nil for
    /// the neutral "Other" fold. Assigned by ENTITY (a fixed slot per known
    /// tool/provider/billing class), so a filter never repaints a survivor.
    public let slot: Int?
}

public enum UsageHistorySeriesSelection {
    /// The page's categorical palette has seven validated hues; an eighth
    /// series is never a generated hue — it folds into "Other".
    public static let paletteSlots = 7

    /// Fixed palette slots for entities the page already has an identity hue
    /// for, so a series wears its tool's color everywhere: Claude Code violet,
    /// Codex CLI copper, Hermes periwinkle, OpenCode teal.
    public static let preferredSlots: [UsageHistoryDimension: [String: Int]] = [
        .tool: ["claudeCode": 0, "codexCLI": 4, "hermes": 5, "opencode": 3, "unknown": 6],
        .provider: ["anthropic": 0, "openai": 4, "zai": 3, "kimi": 1, "deepseek": 5, "local": 6, "openrouter": 2],
        .billing: ["subscriptionIncluded": 0, "meteredAPI": 2, "localSelfHosted": 1, "unknown": 6],
        .machine: [:],
        .model: [:],
    ]

    /// Ranks `totals` (key → tokens) and keeps at most `maximum` series, the
    /// rest folding into "Other". Deterministic: tokens descending, key
    /// ascending on a tie. `labels` supplies each key's display label.
    public static func select(
        dimension: UsageHistoryDimension,
        totals: [String: Int64],
        labels: [String: String],
        maximum: Int = paletteSlots
    ) -> (series: [UsageHistorySeries], folded: Set<String>) {
        let ranked = totals.keys
            .filter { $0 != UsageHistoryLabels.otherKey }
            .sorted { lhs, rhs in
                let left = totals[lhs] ?? 0, right = totals[rhs] ?? 0
                return left != right ? left > right : lhs < rhs
            }
        let limit = dimension == .model ? ranked.count : max(0, maximum)
        let kept = Array(ranked.prefix(limit))
        var folded = Set(ranked.dropFirst(limit))
        if totals[UsageHistoryLabels.otherKey] != nil { folded.insert(UsageHistoryLabels.otherKey) }

        var slots: [String: Int] = [:]
        var used = Set<Int>()
        let preferred = preferredSlots[dimension] ?? [:]
        if maximum <= paletteSlots {
            for key in kept {
                if let slot = preferred[key], !used.contains(slot) {
                    slots[key] = slot
                    used.insert(slot)
                }
            }
            for key in kept where slots[key] == nil {
                if let free = (0..<paletteSlots).first(where: { !used.contains($0) }) {
                    slots[key] = free
                    used.insert(free)
                }
            }
        }
        var series = kept.enumerated().map { index, key in
            UsageHistorySeries(key: key, label: labels[key] ?? key,
                               slot: slots[key] ?? (dimension == .model ? index % paletteSlots : nil))
        }
        if !folded.isEmpty {
            series.append(UsageHistorySeries(key: UsageHistoryLabels.otherKey, label: UsageHistoryLabels.otherLabel, slot: nil))
        }
        return (series, folded)
    }
}

// MARK: - Collection

/// One ledger group projected onto the history's vocabulary.
public struct UsageHistoryCell: Equatable, Sendable {
    /// A day key, or a week key for a week-only cell.
    public let period: String
    public let tool: String
    /// Raw ledger values; nil for the dimension the cell's grouping omitted.
    public let provider: String?
    public let model: String?
    public let billing: String?
    /// Model cells carry their machine too since s131 (they are read one
    /// installation at a time), so the document can slice per machine.
    public var machine: String?
    public let metrics: UsageHistoryMetrics
    public let callsFullyRecorded: Bool
    public let hasLowerBound: Bool
    /// s127: the cell carries `estimated` facts — the corrected Claude Code
    /// weekly archive — so its figure is approximate, not a measurement.
    public var isApproximate: Bool = false
    /// #214: which values of folded choices the cell belongs to.
    var fold: [String?] = []
}

/// Everything read for one closed day range.
public struct UsageHistoryCollection: Equatable, Sendable {
    /// `[day, harness, provider, model]` groups, read per installation and
    /// tagged with that installation's machine (s131).
    public var dayModelCells: [UsageHistoryCell] = []
    /// `[day, harness, billing_class, machine]` groups.
    public var dayClassCells: [UsageHistoryCell] = []
    /// Week-grain facts for (week, tool) pairs with NO day facts, same two shapes.
    public var weekModelCells: [UsageHistoryCell] = []
    public var weekClassCells: [UsageHistoryCell] = []
    /// A (week, tool) whose week facts were dropped because day facts cover it.
    public var supersededWeekTools: [String] = []
    public var truncated = false

    public init() {}

    /// Adds another read of disjoint facts.
    mutating func merge(_ other: UsageHistoryCollection) {
        dayModelCells += other.dayModelCells
        dayClassCells += other.dayClassCells
        weekModelCells += other.weekModelCells
        weekClassCells += other.weekClassCells
        supersededWeekTools = Array(Set(supersededWeekTools + other.supersededWeekTools)).sorted()
        truncated = truncated || other.truncated
    }
}

public enum UsageHistoryError: Error, Equatable, Sendable {
    case invalidRange
    case privacyRefused([String])
    case overBound(Int)
    case encodingFailed
}

private extension UsageLedgerFilter {
    /// Takes over what a menu choice selects.
    mutating func apply(_ choice: UsageLedgerFilter?) {
        guard let choice else { return }
        projectID = choice.projectID; projectAssignments = choice.projectAssignments; projectGroups = choice.projectGroups
        projectMemberBreakdown = choice.projectMemberBreakdown
        model = choice.model
        profileIDs = choice.profileIDs; projectIDs = choice.projectIDs; models = choice.models
    }
}

public enum UsageHistoryCollector {
    /// Day windows are read in chunks this long; a chunk whose group count hits
    /// the ledger's 5 000-row bound is split in half until it fits.
    static let chunkDays = 60
    static let chunkWeeks = 56

    public static func collect(
        store: UsageLedgerStore,
        measurementSources: [String],
        fromDay: String,
        toDay: String,
        harness: UsageHarness? = nil,
        billing: BillingClass? = nil,
        profileID: String? = nil,
        projectFilter: UsageLedgerFilter? = nil,
        checkpoint: () throws -> Void = {}
    ) throws -> UsageHistoryCollection {
        guard let span = AccountingCalendar.dayKeyDistance(from: fromDay, to: toDay), span >= 0 else {
            throw UsageHistoryError.invalidRange
        }
        var collection = UsageHistoryCollection()
        var start = fromDay
        while true {
            try checkpoint()
            let end = min(AccountingCalendar.dayKey(start, shiftedByDays: chunkDays - 1) ?? toDay, toDay)
            try readDays(store: store, sources: measurementSources, from: start, to: end,
                         harness: harness, billing: billing, profileID: profileID, projectFilter: projectFilter, into: &collection)
            guard end < toDay, let next = AccountingCalendar.dayKey(end, shiftedByDays: 1) else { break }
            start = next
        }

        // Which (week, tool, machine) triples already have day facts: a week
        // total for the same tool ON THE SAME MACHINE would count that week
        // twice. Per machine since s129: keyed by (week, tool) alone, one Mac's
        // day facts hid the other Mac's weekly total for that week. #214: and
        // per value of a folded choice, as when each value is chosen alone.
        var dayCovered = Set<String>()
        for cell in collection.dayClassCells {
            guard let date = AccountingCalendar.date(fromDayKey: cell.period) else { continue }
            dayCovered.insert(weekCoverageMarker(week: AccountingCalendar.weekKey(for: date), tool: cell.tool,
                                                 machine: cell.machine, fold: cell.fold))
        }
        guard let fromDate = AccountingCalendar.date(fromDayKey: fromDay),
              let toDate = AccountingCalendar.date(fromDayKey: toDay) else { throw UsageHistoryError.invalidRange }
        // Only weeks that lie WHOLLY inside the range: a week fact cannot be
        // split, so a half-covered week is left out rather than overstated.
        var week = AccountingCalendar.weekKey(for: fromDate)
        if let monday = AccountingCalendar.mondayStart(forWeekKey: week),
           AccountingCalendar.dayKey(for: monday) < fromDay,
           let next = AccountingCalendar.weekKey(week, shiftedByWeeks: 1) {
            week = next
        }
        var lastWeek = AccountingCalendar.weekKey(for: toDate)
        if let nextMonday = AccountingCalendar.startOfNextWeek(forWeekKey: lastWeek),
           let sunday = AccountingCalendar.dayKey(AccountingCalendar.dayKey(for: nextMonday), shiftedByDays: -1),
           sunday > toDay,
           let previous = AccountingCalendar.weekKey(lastWeek, shiftedByWeeks: -1) {
            lastWeek = previous
        }
        var superseded = Set<String>()
        while week <= lastWeek {
            let end = min(AccountingCalendar.weekKey(week, shiftedByWeeks: chunkWeeks - 1) ?? lastWeek, lastWeek)
            try readWeeks(store: store, sources: measurementSources, from: week, to: end, harness: harness,
                          billing: billing, profileID: profileID, projectFilter: projectFilter, dayCovered: dayCovered, superseded: &superseded, into: &collection)
            guard end < lastWeek, let next = AccountingCalendar.weekKey(end, shiftedByWeeks: 1) else { break }
            week = next
        }
        collection.supersededWeekTools = superseded.sorted()
        return collection
    }

    /// s131: read per installation, like the weeks, so every model cell
    /// knows its machine and the document can show one Mac alone.
    private static func readDays(
        store: UsageLedgerStore,
        sources: [String],
        from: String,
        to: String,
        harness: UsageHarness?,
        billing: BillingClass?,
        profileID: String?,
        projectFilter: UsageLedgerFilter?,
        into collection: inout UsageHistoryCollection
    ) throws {
        var all = UsageLedgerFilter(grain: .day, periodFrom: from, periodTo: to, measurementSources: sources,
                                    harness: harness, profileID: profileID, billingClass: billing)
        all.apply(projectFilter)
        let installations = try store.query(all, grouping: [.installation], limit: UsageLedgerQueryLimits.maximumLimit)
        if installations.truncated { collection.truncated = true }
        for installation in installations.aggregates.compactMap({ $0.groupKey.first ?? nil }).sorted() {
            try readInstallationDays(store: store, sources: sources, from: from, to: to, harness: harness,
                                     billing: billing, profileID: profileID, projectFilter: projectFilter, installation: installation, into: &collection)
        }
    }

    private static func readInstallationDays(
        store: UsageLedgerStore,
        sources: [String],
        from: String,
        to: String,
        harness: UsageHarness?,
        billing: BillingClass?,
        profileID: String?,
        projectFilter: UsageLedgerFilter?,
        installation: String,
        into collection: inout UsageHistoryCollection
    ) throws {
        var filter = UsageLedgerFilter(grain: .day, periodFrom: from, periodTo: to, measurementSources: sources,
                                       harness: harness, profileID: profileID, billingClass: billing)
        filter.installationID = installation
        filter.apply(projectFilter)
        let models = try store.queryChoices(filter, grouping: [.day, .harness, .provider, .model])
        let classes = try store.queryChoices(filter, grouping: [.day, .harness, .billingClass, .machine])
        if models.truncated || classes.truncated {
            // Split the window and read each half; a single day that still
            // overflows is kept truncated and stated rather than looped on.
            if let span = AccountingCalendar.dayKeyDistance(from: from, to: to), span > 0,
               let mid = AccountingCalendar.dayKey(from, shiftedByDays: span / 2),
               let after = AccountingCalendar.dayKey(mid, shiftedByDays: 1) {
                try readInstallationDays(store: store, sources: sources, from: from, to: mid, harness: harness,
                                         billing: billing, profileID: profileID, projectFilter: projectFilter, installation: installation, into: &collection)
                try readInstallationDays(store: store, sources: sources, from: after, to: to, harness: harness,
                                         billing: billing, profileID: profileID, projectFilter: projectFilter, installation: installation, into: &collection)
                return
            }
            collection.truncated = true
        }
        let modelPrices = try apiPriceByGroup(store: store, grain: .day, from: from, to: to, sources: sources,
                                              harness: harness, billing: billing, profileID: profileID, projectFilter: projectFilter, installationID: installation,
                                              grouping: [.day, .harness, .provider, .model])
        let classPrices = try apiPriceByGroup(store: store, grain: .day, from: from, to: to, sources: sources,
                                              harness: harness, billing: billing, profileID: profileID, projectFilter: projectFilter, installationID: installation,
                                              grouping: [.day, .harness, .billingClass, .machine])
        let classCells = classes.aggregates.map { cell($0, shape: .classes, prices: classPrices) }
        // An installation belongs to exactly one machine, which its class
        // cells name.
        let machine = classCells.first?.machine
        collection.dayModelCells += models.aggregates.map {
            var projected = cell($0, shape: .model, prices: modelPrices)
            projected.machine = machine
            return projected
        }
        collection.dayClassCells += classCells
    }

    private static func readWeeks(
        store: UsageLedgerStore,
        sources: [String],
        from: String,
        to: String,
        harness: UsageHarness?,
        billing: BillingClass?,
        profileID: String?,
        projectFilter: UsageLedgerFilter?,
        dayCovered: Set<String>,
        superseded: inout Set<String>,
        into collection: inout UsageHistoryCollection
    ) throws {
        let limit = UsageLedgerQueryLimits.maximumLimit
        // Read per installation: coverage is decided per machine, and the model
        // breakdown has no room for a machine column (four groupings at most).
        // An installation belongs to exactly one machine, which its class
        // cells name.
        var all = UsageLedgerFilter(grain: .week, periodFrom: from, periodTo: to, measurementSources: sources,
                                    harness: harness, profileID: profileID, billingClass: billing)
        all.apply(projectFilter)
        let installations = try store.query(all, grouping: [.installation], limit: limit)
        if installations.truncated { collection.truncated = true }
        for installation in installations.aggregates.compactMap({ $0.groupKey.first ?? nil }).sorted() {
            var filter = all
            filter.installationID = installation
            let models = try store.queryChoices(filter, grouping: [.week, .harness, .provider, .model])
            let classes = try store.queryChoices(filter, grouping: [.week, .harness, .billingClass, .machine])
            if models.truncated || classes.truncated { collection.truncated = true }
            let modelPrices = try apiPriceByGroup(store: store, grain: .week, from: from, to: to, sources: sources,
                                                  harness: harness, billing: billing, profileID: profileID, projectFilter: projectFilter, installationID: installation,
                                                  grouping: [.week, .harness, .provider, .model])
            let classPrices = try apiPriceByGroup(store: store, grain: .week, from: from, to: to, sources: sources,
                                                  harness: harness, billing: billing, profileID: profileID, projectFilter: projectFilter, installationID: installation,
                                                  grouping: [.week, .harness, .billingClass, .machine])
            let classCells = classes.aggregates.map { cell($0, shape: .classes, prices: classPrices) }
            let machine = classCells.first?.machine
            for aggregate in models.aggregates {
                var projected = cell(aggregate, shape: .model, prices: modelPrices)
                projected.machine = machine
                if dayCovered.contains(weekCoverageMarker(week: projected.period, tool: projected.tool, machine: machine,
                                                          fold: projected.fold)) {
                    superseded.insert(weekCoverageMarker(week: projected.period, tool: projected.tool, machine: machine))
                    continue
                }
                collection.weekModelCells.append(projected)
            }
            for projected in classCells {
                if dayCovered.contains(weekCoverageMarker(week: projected.period, tool: projected.tool,
                                                          machine: projected.machine, fold: projected.fold)) { continue }
                collection.weekClassCells.append(projected)
            }
        }
        // Cells from several installations of one machine are separate cells;
        // the bucketer sums them like any other.
    }

    static func weekCoverageMarker(week: String, tool: String, machine: String?, fold: [String?] = []) -> String {
        week + "|" + tool + "|" + (machine ?? "unknown") + (fold.isEmpty ? "" : "|" + priceKey(fold))
    }

    enum Shape { case model, classes }

    static func cell(_ aggregate: UsageLedgerAggregate, shape: Shape, prices: [String: GroupPrices]) -> UsageHistoryCell {
        let key = aggregate.groupKey
        func part(_ index: Int) -> String? { index < key.count ? key[index] : nil }
        var metrics = UsageHistoryMetrics(aggregate: aggregate)
        let price = prices[priceKey(key)] ?? GroupPrices()
        metrics.apiPriceMicros = price.apiPrice
        metrics.payPerUseMicros = price.payPerUse
        metrics.payPerUseEstimatedMicros = price.payPerUseEstimated
        metrics.contextTierEstimatedFacts = price.contextTierEstimatedFacts
        metrics.apiUnpricedTokens = price.apiUnpricedTokens
        metrics.apiEstimatedMicros = price.apiEstimatedMicros
        let calls = (aggregate.counterCoverage["api_call_count"] ?? 0) == aggregate.factCount
        let lower = (aggregate.qualityCounts[.lowerBound] ?? 0) > 0
        let approximate = (aggregate.qualityCounts[.estimated] ?? 0) > 0
        switch shape {
        case .model:
            return UsageHistoryCell(period: part(0) ?? "", tool: part(1) ?? "unknown", provider: part(2) ?? "unknown",
                                    model: part(3) ?? "unknown", billing: nil, machine: nil,
                                    metrics: metrics,
                                    callsFullyRecorded: calls, hasLowerBound: lower, isApproximate: approximate,
                                    fold: Array(key.dropFirst(4)))
        case .classes:
            return UsageHistoryCell(period: part(0) ?? "", tool: part(1) ?? "unknown", provider: nil, model: nil,
                                    billing: part(2) ?? "unknown", machine: part(3) ?? "unknown",
                                    metrics: metrics,
                                    callsFullyRecorded: calls, hasLowerBound: lower, isApproximate: approximate,
                                    fold: Array(key.dropFirst(4)))
        }
    }

    static func priceKey(_ parts: [String?]) -> String {
        parts.map { $0 ?? "\u{0}" }.joined(separator: "\u{1f}")
    }

    /// The per-fact money figures of one group.
    struct GroupPrices: Equatable {
        var apiPrice: Int64 = 0
        var payPerUse: Int64 = 0
        var payPerUseEstimated: Int64 = 0
        var contextTierEstimatedFacts: Int64 = 0
        var apiUnpricedTokens: Int64 = 0
        var apiEstimatedMicros: Int64 = 0
    }

    /// "Total at API prices" per group, deduplicated PER FACT: a fact
    /// contributes its actual API amount if it has one, else its estimated API
    /// amount, else its subscription API-price equivalent — never two kinds.
    /// Alongside it, the pay-per-use spend: the same per-fact rule restricted to
    /// `meteredAPI` facts and to the two API kinds (actual, else estimated),
    /// plus the estimated share of it.
    /// Same predicates, groupings and bounds as the ledger's own `query`
    /// (static SQL fragments, every value bound), and the same group keys, so
    /// the figure joins onto the aggregate it belongs to.
    static func apiPriceByGroup(
        store: UsageLedgerStore,
        grain: UsageLedgerPeriodGrain,
        from: String,
        to: String,
        sources: [String],
        harness: UsageHarness?,
        billing: BillingClass?,
        profileID: String? = nil,
        projectFilter: UsageLedgerFilter? = nil,
        installationID: String? = nil,
        grouping: [UsageLedgerGrouping]
    ) throws -> [String: GroupPrices] {
        guard !sources.isEmpty, sources.count <= UsageLedgerQueryLimits.maximumMeasurementSources else { return [:] }
        var filter = UsageLedgerFilter(grain: grain, periodFrom: from, periodTo: to, measurementSources: sources, installationID: installationID, harness: harness, profileID: profileID, billingClass: billing)
        filter.apply(projectFilter)
        try filter.validate()
        let folded = filter.foldedDimensions
        let limit = folded.isEmpty ? UsageLedgerQueryLimits.maximumLimit : UsageLedgerQueryLimits.maximumFoldedLimit
        let grouping = grouping + folded
        let engine = UsageLedgerQueryEngine.make(store: store, filter: filter, grain: grain)
        let context = engine.withSQL(grouping: grouping), predicates = engine.predicateSQL()
        var bindings = context.bindings + predicates.bindings
        // #177 C1/C2: sums of per-fact lifted values over fold rows (the
        // pre-C1 engine: the same `UsagePricingResolution` fragments,
        // evaluated per statement).
        let projection = grouping.enumerated().map { "\(engine.expression(for: $0.element)) AS g\($0.offset)" }.joined(separator: ", ")
        let groupBy = grouping.map { engine.expression(for: $0) }.joined(separator: ", ")
        let sql = "\(context.sql)SELECT \(projection), \(engine.measure(.apiPrice)), \(engine.measure(.payPerUse)), \(engine.measure(.payPerUseEstimated)), \(engine.measure(.contextTier)), \(engine.measure(.apiUnpriced)), \(engine.measure(.apiEstimated)) "
            + "FROM \(context.source) f \(predicates.sql) "
            + "GROUP BY \(groupBy) LIMIT ?;"
        bindings.append(.int64(Int64(limit + 1)))
        var result: [String: GroupPrices] = [:]
        try store.withStatement(sql) { statement in
            try store.bindAll(statement, bindings)
            while try store.stepRow(statement) {
                var key: [String?] = []
                for index in grouping.indices { key.append(store.columnText(statement, Int32(index))) }
                let column = Int32(grouping.count)
                result[priceKey(key)] = GroupPrices(
                    apiPrice: store.columnInt64(statement, column) ?? 0,
                    payPerUse: store.columnInt64(statement, column + 1) ?? 0,
                    payPerUseEstimated: store.columnInt64(statement, column + 2) ?? 0,
                    contextTierEstimatedFacts: store.columnInt64(statement, column + 3) ?? 0,
                    apiUnpricedTokens: store.columnInt64(statement, column + 4) ?? 0,
                    apiEstimatedMicros: store.columnInt64(statement, column + 5) ?? 0
                )
            }
        }
        return result
    }

    /// The earliest and latest period keys the allowed sources hold: the
    /// history's first day. One bounded read over the period indexes; the
    /// source list is bound, never interpolated.
    public static func periodBounds(
        store: UsageLedgerStore,
        measurementSources: [String]
    ) throws -> (firstDay: String?, lastDay: String?, firstWeek: String?, lastWeek: String?) {
        guard !measurementSources.isEmpty else { throw UsageLedgerError.emptyMeasurementSourceAllowlist }
        guard measurementSources.count <= UsageLedgerQueryLimits.maximumMeasurementSources else {
            throw UsageLedgerError.tooManyMeasurementSources(measurementSources.count)
        }
        for source in measurementSources {
            try UsageLedgerFact.validateIdentifier(source, field: "measurement_source", required: true)
        }
        let placeholders = Array(repeating: "?", count: measurementSources.count).joined(separator: ", ")
        func read(_ column: String, grain: String) throws -> (String?, String?) {
            let sql = "SELECT min(\(column)), max(\(column)) FROM usage_fact WHERE period_grain = ? "
                + "AND measurement_source IN (\(placeholders));"
            return try store.withStatement(sql) { statement in
                try store.bindAll(statement, [.text(grain)] + measurementSources.map { .text($0) })
                guard try store.stepRow(statement) else { return (nil, nil) }
                return (store.columnText(statement, 0), store.columnText(statement, 1))
            }
        }
        let days = try read("day_key", grain: "day")
        let weeks = try read("week_key", grain: "week")
        return (days.0, days.1, weeks.0, weeks.1)
    }
}

// MARK: - Buckets

/// Everything one period (a day, a week-only week, a series bucket) sums to,
/// broken down by every dimension.
struct UsageHistoryBucket {
    var total = UsageHistoryMetrics()
    var parts: [UsageHistoryDimension: [String: UsageHistoryMetrics]] = [:]
    var weekOnly = false
    /// s127: per dimension, the series keys whose part here is an approximate
    /// (corrected) weekly total.
    var approximate: [UsageHistoryDimension: Set<String>] = [:]

    mutating func add(_ dimension: UsageHistoryDimension, _ key: String, _ metrics: UsageHistoryMetrics,
                      approximate isApproximate: Bool = false) {
        parts[dimension, default: [:]][key, default: UsageHistoryMetrics()].add(metrics)
        if isApproximate { approximate[dimension, default: []].insert(key) }
    }
}

/// Folds collected cells into buckets keyed by `periodFor(cell)`.
struct UsageHistoryBucketer {
    var buckets: [String: UsageHistoryBucket] = [:]
    /// s131: the same buckets for each machine alone, keyed by the machine's
    /// pseudonym, so the dashboard can show one Mac's history.
    var machineBuckets: [String: [String: UsageHistoryBucket]] = [:]
    var labels: [UsageHistoryDimension: [String: String]] = [:]
    var machineKeys: [String: String] = [:]
    let machineLabel: (String) -> String

    init(machineLabel: @escaping (String) -> String) {
        self.machineLabel = machineLabel
    }

    mutating func addModelCell(_ cell: UsageHistoryCell, period: String, weekOnly: Bool) {
        var bucket = buckets[period] ?? UsageHistoryBucket()
        bucket.weekOnly = bucket.weekOnly || weekOnly
        bucket.total.add(cell.metrics)
        let tool = UsageHistoryLabels.tool(cell.tool)
        let provider = UsageHistoryLabels.provider(cell.provider ?? "unknown")
        let model = UsageHistoryLabels.model(cell.model ?? "unknown")
        let approximate = weekOnly && cell.isApproximate
        bucket.add(.tool, tool.key, cell.metrics, approximate: approximate)
        bucket.add(.provider, provider.key, cell.metrics, approximate: approximate)
        bucket.add(.model, model.key, cell.metrics, approximate: approximate)
        labels[.tool, default: [:]][tool.key] = tool.label
        labels[.provider, default: [:]][provider.key] = provider.label
        labels[.model, default: [:]][model.key] = model.label
        buckets[period] = bucket
        if let raw = cell.machine {
            let machine = ReadOnlyPseudonym.machine(raw)
            var slice = machineBuckets[machine, default: [:]][period] ?? UsageHistoryBucket()
            slice.weekOnly = slice.weekOnly || weekOnly
            slice.total.add(cell.metrics)
            slice.add(.tool, tool.key, cell.metrics, approximate: approximate)
            slice.add(.provider, provider.key, cell.metrics, approximate: approximate)
            slice.add(.model, model.key, cell.metrics, approximate: approximate)
            machineBuckets[machine, default: [:]][period] = slice
        }
    }

    mutating func addClassCell(_ cell: UsageHistoryCell, period: String, weekOnly: Bool) {
        var bucket = buckets[period] ?? UsageHistoryBucket()
        bucket.weekOnly = bucket.weekOnly || weekOnly
        let billing = UsageHistoryLabels.billing(cell.billing ?? "unknown")
        let rawMachine = cell.machine ?? "unknown"
        let machine = ReadOnlyPseudonym.machine(rawMachine)
        machineKeys[machine] = rawMachine
        let approximate = weekOnly && cell.isApproximate
        bucket.add(.billing, billing.key, cell.metrics, approximate: approximate)
        bucket.add(.machine, machine, cell.metrics, approximate: approximate)
        labels[.billing, default: [:]][billing.key] = billing.label
        buckets[period] = bucket
        var slice = machineBuckets[machine, default: [:]][period] ?? UsageHistoryBucket()
        slice.weekOnly = slice.weekOnly || weekOnly
        slice.add(.billing, billing.key, cell.metrics, approximate: approximate)
        slice.add(.machine, machine, cell.metrics, approximate: approximate)
        machineBuckets[machine, default: [:]][period] = slice
    }

    /// Totals per dimension key over every bucket, for ranking.
    func dimensionTotals(_ dimension: UsageHistoryDimension) -> [String: Int64] {
        var totals: [String: Int64] = [:]
        for bucket in buckets.values {
            for (key, metrics) in bucket.parts[dimension] ?? [:] {
                totals[key] = UsageHistoryMetrics.add(totals[key] ?? 0, metrics.tokens)
            }
        }
        return totals
    }

    /// Machine labels: this Mac by name, the rest by rank ("Mac 2", "Mac 3").
    func machineLabels(ranked: [String]) -> [String: String] {
        var result: [String: String] = [:]
        // "Mac 2" only reads right beside a "This Mac"; with no local machine
        // among them the machines count from 1.
        let hasLocal = ranked.contains { !machineLabel(machineKeys[$0] ?? "").isEmpty }
        var ordinal = hasLocal ? 1 : 0
        for key in ranked {
            let raw = machineKeys[key] ?? ""
            let local = machineLabel(raw)
            if !local.isEmpty {
                result[key] = local
            } else {
                ordinal += 1
                result[key] = "Mac \(ordinal)"
            }
        }
        return result
    }

    /// Selects each dimension's series.
    func selectSeries(maximum: Int) -> [UsageHistoryDimension: (series: [UsageHistorySeries], folded: Set<String>)] {
        var result: [UsageHistoryDimension: (series: [UsageHistorySeries], folded: Set<String>)] = [:]
        for dimension in UsageHistoryDimension.allCases {
            let totals = dimensionTotals(dimension)
            var dimensionLabels = labels[dimension] ?? [:]
            if dimension == .machine {
                let ranked = totals.keys.sorted {
                    let left = totals[$0] ?? 0, right = totals[$1] ?? 0
                    return left != right ? left > right : $0 < $1
                }
                dimensionLabels = machineLabels(ranked: ranked)
            }
            result[dimension] = UsageHistorySeriesSelection.select(
                dimension: dimension, totals: totals, labels: dimensionLabels, maximum: maximum
            )
        }
        return result
    }
}

// MARK: - The history file

public enum UsageHistoryDocument {
    public static let didPublish = Notification.Name("visualizer.usage-history.published")
    public static let generator = "visualizer.usage-history"
    public static let schemaVersion = 1
    public static let fileName = "usage-history.json"
    /// About three years of days. An older first fact clips the history at
    /// this bound and says so (`history_clipped_at_bound`).
    public static let maximumHistoryDays = 1_100
    /// Mirrored by the dashboard server's `MAX_USAGE_HISTORY_BYTES`.
    public static let maximumBytes = 4 * 1024 * 1024

    /// Builds the history document over the whole ledger, from its first
    /// period to `now`'s accounting day. `localMachineID` is the raw ledger
    /// machine id of THIS Mac (labelled "This Mac"); every machine key in the
    /// document is a pseudonym, never the raw id. `machineNames` names the
    /// machines imported from another Mac's dropped folder (s127), keyed by
    /// raw machine id; every other machine is "Mac N". `machineSources`
    /// (#138, PR #219 round 2; `UsageLedgerMachineImport.ImportedMachines`)
    /// puts each live-imported machine's connection on its machine series as
    /// `source`, by raw machine id.
    /// Everything `build` reads, reduced to one digest: ledger facts, money,
    /// hours, installations and metadata, the preferences it consults, and the
    /// current accounting hour (the dashboard marks hours after `generatedAt`
    /// as not read yet, so an idle Mac still refreshes once an hour). Equal
    /// digests mean an identical document apart from its timestamp, so the
    /// rebuild can be skipped. Milliseconds on a real ledger.
    public static func inputFingerprint(
        store: UsageLedgerStore,
        measurementSources: [String],
        localMachineID: String?,
        now: Date,
        defaults: UserDefaults = .standard
    ) throws -> String {
        // One snapshot and a length-framed, typed stream of actual content.
        // Counts/sums/max IDs (even digest lengths) cannot identify a table:
        // equal-total replacements and permutations can change the payload.
        let ownsSnapshot = store.isAutocommitting
        if ownsSnapshot { try store.withStatement("BEGIN DEFERRED") { try store.stepToCompletion($0) } }
        defer { if ownsSnapshot { try? store.withStatement("ROLLBACK") { try store.stepToCompletion($0) } } }
        var hasher = SHA256()
        func feed(_ text: String) {
            let bytes = Data(text.utf8)
            hasher.update(data: Data("\(bytes.count):".utf8)); hasher.update(data: bytes)
        }
        let queries = [
            "SELECT * FROM usage_fact ORDER BY fact_id",
            "SELECT * FROM usage_money ORDER BY fact_id,kind",
            "SELECT * FROM usage_hour ORDER BY hour,key_id",
            "SELECT * FROM usage_hour_key ORDER BY key_id",
            "SELECT * FROM installation ORDER BY installation_id",
            "SELECT * FROM subscription_fee ORDER BY installation_id,provider,billing_period_kind,billing_period_key,provenance",
            "SELECT key,value FROM ledger_metadata WHERE key NOT LIKE 'session_attribution_stamp.%' ORDER BY key",
        ]
        for sql in queries {
            feed(sql)
            try store.withStatement(sql) { statement in
                while try store.stepRow(statement) {
                    var row = Data([0x1e])
                    for index in 0..<Int32(sqlite3_column_count(statement)) {
                        let kind = sqlite3_column_type(statement, index)
                        row.append(UInt8(kind))
                        // Numeric text conversion can round distinct REALs to
                        // the same bytes. Hash numeric storage values exactly.
                        if kind == SQLITE_INTEGER {
                            var value = sqlite3_column_int64(statement, index).bigEndian
                            row.append(contentsOf: "8:".utf8)
                            withUnsafeBytes(of: &value) { row.append(contentsOf: $0) }
                        } else if kind == SQLITE_FLOAT {
                            var bits = sqlite3_column_double(statement, index).bitPattern.bigEndian
                            row.append(contentsOf: "8:".utf8)
                            withUnsafeBytes(of: &bits) { row.append(contentsOf: $0) }
                        } else {
                            let size = Int(sqlite3_column_bytes(statement, index))
                            row.append(contentsOf: "\(size):".utf8)
                            if let bytes = sqlite3_column_blob(statement, index), size > 0 {
                                row.append(bytes.assumingMemoryBound(to: UInt8.self), count: size)
                            }
                        }
                    }
                    hasher.update(data: row)
                }
            }
        }
        // Only attribution file stamps are excluded: documents do not read them.
        feed(measurementSources.joined(separator: ","))
        feed(localMachineID ?? "")
        feed(UsageProjectAssignments.text(UsageProjectAssignments.load(defaults: defaults)))
        feed(String(decoding: (try? JSONEncoder().encode(UsageProjectPreferences().groups.mapValues { $0.sorted() })) ?? Data(), as: UTF8.self))
        feed(UsageProfileArchive.load(defaults: defaults).sorted().joined(separator: ","))
        feed((defaults.data(forKey: SelfHostedModels.defaultsKey)?.base64EncodedString()) ?? (defaults.string(forKey: SelfHostedModels.defaultsKey) ?? ""))
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = AccountingCalendar.timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour], from: now)
        feed("\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)T\(parts.hour ?? 0)")
        feed(String(UsageHistoryDocument.maximumBytes))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func build(
        store: UsageLedgerStore,
        measurementSources: [String],
        localMachineID: String?,
        machineNames: [String: String] = [:],
        machineSources: [String: String] = [:],
        now: Date,
        projectAssignments: [String: String]? = nil,
        projectGroups: [String: [String]]? = nil,
        archivedProfiles: Set<String>? = nil,
        detailByteLimit: Int = maximumBytes
    ) throws -> (document: [String: Any], json: Data) {
        let range = try historyRange(store: store, measurementSources: measurementSources, now: now)
        // #177 C1: every collect, slice and probe below folds ONE lift of the
        // history's facts (its days and the weeks they touch).
        let window = range.first.flatMap { UsageLedgerLift.Window(dayFrom: $0, dayTo: range.last) }
        return try store.withLiftedWindow(window, projectAssignments: projectAssignments, projectGroups: projectGroups) {
            try build(store: store, measurementSources: measurementSources, localMachineID: localMachineID,
                      machineNames: machineNames, machineSources: machineSources, now: now, range: range,
                      projectAssignments: projectAssignments,
                      projectGroups: projectGroups, archivedProfiles: archivedProfiles, detailByteLimit: detailByteLimit)
        }
    }

    /// The history's day range: from the first day or week fact (clipped at
    /// `maximumHistoryDays`) to `now`'s day, or a later fact's day.
    static func historyRange(
        store: UsageLedgerStore,
        measurementSources: [String],
        now: Date
    ) throws -> (first: String?, last: String, clipped: Bool) {
        let today = AccountingCalendar.dayKey(for: now)
        let bounds = try UsageHistoryCollector.periodBounds(store: store, measurementSources: measurementSources)
        var first = bounds.firstDay
        if let firstWeek = bounds.firstWeek, let monday = AccountingCalendar.mondayStart(forWeekKey: firstWeek) {
            let weekDay = AccountingCalendar.dayKey(for: monday)
            first = first.map { min($0, weekDay) } ?? weekDay
        }
        var last = today
        if let lastDay = bounds.lastDay, lastDay > last { last = lastDay }
        if let lastWeek = bounds.lastWeek, let next = AccountingCalendar.startOfNextWeek(forWeekKey: lastWeek),
           let sunday = AccountingCalendar.dayKey(AccountingCalendar.dayKey(for: next), shiftedByDays: -1), sunday > last {
            last = sunday
        }
        var clipped = false
        if let firstDay = first, let span = AccountingCalendar.dayKeyDistance(from: firstDay, to: last), span + 1 > maximumHistoryDays,
           let clippedStart = AccountingCalendar.dayKey(last, shiftedByDays: -(maximumHistoryDays - 1)) {
            first = clippedStart
            clipped = true
        }
        return (first, last, clipped)
    }

    private static func build(
        store: UsageLedgerStore,
        measurementSources: [String],
        localMachineID: String?,
        machineNames: [String: String],
        machineSources: [String: String],
        now: Date,
        range: (first: String?, last: String, clipped: Bool),
        projectAssignments: [String: String]?,
        projectGroups: [String: [String]]?,
        archivedProfiles: Set<String>?,
        detailByteLimit: Int
    ) throws -> (document: [String: Any], json: Data) {
        let archivedProfiles = archivedProfiles ?? UsageLedgerSettings.archived()
        let first = range.first, last = range.last, clipped = range.clipped
        var collection = UsageHistoryCollection()
        if let firstDay = first {
            collection = try UsageHistoryCollector.collect(
                store: store, measurementSources: measurementSources, fromDay: firstDay, toDay: last
            )
        }
        let hours = try UsageHistoryCollector.collectHours(
            store: store, measurementSources: measurementSources, days: UsageHistoryHours.days(endingAt: now)
        )
        var result = try encode(collection: collection, firstDay: first, lastDay: last, clipped: clipped,
                                localMachineID: localMachineID, machineNames: machineNames, machineSources: machineSources,
                                hours: hours,
                                hermesUnread: hermesUnread(store: store, measurementSources: measurementSources, tool: nil, lastDay: last),
                                now: now)
        let aggregate = result
        // #170: the document lists the Tool, Profile and Project choices
        // only. A choice's own history is read when it is chosen
        // (`buildFiltered`, `UsageHistoryFilterReader`), never copied here in
        // advance, so a long history keeps every choice and the publication's
        // work does not grow with the number of choices.
        let choices = try filterChoiceList(store: store, measurementSources: measurementSources, first: first, last: last,
                                           projectAssignments: projectAssignments, projectGroups: projectGroups,
                                           archivedProfiles: archivedProfiles)
        result.document["filterChoices"] = choices.document(tools: toolChoices(collection, last: last))
        if !choices.omitted.isEmpty {
            result.document["filterChoicesOmitted"] = choices.omitted
            result.document["detailNotice"] = choices.notice
        }
        let violations = ReadOnlyQueryPrivacy.scan(result.document)
        guard violations.isEmpty else { throw UsageHistoryError.privacyRefused(violations) }
        result.json = try JSONSerialization.data(withJSONObject: result.document, options: [.sortedKeys])
        guard result.json.count > min(maximumBytes, detailByteLimit) else { return result }
        // The lists add at most a few hundred kilobytes; only a history
        // already at its size bound can lose them, and then it says so.
        var fallback = aggregate.document
        fallback["filterChoices"] = [String: Any]()
        fallback["detailNotice"] = filterChoicesOverSizeNotice
        let json = try JSONSerialization.data(withJSONObject: fallback, options: [.sortedKeys])
        guard json.count <= maximumBytes else { throw UsageHistoryError.overBound(json.count) }
        return (fallback, json)
    }

    // MARK: Filter choices (#170)

    /// The most choices one menu lists. A longer list keeps the choices with
    /// the most tokens in the history and says how many it leaves out. The
    /// dashboard projection accepts arrays of up to 1,100 entries.
    public static let maximumFilterChoices = 1_000
    public static let filterChoicesOverSizeNotice = "The Tool, Profile and Project lists are left out because this history is at its 4 MB size limit. Totals include all usage."

    /// #203: how many days back each choice records the days it was used,
    /// so a menu can leave out choices with no usage in the chosen range.
    /// Covers every preset range but All time with a week to spare.
    public static let recentActivityDays = 120

    /// #203: the one choice for usage whose name the other machine does not
    /// share (its `pu2-` pseudonyms), and the one for names that cannot be
    /// shown. Their raw values hold a control character, so no real profile or
    /// project can collide with them.
    static let otherMachineFold = "\u{1}other-machine"
    static let unnamedFold = "\u{1}unnamed"
    public static let otherMachineLabel = "Other machine"
    public static let unnamedLabel = "Name not shown"

    // The same fold defines both a menu choice and the sessions behind it.
    static func profileEntry(_ id: String) -> (raw: String, label: String) {
        if PeerUsageExchange.isOpaque(id) { return (otherMachineFold, otherMachineLabel) }
        guard let label = UsageHistoryLabels.safeLabel(id) else { return (unnamedFold, unnamedLabel) }
        return (id, label)
    }

    static func isPrivateProject(_ id: String) -> Bool { id.hasPrefix("pu2-") || id == "other mac project" }

    static func projectEntry(_ id: String) -> (raw: String, label: String) {
        if isPrivateProject(id) { return (otherMachineFold, otherMachineLabel) }
        guard let label = UsageHistoryLabels.safeLabel(UsageProjectAssignments.projectLabel(id)) else { return (unnamedFold, unnamedLabel) }
        return (id, label)
    }

    struct FilterChoiceList {
        struct Item {
            /// Every raw ledger value the choice selects: one, or all of a fold.
            let raws: [String]
            let key: String
            let label: String
            var archived = false
            /// #203: days before `recentTo` with usage (0 = that day), or nil
            /// when the ledger could not say.
            var recent: [Int]?
            var raw: String { raws.first ?? "" }
        }
        var profiles: [Item] = []
        var projects: [Item] = []
        /// Choices left out per menu ("hermes", "project"); a count that
        /// could be larger is marked by `atLeast`.
        var omitted: [String: Int] = [:]
        var atLeast: Set<String> = []
        /// #203: the days the `recent` lists cover.
        var recentFrom: String?
        var recentTo: String?

        func document(tools: [(raw: String, recent: [Int]?)]) -> [String: Any] {
            func entry(_ item: Item, archived: Bool) -> [String: Any] {
                var object: [String: Any] = ["key": item.key, "label": item.label]
                if archived { object["archived"] = item.archived }
                if let recent = item.recent { object["recent"] = recent }
                return object
            }
            var document: [String: Any] = [
                "tool": tools.map { tool -> [String: Any] in
                    let label = UsageHistoryLabels.tool(tool.raw)
                    var object: [String: Any] = ["key": label.key, "label": label.label]
                    if let recent = tool.recent { object["recent"] = recent }
                    return object
                },
                // "hermes", like the old `filters`: the privacy scan refuses
                // a field named "profile". A profile is always Hermes.
                "hermes": profiles.map { entry($0, archived: true) },
                "project": projects.map { entry($0, archived: false) },
            ]
            if let recentFrom, let recentTo {
                document["recentFrom"] = recentFrom
                document["recentTo"] = recentTo
            }
            return document
        }

        /// What a person reads when a list is cut: which list, by how much,
        /// that totals still count it, and the one setting that makes room
        /// (archived profiles come last). No setting shortens the Project
        /// list, so none is named for it. At most 256 bytes: the privacy
        /// scan's bound for one text value.
        var notice: String {
            let limit = UsageHistoryDocument.maximumFilterChoices.formatted()
            func count(_ kind: String, _ noun: String) -> String? {
                guard let value = omitted[kind] else { return nil }
                return (atLeast.contains(kind) ? "at least " : "") + value.formatted() + " " + noun + (value == 1 ? "" : "s")
            }
            let projects = count("project", "project"), profiles = count("hermes", "profile")
            let lists = projects != nil && profiles != nil ? "The Project and Profile lists show"
                : projects != nil ? "The Project list shows" : "The Profile list shows"
            let missing = [projects, profiles].compactMap { $0 }.joined(separator: " and ")
            var sentences = ["\(lists) the \(limit) busiest.", "Not listed: \(missing); totals include them."]
            let remedy = "Archived profiles come last, so archiving unused ones in Settings → Projects makes room."
            if profiles != nil, (sentences + [remedy]).joined(separator: " ").utf8.count <= ReadOnlyPrivacyRules.maximumStringValueBytes {
                sentences.append(remedy)
            }
            return sentences.joined(separator: " ")
        }
    }

    /// Tokens per group over the whole history, read in chunks inside the
    /// ledger's query bounds (400 days, 64 weeks).
    private static func rankedGroups(
        store: UsageLedgerStore, measurementSources: [String], first: String, last: String,
        harness: UsageHarness?, grouping: UsageLedgerGrouping,
        projectAssignments: [String: String], projectGroups: [String: [String]], memberBreakdown: Bool = false,
        checkpoint: () throws -> Void = {}
    ) throws -> (tokens: [String: Int64], truncated: Bool) {
        var tokens: [String: Int64] = [:]
        var truncated = false
        func read(_ filter: UsageLedgerFilter) throws {
            try checkpoint()
            var filter = filter
            filter.projectAssignments = projectAssignments; filter.projectGroups = projectGroups
            filter.projectMemberBreakdown = memberBreakdown
            let result = try store.query(filter, grouping: [grouping], limit: UsageLedgerQueryLimits.maximumLimit)
            if result.truncated { truncated = true }
            for aggregate in result.aggregates {
                guard let key = aggregate.groupKey.first ?? nil, !key.isEmpty else { continue }
                tokens[key] = UsageHistoryMetrics.add(tokens[key] ?? 0, aggregate.counters.totalTokens ?? 0)
            }
        }
        var start = first
        while true {
            let end = min(AccountingCalendar.dayKey(start, shiftedByDays: UsageLedgerQueryLimits.maximumDayRange - 1) ?? last, last)
            try read(UsageLedgerFilter(grain: .day, periodFrom: start, periodTo: end, measurementSources: measurementSources, harness: harness))
            guard end < last, let next = AccountingCalendar.dayKey(end, shiftedByDays: 1) else { break }
            start = next
        }
        guard let firstDate = AccountingCalendar.date(fromDayKey: first), let lastDate = AccountingCalendar.date(fromDayKey: last) else {
            throw UsageHistoryError.invalidRange
        }
        var week = AccountingCalendar.weekKey(for: firstDate)
        let lastWeek = AccountingCalendar.weekKey(for: lastDate)
        while true {
            let end = min(AccountingCalendar.weekKey(week, shiftedByWeeks: UsageLedgerQueryLimits.maximumWeekRange - 1) ?? lastWeek, lastWeek)
            try read(UsageLedgerFilter(grain: .week, periodFrom: week, periodTo: end, measurementSources: measurementSources, harness: harness))
            guard end < lastWeek, let next = AccountingCalendar.weekKey(end, shiftedByWeeks: 1) else { break }
            week = next
        }
        return (tokens, truncated)
    }

    /// #203: for each group, the days in `from...to` with usage, as days
    /// before `to` (0 = `to`). Week-only facts count for every day of their
    /// week. Nil when the ledger cannot answer within its row bound.
    private static func recentActivity(
        store: UsageLedgerStore, measurementSources: [String], from: String, to: String,
        harness: UsageHarness?, grouping: UsageLedgerGrouping,
        projectAssignments: [String: String], projectGroups: [String: [String]], memberBreakdown: Bool = false,
        checkpoint: () throws -> Void = {}
    ) throws -> [String: Set<Int>]? {
        var days: [String: Set<Int>] = [:]
        func mark(_ key: String?, _ day: String?) {
            guard let key, !key.isEmpty, let day, let back = AccountingCalendar.dayKeyDistance(from: day, to: to),
                  back >= 0, back < recentActivityDays else { return }
            days[key, default: []].insert(back)
        }
        func filter(_ grain: UsageLedgerPeriodGrain, _ start: String, _ end: String) -> UsageLedgerFilter {
            var filter = UsageLedgerFilter(grain: grain, periodFrom: start, periodTo: end,
                                           measurementSources: measurementSources, harness: harness)
            filter.projectAssignments = projectAssignments; filter.projectGroups = projectGroups
            filter.projectMemberBreakdown = memberBreakdown
            return filter
        }
        // Halves a range whose rows pass the ledger's bound.
        func readDays(_ start: String, _ end: String) throws -> Bool {
            try checkpoint()
            let result = try store.query(filter(.day, start, end), grouping: [grouping, .day],
                                         limit: UsageLedgerQueryLimits.maximumLimit)
            if result.truncated {
                guard let span = AccountingCalendar.dayKeyDistance(from: start, to: end), span > 0,
                      let middle = AccountingCalendar.dayKey(start, shiftedByDays: span / 2),
                      let next = AccountingCalendar.dayKey(middle, shiftedByDays: 1) else { return false }
                return try readDays(start, middle) && readDays(next, end)
            }
            for aggregate in result.aggregates where aggregate.groupKey.count == 2 {
                mark(aggregate.groupKey[0], aggregate.groupKey[1])
            }
            return true
        }
        guard try readDays(from, to),
              let fromDate = AccountingCalendar.date(fromDayKey: from),
              let toDate = AccountingCalendar.date(fromDayKey: to) else { return nil }
        try checkpoint()
        let weeks = try store.query(filter(.week, AccountingCalendar.weekKey(for: fromDate), AccountingCalendar.weekKey(for: toDate)),
                                    grouping: [grouping, .week], limit: UsageLedgerQueryLimits.maximumLimit)
        guard !weeks.truncated else { return nil }
        for aggregate in weeks.aggregates where aggregate.groupKey.count == 2 {
            guard let week = aggregate.groupKey[1], let monday = AccountingCalendar.mondayStart(forWeekKey: week) else { continue }
            let first = AccountingCalendar.dayKey(for: monday)
            for day in 0..<7 { mark(aggregate.groupKey[0], AccountingCalendar.dayKey(first, shiftedByDays: day)) }
        }
        return days
    }

    /// #203: the Tool choices, most tokens first, with the recent days each
    /// was used, straight from the cells the document is built from.
    static func toolChoices(_ collection: UsageHistoryCollection, last: String) -> [(raw: String, recent: [Int]?)] {
        var tokens: [String: Int64] = [:]
        var recent: [String: Set<Int>] = [:]
        func mark(_ tool: String, _ day: String?) {
            guard let day, let back = AccountingCalendar.dayKeyDistance(from: day, to: last),
                  back >= 0, back < recentActivityDays else { return }
            recent[tool, default: []].insert(back)
        }
        for cell in collection.dayModelCells {
            tokens[cell.tool] = UsageHistoryMetrics.add(tokens[cell.tool] ?? 0, cell.metrics.tokens)
            mark(cell.tool, cell.period)
        }
        for cell in collection.weekModelCells {
            tokens[cell.tool] = UsageHistoryMetrics.add(tokens[cell.tool] ?? 0, cell.metrics.tokens)
            guard let monday = AccountingCalendar.mondayStart(forWeekKey: cell.period) else { continue }
            let first = AccountingCalendar.dayKey(for: monday)
            for day in 0..<7 { mark(cell.tool, AccountingCalendar.dayKey(first, shiftedByDays: day)) }
        }
        return tokens.keys
            .sorted { (tokens[$0] ?? 0, $1) > (tokens[$1] ?? 0, $0) }
            .map { ($0, (recent[$0] ?? []).sorted()) }
    }

    /// Every Hermes profile and every project with usage in the history,
    /// most tokens first, at most `maximumFilterChoices` each.
    ///
    /// #203: usage whose name the other machine does not share (its `pu2-`
    /// pseudonyms) is one "Other machine" choice that selects all of it, and
    /// names that cannot be shown are one "Name not shown" choice: a menu
    /// never lists an internal identifier. Each choice records the recent days
    /// it was used, so a menu can leave out what has no usage in its range.
    static func filterChoiceList(
        store: UsageLedgerStore, measurementSources: [String], first: String?, last: String,
        projectAssignments: [String: String]?, projectGroups: [String: [String]]?, archivedProfiles: Set<String>,
        limit: Int = maximumFilterChoices, checkpoint: () throws -> Void = {}
    ) throws -> FilterChoiceList {
        var list = FilterChoiceList()
        guard let first else { return list }
        let groups = projectGroups ?? UsageLedgerSettings.groups()
        let assignments = projectAssignments ?? UsageLedgerSettings.assignments()
        let recentFrom = AccountingCalendar.dayKey(last, shiftedByDays: -(recentActivityDays - 1)) ?? last
        list.recentFrom = recentFrom
        list.recentTo = last

        /// One menu entry: a raw value, or a fold of several.
        struct Entry {
            var raws: [String] = []
            var tokens: Int64 = 0
            var label: String
            var archived = true
            var recent: Set<Int>? = []
        }
        func cut(_ ids: [String], kind: String, truncated: Bool) -> [String] {
            if truncated { list.atLeast.insert(kind) }
            guard ids.count > limit || truncated else { return ids }
            let left = max(0, ids.count - limit)
            if left > 0 || truncated { list.omitted[kind] = max(left, 1) }
            return Array(ids.prefix(limit))
        }
        /// Gathers raw values into entries (a fold collects several) and
        /// returns them most tokens first, archived ones last.
        func entries(_ tokens: [String: Int64], activity: [String: Set<Int>]?,
                     entry: (String) -> (raw: String, label: String), archived: (String) -> Bool) -> [(raw: String, entry: Entry)] {
            var gathered: [String: Entry] = [:]
            for (id, count) in tokens {
                let place = entry(id)
                var item = gathered[place.raw] ?? Entry(label: place.label)
                item.raws.append(id)
                item.tokens = UsageHistoryMetrics.add(item.tokens, count)
                item.archived = item.archived && archived(id)
                if let activity, item.recent != nil { item.recent?.formUnion(activity[id] ?? []) } else { item.recent = nil }
                gathered[place.raw] = item
            }
            return gathered.map { (raw: $0.key, entry: $0.value) }.sorted { left, right in
                if left.entry.archived != right.entry.archived { return !left.entry.archived }
                return (left.entry.tokens, right.raw) > (right.entry.tokens, left.raw)
            }
        }

        // Profile IDs on other tools often mean a working directory, not a
        // Hermes profile. Never publish those as profile choices.
        try checkpoint()
        let profiles = try rankedGroups(store: store, measurementSources: measurementSources, first: first, last: last,
                                        harness: .hermes, grouping: .profile,
                                        projectAssignments: assignments, projectGroups: groups, checkpoint: checkpoint)
        let profileActivity = try recentActivity(store: store, measurementSources: measurementSources, from: recentFrom, to: last,
                                                 harness: .hermes, grouping: .profile, projectAssignments: assignments,
                                                 projectGroups: groups, checkpoint: checkpoint)
        // Archived profiles come after every other one, so archiving makes
        // room in a cut list (the notice says so).
        let isArchived = { (id: String) in archivedProfiles.contains(id.lowercased()) }
        let profileEntries = entries(profiles.tokens, activity: profileActivity, entry: profileEntry, archived: isArchived)
        let keptProfiles = Set(cut(profileEntries.map(\.raw), kind: "hermes", truncated: profiles.truncated))
        for (raw, entry) in profileEntries where keptProfiles.contains(raw) {
            list.profiles.append(.init(raws: entry.raws.sorted(), key: ReadOnlyPseudonym.make("scope", raw: raw), label: entry.label,
                                       archived: entry.archived, recent: entry.recent.map { $0.sorted() }))
        }
        // Projects as the Project filter resolves them: group names and
        // ungrouped projects, and each group's member repositories. No
        // setting shortens this list (a group only gathers Hermes profile
        // work; a repository's own sessions stay its own), so the notice
        // names no remedy for it.
        var projects: [String: Int64] = [:]
        var projectActivity: [String: Set<Int>]? = [:]
        var truncated = false
        for members in [false, true] {
            try checkpoint()
            let read = try rankedGroups(store: store, measurementSources: measurementSources, first: first, last: last,
                                        harness: nil, grouping: .project, projectAssignments: assignments,
                                        projectGroups: groups, memberBreakdown: members, checkpoint: checkpoint)
            truncated = truncated || read.truncated
            for (raw, tokens) in read.tokens where !raw.hasPrefix(UsageProjectAssignments.noProjectPrefix) {
                projects[raw.lowercased()] = max(projects[raw.lowercased()] ?? 0, tokens)
            }
            if projectActivity != nil,
               let recent = try recentActivity(store: store, measurementSources: measurementSources, from: recentFrom, to: last,
                                               harness: nil, grouping: .project, projectAssignments: assignments,
                                               projectGroups: groups, memberBreakdown: members, checkpoint: checkpoint) {
                for (raw, days) in recent { projectActivity?[raw.lowercased(), default: []].formUnion(days) }
            } else {
                projectActivity = nil
            }
        }
        // A group and one of its members in the same fold would count the
        // member twice: the group already holds it.
        let aliases = groups.isEmpty ? [:] : try store.projectAliases()
        let groupMembers = Dictionary(groups.map { ($0.key.lowercased(), Set($0.value.map { (aliases[$0.lowercased()] ?? $0).lowercased() })) },
                                      uniquingKeysWith: { $0.union($1) })
        var foldedGroups: [String: Set<String>] = [:]
        for id in projects.keys where groupMembers[id] != nil {
            foldedGroups[projectEntry(id).raw, default: []].formUnion(groupMembers[id] ?? [])
        }
        let countedProjects = projects.filter { id, _ in
            let place = projectEntry(id).raw
            return place == id || !(foldedGroups[place]?.contains(id) ?? false)
        }
        let projectEntries = entries(countedProjects, activity: projectActivity, entry: projectEntry, archived: { _ in false })
        let keptProjects = Set(cut(projectEntries.map(\.raw), kind: "project", truncated: truncated))
        for (raw, entry) in projectEntries where keptProjects.contains(raw) {
            list.projects.append(.init(raws: entry.raws.sorted(), key: ReadOnlyPseudonym.make("project", raw: raw), label: entry.label,
                                       recent: entry.recent.map { $0.sorted() }))
        }
        return list
    }

    /// #170: the history of one Tool, Profile and/or Project choice, in the
    /// same shape, day range and machine keys as the whole document, read
    /// when a person chooses it. Keys are the ones `filterChoices` lists.
    /// Nil when a key names no choice in this history. A Profile is always
    /// Hermes, so a Profile with another Tool is an empty history.
    ///
    /// #210: `model` is a model series key (`UsageHistoryLabels.model`); it
    /// selects every ledger model name that key stands for.
    public static func buildFiltered(
        store: UsageLedgerStore,
        measurementSources: [String],
        localMachineID: String?,
        machineNames: [String: String] = [:],
        machineSources: [String: String] = [:],
        now: Date,
        tool: String?,
        profile: String?,
        project: String?,
        model: String? = nil,
        projectAssignments: [String: String]? = nil,
        projectGroups: [String: [String]]? = nil,
        checkpoint: () throws -> Void = {}
    ) throws -> (document: [String: Any], json: Data)? {
        try checkpoint()
        let range = try historyRange(store: store, measurementSources: measurementSources, now: now)
        let window = range.first.flatMap { UsageLedgerLift.Window(dayFrom: $0, dayTo: range.last) }
        let groups = projectGroups ?? UsageLedgerSettings.groups()
        let assignments = projectAssignments ?? UsageLedgerSettings.assignments()
        return try store.withLiftedWindow(window, projectAssignments: assignments, projectGroups: groups) {
            () -> (document: [String: Any], json: Data)? in
            let rawTool: String?
            if let tool {
                guard let harness = UsageHarness.allCases.first(where: { UsageHistoryLabels.tool($0.rawValue).key == tool }) else { return nil }
                rawTool = harness.rawValue
            } else { rawTool = nil }
            var rawProfiles: [String]?, rawProjects: [String]?
            if profile != nil || project != nil {
                // Every choice, uncut: a key the publication listed always
                // resolves, whatever its place in the list.
                let list = try filterChoiceList(store: store, measurementSources: measurementSources, first: range.first, last: range.last,
                                                projectAssignments: assignments, projectGroups: groups, archivedProfiles: [],
                                                limit: .max, checkpoint: checkpoint)
                if let profile {
                    guard let found = list.profiles.first(where: { $0.key == profile }) else { return nil }
                    rawProfiles = found.raws
                }
                if let project {
                    guard let found = list.projects.first(where: { $0.key == project }) else { return nil }
                    rawProjects = found.raws
                }
            }
            // #210: every ledger model name the model key stands for.
            var rawModels: [String]?
            if let model {
                guard let first = range.first else { return nil }
                let raws = try modelNames(store: store, measurementSources: measurementSources, first: first, last: range.last,
                                          key: model, checkpoint: checkpoint)
                guard !raws.isEmpty else { return nil }
                rawModels = raws
            }
            var collection = UsageHistoryCollection()
            var hours: UsageHistoryHourCollection?
            let excluded = rawProfiles != nil && rawTool != nil && rawTool != UsageHarness.hermes.rawValue
            if let first = range.first, !excluded {
                // #203: a fold ("Other machine") selects each of its raw
                // values, #210: and a model key its ledger names, in one read
                // (#214). Only a repository's usage is read in shares of its
                // group, so group names are a read of their own.
                var choice = UsageLedgerFilter()
                choice.profileIDs = rawProfiles
                choice.models = rawModels
                var choices = [choice]
                if let rawProjects {
                    let named = UsageLedgerSettings.normalized(groups)
                    let isWhole = { (id: String) in named[id.lowercased()] != nil || id.hasPrefix(UsageProjectAssignments.noProjectPrefix) }
                    choices = [true, false].compactMap { whole in
                        let ids = rawProjects.filter { isWhole($0) == whole }
                        guard !ids.isEmpty else { return nil }
                        var part = choice
                        part.projectIDs = ids
                        part.projectMemberBreakdown = !whole
                        part.projectAssignments = assignments; part.projectGroups = groups
                        return part
                    }
                }
                for choice in choices {
                    collection.merge(try UsageHistoryCollector.collect(
                        store: store, measurementSources: measurementSources, fromDay: first, toDay: range.last,
                        harness: rawProfiles != nil ? .hermes : nil, projectFilter: choice, checkpoint: checkpoint))
                }
                // Existing usage_hour keys record neither profile nor project:
                // their hours cannot truthfully be given to either choice.
                if rawProfiles == nil && rawProjects == nil {
                    hours = try UsageHistoryCollector.collectHours(
                        store: store, measurementSources: measurementSources, days: UsageHistoryHours.days(endingAt: now))
                    // #210: an hour's model cells name their model; its class
                    // cells (billing, machine) do not, so a Model's hours keep
                    // only its model cells and the rest of its day stays
                    // "Hour not recorded" for those groupings.
                    if let model, var scoped = hours {
                        scoped.modelCells = scoped.modelCells.filter { UsageHistoryLabels.model($0.model ?? "unknown").key == model }
                        scoped.classCells = []
                        hours = scoped
                    }
                }
            }
            if let rawTool {
                collection.dayModelCells = collection.dayModelCells.filter { $0.tool == rawTool }
                collection.dayClassCells = collection.dayClassCells.filter { $0.tool == rawTool }
                collection.weekModelCells = collection.weekModelCells.filter { $0.tool == rawTool }
                collection.weekClassCells = collection.weekClassCells.filter { $0.tool == rawTool }
                if var scoped = hours {
                    scoped.modelCells = scoped.modelCells.filter { $0.tool == rawTool }
                    scoped.classCells = scoped.classCells.filter { $0.tool == rawTool }
                    hours = scoped
                }
            }
            return try encode(collection: collection, firstDay: range.first, lastDay: range.last, clipped: range.clipped,
                              localMachineID: localMachineID, machineNames: machineNames, machineSources: machineSources,
                              hours: hours,
                              hermesUnread: hermesUnread(store: store, measurementSources: measurementSources, tool: tool, lastDay: range.last),
                              now: now)
        }
    }

    /// #244: whether a history through `lastDay` lacks a Hermes profile's
    /// usage because that profile is not being read (`HermesLedgerStalls`).
    /// `tool` is the history's Tool choice; any other tool is unaffected.
    static func hermesUnread(store: UsageLedgerStore, measurementSources: [String], tool: String?, lastDay: String) -> Bool {
        guard tool == nil || tool == UsageHistoryLabels.tool(UsageHarness.hermes.rawValue).key else { return false }
        return !HermesLedgerStalls.affecting(
            HermesLedgerStalls.current(store: store), harness: nil,
            measurementSources: measurementSources, lastDayKey: lastDay
        ).isEmpty
    }

    /// #210: the ledger model names (the lifted model column) whose
    /// history key is `key`, over the history's days and weeks.
    static func modelNames(store: UsageLedgerStore, measurementSources: [String], first: String, last: String,
                           key: String, checkpoint: () throws -> Void = {}) throws -> [String] {
        var names = Set<String>()
        func read(_ filter: UsageLedgerFilter) throws {
            try checkpoint()
            let result = try store.query(filter, grouping: [.model], limit: UsageLedgerQueryLimits.maximumLimit)
            for aggregate in result.aggregates {
                let raw = (aggregate.groupKey.first ?? nil) ?? ""
                if UsageHistoryLabels.model(raw.isEmpty ? "unknown" : raw).key == key { names.insert(raw) }
            }
        }
        var start = first
        while true {
            let end = min(AccountingCalendar.dayKey(start, shiftedByDays: UsageLedgerQueryLimits.maximumDayRange - 1) ?? last, last)
            try read(UsageLedgerFilter(grain: .day, periodFrom: start, periodTo: end, measurementSources: measurementSources))
            guard end < last, let next = AccountingCalendar.dayKey(end, shiftedByDays: 1) else { break }
            start = next
        }
        guard let firstDate = AccountingCalendar.date(fromDayKey: first), let lastDate = AccountingCalendar.date(fromDayKey: last) else {
            throw UsageHistoryError.invalidRange
        }
        var week = AccountingCalendar.weekKey(for: firstDate)
        let lastWeek = AccountingCalendar.weekKey(for: lastDate)
        while true {
            let end = min(AccountingCalendar.weekKey(week, shiftedByWeeks: UsageLedgerQueryLimits.maximumWeekRange - 1) ?? lastWeek, lastWeek)
            try read(UsageLedgerFilter(grain: .week, periodFrom: week, periodTo: end, measurementSources: measurementSources))
            guard end < lastWeek, let next = AccountingCalendar.weekKey(end, shiftedByWeeks: 1) else { break }
            week = next
        }
        return names.sorted()
    }

    static func encode(
        collection: UsageHistoryCollection,
        firstDay: String?,
        lastDay: String,
        clipped: Bool,
        localMachineID: String?,
        machineNames: [String: String] = [:],
        machineSources: [String: String] = [:],
        hours: UsageHistoryHourCollection? = nil,
        hermesUnread: Bool = false,
        now: Date
    ) throws -> (document: [String: Any], json: Data) {
        let machineLabel: (String) -> String = { raw in
            if localMachineID != nil && raw == localMachineID { return "This Mac" }
            // #138: a live import with no name given on this Mac stored the
            // Mac's fixed wire label "Other Mac"; it is shown as the neutral
            // "Other machine". Any real name is kept; the first machine's
            // follows the Settings display-name policy ("Studio / Lab").
            return machineNames[raw].flatMap(PeerMachineNaming.importedDisplayName).map(PeerMachineNaming.displayLabel) ?? ""
        }
        var bucketer = UsageHistoryBucketer(machineLabel: machineLabel)
        for cell in collection.dayModelCells { bucketer.addModelCell(cell, period: "d:" + cell.period, weekOnly: false) }
        for cell in collection.dayClassCells { bucketer.addClassCell(cell, period: "d:" + cell.period, weekOnly: false) }
        for cell in collection.weekModelCells { bucketer.addModelCell(cell, period: "w:" + cell.period, weekOnly: true) }
        for cell in collection.weekClassCells { bucketer.addClassCell(cell, period: "w:" + cell.period, weekOnly: true) }
        let selection = bucketer.selectSeries(maximum: UsageHistorySeriesSelection.paletteSlots)

        var dimensions: [String: Any] = [:]
        var indexes: [UsageHistoryDimension: [String: Int]] = [:]
        for dimension in UsageHistoryDimension.allCases {
            let chosen = selection[dimension] ?? ([], [])
            var index: [String: Int] = [:]
            for (position, series) in chosen.series.enumerated() { index[series.key] = position }
            let otherIndex = index[UsageHistoryLabels.otherKey]
            for key in chosen.folded { if let otherIndex { index[key] = otherIndex } }
            indexes[dimension] = index
            dimensions[dimension.rawValue] = [
                "label": dimension.label,
                "series": chosen.series.map { series -> [String: Any] in
                    var object: [String: Any] = ["key": series.key, "label": series.label]
                    object["slot"] = series.slot ?? -1
                    // #138 (PR #219 round 2): which of this Mac's connections
                    // delivered the machine (`ImportedMachines.sources`), so
                    // the web page selects a machine tab's series by its
                    // connection, never by a name another machine may share.
                    // Only for machines whose import recorded one.
                    if dimension == .machine, let raw = bucketer.machineKeys[series.key], let source = machineSources[raw] {
                        object["source"] = source
                    }
                    return object
                },
            ]
        }

        func entry(_ bucket: UsageHistoryBucket) -> [String: Any] {
            var object: [String: Any] = ["total": bucket.total.vector]
            for dimension in UsageHistoryDimension.allCases {
                var merged: [Int: UsageHistoryMetrics] = [:]
                for (key, metrics) in bucket.parts[dimension] ?? [:] {
                    guard let position = indexes[dimension]?[key] else { continue }
                    merged[position, default: UsageHistoryMetrics()].add(metrics)
                }
                object[dimension.rawValue] = merged.keys.sorted().map { [Int64($0)] + merged[$0]!.vector }
            }
            return object
        }

        func periods(_ buckets: [String: UsageHistoryBucket]) -> (days: [[String: Any]], weeks: [[String: Any]]) {
            var days: [[String: Any]] = []
            var weeks: [[String: Any]] = []
            for period in buckets.keys.sorted() {
                guard let bucket = buckets[period], !bucket.total.isEmpty else { continue }
                var object = entry(bucket)
                let key = String(period.dropFirst(2))
                if period.hasPrefix("d:") {
                    object["day"] = key
                    days.append(object)
                } else {
                    object["week"] = key
                    object["weekOnly"] = true
                    // s127: which series' weekly parts are approximate (the
                    // corrected Claude Code archive), by position per dimension.
                    var approximate: [String: [Int64]] = [:]
                    for (dimension, keys) in bucket.approximate {
                        let positions = Set(keys.compactMap { indexes[dimension]?[$0] }).sorted()
                        if !positions.isEmpty { approximate[dimension.rawValue] = positions.map(Int64.init) }
                    }
                    if !approximate.isEmpty { object["approximate"] = approximate }
                    if let monday = AccountingCalendar.mondayStart(forWeekKey: key) {
                        object["start"] = AccountingCalendar.dayKey(for: monday)
                    }
                    weeks.append(object)
                }
            }
            return (days, weeks)
        }
        let (days, weeks) = periods(bucketer.buckets)
        // s131 (owner): each machine's own days and weeks, in the SAME series
        // indexes as the whole document, so choosing one Mac on the dashboard
        // shows that Mac alone. Keyed by the machine pseudonym the "machine"
        // dimension already uses. Only when there is more than one machine —
        // with one, its slice would repeat the document.
        // Round 3: the covered days hour by hour, from the hour-capable
        // sources only (`UsageHistoryHours`), in the SAME series indexes. An
        // hour's facts are also in its day, so day minus its hours is what the
        // other sources did that day.
        var hourBucketer = UsageHistoryBucketer(machineLabel: machineLabel)
        for cell in hours?.modelCells ?? [] { hourBucketer.addModelCell(cell, period: cell.period, weekOnly: false) }
        for cell in hours?.classCells ?? [] { hourBucketer.addClassCell(cell, period: cell.period, weekOnly: false) }
        func hourEntries(_ buckets: [String: UsageHistoryBucket]) -> [[String: Any]] {
            buckets.keys.sorted().compactMap { hour in
                guard let bucket = buckets[hour], !bucket.total.isEmpty else { return nil }
                var object = entry(bucket)
                object["hour"] = hour
                return object
            }
        }

        var machineSlices: [String: Any] = [:]
        if !bucketer.machineBuckets.isEmpty {
            for (machine, buckets) in bucketer.machineBuckets {
                let slice = periods(buckets)
                var object: [String: Any] = ["days": slice.days, "weeks": slice.weeks]
                if hours != nil { object["hours"] = hourEntries(hourBucketer.machineBuckets[machine] ?? [:]) }
                machineSlices[machine] = object
            }
        }

        var reasons: [String] = []
        let cells = collection.dayModelCells + collection.weekModelCells
        if cells.contains(where: { !$0.callsFullyRecorded }) { reasons.append("calls_not_recorded_by_every_source") }
        if cells.contains(where: { $0.hasLowerBound }) { reasons.append("some_measurements_are_lower_bounds") }
        if cells.contains(where: { !$0.metrics.pricingGaps.isEmpty }) { reasons.append("some_usage_has_no_price_see_pricing_gap_metrics") }
        if !weeks.isEmpty { reasons.append("some_weeks_exist_only_as_weekly_totals") }
        if weeks.contains(where: { $0["approximate"] != nil }) {
            reasons.append("some_weekly_totals_are_approximate")
        }
        if clipped { reasons.append("history_clipped_at_bound") }
        if collection.truncated || (hours?.truncated ?? false) { reasons.append("query_window_truncated") }
        // #244: a Hermes profile whose usage is not being read leaves a gap
        // from its last successful read to today; the history says so.
        if hermesUnread { reasons.append(HermesLedgerStalls.coverageReason) }
        let partial = clipped || collection.truncated || (hours?.truncated ?? false) || hermesUnread
            || cells.contains(where: { $0.hasLowerBound || !$0.metrics.pricingGaps.isEmpty })

        var document: [String: Any] = [
            "schemaVersion": schemaVersion,
            "generator": generator,
            "generatedAt": ReadOnlyQueryService.timestamp(now),
            "accountingZone": AccountingCalendar.identifier,
            "lastDay": lastDay,
            "metrics": UsageHistoryMetrics.order,
            "pricingBasis": "Estimated from local logs; stored amounts first; unknown aggregate context tiers use published base rates for API equivalence only, not spend",
            "pricing": ["digest": PricingProvenance.current.registryVersion,
                        "estimateProvenance": [UsagePricingResolution.contextTierEstimateMetric: UsagePricingResolution.contextTierEstimateExplanation]],
            "dimensions": dimensions,
            "days": days,
            "weeks": weeks,
            "coverage": ["state": partial ? "partial" : "complete", "reasons": reasons],
            "bounds": [
                "daysMaximum": maximumHistoryDays,
                "seriesMaximum": UsageHistorySeriesSelection.paletteSlots,
                "modelSeriesFolded": false,
                "bytesMaximum": maximumBytes,
            ],
        ]
        if let firstDay { document["firstDay"] = firstDay }
        if !machineSlices.isEmpty { document["machines"] = machineSlices }
        if let hours {
            var block: [String: Any] = [
                "days": hours.days,
                "tools": UsageHistoryHours.harnesses.map { harness -> [String: Any] in
                    let tool = UsageHistoryLabels.tool(harness.rawValue)
                    return ["key": tool.key, "label": tool.label]
                },
                "entries": hourEntries(hourBucketer.buckets),
            ]
            // Round 4: the hour Claude Code / Codex CLI / Hermes began to be
            // recorded by hour on this ledger ("2026-10-01T19").
            if let since = hours.recordedSinceMs, let key = UsageHistoryHours.hourKey(at: Date(timeIntervalSince1970: Double(since) / 1000)) {
                block["recordedSince"] = key
            }
            document["hours"] = block
        }

        let violations = ReadOnlyQueryPrivacy.scan(document)
        guard violations.isEmpty else { throw UsageHistoryError.privacyRefused(violations) }
        guard let json = try? JSONSerialization.data(withJSONObject: document, options: [.sortedKeys]) else {
            throw UsageHistoryError.encodingFailed
        }
        guard json.count <= maximumBytes else { throw UsageHistoryError.overBound(json.count) }
        return (document, json)
    }
}

// MARK: - The read-only query service's series

/// The bucket grain of `GET /v1/usage/series`. Month is a derived grouping of
/// day facts only; the ledger never persists a month.
public enum UsageSeriesGrain: String, CaseIterable, Sendable {
    case day
    case week
    case month

    /// The largest `last` that keeps the answer inside the 400-day range bound.
    public var maximumLast: Int {
        switch self {
        case .day: return ReadOnlyQueryLimits.maximumRangeDays
        case .week: return ReadOnlyQueryLimits.maximumRangeDays / 7
        case .month: return 13
        }
    }

    /// The bucket a day key falls in.
    public func bucket(forDay day: String) -> String? {
        switch self {
        case .day: return day
        case .week: return AccountingCalendar.date(fromDayKey: day).map(AccountingCalendar.weekKey(for:))
        case .month: return day.count >= 7 ? String(day.prefix(7)) : nil
        }
    }

    /// The bucket a week-only fact falls in. A week straddling two months is
    /// assigned to the month of its Thursday (the ISO rule); a day bucket has
    /// no place for a week total at all.
    public func bucket(forWeek week: String) -> String? {
        switch self {
        case .day: return nil
        case .week: return week
        case .month:
            guard let monday = AccountingCalendar.mondayStart(forWeekKey: week),
                  let thursday = AccountingCalendar.dayKey(AccountingCalendar.dayKey(for: monday), shiftedByDays: 3) else { return nil }
            return String(thursday.prefix(7))
        }
    }
}

public enum UsageSeriesWindow {
    public static let defaultGrain = UsageSeriesGrain.week
    public static let defaultLast = 12

    /// Resolves a request's period to a closed day range. `from`/`to` may be
    /// day keys under any grain, week keys under `week` and month keys under
    /// `month`; `last` counts whole periods ending with the current one.
    public static func resolve(
        grain: UsageSeriesGrain,
        from: String?,
        to: String?,
        last: Int?,
        now: Date
    ) throws -> (fromDay: String, toDay: String) {
        if from != nil || to != nil {
            guard let from, let to, last == nil else {
                throw ReadOnlyQueryError(invalid: last == nil ? "period_needs_from_and_to" : "period_and_last_are_exclusive")
            }
            guard let start = firstDay(of: from, grain: grain), let end = lastDay(of: to, grain: grain) else {
                throw ReadOnlyQueryError(invalid: "malformed_period_key")
            }
            try checkSpan(start, end)
            return (start, end)
        }
        let count = last ?? defaultLast
        guard count >= 1, count <= grain.maximumLast else { throw ReadOnlyQueryError(invalid: "last_over_bound") }
        let today = AccountingCalendar.dayKey(for: now)
        guard let currentBucket = grain.bucket(forDay: today),
              let end = lastDay(of: currentBucket, grain: grain) else {
            throw ReadOnlyQueryError(kind: .internalError, code: "internal_error")
        }
        let firstBucket: String?
        switch grain {
        case .day: firstBucket = AccountingCalendar.dayKey(today, shiftedByDays: -(count - 1))
        case .week: firstBucket = AccountingCalendar.weekKey(currentBucket, shiftedByWeeks: -(count - 1))
        case .month: firstBucket = AccountingCalendar.monthKey(currentBucket, shiftedByMonths: -(count - 1))
        }
        guard let firstBucket, let start = firstDay(of: firstBucket, grain: grain) else {
            throw ReadOnlyQueryError(invalid: "last_over_bound")
        }
        try checkSpan(start, end)
        return (start, end)
    }

    static func checkSpan(_ start: String, _ end: String) throws {
        guard let span = AccountingCalendar.dayKeyDistance(from: start, to: end), span >= 0 else {
            throw ReadOnlyQueryError(invalid: "period_keys_out_of_order")
        }
        guard span + 1 <= ReadOnlyQueryLimits.maximumRangeDays else {
            throw ReadOnlyQueryError(invalid: "period_range_over_bound")
        }
    }

    /// Whether a `from`/`to` value is a legal key for the grain.
    public static func isLegalKey(_ value: String, grain: UsageSeriesGrain) -> Bool {
        firstDay(of: value, grain: grain) != nil
    }

    static func firstDay(of key: String, grain: UsageSeriesGrain) -> String? {
        if AccountingCalendar.isValidDayKey(key) { return key }
        if grain == .week, let monday = AccountingCalendar.mondayStart(forWeekKey: key) {
            return AccountingCalendar.dayKey(for: monday)
        }
        if grain == .month { return AccountingCalendar.firstDayKey(ofMonthKey: key) }
        return nil
    }

    static func lastDay(of key: String, grain: UsageSeriesGrain) -> String? {
        if AccountingCalendar.isValidDayKey(key) { return key }
        if grain == .week, let next = AccountingCalendar.startOfNextWeek(forWeekKey: key) {
            return AccountingCalendar.dayKey(AccountingCalendar.dayKey(for: next), shiftedByDays: -1)
        }
        if grain == .month, let next = AccountingCalendar.startOfNextMonth(forMonthKey: key) {
            return AccountingCalendar.dayKey(AccountingCalendar.dayKey(for: next), shiftedByDays: -1)
        }
        return nil
    }

    /// Every bucket key of the grain that touches the closed day range, in order.
    public static func periods(grain: UsageSeriesGrain, fromDay: String, toDay: String) -> [String] {
        guard let days = AccountingCalendar.dayKeys(from: fromDay, to: toDay,
                                                    maximumDays: ReadOnlyQueryLimits.maximumRangeDays) else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for day in days {
            guard let bucket = grain.bucket(forDay: day), seen.insert(bucket).inserted else { continue }
            result.append(bucket)
        }
        return result
    }
}

/// Builds the body of a `GET /v1/usage/series` answer.
public enum UsageSeriesQuery {
    /// Series beyond this fold into one `other` series, so a model grouping
    /// over a long range stays bounded.
    public static let maximumSeries = 24

    public static func document(
        store: UsageLedgerStore,
        measurementSources: [String],
        grain: UsageSeriesGrain,
        fromDay: String,
        toDay: String,
        group: UsageHistoryDimension?,
        harness: UsageHarness?,
        billing: BillingClass?
    ) throws -> (body: [String: Any], matched: Bool, partialReasons: [String]) {
        let collection = try UsageHistoryCollector.collect(
            store: store, measurementSources: measurementSources, fromDay: fromDay, toDay: toDay,
            harness: harness, billing: billing
        )
        var bucketer = UsageHistoryBucketer { _ in "" }
        var weekLevel = Set<String>()
        var excludedWeekFacts = false
        for cell in collection.dayModelCells {
            if let bucket = grain.bucket(forDay: cell.period) { bucketer.addModelCell(cell, period: bucket, weekOnly: false) }
        }
        for cell in collection.dayClassCells {
            if let bucket = grain.bucket(forDay: cell.period) { bucketer.addClassCell(cell, period: bucket, weekOnly: false) }
        }
        for cell in collection.weekModelCells {
            guard let bucket = grain.bucket(forWeek: cell.period) else { excludedWeekFacts = true; continue }
            weekLevel.insert(bucket)
            bucketer.addModelCell(cell, period: bucket, weekOnly: true)
        }
        for cell in collection.weekClassCells {
            guard let bucket = grain.bucket(forWeek: cell.period) else { continue }
            bucketer.addClassCell(cell, period: bucket, weekOnly: true)
        }

        let periods = UsageSeriesWindow.periods(grain: grain, fromDay: fromDay, toDay: toDay)
        func point(_ period: String, _ metrics: UsageHistoryMetrics) -> [String: Any] {
            var object: [String: Any] = [
                "period": period,
                "factCount": metrics.facts,
                "pricingGapCounts": metrics.pricingGaps,
                "apiUnpricedTokens": metrics.apiUnpricedTokens,
                "pricingEstimateCounts": ["contextTierUnknown": metrics.contextTierEstimatedFacts, "your price": metrics.userPricedFacts],
                "selfHostedPricing": ["userPricedFacts": metrics.userPricedFacts, "noPriceTokens": metrics.noPriceTokens,
                    "label": metrics.userPricedFacts > 0 ? "your price · API equivalent / not a bill" : (metrics.noPriceTokens > 0 ? "no price · \(metrics.noPriceTokens) tokens" : "")],
                "pricingEstimateReasons": metrics.contextTierEstimatedFacts > 0 ? [UsagePricingResolution.contextTierEstimateExplanation] : [],
                "pricingGapReasons": metrics.pricingGaps.keys.sorted().compactMap { UsagePricingResolution.Gap(rawValue: $0)?.explanation },
                "tokens": [
                    "totalTokens": metrics.tokens,
                    "inputTokens": metrics.input,
                    "cacheReadTokens": metrics.cacheRead,
                    "cacheWriteTokens": metrics.cacheWrite,
                    "outputTokens": metrics.output,
                    "apiCallCount": metrics.calls,
                ],
                "moneyMicrosByKind": [
                    MoneyKind.actualAPI.rawValue: metrics.actualAPIMicros,
                    MoneyKind.estimatedAPI.rawValue: metrics.estimatedAPIMicros,
                    MoneyKind.subscriptionAPIEquivalent.rawValue: metrics.subscriptionEquivalentMicros,
                    MoneyKind.sourceReportedUnknown.rawValue: metrics.reportedUnknownMicros,
                ],
            ]
            // The headline figure: what this usage costs at API prices, each
            // fact counted once by its best single money figure.
            object["apiPriceTotalMicros"] = metrics.apiPriceMicros
            object["apiPriceTotalUSD"] = Double(metrics.apiPriceMicros) / 1_000_000
            // Pay-per-use spend (s127, additive): money on `meteredAPI` facts
            // only, each fact's actual API amount else its estimate; the
            // estimated share is stated so a reader can say "est.".
            object["payPerUseMicros"] = metrics.payPerUseMicros
            object["payPerUseUSD"] = Double(metrics.payPerUseMicros) / 1_000_000
            object["payPerUseEstimatedMicros"] = metrics.payPerUseEstimatedMicros
            if weekLevel.contains(period) { object["includesWeekLevelFacts"] = true }
            return object
        }

        let totals = periods.compactMap { period -> [String: Any]? in
            guard let bucket = bucketer.buckets[period], !bucket.total.isEmpty else { return nil }
            return point(period, bucket.total)
        }

        var series: [[String: Any]] = []
        if let group {
            let selection = bucketer.selectSeries(maximum: maximumSeries)[group] ?? ([], [])
            for entry in selection.series {
                let members: Set<String> = entry.key == UsageHistoryLabels.otherKey ? selection.folded : [entry.key]
                let points = periods.compactMap { period -> [String: Any]? in
                    guard let parts = bucketer.buckets[period]?.parts[group] else { return nil }
                    var metrics = UsageHistoryMetrics()
                    for member in members { if let value = parts[member] { metrics.add(value) } }
                    return metrics.isEmpty ? nil : point(period, metrics)
                }
                series.append(["key": entry.key, "label": entry.label, "points": points])
            }
        }

        var reasons: [String] = []
        let cells = collection.dayModelCells + collection.weekModelCells
        if cells.contains(where: { $0.hasLowerBound }) { reasons.append("some_measurements_are_lower_bounds") }
        if collection.truncated { reasons.append("query_window_truncated") }
        if cells.contains(where: { !$0.metrics.pricingGaps.isEmpty }) { reasons.append("some_usage_has_no_price_see_pricing_gap_metrics") }
        if excludedWeekFacts { reasons.append("week_level_facts_not_split_into_days") }
        // #244: the window reaches past a Hermes profile's last successful
        // read, so its totals lack that profile's later usage.
        if !HermesLedgerStalls.affecting(
            HermesLedgerStalls.current(store: store), harness: harness,
            measurementSources: measurementSources, lastDayKey: toDay
        ).isEmpty { reasons.append(HermesLedgerStalls.coverageReason) }
        var notes: [String] = []
        if !weekLevel.isEmpty { notes.append("some_periods_include_week_level_facts") }
        if cells.contains(where: { !$0.callsFullyRecorded }) { notes.append("calls_not_recorded_by_every_source") }

        var body: [String: Any] = [
            "grain": grain.rawValue,
            "pricingBasis": "Estimated from local logs; stored amounts first; unknown aggregate context tiers use published base rates for API equivalence only, not spend",
            "pricing": ["digest": PricingProvenance.current.registryVersion,
                        "estimateProvenance": [UsagePricingResolution.contextTierEstimateMetric: UsagePricingResolution.contextTierEstimateExplanation]],
            "range": ["fromDay": fromDay, "toDay": toDay],
            "periods": periods,
            "totals": totals,
            "series": series,
            "notes": notes,
            "seriesMaximum": maximumSeries,
            "modelSeriesFolded": false,
        ]
        body["groupBy"] = group.map { groupToken($0) } ?? NSNull()
        return (body, !totals.isEmpty, reasons)
    }

    /// The API's own spelling of a dimension.
    public static func groupToken(_ dimension: UsageHistoryDimension) -> String {
        switch dimension {
        case .tool: return ReadOnlyGrouping.harness.rawValue
        case .provider: return ReadOnlyGrouping.provider.rawValue
        case .model: return ReadOnlyGrouping.model.rawValue
        case .billing: return ReadOnlyGrouping.billingClass.rawValue
        case .machine: return ReadOnlyGrouping.machine.rawValue
        }
    }
}
