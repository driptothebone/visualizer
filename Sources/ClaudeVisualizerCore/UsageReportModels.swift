#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

// MARK: - Periods

/// The three completed-period grains Plan 8 reports on. All three derive from
/// `AccountingCalendar`, using the zone recorded by the ledger.
public enum UsageReportGrain: String, CaseIterable, Sendable, Codable {
    case day
    case week
    case month

    /// Archive directory component. A month NEVER enters `weekly-reports/`.
    public var directoryComponent: String { rawValue }

    public var displayName: String {
        switch self {
        case .day: return "Day"
        case .week: return "Week"
        case .month: return "Month"
        }
    }

    /// The ledger grain a query for this report grain must use: always DAY.
    /// A calendar month is derived from its OWN days, so it can never borrow a
    /// week bucket that straddles its boundary. A week is derived from its seven
    /// days too (s127): the live importers (Hermes, OpenCode) write day facts
    /// only — week buckets come solely from the never-wired legacy importer —
    /// so querying week buckets left every live Week report empty. An ISO week
    /// nests exactly in accounting-zone days, so nothing is lost or doubled.
    public var ledgerGrain: UsageLedgerPeriodGrain {
        .day
    }
}

/// Completed periods are distinct from the live, still-filling one.
public enum UsageReportPeriodStatus: String, Sendable, Equatable, Codable {
    case completed
    case live
}

public enum UsageReportError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidPeriodKey(grain: String, key: String)
    case periodOutOfRange(grain: String, key: String)
    case emptyMeasurementSources
    case tooManyMeasurementSources(Int)
    case unboundedReport(String)
    case archiveRejectedIncomplete(currentDigest: String)
    case archiveUnreadable(period: String, reason: String)

    public var description: String {
        switch self {
        case let .invalidPeriodKey(grain, key): return "invalid \(grain) period key '\(key)'"
        case let .periodOutOfRange(grain, key): return "\(grain) period '\(key)' is outside the accounting window"
        case .emptyMeasurementSources: return "a report query must name its measurement sources"
        case let .tooManyMeasurementSources(count): return "too many measurement sources (\(count))"
        case let .unboundedReport(reason): return "report is not bounded: \(reason)"
        case let .archiveRejectedIncomplete(digest):
            return "a partial report may not replace the complete sealed report (\(digest))"
        case let .archiveUnreadable(period, reason): return "archive entry \(period) is unreadable: \(reason)"
        }
    }
}

/// One closed accounting period, addressed by its own key.
public struct UsageReportPeriod: Sendable, Equatable, Hashable, Codable {
    public let grain: UsageReportGrain
    public let key: String

    public init(grain: UsageReportGrain, key: String) throws {
        try Self.validate(grain: grain, key: key)
        self.grain = grain
        self.key = key
    }

    public static func day(_ key: String) throws -> UsageReportPeriod {
        try UsageReportPeriod(grain: .day, key: key)
    }

    public static func week(_ key: String) throws -> UsageReportPeriod {
        try UsageReportPeriod(grain: .week, key: key)
    }

    public static func month(_ key: String) throws -> UsageReportPeriod {
        try UsageReportPeriod(grain: .month, key: key)
    }

    /// The period containing an instant.
    public static func containing(_ date: Date, grain: UsageReportGrain) -> UsageReportPeriod? {
        let key: String
        switch grain {
        case .day: key = AccountingCalendar.dayKey(for: date)
        case .week: key = AccountingCalendar.weekKey(for: date)
        case .month: key = AccountingCalendar.monthKey(for: date)
        }
        return try? UsageReportPeriod(grain: grain, key: key)
    }

    static func validate(grain: UsageReportGrain, key: String) throws {
        let valid: Bool
        switch grain {
        case .day: valid = AccountingCalendar.isValidDayKey(key)
        case .week: valid = AccountingCalendar.isValidWeekKey(key)
        case .month: valid = AccountingCalendar.isValidMonthKey(key)
        }
        guard valid else { throw UsageReportError.invalidPeriodKey(grain: grain.rawValue, key: key) }
    }

    /// Every accounting-zone local day the period covers, in order. A week is
    /// always 7 days; a calendar month is 28-31 — never assumed.
    public var dayKeys: [String] {
        switch grain {
        case .day:
            return AccountingCalendar.isValidDayKey(key) ? [key] : []
        case .week:
            guard let start = AccountingCalendar.mondayStart(forWeekKey: key) else { return [] }
            let first = AccountingCalendar.dayKey(for: start)
            let last = AccountingCalendar.dayKey(for: start.addingTimeInterval(6 * 24 * 3600))
            return AccountingCalendar.dayKeys(from: first, to: last, maximumDays: 8) ?? []
        case .month:
            return AccountingCalendar.dayKeys(ofMonthKey: key) ?? []
        }
    }

    public var startDayKey: String? { dayKeys.first }

    public var lastDayKey: String? { dayKeys.last }

    /// Midnight immediately after the period. `nil` only for a malformed key,
    /// which `init` already rejects.
    public var nextStart: Date? {
        switch grain {
        case .day:
            guard let day = AccountingCalendar.date(fromDayKey: key) else { return nil }
            return Calendar(identifier: .gregorian).date(byAdding: .day, value: 1, to: day)
        case .week:
            return AccountingCalendar.startOfNextWeek(forWeekKey: key)
        case .month:
            return AccountingCalendar.startOfNextMonth(forMonthKey: key)
        }
    }

    public func status(now: Date) -> UsageReportPeriodStatus {
        guard let nextStart else { return .live }
        return now >= nextStart ? .completed : .live
    }

    /// The period immediately before this one, or nil at the accounting window's
    /// floor. Used by the UI's < / > navigation.
    public var previous: UsageReportPeriod? {
        let key: String?
        switch grain {
        case .day: key = AccountingCalendar.dayKey(self.key, shiftedByDays: -1)
        case .week: key = AccountingCalendar.weekKey(self.key, shiftedByWeeks: -1)
        case .month: key = AccountingCalendar.monthKey(self.key, shiftedByMonths: -1)
        }
        guard let key else { return nil }
        return try? UsageReportPeriod(grain: grain, key: key)
    }

    public var next: UsageReportPeriod? {
        let key: String?
        switch grain {
        case .day: key = AccountingCalendar.dayKey(self.key, shiftedByDays: 1)
        case .week: key = AccountingCalendar.weekKey(self.key, shiftedByWeeks: 1)
        case .month: key = AccountingCalendar.monthKey(self.key, shiftedByMonths: 1)
        }
        guard let key else { return nil }
        return try? UsageReportPeriod(grain: grain, key: key)
    }

    /// Human label. The key stays visible beside it in every surface so the
    /// exact period is never ambiguous.
    public var label: String {
        switch grain {
        case .day: return key
        case .week: return key
        case .month: return key
        }
    }
}

// MARK: - Billing scope

/// The labeled billing filter. `Both` is a union of real billing classes, not a
/// relabel: changing the scope changes which ledger rows are included.
public enum UsageBillingScope: String, CaseIterable, Sendable, Codable {
    case api
    case subscription
    case both

    public var displayName: String {
        switch self {
        case .api: return "API"
        case .subscription: return "Subscription"
        case .both: return "Both"
        }
    }

    /// `unknown` is deliberately absent: it is never silently folded into a
    /// billed or included total. `API` is pay-per-use only (s127, owner):
    /// local inference is not API spend, so `localSelfHosted` is counted only
    /// under `Both`, where it keeps its own "Local models" segment.
    public var includedBillingClasses: [BillingClass] {
        switch self {
        case .api: return [.meteredAPI]
        case .subscription: return [.subscriptionIncluded]
        case .both: return [.meteredAPI, .localSelfHosted, .subscriptionIncluded]
        }
    }
}

/// Scope plus the explicit opt-in that is the ONLY way `unknown` enters a total.
public struct UsageBillingSelection: Sendable, Equatable, Codable {
    public var scope: UsageBillingScope
    /// Off by default: the unknown bucket is shown separately and labelled.
    public var includesUnknownBucket: Bool

    public init(scope: UsageBillingScope = .both, includesUnknownBucket: Bool = false) {
        self.scope = scope
        self.includesUnknownBucket = includesUnknownBucket
    }

    /// Every class a query must select for this scope.
    public var queriedBillingClasses: [BillingClass] {
        var classes = scope.includedBillingClasses
        if includesUnknownBucket { classes.append(.unknown) }
        return classes
    }
}

// MARK: - Honest money and quality labels

/// The ONE vocabulary. Native UI, dashboard and reports all print these exact
/// strings; a surface that invents its own wording is a defect.
public enum UsageMoneyLabel {
    public static let actualAPI = "Actual API spend"
    public static let estimatedAPI = "Estimated API spend"
    public static let subscriptionAPIEquivalent = "Subscription API-price equivalent"
    public static let sourceReportedUnknown = "Source-reported amount (billing semantics unknown)"
    public static let combinedAPIEquivalent = "Combined API equivalent"
    /// Account-scoped only. A fixed subscription fee never appears on a profile.
    public static let fixedSubscriptionFee = "Fixed subscription fee (account only)"

    public static func label(for kind: MoneyKind, hasBreakdown: Bool = false) -> String? {
        switch kind {
        case .actualAPI: return actualAPI
        case .estimatedAPI: return estimatedAPI
        case .subscriptionAPIEquivalent: return hasBreakdown ? "API-price equivalent" : subscriptionAPIEquivalent
        case .sourceReportedUnknown: return sourceReportedUnknown
        case .fixedSubscriptionFee: return fixedSubscriptionFee
        case .unsupported: return nil
        }
    }
}

public enum UsageQualityLabel {
    public static let exact = "Exact"
    public static let reconstructed = "Reconstructed"
    public static let estimated = "Estimated"
    public static let lowerBound = "Lower bound"
    public static let unavailable = "Unavailable"

    public static func label(for quality: MeasurementQuality) -> String {
        switch quality {
        case .exactSourceRecorded: return exact
        case .reconstructed: return reconstructed
        case .estimated: return estimated
        case .lowerBound: return lowerBound
        case .unavailable: return unavailable
        }
    }

    /// Stable order for deterministic rendering.
    /// Lowest-severity first. `worstQuality` walks THIS order (not `ordered`,
    /// which is the best-first display order) so a block can only ever claim the
    /// least trustworthy quality any contributing fact reported.
    public static let worstFirst: [MeasurementQuality] = [
        .unavailable, .lowerBound, .estimated, .reconstructed, .exactSourceRecorded,
    ]

    public static let ordered: [MeasurementQuality] = [
        .exactSourceRecorded, .reconstructed, .estimated, .lowerBound, .unavailable
    ]
}

// MARK: - Measurement authority

/// Which measurement source carries authority for one query. The additive lane
/// is never summed with the reconciliation fallback; the labelled difference is
/// published instead.
public enum UsageMeasurementAuthority: String, CaseIterable, Sendable, Codable {
    case additive = "additive"
    case reconciliationFallback = "reconciliation_fallback"

    public var measurementSource: String {
        switch self {
        case .additive: return "hermes.session_model_usage.v1"
        case .reconciliationFallback: return "hermes.sessions.v1"
        }
    }

    public var displayName: String {
        switch self {
        case .additive: return "Additive (session model usage)"
        case .reconciliationFallback: return "Reconciliation fallback (session totals)"
        }
    }
}

/// The labelled unreconciled difference. It is rendered as its own row and is
/// never added into any total.
public struct UsageReconciliation: Sendable, Equatable, Codable {
    public static let label = "Unreconciled difference (additive authority minus reconciliation fallback)"

    public let additiveTotalTokens: Int
    public let fallbackTotalTokens: Int
    public let additiveSource: String
    public let fallbackSource: String

    public init(additiveTotalTokens: Int, fallbackTotalTokens: Int) {
        self.additiveTotalTokens = additiveTotalTokens
        self.fallbackTotalTokens = fallbackTotalTokens
        self.additiveSource = UsageMeasurementAuthority.additive.measurementSource
        self.fallbackSource = UsageMeasurementAuthority.reconciliationFallback.measurementSource
    }

    public var differenceTokens: Int { additiveTotalTokens - fallbackTotalTokens }
}

// MARK: - Totals

/// Local fixed-point addition for the report layer. Both inputs are non-negative
/// and the ledger refuses overflow at the fact boundary, so a wrapped sum here
/// is unreachable; the saturating fallback keeps a corrupt source from producing
/// a negative money value.
enum UsageReportMoneyMath {
    static func add(_ lhs: MicroUSD, _ rhs: MicroUSD) -> MicroUSD {
        let (sum, overflow) = lhs.value.addingReportingOverflow(rhs.value)
        guard !overflow, sum >= 0 else { return lhs }
        return (try? MicroUSD(sum)) ?? lhs
    }
}

/// Counters plus money kept BY KIND. Reasoning stays diagnostic: it is carried
/// and displayed but is never added into `totalTokens`.
public struct UsageReportTotals: Sendable, Equatable {
    public var totalTokens: Int
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheReadTokens: Int
    public var cacheWriteTokens: Int
    /// Diagnostic only — never folded into `totalTokens`.
    public var reasoningTokens: Int
    public var apiCalls: Int
    public var toolCalls: Int
    public var activeMilliseconds: Int
    public var factCount: Int
    /// Fact-attachable money kinds only.
    public var moneyByKind: [MoneyKind: MicroUSD]
    public var moneyBasis: UsageMoneyBasis
    /// Nil for totals constructed without per-fact pricing evidence.
    var reportPrice: UsageReportDashboard.APIPrice?
    public var qualityCounts: [MeasurementQuality: Int]
    /// How many contributing facts actually reported each counter.
    public var counterCoverage: [String: Int]
    /// Records without a verified rate. The same model may also have priced records.
    public var rateMissingFacts: Int
    public var userPricedFacts: Int64 = 0
    public var noPriceTokens: Int64 = 0
    public var selfHostedPriceLabel: String? {
        if userPricedFacts > 0 { return "your price · API equivalent / not a bill" }
        if noPriceTokens > 0 { return "no price · \(noPriceTokens.formatted()) tokens" }
        return nil
    }

    public init(
        totalTokens: Int = 0,
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cacheReadTokens: Int = 0,
        cacheWriteTokens: Int = 0,
        reasoningTokens: Int = 0,
        apiCalls: Int = 0,
        toolCalls: Int = 0,
        activeMilliseconds: Int = 0,
        factCount: Int = 0,
        moneyByKind: [MoneyKind: MicroUSD] = [:],
        moneyBasis: UsageMoneyBasis = .init(),
        reportPrice: UsageReportDashboard.APIPrice? = nil,
        qualityCounts: [MeasurementQuality: Int] = [:],
        counterCoverage: [String: Int] = [:],
        rateMissingFacts: Int = 0,
        userPricedFacts: Int64 = 0, noPriceTokens: Int64 = 0
    ) {
        self.totalTokens = totalTokens
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.reasoningTokens = reasoningTokens
        self.apiCalls = apiCalls
        self.toolCalls = toolCalls
        self.activeMilliseconds = activeMilliseconds
        self.factCount = factCount
        self.moneyByKind = moneyByKind
        self.moneyBasis = moneyBasis
        self.reportPrice = reportPrice
        self.qualityCounts = qualityCounts
        self.counterCoverage = counterCoverage
        self.rateMissingFacts = rateMissingFacts
        self.userPricedFacts = userPricedFacts
        self.noPriceTokens = noPriceTokens
    }

    public static let zero = UsageReportTotals()

    public func amount(_ kind: MoneyKind) -> MicroUSD {
        moneyByKind[kind] ?? .zero
    }

    /// Actual API spend + subscription API-price equivalent. ALWAYS labelled
    /// equivalent; it is never a charge.
    public var combinedAPIEquivalent: MicroUSD {
        UsageReportMoneyMath.add(amount(.actualAPI), amount(.subscriptionAPIEquivalent))
    }

    /// Adds another totals block, keeping every kind separate.
    public func adding(_ other: UsageReportTotals) -> UsageReportTotals {
        var money: [MoneyKind: MicroUSD] = moneyByKind
        for (kind, value) in other.moneyByKind {
            money[kind] = UsageReportMoneyMath.add(money[kind] ?? .zero, value)
        }
        var qualities: [MeasurementQuality: Int] = qualityCounts
        for (quality, count) in other.qualityCounts {
            qualities[quality] = (qualities[quality] ?? 0) + count
        }
        var coverage: [String: Int] = counterCoverage
        for (key, count) in other.counterCoverage {
            coverage[key] = (coverage[key] ?? 0) + count
        }
        return UsageReportTotals(
            totalTokens: totalTokens + other.totalTokens,
            inputTokens: inputTokens + other.inputTokens,
            outputTokens: outputTokens + other.outputTokens,
            cacheReadTokens: cacheReadTokens + other.cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens + other.cacheWriteTokens,
            reasoningTokens: reasoningTokens + other.reasoningTokens,
            apiCalls: apiCalls + other.apiCalls,
            toolCalls: toolCalls + other.toolCalls,
            activeMilliseconds: activeMilliseconds + other.activeMilliseconds,
            factCount: factCount + other.factCount,
            moneyByKind: money,
            moneyBasis: moneyBasis.adding(other.moneyBasis),
            reportPrice: UsageReportDashboard.apiPrice(self).adding(UsageReportDashboard.apiPrice(other)),
            qualityCounts: qualities,
            counterCoverage: coverage,
            rateMissingFacts: rateMissingFacts + other.rateMissingFacts,
            userPricedFacts: userPricedFacts + other.userPricedFacts,
            noPriceTokens: noPriceTokens + other.noPriceTokens
        )
    }

    /// The honest quality label for this block: the LOWEST quality any
    /// contributing fact reported, and `Unavailable` when nothing reported.
    public var worstQuality: MeasurementQuality? {
        for quality in UsageQualityLabel.worstFirst where (qualityCounts[quality] ?? 0) > 0 {
            return quality
        }
        return nil
    }

    public var qualityLabel: String {
        guard let worstQuality else { return UsageQualityLabel.unavailable }
        return UsageQualityLabel.label(for: worstQuality)
    }
}

// MARK: - Drill-down

/// One drill-down dimension. Harness and provider/model stay separate
/// dimensions — they are never collapsed into one axis.
public enum UsageReportDimension: String, CaseIterable, Sendable, Codable {
    case profile
    case project
    case parentSession = "parent_session"
    case childSession = "child_session"
    case provider
    case model
    case harness
    case machine
    case billingClass = "billing_class"
    case quality

    public var ledgerGrouping: UsageLedgerGrouping {
        switch self {
        case .profile: return .profile
        case .project: return .project
        case .parentSession: return .parentSession
        case .childSession: return .childSession
        case .provider: return .provider
        case .model: return .model
        case .harness: return .harness
        case .machine: return .machine
        case .billingClass: return .billingClass
        case .quality: return .quality
        }
    }

    public var displayName: String {
        switch self {
        case .profile: return "Profile"
        case .project: return "Project"
        case .parentSession: return "Parent session"
        case .childSession: return "Session"
        case .provider: return "Provider"
        case .model: return "Model"
        case .harness: return "Harness"
        case .machine: return "Machine"
        case .billingClass: return "Billing class"
        case .quality: return "Quality"
        }
    }

    /// The plan's expandable path: profile -> parent session -> delegated child
    /// -> provider/model.
    public static let drillDownPath: [UsageReportDimension] = [
        .profile, .project, .childSession, .provider, .model
    ]

    /// Dimensions that identify a session and therefore must be pseudonymised.
    public var isIdentifierDimension: Bool {
        self == .parentSession || self == .childSession
    }
}

/// A pseudonymous, deterministic stand-in for a session identifier. The raw id
/// never reaches a report, the dashboard payload or a fixture.
public enum UsageReportPseudonym {
    public static let prefix = "session-"

    public static func make(_ raw: String) -> String {
        let digest = SHA256.hash(data: Data(("visualizer.usage-report.pseudonym.v1|" + raw).utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return prefix + String(hex.prefix(12))
    }
}

/// One aggregated row of a drill-down dimension.
public struct UsageReportRow: Sendable, Equatable {
    public let dimension: UsageReportDimension
    /// The dimension's key, pseudonymised when it identifies a session.
    public let key: String?
    /// A safe, human label. Never a path, a cwd or a transcript fragment.
    public let label: String
    public let totals: UsageReportTotals
    public let measurementSources: [String]

    public init(
        dimension: UsageReportDimension,
        key: String?,
        label: String,
        totals: UsageReportTotals,
        measurementSources: [String]
    ) {
        self.dimension = dimension
        self.key = key
        self.label = label
        self.totals = totals
        self.measurementSources = measurementSources.sorted()
    }

    /// The label a surface prints: the ledger's own safe value, or the labelled
    /// unattributed marker. `nil` is NEVER coerced into "0" or "-".
    public static let unattributedLabel = "Unattributed (source reported no value)"
}

/// #241: the rows a section leaves out, added up. A section lists its largest
/// rows; the rest is this one sum, so the list and it together are the whole
/// dimension and nothing is dropped unseen.
public struct UsageReportOmittedRows: Sendable, Equatable {
    /// How many rows are not listed.
    public let rowCount: Int
    /// How many of them have a key (a row without one is "no value recorded").
    public let keyedRowCount: Int
    public let totals: UsageReportTotals
    public let measurementSources: [String]
    /// False when the ledger's own row bound was reached: more rows exist
    /// than were read, so the count and the sum are lower bounds.
    public let isComplete: Bool

    public init(rowCount: Int, keyedRowCount: Int? = nil, totals: UsageReportTotals, measurementSources: [String], isComplete: Bool = true) {
        self.rowCount = rowCount
        self.keyedRowCount = keyedRowCount ?? rowCount
        self.totals = totals
        self.measurementSources = measurementSources.sorted()
        self.isComplete = isComplete
    }
}

public struct UsageReportSection: Sendable, Equatable {
    public let dimension: UsageReportDimension
    public let rows: [UsageReportRow]
    /// True when rows were left out of `rows`: the list was cut to its
    /// largest rows, or the ledger held more groups than its row bound.
    public let truncated: Bool
    /// #241: what the rows left out add up to. Nil when nothing was left out.
    public let omitted: UsageReportOmittedRows?

    public init(dimension: UsageReportDimension, rows: [UsageReportRow], truncated: Bool,
                omitted: UsageReportOmittedRows? = nil) {
        self.dimension = dimension
        self.rows = rows
        self.truncated = truncated
        self.omitted = omitted
    }

    /// #241: the section's largest `limit` rows (by tokens, then key), with
    /// everything else added up in `omitted`. Sorting comes first: a cut in
    /// key order kept whatever sorted first by name and dropped the largest.
    public func keepingLargest(_ limit: Int) -> UsageReportSection {
        guard rows.count > limit else { return self }
        let ordered = sortedRows
        let rest = ordered[limit...]
        var totals = omitted?.totals ?? .zero
        var sources = Set(omitted?.measurementSources ?? [])
        for row in rest {
            totals = totals.adding(row.totals)
            sources.formUnion(row.measurementSources)
        }
        return UsageReportSection(
            dimension: dimension, rows: Array(ordered[..<limit]), truncated: true,
            omitted: UsageReportOmittedRows(rowCount: (omitted?.rowCount ?? 0) + rest.count,
                                            keyedRowCount: (omitted?.keyedRowCount ?? 0) + rest.filter { $0.key != nil }.count, totals: totals,
                                            measurementSources: Array(sources), isComplete: omitted?.isComplete ?? !truncated))
    }

    /// Rows in a deterministic order: by descending total tokens, then key.
    public var sortedRows: [UsageReportRow] {
        rows.sorted { lhs, rhs in
            if lhs.totals.totalTokens != rhs.totals.totalTokens {
                return lhs.totals.totalTokens > rhs.totals.totalTokens
            }
            return (lhs.key ?? "") < (rhs.key ?? "")
        }
    }
}

// MARK: - Capacity rows

/// The providers a Plan 8 capacity surface must speak about — every connected
/// lane and the states it can report.
///
/// `.kimi` is the capacity lane only. Kimi Code EXECUTION is supported and is
/// attributed by whichever host actually ran it (OpenCode's generic
/// `provider/model` message identity, Hermes' `hermes.session_model_usage.v1`
/// per-model rows); Kimi MEMBERSHIP CAPACITY is a separate, provider-owned fact
/// owned by the Plan 14 connector. The two facts are deliberately not
/// conflated — see `kimiCapacityNotConnectedDetail`.
public enum UsageCapacityProvider: String, Sendable, CaseIterable, Codable {
    case codex
    case glm
    case kimi

    public var displayTitle: String {
        switch self {
        case .codex: return SubscriptionConnectorProviderID.codex.connectorDisplayName
        case .glm: return SubscriptionConnectorProviderID.glm.connectorDisplayName
        case .kimi: return SubscriptionConnectorProviderID.kimi.connectorDisplayName
        }
    }

    /// Only the GLM lane carries the owner-mandated experimental label.
    public var isExperimental: Bool { self == .glm }

    /// The connector that owns this provider's capacity observation, or nil
    /// when no capacity connector for it ships in this build. A nil connector is
    /// an UNOBSERVED fact, never a claim about the provider's own support.
    public var connectorProviderID: SubscriptionConnectorProviderID? {
        switch self {
        case .codex: return .codex
        case .glm: return .glm
        case .kimi: return .kimi
        }
    }
}

public struct UsageCapacityWindowRow: Sendable, Equatable {
    public let limitID: String
    public let durationMinutes: Int?
    /// Provider-defined period label, e.g. `5-hour window`.
    public let windowLabel: String
    public let units: SubscriptionWindowUnit
    public let usedPercent: Int
    public let isStale: Bool
    /// Whether a surface may render the percentage at all.
    public let rendersPercentage: Bool
    public let resetsAt: Date?
    public let observedAt: Date?

    public init(
        limitID: String,
        durationMinutes: Int?,
        units: SubscriptionWindowUnit,
        usedPercent: Int,
        isStale: Bool,
        rendersPercentage: Bool,
        resetsAt: Date?,
        observedAt: Date?
    ) {
        self.limitID = limitID
        self.durationMinutes = durationMinutes
        self.units = units
        self.usedPercent = usedPercent
        self.isStale = isStale
        self.rendersPercentage = rendersPercentage
        self.resetsAt = resetsAt
        self.observedAt = observedAt
        self.windowLabel = Self.label(limitID: limitID, durationMinutes: durationMinutes)
    }

    static func label(limitID: String, durationMinutes: Int?) -> String {
        guard let durationMinutes else { return "Provider-defined window" }
        if durationMinutes % (24 * 60) == 0 {
            let days = durationMinutes / (24 * 60)
            return days == 7 ? "Weekly window (7 days)" : "\(days)-day window"
        }
        if durationMinutes % 60 == 0 { return "\(durationMinutes / 60)-hour window" }
        return "\(durationMinutes)-minute window"
    }
}

/// One provider capacity row. `rendersPercentage` is false for every state that
/// is not observed — a blocked or unsupported provider prints its typed state,
/// never a zero.
public struct UsageCapacityRow: Sendable, Equatable {
    public let provider: UsageCapacityProvider
    public let providerLabel: String
    public let isExperimental: Bool
    /// The Plan 5 lifecycle state, verbatim. A provider this build ships no
    /// connector for reports `unavailable` — unobserved capacity is a fact about
    /// the connector, never a claim that the provider or its CLI is unsupported.
    public let typedState: String
    public let publicState: SubscriptionConnectorState.PublicTriad
    public let rendersPercentage: Bool
    public let detail: String
    public let windows: [UsageCapacityWindowRow]

    public init(
        provider: UsageCapacityProvider,
        providerLabel: String? = nil,
        typedState: String,
        publicState: SubscriptionConnectorState.PublicTriad,
        rendersPercentage: Bool,
        detail: String,
        windows: [UsageCapacityWindowRow]
    ) {
        self.provider = provider
        self.providerLabel = providerLabel ?? provider.displayTitle
        self.isExperimental = provider.isExperimental
        self.typedState = typedState
        self.publicState = publicState
        self.rendersPercentage = rendersPercentage
        self.detail = detail
        self.windows = windows
    }
}

public enum UsageCapacityRows {
    /// `account/usage/read` is a Codex app-server METHOD, not a capacity source
    /// and not a fact. It is named here so a surface can assert it is refused.
    public static let nonCapacityMethod = "account/usage/read"

    /// The Kimi capacity lane's user-facing explanation for the state BEFORE the
    /// owner has enabled the connector, verbatim.
    ///
    /// It separates the two facts the release must never merge: Kimi Code
    /// EXECUTION is tracked (OpenCode's generic `provider/model` identity and
    /// Hermes' per-model usage rows already own those facts), while Kimi
    /// MEMBERSHIP CAPACITY is a provider-owned number the connector reads only
    /// after an explicit opt-in. "Not connected" is the honest default — NOT
    /// "unsupported", and never a substituted `0%`.
    public static let kimiCapacityNotConnectedDetail = "Kimi execution is tracked through OpenCode/Hermes. Subscription limits are not connected until you enable Kimi subscription limits."

    /// The disabled-row copy for the Kimi lane, verbatim, so the "off" state
    /// keeps naming the execution authority instead of a generic label.
    public static let kimiCapacityDisabledDetail = "Kimi subscription-limit reading is off; nothing is read. Kimi execution is tracked through OpenCode/Hermes."

    public static let disabledDetail = "Subscription-limit reading is turned off; nothing is read."
    public static let startingDetail = "First read in progress; no observation yet."
    public static let authenticationRequiredDetail = "Signed out — the provider reported no capacity."
    public static let unavailableDetail = "No capacity window is available from this provider."
    public static let failedDetail = "The last capacity read failed; the previous numbers are not shown."

    public static func isCapacitySource(_ candidate: String) -> Bool {
        let normalized = candidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized != nonCapacityMethod && !normalized.isEmpty
    }

    /// Builds one row per provider EVERY surface must speak about, from the
    /// observations the connector layer actually produced.
    public static func rows(
        observations: [SubscriptionCapacityObservation],
        now: Date
    ) -> [UsageCapacityRow] {
        var rows: [UsageCapacityRow] = []
        for provider in UsageCapacityProvider.allCases {
            guard let connectorID = provider.connectorProviderID else {
                // No capacity connector ships for this provider in this build, so
                // nothing was observed. That is `unavailable` — an unobserved
                // connector fact — and deliberately NOT `unsupported`, which is
                // reserved for a connector outcome that is genuinely unsupported
                // (for example a Codex protocol mismatch).
                rows.append(
                    UsageCapacityRow(
                        provider: provider,
                        typedState: SubscriptionConnectorState.unavailable.rawValue,
                        publicState: .unavailable,
                        rendersPercentage: false,
                        detail: unavailableDetail,
                        windows: []
                    )
                )
                continue
            }
            guard let observation = observations.first(where: { $0.providerID == connectorID }) else {
                // No observation exists yet. For every lane that means the
                // connector is off or has never run; the Kimi lane keeps its own
                // copy so the row keeps naming the execution authority.
                rows.append(
                    UsageCapacityRow(
                        provider: provider,
                        typedState: SubscriptionConnectorState.disabled.rawValue,
                        publicState: .unavailable,
                        rendersPercentage: false,
                        detail: provider == .kimi ? kimiCapacityDisabledDetail : disabledDetail,
                        windows: []
                    )
                )
                continue
            }
            rows.append(row(for: observation, now: now))
        }
        return rows
    }

    public static func row(
        for observation: SubscriptionCapacityObservation,
        now: Date
    ) -> UsageCapacityRow {
        let state = observation.refreshedState(now: now)
        let accountWindows = observation.windows.filter { $0.isAccountQuotaBucket }
        let windows = accountWindows.map { window in
            UsageCapacityWindowRow(
                limitID: window.limitID,
                durationMinutes: window.durationMinutes,
                units: window.units,
                usedPercent: window.usedPercent,
                isStale: window.isStale(now: now),
                // The unified display rule: the typed state must be observed AND
                // this window must not be stale.
                rendersPercentage: state.rendersCapacityPercentage && !window.isStale(now: now),
                resetsAt: window.resetsAt,
                observedAt: window.observedAt
            )
        }
        return UsageCapacityRow(
            provider: observation.providerID.usageCapacityProvider,
            typedState: state.rawValue,
            publicState: state.triad,
            rendersPercentage: state.rendersCapacityPercentage
                && windows.contains { $0.rendersPercentage },
            detail: detail(for: state, provider: observation.providerID),
            windows: windows
        )
    }

    static func detail(for state: SubscriptionConnectorState) -> String {
        detail(for: state, provider: nil)
    }

    static func detail(
        for state: SubscriptionConnectorState,
        provider: SubscriptionConnectorProviderID?
    ) -> String {
        switch state {
        case .disabled:
            return provider == .kimi ? kimiCapacityDisabledDetail : disabledDetail
        case .starting: return startingDetail
        case .fresh: return "Observed by the provider's own capacity source."
        case .partial: return "Observed with an unmapped extra entry; the validated windows below are real."
        case .stale: return "Last observation is stale; the numbers are old but real."
        case .unsupported: return "This provider's capacity is not observable in this build."
        case .authenticationRequired: return authenticationRequiredDetail
        case .unavailable: return unavailableDetail
        case .failed: return failedDetail
        }
    }
}

// MARK: - Read model

/// Everything a report renders, already reduced to typed, bounded values. It is
/// assembled from ledger query results (or a synthetic fixture) and is the ONLY
/// input the builder accepts.
public struct UsageReportReadModel: Sendable, Equatable {
    public var sessionLabels: [String: UsageReportDashboard.SessionLabel] = [:]
    /// #177 C2: the session rows a title was looked up for, and the titles
    /// the ledger itself gives them, so a reused read can take the current
    /// session metadata again (`UsageReportLedgerSource.refreshingSessionLabels`).
    public var sessionLabelKeys: [String] = []
    public var sessionLabelFallbacks: [String: UsageReportDashboard.SessionLabel] = [:]
    /// #177 C2: the label every identifier row had before any session title
    /// was applied ("dimension|key" → label), the canonical fallback of a row
    /// no title or ledger fallback covers, so a refresh can return to it.
    public var sessionRowBaseLabels: [String: String] = [:]
    /// #177 C2: the complete key of the inputs this read depends on (a
    /// completed period's key). A cached drill-down is reused only for an
    /// equal non-nil key; `nil` means no exact key exists, so never reuse.
    public var detailReuseKey: String?
    public var sessionParents: [String: String] = [:]
    public var period: UsageReportPeriod
    public var periodStatus: UsageReportPeriodStatus
    public var billing: UsageBillingSelection
    public var authority: UsageMeasurementAuthority
    public var measurementSources: [String]
    /// The scope's totals with the unknown bucket EXCLUDED unless selected.
    public var overall: UsageReportTotals
    /// The separately labelled unknown bucket. Always present, never summed in.
    public var unknownBucket: UsageReportTotals
    public var sections: [UsageReportSection]
    public var reconciliation: UsageReconciliation?
    public var capacity: [UsageCapacityRow]
    public var generatedAt: Date
    public var sourceVersions: [String: String]
    public var qualityWarnings: [String]
    public var coverageLabels: [String]
    /// The revision vector: the coverage facts that decide whether a new seal is
    /// a genuine revision or a no-op.
    public var revisionVector: [String: String]
    /// partial even when every reporting machine's counters are covered). It can
    /// only ever make the verdict worse: `completeness` returns the weaker of
    /// this and the counter-derived verdict, so it can never upgrade a partial
    /// period into a complete one and never invents data.
    public var coverageDowngrade: UsageReportCompleteness?
    /// #241: what the unknown billing bucket holds, by tool. The bucket is
    /// outside every total, so its tools are in no section; they are listed
    /// here so every tool with usage in the period is named somewhere.
    public var unknownBucketTools: [UsageReportRow] = []

    public init(
        period: UsageReportPeriod,
        periodStatus: UsageReportPeriodStatus,
        billing: UsageBillingSelection,
        authority: UsageMeasurementAuthority,
        measurementSources: [String],
        overall: UsageReportTotals,
        unknownBucket: UsageReportTotals = .zero,
        sections: [UsageReportSection] = [],
        reconciliation: UsageReconciliation? = nil,
        capacity: [UsageCapacityRow] = [],
        generatedAt: Date,
        sourceVersions: [String: String] = [:],
        qualityWarnings: [String] = [],
        coverageLabels: [String] = [],
        revisionVector: [String: String] = [:],
        coverageDowngrade: UsageReportCompleteness? = nil
    ) {
        self.period = period
        self.periodStatus = periodStatus
        self.billing = billing
        self.authority = authority
        self.measurementSources = measurementSources.sorted()
        self.overall = overall
        self.unknownBucket = unknownBucket
        self.sections = sections
        self.reconciliation = reconciliation
        self.capacity = capacity
        self.generatedAt = generatedAt
        self.sourceVersions = sourceVersions
        self.qualityWarnings = qualityWarnings
        self.coverageLabels = coverageLabels
        self.revisionVector = revisionVector
        self.coverageDowngrade = coverageDowngrade
    }

    /// The completeness the archive seals on. A period with no facts at all is
    /// `empty`; a period whose counters are partly uncovered is `partial`; and a
    /// scope whose coverage is incomplete stays `partial` even when the machines
    /// that did report are fully covered.
    ///
    /// #241: and a period with usage OUTSIDE its total (records with no
    /// billing type, which no scope counts) is `partial` too. Its total is a
    /// true sum of what it counts, but it is not all the usage of the period,
    /// so it never reads as complete, and never as empty when that usage is
    /// all it has.
    public var completeness: UsageReportCompleteness {
        guard overall.factCount > 0 else { return hasUsageOutsideTotal ? .partial : .empty }
        let uncovered = overall.counterCoverage["total_tokens"] ?? 0
        var counted: UsageReportCompleteness = uncovered < overall.factCount ? .partial : .complete
        if hasUsageOutsideTotal { counted = .partial }
        guard let coverageDowngrade else { return counted }
        return Self.weaker(counted, coverageDowngrade)
    }

    /// #241: records of the period that no total counts (the unknown billing
    /// bucket). Their tokens and price are stated beside the total, never in it.
    public var hasUsageOutsideTotal: Bool { unknownBucket.factCount > 0 }

    /// #241: why the period is not complete, as fixed words a surface turns
    /// into a sentence. Empty for a complete or an empty period.
    public var incompleteReasons: [String] {
        guard overall.factCount > 0 else { return hasUsageOutsideTotal ? [Self.reasonUsageOutsideTotal] : [] }
        var reasons: [String] = []
        if (overall.counterCoverage["total_tokens"] ?? 0) < overall.factCount { reasons.append(Self.reasonUncountedTokens) }
        if hasUsageOutsideTotal { reasons.append(Self.reasonUsageOutsideTotal) }
        if let coverageDowngrade, coverageDowngrade != .complete { reasons.append(Self.reasonCoverage) }
        return reasons
    }

    public static let reasonUncountedTokens = "records_without_token_counts"
    public static let reasonUsageOutsideTotal = "usage_outside_total"
    public static let reasonCoverage = "machines_not_covered"

    /// `empty` < `partial` < `complete`. Nothing here can move a verdict up.
    public static func weaker(
        _ lhs: UsageReportCompleteness,
        _ rhs: UsageReportCompleteness
    ) -> UsageReportCompleteness {
        func rank(_ value: UsageReportCompleteness) -> Int {
            switch value {
            case .empty: return 0
            case .partial: return 1
            case .complete: return 2
            }
        }
        return rank(lhs) <= rank(rhs) ? lhs : rhs
    }

    /// The seal key: period + revision vector + generator/schema version. Only
    /// these decide identity, so a rebuilt-identical report is a no-op.
    public var sealKey: String {
        var material = "period=\(period.grain.rawValue):\(period.key);"
        material += "generator=\(UsageReportGenerator.version);schema=\(UsageReportGenerator.schemaVersion);"
        material += "authority=\(authority.rawValue);scope=\(billing.scope.rawValue);"
        material += "unknown=\(billing.includesUnknownBucket);"
        for key in revisionVector.keys.sorted() {
            material += "rev.\(key)=\(revisionVector[key] ?? "");"
        }
        return UsageReportDigest.hex(SHA256.hash(data: Data(material.utf8)))
    }
}

public enum UsageReportCompleteness: String, Sendable, Equatable, Codable {
    case complete
    case partial
    case empty

    public var displayName: String {
        switch self {
        case .complete: return "Complete"
        case .partial: return "Partial"
        case .empty: return "No data"
        }
    }
}

/// Deterministic digests. `volatileFields` are excluded from the canonical
/// digest so a rebuilt-identical report never looks like a revision.
public enum UsageReportDigest {
    public static let volatileFields: [String] = ["generatedAt", "generated_at"]

    public static func hex(_ digest: SHA256Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func canonicalJSON(_ data: Data) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageReportError.unboundedReport("report JSON is not an object")
        }
        for field in volatileFields { object.removeValue(forKey: field) }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    public static func digest(ofReportJSON data: Data) throws -> String {
        hex(SHA256.hash(data: try canonicalJSON(data)))
    }
}

public enum UsageReportGenerator {
    /// Bumped whenever the rendered JSON/Markdown/HTML contract changes shape.
    public static let version = 3
    public static let schemaVersion = 1
    public static let name = "visualizer.usage-report"
    public static var accountingZone: String { AccountingCalendar.identifier }
    /// Bounds. A report that would exceed one of these is refused, not truncated.
    public static let maximumGroupsPerSection = UsageLedgerQueryLimits.maximumLimit
    public static let maximumSections = 12
    public static let maximumCapacityRows = 8
    public static let maximumStringLength = 240
}
