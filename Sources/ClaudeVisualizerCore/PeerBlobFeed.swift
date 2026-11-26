import Foundation

/// Maps the peer Mac's decoded snapshot into session rows Blob World's local
/// `/state` response can carry — DISPLAY-ONLY, and in-memory only.
///
/// The peer-isolation contract holds: these rows are spliced into the loopback
/// `:7777` HTTP response by `BlobWorldHTTPServer` at request time and are NEVER
/// written into `~/Library/Application Support/visualizer/state.json` — the on-disk export stays
/// local-only, so the dashboard service the OTHER Mac polls (`:8077`, which
/// serves the disk file) can never echo peer data back and form an A↔B loop.
///
/// Ids are prefixed with `peer:` so a remote row can never collide with a local
/// session id in the scene's identity-keyed palettes/textures, and every row
/// carries `remote: true` plus the peer's machine label — Blob World renders
/// those names in grey so the two Macs' sessions are tellable apart.
public enum PeerBlobFeed {
    public static let idPrefix = "peer:"

    /// Non-recursive leaf, mirroring the export's two-level depth.
    public struct Child: Encodable, Equatable, Sendable {
        public let id: String
        public let displayName: String?
        public let status: String?
        public let children: [Child]

        public init(id: String, displayName: String?, status: String?, children: [Child] = []) {
            self.id = id
            self.displayName = displayName
            self.status = status
            self.children = children
        }
    }

    /// A peer background shell/monitor, re-exported in the local export's shape.
    public struct BackgroundTask: Encodable, Equatable, Sendable {
        public let id: String
        public let kind: String?
        public let label: String?
        public let process: String?
        public let cpuPercent: Double?

        public init(id: String, kind: String?, label: String?, process: String?, cpuPercent: Double?) {
            self.id = id
            self.kind = kind
            self.label = label
            self.process = process
            self.cpuPercent = cpuPercent
        }
    }

    public struct Session: Encodable, Equatable, Sendable {
        public let id: String
        public let provider: String?
        public let displayName: String?
        public let status: String?
        public let healthPhase: String?
        public let contextFraction: Double?
        public let contextCapacitySource: ContextCapacitySource?
        public let activeTools: [String]?
        public let machine: String
        public let remote: Bool
        public let children: [Child]
        public let backgroundTasks: [BackgroundTask]
        public var hermesConversation: HermesConversationMetadata? = nil
        public var displayNameSource: String? = nil
        /// The scene projects the peer rows a second time. Exact T3 names
        /// must still be identified as root sessions at that boundary.
        public var role: String? = nil
        /// `"linux"` for a Linux peer's row (P6), else absent (omitted when
        /// encoded, so a Mac peer's row is unchanged). It lets the Blob
        /// projection keep the label chosen here for this row only.
        public var peerPlatform: String? = nil
        /// True for a row of a machine read besides the first (#94), else
        /// absent (omitted when encoded). Like `peerPlatform`, it lets the
        /// Blob projection keep this row's `machine` label, so two read
        /// machines stay apart even when both are Macs.
        public var viewerNamed: Bool? = nil

        public init(
            id: String,
            provider: String?,
            displayName: String?,
            status: String?,
            healthPhase: String?,
            contextFraction: Double?,
            contextCapacitySource: ContextCapacitySource? = nil,
            activeTools: [String]?,
            machine: String,
            remote: Bool = true,
            children: [Child] = [],
            backgroundTasks: [BackgroundTask] = []
        ) {
            self.id = id
            self.provider = provider
            self.displayName = displayName
            self.status = status
            self.healthPhase = healthPhase
            self.contextFraction = contextFraction
            self.contextCapacitySource = contextCapacitySource
            self.activeTools = activeTools
            self.machine = machine
            self.remote = remote
            self.children = children
            self.backgroundTasks = backgroundTasks
        }
    }

    /// Rows worth rendering as blobs, filtered through the SAME chokepoint the
    /// dashboard's peer pane uses (`PeerRules.visibleSessions`): dead rows and
    /// rows the peer never actually observed are dropped — otherwise the
    /// machine that RUNS the sessions would see every live blob duplicated by
    /// the peer's empty "unknown" echo of it.
    ///
    /// `connectionID` (#94) is set only for a machine read BESIDES the first:
    /// its ids gain `<connectionID>:` after the prefix, so two machines' rows
    /// never share an id, and it is marked `viewerNamed`. Nil keeps the first
    /// machine's ids exactly as before. Since #138 every machine, the first
    /// included, is named by `PeerMachineNaming.label` (the name given on this
    /// Mac first, for a Mac too); the first is marked `viewerNamed` once it
    /// has a name given here.
    public static func sessions(
        from state: PeerState?,
        fallbackMachineLabel: String = PeerMachineNaming.fallbackLabel,
        viewerLabel: String? = nil,
        connectionID: String? = nil
    ) -> [Session] {
        guard let state else { return [] }
        // #138: every machine, the first included, is named by one rule: the
        // name the owner gave it on this Mac, else (Linux only) its reported
        // hostname, else the neutral "Other machine". A Mac's fixed wire
        // label "Other Mac" is never shown.
        let linux = state.platform == "linux"
        let machine = PeerMachineNaming.label(viewerName: viewerLabel, platform: state.platform,
                                              reportedName: state.machineName) ?? fallbackMachineLabel
        let viewerNamed = connectionID != nil || PeerMachineName.sanitized(viewerLabel) != nil
        let idPrefix = Self.idPrefix + (connectionID.map { $0 + ":" } ?? "")
        let rows = PeerRules.visibleSessions(state.sessions)
        let names = SessionLabelDisambiguator.labels(rows.filter { !$0.hasExactT3Title }.map {
            .init(key: $0.id, label: $0.name, startedAt: $0.timestamps?.startedAt)
        })
        return rows.map { row in
            var session = Session(
                id: idPrefix + row.id,
                provider: row.provider,
                displayName: names[row.id] ?? row.name,
                status: row.status,
                healthPhase: row.healthPhase,
                contextFraction: row.contextFraction,
                contextCapacitySource: row.contextCapacitySource,
                activeTools: row.activeTools,
                machine: machine,
                children: (row.children ?? [])
                    .filter { $0.status != "dead" }
                    .map { child in
                        Child(
                            id: idPrefix + child.id,
                            displayName: child.displayName,
                            status: child.status
                        )
                    },
                backgroundTasks: (row.backgroundTasks ?? [])
                    .filter { $0.process != "exited" }
                    .map { task in
                        BackgroundTask(
                            id: idPrefix + task.id,
                            kind: task.kind,
                            label: task.label,
                            process: task.process,
                            cpuPercent: task.cpuPercent
                        )
                    }
            )
            session.hermesConversation = row.hermesConversation
            if row.hasExactT3Title {
                session.role = "session"
                session.displayNameSource = "t3"
            }
            if linux { session.peerPlatform = "linux" }
            if viewerNamed { session.viewerNamed = true }
            return session
        }
    }
}
