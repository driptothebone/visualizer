import Foundation

/// A read cursor for stock Hermes (which has no reliable sessions.updated_at).
/// New message rowids catch inserts even when their timestamp is historical;
/// indexed effective-activity clocks catch active rows, and fingerprints catch
/// counter/status/title changes that do not advance Hermes' activity clock.
/// Unclocked edits/deletions of historical rows reconcile after at most 60 s.
/// No triggers, indexes, change logs or writes are added to the provider DB.
///
/// #150 round 5: the per-session message detail fingerprint (counts, tool
/// groups, the newest user prefixes) is the expensive part, and it used to run
/// for EVERY candidate on every stamp change. Stock Hermes keeps
/// `sessions.transcript_revision`, bumped by its own
/// `messages_transcript_revision_update` trigger on every in-place rewrite;
/// appends, deletes and archive/compaction (`active=0`) move the active count,
/// the total count or the highest id. When that trigger and column exist, the
/// cursor reads that cheap key from existing indexes and runs the detail
/// projection only for sessions whose key moved (plus new/hydrating sessions
/// and one follow-up probe after a move, for Hermes' post-turn `display_kind`
/// stamp, which the trigger does not cover). Without them, and on every 60 s
/// reconcile, it keeps the full exact path.
public final class HermesSessionReadCursor: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    public struct Batch: Sendable {
        public let changedIDs: Set<String>
        public let fullReconcile: Bool
        public let sourceGeneration: String
        /// True when this batch used stock Hermes' change key (trigger + column).
        public let usesChangeKey: Bool
        /// Sessions whose expensive message detail projection ran for this batch.
        public let detailProbes: Int
        fileprivate let signatures: [String: String]
        fileprivate let details: [String: String]
        fileprivate let keyMoved: Set<String>
        fileprivate let changeKeySupport: ChangeKeySupport?
        fileprivate let schemaFacts: SchemaFacts
        fileprivate let leaseIDs: Set<String>
        fileprivate let messageRowID: Int64
        fileprivate let sessionRowID: Int64
        fileprivate let activity: Double
        fileprivate let schema: Int
        fileprivate let identity: String
        fileprivate let now: Date
    }
    /// The stock Hermes trigger that bumps `sessions.transcript_revision`.
    public static let transcriptRevisionTrigger = "messages_transcript_revision_update"
    /// A detail value for a candidate outside the detail selection (SQL NULL).
    private static let noDetail = "-"
    private var signatures: [String: String] = [:]
    private var details: [String: String] = [:]
    private var keyMoved: Set<String> = []
    fileprivate struct ChangeKeySupport: Sendable {
        let generation: String
        let supported: Bool
    }
    private var changeKeySupport: ChangeKeySupport?
    /// Column and table lists of one database generation (file + schema version).
    fileprivate struct SchemaFacts: Sendable {
        let generation: String
        let sessions: Set<String>
        let messages: Set<String>
        let tables: Set<String>
        let model: [String]
    }
    private var schemaFacts: SchemaFacts?
    private var schemaReads = 0
    private var usesChangeKey: Bool?
    private var leaseIDs: Set<String> = []
    private var messageRowID: Int64 = 0, sessionRowID: Int64 = 0
    private var activity: Double = 0
    private var schema: Int?
    private var identity: String?
    private var reconciledAt: Date?
    private var sourceGeneration: String?
    private var reconcileOwed = false
    private var prepares = 0
    private var probes = 0
    public init() {}

    /// Completed `prepare` calls that queried the database (work counter).
    public var prepareCount: Int { lock.lock(); defer { lock.unlock() }; return prepares }
    /// Sessions whose expensive detail projection ran, over all prepares.
    public var detailProbeCount: Int { lock.lock(); defer { lock.unlock() }; return probes }
    /// Prepares that re-read the column/table catalogue (work counter).
    public var schemaReadCount: Int { lock.lock(); defer { lock.unlock() }; return schemaReads }

    public func needsReconcile(at now: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let reconciledAt else { return true }
        return reconcileOwed && (now < reconciledAt || now.timeIntervalSince(reconciledAt) >= 60)
    }
    public var reconcileDeadline: Date? {
        lock.lock(); defer { lock.unlock() }
        return reconcileOwed ? reconciledAt?.addingTimeInterval(60) : nil
    }

    /// The cheap per-session change key: write-side revision, active and total
    /// row counts and the highest message id. Each count/max reads the stock
    /// `(session_id, active, timestamp)` / `(session_id, id)` indexes only.
    static let changeKeyProjection = "json_array(s.transcript_revision,"
        + "(SELECT COUNT(*) FROM messages WHERE session_id=s.id AND active=1),"
        + "(SELECT COUNT(*) FROM messages WHERE session_id=s.id),"
        + "(SELECT COALESCE(MAX(id),0) FROM messages WHERE session_id=s.id))"

    /// Sessions with messages past `rowID`, and each one's newest message.
    /// `NOT INDEXED` forces the INTEGER PRIMARY KEY (rowid) range seek: the
    /// stock `idx_messages_session_id(session_id, id)` covering index
    /// otherwise wins GROUP BY planning and scans every historical message
    /// each round. The rowid seek still applies under NOT INDEXED; same
    /// grouping, MAX and LIMIT, no Hermes schema change.
    static func newMessagesSQL(after rowID: Int64) -> String {
        "SELECT session_id AS id, MAX(rowid) AS latest FROM messages NOT INDEXED WHERE rowid > \(rowID) GROUP BY session_id LIMIT 50001;"
    }

    /// Only commit this batch after all dependent payload reads succeeded and
    /// the source still has batch.sourceGeneration. A failed read retries the
    /// same cursor; neither errors nor partial rows become settled evidence.
    public func prepare(databaseURL: URL, now: Date, ledgerOnly: Bool = false,
                        trackedIDs: Set<String> = [],
                        query: (URL, String) -> String? = { ReadOnlySQLiteQuery.query(databaseURL: $0, sql: $1) }) -> Batch? {
        lock.lock(); defer { lock.unlock() }
        // #199: a batch read through a shared connection is only returned
        // (and so only committed) when that handle proves, after the last
        // statement, that it read the file the requested path names now.
        // Otherwise the batch is dropped and the prepare runs per query.
        return ReadOnlySQLiteQuery.provenStep(databaseURL: databaseURL) {
            prepareReading(databaseURL: databaseURL, now: now, ledgerOnly: ledgerOnly,
                           trackedIDs: trackedIDs, query: query)
        }
    }

    private func prepareReading(databaseURL: URL, now: Date, ledgerOnly: Bool, trackedIDs: Set<String>,
                                query: (URL, String) -> String?) -> Batch? {
        guard let stamp = SourceFileStamp.databaseGeneration(databaseURL),
              let attributes = try? FileManager.default.attributesOfItem(atPath: databaseURL.path) else { return nil }
        let fileID = String(describing: attributes[.systemFileNumber] ?? "unknown")
        func rows(_ sql: String) -> [[String: Any]]? {
            query(databaseURL, sql).flatMap {
                (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [[String: Any]]
            }
        }
        guard let schemaRow = rows("PRAGMA schema_version;")?.first,
              let version = schemaRow["schema_version"] as? Int else { return nil }
        // #150 round 6: the column and table lists are schema facts. SQLite
        // bumps `schema_version` on every schema change, so they are read
        // once per (file, schema version), like change-key support below,
        // instead of four catalogue queries on every prepare.
        let supportGeneration = "\(fileID)|\(version)"
        var facts = schemaFacts.flatMap { $0.generation == supportGeneration ? $0 : nil }
        if facts == nil {
            guard let columns = rows("PRAGMA table_info(sessions);"),
                  let messageSchema = rows("PRAGMA table_info(messages);"),
                  let tableRows = rows("SELECT name FROM sqlite_master WHERE type='table';"),
                  let modelSchema = rows("PRAGMA table_info(session_model_usage);") else { return nil }
            facts = SchemaFacts(generation: supportGeneration,
                                sessions: Set(columns.compactMap { $0["name"] as? String }),
                                messages: Set(messageSchema.compactMap { $0["name"] as? String }),
                                tables: Set(tableRows.compactMap { $0["name"] as? String }),
                                model: modelSchema.compactMap { $0["name"] as? String })
            schemaReads += 1
        }
        guard let facts else { return nil }
        let available = facts.sessions
        guard available.contains("id") else { return nil }
        let messageNames: Set<String> = ledgerOnly ? [] : facts.messages
        let hasDetail = messageNames.isSuperset(of: ["session_id", "role", "content", "timestamp"])
        // Support is detected once per database generation (file + schema
        // version): the trigger by name on `messages` AND the column. Anything
        // missing keeps today's full-signature path (fail closed).
        var support = changeKeySupport.flatMap { $0.generation == supportGeneration ? $0 : nil }
        if support == nil, hasDetail, available.contains("transcript_revision"),
           messageNames.isSuperset(of: ["id", "active"]) {
            guard let triggers = rows("SELECT COUNT(*) AS n FROM sqlite_master WHERE type='trigger' AND name='\(Self.transcriptRevisionTrigger)' AND tbl_name='messages';"),
                  let count = triggers.first?["n"] as? NSNumber else { return nil }
            support = ChangeKeySupport(generation: supportGeneration, supported: count.intValue > 0)
        } else if support == nil {
            support = ChangeKeySupport(generation: supportGeneration, supported: false)
        }
        let changeKey = !ledgerOnly && hasDetail && support?.supported == true
        let headRows = ledgerOnly ? [["latest": 0]] : rows("SELECT COALESCE(MAX(rowid),0) AS latest FROM messages;")
        guard let messageHead = headRows?.first?["latest"] as? NSNumber,
              let sessionHead = rows("SELECT COALESCE(MAX(rowid),0) AS latest FROM sessions;")?.first?["latest"] as? NSNumber else { return nil }
        let full = schema != version || identity != fileID || reconciledAt == nil
            || messageHead.int64Value < messageRowID || sessionHead.int64Value < sessionRowID
            || needsReconcile(at: now) || (reconciledAt.map { now.timeIntervalSince($0) >= 60 } ?? true)
            || usesChangeKey != changeKey
        // Older supported fixtures/schemas without clocks simply reconcile on
        // changes. They never pretend to support an incremental cursor.
        let incremental = available.isSuperset(of: ["last_activity_at", "ended_at"])
        let reconcile = full || !incremental
        let liveFloor = min(activity, now.timeIntervalSince1970 - 180)
        let effectiveActivity = available.contains("started_at") ? "COALESCE(s.last_activity_at, s.started_at)" : "s.last_activity_at"
        // The activity watermark is not a metadata change clock. Probe the
        // complete bounded display selection (including archived open rows so
        // unarchive is immediate), plus retained ancestors/children. Ledger
        // metadata has no visibility bound: every accounting row can change a
        // total without advancing last_activity_at, so fingerprint all of it.
        // These are allowlisted signatures, not message/history hydration.
        let archived = available.contains("archived") ? "archived=0 AND " : ""
        let endedOrder = available.contains("started_at") ? "COALESCE(last_activity_at,ended_at,started_at)" : "COALESCE(last_activity_at,ended_at)"
        let visible = incremental ? "s.ended_at IS NULL OR s.id IN (SELECT id FROM sessions WHERE \(archived)ended_at IS NOT NULL ORDER BY \(endedOrder) DESC LIMIT 100)" : "1"
        let condition = reconcile || ledgerOnly ? "1" : "s.rowid > \(sessionRowID) OR \(effectiveActivity) >= \(liveFloor) OR \(visible) OR s.id IN (\(Self.sqlList(trackedIDs)))"
        let ancestors = !ledgerOnly && !reconcile && available.contains("parent_session_id") ? "WITH RECURSIVE live_ancestors(id) AS (SELECT parent_session_id FROM sessions s WHERE (\(condition)) AND parent_session_id IS NOT NULL UNION SELECT s.parent_session_id FROM sessions s JOIN live_ancestors a ON a.id=s.id WHERE s.parent_session_id IS NOT NULL LIMIT 4097) " : ""
        let ancestorCondition = ancestors.isEmpty ? "" : " OR s.id IN (SELECT id FROM live_ancestors)"
        guard let newMessages = ledgerOnly ? [] : rows(Self.newMessagesSQL(after: reconcile ? messageHead.int64Value : messageRowID)), newMessages.count <= 50_000 else { return nil }
        let inserted = Set(newMessages.compactMap { $0["id"] as? String })
        // Fixed metadata allowlist, not SELECT *: never accidentally ingest a
        // future stock Hermes credential/transcript column into this cache.
        let displayFields = ["id", "profile_name", "title", "source", "started_at", "ended_at", "end_reason", "last_activity_at", "model", "model_config", "billing_provider", "billing_base_url", "billing_mode", "api_call_count", "tool_call_count", "input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "estimated_cost_usd", "last_activity_description", "parent_session_id", "reasoning_tokens", "archived", "runtime_revision", "transcript_revision", "message_count"]
        let fields = (ledgerOnly ? HermesLedgerSourceReader.sessionColumns + ["archived"] : displayFields)
            .filter { available.contains($0) }.map { "s.\($0)" }.joined(separator: ",")
        let tables = facts.tables
        var currentLeases = Set<String>()
        if !ledgerOnly, tables.contains("session_turn_leases") {
            guard let leases = rows("SELECT conversation_id AS id FROM session_turn_leases LIMIT 4097;"), leases.count <= 4096 else { return nil }
            currentLeases = Set(leases.compactMap { $0["id"] as? String })
        }
        let extra = Self.sqlList(inserted.union(currentLeases).union(leaseIDs))
        var routingBySession: [String: String] = [:]
        if !ledgerOnly, tables.contains("gateway_routing") {
            // gateway_routing has no stock session-id index. The former
            // correlated JSON subquery scanned it once PER candidate row.
            // Scan/group it once, filtered to this bounded candidate selection.
            let selected = ancestors + "SELECT s.id FROM sessions s WHERE (\(condition)) OR s.id IN (\(extra))\(ancestorCondition)"
            guard let routingRows = rows("SELECT json_extract(entry_json,'$.session_id') AS id,json_group_array(entry_json) AS routing FROM gateway_routing WHERE json_valid(entry_json) AND json_extract(entry_json,'$.session_id') IN (\(selected)) GROUP BY json_extract(entry_json,'$.session_id') LIMIT 50001;"), routingRows.count <= 50_000 else { return nil }
            for row in routingRows {
                guard let id = row["id"] as? String, let value = row["routing"] as? String else { return nil }
                routingBySession[id] = value
            }
        }
        let modelFields = facts.model
        let modelProjection = HermesLedgerSourceReader.modelColumns.filter { modelFields.contains($0) }.joined(separator: ",")
        let model = modelFields.contains("session_id") ? ", (SELECT json_group_array(json_array(\(modelProjection))) FROM session_model_usage WHERE session_id=s.id)" : ""
        let activityColumn = available.contains("last_activity_at") ? "s.last_activity_at" : "NULL"
        // Without a stock transcript revision, mutations of already-read
        // visible messages have no rowid/activity clock. Probe only the
        // bounded detail projection consumed by the UI, never full bodies.
        // An unchanged signature does not rehydrate/decode those records.
        var detailProjection = ""
        if !ledgerOnly, hasDetail {
            let active = messageNames.contains("active") ? " AND COALESCE(active,0)=1" : ""
            let uncompacted = messageNames.contains("compacted") ? " AND COALESCE(compacted,0)=0" : ""
            let kind = messageNames.contains("display_kind") ? "display_kind" : "NULL"
            let tools = messageNames.contains("tool_name") ? "(SELECT json_group_array(json_array(tool_name,n)) FROM (SELECT tool_name,COUNT(*) AS n FROM messages WHERE session_id=s.id AND role='tool' AND tool_name IS NOT NULL AND tool_name!=''\(active)\(uncompacted) GROUP BY tool_name ORDER BY tool_name))" : "NULL"
            detailProjection = """
            json_array(
                (SELECT COUNT(*) FROM messages WHERE session_id=s.id),
                (SELECT COUNT(*) FROM messages WHERE session_id=s.id AND role='user' AND content LIKE '[CONTEXT COMPACTION%'),
                \(tools),
                (SELECT json_group_array(json_array(timestamp,content,kind)) FROM
                    (SELECT timestamp,substr(content,1,\(HermesSessionRules.turnCandidateContentPrefixBytes)) AS content,\(kind) AS kind
                     FROM messages WHERE session_id=s.id AND role='user'\(active)\(uncompacted)
                     ORDER BY timestamp DESC,rowid DESC LIMIT 64)))
            """
        }
        let detailSelection = "(\(visible)) OR s.id IN (\(Self.sqlList(trackedIDs)))"
        // Fallback: today's exact single-pass signature with the detail inline.
        // Change key: the detail is a separate column, evaluated for every
        // eligible candidate only on a reconcile pass.
        let messageDetail: String
        if detailProjection.isEmpty { messageDetail = "" }
        else if changeKey { messageDetail = ", \(Self.changeKeyProjection)" }
        else { messageDetail = ", CASE WHEN \(detailSelection) THEN \(detailProjection) END" }
        // `eligible` only counts work; it does not enter the signature.
        let eligibleColumn = detailProjection.isEmpty ? "" : ", CASE WHEN \(detailSelection) THEN 1 ELSE 0 END AS eligible"
        let detailColumns = eligibleColumn + (changeKey
            ? ", " + (reconcile ? "CASE WHEN \(detailSelection) THEN \(detailProjection) ELSE '\(Self.noDetail)' END" : "NULL") + " AS detail"
            : "")
        guard let candidates = rows(ancestors + "SELECT s.id AS id, s.rowid AS rid, \(activityColumn) AS activity, json_array(\(fields)\(model)\(messageDetail)) AS signature\(detailColumns) FROM sessions s WHERE (\(condition)) OR s.id IN (\(extra))\(ancestorCondition) LIMIT 50001;"), candidates.count <= 50_000 else { return nil }
        var current: [String: String] = [:]
        var currentDetails: [String: String] = [:]
        var moved = Set<String>()
        var probe = Set<String>()
        var probed = 0
        var changed = (reconcile || ledgerOnly ? Set(signatures.keys) : trackedIDs).subtracting(candidates.compactMap { $0["id"] as? String })
        var latestSession: Int64 = reconcile ? 0 : sessionRowID
        var latestActivity: Double = reconcile ? 0 : activity
        for row in candidates {
            guard let id = row["id"] as? String, let base = row["signature"] as? String else { return nil }
            let signature = base + "|routing:" + (routingBySession[id] ?? "[]")
            if signatures[id] != signature || inserted.contains(id) {
                changed.insert(id)
                // A full pass's first sight of a session is not a move: it
                // needs no follow-up probe (it was just probed in full).
                if !reconcile || signatures[id] != nil { moved.insert(id) }
            }
            current[id] = signature
            let eligible = (row["eligible"] as? NSNumber)?.intValue == 1
            if !changeKey {
                if eligible { probed += 1 }
            } else {
                if reconcile {
                    guard let detail = row["detail"] as? String else { return nil }
                    currentDetails[id] = detail
                    if eligible { probed += 1 }
                } else if !eligible {
                    currentDetails[id] = Self.noDetail
                } else if let known = details[id], known != Self.noDetail, !moved.contains(id), !keyMoved.contains(id) {
                    currentDetails[id] = known
                } else {
                    probe.insert(id)
                }
            }
            latestSession = max(latestSession, (row["rid"] as? NSNumber)?.int64Value ?? 0)
            latestActivity = max(latestActivity, (row["activity"] as? NSNumber)?.doubleValue ?? 0)
        }
        if !probe.isEmpty {
            // The expensive projection, for the moved/new/hydrating sessions only.
            guard probe.count <= 50_000,
                  let detailRows = rows("SELECT s.id AS id, \(detailProjection) AS detail FROM sessions s WHERE s.id IN (\(Self.sqlList(probe))) LIMIT 50001;") else { return nil }
            for row in detailRows {
                guard let id = row["id"] as? String, let detail = row["detail"] as? String else { return nil }
                currentDetails[id] = detail
            }
            // A session that vanished between the two passes is a raced write.
            guard probe.allSatisfy({ currentDetails[$0] != nil }) else { return nil }
            probed += probe.count
        }
        if changeKey {
            for (id, detail) in currentDetails where details[id] != detail { changed.insert(id) }
        }
        probes += probed
        prepares += 1
        guard current.count <= 50_000, SourceFileStamp.databaseGeneration(databaseURL) == stamp else { return nil }
        return Batch(changedIDs: changed, fullReconcile: reconcile, sourceGeneration: stamp,
            usesChangeKey: changeKey, detailProbes: probed,
            signatures: current, details: currentDetails, keyMoved: changeKey ? moved : [],
            changeKeySupport: support, schemaFacts: facts, leaseIDs: currentLeases, messageRowID: messageHead.int64Value,
            sessionRowID: latestSession, activity: latestActivity, schema: version, identity: fileID, now: now)
    }

    public func commit(_ batch: Batch) {
        lock.lock(); defer { lock.unlock() }
        if batch.fullReconcile { signatures = batch.signatures; details = batch.details }
        else {
            signatures.merge(batch.signatures) { _, new in new }
            details.merge(batch.details) { _, new in new }
        }
        // A session whose key moved is probed once more on the next prepare.
        keyMoved = batch.keyMoved
        changeKeySupport = batch.changeKeySupport
        schemaFacts = batch.schemaFacts
        usesChangeKey = batch.usesChangeKey
        leaseIDs = batch.leaseIDs
        messageRowID = batch.messageRowID
        sessionRowID = batch.sessionRowID; activity = batch.activity
        schema = batch.schema; identity = batch.identity
        if batch.fullReconcile { reconciledAt = batch.now; reconcileOwed = false }
        else if sourceGeneration != batch.sourceGeneration { reconcileOwed = true }
        sourceGeneration = batch.sourceGeneration
    }

    public static func sqlList(_ ids: Set<String>) -> String {
        ids.sorted().map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" }.joined(separator: ",")
    }
}
