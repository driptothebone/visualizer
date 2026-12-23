import Foundation
import SQLite3

/// Project attribution for historical and new T3 Antigravity calls. The
/// conversation UUID identifies a call's session, never a folder or a title.
/// T3's provider session records the actual working directory. Only the
/// repository name established by Git leaves this reader.
final class T3AntigravityProjects {
    private struct Link: Decodable {
        let conversation: String
        let thread: String
        let folder: String
    }

    // Use T3's partial index expression verbatim. A missing index or column
    // leaves usage unassigned. Count links before accepting a directory, so
    // a second link with a missing provider session cannot make one unique.
    static let query = """
        WITH links AS (
            SELECT CASE WHEN json_valid(p.payload_json) THEN json_extract(p.payload_json, '$.nativeThreadRef.nativeId') END AS conversation,
                   p.thread_id AS thread,
                   CASE WHEN json_valid(s.payload_json) AND json_valid(p.payload_json) THEN
                       CASE WHEN json_extract(p.payload_json, '$.nativeThreadRef.driver') = 'antigravity'
                                 AND json_extract(p.payload_json, '$.nativeThreadRef.strength') = 'strong'
                            THEN json_extract(s.payload_json, '$.cwd') END
                   END AS folder
            FROM orchestration_v2_projection_provider_threads p
              INDEXED BY orchestration_v2_projection_provider_threads_native_id_idx
            LEFT JOIN orchestration_v2_projection_provider_sessions s ON s.provider_session_id = p.provider_session_id
                AND s.thread_id = p.thread_id AND s.driver = p.driver AND s.provider_instance_id = p.provider_instance_id
            WHERE p.driver = 'antigravity' AND p.owner_node_id IS NULL
              AND (CASE WHEN json_valid(p.payload_json) THEN json_extract(p.payload_json, '$.nativeThreadRef.nativeId') END) IS NOT NULL
        )
        SELECT conversation, min(thread) AS thread, min(folder) AS folder FROM links
        GROUP BY conversation COLLATE BINARY
        HAVING typeof(conversation) = 'text' AND length(conversation) = 36
           AND count(thread) = count(*) AND count(DISTINCT thread COLLATE BINARY) = 1
           AND count(folder) = count(*) AND count(DISTINCT folder COLLATE BINARY) = 1
           AND typeof(min(folder)) = 'text' AND length(min(folder)) BETWEEN 1 AND 1024
        """

    private static func read(home: URL) -> [String: Link] {
        let file = home.appendingPathComponent(".t3/userdata/statev2.sqlite")
        let before = T3ThreadTitles.Generation(file.path)
        guard before.hasSource else { return [:] }
        return T3WorktreeProjects.bracketedRead(file, sql: query, startingAt: before) { json in
            guard let links = try? JSONDecoder().decode([Link].self, from: Data(json.utf8)) else { return nil }
            var unique: [String: Link] = [:]
            for link in links where UUID(uuidString: link.conversation) != nil && !link.thread.isEmpty {
                guard link.folder.hasPrefix("/"), !link.folder.hasPrefix("//"), link.folder.utf8.count <= 1024,
                      !link.folder.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { continue }
                unique[link.conversation] = link
            }
            return unique
        } ?? [:]
    }

    private var links: [String: Link]?
    private var checked = Set<String>()
    private var refreshAt: TimeInterval = 0
    private var after: Int64 = 0
    private var more = true
    private let clock: () -> TimeInterval
    private let resolver: UsageProjectResolver
    private let pageSize: Int
    init(resolver: UsageProjectResolver = .shared, pageSize: Int = 512,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.resolver = resolver
        self.pageSize = max(1, pageSize)
        self.clock = clock
    }

    private struct Candidate {
        let id: Int64
        let conversation: String
        let at: Int64
        let missing: Bool
    }

    /// The installation/source index ends with the row id. Even a ledger
    /// with millions of calls visits at most one page in a polling round.
    static let candidates = """
        SELECT fact_id, child_session_id, source_at_ms, project_id IS NULL
        FROM usage_fact INDEXED BY usage_fact_installation
        WHERE installation_id = ? AND measurement_source = ? AND fact_id > ?
          AND harness = 'antigravity' AND source_event_id NOT LIKE 'peer-%'
        ORDER BY fact_id LIMIT ?
        """

    /// On the serial ingestion lane. A caught-up poll does no SQL. Revisit
    /// unanswered links periodically, including calls whose files are gone.
    func fill(home: URL, store: UsageLedgerStore, installation: String, newFacts: Bool,
              isCancelled: () -> Bool) throws -> Int {
        let now = clock()
        if now >= refreshAt {
            refreshAt = now + T3WorktreeProjects.refreshInterval
            links = nil
            checked.removeAll(keepingCapacity: true)
            after = 0
            more = true
        }
        guard !isCancelled(), more || newFacts else { return 0 }
        let rows = try store.withStatement(Self.candidates) { statement in
            try store.bind(statement, 1, installation)
            try store.bind(statement, 2, AntigravityRoots.t3MeasurementSource)
            try store.bindInt64(statement, 3, after)
            try store.bindInt64(statement, 4, Int64(pageSize))
            var result: [Candidate] = []
            while try store.stepRow(statement) {
                guard let id = store.columnInt64(statement, 0) else { continue }
                result.append(Candidate(id: id, conversation: store.columnText(statement, 1) ?? "",
                                        at: store.columnInt64(statement, 2) ?? 0, missing: store.columnInt64(statement, 3) == 1))
            }
            return result
        }
        var grouped: [String: [Candidate]] = [:]
        for row in rows where row.missing && row.at > 0 { grouped[row.conversation, default: []].append(row) }
        // A new conversation can start between snapshots. Refresh on its
        // first call, without re-reading T3 on every call in that session.
        if !grouped.isEmpty, links == nil || (newFacts && grouped.keys.contains {
            links?[$0] == nil && !checked.contains($0)
        }) {
            links = Self.read(home: home)
        }
        checked.formUnion(grouped.keys)
        var moves: [(Candidate, String)] = []
        // Walk Git before acquiring the ledger write lock.
        for (conversation, group) in grouped {
            guard !isCancelled() else { return 0 }
            guard let link = links?[conversation], let at = group.map(\.at).min() else { continue }
            let name: String
            if let repository = resolver.durableProjectID(forWorkingDirectory: link.folder, seenAt: at) {
                name = repository
            } else {
                guard case let .repository(repository) = resolver.t3WorktreeAnswer(
                    forGoneDirectory: link.folder, in: resolver.t3Snapshot(), durable: true, thread: link.thread
                ) else { continue }
                if let saved = resolver.recordedRepository(forFolder: link.folder),
                   saved.lowercased() != repository.lowercased() { continue }
                name = repository
            }
            for row in group { moves.append((row, name)) }
        }
        guard !isCancelled() else { return 0 }
        var changed = 0
        if !moves.isEmpty {
            try store.inTransaction {
                try store.withStatement("""
                    UPDATE usage_fact SET project_id = ? WHERE fact_id = ? AND project_id IS NULL
                      AND installation_id = ? AND measurement_source = ? AND child_session_id = ?
                      AND source_at_ms = ? AND source_event_id NOT LIKE 'peer-%'
                    """) { statement in
                    for (row, name) in moves {
                        sqlite3_reset(statement)
                        try store.bind(statement, 1, name)
                        try store.bindInt64(statement, 2, row.id)
                        try store.bind(statement, 3, installation)
                        try store.bind(statement, 4, AntigravityRoots.t3MeasurementSource)
                        try store.bind(statement, 5, row.conversation)
                        try store.bindInt64(statement, 6, row.at)
                        try store.stepToCompletion(statement)
                        changed += Int(sqlite3_changes(sqlite3_db_handle(statement)))
                    }
                }
                if changed > 0 { try store.reconcileProjectNames() }
            }
        }
        if store.isAutocommitting {
            after = rows.last?.id ?? after
            more = rows.count == pageSize
        }
        return changed
    }
}
