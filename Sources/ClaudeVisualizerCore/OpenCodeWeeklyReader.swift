import Foundation
import SQLite3

/// One calendar week of OpenCode usage, read straight from `opencode.db`.
///
/// OpenCode's store is durable history, so a week can be re-derived exactly at
/// any time from its `message` and `part` rows. The weekly browser used to build
/// the week from the live ROSTER instead — only sessions touched in the last
/// five minutes while an `opencode` process ran — plus an accumulator nothing
/// ever closed a session into. Once OpenCode quit the week read "0 tokens,
/// Projects (0), 0 tool calls", and the Monday rollover archived the NEW week's
/// (empty) totals beside the old week's last cached-input snapshot (s127: the
/// 14–20 Sep archive said 0 tokens / 49.8M cached input for a week that really
/// used 96.3M tokens and 934 tool calls).
///
/// This reader covers every session with a message in the window — roots and
/// child sessions alike — and folds each child into its root, so a project row
/// carries its delegations' usage the way a Hermes profile row does:
///
/// - tokens use the lane's canonical vocabulary (input + output + cache read +
///   cache write; reasoning is carried separately and never double-counted);
/// - active time is the sum of each assistant message's own
///   `time.completed − time.created`, clipped to the window;
/// - a turn is a user message in a ROOT session (a child's user message is the
///   delegation prompt), excluding the user message a `/compact` writes;
/// - tool calls are the window's `tool` parts, by tool name.
///
/// Read-only and bounded like `OpenCodeSessionReader`. A window that overflows a
/// cap or holds an unreadable usage row still reports what it read, but says
/// so through `isExact` — a lower bound must never travel as an exact figure.
public enum OpenCodeWeeklyReader {

    public struct Limits: Sendable {
        public let busyTimeoutMilliseconds: Int32
        /// Sessions read from the (small, content-free) `session` table.
        public let maximumSessionRows: Int
        /// Sessions with activity inside one week.
        public let maximumActiveSessions: Int
        public let maximumMessageRowsPerSession: Int
        public let maximumPartRowsPerSession: Int

        public init(
            busyTimeoutMilliseconds: Int32 = DomainTiming.OpenCode.databaseBusyTimeoutMilliseconds,
            maximumSessionRows: Int = 20_000,
            maximumActiveSessions: Int = 2_000,
            maximumMessageRowsPerSession: Int = 20_000,
            maximumPartRowsPerSession: Int = 100_000
        ) {
            self.busyTimeoutMilliseconds = busyTimeoutMilliseconds
            self.maximumSessionRows = maximumSessionRows
            self.maximumActiveSessions = maximumActiveSessions
            self.maximumMessageRowsPerSession = maximumMessageRowsPerSession
            self.maximumPartRowsPerSession = maximumPartRowsPerSession
        }

        public static let `default` = Limits()
    }

    /// One ROOT session's week, children folded in.
    public struct SessionWeek: Equatable, Sendable {
        public let rootID: String
        /// The project the root ran in: the working directory's last path
        /// component (the same name Claude rows use), else the root's title.
        public var projectName: String
        public var directory: String
        public var firstActivityAt: Date
        public var lastActivityAt: Date
        public var inputTokens: Int = 0
        public var outputTokens: Int = 0
        public var reasoningTokens: Int = 0
        public var cacheReadTokens: Int = 0
        public var cacheWriteTokens: Int = 0
        public var costUSD: Double = 0
        public var activeSeconds: TimeInterval = 0
        public var turns: Int = 0
        public var compactions: Int = 0
        /// Child sessions with activity in the window.
        public var childSessions: Int = 0
        public var toolCounts: [String: Int] = [:]
        /// Canonical tokens per `provider/model`.
        public var modelTokens: [String: Int] = [:]

        public init(
            rootID: String,
            projectName: String,
            directory: String,
            firstActivityAt: Date,
            lastActivityAt: Date
        ) {
            self.rootID = rootID
            self.projectName = projectName
            self.directory = directory
            self.firstActivityAt = firstActivityAt
            self.lastActivityAt = lastActivityAt
        }

        public var tokens: Int {
            inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens
        }

        public var toolCalls: Int { toolCounts.values.reduce(0, +) }
    }

    public struct Week: Equatable, Sendable {
        public let weekStart: Date
        public let weekEnd: Date
        /// Newest activity first, then id.
        public var sessions: [SessionWeek]
        /// False when any window overflowed a cap or held an unreadable usage
        /// row: the figures are then a lower bound.
        public var isExact: Bool

        public init(weekStart: Date, weekEnd: Date, sessions: [SessionWeek], isExact: Bool) {
            self.weekStart = weekStart
            self.weekEnd = weekEnd
            self.sessions = sessions
            self.isExact = isExact
        }

        public var tokens: Int { sessions.reduce(0) { $0 + $1.tokens } }
        public var costUSD: Double { sessions.reduce(0) { $0 + $1.costUSD } }
        public var activeSeconds: TimeInterval { sessions.reduce(0) { $0 + $1.activeSeconds } }
        public var cacheReadTokens: Int { sessions.reduce(0) { $0 + $1.cacheReadTokens } }
        public var cacheWriteTokens: Int { sessions.reduce(0) { $0 + $1.cacheWriteTokens } }
        public var compactions: Int { sessions.reduce(0) { $0 + $1.compactions } }
        public var childSessions: Int { sessions.reduce(0) { $0 + $1.childSessions } }
        /// Root sessions that actually used something this week — the
        /// "sessions" figure. A session opened and left empty is not one.
        public var sessionsWithUsage: Int {
            sessions.filter { $0.tokens > 0 || $0.costUSD > 0 || $0.activeSeconds > 0 }.count
        }
        public var toolCounts: [String: Int] {
            sessions.reduce(into: [:]) { result, session in
                for (tool, count) in session.toolCounts { result[tool, default: 0] += count }
            }
        }

        /// One `SessionSummary` per root that used something — the rows the
        /// weekly browser groups into projects and the rollover archives.
        ///
        /// `inputTokens` stays the lane's UNCACHED input (the vocabulary every
        /// other OpenCode surface and the legacy importer read).
        public var summaries: [SessionSummary] {
            sessions.filter { $0.tokens > 0 || $0.costUSD > 0 || $0.activeSeconds > 0 }.map { week in
                SessionSummary(
                    id: week.rootID,
                    displayName: week.projectName,
                    startedAt: week.firstActivityAt,
                    finishedAt: week.lastActivityAt,
                    tokens: week.tokens,
                    cost: week.costUSD,
                    activeTime: week.activeSeconds,
                    cacheCreation: week.cacheWriteTokens,
                    cacheRead: week.cacheReadTokens,
                    inputTokens: week.inputTokens,
                    hookBlocks: 0,
                    subagentsSpawned: week.childSessions,
                    compactions: week.compactions,
                    toolCounts: week.toolCounts,
                    turnCount: week.turns,
                    peakContextUsed: nil,
                    peakContextTotal: nil,
                    modelTokens: week.modelTokens.isEmpty ? nil : week.modelTokens
                )
            }
        }
    }

    /// The week `[weekStart, weekEnd)`, or nil when the database is absent or
    /// cannot be queried at all (the caller then keeps what it had).
    public static func read(
        databasePath: String,
        weekStart: Date,
        weekEnd: Date,
        limits: Limits = .default
    ) -> Week? {
        guard FileManager.default.fileExists(atPath: databasePath), weekEnd > weekStart else { return nil }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databasePath, &handle, flags, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, limits.busyTimeoutMilliseconds)

        let fromMs = OpenCodeSessionRules.databaseInteger(from: weekStart)
        let toMs = OpenCodeSessionRules.databaseInteger(from: weekEnd)

        guard let sessionRows = readSessionTable(db, limit: limits.maximumSessionRows),
              let active = readActiveSessionIDs(db, fromMs: fromMs, toMs: toMs, limit: limits.maximumActiveSessions)
        else { return nil }

        var isExact = sessionRows.isComplete && active.isComplete
        var weeks: [String: SessionWeek] = [:]
        let byID = sessionRows.rows

        for sessionID in active.ids {
            let meta = byID[sessionID]
            let rootID = root(of: sessionID, in: byID)
            let rootMeta = byID[rootID] ?? meta
            let isRoot = meta?.parentID == nil

            guard let messages = readMessages(
                db, sessionID: sessionID, fromMs: fromMs, toMs: toMs,
                limit: limits.maximumMessageRowsPerSession
            ), let parts = readParts(
                db, sessionID: sessionID, fromMs: fromMs, toMs: toMs,
                limit: limits.maximumPartRowsPerSession
            ) else { return nil }
            if !messages.isComplete || !parts.isComplete { isExact = false }
            guard !messages.rows.isEmpty || !parts.rows.isEmpty else { continue }

            let firstMs = (messages.rows.map(\.createdMs) + parts.rows.map(\.createdMs)).min() ?? fromMs
            let lastMs = (messages.rows.map(\.createdMs) + parts.rows.map(\.createdMs)).max() ?? fromMs
            let first = Date(timeIntervalSince1970: Double(firstMs) / 1_000)
            let last = Date(timeIntervalSince1970: Double(lastMs) / 1_000)

            var week = weeks[rootID] ?? SessionWeek(
                rootID: rootID,
                projectName: projectName(directory: rootMeta?.directory ?? "", title: rootMeta?.title ?? ""),
                directory: rootMeta?.directory ?? "",
                firstActivityAt: first,
                lastActivityAt: last
            )
            week.firstActivityAt = min(week.firstActivityAt, first)
            week.lastActivityAt = max(week.lastActivityAt, last)
            if sessionID != rootID { week.childSessions += 1 }

            var compactionMessageIDs = Set<String>()
            for part in parts.rows {
                switch part.type {
                case "tool":
                    let name = part.tool?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    week.toolCounts[name.isEmpty ? "unknown" : name, default: 0] += 1
                case "compaction":
                    compactionMessageIDs.insert(part.messageID)
                default:
                    break
                }
            }
            week.compactions += compactionMessageIDs.count

            for message in messages.rows {
                guard let data = message.data.data(using: .utf8),
                      let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    isExact = false
                    continue
                }
                switch OpenCodeSessionReader.messageKind(object) {
                case .assistant:
                    switch OpenCodeSessionReader.parseMessageObject(object) {
                    case .usage(let tokens):
                        week.inputTokens += tokens.input
                        week.outputTokens += tokens.output
                        week.reasoningTokens += tokens.reasoning
                        week.cacheReadTokens += tokens.cacheRead
                        week.cacheWriteTokens += tokens.cacheWrite
                        week.costUSD += tokens.cost
                        let canonical = tokens.input + tokens.output + tokens.cacheRead + tokens.cacheWrite
                        if canonical > 0, let model = modelIdentity(object) {
                            week.modelTokens[model, default: 0] += canonical
                        }
                    case .malformed:
                        isExact = false
                    case .notUsageRow:
                        break
                    }
                    week.activeSeconds += activeSeconds(object, fromMs: fromMs, toMs: toMs)
                case .other:
                    if isRoot, (object["role"] as? String ?? object["type"] as? String) == "user",
                       !compactionMessageIDs.contains(message.id) {
                        week.turns += 1
                    }
                case .unknown:
                    if case .malformed = OpenCodeSessionReader.parseMessageObject(object) { isExact = false }
                }
            }
            weeks[rootID] = week
        }

        let sessions = weeks.values.sorted { lhs, rhs in
            if lhs.lastActivityAt != rhs.lastActivityAt { return lhs.lastActivityAt > rhs.lastActivityAt }
            return lhs.rootID < rhs.rootID
        }
        return Week(weekStart: weekStart, weekEnd: weekEnd, sessions: sessions, isExact: isExact)
    }

    // MARK: - Pure helpers

    /// Directory basename, else the title, else a neutral label.
    public static func projectName(directory: String, title: String) -> String {
        let component = (directory as NSString).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !component.isEmpty, component != "/" { return component }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedTitle.isEmpty ? "OpenCode session" : trimmedTitle
    }

    /// The top-most ancestor present in the table (cycle- and depth-guarded).
    static func root(of sessionID: String, in rows: [String: SessionMeta]) -> String {
        var current = sessionID
        var seen: Set<String> = [sessionID]
        while let parent = rows[current]?.parentID, rows[parent] != nil, seen.insert(parent).inserted, seen.count <= 64 {
            current = parent
        }
        return current
    }

    /// `providerID/modelID` from an assistant message, the lane's identity shape.
    static func modelIdentity(_ object: [String: Any]) -> String? {
        guard let provider = (object["providerID"] as? String)?.trimmingCharacters(in: .whitespaces),
              let model = (object["modelID"] as? String)?.trimmingCharacters(in: .whitespaces),
              !provider.isEmpty, !model.isEmpty else { return nil }
        return "\(provider)/\(model)"
    }

    /// One assistant message's own working span, clipped to the window. A
    /// message still streaming (no `completed`) contributes nothing yet.
    static func activeSeconds(_ object: [String: Any], fromMs: Int64, toMs: Int64) -> TimeInterval {
        guard let time = object["time"] as? [String: Any],
              let created = (time["created"] as? NSNumber)?.int64Value,
              let completed = (time["completed"] as? NSNumber)?.int64Value,
              completed > created else { return 0 }
        let start = max(created, fromMs)
        let end = min(completed, toMs)
        guard end > start else { return 0 }
        return Double(end - start) / 1_000
    }

    // MARK: - SQLite

    struct SessionMeta: Equatable {
        let parentID: String?
        let directory: String
        let title: String
    }

    private struct MessageRow {
        let id: String
        let createdMs: Int64
        let data: String
    }

    private struct PartRow {
        let messageID: String
        let createdMs: Int64
        let type: String?
        let tool: String?
    }

    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func readSessionTable(
        _ db: OpaquePointer,
        limit: Int
    ) -> (rows: [String: SessionMeta], isComplete: Bool)? {
        let sql = "SELECT id, parent_id, directory, title FROM session LIMIT ?1"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else {
            if let statement { sqlite3_finalize(statement) }
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(max(0, limit)) + 1)
        var rows: [String: SessionMeta] = [:]
        var count = 0
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return (rows, true) }
            guard step == SQLITE_ROW else { return nil }
            count += 1
            if count > limit { return (rows, false) }
            guard let id = text(stmt, 0), !id.isEmpty else { continue }
            let parent = text(stmt, 1)?.trimmingCharacters(in: .whitespacesAndNewlines)
            rows[id] = SessionMeta(
                parentID: (parent?.isEmpty ?? true) ? nil : parent,
                directory: text(stmt, 2) ?? "",
                title: text(stmt, 3) ?? ""
            )
        }
    }

    /// Sessions with a message in the window. A covering scan of OpenCode's own
    /// `(session_id, time_created, id)` index — no message bodies are read.
    private static func readActiveSessionIDs(
        _ db: OpaquePointer,
        fromMs: Int64,
        toMs: Int64,
        limit: Int
    ) -> (ids: [String], isComplete: Bool)? {
        let sql = """
        SELECT DISTINCT session_id FROM message
         WHERE time_created >= ?1 AND time_created < ?2
         ORDER BY session_id
         LIMIT ?3
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else {
            if let statement { sqlite3_finalize(statement) }
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, fromMs)
        sqlite3_bind_int64(stmt, 2, toMs)
        sqlite3_bind_int64(stmt, 3, Int64(max(0, limit)) + 1)
        var ids: [String] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return (ids, true) }
            guard step == SQLITE_ROW else { return nil }
            if ids.count >= limit { return (ids, false) }
            if let id = text(stmt, 0), !id.isEmpty { ids.append(id) }
        }
    }

    private static func readMessages(
        _ db: OpaquePointer,
        sessionID: String,
        fromMs: Int64,
        toMs: Int64,
        limit: Int
    ) -> (rows: [MessageRow], isComplete: Bool)? {
        // `summary` (a user message's full diff patches — ~9 MB of the real
        // store's 14–20 Sep week) is dropped inside SQLite: nothing here reads
        // it, and decoding it in Swift was the whole cost of the read.
        let sql = """
        SELECT id, time_created,
               CASE WHEN json_valid(data) THEN json_remove(data, '$.summary') ELSE data END
          FROM message
         WHERE session_id = ?1 AND time_created >= ?2 AND time_created < ?3
         ORDER BY time_created, id
         LIMIT ?4
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else {
            if let statement { sqlite3_finalize(statement) }
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_text(stmt, 1, sessionID, -1, transientDestructor) == SQLITE_OK else { return nil }
        sqlite3_bind_int64(stmt, 2, fromMs)
        sqlite3_bind_int64(stmt, 3, toMs)
        sqlite3_bind_int64(stmt, 4, Int64(max(0, limit)) + 1)
        var rows: [MessageRow] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return (rows, true) }
            guard step == SQLITE_ROW else { return nil }
            if rows.count >= limit { return (rows, false) }
            rows.append(MessageRow(
                id: text(stmt, 0) ?? "",
                createdMs: sqlite3_column_int64(stmt, 1),
                data: text(stmt, 2) ?? ""
            ))
        }
    }

    /// Part kinds and tool names only; the bodies (tool output) never leave
    /// SQLite. `json_valid` guards `json_extract`, which otherwise aborts the
    /// whole statement on one malformed row.
    private static func readParts(
        _ db: OpaquePointer,
        sessionID: String,
        fromMs: Int64,
        toMs: Int64,
        limit: Int
    ) -> (rows: [PartRow], isComplete: Bool)? {
        let sql = """
        SELECT message_id, time_created,
               CASE WHEN json_valid(data) THEN json_extract(data, '$.type') END,
               CASE WHEN json_valid(data) THEN json_extract(data, '$.tool') END
          FROM part
         WHERE session_id = ?1 AND time_created >= ?2 AND time_created < ?3
         LIMIT ?4
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else {
            if let statement { sqlite3_finalize(statement) }
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_text(stmt, 1, sessionID, -1, transientDestructor) == SQLITE_OK else { return nil }
        sqlite3_bind_int64(stmt, 2, fromMs)
        sqlite3_bind_int64(stmt, 3, toMs)
        sqlite3_bind_int64(stmt, 4, Int64(max(0, limit)) + 1)
        var rows: [PartRow] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return (rows, true) }
            guard step == SQLITE_ROW else { return nil }
            if rows.count >= limit { return (rows, false) }
            rows.append(PartRow(
                messageID: text(stmt, 0) ?? "",
                createdMs: sqlite3_column_int64(stmt, 1),
                type: text(stmt, 2),
                tool: text(stmt, 3)
            ))
        }
    }

    private static func text(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let raw = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: raw)
    }
}
