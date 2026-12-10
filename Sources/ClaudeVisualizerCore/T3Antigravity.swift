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

/// How an Antigravity run was signed in, which decides its billing route
/// (issue #5). Only T3 Code records it, per provider instance.
public enum AntigravitySignIn: String, Equatable, Sendable {
    case googleAccount = "oauth-personal"
    case geminiEnterprise = "oauth-business"
    case geminiAPIKey = "gemini-api-key"
    case agentPlatform = "agent-platform"
    case unknown

    /// T3 Code's `AntigravitySettings.authMethod` decodes an ABSENT key as
    /// `oauth-personal` (`Schema.withDecodingDefault`, packages/contracts
    /// settings.ts at pingdotgg/t3code d0bac93). That default is explicit in
    /// T3's code, so absent maps to it; any other unknown value stays unknown.
    public init(t3AuthMethod raw: String?) {
        guard let raw else { self = .googleAccount; return }
        self = AntigravitySignIn(rawValue: raw).flatMap { $0 == .unknown ? nil : $0 } ?? .unknown
    }

    /// The route the ledger stores. Plan sign-ins are covered by the plan
    /// (API equivalent only); an API key is metered on Google AI Studio's
    /// list; Agent Platform is metered Vertex AI, which has no verified
    /// price list (unpriced).
    public var route: (billingClass: BillingClass, providerID: String) {
        switch self {
        case .googleAccount, .geminiEnterprise: return (.subscriptionIncluded, UsageBillingRouteRules.antigravityPlanProviderID)
        case .geminiAPIKey: return (.meteredAPI, "google-ai-studio")
        case .agentPlatform: return (.meteredAPI, "google-vertex")
        case .unknown: return (.unknown, AntigravityRoots.unknownRouteProviderID)
        }
    }
}

/// Where Antigravity keeps conversations on this machine (issue #5). T3 Code
/// and CLI roots only: no IDE roots. Nothing under these folders is read but
/// `conversations/<uuid>.db` files (and T3's `settings.json` keys `driver`
/// and `config.authMethod`); token, history and brain files are never opened.
public enum AntigravityRoots {
    /// Stored for a conversation whose sign-in is not known (a standalone
    /// CLI run, or a T3 profile no settings entry names).
    public static let unknownRouteProviderID = "antigravity"
    /// Measurement sources: WHERE it ran, kept apart from provider and model.
    public static let t3MeasurementSource = "antigravity-t3-v1"
    public static let cliMeasurementSource = "antigravity-cli-v1"
    /// Both, for the read allowlists (reports, history, queries): the ledger
    /// never reads an implicit source set, so a lane absent from them is
    /// written but never shown (PR #8 review 1, finding 4).
    public static let measurementSources = [t3MeasurementSource, cliMeasurementSource]

    public enum Origin: String, Sendable { case t3Code, cli }

    public struct Root: Equatable, Sendable {
        public let origin: Origin
        /// The `conversations` folder.
        public let conversations: URL
        /// The sign-in the settings name NOW. It is evidence for a call only
        /// from `signInSinceMs` on (PR #8 review 1, finding 1): T3's sign-in
        /// method is editable and the instance keeps its profile, so today's
        /// value says nothing about a call made before the settings last
        /// changed.
        public let signIn: AntigravitySignIn
        /// The earliest call time (ms) the current sign-in held for: the
        /// latest change or status change time of `settings.json` (or, with
        /// no such file, of the folder that would hold it). nil: never proven.
        public let signInSinceMs: Int64?

        public init(origin: Origin, conversations: URL, signIn: AntigravitySignIn, signInSinceMs: Int64?) {
            self.origin = origin
            self.conversations = conversations
            self.signIn = signIn
            self.signInSinceMs = signInSinceMs
        }

        /// The sign-in a call at `callMs` provably ran under: the current one
        /// only for a call stamped at or after the settings' last change,
        /// else unknown. A call without its own time proves nothing.
        public func signIn(forCallAt callMs: Int64?) -> AntigravitySignIn {
            guard signIn != .unknown, let callMs, let since = signInSinceMs, callMs >= since else { return .unknown }
            return signIn
        }
    }

    /// T3's Antigravity instances with their CURRENT sign-in, and the time
    /// from which that answer is known to have held.
    public struct T3SignIns: Equatable, Sendable {
        public let instances: [String: AntigravitySignIn]
        public let provenSinceMs: Int64?
    }

    /// T3 Code's state folder (`~/.t3/userdata`, as `T3ThreadTitles` reads it).
    public static func t3StateDirectory(home: URL) -> URL {
        home.appendingPathComponent(".t3/userdata", isDirectory: true)
    }

    /// The CLI's own folder (`~/.gemini/antigravity-cli/conversations`).
    public static func cliConversations(home: URL) -> URL {
        home.appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
    }

    /// T3 runs `agy acp` per provider instance with its own profile:
    /// `<state>/providers/antigravity/<sha256(instanceId)>/antigravity-acp`.
    public static func t3ProfileKey(instanceID: String) -> String {
        SHA256.hash(data: Data(instanceID.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Every root that exists, T3 profiles first. A T3 profile folder whose
    /// key no known instance hashes to is still T3 (any file under it ran in
    /// T3), with an unknown sign-in.
    public static func roots(home: URL, fileManager: FileManager = .default) -> [Root] {
        let state = t3StateDirectory(home: home)
        let settings = t3SignIns(settingsURL: state.appendingPathComponent("settings.json"))
        var signIns: [String: AntigravitySignIn] = [:]
        for (id, signIn) in settings.instances { signIns[t3ProfileKey(instanceID: id)] = signIn }
        var result: [Root] = []
        let profiles = state.appendingPathComponent("providers/antigravity", isDirectory: true)
        let names = (try? fileManager.contentsOfDirectory(atPath: profiles.path)) ?? []
        for name in names.sorted() where name.count == 64 && name.allSatisfy(\.isHexDigit) {
            let conversations = profiles.appendingPathComponent(name).appendingPathComponent("antigravity-acp/conversations", isDirectory: true)
            guard isDirectory(conversations) else { continue }
            result.append(Root(origin: .t3Code, conversations: conversations, signIn: signIns[name.lowercased()] ?? .unknown,
                               signInSinceMs: settings.provenSinceMs))
        }
        let cli = cliConversations(home: home)
        if isDirectory(cli) { result.append(Root(origin: .cli, conversations: cli, signIn: .unknown, signInSinceMs: nil)) }
        return result
    }

    /// `providerInstances.<id>` entries whose `driver` is `antigravity`, with
    /// their sign-in, plus T3's default instance (`antigravity`, the driver
    /// kind id) when settings do not name it. Only `driver` and
    /// `config.authMethod` are decoded.
    ///
    /// A missing settings file is T3's defaults. A file that exists but cannot
    /// be read or decoded proves nothing: every profile's sign-in is unknown.
    public static func t3Instances(settingsURL: URL) -> [String: AntigravitySignIn] {
        t3SignIns(settingsURL: settingsURL).instances
    }

    /// `t3Instances`, plus the time from which that answer is known to have
    /// held (PR #8 review 1, finding 1): the later of the settings file's
    /// change and status-change times (a file restored with an old mtime
    /// still gets a new ctime), read from the same open file as its bytes
    /// and unchanged across the read. With no settings file, T3's defaults
    /// held at least since its folder last changed (removing the file would
    /// have changed it). Anything that cannot be stamped proves nothing.
    public static func t3SignIns(settingsURL: URL) -> T3SignIns {
        var result: [String: AntigravitySignIn] = ["antigravity": AntigravitySignIn(t3AuthMethod: nil)]
        var info = stat()
        if lstat(settingsURL.path, &info) != 0, errno == ENOENT {
            let folder = settingsURL.deletingLastPathComponent().path
            guard let before = changeTimeMs(path: folder) else { return T3SignIns(instances: result, provenSinceMs: nil) }
            let stillAbsent = lstat(settingsURL.path, &info) != 0 && errno == ENOENT
            guard stillAbsent, changeTimeMs(path: folder) == before else { return T3SignIns(instances: result, provenSinceMs: nil) }
            return T3SignIns(instances: result, provenSinceMs: before)
        }
        guard let (data, since) = boundedRegularFileStamped(settingsURL, limit: 1 << 20),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return T3SignIns(instances: [:], provenSinceMs: nil)
        }
        guard let value = root["providerInstances"] else { return T3SignIns(instances: result, provenSinceMs: since) }
        guard let instances = value as? [String: Any] else { return T3SignIns(instances: [:], provenSinceMs: nil) }
        for (id, value) in instances {
            guard let instance = value as? [String: Any], instance["driver"] as? String == "antigravity" else {
                if id == "antigravity" { result[id] = nil }
                continue
            }
            let config = instance["config"]
            let method: String?
            if config == nil || config is NSNull {
                method = nil
            } else if let config = config as? [String: Any] {
                if let value = config["authMethod"] {
                    method = (value as? String) ?? "\u{0}invalid"
                } else {
                    method = nil
                }
            } else {
                method = "\u{0}invalid"
            }
            result[id] = AntigravitySignIn(t3AuthMethod: method)
        }
        return T3SignIns(instances: result, provenSinceMs: since)
    }

    /// The `<uuid>.db` files in one conversations folder (names only; the
    /// sidecars and agy's summary index are left out).
    public static func conversationFiles(in folder: URL, fileManager: FileManager = .default) -> [URL] {
        let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.sorted().compactMap { name in
            AntigravityConversationReader.conversationID(fileName: name) == nil ? nil : folder.appendingPathComponent(name)
        }
    }

    static func isDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    /// The file's bytes and the later of its change and status-change times
    /// (ms), both from one open file whose stamp did not move during the read.
    static func boundedRegularFileStamped(_ url: URL, limit: Int) -> (Data, Int64)? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_size <= limit,
              let data = try? handle.read(upToCount: limit + 1), data.count <= limit,
              fstat(fd, &after) == 0, before.st_size == after.st_size,
              changeTimeMs(before) == changeTimeMs(after) else { return nil }
        return (data, changeTimeMs(after))
    }

    static func changeTimeMs(path: String) -> Int64? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return changeTimeMs(info)
    }

    /// max(mtime, ctime) in ms, rounded UP so a call in the same
    /// millisecond as a change is never counted before it.
    static func changeTimeMs(_ info: stat) -> Int64 {
        func ms(_ time: timespec) -> Int64 {
            Int64(time.tv_sec) * 1000 + (Int64(time.tv_nsec) + 999_999) / 1_000_000
        }
        return max(ms(info.st_mtimespec), ms(info.st_ctimespec))
    }
}

/// The lifecycle T3 Code records for its Antigravity threads (issue #5), from
/// `statev2.sqlite`'s V2 projections. Read like `T3ThreadTitles`: read-only,
/// no sidecars created, immutable only without a WAL or journal, the file
/// stamp bracketing the read. Every statement is index-backed (the database
/// is large and has a live writer), pinned with `INDEXED BY` so the
/// planner can never fall back to a scan: provider threads by
/// `..._provider_threads_instance_status_idx`, the latest run by
/// `..._runs_thread_ordinal_idx`, provider sessions by their primary key and
/// pending requests by `..._runtime_requests_thread_status_idx`. A T3
/// schema without those indexes fails to prepare: unavailable, not a scan.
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
    /// could not be read safely now (keep the last good result). An absent
    /// database, or one without the V2 tables, is an empty answer.
    public static func threads(databaseURL: URL, instanceIDs: [String]) -> [String: Thread]? {
        let path = databaseURL.path
        guard AntigravityConversationReader.FileStamp(path) != nil else {
            var info = stat()
            return lstat(path, &info) != 0 && errno == ENOENT ? [:] : nil
        }
        guard let parameter = try? JSONSerialization.data(withJSONObject: instanceIDs.sorted()),
              let ids = String(data: parameter, encoding: .utf8) else { return nil }
        func decode(_ json: [String]?) -> [String: Thread]? {
            guard let json, let first = json.first,
                  let rows = try? JSONDecoder().decode([Thread].self, from: Data(first.utf8)) else { return nil }
            var result: [String: Thread] = [:]
            for row in rows where UUID(uuidString: row.nativeID) != nil { result[row.nativeID] = row }
            return result
        }
        let before = AntigravityConversationReader.FileStamp(path)
        switch SQLiteInPlaceRead.layout(path) {
        case .unsafe:
            return nil
        case .walWithoutSidecars:
            let json = ReadOnlySQLiteQuery.queryWithoutCreatingSidecars(databaseURL: databaseURL, sql: query,
                                                                        parameterBatches: [[ids]], immutable: true)
            guard before != nil, before == AntigravityConversationReader.FileStamp(path),
                  !exists(path + "-wal"), !exists(path + "-journal") else { return nil }
            return decode(json)
        case .rollbackJournal, .walWithSidecars:
            let json = ReadOnlySQLiteQuery.queryWithoutCreatingSidecars(databaseURL: databaseURL, sql: query,
                                                                        parameterBatches: [[ids]], immutable: false)
            guard let before, let after = AntigravityConversationReader.FileStamp(path), before.sameFile(as: after) else { return nil }
            return decode(json)
        }
    }

    private static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 || errno != ENOENT
    }
}
