#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

// MARK: - Legacy weekly shapes, lanes and vocabulary (Plan 2, Task 6)

/// Which legacy on-disk weekly shape a fixture carries.
///
/// The three shapes are the ones the app already persists today:
/// `WeeklyAccumulator` (`weekly-stats.json` and its per-provider siblings),
/// `WeeklySnapshot` (`weekly-reports/<weekId>.json`) and the Core
/// `HermesWeeklyLedger`. `WeeklyAccumulator`/`WeeklySnapshot` are APP-target
/// types, so Core cannot decode them directly: this file owns bounded DTOs that
/// read only the fields the ledger is allowed to keep. The DTOs are decoded with
/// a DEFAULT `JSONDecoder`, because the app encodes them with a default
/// `JSONEncoder` — every legacy `Date` is a `Double` second count since
/// 2001-01-01, never an ISO-8601 string.
public enum UsageLedgerLegacyShape: String, CaseIterable, Sendable {
    case weeklyAccumulator = "weekly-accumulator"
    case weeklySnapshot = "weekly-snapshot"
    case hermesWeeklyLedger = "hermes-weekly-ledger"
}

/// The provider lane a legacy file belongs to. This is the ONLY place a fact's
/// provider may come from: the `WeeklyAccumulator` payload deliberately omits
/// `provider` (it is not one of its `CodingKeys`), so a provider read out of the
/// file would be an invented one.
///
/// Money semantics are fixed per lane and evidence-backed:
///   - Claude Code and Codex weekly files are persisted from subscription
///     sessions, so their stored cost is an API-price EQUIVALENT, never spend;
///   - OpenCode's weekly cost is a source-reported number whose semantics this
///     repo has not established, so it stays `sourceReportedUnknown`;
///   - the Hermes ledger's `estimatedCostUSD` is an explicit published-rate
///     estimate, so it is `estimatedAPI`.
public enum UsageLedgerLegacyLane: String, CaseIterable, Sendable {
    case claude
    case codex
    case opencode
    case hermes

    /// Provider label recorded on the derived facts.
    public var providerLabel: String {
        switch self {
        case .claude: return "claude"
        case .codex: return "openAI"
        case .opencode: return "opencode"
        case .hermes: return "hermes"
        }
    }

    public var harness: UsageHarness {
        switch self {
        case .claude: return .claudeCode
        case .codex: return .codexCLI
        case .opencode: return .opencode
        case .hermes: return .hermes
        }
    }

    public var billingClass: BillingClass {
        switch self {
        case .claude, .codex: return .subscriptionIncluded
        case .opencode, .hermes: return .unknown
        }
    }

    /// The one money kind this lane's source-reported amount may become.
    public var moneyKind: MoneyKind {
        switch self {
        case .claude, .codex: return .subscriptionAPIEquivalent
        case .opencode: return .sourceReportedUnknown
        case .hermes: return .estimatedAPI
        }
    }

    /// Ledger `measurement_source` for this lane's legacy imports. It is a
    /// static, allowlistable identifier — never derived from file content.
    public var measurementSource: String { "legacy-\(rawValue)-weekly" }
}

/// Everything the planner needs to know that the fixture CANNOT prove.
public struct UsageLedgerLegacySourceIdentity: Equatable, Sendable {
    public let shape: UsageLedgerLegacyShape
    public let lane: UsageLedgerLegacyLane
    /// Verbatim basename of the source file. Recorded in the receipt only.
    public let sourceName: String

    public init(shape: UsageLedgerLegacyShape, lane: UsageLedgerLegacyLane, sourceName: String) {
        self.shape = shape
        self.lane = lane
        self.sourceName = sourceName
    }

    /// Receipt `source_kind`.
    public var sourceKind: String { shape.rawValue }

    /// Receipt `source_identity`. One identity owns exactly one current fact set.
    public var sourceIdentity: String { "\(shape.rawValue):\(lane.rawValue):\(sourceName)" }

    public var measurementSource: String { lane.measurementSource }
}

/// Honest, bounded notes attached to a plan. These are semantic warnings, not
/// cosmetic ones: each one names a place where the legacy file could NOT have
/// supported a stronger fact.
public enum UsageLedgerLegacyWarning: String, CaseIterable, Sendable {
    /// The legacy machine-local `weekId` disagreed with the accounting-zone week
    /// of its own `weekStart` inside the documented normalization window.
    case machineLocalWeekIDNormalized = "machine-local-week-id-normalized"
    /// The stored weekly total exceeds the sum of its own session parts.
    case weeklyTotalExceedsSessionParts = "weekly-total-exceeds-session-parts"
    /// The file carries cumulative per-session baselines, which are NOT
    /// week-attributable and therefore produce no facts.
    case baselinesAreNotWeekAttributable = "baselines-are-not-week-attributable"
    /// A session summary spanned a local day boundary, so it yields no day fact.
    case crossDaySessionHasNoDayFact = "cross-day-session-has-no-day-fact"
    /// A session summary fell outside the week it was stored in, so it yields
    /// no day fact.
    case summaryOutsideTheWeekHasNoDayFact = "summary-outside-the-week-has-no-day-fact"
    /// The per-project split was refused: some field's session parts exceed
    /// the stored weekly whole, so the week stays one unsplit fact.
    case sessionPartsExceedWeeklyTotal = "session-parts-exceed-weekly-total"
}

/// The pure result of planning one legacy fixture. It contains NO raw source
/// text: only validated facts, bounded counters and provenance labels.
public struct UsageLedgerLegacyImportPlan: Equatable, Sendable {
    public let sourceKind: String
    public let sourceIdentity: String
    public let measurementSource: String
    public let installationID: String
    /// SHA-256 of the ORIGINAL source bytes.
    public let contentDigest: String
    public let byteCount: Int
    /// accounting-zone week key derived from the legacy `weekStart` instant.
    public let weekKey: String
    /// The legacy machine-local week id, verbatim, when the shape carries one.
    public let legacyWeekID: String?
    public let legacyWeekIDNormalized: Bool
    /// Cumulative-source baseline rows present in the file. Counted, never
    /// converted into facts.
    public let baselineCount: Int
    /// Profile buckets present in the file.
    public let profileCount: Int
    public let facts: [UsageLedgerFact]
    public let weekFactCount: Int
    public let dayFactCount: Int
    public let warnings: [UsageLedgerLegacyWarning]

    public init(
        sourceKind: String,
        sourceIdentity: String,
        measurementSource: String,
        installationID: String,
        contentDigest: String,
        byteCount: Int,
        weekKey: String,
        legacyWeekID: String?,
        legacyWeekIDNormalized: Bool,
        baselineCount: Int,
        profileCount: Int,
        facts: [UsageLedgerFact],
        weekFactCount: Int,
        dayFactCount: Int,
        warnings: [UsageLedgerLegacyWarning]
    ) {
        self.sourceKind = sourceKind
        self.sourceIdentity = sourceIdentity
        self.measurementSource = measurementSource
        self.installationID = installationID
        self.contentDigest = contentDigest
        self.byteCount = byteCount
        self.weekKey = weekKey
        self.legacyWeekID = legacyWeekID
        self.legacyWeekIDNormalized = legacyWeekIDNormalized
        self.baselineCount = baselineCount
        self.profileCount = profileCount
        self.facts = facts
        self.weekFactCount = weekFactCount
        self.dayFactCount = dayFactCount
        self.warnings = warnings
    }

    /// Deterministic event-ID namespace for this plan's source identity: the
    /// full SHA-256 of `sourceIdentity`. The store derives its supersession range
    /// from the SAME value, so a plan can only ever replace facts it owns.
    public var sourceNamespace: String {
        UsageLedgerLegacyImport.sourceNamespace(forSourceIdentity: sourceIdentity)
    }

    /// Defensive re-validation before anything reaches SQLite. A plan is
    /// self-consistent or it is not persisted at all.
    public func validate() throws {
        try UsageLedgerFact.validateIdentifier(installationID, field: "installation_id", required: true)
        try UsageLedgerFact.validateIdentifier(sourceKind, field: "source_kind", required: true)
        try UsageLedgerFact.validateIdentifier(sourceIdentity, field: "source_identity", required: true)
        try UsageLedgerFact.validateIdentifier(measurementSource, field: "measurement_source", required: true)
        guard contentDigest.count == 64,
              contentDigest.allSatisfy({ "0123456789abcdef".contains($0) }) else {
            throw UsageLedgerError.invalidArgument("content_digest must be a lowercase 64-hex SHA-256 digest")
        }
        // A plan may only carry facts inside its OWN source-identity namespace,
        // so a manually constructed plan cannot claim — or later delete —
        // another source's facts, not even a sibling in the same lane.
        let namespace = sourceNamespace
        guard namespace.count == 64, namespace.allSatisfy({ "0123456789abcdef".contains($0) }) else {
            throw UsageLedgerError.invalidArgument("the source namespace must be a lowercase 64-hex SHA-256 digest")
        }
        let eventIDPrefix = "\(UsageLedgerLegacyImport.sourceEventIDNamespaceMarker):\(namespace):"

        guard byteCount >= 0 else { throw UsageLedgerError.negativeCounter(field: "byte_count") }
        guard baselineCount >= 0 else { throw UsageLedgerError.negativeCounter(field: "baseline_count") }
        guard profileCount >= 0 else { throw UsageLedgerError.negativeCounter(field: "profile_count") }
        guard AccountingCalendar.isValidWeekKey(weekKey) else {
            throw UsageLedgerError.invalidPeriodKey(field: "week_key", value: weekKey)
        }
        if let legacyWeekID, !AccountingCalendar.isValidWeekKey(legacyWeekID) {
            throw UsageLedgerError.invalidPeriodKey(field: "legacy_week_id", value: legacyWeekID)
        }

        var weekFacts = 0
        var dayFacts = 0
        var identities = Set<String>()
        for fact in facts {
            try fact.validate()
            guard fact.installationID == installationID, fact.measurementSource == measurementSource else {
                throw UsageLedgerError.invalidArgument(
                    "every planned fact must belong to this plan's installation and measurement source"
                )
            }
            guard fact.sourceEventID.hasPrefix(eventIDPrefix),
                  fact.sourceEventID.count > eventIDPrefix.count else {
                throw UsageLedgerError.invalidArgument(
                    "every planned fact must live inside this plan's own source-event namespace"
                )
            }

            switch fact.periodGrain {
            case .week: weekFacts += 1
            case .day: dayFacts += 1
            }
            let identity = "\(fact.sourceEventID)\u{1f}\(fact.periodGrain.rawValue)"
            guard identities.insert(identity).inserted else {
                throw UsageLedgerError.invalidArgument(
                    "two planned facts share one source identity and period grain"
                )
            }
        }
        guard weekFacts == weekFactCount, dayFacts == dayFactCount else {
            throw UsageLedgerError.invalidArgument("the plan's grain counts must match the facts it carries")
        }
    }
}

// MARK: - Import receipts

public enum UsageLedgerImportReceiptResult: String, CaseIterable, Sendable {
    case imported
    case superseded
}

/// One `import_receipt` row.
public struct UsageLedgerImportReceipt: Equatable, Sendable {
    public let sourceKind: String
    public let sourceIdentity: String
    public let contentDigest: String
    public let importSequence: Int
    public let supersedesDigest: String?
    public let importedAtMs: Int64
    public let result: UsageLedgerImportReceiptResult
    public let factCount: Int
    public let sourceWeekID: String?
    public let weekKey: String?
    public let supersededAtMs: Int64?

    public init(
        sourceKind: String,
        sourceIdentity: String,
        contentDigest: String,
        importSequence: Int,
        supersedesDigest: String?,
        importedAtMs: Int64,
        result: UsageLedgerImportReceiptResult,
        factCount: Int,
        sourceWeekID: String?,
        weekKey: String?,
        supersededAtMs: Int64?
    ) {
        self.sourceKind = sourceKind
        self.sourceIdentity = sourceIdentity
        self.contentDigest = contentDigest
        self.importSequence = importSequence
        self.supersedesDigest = supersedesDigest
        self.importedAtMs = importedAtMs
        self.result = result
        self.factCount = factCount
        self.sourceWeekID = sourceWeekID
        self.weekKey = weekKey
        self.supersededAtMs = supersededAtMs
    }
}

/// What one import call actually did.
public enum UsageLedgerImportOutcome: Equatable, Sendable {
    /// The plan's digest was already the current receipt: nothing was written
    /// and no new receipt was recorded.
    case unchanged(sequence: Int)
    /// The plan's facts replaced every fact previously imported for this
    /// identity, across grains, in one transaction.
    case imported(sequence: Int, supersededDigest: String?, factCount: Int)
}

// MARK: - Bounded legacy DTOs

/// The `WeeklyAccumulator` fields the ledger is allowed to read. Every field the
/// app persists is optional here so a missing dimension stays UNAVAILABLE rather
/// than becoming zero, and `provider` is deliberately absent: the accumulator's
/// own `CodingKeys` omit it.
private struct LegacyWeeklyAccumulator: Decodable {
    var weekStart: Date?
    var closedTokens: Int?
    var closedActiveTime: Double?
    var closedCost: Double?
    var totalSessionCount: Int?
    var totalCacheCreation: Int?
    var totalCacheRead: Int?
    var totalSubagentsSpawned: Int?
    var totalCompactions: Int?
    var toolCountsAggregate: [String: Int]?
    var closedSessionSummaries: [SessionSummary]?
}

/// The `WeeklySnapshot` fields the ledger is allowed to read. `weekId` is the
/// file's own machine-local identifier and is REQUIRED for this shape.
private struct LegacyWeeklySnapshot: Decodable {
    var weekId: String?
    var weekStart: Date?
    var totalTokens: Int?
    var totalActiveTime: Double?
    var totalCost: Double?
    var totalSessionCount: Int?
    var totalCacheCreation: Int?
    var totalCacheRead: Int?
    var totalSubagentsSpawned: Int?
    var totalCompactions: Int?
    var toolCountsAggregate: [String: Int]?
    var sessionSummaries: [SessionSummary]?
}

private struct LegacyHermesBaseline: Decodable {
    var counters: LegacyHermesCounters?
    var lastSeenAt: Date?
}

private struct LegacyHermesCounters: Decodable {
    var inputTokens: Int?
    var outputTokens: Int?
    var cacheReadTokens: Int?
    var cacheWriteTokens: Int?
    var toolCalls: Int?
    var apiCalls: Int?
    var compactions: Int?
    var toolCounts: [String: Int]?
}

private struct LegacyHermesProfileWeek: Decodable {
    var displayName: String?
    var tokens: Int?
    var inputTokens: Int?
    var cacheReadTokens: Int?
    var cacheWriteTokens: Int?
    var estimatedCostUSD: Double?
    var toolCalls: Int?
    var apiCalls: Int?
    var compactions: Int?
    var activeSeconds: Double?
    var delegations: Int?
    var toolCounts: [String: Int]?
    var modelTokens: [String: Int]?
    var firstActivityAt: Date?
}

private struct LegacyHermesLedger: Decodable {
    var weekStart: Date?
    var baselines: [String: LegacyHermesBaseline]?
    var profiles: [String: LegacyHermesProfileWeek]?
    var lastActiveSampleAt: Date?
}

// MARK: - Plan options (s127)

/// How a legacy weekly file is turned into facts. The defaults are exactly the
/// Plan 2 behaviour; the s127 archive wiring (`CLILedgerLegacyWeeks`) asks for
/// week facts only, split by project, with an honest per-lane quality.
public struct UsageLedgerLegacyImportOptions: Equatable, Sendable {
    /// Emit the per-session DAY facts Plan 2 derives from single-day session
    /// summaries. The s127 wiring turns this off: live transcript lanes own day
    /// facts, and a partial set of legacy day facts would both undercount a day
    /// and suppress the weekly total that covers it.
    public var emitDayFacts: Bool
    /// Split the week fact by project (session summary `displayName`) plus a
    /// labelled remainder (no project) for whatever the stored weekly total
    /// holds beyond its session parts. A week whose parts EXCEED its total in
    /// any field is inconsistent and falls back to one unsplit week fact. In
    /// this mode a fact with no tokens and no amount is not persisted.
    public var splitWeekByProject: Bool
    /// Quality for the week facts; nil keeps the per-shape Plan 2 label.
    public var weekQuality: MeasurementQuality?
    /// Provider label for the facts; nil keeps the lane's Plan 2 label.
    public var providerLabel: String?
    /// s127: an overcount correction applied to the week facts
    /// (`UsageLedgerLegacyCorrection`). Its version is mixed into the plan's
    /// content digest, so a corrected import SUPERSEDES the same file's
    /// uncorrected facts through the ordinary receipt path.
    public var correction: UsageLedgerLegacyCorrection?

    public init(
        emitDayFacts: Bool = true,
        splitWeekByProject: Bool = false,
        weekQuality: MeasurementQuality? = nil,
        providerLabel: String? = nil,
        correction: UsageLedgerLegacyCorrection? = nil
    ) {
        self.emitDayFacts = emitDayFacts
        self.splitWeekByProject = splitWeekByProject
        self.weekQuality = weekQuality
        self.providerLabel = providerLabel
        self.correction = correction
    }

    public static let planTwo = UsageLedgerLegacyImportOptions()
}

// MARK: - Planner

/// Pure, fixture-only legacy weekly importer.
///
/// Every entry point is a function of BYTES plus an explicit source identity. It
/// never reads a live path by default, never writes (or deletes) the source, and
/// never turns an unproven dimension into a measurement:
///   - a weekly-only file yields week-grain facts, and a day fact only for a
///     session summary whose own span sits inside ONE accounting-zone day;
///   - a day fact is at most `.reconstructed`, never `.exactSourceRecorded`;
///   - an amount that is absent produces NO money row rather than a zero one.
public enum UsageLedgerLegacyImport {
    /// Model label for a legacy weekly aggregate, which records NO model
    /// dimension. It is an explicit "no model was recorded" sentinel, never a
    /// model name.
    public static let unspecifiedModelLabel = "unspecified"

    /// Hard cap on a source fixture, mirroring the ledger's fixture bound.
    public static var maximumBytes: Int { UsageLedgerLimits.maximumFixtureBytes }

    /// Namespace marker in front of every legacy-imported `source_event_id`.
    /// Event IDs are namespaced by SOURCE IDENTITY, so two sources in one lane
    /// can never collide and a supersession can only ever replace the facts of
    /// the identity that produced the plan.
    public static let sourceEventIDNamespaceMarker = "legacy-v1"

    /// Deterministic, bounded, privacy-safe namespace for one source identity:
    /// the FULL lowercase-hex SHA-256 of the canonical `sourceIdentity` string.
    ///
    /// It is a derived digest, not the identity text itself, so how a fact is
    /// keyed never embeds a source name; and it is a fixed-length lowercase-hex
    /// string, so a prefix range over it contains no wildcard character and
    /// needs no escaping.
    public static func sourceNamespace(forSourceIdentity identity: String) -> String {
        sha256Hex(Data(identity.utf8))
    }

    /// The exact event-ID prefix one source identity owns.
    public static func sourceEventIDPrefix(forSourceIdentity identity: String) -> String {
        "\(sourceEventIDNamespaceMarker):\(sourceNamespace(forSourceIdentity: identity)):"
    }

    /// The half-open TEXT range `[lower, upper)` that contains EXACTLY the event
    /// IDs inside one source identity's namespace. SQLite compares TEXT with the
    /// default BINARY collation, so the range is bounded by incrementing the
    /// prefix's last byte: no `LIKE` pattern, no wildcard and no escaping
    /// question is involved anywhere in the delete or the count.
    static func sourceEventIDRange(forSourceIdentity identity: String) throws -> (lower: String, upper: String) {
        let prefix = sourceEventIDPrefix(forSourceIdentity: identity)
        guard let last = prefix.unicodeScalars.last,
              last.value < 0xFF,
              let next = Unicode.Scalar(last.value + 1) else {
            throw UsageLedgerError.invalidArgument("source event namespace has no bounded upper edge")
        }
        let upper = String(prefix.unicodeScalars.dropLast()) + String(Character(next))
        return (prefix, upper)
    }

    /// One namespaced legacy event ID: `legacy-v1:<namespace>:<tail>`.
    private static func eventID(namespace: String, _ tail: String) -> String {
        "\(sourceEventIDNamespaceMarker):\(namespace):\(tail)"
    }

    /// Upper bound for a SCALED legacy amount (micro-USD). `9e18` keeps the
    /// `+ 0.5` step exact and stays clear of `Int64.max`, which a `Double`
    /// cannot represent exactly.
    private static let maximumScaledLegacyAmount = 9_000_000_000_000_000.0

    /// Converts a finite legacy dollar amount into integer micro-USD, rounding
    /// half AWAY FROM ZERO at the single final boundary. Negative, non-finite
    /// and out-of-range amounts are rejected rather than clamped.
    public static func microUSD(fromLegacyAmount amount: Double, field: String) throws -> MicroUSD {
        guard amount.isFinite else { throw UsageLedgerError.nonFiniteLegacyAmount(field: field) }
        guard amount >= 0 else { throw UsageLedgerError.negativeMoney(field: field) }
        let scaled = amount * 1_000_000
        guard scaled.isFinite, scaled <= maximumScaledLegacyAmount else {
            throw UsageLedgerError.legacyAmountOutOfRange(field: field)
        }
        // `+ 0.5, rounded down` is exactly round-half-away-from-zero for the
        // non-negative range this function accepts.
        let rounded = (scaled + 0.5).rounded(.down)
        guard rounded.isFinite, rounded >= 0, rounded <= maximumScaledLegacyAmount else {
            throw UsageLedgerError.legacyAmountOutOfRange(field: field)
        }
        return try MicroUSD(Int64(rounded))
    }

    /// Plans an import from raw source bytes. The bytes are hashed BEFORE any
    /// interpretation, so the receipt identifies exactly what was read.
    public static func plan(
        data: Data,
        identity: UsageLedgerLegacySourceIdentity,
        installationID: String,
        importedAtMs: Int64? = nil,
        options: UsageLedgerLegacyImportOptions = .planTwo
    ) throws -> UsageLedgerLegacyImportPlan {
        try validateIdentity(identity)
        try UsageLedgerFact.validateIdentifier(installationID, field: "installation_id", required: true)
        guard data.count <= UsageLedgerLimits.maximumFixtureBytes else {
            throw UsageLedgerError.oversizeInput(
                actual: data.count,
                maximum: UsageLedgerLimits.maximumFixtureBytes
            )
        }
        // The digest names the ORIGINAL bytes; a corrected derivation of the
        // same bytes is a different plan, so its version is folded in (s127) —
        // otherwise an unchanged file would be an import no-op and the old,
        // uncorrected facts would stay current forever.
        let bytesDigest = sha256Hex(data)
        let digest = options.correction.map { sha256Hex(Data("\(bytesDigest)|\($0.version)".utf8)) } ?? bytesDigest
        // A typed rejection up front: a legacy weekly source is always a JSON
        // object, and nothing downstream should have to guess.
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
            throw UsageLedgerError.unsupportedLegacyShape("\(identity.sourceName) is not a JSON object")
        }
        let stamp = importedAtMs ?? UsageLedgerStore.currentMilliseconds()
        guard stamp >= 0 else { throw UsageLedgerError.negativeTimestamp(field: "imported_at_ms") }

        switch identity.shape {
        case .weeklyAccumulator:
            return try planAccumulator(
                data, identity: identity, installationID: installationID, digest: digest, stamp: stamp,
                options: options
            )
        case .weeklySnapshot:
            return try planSnapshot(
                data, identity: identity, installationID: installationID, digest: digest, stamp: stamp,
                options: options
            )
        case .hermesWeeklyLedger:
            return try planHermesLedger(data, identity: identity, installationID: installationID, digest: digest, stamp: stamp)
        }
    }

    /// Reads a source file and plans it. The file is only ever READ: it is never
    /// rewritten, moved or deleted.
    public static func plan(
        contentsOf url: URL,
        identity: UsageLedgerLegacySourceIdentity,
        installationID: String,
        importedAtMs: Int64? = nil,
        options: UsageLedgerLegacyImportOptions = .planTwo
    ) throws -> UsageLedgerLegacyImportPlan {
        guard !url.pathComponents.contains("..") else {
            throw UsageLedgerError.pathTraversalIdentifier(url.path)
        }
        return try plan(
            data: try Data(contentsOf: url),
            identity: identity,
            installationID: installationID,
            importedAtMs: importedAtMs,
            options: options
        )
    }

    // MARK: Identity and small conversions

    private static func validateIdentity(_ identity: UsageLedgerLegacySourceIdentity) throws {
        guard !identity.sourceName.contains("..") && !identity.sourceName.contains("/") else {
            throw UsageLedgerError.pathTraversalIdentifier(identity.sourceName)
        }
        try UsageLedgerFact.validateIdentifier(identity.sourceName, field: "source_name", required: true)
        try UsageLedgerFact.validateIdentifier(identity.sourceIdentity, field: "source_identity", required: true)
        try UsageLedgerFact.validateIdentifier(identity.measurementSource, field: "measurement_source", required: true)
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func counter(_ value: Int?, field: String) throws -> Int64? {
        guard let value else { return nil }
        guard value >= 0 else { throw UsageLedgerError.negativeCounter(field: field) }
        return Int64(value)
    }

    private static func milliseconds(_ value: Double, field: String) throws -> Int64 {
        guard value.isFinite else { throw UsageLedgerError.nonFiniteLegacyAmount(field: field) }
        guard value >= 0 else { throw UsageLedgerError.negativeTimestamp(field: field) }
        let rounded = value.rounded()
        guard rounded <= 9_000_000_000_000_000 else {
            throw UsageLedgerError.legacyAmountOutOfRange(field: field)
        }
        return Int64(rounded)
    }

    private static func milliseconds(seconds value: Double?, field: String) throws -> Int64? {
        guard let value else { return nil }
        return try milliseconds(value * 1000, field: field)
    }

    private static func timestampMs(_ date: Date, field: String) throws -> Int64 {
        try milliseconds(date.timeIntervalSince1970 * 1000, field: field)
    }

    /// Sums a decoded name→count breakdown, rejecting a negative or overflowing
    /// part instead of letting it disappear into a total. The label keeps the
    /// typed error specific to the shape the breakdown came from.
    private static func counterTotal(_ counts: [String: Int]?, label: String) throws -> Int64? {
        guard let counts, !counts.isEmpty else { return nil }
        var total: Int64 = 0
        for name in counts.keys.sorted() {
            let value = counts[name] ?? 0
            guard value >= 0 else {
                throw UsageLedgerError.negativeCounter(field: "\(label)[\(name)]")
            }
            let (sum, overflow) = total.addingReportingOverflow(Int64(value))
            guard !overflow else { throw UsageLedgerError.arithmeticOverflow(field: label) }
            total = sum
        }
        return total
    }

    private static func toolCallTotal(_ counts: [String: Int]?) throws -> Int64? {
        try counterTotal(counts, label: "tool_counts")
    }

    /// Fails closed on EVERY decoded numeric field of one legacy session summary
    /// BEFORE any evidence-based omission can hide it. The day-fact path only
    /// considers a summary that reports tokens or cost, so a negative counter, a
    /// negative amount or an out-of-range duration in an otherwise unnoticed
    /// summary would otherwise never be seen at all.
    private static func validateSummaryNumerics(_ summaries: [SessionSummary]) throws {
        for summary in summaries {
            _ = try counter(summary.tokens, field: "summary.tokens")
            _ = try counter(summary.cacheCreation, field: "summary.cache_creation")
            _ = try counter(summary.cacheRead, field: "summary.cache_read")
            _ = try counter(summary.inputTokens, field: "summary.input_tokens")
            _ = try counter(summary.hookBlocks, field: "summary.hook_blocks")
            _ = try counter(summary.subagentsSpawned, field: "summary.subagents_spawned")
            _ = try counter(summary.compactions, field: "summary.compactions")
            _ = try counter(summary.turnCount, field: "summary.turn_count")
            _ = try counter(summary.peakContextUsed, field: "summary.peak_context_used")
            _ = try counter(summary.peakContextTotal, field: "summary.peak_context_total")
            _ = try counterTotal(summary.toolCounts, label: "summary.tool_counts")
            _ = try counterTotal(summary.modelTokens, label: "summary.model_tokens")
            _ = try milliseconds(seconds: summary.activeTime, field: "summary.active_time")
            _ = try microUSD(fromLegacyAmount: summary.cost, field: "summary.cost")
            _ = try timestampMs(summary.startedAt, field: "summary.started_at")
            if let finishedAt = summary.finishedAt {
                _ = try timestampMs(finishedAt, field: "summary.finished_at")
            }
        }
    }

    // MARK: Week identity

    /// The accounting-zone week key for a legacy week start, refused at plan time
    /// when it falls outside the calendar's supported year range — so a plan is
    /// never self-inconsistent about its own grain key.
    private static func accountingWeekKey(for weekStart: Date) throws -> String {
        let key = AccountingCalendar.weekKey(for: weekStart)
        guard AccountingCalendar.isValidWeekKey(key) else {
            throw UsageLedgerError.invalidPeriodKey(field: "week_key", value: key)
        }
        return key
    }

    /// Resolves the accounting-zone week key for a legacy week start.
    ///
    /// The legacy `weekId` is machine-local (`WeeklyCalendar.weekId` uses
    /// `TimeZone.current`), so it is preserved VERBATIM in the receipt and never
    /// trusted for the fact key. It is accepted only when it names the same ISO
    /// week as the accounting-zone key derived from the SAME `weekStart` instant, or when
    /// it is inside `UsageLedgerLimits.legacyWeekIdNormalizationWindowDays` (one
    /// ISO week — a Sunday-based machine-local start normalizes forward to the
    /// following Monday, including across a year boundary). Anything further is
    /// a typed rejection, and a rejected fixture produces no receipt.
    private static func resolveWeekKey(
        legacyWeekID: String?,
        weekStart: Date,
        sourceName: String
    ) throws -> (weekKey: String, normalized: Bool, warnings: [UsageLedgerLegacyWarning]) {
        let derived = try accountingWeekKey(for: weekStart)
        guard let legacyWeekID else { return (derived, false, []) }
        guard AccountingCalendar.isValidWeekKey(legacyWeekID) else {
            throw UsageLedgerError.unsupportedLegacyShape("\(sourceName) carries a malformed week id")
        }
        if legacyWeekID == derived { return (derived, false, []) }
        guard let legacyMonday = AccountingCalendar.mondayStart(forWeekKey: legacyWeekID),
              let derivedMonday = AccountingCalendar.mondayStart(forWeekKey: derived),
              let distance = AccountingCalendar.dayKeyDistance(
                  from: AccountingCalendar.dayKey(for: derivedMonday),
                  to: AccountingCalendar.dayKey(for: legacyMonday)
              ),
              abs(distance) <= UsageLedgerLimits.legacyWeekIdNormalizationWindowDays else {
            throw UsageLedgerError.legacyWeekDisagreement(
                legacyWeekID: legacyWeekID,
                derivedWeekKey: derived
            )
        }
        return (derived, true, [.machineLocalWeekIDNormalized])
    }

    // MARK: Weekly accumulator

    private static func planAccumulator(
        _ data: Data,
        identity: UsageLedgerLegacySourceIdentity,
        installationID: String,
        digest: String,
        stamp: Int64,
        options: UsageLedgerLegacyImportOptions
    ) throws -> UsageLedgerLegacyImportPlan {
        let decoded: LegacyWeeklyAccumulator
        do {
            decoded = try JSONDecoder().decode(LegacyWeeklyAccumulator.self, from: data)
        } catch {
            throw UsageLedgerError.unsupportedLegacyShape(
                "\(identity.sourceName) is not a weekly accumulator: \(error)"
            )
        }
        guard let weekStart = decoded.weekStart else {
            throw UsageLedgerError.unsupportedLegacyShape("\(identity.sourceName) has no weekStart")
        }
        let resolved = try resolveWeekKey(
            legacyWeekID: nil, weekStart: weekStart, sourceName: identity.sourceName
        )
        var warnings = resolved.warnings
        let namespace = sourceNamespace(forSourceIdentity: identity.sourceIdentity)
        let summaries = decoded.closedSessionSummaries ?? []
        // Fields the accumulator persists but this plan never converts into
        // facts are still fail-closed against a present negative value, and every
        // session summary is validated BEFORE the day-fact path is allowed to
        // skip it for lacking evidence.
        _ = try counter(decoded.totalSessionCount, field: "total_session_count")
        _ = try counter(decoded.totalSubagentsSpawned, field: "total_subagents_spawned")
        _ = try counter(decoded.totalCompactions, field: "total_compactions")
        try validateSummaryNumerics(summaries)

        let counts = UsageLedgerCounts(
            totalTokens: try counter(decoded.closedTokens, field: "closed_tokens"),
            cacheReadTokens: try counter(decoded.totalCacheRead, field: "total_cache_read"),
            cacheWriteTokens: try counter(decoded.totalCacheCreation, field: "total_cache_creation"),
            toolCallCount: try toolCallTotal(decoded.toolCountsAggregate),
            activeMilliseconds: try milliseconds(seconds: decoded.closedActiveTime, field: "closed_active_time")
        )
        var money: [UsageLedgerMoneyAmount] = []
        if let cost = decoded.closedCost {
            money.append(
                UsageLedgerMoneyAmount(
                    kind: identity.lane.moneyKind,
                    amount: try microUSD(fromLegacyAmount: cost, field: "closedCost")
                )
            )
        }
        try checkWeeklyParts(
            summaries: summaries,
            storedTotal: counts.totalTokens,
            sourceName: identity.sourceName,
            warnings: &warnings
        )

        var facts = try weekFacts(
            counts: counts,
            money: money,
            summaries: summaries,
            identity: identity,
            installationID: installationID,
            namespace: namespace,
            weekKey: resolved.weekKey,
            // The persisted accumulator holds CLOSED buckets only: the live half
            // of the week lives in memory, so this total undercounts its week.
            quality: options.weekQuality ?? .lowerBound,
            sourceAtMs: try timestampMs(weekStart, field: "weekStart"),
            stamp: stamp,
            options: options,
            warnings: &warnings
        )
        if options.emitDayFacts {
            facts.append(
                contentsOf: try dayFacts(
                    from: summaries,
                    weekKey: resolved.weekKey,
                    lane: identity.lane,
                    installationID: installationID,
                    measurementSource: identity.measurementSource,
                    namespace: namespace,
                    stamp: stamp,
                    warnings: &warnings
                )
            )
        }
        return makePlan(
            identity: identity,
            installationID: installationID,
            digest: digest,
            byteCount: data.count,
            weekKey: resolved.weekKey,
            legacyWeekID: nil,
            normalized: false,
            baselineCount: 0,
            profileCount: 0,
            facts: facts,
            warnings: warnings
        )
    }

    // MARK: Weekly snapshot

    private static func planSnapshot(
        _ data: Data,
        identity: UsageLedgerLegacySourceIdentity,
        installationID: String,
        digest: String,
        stamp: Int64,
        options: UsageLedgerLegacyImportOptions
    ) throws -> UsageLedgerLegacyImportPlan {
        let decoded: LegacyWeeklySnapshot
        do {
            decoded = try JSONDecoder().decode(LegacyWeeklySnapshot.self, from: data)
        } catch {
            throw UsageLedgerError.unsupportedLegacyShape(
                "\(identity.sourceName) is not a weekly snapshot: \(error)"
            )
        }
        guard let weekStart = decoded.weekStart else {
            throw UsageLedgerError.unsupportedLegacyShape("\(identity.sourceName) has no weekStart")
        }
        guard let legacyWeekID = decoded.weekId else {
            throw UsageLedgerError.unsupportedLegacyShape("\(identity.sourceName) has no weekId")
        }
        let resolved = try resolveWeekKey(
            legacyWeekID: legacyWeekID, weekStart: weekStart, sourceName: identity.sourceName
        )
        var warnings = resolved.warnings
        let namespace = sourceNamespace(forSourceIdentity: identity.sourceIdentity)
        let summaries = decoded.sessionSummaries ?? []
        // Same fail-closed rule as the accumulator: persisted-but-not-converted
        // aggregate counts and every summary's own numbers are validated before
        // anything can be omitted for lacking evidence.
        _ = try counter(decoded.totalSessionCount, field: "total_session_count")
        _ = try counter(decoded.totalSubagentsSpawned, field: "total_subagents_spawned")
        _ = try counter(decoded.totalCompactions, field: "total_compactions")
        try validateSummaryNumerics(summaries)

        let counts = UsageLedgerCounts(
            totalTokens: try counter(decoded.totalTokens, field: "total_tokens"),
            cacheReadTokens: try counter(decoded.totalCacheRead, field: "total_cache_read"),
            cacheWriteTokens: try counter(decoded.totalCacheCreation, field: "total_cache_creation"),
            toolCallCount: try toolCallTotal(decoded.toolCountsAggregate),
            activeMilliseconds: try milliseconds(seconds: decoded.totalActiveTime, field: "total_active_time")
        )
        var money: [UsageLedgerMoneyAmount] = []
        if let cost = decoded.totalCost {
            money.append(
                UsageLedgerMoneyAmount(
                    kind: identity.lane.moneyKind,
                    amount: try microUSD(fromLegacyAmount: cost, field: "totalCost")
                )
            )
        }
        try checkWeeklyParts(
            summaries: summaries,
            storedTotal: counts.totalTokens,
            sourceName: identity.sourceName,
            warnings: &warnings
        )

        var facts = try weekFacts(
            counts: counts,
            money: money,
            summaries: summaries,
            identity: identity,
            installationID: installationID,
            namespace: namespace,
            weekKey: resolved.weekKey,
            // A snapshot is a rollup written from session summaries, so it is a
            // reconstruction of the week rather than a raw measurement of it.
            quality: options.weekQuality ?? .reconstructed,
            sourceAtMs: try timestampMs(weekStart, field: "weekStart"),
            stamp: stamp,
            options: options,
            warnings: &warnings
        )
        if options.emitDayFacts {
            facts.append(
                contentsOf: try dayFacts(
                    from: summaries,
                    weekKey: resolved.weekKey,
                    lane: identity.lane,
                    installationID: installationID,
                    measurementSource: identity.measurementSource,
                    namespace: namespace,
                    stamp: stamp,
                    warnings: &warnings
                )
            )
        }
        return makePlan(
            identity: identity,
            installationID: installationID,
            digest: digest,
            byteCount: data.count,
            weekKey: resolved.weekKey,
            legacyWeekID: legacyWeekID,
            normalized: resolved.normalized,
            baselineCount: 0,
            profileCount: 0,
            facts: facts,
            warnings: warnings
        )
    }

    // MARK: Hermes weekly ledger

    private static func planHermesLedger(
        _ data: Data,
        identity: UsageLedgerLegacySourceIdentity,
        installationID: String,
        digest: String,
        stamp: Int64
    ) throws -> UsageLedgerLegacyImportPlan {
        let decoded: LegacyHermesLedger
        do {
            decoded = try JSONDecoder().decode(LegacyHermesLedger.self, from: data)
        } catch {
            throw UsageLedgerError.unsupportedLegacyShape(
                "\(identity.sourceName) is not a Hermes weekly ledger: \(error)"
            )
        }
        guard let weekStart = decoded.weekStart else {
            throw UsageLedgerError.unsupportedLegacyShape("\(identity.sourceName) has no weekStart")
        }
        // The Hermes ledger carries no week id at all: the accounting-zone week
        // of its own weekStart is the only week key it can have.
        let weekKey = try accountingWeekKey(for: weekStart)
        let namespace = sourceNamespace(forSourceIdentity: identity.sourceIdentity)
        let baselines = decoded.baselines ?? [:]
        let profiles = decoded.profiles ?? [:]
        var warnings: [UsageLedgerLegacyWarning] = []
        if !baselines.isEmpty {
            // Cumulative per-database-session counters have no week share this
            // plan can prove, so they are counted and never attributed.
            warnings.append(.baselinesAreNotWeekAttributable)
        }
        // Counted, never attributed — but every decoded number in a baseline is
        // still validated first, so a negative baseline value cannot hide inside
        // the omission that produces no fact.
        for baselineName in baselines.keys.sorted() {
            guard let baseline = baselines[baselineName] else { continue }
            if let counters = baseline.counters {
                _ = try counter(counters.inputTokens, field: "baseline.input_tokens")
                _ = try counter(counters.outputTokens, field: "baseline.output_tokens")
                _ = try counter(counters.cacheReadTokens, field: "baseline.cache_read_tokens")
                _ = try counter(counters.cacheWriteTokens, field: "baseline.cache_write_tokens")
                _ = try counter(counters.toolCalls, field: "baseline.tool_calls")
                _ = try counter(counters.apiCalls, field: "baseline.api_calls")
                _ = try counter(counters.compactions, field: "baseline.compactions")
                _ = try counterTotal(counters.toolCounts, label: "baseline.tool_counts")
            }
            if let lastSeenAt = baseline.lastSeenAt {
                _ = try timestampMs(lastSeenAt, field: "baseline.last_seen_at")
            }
        }
        if let lastActiveSampleAt = decoded.lastActiveSampleAt {
            _ = try timestampMs(lastActiveSampleAt, field: "lastActiveSampleAt")
        }

        let atMs = try timestampMs(weekStart, field: "weekStart")
        var facts: [UsageLedgerFact] = []
        for profileName in profiles.keys.sorted() {
            guard let bucket = profiles[profileName] else { continue }
            // EVERY present numeric field is validated BEFORE the evidence
            // decision below: otherwise a negative estimate or a negative counter
            // in a profile that looks empty would be silently skipped instead of
            // rejected.
            let counts = UsageLedgerCounts(
                totalTokens: try counter(bucket.tokens, field: "tokens"),
                inputTokens: try counter(bucket.inputTokens, field: "input_tokens"),
                cacheReadTokens: try counter(bucket.cacheReadTokens, field: "cache_read_tokens"),
                cacheWriteTokens: try counter(bucket.cacheWriteTokens, field: "cache_write_tokens"),
                apiCallCount: try counter(bucket.apiCalls, field: "api_calls"),
                toolCallCount: try counter(bucket.toolCalls, field: "tool_calls"),
                activeMilliseconds: try milliseconds(seconds: bucket.activeSeconds, field: "active_seconds")
            )
            let estimate: MicroUSD? = try bucket.estimatedCostUSD.map {
                try microUSD(fromLegacyAmount: $0, field: "estimatedCostUSD")
            }
            // Counted-but-not-persisted profile fields stay fail-closed too.
            _ = try counter(bucket.compactions, field: "compactions")
            _ = try counter(bucket.delegations, field: "delegations")
            _ = try counterTotal(bucket.toolCounts, label: "tool_counts")
            _ = try counterTotal(bucket.modelTokens, label: "model_tokens")
            if let firstActivityAt = bucket.firstActivityAt {
                _ = try timestampMs(firstActivityAt, field: "firstActivityAt")
            }

            let hasEvidence = (counts.totalTokens ?? 0) > 0
                || (counts.toolCallCount ?? 0) > 0
                || (counts.apiCallCount ?? 0) > 0
                || (counts.activeMilliseconds ?? 0) > 0
                || (bucket.compactions ?? 0) > 0
                || (estimate?.value ?? 0) > 0
            guard hasEvidence else { continue }

            var money: [UsageLedgerMoneyAmount] = []
            if let estimate, estimate.value > 0 {
                money.append(
                    UsageLedgerMoneyAmount(kind: identity.lane.moneyKind, amount: estimate)
                )
            }
            let fact = UsageLedgerFact(
                installationID: installationID,
                measurementSource: identity.measurementSource,
                sourceEventID: eventID(namespace: namespace, "week:\(weekKey):profile:\(profileName)"),
                sourceRevision: 1,
                harness: identity.lane.harness,
                // Matches the existing `SessionSummary(hermesProfile:week:)` id.
                profileID: "hermes-\(profileName)",
                provider: identity.lane.providerLabel,
                model: unspecifiedModelLabel,
                billingClass: identity.lane.billingClass,
                // The ledger samples active time and conservatively skips any
                // share it cannot attribute, so its buckets are lower bounds.
                quality: .lowerBound,
                periodGrain: .week,
                weekKey: weekKey,
                counts: counts,
                money: money,
                sourceAtMs: atMs,
                observedAtMs: stamp
            )
            try fact.validate()
            facts.append(fact)
        }

        return makePlan(
            identity: identity,
            installationID: installationID,
            digest: digest,
            byteCount: data.count,
            weekKey: weekKey,
            legacyWeekID: nil,
            normalized: false,
            baselineCount: baselines.count,
            profileCount: profiles.count,
            facts: facts,
            warnings: warnings
        )
    }

    // MARK: Shared derivations

    /// Rejects a fixture whose own session parts exceed the weekly whole it
    /// stored, and reports the weaker (but legal) case where the whole exceeds
    /// its parts.
    /// The week-grain facts of one weekly file: ONE unsplit fact (Plan 2), or
    /// with `splitWeekByProject` one fact per project plus a remainder. The
    /// split is refused — one unsplit fact instead, with a warning — when any
    /// field's session parts exceed the stored weekly whole, because such a file
    /// cannot say which project the difference belongs to.
    private static func weekFacts(
        counts: UsageLedgerCounts,
        money: [UsageLedgerMoneyAmount],
        summaries: [SessionSummary],
        identity: UsageLedgerLegacySourceIdentity,
        installationID: String,
        namespace: String,
        weekKey: String,
        quality: MeasurementQuality,
        sourceAtMs: Int64,
        stamp: Int64,
        options: UsageLedgerLegacyImportOptions,
        warnings: inout [UsageLedgerLegacyWarning]
    ) throws -> [UsageLedgerFact] {
        let provider = options.providerLabel ?? identity.lane.providerLabel
        func fact(tail: String, profile: String?, counts: UsageLedgerCounts, money: [UsageLedgerMoneyAmount]) throws -> UsageLedgerFact? {
            var money = money
            if options.splitWeekByProject {
                // The s127 archive wiring persists evidence only: an all-zero
                // week (the app writes one for every idle week) is no usage,
                // and a zero amount is not a payment.
                money = money.filter { $0.amount.value > 0 }
                // Usage means tokens or an amount: a few archived seconds of
                // activity with neither is not a week of usage.
                let positive = counts.columns.contains { column in
                    column.name.hasSuffix("_tokens") && (column.value ?? 0) > 0
                }
                guard positive || !money.isEmpty else { return nil }
            }
            guard counts.hasAnyValue || !money.isEmpty else { return nil }
            let built = UsageLedgerFact(
                installationID: installationID,
                measurementSource: identity.measurementSource,
                sourceEventID: eventID(namespace: namespace, tail),
                sourceRevision: 1,
                harness: identity.lane.harness,
                profileID: profile,
                provider: provider,
                model: unspecifiedModelLabel,
                billingClass: identity.lane.billingClass,
                quality: quality,
                periodGrain: .week,
                weekKey: weekKey,
                counts: counts,
                money: money,
                sourceAtMs: sourceAtMs,
                observedAtMs: stamp
            )
            try built.validate()
            return built
        }
        /// A whole week (or a remainder) with no per-session detail.
        func correctedWhole(_ counts: UsageLedgerCounts, _ money: [UsageLedgerMoneyAmount])
            -> (UsageLedgerCounts, [UsageLedgerMoneyAmount]) {
            guard let correction = options.correction else { return (counts, money) }
            let whole = correction.correctWhole(
                total: counts.totalTokens,
                cacheWrite: counts.cacheWriteTokens,
                cacheRead: counts.cacheReadTokens,
                costMicro: money.first?.amount.value
            )
            var corrected = counts
            corrected.totalTokens = whole.total
            corrected.cacheWriteTokens = whole.cacheWrite
            corrected.cacheReadTokens = whole.cacheRead
            corrected.inputTokens = nil
            corrected.outputTokens = nil
            let amount = (whole.costMicro ?? 0) > 0 ? (try? MicroUSD(whole.costMicro ?? 0)) : nil
            return (corrected, amount.map { [UsageLedgerMoneyAmount(kind: identity.lane.moneyKind, amount: $0)] } ?? [])
        }
        var whole = correctedWhole(counts, money)
        // v2 (s127): an UNSPLIT week (its session parts disagree with its
        // total, as in the oldest archives) still carries per-session detail.
        // Its cost follows the ratio its OWN sessions' corrected costs bear to
        // their archived costs, so the per-session price-level inference (a
        // mis-priced Opus at $15, …) reaches the week, instead of the generic
        // measured cost ratio. Tokens stay whole-corrected, except (v3) where
        // the week's own cache fields are below its sessions'.
        if let correction = options.correction, !summaries.isEmpty {
            var archivedParts: Int64 = 0
            var correctedParts: Int64 = 0
            // v3 (s128): the sessions' raw and corrected token kinds, for the
            // unsplit-week token fix below.
            var rawTokenParts: Int64 = 0
            var rawCacheReadParts: Int64 = 0
            var rawCacheWriteParts: Int64 = 0
            var correctedTotalParts: Int64 = 0
            var correctedCacheReadParts: Int64 = 0
            var correctedCacheWriteParts: Int64 = 0
            for summary in summaries {
                let costMicro = try microUSD(fromLegacyAmount: summary.cost, field: "summary.cost").value
                archivedParts += costMicro
                let fixed = correction.correct(
                    input: summary.inputTokens.map { Int64(max(0, $0)) },
                    cacheWrite: Int64(max(0, summary.cacheCreation)),
                    cacheRead: Int64(max(0, summary.cacheRead)),
                    total: Int64(max(0, summary.tokens)),
                    costMicro: costMicro,
                    weekKey: weekKey
                )
                correctedParts += fixed.costMicro
                rawTokenParts += Int64(max(0, summary.tokens))
                rawCacheReadParts += Int64(max(0, summary.cacheRead))
                rawCacheWriteParts += Int64(max(0, summary.cacheCreation))
                correctedTotalParts += fixed.total
                correctedCacheReadParts += fixed.cacheRead
                correctedCacheWriteParts += fixed.cacheWrite
            }
            // v3: a week whose own cache fields are smaller than its sessions'
            // records them wrongly (the oldest archives), so the whole-week
            // correction above treated its cache read as input + output. Such
            // a week is corrected by its sessions' own ratio and kind mix.
            if correction.unsplitWeeksUseSessionMix, let weekTotal = counts.totalTokens, weekTotal > 0,
               rawTokenParts > 0, correctedTotalParts > 0,
               rawCacheReadParts > (counts.cacheReadTokens ?? 0) || rawCacheWriteParts > (counts.cacheWriteTokens ?? 0) {
                let scale = Double(weekTotal) / Double(rawTokenParts)
                whole.0.totalTokens = Int64((Double(correctedTotalParts) * scale).rounded())
                if counts.cacheReadTokens != nil {
                    whole.0.cacheReadTokens = Int64((Double(correctedCacheReadParts) * scale).rounded())
                }
                if counts.cacheWriteTokens != nil {
                    whole.0.cacheWriteTokens = Int64((Double(correctedCacheWriteParts) * scale).rounded())
                }
            }
            if let archivedWeek = money.first?.amount.value, archivedParts > 0, correctedParts > 0 {
                let scaled = Int64((Double(archivedWeek) * Double(correctedParts) / Double(archivedParts)).rounded())
                if scaled > 0, let amount = try? MicroUSD(scaled) {
                    whole.1 = [UsageLedgerMoneyAmount(kind: identity.lane.moneyKind, amount: amount)]
                }
            }
        }
        let unsplit = try fact(tail: "week:\(weekKey)", profile: nil, counts: whole.0, money: whole.1)
        guard options.splitWeekByProject, !summaries.isEmpty else { return unsplit.map { [$0] } ?? [] }

        // Parts per project, in the same units the week total carries.
        struct Part {
            var tokens: Int64 = 0, input: Int64 = 0, cacheRead: Int64 = 0, cacheWrite: Int64 = 0
            var tools: Int64 = 0, activeMs: Int64 = 0, costMicro: Int64 = 0, hasInput = false
            // The corrected view (s127) when a correction applies.
            var output: Int64 = 0, hasOutput = true
        }
        var parts: [String: Part] = [:]
        var correctedParts: [String: Part] = [:]
        for summary in summaries {
            let name = summary.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            var part = parts[name] ?? Part()
            let tools = try toolCallTotal(summary.toolCounts) ?? 0
            let activeMs = try milliseconds(seconds: summary.activeTime, field: "summary.active_time") ?? 0
            let costMicro = try microUSD(fromLegacyAmount: summary.cost, field: "summary.cost").value
            part.tokens += Int64(max(0, summary.tokens))
            if let input = summary.inputTokens { part.input += Int64(max(0, input)); part.hasInput = true }
            part.cacheRead += Int64(max(0, summary.cacheRead))
            part.cacheWrite += Int64(max(0, summary.cacheCreation))
            part.tools += tools
            part.activeMs += activeMs
            part.costMicro += costMicro
            parts[name] = part
            if let correction = options.correction {
                let fixed = correction.correct(
                    input: summary.inputTokens.map { Int64(max(0, $0)) },
                    cacheWrite: Int64(max(0, summary.cacheCreation)),
                    cacheRead: Int64(max(0, summary.cacheRead)),
                    total: Int64(max(0, summary.tokens)),
                    costMicro: costMicro,
                    weekKey: weekKey
                )
                var view = correctedParts[name] ?? Part()
                view.tokens += fixed.total
                view.cacheRead += fixed.cacheRead
                view.cacheWrite += fixed.cacheWrite
                if let input = fixed.input { view.input += input; view.hasInput = true }
                if let output = fixed.output { view.output += output } else { view.hasOutput = false }
                view.tools += tools
                view.activeMs += activeMs
                view.costMicro += fixed.costMicro
                correctedParts[name] = view
            }
        }
        let weekMoney = money.first?.amount.value
        var sum = Part()
        for part in parts.values {
            sum.tokens += part.tokens; sum.cacheRead += part.cacheRead; sum.cacheWrite += part.cacheWrite
            sum.tools += part.tools; sum.activeMs += part.activeMs; sum.costMicro += part.costMicro
        }
        // Summed Double amounts round per session, so a remainder within a
        // cent / a second of zero is rounding, not a contradiction.
        let costTolerance: Int64 = 10_000
        let activeTolerance: Int64 = 1_000
        func remainder(_ whole: Int64?, _ parts: Int64, tolerance: Int64 = 0) -> Int64?? {
            guard let whole else { return .some(nil) }
            let difference = whole - parts
            if difference >= 0 { return .some(difference) }
            return -difference <= tolerance ? .some(0) : nil
        }
        guard let tokens = remainder(counts.totalTokens, sum.tokens),
              let cacheRead = remainder(counts.cacheReadTokens, sum.cacheRead),
              let cacheWrite = remainder(counts.cacheWriteTokens, sum.cacheWrite),
              let tools = remainder(counts.toolCallCount, sum.tools),
              let active = remainder(counts.activeMilliseconds, sum.activeMs, tolerance: activeTolerance),
              let cost = remainder(weekMoney, sum.costMicro, tolerance: costTolerance) else {
            warnings.append(.sessionPartsExceedWeeklyTotal)
            return unsplit.map { [$0] } ?? []
        }

        var facts: [UsageLedgerFact] = []
        for name in parts.keys.sorted() {
            guard let raw = parts[name] else { continue }
            let part = correctedParts[name] ?? raw
            let corrected = correctedParts[name] != nil
            // An empty display name carries no project: it is remainder-shaped.
            let profile = name.isEmpty ? nil : name
            let partCounts = UsageLedgerCounts(
                totalTokens: counts.totalTokens == nil ? nil : part.tokens,
                inputTokens: part.hasInput ? part.input : nil,
                cacheReadTokens: counts.cacheReadTokens == nil ? nil : part.cacheRead,
                cacheWriteTokens: counts.cacheWriteTokens == nil ? nil : part.cacheWrite,
                // Output is stated only by a correction that separated it.
                outputTokens: corrected && part.hasInput && part.hasOutput ? part.output : nil,
                toolCallCount: counts.toolCallCount == nil ? nil : part.tools,
                activeMilliseconds: counts.activeMilliseconds == nil ? nil : part.activeMs
            )
            let partMoney: [UsageLedgerMoneyAmount] = weekMoney == nil || part.costMicro == 0 ? [] : [
                UsageLedgerMoneyAmount(kind: identity.lane.moneyKind, amount: try MicroUSD(part.costMicro))
            ]
            // Project names are bounded by digest in the event id; the name
            // itself travels only as the fact's profile dimension.
            let tail = "week:\(weekKey):project:" + String(sha256Hex(Data(name.utf8)).prefix(32))
            // An all-zero project contributes nothing and is not persisted.
            guard part.tokens > 0 || part.costMicro > 0 || part.activeMs > 0 || part.tools > 0 else { continue }
            if let built = try fact(tail: tail, profile: profile, counts: partCounts, money: partMoney) {
                facts.append(built)
            }
        }
        let rawRestCounts = UsageLedgerCounts(
            totalTokens: tokens,
            cacheReadTokens: cacheRead,
            cacheWriteTokens: cacheWrite,
            toolCallCount: tools,
            activeMilliseconds: active
        )
        let restHasEvidence = [tokens, cacheRead, cacheWrite, tools, active, cost].contains { ($0 ?? 0) > 0 }
        if restHasEvidence {
            let rawRestMoney: [UsageLedgerMoneyAmount] = (cost ?? 0) > 0
                ? [UsageLedgerMoneyAmount(kind: identity.lane.moneyKind, amount: try MicroUSD(cost ?? 0))]
                : []
            let (restCounts, restMoney) = correctedWhole(rawRestCounts, rawRestMoney)
            if let built = try fact(tail: "week:\(weekKey):remainder", profile: nil, counts: restCounts, money: restMoney) {
                facts.append(built)
            }
        }
        return facts
    }

    private static func checkWeeklyParts(
        summaries: [SessionSummary],
        storedTotal: Int64?,
        sourceName: String,
        warnings: inout [UsageLedgerLegacyWarning]
    ) throws {
        guard let storedTotal, !summaries.isEmpty else { return }
        var parts: Int64 = 0
        for summary in summaries {
            guard summary.tokens >= 0 else {
                throw UsageLedgerError.negativeCounter(field: "tokens")
            }
            let (sum, overflow) = parts.addingReportingOverflow(Int64(summary.tokens))
            guard !overflow else { throw UsageLedgerError.arithmeticOverflow(field: "tokens") }
            parts = sum
        }
        if parts > storedTotal {
            throw UsageLedgerError.contradictoryFixture(
                "\(sourceName): session parts (\(parts)) exceed the stored weekly total (\(storedTotal))"
            )
        }
        if parts < storedTotal {
            warnings.append(.weeklyTotalExceedsSessionParts)
        }
    }

    /// Day-grain facts, each derived ONLY from a session summary whose own span
    /// lies inside one accounting-zone day AND inside the week it was stored in.
    /// A summary that crosses midnight yields no day fact at all, and a day fact
    /// is at most `.reconstructed` because the source measured a SESSION, not a
    /// day.
    private static func dayFacts(
        from summaries: [SessionSummary],
        weekKey: String,
        lane: UsageLedgerLegacyLane,
        installationID: String,
        measurementSource: String,
        namespace: String,
        stamp: Int64,
        warnings: inout [UsageLedgerLegacyWarning]
    ) throws -> [UsageLedgerFact] {
        guard let weekMonday = AccountingCalendar.mondayStart(forWeekKey: weekKey) else { return [] }
        let weekMondayDayKey = AccountingCalendar.dayKey(for: weekMonday)
        var facts: [UsageLedgerFact] = []

        for summary in summaries {
            guard let finishedAt = summary.finishedAt else { continue }
            let dayKey = AccountingCalendar.dayKey(for: summary.startedAt)
            guard AccountingCalendar.dayKey(for: finishedAt) == dayKey else {
                warnings.append(.crossDaySessionHasNoDayFact)
                continue
            }
            guard let distance = AccountingCalendar.dayKeyDistance(from: weekMondayDayKey, to: dayKey),
                  (0..<7).contains(distance) else {
                warnings.append(.summaryOutsideTheWeekHasNoDayFact)
                continue
            }
            guard summary.tokens > 0 || summary.cost > 0 else { continue }

            let counts = UsageLedgerCounts(
                totalTokens: try counter(summary.tokens, field: "tokens"),
                inputTokens: try counter(summary.inputTokens, field: "input_tokens"),
                cacheReadTokens: try counter(summary.cacheRead, field: "cache_read"),
                cacheWriteTokens: try counter(summary.cacheCreation, field: "cache_creation"),
                toolCallCount: try toolCallTotal(summary.toolCounts),
                activeMilliseconds: try milliseconds(seconds: summary.activeTime, field: "active_time")
            )
            var money: [UsageLedgerMoneyAmount] = []
            if summary.cost > 0 {
                money.append(
                    UsageLedgerMoneyAmount(
                        kind: lane.moneyKind,
                        amount: try microUSD(fromLegacyAmount: summary.cost, field: "cost")
                    )
                )
            }
            let fact = UsageLedgerFact(
                installationID: installationID,
                measurementSource: measurementSource,
                sourceEventID: eventID(namespace: namespace, "day:\(dayKey):\(summary.id)"),
                sourceRevision: 1,
                harness: lane.harness,
                provider: lane.providerLabel,
                model: unspecifiedModelLabel,
                billingClass: lane.billingClass,
                quality: .reconstructed,
                periodGrain: .day,
                dayKey: dayKey,
                counts: counts,
                money: money,
                sourceAtMs: try timestampMs(summary.startedAt, field: "startedAt"),
                // The plan's stamp: the legacy record was OBSERVED by this
                // importer when it was read, whatever instant the record covers.
                observedAtMs: stamp
            )
            try fact.validate()
            facts.append(fact)
        }
        return facts
    }

    private static func makePlan(
        identity: UsageLedgerLegacySourceIdentity,
        installationID: String,
        digest: String,
        byteCount: Int,
        weekKey: String,
        legacyWeekID: String?,
        normalized: Bool,
        baselineCount: Int,
        profileCount: Int,
        facts: [UsageLedgerFact],
        warnings: [UsageLedgerLegacyWarning]
    ) -> UsageLedgerLegacyImportPlan {
        UsageLedgerLegacyImportPlan(
            sourceKind: identity.sourceKind,
            sourceIdentity: identity.sourceIdentity,
            measurementSource: identity.measurementSource,
            installationID: installationID,
            contentDigest: digest,
            byteCount: byteCount,
            weekKey: weekKey,
            legacyWeekID: legacyWeekID,
            legacyWeekIDNormalized: normalized,
            baselineCount: baselineCount,
            profileCount: profileCount,
            facts: facts,
            weekFactCount: facts.filter { $0.periodGrain == .week }.count,
            dayFactCount: facts.filter { $0.periodGrain == .day }.count,
            warnings: warnings
        )
    }
}

// MARK: - Store import

private let importReceiptColumns =
    "source_kind, source_identity, content_digest, import_sequence, supersedes_digest, "
    + "imported_at_ms, result, fact_count, source_week_id, week_key, superseded_at_ms"

extension UsageLedgerStore {
    /// Persists one planned import. Receipt bookkeeping and the fact-set
    /// replacement happen in ONE transaction, so a crash can never leave a
    /// current receipt without the facts it describes (or the reverse).
    ///
    /// Rules the receipt table cannot express by itself:
    ///   - an identical digest is a NO-OP: no write, no new receipt;
    ///   - a changed digest advances `import_sequence`, records
    ///     `supersedes_digest`, marks the previous row superseded, and replaces
    ///     EVERY fact previously imported for this identity — at every grain, and
    ///     strictly inside this identity's own event-ID namespace — so no stale
    ///     day or week fact survives, while a sibling source identity in the same
    ///     lane/`measurement_source` keeps every fact it owns.
    public func importLegacyPlan(
        _ plan: UsageLedgerLegacyImportPlan,
        importedAtMs: Int64? = nil
    ) throws -> UsageLedgerImportOutcome {
        _ = try requireOpen()
        try plan.validate()
        let stamp = importedAtMs ?? Self.currentMilliseconds()
        guard stamp >= 0 else { throw UsageLedgerError.negativeTimestamp(field: "imported_at_ms") }

        let known = try queryText("SELECT installation_id FROM installation WHERE installation_id = ?;") { statement in
            try self.bind(statement, 1, plan.installationID)
        }
        guard known != nil else { throw UsageLedgerError.unknownInstallation(plan.installationID) }

        var outcome: UsageLedgerImportOutcome = .unchanged(sequence: 0)
        try inTransaction {
            let current = try currentReceiptRow(
                sourceKind: plan.sourceKind,
                sourceIdentity: plan.sourceIdentity
            )
            if let current, current.contentDigest == plan.contentDigest {
                outcome = .unchanged(sequence: current.importSequence)
                return
            }
            let sequence = (current?.importSequence ?? 0) + 1
            if let current {
                try withStatement(
                    "UPDATE import_receipt SET result = 'superseded', superseded_at_ms = ? "
                        + "WHERE source_kind = ? AND source_identity = ? AND content_digest = ?;"
                ) { statement in
                    try self.bindInt64(statement, 1, stamp)
                    try self.bind(statement, 2, plan.sourceKind)
                    try self.bind(statement, 3, plan.sourceIdentity)
                    try self.bind(statement, 4, current.contentDigest)
                    try self.stepToCompletion(statement)
                }
            }
            // Replace across grains INSIDE this source identity's OWN event-ID
            // namespace: one identity owns exactly ONE current fact set, and a
            // sibling source in the same lane (its own namespace) is never
            // touched. The predicate is two exact bounded strings derived from
            // the validated lowercase-hex namespace — there is no wildcard and
            // no escaping anywhere in it, and `plan.validate()` has already
            // proved that every fact in the plan lives in this namespace.
            let namespaceRange = try UsageLedgerLegacyImport.sourceEventIDRange(
                forSourceIdentity: plan.sourceIdentity
            )
            try withStatement(
                "DELETE FROM usage_fact WHERE installation_id = ? AND measurement_source = ? "
                    + "AND source_event_id >= ? AND source_event_id < ?;"
            ) { statement in
                try self.bind(statement, 1, plan.installationID)
                try self.bind(statement, 2, plan.measurementSource)
                try self.bind(statement, 3, namespaceRange.lower)
                try self.bind(statement, 4, namespaceRange.upper)
                try self.stepToCompletion(statement)
            }
            _ = try applyFactsInOpenTransaction(plan.facts)
            try withStatement(
                "INSERT INTO import_receipt (source_kind, source_identity, content_digest, import_sequence, "
                    + "supersedes_digest, imported_at_ms, result, fact_count, source_week_id, week_key, "
                    + "superseded_at_ms) VALUES (?, ?, ?, ?, ?, ?, 'imported', ?, ?, ?, NULL);"
            ) { statement in
                try self.bind(statement, 1, plan.sourceKind)
                try self.bind(statement, 2, plan.sourceIdentity)
                try self.bind(statement, 3, plan.contentDigest)
                try self.bindInt64(statement, 4, Int64(sequence))
                try self.bind(statement, 5, current?.contentDigest)
                try self.bindInt64(statement, 6, stamp)
                try self.bindInt64(statement, 7, Int64(plan.facts.count))
                try self.bind(statement, 8, plan.legacyWeekID)
                try self.bind(statement, 9, plan.weekKey)
                try self.stepToCompletion(statement)
            }
            outcome = .imported(
                sequence: sequence,
                supersededDigest: current?.contentDigest,
                factCount: plan.facts.count
            )
        }
        try ensurePrivateArtifacts()
        return outcome
    }

    /// Every receipt ever recorded for one identity, newest sequence first.
    public func importReceipts(sourceKind: String, sourceIdentity: String) throws -> [UsageLedgerImportReceipt] {
        _ = try requireOpen()
        return try withStatement(
            "SELECT \(importReceiptColumns) FROM import_receipt "
                + "WHERE source_kind = ? AND source_identity = ? ORDER BY import_sequence DESC;"
        ) { statement in
            try self.bind(statement, 1, sourceKind)
            try self.bind(statement, 2, sourceIdentity)
            var rows: [UsageLedgerImportReceipt] = []
            while try self.stepRow(statement) {
                if let row = self.importReceiptRow(statement) { rows.append(row) }
            }
            return rows
        }
    }

    /// The single non-superseded receipt for one identity, if any.
    public func currentImportReceipt(
        sourceKind: String,
        sourceIdentity: String
    ) throws -> UsageLedgerImportReceipt? {
        _ = try requireOpen()
        return try currentReceiptRow(sourceKind: sourceKind, sourceIdentity: sourceIdentity)
    }

    /// Bounded fact count for one measurement source, optionally per grain.
    public func ledgerFactCount(
        installationID: String,
        measurementSource: String,
        periodGrain: UsageLedgerPeriodGrain? = nil
    ) throws -> Int {
        _ = try requireOpen()
        let sql = periodGrain == nil
            ? "SELECT count(*) FROM usage_fact WHERE installation_id = ? AND measurement_source = ?;"
            : "SELECT count(*) FROM usage_fact WHERE installation_id = ? AND measurement_source = ? "
                + "AND period_grain = ?;"
        return try withStatement(sql) { statement -> Int in
            try self.bind(statement, 1, installationID)
            try self.bind(statement, 2, measurementSource)
            if let periodGrain {
                try self.bind(statement, 3, periodGrain.rawValue)
            }
            guard try self.stepRow(statement), let count = self.columnInt64(statement, 0) else { return 0 }
            return Int(count)
        }
    }

    /// True when this installation already holds a DAY fact for `harness`
    /// inside `week`, from any source. Reports then read that week from its
    /// days and never from its weekly total (`UsageLedgerWeekComposition`).
    public func hasDayFacts(installationID: String, harness: UsageHarness, week: UsageLedgerWeekSpan) throws -> Bool {
        _ = try requireOpen()
        return try withStatement(
            "SELECT 1 FROM usage_fact WHERE installation_id = ? AND harness = ? AND period_grain = 'day' "
                + "AND day_key BETWEEN ? AND ? LIMIT 1;"
        ) { statement -> Bool in
            try self.bind(statement, 1, installationID)
            try self.bind(statement, 2, harness.rawValue)
            try self.bind(statement, 3, week.firstDayKey)
            try self.bind(statement, 4, week.lastDayKey)
            return try self.stepRow(statement)
        }
    }

    // MARK: Receipt rows

    private func currentReceiptRow(
        sourceKind: String,
        sourceIdentity: String
    ) throws -> UsageLedgerImportReceipt? {
        try withStatement(
            "SELECT \(importReceiptColumns) FROM import_receipt "
                + "WHERE source_kind = ? AND source_identity = ? AND superseded_at_ms IS NULL;"
        ) { statement -> UsageLedgerImportReceipt? in
            try self.bind(statement, 1, sourceKind)
            try self.bind(statement, 2, sourceIdentity)
            guard try self.stepRow(statement) else { return nil }
            return self.importReceiptRow(statement)
        }
    }

    private func importReceiptRow(_ statement: OpaquePointer) -> UsageLedgerImportReceipt? {
        guard let kind = columnText(statement, 0),
              let identity = columnText(statement, 1),
              let digest = columnText(statement, 2),
              let sequence = columnInt64(statement, 3),
              let importedAt = columnInt64(statement, 5),
              let rawResult = columnText(statement, 6),
              let result = UsageLedgerImportReceiptResult(rawValue: rawResult),
              let factCount = columnInt64(statement, 7) else { return nil }
        return UsageLedgerImportReceipt(
            sourceKind: kind,
            sourceIdentity: identity,
            contentDigest: digest,
            importSequence: Int(sequence),
            supersedesDigest: columnText(statement, 4),
            importedAtMs: importedAt,
            result: result,
            factCount: Int(factCount),
            sourceWeekID: columnText(statement, 8),
            weekKey: columnText(statement, 9),
            supersededAtMs: columnInt64(statement, 10)
        )
    }
}
