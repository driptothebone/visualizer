import Foundation

/// #195: T3 Code's own link from a Claude Code or Codex session to the T3
/// thread that ran it, and that thread's worktree folder, from
/// `~/.t3/userdata/statev2.sqlite` on this machine (the file
/// `T3WorktreeProjects` and `T3ThreadTitles` read).
///
/// Fields read, and nothing else:
/// - `orchestration_v2_projection_provider_threads`: `driver`, `owner_node_id`,
///   `thread_id` and, in `payload_json`, `$.nativeThreadRef` (`driver`,
///   `nativeId`, `strength`), matched as `T3ThreadTitles` does: a strong
///   reference whose driver is the row's own (`claudeAgent` for Claude Code,
///   `codex` for Codex), on a provider thread with no owner node
///   (`owner_node_id` is null; T3 Code sets it on a provider thread a
///   sub-agent node owns);
/// - `orchestration_v2_projection_threads.payload_json` → `$.worktreePath`
///   of the linked thread. Every thread counts, archived or deleted too;
/// - `orchestration_v2_projection_checkpoint_scopes.payload_json` → `$.cwd`
///   of that thread's checkpoint scopes, through T3's thread index: whether
///   they name exactly one folder. A T3 database without that table, index
///   or column only lacks this evidence (`scopesRead` is false).
///
/// Read like `T3WorktreeProjects` (`bracketedRead`). The statement is pinned
/// to T3's own provider-thread owner index with `INDEXED BY` and reaches each
/// thread by its primary key; a T3 database without that index or those
/// columns (another T3 layout) fails to prepare and is "not available",
/// never scanned. Every linked session is returned, with or without a folder:
/// a session's own link decides before its parent's. Session ids and folders stay in memory: callers
/// learn whether one thread links a session, and that thread's folder, which
/// they check against T3 Code's worktree records and Git themselves.
///
/// Read at most once per `T3WorktreeProjects.refreshInterval` (monotonic
/// clock), and only when asked. A missing database is `absent`; a locked or
/// unreadable one is `unreadable` (the last good read is kept), both quiet.
public final class T3SessionLinks: @unchecked Sendable {
    public struct Link: Equatable, Sendable {
        /// Distinct T3 threads with a strong link to this exact session.
        public let threads: Int
        /// The worktree folder the one linked thread names, when exactly one
        /// thread is linked and it names one.
        public let worktree: String?
        /// #195: the one folder all of that thread's checkpoint scopes name,
        /// when they name exactly one.
        public var scopeFolder: String? = nil
    }

    public struct Snapshot: Equatable, Sendable {
        public let availability: T3WorktreeProjects.Availability
        let links: [String: Link]
        /// Whether the checkpoint scopes could be read with the links.
        public var scopesRead = false

        public static let absent = Snapshot(availability: .absent, links: [:])

        /// The link of one session of one tool (`claudeCode` or `codexCLI`,
        /// the ledger's harness), by its exact id. Another tool's identical
        /// id is another session.
        public func link(harness: String, sessionID: String) -> Link? {
            links[harness + "\u{1F}" + sessionID]
        }
    }

    private let databaseURL: URL
    private let clock: () -> TimeInterval
    private let lock = NSLock()
    private var cached: Snapshot?
    private var readAt: TimeInterval?
    private var reads = 0

    init(databaseURL: URL, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.databaseURL = databaseURL
        self.clock = clock
    }

    public convenience init(home: URL) {
        self.init(databaseURL: home.appendingPathComponent(".t3/userdata/statev2.sqlite"))
    }

    /// Database reads attempted (tests).
    var readCount: Int { lock.lock(); defer { lock.unlock() }; return reads }

    /// The current links: the cached read, refreshed when it is older than
    /// `T3WorktreeProjects.refreshInterval`.
    public func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        if let cached, let readAt, now - readAt < T3WorktreeProjects.refreshInterval { return cached }
        readAt = now
        let generation = T3ThreadTitles.Generation(databaseURL.path)
        guard generation.hasSource else { cached = .absent; return .absent }
        reads += 1
        if let links = read(startingAt: generation) {
            cached = Snapshot(availability: .read, links: links.links, scopesRead: links.scopes)
        } else if cached?.availability != .read {
            cached = Snapshot(availability: .unreadable, links: [:])
        }
        return cached!
    }

    private struct Row: Decodable {
        let harness: String
        let sessionID: String
        let threads: Int
        let worktree: String?
        let scopeFolder: String?
    }

    /// With the checkpoint scopes when T3 has them; otherwise the links alone.
    private func read(startingAt before: T3ThreadTitles.Generation) -> (links: [String: Link], scopes: Bool)? {
        func run(_ sql: String) -> [String: Link]? {
            T3WorktreeProjects.bracketedRead(databaseURL, sql: sql, startingAt: before) { json in
                guard let rows = try? JSONDecoder().decode([Row].self, from: Data(json.utf8)) else { return nil }
                var links: [String: Link] = [:]
                for row in rows where row.harness == "claudeCode" || row.harness == "codexCLI" {
                    func path(_ raw: String?) -> String? { raw.flatMap { $0.hasPrefix("/") && !$0.hasPrefix("//") ? $0 : nil } }
                    let folder = row.threads == 1 ? path(row.worktree) : nil
                    links[row.harness + "\u{1F}" + row.sessionID] = Link(threads: row.threads, worktree: folder,
                                                                         scopeFolder: row.threads == 1 ? path(row.scopeFolder) : nil)
                }
                return links
            }
        }
        if let links = run(Self.queryWithScopes) { return (links, true) }
        return run(Self.query).map { ($0, false) }
    }

    /// One row per linked session: the ledger harness, the exact native id,
    /// how many distinct threads link it and, when one does, that thread's
    /// worktree folder (null when it names none). Grouped by driver and id,
    /// byte for byte.
    static var query: String { linked }

    /// #195: the same, with the one folder the one linked thread's checkpoint
    /// scopes name (null when they name none or several), each thread's
    /// scopes reached through T3's thread index.
    static let queryWithScopes = """
        SELECT l.harness, l.sessionID, l.threads, l.worktree,
               CASE WHEN l.threads = 1 THEN (
                   SELECT CASE WHEN COUNT(DISTINCT c.cwd) = 1 THEN MIN(c.cwd) END
                   FROM (SELECT CASE WHEN json_valid(s.payload_json) AND json_type(s.payload_json, '$.cwd') = 'text'
                                     THEN json_extract(s.payload_json, '$.cwd') END AS cwd
                         FROM orchestration_v2_projection_checkpoint_scopes s
                           INDEXED BY orchestration_v2_projection_checkpoint_scopes_thread_idx
                         WHERE s.thread_id = l.threadID) c
                   WHERE c.cwd IS NOT NULL
               ) END AS scopeFolder
        FROM (\(linked)) l
        """

    static let linked = """
        SELECT CASE p.driver WHEN 'claudeAgent' THEN 'claudeCode' ELSE 'codexCLI' END AS harness,
               json_extract(p.payload_json, '$.nativeThreadRef.nativeId') AS sessionID,
               COUNT(DISTINCT t.thread_id) AS threads,
               MIN(t.thread_id) AS threadID,
               CASE WHEN COUNT(DISTINCT t.thread_id) = 1
                    THEN MIN(CASE WHEN json_valid(t.payload_json) AND json_type(t.payload_json, '$.worktreePath') = 'text'
                                  THEN json_extract(t.payload_json, '$.worktreePath') END) END AS worktree
        FROM orchestration_v2_projection_provider_threads p
          INDEXED BY orchestration_v2_projection_provider_threads_owner_idx
        JOIN orchestration_v2_projection_threads t ON t.thread_id = p.thread_id COLLATE BINARY
        WHERE p.owner_node_id IS NULL AND p.driver IN ('claudeAgent', 'codex')
          AND typeof(t.thread_id) = 'text'
          AND CASE WHEN json_valid(p.payload_json) THEN
              json_extract(p.payload_json, '$.nativeThreadRef.driver') = p.driver COLLATE BINARY
              AND json_extract(p.payload_json, '$.nativeThreadRef.strength') = 'strong'
              AND json_type(p.payload_json, '$.nativeThreadRef.nativeId') = 'text'
          ELSE 0 END
        GROUP BY p.driver COLLATE BINARY, json_extract(p.payload_json, '$.nativeThreadRef.nativeId') COLLATE BINARY
        """
}
