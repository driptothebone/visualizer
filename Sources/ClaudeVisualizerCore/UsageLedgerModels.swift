#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

// MARK: - Vocabulary

/// Which harness produced a measurement. `unknown` is the decode fallback for
/// values this build does not know: an unrecognized harness must never be
/// coerced into a known one.
public enum UsageHarness: String, CaseIterable, Sendable {
    case hermes
    case opencode
    case codexCLI
    case claudeCode
    /// Issue #5: Antigravity (`agy`) conversations, run from T3 Code or the
    /// Antigravity CLI. Which of the two ran it is the fact's measurement
    /// source; the provider (Google), the model and the route stay separate.
    /// An older build's ledger reads this raw value as `unknown`, and its
    /// lenient peer import skips such facts (never the whole document).
    case antigravity
    case unknown
}

/// How the usage was paid for. Orthogonal to the money labels: a
/// subscription-covered fact can still carry an API-price equivalent.
public enum BillingClass: String, CaseIterable, Sendable {
    case meteredAPI
    case subscriptionIncluded
    case localSelfHosted
    case unknown
}

/// How trustworthy a measurement is. `unavailable` is both the honest state for
/// "the source reported nothing" and the decode fallback for unknown values.
public enum MeasurementQuality: String, CaseIterable, Sendable {
    case exactSourceRecorded
    case reconstructed
    case estimated
    case lowerBound
    case unavailable
}

/// What a monetary amount MEANS. The kinds never merge: an API-price equivalent
/// for subscription usage is not spend, and a source-reported amount whose
/// semantics are unknown is not either.
public enum MoneyKind: String, CaseIterable, Sendable {
    case actualAPI
    case estimatedAPI
    case subscriptionAPIEquivalent
    case sourceReportedUnknown
    /// Account-scoped only: a fixed subscription fee lives in
    /// `subscription_fee`, never on a usage fact.
    case fixedSubscriptionFee
    /// Decode-only sentinel for money kinds this build does not understand.
    /// It can never be persisted.
    case unsupported

    /// The kinds a `usage_fact` may carry.
    public static let factAttachableKinds: [MoneyKind] = [
        .actualAPI, .estimatedAPI, .subscriptionAPIEquivalent, .sourceReportedUnknown,
    ]
}

/// Which period bucket a fact occupies. Exactly one grain per fact.
public enum UsageLedgerPeriodGrain: String, CaseIterable, Sendable {
    case day
    case week
}

extension UsageHarness: Codable {
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = UsageHarness(rawValue: raw) ?? .unknown
    }
}

extension BillingClass: Codable {
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = BillingClass(rawValue: raw) ?? .unknown
    }
}

extension MeasurementQuality: Codable {
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MeasurementQuality(rawValue: raw) ?? .unavailable
    }
}

extension MoneyKind: Codable {
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MoneyKind(rawValue: raw) ?? .unsupported
    }
}

extension UsageLedgerPeriodGrain: Codable {
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let grain = UsageLedgerPeriodGrain(rawValue: raw) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath,
                                      debugDescription: "unknown period grain \(raw)")
            )
        }
        self = grain
    }
}

// MARK: - Validation bounds

/// Hard bounds shared by the models, the store and the query layer.
public enum UsageLedgerLimits {
    public static let maximumIdentifierLength = 200
    public static let maximumMeasurementSourcesPerQuery = 64
    public static let maximumGroupingDimensions = 4
    public static let maximumGroupsOrRows = 5_000
    public static let maximumDayRangeDays = 400
    public static let maximumFixtureBytes = 2 * 1024 * 1024
    /// A legacy week id may differ from the accounting-zone week of its own
    /// `weekStart` by at most this many days (one ISO week: a Sunday-based
    /// machine-local start normalizes forward to the following Monday).
    public static let legacyWeekIdNormalizationWindowDays = 7
}

// MARK: - Fixed-point money

/// Non-negative signed 64-bit micro-USD. Integer-only: no binary floating
/// point value is ever persisted as money.
public struct MicroUSD: Equatable, Comparable, Sendable {
    public let value: Int64

    public init(_ value: Int64) throws {
        guard value >= 0 else { throw UsageLedgerError.negativeMoney(field: "amount_micro_usd") }
        self.value = value
    }

    private init(unchecked value: Int64) {
        self.value = value
    }

    public static let zero = MicroUSD(unchecked: 0)

    public static func < (lhs: MicroUSD, rhs: MicroUSD) -> Bool { lhs.value < rhs.value }
}

/// A rate expressed as integer micro-USD per one million tokens. Rates are
/// declared from integer literals or parsed decimal strings — never produced by
/// converting a source `Double` — so the persisted rate is exactly the
/// published price.
public struct MicroUSDRatePerMillionTokens: Equatable, Sendable {
    public let microUSDPerMillionTokens: Int64

    public init(microUSDPerMillionTokens: Int64) throws {
        guard microUSDPerMillionTokens >= 0 else {
            throw UsageLedgerError.negativeMoney(field: "rate_micro_usd_per_mtok")
        }
        self.microUSDPerMillionTokens = microUSDPerMillionTokens
    }

    /// Exact decimal parse. Rejects signs, exponents, separators that are not a
    /// decimal point, and any precision below one micro-USD (the value is never
    /// silently rounded).
    public init?(decimalString: String) {
        let trimmed = decimalString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var whole = ""
        var fraction = ""
        var seenPoint = false
        for character in trimmed {
            if character == "." {
                guard !seenPoint else { return nil }
                seenPoint = true
                continue
            }
            guard character.isASCII, character.isNumber else { return nil }
            if seenPoint { fraction.append(character) } else { whole.append(character) }
        }

        var fractionDigits = fraction
        if fractionDigits.count > 6 {
            let overflowDigits = fractionDigits.dropFirst(6)
            guard overflowDigits.allSatisfy({ $0 == "0" }) else { return nil }
            fractionDigits = String(fractionDigits.prefix(6))
        }
        let paddedFraction = fractionDigits.padding(toLength: 6, withPad: "0", startingAt: 0)

        let wholeLiteral = whole.isEmpty ? "0" : whole
        guard let wholeValue = Int64(wholeLiteral), let fractionValue = Int64(paddedFraction) else { return nil }
        let (scaled, overflow) = wholeValue.multipliedReportingOverflow(by: 1_000_000)
        guard !overflow else { return nil }
        let (total, addOverflow) = scaled.addingReportingOverflow(fractionValue)
        guard !addOverflow else { return nil }
        self.microUSDPerMillionTokens = total
    }

    private init(unchecked microUSDPerMillionTokens: Int64) {
        self.microUSDPerMillionTokens = microUSDPerMillionTokens
    }

    public static let zero = MicroUSDRatePerMillionTokens(unchecked: 0)
}

/// Integer money arithmetic. Products are accumulated in micro-USD x 1e6 and
/// divided exactly once, so a fact can drift by at most half a micro-USD
/// instead of once per component.
public enum UsageLedgerMoneyMath {
    public typealias Component = (tokens: Int64, rate: MicroUSDRatePerMillionTokens)

    public static func roundedMicroUSD(components: [Component]) throws -> Int64 {
        var total: Int64 = 0
        for component in components {
            guard component.tokens >= 0 else { throw UsageLedgerError.negativeCounter(field: "tokens") }
            let (product, multiplyOverflow) = component.tokens.multipliedReportingOverflow(
                by: component.rate.microUSDPerMillionTokens
            )
            guard !multiplyOverflow else { throw UsageLedgerError.arithmeticOverflow(field: "tokens_times_rate") }
            let (sum, addOverflow) = total.addingReportingOverflow(product)
            guard !addOverflow else { throw UsageLedgerError.arithmeticOverflow(field: "money_component_sum") }
            total = sum
        }
        return try roundedDivideByMillion(total)
    }

    public static func amount(components: [Component]) throws -> MicroUSD {
        try MicroUSD(roundedMicroUSD(components: components))
    }

    /// Half away from zero, at the fact boundary only. Inputs are non-negative,
    /// so truncation after adding half the divisor is exact.
    private static func roundedDivideByMillion(_ value: Int64) throws -> Int64 {
        let (shifted, overflow) = value.addingReportingOverflow(500_000)
        guard !overflow else { throw UsageLedgerError.arithmeticOverflow(field: "money_rounding") }
        return shifted / 1_000_000
    }
}

// MARK: - Counters

/// One fact's measured dimensions. `nil` means UNAVAILABLE (the source did not
/// report it) and is deliberately distinct from a measured `0`.
public struct UsageLedgerCounts: Equatable, Sendable {
    public var totalTokens: Int64?
    public var inputTokens: Int64?
    public var cacheReadTokens: Int64?
    public var cacheWriteTokens: Int64?
    public var outputTokens: Int64?
    public var reasoningTokens: Int64?
    public var apiCallCount: Int64?
    public var toolCallCount: Int64?
    public var activeMilliseconds: Int64?

    public init(
        totalTokens: Int64? = nil,
        inputTokens: Int64? = nil,
        cacheReadTokens: Int64? = nil,
        cacheWriteTokens: Int64? = nil,
        outputTokens: Int64? = nil,
        reasoningTokens: Int64? = nil,
        apiCallCount: Int64? = nil,
        toolCallCount: Int64? = nil,
        activeMilliseconds: Int64? = nil
    ) {
        self.totalTokens = totalTokens
        self.inputTokens = inputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.outputTokens = outputTokens
        self.reasoningTokens = reasoningTokens
        self.apiCallCount = apiCallCount
        self.toolCallCount = toolCallCount
        self.activeMilliseconds = activeMilliseconds
    }

    /// Ordered `(column, value)` pairs used by validation, SQL and digests.
    public var columns: [(name: String, value: Int64?)] {
        [
            ("total_tokens", totalTokens),
            ("input_tokens", inputTokens),
            ("cache_read_tokens", cacheReadTokens),
            ("cache_write_tokens", cacheWriteTokens),
            ("output_tokens", outputTokens),
            ("reasoning_tokens", reasoningTokens),
            ("api_call_count", apiCallCount),
            ("tool_call_count", toolCallCount),
            ("active_milliseconds", activeMilliseconds),
        ]
    }

    public var hasAnyValue: Bool {
        columns.contains { $0.value != nil }
    }
}

/// One typed monetary amount attached to a fact.
public struct UsageLedgerMoneyAmount: Equatable, Sendable {
    public let kind: MoneyKind
    public let amount: MicroUSD

    public init(kind: MoneyKind, amount: MicroUSD) {
        self.kind = kind
        self.amount = amount
    }
}

// MARK: - Fact

/// One validated usage measurement.
///
/// Logical identity is `installation_id x measurement_source x source_event_id`
/// within a period grain; `source_revision` is caller-supplied, monotonic for
/// that identity, and never derived from wall-clock time.
public struct UsageLedgerFact: Equatable, Sendable {
    public var installationID: String
    public var measurementSource: String
    public var sourceEventID: String
    public var sourceRevision: Int64
    public var harness: UsageHarness
    public var profileID: String?
    public var projectID: String?
    /// Optional validated peer display labels. Never identity or digest inputs.
    public var profileName: String? = nil
    public var projectName: String? = nil
    public var parentSessionID: String?
    public var childSessionID: String?
    public var provider: String
    public var model: String
    public var billingClass: BillingClass
    public var quality: MeasurementQuality
    public var periodGrain: UsageLedgerPeriodGrain
    public var dayKey: String?
    public var weekKey: String?
    public var counts: UsageLedgerCounts
    public var money: [UsageLedgerMoneyAmount]
    public var pricingSnapshotID: String?
    public var sourceAtMs: Int64
    public var observedAtMs: Int64

    public init(
        installationID: String,
        measurementSource: String,
        sourceEventID: String,
        sourceRevision: Int64,
        harness: UsageHarness,
        profileID: String? = nil,
        projectID: String? = nil,
        parentSessionID: String? = nil,
        childSessionID: String? = nil,
        provider: String,
        model: String,
        billingClass: BillingClass,
        quality: MeasurementQuality,
        periodGrain: UsageLedgerPeriodGrain,
        dayKey: String? = nil,
        weekKey: String? = nil,
        counts: UsageLedgerCounts,
        money: [UsageLedgerMoneyAmount] = [],
        pricingSnapshotID: String? = nil,
        sourceAtMs: Int64,
        observedAtMs: Int64
    ) {
        self.installationID = installationID
        self.measurementSource = measurementSource
        self.sourceEventID = sourceEventID
        self.sourceRevision = sourceRevision
        self.harness = harness
        self.profileID = harness == .hermes ? profileID : nil
        self.projectID = projectID ?? (harness == .hermes ? nil : profileID)
        self.parentSessionID = parentSessionID
        self.childSessionID = childSessionID
        self.provider = provider
        self.model = model
        self.billingClass = billingClass
        self.quality = quality
        self.periodGrain = periodGrain
        self.dayKey = dayKey
        self.weekKey = weekKey
        self.counts = counts
        self.money = money
        self.pricingSnapshotID = pricingSnapshotID
        self.sourceAtMs = sourceAtMs
        self.observedAtMs = observedAtMs
    }

    /// The grain bucket this fact occupies (`day_key` or `week_key`).
    public var periodKey: String {
        periodGrain == .day ? (dayKey ?? "") : (weekKey ?? "")
    }

    /// Canonical digest of the validated content. Money rows are ordered by
    /// kind, and every dimension is length-prefixed, so two semantically equal
    /// facts always digest equally while any real change does not.
    public var contentDigest: String {
        var lines: [String] = []
        func append(_ name: String, _ value: String) {
            lines.append("\(name)=\(value.count):\(value)")
        }
        append("installation_id", installationID)
        append("measurement_source", measurementSource)
        append("source_event_id", sourceEventID)
        append("source_revision", String(sourceRevision))
        append("harness", harness.rawValue)
        // Project is mutable attribution, not measurement identity. Keeping it
        // out allows enrichment and migration without revision conflicts.
        append("profile_id", harness == .hermes ? (profileID ?? "-") : "-")
        append("parent_session_id", parentSessionID ?? "-")
        append("child_session_id", childSessionID ?? "-")
        append("provider", provider)
        append("model", model)
        append("billing_class", billingClass.rawValue)
        append("quality", quality.rawValue)
        append("period_grain", periodGrain.rawValue)
        append("day_key", dayKey ?? "-")
        append("week_key", weekKey ?? "-")
        for column in counts.columns {
            append(column.name, column.value.map(String.init) ?? "-")
        }
        for row in money.sorted(by: { $0.kind.rawValue < $1.kind.rawValue }) {
            append("money.\(row.kind.rawValue)", String(row.amount.value))
        }
        append("pricing_snapshot_id", pricingSnapshotID ?? "-")
        append("source_at_ms", String(sourceAtMs))
        append("observed_at_ms", String(observedAtMs))
        let canonical = lines.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Full validation. The store calls this for every fact in a batch BEFORE
    /// it touches SQLite, so an invalid batch never mutates the ledger.
    public func validate() throws {
        try Self.validateIdentifier(installationID, field: "installation_id", required: true)
        try Self.validateIdentifier(measurementSource, field: "measurement_source", required: true)
        try Self.validateIdentifier(sourceEventID, field: "source_event_id", required: true)
        try Self.validateIdentifier(provider, field: "provider", required: true)
        try Self.validateIdentifier(model, field: "model", required: true)
        try Self.validateIdentifier(profileID, field: "profile_id", required: false)
        try Self.validateIdentifier(projectID, field: "project_id", required: false)
        try Self.validateIdentifier(parentSessionID, field: "parent_session_id", required: false)
        try Self.validateIdentifier(childSessionID, field: "child_session_id", required: false)
        try Self.validateIdentifier(pricingSnapshotID, field: "pricing_snapshot_id", required: false)

        guard sourceRevision >= 0 else { throw UsageLedgerError.negativeRevision(field: "source_revision") }
        guard sourceAtMs >= 0 else { throw UsageLedgerError.negativeTimestamp(field: "source_at_ms") }
        guard observedAtMs >= 0 else { throw UsageLedgerError.negativeTimestamp(field: "observed_at_ms") }

        for column in counts.columns {
            if let value = column.value, value < 0 {
                throw UsageLedgerError.negativeCounter(field: column.name)
            }
        }

        var seenKinds = Set<MoneyKind>()
        for row in money {
            guard MoneyKind.factAttachableKinds.contains(row.kind) else {
                throw UsageLedgerError.unattachableMoneyKind(row.kind.rawValue)
            }
            guard seenKinds.insert(row.kind).inserted else {
                throw UsageLedgerError.duplicateMoneyKind(row.kind.rawValue)
            }
        }

        switch periodGrain {
        case .day:
            guard weekKey == nil else {
                throw UsageLedgerError.grainExclusivityViolation(grain: periodGrain.rawValue)
            }
            guard let dayKey else {
                throw UsageLedgerError.grainExclusivityViolation(grain: periodGrain.rawValue)
            }
            guard AccountingCalendar.isValidDayKey(dayKey) else {
                throw UsageLedgerError.invalidPeriodKey(field: "day_key", value: dayKey)
            }
            guard dayKey == AccountingCalendar.dayKey(forMs: sourceAtMs) else {
                throw UsageLedgerError.periodKeyMismatch(field: "day_key")
            }
        case .week:
            guard dayKey == nil else {
                throw UsageLedgerError.grainExclusivityViolation(grain: periodGrain.rawValue)
            }
            guard let weekKey else {
                throw UsageLedgerError.grainExclusivityViolation(grain: periodGrain.rawValue)
            }
            guard AccountingCalendar.isValidWeekKey(weekKey) else {
                throw UsageLedgerError.invalidPeriodKey(field: "week_key", value: weekKey)
            }
            guard weekKey == AccountingCalendar.weekKey(forMs: sourceAtMs) else {
                throw UsageLedgerError.periodKeyMismatch(field: "week_key")
            }
        }

        guard quality != .unavailable else {
            throw UsageLedgerError.emptyMeasurement(field: "quality")
        }
        guard counts.hasAnyValue || !money.isEmpty else {
            throw UsageLedgerError.emptyMeasurement(field: "measurement")
        }
    }

    static func validateIdentifier(_ value: String?, field: String, required: Bool) throws {
        guard let value else {
            if required { throw UsageLedgerError.blankIdentifier(field: field) }
            return
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw UsageLedgerError.blankIdentifier(field: field) }
        guard value.count <= UsageLedgerLimits.maximumIdentifierLength else {
            throw UsageLedgerError.overlongIdentifier(field: field)
        }
        let isWellFormed = value.unicodeScalars.allSatisfy { scalar in
            !CharacterSet.controlCharacters.contains(scalar)
        }
        guard isWellFormed else { throw UsageLedgerError.malformedIdentifier(field: field) }
    }
}

// MARK: - Errors

/// Typed ledger failures. `LocalizedError` text is for diagnostics only — the
/// cases are the contract callers switch on.
public enum UsageLedgerError: Error, Equatable, Sendable {
    case invalidArgument(String)
    case blankIdentifier(field: String)
    case overlongIdentifier(field: String)
    case malformedIdentifier(field: String)
    case negativeCounter(field: String)
    case negativeRevision(field: String)
    case negativeTimestamp(field: String)
    case negativeMoney(field: String)
    case arithmeticOverflow(field: String)
    case invalidPeriodKey(field: String, value: String)
    case periodKeyMismatch(field: String)
    case grainExclusivityViolation(grain: String)
    case duplicateMoneyKind(String)
    case unattachableMoneyKind(String)
    case emptyMeasurement(field: String)
    case missingPeriodRange(grain: String)
    case emptyMeasurementSourceAllowlist
    case tooManyMeasurementSources(Int)
    case tooManyGroupings(Int)
    case limitTooLarge(Int)
    case dayRangeTooLong(Int)
    case unknownGroupingDimension(String)
    case unknownInstallation(String)
    case unavailableDirectory(path: String)
    case insecurePermissions(path: String, mode: Int)
    case unsupportedSchemaVersion(found: Int, supported: Int)
    case migrationFailed(version: Int, reason: String)
    case revisionConflict(identity: String)
    case staleCursorRevision(adapterID: String, cursorID: String, incoming: Int64, stored: Int64)
    case cursorRevisionConflict(adapterID: String, cursorID: String)
    case sqlite(code: Int32, message: String)
    case notOpen
    case oversizeInput(actual: Int, maximum: Int)
    case pathTraversalIdentifier(String)
    case unsupportedLegacyShape(String)
    case legacyWeekDisagreement(legacyWeekID: String, derivedWeekKey: String)
    case nonFiniteLegacyAmount(field: String)
    case legacyAmountOutOfRange(field: String)
    case contradictoryFixture(String)
    case invalidLimit(Int)
    /// Plan 12: a mutating call on a store opened by `openReadOnly(path:)`.
    /// Distinct from a driver refusal: it is this type's own contract.
    case readOnlyStore
    /// Plan 12: a read-only open failed. The reason is a bounded token — never
    /// the path that was tried, which would leak where the ledger lives.
    case readOnlyUnavailable(reason: String)
    case weekRangeTooLong(Int)
    case incompatibleGrouping(grain: String, dimension: String)
}

/// Without this, `localizedDescription` is Foundation's bare
/// "UsageLedgerError error 0". Argument refusals carry text written for the
/// person (project/group editing, CLI); everything else keeps its diagnostic.
extension UsageLedgerError: LocalizedError {
    public var errorDescription: String? {
        if case .invalidArgument(let detail) = self { return detail }
        return description
    }
}

extension UsageLedgerError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalidArgument(let detail): return "invalid argument: \(detail)"
        case .readOnlyStore: return "store was opened read-only"
        case .readOnlyUnavailable(let reason): return "read-only open unavailable: \(reason)"
        case .blankIdentifier(let field): return "blank identifier: \(field)"
        case .overlongIdentifier(let field): return "overlong identifier: \(field)"
        case .malformedIdentifier(let field): return "malformed identifier: \(field)"
        case .negativeCounter(let field): return "negative counter: \(field)"
        case .negativeRevision(let field): return "negative revision: \(field)"
        case .negativeTimestamp(let field): return "negative timestamp: \(field)"
        case .negativeMoney(let field): return "negative money: \(field)"
        case .arithmeticOverflow(let field): return "arithmetic overflow: \(field)"
        case .invalidPeriodKey(let field, let value): return "invalid period key: \(field)=\(value)"
        case .periodKeyMismatch(let field): return "period key contradicts its source instant: \(field)"
        case .grainExclusivityViolation(let grain): return "grain exclusivity violation: \(grain)"
        case .duplicateMoneyKind(let kind): return "duplicate money kind: \(kind)"
        case .unattachableMoneyKind(let kind): return "money kind cannot attach to a usage fact: \(kind)"
        case .emptyMeasurement(let field): return "empty measurement: \(field)"
        case .missingPeriodRange(let grain): return "missing closed period range for grain: \(grain)"
        case .emptyMeasurementSourceAllowlist: return "measurement source allowlist must not be empty"
        case .tooManyMeasurementSources(let count): return "too many measurement sources: \(count)"
        case .tooManyGroupings(let count): return "too many grouping dimensions: \(count)"
        case .limitTooLarge(let limit): return "limit too large: \(limit)"
        case .dayRangeTooLong(let days): return "day range too long: \(days)"
        case .unknownGroupingDimension(let name): return "unknown grouping dimension: \(name)"
        case .unknownInstallation(let id): return "unknown installation: \(id)"
        case .unavailableDirectory(let path): return "ledger directory unavailable: \(path)"
        case .insecurePermissions(let path, let mode): return "insecure ledger permissions: \(path) mode \(String(mode, radix: 8))"
        case .unsupportedSchemaVersion(let found, let supported):
            return "unsupported ledger schema version \(found) (supported: \(supported))"
        case .migrationFailed(let version, let reason): return "migration to v\(version) failed: \(reason)"
        case .revisionConflict(let identity): return "conflicting revision for \(identity)"
        case .staleCursorRevision(let adapterID, let cursorID, let incoming, let stored):
            return "stale cursor revision for \(adapterID)/\(cursorID): incoming \(incoming) < stored \(stored)"
        case .cursorRevisionConflict(let adapterID, let cursorID):
            return "conflicting cursor revision for \(adapterID)/\(cursorID)"
        case .sqlite(let code, let message): return "sqlite error \(code): \(message)"
        case .notOpen: return "ledger store is closed"
        case .oversizeInput(let actual, let maximum): return "input too large: \(actual) > \(maximum)"
        case .pathTraversalIdentifier(let value): return "path traversal in identifier: \(value)"
        case .unsupportedLegacyShape(let detail): return "unsupported legacy shape: \(detail)"
        case .legacyWeekDisagreement(let legacy, let derived):
            return "legacy week id \(legacy) disagrees with the accounting-zone week \(derived)"
        case .nonFiniteLegacyAmount(let field):
            return "legacy amount is not finite: \(field)"
        case .legacyAmountOutOfRange(let field):
            return "legacy amount is outside the micro-USD range: \(field)"
        case .invalidLimit(let limit):
            return "invalid query limit \(limit): the limit must be between 1 and \(UsageLedgerQueryLimits.maximumLimit)"
        case .weekRangeTooLong(let weeks):
            return "week range too long \(weeks): the cap is \(UsageLedgerQueryLimits.maximumWeekRange) weeks"
        case .incompatibleGrouping(let grain, let dimension):
            return "grouping by \(dimension) is not available for \(grain)-grain rows"
        case .contradictoryFixture(let detail): return "contradictory fixture: \(detail)"
        }
    }
}

// MARK: - Write results and cumulative-source cursors

/// What happened to one fact in an `apply` batch.
public enum UsageLedgerFactOutcome: Equatable, Sendable {
    case inserted
    case noOp
    case replaced
    case stale
    case conflictRejected

    /// True only for outcomes that changed the ledger.
    public var persisted: Bool {
        self == .inserted || self == .replaced
    }
}

/// What happened to the cumulative-source baseline in the same batch.
public enum UsageLedgerCursorOutcome: Equatable, Sendable {
    case inserted
    case advanced
    case noOp
}

/// Per-batch receipt. Order matches the submitted facts.
public struct UsageLedgerApplyResult: Equatable, Sendable {
    public let outcomes: [UsageLedgerFactOutcome]
    public let cursorOutcome: UsageLedgerCursorOutcome?

    public init(outcomes: [UsageLedgerFactOutcome], cursorOutcome: UsageLedgerCursorOutcome?) {
        self.outcomes = outcomes
        self.cursorOutcome = cursorOutcome
    }

    public var persistedCount: Int { outcomes.filter(\.persisted).count }
    public var insertedCount: Int { outcomes.filter { $0 == .inserted }.count }
    public var replacedCount: Int { outcomes.filter { $0 == .replaced }.count }
    public var noOpCount: Int { outcomes.filter { $0 == .noOp }.count }
    public var staleCount: Int { outcomes.filter { $0 == .stale }.count }
    public var conflictCount: Int { outcomes.filter { $0 == .conflictRejected }.count }
}

/// Bounded numeric baseline for a cumulative source. Deliberately NOT free-form:
/// a cursor carries counters, never a path, a JSON blob or prose.
public struct UsageLedgerCursorBasis: Equatable, Sendable {
    public var itemCount: Int64?
    public var totalTokens: Int64?
    public var inputTokens: Int64?
    public var outputTokens: Int64?
    public var cacheReadTokens: Int64?
    public var cacheWriteTokens: Int64?
    public var apiCallCount: Int64?
    public var toolCallCount: Int64?
    public var activeMilliseconds: Int64?
    /// Diagnostic reasoning counter. Never summed into any total.
    public var reasoningTokens: Int64?
    /// Reported cost baselines, integer micro-USD (schema v2). They exist so a
    /// cumulative-cost source can publish an EXACT reported delta without
    /// overloading a token/call counter with dollars.
    public var estimatedCostMicroUSD: Int64?
    public var actualCostMicroUSD: Int64?

    public init(
        itemCount: Int64? = nil,
        totalTokens: Int64? = nil,
        inputTokens: Int64? = nil,
        outputTokens: Int64? = nil,
        cacheReadTokens: Int64? = nil,
        cacheWriteTokens: Int64? = nil,
        apiCallCount: Int64? = nil,
        toolCallCount: Int64? = nil,
        activeMilliseconds: Int64? = nil,
        reasoningTokens: Int64? = nil,
        estimatedCostMicroUSD: Int64? = nil,
        actualCostMicroUSD: Int64? = nil
    ) {
        self.itemCount = itemCount
        self.totalTokens = totalTokens
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.apiCallCount = apiCallCount
        self.toolCallCount = toolCallCount
        self.activeMilliseconds = activeMilliseconds
        self.reasoningTokens = reasoningTokens
        self.estimatedCostMicroUSD = estimatedCostMicroUSD
        self.actualCostMicroUSD = actualCostMicroUSD
    }

    /// Ordered (column, value) pairs used by the store: static column names,
    /// bound values. Order is append-only — the store binds by this order.
    public var columns: [(name: String, value: Int64?)] {
        [
            ("item_count", itemCount),
            ("total_tokens", totalTokens),
            ("input_tokens", inputTokens),
            ("output_tokens", outputTokens),
            ("cache_read_tokens", cacheReadTokens),
            ("cache_write_tokens", cacheWriteTokens),
            ("api_call_count", apiCallCount),
            ("tool_call_count", toolCallCount),
            ("active_milliseconds", activeMilliseconds),
            ("reasoning_tokens", reasoningTokens),
            ("estimated_cost_micro_usd", estimatedCostMicroUSD),
            ("actual_cost_micro_usd", actualCostMicroUSD),
        ]
    }

    /// Canonical digest: equal baselines digest equally even when the caller
    /// rebuilt the struct, so a re-read of unchanged source state is a no-op.
    public var contentDigest: String {
        let canonical = columns
            .map { "\($0.name)=\($0.value.map(String.init) ?? "-")" }
            .joined(separator: "\n")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func validate() throws {
        for column in columns {
            if let value = column.value, value < 0 {
                throw UsageLedgerError.negativeCounter(field: "cursor.\(column.name)")
            }
        }
    }

    public var hasAnyValue: Bool {
        columns.contains { $0.value != nil }
    }
}

/// Where an APPEND-ONLY transcript source was last read to (schema v4, s127).
///
/// A JSONL transcript is not a cumulative counter: its baseline is a byte
/// position plus the few bounded values a read that resumes mid-file needs.
/// The meaning of the three `carry*` values is adapter-defined and documented
/// by the lane that writes them (`CLILedgerIngestion`); they are bounded
/// identifiers, never prose, paths or payload.
public struct UsageLedgerTranscriptPosition: Equatable, Sendable {
    /// End of the last COMPLETE line consumed. A partial trailing line is never
    /// consumed, so the next read starts on a line boundary.
    public var byteOffset: Int64
    /// The file size and modification stamp this position is CURRENT for; an
    /// unchanged pair means there is nothing new to read. A read that stopped
    /// on a byte budget records the end of the prefix it accounted for rather
    /// than the file's size, so the file still reads as changed.
    public var sourceSizeBytes: Int64
    public var sourceModifiedMs: Int64
    /// A bounded identity token (≤ 64 characters).
    public var carryIdentity: String?
    /// The model in force at `byteOffset` (≤ 200 characters).
    public var carryModel: String?
    /// The project label in force at `byteOffset` (≤ 200 characters).
    public var carryLabel: String?
    /// An instant the carried state refers to, epoch milliseconds.
    public var carryAtMs: Int64?

    public static let maximumCarryIdentityLength = 64

    public init(
        byteOffset: Int64,
        sourceSizeBytes: Int64,
        sourceModifiedMs: Int64,
        carryIdentity: String? = nil,
        carryModel: String? = nil,
        carryLabel: String? = nil,
        carryAtMs: Int64? = nil
    ) {
        self.byteOffset = byteOffset
        self.sourceSizeBytes = sourceSizeBytes
        self.sourceModifiedMs = sourceModifiedMs
        self.carryIdentity = carryIdentity
        self.carryModel = carryModel
        self.carryLabel = carryLabel
        self.carryAtMs = carryAtMs
    }

    var canonical: String {
        [
            "byte_offset=\(byteOffset)",
            "source_size_bytes=\(sourceSizeBytes)",
            "source_modified_ms=\(sourceModifiedMs)",
            "carry_identity=\(carryIdentity.map { "\($0.count):\($0)" } ?? "-")",
            "carry_model=\(carryModel.map { "\($0.count):\($0)" } ?? "-")",
            "carry_label=\(carryLabel.map { "\($0.count):\($0)" } ?? "-")",
            "carry_at_ms=\(carryAtMs.map(String.init) ?? "-")",
        ].joined(separator: "\n")
    }

    public func validate() throws {
        guard byteOffset >= 0 else { throw UsageLedgerError.negativeCounter(field: "cursor.byte_offset") }
        guard sourceSizeBytes >= 0 else { throw UsageLedgerError.negativeCounter(field: "cursor.source_size_bytes") }
        guard sourceModifiedMs >= 0 else { throw UsageLedgerError.negativeTimestamp(field: "cursor.source_modified_ms") }
        if let carryAtMs, carryAtMs < 0 { throw UsageLedgerError.negativeTimestamp(field: "cursor.carry_at_ms") }
        try UsageLedgerFact.validateIdentifier(carryIdentity, field: "cursor.carry_identity", required: false)
        if let carryIdentity, carryIdentity.count > Self.maximumCarryIdentityLength {
            throw UsageLedgerError.overlongIdentifier(field: "cursor.carry_identity")
        }
        try UsageLedgerFact.validateIdentifier(carryModel, field: "cursor.carry_model", required: false)
        try UsageLedgerFact.validateIdentifier(carryLabel, field: "cursor.carry_label", required: false)
    }
}

/// A monotonic revision of a cumulative source plus its bounded baseline. A
/// lower baseline is only ever accepted behind a strictly newer revision: the
/// reset is explicit, never a silent rebaseline.
public struct UsageLedgerCursorUpdate: Equatable, Sendable {
    public var adapterID: String
    public var cursorID: String
    public var sourceRevision: Int64
    public var basis: UsageLedgerCursorBasis
    public var observedAtMs: Int64
    /// The bounded fingerprint of the SOURCE SCHEMA this baseline was taken
    /// under. A change here is a rebaseline (zero delta), never a usage delta:
    /// counters read under two different schemas are not comparable, and an
    /// optional column that appeared after the baseline would otherwise stay
    /// unavailable forever or fold into an unrelated later delta.
    public var schemaEpoch: String?
    /// The read position of an append-only transcript source (schema v4).
    /// `nil` for every cumulative-counter lane.
    public var transcript: UsageLedgerTranscriptPosition?

    public init(
        adapterID: String,
        cursorID: String,
        sourceRevision: Int64,
        basis: UsageLedgerCursorBasis,
        observedAtMs: Int64,
        schemaEpoch: String? = nil,
        transcript: UsageLedgerTranscriptPosition? = nil
    ) {
        self.adapterID = adapterID
        self.cursorID = cursorID
        self.sourceRevision = sourceRevision
        self.basis = basis
        self.observedAtMs = observedAtMs
        self.schemaEpoch = schemaEpoch
        self.transcript = transcript
    }

    /// The basis digest for a counter lane (unchanged since v1), and a digest
    /// over the basis AND the position for a transcript lane, so a replay of
    /// one revision with a different position is a conflict, not a no-op.
    public var contentDigest: String {
        guard let transcript else { return basis.contentDigest }
        let canonical = basis.contentDigest + "\n" + transcript.canonical
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func validate() throws {
        try UsageLedgerFact.validateIdentifier(adapterID, field: "adapter_id", required: true)
        try UsageLedgerFact.validateIdentifier(cursorID, field: "cursor_id", required: true)
        guard sourceRevision >= 0 else { throw UsageLedgerError.negativeRevision(field: "cursor.source_revision") }
        guard observedAtMs >= 0 else { throw UsageLedgerError.negativeTimestamp(field: "cursor.observed_at_ms") }
        if let schemaEpoch {
            try UsageLedgerFact.validateIdentifier(schemaEpoch, field: "cursor.schema_epoch", required: false)
        }
        try basis.validate()
        try transcript?.validate()
    }
}

/// A stored fact, read back for adapter resumption. Cumulative lanes must be
/// able to ACCRUE their day bucket (a day fact holds the day's whole accepted
/// delta, replaced at revision+1), so the planner reads the stored counters and
/// money rows before planning the replacement.
public struct UsageLedgerStoredFactState: Equatable, Sendable {
    public let revision: Int64
    public let contentDigest: String
    public let counts: UsageLedgerCounts
    public let money: [UsageLedgerMoneyAmount]
    /// The pricing snapshot the stored fact's Visualizer estimate was taken
    /// from, or nil when it carries none. A cumulative lane needs it to tell
    /// its own list-price estimate (recomputed from the accrued day) apart
    /// from source-reported amounts (which accrue).
    public let pricingSnapshotID: String?
    /// The stored fact's quality, so an accruing lane never upgrades a day it
    /// already marked weaker (an `estimated` spread stays `estimated`).
    public let quality: MeasurementQuality?
    /// The stored fact's billing route (provider and billing class), so a
    /// lane whose route evidence is only good from some time on keeps the
    /// route it proved when it first wrote the fact (issue #5, Antigravity
    /// sign-in) instead of re-deriving it from today's settings.
    public let provider: String?
    public let billingClass: BillingClass?

    public init(
        revision: Int64,
        contentDigest: String,
        counts: UsageLedgerCounts,
        money: [UsageLedgerMoneyAmount],
        pricingSnapshotID: String? = nil,
        quality: MeasurementQuality? = nil,
        provider: String? = nil,
        billingClass: BillingClass? = nil
    ) {
        self.revision = revision
        self.contentDigest = contentDigest
        self.counts = counts
        self.money = money
        self.pricingSnapshotID = pricingSnapshotID
        self.quality = quality
        self.provider = provider
        self.billingClass = billingClass
    }
}

extension MeasurementQuality {
    /// Weakest first: a block is only as good as its weakest measurement.
    static let strengthOrder: [MeasurementQuality] = [
        .unavailable, .lowerBound, .estimated, .reconstructed, .exactSourceRecorded,
    ]

    /// The weakest of `qualities` (`unavailable` when empty).
    public static func weakest(_ qualities: [MeasurementQuality]) -> MeasurementQuality {
        qualities.min { lhs, rhs in
            (strengthOrder.firstIndex(of: lhs) ?? 0) < (strengthOrder.firstIndex(of: rhs) ?? 0)
        } ?? .unavailable
    }
}

extension UsageLedgerCursorBasis {
    /// The same shape with every REPORTED field set to zero (an absent field
    /// stays absent), so differencing against it yields the whole amount.
    public var zeroed: UsageLedgerCursorBasis {
        var copy = self
        func zero(_ keyPath: WritableKeyPath<UsageLedgerCursorBasis, Int64?>) {
            if copy[keyPath: keyPath] != nil { copy[keyPath: keyPath] = 0 }
        }
        zero(\.itemCount); zero(\.totalTokens); zero(\.inputTokens); zero(\.outputTokens)
        zero(\.cacheReadTokens); zero(\.cacheWriteTokens); zero(\.apiCallCount); zero(\.toolCallCount)
        zero(\.activeMilliseconds); zero(\.reasoningTokens)
        zero(\.estimatedCostMicroUSD); zero(\.actualCostMicroUSD)
        return copy
    }
}

/// A stored baseline, read back for adapter resumption and diagnostics.
public struct UsageLedgerCursorRecord: Equatable, Sendable {
    public let adapterID: String
    public let cursorID: String
    public let sourceRevision: Int64
    public let contentDigest: String
    public let observedAtMs: Int64
    public let basis: UsageLedgerCursorBasis
    /// The bounded source-schema fingerprint this baseline was taken under.
    public let schemaEpoch: String?
    /// The transcript read position (schema v4); nil for counter lanes.
    public let transcript: UsageLedgerTranscriptPosition?

    public init(
        adapterID: String,
        cursorID: String,
        sourceRevision: Int64,
        contentDigest: String,
        observedAtMs: Int64,
        basis: UsageLedgerCursorBasis,
        schemaEpoch: String? = nil,
        transcript: UsageLedgerTranscriptPosition? = nil
    ) {
        self.adapterID = adapterID
        self.cursorID = cursorID
        self.sourceRevision = sourceRevision
        self.contentDigest = contentDigest
        self.observedAtMs = observedAtMs
        self.basis = basis
        self.schemaEpoch = schemaEpoch
        self.transcript = transcript
    }
}

/// One durable, typed coverage notice.
///
/// A cumulative delta that crosses local midnight cannot be split between two
/// days, so it is never attributed to either: the baseline still advances (the
/// usage can never be re-attributed) and the amount is recorded here as an
/// unattributed LOWER BOUND. Without a durable row the evidence would be lost
/// the moment the baseline advanced, and a later query surface could never tell
/// a genuinely empty day from a day that provably omits part of its usage.
///
/// The row is deliberately NOT a usage fact: it carries no grain, no quality and
/// no provider/model dimensions, so it can never be summed into a day or a week.
/// `dayKey` is the day the gap was OBSERVED on, which is what makes the notice
/// addressable — it is not a claim that the tokens belong to that day.
public struct UsageLedgerCoverageEvent: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable, CaseIterable {
        /// A crossed-midnight gap: known to exist, not attributable to any day.
        case unattributedCrossedDay = "unattributed_crossed_day"
    }

    public let installationID: String
    public let measurementSource: String
    public let adapterID: String
    public let cursorID: String
    public let kind: Kind
    public let dayKey: String
    public let totalTokens: Int64
    public let observedAtMs: Int64

    public init(
        installationID: String,
        measurementSource: String,
        adapterID: String,
        cursorID: String,
        kind: Kind,
        dayKey: String,
        totalTokens: Int64,
        observedAtMs: Int64
    ) {
        self.installationID = installationID
        self.measurementSource = measurementSource
        self.adapterID = adapterID
        self.cursorID = cursorID
        self.kind = kind
        self.dayKey = dayKey
        self.totalTokens = totalTokens
        self.observedAtMs = observedAtMs
    }

    public var contentDigest: String {
        let canonical = [
            ("installation_id", installationID),
            ("measurement_source", measurementSource),
            ("adapter_id", adapterID),
            ("cursor_id", cursorID),
            ("coverage_kind", kind.rawValue),
            ("day_key", dayKey),
            ("total_tokens", String(totalTokens)),
        ]
        .map { "\($0.0)=\($0.1.count):\($0.1)" }
        .joined(separator: "\n")
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func validate() throws {
        try UsageLedgerFact.validateIdentifier(installationID, field: "installation_id", required: true)
        try UsageLedgerFact.validateIdentifier(measurementSource, field: "measurement_source", required: true)
        try UsageLedgerFact.validateIdentifier(adapterID, field: "adapter_id", required: true)
        try UsageLedgerFact.validateIdentifier(cursorID, field: "cursor_id", required: true)
        try UsageLedgerFact.validateIdentifier(dayKey, field: "coverage.day_key", required: true)
        guard AccountingCalendar.date(fromDayKey: dayKey) != nil else {
            throw UsageLedgerError.invalidArgument("coverage day_key is not an accounting-zone day")
        }
        guard totalTokens >= 0 else { throw UsageLedgerError.negativeCounter(field: "coverage.total_tokens") }
        guard observedAtMs >= 0 else { throw UsageLedgerError.negativeTimestamp(field: "coverage.observed_at_ms") }
    }
}

/// The outcome of writing one coverage notice: a notice for a (key, kind, day)
/// triple is written once and replaced, never accrued, so re-observing the same
/// close-out can never double-count.
public enum UsageLedgerCoverageOutcome: Equatable, Sendable {
    case recorded
    case replaced
}
