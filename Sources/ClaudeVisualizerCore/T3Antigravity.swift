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

    public enum Origin: String, Sendable { case t3Code, cli }

    public struct Root: Equatable, Sendable {
        public let origin: Origin
        /// The `conversations` folder.
        public let conversations: URL
        public let signIn: AntigravitySignIn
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
        let instances = t3Instances(settingsURL: state.appendingPathComponent("settings.json"))
        var signIns: [String: AntigravitySignIn] = [:]
        for (id, signIn) in instances { signIns[t3ProfileKey(instanceID: id)] = signIn }
        var result: [Root] = []
        let profiles = state.appendingPathComponent("providers/antigravity", isDirectory: true)
        let names = (try? fileManager.contentsOfDirectory(atPath: profiles.path)) ?? []
        for name in names.sorted() where name.count == 64 && name.allSatisfy(\.isHexDigit) {
            let conversations = profiles.appendingPathComponent(name).appendingPathComponent("antigravity-acp/conversations", isDirectory: true)
            guard isDirectory(conversations) else { continue }
            result.append(Root(origin: .t3Code, conversations: conversations, signIn: signIns[name.lowercased()] ?? .unknown))
        }
        let cli = cliConversations(home: home)
        if isDirectory(cli) { result.append(Root(origin: .cli, conversations: cli, signIn: .unknown)) }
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
        var result: [String: AntigravitySignIn] = ["antigravity": AntigravitySignIn(t3AuthMethod: nil)]
        var info = stat()
        if lstat(settingsURL.path, &info) != 0, errno == ENOENT { return result }
        guard let data = boundedRegularFile(settingsURL, limit: 1 << 20),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        guard let value = root["providerInstances"] else { return result }
        guard let instances = value as? [String: Any] else { return [:] }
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
        return result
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

    static func boundedRegularFile(_ url: URL, limit: Int) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
              let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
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
    public enum State: String, Equatable, Sendable {
        case working, waiting, finished, failed, ended, idle
    }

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
