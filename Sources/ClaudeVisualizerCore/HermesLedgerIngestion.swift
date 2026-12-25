import Foundation
import SQLite3

/// The two INDEPENDENT Hermes measurement sources. They are selectable at query
/// time and are never summed with each other.
public enum HermesLedgerMeasurementSource {
    /// The per-model lane (`session_model_usage`). The additive authority when
    /// the table is present, complete and trustworthy.
    public static let sessionModelUsage = "hermes.session_model_usage.v1"
    /// The per-session lane (`sessions`). The reconciliation/fallback source.
    public static let sessions = "hermes.sessions.v1"
    public static let all: [String] = [sessionModelUsage, sessions]

    public static func owning(cursorID: String) -> String? {
        if cursorID.hasPrefix(HermesLedgerCursorKey.modelUsagePrefix) { return sessionModelUsage }
        if cursorID.hasPrefix(HermesLedgerCursorKey.sessionsPrefix) { return sessions }
        return nil
    }
}

/// Why a session was published from the session lane instead of the per-model
/// lane. Always typed, never free text.
public enum HermesLedgerFallbackReason: String, Equatable, Sendable, CaseIterable {
    case modelTableAbsent = "model_table_absent"
    case modelLaneSchemaDrift = "model_lane_schema_drift"
    case noModelRowsForSession = "no_model_rows_for_session"
}

/// Coverage and degradation notices.
///
/// Every associated value is either a bounded source identifier, a bounded
/// catalogue value or a counter. No warning can carry prose, a path, a prompt, a
/// base URL or a task.
public enum HermesLedgerWarning: Equatable, Sendable {
    case firstObservationBaselineEstablished
    case counterRegressionRebaselined(fields: [String])
    case baselineFieldsUnavailable(fields: [String])
    case crossedDayBoundaryUnattributed(dayKey: String, totalTokens: Int64)
    case sessionsLaneFallback(reason: HermesLedgerFallbackReason, sessionID: String)
    case modelTableAbsent
    case schemaDrift(table: String, missing: [String])
    case rowCapExceeded(table: String)
    case byteCapExceeded
    case timedOut
    case cancelled
    case notCommitEligible(origin: String)
    case unopenableSource
    case rejectedRow(table: String, reason: String)
    case rejectedCounter(table: String, field: String)
    case rejectedTimestamp(table: String, field: String)
    case unobservedBaselineKey(cursorID: String)
    case sessionRowAbsentForModelRow(sessionID: String)
    case unmappedCostStatus
    case pricingUnavailable(model: String)
    /// The source schema this profile is being read under is not the schema its
    /// baselines were taken under. The delta is therefore not comparable: the
    /// key rebaselines with a ZERO delta and a typed notice instead of folding
    /// two different schemas into one usage number.
    case sourceSchemaEpochChanged(from: String, to: String)
    /// s127: a delta whose gap crossed local midnight was spread over the days
    /// it spans (by the session's message activity per hour, else by time)
    /// instead of being left unattributed.
    case crossedDayBoundarySpread(dayKeys: [String], totalTokens: Int64)
    /// s127: a key first seen AFTER its profile's history rebuild is new usage,
    /// so its whole cumulative amount is attributed over its own window.
    case firstObservationAttributed(totalTokens: Int64)

    public var code: String {
        switch self {
        case .firstObservationBaselineEstablished: return "first_observation_baseline"
        case .counterRegressionRebaselined: return "counter_regression_rebaselined"
        case .baselineFieldsUnavailable: return "baseline_fields_unavailable"
        case .crossedDayBoundaryUnattributed: return "crossed_day_boundary_unattributed"
        case .sessionsLaneFallback: return "sessions_lane_fallback"
        case .modelTableAbsent: return "model_table_absent"
        case .schemaDrift: return "schema_drift"
        case .rowCapExceeded: return "row_cap_exceeded"
        case .byteCapExceeded: return "byte_cap_exceeded"
        case .timedOut: return "timed_out"
        case .cancelled: return "cancelled"
        case .notCommitEligible: return "not_commit_eligible"
        case .unopenableSource: return "unopenable_source"
        case .rejectedRow: return "rejected_row"
        case .rejectedCounter: return "rejected_counter"
        case .rejectedTimestamp: return "rejected_timestamp"
        case .unobservedBaselineKey: return "unobserved_baseline_key"
        case .sessionRowAbsentForModelRow: return "session_row_absent"
        case .unmappedCostStatus: return "unmapped_cost_status"
        case .pricingUnavailable: return "pricing_unavailable"
        case .sourceSchemaEpochChanged: return "source_schema_epoch_changed"
        case .crossedDayBoundarySpread: return "crossed_day_boundary_spread"
        case .firstObservationAttributed: return "first_observation_attributed"
        }
    }

    /// A bounded, human-readable detail. Built only from catalogue values and
    /// identifiers that are already allowed to leave the process.
    public var detail: String {
        switch self {
        case .firstObservationBaselineEstablished:
            return "first observation of a pre-existing cumulative row: zero-delta baseline"
        case .counterRegressionRebaselined(let fields):
            return "counters went backwards: \(fields.joined(separator: ","))"
        case .baselineFieldsUnavailable(let fields):
            return "no stored baseline for \(fields.joined(separator: ","))"
        case .crossedDayBoundaryUnattributed(let dayKey, let totalTokens):
            return "gap crossing into \(dayKey): \(totalTokens) tokens stay unattributed"
        case .sessionsLaneFallback(let reason, let sessionID):
            return "\(reason.rawValue) (\(sessionID))"
        case .modelTableAbsent:
            return "the per-model table is absent"
        case .schemaDrift(let table, let missing):
            return "\(table) is missing \(missing.joined(separator: ","))"
        case .rowCapExceeded(let table):
            return "\(table) exceeded its row cap"
        case .byteCapExceeded:
            return "the decoded-byte cap was exceeded"
        case .timedOut:
            return "the sweep exceeded its time cap"
        case .cancelled:
            return "the sweep was cancelled"
        case .notCommitEligible(let origin):
            return "a \(origin) generation is not commit-eligible"
        case .unopenableSource:
            return "the source database could not be opened read-only"
        case .rejectedRow(let table, let reason):
            return "\(table) row rejected: \(reason)"
        case .rejectedCounter(let table, let field):
            return "\(table).\(field) is not a usable counter"
        case .rejectedTimestamp(let table, let field):
            return "\(table).\(field) is not a usable instant"
        case .unobservedBaselineKey(let cursorID):
            return "a baselined key is absent from this complete sweep (\(cursorID))"
        case .sessionRowAbsentForModelRow(let sessionID):
            return "no session row for \(sessionID): the parent link is unavailable"
        case .unmappedCostStatus:
            return "the reported cost status has no established spend semantics"
        case .pricingUnavailable(let model):
            return "no published rate for \(model)"
        case .sourceSchemaEpochChanged(let from, let to):
            return "source schema epoch \(from) → \(to): rebaselined without a delta"
        case .crossedDayBoundarySpread(let dayKeys, let totalTokens):
            return "gap across midnight: \(totalTokens) tokens spread over \(dayKeys.joined(separator: ","))"
        case .firstObservationAttributed(let totalTokens):
            return "new key after the history rebuild: \(totalTokens) tokens attributed"
        }
    }
}

// MARK: - Observations

/// One `sessions` row, restricted to the fields the ledger may hold.
///
/// STRUCTURALLY PRIVATE: this type has no field for a title, a working
/// directory, a path, a task, a prompt, a message body, a system-prompt hash, an
/// environment value, a command line, a base URL or any credential, so none of
/// them can reach a fact even by mistake. `sessions.model` is deliberately
/// absent as well: it is the row's CURRENT display model and must never be
/// attributed as history.
public struct HermesLedgerSessionObservation: Equatable, Sendable {
    public let projectID: String?
    public let profileID: String
    public let sessionID: String
    public let parentSessionID: String?
    public let billingProvider: String?
    public let billingMode: String?
    public let apiCallCount: Int64?
    public let toolCallCount: Int64?
    public let inputTokens: Int64?
    public let outputTokens: Int64?
    public let cacheReadTokens: Int64?
    public let cacheWriteTokens: Int64?
    public let reasoningTokens: Int64?
    public let estimatedCostMicroUSD: Int64?
    public let actualCostMicroUSD: Int64?
    public let costStatus: String?
    public let costSource: String?
    public let startedAtMs: Int64?

    public init(
        profileID: String,
        sessionID: String,
        parentSessionID: String?,
        billingProvider: String?,
        billingMode: String?,
        apiCallCount: Int64?,
        toolCallCount: Int64?,
        inputTokens: Int64?,
        outputTokens: Int64?,
        cacheReadTokens: Int64?,
        cacheWriteTokens: Int64?,
        reasoningTokens: Int64?,
        estimatedCostMicroUSD: Int64?,
        actualCostMicroUSD: Int64?,
        costStatus: String?,
        costSource: String?,
        startedAtMs: Int64?,
        projectID: String? = nil
    ) {
        self.profileID = profileID
        self.sessionID = sessionID
        self.parentSessionID = parentSessionID
        self.billingProvider = billingProvider
        self.billingMode = billingMode
        self.apiCallCount = apiCallCount
        self.toolCallCount = toolCallCount
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.reasoningTokens = reasoningTokens
        self.estimatedCostMicroUSD = estimatedCostMicroUSD
        self.actualCostMicroUSD = actualCostMicroUSD
        self.costStatus = costStatus
        self.costSource = costSource
        self.startedAtMs = startedAtMs
        self.projectID = projectID
    }
}

/// One `session_model_usage` row. The additive authority when complete.
///
/// `billingBaseURL` and `task` are LOCAL-ONLY cursor-key material: they take
/// part in the baseline key digest so two routes or tasks are never merged, and
/// they are excluded from every fact, report and export column by construction
/// (the fact builder below never reads them).
public struct HermesLedgerModelObservation: Equatable, Sendable {
    public let profileID: String
    public let sessionID: String
    public let model: String
    public let billingProvider: String
    public let billingBaseURL: String
    public let billingMode: String
    public let task: String
    public let apiCallCount: Int64
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWriteTokens: Int64
    public let reasoningTokens: Int64
    /// Reported cost, integer micro-USD. OPTIONAL on purpose: a source that
    /// reports no amount is UNAVAILABLE, and EMPTY IS NOT ZERO. A measured zero
    /// (`0`) and an absent value (`nil`) are different facts about the source,
    /// and a column that appears after an earlier baseline must be differenced
    /// from "no baseline", never from an invented zero.
    public let estimatedCostMicroUSD: Int64?
    public let actualCostMicroUSD: Int64?
    public let costStatus: String?
    public let costSource: String?
    public let firstSeenMs: Int64?
    public let lastSeenMs: Int64?

    public init(
        profileID: String,
        sessionID: String,
        model: String,
        billingProvider: String,
        billingBaseURL: String,
        billingMode: String,
        task: String,
        apiCallCount: Int64,
        inputTokens: Int64,
        outputTokens: Int64,
        cacheReadTokens: Int64,
        cacheWriteTokens: Int64,
        reasoningTokens: Int64,
        estimatedCostMicroUSD: Int64?,
        actualCostMicroUSD: Int64?,
        costStatus: String?,
        costSource: String?,
        firstSeenMs: Int64?,
        lastSeenMs: Int64?
    ) {
        self.profileID = profileID
        self.sessionID = sessionID
        self.model = model
        self.billingProvider = billingProvider
        self.billingBaseURL = billingBaseURL
        self.billingMode = billingMode
        self.task = task
        self.apiCallCount = apiCallCount
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.reasoningTokens = reasoningTokens
        self.estimatedCostMicroUSD = estimatedCostMicroUSD
        self.actualCostMicroUSD = actualCostMicroUSD
        self.costStatus = costStatus
        self.costSource = costSource
        self.firstSeenMs = firstSeenMs
        self.lastSeenMs = lastSeenMs
    }
}

// MARK: - Sweep

/// The explicit caps of one bounded ledger sweep. Every one of them turns an
/// overrun into a typed, non-committable generation rather than a partial read.
///
/// #244: an overrun rejects the WHOLE profile, every round, so a cap is a
/// safety bound against a runaway or damaged source and never a size a real
/// profile may reach. Hermes keeps about sixty days of sessions; a profile
/// that runs scheduled jobs holds several thousand rows and passed the
/// earlier bound of 4,000 sessions, after which none of its usage reached the
/// ledger. The bounds below are about twenty times the largest profile seen,
/// the model-row bound equals the history reader's
/// (`HermesLedgerHistoryCaps`), and a profile that still passes one is
/// recorded and reported (`HermesLedgerStalls`), never silently skipped.
public struct HermesLedgerSweepCaps: Equatable, Sendable {
    public var maximumSessionRows: Int
    public var maximumModelRows: Int
    public var maximumDecodedBytes: Int
    public var maximumDurationMilliseconds: Int
    public var busyTimeoutMilliseconds: Int

    public init(
        maximumSessionRows: Int = 100_000,
        maximumModelRows: Int = 200_000,
        maximumDecodedBytes: Int = 96 * 1024 * 1024,
        maximumDurationMilliseconds: Int = 5_000,
        busyTimeoutMilliseconds: Int = 1_000
    ) {
        self.maximumSessionRows = maximumSessionRows
        self.maximumModelRows = maximumModelRows
        self.maximumDecodedBytes = maximumDecodedBytes
        self.maximumDurationMilliseconds = maximumDurationMilliseconds
        self.busyTimeoutMilliseconds = busyTimeoutMilliseconds
    }

    public static let `default` = HermesLedgerSweepCaps()
}

/// One profile's complete read, with its provenance.
public struct HermesLedgerSweep: Equatable, Sendable {
    /// How this generation came to exist. Only `.fresh` may commit.
    public enum Origin: String, Equatable, Sendable, CaseIterable {
        /// A complete, first-hand read of both source tables.
        case fresh
        /// The profile's already-derived generation was reused because the
        /// source could not be re-read. Never commit-eligible.
        case retainedLastGood
        /// Complete read lost to a row or byte cap.
        case partial
        case timedOut
        case schemaDrift
        case cancelled
    }

    public let profileID: String
    public let origin: Origin
    public let observedAtMs: Int64
    /// The bounded fingerprint of the SESSIONS-lane SOURCE SCHEMA this
    /// generation was read under. Every session-lane baseline records it, and a
    /// baseline taken under a different epoch rebaselines with a zero delta
    /// instead of being differenced across two incomparable schemas.
    public let schemaEpoch: String
    /// The PER-MODEL lane's own epoch. It is deliberately SEPARATE: a schema
    /// change in one lane is a rebaseline for THAT lane, and it cannot reset the
    /// other one — the two tables' counters are read through different
    /// projections and are never comparable to each other.
    public let modelSchemaEpoch: String
    public let sessions: [HermesLedgerSessionObservation]
    public let modelRows: [HermesLedgerModelObservation]
    public let warnings: [HermesLedgerWarning]
    /// LOCAL-ONLY: the source database this generation was read from, so a
    /// cross-midnight delta can look up the session's message activity per
    /// hour. Never persisted, never part of a fact.
    public let databasePath: String?
    /// This generation intentionally contains only changed sessions. Absence
    /// is not deletion; a periodic complete sweep owns missing-key coverage.
    public let isIncremental: Bool

    public init(
        profileID: String,
        origin: Origin,
        observedAtMs: Int64,
        schemaEpoch: String,
        modelSchemaEpoch: String,
        sessions: [HermesLedgerSessionObservation],
        modelRows: [HermesLedgerModelObservation],
        warnings: [HermesLedgerWarning],
        databasePath: String? = nil,
        isIncremental: Bool = false
    ) {
        self.isIncremental = isIncremental
        self.databasePath = databasePath
        self.profileID = profileID
        self.origin = origin
        self.observedAtMs = observedAtMs
        self.schemaEpoch = schemaEpoch
        self.modelSchemaEpoch = modelSchemaEpoch
        self.sessions = sessions
        self.modelRows = modelRows
        self.warnings = warnings
    }

    /// A retained, partial, timed-out, drifted or cancelled generation must not
    /// advance a baseline or publish a fact.
    public var isCommitEligible: Bool { origin == .fresh }

    /// The same source rows, re-labelled with a different provenance. The scan
    /// retains an already-derived generation; relabelling it is the only honest
    /// way to hand it on without pretending it is fresh.
    public func withOrigin(_ origin: Origin) -> HermesLedgerSweep {
        HermesLedgerSweep(
            profileID: profileID,
            origin: origin,
            observedAtMs: observedAtMs,
            schemaEpoch: schemaEpoch,
            modelSchemaEpoch: modelSchemaEpoch,
            sessions: sessions,
            modelRows: modelRows,
            warnings: warnings,
            databasePath: databasePath, isIncremental: isIncremental
        )
    }

    public var hasTrustworthyModelLane: Bool {
        !warnings.contains { warning in
            if case .modelTableAbsent = warning { return true }
            if case .schemaDrift(table: HermesLedgerSourceReader.modelTable, missing: _) = warning { return true }
            return false
        }
    }
}

// MARK: - Read-only bounded source reader

/// The dedicated ledger sweep over ONE Hermes profile database.
///
/// Plan 1 read-only discipline, applied to the ledger lane:
///
/// - the connection is `SQLITE_OPEN_READONLY` with a bounded busy timeout, and
///   the source is never checkpointed, copied, recovered or written;
/// - every statement is a static fragment over the TWO allowed tables, and the
///   only bound value is the row cap;
/// - a row cap is probed with ONE EXTRA ROW, so truncation is detected rather
///   than silently ingested;
/// - decoded bytes and elapsed time are capped, and cancellation is observed
///   between rows;
/// - one malformed row is dropped with a typed warning instead of blanking the
///   lane, and a schema change is a typed drift of the profile, not an
///   invitation to widen what is read.
///
/// There are no prompts, titles, paths, tasks, base URLs, hashes, environments,
/// commands or credentials anywhere in this surface, and no unrelated table is
/// ever named.
public enum HermesLedgerSourceReader {
    public static let sessionTable = "sessions"
    public static let modelTable = "session_model_usage"

    /// Selected columns, in projection order. Required columns exist in the
    /// observed schema (Plan 0 inventory §3.2 and the product's own metadata
    /// read); optional ones are ALTER-added and degrade to unavailable.
    public static let sessionColumns: [String] = [
        "id", "parent_session_id", "archived", "billing_provider", "billing_mode",
        "api_call_count", "tool_call_count", "input_tokens", "output_tokens",
        "cache_read_tokens", "cache_write_tokens", "estimated_cost_usd", "started_at",
        "reasoning_tokens", "cost_status", "cost_source", "actual_cost_usd",
    ]
    /// The selected columns the lane cannot read a row without. PUBLIC because
    /// the audit test has to prove the epoch rule is derived from exactly the
    /// allowed selected schema.
    public static let sessionRequiredColumns = [
        "id", "parent_session_id", "archived", "billing_provider", "billing_mode",
        "api_call_count", "tool_call_count", "input_tokens", "output_tokens",
        "cache_read_tokens", "cache_write_tokens", "estimated_cost_usd", "started_at",
    ]
    /// The selected columns the lane treats as optional: their appearance or
    /// disappearance is what a source-schema epoch exists to catch.
    public static let sessionOptionalColumns = [
        "reasoning_tokens", "cost_status", "cost_source", "actual_cost_usd",
    ]

    /// The per-model table's columns are the published primary key plus its
    /// counters, so all of them are required: a missing one means the source
    /// schema changed and the lane must stop rather than read half a row.
    public static let modelColumns: [String] = [
        "session_id", "model", "billing_provider", "billing_base_url", "billing_mode", "task",
        "api_call_count", "input_tokens", "output_tokens", "cache_read_tokens",
        "cache_write_tokens", "reasoning_tokens", "estimated_cost_usd", "actual_cost_usd",
        "cost_status", "cost_source", "first_seen", "last_seen",
    ]
    static let modelRequiredColumns = modelColumns

    /// Repository-consistent bound for a value that becomes a LEDGER identifier
    /// (`session_id`, `model`, `billing_provider`, `parent_session_id`). It is
    /// the store's own identifier bound, so a row accepted here can never be
    /// refused later by `validateIdentifier` in the middle of a profile commit.
    public static let maximumIdentifierBytes = UsageLedgerLimits.maximumIdentifierLength

    /// Bound for LOCAL-ONLY cursor-key material (`billing_base_url`, `task`,
    /// `billing_mode`). These never leave the process, but they are digested
    /// into a cursor identity and counted against the sweep's byte cap, so an
    /// unbounded value would let one row carry an arbitrary payload into the
    /// lane's accounting.
    public static let maximumKeyMaterialBytes = 200

    /// A value that may become a ledger identifier: non-blank, inside the
    /// identifier bound, and free of control characters — exactly the rule the
    /// store re-checks, applied BEFORE the row is retained so a rejected row can
    /// never fail a whole profile's commit.
    public static func isUsableIdentifier(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, value.count <= maximumIdentifierBytes else { return false }
        return value.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    /// Bounded, opaque key material. A value inside the bound is kept verbatim
    /// so two different routes/tasks can never merge; an oversized or
    /// control-character-bearing value is replaced by a fixed-width digest
    /// token, so the row is still usable, two distinct values still never
    /// merge, and no raw task/base-URL text can be retained or counted.
    public static func boundedKeyMaterial(_ value: String) -> String {
        if value.count <= maximumKeyMaterialBytes,
           value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
            return value
        }
        let digest = HermesLedgerCursorKey.digest(
            "hermes-key-material-v1:" + HermesLedgerCursorKey.canonical([value])
        )
        return "key-" + String(digest.prefix(28))
    }

    /// The exact SQL surface, for the audit that proves only the two allowed
    /// tables are ever named.
    public static var sqlSurface: String {
        sessionStatement(available: Set(sessionColumns)) + "\n" + modelStatement
    }

    static func sessionStatement(available: Set<String>) -> String {
        let projection = (sessionColumns + ["cwd", "git_repo_root"])
            .map { available.contains($0) ? $0 : "NULL" }
            .joined(separator: ", ")
        return "SELECT \(projection) FROM \(sessionTable) WHERE archived = 0 ORDER BY id LIMIT ?;"
    }

    /// The per-model projection reads `session_model_usage` joined to the
    /// ALLOWED `sessions` table on the owning session, and keeps the same
    /// `archived = 0` authority the session lane uses.
    ///
    /// Without that filter a model row whose owning session is archived (or
    /// whose session row is gone) would keep accruing, even though Plan 3
    /// requires non-archived cumulative rows and explicit finalization for
    /// archived/aged-out ones. Aliases keep the two permitted tables the only
    /// names in the statement, and the join is the ONLY cross-table predicate:
    /// nothing is read from `sessions` except its own id and archived flag.
    static var modelStatement: String {
        let projection = modelColumns.map { "usage.\($0)" }.joined(separator: ", ")
        let order = ["session_id", "model", "billing_provider", "billing_base_url", "billing_mode", "task"]
            .map { "usage.\($0)" }
            .joined(separator: ", ")
        return "SELECT \(projection) FROM \(modelTable) AS usage "
            + "JOIN \(sessionTable) AS owning ON owning.id = usage.session_id "
            + "WHERE owning.archived = 0 ORDER BY \(order) LIMIT ?;"
    }

    public static func sweep(
        databasePath: String,
        profileID: String,
        observedAtMs: Int64,
        caps: HermesLedgerSweepCaps = .default,
        sessionIDs: Set<String>? = nil,
        isCancelled: () -> Bool = { false }
    ) -> HermesLedgerSweep {
        var warnings: [HermesLedgerWarning] = []
        // A generation that could not read the schema at all still carries a
        // deterministic token, so every rejected sweep has the same shape as a
        // readable one. It is never commit-eligible, so no baseline ever records
        // it.
        let unreadableSessionEpoch = HermesLedgerSchemaEpoch.sessionLaneToken(
            sessionColumnsPresent: []
        )
        let unreadableModelEpoch = HermesLedgerSchemaEpoch.modelLaneToken(
            modelColumnsPresent: [],
            modelLane: .absent
        )

        func rejected(
            _ origin: HermesLedgerSweep.Origin,
            _ extra: [HermesLedgerWarning],
            schemaEpoch: String? = nil
        ) -> HermesLedgerSweep {
            HermesLedgerSweep(
                profileID: profileID,
                origin: origin,
                observedAtMs: observedAtMs,
                schemaEpoch: schemaEpoch ?? unreadableSessionEpoch,
                modelSchemaEpoch: unreadableModelEpoch,
                sessions: [],
                modelRows: [],
                warnings: warnings + extra
            )
        }

        let deadline = DispatchTime.now().uptimeNanoseconds
            + UInt64(max(0, caps.maximumDurationMilliseconds)) * 1_000_000
        func expired() -> Bool { DispatchTime.now().uptimeNanoseconds >= deadline }

        if isCancelled() { return rejected(.cancelled, [.cancelled]) }
        if expired() { return rejected(.timedOut, [.timedOut]) }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databasePath, &handle, flags, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            return rejected(.partial, [.unopenableSource])
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, Int32(max(0, caps.busyTimeoutMilliseconds)))

        guard let sessionAvailability = tableColumns(db, table: sessionTable) else {
            return rejected(.schemaDrift, [.schemaDrift(table: sessionTable, missing: sessionColumns)])
        }
        let missingRequired = sessionRequiredColumns.filter { !sessionAvailability.contains($0) }
        guard missingRequired.isEmpty else {
            return rejected(.schemaDrift, [.schemaDrift(table: sessionTable, missing: missingRequired)])
        }

        var modelAvailability: Set<String>?
        var modelLane: HermesLedgerSchemaEpoch.ModelLane = .absent
        let modelProbe: Set<String>
        switch tableColumnsResult(db, table: modelTable) {
        case .success(let columns): modelProbe = columns
        case .failure: return rejected(.partial, [.unopenableSource])
        }
        if !modelProbe.isEmpty {
            let probe = modelProbe
            let missing = modelRequiredColumns.filter { !probe.contains($0) }
            if missing.isEmpty {
                modelAvailability = probe
                modelLane = .complete
            } else {
                warnings.append(.schemaDrift(table: modelTable, missing: missing))
                modelLane = .drifted
            }
        } else {
            warnings.append(.modelTableAbsent)
        }

        // The two lanes' source-schema epochs of THIS generation. Each is
        // derived only from the ALLOWED selected schema of ITS OWN permitted
        // table — never from a path, a row value, prose, or the other table — so
        // a change in one lane can never reset the other, and an unrelated table
        // can never perturb either.
        let schemaEpoch = HermesLedgerSchemaEpoch.sessionLaneToken(
            sessionColumnsPresent: sessionColumns.filter { sessionAvailability.contains($0) }
        )
        let modelSchemaEpoch = HermesLedgerSchemaEpoch.modelLaneToken(
            modelColumnsPresent: modelColumns.filter { (modelAvailability ?? []).contains($0) },
            modelLane: modelLane
        )

        var bytesUsed = 0
        var byteCapExceeded = false

        // MARK: sessions
        var sessions: [HermesLedgerSessionObservation] = []
        let sessionSQL = sessionStatement(available: sessionAvailability).replacingOccurrences(of: "WHERE archived = 0", with: "WHERE archived = 0" + (sessionIDs.map { " AND id IN (\(HermesSessionReadCursor.sqlList($0)))" } ?? ""))
        let sessionRows = readRows(
            db,
            sql: sessionSQL,
            limit: caps.maximumSessionRows + 1,
            deadlineCheck: expired,
            isCancelled: isCancelled
        )
        switch sessionRows {
        case .cancelled: return rejected(.cancelled, [.cancelled])
        case .timedOut: return rejected(.timedOut, [.timedOut])
        case .failed: return rejected(.partial, [.unopenableSource])
        case .rows(let statement):
            defer { sqlite3_finalize(statement) }
            var readCount = 0
            while true {
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else { return rejected(.partial, [.unopenableSource]) }
                if isCancelled() { return rejected(.cancelled, [.cancelled]) }
                if expired() { return rejected(.timedOut, [.timedOut]) }
                readCount += 1
                switch decodeSessionRow(statement, profileID: profileID, warnings: &warnings) {
                case .decoded(let observation, let bytes):
                    bytesUsed += bytes
                    sessions.append(observation)
                case .rejected(let byteCost):
                    bytesUsed += byteCost
                case .none:
                    break
                }
                if bytesUsed > caps.maximumDecodedBytes {
                    byteCapExceeded = true
                    break
                }
            }
            if readCount > caps.maximumSessionRows {
                return rejected(.partial, [.rowCapExceeded(table: sessionTable)])
            }
        }
        if byteCapExceeded { return rejected(.partial, [.byteCapExceeded]) }

        // MARK: session_model_usage
        var modelRows: [HermesLedgerModelObservation] = []
        if modelAvailability != nil {
            let rows = readRows(
                db,
                sql: modelStatement.replacingOccurrences(of: "WHERE owning.archived = 0", with: "WHERE owning.archived = 0" + (sessionIDs.map { " AND owning.id IN (\(HermesSessionReadCursor.sqlList($0)))" } ?? "")),
                limit: caps.maximumModelRows + 1,
                deadlineCheck: expired,
                isCancelled: isCancelled
            )
            switch rows {
            case .cancelled: return rejected(.cancelled, [.cancelled])
            case .timedOut: return rejected(.timedOut, [.timedOut])
            case .failed: return rejected(.partial, [.unopenableSource])
            case .rows(let statement):
                defer { sqlite3_finalize(statement) }
                var readCount = 0
                while true {
                    let status = sqlite3_step(statement)
                    if status == SQLITE_DONE { break }
                    guard status == SQLITE_ROW else { return rejected(.partial, [.unopenableSource]) }
                    if isCancelled() { return rejected(.cancelled, [.cancelled]) }
                    if expired() { return rejected(.timedOut, [.timedOut]) }
                    readCount += 1
                    switch decodeModelRow(statement, profileID: profileID, warnings: &warnings) {
                    case .decoded(let observation, let bytes):
                        bytesUsed += bytes
                        modelRows.append(observation)
                    case .rejected(let byteCost):
                        bytesUsed += byteCost
                    case .none:
                        break
                    }
                    if bytesUsed > caps.maximumDecodedBytes {
                        byteCapExceeded = true
                        break
                    }
                }
                if readCount > caps.maximumModelRows {
                    return rejected(.partial, [.rowCapExceeded(table: modelTable)])
                }
            }
            if byteCapExceeded { return rejected(.partial, [.byteCapExceeded]) }
        }

        return HermesLedgerSweep(
            profileID: profileID,
            origin: .fresh,
            observedAtMs: observedAtMs,
            schemaEpoch: schemaEpoch,
            modelSchemaEpoch: modelSchemaEpoch,
            sessions: sessions,
            modelRows: modelRows,
            warnings: warnings,
            databasePath: databasePath, isIncremental: sessionIDs != nil
        )
    }

    private enum ReadOutcome {
        case rows(OpaquePointer)
        case failed
        case timedOut
        case cancelled
    }

    private static func readRows(
        _ db: OpaquePointer,
        sql: String,
        limit: Int,
        deadlineCheck: () -> Bool,
        isCancelled: () -> Bool
    ) -> ReadOutcome {
        if isCancelled() { return .cancelled }
        if deadlineCheck() { return .timedOut }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let ready = statement else {
            if let statement { sqlite3_finalize(statement) }
            return .failed
        }
        guard sqlite3_bind_int64(ready, 1, Int64(limit)) == SQLITE_OK else {
            sqlite3_finalize(ready)
            return .failed
        }
        return .rows(ready)
    }

    /// SQLite has no `SQLITE_TRANSIENT` constant in its C module map, only the
    /// sentinel value, so it is spelled out here exactly as the store and the
    /// OpenCode reader do. Using `nil` (= `SQLITE_STATIC`) with a Swift string
    /// would leave SQLite holding a pointer to a temporary that is already gone
    /// by the time the statement steps — the bind reports success and the
    /// parameter reads back empty.
    static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Column names for one table, or nil when the table is absent.
    /// `pragma_table_info` is a table-valued function over the SCHEMA, so the
    /// table name is a bound value and no other table is ever touched.
    static func tableColumns(_ db: OpaquePointer, table: String) -> Set<String>? {
        guard case .success(let columns) = tableColumnsResult(db, table: table), !columns.isEmpty else { return nil }
        return columns
    }

    /// Absence is a complete empty catalog read; a failed/partial catalog
    /// read must never masquerade as an optional table being absent.
    static func tableColumnsResult(_ db: OpaquePointer, table: String) -> Result<Set<String>, SQLiteFailureCode> {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "SELECT name FROM pragma_table_info(?);", -1, &statement, nil)
        guard prepared == SQLITE_OK, let ready = statement else {
            if let statement { sqlite3_finalize(statement) }
            return .failure(SQLiteFailureCode(code: prepared))
        }
        defer { sqlite3_finalize(ready) }
        let bound = sqlite3_bind_text(ready, 1, table, -1, transientDestructor)
        guard bound == SQLITE_OK else { return .failure(SQLiteFailureCode(code: bound)) }
        var columns: Set<String> = []
        var status = sqlite3_step(ready)
        while status == SQLITE_ROW {
            if let name = text(ready, 0) { columns.insert(name) }
            status = sqlite3_step(ready)
        }
        guard status == SQLITE_DONE else { return .failure(SQLiteFailureCode(code: status)) }
        return .success(columns)
    }

    // MARK: Column helpers

    static func text(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let value = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: value)
    }

    static func int64(_ statement: OpaquePointer, _ index: Int32) -> Int64? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(statement, index)
    }

    static func double(_ statement: OpaquePointer, _ index: Int32) -> Double? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(statement, index)
    }

    /// SQLite is dynamically typed: a TEXT or BLOB in an integer column means
    /// the row is corrupt, and `sqlite3_column_int64` would silently read its
    /// numeric prefix. Such a value is refused rather than interpreted.
    static func isMalformedNumeric(_ statement: OpaquePointer, _ index: Int32) -> Bool {
        let type = sqlite3_column_type(statement, index)
        return type == SQLITE_TEXT || type == SQLITE_BLOB
    }

    // MARK: Row decoding

    enum RowOutcome<Value> {
        case decoded(Value, bytes: Int)
        case rejected(bytes: Int)
        case none
    }

    /// What one row costs before any string is retained. A row that is refused
    /// still costs this much, so a flood of rejected rows can never bypass the
    /// decoded-byte cap.
    static let rejectedRowByteCost = 64

    /// Refuses a source identifier that could not become a ledger identifier,
    /// WITHOUT echoing it: the reason is a fixed literal, so an oversized or
    /// malformed source value can never reach a warning, a report or a log.
    static func identifierIsUnusable(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "blank_identifier" }
        if value.count > maximumIdentifierBytes { return "oversized_identifier" }
        if !value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
            return "malformed_identifier"
        }
        return nil
    }

    /// Bounded epoch-second window: 1970-01-01 through 2100-01-01, matching the
    /// accounting calendar's own supported range.
    static let minimumEpochSeconds: Double = 0
    static let maximumEpochSeconds: Double = 4_102_444_800

    static func milliseconds(fromEpochSeconds seconds: Double?) -> Int64? {
        guard let seconds, seconds.isFinite,
              seconds >= minimumEpochSeconds, seconds <= maximumEpochSeconds else { return nil }
        return Int64((seconds * 1000).rounded())
    }

    static func counter(
        _ statement: OpaquePointer,
        _ index: Int32,
        table: String,
        field: String,
        required: Bool,
        warnings: inout [HermesLedgerWarning]
    ) -> (value: Int64?, usable: Bool) {
        if isMalformedNumeric(statement, index) {
            if required {
                warnings.append(.rejectedCounter(table: table, field: field))
                return (nil, false)
            }
            warnings.append(.rejectedCounter(table: table, field: field))
            return (nil, true)
        }
        guard let value = int64(statement, index) else { return (nil, true) }
        guard value >= 0, value <= HermesLedgerCursorRules.maximumCounterValue else {
            warnings.append(.rejectedCounter(table: table, field: field))
            return (nil, !required)
        }
        return (value, true)
    }

    static func microUSD(
        _ statement: OpaquePointer,
        _ index: Int32,
        table: String,
        field: String,
        warnings: inout [HermesLedgerWarning]
    ) -> Int64? {
        if isMalformedNumeric(statement, index) {
            warnings.append(.rejectedCounter(table: table, field: field))
            return nil
        }
        guard let amount = double(statement, index) else { return nil }
        do {
            return try UsageLedgerLegacyImport.microUSD(fromLegacyAmount: amount, field: field).value
        } catch {
            // A non-finite, negative or out-of-range reported amount is
            // unusable. It becomes UNAVAILABLE, never a clamped or invented
            // number, and the usage row itself is still worth keeping.
            warnings.append(.rejectedCounter(table: table, field: field))
            return nil
        }
    }

    private static func decodeSessionRow(
        _ statement: OpaquePointer,
        profileID: String,
        warnings: inout [HermesLedgerWarning]
    ) -> RowOutcome<HermesLedgerSessionObservation> {
        let table = sessionTable
        let identifier = text(statement, 0)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let reason = identifierIsUnusable(identifier) {
            warnings.append(.rejectedRow(table: table, reason: reason))
            return .rejected(bytes: rejectedRowByteCost)
        }

        var counters: [Int64?] = []
        for (index, field) in [
            (Int32(5), "api_call_count"), (Int32(6), "tool_call_count"),
            (Int32(7), "input_tokens"), (Int32(8), "output_tokens"),
            (Int32(9), "cache_read_tokens"), (Int32(10), "cache_write_tokens"),
        ] {
            let outcome = counter(
                statement, index, table: table, field: field, required: true, warnings: &warnings
            )
            guard outcome.usable else { return .rejected(bytes: rejectedRowByteCost) }
            counters.append(outcome.value)
        }

        guard let startedAt = milliseconds(fromEpochSeconds: double(statement, 12)) else {
            warnings.append(.rejectedTimestamp(table: table, field: "started_at"))
            return .rejected(bytes: rejectedRowByteCost)
        }

        // The canonical four-counter total is the baseline's own value: a row
        // whose counters cannot be totalled is unusable here, so it is refused
        // rather than carried into a lane that could never baseline it.
        guard HermesLedgerCursorRules.canonicalTotal(
            input: counters[2] ?? 0,
            outputIncludingReasoning: counters[3] ?? 0,
            cacheRead: counters[4] ?? 0,
            cacheWrite: counters[5] ?? 0
        ) != nil else {
            warnings.append(.rejectedCounter(table: table, field: "total_tokens"))
            return .rejected(bytes: rejectedRowByteCost)
        }

        let reasoning = counter(
            statement, 13, table: table, field: "reasoning_tokens", required: false, warnings: &warnings
        ).value

        let parent = text(statement, 1)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let parentSessionID = (parent?.isEmpty ?? true) ? nil : parent
        if let parentSessionID, let reason = identifierIsUnusable(parentSessionID) {
            // The parent link is a ledger identifier too: a value that could
            // never be stored must not be carried into a fact.
            warnings.append(.rejectedRow(table: table, reason: reason))
            return .rejected(bytes: rejectedRowByteCost)
        }

        let observation = HermesLedgerSessionObservation(
            profileID: profileID,
            sessionID: identifier,
            parentSessionID: parentSessionID,
            // Absent stays absent: the session lane's route columns are
            // optional here, and `nil` is the honest value for "not reported".
            billingProvider: text(statement, 3).map { boundedKeyMaterial($0) },
            billingMode: text(statement, 4).map { boundedKeyMaterial($0) },
            apiCallCount: counters[0],
            toolCallCount: counters[1],
            inputTokens: counters[2],
            outputTokens: counters[3],
            cacheReadTokens: counters[4],
            cacheWriteTokens: counters[5],
            reasoningTokens: reasoning,
            estimatedCostMicroUSD: microUSD(
                statement, 11, table: table, field: "estimated_cost_usd", warnings: &warnings
            ),
            actualCostMicroUSD: microUSD(
                statement, 16, table: table, field: "actual_cost_usd", warnings: &warnings
            ),
            costStatus: text(statement, 14).map { boundedKeyMaterial($0) },
            costSource: text(statement, 15).map { boundedKeyMaterial($0) },
            startedAtMs: startedAt,
            // #200: dated by the row's start.
            projectID: UsageProjectResolver.shared.hermesProjectID(forWorkingDirectory: text(statement, 17), at: startedAt)
                ?? UsageProjectResolver.shared.projectID(forRecordedRepositoryRoot: text(statement, 18), at: startedAt)
        )
        return .decoded(observation, bytes: HermesLedgerByteAccounting.bytes(forSession: observation))
    }

    static func decodeModelRow(
        _ statement: OpaquePointer,
        profileID: String,
        warnings: inout [HermesLedgerWarning]
    ) -> RowOutcome<HermesLedgerModelObservation> {
        let table = modelTable
        let sessionID = text(statement, 0)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let reason = identifierIsUnusable(sessionID) {
            warnings.append(.rejectedRow(table: table, reason: reason))
            return .rejected(bytes: rejectedRowByteCost)
        }

        var counters: [Int64] = []
        for (index, field) in [
            (Int32(6), "api_call_count"), (Int32(7), "input_tokens"), (Int32(8), "output_tokens"),
            (Int32(9), "cache_read_tokens"), (Int32(10), "cache_write_tokens"),
            (Int32(11), "reasoning_tokens"),
        ] {
            let outcome = counter(
                statement, index, table: table, field: field, required: true, warnings: &warnings
            )
            guard let value = outcome.value, outcome.usable else {
                return .rejected(bytes: rejectedRowByteCost)
            }
            counters.append(value)
        }

        // Key material never leaves the process, but it is still bounded and
        // still counted: an oversized route or task becomes a fixed-width
        // opaque token, so two distinct values never merge into one key and no
        // raw task/base-URL text is retained.
        let model = boundedKeyMaterial(text(statement, 1) ?? "")
        let provider = boundedKeyMaterial(text(statement, 2) ?? "")
        let baseURL = boundedKeyMaterial(text(statement, 3) ?? "")
        let mode = boundedKeyMaterial(text(statement, 4) ?? "")
        let task = boundedKeyMaterial(text(statement, 5) ?? "")

        guard HermesLedgerCursorRules.canonicalTotal(
            input: counters[1],
            outputIncludingReasoning: counters[2],
            cacheRead: counters[3],
            cacheWrite: counters[4]
        ) != nil else {
            warnings.append(.rejectedCounter(table: table, field: "total_tokens"))
            return .rejected(bytes: rejectedRowByteCost)
        }

        let observation = HermesLedgerModelObservation(
            profileID: profileID,
            sessionID: sessionID,
            model: model,
            billingProvider: provider,
            billingBaseURL: baseURL,
            billingMode: mode,
            task: task,
            apiCallCount: counters[0],
            inputTokens: counters[1],
            outputTokens: counters[2],
            cacheReadTokens: counters[3],
            cacheWriteTokens: counters[4],
            reasoningTokens: counters[5],
            // A reported cost that is ABSENT stays absent. `?? 0` here would
            // invent a measured zero, and the next tick would then report the
            // whole cumulative amount as a delta from that invention.
            estimatedCostMicroUSD: microUSD(
                statement, 12, table: table, field: "estimated_cost_usd", warnings: &warnings
            ),
            actualCostMicroUSD: microUSD(
                statement, 13, table: table, field: "actual_cost_usd", warnings: &warnings
            ),
            costStatus: boundedKeyMaterial(text(statement, 14) ?? ""),
            costSource: boundedKeyMaterial(text(statement, 15) ?? ""),
            firstSeenMs: milliseconds(fromEpochSeconds: double(statement, 16)),
            lastSeenMs: milliseconds(fromEpochSeconds: double(statement, 17))
        )
        return .decoded(observation, bytes: HermesLedgerByteAccounting.bytes(forModel: observation))
    }
}

/// The bounded, deterministic fingerprint of the ALLOWED source schema.
///
/// A cumulative counter read under one schema is not comparable with the same
/// counter read under another: a column that appears later was never measured
/// before, and a counter whose neighbours changed may have changed meaning. The
/// epoch therefore has to be part of a baseline's identity — a baseline taken
/// under another epoch is REBASELINED with a zero delta and a typed notice,
/// never differenced into an ordinary usage delta.
///
/// The fingerprint is derived ONLY from the selected columns of the two
/// permitted tables. No path, no row value, no prose and no unrelated table can
/// move it, so an unrelated schema change elsewhere can never perturb the lane.
public enum HermesLedgerSchemaEpoch {
    /// Whether the per-model lane could be read, and why not.
    public enum ModelLane: String, Equatable, Sendable, CaseIterable {
        /// Every selected model column is present.
        case complete
        /// The table exists but a selected column is missing: the lane stops.
        case drifted
        /// The table does not exist: the lane falls back to the session lane.
        case absent
    }

    /// Token prefix, so a stored epoch is recognizable as one.
    public static let tokenPrefix = "epoch-"
    /// Hex characters kept from the digest. Bounded well inside the store's
    /// 64-character column bound and inside the identifier bound.
    public static let tokenDigestLength = 24

    /// The SESSIONS lane's epoch: the selected `sessions` columns that are
    /// actually present. An OPTIONAL column appearing or disappearing changes
    /// what the lane can measure, so a baseline taken before the change is not
    /// comparable and must rebaseline instead of publishing a delta.
    public static func sessionLaneToken(sessionColumnsPresent: [String]) -> String {
        token(parts: [
            "lane:" + HermesLedgerSourceReader.sessionTable,
            "columns:" + sessionColumnsPresent.sorted().joined(separator: ","),
        ])
    }

    /// The PER-MODEL lane's OWN epoch, derived from its own selected columns and
    /// its own readability state. It shares no input with the session lane, so a
    /// source-schema change in one lane can never reset the other.
    public static func modelLaneToken(
        modelColumnsPresent: [String],
        modelLane: ModelLane
    ) -> String {
        token(parts: [
            "lane:" + HermesLedgerSourceReader.modelTable,
            "columns:" + modelColumnsPresent.sorted().joined(separator: ","),
            "state:" + modelLane.rawValue,
        ])
    }

    static func token(parts: [String]) -> String {
        let canonical = HermesLedgerCursorKey.canonical(["hermes-source-schema-epoch-v1"] + parts)
        let digest = HermesLedgerCursorKey.digest(canonical)
        return tokenPrefix + String(digest.prefix(tokenDigestLength))
    }
}

// MARK: - Byte accounting

/// Exactly what one decoded row retains.
///
/// The sweep's decoded-byte cap exists to bound what the lane holds in memory,
/// so it has to count EVERY retained string — including the ones that are only
/// used to build a key, and including the two LOCAL-ONLY key columns. Counting
/// only some of them would let a row (or a stream of rows) hold far more than
/// the cap claims. The counts here are the single source of truth used by the
/// decoder, so a test can recompute the lane's own accounting from the decoded
/// rows and compare.
public enum HermesLedgerByteAccounting {
    /// Counters, timestamps and the other fixed-size scalars of one row.
    public static let sessionRowOverhead = 64
    public static let modelRowOverhead = 64

    public static func bytes(forSession row: HermesLedgerSessionObservation) -> Int {
        sessionRowOverhead
            + row.profileID.utf8.count
            + row.sessionID.utf8.count
            + (row.parentSessionID?.utf8.count ?? 0)
            + (row.billingProvider?.utf8.count ?? 0)
            + (row.billingMode?.utf8.count ?? 0)
            + (row.costStatus?.utf8.count ?? 0)
            + (row.costSource?.utf8.count ?? 0)
    }

    public static func bytes(forModel row: HermesLedgerModelObservation) -> Int {
        modelRowOverhead
            + row.profileID.utf8.count
            + row.sessionID.utf8.count
            + row.model.utf8.count
            + row.billingProvider.utf8.count
            + row.billingBaseURL.utf8.count
            + row.billingMode.utf8.count
            + row.task.utf8.count
            + (row.costStatus?.utf8.count ?? 0)
            + (row.costSource?.utf8.count ?? 0)
    }
}

// MARK: - Dimensions

/// How source values become ledger dimensions. Every mapping is explicit and
/// conservative: a value that carries no evidence lands in an `unknown` bucket
/// rather than being promoted into a class the source never proved.
public enum HermesLedgerDimensions {
    /// The model bucket for "no model recorded". `sessions.model` contributes
    /// nothing, so the session lane is always here.
    public static let unspecifiedModel = "unspecified"
    /// The provider bucket for a route that is not a provider.
    public static let unknownProvider = "unknown"
    /// The reserved namespace of bounded opaque key material. A value in this
    /// namespace is a fingerprint of source text the lane refused to retain, so
    /// it is NOT evidence and can never become a model name, a provider name or
    /// a pricing lookup key.
    public static let opaqueKeyMaterialPrefix = "key-"

    static let placeholderModels: Set<String> = ["new/model", "unknown", "unspecified", "none", "null", "n/a", "-"]
    static let nonEvidenceRoutes: Set<String> = ["auto", "main", "default", "none", "null"]
    static let maximumIdentifierBytes = 128

    public static func model(fromStoredModel value: String?) -> String {
        guard let value else { return unspecifiedModel }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maximumIdentifierBytes else { return unspecifiedModel }
        guard !trimmed.hasPrefix(opaqueKeyMaterialPrefix) else { return unspecifiedModel }
        guard !placeholderModels.contains(trimmed.lowercased()) else { return unspecifiedModel }
        return trimmed
    }

    public static func provider(fromBillingProvider value: String?) -> String {
        guard let value else { return unknownProvider }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        guard !lowered.isEmpty, trimmed.utf8.count <= maximumIdentifierBytes else { return unknownProvider }
        guard !trimmed.hasPrefix(opaqueKeyMaterialPrefix) else { return unknownProvider }
        guard !nonEvidenceRoutes.contains(lowered) else { return unknownProvider }
        return trimmed
    }

    /// The billing class is the ROUTE's (s127, `UsageBillingRouteRules`):
    /// Hermes' own `billing_mode` label is consulted only when the route
    /// carries no evidence at all, so a DeepSeek call Hermes marks
    /// `subscription_included` is still metered API.
    public static func billingClass(provider: String, baseURL: String? = nil, billingMode: String?) -> BillingClass {
        UsageBillingRouteRules.route(provider: provider, baseURL: baseURL, billingMode: billingMode).billingClass
    }
}

// MARK: - Money

/// Explicit money semantics for the Hermes source.
public enum HermesLedgerMoney {
    public static let includedStatus = "included"
    public static let estimatedStatus = "estimated"
    public static let documentedSource = "official_docs_snapshot"

    /// The money KIND for one reported amount. `nil` means the source reported
    /// no amount at all: EMPTY IS NOT ZERO, and a zero amount publishes no row.
    ///
    /// No currently observed `cost_status`/`cost_source` proves actual spend, so
    /// `actualAPI` is never inferred; a reported actual amount is
    /// `sourceReportedUnknown`.
    public static func reported(
        estimatedCostMicroUSD: Int64?,
        actualCostMicroUSD: Int64?,
        costStatus: String?,
        costSource: String?
    ) -> UsageLedgerMoneyAmount? {
        // A source that reports a hard actual amount is preferred over its own
        // estimate; the two are never summed.
        let amount = [actualCostMicroUSD, estimatedCostMicroUSD].compactMap { $0 }.first { $0 > 0 }
        guard let amount, let micro = try? MicroUSD(amount) else { return nil }
        return UsageLedgerMoneyAmount(kind: kind(costStatus: costStatus, costSource: costSource), amount: micro)
    }

    /// The class-aware form (s127): a metered route's reported amount is an
    /// API-spend estimate, a subscription or local route's is an API-price
    /// equivalent, and an unknown route keeps the source semantics above.
    public static func reported(
        estimatedCostMicroUSD: Int64?,
        actualCostMicroUSD: Int64?,
        costStatus: String?,
        costSource: String?,
        billingClass: BillingClass
    ) -> UsageLedgerMoneyAmount? {
        guard let amount = reported(
            estimatedCostMicroUSD: estimatedCostMicroUSD,
            actualCostMicroUSD: actualCostMicroUSD,
            costStatus: costStatus,
            costSource: costSource
        ) else { return nil }
        return UsageLedgerMoneyAmount(
            kind: UsageRouteMoney.reportedKind(billingClass: billingClass, sourceKind: amount.kind),
            amount: amount.amount
        )
    }

    public static func kind(costStatus: String?, costSource: String?) -> MoneyKind {
        let status = (costStatus ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let source = (costSource ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch status {
        case includedStatus:
            return .subscriptionAPIEquivalent
        case estimatedStatus:
            return source == documentedSource ? .estimatedAPI : .sourceReportedUnknown
        default:
            return .sourceReportedUnknown
        }
    }

    /// The Visualizer pricing-snapshot estimate for a measured delta.
    ///
    /// `reasoning_tokens` is NEVER priced here: Hermes' output total already
    /// includes reasoning, and pricing it again would double-count.
    ///
    /// Returns nil when the lane has no model, when the model is the
    /// unspecified bucket, or when no published rate resolves.
    public static func visualizerEstimate(
        provider: String?,
        model: String?,
        counts: UsageLedgerCounts,
        snapshot: UsageLedgerPricingSnapshot = PricingProvenance.current
    ) -> UsageLedgerMoneyAmount? {
        guard let provider, let model,
              model != HermesLedgerDimensions.unspecifiedModel,
              let registryProvider = registryProvider(forHermesProvider: provider),
              let row = snapshot.entry(provider: registryProvider, model: model) else { return nil }

        var components: [UsageLedgerMoneyMath.Component] = []
        if let tokens = counts.inputTokens, tokens > 0 {
            components.append((tokens: tokens, rate: row.inputRate))
        }
        if let tokens = counts.outputTokens, tokens > 0 {
            components.append((tokens: tokens, rate: row.outputRate))
        }
        if let rate = row.cacheReadRate, let tokens = counts.cacheReadTokens, tokens > 0 {
            components.append((tokens: tokens, rate: rate))
        }
        if let rate = row.cacheWriteRate, let tokens = counts.cacheWriteTokens, tokens > 0 {
            components.append((tokens: tokens, rate: rate))
        }
        guard !components.isEmpty,
              let amount = try? UsageLedgerMoneyMath.amount(components: components),
              amount.value > 0 else { return nil }
        return UsageLedgerMoneyAmount(kind: .estimatedAPI, amount: amount)
    }

    /// Hermes route names → the two registry provider lanes. A route with no
    /// published lane resolves to nothing rather than to another lane's rates.
    public static func registryProvider(forHermesProvider provider: String) -> String? {
        switch provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "anthropic", "claude": return "claude"
        case "openai-codex", "openai-api", "openai", "codex": return "openAI"
        default: return nil
        }
    }
}

// MARK: - Planning

/// One profile's planned ledger work.
public struct HermesLedgerPlan: Equatable, Sendable {
    public let facts: [UsageLedgerFact]
    public let cursors: [UsageLedgerCursorUpdate]
    /// Durable, typed coverage notices: amounts the lane provably knows about
    /// but cannot attribute to a day. They are committed with the profile's
    /// facts and baselines (same transaction) and are deliberately NOT facts,
    /// so they can never be summed into a day or a week.
    public let coverage: [UsageLedgerCoverageEvent]
    public let warnings: [HermesLedgerWarning]
    public let measurementSources: [String]

    public init(
        facts: [UsageLedgerFact],
        cursors: [UsageLedgerCursorUpdate],
        coverage: [UsageLedgerCoverageEvent] = [],
        warnings: [HermesLedgerWarning],
        measurementSources: [String]
    ) {
        self.facts = facts
        self.cursors = cursors
        self.coverage = coverage
        self.warnings = warnings
        self.measurementSources = measurementSources
    }

    /// Nothing to write at all: an idle scan must not open a transaction.
    public var isNoOp: Bool { facts.isEmpty && cursors.isEmpty && coverage.isEmpty }

    /// Every baselined key this COMPLETE sweep did not return.
    ///
    /// The baseline row stays (so a later query surface can still see that the
    /// key existed), NO fact is written for it, and its gap can never be
    /// re-attributed if the key reappears. This is the finalized/unobserved
    /// coverage for archived, aged-out and disappeared rows: typed here, and
    /// derivable again at any time from the stored baselines — which is exactly
    /// why it needs no table of its own.
    public var finalizedKeys: [String] {
        warnings.compactMap { warning in
            guard case .unobservedBaselineKey(let cursorID) = warning else { return nil }
            return cursorID
        }
    }

    public static let empty = HermesLedgerPlan(
        facts: [], cursors: [], coverage: [], warnings: [], measurementSources: []
    )
}

/// The identity of one stored measurement, as the planner asks for it.
public struct HermesLedgerFactIdentity: Equatable, Sendable {
    public let measurementSource: String
    public let sourceEventID: String
    public let grain: UsageLedgerPeriodGrain

    public init(measurementSource: String, sourceEventID: String, grain: UsageLedgerPeriodGrain) {
        self.measurementSource = measurementSource
        self.sourceEventID = sourceEventID
        self.grain = grain
    }
}

/// The result of one profile's ingest.
public struct HermesLedgerIngestionReceipt: Equatable, Sendable {
    public let profileID: String
    public let committed: Bool
    public let plan: HermesLedgerPlan

    public init(profileID: String, committed: Bool, plan: HermesLedgerPlan) {
        self.profileID = profileID
        self.committed = committed
        self.plan = plan
    }

    public var factsWritten: Int { plan.facts.count }
    /// Baselines the plan writes: a first observation inserts one, an accepted
    /// delta advances one, and a rebaseline replaces one. All three are the same
    /// commit, so the number is deliberately kind-agnostic.
    public var baselinesWritten: Int { plan.cursors.count }
    public var measurementSources: [String] { plan.measurementSources }
    public var warnings: [HermesLedgerWarning] { plan.warnings }
}

/// The ledger's non-secret installation identity.
///
/// Plan 0 requires a non-secret installation identity and forbids credentials.
/// The machine id is a DIGEST of the host name rather than the host name itself,
/// so a user-visible machine label never lands in the ledger even though
/// `machine_id` is an identity column and not a fact column.
public enum HermesLedgerInstallationIdentity {
    public static func machineID(hostName: String) -> String {
        let normalized = hostName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let seed = normalized.isEmpty ? "unidentified-host" : normalized
        return "mac-" + String(HermesLedgerCursorKey.digest("hermes-machine-v1:\(seed)").prefix(32))
    }

    public static func installationID(machineID: String) -> String {
        "visualizer-hermes-ledger-"
            + String(HermesLedgerCursorKey.digest("hermes-installation-v1:\(machineID)").prefix(32))
    }
}

/// The Hermes ledger ingestion lane.
///
/// Reads a profile's complete cumulative observation, differences it against the
/// persisted baselines, and commits the resulting facts and baselines in ONE
/// transaction per profile. A generation that is not complete and fresh
/// publishes nothing at all.
public enum HermesLedgerIngestion {

    /// Deterministic source event id: installation, harness, measurement source,
    /// profile, the FULL source key and the ledger day. Opaque, and stable
    /// across processes.
    public static func eventID(
        installationID: String,
        measurementSource: String,
        profileID: String,
        rowKey: String,
        dayKey: String
    ) -> String {
        "hermes-day-v1:" + HermesLedgerCursorKey.digest(
            HermesLedgerCursorKey.canonical([
                installationID, UsageHarness.hermes.rawValue, measurementSource, profileID, rowKey, dayKey,
            ])
        )
    }

    /// Session id, window start and end (ms) → message count per epoch hour.
    public typealias ActivityLookup = (_ sessionID: String, _ fromMs: Int64, _ toMs: Int64) -> [Int64: Int64]?

    public static func plan(
        sweep: HermesLedgerSweep,
        installationID: String,
        pricing: UsageLedgerPricingSnapshot = PricingProvenance.current,
        knownCursorIDs: Set<String> = [],
        attributesFirstObservation: Bool = false,
        activityLookup: ActivityLookup? = nil,
        settled: HermesLedgerSettledKeys.Batch? = nil,
        cursorLookup: (String) throws -> UsageLedgerCursorRecord?,
        factLookup: (HermesLedgerFactIdentity) throws -> UsageLedgerStoredFactState?
    ) throws -> HermesLedgerPlan {
        try UsageLedgerFact.validateIdentifier(installationID, field: "installation_id", required: true)

        guard sweep.isCommitEligible else {
            return HermesLedgerPlan(
                facts: [],
                cursors: [],
                coverage: [],
                warnings: sweep.warnings + [.notCommitEligible(origin: sweep.origin.rawValue)],
                measurementSources: []
            )
        }

        let dayKey = AccountingCalendar.dayKey(forMs: sweep.observedAtMs)
        var facts: [UsageLedgerFact] = []
        var cursors: [UsageLedgerCursorUpdate] = []
        var coverage: [UsageLedgerCoverageEvent] = []
        var warnings = sweep.warnings

        let sessionIndex = Dictionary(
            sweep.sessions.map { ($0.sessionID, $0) }, uniquingKeysWith: { _, latest in latest }
        )
        var modelRowsBySession: [String: [HermesLedgerModelObservation]] = [:]
        for row in sweep.modelRows {
            modelRowsBySession[row.sessionID, default: []].append(row)
        }
        for key in modelRowsBySession.keys {
            modelRowsBySession[key]?.sort {
                ($0.model, $0.billingProvider, $0.billingBaseURL, $0.billingMode, $0.task)
                    < ($1.model, $1.billingProvider, $1.billingBaseURL, $1.billingMode, $1.task)
            }
        }

        let sessionIDs = Set(sweep.sessions.map(\.sessionID))
            .union(sweep.modelRows.map(\.sessionID))
            .sorted()
        var producedKeys: Set<String> = []
        let modelLaneTrustworthy = sweep.hasTrustworthyModelLane

        for sessionID in sessionIDs {
            let session = sessionIndex[sessionID]
            let rows = modelRowsBySession[sessionID] ?? []

            if modelLaneTrustworthy, !rows.isEmpty {
                for row in rows {
                    let cursorID = HermesLedgerCursorKey.sessionModelUsageCursorID(
                        profileID: row.profileID,
                        sessionID: row.sessionID,
                        model: row.model,
                        billingProvider: row.billingProvider,
                        billingBaseURL: row.billingBaseURL,
                        billingMode: row.billingMode,
                        task: row.task
                    )
                    producedKeys.insert(cursorID)
                    guard let basis = HermesLedgerCursorRules.basis(forModelRow: row) else {
                        warnings.append(.rejectedRow(table: HermesLedgerSourceReader.modelTable, reason: "unrepresentable_counters"))
                        continue
                    }
                    // A DEFENCE, not a path: the per-model statement INNER
                    // joins the owning session and filters on its `archived`
                    // flag, so a per-model row without a live owning session
                    // row is structurally not read at all. The planner can only
                    // reach this state if the two statements ever disagree.
                    if session == nil {
                        warnings.append(.sessionRowAbsentForModelRow(sessionID: sessionID))
                    }
                    try planKey(
                        lane: .sessionModelUsage,
                        cursorID: cursorID,
                        rowKey: HermesLedgerCursorKey.canonical([
                            row.profileID, row.sessionID, row.model, row.billingProvider,
                            row.billingBaseURL, row.billingMode, row.task,
                        ]),
                        profileID: row.profileID,
                        sessionID: row.sessionID,
                        parentSessionID: session?.parentSessionID,
                        model: HermesLedgerDimensions.model(fromStoredModel: row.model),
                        route: UsageBillingRouteRules.route(
                            provider: row.billingProvider,
                            baseURL: row.billingBaseURL,
                            billingMode: row.billingMode
                        ),
                        firstSeenMs: row.firstSeenMs ?? session?.startedAtMs,
                        lastSeenMs: row.lastSeenMs,
                        // A session that was ever published through the
                        // session lane already carries facts for its early
                        // usage, so its per-model rows start from a baseline.
                        attributesFirstObservation: attributesFirstObservation,
                        // Hermes creates a session row (0 tokens) before its
                        // first per-model row, so a session-lane baseline AT
                        // ZERO is normal and proves nothing was counted there.
                        sessionLanePublished: {
                            let sessionCursor = try cursorLookup(HermesLedgerCursorKey.sessionsCursorID(
                                profileID: row.profileID, sessionID: row.sessionID
                            ))
                            return (sessionCursor?.basis.totalTokens ?? 0) > 0
                        },
                        activityLookup: activityLookup,
                        costStatus: row.costStatus,
                        costSource: row.costSource,
                        basis: basis,
                        sweep: sweep,
                        dayKey: dayKey,
                        installationID: installationID,
                        pricing: pricing,
                        settled: settled,
                        cursorLookup: cursorLookup,
                        factLookup: factLookup,
                        facts: &facts,
                        cursors: &cursors,
                        coverage: &coverage,
                        warnings: &warnings
                    )
                }
                continue
            }

            if modelLaneTrustworthy, rows.isEmpty, let session {
                let reason: HermesLedgerFallbackReason = .noModelRowsForSession
                warnings.append(.sessionsLaneFallback(reason: reason, sessionID: sessionID))
                try planSessionLane(
                    session: session,
                    reason: reason,
                    activityLookup: activityLookup,
                    knownCursorIDs: knownCursorIDs,
                    sweep: sweep,
                    dayKey: dayKey,
                    installationID: installationID,
                    pricing: pricing,
                    settled: settled,
                    cursorLookup: cursorLookup,
                    factLookup: factLookup,
                    producedKeys: &producedKeys,
                    facts: &facts,
                    cursors: &cursors,
                    coverage: &coverage,
                    warnings: &warnings
                )
                continue
            }

            if !modelLaneTrustworthy, let session {
                let reason: HermesLedgerFallbackReason = warnings.contains {
                    if case .modelTableAbsent = $0 { return true }
                    return false
                } ? .modelTableAbsent : .modelLaneSchemaDrift
                warnings.append(.sessionsLaneFallback(reason: reason, sessionID: sessionID))
                try planSessionLane(
                    session: session,
                    reason: reason,
                    activityLookup: activityLookup,
                    knownCursorIDs: knownCursorIDs,
                    sweep: sweep,
                    dayKey: dayKey,
                    installationID: installationID,
                    pricing: pricing,
                    settled: settled,
                    cursorLookup: cursorLookup,
                    factLookup: factLookup,
                    producedKeys: &producedKeys,
                    facts: &facts,
                    cursors: &cursors,
                    coverage: &coverage,
                    warnings: &warnings
                )
            }
        }

        // A baselined key a COMPLETE sweep no longer returns is a coverage gap,
        // not a silent disappearance.
        for cursorID in knownCursorIDs.subtracting(producedKeys).sorted() {
            warnings.append(.unobservedBaselineKey(cursorID: cursorID))
        }

        var sources = Set(facts.map(\.measurementSource))
        for cursor in cursors {
            if let source = HermesLedgerMeasurementSource.owning(cursorID: cursor.cursorID) {
                sources.insert(source)
            }
        }

        for index in facts.indices {
            if let sessionID = facts[index].childSessionID { facts[index].projectID = sessionIndex[sessionID]?.projectID }
        }
        return HermesLedgerPlan(
            facts: facts.sorted { $0.sourceEventID < $1.sourceEventID },
            cursors: cursors.sorted { $0.cursorID < $1.cursorID },
            coverage: coverage.sorted { $0.cursorID < $1.cursorID },
            warnings: warnings,
            measurementSources: sources.sorted()
        )
    }

    private enum Lane {
        case sessionModelUsage
        case sessions

        var source: String {
            switch self {
            case .sessionModelUsage: return HermesLedgerMeasurementSource.sessionModelUsage
            case .sessions: return HermesLedgerMeasurementSource.sessions
            }
        }
    }

    private static func planSessionLane(
        session: HermesLedgerSessionObservation,
        reason: HermesLedgerFallbackReason,
        activityLookup: ActivityLookup?,
        knownCursorIDs: Set<String>,
        sweep: HermesLedgerSweep,
        dayKey: String,
        installationID: String,
        pricing: UsageLedgerPricingSnapshot,
        settled: HermesLedgerSettledKeys.Batch?,
        cursorLookup: (String) throws -> UsageLedgerCursorRecord?,
        factLookup: (HermesLedgerFactIdentity) throws -> UsageLedgerStoredFactState?,
        producedKeys: inout Set<String>,
        facts: inout [UsageLedgerFact],
        cursors: inout [UsageLedgerCursorUpdate],
        coverage: inout [UsageLedgerCoverageEvent],
        warnings: inout [HermesLedgerWarning]
    ) throws {
        let cursorID = HermesLedgerCursorKey.sessionsCursorID(
            profileID: session.profileID, sessionID: session.sessionID
        )
        producedKeys.insert(cursorID)
        guard let basis = HermesLedgerCursorRules.basis(forSession: session) else {
            warnings.append(.rejectedRow(table: HermesLedgerSourceReader.sessionTable, reason: "unrepresentable_counters"))
            return
        }
        try planKey(
            lane: .sessions,
            cursorID: cursorID,
            rowKey: HermesLedgerCursorKey.canonical([session.profileID, session.sessionID]),
            profileID: session.profileID,
            sessionID: session.sessionID,
            parentSessionID: session.parentSessionID,
            // `sessions.model` is never attributed: the fallback has no model.
            model: HermesLedgerDimensions.unspecifiedModel,
            // The session lane reads no base URL, so its route is the
            // provider id alone.
            route: UsageBillingRouteRules.route(
                provider: session.billingProvider,
                baseURL: nil,
                billingMode: session.billingMode
            ),
            firstSeenMs: session.startedAtMs,
            lastSeenMs: nil,
            // The session lane never attributes a first observation: its
            // per-model rows may appear later and would count it again.
            attributesFirstObservation: false,
            sessionLanePublished: { true },
            activityLookup: activityLookup,
            costStatus: session.costStatus,
            costSource: session.costSource,
            basis: basis,
            sweep: sweep,
            dayKey: dayKey,
            installationID: installationID,
            pricing: pricing,
            settled: settled,
            cursorLookup: cursorLookup,
            factLookup: factLookup,
            facts: &facts,
            cursors: &cursors,
            coverage: &coverage,
            warnings: &warnings
        )
    }

    private static func planKey(
        lane: Lane,
        cursorID: String,
        rowKey: String,
        profileID: String,
        sessionID: String,
        parentSessionID: String?,
        model: String,
        route: UsageBillingRoute,
        firstSeenMs: Int64?,
        lastSeenMs: Int64?,
        attributesFirstObservation: Bool,
        sessionLanePublished: () throws -> Bool,
        activityLookup: ActivityLookup?,
        costStatus: String?,
        costSource: String?,
        basis: UsageLedgerCursorBasis,
        sweep: HermesLedgerSweep,
        dayKey: String,
        installationID: String,
        pricing: UsageLedgerPricingSnapshot,
        settled: HermesLedgerSettledKeys.Batch?,
        cursorLookup: (String) throws -> UsageLedgerCursorRecord?,
        factLookup: (HermesLedgerFactIdentity) throws -> UsageLedgerStoredFactState?,
        facts: inout [UsageLedgerFact],
        cursors: inout [UsageLedgerCursorUpdate],
        coverage: inout [UsageLedgerCoverageEvent],
        warnings: inout [HermesLedgerWarning]
    ) throws {
        let measurementSource = lane.source
        // Each lane is gated on ITS OWN source-schema epoch: a rebaseline in one
        // lane can never reset the other.
        let schemaEpoch = lane == .sessionModelUsage ? sweep.modelSchemaEpoch : sweep.schemaEpoch
        // #150: a row equal to its stored baseline plans nothing; it is not
        // looked up again (`HermesLedgerSettledKeys`).
        if let settled, settled.isSettled(cursorID: cursorID, basis: basis, schemaEpoch: schemaEpoch) { return }
        let cursorsBefore = cursors.count
        let storedRecord = try cursorLookup(cursorID)
        defer {
            // Once this plan has committed, planning the same row again plans
            // nothing: a cursor written now holds exactly this row, and a key
            // that planned nothing (same epoch, no growth, no regression)
            // plans nothing again for the same row and the same baseline.
            if let settled {
                if cursors.count > cursorsBefore, let written = cursors.last, written.cursorID == cursorID {
                    settled.learn(cursorID: cursorID, basis: written.basis, schemaEpoch: written.schemaEpoch ?? schemaEpoch)
                } else if cursors.count == cursorsBefore, storedRecord != nil {
                    settled.learn(cursorID: cursorID, basis: basis, schemaEpoch: schemaEpoch)
                }
            }
        }
        guard let stored = storedRecord else {
            let firstCursor = UsageLedgerCursorUpdate(
                adapterID: HermesLedgerCursorKey.adapterID,
                cursorID: cursorID,
                sourceRevision: 0,
                basis: basis,
                observedAtMs: sweep.observedAtMs,
                schemaEpoch: schemaEpoch
            )
            guard attributesFirstObservation, try !sessionLanePublished() else {
                // First observation of a pre-existing cumulative row: a
                // zero-delta baseline. It can never become its own history
                // (the history rebuild owns everything before this point).
                cursors.append(firstCursor)
                warnings.append(.firstObservationBaselineEstablished)
                return
            }
            // s127: the profile's history was rebuilt, and the rebuild gave
            // every row it saw a baseline — so a key with none is NEW usage
            // (a session started while the app was not looking). Its whole
            // cumulative amount belongs to its own window.
            let delta = HermesLedgerCursorRules.delta(stored: basis.zeroed, current: basis)
            let start = firstSeenMs ?? lastSeenMs ?? sweep.observedAtMs
            let end = min(max(lastSeenMs ?? sweep.observedAtMs, start), max(sweep.observedAtMs, start))
            warnings.append(.firstObservationAttributed(totalTokens: delta.value(.totalTokens) ?? 0))
            try publish(
                delta: delta, windowStartMs: start, windowEndMs: end, singleDay: nil,
                lane: lane, rowKey: rowKey, profileID: profileID, sessionID: sessionID,
                parentSessionID: parentSessionID, model: model, route: route,
                activityLookup: activityLookup, costStatus: costStatus, costSource: costSource,
                sweep: sweep, installationID: installationID, pricing: pricing,
                factLookup: factLookup, facts: &facts, warnings: &warnings
            )
            cursors.append(firstCursor)
            return
        }

        // A baseline taken under another source schema is not comparable with
        // this generation. It rebaselines with a ZERO delta and a typed notice:
        // an optional column that appeared since the baseline (or a model
        // schema the lane can no longer read the same way) must never be
        // folded into an ordinary usage delta.
        if stored.schemaEpoch != schemaEpoch {
            cursors.append(UsageLedgerCursorUpdate(
                adapterID: HermesLedgerCursorKey.adapterID,
                cursorID: cursorID,
                sourceRevision: stored.sourceRevision + 1,
                basis: basis,
                observedAtMs: sweep.observedAtMs,
                schemaEpoch: schemaEpoch
            ))
            warnings.append(.sourceSchemaEpochChanged(
                from: stored.schemaEpoch ?? "unrecorded",
                to: schemaEpoch
            ))
            return
        }

        let delta = HermesLedgerCursorRules.delta(stored: stored.basis, current: basis)
        if !delta.unavailableFields.isEmpty {
            warnings.append(.baselineFieldsUnavailable(fields: delta.unavailableFields.map(\.rawValue)))
        }

        guard !delta.isRegression else {
            // A reset, a restored database or a reused id: rebaseline with a
            // strictly NEWER revision, publish no delta, and never touch another
            // key.
            cursors.append(UsageLedgerCursorUpdate(
                adapterID: HermesLedgerCursorKey.adapterID,
                cursorID: cursorID,
                sourceRevision: stored.sourceRevision + 1,
                basis: basis,
                observedAtMs: sweep.observedAtMs,
                schemaEpoch: schemaEpoch
            ))
            warnings.append(.counterRegressionRebaselined(fields: delta.regressedFields.map(\.rawValue)))
            return
        }

        guard delta.hasPositiveDelta else { return }

        let attribution = HermesLedgerCursorRules.attribution(
            storedObservedAtMs: stored.observedAtMs,
            currentMs: sweep.observedAtMs
        )
        let cursorUpdate = UsageLedgerCursorUpdate(
            adapterID: HermesLedgerCursorKey.adapterID,
            cursorID: cursorID,
            sourceRevision: stored.sourceRevision + 1,
            basis: basis,
            observedAtMs: sweep.observedAtMs,
            schemaEpoch: schemaEpoch
        )

        if case .sameDay(let attributedDay) = attribution {
            try publish(
                delta: delta, windowStartMs: stored.observedAtMs, windowEndMs: sweep.observedAtMs,
                singleDay: attributedDay,
                lane: lane, rowKey: rowKey, profileID: profileID, sessionID: sessionID,
                parentSessionID: parentSessionID, model: model, route: route,
                activityLookup: activityLookup, costStatus: costStatus, costSource: costSource,
                sweep: sweep, installationID: installationID, pricing: pricing,
                factLookup: factLookup, facts: &facts, warnings: &warnings
            )
            cursors.append(cursorUpdate)
            return
        }

        // s127: the gap crosses local midnight (or the row was away for a
        // while). The usage happened between the previous accepted
        // observation and the row's own `last_seen` (or now, when `last_seen`
        // is missing or stale), so it is spread over the days of that window
        // exactly the way the history rebuild spreads history — by the
        // session's message count per hour, else by time — and marked
        // `estimated` when it spans several days. Before s127 the whole amount
        // was dropped into an unattributed coverage notice.
        let windowStart = stored.observedAtMs
        let windowEnd: Int64
        if let lastSeenMs, lastSeenMs > windowStart, lastSeenMs <= sweep.observedAtMs {
            windowEnd = lastSeenMs
        } else {
            windowEnd = max(sweep.observedAtMs, windowStart)
        }
        let days = try publish(
            delta: delta, windowStartMs: windowStart, windowEndMs: windowEnd, singleDay: nil,
            lane: lane, rowKey: rowKey, profileID: profileID, sessionID: sessionID,
            parentSessionID: parentSessionID, model: model, route: route,
            activityLookup: activityLookup, costStatus: costStatus, costSource: costSource,
            sweep: sweep, installationID: installationID, pricing: pricing,
            factLookup: factLookup, facts: &facts, warnings: &warnings
        )
        warnings.append(.crossedDayBoundarySpread(dayKeys: days, totalTokens: delta.value(.totalTokens) ?? 0))
        cursors.append(cursorUpdate)
    }

    /// Writes one accepted delta as day facts: to `singleDay` when the whole
    /// delta is provably inside it, otherwise apportioned over the days of
    /// `[windowStartMs, windowEndMs]` (`HermesLedgerHistorySpread`). Each day
    /// fact ACCRUES into the stored fact of that day, so a spread never
    /// replaces what the day already held. Returns the days written.
    @discardableResult
    private static func publish(
        delta: HermesLedgerBaselineDelta,
        windowStartMs: Int64,
        windowEndMs: Int64,
        singleDay: String?,
        lane: Lane,
        rowKey: String,
        profileID: String,
        sessionID: String,
        parentSessionID: String?,
        model: String,
        route: UsageBillingRoute,
        activityLookup: ActivityLookup?,
        costStatus: String?,
        costSource: String?,
        sweep: HermesLedgerSweep,
        installationID: String,
        pricing: UsageLedgerPricingSnapshot,
        factLookup: (HermesLedgerFactIdentity) throws -> UsageLedgerStoredFactState?,
        facts: inout [UsageLedgerFact],
        warnings: inout [HermesLedgerWarning]
    ) throws -> [String] {
        let measurementSource = lane.source
        let tickCounts = HermesLedgerCursorRules.counts(from: delta)
        let moneyValues = HermesLedgerCursorRules.moneyValues(from: delta)
        let baseQuality: MeasurementQuality = lane == .sessionModelUsage ? .reconstructed : .lowerBound

        var shares: [(dayKey: String, instantMs: Int64, counts: UsageLedgerCounts, estimated: Int64?, actual: Int64?)] = []
        let spread: Bool
        if let singleDay {
            // The instant the delta was ACCEPTED; it is by construction inside
            // `dayKey`, so the fact's day invariant is exact.
            shares = [(singleDay, sweep.observedAtMs, tickCounts, moneyValues.estimated, moneyValues.actual)]
            spread = false
        } else {
            let activity = windowEndMs > windowStartMs
                ? activityLookup?(sessionID, windowStartMs, windowEndMs)
                : nil
            let weights = HermesLedgerHistorySpread.dayWeights(
                startMs: windowStartMs, endMs: windowEndMs, activity: activity
            )
            let parts = HermesLedgerHistorySpread.apportion(counts: tickCounts, weights: weights.map(\.weight))
            let estimatedParts = moneyValues.estimated.map {
                HermesLedgerHistorySpread.apportion($0, weights: weights.map(\.weight))
            }
            let actualParts = moneyValues.actual.map {
                HermesLedgerHistorySpread.apportion($0, weights: weights.map(\.weight))
            }
            for (index, weight) in weights.enumerated() {
                shares.append((weight.dayKey, weight.instantMs, parts[index],
                               estimatedParts?[index], actualParts?[index]))
            }
            spread = weights.count > 1
        }

        var written: [String] = []
        for share in shares {
            let eventID = eventID(
                installationID: installationID,
                measurementSource: measurementSource,
                profileID: profileID,
                rowKey: rowKey,
                dayKey: share.dayKey
            )
            let storedFact = try factLookup(HermesLedgerFactIdentity(
                measurementSource: measurementSource,
                sourceEventID: eventID,
                grain: .day
            ))
            let counts = accruedCounts(stored: storedFact?.counts, tick: share.counts)
            let tickMoney = HermesLedgerMoney.reported(
                estimatedCostMicroUSD: share.estimated,
                actualCostMicroUSD: share.actual,
                costStatus: costStatus,
                costSource: costSource,
                billingClass: route.billingClass
            )
            let visualizer = lane == .sessionModelUsage
                ? UsageRouteMoney.estimate(route: route, model: model, counts: counts, snapshot: pricing, on: .day(share.dayKey))
                : nil
            // The stored day's own Visualizer estimate is a function of the
            // stored counts, so it is DROPPED and recomputed from the accrued
            // day rather than carried forward (carrying it froze the estimate
            // at the day's first tick).
            let storedEstimateKind: MoneyKind? = storedFact?.pricingSnapshotID == nil
                ? nil
                : UsageRouteMoney.estimateKind(billingClass: route.billingClass, pricingLane: route.pricingLane)
            let (money, estimateApplied) = accruedMoney(
                stored: storedFact?.money ?? [],
                storedEstimateKind: storedEstimateKind,
                tick: tickMoney,
                visualizer: visualizer
            )
            guard counts.hasAnyValue || !money.isEmpty else { continue }
            let quality = MeasurementQuality.weakest([
                baseQuality,
                spread ? .estimated : baseQuality,
                storedFact?.quality ?? baseQuality,
            ])
            facts.append(UsageLedgerFact(
                installationID: installationID,
                measurementSource: measurementSource,
                sourceEventID: eventID,
                sourceRevision: (storedFact?.revision ?? -1) + 1,
                harness: .hermes,
                profileID: profileID,
                parentSessionID: parentSessionID,
                childSessionID: sessionID,
                provider: route.providerID,
                model: model,
                billingClass: route.billingClass,
                // Source-recorded cumulative counters, differenced:
                // reconstructed, never claimed as an exact source record; a
                // spread over several days is estimated.
                quality: quality,
                periodGrain: .day,
                dayKey: share.dayKey,
                counts: counts,
                money: money,
                pricingSnapshotID: estimateApplied ? pricing.snapshotID : nil,
                sourceAtMs: share.instantMs,
                observedAtMs: sweep.observedAtMs
            ))
            written.append(share.dayKey)
        }
        return written
    }

    static func accruedCounts(stored: UsageLedgerCounts?, tick: UsageLedgerCounts) -> UsageLedgerCounts {
        func value(_ keyPath: KeyPath<UsageLedgerCounts, Int64?>) -> Int64? {
            HermesLedgerCursorRules.accrued(stored?[keyPath: keyPath], tick[keyPath: keyPath])
        }
        return UsageLedgerCounts(
            totalTokens: value(\.totalTokens),
            inputTokens: value(\.inputTokens),
            cacheReadTokens: value(\.cacheReadTokens),
            cacheWriteTokens: value(\.cacheWriteTokens),
            outputTokens: value(\.outputTokens),
            reasoningTokens: value(\.reasoningTokens),
            apiCallCount: value(\.apiCallCount),
            toolCallCount: value(\.toolCallCount),
            activeMilliseconds: value(\.activeMilliseconds)
        )
    }

    /// One money row per kind. Source amounts ACCRUE inside the day; the
    /// Visualizer estimate is a pure function of the accrued day, so it replaces
    /// rather than adds, and it never displaces a kind the source already owns.
    static func accruedMoney(
        stored: [UsageLedgerMoneyAmount],
        storedEstimateKind: MoneyKind? = nil,
        tick: UsageLedgerMoneyAmount?,
        visualizer: UsageLedgerMoneyAmount?
    ) -> (money: [UsageLedgerMoneyAmount], estimateApplied: Bool) {
        var source = stored.filter { $0.kind != storedEstimateKind }
        if let tick { source.append(tick) }
        return UsageRouteMoney.combine(source: source, estimate: visualizer)
    }

    /// Plan against a live ledger. `settled` (#150) skips the rows whose
    /// stored baseline already equals the sweep's row.
    public static func plan(
        sweep: HermesLedgerSweep,
        installationID: String,
        store: UsageLedgerStore,
        pricing: UsageLedgerPricingSnapshot = PricingProvenance.current,
        settled: HermesLedgerSettledKeys.Batch? = nil
    ) throws -> HermesLedgerPlan {
        // ONLY this profile's baselines. Enumerating the whole adapter would
        // hand `plan` every other profile's keys, and every one of them would be
        // reported as an unobserved coverage gap by a profile that never owned
        // it.
        var known: [String] = []
        for prefix in (sweep.isIncremental ? [] : HermesLedgerCursorKey.cursorPrefixes(profileID: sweep.profileID)) {
            known.append(contentsOf: try store.cursorIDs(
                adapterID: HermesLedgerCursorKey.adapterID,
                prefix: prefix
            ))
        }
        // A profile whose history has been rebuilt baselined every row it saw,
        // so a key without a baseline is new usage and is attributed in full.
        let rebuilt = try store.metadataValue(
            forKey: UsageLedgerHistoryRebuild.profileMarkerKey(profileID: sweep.profileID)
        ) != nil
        let activity = sweep.databasePath.map { HermesLedgerActivityReader(databasePath: $0) }
        return try plan(
            sweep: sweep,
            installationID: installationID,
            pricing: pricing,
            knownCursorIDs: Set(known),
            attributesFirstObservation: rebuilt,
            activityLookup: activity.map { reader in { reader.activity(sessionID: $0, fromMs: $1, toMs: $2) } },
            settled: settled,
            cursorLookup: {
                SettledWork.shared.add(.baselineLookups)
                return try store.cursor(adapterID: HermesLedgerCursorKey.adapterID, cursorID: $0)
            },
            factLookup: { identity in
                try store.factState(
                    installationID: installationID,
                    measurementSource: identity.measurementSource,
                    sourceEventID: identity.sourceEventID,
                    grain: identity.grain
                )
            }
        )
    }

    /// Plan and commit ONE profile. Facts and baselines share one transaction, so
    /// a crash can never advance a baseline without the measurement it
    /// describes. An idle scan writes nothing and opens no transaction.
    ///
    /// `settled` (#150): the caller commits it only after the transaction
    /// holding this ingest has committed.
    public static func ingest(
        sweep: HermesLedgerSweep,
        installationID: String,
        store: UsageLedgerStore,
        pricing: UsageLedgerPricingSnapshot = PricingProvenance.current,
        settled: HermesLedgerSettledKeys.Batch? = nil
    ) throws -> HermesLedgerIngestionReceipt {
        if sweep.isCommitEligible, let path = sweep.databasePath {
            try store.refreshHermesAttribution(databasePath: path, profileID: sweep.profileID, installationID: installationID)
        }
        let plan = try plan(sweep: sweep, installationID: installationID, store: store, pricing: pricing,
                            settled: settled)
        guard !plan.isNoOp else {
            return HermesLedgerIngestionReceipt(profileID: sweep.profileID, committed: false, plan: plan)
        }
        // Round 4: each tick's growth is recorded in the hour it was observed.
        _ = try store.apply(facts: plan.facts, cursors: plan.cursors, coverageEvents: plan.coverage,
                            hours: .atSourceInstant)
        return HermesLedgerIngestionReceipt(profileID: sweep.profileID, committed: true, plan: plan)
    }
}

// MARK: - The ledger round: one generation per profile, cancellable

/// One commit-eligible generation per profile.
///
/// A display generation FANS OUT: one profile produces a snapshot per session
/// row, and every one of those snapshots carries the same profile's sweep. Left
/// alone, a round would therefore commit the SAME profile once per row —
/// duplicating work and re-deriving the same keys. The rule is pure so it can be
/// tested without the app: group by profile, keep the most authoritative origin
/// (`fresh` beats a retained generation), and return a deterministic order.
public enum HermesLedgerSweepSelection {
    public static func perProfile(_ sweeps: [HermesLedgerSweep]) -> [HermesLedgerSweep] {
        var best: [String: (rank: Int, order: Int, sweep: HermesLedgerSweep)] = [:]
        for (order, sweep) in sweeps.enumerated() {
            let candidate = (rank: rank(of: sweep.origin), order: order, sweep: sweep)
            guard let existing = best[sweep.profileID] else {
                best[sweep.profileID] = candidate
                continue
            }
            if candidate.rank < existing.rank
                || (candidate.rank == existing.rank && candidate.order < existing.order) {
                best[sweep.profileID] = candidate
            }
        }
        return best.keys.sorted().compactMap { best[$0]?.sweep }
    }

    /// Lower is more authoritative. A retained or failed generation can never
    /// displace a fresh one for the same profile.
    static func rank(of origin: HermesLedgerSweep.Origin) -> Int {
        switch origin {
        case .fresh: return 0
        case .retainedLastGood: return 1
        case .schemaDrift: return 2
        case .partial: return 3
        case .timedOut: return 4
        case .cancelled: return 5
        }
    }
}

/// A whole ledger round: every commit-eligible profile, committed one profile at
/// a time, but ONLY while the round is still wanted.
///
/// Cancellation has to be checked BEFORE a profile's apply — not after its write
/// — because the write is the point of no return: a detached task does not
/// inherit its parent's cancellation, so a cancelled scan would otherwise commit
/// facts and advance baselines for a generation nobody will ever publish. A
/// cancellation between two profiles keeps the profiles already committed
/// (per-profile atomicity is unchanged) and stops before the next one, so no
/// half-written profile can exist.
public enum HermesLedgerIngestionRound {
    public struct Outcome: Equatable, Sendable {
        public let receipts: [HermesLedgerIngestionReceipt]
        public let failedProfiles: [String]
        public let cancelled: Bool

        public init(
            receipts: [HermesLedgerIngestionReceipt],
            failedProfiles: [String],
            cancelled: Bool
        ) {
            self.receipts = receipts
            self.failedProfiles = failedProfiles
            self.cancelled = cancelled
        }

        public var committedProfiles: [String] {
            receipts.filter(\.committed).map(\.profileID)
        }
    }

    /// `isCancelled` is the round's own cancellation seam: the app passes the
    /// detached task's cancellation state, and a test passes a counter.
    @discardableResult
    public static func commit(
        sweeps: [HermesLedgerSweep],
        installationID: String,
        store: UsageLedgerStore,
        pricing: UsageLedgerPricingSnapshot = PricingProvenance.current,
        isCancelled: () -> Bool = { false }
    ) throws -> Outcome {
        var receipts: [HermesLedgerIngestionReceipt] = []
        var failedProfiles: [String] = []
        var cancelled = false

        for sweep in HermesLedgerSweepSelection.perProfile(sweeps) where sweep.isCommitEligible {
            if isCancelled() {
                cancelled = true
                break
            }
            do {
                let plan = try HermesLedgerIngestion.plan(
                    sweep: sweep,
                    installationID: installationID,
                    store: store,
                    pricing: pricing
                )
                // The storage boundary: the last instant at which cancelling can
                // still prevent every fact and every baseline of this profile.
                if isCancelled() {
                    cancelled = true
                    break
                }
                for row in sweep.modelRows {
                    let model = HermesLedgerDimensions.model(fromStoredModel: row.model)
                    let identity = CLILedgerText.sha256Hex([row.profileID, row.sessionID, row.model, row.billingProvider, row.billingMode, row.task].joined(separator: "|"))
                    let tokens = [row.inputTokens, row.outputTokens, row.cacheReadTokens, row.cacheWriteTokens].reduce(Int64(0)) { total, value in
                        let sum = total.addingReportingOverflow(value); return sum.overflow ? Int64.max : sum.partialValue
                    }
                    SelfHostedModels.observe(endpoint: row.billingBaseURL, model: model, tokens: tokens, identity: identity)
                    try store.recordSelfHostedRoute(installation: installationID, profile: row.profileID,
                        session: row.sessionID, model: HermesLedgerDimensions.model(fromStoredModel: row.model), endpoint: row.billingBaseURL)
                }
                guard !plan.isNoOp else {
                    receipts.append(HermesLedgerIngestionReceipt(
                        profileID: sweep.profileID, committed: false, plan: plan
                    ))
                    continue
                }
                _ = try store.apply(
                    facts: plan.facts,
                    cursors: plan.cursors,
                    coverageEvents: plan.coverage,
                    hours: .atSourceInstant
                )
                receipts.append(HermesLedgerIngestionReceipt(
                    profileID: sweep.profileID, committed: true, plan: plan
                ))
            } catch {
                // One profile's failure never aborts the round and never
                // half-writes: its own transaction has already rolled back.
                failedProfiles.append(sweep.profileID)
            }
        }

        return Outcome(
            receipts: receipts,
            failedProfiles: failedProfiles.sorted(),
            cancelled: cancelled
        )
    }
}

// MARK: - Reconciliation

/// One labelled measurement: a source, a session, a model and its counters.
public struct HermesLedgerMeasurementRow: Equatable, Sendable {
    public let sessionID: String
    public let measurementSource: String
    public let model: String
    public let provider: String
    public let quality: MeasurementQuality
    public let counts: UsageLedgerCounts

    public init(
        sessionID: String,
        measurementSource: String,
        model: String,
        provider: String,
        quality: MeasurementQuality,
        counts: UsageLedgerCounts
    ) {
        self.sessionID = sessionID
        self.measurementSource = measurementSource
        self.model = model
        self.provider = provider
        self.quality = quality
        self.counts = counts
    }
}

/// The labelled difference between the two independent sources, for ONE session.
public struct HermesLedgerUnreconciled: Equatable, Sendable {
    public let sessionID: String
    public let modelLaneTotalTokens: Int64?
    public let sessionsLaneTotalTokens: Int64?
    public let differenceTokens: Int64
    public let isLowerBound: Bool

    public init(
        sessionID: String,
        modelLaneTotalTokens: Int64?,
        sessionsLaneTotalTokens: Int64?,
        differenceTokens: Int64,
        isLowerBound: Bool
    ) {
        self.sessionID = sessionID
        self.modelLaneTotalTokens = modelLaneTotalTokens
        self.sessionsLaneTotalTokens = sessionsLaneTotalTokens
        self.differenceTokens = differenceTokens
        self.isLowerBound = isLowerBound
    }
}

/// The report-time reconciliation of the two sources.
///
/// The per-model lane is the additive authority; the session lane is published
/// as a SEPARATE, selectable source. This type is the only place the two numbers
/// are put side by side, and it labels their difference instead of summing them.
public struct HermesLedgerReconciliationReport: Equatable, Sendable {
    public let profileID: String
    public let rows: [HermesLedgerMeasurementRow]
    public let unreconciled: [HermesLedgerUnreconciled]

    public init(
        profileID: String,
        rows: [HermesLedgerMeasurementRow],
        unreconciled: [HermesLedgerUnreconciled]
    ) {
        self.profileID = profileID
        self.rows = rows
        self.unreconciled = unreconciled
    }

    public func rows(for measurementSource: String) -> [HermesLedgerMeasurementRow] {
        rows.filter { $0.measurementSource == measurementSource }
    }

    /// The total for ONE named source. There is deliberately no "all sources"
    /// total: the two lanes are never summed.
    public func totalTokens(for measurementSource: String) -> Int64 {
        rows(for: measurementSource).reduce(0) { $0 + ($1.counts.totalTokens ?? 0) }
    }
}

public enum HermesLedgerReconciliation {
    public static func report(sweep: HermesLedgerSweep) -> HermesLedgerReconciliationReport {
        let sessionIndex = Dictionary(
            sweep.sessions.map { ($0.sessionID, $0) }, uniquingKeysWith: { _, latest in latest }
        )
        var modelTotals: [String: Int64] = [:]
        var rows: [HermesLedgerMeasurementRow] = []

        for row in sweep.modelRows {
            let counts = modelCounts(row)
            modelTotals[row.sessionID, default: 0] += counts.totalTokens ?? 0
            // The per-model lane is the additive authority for this session:
            // publish it as its own source and never alongside the fallback.
            rows.append(HermesLedgerMeasurementRow(
                sessionID: row.sessionID,
                measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
                model: HermesLedgerDimensions.model(fromStoredModel: row.model),
                provider: HermesLedgerDimensions.provider(fromBillingProvider: row.billingProvider),
                quality: .reconstructed,
                counts: counts
            ))
        }

        var unreconciled: [HermesLedgerUnreconciled] = []
        for sessionID in Set(sweep.sessions.map(\.sessionID)).union(modelTotals.keys).sorted() {
            let sessionTotal: Int64? = sessionIndex[sessionID].flatMap { sessionCounts($0).totalTokens }
            let modelTotal: Int64? = modelTotals[sessionID]
            if let session = sessionIndex[sessionID], modelTotal == nil {
                // Session-only fallback: no per-model rows at all.
                rows.append(HermesLedgerMeasurementRow(
                    sessionID: sessionID,
                    measurementSource: HermesLedgerMeasurementSource.sessions,
                    model: HermesLedgerDimensions.unspecifiedModel,
                    provider: HermesLedgerDimensions.provider(fromBillingProvider: session.billingProvider),
                    quality: .lowerBound,
                    counts: sessionCounts(session)
                ))
            }
            let difference: Int64
            if let modelTotal, let sessionTotal {
                difference = modelTotal - sessionTotal
            } else {
                difference = 0
            }
            unreconciled.append(HermesLedgerUnreconciled(
                sessionID: sessionID,
                modelLaneTotalTokens: modelTotal,
                sessionsLaneTotalTokens: sessionTotal,
                differenceTokens: difference,
                isLowerBound: modelTotal == nil || difference > 0
            ))
        }

        return HermesLedgerReconciliationReport(
            profileID: sweep.profileID,
            rows: rows.sorted {
                ($0.measurementSource, $0.sessionID, $0.model) < ($1.measurementSource, $1.sessionID, $1.model)
            },
            unreconciled: unreconciled
        )
    }

    static func sessionCounts(_ row: HermesLedgerSessionObservation) -> UsageLedgerCounts {
        UsageLedgerCounts(
            totalTokens: HermesLedgerCursorRules.canonicalTotal(
                input: row.inputTokens ?? 0,
                outputIncludingReasoning: row.outputTokens ?? 0,
                cacheRead: row.cacheReadTokens ?? 0,
                cacheWrite: row.cacheWriteTokens ?? 0
            ),
            inputTokens: row.inputTokens,
            cacheReadTokens: row.cacheReadTokens,
            cacheWriteTokens: row.cacheWriteTokens,
            outputTokens: row.outputTokens,
            reasoningTokens: row.reasoningTokens,
            apiCallCount: row.apiCallCount,
            toolCallCount: row.toolCallCount
        )
    }

    static func modelCounts(_ row: HermesLedgerModelObservation) -> UsageLedgerCounts {
        UsageLedgerCounts(
            totalTokens: HermesLedgerCursorRules.canonicalTotal(
                input: row.inputTokens,
                outputIncludingReasoning: row.outputTokens,
                cacheRead: row.cacheReadTokens,
                cacheWrite: row.cacheWriteTokens
            ),
            inputTokens: row.inputTokens,
            cacheReadTokens: row.cacheReadTokens,
            cacheWriteTokens: row.cacheWriteTokens,
            outputTokens: row.outputTokens,
            reasoningTokens: row.reasoningTokens,
            apiCallCount: row.apiCallCount
        )
    }
}
