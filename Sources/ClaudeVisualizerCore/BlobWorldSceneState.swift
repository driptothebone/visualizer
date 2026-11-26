import Foundation

/// #188: the `/state` document of Blob World, built in ONE place for both
/// pictures of it: the app's own scene (loopback `:7777`) and the web
/// dashboard's Blob World (`/state` on the dashboard listener, `:8077`). Both
/// show the same machines: this machine's export plus every other machine's
/// fresh rows (one `PeerBlobFeedGroup` each, aged out on its own clock), all
/// passed through the same projection the peer wire uses
/// (`NetworkStateProjection`, names kept for the scene).
///
/// The peer rows live in memory only. They are spliced into the RESPONSE and
/// never written to `state.json`, so the export other machines read stays
/// local (no A↔B echo loop). The dashboard serves this document on `/state`
/// alone; its `/api/state` and `/api/dashboard-state` stay as they were.
///
/// One document is serialized per change (#177 phase F): it is kept until the
/// export bytes, the fresh peer groups, or the export's own stale flag change,
/// and every request in between, from either listener, gets those bytes.
public final class BlobWorldSceneState: @unchecked Sendable {
    /// An export older than this is shown as stale (the scene's own rule).
    public static let localStaleAfter: TimeInterval = 30

    /// What one `/state` request gets.
    public enum Document: Equatable {
        case served(body: Data, stale: Bool, tooNew: Bool)
        /// The export cannot be shown; `reason` is a fixed text, never input.
        case unavailable(reason: String)

        public var body: Data? {
            if case .served(let body, _, _) = self { return body }
            return nil
        }
    }

    private let lock = NSLock()
    private let peerFeedStaleAfter: TimeInterval
    private var groups: [PeerBlobFeedGroup] = []
    private var version = 0
    private struct CacheKey: Equatable {
        let local: Data
        let peerSignature: Int
        let stale: Bool
    }
    private var cache: (key: CacheKey, generatedAt: Date?, document: Document)?
    private var builtDocuments = 0

    /// `peerFeedStaleAfter`: the window the app's peer pane uses
    /// (`DomainTiming.Peer.snapshotStaleAfter`), so a silent machine leaves
    /// Blob World on the same clock it leaves the row list.
    public init(peerFeedStaleAfter: TimeInterval = DomainTiming.Peer.snapshotStaleAfter) {
        self.peerFeedStaleAfter = peerFeedStaleAfter
    }

    /// Replaces the feed with one group per machine, each stamped with its
    /// own last publication. Empty groups are dropped.
    public func setPeerFeed(groups: [PeerBlobFeedGroup]) {
        lock.lock()
        self.groups = groups.filter { !$0.rows.isEmpty }
        version &+= 1
        lock.unlock()
    }

    public func clearPeerFeed() {
        setPeerFeed(groups: [])
    }

    /// Documents serialized since this object was made (tests and
    /// measurements: an unchanged poll must not add one).
    public var documentsBuilt: Int {
        lock.lock()
        defer { lock.unlock() }
        return builtDocuments
    }

    /// What the web dashboard's `/state` route serves (`DashboardLocalHTTP`):
    /// the same document, or nil when the export cannot be shown.
    public var dashboardStateBuilder: DashboardLocalHTTP.BlobWorldStateBuilder {
        { [self] local, now in document(local: local, now: now).body }
    }

    /// The document for `local` (the raw `state.json` bytes) at `now`.
    public func document(local: Data, now: Date = Date()) -> Document {
        lock.lock()
        defer { lock.unlock() }
        let fresh = PeerBlobFeedGroup.fresh(groups, now: now, staleAfter: peerFeedStaleAfter)
        let signature: Int
        if fresh.rows.isEmpty {
            signature = -1
        } else {
            // The key must change when a machine ages out between two
            // publications, not only when something is published.
            var hasher = Hasher()
            hasher.combine(version)
            hasher.combine(fresh.keys)
            signature = hasher.finalize() & Int.max
        }
        if let cache, cache.key.local == local, cache.key.peerSignature == signature,
           cache.key.stale == Self.isStale(cache.generatedAt, now: now) {
            return cache.document
        }
        let built = Self.build(local: local, peerRows: fresh.rows, machines: 1 + fresh.keys.count, now: now)
        guard case .served(_, let stale, _) = built.document else { return built.document }
        builtDocuments += 1
        cache = (CacheKey(local: local, peerSignature: signature, stale: stale), built.generatedAt, built.document)
        return built.document
    }

    private static let fractionalParser: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let plainParser: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static func generatedAt(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        return fractionalParser.date(from: raw) ?? plainParser.date(from: raw)
    }

    /// Stale when `generatedAt` is missing, unparsable or older than 30 s.
    private static func isStale(_ generatedAt: Date?, now: Date) -> Bool {
        guard let generatedAt else { return true }
        return now.timeIntervalSince(generatedAt) > localStaleAfter
    }

    /// The scene document: the export plus `stale`/`schemaTooNew`, the fresh
    /// peer rows appended to `sessions`, then the network projection with
    /// session names kept. `machineCount` (additive) is this machine plus one
    /// per fresh peer group, so the web overlay can say how many it shows.
    private static func build(local: Data, peerRows: [[String: Any]], machines: Int,
                              now: Date) -> (document: Document, generatedAt: Date?) {
        guard local.count <= DashboardLocalHTTP.maximumStateBytes else {
            return (.unavailable(reason: "state file is larger than 8 MiB"), nil)
        }
        guard let parsed = (try? JSONSerialization.jsonObject(with: local)) as? [String: Any] else {
            return (.unavailable(reason: "state file is not valid JSON"), nil)
        }
        let schemaVersion = (parsed["schemaVersion"] as? Int) ?? -1
        if schemaVersion < 1 {
            return (.unavailable(reason: "schemaVersion \(schemaVersion) is older than supported minimum 1"), nil)
        }
        let tooNew = schemaVersion != 1
        let generated = generatedAt(parsed["generatedAt"] as? String)
        let stale = isStale(generated, now: now)

        var augmented = parsed
        augmented["stale"] = stale
        augmented["schemaTooNew"] = tooNew
        // The other machines' display-only rows (already filtered, peer:-
        // prefixed, machine-tagged). Response-only: never written back.
        if !peerRows.isEmpty {
            var sessions = (augmented["sessions"] as? [Any]) ?? []
            sessions.append(contentsOf: peerRows)
            augmented["sessions"] = sessions
        }
        guard let raw = try? JSONSerialization.data(withJSONObject: augmented, options: []),
              let safe = try? NetworkStateProjection.encode(raw, machineName: "This Mac", keepDisplayNames: true),
              var projected = (try? JSONSerialization.jsonObject(with: safe)) as? [String: Any] else {
            return (.unavailable(reason: "state unavailable"), generated)
        }
        projected["schemaVersion"] = 1 // Blob World scene contract
        projected["stale"] = stale
        projected["schemaTooNew"] = tooNew
        projected["machineCount"] = machines
        guard let body = try? JSONSerialization.data(withJSONObject: projected, options: [.sortedKeys]) else {
            return (.unavailable(reason: "failed to re-encode response"), generated)
        }
        return (.served(body: body, stale: stale, tooNew: tooNew), generated)
    }
}
