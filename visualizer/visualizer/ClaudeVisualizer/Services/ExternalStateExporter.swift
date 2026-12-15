import Foundation
import ClaudeVisualizerCore

@MainActor
final class ExternalStateExporter {
    static let didPublish = Notification.Name("VisualizerExternalStateDidPublish")
    // nonisolated: `export`'s default arguments build zero aggregates, and a
    // default argument is evaluated outside the main actor.
    nonisolated struct WeeklyAggregate {
        let tokens: Int
        let costUSD: Double
        var costIsKnown: Bool = true
        let activeSeconds: TimeInterval
        /// The accounting boundary this aggregate belongs to, from the ledger
        /// that produced it. A consumer of the export otherwise cannot tell "two
        /// Macs, same week" from "two Macs, different weeks" — the exported block
        /// is the only place that identity can travel. `nil` when the lane cannot
        /// state its boundary, in which case no cross-machine comparison is made.
        let weekStart: Date?
        /// Whether each session contributing to this week had an exact weekly
        /// reading. Empty means the lane cannot report a non-exact week — true
        /// for the three lanes that predate `hasAuthoritativeWeeklyTelemetry` —
        /// which `ExternalStateRules.weeklyPublication` reads as exact.
        let contributorWeeksAreExact: [Bool]

        init(
            tokens: Int,
            costUSD: Double,
            costIsKnown: Bool = true,
            activeSeconds: TimeInterval,
            weekStart: Date? = nil,
            contributorWeeksAreExact: [Bool] = []
        ) {
            self.tokens = tokens
            self.costUSD = costUSD
            self.costIsKnown = costIsKnown
            self.activeSeconds = activeSeconds
            self.weekStart = weekStart
            self.contributorWeeksAreExact = contributorWeeksAreExact
        }
    }

    private struct ExportState: Encodable {
        let schemaVersion: Int
        /// Human name of the machine that produced this snapshot (s100, F-075).
        /// Additive under `schemaVersion: 1`. A cross-machine viewer needs this to
        /// label remote rows: the owner runs the SAME repo names on both Macs, so
        /// without it two `parent` rows are indistinguishable, and falling back
        /// to the peer's IP reads as noise.
        let machineName: String
        let generatedAt: Date
        let updatedAt: Date
        let counts: Counts
        let providerCounts: [String: Counts]
        let rateLimits: [String: RateLimitsExport]
        /// Explicitly historical, sanitized display-only data; never peer quota.
        let quotaHistory: [QuotaHistoryPresentation]
        let codexAccounts: [QuotaAccountProjection.Value]
        let weekly: [String: WeeklyExport]
        var sessions: [ExportSession]
        /// Plan 6 — capacity-connector observations. Additive under
        /// `schemaVersion: 1`. Optional so a build with no active connector
        /// publishes no block at all rather than an empty one.
        let capacity: [String: CapacityExport]?
        /// Prepaid balances (s126), keyed by provider. Additive under
        /// `schemaVersion: 1`; absent when no balance was read. Amounts are
        /// decimal strings. Lets the other Mac show the balance when it holds no
        /// key of its own. Never a key, never an account id.
        let balances: [String: BalanceExport]?
        let nousUsageWindow: NousUsageWindowObservation?
        /// The owner's provider order (the provider entries of Settings ›
        /// Display › Sections, #72; Round 2): entry names only (`claude`,
        /// `codex`, `otherPlans`, `hermes`, `opencode`). Additive under
        /// `schemaVersion: 1`; the web dashboard lists its rows in this order.
        let providerOrder: [String]
        let rateLimitRows: ProviderRateLimitRowSelection
    }

    private struct BalanceExport: Encodable {
        struct Amount: Encodable {
            let currency: String
            let total: String
        }
        let observedAt: Date
        let amounts: [Amount]
    }

    /// A capacity observation as it may leave the machine. It is CAPACITY only:
    /// no execution usage, no token, no cost and no ledger fact appears here, and
    /// neither does a credential-derived correlator — `accountIdentified` says
    /// only WHETHER an account was proven, never WHICH.
    private struct CapacityExport: Encodable {
        let provider: String
        let state: String
        /// Bounded machine code naming the source quality, so a consumer can
        /// tell an official lane from an experimental one without parsing prose.
        let sourceQuality: String
        let disclosure: String
        let experimental: Bool
        let planType: String?
        let observedAt: Date
        let sourceVersion: String?
        let schemaDiscriminator: String?
        let lastSafeErrorCode: String?
        let accountIdentified: Bool
        let windows: [CapacityWindowExport]
    }

    /// `rendersPercent` is the decided answer, not a hint: when it is false the
    /// window has no percentage to show and a consumer must print the typed state
    /// instead. That is what keeps a stale or drifted window from being drawn as
    /// a real 0%.
    private struct CapacityWindowExport: Encodable {
        let limitID: String
        let limitName: String?
        let durationMinutes: Int?
        let usedPercent: Int
        let units: String
        let resetsAt: Date?
        let observedAt: Date?
        let isStale: Bool
        let rendersPercent: Bool
        /// The provider's own credit triple, present only when it was internally
        /// consistent. `nil` means detailed totals are unavailable; the
        /// percentage above remains independently valid.
        let creditTotal: Int64?
        let creditUsed: Int64?
        let creditRemaining: Int64?
    }

    private struct RateLimitsExport: Encodable {
        let fiveHour: RateWindowExport?
        let weekly: RateWindowExport?
        let fableWeekly: RateWindowExport?
        var failureCode: String? = nil
        /// Provenance/freshness for the weekly account window. Optional for
        /// backwards-compatible providers whose historical source was implicit.
        let weeklySource: String?
        let weeklyFetchedAt: Date?
        let weeklyAccountFingerprint: String?
        /// 1.3.30 — Claude only, present only when true: the read-only usage
        /// probe reports no usable Claude Code sign-in, so the web dashboard's
        /// Claude limit rows can say "Waiting for Claude login".
        var signedOut: Bool? = nil
        var readHealth: ClaudeQuotaReadHealth? = nil
    }

    /// `usagePercent` is the DISPLAY value. It is nil for a stale window so an
    /// expired observation can never masquerade as a real 0%. `reportedPercent`
    /// and `observedAt` are the RAW snapshot, added in s100 (F-074) so a consumer
    /// can reconstruct a real `RateLimits.RateWindow` and run the same merge this
    /// app runs — required to reconcile one shared account across two machines,
    /// where `RateLimits.merged` breaks `resetsAt` ties on `observedAt`. Additive
    /// under `schemaVersion: 1`, matching the `rateLimits`/`weekly` precedent.
    private struct RateWindowExport: Encodable {
        let usagePercent: Int?
        let reportedPercent: Int
        let resetsAt: Date
        let observedAt: Date?
        let isStale: Bool
        let validUntil: Date
        let source: String
        let reasonCode: QuotaAccountProjection.Reason
    }

    private struct WeeklyExport: Encodable {
        /// `nil` when the week is only a LOWER BOUND — at least one contributing
        /// session's week could not be read. This is the provider-level form of
        /// the per-session `tokens.weekly` / `costs.weeklyUSD` gate
        /// (`ExternalStateRules.weeklyPublication`), so an unreadable week can
        /// never be published as an exact zero.
        let tokens: Int?
        let costUSD: Double?
        let activeSeconds: Double
        /// The calendar identity of the week these numbers cover. Additive under
        /// `schemaVersion: 1`: an older client ignores both fields rather than
        /// misreading them. `weekId` is the ISO identity (`YYYY-Www`, accounting
        /// zone); `weekStart` is that week's own Monday 00:00 as an ISO-8601
        /// instant. Both are `nil` when the lane cannot state its boundary, and a
        /// consumer then compares nothing.
        let weekId: String?
        let weekStart: String?
    }

    private struct Counts: Encodable {
        var total: Int
        var active: Int
        var available: Int
        var dead: Int
    }

    private struct ExportSession: Encodable {
        let id: String
        let provider: String
        let displayName: String
        let hermesConversation: HermesConversationMetadata?
        let role: String
        let status: String
        /// Core operational state, decided before transport caps. Completed
        /// children may be dead; root conversations are working or available.
        let operationalState: String
        let goalActive: Bool
        let shellCount: Int
        let monitorCount: Int
        /// ISO timestamp set briefly after a goal/task-list completion so
        /// consumers (Blob World) can pulse a golden "accomplished" effect.
        let accomplishedAt: Date?
        let pid: Int?
        let model: String?
        let backendProvider: String?
        /// Readable route of the latest call ("DeepSeek API") — Hermes, s129,
        /// additive. Host-derived; never a URL.
        let route: String?
        /// Primary vs fallback (Hermes, s129, additive). Absent when there is
        /// no evidence either way.
        let routing: ExportRouting?
        let reasoningEffort: String?
        let contextCompressionThreshold: Int?
        let reasoningTokens: Int?
        let apiCallCount: Int?
        let contextUsed: Int?
        let contextLimit: Int?
        let contextCapacitySource: String?
        let contextFraction: Double?
        let healthPhase: String?
        let healthColor: String?
        let activeTool: String?
        let activeTools: [String]
        let tokens: TokenTotals
        let costs: CostTotals
        let toolCounts: [String: Int]
        let toolCallCount: Int?
        let activeSeconds: Double?
        let currentTaskSeconds: Double?
        let timestamps: Timestamps
        var children: [ExportSession]
        /// Open background shells/monitors with process metering (s125,
        /// additive). Deliberately NOT `children`: they are not agents, and
        /// flattened counts must not treat a side script as a working session.
        var backgroundTasks: [ExportBackgroundTask]

        /// This row as the shared `state.json` carries it (#25). A separately
        /// installed older dashboard service serves that file as-is, and an
        /// app update does not replace it, so the file holds background tasks
        /// only in the shape the peer projection sends: an opaque id, the
        /// kind, a fixed label, the process state and the meters. No raw task
        /// id, no task PID, no start time. Blob World's own snapshot and the
        /// in-memory publication keep the full rows.
        func forSharedFile() -> ExportSession {
            var copy = self
            copy.backgroundTasks = backgroundTasks.map { $0.forSharedFile() }
            copy.children = children.map { $0.forSharedFile() }
            return copy
        }
    }

    private struct ExportRouting: Encodable {
        let onFallback: Bool
        /// "hermesFlag", "modelSwitch" or "configuredRoute".
        let basis: String
        let position: Int?
        let chainLength: Int
        let primaryModel: String?
        let primaryRoute: String?
        let servedModel: String?
        let servedRoute: String?

        init?(_ verdict: HermesFallbackRules.Verdict?) {
            guard let verdict else { return nil }
            onFallback = verdict.onFallback
            basis = verdict.basis.rawValue
            position = verdict.position
            chainLength = verdict.chainLength
            primaryModel = verdict.primaryModel
            primaryRoute = verdict.primaryRoute
            servedModel = verdict.servedModel
            servedRoute = verdict.servedRoute
        }
    }

    private struct ExportBackgroundTask: Encodable {
        let id: String
        /// "shell" (run_in_background Bash) or "monitor".
        let kind: String
        /// Generic work kind, never a user-supplied program label.
        let label: String
        let startedAt: Date?
        /// "running", "exited" (process gone, completion pending), or
        /// "unobserved" (no process found; treat as running).
        let process: String
        let pid: Int?
        let cpuPercent: Double?
        let memoryBytes: UInt64?

        func forSharedFile() -> ExportBackgroundTask {
            ExportBackgroundTask(
                id: NetworkStateProjection.opaqueBackgroundTaskID(id), kind: kind,
                label: kind == "shell" ? "Background shell" : "Monitor",
                startedAt: nil, process: process, pid: nil,
                cpuPercent: cpuPercent, memoryBytes: memoryBytes
            )
        }
    }

    private struct TokenTotals: Encodable {
        let total: Int?
        let weekly: Int?
        let input: Int?
        let cacheCreation: Int?
        let cacheRead: Int?
    }

    private struct CostTotals: Encodable {
        var unpricedReason: String? = nil
        let totalUSD: Double?
        let weeklyUSD: Double?
    }

    private struct Timestamps: Encodable {
        let startedAt: Date?
        let lastActiveAt: Date?
        let currentTaskStartedAt: Date?
        let endedAt: Date?
        let sourceObservedAt: Date?
    }

    private let schemaVersion = 1
    private let outputURL: URL
    private let t3TitlesURL: URL
    private let blobWorldOutputURL: URL?

    /// #127: the scanner asks for an export after every pass (up to once a
    /// second). The pipeline fingerprints every INPUT first; an export whose
    /// inputs are unchanged is neither projected, encoded, written, posted nor
    /// copied for Blob World until
    /// `DomainTiming.ExternalState.unchangedRepublishInterval` has passed (the
    /// heartbeat that also re-evaluates clock-derived values such as a quota
    /// window going stale). nil (every export built and published) for a test
    /// exporter with its own output file, unless the test opts in.
    private var publicationPipeline: ExternalStatePublicationPipeline?
    /// Times the rows were projected and encoded; counted for tests and
    /// measurements, never exported.
    private(set) var buildCount = 0
    /// Times an input fingerprint was computed (0 for an ungated exporter).
    var inputKeyCount: Int { publicationPipeline?.keyedCount ?? 0 }

    /// Fields left out of the input fingerprint. Both are stamps re-taken on
    /// every read (Hermes and OpenCode stamp each scan with the read time;
    /// `jsonlFileAge` is `now - mtime` and only feeds scan-time rules whose
    /// verdicts are stored in other fields). Neither is exported as content:
    /// the export's own `sourceObservedAt` is refreshed by the heartbeat.
    private static let volatileInputFields: Set<String> = ["jsonlFileAge", "sourceObservedAt"]

    init(outputURL: URL? = nil, blobWorldOutputURL: URL? = nil, skipsUnchangedExports: Bool? = nil) {
        publicationPipeline = (skipsUnchangedExports ?? (outputURL == nil)) ? ExternalStatePublicationPipeline() : nil
        if let outputURL {
            self.outputURL = outputURL
            self.blobWorldOutputURL = blobWorldOutputURL
        } else {
            self.outputURL = VisualizerPaths.file("state.json")
            self.blobWorldOutputURL = blobWorldOutputURL ?? BlobWorldProcessState.stateURL
        }
        t3TitlesURL = self.outputURL.deletingLastPathComponent().appendingPathComponent(T3DashboardTitles.fileName)
    }

    func export(
        claudeSessions: [ClaudeSession],
        codexSessions: [ClaudeSession],
        hermesSessions: [ClaudeSession] = [],
        opencodeSessions: [ClaudeSession] = [],
        quotaHistory: [QuotaHistoryPresentation] = [],
        rateLimitRows: ProviderRateLimitRowSelection = ProviderRateLimitRowSelection(),
        codexAccounts: [QuotaAccountProjection.Value] = [],
        claudeRateLimits: RateLimits?,
        displayedClaudeRateLimits: RateLimits? = nil,
        claudeAccountFingerprint: String? = nil,
        claudeQuotaSignedOut: Bool = false,
        claudeQuotaReadHealth: ClaudeQuotaReadHealth? = nil,
        codexRateLimits: RateLimits?,
        displayedCodexRateLimits: RateLimits? = nil,
        codexWeeklyQuotaSource: String? = nil,
        codexQuotaFailure: HermesCodexQuotaFailure? = nil,
        codexWeeklyQuotaFetchedAt: Date? = nil,
        codexWeeklyQuotaAccountFingerprint: String? = nil,
        claudeWeekly: WeeklyAggregate,
        codexWeekly: WeeklyAggregate,
        hermesWeekly: WeeklyAggregate = WeeklyAggregate(tokens: 0, costUSD: 0, activeSeconds: 0),
        opencodeWeekly: WeeklyAggregate = WeeklyAggregate(tokens: 0, costUSD: 0, activeSeconds: 0),
        capacityObservations: [SubscriptionCapacityObservation] = [],
        deepSeekBalance: DeepSeekBalanceObservation? = nil,
        openRouterBalance: OpenRouterCreditsObservation? = nil,
        nousUsageWindow: NousUsageWindowObservation? = nil
    ) {
        let now = Date()
        // Each root's running children BEFORE the Blob World live budget trims
        // its export to 100 (`exportSession` fills it in).
        var runningChildren: [String: Int] = [:]
        var projectedRoster: ExternalStateRules.RosterPublication<ExportSession>?
        // The bytes for the shared `state.json` (see `forSharedFile`), built
        // with the full export below.
        var sharedFileData: Data?

        // Row projection and JSON encoding: the expensive part. It runs only
        // for an export the pipeline admits (#127), after the input
        // fingerprint below found a change or the heartbeat came due.
        let build: () -> Data? = { [self] in
            buildCount += 1
            let liveSessions = ExternalStateRules.liveRows(
                claudeSessions + codexSessions + hermesSessions + opencodeSessions,
                status: { $0.liveRosterStatus }
            )
            let presentation = LiveSessionSnapshot(rows: liveSessions.map(\.liveSnapshot))
            let indexed = Dictionary(liveSessions.map { ($0.provider.rawValue + ":" + $0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let ordered = presentation.orderedRows.compactMap { indexed[$0.provider + ":" + $0.id] }
            let liveExports = ordered.map { exportSession($0, runningChildren: &runningChildren) }
            // `sessions` is the clamped roster that goes on the wire; `counted` is
            // the whole roster the counts describe. The clamp is a transport bound
            // (the peer decoder rejects the WHOLE snapshot above 64 rows), never a
            // statement about the machine — deriving the counts from the trimmed
            // rows would under-report every provider on a busy Mac and drop a
            // trimmed-away provider out of the peer dashboard's F-098 roster union.
            let publication = ExternalStateRules.rosterForPublication(live: liveExports)

            let state = ExportState(
                schemaVersion: schemaVersion,
                machineName: Self.machineName,
                generatedAt: now,
                updatedAt: now,
                counts: counts(for: publication.counted),
                providerCounts: Dictionary(grouping: publication.counted, by: \.provider)
                    .mapValues { counts(for: $0) },
                rateLimits: [
                    "claude": rateLimitsExport(
                        claudeRateLimits,
                        now: now,
                        weeklyAccountFingerprint: claudeAccountFingerprint,
                        signedOut: claudeQuotaSignedOut,
                        readHealth: claudeQuotaReadHealth,
                        history: quotaHistory.filter { $0.provider == "claude" }
                    ),
                    "codex": rateLimitsExport(
                        codexRateLimits,
                        now: now,
                        weeklySource: codexWeeklyQuotaSource,
                        failureCode: codexQuotaFailure?.rawValue,
                        weeklyFetchedAt: codexWeeklyQuotaFetchedAt,
                        weeklyAccountFingerprint: codexWeeklyQuotaAccountFingerprint,
                        accounts: codexAccounts
                    )
                ],
                quotaHistory: quotaHistory.filter { row in
                    !(row.provider == "claude" && row.windowID == "fiveHour" && row.ownershipVerified
                        && claudeQuotaReadHealth?.isCurrentSuccess(now: now) == true
                        && row.observedAt <= claudeQuotaReadHealth!.attemptedAt)
                },
                codexAccounts: codexAccounts,
                weekly: [
                    "claude": weeklyExport(claudeWeekly),
                    "codex": weeklyExport(codexWeekly),
                    "hermes": weeklyExport(hermesWeekly),
                    "opencode": weeklyExport(opencodeWeekly)
                ],
                sessions: publication.sessions,
                capacity: capacityExport(capacityObservations, now: now),
                balances: balancesExport(deepSeek: deepSeekBalance, openRouter: openRouterBalance),
                nousUsageWindow: nousUsageWindow?.hasContent == true ? nousUsageWindow : nil,
                providerOrder: ProviderOrder.stored().exportKeys,
                rateLimitRows: rateLimitRows
            )

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            var shared = state
            shared.sessions = state.sessions.map { $0.forSharedFile() }
            guard let data = try? encoder.encode(state),
                  let sharedData = try? encoder.encode(shared) else { return nil }
            projectedRoster = publication
            sharedFileData = sharedData
            return data
        }

        // The fingerprint of every input the export is built from. nil (always
        // build) when a session is running a timer: `currentTaskSeconds` is read
        // from the clock, so a working session's export differs on every call and
        // its timer must keep advancing. Quota windows and capacity also read the
        // clock (stale, expired); those flips surface at the next heartbeat.
        let inputKey: () -> [UInt8]? = { [self] in
            let all = claudeSessions + codexSessions + hermesSessions + opencodeSessions
            if all.contains(where: { $0.runTimerStart != nil }) { return nil }
            let inputs: [Any] = [
                claudeSessions as Any, codexSessions as Any, hermesSessions as Any, opencodeSessions as Any,
                quotaHistory as Any, rateLimitRows as Any, codexAccounts as Any,
                claudeRateLimits as Any, displayedClaudeRateLimits as Any, claudeAccountFingerprint as Any,
                claudeQuotaSignedOut as Any, claudeQuotaReadHealth as Any,
                codexRateLimits as Any, displayedCodexRateLimits as Any, codexWeeklyQuotaSource as Any,
                codexQuotaFailure as Any, codexWeeklyQuotaFetchedAt as Any, codexWeeklyQuotaAccountFingerprint as Any,
                claudeWeekly as Any, codexWeekly as Any, hermesWeekly as Any, opencodeWeekly as Any,
                capacityObservations as Any, deepSeekBalance as Any, openRouterBalance as Any, nousUsageWindow as Any,
                ProviderOrder.stored().exportKeys as Any
            ]
            return SemanticDigest.canonical(inputs, ignoring: Self.volatileInputFields)
        }

        let built: Data?
        if publicationPipeline != nil {
            built = publicationPipeline?.produce(now: now, inputKey: inputKey, build: build)
        } else {
            built = build()
        }
        guard let data = built, let publication = projectedRoster, let sharedData = sharedFileData else { return }
        // The API consumes this already-built snapshot in memory. It never
        // reopens the dashboard file or its source stores.
        let byProvider = Dictionary(grouping: claudeSessions + codexSessions + hermesSessions + opencodeSessions, by: \.provider)
        func localSession(for row: ExportSession) -> ClaudeSession? {
            guard let provider = SessionProvider(rawValue: row.provider) else { return nil }
            return byProvider[provider]?.first(where: { $0.id == row.id })
        }
        let titles: [T3DashboardTitles.Entry] = publication.sessions.compactMap { row in
            guard let session = localSession(for: row) else { return nil }
            let title = session.t3Title.flatMap { T3DashboardTitles.allowsTitle($0) ? $0 : nil }
            let ordinary = session.hidesProviderTitle ? "Session" : session.providerDisplayName
            let fallback = title == nil && T3DashboardTitles.allowsTitle(ordinary) ? ordinary : nil
            // Match the published child roster exactly, after the shared live-work
            // budget and any provider history limits. Readers only overlay these rows.
            let childrenByID = Dictionary(session.subagents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var children: [String: String] = [:]
            for child in row.children {
                if let name = childrenByID[child.id]?.displayName, T3DashboardTitles.allowsTitle(name) {
                    children[child.id] = name
                }
            }
            let hermes = session.provider == .hermes ? session.hermesConversation?.forPeer(shareSessionNames: true) : nil
            guard title != nil || fallback != nil || hermes != nil || !children.isEmpty else { return nil }
            return .init(provider: row.provider, id: row.id, title: title, ordinary: fallback, children: children, scope: hermes)
        }
        // Two generations of the same titles: the file companion matches the
        // shared `state.json` bytes its readers hold; the named view is built
        // on the full export.
        let companion = T3DashboardTitles(state: sharedData, titles: titles)
        let namedData = T3DashboardTitles(state: data, titles: titles).applying(to: data) ?? data
        let displayed = displayedCapacity(
            claude: displayedClaudeRateLimits, codex: displayedCodexRateLimits, now: now,
            codexSource: codexWeeklyQuotaSource, codexFailure: codexQuotaFailure
        )
        // The exact numbers the export's two caps leave out — every root
        // session before the clamp, every running child before the live
        // budget — for `visualizer sessions` and `status`. Memory only: this
        // notification is their one place; `state` (the file, the wire) never
        // carries them.
        let sessionTotals = SessionExportTotals(
            rootStatuses: publication.counted.map(\.status),
            published: publication.sessions.map { ($0.id, runningChildren[$0.id] ?? 0) }
        )
        NotificationCenter.default.post(
            name: Self.didPublish, object: nil,
            userInfo: ["data": namedData, "displayedRateLimits": displayed, SessionExportTotals.userInfoKey: sessionTotals]
        )

        // Keep the two files generation-bound so a stale companion cannot
        // add labels to a different export.
        if !titles.isEmpty, let bytes = try? JSONEncoder().encode(companion), bytes.count <= T3DashboardTitles.maximumBytes {
            do {
                try SecureAtomicFileWriter.ensurePrivateDirectory(at: t3TitlesURL.deletingLastPathComponent())
                try SecureAtomicFileWriter.write(bytes, to: t3TitlesURL)
            } catch { /* The dashboard uses generic names without a matching companion. */ }
        } else if let folder = try? SecureDirectory(t3TitlesURL.deletingLastPathComponent()) {
            try? folder.remove(t3TitlesURL.lastPathComponent)
        }
        try? SecureAtomicFileWriter.write(sharedData, to: outputURL, createPrivateParent: true)
        if let blobWorldOutputURL {
            try? SecureAtomicFileWriter.write(namedData, to: blobWorldOutputURL)
            // #135: after the write, so the page's fetch reads this snapshot.
            NotificationCenter.default.post(name: BlobWorldRuntimePolicy.stateChangedNotification, object: nil)
        }
        for session in publication.sessions where session.status != "dead" {
            let liveCount = session.children.filter { $0.status != "dead" }.count
                + session.backgroundTasks.filter { $0.process != "exited" }.count
            // The first-reach journal is local-only; keep the native name even
            // when a shared snapshot cannot carry it.
            guard liveCount >= BlobWorldLiveBudget.limit,
                  let localName = localSession(for: session)?.displayName else { continue }
            do {
                try BlobWorldAchievements.recordIfReached(
                    at: outputURL.deletingLastPathComponent(), sessionID: session.id,
                    sessionName: localName, provider: session.provider,
                    count: liveCount, date: now
                )
            } catch {
                NSLog("Could not record Blob World achievement: \(error)")
            }
        }
    }

    /// `runningChildren[session.id]` receives the root's running children
    /// before the live budget (memory only, for the didPublish totals).
    private func exportSession(_ session: ClaudeSession,
                               runningChildren: inout [String: Int]) -> ExportSession {
        // Every per-field gate comes from ONE Core call so no two gates can be
        // re-derived here independently and drift (F-073 for the status/run-timer
        // pair, F-097 item 2 for the rest of the fan-out).
        let usage = session.usage
        let policy = ExternalStateRules.sessionFieldPolicy(
            isAlive: session.isAlive,
            currentTaskIsActive: session.currentTaskIsActive,
            hasActiveWork: session.hasActiveWork,
            isHermes: session.provider == .hermes,
            hasAuthoritativeOperationalStatus: session.hasAuthoritativeOperationalStatus,
            hasAuthoritativeUsageTelemetry: session.hasAuthoritativeUsageTelemetry,
            hasAuthoritativeWeeklyTelemetry: session.hasAuthoritativeWeeklyTelemetry,
            hasAuthoritativeTimeline: session.hasAuthoritativeTimeline,
            hasUsage: usage != nil
        )
        let snapshot = session.liveSnapshot
        let status = snapshot.status
        let exportsRunTimer = policy.exportsRunTimer
        let exportsUsageTelemetry = policy.exportsUsageTelemetry
        let exportsWeeklyTelemetry = policy.exportsWeeklyTelemetry
        let activeTools = policy.exportsActiveTools ? session.activeTools : []
        let exportsTimeline = policy.exportsTimeline
        let exportsLiveOnly = policy.exportsLiveOnlySignals
        let allChildren = session.subagents.map {
            exportChild($0, provider: session.provider.rawValue)
        }
        let allTasks: [ExportBackgroundTask] = exportsLiveOnly ? session.backgroundTasks.map { task in
            ExportBackgroundTask(
                id: task.id, kind: task.kind, label: task.kind == "shell" ? "Background shell" : "Monitor",
                startedAt: task.startedAt,
                process: task.processState.rawValue, pid: task.pid,
                cpuPercent: task.cpuPercent.flatMap(finite), memoryBytes: task.memoryBytes
            )
        } : []
        let childLive = allChildren.map { $0.status != "dead" }
        runningChildren[session.id] = max(runningChildren[session.id] ?? 0, childLive.filter { $0 }.count)
        let selected = BlobWorldLiveBudget.selection(
            childLive: childLive,
            taskLive: allTasks.map { $0.process != "exited" },
            childIsWorking: { allChildren[$0].status == "working" }
        )
        let liveChildIndices = Set(selected.children)
        let children = allChildren.enumerated().compactMap { index, child in
            child.status == "dead" || liveChildIndices.contains(index) ? child : nil
        }
        let backgroundTasks = selected.tasks.map { allTasks[$0] }

        // The separately installed Python service can outlive an app upgrade.
        // It serves this file as-is, so neither a name nor its cwd goes here.
        let hermes = session.provider == .hermes ? session.hermesConversation?.forPeer(shareSessionNames: false) : nil
        return ExportSession(
            id: session.id,
            provider: session.provider.rawValue,
            displayName: hermes?.rowName ?? Self.genericLabel(session.provider.rawValue),
            hermesConversation: hermes,
            role: "session",
            status: status,
            operationalState: session.liveSnapshot.operationalState,
            goalActive: exportsLiveOnly && session.goalActive,
            shellCount: exportsLiveOnly ? session.shellCount : 0,
            monitorCount: exportsLiveOnly ? session.monitorCount : 0,
            accomplishedAt: exportsLiveOnly ? session.accomplishedAt : nil,
            pid: session.pid,
            model: session.resolvedModel,
            backendProvider: session.runtimeProvider,
            route: session.runtimeRoute,
            routing: ExportRouting(session.runtimeRouting),
            reasoningEffort: session.resolvedEffort,
            contextCompressionThreshold: session.contextCompressionThreshold,
            reasoningTokens: exportsUsageTelemetry && session.reasoningTokens > 0 ? session.reasoningTokens : nil,
            apiCallCount: exportsUsageTelemetry && session.apiCallCount > 0 ? session.apiCallCount : nil,
            contextUsed: usage?.contextWindowUsed,
            contextLimit: session.resolvedContextWindowLimit,
            contextCapacitySource: session.contextCapacitySource?.rawValue,
            contextFraction: snapshot.contextFraction.map { roundedFraction($0) },
            healthPhase: policy.exportsHealth && session.healthPhase != .unavailable ? session.healthPhase.rawValue : nil,
            healthColor: policy.exportsHealth && session.healthPhase != .unavailable ? session.healthPhase.color : nil,
            activeTool: activeTools.first,
            activeTools: activeTools,
            tokens: TokenTotals(
                total: exportsUsageTelemetry ? session.totalTokensConsumed : nil,
                weekly: exportsWeeklyTelemetry ? session.weeklyTokensConsumed : nil,
                input: exportsUsageTelemetry ? session.totalInputTokens : nil,
                cacheCreation: exportsUsageTelemetry ? session.totalCacheCreation : nil,
                cacheRead: exportsUsageTelemetry ? session.totalCacheRead : nil
            ),
            costs: CostTotals(
                unpricedReason: session.provider == .codex && ModelPricingRegistry.knownCodexPricing(forModel: session.usage?.model ?? "") == nil ? "No verified price for this model" : nil,
                totalUSD: exportsUsageTelemetry && (session.provider != .codex || ModelPricingRegistry.knownCodexPricing(forModel: session.usage?.model ?? "") != nil) ? roundedCost(session.estimatedCostUSD) : nil,
                weeklyUSD: exportsWeeklyTelemetry && (session.provider != .codex || ModelPricingRegistry.knownCodexPricing(forModel: session.usage?.model ?? "") != nil) ? roundedCost(session.weeklyCostUSD) : nil
            ),
            toolCounts: exportsUsageTelemetry ? session.toolCounts : [:],
            toolCallCount: exportsUsageTelemetry ? HermesSessionRules.displayedToolCallCount(
                authoritative: session.authoritativeToolCallCount,
                breakdown: session.toolCounts
            ) : nil,
            activeSeconds: exportsTimeline ? finite(session.activeTime) : nil,
            currentTaskSeconds: exportsRunTimer ? finite(session.currentTaskDuration) : nil,
            timestamps: Timestamps(
                startedAt: exportsTimeline ? session.startedAt : nil,
                lastActiveAt: exportsTimeline ? snapshot.lastActivityAt : nil,
                currentTaskStartedAt: session.liveSnapshot.runTimerStart,
                endedAt: exportsTimeline ? session.endedAt : nil,
                sourceObservedAt: snapshot.sourceObservedAt
            ),
            children: children,
            backgroundTasks: backgroundTasks
        )
    }

    private static func genericLabel(_ provider: String) -> String {
        switch provider {
        case "claude": "Claude session"
        case "codex": "Codex session"
        case "hermes": "Hermes session"
        case "opencode": "OpenCode session"
        case "antigravity": "Antigravity session"
        default: "Session"
        }
    }

    private func exportChild(_ child: SubagentInfo, provider: String) -> ExportSession {
        let status = ExternalStateRules.childStatus(
            isActive: child.isActive,
            didComplete: child.didComplete,
            subagentType: child.subagentType
        )
        let activeTools = status == "working" ? child.activeTools : []

        return ExportSession(
            id: child.id,
            provider: provider,
            displayName: Self.genericLabel(provider),
            hermesConversation: nil,
            role: child.subagentType.isEmpty ? "child" : child.subagentType,
            status: status,
            operationalState: status == "dead" ? "dead" : (status == "working" ? "working" : "free"),
            goalActive: false,
            shellCount: 0,
            monitorCount: 0,
            accomplishedAt: nil,
            pid: nil,
            model: child.model,
            backendProvider: nil,
            route: child.route,
            routing: ExportRouting(child.routing),
            reasoningEffort: child.effort,
            contextCompressionThreshold: nil,
            reasoningTokens: nil,
            apiCallCount: nil,
            // Codex counters remain observed even when capacity is unavailable.
            // Other providers keep their existing child publication policy.
            contextUsed: provider == "codex" ? child.contextWindowUsed : (child.contextFraction == nil ? nil : child.contextWindowUsed),
            contextLimit: provider == "codex" ? child.contextWindowLimit.flatMap { $0 > 0 ? $0 : nil } : (child.contextFraction == nil ? nil : child.contextWindowLimit),
            contextCapacitySource: provider == "codex" ? child.contextCapacitySource?.rawValue : nil,
            contextFraction: child.contextFraction.map { roundedFraction($0) },
            healthPhase: nil,
            healthColor: nil,
            activeTool: activeTools.first,
            activeTools: activeTools,
            tokens: TokenTotals(
                total: child.tokenCount,
                weekly: nil,
                input: nil,
                cacheCreation: nil,
                cacheRead: nil
            ),
            costs: CostTotals(
                unpricedReason: provider == "codex" && ModelPricingRegistry.knownCodexPricing(forModel: child.model ?? "") == nil ? "No verified price for this model" : nil,
                totalUSD: provider != "codex" || ModelPricingRegistry.knownCodexPricing(forModel: child.model ?? "") != nil ? roundedCost(child.estimatedCostUSD) : nil,
                weeklyUSD: nil
            ),
            toolCounts: PeerToolSummary.counts(child.toolCounts),
            toolCallCount: child.toolUseCount,
            activeSeconds: finite(child.duration),
            currentTaskSeconds: nil,
            timestamps: Timestamps(
                startedAt: child.startDate,
                lastActiveAt: child.lastActiveDate,
                currentTaskStartedAt: status == "working" ? child.startDate : nil,
                endedAt: child.didComplete ? child.lastActiveDate : nil,
                sourceObservedAt: nil
            ),
            children: [],
            backgroundTasks: []
        )
    }

    /// Three-state operational color model for the export (orange/blue/green).
    private func operationalStateString(_ session: ClaudeSession) -> String {
        if !session.hasAuthoritativeOperationalStatus { return "unknown" }
        switch session.operationalBadge {
        case .working: return "working"
        // Open background shells/monitors also map here (F-071): the schema
        // stays additive and consumers already render this state cyan.
        case .availableWorkersWorking: return "agentsWorking"
        case .available: return "free"
        case .none: return "free"
        }
    }

    /// Headline counts describe root conversations, never their agents.
    private func counts(for sessions: [ExportSession]) -> Counts {
        let result = ExternalStateRules.counts(for: sessions.map(\.status))
        return Counts(
            total: result.total,
            active: result.active,
            available: result.available,
            dead: result.dead
        )
    }

    private func roundedFraction(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 1_000).rounded() / 1_000
    }

    private func roundedCost(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 10_000).rounded() / 10_000
    }

    private func finite(_ value: TimeInterval?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return value
    }

    /// The Mac's user-facing name ("Studio Mac"), read once. Falls back through
    /// the host name to a neutral literal so the field is never empty.
    private static let machineName: String = {
        if let name = Host.current().localizedName, !name.isEmpty { return name }
        let host = ProcessInfo.processInfo.hostName
        return host.isEmpty ? "Mac" : host
    }()

    /// Plan 6 — the capacity block. Returns nil when nothing is active, so an
    /// untouched install publishes no capacity key at all. The correlator is
    /// dropped for any lane that does not export its fingerprint, and the
    /// decided `rendersPercent` travels with every window so a consumer can
    /// never draw a percentage this build refused to draw.
    private func capacityExport(
        _ observations: [SubscriptionCapacityObservation],
        now: Date
    ) -> [String: CapacityExport]? {
        guard !observations.isEmpty else { return nil }
        var result: [String: CapacityExport] = [:]
        for observation in observations {
            let windows = observation.windows.map { window in
                CapacityWindowExport(
                    limitID: window.limitID,
                    limitName: window.limitName,
                    durationMinutes: window.durationMinutes,
                    usedPercent: window.usedPercent,
                    units: window.units.code,
                    resetsAt: window.resetsAt,
                    observedAt: window.observedAt,
                    isStale: window.isStale(now: now),
                    rendersPercent: observation.state.rendersCapacityPercentage
                        && !window.isStale(now: now),
                    creditTotal: window.creditTotals?.total,
                    creditUsed: window.creditTotals?.used,
                    creditRemaining: window.creditTotals?.remaining
                )
            }
            result[observation.providerID.rawValue] = CapacityExport(
                provider: observation.providerID.rawValue,
                state: observation.state.rawValue,
                sourceQuality: observation.sourceAuthority.qualityCode,
                disclosure: observation.sourceAuthority.disclosure,
                experimental: observation.sourceAuthority == .experimentalInternalProbe,
                planType: observation.planType,
                observedAt: observation.observedAt,
                sourceVersion: observation.sourceVersion,
                schemaDiscriminator: observation.schemaDiscriminator,
                lastSafeErrorCode: observation.lastSafeErrorCode,
                // WHETHER an account was proven — never which. A lane that does
                // not export its fingerprint reports `false` here even when the
                // local connector state holds one.
                accountIdentified: observation.providerID.exportsAccountFingerprint
                    && observation.accountFingerprint != nil,
                windows: windows
            )
        }
        return result
    }

    /// Only a readable LOCAL balance leaves the machine — never one adopted
    /// from the peer, so the two Macs cannot echo a reading back and forth.
    ///
    /// OpenRouter (s129, F-124) follows the same rule: only the account
    /// BALANCE (a USD number) leaves the machine — never the management key,
    /// never a Hermes profile's key, and not the per-key spend.
    private func balancesExport(
        deepSeek: DeepSeekBalanceObservation?,
        openRouter: OpenRouterCreditsObservation?
    ) -> [String: BalanceExport]? {
        func decimalText(_ value: Decimal) -> String {
            NSDecimalNumber(decimal: value).description(withLocale: Locale(identifier: "en_US_POSIX"))
        }
        var result: [String: BalanceExport] = [:]
        if let deepSeek, deepSeek.isAvailable, !deepSeek.balances.isEmpty {
            let amounts = deepSeek.balances.map { balance in
                BalanceExport.Amount(currency: balance.currency, total: decimalText(balance.total))
            }
            result["deepseek"] = BalanceExport(observedAt: deepSeek.observedAt, amounts: amounts)
        }
        if let openRouter {
            result["openrouter"] = BalanceExport(
                observedAt: openRouter.observedAt,
                amounts: [BalanceExport.Amount(currency: "USD", total: decimalText(openRouter.balance))]            )
        }
        return result.isEmpty ? nil : result
    }

    private func displayedCapacity(
        claude: RateLimits?, codex: RateLimits?, now: Date,
        codexSource: String?, codexFailure: HermesCodexQuotaFailure?
    ) -> [ReadOnlyCapacityState] {
        let formatter = ISO8601DateFormatter()
        func row(_ window: RateLimits.RateWindow?, provider: String, name: String) -> ReadOnlyCapacityState? {
            guard let window else { return nil }
            let stale = window.isStale(now: now)
            return ReadOnlyCapacityState(
                provider: provider, window: name,
                freshness: stale ? "stale" : "fresh",
                observedAtMs: window.observedAt.map { Int64($0.timeIntervalSince1970 * 1000) },
                expired: stale,
                usedPercent: RateLimitDisplayValue(window: window, now: now).percentage,
                resetsAt: formatter.string(from: window.resetsAt),
                source: provider == "codex" ? codexSource : nil,
                failureCode: provider == "codex" ? codexFailure?.rawValue : nil
            )
        }
        var rows = [
            row(claude?.fiveHour, provider: "claude", name: "five_hour"),
            row(claude?.sevenDay, provider: "claude", name: "weekly"),
            row(claude?.fableWeekly, provider: "claude", name: "fable_weekly"),
            row(codex?.fiveHour, provider: "codex", name: "five_hour"),
            row(codex?.sevenDay, provider: "codex", name: "weekly"),
        ].compactMap { $0 }
        if codex?.fiveHour == nil, codex?.sevenDay == nil, let codexFailure {
            rows.append(ReadOnlyCapacityState(provider: "codex", window: "account", freshness: "unavailable",
                observedAtMs: nil, expired: true, source: codexSource, failureCode: codexFailure.rawValue))
        }
        return rows
    }

    private func rateLimitsExport(
        _ limits: RateLimits?,
        now: Date,
        weeklySource: String? = nil,
        failureCode: String? = nil,
        weeklyFetchedAt: Date? = nil,
        weeklyAccountFingerprint: String? = nil,
        signedOut: Bool = false,
        readHealth: ClaudeQuotaReadHealth? = nil,
        history: [QuotaHistoryPresentation] = [],
        accounts: [QuotaAccountProjection.Value] = []
    ) -> RateLimitsExport {
        // Restart recovery is a wire presentation only, never a RateLimits
        // observation. Only locally collected, identity-verified history can
        // travel under this account proof. Peer history is never re-exported.
        func retained(_ id: String) -> RateWindowExport? {
            guard let proof = weeklyAccountFingerprint else { return nil }
            let local = history.filter { $0.source != "peer" && $0.ownershipVerified && $0.windowID == id && $0.observedAt <= now }
                .max { $0.observedAt < $1.observedAt }
            if let row = local, let reset = row.resetsAt {
                let weekly = row.weeklyPercentage(now: now)
                return RateWindowExport(usagePercent: weekly, reportedPercent: row.percentage, resetsAt: reset,
                    observedAt: row.observedAt, isStale: weekly == nil, validUntil: weekly == nil ? min(reset, row.observedAt) : reset,
                    source: row.source, reasonCode: weekly == nil ? (reset <= now ? .windowExpired : .sourceUnavailable) : .current)
            }
            guard let row = accounts.filter({ $0.source != "peer" && $0.windowID == id
                && $0.account == NetworkStateProjection.accountPseudonym(proof) && $0.observedAt <= now })
                .max(by: { $0.observedAt < $1.observedAt }) else { return nil }
            return RateWindowExport(usagePercent: row.isCurrent ? row.percentage : nil, reportedPercent: row.percentage, resetsAt: row.resetsAt,
                observedAt: row.observedAt, isStale: !row.isCurrent, validUntil: row.validUntil,
                source: row.source, reasonCode: row.reason)
        }
        // A successful complete Claude read may legitimately omit an idle/reset
        // five-hour window. Absence is not a failed read and must not resurrect
        // a superseded percentage. Do not invent zero or a reset timestamp.
        let currentClaudeRead = readHealth?.isCurrentSuccess(now: now) == true
        let fiveHour = currentClaudeRead && (limits?.fiveHour == nil || limits?.fiveHour?.isStale(now: now) == true)
            ? nil : rateWindowExport(limits?.fiveHour, now: now, source: weeklySource ?? (readHealth != nil ? "claude-local" : "local"), currentReadSucceeded: true)
                ?? (currentClaudeRead ? nil : retained("fiveHour"))
        return RateLimitsExport(
            fiveHour: fiveHour,
            weekly: rateWindowExport(limits?.sevenDay, now: now, source: weeklySource ?? (readHealth != nil ? "claude-local" : "local"), currentReadSucceeded: true) ?? retained("weekly"),
            fableWeekly: rateWindowExport(limits?.fableWeekly, now: now, source: weeklySource ?? (readHealth != nil ? "claude-local" : "local"), currentReadSucceeded: true) ?? retained("fableWeekly"),
            failureCode: failureCode,
            weeklySource: weeklySource,
            weeklyFetchedAt: weeklyFetchedAt,
            weeklyAccountFingerprint: weeklyAccountFingerprint,
            signedOut: signedOut ? true : nil,
            readHealth: readHealth
        )
    }

    private func rateWindowExport(_ window: RateLimits.RateWindow?, now: Date, source: String, currentReadSucceeded: Bool) -> RateWindowExport? {
        guard let window else { return nil }
        let validity = QuotaWindowValidity(window: window, source: source, currentReadSucceeded: currentReadSucceeded, now: now)
        return RateWindowExport(
            usagePercent: validity.isCurrent ? window.effectivePercentage(now: now) : nil,
            reportedPercent: window.usedPercentage,
            resetsAt: window.resetsAt,
            observedAt: window.observedAt,
            isStale: !validity.isCurrent,
            validUntil: validity.validUntil,
            source: validity.source,
            reasonCode: validity.reason
        )
    }

    private func weeklyExport(_ weekly: WeeklyAggregate) -> WeeklyExport {
        // One Core call decides both the aggregate's authority and the values it
        // publishes, so a lower bound cannot be published as an exact zero (the
        // same rule the per-session weekly fields already apply).
        let publication = ExternalStateRules.weeklyPublication(
            tokens: weekly.tokens,
            costUSD: roundedCost(weekly.costUSD),
            activeSeconds: weekly.activeSeconds.isFinite ? weekly.activeSeconds : 0,
            contributorWeeksAreExact: weekly.contributorWeeksAreExact
        )
        // The boundary is carried through unchanged: it is identity, not
        // authority, so it must not be gated by the lower-bound decision above.
        return WeeklyExport(
            tokens: publication.tokens,
            costUSD: weekly.costIsKnown ? publication.costUSD : nil,
            activeSeconds: publication.activeSeconds,
            weekId: weekly.weekStart.map { AccountingCalendar.weekKey(for: $0) },
            weekStart: weekly.weekStart.map { Self.weekStartFormatter.string(from: $0) }
        )
    }

    private static let weekStartFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}
