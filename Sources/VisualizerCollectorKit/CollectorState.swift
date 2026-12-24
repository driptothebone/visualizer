import ClaudeVisualizerCore
import Foundation

/// The document the Linux collector writes as `state.json` and serves (through
/// `NetworkStateProjection`, like a Mac) to the Mac's Other Mac client.
///
/// A strict subset of the Mac's `state.json` shape (`ExternalStateExporter`),
/// same keys and same meaning, so the projection and `PeerState` read it
/// unchanged. The rule that shapes every field: the collector sends only what
/// it actually read. A value it could not read is ABSENT from the document,
/// never `0`, `false`, `""` or a value copied from another field. Four things
/// stay separate:
/// - where it ran: `machineName` (this machine's hostname);
/// - model and provider: each row's `provider` (the tool: `claude`, `codex`,
///   `hermes`, `opencode`), `model` and `backendProvider` (the model's
///   backend), never derived from one another;
/// - subscription limits: `rateLimits`, only from files the tools write
///   themselves;
/// - API spend: not here at all (ledger facts at `/api/usage-facts`, P5); a
///   row's `costs` only when the model is priced.
public struct CollectorState: Encodable, Equatable, Sendable {
    /// The Mac export's schema version this subset follows.
    public static let schemaVersion = 1

    public var machineName: String?
    public var generatedAt: Date
    public var sessions: [CollectorSession]
    /// Keyed by tool. Absent for a tool whose limits were not read (Claude on
    /// Linux always: capturing them would change Claude's settings).
    public var rateLimits: [String: CollectorRateLimits]
    /// Tools whose readers are still running or failed this pass, so their
    /// rows are unknown, not empty. Present in the document only when
    /// non-empty. Holds tool names only: an error's text can carry a path.
    /// While any tool is unread, the machine-wide `counts` are absent (an
    /// incomplete total is not a total); `providerCounts` still cover every
    /// tool that was read.
    public var unreadProviders: [String]
    /// The subset still reading. Older peers see those tools as unread.
    public let readingProviders: [String]

    public init(machineName: String?, generatedAt: Date, sessions: [CollectorSession],
                rateLimits: [String: CollectorRateLimits] = [:], unreadProviders: [String] = [],
                readingProviders: [String] = []) {
        self.machineName = machineName
        self.generatedAt = generatedAt
        self.sessions = sessions
        self.rateLimits = rateLimits
        self.readingProviders = Set(readingProviders).sorted()
        self.unreadProviders = Set(unreadProviders).union(readingProviders).sorted()
    }

    /// Only tool IDs enter the status text. A reader's error may include a path.
    var coverageProblem: String? {
        var parts: [String] = []
        if !readingProviders.isEmpty {
            parts.append("Reading sessions from " + readingProviders.joined(separator: ", ") + ".")
        }
        let failed = unreadProviders.filter { !readingProviders.contains($0) }
        if !failed.isEmpty { parts.append("Session data unavailable for " + failed.joined(separator: ", ") + ".") }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The live rows as this machine shows and sends them: the later of two
    /// that share a visible name reads "name 2", across tools, by the Mac
    /// scanner's own rule (#178). `sessions` keeps the names as read, so a
    /// number is worked out anew for each document and never carried over.
    /// Hermes numbers its own conversations; its rows are only counted here.
    public var liveSessions: [CollectorSession] {
        let live = ExternalStateRules.liveRows(sessions, status: { $0.status })
        let ordinals = SessionLabelDisambiguator.liveRowOrdinals(live.map { row in
            .init(provider: row.provider, id: row.id, name: row.visibleName,
                  keepsExactName: row.displayNameSource == "t3" || row.hidesProviderTitle,
                  startedAt: row.timestamps?.startedAt)
        })
        guard !ordinals.isEmpty else { return live }
        return live.map { row in
            guard row.provider != "hermes",
                  let ordinal = ordinals[SessionLabelDisambiguator.liveRowKey(provider: row.provider, id: row.id)]
            else { return row }
            var numbered = row
            numbered.displayName = "\(row.visibleName) \(ordinal)"
            return numbered
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, machineName, generatedAt, updatedAt, counts, providerCounts, sessions, rateLimits
        case unreadProviders, readingProviders
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.schemaVersion, forKey: .schemaVersion)
        try container.encodeIfPresent(machineName, forKey: .machineName)
        try container.encode(generatedAt, forKey: .generatedAt)
        try container.encode(generatedAt, forKey: .updatedAt)
        // The Mac's publication policy: only live roots are published, at
        // most `publishedSessionBudget` of them on the wire (the peer reader
        // rejects a larger snapshot whole), while the counts describe every
        // live root before that cap. An ended row is left out for every tool
        // alike (#206).
        let publication = ExternalStateRules.rosterForPublication(live: liveSessions)
        // Counted exactly as the Mac counts its own export: only rows whose
        // status was read count as working or available. With a tool unread
        // the machine total is unknown and left out, never published as a
        // number that looks complete.
        if unreadProviders.isEmpty {
            try container.encode(CollectorCounts(publication.counted.map { $0.status ?? "" }), forKey: .counts)
        }
        let byTool = Dictionary(grouping: publication.counted, by: \.provider)
            .mapValues { rows in CollectorCounts(rows.map { $0.status ?? "" }) }
        try container.encode(byTool, forKey: .providerCounts)
        try container.encode(publication.sessions, forKey: .sessions)
        if !rateLimits.isEmpty { try container.encode(rateLimits, forKey: .rateLimits) }
        if !unreadProviders.isEmpty { try container.encode(unreadProviders, forKey: .unreadProviders) }
        if !readingProviders.isEmpty { try container.encode(readingProviders, forKey: .readingProviders) }
    }

    /// The bytes written to `state.json`: sorted keys and ISO-8601 dates, as
    /// the Mac writes its own.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}

/// One row: a root session or (in `children`) one of its agents.
public struct CollectorSession: Encodable, Equatable, Sendable {
    public var id: String
    /// The tool that ran it: `claude`, `codex`, `hermes` or `opencode`.
    public var provider: String
    public var displayName: String?
    public var displayNameSource: String? = nil
    /// Other native ids the same session is known by, for finding its T3
    /// thread (#206). Never encoded: it stays in this process.
    var alsoKnownAs: [String] = []
    /// T3 knows the thread but its title cannot be shown, so the row reads
    /// "Session". Never encoded.
    var hidesProviderTitle = false
    /// `session` for a root, `child`/`subagent`/`agent` below it.
    public var role: String?
    /// `working`, `available` or `dead`, when liveness was read.
    public var status: String?
    /// `working`, `agentsWorking`, `free` or `dead`, when it was read.
    public var operationalState: String?
    /// Open background work on a root. Zero means none, nil means unknown.
    /// Claude counts only `shell` and `monitor` tasks of the matching kind,
    /// including grouped children. Codex and Hermes count commands as shells.
    public var shellCount: Int?
    public var monitorCount: Int?
    /// The tool's own lifecycle where its source records one (a
    /// `SessionLifecycle` raw value; #11: T3's Antigravity threads). `status`
    /// stays the roster value older readers use.
    public var lifecycle: String? = nil
    public var model: String?
    /// The model's backend (the service that served it). Never the tool and
    /// never derived from `model`.
    public var backendProvider: String?
    /// Readable route of the latest call (Hermes), host-derived, never a URL.
    public var route: String?
    public var contextUsed: Int?
    public var contextLimit: Int?
    /// As the tool's reader computed it (the Mac's rules differ per tool),
    /// never derived here.
    public var contextFraction: Double?
    public var contextCapacitySource: ContextCapacitySource?
    public var tokens: CollectorTokens?
    /// Only when the model is priced.
    public var costs: CollectorCosts?
    public var timestamps: CollectorTimestamps?
    /// Hermes conversation scope, when the row is a Hermes conversation.
    public var hermesConversation: HermesConversationMetadata?
    public var children: [CollectorSession]

    public init(
        id: String,
        provider: String,
        displayName: String? = nil,
        role: String? = nil,
        status: String? = nil,
        operationalState: String? = nil,
        shellCount: Int? = nil,
        monitorCount: Int? = nil,
        model: String? = nil,
        backendProvider: String? = nil,
        route: String? = nil,
        contextUsed: Int? = nil,
        contextLimit: Int? = nil,
        contextFraction: Double? = nil,
        contextCapacitySource: ContextCapacitySource? = nil,
        tokens: CollectorTokens? = nil,
        costs: CollectorCosts? = nil,
        timestamps: CollectorTimestamps? = nil,
        hermesConversation scope: HermesConversationMetadata? = nil,
        children: [CollectorSession] = []
    ) {
        self.id = id
        self.provider = provider
        self.displayName = displayName
        self.role = role
        self.status = status
        self.operationalState = operationalState
        self.shellCount = shellCount
        self.monitorCount = monitorCount
        self.model = model
        self.backendProvider = backendProvider
        self.route = route
        self.contextUsed = contextUsed
        self.contextLimit = contextLimit
        self.contextFraction = contextFraction
        self.contextCapacitySource = contextCapacitySource
        self.tokens = tokens
        self.costs = costs
        self.timestamps = timestamps
        hermesConversation = scope
        self.children = children
    }

    /// The name every reader shows for the row (`PeerSession.name`).
    var visibleName: String {
        if let hermesConversation { return hermesConversation.rowName }
        if let displayName, !displayName.isEmpty { return displayName }
        return SessionFolderName.generic(provider: provider)
    }

    private enum CodingKeys: String, CodingKey {
        case id, provider, displayName, displayNameSource, role, status, operationalState, lifecycle, model, backendProvider, route
        case shellCount, monitorCount
        case contextUsed, contextLimit, contextFraction, contextCapacitySource
        case tokens, costs, timestamps, children
        case conversationScope = "hermesConversation"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(provider, forKey: .provider)
        try container.encodeIfPresent(displayName, forKey: .displayName)
        try container.encodeIfPresent(displayNameSource, forKey: .displayNameSource)
        try container.encodeIfPresent(role, forKey: .role)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encodeIfPresent(operationalState, forKey: .operationalState)
        try container.encodeIfPresent(shellCount, forKey: .shellCount)
        try container.encodeIfPresent(monitorCount, forKey: .monitorCount)
        try container.encodeIfPresent(lifecycle, forKey: .lifecycle)
        try container.encodeIfPresent(model, forKey: .model)
        try container.encodeIfPresent(backendProvider, forKey: .backendProvider)
        try container.encodeIfPresent(route, forKey: .route)
        try container.encodeIfPresent(contextUsed, forKey: .contextUsed)
        try container.encodeIfPresent(contextLimit, forKey: .contextLimit)
        try container.encodeIfPresent(contextFraction, forKey: .contextFraction)
        try container.encodeIfPresent(contextCapacitySource, forKey: .contextCapacitySource)
        try container.encodeIfPresent(tokens, forKey: .tokens)
        try container.encodeIfPresent(costs, forKey: .costs)
        try container.encodeIfPresent(timestamps, forKey: .timestamps)
        try container.encodeIfPresent(hermesConversation, forKey: .conversationScope)
        try container.encode(children, forKey: .children)
    }
}

public struct CollectorTokens: Encodable, Equatable, Sendable {
    public var total: Int?
    public var weekly: Int?

    public init(total: Int? = nil, weekly: Int? = nil) {
        self.total = total
        self.weekly = weekly
    }
}

public struct CollectorCosts: Encodable, Equatable, Sendable {
    public var totalUSD: Double?
    public var weeklyUSD: Double?

    public init(totalUSD: Double? = nil, weeklyUSD: Double? = nil) {
        self.totalUSD = totalUSD
        self.weeklyUSD = weeklyUSD
    }
}

public struct CollectorTimestamps: Encodable, Equatable, Sendable {
    public var startedAt: Date?
    public var lastActiveAt: Date?
    public var currentTaskStartedAt: Date?
    public var endedAt: Date?
    public var sourceObservedAt: Date?

    public init(startedAt: Date? = nil, lastActiveAt: Date? = nil, currentTaskStartedAt: Date? = nil,
                endedAt: Date? = nil, sourceObservedAt: Date? = nil) {
        self.startedAt = startedAt
        self.lastActiveAt = lastActiveAt
        self.currentTaskStartedAt = currentTaskStartedAt
        self.endedAt = endedAt
        self.sourceObservedAt = sourceObservedAt
    }
}

/// One tool's subscription limits, read from the tool's own files.
public struct CollectorRateLimits: Encodable, Equatable, Sendable {
    public var fiveHour: CollectorRateWindow?
    public var weekly: CollectorRateWindow?
    public var fableWeekly: CollectorRateWindow?
    /// Where the weekly window came from (e.g. `Codex CLI rollout`).
    public var weeklySource: String?
    public var weeklyFetchedAt: Date?
    /// The account the limits belong to, as the tool's own file names it;
    /// pseudonymized by the projection before it leaves the machine.
    public var weeklyAccountFingerprint: String?

    public init(fiveHour: CollectorRateWindow? = nil, weekly: CollectorRateWindow? = nil,
                fableWeekly: CollectorRateWindow? = nil,
                weeklySource: String? = nil, weeklyFetchedAt: Date? = nil,
                weeklyAccountFingerprint: String? = nil) {
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.fableWeekly = fableWeekly
        self.weeklySource = weeklySource
        self.weeklyFetchedAt = weeklyFetchedAt
        self.weeklyAccountFingerprint = weeklyAccountFingerprint
    }
}

/// One limit window as the Mac exports it (`RateWindowExport`).
public struct CollectorRateWindow: Encodable, Equatable, Sendable {
    /// The display value: absent when the window is stale, so an expired
    /// observation never reads as a real 0%.
    public var usagePercent: Int?
    public var reportedPercent: Int
    public var resetsAt: Date
    public var observedAt: Date?
    public var isStale: Bool
    public var validUntil: Date?
    public var source: String
    public var reasonCode: QuotaAccountProjection.Reason?

    init(_ window: RateLimits.RateWindow, source: String, now: Date) {
        let validity = QuotaWindowValidity(window: window, source: source, now: now)
        self.init(usagePercent: validity.isCurrent ? window.effectivePercentage(now: now) : nil,
                  reportedPercent: window.usedPercentage, resetsAt: window.resetsAt, observedAt: window.observedAt,
                  isStale: !validity.isCurrent, validUntil: validity.validUntil, source: source, reasonCode: validity.reason)
    }

    public init(usagePercent: Int?, reportedPercent: Int, resetsAt: Date, observedAt: Date?, isStale: Bool,
                validUntil: Date? = nil, source: String, reasonCode: QuotaAccountProjection.Reason? = nil) {
        self.usagePercent = usagePercent
        self.reportedPercent = reportedPercent
        self.resetsAt = resetsAt
        self.observedAt = observedAt
        self.isStale = isStale
        self.validUntil = validUntil
        self.source = source
        self.reasonCode = reasonCode
    }
}

/// `counts` / `providerCounts`, computed by the same rule as the Mac export.
struct CollectorCounts: Encodable, Equatable {
    let total: Int
    let active: Int
    let available: Int
    let dead: Int

    init(_ statuses: [String]) {
        let counts = ExternalStateRules.counts(for: statuses)
        total = counts.total
        active = counts.active
        available = counts.available
        dead = counts.dead
    }
}
