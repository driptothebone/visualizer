import Foundation
import SQLite3

// MARK: - Hermes history (s127)
//
// The live Hermes lane is baseline + delta: the first observation of every
// cumulative `session_model_usage` row became a zero-delta baseline, so all
// usage from before the ledger was switched on (and every gap that crossed
// midnight while the app was not looking) was never attributed to a day. The
// history rebuild re-derives that remainder ONCE, per source key:
//
//     history = source cumulative now − Σ live day facts already written
//
// and spreads it over the key's own `first_seen … last_seen` window, weighted
// by the session's message activity per hour. Live facts keep their exact
// days; history facts are separate events (`hermes-history-v1:`), so the two
// never overlap and a re-run replaces history instead of adding to it.

/// One `session_model_usage` row as the history reader sees it: the live
/// lane's own observation (so cursor ids and dimensions match exactly), plus
/// the owning session's parent link, start instant and archived flag.
public struct HermesLedgerHistoryRow: Equatable, Sendable {
    public let projectID: String?
    public let observation: HermesLedgerModelObservation
    public let parentSessionID: String?
    public let sessionStartedAtMs: Int64?
    public let archived: Bool

    public init(
        observation: HermesLedgerModelObservation,
        parentSessionID: String?,
        sessionStartedAtMs: Int64?,
        archived: Bool,
        projectID: String? = nil
    ) {
        self.observation = observation
        self.parentSessionID = parentSessionID
        self.sessionStartedAtMs = sessionStartedAtMs
        self.archived = archived
        self.projectID = projectID
    }
}

/// One profile's complete history read.
public struct HermesLedgerHistorySource: Equatable, Sendable {
    public let profileID: String
    /// The per-model lane's schema epoch, computed exactly as the live sweep
    /// computes it, so a baseline written by the rebuild is comparable.
    public let modelSchemaEpoch: String
    public let rows: [HermesLedgerHistoryRow]
    /// Session id → epoch hour → message count. Timestamps only; no message
    /// content is ever read.
    public let activityByHour: [String: [Int64: Int64]]

    public init(
        profileID: String,
        modelSchemaEpoch: String,
        rows: [HermesLedgerHistoryRow],
        activityByHour: [String: [Int64: Int64]]
    ) {
        self.profileID = profileID
        self.modelSchemaEpoch = modelSchemaEpoch
        self.rows = rows
        self.activityByHour = activityByHour
    }
}

public struct HermesLedgerHistoryCaps: Equatable, Sendable {
    public var maximumModelRows: Int
    public var maximumActivityRows: Int
    public var maximumDurationMilliseconds: Int
    public var busyTimeoutMilliseconds: Int

    public init(
        maximumModelRows: Int = 200_000,
        maximumActivityRows: Int = 2_000_000,
        maximumDurationMilliseconds: Int = 60_000,
        busyTimeoutMilliseconds: Int = 5_000
    ) {
        self.maximumModelRows = maximumModelRows
        self.maximumActivityRows = maximumActivityRows
        self.maximumDurationMilliseconds = maximumDurationMilliseconds
        self.busyTimeoutMilliseconds = busyTimeoutMilliseconds
    }

    public static let `default` = HermesLedgerHistoryCaps()
}

public enum HermesLedgerHistoryReadFailure: String, Error, Equatable, Sendable {
    case unopenable
    case schemaDrift
    case rowCapExceeded
    case timedOut
    case cancelled
    case queryFailed
}

/// The read-only history reader. Three tables, and from `messages` only the
/// session id and the hour of each timestamp (grouped in SQL through the
/// covering `(session_id, timestamp)` index, so no message row is read).
public enum HermesLedgerHistoryReader {
    public static let messagesTable = "messages"

    static var modelStatement: String { modelStatement(sessionColumns: []) }

    static func modelStatement(sessionColumns: Set<String>) -> String {
        let projection = (HermesLedgerSourceReader.modelColumns.map { "usage.\($0)" }
            + ["owning.parent_session_id", "owning.started_at", "owning.archived"]
            + ["cwd", "git_repo_root"].map { sessionColumns.contains($0) ? "owning.\($0)" : "NULL" })
            .joined(separator: ", ")
        let order = ["session_id", "model", "billing_provider", "billing_base_url", "billing_mode", "task"]
            .map { "usage.\($0)" }
            .joined(separator: ", ")
        return "SELECT \(projection) FROM \(HermesLedgerSourceReader.modelTable) AS usage "
            + "JOIN \(HermesLedgerSourceReader.sessionTable) AS owning ON owning.id = usage.session_id "
            + "ORDER BY \(order) LIMIT ?;"
    }

    static let activityStatement =
        "SELECT session_id, CAST(timestamp / 3600 AS INTEGER), count(*) FROM messages GROUP BY 1, 2 LIMIT ?;"

    /// The exact SQL surface, for the audit.
    public static var sqlSurface: String { modelStatement + "\n" + activityStatement }

    public static func read(
        databasePath: String,
        profileID: String,
        caps: HermesLedgerHistoryCaps = .default,
        isCancelled: () -> Bool = { false }
    ) -> Result<HermesLedgerHistorySource, HermesLedgerHistoryReadFailure> {
        let deadline = DispatchTime.now().uptimeNanoseconds
            + UInt64(max(0, caps.maximumDurationMilliseconds)) * 1_000_000
        func expired() -> Bool { DispatchTime.now().uptimeNanoseconds >= deadline }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databasePath, &handle, flags, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            return .failure(.unopenable)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, Int32(max(0, caps.busyTimeoutMilliseconds)))

        guard let sessionColumns = HermesLedgerSourceReader.tableColumns(db, table: HermesLedgerSourceReader.sessionTable),
              ["id", "parent_session_id", "started_at", "archived"].allSatisfy(sessionColumns.contains),
              let modelColumns = HermesLedgerSourceReader.tableColumns(db, table: HermesLedgerSourceReader.modelTable),
              HermesLedgerSourceReader.modelColumns.allSatisfy(modelColumns.contains) else {
            return .failure(.schemaDrift)
        }
        let epoch = HermesLedgerSchemaEpoch.modelLaneToken(
            modelColumnsPresent: HermesLedgerSourceReader.modelColumns.filter { modelColumns.contains($0) },
            modelLane: .complete
        )

        var rows: [HermesLedgerHistoryRow] = []
        var ignoredWarnings: [HermesLedgerWarning] = []
        switch step(db, sql: modelStatement(sessionColumns: sessionColumns), limit: caps.maximumModelRows + 1, body: { statement in
            if isCancelled() { return .cancelled }
            if expired() { return .timedOut }
            if case .decoded(let observation, _) = HermesLedgerSourceReader.decodeModelRow(
                statement, profileID: profileID, warnings: &ignoredWarnings
            ) {
                let parent = HermesLedgerSourceReader.text(statement, 18)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let usableParent = parent.flatMap { HermesLedgerSourceReader.isUsableIdentifier($0) ? $0 : nil }
                let sessionStarted = HermesLedgerSourceReader.milliseconds(fromEpochSeconds: HermesLedgerSourceReader.double(statement, 19))
                // #200: dated by the session's start.
                let at = sessionStarted
                rows.append(HermesLedgerHistoryRow(
                    observation: observation,
                    parentSessionID: usableParent,
                    sessionStartedAtMs: sessionStarted,
                    archived: (HermesLedgerSourceReader.int64(statement, 20) ?? 0) != 0,
                    projectID: UsageProjectResolver.shared.hermesProjectID(forWorkingDirectory: HermesLedgerSourceReader.text(statement, 21), at: at)
                        ?? UsageProjectResolver.shared.projectID(forRecordedRepositoryRoot: HermesLedgerSourceReader.text(statement, 22), at: at)
                ))
            }
            return rows.count > caps.maximumModelRows ? .rowCapExceeded : nil
        }) {
        case .some(let failure): return .failure(failure)
        case .none: break
        }

        var activity: [String: [Int64: Int64]] = [:]
        let messageColumns: Set<String>
        switch HermesLedgerSourceReader.tableColumnsResult(db, table: messagesTable) {
        case .success(let columns): messageColumns = columns
        case .failure: return .failure(.queryFailed)
        }
        if messageColumns.contains("session_id"), messageColumns.contains("timestamp") {
            var activityRows = 0
            let failure = step(db, sql: activityStatement, limit: caps.maximumActivityRows + 1) { statement in
                if isCancelled() { return .cancelled }
                if expired() { return .timedOut }
                activityRows += 1
                if activityRows > caps.maximumActivityRows { return .rowCapExceeded }
                guard let session = HermesLedgerSourceReader.text(statement, 0),
                      HermesLedgerSourceReader.isUsableIdentifier(session),
                      let hour = HermesLedgerSourceReader.int64(statement, 1), hour >= 0,
                      let count = HermesLedgerSourceReader.int64(statement, 2), count > 0 else { return nil }
                activity[session, default: [:]][hour, default: 0] += count
                return nil
            }
            if let failure { return .failure(failure) }
        }

        return .success(HermesLedgerHistorySource(
            profileID: profileID,
            modelSchemaEpoch: epoch,
            rows: rows,
            activityByHour: activity
        ))
    }

    /// #150: whether a profile database can be read for history right now,
    /// from the schema alone (open, then the two tables' columns): no row is
    /// read. `transient` is a lock, I/O or resource failure that a later try
    /// can get past (a writer holding the file, a busy disk); `permanent` is
    /// a file that is not a database or whose schema lacks the tables or
    /// columns, which only a change to the file can repair. The rebuild uses
    /// this to retry a failed profile cheaply instead of re-reading history.
    public enum Availability: Equatable, Sendable { case ready, transient, permanent }

    public static func availability(databasePath: String, busyTimeoutMilliseconds: Int = 200) -> Availability {
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(databasePath, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard opened == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            return SQLiteFailureCode(code: opened).isTransient ? .transient : .permanent
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, Int32(max(0, busyTimeoutMilliseconds)))
        for (table, required) in [
            (HermesLedgerSourceReader.sessionTable, ["id", "parent_session_id", "started_at", "archived"]),
            (HermesLedgerSourceReader.modelTable, HermesLedgerSourceReader.modelColumns),
        ] {
            switch columnNames(db, table: table) {
            case .failure(let code): return code.isTransient ? .transient : .permanent
            case .success(let columns): if !required.allSatisfy(columns.contains) { return .permanent }
            }
        }
        return .ready
    }

    /// The table's column names, or the SQLite result code that stopped the
    /// inspection (a lock, an I/O error, `SQLITE_NOTADB`).
    private static func columnNames(_ db: OpaquePointer, table: String) -> Result<Set<String>, SQLiteFailureCode> {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "SELECT name FROM pragma_table_info(?);", -1, &statement, nil)
        guard prepared == SQLITE_OK, let ready = statement else {
            if let statement { sqlite3_finalize(statement) }
            return .failure(SQLiteFailureCode(code: prepared))
        }
        defer { sqlite3_finalize(ready) }
        guard sqlite3_bind_text(ready, 1, table, -1, HermesLedgerSourceReader.transientDestructor) == SQLITE_OK else {
            return .failure(SQLiteFailureCode(code: SQLITE_ERROR))
        }
        var columns: Set<String> = []
        while true {
            let result = sqlite3_step(ready)
            if result == SQLITE_DONE { return .success(columns) }
            guard result == SQLITE_ROW else { return .failure(SQLiteFailureCode(code: result)) }
            if let name = HermesLedgerSourceReader.text(ready, 0) { columns.insert(name) }
        }
    }

    private static func step(
        _ db: OpaquePointer,
        sql: String,
        limit: Int,
        body: (OpaquePointer) -> HermesLedgerHistoryReadFailure?
    ) -> HermesLedgerHistoryReadFailure? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let ready = statement else {
            if let statement { sqlite3_finalize(statement) }
            return .queryFailed
        }
        defer { sqlite3_finalize(ready) }
        guard sqlite3_bind_int64(ready, 1, Int64(limit)) == SQLITE_OK else { return .queryFailed }
        while true {
            let result = sqlite3_step(ready)
            if result == SQLITE_DONE { return nil }
            guard result == SQLITE_ROW else { return .queryFailed }
            if let failure = body(ready) { return failure }
        }
    }
}

// MARK: - Spreading

/// Pure day attribution for an amount that is known only for a window.
public enum HermesLedgerHistorySpread {
    static let hourMs: Int64 = 3_600_000
    /// A window longer than this is clipped to its most recent part; no real
    /// source row spans more than a few weeks.
    static let maximumHours: Int64 = 24 * 400

    public struct DayWeight: Equatable, Sendable {
        public let dayKey: String
        public let weight: Int64
        /// An instant inside both the window and the day, for the fact's
        /// `source_at_ms`.
        public let instantMs: Int64
    }

    /// The day weights of `[startMs, endMs]`: the session's message count per
    /// hour when it has any activity inside the window, otherwise the window's
    /// overlap with each hour in seconds. A zero-length window is one day.
    /// An activity bucket has no finer timestamps: assign its messages to the
    /// day at the start of its overlap with the session window. For elapsed
    /// time (no message counts), split a straddling bucket at local midnight.
    public static func dayWeights(startMs: Int64, endMs: Int64, activity: [Int64: Int64]?) -> [DayWeight] {
        let lower = max(0, min(startMs, endMs))
        let upper = max(0, max(startMs, endMs))
        var firstHour = lower / hourMs
        let lastHour = upper / hourMs
        if lastHour - firstHour > maximumHours { firstHour = lastHour - maximumHours }

        var byDay: [String: (weight: Int64, instant: Int64)] = [:]
        func add(instant: Int64, weight: Int64) {
            guard weight > 0 else { return }
            let day = AccountingCalendar.dayKey(forMs: instant)
            if let existing = byDay[day] {
                byDay[day] = (existing.weight + weight, min(existing.instant, instant))
            } else {
                byDay[day] = (weight, instant)
            }
        }
        if let activity, !activity.isEmpty {
            // Deliberate (#257): Hermes stores message counts per UTC hour
            // only. In a zone whose offset is not a whole hour (for example
            // +05:30), one bucket can straddle local midnight; all of its
            // messages go to the day its overlap starts on, because no finer
            // timestamp exists to split them. Pinned by AccountingZoneTests.
            for hour in firstHour...lastHour {
                add(instant: min(max(hour * hourMs, lower), upper), weight: activity[hour] ?? 0)
            }
        }
        if byDay.isEmpty {
            if upper == lower {
                add(instant: lower, weight: 1)
            } else {
                for hour in firstHour...lastHour {
                    var from = max(hour * hourMs, lower)
                    let to = min((hour + 1) * hourMs, upper)
                    while from < to {
                        let end = min(to, AccountingCalendar.endOfLocalDayMs(containing: from) ?? to)
                        guard end > from else { break }
                        add(instant: from, weight: (end - from) / 1000 + 1)
                        from = end
                    }
                }
            }
        }
        return byDay.keys.sorted().map { DayWeight(dayKey: $0, weight: byDay[$0]!.weight, instantMs: byDay[$0]!.instant) }
    }

    /// Apportions every reported counter of one delta by `weights`. An absent
    /// counter stays absent in every part and each counter sums exactly. When
    /// the total is the sum of the four token counters, each part's total is
    /// the sum of its own four parts, so a part always matches its counters.
    public static func apportion(counts: UsageLedgerCounts, weights: [Int64]) -> [UsageLedgerCounts] {
        var parts = weights.map { _ in UsageLedgerCounts() }
        let fields: [WritableKeyPath<UsageLedgerCounts, Int64?>] = [
            \.totalTokens, \.inputTokens, \.cacheReadTokens, \.cacheWriteTokens, \.outputTokens,
            \.reasoningTokens, \.apiCallCount, \.toolCallCount, \.activeMilliseconds,
        ]
        for field in fields {
            guard let value = counts[keyPath: field] else { continue }
            for (index, share) in apportion(value, weights: weights).enumerated() {
                parts[index][keyPath: field] = share
            }
        }
        let components = [counts.inputTokens, counts.outputTokens, counts.cacheReadTokens, counts.cacheWriteTokens]
        if let total = counts.totalTokens, components.allSatisfy({ $0 != nil }),
           total == components.reduce(Int64(0)) { $0 + ($1 ?? 0) } {
            for index in parts.indices {
                let part = parts[index]
                parts[index].totalTokens = (part.inputTokens ?? 0) + (part.outputTokens ?? 0)
                    + (part.cacheReadTokens ?? 0) + (part.cacheWriteTokens ?? 0)
            }
        }
        return parts
    }

    /// Largest-remainder apportionment: the parts always sum to `amount`
    /// exactly, and ties go to the earlier position.
    public static func apportion(_ amount: Int64, weights: [Int64]) -> [Int64] {
        guard amount > 0, !weights.isEmpty else { return weights.map { _ in 0 } }
        let total = weights.reduce(Int64(0)) { $0 + max(0, $1) }
        guard total > 0 else {
            var parts = weights.map { _ in Int64(0) }
            parts[0] = amount
            return parts
        }
        var parts: [Int64] = []
        var remainders: [(index: Int, remainder: UInt64)] = []
        var assigned: Int64 = 0
        for (index, weight) in weights.enumerated() {
            let product = amount.multipliedFullWidth(by: max(0, weight))
            let (quotient, remainder) = total.dividingFullWidth(product)
            parts.append(quotient)
            remainders.append((index, UInt64(remainder)))
            assigned += quotient
        }
        var left = amount - assigned
        for entry in remainders.sorted(by: { $0.remainder != $1.remainder ? $0.remainder > $1.remainder : $0.index < $1.index }) {
            guard left > 0 else { break }
            parts[entry.index] += 1
            left -= 1
        }
        return parts
    }
}

// MARK: - Planning

/// What the rebuild plans for ONE profile, committed in one transaction.
public struct HermesLedgerHistoryProfilePlan: Equatable, Sendable {
    public var historyFacts: [UsageLedgerFact] = []
    /// Live facts rewritten under the local installation with the new route
    /// classification (and merged across installations).
    public var rewrittenLiveFacts: [UsageLedgerFact] = []
    /// Live facts under another installation that were merged away.
    public var deletedFacts: [UsageLedgerFactKey] = []
    public var cursors: [UsageLedgerCursorUpdate] = []
    public var historyTokens: Int64 = 0
    public var liveTokens: Int64 = 0

    public init() {}
}

public enum HermesLedgerHistoryPlanner {
    public static let historyEventPrefix = "hermes-history-v1:"
    public static let liveEventPrefix = "hermes-day-v1:"

    /// The event id namespace of one profile's history facts: deleting this
    /// range removes exactly that profile's earlier history and nothing else.
    public static func historyEventNamespace(profileID: String) -> String {
        historyEventPrefix + HermesLedgerCursorKey.profileNamespace(profileID: profileID)
    }

    public static func historyEventID(installationID: String, profileID: String, rowKey: String, dayKey: String) -> String {
        historyEventNamespace(profileID: profileID) + HermesLedgerCursorKey.digest(
            HermesLedgerCursorKey.canonical([installationID, "history", rowKey, dayKey])
        )
    }

    /// The identity two profiles' copies of ONE source row share (a profile
    /// database cloned from another carries the same sessions).
    public static func crossProfileKey(_ row: HermesLedgerModelObservation) -> String {
        HermesLedgerCursorKey.canonical([
            row.sessionID, row.model, row.billingProvider, row.billingBaseURL, row.billingMode, row.task,
        ])
    }

    /// For every cross-profile key, the profile that owns its history: the copy
    /// with the largest cumulative total, then the first profile id.
    public static func historyOwners(_ sources: [HermesLedgerHistorySource]) -> [String: String] {
        var best: [String: (total: Int64, profile: String)] = [:]
        for source in sources {
            for row in source.rows {
                let key = crossProfileKey(row.observation)
                let total = HermesLedgerCursorRules.basis(forModelRow: row.observation)?.totalTokens ?? 0
                if let current = best[key],
                   current.total > total || (current.total == total && current.profile <= source.profileID) {
                    continue
                }
                best[key] = (total, source.profileID)
            }
        }
        return best.mapValues(\.profile)
    }

    /// Stored money minus the fact's own Visualizer estimate. A fact carrying
    /// the CURRENT snapshot was written under the route rule, so its estimate
    /// has its class's estimate kind; an older snapshot is the pre-s127 lane,
    /// which always wrote its estimate as `estimatedAPI`.
    static func sourceMoney(ofLegacyFact fact: UsageLedgerFact, pricing: UsageLedgerPricingSnapshot) -> [UsageLedgerMoneyAmount] {
        guard let snapshot = fact.pricingSnapshotID else { return fact.money }
        let estimateKind = snapshot == pricing.snapshotID
            ? UsageRouteMoney.storedEstimateKind(billingClass: fact.billingClass, money: fact.money)
            : .estimatedAPI
        return fact.money.filter { $0.kind != estimateKind }
    }

    /// Rewrites one pre-s127 fact under `route` (class, provider id, money).
    public static func reclassified(
        legacyFact fact: UsageLedgerFact,
        route: UsageBillingRoute,
        pricing: UsageLedgerPricingSnapshot
    ) -> UsageLedgerFact {
        // A fact already carrying THIS snapshot's estimate was written under
        // the route rule; re-deriving it would mistake its estimate for a
        // source amount.
        guard fact.pricingSnapshotID != pricing.snapshotID else { return fact }
        var copy = fact
        copy.billingClass = route.billingClass
        copy.provider = route.providerID
        let source = sourceMoney(ofLegacyFact: fact, pricing: pricing).map {
            UsageLedgerMoneyAmount(
                kind: UsageRouteMoney.reportedKind(billingClass: route.billingClass, sourceKind: $0.kind),
                amount: $0.amount
            )
        }
        let estimate = UsageRouteMoney.estimate(route: route, model: fact.model, counts: fact.counts, snapshot: pricing,
                                               on: .fact(fact))
        let combined = UsageRouteMoney.combine(source: source, estimate: estimate)
        copy.money = combined.money
        copy.pricingSnapshotID = combined.estimateApplied ? pricing.snapshotID : nil
        return copy
    }

    /// Plans one profile.
    ///
    /// - `liveFacts`: every pre-rebuild Hermes live fact of THIS profile, across
    ///   all installations (both lanes).
    /// - `installations`: every installation id in the ledger.
    public static func plan(
        source: HermesLedgerHistorySource,
        owners: [String: String],
        liveFacts: [UsageLedgerFact],
        installations: [String],
        localInstallationID: String,
        cursorLookup: (String) throws -> UsageLedgerCursorRecord?,
        nowMs: Int64,
        pricing: UsageLedgerPricingSnapshot = PricingProvenance.current
    ) throws -> HermesLedgerHistoryProfilePlan {
        var plan = HermesLedgerHistoryProfilePlan()
        let modelSource = HermesLedgerMeasurementSource.sessionModelUsage
        let today = AccountingCalendar.dayKey(forMs: nowMs)
        var liveIndex: [String: UsageLedgerFact] = [:]
        for fact in liveFacts { liveIndex[fact.sourceEventID] = fact }
        let liveMinDay = liveFacts.compactMap(\.dayKey).min()
        var consumed: Set<String> = []

        for row in source.rows.sorted(by: { crossProfileKey($0.observation) < crossProfileKey($1.observation) }) {
            let observation = row.observation
            guard let current = HermesLedgerCursorRules.basis(forModelRow: observation) else { continue }
            let cursorID = HermesLedgerCursorKey.sessionModelUsageCursorID(
                profileID: observation.profileID,
                sessionID: observation.sessionID,
                model: observation.model,
                billingProvider: observation.billingProvider,
                billingBaseURL: observation.billingBaseURL,
                billingMode: observation.billingMode,
                task: observation.task
            )
            let rowKey = HermesLedgerCursorKey.canonical([
                observation.profileID, observation.sessionID, observation.model, observation.billingProvider,
                observation.billingBaseURL, observation.billingMode, observation.task,
            ])
            let route = UsageBillingRouteRules.route(
                provider: observation.billingProvider,
                baseURL: observation.billingBaseURL,
                billingMode: observation.billingMode
            )
            let model = HermesLedgerDimensions.model(fromStoredModel: observation.model)
            let cursor = try cursorLookup(cursorID)
            let firstSeen = observation.firstSeenMs ?? row.sessionStartedAtMs ?? observation.lastSeenMs ?? nowMs
            let lastSeen = max(observation.lastSeenMs ?? firstSeen, firstSeen)

            // 1. The live facts this key already produced, on any installation.
            var liveByDay: [String: [UsageLedgerFact]] = [:]
            if let liveMinDay {
                let fromDay = max(AccountingCalendar.dayKey(forMs: firstSeen), liveMinDay)
                let lastDay = max(
                    AccountingCalendar.dayKey(forMs: lastSeen),
                    cursor.map { AccountingCalendar.dayKey(forMs: $0.observedAtMs) } ?? ""
                )
                let toDay = min(lastDay, today)
                if fromDay <= toDay, let days = AccountingCalendar.dayKeys(from: fromDay, to: toDay, maximumDays: 400) {
                    for day in days {
                        for installation in installations {
                            let eventID = HermesLedgerIngestion.eventID(
                                installationID: installation,
                                measurementSource: modelSource,
                                profileID: observation.profileID,
                                rowKey: rowKey,
                                dayKey: day
                            )
                            if let fact = liveIndex[eventID] {
                                liveByDay[day, default: []].append(fact)
                                consumed.insert(eventID)
                            }
                        }
                    }
                }
            }

            // 2. Rewrite them as ONE local fact per day, newly classified.
            var liveCounts = UsageLedgerCounts()
            var liveCost: Int64 = 0
            var firstLiveMs: Int64?
            for day in liveByDay.keys.sorted() {
                let group = liveByDay[day] ?? []
                var counts = UsageLedgerCounts()
                var source: [UsageLedgerMoneyAmount] = []
                for fact in group {
                    counts = HermesLedgerIngestion.accruedCounts(stored: counts, tick: fact.counts)
                    source += sourceMoney(ofLegacyFact: fact, pricing: pricing)
                }
                liveCounts = HermesLedgerIngestion.accruedCounts(stored: liveCounts, tick: counts)
                liveCost += source.reduce(Int64(0)) { $0 + $1.amount.value }
                let earliest = group.map(\.sourceAtMs).min() ?? nowMs
                firstLiveMs = min(firstLiveMs ?? earliest, earliest)
                let rekinded = source.map {
                    UsageLedgerMoneyAmount(
                        kind: UsageRouteMoney.reportedKind(billingClass: route.billingClass, sourceKind: $0.kind),
                        amount: $0.amount
                    )
                }
                let estimate = UsageRouteMoney.estimate(route: route, model: model, counts: counts, snapshot: pricing, on: .day(day))
                let money = UsageRouteMoney.combine(source: rekinded, estimate: estimate)
                let localEventID = HermesLedgerIngestion.eventID(
                    installationID: localInstallationID,
                    measurementSource: modelSource,
                    profileID: observation.profileID,
                    rowKey: rowKey,
                    dayKey: day
                )
                // The local identity of this day. A fact carrying an OLDER
                // installation's event id (under any installation, including
                // one already folded into the local one) is merged away.
                let existing = group.first {
                    $0.installationID == localInstallationID && $0.sourceEventID == localEventID
                }
                let quality: MeasurementQuality = group.contains { $0.quality == .lowerBound } ? .lowerBound : .reconstructed
                let rewritten = UsageLedgerFact(
                    installationID: localInstallationID,
                    measurementSource: modelSource,
                    sourceEventID: localEventID,
                    sourceRevision: (existing?.sourceRevision ?? -1) + 1,
                    harness: .hermes,
                    profileID: observation.profileID,
                    projectID: row.projectID,
                    parentSessionID: group.compactMap(\.parentSessionID).first ?? row.parentSessionID,
                    childSessionID: observation.sessionID,
                    provider: route.providerID,
                    model: model,
                    billingClass: route.billingClass,
                    quality: quality,
                    periodGrain: .day,
                    dayKey: day,
                    counts: counts,
                    money: money.money,
                    pricingSnapshotID: money.estimateApplied ? pricing.snapshotID : nil,
                    sourceAtMs: group.map(\.sourceAtMs).max() ?? nowMs,
                    observedAtMs: group.map(\.observedAtMs).max() ?? nowMs
                )
                plan.rewrittenLiveFacts.append(rewritten)
                plan.liveTokens += counts.totalTokens ?? 0
                for fact in group where !(fact.installationID == localInstallationID && fact.sourceEventID == localEventID) {
                    plan.deletedFacts.append(UsageLedgerFactKey(fact))
                }
            }

            // 3. The remainder no live fact carries becomes history.
            let owned = owners[crossProfileKey(observation)] == source.profileID
            let reportedNow = reportedCost(current, observation: observation)
            var segments: [(counts: HistoryAmounts, startMs: Int64, endMs: Int64)] = []
            if owned {
                if let cursor {
                    let stored = cursor.basis
                    let pre = HistoryAmounts(basis: stored).subtracting(HistoryAmounts(counts: liveCounts, cost: liveCost))
                        .withCost(max(0, reportedCost(stored, observation: observation) - liveCost))
                    let tail = HistoryAmounts(basis: current).subtracting(HistoryAmounts(basis: stored))
                        .withCost(max(0, reportedNow - reportedCost(stored, observation: observation)))
                    let preEnd = max(firstSeen, min(lastSeen, firstLiveMs ?? cursor.observedAtMs))
                    segments.append((pre, firstSeen, preEnd))
                    segments.append((tail, max(firstSeen, min(cursor.observedAtMs, lastSeen)), lastSeen))
                } else {
                    let remainder = HistoryAmounts(basis: current)
                        .subtracting(HistoryAmounts(counts: liveCounts, cost: liveCost))
                        .withCost(max(0, reportedNow - liveCost))
                    segments.append((remainder, firstSeen, lastSeen))
                }
            }
            let activity = source.activityByHour[observation.sessionID]
            var byDay: [String: (amounts: HistoryAmounts, instant: Int64)] = [:]
            for segment in segments where !segment.counts.isZero {
                let weights = HermesLedgerHistorySpread.dayWeights(
                    startMs: segment.startMs, endMs: segment.endMs, activity: activity
                )
                let parts = segment.counts.apportioned(weights: weights.map(\.weight))
                for (weight, part) in zip(weights, parts) {
                    let existing = byDay[weight.dayKey]
                    byDay[weight.dayKey] = (
                        (existing?.amounts ?? HistoryAmounts()).adding(part),
                        min(existing?.instant ?? weight.instantMs, weight.instantMs)
                    )
                }
            }
            let spansDays = byDay.count > 1
            let sourceKind = HermesLedgerMoney.kind(costStatus: observation.costStatus, costSource: observation.costSource)
            for day in byDay.keys.sorted() {
                guard let entry = byDay[day], !entry.amounts.isZero else { continue }
                let counts = entry.amounts.counts
                var reported: [UsageLedgerMoneyAmount] = []
                if entry.amounts.cost > 0, let micro = try? MicroUSD(entry.amounts.cost) {
                    reported.append(UsageLedgerMoneyAmount(
                        kind: UsageRouteMoney.reportedKind(billingClass: route.billingClass, sourceKind: sourceKind),
                        amount: micro
                    ))
                }
                let estimate = UsageRouteMoney.estimate(route: route, model: model, counts: counts, snapshot: pricing, on: .day(day))
                let money = UsageRouteMoney.combine(source: reported, estimate: estimate)
                guard counts.hasAnyValue || !money.money.isEmpty else { continue }
                plan.historyFacts.append(UsageLedgerFact(
                    installationID: localInstallationID,
                    measurementSource: modelSource,
                    sourceEventID: historyEventID(
                        installationID: localInstallationID,
                        profileID: observation.profileID,
                        rowKey: rowKey,
                        dayKey: day
                    ),
                    sourceRevision: 0,
                    harness: .hermes,
                    profileID: observation.profileID,
                    projectID: row.projectID,
                    parentSessionID: row.parentSessionID,
                    childSessionID: observation.sessionID,
                    provider: route.providerID,
                    model: model,
                    billingClass: route.billingClass,
                    // One day is the row's own cumulative amount (reconstructed);
                    // several days are an honest spread (estimated).
                    quality: spansDays ? .estimated : .reconstructed,
                    periodGrain: .day,
                    dayKey: day,
                    counts: counts,
                    money: money.money,
                    pricingSnapshotID: money.estimateApplied ? pricing.snapshotID : nil,
                    sourceAtMs: entry.instant,
                    observedAtMs: nowMs
                ))
                plan.historyTokens += counts.totalTokens ?? 0
            }

            // 4. Advance the baseline to what the history now accounts for, so
            // the live lane continues from exactly here. An ARCHIVED row gets
            // one too: the live lane does not read it, but if the session is
            // ever un-archived its first observation must difference against
            // the history, not be attributed a second time.
            do {
                if let cursor {
                    if cursor.basis != current || cursor.schemaEpoch != source.modelSchemaEpoch
                        || AccountingCalendar.dayKey(forMs: cursor.observedAtMs) != today {
                        plan.cursors.append(UsageLedgerCursorUpdate(
                            adapterID: HermesLedgerCursorKey.adapterID,
                            cursorID: cursorID,
                            sourceRevision: cursor.sourceRevision + 1,
                            basis: current,
                            observedAtMs: nowMs,
                            schemaEpoch: source.modelSchemaEpoch
                        ))
                    }
                } else {
                    plan.cursors.append(UsageLedgerCursorUpdate(
                        adapterID: HermesLedgerCursorKey.adapterID,
                        cursorID: cursorID,
                        sourceRevision: 0,
                        basis: current,
                        observedAtMs: nowMs,
                        schemaEpoch: source.modelSchemaEpoch
                    ))
                }
            }
        }

        // 5. Live facts no current row explains (a vanished row, the session
        // lane) keep their day and numbers; they are reclassified and moved
        // to the local installation.
        for fact in liveFacts where !consumed.contains(fact.sourceEventID) {
            let moved = rehomed(fact, localInstallationID: localInstallationID, pricing: pricing)
            if let rewritten = moved.fact { plan.rewrittenLiveFacts.append(rewritten) }
            if let deleted = moved.deleted { plan.deletedFacts.append(deleted) }
        }
        return plan
    }

    /// One fact the rebuild cannot re-derive from a source row: reclassified by
    /// its stored route id and, when it sits under another installation of this
    /// Mac, moved to the local one (same event id, so it can still be found by
    /// a later rebuild). Nil when nothing changes.
    public static func rehomed(
        _ fact: UsageLedgerFact,
        localInstallationID: String,
        pricing: UsageLedgerPricingSnapshot = PricingProvenance.current
    ) -> (fact: UsageLedgerFact?, deleted: UsageLedgerFactKey?) {
        // Issue #10: a fact stored under the Gemini API host's own id keeps its
        // class and money. Only the endpoint path tells that host's billing
        // paths apart, and no path is stored.
        let route = UsageBillingRouteRules.route(provider: fact.provider, baseURL: nil)
        var rewritten = UsageBillingRouteRules.isGeminiAPIHostRouteID(fact.provider)
            ? fact : reclassified(legacyFact: fact, route: route, pricing: pricing)
        if fact.installationID != localInstallationID {
            rewritten.installationID = localInstallationID
            rewritten.sourceRevision = 0
            return (rewritten, UsageLedgerFactKey(fact))
        }
        guard rewritten.contentDigest != fact.contentDigest else { return (nil, nil) }
        rewritten.sourceRevision = fact.sourceRevision + 1
        return (rewritten, nil)
    }

    /// The single reported cost amount of a cumulative basis (actual wins over
    /// estimated, as in `HermesLedgerMoney.reported`).
    static func reportedCost(_ basis: UsageLedgerCursorBasis, observation: HermesLedgerModelObservation) -> Int64 {
        if let actual = basis.actualCostMicroUSD, actual > 0 { return actual }
        return max(0, basis.estimatedCostMicroUSD ?? 0)
    }
}

/// The additive amounts a history segment carries. Every field is clamped at
/// zero: a remainder can never be negative.
struct HistoryAmounts: Equatable {
    var input: Int64 = 0
    var output: Int64 = 0
    var cacheRead: Int64 = 0
    var cacheWrite: Int64 = 0
    var reasoning: Int64 = 0
    var apiCalls: Int64 = 0
    var cost: Int64 = 0

    init() {}

    init(basis: UsageLedgerCursorBasis) {
        input = basis.inputTokens ?? 0
        output = basis.outputTokens ?? 0
        cacheRead = basis.cacheReadTokens ?? 0
        cacheWrite = basis.cacheWriteTokens ?? 0
        reasoning = basis.reasoningTokens ?? 0
        apiCalls = basis.apiCallCount ?? 0
    }

    init(counts: UsageLedgerCounts, cost: Int64) {
        input = counts.inputTokens ?? 0
        output = counts.outputTokens ?? 0
        cacheRead = counts.cacheReadTokens ?? 0
        cacheWrite = counts.cacheWriteTokens ?? 0
        reasoning = counts.reasoningTokens ?? 0
        apiCalls = counts.apiCallCount ?? 0
        self.cost = cost
    }

    var fields: [Int64] { [input, output, cacheRead, cacheWrite, reasoning, apiCalls, cost] }

    init(fields: [Int64]) {
        input = fields[0]; output = fields[1]; cacheRead = fields[2]; cacheWrite = fields[3]
        reasoning = fields[4]; apiCalls = fields[5]; cost = fields[6]
    }

    var isZero: Bool { fields.allSatisfy { $0 == 0 } }

    func subtracting(_ other: HistoryAmounts) -> HistoryAmounts {
        HistoryAmounts(fields: zip(fields, other.fields).map { max(0, $0 - $1) })
    }

    func adding(_ other: HistoryAmounts) -> HistoryAmounts {
        HistoryAmounts(fields: zip(fields, other.fields).map { $0 + $1 })
    }

    func withCost(_ value: Int64) -> HistoryAmounts {
        var copy = self
        copy.cost = max(0, value)
        return copy
    }

    func apportioned(weights: [Int64]) -> [HistoryAmounts] {
        let columns = fields.map { HermesLedgerHistorySpread.apportion($0, weights: weights) }
        return weights.indices.map { index in HistoryAmounts(fields: columns.map { $0[index] }) }
    }

    /// Hermes' output already includes reasoning, so the canonical total is the
    /// four token counters; reasoning stays diagnostic.
    var counts: UsageLedgerCounts {
        UsageLedgerCounts(
            totalTokens: input + output + cacheRead + cacheWrite,
            inputTokens: input,
            cacheReadTokens: cacheRead,
            cacheWriteTokens: cacheWrite,
            outputTokens: output,
            reasoningTokens: reasoning,
            apiCallCount: apiCalls
        )
    }
}

// MARK: - Live activity lookup

/// Read-only, lazily opened per-session message activity for the LIVE lane's
/// cross-midnight spread: one indexed `(session_id, timestamp)` range query per
/// crossing key, grouped to hours in SQL. Only the session id and timestamps
/// are read — never message content.
public final class HermesLedgerActivityReader {
    private let databasePath: String
    private var handle: OpaquePointer?
    private var failedToOpen = false

    static let statement = "SELECT CAST(timestamp / 3600 AS INTEGER), count(*) FROM messages "
        + "WHERE session_id = ? AND timestamp >= ? AND timestamp <= ? GROUP BY 1 LIMIT 20000;"

    public init(databasePath: String) {
        self.databasePath = databasePath
    }

    deinit {
        if let handle { sqlite3_close(handle) }
    }

    public func activity(sessionID: String, fromMs: Int64, toMs: Int64) -> [Int64: Int64]? {
        guard let db = open() else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, Self.statement, -1, &statement, nil) == SQLITE_OK, let ready = statement else {
            if let statement { sqlite3_finalize(statement) }
            return nil
        }
        defer { sqlite3_finalize(ready) }
        guard sqlite3_bind_text(ready, 1, sessionID, -1, HermesLedgerSourceReader.transientDestructor) == SQLITE_OK,
              sqlite3_bind_double(ready, 2, Double(fromMs) / 1000) == SQLITE_OK,
              sqlite3_bind_double(ready, 3, Double(toMs) / 1000) == SQLITE_OK else { return nil }
        var hours: [Int64: Int64] = [:]
        while true {
            let result = sqlite3_step(ready)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { return nil }
            let hour = sqlite3_column_int64(ready, 0)
            let count = sqlite3_column_int64(ready, 1)
            if hour >= 0, count > 0 { hours[hour, default: 0] += count }
        }
        return hours
    }

    private func open() -> OpaquePointer? {
        if let handle { return handle }
        guard !failedToOpen else { return nil }
        var opened: OpaquePointer?
        guard sqlite3_open_v2(databasePath, &opened, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db = opened else {
            if let opened { sqlite3_close(opened) }
            failedToOpen = true
            return nil
        }
        sqlite3_busy_timeout(db, 1_000)
        handle = db
        return db
    }
}

/// #150: a SQLite result code, and whether a later attempt can get past it.
/// A lock, interrupted or failed I/O, a full disk or no memory: transient. A
/// file that is not a database, a corrupt one or a missing table: not.
struct SQLiteFailureCode: Error, Equatable {
    let code: Int32

    var isTransient: Bool {
        switch code & 0xFF {
        case SQLITE_BUSY, SQLITE_LOCKED, SQLITE_NOMEM, SQLITE_INTERRUPT, SQLITE_IOERR,
             SQLITE_FULL, SQLITE_CANTOPEN, SQLITE_PROTOCOL: return true
        default: return false
        }
    }
}
