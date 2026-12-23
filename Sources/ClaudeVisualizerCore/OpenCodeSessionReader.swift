import Foundation
import SQLite3

/// Read-only reader for OpenCode's SQLite session store.
///
/// OpenCode 1.18.x keeps its durable state in
/// `~/.local/share/opencode/opencode.db` (SQLite, WAL mode) and writes no JSON
/// session storage at all, so the database is the only source. Another process
/// (`opencode` itself) owns that file and may hold it open, which makes every
/// rule here a read-only, bounded, failure-tolerant one:
///
/// - the connection is opened `SQLITE_OPEN_READONLY` and is never asked to
///   checkpoint, recover a WAL, or copy the user's database;
/// - `sqlite3_busy_timeout` bounds how long a read waits on the owner's lock;
/// - the row count is capped in SQL *and* in the step loop, so a runaway table
///   cannot stall the three-second scan loop;
/// - ONE malformed row is skipped, never promoted into a whole-batch failure:
///   an empty id or an implausible stamp used to make `read` return nil, which
///   cascaded to `.unavailable` and hid every valid row in the database;
/// - `databaseFingerprint` gives the caller a cheap change guard, so an
///   unchanged database is not re-opened, re-scanned and re-sorted on every
///   three-second tick (the `session` table has no index on `time_updated`);
/// - an absent database, an unopenable file, and a future schema that renamed
///   or dropped the telemetry columns all degrade to a typed outcome instead of
///   throwing, crashing, or publishing half a row.
///
/// `account` and `credential` hold credentials and are never touched by any
/// statement in this file — only `session` is read.
public enum OpenCodeSessionReader {

    /// One `session` row, mapped to the fields the app's session shape uses.
    public struct Row: Equatable, Sendable {
        public let id: String
        public let parentID: String?
        public let title: String
        public let directory: String
        /// OpenCode's agent mode for the session (`build`, `plan`, …).
        public let agent: String?
        /// OpenCode's model identity for the session, normalized to
        /// `provider/model` (`OpenCodeSessionRules.modelIdentity`). nil means the
        /// stored value could not be decoded — an absent model, a structured
        /// object missing its `providerID`, or unparseable payload bytes. The
        /// raw column value is never published, so a malformed structured model
        /// cannot leak into the UI as a fake identity.
        public let model: String?
        public let cost: Double
        public let inputTokens: Int
        public let outputTokens: Int
        public let reasoningTokens: Int
        public let cacheReadTokens: Int
        public let cacheWriteTokens: Int
        public let createdAt: Date
        public let updatedAt: Date
        public let archivedAt: Date?

        public init(
            id: String,
            parentID: String?,
            title: String,
            directory: String,
            agent: String?,
            model: String?,
            cost: Double,
            inputTokens: Int,
            outputTokens: Int,
            reasoningTokens: Int,
            cacheReadTokens: Int,
            cacheWriteTokens: Int,
            createdAt: Date,
            updatedAt: Date,
            archivedAt: Date?
        ) {
            self.id = id
            self.parentID = parentID
            self.title = title
            self.directory = directory
            self.agent = agent
            // Normalized HERE rather than at the query site so every
            // construction path — the reader and the regression fixtures — holds
            // the same invariant: `model` is either a decodable `provider/model`
            // identity or nil.
            self.model = OpenCodeSessionRules.modelIdentity(fromStoredValue: model)
            self.cost = cost
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
            self.reasoningTokens = reasoningTokens
            self.cacheReadTokens = cacheReadTokens
            self.cacheWriteTokens = cacheWriteTokens
            self.createdAt = createdAt
            self.updatedAt = updatedAt
            self.archivedAt = archivedAt
        }

        /// Canonical token total, or nil when a persisted counter is
        /// implausible (mirrors `HermesSessionRules.canonicalTokenTotal`).
        ///
        /// Deliberately matches `opencode stats`' vocabulary — input, output,
        /// cache read, cache write — so reasoning is reported separately and
        /// never double-counted into the total. This is the session's LIFETIME
        /// total; the week's share comes from `readWeeklyUsage`.
        public var totalTokens: Int? {
            OpenCodeSessionRules.canonicalTokenTotal(
                input: inputTokens,
                output: outputTokens,
                cacheRead: cacheReadTokens,
                cacheWrite: cacheWriteTokens
            )
        }

        public var isArchived: Bool { archivedAt != nil }

        /// Non-secret backend implied by OpenCode's `provider/model` string.
        public var backendProvider: String? {
            OpenCodeSessionRules.backendProvider(model: model)
        }
    }

    /// Token and cost counters summed from `message` rows over a window.
    ///
    /// Mirrors the `Assistant` message payload OpenCode persists into
    /// `message.data` (`packages/schema/src/session-message.ts`: `cost` and
    /// `tokens { input, output, reasoning, cache { read, write } }`), which
    /// `packages/core/src/session/message-updater.ts` assigns onto the SAME
    /// object that is written to the TEXT column.
    public struct MessageTokens: Equatable, Sendable {
        public let input: Int
        public let output: Int
        public let reasoning: Int
        public let cacheRead: Int
        public let cacheWrite: Int
        public let cost: Double

        public init(
            input: Int,
            output: Int,
            reasoning: Int,
            cacheRead: Int,
            cacheWrite: Int,
            cost: Double
        ) {
            self.input = input
            self.output = output
            self.reasoning = reasoning
            self.cacheRead = cacheRead
            self.cacheWrite = cacheWrite
            self.cost = cost
        }

        public static let zero = MessageTokens(
            input: 0, output: 0, reasoning: 0, cacheRead: 0, cacheWrite: 0, cost: 0
        )
    }

    /// Outcome of one session's weekly message read.
    public enum MessageUsageOutcome: Equatable, Sendable {
        /// An exact sum over the window's `assistant` rows. Zero rows means an
        /// exact zero — the session did no work in this window.
        case usage(MessageTokens, rowsScanned: Int)
        /// The window holds message rows that could not be parsed. The weekly
        /// figure is NOT exact and must be published as unavailable WITH a flag
        /// rather than as a wrong number.
        case malformed(rowsScanned: Int)
        /// More rows fell in the window than the cap allows, so the sum is
        /// incomplete. Reported the same way as `malformed`, for the same
        /// reason.
        case truncated(rowsScanned: Int)
        /// The `message` table could not be queried at all.
        case unavailable

        public var isExact: Bool {
            if case .usage = self { return true }
            return false
        }
    }

    /// Outcome of one read. `.missingDatabase` means "OpenCode is not present on
    /// this Mac" and `.unavailable` means "present but not readable right now" —
    /// both are quiet absences, never errors surfaced to the owner.
    public enum Outcome: Equatable, Sendable {
        case missingDatabase
        case unavailable
        case rows(Rows)

        public var rows: [Row] {
            switch self {
            case .missingDatabase, .unavailable: return []
            case .rows(let payload): return payload.rows
            }
        }

        public var wasReadable: Bool {
            switch self {
            case .rows: return true
            case .missingDatabase, .unavailable: return false
            }
        }

        /// True when the database was readable only through the reduced column
        /// set, i.e. a future schema dropped or renamed telemetry columns and
        /// the metrics read as zero.
        public var isSchemaDegraded: Bool {
            switch self {
            case .rows(let payload): return payload.schemaDegraded
            case .missingDatabase, .unavailable: return false
            }
        }

        /// Rows dropped by the reader for a malformed identity or timestamp.
        public var skippedMalformedRows: Int {
            switch self {
            case .rows(let payload): return payload.skippedMalformedRows
            case .missingDatabase, .unavailable: return 0
            }
        }
    }

    /// The rows of a successful read, plus how it degraded.
    public struct Rows: Equatable, Sendable {
        public let rows: [Row]
        /// True when the database could only be read through the reduced column
        /// set, i.e. a future schema dropped or renamed telemetry columns and
        /// the metrics read as zero.
        public let schemaDegraded: Bool
        /// Rows dropped for a malformed identity or timestamp. Non-zero means
        /// part of the table was unreadable while the rest published normally.
        public let skippedMalformedRows: Int

        public init(rows: [Row], schemaDegraded: Bool, skippedMalformedRows: Int) {
            self.rows = rows
            self.schemaDegraded = schemaDegraded
            self.skippedMalformedRows = skippedMalformedRows
        }
    }

    /// Cheap identity of the database generation, used as a change guard.
    ///
    /// Includes the `-wal` sidecar on purpose: OpenCode runs in WAL mode, so a
    /// long-lived process writes to `opencode.db-wal` and may leave the main
    /// file's size and mtime untouched for hours. A fingerprint over the main
    /// file alone would report "unchanged" through every one of those writes and
    /// the lane would serve stale rows forever.
    public struct DatabaseFingerprint: Equatable, Sendable {
        public let databaseBytes: UInt64
        public let databaseModifiedAt: Date
        public let walBytes: UInt64
        public let walModifiedAt: Date

        public init(
            databaseBytes: UInt64,
            databaseModifiedAt: Date,
            walBytes: UInt64,
            walModifiedAt: Date
        ) {
            self.databaseBytes = databaseBytes
            self.databaseModifiedAt = databaseModifiedAt
            self.walBytes = walBytes
            self.walModifiedAt = walModifiedAt
        }
    }

    public struct Limits: Sendable {
        public let busyTimeoutMilliseconds: Int32
        public let maximumRows: Int
        public let maximumMessageRowsPerSession: Int

        public init(
            busyTimeoutMilliseconds: Int32 = DomainTiming.OpenCode.databaseBusyTimeoutMilliseconds,
            maximumRows: Int = DomainTiming.OpenCode.sessionRowLimit,
            maximumMessageRowsPerSession: Int = DomainTiming.OpenCode.weeklyMessageRowLimit
        ) {
            self.busyTimeoutMilliseconds = busyTimeoutMilliseconds
            self.maximumRows = maximumRows
            self.maximumMessageRowsPerSession = maximumMessageRowsPerSession
        }

        public static let `default` = Limits()
    }

    // MARK: - Change guard

    /// Identity of the database generation, or nil when the file is not there.
    public static func databaseFingerprint(databasePath: String) -> DatabaseFingerprint? {
        guard let database = fileStamp(databasePath) else { return nil }
        let wal = fileStamp(databasePath + "-wal")
        return DatabaseFingerprint(
            databaseBytes: database.bytes,
            databaseModifiedAt: database.modifiedAt,
            walBytes: wal?.bytes ?? 0,
            walModifiedAt: wal?.modifiedAt ?? .distantPast
        )
    }

    private static func fileStamp(_ path: String) -> (bytes: UInt64, modifiedAt: Date)? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              (attributes[.type] as? FileAttributeType) == .typeRegular else { return nil }
        let bytes = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let modifiedAt = (attributes[.modificationDate] as? Date) ?? .distantPast
        return (bytes, modifiedAt)
    }

    // MARK: - Session rows

    /// Column indices are read from the prepared statement rather than assumed,
    /// so the reduced query and the full query can share one row mapper.
    private struct Columns {
        let id: Int32
        let parentID: Int32?
        let title: Int32
        let directory: Int32
        let agent: Int32?
        let model: Int32?
        let cost: Int32?
        let inputTokens: Int32?
        let outputTokens: Int32?
        let reasoningTokens: Int32?
        let cacheReadTokens: Int32?
        let cacheWriteTokens: Int32?
        let createdAt: Int32
        let updatedAt: Int32
        let archivedAt: Int32?
    }

    /// The full shape OpenCode 1.18.x stores. `ORDER BY time_updated DESC`
    /// makes the row cap keep the sessions an owner is most likely to care
    /// about instead of an arbitrary SQLite page.
    private static let primaryQuery = """
    SELECT id, parent_id, title, directory, agent, model, cost,
           tokens_input, tokens_output, tokens_reasoning,
           tokens_cache_read, tokens_cache_write,
           time_created, time_updated, time_archived
      FROM session
     ORDER BY time_updated DESC, id DESC
     LIMIT ?1
    """

    /// Columns every OpenCode schema version has carried. Used only when the
    /// full shape no longer prepares, so a schema change costs metrics rather
    /// than the whole lane.
    private static let coreQuery = """
    SELECT id, title, directory, time_created, time_updated
      FROM session
     ORDER BY time_updated DESC, id DESC
     LIMIT ?1
    """

    public static func readSessions(
        databasePath: String,
        limits: Limits = .default
    ) -> Outcome {
        guard FileManager.default.fileExists(atPath: databasePath) else { return .missingDatabase }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databasePath, &handle, flags, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            return .unavailable
        }
        defer { sqlite3_close(db) }
        // Wait for the owner's write lock, bounded — then give up quietly.
        sqlite3_busy_timeout(db, limits.busyTimeoutMilliseconds)

        if let read = read(db: db, query: primaryQuery, columns: fullColumns, limits: limits) {
            return .rows(Rows(rows: read.rows, schemaDegraded: false, skippedMalformedRows: read.skipped))
        }
        if let read = read(db: db, query: coreQuery, columns: coreColumns, limits: limits) {
            return .rows(Rows(rows: read.rows, schemaDegraded: true, skippedMalformedRows: read.skipped))
        }
        return .unavailable
    }

    private static let fullColumns = Columns(
        id: 0, parentID: 1, title: 2, directory: 3, agent: 4, model: 5, cost: 6,
        inputTokens: 7, outputTokens: 8, reasoningTokens: 9,
        cacheReadTokens: 10, cacheWriteTokens: 11,
        createdAt: 12, updatedAt: 13, archivedAt: 14
    )

    private static let coreColumns = Columns(
        id: 0, parentID: nil, title: 1, directory: 2, agent: nil, model: nil, cost: nil,
        inputTokens: nil, outputTokens: nil, reasoningTokens: nil,
        cacheReadTokens: nil, cacheWriteTokens: nil,
        createdAt: 3, updatedAt: 4, archivedAt: nil
    )

    private static func read(
        db: OpaquePointer,
        query: String,
        columns: Columns,
        limits: Limits
    ) -> (rows: [Row], skipped: Int)? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let stmt = statement else {
            if let statement { sqlite3_finalize(statement) }
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        let rowLimit = max(0, limits.maximumRows)
        sqlite3_bind_int(stmt, 1, Int32(clamping: rowLimit))

        var rows: [Row] = []
        rows.reserveCapacity(min(rowLimit, 128))
        // A row the reader cannot trust loses ITSELF, not the batch. Returning
        // nil here (the old behaviour) fell through to the reduced query and
        // then to `.unavailable`, which blanked every valid row in the database
        // because of one bad id or one bad stamp.
        var skipped = 0
        var steps = 0
        while steps < rowLimit {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return (rows, skipped) }
            // A step error is a storage fault, not a row fault: it is honest to
            // report the read as unavailable rather than to publish a silently
            // truncated table as if it were complete.
            guard step == SQLITE_ROW else { return nil }
            steps += 1
            guard let id = text(stmt, columns.id), !id.isEmpty else {
                skipped += 1
                continue
            }
            guard let createdAt = dateValue(stmt, columns.createdAt) else {
                skipped += 1
                continue
            }
            let updatedAt = dateValue(stmt, columns.updatedAt) ?? createdAt

            rows.append(Row(
                id: id,
                parentID: nonEmpty(text(stmt, columns.parentID)),
                title: text(stmt, columns.title) ?? "",
                directory: text(stmt, columns.directory) ?? "",
                agent: nonEmpty(text(stmt, columns.agent)),
                model: nonEmpty(text(stmt, columns.model)),
                cost: doubleValue(stmt, columns.cost),
                inputTokens: intValue(stmt, columns.inputTokens),
                outputTokens: intValue(stmt, columns.outputTokens),
                reasoningTokens: intValue(stmt, columns.reasoningTokens),
                cacheReadTokens: intValue(stmt, columns.cacheReadTokens),
                cacheWriteTokens: intValue(stmt, columns.cacheWriteTokens),
                createdAt: createdAt,
                updatedAt: updatedAt,
                archivedAt: dateValue(stmt, columns.archivedAt)
            ))
        }
        return (rows, skipped)
    }

    // MARK: - Weekly usage from message rows

    /// Sums `cost`/`tokens` over the `assistant` messages of each session whose
    /// `time_created` falls in `[weekStart, weekEnd)`.
    ///
    /// One connection serves every session: the per-session statement is an
    /// index seek on `message_session_time_created_id_idx`
    /// `(session_id, time_created, id)`, which OpenCode already declares, so the
    /// week window costs one bounded range scan per published session rather
    /// than a table walk.
    ///
    /// Sessions the caller did not ask for are absent from the result; a session
    /// is UNREADABLE (`.unavailable`) rather than assumed zero when the database
    /// or the `message` table cannot be queried.
    public static func readWeeklyUsage(
        databasePath: String,
        sessionIDs: [String],
        weekStart: Date,
        weekEnd: Date,
        limits: Limits = .default
    ) -> [String: MessageUsageOutcome] {
        let ids = Array(Set(sessionIDs)).sorted()
        guard !ids.isEmpty else { return [:] }
        func all(_ outcome: MessageUsageOutcome) -> [String: MessageUsageOutcome] {
            Dictionary(uniqueKeysWithValues: ids.map { ($0, outcome) })
        }

        guard FileManager.default.fileExists(atPath: databasePath) else { return all(.unavailable) }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databasePath, &handle, flags, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            return all(.unavailable)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, limits.busyTimeoutMilliseconds)

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, messageUsageQuery, -1, &statement, nil) == SQLITE_OK,
              let stmt = statement else {
            if let statement { sqlite3_finalize(statement) }
            return all(.unavailable)
        }
        defer { sqlite3_finalize(stmt) }

        let rowLimit = max(0, limits.maximumMessageRowsPerSession)
        let fromMilliseconds = OpenCodeSessionRules.databaseInteger(from: weekStart)
        let toMilliseconds = OpenCodeSessionRules.databaseInteger(from: weekEnd)

        var results: [String: MessageUsageOutcome] = [:]
        results.reserveCapacity(ids.count)
        for id in ids {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            let idBinding = sqlite3_bind_text(stmt, 1, id, -1, transientDestructor)
            let fromBinding = sqlite3_bind_int64(stmt, 2, fromMilliseconds)
            let toBinding = sqlite3_bind_int64(stmt, 3, toMilliseconds)
            // One extra row is requested so "exactly at the cap" is
            // distinguishable from "the window was cut off".
            let limitBinding = sqlite3_bind_int64(stmt, 4, Int64(rowLimit) + 1)
            guard idBinding == SQLITE_OK, fromBinding == SQLITE_OK,
                  toBinding == SQLITE_OK, limitBinding == SQLITE_OK else {
                results[id] = .unavailable
                continue
            }
            results[id] = sumMessageWindow(stmt, rowLimit: rowLimit)
        }
        return results
    }

    /// Each session's latest finished call's prompt size (see
    /// `OpenCodeContextRules`). A session with no finished assistant message,
    /// or a read that fails, is simply absent — never a zero.
    public static func readLatestPromptTokens(
        databasePath: String,
        sessionIDs: [String],
        limits: Limits = .default
    ) -> [String: Int] {
        let ids = Array(Set(sessionIDs)).sorted()
        guard !ids.isEmpty, FileManager.default.fileExists(atPath: databasePath) else { return [:] }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databasePath, &handle, flags, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            return [:]
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, limits.busyTimeoutMilliseconds)

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, latestPromptQuery, -1, &statement, nil) == SQLITE_OK,
              let stmt = statement else {
            if let statement { sqlite3_finalize(statement) }
            return [:]
        }
        defer { sqlite3_finalize(stmt) }

        func column(_ index: Int32) -> Int64? {
            sqlite3_column_type(stmt, index) == SQLITE_INTEGER ? sqlite3_column_int64(stmt, index) : nil
        }
        var results: [String: Int] = [:]
        for id in ids {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            guard sqlite3_bind_text(stmt, 1, id, -1, transientDestructor) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_ROW else { continue }
            if let prompt = OpenCodeContextRules.promptTokens(
                input: column(0),
                cacheRead: column(1),
                cacheWrite: column(2)
            ) {
                results[id] = prompt
            }
        }
        return results
    }

    /// Walks the session's messages newest-first on the
    /// `(session_id, time_created, id)` index and stops at the first assistant
    /// message with a prompt reading (an in-flight one has all-zero counters).
    /// A fully cached prompt can have zero uncached input.
    private static let latestPromptQuery = """
    SELECT CAST(json_extract(data, '$.tokens.input') AS INTEGER),
           CAST(json_extract(data, '$.tokens.cache.read') AS INTEGER),
           CAST(json_extract(data, '$.tokens.cache.write') AS INTEGER)
      FROM message
     WHERE session_id = ?1
       AND json_valid(data)
       AND json_extract(data, '$.role') = 'assistant'
       AND CAST(json_extract(data, '$.tokens.input') AS INTEGER) >= 0
       AND (CAST(json_extract(data, '$.tokens.input') AS INTEGER) > 0
            OR CAST(json_extract(data, '$.tokens.cache.read') AS INTEGER) > 0
            OR CAST(json_extract(data, '$.tokens.cache.write') AS INTEGER) > 0)
     ORDER BY time_created DESC, id DESC
     LIMIT 1
    """

    /// SQLite's "copy the bound bytes now" destructor.
    ///
    /// The system module exposes the `sqlite3_destructor_type` function-pointer
    /// type but not the `SQLITE_TRANSIENT` sentinel, so it is the usual
    /// reinterpretation of -1. Required: the bound `String`'s buffer is only
    /// valid for the duration of the call, and the statement is reused (reset)
    /// across every session in the batch.
    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Index-backed window seek: `message_session_time_created_id_idx` is
    /// `(session_id, time_created, id)`, so this is a bounded range scan.
    private static let messageUsageQuery = """
    SELECT data
      FROM message
     WHERE session_id = ?1
       AND time_created >= ?2
       AND time_created < ?3
     ORDER BY time_created, id
     LIMIT ?4
    """

    enum MessageRowParse {
        /// An `assistant` row carrying usage counters.
        case usage(MessageTokens)
        /// A row of some other message kind, or JSON that is simply not this
        /// shape. Contributes nothing and is NOT a failure.
        case notUsageRow
        /// Usage data was present but could not be read or attributed. The
        /// window can no longer be summed exactly.
        case malformed
    }

    /// How a message row's discriminator reads.
    enum MessageKind {
        /// The row is an assistant turn: the kind that carries usage.
        case assistant
        /// The row is some other kind (`user`, …): it can never carry usage.
        case other
        /// The stamps disagree, or there is no stamp at all, so the row cannot
        /// be classified.
        case unknown
    }

    /// OpenCode 1.18.30 stamps `role` on a message row; the older storage layout
    /// stamped `type`. Two stamps that DISAGREE describe nothing, and no stamp
    /// at all cannot be classified, so both read as `unknown` and leave the
    /// decision to the caller — which is the whole point of the distinction:
    /// an unclassifiable row with usage evidence must not silently become a
    /// smaller exact week (the pre-repair `type`-only test did exactly that).
    static func messageKind(_ object: [String: Any]) -> MessageKind {
        let role = object["role"] as? String
        let type = object["type"] as? String
        if let role, let type, role != type { return .unknown }
        guard let stamp = role ?? type else { return .unknown }
        return stamp == "assistant" ? .assistant : .other
    }

    /// Whether a row carries the counters an assistant row would contribute.
    private static func carriesUsageEvidence(_ object: [String: Any]) -> Bool {
        object["cost"] != nil || object["tokens"] != nil
    }

    private static func sumMessageWindow(
        _ statement: OpaquePointer,
        rowLimit: Int
    ) -> MessageUsageOutcome {
        var input = 0
        var output = 0
        var reasoning = 0
        var cacheRead = 0
        var cacheWrite = 0
        var cost = 0.0
        var rowsScanned = 0

        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let data = text(statement, 0) else { return .unavailable }
            rowsScanned += 1
            if rowsScanned > rowLimit { return .truncated(rowsScanned: rowsScanned) }
            switch parseMessageData(data) {
            case .notUsageRow:
                continue
            case .malformed:
                return .malformed(rowsScanned: rowsScanned)
            case .usage(let tokens):
                guard let nextInput = add(input, tokens.input),
                      let nextOutput = add(output, tokens.output),
                      let nextReasoning = add(reasoning, tokens.reasoning),
                      let nextCacheRead = add(cacheRead, tokens.cacheRead),
                      let nextCacheWrite = add(cacheWrite, tokens.cacheWrite) else {
                    return .malformed(rowsScanned: rowsScanned)
                }
                input = nextInput
                output = nextOutput
                reasoning = nextReasoning
                cacheRead = nextCacheRead
                cacheWrite = nextCacheWrite
                let nextCost = cost + tokens.cost
                guard nextCost.isFinite else { return .malformed(rowsScanned: rowsScanned) }
                cost = nextCost
            }
        }
        return .usage(
            MessageTokens(
                input: input,
                output: output,
                reasoning: reasoning,
                cacheRead: cacheRead,
                cacheWrite: cacheWrite,
                cost: cost
            ),
            rowsScanned: rowsScanned
        )
    }

    private static func add(_ lhs: Int, _ rhs: Int) -> Int? {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? nil : value
    }

    /// Reads one `message.data` JSON document.
    ///
    /// Only `assistant` rows carry usage, and the discriminator is whatever
    /// OpenCode stamped: `role` on 1.18.30, `type` on the older storage layout.
    /// A missing `tokens` object is a legitimate zero rather than a failure:
    /// OpenCode persists the assistant row as the turn streams, so an in-flight
    /// or errored turn can be on disk before its counters land, and the next
    /// read picks them up. A `tokens` object that is PRESENT but unreadable is a
    /// parse failure — publishing a partial sum as "this week" would be the
    /// dishonesty this replaced. A row carrying usage counters whose
    /// discriminator is missing or CONTRADICTORY is a failure for the same
    /// reason: dropping it would publish a smaller number that still calls
    /// itself exact.
    static func parseMessageData(_ text: String) -> MessageRowParse {
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) else { return .malformed }
        guard let object = root as? [String: Any] else { return .notUsageRow }
        return parseMessageObject(object)
    }

    /// The same rules as `parseMessageData`, over an already-decoded object, so
    /// a caller that needs other fields of the row (`OpenCodeWeeklyReader`)
    /// decodes the JSON once and still sums usage by this one rule.
    static func parseMessageObject(_ object: [String: Any]) -> MessageRowParse {
        switch messageKind(object) {
        case .assistant:
            break
        case .other:
            return .notUsageRow
        case .unknown:
            return carriesUsageEvidence(object) ? .malformed : .notUsageRow
        }

        var cost = 0.0
        if let rawCost = object["cost"] {
            guard let value = finiteNumber(rawCost), value >= 0 else { return .malformed }
            cost = value
        }
        guard let rawTokens = object["tokens"] else {
            return .usage(MessageTokens(
                input: 0, output: 0, reasoning: 0, cacheRead: 0, cacheWrite: 0, cost: cost
            ))
        }
        guard let tokens = rawTokens as? [String: Any],
              let input = tokenCount(tokens["input"]),
              let output = tokenCount(tokens["output"]),
              let reasoning = tokenCount(tokens["reasoning"]),
              let cache = tokens["cache"] as? [String: Any],
              let cacheRead = tokenCount(cache["read"]),
              let cacheWrite = tokenCount(cache["write"]) else { return .malformed }
        return .usage(MessageTokens(
            input: input,
            output: output,
            reasoning: reasoning,
            cacheRead: cacheRead,
            cacheWrite: cacheWrite,
            cost: cost
        ))
    }

    private static func finiteNumber(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    private static func tokenCount(_ value: Any?) -> Int? {
        // Well above any real window, well below the canonical ceiling, so a
        // nonsense counter is rejected here instead of silently wrapping.
        let maximum = 1e15
        guard let number = finiteNumber(value), number >= 0, number <= maximum else { return nil }
        return Int(number.rounded())
    }

    // MARK: - Column helpers

    private static func text(_ statement: OpaquePointer, _ index: Int32?) -> String? {
        guard let index, sqlite3_column_type(statement, index) != SQLITE_NULL,
              let raw = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: raw)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func intValue(_ statement: OpaquePointer, _ index: Int32?) -> Int {
        guard let index else { return 0 }
        return Int(clamping: sqlite3_column_int64(statement, index))
    }

    private static func doubleValue(_ statement: OpaquePointer, _ index: Int32?) -> Double {
        guard let index else { return 0 }
        let value = sqlite3_column_double(statement, index)
        return value.isFinite ? value : 0
    }

    private static func dateValue(_ statement: OpaquePointer, _ index: Int32?) -> Date? {
        guard let index, sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return OpenCodeSessionRules.date(fromDatabaseInteger: sqlite3_column_int64(statement, index))
    }

    // MARK: - Ledger page (Plan 4)

    /// Bounds for ONE ledger page. The busy timeout and the message-row cap are
    /// the SAME reviewed OpenCode constants the weekly lane uses, so one
    /// database is never read under two different bounds.
    public struct LedgerPageLimits: Equatable, Sendable {
        public let busyTimeoutMilliseconds: Int32
        public let maximumSessions: Int
        public let maximumMessageRowsPerSession: Int
        public let maximumDecodedBytes: Int
        public let maximumDurationMilliseconds: Int

        public init(
            busyTimeoutMilliseconds: Int32 = DomainTiming.OpenCode.databaseBusyTimeoutMilliseconds,
            maximumSessions: Int = DomainTiming.OpenCode.ledgerSessionPageLimit,
            maximumMessageRowsPerSession: Int = DomainTiming.OpenCode.weeklyMessageRowLimit,
            maximumDecodedBytes: Int = DomainTiming.OpenCode.ledgerDecodedByteLimit,
            maximumDurationMilliseconds: Int = DomainTiming.OpenCode.ledgerSweepDurationMilliseconds
        ) {
            self.busyTimeoutMilliseconds = busyTimeoutMilliseconds
            self.maximumSessions = maximumSessions
            self.maximumMessageRowsPerSession = maximumMessageRowsPerSession
            self.maximumDecodedBytes = maximumDecodedBytes
            self.maximumDurationMilliseconds = maximumDurationMilliseconds
        }

        public static let `default` = LedgerPageLimits()
    }

    /// One `session` row, reduced to the ledger's allowed metadata. There is no
    /// field for a title, raw directory, upstream project id, slug, share URL,
    /// agent or summary. Only the locally resolved project basename is retained.
    public struct LedgerSession: Equatable, Sendable {
        public var projectID: String? = nil
        public let id: String
        public let parentSessionID: String?
        /// The RAW stored `session.model` value, carried undecoded so the
        /// fallback rule can judge it in one place.
        public let storedModel: String?
        public let createdAtMs: Int64
        public let updatedAtMs: Int64
        /// `session.time_archived`: allowed metadata that describes DISPLAY
        /// state. It never deletes history.
        public let archivedAtMs: Int64?

        public init(
            id: String,
            parentSessionID: String?,
            storedModel: String?,
            createdAtMs: Int64,
            updatedAtMs: Int64,
            archivedAtMs: Int64?
        ) {
            self.id = id
            self.parentSessionID = parentSessionID
            self.storedModel = storedModel
            self.createdAtMs = createdAtMs
            self.updatedAtMs = updatedAtMs
            self.archivedAtMs = archivedAtMs
        }
    }

    /// One ledger page: the sessions it visited, their day-window message
    /// observations, and everything that bounded the read.
    public struct LedgerPage: Equatable, Sendable {
        public let sessions: [LedgerSession]
        public let messagesBySession: [String: [OpenCodeLedgerMessageObservation]]
        /// The stable key to continue from, or nil when the table was walked to
        /// its end.
        public let nextSessionKey: String?
        /// A LOWER BOUND on sessions this page did not visit: 0 when the walk
        /// reached the end of the table, at least the number of page sessions
        /// past a cap. Unvisited sessions are coverage, never a zero.
        public let remainingSessionsAtLeast: Int
        /// Rows dropped for a malformed identity or stamp, never a blanked lane.
        public let skippedMalformedRows: Int
        /// Sessions whose day window hit the message-row cap: their window is
        /// provably incomplete.
        public let cappedSessionIDs: [String]
        public let decodedBytes: Int
        public let elapsedMilliseconds: Int
        public let timedOut: Bool
        public let byteCapExceeded: Bool
        /// True when `message.time_updated` could not be proven and the
        /// projection dropped it. Rows still read; the horizon is reported.
        public let schemaDegraded: Bool

        public init(
            sessions: [LedgerSession],
            messagesBySession: [String: [OpenCodeLedgerMessageObservation]],
            nextSessionKey: String?,
            remainingSessionsAtLeast: Int,
            skippedMalformedRows: Int,
            cappedSessionIDs: [String],
            decodedBytes: Int,
            elapsedMilliseconds: Int,
            timedOut: Bool,
            byteCapExceeded: Bool,
            schemaDegraded: Bool
        ) {
            self.sessions = sessions
            self.messagesBySession = messagesBySession
            self.nextSessionKey = nextSessionKey
            self.remainingSessionsAtLeast = remainingSessionsAtLeast
            self.skippedMalformedRows = skippedMalformedRows
            self.cappedSessionIDs = cappedSessionIDs
            self.decodedBytes = decodedBytes
            self.elapsedMilliseconds = elapsedMilliseconds
            self.timedOut = timedOut
            self.byteCapExceeded = byteCapExceeded
            self.schemaDegraded = schemaDegraded
        }
    }

    /// Outcome of one ledger page read. Every degradation is typed and quiet:
    /// nothing here throws, and nothing here invents rows.
    public enum LedgerPageOutcome: Equatable, Sendable {
        case missingDatabase
        case unavailable
        /// The requested day range is not a closed, ordered, in-bound
        /// accounting-day window.
        case invalidWindow
        /// The read was cancelled between sessions. Nothing is retained.
        case cancelled
        /// The allowed projection itself cannot be prepared. `missing` names the
        /// part that is absent, never a column list from a table the ledger is
        /// not allowed to read.
        case schemaDrift(missing: [String])
        case page(LedgerPage)
    }

    /// The exact SQL surface of the ledger lane, for the audit that proves only
    /// `session` and `message` are ever named.
    public static var ledgerSQLSurface: String {
        ledgerSessionStatement + "\n" + ledgerMessageStatement(timeUpdatedPresent: true)
            + "\n" + ledgerMessageStatement(timeUpdatedPresent: false)
    }

    /// Session discovery is a STABLE KEYSET page (`id > ?`) rather than the
    /// roster's activity ordering: an activity-ordered page can repeat or drop a
    /// session while the owner's OpenCode is writing to the same table.
    ///
    /// `time_archived` is projected because archived state is allowed metadata.
    /// The optional directory is reduced immediately to a local Git/folder label;
    /// no title, upstream project id, slug or summary is selected.
    private static func ledgerSessionStatementWithProject(_ db: OpaquePointer) -> String {
        var statement: OpaquePointer?
        var hasDirectory = false
        if sqlite3_prepare_v2(db, "SELECT name FROM pragma_table_info('session') WHERE name = 'directory';", -1, &statement, nil) == SQLITE_OK,
           let statement { hasDirectory = sqlite3_step(statement) == SQLITE_ROW }
        if let statement { sqlite3_finalize(statement) }
        return ledgerSessionStatement.replacingOccurrences(of: "time_archived\n", with: "time_archived, \(hasDirectory ? "directory" : "NULL")\n")
    }

    private static let ledgerSessionStatement = """
    SELECT id, parent_id, model, time_created, time_updated, time_archived
      FROM session
     WHERE (?1 IS NULL OR id > ?1)
     ORDER BY id
     LIMIT ?2
    """

    /// The per-session day window is an index seek on
    /// `message_session_time_created_id_idx` `(session_id, time_created, id)`,
    /// so a window costs one bounded range scan. `time_updated` is projected
    /// ONLY when the schema proves the column exists.
    private static func ledgerMessageStatement(timeUpdatedPresent: Bool) -> String {
        let updated = timeUpdatedPresent ? "time_updated" : "NULL"
        return """
        SELECT id, session_id, time_created, \(updated), data
          FROM message
         WHERE session_id = ?1
           AND time_created >= ?2
           AND time_created < ?3
         ORDER BY time_created, id
         LIMIT ?4
        """
    }

    /// Reads one bounded page of a closed accounting-zone day window.
    ///
    /// Read-only, bounded, and failure-tolerant: the connection is
    /// `SQLITE_OPEN_READONLY` with the owner's busy timeout, the session cap is
    /// probed with ONE EXTRA row so "exactly at the cap" is distinguishable from
    /// "more tables remain", and the byte and wall-clock caps stop the page
    /// instead of over-reading it. A row the reader cannot trust loses itself
    /// (counted), never the page.
    public static func readLedgerPage(
        databasePath: String,
        afterSessionKey: String?,
        fromDayKey: String,
        throughDayKey: String,
        limits: LedgerPageLimits = .default,
        isCancelled: () -> Bool = { false }
    ) -> LedgerPageOutcome {
        guard let window = OpenCodeSessionRules.ledgerWindowMilliseconds(
            fromDayKey: fromDayKey, throughDayKey: throughDayKey
        ) else { return .invalidWindow }
        if isCancelled() { return .cancelled }
        guard FileManager.default.fileExists(atPath: databasePath) else { return .missingDatabase }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databasePath, &handle, flags, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            return .unavailable
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, limits.busyTimeoutMilliseconds)

        let sessionColumns: [String]
        switch tableColumns(db, table: "session") {
        case .unreadable: return .unavailable
        case .missingTable: return .schemaDrift(missing: ["session"])
        case .columns(let columns): sessionColumns = columns
        }
        for column in ["id", "time_created"] where !sessionColumns.contains(column) {
            return .schemaDrift(missing: ["session.\(column)"])
        }
        let messageColumns: [String]
        switch tableColumns(db, table: "message") {
        case .unreadable: return .unavailable
        case .missingTable: return .schemaDrift(missing: ["message"])
        case .columns(let columns): messageColumns = columns
        }
        for column in ["id", "session_id", "time_created", "data"] where !messageColumns.contains(column) {
            return .schemaDrift(missing: ["message.\(column)"])
        }
        let timeUpdatedPresent = messageColumns.contains("time_updated")

        let started = Date()
        let sessionLimit = max(0, limits.maximumSessions)
        var skipped = 0

        var sessionStatement: OpaquePointer?
        guard sqlite3_prepare_v2(db, ledgerSessionStatementWithProject(db), -1, &sessionStatement, nil) == SQLITE_OK,
              let sessionStmt = sessionStatement else { return .unavailable }
        defer { sqlite3_finalize(sessionStmt) }

        if let afterSessionKey {
            _ = sqlite3_bind_text(sessionStmt, 1, afterSessionKey, -1, transientDestructor)
        } else {
            _ = sqlite3_bind_null(sessionStmt, 1)
        }
        // One extra row is requested: the sentinel is what proves more sessions
        // exist, so the next page key can be derived without a COUNT scan.
        _ = sqlite3_bind_int(sessionStmt, 2, Int32(clamping: sessionLimit + 1))

        var fetched: [LedgerSession] = []
        while fetched.count <= sessionLimit {
            let step = sqlite3_step(sessionStmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { return .unavailable }
            // A row is retained only when its identity can BE a ledger
            // identifier: a blank or unbounded id loses itself here (counted),
            // so no unbounded identifier reaches an observation at all.
            guard let id = OpenCodeSessionRules.ledgerIdentityComponent(text(sessionStmt, 0)),
                  let createdMs = int64Value(sessionStmt, 3) else {
                skipped += 1
                continue
            }
            fetched.append(LedgerSession(
                id: id,
                parentSessionID: nonEmpty(text(sessionStmt, 1)),
                storedModel: nonEmpty(text(sessionStmt, 2)),
                createdAtMs: createdMs,
                updatedAtMs: int64Value(sessionStmt, 4) ?? createdMs,
                archivedAtMs: int64Value(sessionStmt, 5)
            ))
            // #200: dated by the session's creation.
            fetched[fetched.count - 1].projectID = UsageProjectResolver.shared.projectID(forWorkingDirectory: nonEmpty(text(sessionStmt, 6)), at: createdMs)
        }

        let pageSessions = Array(fetched.prefix(sessionLimit))
        var sessions: [LedgerSession] = []
        var messagesBySession: [String: [OpenCodeLedgerMessageObservation]] = [:]
        var cappedSessionIDs: [String] = []
        var decodedBytes = 0
        var timedOut = false
        var byteCapExceeded = false

        var messageStatement: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            ledgerMessageStatement(timeUpdatedPresent: timeUpdatedPresent),
            -1,
            &messageStatement,
            nil
        ) == SQLITE_OK,
        let messageStmt = messageStatement else { return .unavailable }
        defer { sqlite3_finalize(messageStmt) }

        let rowLimit = max(0, limits.maximumMessageRowsPerSession)
        for session in pageSessions {
            if isCancelled() { return .cancelled }
            let elapsed = Date().timeIntervalSince(started) * 1000
            if elapsed >= Double(max(0, limits.maximumDurationMilliseconds)) {
                timedOut = true
                break
            }
            let budget = limits.maximumDecodedBytes - decodedBytes
            guard let read = readLedgerMessageWindow(
                messageStmt,
                sessionID: session.id,
                fromMs: window.fromMs,
                toMs: window.toMs,
                rowLimit: rowLimit,
                byteBudget: budget
            ) else { return .unavailable }
            if read.stoppedOnByteCap {
                byteCapExceeded = true
                break
            }
            decodedBytes += read.decodedBytes
            if read.capped { cappedSessionIDs.append(session.id) }
            sessions.append(session)
            messagesBySession[session.id] = read.observations
        }

        let beyondPage = max(0, fetched.count - pageSessions.count)
        let unvisitedInPage = max(0, pageSessions.count - sessions.count)
        return .page(LedgerPage(
            sessions: sessions,
            messagesBySession: messagesBySession,
            nextSessionKey: fetched.count > pageSessions.count ? pageSessions.last?.id : nil,
            remainingSessionsAtLeast: unvisitedInPage + beyondPage,
            skippedMalformedRows: skipped,
            cappedSessionIDs: cappedSessionIDs,
            decodedBytes: decodedBytes,
            elapsedMilliseconds: Int((Date().timeIntervalSince(started) * 1000).rounded()),
            timedOut: timedOut,
            byteCapExceeded: byteCapExceeded,
            schemaDegraded: !timeUpdatedPresent
        ))
    }

    /// Which tables a database actually has, read from SQLite's own catalog.
    /// A missing table is a typed drift; a file that is not a database at all is
    /// unavailable. Neither may widen a query.
    private enum CatalogOutcome {
        case columns([String])
        case missingTable
        case unreadable
    }

    private static func tableColumns(_ db: OpaquePointer, table: String) -> CatalogOutcome {
        // The table name is a LITERAL from the callers below (never caller
        // text), and `pragma_table_info` is the catalog query SQLite documents.
        var statement: OpaquePointer?
        let query = "SELECT name FROM pragma_table_info('\(table)') ORDER BY cid;"
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let stmt = statement else {
            return .unreadable
        }
        defer { sqlite3_finalize(stmt) }
        var columns: [String] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            // `SQLITE_NOTADB` and friends land here: the file is not a database
            // this lane can read, which is an availability answer, not a drift.
            if step != SQLITE_ROW { return .unreadable }
            guard let name = text(stmt, 0) else { continue }
            columns.append(name)
        }
        return columns.isEmpty ? .missingTable : .columns(columns)
    }

    private struct LedgerMessageRead {
        let observations: [OpenCodeLedgerMessageObservation]
        let decodedBytes: Int
        let capped: Bool
        let stoppedOnByteCap: Bool
        let skipped: Int
    }

    /// One session's day window. The byte budget is spent BEFORE a row is
    /// decoded, so a page can never decode past its cap; hitting it discards
    /// this session's window (a truncated window is exactly what the cap exists
    /// to avoid ingesting) and stops the pass.
    private static func readLedgerMessageWindow(
        _ statement: OpaquePointer,
        sessionID: String,
        fromMs: Int64,
        toMs: Int64,
        rowLimit: Int,
        byteBudget: Int
    ) -> LedgerMessageRead? {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
        guard sqlite3_bind_text(statement, 1, sessionID, -1, transientDestructor) == SQLITE_OK,
              sqlite3_bind_int64(statement, 2, fromMs) == SQLITE_OK,
              sqlite3_bind_int64(statement, 3, toMs) == SQLITE_OK,
              sqlite3_bind_int64(statement, 4, Int64(rowLimit) + 1) == SQLITE_OK else {
            return nil
        }

        var observations: [OpenCodeLedgerMessageObservation] = []
        var decodedBytes = 0
        var skipped = 0
        var scanned = 0
        var capped = false
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { return nil }
            scanned += 1
            // The sentinel row proves the window was cut off, so the session's
            // window is reported as capped instead of summed as if complete.
            if scanned > rowLimit {
                capped = true
                break
            }
            guard let messageID = OpenCodeSessionRules.ledgerIdentityComponent(text(statement, 0)),
                  let rowSessionID = OpenCodeSessionRules.ledgerIdentityComponent(text(statement, 1)),
                  let createdMs = int64Value(statement, 2) else {
                skipped += 1
                continue
            }
            guard let data = text(statement, 4) else {
                skipped += 1
                continue
            }
            let rowBytes = data.utf8.count + messageID.utf8.count + rowSessionID.utf8.count
            if decodedBytes + rowBytes > byteBudget {
                return LedgerMessageRead(
                    observations: [], decodedBytes: decodedBytes,
                    capped: false, stoppedOnByteCap: true, skipped: skipped
                )
            }
            decodedBytes += rowBytes
            observations.append(OpenCodeLedgerMessageObservation(
                sessionID: rowSessionID,
                messageID: messageID,
                createdAtMs: createdMs,
                updatedAtMs: int64Value(statement, 3),
                parse: OpenCodeSessionRules.ledgerMessageParse(data: data)
            ))
        }
        return LedgerMessageRead(
            observations: observations,
            decodedBytes: decodedBytes,
            capped: capped,
            stoppedOnByteCap: false,
            skipped: skipped
        )
    }

    private static func int64Value(_ statement: OpaquePointer, _ index: Int32?) -> Int64? {
        guard let index, sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(statement, index)
    }
}
