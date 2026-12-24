import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Optional labels from the T3 Code V2 database on the session's own machine.
/// T3 is not a provider: a match replaces only the detected CLI session's name.
public final class T3ThreadTitles: @unchecked Sendable {
    public struct SessionKey: Hashable, Sendable {
        public let provider: String
        public let sessionID: String

        public init?(provider: String, sessionID: String) {
            guard T3ThreadTitles.canName(provider: provider, sessionID: sessionID) else { return nil }
            self.provider = provider
            self.sessionID = sessionID
        }

        fileprivate var driver: String { provider == "claude" ? "claudeAgent" : provider }
    }

    public struct Snapshot: Sendable {
        fileprivate let titles: [SessionKey: String]
        /// Every requested ID T3 binds to a live thread, with or without an
        /// exact title (an ambiguous binding has none).
        fileprivate let matched: Set<SessionKey>
        fileprivate let openCodeBindings: Set<SessionKey>
        fileprivate let openCodeOrigins: Set<String>
        fileprivate let conversations: [SessionKey: String]
        fileprivate let settled: Set<SessionKey>

        /// #206: which T3 conversation a native ID belongs to: its thread, or
        /// for a thread T3 started as another thread's subagent, that
        /// thread's root. An opaque key for grouping only, never shown,
        /// stored or sent. nil when T3 does not know the ID or cannot say.
        public func conversation(provider: String, sessionID: String) -> String? {
            SessionKey(provider: provider, sessionID: sessionID).flatMap { conversations[$0] }
        }

        /// #206: whether T3 settled (or archived) everything a row shows.
        /// `runs` holds, per run folded into the row, the native IDs it is
        /// known by. A run T3 does not know, or one it has not settled, keeps
        /// the row.
        public func isSettled(provider: String, runs: [[String]]) -> Bool {
            !runs.isEmpty && runs.allSatisfy { ids in
                let known = ids.compactMap { SessionKey(provider: provider, sessionID: $0) }.filter(matched.contains)
                return !known.isEmpty && known.allSatisfy(settled.contains)
            }
        }

        public func title(provider: String, sessionID: String) -> String? {
            guard let key = SessionKey(provider: provider, sessionID: sessionID) else { return nil }
            return titles[key]
        }

        /// The title of a root that groups other runs of the same tool (#140:
        /// Codex rollouts in one T3 worktree). T3 keeps only a thread's
        /// current native ID, which can be a grouped run rather than the
        /// root. The root's own match decides when it has one. Otherwise the
        /// grouped runs T3 knows must all give the same exact title; an
        /// ambiguous run or two different titles give none.
        public func title(provider: String, sessionID: String, groupedSessionIDs: [String]) -> String? {
            guard let root = SessionKey(provider: provider, sessionID: sessionID) else { return nil }
            if matched.contains(root) { return titles[root] }
            var found: String?
            for id in groupedSessionIDs {
                guard let key = SessionKey(provider: provider, sessionID: id), matched.contains(key) else { continue }
                guard let title = titles[key], found == nil || found == title else { return nil }
                found = title
            }
            return found
        }

        public func hidesProviderTitle(provider: String, sessionID: String) -> Bool {
            guard provider == "opencode", let key = SessionKey(provider: provider, sessionID: sessionID) else { return false }
            return openCodeBindings.contains(key) || openCodeOrigins.contains(OpenCodeOrigins.marker(sessionID))
        }
    }

    private struct Row: Decodable {
        let provider: String
        let sessionID: String
        let titleHex: String?
        /// Only from `detailQuery` (nil on an older T3 layout). `earlier` is 1
        /// for a binding found through a run T3 has since replaced.
        let earlier: Int?
        let conversation: String?
        let settled: Int?

        var title: String? {
            guard let titleHex else { return nil }
            let hex = Array(titleHex.utf8)
            guard hex.count.isMultiple(of: 2) else { return nil }
            func digit(_ byte: UInt8) -> UInt8 { byte <= 57 ? byte - 48 : byte - 55 }
            // SQLite hex() emits only ASCII 0–9 and A–F. Decode strictly so a
            // malformed UTF-8 title cannot become a different visible label.
            let bytes = stride(from: 0, to: hex.count, by: 2).map { digit(hex[$0]) * 16 + digit(hex[$0 + 1]) }
            // #206: a title that is nothing but a hash, an ID or a dated or
            // worktree folder name is no name; the row takes its next one.
            // The text itself is never changed.
            guard let raw = String(bytes: bytes, encoding: .utf8),
                  !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  SessionFolderName.title(raw) != nil else { return nil }
            return raw
        }
    }

    // FileStamp, FileState and Generation are module-internal so the T3
    // Antigravity lifecycle reader (#11) brackets its reads the same way.
    struct FileStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    enum FileState: Equatable {
        case absent, unreadable, regular(FileStamp)

        init(_ path: String) {
            var info = stat()
            if lstat(path, &info) == 0 {
                self = info.st_mode & S_IFMT == S_IFREG ? .regular(FileStamp(info)) : .unreadable
            } else {
                self = errno == ENOENT ? .absent : .unreadable
            }
        }

        func sameFile(as other: Self) -> Bool {
            switch (self, other) {
            case let (.regular(lhs), .regular(rhs)): return lhs.device == rhs.device && lhs.inode == rhs.inode
            case (.absent, .absent): return true
            default: return false
            }
        }
    }

    struct Generation: Equatable {
        let database: FileState
        let wal: FileState
        let shm: Presence
        let journal: Presence

        enum Presence: Equatable {
            case absent, unreadable, present

            init(_ state: FileState) {
                switch state {
                case .absent: self = .absent
                case .unreadable: self = .unreadable
                case .regular: self = .present
                }
            }
        }

        init(_ path: String) {
            database = FileState(path)
            wal = FileState(path + "-wal")
            shm = Presence(FileState(path + "-shm"))
            journal = Presence(FileState(path + "-journal"))
        }

        var permitsImmutableRead: Bool {
            guard case .regular = database else { return false }
            return wal == .absent && journal == .absent && shm != .unreadable
        }

        var hasSource: Bool {
            database != .absent || wal != .absent || shm != .absent || journal != .absent
        }
    }

    // Retain proof even when T3 prunes a reference or Visualizer restarts.
    // The private local file carries only bounded digests, never titles or IDs.
    private struct OpenCodeOrigins: Codable, Equatable {
        static let limit = 8192
        static let byteLimit = 600_000
        var markers: Set<String> = []

        static func marker(_ nativeID: String) -> String {
            Data(SHA256.hash(data: Data("opencode:\(nativeID)".utf8))).base64EncodedString()
        }

        static func load(_ url: URL?) -> Self {
            guard let url,
                  let directory = try? SecureDirectory(url.deletingLastPathComponent()),
                  (try? directory.regular(url.lastPathComponent)) == true else { return Self() }
            let fd = openat(directory.descriptor, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return Self() }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                  info.st_nlink == 1, info.st_size <= byteLimit,
                  let bytes = try? handle.read(upToCount: byteLimit + 1), bytes.count <= byteLimit,
                  let origins = try? JSONDecoder().decode(Self.self, from: bytes),
                  origins.markers.count <= limit else { return Self() }
            return origins
        }
    }

    private let databaseURL: URL
    private let originFile: URL?
    private let originWriteLock = NSLock()
    private var originWritesClosed = false
    private let lock = NSLock()
    private var origins: OpenCodeOrigins?
    private var savedOrigins: OpenCodeOrigins?
    // Native and collector scans can visit providers separately. Keep the
    // latest requested set per provider so alternating calls still reuse it.
    private struct ProviderRead {
        let requested: Set<SessionKey>
        var generation: Generation?
        var titles: [SessionKey: String] = [:]
        var matched: Set<SessionKey> = []
        var openCodeBindings: Set<SessionKey> = []
        var conversations: [SessionKey: String] = [:]
        var settled: Set<SessionKey> = []
    }

    private var lastGood: [String: ProviderRead] = [:]
    private var reads = 0

    var queryCount: Int { lock.lock(); defer { lock.unlock() }; return reads }

    public init(home: URL, provenanceDirectory: URL? = nil) {
        databaseURL = home.appendingPathComponent(".t3/userdata/statev2.sqlite")
        originFile = provenanceDirectory?.appendingPathComponent("t3-opencode-origins.json")
    }

    public static func canName(provider: String, sessionID: String) -> Bool {
        switch provider {
        case "claude", "codex": return UUID(uuidString: sessionID) != nil
        case "opencode":
            let bytes = sessionID.utf8
            return (5...128).contains(bytes.count) && bytes.starts(with: "ses_".utf8)
                && bytes.dropFirst(4).allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
        default: return false
        }
    }

    public func snapshot(for sessions: Set<SessionKey>) -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        let generation = Generation(databaseURL.path)
        if origins == nil {
            let loaded = OpenCodeOrigins.load(originFile)
            origins = loaded
            savedOrigins = loaded
        }
        defer { saveOriginsIfNeeded() }

        let requested = Dictionary(grouping: sessions, by: \.provider).mapValues { Set($0) }
        let pending = requested.filter { provider, keys in
            // A reader asks for every run before grouping (#206) and for the
            // rows afterwards: the second set is part of the first.
            lastGood[provider]?.generation != generation || lastGood[provider]?.requested.isSuperset(of: keys) != true
        }
        if !pending.isEmpty {
            for provider in pending.keys { lastGood[provider]?.generation = nil }
            if generation.hasSource {
                reads += 1
                if let result = readProjection(for: pending.values.flatMap { $0 }, startingAt: generation) {
                    replaceReads(pending, with: result.rows, generation: result.generation)
                }
            }
        }

        var titles: [SessionKey: String] = [:]
        var matched: Set<SessionKey> = []
        var bindings: Set<SessionKey> = []
        var conversations: [SessionKey: String] = [:]
        var settled: Set<SessionKey> = []
        for (provider, keys) in requested {
            guard let cached = lastGood[provider] else { continue }
            for key in keys {
                titles[key] = cached.titles[key]
                conversations[key] = cached.conversations[key]
            }
            settled.formUnion(cached.settled.intersection(keys))
            matched.formUnion(cached.matched.intersection(keys))
            bindings.formUnion(cached.openCodeBindings.intersection(keys))
        }
        return Snapshot(titles: titles, matched: matched, openCodeBindings: bindings,
                        openCodeOrigins: origins?.markers ?? [], conversations: conversations, settled: settled)
    }

    /// #206: the T3 conversation of each session, by its ID. `sessions` maps
    /// an ID to every native ID that session is known by, itself included.
    public func conversations(provider: String, sessions: [String: [String]]) -> [String: String] {
        let keys = Set(sessions.values.joined().compactMap { SessionKey(provider: provider, sessionID: $0) })
        guard !keys.isEmpty else { return [:] }
        let snapshot = self.snapshot(for: keys)
        return sessions.compactMapValues { ids in
            ids.lazy.compactMap { snapshot.conversation(provider: provider, sessionID: $0) }.first
        }
    }

    /// #206: T3's title for each of a tool's sessions that has one.
    public func titles(provider: String, sessionIDs: [String]) -> [String: String] {
        let keys = Set(sessionIDs.compactMap { SessionKey(provider: provider, sessionID: $0) })
        guard !keys.isEmpty else { return [:] }
        let snapshot = self.snapshot(for: keys)
        return Dictionary(uniqueKeysWithValues: snapshot.titles.map { ($0.key.sessionID, $0.value) })
    }

    private func replaceReads(_ requested: [String: Set<SessionKey>], with rows: [Row], generation: Generation?) {
        var replacement = requested.mapValues { ProviderRead(requested: $0, generation: generation) }
        if let keys = requested["opencode"], let known = lastGood["opencode"]?.openCodeBindings {
            // Even if the durable digest file is full, retain proof for sessions
            // still in the roster after T3 prunes their reference.
            replacement["opencode"]?.openCodeBindings = known.intersection(keys)
        }
        // The ID T3 holds now decides; an earlier run's only fills the gap.
        for row in rows.sorted(by: { ($0.earlier ?? 0) < ($1.earlier ?? 0) }) {
            guard let key = SessionKey(provider: row.provider, sessionID: row.sessionID),
                  requested[row.provider]?.contains(key) == true,
                  replacement[row.provider]?.matched.contains(key) == false else { continue }
            replacement[row.provider]?.titles[key] = row.title
            replacement[row.provider]?.conversations[key] = row.conversation
            if row.settled == 1 { replacement[row.provider]?.settled.insert(key) }
            replacement[row.provider]?.matched.insert(key)
            if row.provider == "opencode" { replacement[row.provider]?.openCodeBindings.insert(key) }
        }
        for (provider, read) in replacement { lastGood[provider] = read }

        if let bindings = replacement["opencode"]?.openCodeBindings, var known = origins {
            let available = OpenCodeOrigins.limit - known.markers.count
            if available > 0 {
                let observed = Set(bindings.map { OpenCodeOrigins.marker($0.sessionID) })
                known.markers.formUnion(observed.subtracting(known.markers).sorted().prefix(available))
                origins = known
            }
        }
    }

    /// Before a collector gives up its data folder, finish any marker write
    /// and prevent later ones without waiting for the database read itself.
    public func closeProvenance() {
        originWriteLock.lock(); defer { originWriteLock.unlock() }
        originWritesClosed = true
    }

    private func saveOriginsIfNeeded() {
        guard let origins, origins != savedOrigins, let originFile else { return }
        originWriteLock.lock(); defer { originWriteLock.unlock() }
        guard !originWritesClosed else { return }
        do {
            try SecureAtomicFileWriter.write(JSONEncoder().encode(origins), to: originFile, createPrivateParent: true)
            savedOrigins = origins
        } catch { /* Keep the in-memory protection and retry on the next poll. */ }
    }

    private func readProjection(for keys: [SessionKey], startingAt before: Generation)
        -> (rows: [Row], generation: Generation?)? {
        let ordered = keys.sorted { ($0.provider, $0.sessionID) < ($1.provider, $1.sessionID) }
        let batches = stride(from: 0, to: ordered.count, by: Self.batchSize).map { start in
            ordered[start..<min(start + Self.batchSize, ordered.count)].map { [$0.driver, $0.sessionID] }
        }
        let encoder = JSONEncoder()
        guard let parameters = try? batches.map({ [String(decoding: try encoder.encode($0), as: UTF8.self)] }) else { return nil }
        func read(immutable: Bool) -> [Row]? {
            // An older T3 layout has no runs, lineage or settled state to
            // read: `detailQuery` does not prepare there, and the names alone
            // are read as before.
            func rows(_ sql: String) -> [String]? {
                ReadOnlySQLiteQuery.queryWithoutCreatingSidecars(databaseURL: databaseURL, sql: sql,
                                                                 parameterBatches: parameters, immutable: immutable)
            }
            guard let json = rows(Self.detailQuery) ?? rows(Self.query) else { return nil }
            let decoder = JSONDecoder()
            return try? json.flatMap { try decoder.decode([Row].self, from: Data($0.utf8)) }
        }

        let path = databaseURL.path
        var lockedStart = before
        if before.permitsImmutableRead {
            // No copying or size limit. The no-lock snapshot is only usable
            // if the same DB stamp and no-WAL/no-journal layout bracket it.
            let rows = read(immutable: true)
            lockedStart = Generation(path)
            if let result = rows, lockedStart == before, FileState(path) == before.database {
                return (result, before)
            }
        }
        guard let result = read(immutable: false) else { return nil }
        let after = Generation(path)
        guard lockedStart.database.sameFile(as: after.database), lockedStart.wal.sameFile(as: after.wal) else { return nil }
        // SQLite gave us a consistent read transaction. An ordinary commit
        // can change the WAL stamp without invalidating that result, but it
        // could have arrived after the transaction's first SELECT. Retry next
        // poll instead of caching the result against the later generation.
        return (result, lockedStart == after ? after : nil)
    }

    private static let batchSize = 400
    // Only the requested provider/native IDs can produce output. Collapse
    // reconnect references to one row per ID before sending results to Swift,
    // so each batch is below the generic reader's row and byte limits by
    // construction. Conflicting active thread IDs yield no exact title. An
    // OpenCode row with no active thread still proves the provider copied a
    // T3-derived label and must not fall back to that copy.
    private static let query = """
        SELECT CASE p.driver WHEN 'claudeAgent' THEN 'claude' ELSE p.driver END AS provider,
               json_extract(p.payload_json, '$.nativeThreadRef.nativeId') AS sessionID,
               CASE WHEN MIN(CAST(t.thread_id AS BLOB)) = MAX(CAST(t.thread_id AS BLOB))
                     AND MAX(CASE WHEN t.thread_id IS NOT NULL AND typeof(t.thread_id) <> 'text' THEN 1 ELSE 0 END) = 0
                     AND length(MIN(CAST(t.thread_id AS BLOB))) BETWEEN 1 AND 256
                    THEN MIN(CASE WHEN typeof(t.title) = 'text' AND length(CAST(t.title AS BLOB)) <= 256
                                  THEN hex(CAST(t.title AS BLOB)) END)
               END AS titleHex
        FROM orchestration_v2_projection_provider_threads p
        LEFT JOIN orchestration_v2_projection_threads t
          ON t.thread_id = p.thread_id COLLATE BINARY AND t.deleted_at IS NULL
        WHERE p.driver IN ('claudeAgent', 'codex', 'opencode') AND p.owner_node_id IS NULL
          AND (p.driver = 'opencode' OR t.thread_id IS NOT NULL)
          AND CASE WHEN json_valid(p.payload_json) THEN
              json_extract(p.payload_json, '$.nativeThreadRef.driver') = p.driver COLLATE BINARY
              AND json_extract(p.payload_json, '$.nativeThreadRef.strength') = 'strong'
              AND json_type(p.payload_json, '$.nativeThreadRef.nativeId') = 'text'
              AND (p.driver COLLATE BINARY, json_extract(p.payload_json, '$.nativeThreadRef.nativeId') COLLATE BINARY) IN (
                  SELECT json_extract(value, '$[0]'), json_extract(value, '$[1]') FROM json_each(?1)
              )
          ELSE 0 END
        GROUP BY p.driver COLLATE BINARY, json_extract(p.payload_json, '$.nativeThreadRef.nativeId') COLLATE BINARY
        """

    /// #206: `query`, plus what T3 V2 records beside the current binding.
    ///
    /// - `earlier` 1: `provider_threads` holds only a thread's current native
    ///   ID. After a resume, a rollback or a handoff back, the session still
    ///   on screen (or in a report) can be an earlier one, which T3 keeps on
    ///   the run attempt it served (`$.nativeThreadId`). The provider thread
    ///   that attempt names gives the driver.
    /// - `conversation`: the thread, or the root of a T3 subagent thread
    ///   (`$.lineage`). None when the ID is in more than one thread.
    /// - `settled`: 1 when every live thread with this ID is settled
    ///   (`$.settledOverride`, which T3 clears on new activity) or archived
    ///   (`settledSQL`).
    private static let detailQuery = """
        WITH wanted(driver, nativeID) AS (
            SELECT json_extract(value, '$[0]'), json_extract(value, '$[1]') FROM json_each(?1)
        ), bound(driver, nativeID, earlier, thread_id, title, conversation, settled) AS (
            SELECT p.driver, json_extract(p.payload_json, '$.nativeThreadRef.nativeId'), 0, t.thread_id, t.title,
                   \(conversationSQL), \(settledSQL)
            FROM orchestration_v2_projection_provider_threads p
            LEFT JOIN orchestration_v2_projection_threads t
              ON t.thread_id = p.thread_id COLLATE BINARY AND t.deleted_at IS NULL
            WHERE p.driver IN ('claudeAgent', 'codex', 'opencode') AND p.owner_node_id IS NULL
              AND (p.driver = 'opencode' OR t.thread_id IS NOT NULL)
              AND CASE WHEN json_valid(p.payload_json) THEN
                  json_extract(p.payload_json, '$.nativeThreadRef.driver') = p.driver COLLATE BINARY
                  AND json_extract(p.payload_json, '$.nativeThreadRef.strength') = 'strong'
                  AND json_type(p.payload_json, '$.nativeThreadRef.nativeId') = 'text'
                  AND (p.driver COLLATE BINARY, json_extract(p.payload_json, '$.nativeThreadRef.nativeId') COLLATE BINARY)
                      IN (SELECT driver, nativeID FROM wanted)
              ELSE 0 END
            UNION ALL
            SELECT p.driver, json_extract(a.payload_json, '$.nativeThreadId'), 1, t.thread_id, t.title,
                   \(conversationSQL), \(settledSQL)
            FROM orchestration_v2_projection_run_attempts a
            JOIN orchestration_v2_projection_provider_threads p
              ON p.provider_thread_id = a.provider_thread_id AND p.owner_node_id IS NULL
            JOIN orchestration_v2_projection_threads t
              ON t.thread_id = a.thread_id COLLATE BINARY AND t.deleted_at IS NULL
            WHERE CASE WHEN json_valid(a.payload_json) THEN
                  json_type(a.payload_json, '$.nativeThreadId') = 'text'
                  AND (p.driver COLLATE BINARY, json_extract(a.payload_json, '$.nativeThreadId') COLLATE BINARY)
                      IN (SELECT driver, nativeID FROM wanted)
              ELSE 0 END
        )
        SELECT CASE driver WHEN 'claudeAgent' THEN 'claude' ELSE driver END AS provider,
               nativeID AS sessionID, earlier,
               CASE WHEN MIN(CAST(thread_id AS BLOB)) = MAX(CAST(thread_id AS BLOB))
                     AND MAX(CASE WHEN thread_id IS NOT NULL AND typeof(thread_id) <> 'text' THEN 1 ELSE 0 END) = 0
                     AND length(MIN(CAST(thread_id AS BLOB))) BETWEEN 1 AND 256
                    THEN MIN(CASE WHEN typeof(title) = 'text' AND length(CAST(title AS BLOB)) <= 256
                                  THEN hex(CAST(title AS BLOB)) END)
               END AS titleHex,
               CASE WHEN MIN(CAST(conversation AS BLOB)) = MAX(CAST(conversation AS BLOB))
                     AND length(MIN(CAST(conversation AS BLOB))) BETWEEN 1 AND 256
                    THEN hex(MIN(CAST(conversation AS BLOB))) END AS conversation,
               MIN(settled) AS settled
        FROM bound
        GROUP BY earlier, driver COLLATE BINARY, nativeID COLLATE BINARY
        """

    private static let conversationSQL = """
        CASE WHEN json_valid(t.payload_json)
                  AND json_extract(t.payload_json, '$.lineage.relationshipToParent') = 'subagent'
                  AND json_type(t.payload_json, '$.lineage.rootThreadId') = 'text'
             THEN json_extract(t.payload_json, '$.lineage.rootThreadId') ELSE t.thread_id END
        """

    /// 1 when thread `t` is settled or archived; a T3 subagent thread also
    /// when the thread it works for is.
    static let settledSQL = """
        CASE WHEN t.archived_at IS NOT NULL THEN 1
             WHEN NOT json_valid(t.payload_json) THEN 0
             WHEN json_extract(t.payload_json, '$.settledOverride') = 'settled' THEN 1
             WHEN json_extract(t.payload_json, '$.lineage.relationshipToParent') = 'subagent' THEN
                  EXISTS (SELECT 1 FROM orchestration_v2_projection_threads root
                           WHERE root.thread_id = json_extract(t.payload_json, '$.lineage.rootThreadId')
                             AND (root.archived_at IS NOT NULL
                                  OR CASE WHEN json_valid(root.payload_json) THEN
                                       coalesce(json_extract(root.payload_json, '$.settledOverride') = 'settled', 0)
                                     ELSE 0 END))
             ELSE 0 END
        """
}
