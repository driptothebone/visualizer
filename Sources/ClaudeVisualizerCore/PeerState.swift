import Foundation

private enum JSONComplexityPreflight {
    static func validate(_ data: Data) -> Bool {
        var scanner = Scanner(bytes: Array(data))
        return scanner.validate()
    }

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0
        var nodes = 0

        mutating func validate() -> Bool {
            skipWhitespace()
            guard parseValue(depth: 0) else { return false }
            skipWhitespace()
            return index == bytes.count
        }

        mutating func parseValue(depth: Int) -> Bool {
            skipWhitespace()
            guard index < bytes.count else { return false }
            switch bytes[index] {
            case 0x7B: return parseObject(depth: depth)       // {
            case 0x5B: return parseArray(depth: depth)        // [
            case 0x22: return addNode() && parseString()
            case 0x74: return addNode() && consumeLiteral("true")
            case 0x66: return addNode() && consumeLiteral("false")
            case 0x6E: return addNode() && consumeLiteral("null")
            case 0x2D, 0x30...0x39: return addNode() && parseNumberToken()
            default: return false
            }
        }

        mutating func parseObject(depth: Int) -> Bool {
            guard depth <= DomainTiming.Peer.maxDecodedNestingDepth, addNode() else { return false }
            index += 1
            skipWhitespace()
            if consume(0x7D) { return true }
            var entries = 0
            while true {
                entries += 1
                guard entries <= DomainTiming.Peer.maxDecodedContainerEntries,
                      addNode(), parseString() else { return false }
                skipWhitespace()
                guard consume(0x3A), parseValue(depth: depth + 1) else { return false }
                skipWhitespace()
                if consume(0x7D) { return true }
                guard consume(0x2C) else { return false }
                skipWhitespace()
            }
        }

        mutating func parseArray(depth: Int) -> Bool {
            guard depth <= DomainTiming.Peer.maxDecodedNestingDepth, addNode() else { return false }
            index += 1
            skipWhitespace()
            if consume(0x5D) { return true }
            var entries = 0
            while true {
                entries += 1
                guard entries <= DomainTiming.Peer.maxDecodedContainerEntries,
                      parseValue(depth: depth + 1) else { return false }
                skipWhitespace()
                if consume(0x5D) { return true }
                guard consume(0x2C) else { return false }
                skipWhitespace()
            }
        }

        mutating func parseString() -> Bool {
            guard consume(0x22) else { return false }
            var wireBytes = 0
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x22 {
                    index += 1
                    return true
                }
                guard byte >= 0x20 else { return false }
                index += 1
                wireBytes += 1
                if byte == 0x5C {
                    guard index < bytes.count else { return false }
                    let escaped = bytes[index]
                    index += 1
                    wireBytes += 1
                    if escaped == 0x75 {
                        guard index + 4 <= bytes.count,
                              bytes[index..<(index + 4)].allSatisfy(Self.isHex) else { return false }
                        index += 4
                        wireBytes += 4
                    } else if ![0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74].contains(escaped) {
                        return false
                    }
                }
                guard wireBytes <= DomainTiming.Peer.maxDecodedStringBytes else { return false }
            }
            return false
        }

        mutating func parseNumberToken() -> Bool {
            let start = index
            while index < bytes.count,
                  [0x2B, 0x2D, 0x2E, 0x45, 0x65].contains(bytes[index])
                    || (0x30...0x39).contains(bytes[index]) {
                index += 1
            }
            return index > start
        }

        mutating func consumeLiteral(_ literal: StaticString) -> Bool {
            let expected = Array(String(describing: literal).utf8)
            guard index + expected.count <= bytes.count,
                  Array(bytes[index..<(index + expected.count)]) == expected else { return false }
            index += expected.count
            return true
        }

        mutating func addNode() -> Bool {
            nodes += 1
            return nodes <= DomainTiming.Peer.maxDecodedTotalNodes
        }

        mutating func consume(_ byte: UInt8) -> Bool {
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }

        mutating func skipWhitespace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) {
                index += 1
            }
        }

        static func isHex(_ byte: UInt8) -> Bool {
            (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
        }
    }
}

/// Decoded snapshot of ANOTHER machine's `state.json`, fetched over Tailscale
/// from that machine's externally-run dashboard service (`GET /api/state`).
///
/// This is a deliberately SEPARATE type from `ClaudeSession`, never converted
/// into one. That is the whole safety design: remote rows physically cannot
/// reach the local hook-block name matching, `RecentSessionEventStore`,
/// `NotificationManager`, the weekly accumulator, or this app's own export,
/// because none of those accept this type. Every one of those would misbehave on
/// remote data — the owner runs the same repo names on both machines, so
/// display-name matching would cross-contaminate, and the weekly accumulator's
/// high-water marks are persisted with no downward path.
///
/// Decoding is deliberately TOLERANT: every field is optional. The two machines
/// are installed by hand from a staged zip with no auto-update, so they will
/// routinely run different builds — schema drift is the normal case, not an edge
/// case, and a missing or added field must degrade a row rather than drop the
/// whole snapshot.
public struct PeerState: Decodable, Equatable, Sendable {
    public let schemaVersion: Int?
    /// The peer machine's own name, so remote rows can be tagged with something
    /// human ("Studio Mac") rather than an IP. Absent on peers running a
    /// build older than s100 — callers fall back to the configured address.
    public let machineName: String?
    public let generatedAt: Date?
    public let sessions: [PeerSession]
    public let rateLimits: [String: PeerRateLimits]?
    public let weekly: [String: PeerWeekly]?
    /// The peer's GLM/Kimi capacity observations (s126). Account-level facts,
    /// like `rateLimits`: a Mac with no GLM/Kimi connector of its own shows the
    /// peer's windows instead of nothing (`PeerRules.sharedCapacityObservation`).
    public let capacity: [String: PeerCapacity]?
    /// The peer's prepaid balances (s126), keyed by provider (`deepseek`).
    public let balances: [String: PeerBalance]?
    public let nousUsageWindow: NousUsageWindowObservation?
    /// The operating system the peer's listener runs on (P6, additive). Only
    /// the Linux collector sends it (`"linux"`); a Mac peer sends nothing, so
    /// absent means unknown, never "a Mac". Values outside
    /// `knownPlatforms` read as absent.
    public let platform: String?
    /// Linux session readers without a current observation. An older peer
    /// reports no failures. This says nothing about network reachability.
    public let unreadProviders: [String]
    /// Of those, which readers are still running rather than unavailable.
    public let readingProviders: [String]

    /// Apply the same allowlist on send and receive. Keep valid siblings
    /// when a newer peer adds a tool, and never retain arbitrary labels.
    static func linuxUnreadProviders<Element>(_ values: [Element], platform: String?,
                                             id: (Element) -> String?) -> [String] {
        guard platform == "linux", values.count <= DomainTiming.Peer.maxDecodedProviderEntries else { return [] }
        return Set(values.compactMap(id).compactMap { SessionProvider(rawValue: $0)?.rawValue }).sorted()
    }

    /// Platforms a peer may name. Anything else is unknown.
    public static let knownPlatforms: Set<String> = ["linux", "macos"]

    public init(
        schemaVersion: Int? = nil,
        machineName: String? = nil,
        generatedAt: Date? = nil,
        sessions: [PeerSession] = [],
        rateLimits: [String: PeerRateLimits]? = nil,
        weekly: [String: PeerWeekly]? = nil,
        capacity: [String: PeerCapacity]? = nil,
        balances: [String: PeerBalance]? = nil,
        nousUsageWindow: NousUsageWindowObservation? = nil,
        platform: String? = nil,
        unreadProviders: [String] = [],
        readingProviders: [String] = []
    ) {
        self.schemaVersion = schemaVersion
        self.machineName = machineName
        self.generatedAt = generatedAt
        self.sessions = sessions
        self.rateLimits = rateLimits
        self.weekly = weekly
        self.capacity = capacity
        self.balances = balances
        self.nousUsageWindow = nousUsageWindow
        self.platform = platform.flatMap { Self.knownPlatforms.contains($0) ? $0 : nil }
        self.unreadProviders = Self.linuxUnreadProviders(unreadProviders, platform: self.platform) { $0 }
        self.readingProviders = Self.linuxUnreadProviders(readingProviders, platform: self.platform) { $0 }
            .filter(self.unreadProviders.contains)
    }

    /// The peer's own machine name, when this Mac may show it: only a Linux
    /// collector reports a name meant for display (its hostname). A Mac peer
    /// is named on the viewing Mac (1.5.16) and its listener sends the fixed
    /// "Other Mac", so this is nil for every Mac peer, old or new. A name that
    /// fails `PeerMachineName.sanitized`, or the fixed labels themselves, is
    /// nil too: the caller falls back to its own neutral label.
    public var reportedMachineLabel: String? {
        guard platform == "linux" else { return nil }
        return Self.reportedHostname(machineName)
    }

    /// A Linux peer's hostname when it may be shown: it passes
    /// `PeerMachineName.sanitized` and is not one of the fixed labels.
    public static func reportedHostname(_ raw: String?) -> String? {
        guard let name = PeerMachineName.sanitized(raw),
              // The fixed wire label and the neutral display labels (#138,
              // `PeerMachineNaming.placeholderLabels`) are never a name.
              !["Other Mac", "This Mac", "Other machine", "Other machines"].contains(name) else { return nil }
        return name
    }

    /// The one naming rule for a Linux peer on this Mac: the name the owner
    /// gave it here, else the hostname it reports, else nil (the caller shows
    /// its neutral "Other machine", #138). The native tags, the web dashboard re-export
    /// and the Blob World feed all use it. A Mac peer is never named by this.
    public static func linuxPeerLabel(viewerName: String?, reportedName: String?) -> String? {
        PeerMachineName.sanitized(viewerName) ?? reportedHostname(reportedName)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)
        // Additive (P6). A wrong-typed or unknown value is unknown, never a
        // reason to lose the snapshot.
        platform = (try? c.decodeIfPresent(String.self, forKey: .platform))
            .flatMap { Self.knownPlatforms.contains($0) ? $0 : nil }
        let unread = try? c.decode([FailableDecodable<String>].self, forKey: .unreadProviders)
        unreadProviders = Self.linuxUnreadProviders(unread ?? [], platform: platform, id: \.value)
        let reading = try? c.decode([FailableDecodable<String>].self, forKey: .readingProviders)
        readingProviders = Self.linuxUnreadProviders(reading ?? [], platform: platform, id: \.value)
            .filter(unreadProviders.contains)
        // An over-long machine name is a row LABEL, not a reason to lose the
        // snapshot — treat it as absent and let callers fall back, exactly as
        // they already do for a peer too old to send one.
        let decodedMachineName = try? c.decodeIfPresent(String.self, forKey: .machineName)
        machineName = Self.isBoundedString(decodedMachineName) ? decodedMachineName : nil
        generatedAt = try? c.decodeIfPresent(Date.self, forKey: .generatedAt)
        nousUsageWindow = try? c.decodeIfPresent(NousUsageWindowObservation.self, forKey: .nousUsageWindow)
        // Decode rows ELEMENT-WISE. Decoding the array as one unit means a single
        // malformed row takes every other row with it — the opposite of the
        // tolerance this type promises, and the likely outcome the first time the
        // two hand-installed builds drift apart.
        let decodedSessions = (try? c.decodeIfPresent(
            [FailableDecodable<PeerSession>].self, forKey: .sessions
        )) ?? []
        guard decodedSessions.count <= DomainTiming.Peer.maxDecodedSessions else {
            throw DecodingError.dataCorruptedError(
                forKey: .sessions,
                in: c,
                debugDescription: "Peer session count exceeds the decode limit"
            )
        }
        // Clamp per row. A row over a per-session bound loses the excess (or, if
        // its own identity is malformed, loses itself) — it never takes the rest
        // of the snapshot with it. The whole-payload guards above (byte ceiling,
        // complexity preflight, session count) still reject outright, because an
        // absurdly large payload is abuse rather than version drift.
        let boundedRows = decodedSessions.compactMap(\.value).compactMap(\.boundedForPeerDisplay)
        // P6: the Linux-only rows (route, backend) are shown for a Linux peer
        // only. The mark is not on the wire; it follows the document's own
        // `platform`, so a Mac peer's rows stay exactly as before.
        sessions = platform == "linux"
            ? boundedRows.map { row in var marked = row; marked.onLinuxPeer = true; return marked }
            : boundedRows
        // Same per-entry tolerance for the dictionaries: decoded as one unit, a
        // single wrong-typed field in ONE provider's windows silently dropped the
        // ENTIRE dict — the quota merge (the whole point of the peer exception)
        // vanished while the session rows kept rendering (s101 re-audit).
        let decodedRateLimits = (try? c.decodeIfPresent(
            [String: FailableDecodable<PeerRateLimits>].self, forKey: .rateLimits
        ))
        let decodedWeekly = (try? c.decodeIfPresent(
            [String: FailableDecodable<PeerWeekly>].self, forKey: .weekly
        ))
        guard (decodedRateLimits?.count ?? 0) <= DomainTiming.Peer.maxDecodedProviderEntries,
              (decodedWeekly?.count ?? 0) <= DomainTiming.Peer.maxDecodedProviderEntries,
              decodedRateLimits?.keys.allSatisfy(Self.isBoundedString) ?? true,
              decodedWeekly?.keys.allSatisfy(Self.isBoundedString) ?? true else {
            throw DecodingError.dataCorruptedError(
                forKey: .rateLimits,
                in: c,
                debugDescription: "Peer provider data exceeds the decode limits"
            )
        }
        let boundedRateLimits = decodedRateLimits?.compactMapValues(\.value)
        guard boundedRateLimits?.values.allSatisfy({ limits in
            Self.isBoundedString(limits.weeklySource)
                && Self.isBoundedString(limits.weeklyAccountFingerprint)
        }) ?? true else {
            throw DecodingError.dataCorruptedError(
                forKey: .rateLimits,
                in: c,
                debugDescription: "Peer quota metadata exceeds the decoded string limit"
            )
        }
        rateLimits = boundedRateLimits
        weekly = decodedWeekly?.compactMapValues(\.value)
        // Capacity and balances are display enrichments: an oversized or
        // unreadable block loses ITSELF, never the sessions or the quota above.
        capacity = Self.boundedEntries(
            (try? c.decodeIfPresent([String: FailableDecodable<PeerCapacity>].self, forKey: .capacity))?
                .compactMapValues(\.value)
        )?.compactMapValues(\.boundedForPeerDisplay)
        balances = Self.boundedEntries(
            (try? c.decodeIfPresent([String: FailableDecodable<PeerBalance>].self, forKey: .balances))?
                .compactMapValues(\.value)
        )?.compactMapValues(\.boundedForPeerDisplay)
    }

    private static func boundedEntries<Value>(_ entries: [String: Value]?) -> [String: Value]? {
        guard let entries,
              entries.count <= DomainTiming.Peer.maxDecodedProviderEntries,
              entries.keys.allSatisfy(isBoundedString) else { return nil }
        return entries
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, machineName, generatedAt, sessions, rateLimits, weekly, capacity, balances, nousUsageWindow
        case platform, unreadProviders, readingProviders
    }

    /// A JSON decoder configured for this app's export format.
    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func decode(_ data: Data) throws -> PeerState {
        guard data.count <= DomainTiming.Peer.maxPayloadBytes else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: [],
                debugDescription: "Peer payload exceeds the wire-byte limit"
            ))
        }
        guard JSONComplexityPreflight.validate(data) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: [],
                debugDescription: "Peer payload exceeds decoded complexity limits"
            ))
        }
        return try makeDecoder().decode(PeerState.self, from: data)
    }
    fileprivate static func isBoundedString(_ value: String?) -> Bool {
        value?.utf8.count ?? 0 <= DomainTiming.Peer.maxDecodedStringBytes
    }
}

/// Decodes one element, or nothing, without failing its container. Lets a peer
/// snapshot lose a single unreadable row instead of the whole list.
struct FailableDecodable<Wrapped: Decodable>: Decodable {
    let value: Wrapped?

    init(from decoder: Decoder) throws {
        value = try? Wrapped(from: decoder)
    }
}

public struct PeerSession: Decodable, Equatable, Sendable, Identifiable {
    public var hermesConversation: HermesConversationMetadata? = nil
    public private(set) var hasExactT3Title = false
    public let id: String
    public let provider: String?
    public let displayName: String?
    public let role: String?
    public let status: String?
    public let operationalState: String?
    public let goalActive: Bool?
    public let goalObjective: String?
    public let shellCount: Int?
    public let monitorCount: Int?
    public let cwd: String?
    public let model: String?
    /// The model's backend (P6, additive), as the peer read it: Hermes'
    /// recorded provider id, for example. A separate fact from `provider`
    /// (the tool) and `model`; absent means unknown and is never filled from
    /// either. Decoding is lossy: a wrong-typed value costs itself, not the row.
    public var backendProvider: String?
    /// True when the row came from a Linux peer's document (P6). Not on the
    /// wire: `PeerState` sets it from the document's `platform`, and the
    /// native row shows the route and backend lines only when it is set, so a
    /// Mac peer's rows render exactly as before.
    public var onLinuxPeer: Bool = false
    /// Which of this Mac's peer connections the row came from (#94). Not on
    /// the wire and never decoded: the viewing Mac sets it
    /// (`PeerConnectionList.tagged`) so each row keeps its own machine's tag.
    /// Nil is the first (legacy) connection.
    public var peerConnectionID: String? = nil
    /// Readable route of the latest call (Hermes, s129, additive).
    public var route: String?
    /// Primary vs fallback (Hermes, s129, additive). Its decoder never throws,
    /// so a drifted block costs itself, never the row.
    public var routing: PeerRouting?
    public let contextUsed: Int?
    public let contextLimit: Int?
    public let contextCapacitySource: ContextCapacitySource?
    public let contextFraction: Double?
    public let healthPhase: String?
    /// `var` so `boundedForPeerDisplay` can clamp them on a copy of the row
    /// instead of rebuilding it and silently losing a field added later.
    public var activeTools: [String]?
    public let tokens: PeerTokens?
    public let costs: PeerCosts?
    public let toolCounts: [String: Int]?
    public let toolCallCount: Int?
    public let activeSeconds: Double?
    public let currentTaskSeconds: Double?
    public let timestamps: PeerTimestamps?
    /// Child agents/rollouts. Deliberately a LEAF type, not `[PeerSession]`:
    /// the export is exactly two levels deep (a child always carries
    /// `children: []`), and an unbounded recursive `Decodable` over remote input
    /// is a stack-exhaustion vector for no gain.
    public var children: [PeerChild]?
    /// Open background shells/monitors (s125, additive) — Blob World robots.
    /// A leaf type like `children`, clamped by `boundedForPeerDisplay`.
    public var backgroundTasks: [PeerBackgroundTask]?
    /// The tool's own lifecycle where its source records one (#11: T3's
    /// Antigravity threads). Anything but a known raw value is absent.
    public var lifecycle: SessionLifecycle? = nil

    public init(
        id: String,
        provider: String? = nil,
        displayName: String? = nil,
        role: String? = nil,
        status: String? = nil,
        operationalState: String? = nil,
        goalActive: Bool? = nil,
        goalObjective: String? = nil,
        shellCount: Int? = nil,
        monitorCount: Int? = nil,
        cwd: String? = nil,
        model: String? = nil,
        route: String? = nil,
        routing: PeerRouting? = nil,
        contextUsed: Int? = nil,
        contextLimit: Int? = nil,
        contextCapacitySource: ContextCapacitySource? = nil,
        contextFraction: Double? = nil,
        healthPhase: String? = nil,
        activeTools: [String]? = nil,
        tokens: PeerTokens? = nil,
        costs: PeerCosts? = nil,
        toolCounts: [String: Int]? = nil,
        toolCallCount: Int? = nil,
        activeSeconds: Double? = nil,
        currentTaskSeconds: Double? = nil,
        timestamps: PeerTimestamps? = nil,
        children: [PeerChild]? = nil,
        backgroundTasks: [PeerBackgroundTask]? = nil,
        backendProvider: String? = nil
    ) {
        self.id = id
        self.provider = provider
        self.backendProvider = backendProvider
        self.displayName = displayName
        self.role = role
        self.status = status
        self.operationalState = operationalState
        self.goalActive = goalActive
        self.goalObjective = goalObjective
        self.shellCount = shellCount
        self.monitorCount = monitorCount
        self.cwd = cwd
        self.model = model
        self.route = route
        self.routing = routing
        self.contextUsed = contextUsed
        self.contextLimit = contextLimit
        self.contextCapacitySource = contextCapacitySource
        self.contextFraction = contextFraction
        self.healthPhase = healthPhase
        self.activeTools = activeTools
        self.tokens = tokens
        self.costs = costs
        self.toolCounts = toolCounts.map { counts in
            Dictionary(uniqueKeysWithValues: counts.filter {
                !$0.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                    PeerState.isBoundedString($0.key) && $0.value >= 0
            }.sorted { $0.key < $1.key }.prefix(DomainTiming.Peer.maxDecodedActiveToolsPerSession).map { ($0.key, $0.value) })
        }
        self.toolCallCount = toolCallCount
        self.activeSeconds = activeSeconds
        self.currentTaskSeconds = currentTaskSeconds
        self.timestamps = timestamps
        self.children = children
        self.backgroundTasks = backgroundTasks
    }

    private enum CodingKeys: String, CodingKey {
        case id, provider, displayName, role, status, operationalState, goalActive, goalObjective
        case shellCount, monitorCount, cwd, model, route, routing
        case contextUsed, contextLimit, contextCapacitySource, contextFraction, healthPhase
        case activeTools, tokens, costs, toolCounts, toolCallCount, activeSeconds, currentTaskSeconds
        case timestamps, children, backgroundTasks, hermesConversation
        case backendProvider, displayNameSource, lifecycle
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(String.self, forKey: .id),
            provider: try values.decodeIfPresent(String.self, forKey: .provider),
            displayName: try values.decodeIfPresent(String.self, forKey: .displayName),
            role: try values.decodeIfPresent(String.self, forKey: .role),
            status: try values.decodeIfPresent(String.self, forKey: .status),
            operationalState: try values.decodeIfPresent(String.self, forKey: .operationalState),
            goalActive: try values.decodeIfPresent(Bool.self, forKey: .goalActive),
            goalObjective: try values.decodeIfPresent(String.self, forKey: .goalObjective),
            // Untrusted display counts: a wrong type, a negative value or more
            // than one row can hold is absent, never the whole row (#42 security).
            shellCount: PeerSession.boundedBackgroundCount(values, .shellCount),
            monitorCount: PeerSession.boundedBackgroundCount(values, .monitorCount),
            cwd: try values.decodeIfPresent(String.self, forKey: .cwd),
            model: try values.decodeIfPresent(String.self, forKey: .model),
            route: try values.decodeIfPresent(String.self, forKey: .route),
            routing: try values.decodeIfPresent(PeerRouting.self, forKey: .routing),
            contextUsed: try values.decodeIfPresent(Int.self, forKey: .contextUsed),
            contextLimit: try values.decodeIfPresent(Int.self, forKey: .contextLimit),
            contextCapacitySource: try values.decodeIfPresent(ContextCapacitySource.self, forKey: .contextCapacitySource),
            contextFraction: try values.decodeIfPresent(Double.self, forKey: .contextFraction),
            healthPhase: try values.decodeIfPresent(String.self, forKey: .healthPhase),
            activeTools: try values.decodeIfPresent([String].self, forKey: .activeTools),
            tokens: try values.decodeIfPresent(PeerTokens.self, forKey: .tokens),
            costs: try values.decodeIfPresent(PeerCosts.self, forKey: .costs),
            // New optional detail is lossy on schema drift, never the whole session.
            toolCounts: try? values.decodeIfPresent([String: Int].self, forKey: .toolCounts),
            toolCallCount: try values.decodeIfPresent(Int.self, forKey: .toolCallCount),
            activeSeconds: try values.decodeIfPresent(Double.self, forKey: .activeSeconds),
            currentTaskSeconds: try values.decodeIfPresent(Double.self, forKey: .currentTaskSeconds),
            timestamps: try values.decodeIfPresent(PeerTimestamps.self, forKey: .timestamps),
            children: try values.decodeIfPresent([PeerChild].self, forKey: .children),
            backgroundTasks: try values.decodeIfPresent([PeerBackgroundTask].self, forKey: .backgroundTasks),
            backendProvider: try? values.decodeIfPresent(String.self, forKey: .backendProvider)
        )
        hasExactT3Title = (try? values.decode(String.self, forKey: .displayNameSource)) == "t3"
            && T3DashboardTitles.isProvider(provider) && displayName.map(T3DashboardTitles.allowsTitle) == true
        if provider == "hermes" {
            hermesConversation = try? values.decodeIfPresent(HermesConversationMetadata.self, forKey: .hermesConversation)
        }
        // Optional detail: a wrong type or an unknown value is absent, never
        // the whole row.
        lifecycle = ((try? values.decodeIfPresent(String.self, forKey: .lifecycle)) ?? nil)
            .flatMap(SessionLifecycle.init(rawValue:))
    }

    /// A peer's shell or monitor count, kept only within
    /// 0...`maxDecodedBackgroundTasksPerSession`; anything else is absent.
    private static func boundedBackgroundCount(_ values: KeyedDecodingContainer<CodingKeys>,
                                               _ key: CodingKeys) -> Int? {
        guard let count = (try? values.decodeIfPresent(Int.self, forKey: key)) ?? nil,
              (0...DomainTiming.Peer.maxDecodedBackgroundTasksPerSession).contains(count) else { return nil }
        return count
    }

    /// An unnamed session gets a tool label. Its id stays internal.
    public var name: String {
        if let hermesConversation { return hermesConversation.rowName }
        if let displayName, !displayName.isEmpty { return displayName }
        return SessionFolderName.generic(provider: provider ?? "")
    }

    public var isDead: Bool { status == "dead" }

    /// This row, clamped to the decode bounds — or nil when the row itself is
    /// unusable and should be dropped.
    ///
    /// Bounding remote input is not negotiable, but WHERE the failure lands is.
    /// This used to be a plain `Bool` fed through `sessions.allSatisfy`, so one
    /// row over one limit threw away the ENTIRE snapshot: every row, every
    /// provider, and the shared quota with it. That happened in practice — a
    /// long-lived Hermes session accrued 69 children against a 64 ceiling and
    /// the other Mac went blank, with the export still serving HTTP 200.
    ///
    /// That is the exact outcome this type's own contract forbids: the two Macs
    /// run hand-installed builds with no auto-update, so drift is the NORMAL
    /// case and one unreadable row must degrade, not delete the snapshot. So an
    /// oversized COLLECTION is now truncated (the bound is about how much we
    /// retain, and a prefix satisfies it exactly as well), and only a row whose
    /// own identity/labels are malformed is dropped — alone.
    ///
    /// Hermes no longer has the historical 24-child roster cap. Producers apply
    /// the live export budget; this is a separate hostile-peer safety bound.
    fileprivate var boundedForPeerDisplay: PeerSession? {
        let strings = [
            id, provider, displayName, role, status, operationalState,
            goalObjective, cwd, model, healthPhase,
        ]
        guard strings.allSatisfy(PeerState.isBoundedString) else { return nil }

        var bounded = self
        // Mutate a copy rather than rebuilding the row field by field: a
        // reconstruction silently drops any field added later.
        if !PeerState.isBoundedString(route) { bounded.route = nil }
        // A blank or over-long backend is unknown; it costs itself, not the row.
        if let backend = backendProvider,
           backend.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !PeerState.isBoundedString(backend) {
            bounded.backendProvider = nil
        }
        if let routing, !routing.isWithinDecodeBounds { bounded.routing = nil }
        if let tools = activeTools {
            bounded.activeTools = Array(
                tools.filter(PeerState.isBoundedString)
                    .prefix(DomainTiming.Peer.maxDecodedActiveToolsPerSession)
            )
        }
        let validKids = (children ?? []).filter { child in
            [child.id, child.displayName, child.role, child.status]
                .allSatisfy(PeerState.isBoundedString)
        }
        let validTasks = (backgroundTasks ?? []).filter { task in
            task.process != "exited" &&
                [task.id, task.kind, task.label, task.process].allSatisfy(PeerState.isBoundedString)
        }
        let selection = BlobWorldLiveBudget.selection(
            childLive: validKids.map { $0.status != "dead" },
            taskLive: validTasks.map { $0.process != "exited" },
            childIsWorking: { validKids[$0].isWorking }
        )
        let liveIndices = Set(selection.children)
        if children != nil {
            bounded.children = Array(
                validKids.enumerated().filter { index, child in
                    child.status == "dead" || liveIndices.contains(index)
                }
                .sorted { lhs, rhs in
                    if (lhs.element.status == "dead") != (rhs.element.status == "dead") {
                        return rhs.element.status == "dead"
                    }
                    return lhs.offset < rhs.offset
                }
                .prefix(DomainTiming.Peer.maxDecodedChildrenPerSession)
                .sorted { $0.offset < $1.offset }
                .map(\.element)
            )
        }
        if backgroundTasks != nil {
            bounded.backgroundTasks = selection.tasks.map { validTasks[$0] }
        }
        return bounded
    }

    /// The root timer belongs to its own working turn. Ignore child-derived
    /// timestamps left by older senders during an agents-only phase.
    public var runTimerStart: Date? {
        guard !isDead, PeerRules.operationalAvailability(self) == .working else { return nil }
        return timestamps?.currentTaskStartedAt
    }
}

/// A peer row's primary-vs-fallback block (s129). Decoding never throws: a
/// wrong-typed field loses itself, a non-object block reads as empty.
public struct PeerRouting: Decodable, Equatable, Sendable {
    public let onFallback: Bool?
    public let position: Int?
    public let chainLength: Int?
    public let primaryModel: String?
    public let primaryRoute: String?
    public let servedModel: String?
    public let servedRoute: String?

    public init(
        onFallback: Bool?,
        position: Int? = nil,
        chainLength: Int? = nil,
        primaryModel: String? = nil,
        primaryRoute: String? = nil,
        servedModel: String? = nil,
        servedRoute: String? = nil
    ) {
        self.onFallback = onFallback
        self.position = position
        self.chainLength = chainLength
        self.primaryModel = primaryModel
        self.primaryRoute = primaryRoute
        self.servedModel = servedModel
        self.servedRoute = servedRoute
    }

    private enum CodingKeys: String, CodingKey {
        case onFallback, position, chainLength, primaryModel, primaryRoute, servedModel, servedRoute
    }

    public init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        func string(_ key: CodingKeys) -> String? { (try? c?.decodeIfPresent(String.self, forKey: key)) ?? nil }
        func int(_ key: CodingKeys) -> Int? { (try? c?.decodeIfPresent(Int.self, forKey: key)) ?? nil }
        onFallback = (try? c?.decodeIfPresent(Bool.self, forKey: .onFallback)) ?? nil
        position = int(.position)
        chainLength = int(.chainLength)
        primaryModel = string(.primaryModel)
        primaryRoute = string(.primaryRoute)
        servedModel = string(.servedModel)
        servedRoute = string(.servedRoute)
    }

    fileprivate var isWithinDecodeBounds: Bool {
        [primaryModel, primaryRoute, servedModel, servedRoute].allSatisfy(PeerState.isBoundedString)
    }

    /// "Fallback · DeepSeek API · deepseek-flash", or nil when not on one.
    public var summary: String? {
        guard onFallback == true else { return nil }
        return (["Fallback", servedRoute, servedModel] as [String?])
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}

public struct PeerTokens: Decodable, Equatable, Sendable {
    public let total: Int?
    public let weekly: Int?
    public init(total: Int? = nil, weekly: Int? = nil) {
        self.total = total
        self.weekly = weekly
    }
}

public struct PeerCosts: Decodable, Equatable, Sendable {
    public let totalUSD: Double?
    public let weeklyUSD: Double?
    public init(totalUSD: Double? = nil, weeklyUSD: Double? = nil) {
        self.totalUSD = totalUSD
        self.weeklyUSD = weeklyUSD
    }
}

public struct PeerTimestamps: Decodable, Equatable, Sendable {
    public var sourceObservedAt: Date? = nil
    public let startedAt: Date?
    public let lastActiveAt: Date?
    public let currentTaskStartedAt: Date?
    /// When the row's session ENDED (a Hermes session closed by its profile);
    /// an ended session is not one the owner is mid-conversation with.
    public let endedAt: Date?
    public let diedAt: Date?
    public init(
        startedAt: Date? = nil,
        lastActiveAt: Date? = nil,
        currentTaskStartedAt: Date? = nil,
        endedAt: Date? = nil,
        diedAt: Date? = nil
    ) {
        self.startedAt = startedAt
        self.lastActiveAt = lastActiveAt
        self.currentTaskStartedAt = currentTaskStartedAt
        self.endedAt = endedAt
        self.diedAt = diedAt
    }

    private enum CodingKeys: String, CodingKey {
        case startedAt, lastActiveAt, currentTaskStartedAt, endedAt, diedAt, sourceObservedAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(startedAt: try values.decodeIfPresent(Date.self, forKey: .startedAt),
                  lastActiveAt: try values.decodeIfPresent(Date.self, forKey: .lastActiveAt),
                  currentTaskStartedAt: try values.decodeIfPresent(Date.self, forKey: .currentTaskStartedAt),
                  endedAt: try values.decodeIfPresent(Date.self, forKey: .endedAt),
                  diedAt: try values.decodeIfPresent(Date.self, forKey: .diedAt))
        sourceObservedAt = try? values.decodeIfPresent(Date.self, forKey: .sourceObservedAt)
    }
}

public struct PeerWeekly: Decodable, Equatable, Sendable {
    public let tokens: Int?
    public let costUSD: Double?
    public let activeSeconds: Double?
    public init(tokens: Int? = nil, costUSD: Double? = nil, activeSeconds: Double? = nil) {
        self.tokens = tokens
        self.costUSD = costUSD
        self.activeSeconds = activeSeconds
    }
}

public struct PeerRateLimits: Decodable, Equatable, Sendable {
    public let fiveHour: PeerRateWindow?
    public let weekly: PeerRateWindow?
    public let fableWeekly: PeerRateWindow?
    public let weeklySource: String?
    public let weeklyFetchedAt: Date?
    public let weeklyAccountFingerprint: String?
    public let failureCode: String?
    private let weeklyAccountCorrelator: String?
    public var isDashboardObservation: Bool { weeklyAccountCorrelator != nil }
    public init(
        fiveHour: PeerRateWindow? = nil,
        weekly: PeerRateWindow? = nil,
        fableWeekly: PeerRateWindow? = nil,
        weeklySource: String? = nil,
        weeklyFetchedAt: Date? = nil,
        weeklyAccountFingerprint: String? = nil,
        failureCode: String? = nil
    ) {
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.fableWeekly = fableWeekly
        self.weeklySource = weeklySource
        self.weeklyFetchedAt = weeklyFetchedAt
        self.weeklyAccountFingerprint = weeklyAccountFingerprint
        self.weeklyAccountCorrelator = nil
        self.failureCode = failureCode.flatMap { HermesCodexQuotaFailure(rawValue: $0)?.rawValue }
    }
}

public struct PeerRateWindow: Decodable, Equatable, Sendable {
    public let usagePercent: Int?
    /// Raw snapshot percentage (F-074). Absent when the peer runs a build older
    /// than s100 — then only the display value is available and the window can be
    /// shown but NOT safely merged.
    public let reportedPercent: Int?
    public let resetsAt: Date?
    public let observedAt: Date?
    public let isStale: Bool?
    public let validUntil: Date?

    public init(
        usagePercent: Int? = nil,
        reportedPercent: Int? = nil,
        resetsAt: Date? = nil,
        observedAt: Date? = nil,
        isStale: Bool? = nil,
        validUntil: Date? = nil
    ) {
        self.usagePercent = usagePercent
        self.reportedPercent = reportedPercent
        self.resetsAt = resetsAt
        self.observedAt = observedAt
        self.isStale = isStale
        self.validUntil = validUntil
    }
}

/// One GLM/Kimi capacity observation as the peer exported it (s126). Only the
/// fields needed to rebuild a display observation are decoded; the peer's own
/// `rendersPercent` verdict travels with every window and is honoured.
public struct PeerCapacity: Decodable, Equatable, Sendable {
    public let provider: String?
    public let state: String?
    public let sourceQuality: String?
    public let planType: String?
    public let observedAt: Date?
    public let sourceVersion: String?
    public let schemaDiscriminator: String?
    public let lastSafeErrorCode: String?
    public let windows: [PeerCapacityWindow]

    public init(
        provider: String? = nil,
        state: String? = nil,
        sourceQuality: String? = nil,
        planType: String? = nil,
        observedAt: Date? = nil,
        sourceVersion: String? = nil,
        schemaDiscriminator: String? = nil,
        lastSafeErrorCode: String? = nil,
        windows: [PeerCapacityWindow] = []
    ) {
        self.provider = provider
        self.state = state
        self.sourceQuality = sourceQuality
        self.planType = planType
        self.observedAt = observedAt
        self.sourceVersion = sourceVersion
        self.schemaDiscriminator = schemaDiscriminator
        self.lastSafeErrorCode = lastSafeErrorCode
        self.windows = windows
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try? c.decodeIfPresent(String.self, forKey: .provider)
        state = try? c.decodeIfPresent(String.self, forKey: .state)
        sourceQuality = try? c.decodeIfPresent(String.self, forKey: .sourceQuality)
        planType = try? c.decodeIfPresent(String.self, forKey: .planType)
        observedAt = try? c.decodeIfPresent(Date.self, forKey: .observedAt)
        sourceVersion = try? c.decodeIfPresent(String.self, forKey: .sourceVersion)
        schemaDiscriminator = try? c.decodeIfPresent(String.self, forKey: .schemaDiscriminator)
        lastSafeErrorCode = try? c.decodeIfPresent(String.self, forKey: .lastSafeErrorCode)
        windows = ((try? c.decodeIfPresent(
            [FailableDecodable<PeerCapacityWindow>].self, forKey: .windows
        )) ?? nil)?.compactMap(\.value) ?? []
    }

    /// Most windows kept per observation. Real lanes carry one or two.
    public static let maxWindows = 8

    /// A copy with over-long strings dropped and at most `maxWindows` windows,
    /// or nil when the observation's own identity is unusable.
    var boundedForPeerDisplay: PeerCapacity? {
        let strings = [provider, state, sourceQuality, planType, sourceVersion, schemaDiscriminator, lastSafeErrorCode]
        guard strings.allSatisfy(PeerState.isBoundedString),
              windows.allSatisfy({ PeerState.isBoundedString($0.limitID) && PeerState.isBoundedString($0.limitName)
                  && PeerState.isBoundedString($0.units) }) else { return nil }
        guard windows.count > Self.maxWindows else { return self }
        return PeerCapacity(
            provider: provider, state: state, sourceQuality: sourceQuality, planType: planType,
            observedAt: observedAt, sourceVersion: sourceVersion, schemaDiscriminator: schemaDiscriminator,
            lastSafeErrorCode: lastSafeErrorCode, windows: Array(windows.prefix(Self.maxWindows))
        )
    }

    private enum CodingKeys: String, CodingKey {
        case provider, state, sourceQuality, planType, observedAt, sourceVersion
        case schemaDiscriminator, lastSafeErrorCode, windows
    }
}

public struct PeerCapacityWindow: Decodable, Equatable, Sendable {
    public let limitID: String?
    public let limitName: String?
    public let durationMinutes: Int?
    public let usedPercent: Int?
    public let units: String?
    public let resetsAt: Date?
    public let observedAt: Date?
    public let isStale: Bool?
    public let rendersPercent: Bool?
    public let creditTotal: Int64?
    public let creditUsed: Int64?
    public let creditRemaining: Int64?

    public init(
        limitID: String? = nil,
        limitName: String? = nil,
        durationMinutes: Int? = nil,
        usedPercent: Int? = nil,
        units: String? = nil,
        resetsAt: Date? = nil,
        observedAt: Date? = nil,
        isStale: Bool? = nil,
        rendersPercent: Bool? = nil,
        creditTotal: Int64? = nil,
        creditUsed: Int64? = nil,
        creditRemaining: Int64? = nil
    ) {
        self.limitID = limitID
        self.limitName = limitName
        self.durationMinutes = durationMinutes
        self.usedPercent = usedPercent
        self.units = units
        self.resetsAt = resetsAt
        self.observedAt = observedAt
        self.isStale = isStale
        self.rendersPercent = rendersPercent
        self.creditTotal = creditTotal
        self.creditUsed = creditUsed
        self.creditRemaining = creditRemaining
    }
}

/// A prepaid balance as the peer exported it (s126). Amounts travel as decimal
/// STRINGS so no binary floating point ever touches money.
public struct PeerBalance: Decodable, Equatable, Sendable {
    public struct Amount: Decodable, Equatable, Sendable {
        public let currency: String
        public let total: String
        public init(currency: String, total: String) {
            self.currency = currency
            self.total = total
        }
    }

    public let observedAt: Date?
    public let amounts: [Amount]

    public init(observedAt: Date? = nil, amounts: [Amount] = []) {
        self.observedAt = observedAt
        self.amounts = amounts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        observedAt = try? c.decodeIfPresent(Date.self, forKey: .observedAt)
        amounts = ((try? c.decodeIfPresent(
            [FailableDecodable<Amount>].self, forKey: .amounts
        )) ?? nil)?.compactMap(\.value) ?? []
    }

    public static let maxAmounts = 4

    var boundedForPeerDisplay: PeerBalance? {
        guard amounts.allSatisfy({ PeerState.isBoundedString($0.currency) && PeerState.isBoundedString($0.total) })
        else { return nil }
        return PeerBalance(observedAt: observedAt, amounts: Array(amounts.prefix(Self.maxAmounts)))
    }

    private enum CodingKeys: String, CodingKey {
        case observedAt, amounts
    }
}

/// One of a peer session's children (subagent, rollout, or process child).
/// Intentionally has no `children` of its own — see `PeerSession.children`.
/// One open background shell/monitor on the peer (s125). Leaf type; only the
/// fields Blob World needs to draw a robot are decoded.
public struct PeerBackgroundTask: Decodable, Equatable, Sendable, Identifiable {
    public let id: String
    public let kind: String?
    public let label: String?
    public let process: String?
    public let cpuPercent: Double?

    public init(id: String, kind: String? = nil, label: String? = nil, process: String? = nil, cpuPercent: Double? = nil) {
        self.id = id
        self.kind = kind
        self.label = label
        self.process = process
        self.cpuPercent = cpuPercent
    }
}

public struct PeerChild: Decodable, Equatable, Sendable, Identifiable {
    public let id: String
    public let displayName: String?
    public let role: String?
    public let status: String?
    public let model: String?
    public let tokens: PeerTokens?
    public let toolCallCount: Int?
    public let timestamps: PeerTimestamps?
    public let toolCounts: [String: Int]?
    public let activeTools: [String]?

    public init(id: String, displayName: String? = nil, role: String? = nil, status: String? = nil,
                model: String? = nil, tokens: PeerTokens? = nil, toolCallCount: Int? = nil, timestamps: PeerTimestamps? = nil,
                toolCounts: [String: Int]? = nil, activeTools: [String]? = nil) {
        self.id = id
        self.displayName = displayName
        self.role = role
        self.status = status
        self.model = PeerState.isBoundedString(model) ? model : nil
        self.tokens = tokens.flatMap { ($0.total ?? 0) >= 0 && ($0.weekly ?? 0) >= 0 ? $0 : nil }
        self.toolCallCount = toolCallCount.flatMap { $0 >= 0 ? $0 : nil }
        self.toolCounts = toolCounts.map(PeerToolSummary.counts)
        self.activeTools = activeTools.map(PeerToolSummary.active)
        self.timestamps = timestamps
    }

    private enum CodingKeys: String, CodingKey { case id, displayName, role, status, model, tokens, toolCallCount, timestamps, toolCounts, activeTools }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(String.self, forKey: .id),
            displayName: try values.decodeIfPresent(String.self, forKey: .displayName),
            role: try values.decodeIfPresent(String.self, forKey: .role),
            status: try values.decodeIfPresent(String.self, forKey: .status),
            model: try? values.decodeIfPresent(String.self, forKey: .model),
            tokens: try? values.decodeIfPresent(PeerTokens.self, forKey: .tokens),
            toolCallCount: try? values.decodeIfPresent(Int.self, forKey: .toolCallCount),
            timestamps: try? values.decodeIfPresent(PeerTimestamps.self, forKey: .timestamps),
            toolCounts: try? values.decodeIfPresent([String: Int].self, forKey: .toolCounts),
            activeTools: try? values.decodeIfPresent([String].self, forKey: .activeTools)
        )
    }

    public var isWorking: Bool { status == "working" }
    public var runTimerStart: Date? { isWorking ? timestamps?.currentTaskStartedAt : nil }
}
