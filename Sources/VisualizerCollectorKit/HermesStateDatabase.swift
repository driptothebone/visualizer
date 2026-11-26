import ClaudeVisualizerCore
import Foundation

/// The read of one Hermes `state.db`, on one read-only connection.
///
/// The statements are the Mac scanner's (`HermesProviderScanService`, which
/// keeps them private to the app and runs them through `/usr/bin/sqlite3
/// -json`); their column names are what `HermesSessionRules` decodes. Keep the
/// two copies in step. Every statement is a bounded SELECT: no transcript
/// body is read beyond the 256-byte prefix the turn-start rule needs.
enum HermesStateDatabase {
    /// The Mac's per-read session bound.
    static let maximumRecords = 4096

    /// The profile's session records, with ancestors, delegated descendants,
    /// turn leases and the surfaced sessions' detail. Nil when the metadata
    /// read fails (the profile is then unknown); a failed detail read only
    /// costs its enrichment.
    static func records(_ connection: CollectorSQLite.Connection,
                        profileName: String) -> [HermesSessionRules.SessionRecord]? {
        guard let data = connection.json(sessionMetadataQuery),
              let decoded = HermesSessionRules.decodeSQLiteSessionRows(data, fallbackProfileName: profileName),
              decoded.count <= maximumRecords else { return nil }

        let known = Set(decoded.map(\.id))
        let missing = Set(decoded.compactMap(\.parentSessionID)).subtracting(known)
        var complete = decoded
        if !missing.isEmpty {
            let sql = ancestorMetadataPrefix.replacingOccurrences(of: "{{PARENT_IDS}}", with: quoted(missing))
                + "\n" + sessionMetadataSelection
                + " WHERE s.id IN (SELECT id FROM ancestors) LIMIT 4097;"
            guard let data = connection.json(sql),
                  let ancestors = HermesSessionRules.decodeSQLiteSessionRows(data, fallbackProfileName: profileName),
                  ancestors.count <= maximumRecords else { return nil }
            complete.append(contentsOf: ancestors.filter { !known.contains($0.id) })
            guard complete.count <= maximumRecords else { return nil }
        }
        let humanIDs = Set(complete.filter {
            !$0.countsAsDelegation && $0.source != "subagent" && $0.endReason != "session_reset"
        }.map(\.id))
        if !humanIDs.isEmpty {
            let sql = """
            WITH RECURSIVE descendants(id) AS (
                SELECT id FROM sessions WHERE id IN (\(quoted(humanIDs)))
                UNION
                SELECT s.id FROM sessions s JOIN descendants d ON s.parent_session_id=d.id
                WHERE s.source='subagent' LIMIT 4097
            )
            """ + "\n" + sessionMetadataSelection + " WHERE s.id IN (SELECT id FROM descendants) LIMIT 4097;"
            if let data = connection.json(sql),
               let descendants = HermesSessionRules.decodeSQLiteSessionRows(data, fallbackProfileName: profileName),
               descendants.count <= maximumRecords {
                let known = Set(complete.map(\.id))
                complete.append(contentsOf: descendants.filter { !known.contains($0.id) })
            }
        }
        guard complete.count <= maximumRecords,
              let records = fillingTurnLeases(complete, connection: connection) else { return nil }

        var selected: Set<String> = []
        for group in HermesConversationRules.resolve(profileName: profileName, records: records) {
            selected.formUnion(HermesSessionRules.conversationRecords(
                selectedSessionID: group.current.id, sessions: records).map(\.id))
        }
        guard !selected.isEmpty else { return records }
        // Detail is an enrichment. A database without `session_model_usage.task`
        // fails the first statement at prepare time; it is retried without
        // the served-route column rather than losing the tool breakdown too.
        let ids = selected.sorted()
        func details(includeServedRoute: Bool) -> [String: HermesSessionRules.SessionDetail]? {
            connection.json(sessionDetailQuery(ids: ids, includeServedRoute: includeServedRoute))
                .flatMap(HermesSessionRules.decodeSQLiteSessionDetails)
        }
        guard let detail = details(includeServedRoute: true) ?? details(includeServedRoute: false) else { return records }
        return records.map { record in detail[record.id].map(record.mergingDetail) ?? record }
    }

    /// The profile's own (legacy) routing table, used only when the shared
    /// index is absent or unreadable.
    static func legacyRoutedSessionIDs(_ connection: CollectorSQLite.Connection) -> Set<String>? {
        connection.json(HermesSessionRules.routedSessionIDsQuery).flatMap(HermesSessionRules.routedSessionIDs(fromSQLiteJSON:))
    }

    /// Turn leases (stock Hermes' own "a turn is running" record). A missing
    /// table is an older Hermes; a table that exists but cannot be read makes
    /// the profile unreadable rather than trusting activity labels.
    static func fillingTurnLeases(_ records: [HermesSessionRules.SessionRecord],
                                  connection: CollectorSQLite.Connection) -> [HermesSessionRules.SessionRecord]? {
        guard let count = connection.integer(
            "SELECT COUNT(*) AS count FROM sqlite_master WHERE type='table' AND name='session_turn_leases';")
        else { return nil }
        guard count > 0 else { return records }
        struct Lease: Decodable { let conversationID: String; let acquiredAt: Double; let expiresAt: Double }
        guard let data = connection.json(
            "SELECT conversation_id AS conversationID, acquired_at AS acquiredAt, expires_at AS expiresAt FROM session_turn_leases ORDER BY conversation_id LIMIT 4097;"),
              let leases = try? JSONDecoder().decode([Lease].self, from: data), leases.count <= maximumRecords,
              Set(leases.map(\.conversationID)).count == leases.count,
              leases.allSatisfy({ $0.acquiredAt.isFinite && $0.expiresAt.isFinite && $0.expiresAt > $0.acquiredAt })
        else { return nil }
        let byLeaseID = Dictionary(uniqueKeysWithValues: leases.map { ($0.conversationID, $0) })
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return records.map { original in
            var record = original
            var ancestor = original
            var visited: Set<String> = [original.id]
            // Stock Hermes walks compression parents only and stops at
            // parent-bound branch/delegate/reset markers or tool children.
            for _ in 0..<128 {
                guard !ancestor.isTurnLeaseBoundary,
                      let parentID = ancestor.parentSessionID,
                      let parent = byID[parentID], parent.endReason == "compression",
                      HermesSessionRules.isSubagentSource(ancestor.source) == HermesSessionRules.isSubagentSource(parent.source),
                      visited.insert(parentID).inserted else { break }
                ancestor = parent
            }
            let lease = byLeaseID[ancestor.id]
            record.turnLeaseObserved = true
            record.turnLeaseAcquiredAt = lease.map { Date(timeIntervalSince1970: $0.acquiredAt) }
            record.turnLeaseExpiresAt = lease.map { Date(timeIntervalSince1970: $0.expiresAt) }
            return record
        }
    }

    private static func quoted(_ ids: Set<String>) -> String {
        ids.sorted().map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" }.joined(separator: ",")
    }

    // MARK: - Statements (the Mac scanner's, verbatim)

    /// UNION deduplicates IDs (including cycles); the recursive term has a
    /// hard row budget.
    static let ancestorMetadataPrefix = """
    WITH RECURSIVE ancestors(id) AS (
        SELECT id FROM sessions WHERE id IN ({{PARENT_IDS}})
        UNION
        SELECT s.parent_session_id FROM sessions s JOIN ancestors a ON s.id=a.id
         WHERE s.parent_session_id IS NOT NULL LIMIT 4097
    )
    """

    static let sessionMetadataSelection = """
    SELECT s.id AS id,
           s.profile_name AS profileName,
           s.title AS title,
           s.source AS source,
           s.started_at AS startedAt,
           s.ended_at AS endedAt,
           s.end_reason AS endReason,
           s.last_activity_at AS lastActivityAt,
           s.model AS model,
           s.model_config AS modelConfig,
           s.billing_provider AS billingProvider,
           s.billing_base_url AS billingBaseURL,
           s.billing_mode AS billingMode,
           s.api_call_count AS apiCallCount,
           s.tool_call_count AS toolCallCount,
           s.input_tokens AS inputTokens,
           s.output_tokens AS outputTokens,
           s.cache_read_tokens AS cacheReadTokens,
           s.cache_write_tokens AS cacheWriteTokens,
           s.estimated_cost_usd AS estimatedCostUSD,
           s.last_activity_description AS activityDescription,
           s.parent_session_id AS parentSessionID,
           s.reasoning_tokens AS reasoningTokens,
           (SELECT COUNT(*) FROM messages m WHERE m.session_id=s.id) AS messageCount,
           routing.contextWindowUsed AS contextWindowUsed
      FROM sessions s
      LEFT JOIN (
          SELECT json_extract(gr.entry_json, '$.session_id') AS sessionID,
                 MAX(CAST(json_extract(gr.entry_json, '$.last_prompt_tokens') AS INTEGER)) AS contextWindowUsed
            FROM gateway_routing gr
           WHERE json_valid(gr.entry_json)
           GROUP BY json_extract(gr.entry_json, '$.session_id')
      ) routing ON routing.sessionID=s.id
    """

    static let sessionMetadataQuery = sessionMetadataSelection + """
     WHERE s.id IN (
         SELECT id FROM (SELECT id FROM sessions WHERE archived=0 AND ended_at IS NULL LIMIT 4097)
         UNION
         SELECT id FROM (SELECT id FROM sessions WHERE archived=0 AND ended_at IS NOT NULL
                        ORDER BY COALESCE(last_activity_at, ended_at, started_at) DESC LIMIT 100)
     )
     ORDER BY COALESCE(s.last_activity_at, s.ended_at, s.started_at) DESC
     LIMIT 4097;
    """

    /// The message-derived columns, for the surfaced sessions only.
    /// `servedRouteJSON` is the newest main-loop (`task = ''`)
    /// `session_model_usage` row: the route the latest call actually took.
    static func sessionDetailQuery(ids: [String], includeServedRoute: Bool) -> String {
        let list = ids.map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" }.joined(separator: ",")
        let servedRoute = includeServedRoute ? """
               printf('%s', COALESCE((
                   SELECT json_object(
                       'provider', u.billing_provider,
                       'baseURL', u.billing_base_url,
                       'model', u.model,
                       'billingMode', u.billing_mode
                   )
                     FROM session_model_usage u
                    WHERE u.session_id=s.id
                      AND u.task=''
                    ORDER BY u.last_seen DESC
                    LIMIT 1
               ), '')) AS servedRouteJSON,

        """ : ""
        return """
        SELECT s.id AS id,
        \(servedRoute)       (SELECT COUNT(*)
                  FROM messages cm
                 WHERE cm.session_id=s.id
                   AND cm.role='user'
                   AND cm.content LIKE '[CONTEXT COMPACTION%') AS compactionCount,
               printf('%s', COALESCE((
                   SELECT json_group_object(tool_name, call_count)
                     FROM (
                         SELECT m.tool_name AS tool_name, COUNT(*) AS call_count
                           FROM messages m
                          WHERE m.session_id=s.id
                            AND m.role='tool'
                            AND m.tool_name IS NOT NULL
                            AND m.tool_name != ''
                            AND COALESCE(m.compacted, 0)=0
                            AND COALESCE(m.active, 0)=1
                          GROUP BY m.tool_name
                     )
               ), '{}')) AS toolCountsJSON,
               printf('%s', COALESCE((
                   SELECT json_group_array(json_object(
                       'timestamp', timestamp,
                       'content', content,
                       'displayKind', display_kind
                   ))
                     FROM (
                         SELECT um.timestamp,
                                substr(um.content, 1, \(HermesSessionRules.turnCandidateContentPrefixBytes)) AS content,
                                um.display_kind
                           FROM messages um
                          WHERE um.session_id=s.id
                            AND um.role='user'
                            AND COALESCE(um.compacted, 0)=0
                            AND COALESCE(um.active, 0)=1
                          ORDER BY um.timestamp DESC
                          LIMIT 64
                     )
               ), '[]')) AS turnCandidatesJSON
          FROM sessions s
         WHERE s.id IN (\(list));
        """
    }
}
