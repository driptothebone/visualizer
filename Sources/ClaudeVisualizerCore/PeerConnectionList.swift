import Foundation

// MARK: - The machines this Mac reads (#94)

/// The other machines this Mac reads, each under its own name: for example
/// another Mac over Tailscale, or a Linux collector.
///
/// The FIRST machine is the one Other Mac connection every earlier build
/// already had, stored in exactly the keys it always used
/// (`peerStateEnabled`, `peerStateAddress`, `peerLANAddress`,
/// `PeerMachineName.defaultsKey`) and the same Keychain item. Nothing is moved
/// or rewritten, so a one-peer setup keeps working unchanged, and an older
/// build opened on the same preferences still reads that same machine.
///
/// Additional machines live in new keys only: their ids in
/// `additionalIDsDefaultsKey` and each machine's values in keys suffixed with
/// its id. Each is polled on its own, with its own key, so one machine being
/// down never hides another. The pairing switch that also SERVES this Mac
/// stays the first machine's (`peerStateEnabled`); additional machines are
/// read-only destinations.
///
/// #125: there is no limit on how MANY machines are read. What keeps polling
/// light is a bound on each machine instead (`perMachine`): one request at a
/// time, its own timeouts, a response-size ceiling and a poll cadence. A
/// machine that is down or slow spends only its own budget and never delays
/// or hides another.
public enum PeerConnectionList {
    /// The first machine: the legacy single Other Mac connection.
    public static let primaryID = "primary"
    /// The additional machines' ids, in the order they were added.
    public static let additionalIDsDefaultsKey = "peerAdditionalMachineIDs"

    /// What reading ONE machine may cost (#125), the same for every machine,
    /// the first included. Each machine has its own client and session, so
    /// these hold per machine, never shared across machines.
    public struct Bounds: Equatable, Sendable {
        /// Requests one machine may have open at once. A hanging machine
        /// waits for its own slot; it never queues another machine's poll.
        public let requestsInFlight: Int
        /// Longest gap between bytes before one request is given up.
        public let requestTimeout: TimeInterval
        /// Longest a whole request may take, trickling or not.
        public let requestResourceTimeout: TimeInterval
        /// Largest live-state response read from one machine.
        public let maxPayloadBytes: Int
        /// Largest number of root rows decoded from one machine.
        public let maxDecodedSessions: Int
        /// Seconds between polls while the dashboard window is open.
        public let openPollInterval: TimeInterval
        /// Seconds between polls while it is closed.
        public let idlePollInterval: TimeInterval
        /// Seconds between usage-document fetches.
        public let usageSyncInterval: TimeInterval
        /// Longest a whole usage-document request may take.
        public let usageResourceTimeout: TimeInterval
        /// Largest usage document read from one machine.
        public let maxUsageBytes: Int
    }

    /// The bounds every machine is read with.
    public static let perMachine = Bounds(
        requestsInFlight: 1,
        requestTimeout: DomainTiming.Peer.requestTimeout,
        requestResourceTimeout: DomainTiming.Peer.requestResourceTimeout,
        maxPayloadBytes: DomainTiming.Peer.maxPayloadBytes,
        maxDecodedSessions: DomainTiming.Peer.maxDecodedSessions,
        openPollInterval: DomainTiming.Peer.pollInterval,
        idlePollInterval: DomainTiming.Peer.idlePollInterval,
        usageSyncInterval: DomainTiming.Peer.usageSyncInterval,
        usageResourceTimeout: DomainTiming.Peer.usageResourceTimeout,
        maxUsageBytes: PeerUsageExchange.maximumCompressedBytes)

    /// The Keychain item (service) every machine's outbound key lives under.
    public static let keychainService = "com.driptothebone.visualizer.peer"
    /// The first machine's key keeps the 1.3.26 account name.
    public static let primaryKeychainAccount = "shared-token"

    /// One machine's preference keys.
    public struct Keys: Equatable, Sendable {
        public let enabled: String
        public let address: String
        public let lanAddress: String
        public let localName: String

        public init(enabled: String, address: String, lanAddress: String, localName: String) {
            self.enabled = enabled
            self.address = address
            self.lanAddress = lanAddress
            self.localName = localName
        }

        public var all: [String] { [enabled, address, lanAddress, localName] }
    }

    /// The first machine reads the exact legacy keys; any other machine reads
    /// the same names suffixed with `.<id>`, which no earlier build reads.
    public static func keys(for id: String) -> Keys {
        let legacy = Keys(enabled: "peerStateEnabled", address: "peerStateAddress",
                          lanAddress: "peerLANAddress", localName: PeerMachineName.defaultsKey)
        guard id != primaryID else { return legacy }
        return Keys(enabled: legacy.enabled + "." + id, address: legacy.address + "." + id,
                    lanAddress: legacy.lanAddress + "." + id, localName: legacy.localName + "." + id)
    }

    /// The Keychain account for one machine's outbound key.
    public static func keychainAccount(for id: String) -> String {
        id == primaryID ? primaryKeychainAccount : "peer-token-" + id
    }

    /// An additional machine's id: `m` and 12 lowercase hex digits. Anything
    /// else in the stored list is ignored, never used as a key suffix.
    public static func isValidAdditionalID(_ id: String) -> Bool {
        guard id.utf8.count == 13, id.hasPrefix("m") else { return false }
        return id.dropFirst().unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// #138 (PR #219 round 2): a connection as a machine's usage import
    /// records it (`UsageLedgerMachineImport.Source`) and the web dashboard
    /// names it (`/api/dashboard-state` `source`): "first" for the first
    /// machine, "added:<id>" for an added one, nil for any other id. Here, not
    /// in the ledger, because the dashboard transport is also built without
    /// the ledger (scripts/test_peer_auth_recovery.py).
    public static func usageSource(connectionID: String) -> String? {
        if connectionID == primaryID { return "first" }
        return isValidAdditionalID(connectionID) ? "added:" + connectionID : nil
    }

    public static func newAdditionalID() -> String {
        "m" + String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12))
    }

    /// The additional machines, valid ids only, without repeats, every one
    /// kept (#125: no count cap; `perMachine` bounds each machine instead).
    public static func additionalIDs(_ defaults: UserDefaults) -> [String] {
        var seen = Set<String>()
        let stored = defaults.array(forKey: additionalIDsDefaultsKey) as? [String] ?? []
        return stored.filter { isValidAdditionalID($0) && seen.insert($0).inserted }
    }

    /// Every machine, the first one always first.
    public static func connectionIDs(_ defaults: UserDefaults) -> [String] {
        [primaryID] + additionalIDs(defaults)
    }

    /// Adds one machine. New machines start ON (they are read only once an
    /// address is entered) and with empty values. Nil only for an unusable
    /// or already listed id; the list itself is never full (#125).
    @discardableResult
    public static func addAdditional(_ defaults: UserDefaults, id: String = newAdditionalID()) -> String? {
        var ids = additionalIDs(defaults)
        guard isValidAdditionalID(id), !ids.contains(id) else { return nil }
        let keys = keys(for: id)
        for key in keys.all { defaults.removeObject(forKey: key) }
        defaults.set(true, forKey: keys.enabled)
        ids.append(id)
        defaults.set(ids, forKey: additionalIDsDefaultsKey)
        return id
    }

    /// Removes one additional machine and its preference keys. The first
    /// machine is never removed this way: its keys belong to the legacy
    /// connection and its switch also controls sharing.
    public static func removeAdditional(_ defaults: UserDefaults, id: String) {
        guard id != primaryID, isValidAdditionalID(id) else { return }
        let remaining = additionalIDs(defaults).filter { $0 != id }
        for key in keys(for: id).all { defaults.removeObject(forKey: key) }
        if remaining.isEmpty {
            defaults.removeObject(forKey: additionalIDsDefaultsKey)
        } else {
            defaults.set(remaining, forKey: additionalIDsDefaultsKey)
        }
    }

    /// The name an ADDITIONAL machine is shown by: the name given to it on
    /// this Mac, else (Linux collector only) the hostname it reports, else nil
    /// so the caller shows its neutral "Other Mac". Same order as the native
    /// `PeerStateClient.displayLabel`. The first machine keeps its own rules.
    public static func machineLabel(viewerName: String?, platform: String?, reportedName: String?) -> String? {
        PeerMachineName.sanitized(viewerName)
            ?? (platform == "linux" ? PeerState.reportedHostname(reportedName) : nil)
    }

    /// Rows from one machine, marked with the machine they came from.
    public static func tagged(_ sessions: [PeerSession], connectionID: String) -> [PeerSession] {
        sessions.map { row in
            var marked = row
            marked.peerConnectionID = connectionID
            return marked
        }
    }

    /// The machine a row came from; an unmarked row is the first machine's.
    public static func connectionID(of session: PeerSession) -> String {
        session.peerConnectionID ?? primaryID
    }

    /// Rows split by machine, machines in order of first appearance, each
    /// machine's rows in their original order. Profile grouping and name
    /// numbering then run per machine, so two machines' rows never merge.
    public static func groups(_ sessions: [PeerSession]) -> [PeerSessionGroup] {
        var order: [String] = []
        var rows: [String: [PeerSession]] = [:]
        for session in sessions {
            let id = connectionID(of: session)
            if rows[id] == nil { order.append(id) }
            rows[id, default: []].append(session)
        }
        return order.map { PeerSessionGroup(id: $0, sessions: rows[$0] ?? []) }
    }
}

/// One machine's visible rows.
public struct PeerSessionGroup: Identifiable, Equatable, Sendable {
    public let id: String
    public let sessions: [PeerSession]

    public init(id: String, sessions: [PeerSession]) {
        self.id = id
        self.sessions = sessions
    }
}
