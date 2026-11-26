#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Baseline identity and delta rules for the Hermes cumulative lanes.
///
/// Hermes persists CUMULATIVE counters: a session row and a
/// `session_model_usage` row both hold lifetime totals that only ever grow. A
/// ledger therefore cannot read a row's numbers as a measurement; it has to
/// difference them against a persisted baseline, and the baseline has to be
/// addressed by the source row's own key so two rows can never share one.
public enum HermesLedgerCursorKey {
    /// The adapter that owns every Hermes baseline. Fixing it as a constant
    /// keeps Plan 2's `(adapter_id, cursor_id)` namespace in one place.
    public static let adapterID = "hermes-state-db-v1"

    /// Unit separator: cannot occur in a SQLite TEXT column's ordinary content
    /// and is not a section separator any tool would inject.
    public static let separator: Character = "\u{001F}"

    /// `session_model_usage` full source key:
    /// `(profile, session_id, model, billing_provider, billing_base_url,
    /// billing_mode, task)`.
    ///
    /// `billing_base_url` and `task` are LOCAL-ONLY key material. They take part
    /// in this digest so two routes/tasks on one model are never merged, and
    /// they appear in no fact, report or export column.
    public static func sessionModelUsageCursorID(
        profileID: String,
        sessionID: String,
        model: String,
        billingProvider: String,
        billingBaseURL: String,
        billingMode: String,
        task: String
    ) -> String {
        cursorID(
            prefix: modelUsagePrefix,
            namespace: profileNamespace(profileID: profileID),
            fields: [profileID, sessionID, model, billingProvider, billingBaseURL, billingMode, task]
        )
    }

    /// `sessions` full source key: `(profile, session_id)`.
    public static func sessionsCursorID(profileID: String, sessionID: String) -> String {
        cursorID(
            prefix: sessionsPrefix,
            namespace: profileNamespace(profileID: profileID),
            fields: [profileID, sessionID]
        )
    }

    public static let modelUsagePrefix = "hermes-smu-v1:"
    public static let sessionsPrefix = "hermes-sessions-v1:"

    /// One profile's own baseline NAMESPACE, inside the adapter.
    ///
    /// The profile is already part of every key's canonical digest, which is
    /// what keeps two profiles' keys apart. It is ALSO carried as an explicit,
    /// bounded, open prefix so a profile's baselines can be enumerated WITHOUT
    /// reading another profile's: without it, `cursorIDs(adapterID:)` returns
    /// every Hermes profile's keys, and every profile would warn that all the
    /// other profiles' baselines are unobserved.
    ///
    /// It is a digest token, never the profile's text, so a baseline's identity
    /// still carries no raw profile name.
    public static func profileNamespace(profileID: String) -> String {
        // Pure function of the profile id, but called once per planned row:
        // hashing it every time was ~6% of idle CPU (1.5.10). Memoised.
        if let cached = NamespaceCache.shared.get(profileID) { return cached }
        let digest = digest("hermes-profile-namespace-v1:" + canonical([profileID]))
        let value = "n" + String(digest.prefix(namespaceDigestLength)) + ":"
        NamespaceCache.shared.set(profileID, value)
        return value
    }

    private final class NamespaceCache: @unchecked Sendable {
        static let shared = NamespaceCache()
        private let lock = NSLock()
        private var values: [String: String] = [:]
        func get(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return values[key] }
        func set(_ key: String, _ value: String) {
            lock.lock(); if values.count >= 1024 { values.removeAll() }; values[key] = value; lock.unlock()
        }
    }

    /// Hex characters kept from the namespace digest: bounded, opaque, and far
    /// inside the identifier bound.
    public static let namespaceDigestLength = 20

    /// The two enumeration prefixes that together span ONE profile's baselines:
    /// its per-model lane and its session lane.
    public static func cursorPrefixes(profileID: String) -> [String] {
        let namespace = profileNamespace(profileID: profileID)
        return [modelUsagePrefix + namespace, sessionsPrefix + namespace]
    }

    /// Unambiguous canonical form: every field is length-prefixed, so
    /// `["ab", "c"]` and `["a", "bc"]` cannot collide.
    public static func canonical(_ fields: [String]) -> String {
        fields.map { "\($0.utf8.count):\($0)" }.joined(separator: String(separator))
    }

    static func cursorID(prefix: String, fields: [String]) -> String {
        cursorID(prefix: prefix, namespace: "", fields: fields)
    }

    static func cursorID(prefix: String, namespace: String, fields: [String]) -> String {
        prefix + namespace + digest(canonical(fields))
    }

    static func digest(_ canonical: String) -> String {
        SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

/// Every column of a persisted baseline, in the store's own order.
public enum HermesLedgerBaselineField: String, CaseIterable, Equatable, Sendable {
    case itemCount = "item_count"
    case totalTokens = "total_tokens"
    case inputTokens = "input_tokens"
    case outputTokens = "output_tokens"
    case cacheReadTokens = "cache_read_tokens"
    case cacheWriteTokens = "cache_write_tokens"
    case apiCallCount = "api_call_count"
    case toolCallCount = "tool_call_count"
    case activeMilliseconds = "active_milliseconds"
    case reasoningTokens = "reasoning_tokens"
    case estimatedCostMicroUSD = "estimated_cost_micro_usd"
    case actualCostMicroUSD = "actual_cost_micro_usd"

    var basisKeyPath: KeyPath<UsageLedgerCursorBasis, Int64?> {
        switch self {
        case .itemCount: return \.itemCount
        case .totalTokens: return \.totalTokens
        case .inputTokens: return \.inputTokens
        case .outputTokens: return \.outputTokens
        case .cacheReadTokens: return \.cacheReadTokens
        case .cacheWriteTokens: return \.cacheWriteTokens
        case .apiCallCount: return \.apiCallCount
        case .toolCallCount: return \.toolCallCount
        case .activeMilliseconds: return \.activeMilliseconds
        case .reasoningTokens: return \.reasoningTokens
        case .estimatedCostMicroUSD: return \.estimatedCostMicroUSD
        case .actualCostMicroUSD: return \.actualCostMicroUSD
        }
    }

    public func value(in basis: UsageLedgerCursorBasis) -> Int64? {
        basis[keyPath: basisKeyPath]
    }
}

/// The three-way outcome of comparing one baseline against one observation.
public struct HermesLedgerBaselineDelta: Equatable, Sendable {
    /// Fields the source reports a strictly larger value for, with the delta.
    public let positive: [HermesLedgerBaselineField: Int64]
    /// Fields present in BOTH the baseline and the observation. A field here
    /// with no `positive` entry is a MEASURED ZERO delta, which is different
    /// from a field the source does not report.
    public let measuredFields: [HermesLedgerBaselineField]
    /// Fields whose value went backwards: a reset, a restored database, or a
    /// reused id. Never a delta.
    public let regressedFields: [HermesLedgerBaselineField]
    /// Fields the observation reports but the baseline has no value for. They
    /// cannot be differenced, so they are reported instead of guessed.
    public let unavailableFields: [HermesLedgerBaselineField]

    public init(
        positive: [HermesLedgerBaselineField: Int64],
        measuredFields: [HermesLedgerBaselineField],
        regressedFields: [HermesLedgerBaselineField],
        unavailableFields: [HermesLedgerBaselineField]
    ) {
        self.positive = positive
        self.measuredFields = measuredFields
        self.regressedFields = regressedFields
        self.unavailableFields = unavailableFields
    }

    public func value(_ field: HermesLedgerBaselineField) -> Int64? { positive[field] }

    public var hasPositiveDelta: Bool { !positive.isEmpty }
    public var isRegression: Bool { !regressedFields.isEmpty }
    public var isUnchanged: Bool { !hasPositiveDelta && !isRegression }
}

/// Where a delta belongs on the accounting calendar.
public enum HermesLedgerAttribution: Equatable, Sendable {
    /// No baseline: the observation establishes one and publishes nothing.
    case firstObservation(dayKey: String)
    /// The previous accepted observation was on the same accounting-zone day.
    case sameDay(dayKey: String)
    /// The previous accepted observation was on an earlier accounting-zone day. The
    /// usage inside the gap cannot be split, so it is NOT attributed to either
    /// day: it stays a visible lower bound.
    case crossedDayBoundary(lastDayKey: String, currentDayKey: String)
}

/// The delta and attribution rules themselves, kept pure so they can be tested
/// against synthetic instants (including both DST transitions) rather than
/// against the wall clock.
public enum HermesLedgerCursorRules {
    /// The largest value any single Hermes counter may hold. Mirrors
    /// `HermesSessionRules.canonicalTokenTotal`'s published bound so the ledger
    /// lane and the display lane reject the same rows.
    public static let maximumCounterValue: Int64 = 1_000_000_000_000

    /// The baseline for one `session_model_usage` row. `nil` when the row's own
    /// counters cannot be represented (the row is rejected by the reader before
    /// this point, so `nil` here is a defence, not a path).
    public static func basis(forModelRow row: HermesLedgerModelObservation) -> UsageLedgerCursorBasis? {
        guard let total = canonicalTotal(
            input: row.inputTokens,
            outputIncludingReasoning: row.outputTokens,
            cacheRead: row.cacheReadTokens,
            cacheWrite: row.cacheWriteTokens
        ) else { return nil }
        return UsageLedgerCursorBasis(
            itemCount: 1,
            totalTokens: total,
            inputTokens: row.inputTokens,
            outputTokens: row.outputTokens,
            cacheReadTokens: row.cacheReadTokens,
            cacheWriteTokens: row.cacheWriteTokens,
            apiCallCount: row.apiCallCount,
            // `session_model_usage` has no tool counter at all: unavailable, and
            // deliberately NOT a measured zero.
            toolCallCount: nil,
            activeMilliseconds: nil,
            reasoningTokens: row.reasoningTokens,
            estimatedCostMicroUSD: row.estimatedCostMicroUSD,
            actualCostMicroUSD: row.actualCostMicroUSD
        )
    }

    /// The baseline for one `sessions` row (the reconciliation/fallback lane).
    public static func basis(forSession row: HermesLedgerSessionObservation) -> UsageLedgerCursorBasis? {
        guard let input = row.inputTokens,
              let output = row.outputTokens,
              let cacheRead = row.cacheReadTokens,
              let cacheWrite = row.cacheWriteTokens else { return nil }
        guard let total = canonicalTotal(
            input: input,
            outputIncludingReasoning: output,
            cacheRead: cacheRead,
            cacheWrite: cacheWrite
        ) else { return nil }
        return UsageLedgerCursorBasis(
            itemCount: 1,
            totalTokens: total,
            inputTokens: input,
            outputTokens: output,
            cacheReadTokens: cacheRead,
            cacheWriteTokens: cacheWrite,
            apiCallCount: row.apiCallCount,
            toolCallCount: row.toolCallCount,
            activeMilliseconds: nil,
            reasoningTokens: row.reasoningTokens,
            estimatedCostMicroUSD: row.estimatedCostMicroUSD,
            actualCostMicroUSD: row.actualCostMicroUSD
        )
    }

    /// Hermes' persisted output total already includes reasoning tokens, so the
    /// canonical total is the four-counter sum and reasoning stays diagnostic.
    public static func canonicalTotal(
        input: Int64,
        outputIncludingReasoning: Int64,
        cacheRead: Int64,
        cacheWrite: Int64
    ) -> Int64? {
        let counters = [input, outputIncludingReasoning, cacheRead, cacheWrite]
        guard counters.allSatisfy({ (0...maximumCounterValue).contains($0) }) else { return nil }
        var total: Int64 = 0
        for counter in counters {
            let (next, overflow) = total.addingReportingOverflow(counter)
            guard !overflow, next <= maximumCounterValue else { return nil }
            total = next
        }
        return total
    }

    /// Difference one observation against its persisted baseline.
    public static func delta(
        stored: UsageLedgerCursorBasis?,
        current: UsageLedgerCursorBasis
    ) -> HermesLedgerBaselineDelta {
        var positive: [HermesLedgerBaselineField: Int64] = [:]
        var measured: [HermesLedgerBaselineField] = []
        var regressed: [HermesLedgerBaselineField] = []
        var unavailable: [HermesLedgerBaselineField] = []

        for field in HermesLedgerBaselineField.allCases {
            guard let currentValue = field.value(in: current) else { continue }
            guard let storedValue = stored.flatMap({ field.value(in: $0) }) else {
                unavailable.append(field)
                continue
            }
            measured.append(field)
            if currentValue < storedValue {
                regressed.append(field)
            } else if currentValue > storedValue {
                positive[field] = currentValue - storedValue
            }
        }
        return HermesLedgerBaselineDelta(
            positive: positive,
            measuredFields: measured,
            regressedFields: regressed,
            unavailableFields: unavailable
        )
    }

    /// The counters a delta publishes. A field the source reports on both sides
    /// is a MEASUREMENT (zero included); a field it does not report stays
    /// unavailable rather than becoming a zero.
    public static func counts(from delta: HermesLedgerBaselineDelta) -> UsageLedgerCounts {
        func value(_ field: HermesLedgerBaselineField) -> Int64? {
            guard delta.measuredFields.contains(field) else { return nil }
            return delta.positive[field] ?? 0
        }
        return UsageLedgerCounts(
            totalTokens: value(.totalTokens),
            inputTokens: value(.inputTokens),
            cacheReadTokens: value(.cacheReadTokens),
            cacheWriteTokens: value(.cacheWriteTokens),
            outputTokens: value(.outputTokens),
            reasoningTokens: value(.reasoningTokens),
            apiCallCount: value(.apiCallCount),
            toolCallCount: value(.toolCallCount),
            activeMilliseconds: value(.activeMilliseconds)
        )
    }

    /// The reported-cost delta in integer micro-USD, additive per kind.
    public static func moneyValues(
        from delta: HermesLedgerBaselineDelta
    ) -> (estimated: Int64?, actual: Int64?) {
        func value(_ field: HermesLedgerBaselineField) -> Int64? {
            guard delta.measuredFields.contains(field) else { return nil }
            return delta.positive[field] ?? 0
        }
        return (estimated: value(.estimatedCostMicroUSD), actual: value(.actualCostMicroUSD))
    }

    /// Day attribution. Half-open accounting-zone day bounds only: the day key comes from
    /// the instant, and `AccountingCalendar` owns the DST rules.
    public static func attribution(
        storedObservedAtMs: Int64?,
        currentMs: Int64
    ) -> HermesLedgerAttribution {
        let currentDay = AccountingCalendar.dayKey(forMs: currentMs)
        guard let storedObservedAtMs else { return .firstObservation(dayKey: currentDay) }
        let storedDay = AccountingCalendar.dayKey(forMs: storedObservedAtMs)
        guard storedDay != currentDay else { return .sameDay(dayKey: currentDay) }
        return .crossedDayBoundary(lastDayKey: storedDay, currentDayKey: currentDay)
    }

    /// Accrual inside one day bucket. A stored value is never dropped because a
    /// single tick could not report the column, and a nil means "unavailable".
    public static func accrued(_ stored: Int64?, _ tick: Int64?) -> Int64? {
        switch (stored, tick) {
        case (nil, nil): return nil
        case (let value?, nil): return value
        case (nil, let value?): return value
        case (let storedValue?, let tickValue?):
            let (sum, overflow) = storedValue.addingReportingOverflow(tickValue)
            // Overflow is impossible for bounded Hermes counters within one day,
            // and keeping the stored value is the fail-closed choice if it ever
            // were: never publish a wrapped number.
            return overflow ? storedValue : sum
        }
    }
}
