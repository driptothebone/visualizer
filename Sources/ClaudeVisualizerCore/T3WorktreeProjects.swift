import Foundation

/// #176: the worktree folders T3 Code records for its threads, and the
/// project each belongs to, from `~/.t3/userdata/statev2.sqlite` on this
/// machine (the same file `T3ThreadTitles` reads, on macOS and Linux).
///
/// Fields read, and nothing else:
/// - `orchestration_v2_projection_threads.payload_json` → `$.worktreePath`
///   (the folder T3 Code created for the thread) and `project_id`;
/// - `projection_projects.workspace_root` of that project (its checkout);
/// - #195, for T3 Code's checkpoint refs, of each of those threads: its
///   `thread_id`; the `ordinal` of each of its runs
///   (`orchestration_v2_projection_runs` through T3's unique thread and
///   ordinal index); its root checkpoint scope
///   (`orchestration_v2_projection_checkpoint_scopes` through T3's thread
///   index: `scope_id`, `kind`, `run_id`, and `$.cwd` and `$.repositoryPath`
///   of `payload_json`) and of it, the checkpoint of the run it was last
///   written for (`orchestration_v2_projection_checkpoints` through T3's
///   unique scope and ordinal index: `run_id`, `ordinal_within_scope`,
///   `app_run_ordinal`, `status`). A database without those tables, columns
///   or indexes only lacks that evidence.
///
/// Read like `T3ThreadTitles`: read-only, no sidecars created, immutable only
/// without a WAL or journal and with the file generation bracketing the read.
/// The statement is pinned to T3's own worktree-path index with `INDEXED BY`;
/// a T3 database without it (another T3 layout) fails to prepare and is
/// "not available", never scanned. Thread titles, ids and paths stay in
/// memory: callers only ever learn the checkout folder, which they resolve
/// through Git themselves.
///
/// Read at most once per `refreshInterval` (monotonic clock), and only when
/// asked. A missing database is `absent`; a locked or unreadable one is
/// `unreadable` (the last good read is kept), both quiet.
public final class T3WorktreeProjects: @unchecked Sendable {
    public enum Availability: Equatable, Sendable {
        /// No T3 Code database on this machine: nothing can be named.
        case absent
        /// There is one, but it could not be read safely (locked, another
        /// layout, unreadable) and there is no earlier good read.
        case unreadable
        case read
    }

    public struct Record: Equatable, Sendable {
        /// Distinct T3 projects that name this folder (more than one: a reused path).
        public let projects: Int
        /// The project's checkout folder, when exactly one project names it.
        public let checkout: String?
        /// #195: every thread naming this folder, for `T3WorktreeEvidence`'s
        /// checkpoint refs; nil when T3 Code's database does not say (another
        /// layout). In memory only.
        public var threads: [Thread]? = nil
    }

    /// #195: what T3 Code records of one thread naming a folder.
    public struct Thread: Hashable, Comparable, Sendable {
        public let id: String
        /// Its runs' ordinals (a ref's `<n>`), at most `maximumRuns`; -1 for
        /// one that is not a whole number.
        public let runs: [Int]
        /// More runs than `maximumRuns`: not proven.
        public let overCap: Bool
        /// Its root scope (`root_run`, with a run, no `$.repositoryPath`)
        /// when it has exactly one and that one is in exactly this folder;
        /// otherwise nil.
        public let root: Root?

        public static func < (a: Thread, b: Thread) -> Bool { a.id < b.id }
    }

    /// #195: a thread's root checkpoint scope and the ordinal of the ready
    /// checkpoint of the run it was last written for (nil: none).
    public struct Root: Hashable, Sendable {
        public let scope: String
        public let ordinal: Int?
    }

    public static let maximumRuns = 4096

    public struct Snapshot: Equatable, Sendable {
        public let availability: Availability
        let records: [String: Record]
        /// Which read this is (answers derived from it may be kept until the next).
        let readID: Int

        public static let absent = Snapshot(availability: .absent, records: [:], readID: 0)

        public func record(forFolder raw: String) -> Record? {
            records[T3WorktreeProjects.key(raw)]
        }

        /// Base names (as the ledger labels folders) of every named folder.
        public var folderLabels: Set<String> {
            Set(records.keys.compactMap(PathFormatting.projectLabel(fromWorkingDirectory:)))
        }
    }

    public static let refreshInterval: TimeInterval = 10 * 60

    let databaseURL: URL
    private let lock = NSLock()
    private var cached: Snapshot?
    private var readAt: TimeInterval?
    private var reads = 0
    private var links: T3SessionLinks?
    /// Monotonic seconds (test seam).
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    public init(home: URL) {
        databaseURL = home.appendingPathComponent(".t3/userdata/statev2.sqlite")
    }

    /// #195: T3 Code's session links, from the same database and on the same clock.
    public var sessionLinks: T3SessionLinks {
        lock.lock(); defer { lock.unlock() }
        if let links { return links }
        let made = T3SessionLinks(databaseURL: databaseURL, clock: { [weak self] in
            self?.clock() ?? ProcessInfo.processInfo.systemUptime
        })
        links = made
        return made
    }

    /// Database reads attempted (tests).
    var readCount: Int { lock.lock(); defer { lock.unlock() }; return reads }

    /// The current records: the cached read, refreshed when it is older than
    /// `refreshInterval`.
    public func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        if let cached, let readAt, now - readAt < Self.refreshInterval { return cached }
        readAt = now
        let generation = T3ThreadTitles.Generation(databaseURL.path)
        guard generation.hasSource else { cached = .absent; return .absent }
        reads += 1
        if let records = read(startingAt: generation) {
            cached = Snapshot(availability: .read, records: records, readID: reads)
        } else if cached?.availability != .read {
            cached = Snapshot(availability: .unreadable, records: [:], readID: reads)
        }
        return cached!
    }

    /// Exact path, without a trailing slash. No case folding, no symlinks,
    /// no `..`: only the very folder T3 recorded matches.
    static func key(_ raw: String) -> String {
        var path = raw
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private struct Row: Decodable {
        let worktree: String
        let projects: Int
        let checkout: String?
        let threads: String?
    }

    private struct ThreadRow: Decodable {
        let thread: String
        let runs: [Int]
        let roots: [RootRow]
    }

    private struct RootRow: Decodable {
        let scope: String
        let here: Int
        let ordinal: Int?
    }

    /// With the threads' runs and checkpoints when T3 has them; otherwise without.
    private func read(startingAt before: T3ThreadTitles.Generation) -> [String: Record]? {
        read(Self.queryWithEvidence, startingAt: before) ?? read(Self.query, startingAt: before)
    }

    /// One thread's row: nil (not known) unless it decodes whole.
    private static func thread(_ row: ThreadRow?) -> Thread? {
        guard let row, !row.thread.isEmpty else { return nil }
        let root = row.roots.count == 1 && row.roots[0].here == 1 && !row.roots[0].scope.isEmpty
            ? Root(scope: row.roots[0].scope, ordinal: row.roots[0].ordinal) : nil
        return Thread(id: row.thread, runs: Array(row.runs.prefix(maximumRuns)), overCap: row.runs.count > maximumRuns, root: root)
    }

    private func read(_ sql: String, startingAt before: T3ThreadTitles.Generation) -> [String: Record]? {
        Self.bracketedRead(databaseURL, sql: sql, startingAt: before) { json in
            guard let rows = try? JSONDecoder().decode([Row].self, from: Data(json.utf8)) else { return nil }
            var records: [String: Record] = [:]
            for row in rows where row.worktree.hasPrefix("/") && !row.worktree.hasPrefix("//") {
                let key = Self.key(row.worktree)
                // Every thread naming the folder, or nil: one that is not known
                // leaves the whole folder unknown.
                let rows = row.threads.flatMap { try? JSONDecoder().decode([ThreadRow?].self, from: Data($0.utf8)) }
                let decoded = rows?.map(Self.thread)
                let threads = decoded.flatMap { $0.contains(nil) ? nil : $0.compactMap { $0 } }
                // Two spellings of one folder (a trailing slash): their projects add up.
                if let known = records[key] {
                    let same = known.projects == 1 && row.projects == 1 && known.checkout == row.checkout && row.checkout != nil
                    let both = known.threads.flatMap { first in threads.map { Array(Set(first + $0)).sorted() } }
                    records[key] = Record(projects: same ? 1 : 2, checkout: same ? known.checkout : nil, threads: both)
                } else {
                    records[key] = Record(projects: row.projects, checkout: row.projects == 1 ? row.checkout : nil,
                                          threads: threads?.sorted())
                }
            }
            return records
        }
    }

    /// One read of `sql` (no parameters), bracketed like `T3ThreadTitles`:
    /// read-only, no sidecars created, immutable only without a WAL or
    /// journal and with the file generation unchanged around it; otherwise an
    /// ordinary read whose database and WAL must still be the same files
    /// afterwards. nil when the read, or `decode`, fails.
    static func bracketedRead<T>(_ databaseURL: URL, sql: String, startingAt before: T3ThreadTitles.Generation,
                                 decode: (String) -> T?) -> T? {
        typealias Generation = T3ThreadTitles.Generation
        let path = databaseURL.path
        guard case .regular = before.database else { return nil }
        func run(immutable: Bool) -> T? {
            guard let json = ReadOnlySQLiteQuery.queryWithoutCreatingSidecars(
                databaseURL: databaseURL, sql: sql, parameterBatches: [[]], immutable: immutable),
                  let first = json.first else { return nil }
            return decode(first)
        }
        var lockedStart = before
        if before.permitsImmutableRead {
            let result = run(immutable: true)
            lockedStart = Generation(path)
            if let result, lockedStart == before, T3ThreadTitles.FileState(path) == before.database { return result }
        }
        guard let result = run(immutable: false) else { return nil }
        let after = Generation(path)
        guard lockedStart.database.sameFile(as: after.database), lockedStart.wal.sameFile(as: after.wal) else { return nil }
        return result
    }

    /// One row per recorded worktree folder: how many distinct projects name
    /// it and, when exactly one does, that project's checkout folder. Every
    /// thread counts, archived or deleted too: its record of the folder and
    /// the project stays true. Distinct projects are counted by id, so two
    /// projects with one checkout still count as a reused path.
    static let query = makeQuery(evidence: false)

    /// #195: the same, with what T3 Code records of each thread naming the
    /// folder: its id, its runs' ordinals (through T3's unique thread and
    /// ordinal index, at most `maximumRuns` + 1) and its root scopes
    /// (`root_run`, at most two, through T3's thread index): each one's id,
    /// whether it is in exactly that folder with a run and no
    /// `$.repositoryPath`, and the ordinal of the ready checkpoint of the
    /// very run it was last written for (`run_id` the scope's, ordinal within
    /// the scope that run's app ordinal; through T3's unique scope and
    /// ordinal index).
    static let queryWithEvidence = makeQuery(evidence: true)

    private static func makeQuery(evidence: Bool) -> String {
        let worktree = "CASE WHEN json_valid(th.payload_json) THEN json_extract(th.payload_json, '$.worktreePath') END"
        // Subtypes do not cross a subquery: each JSON value is re-read with json().
        let threadRow = evidence ? """
            CASE WHEN typeof(th.thread_id) = 'text' THEN json_object(
                'thread', th.thread_id,
                'runs', json((SELECT json_group_array(CASE WHEN typeof(o.ordinal) = 'integer' AND o.ordinal >= 0
                                                           THEN o.ordinal ELSE -1 END)
                              FROM (SELECT r.ordinal AS ordinal FROM orchestration_v2_projection_runs r
                                      INDEXED BY orchestration_v2_projection_runs_thread_ordinal_idx
                                    WHERE r.thread_id = th.thread_id
                                    ORDER BY r.ordinal LIMIT \(maximumRuns + 1)) o)),
                'roots', json((SELECT json_group_array(json_object('scope', c.scope_id, 'here', c.here, 'ordinal', c.ordinal))
                               FROM (SELECT CASE WHEN typeof(s.scope_id) = 'text' THEN s.scope_id ELSE '' END AS scope_id,
                                            coalesce(typeof(s.run_id) = 'text' AND json_valid(s.payload_json)
                                                     AND json_type(s.payload_json, '$.cwd') = 'text'
                                                     AND json_type(s.payload_json, '$.repositoryPath') IS NULL
                                                     AND rtrim(json_extract(s.payload_json, '$.cwd'), '/') = rtrim(\(worktree), '/'), 0) AS here,
                                            (SELECT k.ordinal_within_scope
                                             FROM orchestration_v2_projection_checkpoints k
                                               INDEXED BY orchestration_v2_projection_checkpoints_scope_ordinal_idx
                                             WHERE k.scope_id = s.scope_id AND k.run_id = s.run_id AND k.status = 'ready'
                                               AND typeof(k.ordinal_within_scope) = 'integer' AND k.ordinal_within_scope >= 0
                                               AND k.app_run_ordinal = k.ordinal_within_scope
                                             ORDER BY k.ordinal_within_scope DESC LIMIT 1) AS ordinal
                                     FROM orchestration_v2_projection_checkpoint_scopes s
                                       INDEXED BY orchestration_v2_projection_checkpoint_scopes_thread_idx
                                     WHERE s.thread_id = th.thread_id AND s.kind = 'root_run'
                                     LIMIT 2) c))
            ) END
            """ : "NULL"
        return """
        SELECT t.worktree AS worktree,
               COUNT(DISTINCT t.project_id) AS projects,
               CASE WHEN COUNT(DISTINCT t.project_id) = 1 AND COUNT(p.project_id) = COUNT(*)
                    THEN MIN(CASE WHEN typeof(p.workspace_root) = 'text' THEN p.workspace_root END) END AS checkout,
               \(evidence ? "json_group_array(json(t.thread))" : "NULL") AS threads
        FROM (
            SELECT \(worktree) AS worktree,
                   \(threadRow) AS thread,
                   th.project_id AS project_id
            FROM orchestration_v2_projection_threads th INDEXED BY orchestration_v2_projection_threads_worktree_path_idx
            WHERE (\(worktree)) IS NOT NULL
        ) t
        LEFT JOIN projection_projects p ON p.project_id = t.project_id
        WHERE typeof(t.worktree) = 'text' AND typeof(t.project_id) = 'text'
        GROUP BY t.worktree
        """
    }
}
