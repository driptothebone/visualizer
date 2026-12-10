import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// T3 Code's Antigravity provider instances (issue #11), from T3's own
/// `settings.json`. Only each `providerInstances.<id>.driver` is decoded;
/// every other key (sign-in, environment, models) is dropped unread. T3's
/// default Antigravity instance has the driver kind as its id
/// (`defaultInstanceIdForDriver` in T3's contracts) and exists without a
/// settings entry; an entry under that id with another driver replaces it.
public enum T3AntigravityInstances {
    public static let driver = "antigravity"
    public static let defaultInstanceID = "antigravity"
    /// Far above any settings file T3 writes.
    static let maximumBytes = 1 << 20
    /// Ids are T3's own short names; anything longer or more is not read.
    static let maximumIDBytes = 256
    static let maximumInstances = 256

    /// T3's files on this machine (`~/.t3/userdata`, where `T3ThreadTitles`
    /// reads the database).
    public static func stateDirectory(home: URL) -> URL {
        home.appendingPathComponent(".t3/userdata", isDirectory: true)
    }

    /// The Antigravity instance ids, sorted, or nil when the settings exist
    /// but cannot be read as T3 writes them (the caller then reports the tool
    /// unread, never "no sessions"). No settings file is T3's defaults: the
    /// default instance alone.
    public static func ids(settingsURL: URL) -> [String]? {
        var info = stat()
        if lstat(settingsURL.path, &info) != 0 {
            return errno == ENOENT ? [defaultInstanceID] : nil
        }
        guard let data = boundedRegularFile(settingsURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        guard let value = root["providerInstances"] else { return [defaultInstanceID] }
        guard let instances = value as? [String: Any] else { return nil }
        var ids: Set<String> = instances[defaultInstanceID] == nil ? [defaultInstanceID] : []
        for (id, entry) in instances where id.utf8.count <= maximumIDBytes {
            guard (entry as? [String: Any])?["driver"] as? String == driver else { continue }
            ids.insert(id)
        }
        return Array(ids.sorted().prefix(maximumInstances))
    }

    /// A regular file's bytes (no link followed), at most `maximumBytes`.
    static func boundedRegularFile(_ url: URL) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maximumBytes,
              let data = try? handle.read(upToCount: maximumBytes + 1), data.count <= maximumBytes else { return nil }
        return data
    }
}

/// The lifecycle T3 Code records for its Antigravity threads (issue #11),
/// from `statev2.sqlite`'s V2 projections. Read like `T3ThreadTitles`:
/// read-only, no sidecars created, immutable only without a WAL or journal,
/// the file generation bracketing the read. Every statement is index-backed
/// (the database is large and has a live writer), pinned with `INDEXED BY`
/// so the planner can never fall back to a scan: provider threads by
/// `..._provider_threads_instance_status_idx`, the latest run by
/// `..._runs_thread_ordinal_idx`, provider sessions and thread titles by
/// their primary keys and pending requests by
/// `..._runtime_requests_thread_status_idx`. A T3 database without those
/// tables and indexes (an older T3) fails to prepare: unread, never a scan.
public enum T3AntigravityLifecycle {
    /// T3's thread state, published as the row's `lifecycle`.
    public typealias State = SessionLifecycle

    public struct Thread: Equatable, Sendable, Decodable {
        public let nativeID: String
        public let threadStatus: String
        public let runStatus: String?
        public let model: String?
        public let sessionStatus: String?
        public let pendingRequests: Int
        public let requestedAt: String?
        public let completedAt: String?
        public let updatedAt: String?
        /// The provider session's own last change: when T3 released it, for
        /// a `stopped` session (T3 does not touch the thread row then).
        public let sessionUpdatedAt: String?
        /// T3's thread title as hex of its bytes, decoded strictly (as
        /// `T3ThreadTitles` does) so malformed UTF-8 is no title at all.
        public let titleHex: String?

        public var title: String? {
            guard let titleHex else { return nil }
            let hex = Array(titleHex.utf8)
            guard hex.count.isMultiple(of: 2),
                  hex.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }) else { return nil }
            func digit(_ byte: UInt8) -> UInt8 { byte <= 57 ? byte - 48 : byte - 55 }
            let bytes = stride(from: 0, to: hex.count, by: 2).map { digit(hex[$0]) * 16 + digit(hex[$0 + 1]) }
            guard let raw = String(bytes: bytes, encoding: .utf8), T3DashboardTitles.allowsTitle(raw) else { return nil }
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        public var state: State {
            if sessionStatus == "stopped" { return .ended }
            if threadStatus == "error" || sessionStatus == "error" || runStatus == "failed" { return .failed }
            if runStatus == "waiting" || pendingRequests > 0 { return .waiting }
            switch runStatus {
            case "preparing", "queued", "starting", "running": return .working
            case "completed", "interrupted", "cancelled", "rolled_back": return .finished
            default: return .idle
            }
        }
    }

    /// Thread statuses read: loaded or failed threads only.
    public static let threadStatuses = ["active", "idle", "error"]

    public static let query = """
        SELECT lower(json_extract(p.payload_json, '$.nativeThreadRef.nativeId')) AS nativeID,
               p.status AS threadStatus,
               p.updated_at AS updatedAt,
               CASE WHEN r.provider_thread_id = p.provider_thread_id THEN r.status END AS runStatus,
               CASE WHEN r.provider_thread_id = p.provider_thread_id THEN r.requested_at END AS requestedAt,
               CASE WHEN r.provider_thread_id = p.provider_thread_id THEN r.completed_at END AS completedAt,
               coalesce(CASE WHEN r.provider_thread_id = p.provider_thread_id AND json_valid(r.payload_json)
                             THEN json_extract(r.payload_json, '$.modelSelection.model') END, s.model) AS model,
               s.status AS sessionStatus,
               s.updated_at AS sessionUpdatedAt,
               (SELECT CASE WHEN typeof(t.title) = 'text' AND length(CAST(t.title AS BLOB)) <= 256
                            THEN hex(CAST(t.title AS BLOB)) END
                  FROM orchestration_v2_projection_threads t
                 WHERE t.thread_id = p.thread_id COLLATE BINARY AND t.deleted_at IS NULL) AS titleHex,
               (SELECT count(*) FROM orchestration_v2_projection_runtime_requests q
                  INDEXED BY orchestration_v2_projection_runtime_requests_thread_status_idx
                 WHERE q.thread_id = p.thread_id AND q.status = 'pending') AS pendingRequests
        FROM orchestration_v2_projection_provider_threads p
          INDEXED BY orchestration_v2_projection_provider_threads_instance_status_idx
        LEFT JOIN orchestration_v2_projection_runs r
          INDEXED BY orchestration_v2_projection_runs_thread_ordinal_idx
          ON r.thread_id = p.thread_id
         AND r.ordinal = (SELECT max(r2.ordinal) FROM orchestration_v2_projection_runs r2
                            INDEXED BY orchestration_v2_projection_runs_thread_ordinal_idx
                           WHERE r2.thread_id = p.thread_id)
        LEFT JOIN orchestration_v2_projection_provider_sessions s ON s.provider_session_id = p.provider_session_id
        WHERE p.provider_instance_id IN (SELECT value FROM json_each(?1))
          AND p.status IN ('active', 'idle', 'error')
          AND p.driver = 'antigravity' AND p.owner_node_id IS NULL
          AND json_valid(p.payload_json)
          AND json_extract(p.payload_json, '$.nativeThreadRef.strength') = 'strong'
          AND json_type(p.payload_json, '$.nativeThreadRef.nativeId') = 'text'
        LIMIT 2000
        """


    /// Threads by native (agy conversation) id, or nil when the database
    /// could not be read safely now (the caller keeps the tool unread, never
    /// "no sessions"). No database at all is an empty answer; a database
    /// without the V2 tables or their indexes fails to prepare: nil.
    public static func threads(databaseURL: URL, instanceIDs: [String]) -> [String: Thread]? {
        typealias Generation = T3ThreadTitles.Generation
        let path = databaseURL.path
        let before = Generation(path)
        guard before.hasSource else { return [:] }
        guard case .regular = before.database,
              let parameter = try? JSONSerialization.data(withJSONObject: instanceIDs.sorted()),
              let ids = String(data: parameter, encoding: .utf8) else { return nil }
        func read(immutable: Bool) -> [String: Thread]? {
            guard let json = ReadOnlySQLiteQuery.queryWithoutCreatingSidecars(databaseURL: databaseURL, sql: query,
                                                                              parameterBatches: [[ids]], immutable: immutable),
                  let first = json.first,
                  let rows = try? JSONDecoder().decode([Thread].self, from: Data(first.utf8)) else { return nil }
            var result: [String: Thread] = [:]
            for row in rows where UUID(uuidString: row.nativeID) != nil { result[row.nativeID] = row }
            return result
        }
        // The same bracket as `T3ThreadTitles.readProjection`: an immutable
        // read only counts when the same file and layout surround it; a
        // locked read only when the database and WAL are still the same files.
        var lockedStart = before
        if before.permitsImmutableRead {
            let result = read(immutable: true)
            lockedStart = Generation(path)
            if let result, lockedStart == before, T3ThreadTitles.FileState(path) == before.database { return result }
        }
        guard let result = read(immutable: false) else { return nil }
        let after = Generation(path)
        guard lockedStart.database.sameFile(as: after.database), lockedStart.wal.sameFile(as: after.wal) else { return nil }
        return result
    }
}
