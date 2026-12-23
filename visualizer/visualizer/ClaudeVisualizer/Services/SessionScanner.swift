import Foundation
import SwiftUI
import ClaudeVisualizerCore

/// Scans for active Claude Code sessions and tracks their context window usage.
/// Uses hybrid polling: 1-second fast checks for active task state,
/// 3-second coalesced full scans with file-size caching for stats.
@Observable
@MainActor
class SessionScanner {
    // #177 D: the observed rows live in `PublishedRows`, whose equality is a
    // revision that every publication moves. `ClaudeSession`'s `==` is partial
    // (tokens, cost and display-name overrides are not in it), so a plain
    // observed array would swallow a write the scan gates admitted. Whether to
    // write stays with each provider's `ScanPublicationGate`; an unchanged scan
    // never writes. The properties keep their names and types for every reader.
    private var sessionsPublication = PublishedRows<ClaudeSession>()
    private var codexSessionsPublication = PublishedRows<ClaudeSession>()
    private var hermesSessionsPublication = PublishedRows<ClaudeSession>()
    private var opencodeSessionsPublication = PublishedRows<ClaudeSession>()
    var sessions: [ClaudeSession] {
        get { sessionsPublication.rows }
        set { ObservedAssignment.publish(self, \.sessionsPublication, newValue) }
    }
    var codexSessions: [ClaudeSession] {
        get { codexSessionsPublication.rows }
        set { ObservedAssignment.publish(self, \.codexSessionsPublication, newValue) }
    }
    var hermesSessions: [ClaudeSession] {
        get { hermesSessionsPublication.rows }
        set { ObservedAssignment.publish(self, \.hermesSessionsPublication, newValue) }
    }
    var opencodeSessions: [ClaudeSession] {
        get { opencodeSessionsPublication.rows }
        set { ObservedAssignment.publish(self, \.opencodeSessionsPublication, newValue) }
    }
    /// s127 — what the Hermes/OpenCode scans know about each session they have
    /// read (title, profile, start), keyed by the session's own id. It exists
    /// only so the Usage reports section can name the session PSEUDONYMS the
    /// ledger publishes; it never leaves memory and is never exported. Not
    /// observed: nothing renders from it directly, the report load reads it.
    @ObservationIgnored private(set) var usageSessionDirectory: [String: UsageReportDashboard.SessionDirectoryEntry] = [:]
    // History has no path back into current quota reconciliation or alerts.
    @ObservationIgnored private var quotaHistoryStore = QuotaHistoryStore(
        url: VisualizerPaths.appDirectory().appendingPathComponent("quota-last-success.json"), now: Date())
    private var quotaHistorySelectedProfile: String?
    var peerQuotaHistoryScopeResolver: (() -> String?)?

    func rememberPeerQuota(_ snapshot: PeerState?, now: Date = Date()) {
        guard let snapshot, let peerID = peerQuotaHistoryScopeResolver?() else { return }
        for provider in ["claude", "codex"] {
            let localAccount = provider == "claude" ? claudeAccountFingerprint
                : (codexWeeklyQuotaAccountFingerprint ?? hermesCodexWeeklyAccountFingerprint ?? codexCLIAccountFingerprint)
            let local = provider == "claude" ? rateLimits : codexRateLimits
            saveQuotaHistory(QuotaHistoryCapture.peer(snapshot.rateLimits?[provider], provider: provider,
                peerID: peerID, localAccount: localAccount, local: local, now: now,
                allowDistinctAccount: provider == "codex"), now: now)
        }
    }
    /// Also called after auth/config verdict publication, including nil snapshots.
    func refreshPeerQuotaHistoryPresentation(refusedPeerID: String? = nil) {
        if let refusedPeerID {
            do { try quotaHistoryStore.revokePeer(refusedPeerID) }
            catch { assignIfChanged(\.quotaHistoryWriteFailed, true) }
        }
        exportExternalState()
    }

    var quotaHistoryWriteFailed = false

    // MARK: Quota display clock (#134)

    /// An unchanged limits assignment notifies no view (the scan skips it, and
    /// `RateLimits` is Equatable, so Observation skips it too), yet the views
    /// read the time themselves: a retained 90% reading is 0% once its window
    /// resets, and a short-window reading stops showing when it is too old or
    /// just after a reset. This changes only when one of those instants passes
    /// (`QuotaDisplayDeadlines`), so every view that reads a limits property
    /// below, directly or through `shared…`, is re-evaluated then, with no
    /// session and no new reading needed, and never between deadlines.
    private(set) var quotaClockTick = Date.distantPast
    @ObservationIgnored private var quotaDeadlineWake: QuotaDeadlineWake?

    /// The first instant after `now` at which a quota value that is on screen
    /// (the account windows, the peer's windows, the Codex account rows)
    /// changes by itself.
    private func nextQuotaDeadline(after now: Date) -> Date? {
        QuotaDisplayDeadlines.next(
            limits: [sharedRateLimits, sharedClaudePeerRateLimits, sharedCodexRateLimits, sharedCodexPeerRateLimits],
            accounts: codexQuotaAccounts(includePeer: true, now: now),
            after: now)
    }

    @ObservationIgnored private var quotaWakePlannedAt = Date.distantPast

    /// Arms (or keeps, or drops) the single wake for the next deadline. Called
    /// after each publication, at most once a second: the plan builds the
    /// Codex account rows, which the idle scans must not repeat for every lane.
    private func refreshQuotaDeadlineWake() {
        let now = Date()
        guard now.timeIntervalSince(quotaWakePlannedAt) >= 1 else { return }
        quotaWakePlannedAt = now
        if quotaDeadlineWake == nil {
            quotaDeadlineWake = QuotaDeadlineWake(
                nextDeadline: { [weak self] now in self?.nextQuotaDeadline(after: now) },
                fire: { [weak self] in self?.quotaClockTick = Date() })
        }
        quotaDeadlineWake?.refresh()
    }

    /// Reading the tick is what ties a reader to the deadlines.
    private var storedRateLimits: RateLimits?
    var rateLimits: RateLimits? {
        get { _ = quotaClockTick; return storedRateLimits }
        set { storedRateLimits = newValue }
    }
    /// 1.3.30 — the read-only Claude usage probe's last verdict was "no usable
    /// Claude Code sign-in" (missing or expired). Limit rows with no reading of
    /// their own then read "Waiting for Claude login" (`ClaudeQuotaLoginRules`).
    var claudeQuotaSignedOut = false
    var claudeQuotaReadHealth: ClaudeQuotaReadHealth?
    /// The provider directory's reading of that verdict. Kept here so the
    /// control-channel files never spell the tool's home-folder fragment.
    var quotaReaderDirectoryState: ProviderDirectory.State { .claude(claudeQuotaReadHealth) }
    private var storedCodexRateLimits: RateLimits?
    var codexRateLimits: RateLimits? {
        get { _ = quotaClockTick; return storedCodexRateLimits }
        set { storedCodexRateLimits = newValue }
    }
    /// Provenance for the currently-winning LOCAL weekly Codex account window.
    /// The peer merge intentionally does not rewrite local export provenance.
    var codexWeeklyQuotaSource: String?
    var codexQuotaFailure: HermesCodexQuotaFailure?
    var codexWeeklyQuotaFetchedAt: Date?
    var codexWeeklyQuotaAccountFingerprint: String?
    /// Plan 5 — the latest OFFICIAL app-server capacity observation, for the
    /// connector's disclosure/provenance row. This is account capacity only:
    /// no execution usage, no session data, no ledger fact.
    var codexCapacityObservation: SubscriptionCapacityObservation? {
        subscriptionConnectorCoordinator.displayObservation(now: Date())
    }
    /// The redacted, non-secret receipt of the last connector cycle (state,
    /// authority, plan, per-window percentages, pinned-identity result).
    var codexCapacityReceipt: SubscriptionConnectorReceipt? {
        subscriptionConnectorCoordinator.latestReceipt
    }
    /// Plan 6 — the latest experimental GLM capacity observation. This is
    /// account CAPACITY only: it carries no execution usage, no session, no
    /// token, no cost and no ledger fact, and it is never combined with Plan 4's
    /// OpenCode ledger totals (those describe THIS Mac's consumption; the window
    /// is account-scoped).
    ///
    /// A Mac with no GLM connector of its own shows the live peer's reading
    /// instead (s126, `PeerRules.sharedCapacityObservation`). Display-only: the
    /// export reads `publishedGLMCapacityObservation`, which stays local.
    var glmCapacityObservation: SubscriptionCapacityObservation? {
        let now = Date()
        return PeerRules.sharedCapacityObservation(
            local: subscriptionConnectorCoordinator.displayGLMObservation(now: now),
            peer: peerCapacityResolver?(.glm),
            provider: .glm,
            peerFreshness: .live,
            now: now
        )
    }
    /// The redacted receipt of the last GLM cycle. It never carries the
    /// key-derived correlator.
    var glmCapacityReceipt: SubscriptionConnectorReceipt? {
        subscriptionConnectorCoordinator.latestGLMReceipt
    }
    /// The observation as published, for the external capacity export.
    var publishedGLMCapacityObservation: SubscriptionCapacityObservation? {
        glmCapacityPublishedObservation
    }
    /// Plan 14 — the latest opt-in Kimi capacity observation. This is account
    /// CAPACITY only: it carries no execution usage, no session, no token, no
    /// cost and no ledger fact, and it is never combined with the OpenCode/
    /// Hermes execution lanes (those describe THIS Mac's consumption; the
    /// window is account-scoped).
    /// Falls back to the live peer's reading exactly like GLM (s126).
    var kimiCapacityObservation: SubscriptionCapacityObservation? {
        let now = Date()
        return PeerRules.sharedCapacityObservation(
            local: subscriptionConnectorCoordinator.displayKimiObservation(now: now),
            peer: peerCapacityResolver?(.kimi),
            provider: .kimi,
            peerFreshness: .live,
            now: now
        )
    }
    /// The redacted receipt of the last Kimi cycle. It never carries the
    /// key-derived correlator.
    var kimiCapacityReceipt: SubscriptionConnectorReceipt? {
        subscriptionConnectorCoordinator.latestKimiReceipt
    }
    /// The observation as published, for the external capacity export.
    var publishedKimiCapacityObservation: SubscriptionCapacityObservation? {
        kimiCapacityPublishedObservation
    }
    private var codexRolloutRateLimits: RateLimits?
    private var hermesCodexRateLimits: RateLimits?
    private var hermesCodexWeeklySource: String?
    private var hermesCodexWeeklyAccountFingerprint: String?
    /// Resolves the cross-machine peer's windows for one provider, already gated
    /// on the peer being live. Injected by the app so the scanner never learns
    /// about the networking layer. Nil until a peer is configured.
    ///
    /// Native quota combines all linked readers. The state exporter still
    /// publishes this machine's own observations.
    var peerRateLimitsResolver: ((String) -> PeerRateLimits?)?
    var linkedQuotaResolver: ((String) -> [(label: String, limits: PeerRateLimits)])?

    private func linkedQuota(_ provider: String) -> [(label: String, limits: PeerRateLimits)] {
        if let linkedQuotaResolver { return linkedQuotaResolver(provider) }
        return peerRateLimitsResolver?(provider).map { [(peerQuotaLabel, $0)] } ?? []
    }
    var peerDisplayLabelResolver: (() -> String)?
    /// The live peer's GLM/Kimi capacity export, or nil when the peer is not
    /// live. Injected alongside `peerRateLimitsResolver` (s126).
    var peerCapacityResolver: ((SubscriptionConnectorProviderID) -> PeerCapacity?)?

    /// The usage-report lane's ingestion hook, injected by the app so the
    /// scanner never learns about the coordinator. Called on the main actor
    /// whenever a ledger round COMMITS (a receipt landed or the installation
    /// registered): the usage-summary publication's bounded refresh is what a
    /// failed startup publication was waiting for. Nil until wired.
    var ledgerIngestionObserver: (() -> Void)?

    /// Digest of the Anthropic account this Mac is signed in to. Non-secret, and
    /// the proof that a peer's Claude windows describe the SAME account.
    var claudeAccountFingerprint: String?
    /// Digest of the ChatGPT account the local Codex CLI is signed in to.
    private var codexCLIAccountFingerprint: String?
    /// When this Mac last switched to a different Claude / Codex CLI account
    /// (issue #4). Limit readings observed earlier belong to the previous
    /// account: statusline files and rollouts carry no account of their own.
    private var claudeReadingsCountFrom: Date?
    private var codexRolloutReadingsCountFrom: Date?

    private var claudeQuotaSelection: (limits: RateLimits?, peerOnly: RateLimits?, peerLabel: String?, others: [(label: String, limits: RateLimits)]) {
        PeerRules.quotaGroups(local: rateLimits, fingerprint: claudeAccountFingerprint, linked: linkedQuota("claude"))
    }

    var sharedRateLimits: RateLimits? { claudeQuotaSelection.limits }
    var sharedClaudePeerRateLimits: RateLimits? { claudeQuotaSelection.peerOnly }
    var claudeQuotaAccountLabel: String { claudeQuotaSelection.peerLabel ?? peerQuotaLabel }
    var otherClaudeQuotaAccounts: [(label: String, limits: RateLimits)] { claudeQuotaSelection.others }

    /// Limits wording for the other machine: its ACCOUNT, not the machine (#115).
    var peerQuotaLabel: String {
        PeerRules.peerAccountLabel(peerDisplayLabelResolver?() ?? VisualizerLocalization.text("Other machine"))
    }

    /// Only the Codex windows the peer supplied for an account this Mac does
    /// not have (1.5.15 added the Codex heading's icon; #115 keeps it off a
    /// same-account reading).
    var sharedCodexPeerRateLimits: RateLimits? {
        PeerRules.quotaGroups(local: codexRateLimits, fingerprint: codexWeeklyQuotaAccountFingerprint, linked: linkedQuota("codex")).peerOnly
    }

    var sharedCodexRateLimits: RateLimits? {
        PeerRules.quotaGroups(local: codexRateLimits, fingerprint: codexWeeklyQuotaAccountFingerprint, linked: linkedQuota("codex")).limits
    }

    private var bestCodexWeeklyPeer: PeerRateLimits? {
        let now = Date()
        guard let shown = sharedCodexRateLimits?.sevenDay, shown != codexRateLimits?.sevenDay else { return nil }
        return linkedQuota("codex").first { PeerRules.rateLimits(from: $0.limits, now: now)?.sevenDay == shown }?.limits
    }

    var sharedCodexWeeklyQuotaSource: String? {
        guard let peer = bestCodexWeeklyPeer else { return codexWeeklyQuotaSource }
        return peer.weeklySource ?? "Peer Visualizer account observation"
    }

    var sharedCodexWeeklyQuotaIsFromPeer: Bool { bestCodexWeeklyPeer != nil }

    var sharedCodexWeeklyQuotaFetchedAt: Date? {
        guard let peer = bestCodexWeeklyPeer else { return codexWeeklyQuotaFetchedAt }
        return peer.weeklyFetchedAt ?? peer.weekly?.observedAt
    }

    var sharedCodexWeeklyQuotaAccountFingerprint: String? {
        bestCodexWeeklyPeer?.weeklyAccountFingerprint ?? codexWeeklyQuotaAccountFingerprint
    }
    var weeklyAccumulator: WeeklyAccumulator = WeeklyAccumulator.load(provider: .claude)
    var codexWeeklyAccumulator: WeeklyAccumulator = WeeklyAccumulator.load(provider: .codex)
    var hermesWeeklyAccumulator: WeeklyAccumulator = WeeklyAccumulator.load(provider: .hermes)
    /// Delta ledger over Hermes' CUMULATIVE per-db-session counters — the piece
    /// that makes week-spanning, silently-rolling Hermes sessions safe to
    /// accumulate (see `HermesWeeklyLedger`). Persisted so relaunches keep
    /// their baselines instead of recounting lifetime totals.
    var hermesWeeklyLedger: HermesWeeklyLedger = HermesWeeklyLedgerStore.load()
    @ObservationIgnored private var lastSavedHermesWeeklyLedger: HermesWeeklyLedger?
    @ObservationIgnored private var lastSavedHermesWeeklyLedgerAt: Date?
    private let externalStatePublication = CoalescedAction(
        delay: DomainTiming.ExternalState.publicationCoalescingInterval
    )
    /// Legacy accumulators remain migration/archive state until exact parity.
    /// Current native/export headlines use the durable usage ledger only.
    private(set) var ledgerWeeklyTotals: [SessionProvider: LedgerWeeklyTotals.Value] = [:]
    private var publishedLedgerWeek: String?
    private(set) var weeklyLedgerFailure: String?
    @ObservationIgnored private var weeklyReadGeneration: UInt64 = 0
    @ObservationIgnored private var requestedLedgerWeek: String?
    private let ledgerWeeklyCache = LedgerWeeklyTotalsCache()
    @ObservationIgnored private var weeklyPriceObserver: NSObjectProtocol?

    deinit {
        if let weeklyPriceObserver { NotificationCenter.default.removeObserver(weeklyPriceObserver) }
    }

    private func refreshLedgerWeeklyTotals(ifWeekChanged: Bool = false) {
        // Price settings are an independent input, not a source commit or a
        // new week. Observe once, off the unchanged polling path, and reuse the
        // generation guard so an older in-flight price read cannot win.
        if weeklyPriceObserver == nil {
            weeklyPriceObserver = NotificationCenter.default.addObserver(
                forName: SelfHostedModels.didChange, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshLedgerWeeklyTotals() }
            }
        }
        let now = Date()
        let currentWeek = AccountingCalendar.weekKey(for: now)
        if ifWeekChanged, LedgerWeeklyTotals.refreshWeek(publishedWeek: requestedLedgerWeek, now: now) == nil { return }
        if requestedLedgerWeek != currentWeek {
            assignIfChanged(\.ledgerWeeklyTotals, [:])
            publishedLedgerWeek = nil
        }
        requestedLedgerWeek = currentWeek
        weeklyReadGeneration &+= 1
        let generation = weeklyReadGeneration
        let path = Self.hermesLedgerPath
        let cache = ledgerWeeklyCache
        Task {
            let result = await Task.detached(priority: .utility) {
                Result { () throws -> (String, [SessionProvider: LedgerWeeklyTotals.Value]) in
                    let store = try UsageLedgerStore.openReadOnly(path: path)
                    defer { store.close() }
                    // On startup the first read may pin a different zone than
                    // the machine fallback used to schedule this refresh.
                    let week = AccountingCalendar.weekKey(for: now)
                    return (week, try cache.read(store: store, weekKey: week))
                }
            }.value
            guard generation == self.weeklyReadGeneration else { return }
            switch result {
            case .success((let week, let values)):
                let changed = self.publishedLedgerWeek != week || self.ledgerWeeklyTotals != values || self.weeklyLedgerFailure != nil
                self.requestedLedgerWeek = week
                self.publishedLedgerWeek = week
                self.assignIfChanged(\.ledgerWeeklyTotals, values)
                self.assignIfChanged(\.weeklyLedgerFailure, nil)
                if changed { self.exportExternalState() }
            case .failure:
                self.requestedLedgerWeek = nil
                self.publishedLedgerWeek = nil
                // Never retain an old numeric price when the refreshed price
                // is unavailable, including a failed settings-driven read.
                self.assignIfChanged(\.ledgerWeeklyTotals, [:])
                self.assignIfChanged(\.weeklyLedgerFailure, "Usage ledger unavailable")
                self.exportExternalState()
            }
        }
    }
    var opencodeWeeklyAccumulator: WeeklyAccumulator = WeeklyAccumulator.load(provider: .opencode)
    /// The current calendar week of OpenCode usage — every session with a
    /// message in it, not only the live roster (s127). nil when unreadable; the
    /// lane then falls back to its rows' own weekly split.
    var opencodeWeek: OpenCodeWeeklyReader.Week?
    var recentHookBlocks: [HookBlockEntry] = []
    var recentSessionEvents: [RecentSessionEvent] = []
    @ObservationIgnored private var recentSessionEventStore = RecentSessionEventStore()
    private let externalStateExporter = ExternalStateExporter()
    private let backgroundTaskMeter = BackgroundTaskMeter()
    /// Price-list checks (s125): fed the models in use after each full scan.
    let pricingHealth = PricingHealthMonitor()
    /// PID of each grouped headless child session → the root
    /// session that absorbed it. Rebuilt every full scan.
    @ObservationIgnored private var groupedChildPidOwners: [Int: String] = [:]
    private let accountIdentity = AccountIdentityService()
    private let claudeProviderScanner = ClaudeProviderScanService()
    private let legacyRateLimitScanner = ClaudeProviderScanService()
    /// Whole-file parses run here, off-main and off the fast-scan hot path (F-092).
    private let transcriptParser = TranscriptParseService()
    /// s127: Claude Code / Codex CLI usage-ledger lane, on its own actor and
    /// clock (never on the 1s/3s scan paths).
    private let cliLedger = CLILedgerIngestionService()
    private var claudeFileRateLimits: RateLimits?
    private var currentFileRateLimits: RateLimits?
    private var legacyFileRateLimits: RateLimits?
    private var claudeAPIRateLimits: RateLimits?

    @ObservationIgnored private var fastTimer: Timer?   // 1-second: active task checks only
    @ObservationIgnored private var fullTimer: Timer?   // 3-second: full stat recompute
    @ObservationIgnored private var fastScanTask: Task<Void, Never>?
    @ObservationIgnored private var fullScanTask: Task<Void, Never>?
    @ObservationIgnored private var fullScanState = ScanCoalescingState()
    @ObservationIgnored private var pollingGeneration: UInt64 = 0
    @ObservationIgnored private var claudePublicationRevision = ScanPublicationRevision()
    @ObservationIgnored private var codexPublicationRevision = ScanPublicationRevision()

    // MARK: Unchanged scans do not republish (#127)

    /// Stored fields left out of the scan-publication fingerprint; everything
    /// else in a row, recursively, is compared. `sourceObservedAt` (Hermes and
    /// OpenCode stamp each read with the read time) and `jsonlFileAge`
    /// (`now - mtime`, which only feeds scan-time rules whose verdicts land in
    /// other stored fields) are re-taken on every scan and read by no view;
    /// `labelOrdinal` is assigned from the whole roster after the scan
    /// (`applyLabelOrdinals`). A change in what they derive from (status,
    /// process, a new session) changes the fingerprint through other fields.
    nonisolated static let scanVolatileFields: Set<String> = ["sourceObservedAt", "jsonlFileAge", "labelOrdinal"]
    @ObservationIgnored private var claudeScanGate = ScanPublicationGate(ignoring: SessionScanner.scanVolatileFields)
    @ObservationIgnored private var codexScanGate = ScanPublicationGate(ignoring: SessionScanner.scanVolatileFields)
    @ObservationIgnored private let t3ThreadTitles = T3ThreadTitles(
        home: FileManager.default.homeDirectoryForCurrentUser, provenanceDirectory: VisualizerPaths.appDirectory())
    @ObservationIgnored private var hermesScanGate = ScanPublicationGate(ignoring: SessionScanner.scanVolatileFields)
    @ObservationIgnored private var opencodeScanGate = ScanPublicationGate(ignoring: SessionScanner.scanVolatileFields)
    /// The newest `sourceObservedAt` of each row per provider, kept off the
    /// observed arrays: an unchanged scan leaves those arrays alone, yet the
    /// export's heartbeat must still carry the latest read time.
    @ObservationIgnored private var observedStamps: [SessionProvider: [String: Date]] = [:]

    /// How many full scans replaced the observed rows and how many found them
    /// unchanged and left them alone. For tests and measurements.
    func scanPublicationCounts(_ provider: SessionProvider) -> (published: Int, skipped: Int) {
        let gate: ScanPublicationGate
        switch provider {
        case .claude: gate = claudeScanGate
        case .codex: gate = codexScanGate
        case .hermes: gate = hermesScanGate
        case .opencode: gate = opencodeScanGate
        // Issue #11: no local Antigravity scan exists on the Mac.
        case .antigravity: return (0, 0)
        }
        return (gate.publishedCount, gate.skippedCount)
    }

    // MARK: Unchanged scans do not notify or rewrite (#134)

    /// Writes an observed property only when the value changed. An
    /// `@Observable` setter notifies every view that read the property even
    /// when the new value equals the old one; a full scan every three seconds
    /// re-assigned the same fingerprints and hook lists each time.
    /// #177 D: the one write path (`ObservedAssignment`, Core), so the
    /// Observation tests exercise the same comparison.
    private func assignIfChanged<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<SessionScanner, Value>, _ value: Value) {
        ObservedAssignment.assignIfChanged(self, keyPath, value)
    }

    /// Runs a weekly-accumulator update on a copy and stores it only when it
    /// changed. A mutating call made through the observed property itself
    /// notifies observers every scan, whatever it changed.
    private func updateWeekly(_ keyPath: ReferenceWritableKeyPath<SessionScanner, WeeklyAccumulator>,
                              _ change: (inout WeeklyAccumulator) -> Void) {
        var copy = self[keyPath: keyPath]
        change(&copy)
        assignIfChanged(keyPath, copy)
    }

    /// What each provider's weekly file was last verified or written to hold,
    /// with the file's stamp at that moment.
    @ObservationIgnored private var savedWeekly: [SessionProvider: (value: WeeklyAccumulator, stamp: String?)] = [:]

    /// `WeeklyAccumulator.save()` encodes the whole week, then reads and
    /// decodes the file to compare, on every three-second scan per provider.
    /// When this value was already verified or written and the file has not
    /// been touched since (same stamp), there is nothing to do. Anything else,
    /// a new value or a file changed by someone else, takes the full path.
    private func saveWeekly(_ accumulator: WeeklyAccumulator) {
        let path = WeeklyAccumulator.statsFilePath(provider: accumulator.provider)
        if let saved = savedWeekly[accumulator.provider], saved.value == accumulator,
           let stamp = saved.stamp, stamp == Self.weeklyFileStamp(path) {
            return
        }
        // Remember only what the file is known to hold: a failed write must
        // be retried on the next scan, not skipped.
        if accumulator.save() {
            savedWeekly[accumulator.provider] = (value: accumulator, stamp: Self.weeklyFileStamp(path))
        } else {
            savedWeekly[accumulator.provider] = nil
        }
    }

    /// Inode, modification time and size of a weekly file; nil when missing.
    private static func weeklyFileStamp(_ path: String) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate.bitPattern ?? 0
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        return "\(inode):\(modified):\(size)"
    }

    private func rememberObservedStamps(_ rows: [ClaudeSession], provider: SessionProvider) {
        var stamps: [String: Date] = [:]
        for row in rows { if let at = row.sourceObservedAt { stamps[row.id] = at } }
        if observedStamps[provider] != stamps { observedStamps[provider] = stamps }
    }

    /// The rows as the export should carry them: the observed rows, with the
    /// freshest read time of each row (see `observedStamps`).
    private func exportRows(_ rows: [ClaudeSession]) -> [ClaudeSession] {
        guard let provider = rows.first?.provider, let stamps = observedStamps[provider],
              rows.contains(where: { row in stamps[row.id].map { $0 != row.sourceObservedAt } ?? false })
        else { return rows }
        return rows.map { row in
            guard let stamp = stamps[row.id], stamp != row.sourceObservedAt else { return row }
            var fresh = row
            fresh.sourceObservedAt = stamp
            return fresh
        }
    }
    @ObservationIgnored private var isPolling = false
    @ObservationIgnored private var previousSessions: [String: ClaudeSession] = [:]
    /// sessionId → last-observed goalActive, for golden "accomplished" detection
    /// (fires once on the active→done transition; nil = first scan, never fires).
    @ObservationIgnored private var previousGoalActive: [String: Bool] = [:]
    /// sessionId → last-observed task-list all-done, for the golden completion event.
    @ObservationIgnored private var previousTaskListDone: [String: Bool] = [:]
    /// sessionId → when its last accomplishment fired, so the export carries an
    /// `accomplishedAt` stamp for a short window (Blob World's golden pulse).
    @ObservationIgnored private var lastAccomplishedAt: [String: Date] = [:]
    @ObservationIgnored private var previousRawSessions: [String: ClaudeSession] = [:]
    /// #26: per live subprocess child, the session its weekly entry goes
    /// under (now and when it exits): the row it is listed under, else the
    /// parent its transcript names. Rebuilt every full scan.
    @ObservationIgnored private(set) var weeklySubprocessParentOf: [String: String] = [:]
    /// #26: for each live session id without a row of its own (a same-folder
    /// or subprocess child, or an id from before `/clear`), the row it is
    /// listed under. Rebuilt every full scan.
    @ObservationIgnored private(set) var weeklyRowOf: [String: String] = [:]
    @ObservationIgnored private var cacheHistory: [String: (tokens: Int, date: Date)] = [:]
    @ObservationIgnored private var contextHistory: [String: (tokens: Int, date: Date)] = [:]
    @ObservationIgnored private var hookBlockCounts: [String: Int] = [:]
    @ObservationIgnored private var hookBlockEntries: [String: [HookBlockEntry]] = [:]

    // Incremental parser states — only read new bytes each scan
    @ObservationIgnored private var parserStates: [String: IncrementalParserState] = [:]
    @ObservationIgnored private var lastWeekStart: Date?

    // Incremental states for provider sidecar files
    @ObservationIgnored private var subagentStates: [String: SubagentParserState] = [:]
    // F-036: workflow journal.jsonl completion sets cached by (modDate, size)
    // so the journal is only re-read when it actually changed, not every 3s scan
    @ObservationIgnored private var workflowJournalCache: [String: (modDate: Date, size: Int, completedIds: Set<String>)] = [:]

    // Session metadata cache — avoid re-reading session JSON files
    private struct SessionMeta {
        let pid: Int
        let sessionId: String
        let cwd: String
        let startedAt: Date
        let entrypoint: String?
        let status: String?
        let updatedAt: Date?
    }
    private struct CachedSessionMeta {
        let meta: SessionMeta
        let fileSize: Int
        let modDate: Date?
        /// #194: the file it was read from. The same `<pid>.json` name can
        /// be in two Claude folders; a record from one never stands in for
        /// the other's (`cachedSessionMeta(_:path:)`).
        let path: String
    }
    private struct SyntheticSdkProcess {
        let id: String
        let pid: Int
        let startedAt: Date
        let source: String
        /// What `ScannerDecisionRules.oneShotRunTakesAgentNumber` reads
        /// (#157); empty for a Claude process without a record.
        var cwd: String = ""
        var entrypoint: String?
    }
    @ObservationIgnored private var sessionMetaCache: [String: CachedSessionMeta] = [:]
    /// #194: per `sessions/<pid>.json` name whose record was read from one
    /// of T3 Code's own Claude folders at the last full scan, that folder. A
    /// name not listed is read from the primary folder. A name in two
    /// folders (a record Claude left behind, its pid since reused) is read
    /// from the one whose record started last (`ClaudeSessionListing`).
    @ObservationIgnored private var sessionFileHomes: [String: String] = [:]
    /// #194: per file path, the last good record of a name listed in more
    /// than one folder, as either scan last read it (never a size/date
    /// shortcut, never a record whose process ended).
    @ObservationIgnored private var sessionCollisionRecords = ClaudeSessionCollisionRecords<SessionMeta>()
    @ObservationIgnored private var unregisteredClaudeProcessStarts: [Int: Date] = [:]

    // Transcript-entrypoint detection cache. Unlike Claude `cli` transcripts
    // (which write `entrypoint` on the first line), `sdk-cli` subprocess
    // transcripts can bury the `entrypoint` field tens of KB into the file.
    // Caching means we only pay the cost once per session and never flip a
    // previously-resolved entrypoint back to nil as the file grows.
    @ObservationIgnored private var jsonlEntrypointCache: [String: String] = [:]
    @ObservationIgnored private var jsonlEntrypointLastScannedSize: [String: Int] = [:]

    // Codex scanning state
    @ObservationIgnored private var codexParserStates: [String: CodexParserState] = [:]
    @ObservationIgnored private var codexDisplayRepresentativeByRoot: [String: String] = [:]
    private let codexProviderScanner = CodexProviderScanService()
    @ObservationIgnored private var lastHermesActiveProfiles: Set<String> = []
    @ObservationIgnored private var lastHermesScanRevision: Int?
    @ObservationIgnored private var lastHermesMaterializationNames: [String: String]?
    private let hermesProviderScanner = HermesProviderScanService()
    @ObservationIgnored private var lastOpenCodeScanRevision: Int?
    /// Every OpenCode row of the last scan, settled ones included (#206).
    @ObservationIgnored private var scannedOpenCodeSessions: [ClaudeSession] = []
    @ObservationIgnored private let codexThreadNames = CodexThreadNames()
    private let opencodeProviderScanner = OpenCodeProviderScanService()
    @ObservationIgnored private var previousHermesSessions: [String: ClaudeSession] = [:]
    @ObservationIgnored private var previousCodexSessions: [String: ClaudeSession] = [:]
    @ObservationIgnored private var previousRawCodexSessions: [String: ClaudeSession] = [:]
    @ObservationIgnored private var lastCodexWeekStart: Date?
    private let codexArchiveBackfillVersion = 2

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    init() {
        startPolling()
    }

    /// Same visible name on two live sessions (any provider) → the later one
    /// reads "name 2", by the rule the Linux collector shares (#178). Written
    /// only when an ordinal changes, so an unchanged refresh publishes nothing
    /// new.
    private func applyLabelOrdinals() {
        let all = allSessions
        let ordinals = SessionLabelDisambiguator.liveRowOrdinals(all.map {
            .init(provider: $0.provider.rawValue, id: $0.id, name: $0.baseDisplayName,
                  keepsExactName: $0.t3Title != nil || $0.hidesProviderTitle, startedAt: $0.startedAt)
        })
        func ordinal(_ session: ClaudeSession) -> Int? {
            ordinals[SessionLabelDisambiguator.liveRowKey(provider: session.provider.rawValue, id: session.id)]
        }
        func update(_ list: inout [ClaudeSession]) {
            for index in list.indices {
                let assigned = ordinal(list[index])
                if list[index].labelOrdinal != assigned { list[index].labelOrdinal = assigned }
            }
        }
        func changed(_ list: [ClaudeSession]) -> Bool {
            list.contains { ordinal($0) != $0.labelOrdinal }
        }
        if changed(sessions) { update(&sessions) }
        if changed(codexSessions) { update(&codexSessions) }
        // Hermes names are already assigned from the complete live lineage roster.
        if changed(opencodeSessions) { update(&opencodeSessions) }
    }

    /// The first successful local publication distinguishes an empty directory
    /// from one that has no snapshot yet. Subsequent exports need no UI tick.
    var hasPublishedLocalSnapshot = false

    var allSessions: [ClaudeSession] {
        sessions + codexSessions + hermesSessions + opencodeSessions
    }

    /// Hermes is a first-class Codex quota source even when Codex CLI has never
    /// created a rollout on this machine.
    var hermesUsesCodex: Bool {
        // A profile whose Codex primary is exhausted runs on its fallback, and
        // that is exactly when its Codex limit matters most (s129).
        hermesSessions.contains { session in
            [session.runtimeProvider, session.runtimeRouting?.primaryProvider].contains {
                $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "openai-codex"
            }
        }
    }

    var totalSessionCount: Int {
        ExternalStateRules.counts(for: allSessions.map(\.liveRosterStatus)).total
    }

    var activeSessionCount: Int {
        ExternalStateRules.counts(for: allSessions.map(\.liveRosterStatus)).active
    }

    func knownWeeklyCost(_ provider: SessionProvider) -> Double? { ledgerWeeklyTotals[provider]?.knownCostUSD }

    var weeklyTokens: Int { ledgerWeeklyTotals[.claude]?.tokens ?? 0 }
    var weeklyActiveTime: TimeInterval { ledgerWeeklyTotals[.claude]?.activeSeconds ?? 0 }
    var weeklyCost: Double { ledgerWeeklyTotals[.claude]?.costUSD ?? 0 }
    var codexWeeklyTokens: Int { ledgerWeeklyTotals[.codex]?.tokens ?? 0 }
    var codexWeeklyActiveTime: TimeInterval { ledgerWeeklyTotals[.codex]?.activeSeconds ?? 0 }
    var codexWeeklyCost: Double { ledgerWeeklyTotals[.codex]?.costUSD ?? 0 }
    var hermesWeeklyTokens: Int { ledgerWeeklyTotals[.hermes]?.tokens ?? 0 }
    var hermesWeeklyActiveTime: TimeInterval { ledgerWeeklyTotals[.hermes]?.activeSeconds ?? 0 }
    var hermesWeeklyCost: Double { ledgerWeeklyTotals[.hermes]?.costUSD ?? 0 }
    var opencodeWeeklyTokens: Int { ledgerWeeklyTotals[.opencode]?.tokens ?? 0 }
    var opencodeWeeklyActiveTime: TimeInterval { ledgerWeeklyTotals[.opencode]?.activeSeconds ?? 0 }
    var opencodeWeeklyCost: Double { ledgerWeeklyTotals[.opencode]?.costUSD ?? 0 }

    func startPolling() {
        guard !isPolling else { return }
        isPolling = true
        pollingGeneration &+= 1
        requestFullScan(includeBootstrap: true)
        refreshLedgerWeeklyTotals()
        startCLILedgerLane()

        // Fast timer: active task check (lightweight — just file stat calls)
        fastTimer = Timer.scheduledTimer(
            withTimeInterval: DomainTiming.Polling.fastScanInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.requestFastScan()
            }
        }

        // Full timer: comprehensive scan with caching
        fullTimer = Timer.scheduledTimer(
            withTimeInterval: DomainTiming.Polling.fullScanInterval,
            repeats: true
        ) { [weak scanner = self] _ in
            Task { @MainActor [weak scanner] in
                scanner?.refreshLedgerWeeklyTotals(ifWeekChanged: true)
                scanner?.requestFullScan()
            }
        }
    }

    /// s127: starts the Claude Code / Codex CLI ledger lane. It writes to the
    /// same ledger and installation row as the Hermes/OpenCode lanes, and a
    /// committed round fires the same usage-report refresh hook.
    private func startCLILedgerLane() {
        let service = cliLedger
        let ledgerPath = Self.hermesLedgerPath
        let installationID = Self.hermesLedgerInstallationID
        let machineID = Self.hermesLedgerMachineID
        let onCommit: @MainActor @Sendable () -> Void = { [weak self] in
            self?.refreshLedgerWeeklyTotals()
            self?.ledgerIngestionObserver?()
        }
        Task {
            await service.start(
                ledgerPath: ledgerPath,
                installationID: installationID,
                machineID: machineID,
                onCommit: onCommit
            )
        }
    }

    /// s128 (F-121): imports the other Mac's shared usage into this Mac's
    /// ledger as a separate machine; an import refreshes the usage reports and
    /// the history chart through the same hook as a committed ledger round.
    /// #94: `machineLabel` is this Mac's name for a machine read besides the
    /// first; nil (the first machine) keeps the document's own name. Each
    /// machine's document replaces only that machine's previous import.
    /// #138 (PR #219 round 2): `source` is the connection that delivered the
    /// body (`.first` or `.added(id)`), recorded with the import so the
    /// first machine's rows are named by their connection, never by a label.
    /// No default: every caller says which connection it is.
    func importPeerUsage(_ body: Data, machineLabel: String? = nil,
                         source: UsageLedgerMachineImport.Source?) async -> PeerUsageExchange.ImportReceipt {
        let receipt = await cliLedger.importPeerUsage(
            body,
            ledgerPath: Self.hermesLedgerPath,
            machineID: Self.hermesLedgerMachineID,
            machineLabel: machineLabel,
            source: source
        )
        if case .imported = receipt.result { ledgerIngestionObserver?() }
        return receipt
    }

    func stopPolling() {
        let service = cliLedger
        Task { await service.stop() }
        externalStatePublication.cancel()
        isPolling = false
        pollingGeneration &+= 1
        fastTimer?.invalidate()
        fullTimer?.invalidate()
        fastTimer = nil
        fullTimer = nil
        fastScanTask?.cancel()
        fastScanTask = nil
        fullScanTask?.cancel()
        fullScanTask = nil
        fullScanState.cancel()
    }

    /// Starts the provider-pair scan loop when idle. Timer ticks received
    /// during bootstrap or a slow provider pass collapse into one rerun, so an
    /// older pass can never publish after a newer overlapping pass.
    private func requestFullScan(includeBootstrap: Bool = false) {
        guard isPolling else { return }
        guard fullScanState.request() else { return }
        let generation = pollingGeneration

        fullScanTask = Task { @MainActor in
            if includeBootstrap {
                await bootstrapFromHistory(generation: generation)
            }

            while permitsPublication(generation) {
                await fullScan(generation: generation)
                guard permitsPublication(generation) else { break }
                let processTable = KernelProcessTable.snapshot()
                await codexFullScan(generation: generation, processTable: processTable)
                guard permitsPublication(generation) else { break }
                await hermesFullScan(generation: generation, processTable: processTable)
                guard permitsPublication(generation) else { break }
                await opencodeFullScan(generation: generation, processTable: processTable)
                guard permitsPublication(generation) else { break }
                guard fullScanState.finishPass() else { break }
            }

            if !permitsPublication(generation), pollingGeneration == generation {
                fullScanState.cancel()
            }
            if pollingGeneration == generation {
                fullScanTask = nil
            }
        }
    }

    private func permitsPublication(_ generation: UInt64) -> Bool {
        isPolling && pollingGeneration == generation && !Task.isCancelled
    }

    // MARK: - Fast Scan (1 second) — Active Task Only

    /// Skip timer ticks while the preceding fast pass is awaiting provider I/O.
    /// A stacked queue of stale one-second scans can otherwise publish after a
    /// newer full scan when a filesystem/provider call is temporarily slow.
    private func requestFastScan() {
        guard isPolling else { return }
        guard fastScanTask == nil else { return }
        let generation = pollingGeneration
        let claudeRevision = claudePublicationRevision.lease()
        let codexRevision = codexPublicationRevision.lease()
        fastScanTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await fastScan(generation: generation, publicationRevision: claudeRevision)
            guard permitsPublication(generation) else {
                if pollingGeneration == generation { fastScanTask = nil }
                return
            }
            codexFastScan(publicationRevision: codexRevision)
            if pollingGeneration == generation { fastScanTask = nil }
        }
    }

    /// Lightweight check: only stat file mod times to update active task state.
    /// No file reading, no JSON parsing. ~microseconds per session.
    private func fastScan(generation: UInt64, publicationRevision: UInt64) async {
        guard permitsPublication(generation),
              claudePublicationRevision.permits(publicationRevision) else { return }
        let fm = FileManager.default
        var changed = false

        for i in sessions.indices {
            guard i < sessions.count else { break }
            let session = sessions[i]
            let jsonlPath = PathResolver.jsonlPath(cwd: session.cwd, sessionId: session.id)

            // Check file modification time
            let fileModDate: Date? = {
                guard let attrs = try? fm.attributesOfItem(atPath: jsonlPath),
                      let mod = attrs[.modificationDate] as? Date else { return nil }
                return mod
            }()
            let fileAge = fileModDate.map { Date().timeIntervalSince($0) } ?? .infinity

            // Claude's live session metadata is authoritative when present.
            // JSONL writes can go quiet for minutes while the model is still
            // thinking, so do not infer "available" from file age alone.
            let processState = claudeSessionProcessState(pid: session.pid)
            let parserFallbackActive = ScannerDecisionRules.fastScanParserFallbackActive(
                mainTurnWasActive: session.currentTaskIsActive,
                jsonlFileAge: fileAge,
                hasOpenForegroundToolUse: parserStates[session.id]?.hasOpenForegroundToolUse ?? false
            )
            let isNowActive = ScannerDecisionRules.claudeSessionIsWorking(
                parserTaskIsActive: parserFallbackActive,
                processStatus: processState.status,
                sessionJSONUpdatedAt: processState.updatedAt,
                jsonlLastWrittenAt: fileModDate
            )
            // Active-task continuity (must match fullScan): the operational dot
            // still follows the MAIN turn (`currentTaskIsActive = isNowActive`,
            // so it flips to "Available · N agents" when the turn idles), but the run
            // START is preserved while background agents/workflows keep churning
            // so the Active Tasks timer doesn't flicker out and back every fast
            // tick (the "constantly jumping" symptom). When the main turn is idle
            // but agents are active we keep the existing start only — fullScan
            // owns recovering it from the parser's task start; the fast scan must
            // not fabricate a fresh (wrong, recent) start here.
            let activeStart: Date?
            if isNowActive {
                activeStart = session.currentTaskStart ?? processState.updatedAt ?? fileModDate
            } else if sessions[i].activeChildAgentCount > 0 {
                activeStart = session.currentTaskStart
            } else {
                activeStart = nil
            }

            // Only mutate when value actually changes (avoids unnecessary @Observable notifications)
            if sessions[i].currentTaskIsActive != isNowActive
                || sessions[i].currentTaskStart != activeStart {
                sessions[i].currentTaskIsActive = isNowActive
                sessions[i].currentTaskStart = activeStart
                changed = true
                claudeScanGate.invalidate()
            }

            // Fast-check subagent active state
            for j in sessions[i].subagents.indices {
                guard i < sessions.count,
                      sessions[i].id == session.id,
                      j < sessions[i].subagents.count else { break }
                let agent = sessions[i].subagents[j]
                let agentActive: Bool

                if agent.subagentType == "process" || agent.subagentType == "worktree" || agent.subagentType == "workflow" {
                    // Process/worktree children: fullScan handles active state.
                    // Don't override here — worktree children have no subagent JSONL
                    // files, so the file-age check would always return infinity.
                    // Workflow subagents live under the nested
                    // `subagents/workflows/<wfid>/` path that `regularSubagentFileMatch`
                    // does not search, and their completion comes from the workflow
                    // journal — so fullScan owns them too (avoids a stale "flash").
                    continue
                } else {
                    // Regular file-based subagent: complete if parent received
                    // its tool_result, or if the child JSONL has gone stale.
                    let fileMatch = await regularSubagentFileMatch(
                        cwd: session.cwd,
                        preferredSessionId: session.id,
                        agentId: agent.id
                    )
                    guard permitsPublication(generation),
                          claudePublicationRevision.permits(publicationRevision) else { return }
                    // fullScan can mutate sessions while awaiting — re-validate
                    guard i < sessions.count,
                          j < sessions[i].subagents.count,
                          sessions[i].id == session.id,
                          sessions[i].subagents[j].id == agent.id else { continue }
                    let lastWrite = Date().addingTimeInterval(-fileMatch.fileAge)
                    let isCompleted = fileMatch.sessionIds.contains {
                        parserStates[$0]?.completedAgentIds.contains(agent.id) == true
                            && SubagentStatusRules.completionIsCurrent(
                                completedAt: parserStates[$0]?.agentCompletionDates[agent.id],
                                lastWrite: lastWrite
                            )
                    }
                    // The open-tool state comes from the full scan's parse of the
                    // same file (s130), at most one full-scan interval old.
                    let hasOpenTool = fileMatch.paths.contains {
                        subagentStates[$0]?.hasOpenForegroundToolUse == true
                    }
                    let didComplete = SubagentStatusRules.didCompleteRegularSubagent(
                        parentResolved: agent.didComplete || isCompleted,
                        fileAge: fileMatch.fileAge,
                        hasOpenForegroundToolUse: hasOpenTool
                    )
                    agentActive = !didComplete
                        && fileMatch.fileAge < SubagentStatusRules.staleFileAge(hasOpenForegroundToolUse: hasOpenTool)

                    if sessions[i].subagents[j].didComplete != didComplete {
                        var updated = agent
                        updated.isActive = agentActive
                        updated.didComplete = didComplete
                        sessions[i].subagents[j] = updated
                        changed = true
                        claudeScanGate.invalidate()
                        continue
                    }
                }

                if sessions[i].subagents[j].isActive != agentActive {
                    sessions[i].subagents[j].isActive = agentActive
                    changed = true
                    claudeScanGate.invalidate()
                }
            }
        }

        if await refreshSyntheticSdkAgentsFast(
            generation: generation,
            publicationRevision: publicationRevision
        ) {
            changed = true
            claudeScanGate.invalidate()
        }
        guard permitsPublication(generation),
              claudePublicationRevision.permits(publicationRevision) else { return }

        if removeAvailabilityEventsForActiveSessions((sessions + codexSessions).map(\.recentEventSnapshot)) {
            changed = true
            claudeScanGate.invalidate()
        }

        if changed {
            exportExternalState(onlyIfInputsChanged: true)
        }
    }

    /// #194: the primary folder's `sessions` files, then those of T3 Code's
    /// own Claude folders (`ClaudeSessionListing`). The full scan and the
    /// one-second pass both list every folder, one small listing each; which
    /// folders exist is looked up again only every few seconds
    /// (`SourceRegistry.current`). nil when the primary folder cannot be
    /// read, as before.
    private func claudeSessionListing(authoritative: Bool = false) async -> ClaudeSessionListing.Listing? {
        let sessionsDir = PathResolver.sessionsDir
        let additionalHomes = PathResolver.additionalClaudeHomes
        let primary: [String]?
        if authoritative {
            if case .contents(let contents) = await claudeProviderScanner.authoritativeDirectoryContents(atPath: sessionsDir) {
                primary = contents
            } else {
                primary = nil
            }
        } else {
            primary = await claudeProviderScanner.directoryContents(atPath: sessionsDir)
        }
        var primaryIsMissing = false
        if primary == nil, !additionalHomes.isEmpty,
           case .contents(let contents) = await claudeProviderScanner.authoritativeOptionalDirectoryContents(atPath: sessionsDir) {
            // Verified missing reads as empty; anything else stays unread.
            primaryIsMissing = contents.isEmpty
        }
        var additional: [(home: String, files: [String]?)] = []
        for home in additionalHomes {
            let files = await claudeProviderScanner.directoryContents(atPath: home + "/sessions")
            additional.append((home, files))
        }
        // A name in more than one folder: the record that started last wins
        // (only those records are read here). #137: one caught mid-rewrite
        // keeps its own file's last good record, which is kept while the
        // name still collides.
        var collidingPaths = Set<String>()
        let listing = ClaudeSessionListing.merge(primary: primary, primaryIsMissing: { primaryIsMissing }, additional: additional,
                                                 startedAt: { home, file in
            let path = Self.sessionFilePath(file, home: home)
            collidingPaths.insert(path)
            return self.sessionRecordStart(file, path: path)
        })
        if listing != nil { sessionCollisionRecords.keep(only: collidingPaths) }
        return listing
    }

    /// #194: one session file's path, in the primary folder (nil home) or
    /// one of T3 Code's.
    private static func sessionFilePath(_ file: String, home: String?) -> String {
        home.map { "\($0)/sessions/\(file)" } ?? "\(PathResolver.sessionsDir)/\(file)"
    }

    /// #194: the last good record of `file`, only when it was read from
    /// `path`: a record from another folder never stands in for this one.
    private func cachedSessionMeta(_ file: String, path: String) -> CachedSessionMeta? {
        guard let cached = sessionMetaCache[file], cached.path == path else { return nil }
        return cached
    }

    /// #194: when the usable record of `file` at `path` (a name listed in
    /// more than one folder) started, or nil. A complete read is kept.
    private func sessionRecordStart(_ file: String, path: String) -> Date? {
        sessionCollisionRecords.usableRecord(
            path: path,
            read: ClaudeSessionRecordRules.read(FileManager.default.contents(atPath: path), record: { Self.sessionMeta(from: $0) }),
            fallback: cachedSessionMeta(file, path: path)?.meta,
            isAlive: { Self.isAlive(pid: $0.pid) }
        )?.startedAt
    }

    /// #194: the last good record of `file` at `path`: the one kept for a
    /// name in two folders, else the full scan's of that same file.
    private func lastGoodSessionRecord(_ file: String, path: String) -> SessionMeta? {
        sessionCollisionRecords.lastGood(path) ?? cachedSessionMeta(file, path: path)?.meta
    }

    /// Discover transient Claude children on the one-second path. Jobbot uses
    /// `--no-session-persistence`, so its live `claude --print` process may
    /// have no sidecar metadata and can complete between full scans.
    private func refreshSyntheticSdkAgentsFast(
        generation: UInt64,
        publicationRevision: UInt64
    ) async -> Bool {
        guard !sessions.isEmpty else { return false }
        let listing = await claudeSessionListing()
        guard let listing else { return false }
        guard permitsPublication(generation),
              claudePublicationRevision.permits(publicationRevision) else { return false }

        // #194: T3 Code's folders are listed here exactly as the primary one
        // is (one small listing each), so a session started there a moment
        // ago counts as registered at once and never shows as an extra row.
        let additionalFiles = listing.fileHomes
        let files = listing.files
        let fm = FileManager.default
        var processes: [SyntheticSdkProcess] = []
        var registeredPids: Set<Int> = []
        for file in files where file.hasSuffix(".json") {
            let path = Self.sessionFilePath(file, home: additionalFiles[file])
            // #137: a record caught mid-rewrite keeps the full scan's last
            // good record, so its live pid is not mistaken for an
            // unregistered Claude process for one tick.
            let read = ClaudeSessionRecordRules.read(fm.contents(atPath: path), record: { Self.sessionMeta(from: $0) })
            if case .record(let complete) = read { sessionCollisionRecords.update(path, with: complete) }
            guard let record = ClaudeSessionRecordRules.usableRecord(
                    read,
                    lastGood: lastGoodSessionRecord(file, path: path),
                    isAlive: { Self.isAlive(pid: $0.pid) }
                  ),
                  Self.isAlive(pid: record.pid) else {
                continue
            }
            registeredPids.insert(record.pid)
            // #157: the one rule for every place that lists, counts or
            // announces a Claude run. SDK one-shots and Hermes helper runs are
            // never roots; while live they are process agents of the Claude
            // session that started them.
            guard ScannerDecisionRules.isClaudeOneShotRun(
                cwd: record.cwd,
                entrypoint: record.entrypoint
            ) else {
                continue
            }
            processes.append(
                SyntheticSdkProcess(
                    id: record.sessionId,
                    pid: record.pid,
                    startedAt: record.startedAt,
                    source: "sdk-cli",
                    cwd: record.cwd,
                    entrypoint: record.entrypoint
                )
            )
        }
        processes.append(contentsOf: await unregisteredClaudeProcesses(excluding: registeredPids))
        guard permitsPublication(generation),
              claudePublicationRevision.permits(publicationRevision) else { return false }
        processes.sort {
            if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
            return $0.id < $1.id
        }

        let existingSdkAgents = Dictionary(
            sessions.flatMap(\.subagents)
                .filter(isSyntheticSdkAgent)
                .map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var updated = sessions
        for index in updated.indices {
            updated[index].subagents.removeAll(where: isSyntheticSdkAgent)
        }
        // #157: a Hermes helper run no Claude session started is left out
        // without taking an "SDK agent N" number.
        let numbered = processes.map { process in
            (process: process, parentIndex: syntheticSdkParentIndex(
                pid: process.pid,
                startedAt: process.startedAt,
                in: updated
            ))
        }.filter {
            ScannerDecisionRules.oneShotRunTakesAgentNumber(
                hasOwner: $0.parentIndex != nil, cwd: $0.process.cwd, entrypoint: $0.process.entrypoint)
        }
        for (index, entry) in numbered.enumerated() {
            guard let parentIndex = entry.parentIndex else {
                continue
            }
            let process = entry.process
            let ordinal = index + 1
            if let existing = existingSdkAgents[process.id],
               existing.displayName == "SDK agent \(ordinal)" {
                updated[parentIndex].subagents.append(existing)
            } else {
                updated[parentIndex].subagents.append(
                    syntheticSdkAgent(from: process, ordinal: ordinal)
                )
            }
        }

        guard claudePublicationRevision.permits(publicationRevision),
              updated.map(\.subagents) != sessions.map(\.subagents) else { return false }
        claudeScanGate.invalidate()
        sessions = updated
        return true
    }

    private func unregisteredClaudeProcesses(excluding registeredPids: Set<Int>) async -> [SyntheticSdkProcess] {
        let livePids = await claudeProviderScanner.liveClaudePids()
        let processPids = ScannerDecisionRules.unregisteredClaudeProcessPids(
            livePids: livePids,
            registeredSessionPids: registeredPids
        )
        let survivingPids = Set(processPids)
        unregisteredClaudeProcessStarts = unregisteredClaudeProcessStarts.filter {
            survivingPids.contains($0.key)
        }

        return processPids.map { pid in
            let startedAt = unregisteredClaudeProcessStarts[pid] ?? Date()
            unregisteredClaudeProcessStarts[pid] = startedAt
            return SyntheticSdkProcess(
                id: "unregistered-claude-\(pid)",
                pid: pid,
                startedAt: startedAt,
                source: "unregistered claude"
            )
        }
    }

    // MARK: - Full Scan (3 seconds) — Cached Stats

    /// Comprehensive scan with file-size caching. Only re-parses files that changed.
    private func fullScan(generation: UInt64) async {
        // Cheap after the first read (cached behind mtime + a re-read interval);
        // the account behind a login does not change without an explicit sign-out.
        // #134: these are observed properties; an assignment notifies every
        // view that read them even when the value is the same, so each one is
        // written only when it changed.
        let accountFingerprint = await accountIdentity.claudeAccountFingerprint()
        if claudeAccountFingerprint != accountFingerprint { claudeAccountFingerprint = accountFingerprint }
        let cliAccountFingerprint = await accountIdentity.codexAccountFingerprint()
        if codexCLIAccountFingerprint != cliAccountFingerprint { codexCLIAccountFingerprint = cliAccountFingerprint }
        let accountReadingsFrom = await accountIdentity.claudeReadingsCountFrom
        if claudeReadingsCountFrom != accountReadingsFrom { claudeReadingsCountFrom = accountReadingsFrom }
        let rolloutReadingsFrom = await accountIdentity.codexReadingsCountFrom
        if codexRolloutReadingsCountFrom != rolloutReadingsFrom { codexRolloutReadingsCountFrom = rolloutReadingsFrom }
        let fm = FileManager.default
        let sessionsDir = PathResolver.sessionsDir
        let weekStart = weeklyAccumulator.weekStart
        let hookSnapshot = await claudeProviderScanner.hookLogSnapshot()
        guard permitsPublication(generation) else { return }
        if hookBlockCounts != hookSnapshot.counts { hookBlockCounts = hookSnapshot.counts }
        if hookBlockEntries != hookSnapshot.entries { hookBlockEntries = hookSnapshot.entries }
        if recentHookBlocks != hookSnapshot.recentEntries { recentHookBlocks = hookSnapshot.recentEntries }

        // #194: T3 Code's own Claude folders are listed after the primary one.
        guard let listing = await claudeSessionListing(authoritative: true) else { return }
        guard permitsPublication(generation) else { return }
        let files = listing.files
        let fileHomes = listing.fileHomes
        sessionFileHomes = fileHomes
        PathResolver.beginSessionHomeScan()
        let currentMetaFiles = Set(files.filter { $0.hasSuffix(".json") })
        sessionMetaCache = sessionMetaCache.filter { currentMetaFiles.contains($0.key) }

        // Week boundary change → invalidate all incremental states
        if let prev = lastWeekStart, prev != weekStart {
            parserStates.removeAll()
            subagentStates.removeAll()
            workflowJournalCache.removeAll()
        }
        lastWeekStart = weekStart

        var activeSessionsById: [String: (session: ClaudeSession, isDirectMatch: Bool)] = [:]
        var syntheticSdkTempSessions: [ClaudeSession] = []
        var syntheticSdkEntrypoints: [String: String] = [:]
        // #15: per row, the session its transcript's `derived-from` record
        // names as having started it as a subprocess, and the session ids the
        // row is known as (its own and its live record's).
        var subprocessParents: [String: String] = [:]
        var subprocessKnownAs: [String: [String]] = [:]

        // Pre-pass 1: load all live SessionMeta entries.
        var liveMetas: [(file: String, meta: SessionMeta)] = []
        var registeredLivePids: Set<Int> = []
        for file in files where file.hasSuffix(".json") {
            let fileHome = fileHomes[file]
            let filePath = fileHome.map { "\($0)/sessions/\(file)" } ?? "\(sessionsDir)/\(file)"
            // #194: the cached record only when it came from this same file.
            let cachedMeta = cachedSessionMeta(file, path: filePath)
            let attrs = try? fm.attributesOfItem(atPath: filePath)
            let fileSize = attrs?[.size] as? Int ?? 0
            let modDate = attrs?[.modificationDate] as? Date

            let meta: SessionMeta
            if let cached = cachedMeta,
               cached.fileSize == fileSize,
               cached.modDate == modDate {
                guard Self.isAlive(pid: cached.meta.pid) else {
                    sessionMetaCache.removeValue(forKey: file)
                    continue
                }
                registeredLivePids.insert(cached.meta.pid)
                let isSyntheticSdkTempSession = ScannerDecisionRules.isClaudeOneShotRun(
                    cwd: cached.meta.cwd,
                    entrypoint: cached.meta.entrypoint
                )
                if !fm.fileExists(atPath: cached.meta.cwd) && !isSyntheticSdkTempSession {
                    sessionMetaCache.removeValue(forKey: file)
                    continue
                }
                meta = cached.meta
            } else {
                // #137: Claude Code rewrites this file in place (truncate,
                // then write) on every status change. A read in between finds
                // it empty or cut off, which says nothing about the session:
                // a live process keeps its last good record instead of
                // leaving the roster (and being finalized) for one scan. Only
                // a complete record is cached, so the next scan reads again.
                let read = ClaudeSessionRecordRules.read(
                    fm.contents(atPath: filePath),
                    record: { Self.sessionMeta(from: $0) }
                )
                guard let m = ClaudeSessionRecordRules.usableRecord(
                    read,
                    lastGood: sessionCollisionRecords.lastGood(filePath) ?? cachedMeta?.meta,
                    isAlive: { Self.isAlive(pid: $0.pid) }
                ) else {
                    sessionMetaCache.removeValue(forKey: file)
                    continue
                }
                let alive = Self.isAlive(pid: m.pid)
                if alive { registeredLivePids.insert(m.pid) }
                let isSyntheticSdkTempSession = ScannerDecisionRules.isClaudeOneShotRun(
                    cwd: m.cwd,
                    entrypoint: m.entrypoint
                )
                if !alive || (!fm.fileExists(atPath: m.cwd) && !isSyntheticSdkTempSession) {
                    sessionMetaCache.removeValue(forKey: file)
                    continue
                }
                if ClaudeSessionRecordRules.isComplete(read) {
                    sessionMetaCache[file] = CachedSessionMeta(meta: m, fileSize: fileSize, modDate: modDate, path: filePath)
                    sessionCollisionRecords.update(filePath, with: m)
                }
                meta = m
            }
            PathResolver.noteSessionHome(meta.sessionId, home: fileHome ?? PathResolver.claudeHome)
            liveMetas.append((file: file, meta: meta))
        }

        // Pre-pass 2: build the set of sessionIds currently owned by live
        // registered Claude PIDs. The resolver uses this to refuse swapping
        // a parent's transcript to a sibling that has its own session.json
        // — a separate live process is its own row, not a transcript
        // rotation.
        let registeredLiveSessionIds: Set<String> = Set(liveMetas.map { $0.meta.sessionId })
        // Session dirs whose subagent week usage was read this scan; the
        // off-main usage cache keeps only these (s127).
        var liveSubagentUsageDirs: Set<String> = []

        for (_, meta) in liveMetas {
            let effectiveMeta = await resolveEffectiveSessionMeta(
                from: meta,
                registeredLiveSessionIds: registeredLiveSessionIds
            )
            guard permitsPublication(generation) else { return }

            let jsonlPath = PathResolver.jsonlPath(cwd: effectiveMeta.cwd, sessionId: effectiveMeta.sessionId)
            let effectiveEntrypoint = effectiveMeta.entrypoint
                ?? jsonlEntrypoint(sessionId: effectiveMeta.sessionId, cwd: effectiveMeta.cwd)
            // #157: SDK one-shots and Hermes helper runs (#148) are never
            // roots: no row, no Claude Code count, no Recent Events entry, no
            // completion notification. Same rule as the Linux collector.
            let isSyntheticSdkTempSession = ScannerDecisionRules.isClaudeOneShotRun(
                cwd: effectiveMeta.cwd,
                entrypoint: effectiveEntrypoint
            )

            let jsonlAttrs = try? fm.attributesOfItem(atPath: jsonlPath)
            let fileSize = jsonlAttrs?[.size] as? Int ?? 0
            let jsonlModDate = jsonlAttrs?[.modificationDate] as? Date
            let jsonlFileAge = jsonlModDate.map { Date().timeIntervalSince($0) } ?? .infinity

            // Incremental parse: only read new bytes since last scan
            let parserState: IncrementalParserState
            if let existing = parserStates[effectiveMeta.sessionId] {
                if existing.byteOffset < fileSize {
                    ConversationParser.parseIncremental(
                        from: jsonlPath, into: existing, weekStart: weekStart
                    )
                }
                parserState = existing
            } else if fileSize > 0 {
                // From-zero catch-up (relaunch, week-boundary state reset)
                // re-reads the WHOLE transcript — off-main (F-092). The state
                // is published only once fully built, so the 1s fast scan can
                // never observe a half-parsed state (a missing entry already
                // reads as not-active there).
                let fresh = await transcriptParser.bootstrapParserState(
                    jsonlPath: jsonlPath, weekStart: weekStart
                )
                guard permitsPublication(generation) else { return }
                parserStates[effectiveMeta.sessionId] = fresh
                parserState = fresh
            } else {
                parserState = IncrementalParserState()
                parserStates[effectiveMeta.sessionId] = parserState
            }
            // Always snapshot (active-task detection depends on wall-clock time)
            let stats = ConversationParser.snapshot(
                from: parserState, jsonlPath: jsonlPath, weekStart: weekStart
            )

            // Prefer Claude's live busy/idle status when present, but only
            // when the session JSON has actually been written more recently
            // than the JSONL — otherwise its `busy`/`shell` is just an echo
            // of evidence the parser has already processed (vector_09: CLI
            // stopped updating status after a final response, leaving
            // `shell` pinned for 11h alongside an equally old JSONL).
            let isCurrentlyActive = ScannerDecisionRules.claudeSessionIsWorking(
                parserTaskIsActive: stats.currentTaskIsActive,
                processStatus: effectiveMeta.status,
                sessionJSONUpdatedAt: effectiveMeta.updatedAt,
                jsonlLastWrittenAt: jsonlModDate
            )
            let currentTaskStart = isCurrentlyActive
                ? (stats.currentTaskStart
                    ?? parserState.currentTaskStartDate
                    ?? parserState.realTurnStart
                    ?? effectiveMeta.updatedAt
                    ?? jsonlModDate
                    ?? effectiveMeta.startedAt)
                : nil

            // Calculate cache velocity
            let now = Date()
            let cacheVelocityResult = ScannerDecisionRules.tokenVelocity(
                previous: cacheHistory[effectiveMeta.sessionId].map {
                    ScannerDecisionRules.VelocitySample(tokens: $0.tokens, date: $0.date)
                },
                currentTokens: stats.totalCacheCreation,
                now: now,
                allowNegativeDelta: true
            )
            let velocity = cacheVelocityResult.tokensPerMinute
            cacheHistory[effectiveMeta.sessionId] = (
                cacheVelocityResult.nextSample.tokens,
                cacheVelocityResult.nextSample.date
            )

            // Calculate context velocity
            let ctxUsed = stats.usage?.contextWindowUsed ?? 0
            let contextVelocityResult = ScannerDecisionRules.tokenVelocity(
                previous: contextHistory[effectiveMeta.sessionId].map {
                    ScannerDecisionRules.VelocitySample(tokens: $0.tokens, date: $0.date)
                },
                currentTokens: ctxUsed,
                now: now
            )
            let ctxVelocity = contextVelocityResult.tokensPerMinute
            contextHistory[effectiveMeta.sessionId] = (
                contextVelocityResult.nextSample.tokens,
                contextVelocityResult.nextSample.date
            )

            guard let workflowSpawned = await workflowWeeklySpawnedCount(
                sessionDirs: sessionDirs(
                    cwd: effectiveMeta.cwd,
                    sessionIds: [effectiveMeta.sessionId, meta.sessionId]
                ),
                weekStart: weekStart
            ) else { return }
            guard permitsPublication(generation) else { return }
            guard let scannedSubagents = await scanSubagents(
                cwd: effectiveMeta.cwd,
                sessionIds: [effectiveMeta.sessionId, meta.sessionId],
                parentIsActive: isCurrentlyActive
            ) else { return }
            guard permitsPublication(generation) else { return }
            // Task/Workflow subagent transcripts are real usage that no main
            // transcript carries: the session's WEEKLY row includes them
            // (s127). Session totals, velocity and cost-per-turn stay the
            // main transcript's own.
            let usageDirs = sessionDirs(
                cwd: effectiveMeta.cwd,
                sessionIds: [effectiveMeta.sessionId, meta.sessionId]
            )
            liveSubagentUsageDirs.formUnion(usageDirs)
            let subagentWeekly = await transcriptParser.liveSubagentWeeklyUsage(
                sessionDirs: usageDirs,
                weekStart: weekStart
            )
            guard permitsPublication(generation) else { return }

            var session = ClaudeSession(
                id: effectiveMeta.sessionId,
                pid: effectiveMeta.pid,
                cwd: effectiveMeta.cwd,
                startedAt: effectiveMeta.startedAt,
                usage: stats.usage,
                activeTime: stats.activeTime,
                currentTaskStart: currentTaskStart,
                currentTaskIsActive: isCurrentlyActive,
                hasPendingToolCall: stats.hasPendingToolCall,
                activeTools: stats.activeTools,
                totalTokensConsumed: stats.totalTokensConsumed,
                estimatedCostUSD: stats.estimatedCostUSD,
                claudeCacheCosts: stats.claudeCacheCosts,
                unpricedTokens: stats.unpricedTokens,
                weeklyUnpricedTokens: stats.weeklyUnpricedTokens + subagentWeekly.unpricedTokens,
                weeklyTokensConsumed: stats.weeklyTokensConsumed + subagentWeekly.tokens,
                weeklyActiveTime: stats.weeklyActiveTime,
                weeklyCostUSD: stats.weeklyCostUSD + subagentWeekly.cost,
                weeklyCacheCreation: stats.weeklyCacheCreation + subagentWeekly.cacheCreation,
                weeklyCacheRead: stats.weeklyCacheRead + subagentWeekly.cacheRead,
                weeklyInputTokens: stats.weeklyInputTokens + subagentWeekly.inputTokens,
                weeklyToolCounts: stats.weeklyToolCounts,
                weeklyCompactionCount: stats.weeklyCompactionCount,
                weeklySubagentsSpawned: stats.weeklySubagentsSpawned + workflowSpawned,
                totalCacheCreation: stats.totalCacheCreation,
                totalCacheRead: stats.totalCacheRead,
                totalInputTokens: stats.totalInputTokens,
                cacheVelocity: velocity,
                hookBlockCount: hookBlockCounts[effectiveMeta.cwd] ?? 0,
                hookBlocks: hookBlockEntries[effectiveMeta.cwd] ?? [],
                isAlive: true,
                turns: stats.turns,
                subagents: scannedSubagents,
                toolCounts: stats.toolCounts,
                compactionCount: stats.compactionCount,
                contextVelocity: ctxVelocity,
                longestTaskDuration: stats.longestTaskDuration,
                jsonlLastModifiedAt: jsonlModDate,
                jsonlFileAge: jsonlFileAge
            )
            session.lastEntryDate = stats.lastEntryDate
            session.toolTitle = SessionFolderName.toolTitle(parserState.toolTitle)
            session.gitBranch = parserState.gitBranch
            session.goalActive = parserState.goalActive
            session.goalObjective = parserState.goalObjective
            // F-046: resolve a Claude goal's END. There is no transcript
            // clear-marker — the session-scoped Stop hook auto-clears silently
            // when met, so a goal resolves once its session reaches genuine idle
            // (`!isCurrentlyActive`). Tell accomplished (clean final turn → hook
            // allowed the stop) from abandoned (parked mid-turn) so the golden
            // celebration only fires on real accomplishment. Mutating `parserState`
            // (a persisted reference) makes the clear stick across scans.
            if session.goalActive, !isCurrentlyActive {
                switch GoalRules.claudeGoalResolution(
                    sessionWorking: false,
                    lastResponseWasFinal: stats.lastResponseWasFinal
                ) {
                case .active:
                    break
                case .accomplished:
                    parserState.goalActive = false
                    parserState.goalObjective = nil
                    session.goalActive = false
                    // Keep session.goalObjective for THIS scan so the golden event
                    // can name the objective; parserState is cleared so it won't
                    // persist past this scan.
                case .abandoned:
                    parserState.goalActive = false
                    parserState.goalObjective = nil
                    session.goalActive = false
                    session.goalObjective = nil
                    // Suppress the golden event: an interrupted goal wasn't met.
                    previousGoalActive[session.id] = false
                }
            }
            session.shellCount = parserState.backgroundShellCount
            session.monitorCount = parserState.backgroundMonitorCount
            session.backgroundTasks = parserState.openBackgroundTaskList.map { entry in
                BackgroundTaskInfo(
                    id: entry.id,
                    kind: entry.detail.kind,
                    label: entry.detail.label,
                    description: entry.detail.description,
                    startedAt: entry.detail.startedAt
                )
            }
            let taskSummary = ClaudeTaskListReader.summary(sessionId: effectiveMeta.sessionId)
            session.taskListTotal = taskSummary.total
            session.taskListCompleted = taskSummary.completed
            // Active-task continuity across background work (owner's model): a
            // branch whose main turn is idle but whose workflow/agents are still
            // running is still ONE active task. The line-553 computation set
            // `currentTaskStart = nil` because the main turn is idle, so recover
            // the original task start here (subagents are now attached, so
            // `hasActiveWork` is computable) — the Active Tasks timer then spans
            // the whole autonomous run instead of vanishing between workflow
            // phases. The parser's currentTaskStartDate persists across the gap
            // (only cleared by /clear or a new human message), so it is the true
            // run start; fall back to the first real turn / last entry / session
            // start, never the file mtime.
            if session.currentTaskStart == nil, session.hasActiveWork {
                session.currentTaskStart = parserState.currentTaskStartDate
                    ?? parserState.realTurnStart
                    ?? session.lastEntryDate
                    ?? effectiveMeta.startedAt
            }
            let isDirectMatch = meta.sessionId == effectiveMeta.sessionId
            if isSyntheticSdkTempSession {
                syntheticSdkTempSessions.append(session)
                syntheticSdkEntrypoints[session.id] = effectiveEntrypoint
                continue
            }
            subprocessParents[session.id] = parserState.subprocessParentSessionId
            subprocessKnownAs[session.id, default: []].append(meta.sessionId)
            if let existing = activeSessionsById[session.id] {
                if shouldReplaceSessionCandidate(
                    existing: existing.session,
                    existingIsDirectMatch: existing.isDirectMatch,
                    candidate: session,
                    candidateIsDirectMatch: isDirectMatch
                ) {
                    activeSessionsById[session.id] = (session, isDirectMatch)
                }
            } else {
                activeSessionsById[session.id] = (session, isDirectMatch)
            }
        }

        var activeSessions = activeSessionsById.values.map(\.session)
        await transcriptParser.retainLiveSubagentUsage(sessionDirs: liveSubagentUsageDirs)
        guard permitsPublication(generation) else { return }

        // Detect dead sessions
        let activeIds = Set(activeSessions.map(\.id))
        for (id, prevSession) in previousRawSessions where !activeIds.contains(id) {
            let jsonlPath = PathResolver.jsonlPath(cwd: prevSession.cwd, sessionId: id)
            if ScannerDecisionRules.isClaudeOneShotRun(
                cwd: prevSession.cwd,
                entrypoint: jsonlEntrypoint(sessionId: id, cwd: prevSession.cwd)
            ) {
                parserStates.removeValue(forKey: id)
                cacheHistory.removeValue(forKey: id)
                contextHistory.removeValue(forKey: id)
                evictSubagentCaches(sessionId: id)
                continue
            }
            // Dead-session finalize is a full re-parse of the closed
            // transcript — off-main (F-092).
            let finalStats = await transcriptParser.parseConversation(
                at: jsonlPath, weekStart: weekStart, forceFinalizeOpenTurn: true
            )
            guard permitsPublication(generation) else { return }
            guard let deadWorkflowSpawned = await workflowWeeklySpawnedCount(
                sessionDirs: [String(jsonlPath.dropLast(6))],
                weekStart: weekStart
            ) else { return }
            let deadSubagentWeekly = await transcriptParser.subagentWeeklyUsage(
                sessionDirs: [String(jsonlPath.dropLast(6))],
                weekStart: weekStart
            )
            guard permitsPublication(generation) else { return }
            let summary = SessionSummary(
                id: id,
                displayName: prevSession.displayName,
                startedAt: prevSession.startedAt,
                finishedAt: Date(),
                tokens: finalStats.weeklyTokensConsumed + deadSubagentWeekly.tokens,
                cost: finalStats.weeklyCostUSD + deadSubagentWeekly.cost,
                activeTime: finalStats.weeklyActiveTime,
                cacheCreation: finalStats.weeklyCacheCreation + deadSubagentWeekly.cacheCreation,
                cacheRead: finalStats.weeklyCacheRead + deadSubagentWeekly.cacheRead,
                inputTokens: finalStats.weeklyInputTokens + deadSubagentWeekly.inputTokens,
                hookBlocks: 0,
                subagentsSpawned: finalStats.weeklySubagentsSpawned + deadWorkflowSpawned,
                compactions: finalStats.weeklyCompactionCount,
                toolCounts: finalStats.weeklyToolCounts,
                turnCount: finalStats.turns.count,
                peakContextUsed: prevSession.usage?.contextWindowUsed,
                peakContextTotal: prevSession.usage?.contextWindowLimit,
                subprocessParentId: weeklySubprocessParentOf[id] ?? finalStats.subprocessParentSessionId
            )
            weeklyAccumulator.addClosedSession(summary)
            if previousSessions[id]?.currentTaskIsActive == true {
                recentSessionEventStore.appendDepartureEvent(
                    for: RecentSessionEventStore.SessionSnapshot(
                        id: id, provider: "claude",
                        displayName: prevSession.displayName,
                        logicalKey: prevSession.cwd,
                        isActive: false,
                        // Died mid-task: report its last real turn, not the moment
                        // the scanner noticed the process was gone (nor a phantom
                        // file-mtime touch). Session start is the non-phantom floor.
                        availableSince: prevSession.lastEntryDate ?? prevSession.startedAt
                    )
                )
                assignIfChanged(\.recentSessionEvents, recentSessionEventStore.events)
            }
            // Clean up caches for dead sessions
            evictSessionCaches(sessionId: id)
        }

        let prevSessionsSnapshot = previousSessions
        previousRawSessions = Dictionary(activeSessions.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })

        let preGroupingPids = Dictionary(
            activeSessions.map { ($0.id, $0.pid) },
            uniquingKeysWith: { first, _ in first }
        )

        // Meter the process trees behind open background shells/monitors
        // (no-op unless a session has one). Display-only: Blob World robots.
        // Meter and filter before grouping. Each headless child keeps its
        // own pid and resolved activity here, before the same-folder quiet
        // cutoff applies to its process row (#25, #42).
        activeSessions = backgroundTaskMeter.annotate(activeSessions)
        let taskNow = Date()
        for index in activeSessions.indices {
            let sessionWorking = activeSessions[index].currentTaskIsActive
            activeSessions[index].backgroundTasks = activeSessions[index].backgroundTasks.filter {
                BackgroundProcessRules.shouldKeep($0, sessionWorking: sessionWorking, now: taskNow)
            }
            // The transcript retains old open ids; keep badge counts aligned
            // with the surviving tasks rather than reintroducing stale activity.
            activeSessions[index].alignBackgroundTaskCounts()
        }

        // #15: a session another listed session started as a subprocess is
        // not a root: it is listed under that session as a headless child
        // (no row, no Claude Code count, no Recent Events entry, no
        // notification). A child whose parent is not listed stays a root.
        // Same rule as the Linux collector.
        let subprocessOwners = SubprocessChildRules.owners(activeSessions.map {
            SubprocessChildRules.Run(id: $0.id, knownAs: subprocessKnownAs[$0.id] ?? [],
                                     parentSessionId: subprocessParents[$0.id])
        })
        let subprocessChildren = activeSessions.filter { subprocessOwners[$0.id] != nil }
        weeklySubprocessParentOf = subprocessParents.reduce(into: [:]) { result, entry in
            result[entry.key] = subprocessOwners[entry.key] ?? entry.value
        }
        // #26: the week counts sessions, not rows. A subprocess child is not
        // a session; sessions that share a folder each are one.
        let weeklyLiveRuns = activeSessions.map {
            SubprocessChildRules.Run(id: $0.id, knownAs: subprocessKnownAs[$0.id] ?? [],
                                     parentSessionId: weeklySubprocessParentOf[$0.id])
        }
        let weeklyLiveSessionCount = activeSessions.count - subprocessChildren.count

        // Weekly reset. Runs once the parent of each running session is
        // known: the week that ended keeps an entry for each session still
        // running, with only that week's usage and that parent (#143). Its
        // saved totals are its entries' sum, not the ledger's weekly totals:
        // by now those may already be the new week's.
        if weeklyAccumulator.weekHasEnded {
            guard let entries = await claudeRunningEntriesAtRollover(
                activeSessions, knownAs: subprocessKnownAs, generation: generation
            ) else { return }
            updateWeekly(\.weeklyAccumulator) { $0.rollOverIfNeeded(runningSessionSummaries: entries) }
        }

        // Group same-cwd sessions: oldest = parent, newer = child subagents,
        // each T3 conversation on its own (#206).
        for index in activeSessions.indices {
            let id = activeSessions[index].id
            activeSessions[index].alsoKnownAs = Set(subprocessKnownAs[id] ?? []).subtracting([id]).sorted()
        }
        let conversations = await T3LocalSessionNaming.conversations(of: activeSessions, titles: t3ThreadTitles)
        guard permitsPublication(generation) else { return }
        activeSessions = Self.groupSameCwdSessions(activeSessions.filter { subprocessOwners[$0.id] == nil },
                                                   conversations: conversations)
        activeSessions = attachSubprocessChildren(subprocessChildren, owners: subprocessOwners, to: activeSessions)

        // Same-CWD grouping folds real headless children into their root,
        // so their PIDs are no longer session PIDs. Preserve that ownership:
        // SDK descendants can walk their PPID chain to a grouped child's PID.
        var childPidOwners: [Int: String] = [:]
        for root in activeSessions {
            for child in root.subagents where child.subagentType == "process" {
                if let pid = preGroupingPids[child.id], pid > 1, pid != root.pid {
                    childPidOwners[pid] = root.id
                }
            }
        }
        groupedChildPidOwners = childPidOwners
        weeklyRowOf = Self.weeklyRows(of: activeSessions, knownAs: subprocessKnownAs)

        // Claude SDK/headless one-shot calls are not roots, but their live
        // processes still represent active agent work. Jobbot uses
        // --no-session-persistence, so include live Claude PIDs without
        // registered sidecars as process-only agents.
        let processOnlyAgents = await unregisteredClaudeProcesses(excluding: registeredLivePids)
        guard permitsPublication(generation) else { return }
        activeSessions = attachSyntheticSdkAgents(
            syntheticSdkTempSessions,
            entrypoints: syntheticSdkEntrypoints,
            processOnly: processOnlyAgents,
            to: activeSessions
        )

        // Update weekly stats after session grouping so grouped child sessions
        // are counted in the displayed subagent totals.
        let weekEnd = Calendar.current.date(byAdding: .day, value: 7, to: weekStart)
        let weeklyHookBlockCount = hookBlockEntries.values
            .flatMap { $0 }
            .filter { entry in
                entry.timestamp >= weekStart && (weekEnd.map { entry.timestamp < $0 } ?? true)
            }
            .count
        var allToolCounts: [String: Int] = [:]
        var allCacheCreation = 0, allCacheRead = 0, allCompactions = 0, allSubagents = 0
        for s in activeSessions {
            for (tool, count) in s.weeklyToolCounts { allToolCounts[tool, default: 0] += count }
            allCacheCreation += s.weeklyCacheCreation
            allCacheRead += s.weeklyCacheRead
            allCompactions += s.weeklyCompactionCount
            allSubagents += s.weeklySubagentsSpawned
        }
        updateWeekly(\.weeklyAccumulator) {
            let weekSessions = WeeklySubprocessChildren.sessionIds(
                closed: $0.closedSessionSummaries ?? [], live: weeklyLiveRuns
            )
            $0.updateLiveStats(
                sessionCount: weeklyLiveSessionCount, sessionTotal: weekSessions.count,
                hookBlocks: weeklyHookBlockCount,
                subagentCount: allSubagents, cacheCreation: allCacheCreation,
                cacheRead: allCacheRead, compactions: allCompactions, toolCounts: allToolCounts
            )
        }
        saveWeekly(weeklyAccumulator)

        // Sort: context size (descending) → name → start time. No active-first — prevents row jumping.
        activeSessions = await T3LocalSessionNaming.applying(to: activeSessions, titles: t3ThreadTitles)
        guard permitsPublication(generation) else { return }
        activeSessions.sort { s1, s2 in
            let ctx1 = s1.usage?.contextWindowUsed ?? 0
            let ctx2 = s2.usage?.contextWindowUsed ?? 0
            if ctx1 != ctx2 { return ctx1 > ctx2 }
            if s1.displayName != s2.displayName { return s1.displayName < s2.displayName }
            return s1.startedAt < s2.startedAt
        }

        // Golden "accomplished" events + export stamp: a goal/task-list we saw
        // active is now done. Index-based so we can stamp accomplishedAt.
        let accomplishNow = Date()
        for i in activeSessions.indices {
            let s = activeSessions[i]
            if GoalRules.goalJustAccomplished(
                previouslyActive: previousGoalActive[s.id],
                nowActive: s.goalActive,
                sessionAlive: s.isAlive
            ) {
                recordAccomplishedEvent(s, message: "goal accomplished")
                lastAccomplishedAt[s.id] = accomplishNow
            }
            previousGoalActive[s.id] = s.goalActive

            if TaskListRules.taskListJustCompleted(
                previouslyAllDone: previousTaskListDone[s.id],
                nowAllDone: s.taskListAllDone
            ), s.isAlive {
                recordAccomplishedEvent(s, message: "tasks completed (\(s.taskListTotal))")
                lastAccomplishedAt[s.id] = accomplishNow
            }
            previousTaskListDone[s.id] = s.taskListAllDone

            activeSessions[i].accomplishedAt = recentAccomplishedStamp(for: s.id, now: accomplishNow)
        }

        recordRecentEvents(
            previous: prevSessionsSnapshot,
            current: activeSessions
        )

        previousSessions = Dictionary(activeSessions.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        claudePublicationRevision.didPublish()
        rememberObservedStamps(activeSessions, provider: .claude)
        // #206: settled threads leave the live list; everything above (the
        // week, events, the next scan's comparison) still covers them.
        let settledSessions = activeSessions.filter(\.leavesLiveList)
        let listedSessions = activeSessions.filter { !$0.leavesLiveList }
        if claudeScanGate.admit(listedSessions) { sessions = listedSessions }

        // Load rate limits (only if files changed)
        guard permitsPublication(generation) else { return }

        // Notifications
        NotificationManager.shared.checkAndNotify(
            sessions: sessions + settledSessions, previousSessions: prevSessionsSnapshot,
            rateLimits: sharedRateLimits, recentHookBlocks: recentHookBlocks
        )

        exportExternalState(onlyIfInputsChanged: true)
        pricingHealth.observe(models: modelsPricedByRegistry())
    }

    /// Models whose cost this app computes from `ModelPricingRegistry`: Claude
    /// Code and Codex CLI sessions and their file-based subagents, plus Hermes
    /// sessions on an Anthropic/OpenAI route. OpenCode and other Hermes routes
    /// report their own cost, so their models are not the registry's concern.
    private func modelsPricedByRegistry() -> [String] {
        var models: [String] = []
        for session in sessions + codexSessions {
            if let model = session.usage?.model { models.append(model) }
            for agent in session.subagents where agent.subagentType != "process" && !agent.model.isEmpty {
                models.append(agent.model)
            }
        }
        for session in hermesSessions {
            guard let provider = session.runtimeProvider,
                  HermesLedgerMoney.registryProvider(forHermesProvider: provider) != nil,
                  let model = session.resolvedModel else { continue }
            models.append(model)
        }
        return models
    }

    /// Claude can keep an older `~/.claude/sessions/*.json` entry alive while
    /// writing new activity to a newer session JSONL in the same CWD. Prefer
    /// the newest recent JSONL for that CWD so heavily reused roots (like
    /// `parent`) follow the live session rather than stale metadata.
    ///
    /// Delegates filter logic to `EffectiveSessionResolver.resolve`. The pure
    /// resolver enforces three contracts:
    ///   1. `cli` parents (and parents whose entrypoint we can't read) only
    ///      accept `cli` candidates — sdk-cli/headless siblings cannot
    ///      replace the live terminal row.
    ///   2. Candidates whose sessionId is owned by another live registered
    ///      PID (`registeredLiveSessionIds`) are siblings, not rotations,
    ///      and never replace the parent.
    ///   3. The parent's own transcript wins on staleness ties.
    private func resolveEffectiveSessionMeta(
        from meta: SessionMeta,
        registeredLiveSessionIds: Set<String>
    ) async -> SessionMeta {
        // #148, #157: a Hermes helper run writes no transcript, so a recent
        // unowned transcript in its folder is another, closed session; its
        // own record decides (the Linux collector's rule).
        guard ScannerDecisionRules.runFollowsTranscriptRotation(
            cwd: meta.cwd,
            entrypoint: meta.entrypoint
        ) else {
            return meta
        }
        let fm = FileManager.default
        // #194: a rotation stays in the Claude folder the session runs in.
        let home = PathResolver.claudeHome(forSession: meta.sessionId)
        let fallbackPath = PathResolver.jsonlPath(home: home, cwd: meta.cwd, sessionId: meta.sessionId)
        let fallbackModDate = (try? fm.attributesOfItem(atPath: fallbackPath))?[.modificationDate] as? Date

        let projDir = "\(home)/projects/\(PathResolver.projectDirName(from: meta.cwd))"
        guard let files = await claudeProviderScanner.directoryContents(atPath: projDir) else { return meta }

        let candidates: [EffectiveSessionResolver.Candidate] = files
            .filter { $0.hasSuffix(".jsonl") }
            .compactMap { file -> EffectiveSessionResolver.Candidate? in
                let path = "\(projDir)/\(file)"
                guard let attrs = try? fm.attributesOfItem(atPath: path),
                      let mod = attrs[.modificationDate] as? Date else { return nil }
                let sessionId = String(file.dropLast(6))
                return EffectiveSessionResolver.Candidate(
                    sessionId: sessionId,
                    modDate: mod,
                    entrypoint: jsonlEntrypoint(sessionId: sessionId, cwd: meta.cwd, home: home)
                )
            }

        // The resolver should never see the parent's own sessionId in the
        // "other live registered" set; otherwise a parent whose transcript
        // genuinely matches the latest activity would be barred from itself.
        let othersRegistered = registeredLiveSessionIds.subtracting([meta.sessionId])

        let resolution = EffectiveSessionResolver.resolve(
            EffectiveSessionResolver.Input(
                parentSessionId: meta.sessionId,
                parentEntrypoint: meta.entrypoint,
                parentModDate: fallbackModDate,
                candidates: candidates,
                registeredOtherSessionIds: othersRegistered
            )
        )

        guard case .swapTo(let newSessionId) = resolution,
              jsonlBelongsToCwd(sessionId: newSessionId, cwd: meta.cwd, home: home) else {
            return meta
        }
        PathResolver.noteSessionHome(newSessionId, home: home)

        let newEntrypoint = candidates.first { $0.sessionId == newSessionId }?.entrypoint
        return SessionMeta(
            pid: meta.pid,
            sessionId: newSessionId,
            cwd: meta.cwd,
            startedAt: sessionStartedAt(cwd: meta.cwd, sessionId: newSessionId, home: home) ?? meta.startedAt,
            entrypoint: newEntrypoint,
            status: meta.status,
            updatedAt: meta.updatedAt
        )
    }

    /// Returns the `entrypoint` value recorded in the given session's JSONL.
    /// Scans up to 2 MB of the file because `sdk-cli` transcripts can bury
    /// `entrypoint` ~85 KB in, past the previous 16 KB read window. Resolved
    /// entrypoints are cached forever (they don't change mid-session); when
    /// still unresolved, the last-scanned size is recorded so subsequent
    /// scans only re-read new bytes as the file grows.
    private func jsonlEntrypoint(sessionId: String, cwd: String, home: String? = nil) -> String? {
        if let cached = jsonlEntrypointCache[sessionId] { return cached }

        let path = home.map { PathResolver.jsonlPath(home: $0, cwd: cwd, sessionId: sessionId) }
            ?? PathResolver.jsonlPath(cwd: cwd, sessionId: sessionId)
        let fm = FileManager.default
        let fileSize = (try? fm.attributesOfItem(atPath: path))?[.size] as? Int ?? 0
        if let previousSize = jsonlEntrypointLastScannedSize[sessionId], fileSize <= previousSize {
            return nil
        }

        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }

        let maxScanBytes = 2 * 1024 * 1024
        let readEnd = min(fileSize, maxScanBytes)
        let data = fh.readData(ofLength: readEnd)
        // Once the head window is exhausted with no entrypoint, stop for good:
        // recording the capped `readEnd` (2 MB) while the file kept growing past
        // it meant the size guard above never tripped again — a 2 MB read plus
        // per-line JSON parse, per candidate transcript, per 3-second scan,
        // forever (s111). The entrypoint lives in the file head; bytes beyond
        // the cap can never satisfy this probe.
        jsonlEntrypointLastScannedSize[sessionId] = readEnd >= maxScanBytes ? Int.max : readEnd

        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  let lineData = trimmed.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let entrypoint = json["entrypoint"] as? String else { continue }
            jsonlEntrypointCache[sessionId] = entrypoint
            return entrypoint
        }
        return nil
    }

    private func shouldReplaceSessionCandidate(
        existing: ClaudeSession,
        existingIsDirectMatch: Bool,
        candidate: ClaudeSession,
        candidateIsDirectMatch: Bool
    ) -> Bool {
        ScannerDecisionRules.shouldReplaceSessionCandidate(
            existing: ScannerDecisionRules.SessionCandidate(
                pid: existing.pid,
                startedAt: existing.startedAt,
                jsonlLastModifiedAt: existing.jsonlLastModifiedAt,
                isDirectMatch: existingIsDirectMatch
            ),
            candidate: ScannerDecisionRules.SessionCandidate(
                pid: candidate.pid,
                startedAt: candidate.startedAt,
                jsonlLastModifiedAt: candidate.jsonlLastModifiedAt,
                isDirectMatch: candidateIsDirectMatch
            )
        )
    }

    private func jsonlBelongsToCwd(sessionId: String, cwd: String, home: String) -> Bool {
        let path = PathResolver.jsonlPath(home: home, cwd: cwd, sessionId: sessionId)
        guard let fh = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? fh.close() }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int ?? 0
        let readSize = min(fileSize, 16 * 1024)
        let headData = fh.readData(ofLength: readSize)
        if let head = String(data: headData, encoding: .utf8),
           ClaudeJSONLMetadata.chunkContainsExactCwd(head, cwd: cwd) {
            return true
        }

        guard fileSize > readSize else { return false }
        fh.seek(toFileOffset: UInt64(max(fileSize - readSize, 0)))
        let tailData = fh.readDataToEndOfFile()
        if let tail = String(data: tailData, encoding: .utf8),
           ClaudeJSONLMetadata.chunkContainsExactCwd(tail, cwd: cwd) {
            return true
        }
        return false
    }

    private func sessionStartedAt(cwd: String, sessionId: String, home: String) -> Date? {
        let path = PathResolver.jsonlPath(home: home, cwd: cwd, sessionId: sessionId)
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }

        let data = fh.readData(ofLength: 16384)
        guard let head = String(data: data, encoding: .utf8) else { return nil }
        for line in head.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  let lineData = trimmed.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let timestamp = json["timestamp"] as? String else { continue }
            return Self.isoFormatter.date(from: timestamp)
        }
        return nil
    }

    // MARK: - Same-CWD Grouping

    /// Sessions sharing the same cwd: oldest = parent, newer = child subagent processes.
    /// Children are converted to SubagentInfo and merged into parent.
    /// `conversations`: each session's T3 conversation, one row each
    /// (`SameCwdGrouping.conversationGroups`, #206).
    static func groupSameCwdSessions(_ sessions: [ClaudeSession],
                                     conversations: [String: String] = [:]) -> [ClaudeSession] {
        let byId = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var byCwd: [String: [ClaudeSession]] = [:]
        for s in sessions { byCwd[s.cwd, default: []].append(s) }

        var result: [ClaudeSession] = []
        let groups = byCwd.values.flatMap { group in
            SameCwdGrouping.conversationGroups(group.map {
                .init(id: $0.id, startedAt: $0.startedAt, conversation: conversations[$0.id])
            })
        }
        for group in groups {
            let sorted = group.compactMap { byId[$0] }
            guard var parent = sorted.first else { continue }
            let children = Array(sorted.dropFirst())

            let nameMap: [String: String] = Dictionary(
                uniqueKeysWithValues: SameCwdGrouping.nameClaudeChildren(
                    children.map { SameCwdGrouping.ClaudeChild(id: $0.id, pid: $0.pid, startedAt: $0.startedAt) }
                ).map { ($0.id, $0.displayName) }
            )

            for child in children {
                mergeSessionMetrics(from: child, kind: .sameFolder, into: &parent)
                parent.subagents.append(headlessChildAgent(
                    from: child, kind: .sameFolder, displayName: nameMap[child.id] ?? "Headless agent"))
            }

            result.append(parent)
        }
        return result
    }

    /// A headless child session as its root's `process` agent: a same-cwd
    /// session (`groupSameCwdSessions`) or a subprocess child (#15).
    private static func headlessChildAgent(
        from child: ClaudeSession,
        kind: ScannerDecisionRules.FoldedClaudeChild,
        displayName: String
    ) -> SubagentInfo {
        // One rule with the Linux collector (#15 review pass 1). Own turn: a
        // same-cwd child uses the tight detection (no pending tool call and
        // a stale JSONL = finished, without the final-response grace period);
        // a subprocess child keeps the activity its session resolved (live
        // record, then parser), as it would show as a root. Agents the child
        // started keep it working after its own turn ends.
        let activity = ScannerDecisionRules.foldedClaudeChildActivity(
            kind: kind,
            currentTaskIsActive: child.currentTaskIsActive,
            hasPendingToolCall: child.hasPendingToolCall,
            jsonlFileAge: child.jsonlFileAge,
            activeAgentCount: child.activeChildAgentCount
        )
        let isWorking = activity.isWorking

        // Build description from actual parsed stats. Pid is included
        // for debuggability now that the displayName no longer carries
        // it.
        var desc: [String] = ["pid \(child.pid)"]
        if child.turns.count > 0 { desc.append("\(child.turns.count) turns") }
        let toolTotal = child.toolCounts.values.reduce(0, +)
        if toolTotal > 0 { desc.append("\(toolTotal) tools") }
        if child.hasCompleteCost && child.estimatedCostUSD > 0.01 {
            desc.append(String(format: "$%.2f", child.estimatedCostUSD))
        }
        desc.append(activity.turnIsWorking ? "working" : "idle")
        if activity.activeAgentCount > 0 {
            desc.append(activity.activeAgentCount == 1
                ? "1 agent working" : "\(activity.activeAgentCount) agents working")
        }

        return SubagentInfo(
            id: child.id,
            displayName: displayName,
            description: desc.joined(separator: ", "),
            subagentType: "process",
            model: child.usage?.model ?? "unknown",
            tokenCount: child.totalTokensConsumed,
            estimatedCostUSD: child.estimatedCostUSD,
            unpricedTokens: child.unpricedTokens,
            isActive: isWorking,
            activeTools: child.activeTools,
            startDate: child.currentTaskStart ?? child.startedAt,
            lastActiveDate: isWorking ? Date() : child.jsonlLastModifiedAt,
            didComplete: !child.isAlive,
            // The child is a full session with real usage: give Blob World its
            // real context fill instead of the "no data" full body (s125 audit).
            contextWindowUsed: child.usage?.contextWindowUsed,
            contextWindowLimit: child.provider == .codex ? child.resolvedContextWindowLimit : child.usage?.contextWindowLimit,
            contextCapacitySource: child.contextCapacitySource
        )
    }

    /// The row each live session id without a row of its own is listed under
    /// (#26). An id that has a row is left out.
    private static func weeklyRows(of rows: [ClaudeSession], knownAs: [String: [String]]) -> [String: String] {
        let rowIds = Set(rows.map(\.id))
        var result: [String: String] = [:]
        for row in rows {
            let listed = [row.id] + row.subagents.filter { $0.subagentType == "process" }.map(\.id)
            for id in listed {
                for name in [id] + (knownAs[id] ?? []) where !rowIds.contains(name) {
                    if result[name] == nil || name == id { result[name] = row.id }
                }
            }
        }
        return result
    }

    /// #15: sessions another listed session started as a subprocess
    /// (`SubprocessChildRules.owners`), each listed under the root that holds
    /// its owner (the owner itself, or the root whose same-cwd child it is)
    /// as that root's headless children are: a `process` agent whose usage
    /// counts in the root's totals. A child whose owner is in no root stays a
    /// root (never dropped). Same rule as the Linux collector.
    private func attachSubprocessChildren(
        _ children: [ClaudeSession],
        owners: [String: String],
        to roots: [ClaudeSession]
    ) -> [ClaudeSession] {
        guard !children.isEmpty else { return roots }
        var result = roots
        var rootIndex: [String: Int] = [:]
        for (index, root) in roots.enumerated() {
            rootIndex[root.id] = index
            for agent in root.subagents where agent.subagentType == "process" && rootIndex[agent.id] == nil {
                rootIndex[agent.id] = index
            }
        }
        var byRoot: [Int: [ClaudeSession]] = [:]
        for child in children {
            guard let owner = owners[child.id], let index = rootIndex[owner] else {
                result.append(child)
                continue
            }
            byRoot[index, default: []].append(child)
        }
        for (index, group) in byRoot {
            let existing = result[index].subagents.filter { $0.subagentType == "process" }.count
            let names = SubprocessChildRules.childNames(
                group.map { (id: $0.id, pid: $0.pid, startedAt: $0.startedAt) },
                after: existing
            )
            for child in group.sorted(by: { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }) {
                Self.mergeSessionMetrics(from: child, kind: .subprocess, into: &result[index])
                result[index].subagents.append(Self.headlessChildAgent(
                    from: child, kind: .subprocess, displayName: names[child.id] ?? "Headless agent"))
            }
        }
        return result
    }

    private func attachSyntheticSdkAgents(
        _ sdkSessions: [ClaudeSession],
        entrypoints: [String: String] = [:],
        processOnly: [SyntheticSdkProcess] = [],
        to sessions: [ClaudeSession]
    ) -> [ClaudeSession] {
        guard (!sdkSessions.isEmpty || !processOnly.isEmpty), !sessions.isEmpty else { return sessions }

        var result = sessions
        let parsedById = Dictionary(sdkSessions.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let discovered = sdkSessions.map {
            SyntheticSdkProcess(id: $0.id, pid: $0.pid, startedAt: $0.startedAt, source: "sdk-cli",
                                cwd: $0.cwd, entrypoint: entrypoints[$0.id])
        } + processOnly
        let sortedProcesses = discovered.sorted {
            if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
            return $0.id < $1.id
        }
        // #157: a Hermes helper run no Claude session started is left out
        // without taking an "SDK agent N" number (the Linux collector's rule).
        let numbered = sortedProcesses.map { process in
            (process: process, parentIndex: syntheticSdkParentIndex(
                pid: process.pid,
                startedAt: process.startedAt,
                in: result
            ))
        }.filter {
            ScannerDecisionRules.oneShotRunTakesAgentNumber(
                hasOwner: $0.parentIndex != nil, cwd: $0.process.cwd, entrypoint: $0.process.entrypoint)
        }

        for (idx, entry) in numbered.enumerated() {
            guard let parentIndex = entry.parentIndex else { continue }
            let process = entry.process
            let agent = parsedById[process.id].map {
                syntheticSdkAgent(from: $0, ordinal: idx + 1)
            } ?? syntheticSdkAgent(from: process, ordinal: idx + 1)
            result[parentIndex].subagents.append(agent)
        }

        return result
    }

    private func syntheticSdkParentIndex(pid: Int, startedAt _: Date, in sessions: [ClaudeSession]) -> Int? {
        guard !sessions.isEmpty else { return nil }

        // PPID walk is impure (sysctl); the match against registered session
        // PIDs is delegated to ScannerDecisionRules.syntheticSdkParentPid so
        // regression tests can cover the matcher without spawning processes.
        let chain = ancestorPpidChain(of: pid)
        let registeredPids = Set(sessions.map(\.pid)).union(groupedChildPidOwners.keys)
        guard let parentPid = ScannerDecisionRules.syntheticSdkParentPid(
            ppidChain: chain,
            registeredSessionPids: registeredPids
        ) else {
            // No session in the PPID chain → orphan. Do not attach. Attaching
            // orphans to "most recently started session" was the F-031
            // misattribution (jobbot daemon spawns surfacing under whichever
            // branch happened to be newest, with no real parental link).
            return nil
        }
        if let index = sessions.firstIndex(where: { $0.pid == parentPid }) { return index }
        // A grouped child's PID: attach to the root that absorbed that child.
        guard let owner = groupedChildPidOwners[parentPid] else { return nil }
        return sessions.firstIndex(where: { $0.id == owner })
    }

    /// Walks the PPID chain from `pid` up to `syntheticSdkParentMaxDepth`
    /// levels, returning each ancestor PID in order. Stops when sysctl fails
    /// or the chain reaches launchd/init (PPID <= 1).
    private func ancestorPpidChain(of pid: Int) -> [Int] {
        var chain: [Int] = []
        var current = pid_t(pid)
        for _ in 0..<ScannerDecisionRules.syntheticSdkParentMaxDepth {
            var kinfo = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.size
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, current]
            guard sysctl(&mib, 4, &kinfo, &size, nil, 0) == 0, size > 0 else { break }
            let ppid = kinfo.kp_eproc.e_ppid
            if ppid <= 1 { break }
            chain.append(Int(ppid))
            current = ppid
        }
        return chain
    }

    private func syntheticSdkAgent(from session: ClaudeSession, ordinal: Int) -> SubagentInfo {
        // SDK temp transcripts can have little or no regular turn structure;
        // a live registered PID is the authoritative signal that the headless
        // process should count as an active agent.
        let isWorking = session.isAlive
        var desc: [String] = ["sdk-cli", "pid \(session.pid)"]
        if session.totalTokensConsumed > 0 { desc.append("\(session.totalTokensConsumed) tokens") }
        if session.hasCompleteCost && session.estimatedCostUSD > 0.01 {
            desc.append(String(format: "$%.2f", session.estimatedCostUSD))
        }
        desc.append(isWorking ? "running" : "idle")

        return SubagentInfo(
            id: session.id,
            displayName: "SDK agent \(ordinal)",
            description: desc.joined(separator: ", "),
            subagentType: "process",
            model: session.usage?.model ?? "unknown",
            tokenCount: session.totalTokensConsumed,
            estimatedCostUSD: session.estimatedCostUSD,
            unpricedTokens: session.unpricedTokens,
            isActive: isWorking,
            activeTools: session.activeTools,
            startDate: session.currentTaskStart ?? session.startedAt,
            lastActiveDate: isWorking ? Date() : session.jsonlLastModifiedAt,
            didComplete: !session.isAlive,
            // The child is a full session with real usage: give Blob World its
            // real context fill instead of the "no data" full body (s125 audit).
            contextWindowUsed: session.usage?.contextWindowUsed,
            contextWindowLimit: session.provider == .codex ? session.resolvedContextWindowLimit : session.usage?.contextWindowLimit,
            contextCapacitySource: session.contextCapacitySource
        )
    }

    private func syntheticSdkAgent(from process: SyntheticSdkProcess, ordinal: Int) -> SubagentInfo {
        SubagentInfo(
            id: process.id,
            displayName: "SDK agent \(ordinal)",
            description: "\(process.source), pid \(process.pid), running",
            subagentType: "process",
            model: "unknown",
            tokenCount: 0,
            estimatedCostUSD: 0,
            isActive: true,
            startDate: process.startedAt,
            lastActiveDate: Date(),
            didComplete: false
        )
    }

    private func isSyntheticSdkAgent(_ agent: SubagentInfo) -> Bool {
        agent.subagentType == "process" && agent.displayName.hasPrefix("SDK agent ")
    }

    /// Both kinds of headless child contribute usage and a turn count,
    /// while the root keeps its own history. Already-filtered background
    /// tasks contribute only to its background-work badge (#25, #42).
    private static func mergeSessionMetrics(
        from child: ClaudeSession,
        kind: ScannerDecisionRules.FoldedClaudeChild,
        into parent: inout ClaudeSession
    ) {
        let turns = ScannerDecisionRules.foldedClaudeChildTurns(
            kind: kind,
            root: .init(history: parent.turns, foldedTurnCount: parent.foldedChildTurnCount),
            childHistory: child.turns,
            childFoldedTurnCount: child.foldedChildTurnCount
        )
        parent.turns = turns.history
        parent.foldedChildTurnCount = turns.foldedTurnCount
        let childTasks = ScannerDecisionRules.foldedClaudeChildBackgroundTasks(
            kind: kind, childTasks: child.backgroundTasks)
        if !childTasks.isEmpty {
            parent.backgroundTasks += childTasks
            parent.alignBackgroundTaskCounts()
        }
        parent.activeTime += child.activeTime
        parent.totalTokensConsumed += child.totalTokensConsumed
        parent.estimatedCostUSD += child.estimatedCostUSD
        parent.codexCostParts += child.codexCostParts
        parent.claudeCacheCosts += child.claudeCacheCosts
        parent.unpricedTokens += child.unpricedTokens
        parent.weeklyUnpricedTokens += child.weeklyUnpricedTokens
        parent.weeklyTokensConsumed += child.weeklyTokensConsumed
        parent.weeklyActiveTime += child.weeklyActiveTime
        parent.weeklyCostUSD += child.weeklyCostUSD
        parent.weeklyCacheCreation += child.weeklyCacheCreation
        parent.weeklyCacheRead += child.weeklyCacheRead
        parent.weeklyInputTokens += child.weeklyInputTokens
        parent.weeklyCompactionCount += child.weeklyCompactionCount
        parent.weeklySubagentsSpawned += child.weeklySubagentsSpawned
        parent.totalCacheCreation += child.totalCacheCreation
        parent.totalCacheRead += child.totalCacheRead
        parent.totalInputTokens += child.totalInputTokens
        parent.compactionCount += child.compactionCount
        for (tool, count) in child.toolCounts {
            parent.toolCounts[tool, default: 0] += count
        }
        for (tool, count) in child.weeklyToolCounts {
            parent.weeklyToolCounts[tool, default: 0] += count
        }
    }

    // MARK: - Rate Limits (cached by mod time)

    // MARK: - Last-success history (presentation only)

    private func saveQuotaHistory(_ records: [QuotaHistoryRecord], now: Date) {
        do {
            try quotaHistoryStore.record(records, now: now)
            assignIfChanged(\.quotaHistoryWriteFailed, false)
        } catch { assignIfChanged(\.quotaHistoryWriteFailed, true) }
    }

    private func rememberQuota(_ limits: RateLimits?, provider: String, source: String,
                               account: String?, profile: String = "local") {
        guard account != nil else { return }
        let now = Date()
        saveQuotaHistory(QuotaHistoryCapture.local(limits, provider: provider, source: source,
                                                   account: account, profile: profile, now: now), now: now)
    }

    private func rememberQuota(_ observation: SubscriptionCapacityObservation, now: Date) {
        saveQuotaHistory(QuotaHistoryCapture.capacity(observation, now: now), now: now)
    }

    /// Account-verified weekly rows retain their normal reset-only display.
    /// Missing identity stays unverified, never adopted into peer reconciliation.
    var displayedQuotaHistory: [QuotaHistoryPresentation] { quotaHistoryPresentation(includingCurrentPeer: true) }

    /// Peer readings are display-only history on the wire, never local account
    /// authority. Do not suppress them for a peer bar that is not itself exported.
    private var exportedQuotaHistory: [QuotaHistoryPresentation] { quotaHistoryPresentation(includingCurrentPeer: false) }

    private func quotaHistoryPresentation(includingCurrentPeer: Bool) -> [QuotaHistoryPresentation] {
        let now = Date()
        var values: [QuotaHistoryValue] = []
        let codexOwner = codexWeeklyQuotaAccountFingerprint
            ?? hermesCodexWeeklyAccountFingerprint ?? codexCLIAccountFingerprint
        func append(_ provider: String, _ source: String, _ account: String?,
                    profile: String = "local", since: Date? = nil) {
            if provider == "codex", let codexOwner, let account,
               NetworkStateProjection.accountPseudonym(account) != NetworkStateProjection.accountPseudonym(codexOwner) { return }
            values += quotaHistoryStore.read(scope: QuotaHistoryScope(provider: provider, source: source, profile: profile),
                                            account: account ?? (provider == "codex" ? codexOwner : nil), since: since, now: now)
        }
        append("claude", "usage-api", claudeAccountFingerprint, since: claudeReadingsCountFrom)
        append("claude", "statusline", claudeAccountFingerprint, since: claudeReadingsCountFrom)
        append("codex", "rollout", codexCLIAccountFingerprint, since: codexRolloutReadingsCountFrom)
        append("codex", "connector", codexAppServerAccountFingerprint ?? codexCLIAccountFingerprint,
               since: codexRolloutReadingsCountFrom)
        if let profile = quotaHistorySelectedProfile {
            append("codex", "hermes", hermesCodexWeeklyAccountFingerprint, profile: profile)
        }
        if let peerID = peerQuotaHistoryScopeResolver?() {
            append("claude", "peer", claudeAccountFingerprint, profile: peerID)
            append("codex", "peer", codexOwner, profile: peerID)
        }
        let prefs = DisplayPreferences.shared
        if prefs.glmConnectorToggles.connectorEnabled && prefs.glmConnectorToggles.disclosureAccepted && prefs.connectorRowVisible(for: .glm) {
            append("glm", "connector", subscriptionConnectorCoordinator.latestGLMObservation?.accountFingerprint?.digest)
        }
        if prefs.kimiConnectorToggles.connectorEnabled && prefs.kimiConnectorToggles.disclosureAccepted && prefs.connectorRowVisible(for: .kimi) {
            append("kimi", "connector", subscriptionConnectorCoordinator.latestKimiObservation?.accountFingerprint?.digest)
        }
        func key(_ provider: String, _ id: String, _ duration: Int?) -> QuotaHistoryWindowIdentity {
            QuotaHistoryWindowIdentity(provider: provider, windowID: id, durationMinutes: duration)
        }
        var current = Set<QuotaHistoryWindowIdentity>()
        for (provider, limits) in [("claude", includingCurrentPeer ? sharedRateLimits : rateLimits), ("codex", includingCurrentPeer ? sharedCodexRateLimits : codexRateLimits)] {
            for (id, duration, window) in [("fiveHour", 300, limits?.fiveHour),
                                          ("weekly", 10080, limits?.sevenDay), ("fableWeekly", 10080, limits?.fableWeekly)] {
                if RateLimitDisplayValue(window: window, now: now).percentage != nil {
                    current.insert(key(provider, id, duration))
                }
            }
        }
        for observation in [codexCapacityObservation, glmCapacityObservation, kimiCapacityObservation].compactMap({ $0 })
            where observation.state.rendersCapacityPercentage {
            for window in observation.windows where !window.isStale(now: now) {
                current.insert(key(observation.providerID.rawValue, window.limitID, window.durationMinutes))
            }
        }
        return QuotaHistoryPolicy.select(values.filter { $0.record.scope.provider != "codex" }, current: current)
    }

    var displayedCodexQuotaAccounts: [QuotaAccountProjection.Value] { codexQuotaAccounts(includePeer: true) }

    /// Every Codex account this Mac itself is signed in to (raw fingerprints),
    /// for the #115 badge and label rule only.
    var codexLocalQuotaAccounts: Set<String> {
        var accounts = Set(collectedCodexAccounts.map(\.accountFingerprint))
        if let codexCLIAccountFingerprint { accounts.insert(codexCLIAccountFingerprint) }
        if let hermesCodexWeeklyAccountFingerprint { accounts.insert(hermesCodexWeeklyAccountFingerprint) }
        if let codexWeeklyQuotaAccountFingerprint { accounts.insert(codexWeeklyQuotaAccountFingerprint) }
        return accounts
    }

    /// True only when a Codex row that is actually rendered (the user's
    /// 5-hour / weekly choice, plus alert-floor force-show) is another
    /// machine's account (#115). Hidden rows never raise the heading badge.
    var displaysPeerOnlyCodexAccount: Bool {
        QuotaAccountProjection.displaysPeerOnlyAccount(
            displayedCodexQuotaAccounts, localAccounts: codexLocalQuotaAccounts,
            selection: DisplayPreferences.shared.rateLimitSelection(for: .codex), now: Date())
    }

    /// The local-only export calls this without peer inputs, preventing echo.
    func codexQuotaAccounts(includePeer: Bool, now: Date = Date()) -> [QuotaAccountProjection.Value] {
        var accounts = Set(collectedCodexAccounts.map(\.accountFingerprint))
        if let codexCLIAccountFingerprint { accounts.insert(codexCLIAccountFingerprint) }
        if let hermesCodexWeeklyAccountFingerprint { accounts.insert(hermesCodexWeeklyAccountFingerprint) }
        let labels = Dictionary(uniqueKeysWithValues: collectedCodexAccounts.map {
            (NetworkStateProjection.accountPseudonym($0.accountFingerprint), $0.label)
        })
        let ownAccounts = codexLocalQuotaAccounts
        let peerAccountLabel = peerQuotaLabel
        // #115: a same-account row keeps this Mac's own name whichever Mac
        // read it last; only another machine's account is named after it.
        func peerLabel(_ account: String) -> String {
            QuotaAccountProjection.peerCandidateLabel(account: account, localAccounts: ownAccounts,
                localLabels: labels, localFallback: "Codex", peerAccountLabel: peerAccountLabel)
        }
        var candidates: [QuotaAccountProjection.Candidate] = []
        func append(_ limits: RateLimits?, account: String?, label: String, source: String, success: Bool) {
            guard let account else { return }
            for (id, duration, window) in [("fiveHour", 18000.0, limits?.fiveHour), ("weekly", 604800.0, limits?.sevenDay)] {
                guard let window, let observed = window.observedAt else { continue }
                candidates.append(.init(account: account, label: label, source: source, percentage: window.usedPercentage,
                    observedAt: observed, resetsAt: window.resetsAt, windowID: id, duration: duration,
                    currentReadSucceeded: success, maximumAge: window.maximumObservationAge ?? DomainTiming.Codex.hermesQuotaCacheTTL))
            }
        }
        for row in quotaHistoryStore.accountRecords(provider: "codex", localAccounts: accounts,
                peerID: includePeer ? peerQuotaHistoryScopeResolver?() : nil, now: now) {
            guard let reset = row.resetsAt else { continue }
            let key = NetworkStateProjection.accountPseudonym(row.account)
            candidates.append(.init(account: row.account, label: row.scope.source == "peer" ? peerLabel(row.account) : labels[key] ?? "Codex",
                source: row.scope.source, percentage: row.percentage, observedAt: row.observedAt, resetsAt: reset,
                windowID: row.windowID, duration: Double(row.durationMinutes ?? 10080) * 60,
                currentReadSucceeded: false, maximumAge: DomainTiming.Codex.hermesQuotaCacheTTL))
        }
        for account in collectedCodexAccounts {
            append(account.observation?.rateLimits, account: account.accountFingerprint, label: account.label,
                source: "account-api", success: account.failure == nil)
        }
        let readers = includePeer ? linkedQuota("codex") : []
        let known = Set(ownAccounts.compactMap { PeerRules.quotaAccount($0) }
            + readers.compactMap { PeerRules.quotaAccount($0.limits.weeklyAccountFingerprint) })
        // The anonymous key is used for display only. It is never exported.
        let anonymous = includePeer && known.isEmpty ? "unidentified-codex-account" : nil
        let localAccount = includePeer
            ? PeerRules.quotaAccount(codexWeeklyQuotaAccountFingerprint, among: known) ?? anonymous
            : codexWeeklyQuotaAccountFingerprint
        append(codexRateLimits, account: localAccount,
            label: "Codex", source: codexWeeklyQuotaSource ?? "rollout", success: codexQuotaFailure == nil || codexRolloutRateLimits != nil)
        for (label, peer) in readers {
            let account = PeerRules.quotaAccount(peer.weeklyAccountFingerprint, among: known) ?? anonymous
            let name = account.map { key in
                if known.count <= 1, codexRateLimits != nil { return labels[key] ?? "Codex" }
                return ownAccounts.contains(where: { PeerRules.quotaAccount($0) == key }) ? peerLabel(key) : label
            } ?? label
            append(PeerRules.rateLimits(from: peer, now: now), account: account,
                label: name, source: "peer", success: true)
        }
        return QuotaAccountProjection.select(candidates, now: now)
    }

    /// Called only by the app's collection clock, never by a session scan.
    func acceptQuotaSnapshot(_ snapshot: QuotaCoordinator.Snapshot) {
        collectedCodexAccounts = snapshot.codex
        if let claude = snapshot.claude.first {
            if claudeAccountFingerprint != claude.accountFingerprint {
                // A failed first read for B must never publish A under B's proof.
                claudeAPIRateLimits = nil
                claudeFileRateLimits = nil
                currentFileRateLimits = nil
                legacyFileRateLimits = nil
                rateLimits = nil
            }
            claudeAccountFingerprint = claude.accountFingerprint
            let quotaHealth = claude.health
            claudeQuotaReadHealth = quotaHealth
            switch claude.result {
            case .observation(let limits):
                claudeAPIRateLimits = limits
                rememberQuota(limits, provider: "claude", source: "usage-api", account: claudeAccountFingerprint)
                if claudeQuotaSignedOut { claudeQuotaSignedOut = false }
            case .unavailable(_, let lastKnown):
                // The reader owns account scoping; retain only its observation.
                // Current read failure still withholds current authority.
                claudeQuotaSignedOut = false
                claudeAPIRateLimits = lastKnown
            }
            rateLimits = RateLimits.merged(claudeFileRateLimits, claudeAPIRateLimits, now: Date())
        }
        // Stable ordering is independent of which conversation worked last.
        // Prefer the standalone account, then the existing selected account.
        let selected = snapshot.codex.first { $0.accountFingerprint == codexCLIAccountFingerprint }
            ?? snapshot.codex.first { $0.accountFingerprint == hermesCodexWeeklyAccountFingerprint }
            ?? snapshot.codex.first
        codexQuotaFailure = selected?.failure ?? (snapshot.codex.isEmpty ? .localSourceUnavailable : nil)
        hermesCodexWeeklySource = selected?.observation?.source
        hermesCodexWeeklyAccountFingerprint = selected?.accountFingerprint
        for account in snapshot.codex {
            if let observation = account.observation {
                rememberQuota(observation.rateLimits, provider: "codex", source: "account-api", account: account.accountFingerprint)
            }
        }
        updateCodexRateLimits(selected?.failure == nil ? selected?.observation?.rateLimits : nil, source: .hermes)
        // An unavailable read does not remove identity proof for the retained
        // history or for a fresh same-account peer observation.
        if codexWeeklyQuotaAccountFingerprint == nil { codexWeeklyQuotaAccountFingerprint = selected?.accountFingerprint }
        exportExternalState()
    }
    private(set) var collectedCodexAccounts: [HermesCodexQuotaReader.AccountResult] = []

    func refreshQuotaCaptures() async {
        let dir = VisualizerPaths.liveDirectory.path
        let readingsCountFrom = claudeReadingsCountFrom
        // #194: only captures whose session ran in the primary Claude folder
        // count for its account, in both capture folders.
        let ownership = ClaudeCaptureOwnership(registry: SourceRegistry.current)
        let result = await claudeProviderScanner.rateLimitsIfChanged(
            directory: dir,
            recencyWindow: RateLimits.loadRecencyWindow,
            readingsCountFrom: readingsCountFrom,
            ownership: ownership
        )
        let legacyDir = VisualizerPaths.legacyDirectory().path
        let legacyResult = legacyDir == dir ? nil : await legacyRateLimitScanner.rateLimitsIfChanged(
            directory: legacyDir, recencyWindow: RateLimits.loadRecencyWindow,
            readingsCountFrom: readingsCountFrom,
            ownership: ownership
        )
        guard !Task.isCancelled else { return }
        if result.changed {
            currentFileRateLimits = result.rateLimits
            rememberQuota(result.rateLimits, provider: "claude", source: "statusline", account: claudeAccountFingerprint)
        }
        if let legacyResult, legacyResult.changed {
            legacyFileRateLimits = legacyResult.rateLimits
            rememberQuota(legacyResult.rateLimits, provider: "claude", source: "statusline", account: claudeAccountFingerprint)
        }
        claudeFileRateLimits = RateLimits.merged(currentFileRateLimits, legacyFileRateLimits, now: Date())

        let previous = rateLimits
        rateLimits = RateLimits.merged(claudeFileRateLimits, claudeAPIRateLimits?.observed(since: readingsCountFrom), now: Date())
        if rateLimits != previous { exportExternalState(onlyIfInputsChanged: true) }
    }

    // MARK: - Subagent Scanning (cached by file size)

    private func regularSubagentFileMatch(
        cwd: String,
        preferredSessionId: String,
        agentId: String
    ) async -> (fileAge: TimeInterval, sessionIds: [String], paths: [String]) {
        let fm = FileManager.default
        let now = Date()
        let projDirName = PathResolver.projectDirName(from: cwd)
        let projDir = "\(PathResolver.projectsDir(forSession: preferredSessionId))/\(projDirName)"
        let agentFile = "agent-\(agentId).jsonl"
        var matches: [(sessionId: String, fileAge: TimeInterval, path: String)] = []
        var seen: Set<String> = []

        func appendMatch(sessionId: String) {
            guard !seen.contains(sessionId) else { return }
            seen.insert(sessionId)
            let path = "\(projDir)/\(sessionId)/subagents/\(agentFile)"
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  let mod = attrs[.modificationDate] as? Date else { return }
            matches.append((sessionId, now.timeIntervalSince(mod), path))
        }

        appendMatch(sessionId: preferredSessionId)
        if let entries = await claudeProviderScanner.directoryContents(atPath: projDir) {
            for entry in entries where !entry.hasSuffix(".jsonl") {
                appendMatch(sessionId: entry)
            }
        }

        let sessionIds = matches.map(\.sessionId)
        let fileAge = matches.map(\.fileAge).min() ?? .infinity
        return (fileAge, sessionIds, matches.map(\.path))
    }

    private func scanSubagents(cwd: String, sessionIds: [String], parentIsActive: Bool) async -> [SubagentInfo]? {
        let uniqueSessionIds = sessionIds.reduce(into: [String]()) { result, sessionId in
            if !result.contains(sessionId) {
                result.append(sessionId)
            }
        }
        var agents: [SubagentInfo] = []
        var workflowAgents: [SubagentInfo] = []
        for sessionId in uniqueSessionIds {
            guard let regular = await scanSubagentDirectory(
                cwd: cwd,
                sessionId: sessionId,
                parentIsActive: parentIsActive
            ), let workflow = await scanWorkflowSubagentDirectory(cwd: cwd, sessionId: sessionId) else {
                return nil
            }
            agents.append(contentsOf: regular)
            workflowAgents.append(contentsOf: workflow)
        }
        return SubagentStatusRules.normalizeRegularSubagents(agents)
            + SubagentStatusRules.normalizeWorkflowSubagents(workflowAgents)
    }

    private func scanSubagentDirectory(cwd: String, sessionId: String, parentIsActive: Bool) async -> [SubagentInfo]? {
        let projDirName = PathResolver.projectDirName(from: cwd)
        let subagentsDir = "\(PathResolver.projectsDir(forSession: sessionId))/\(projDirName)/\(sessionId)/subagents"
        let scan = await claudeProviderScanner.authoritativeOptionalDirectoryContents(atPath: subagentsDir)
        let files: [String]
        switch scan {
        case .contents(let contents): files = contents
        case .unavailable: return nil
        }

        // Agent descriptions come from the async-launch result; terminal state
        // comes later from the task-notification.
        let agentDescs = parserStates[sessionId]?.resolvedAgentDescriptions ?? [:]
        let completedAgentIds = parserStates[sessionId]?.completedAgentIds ?? []
        let agentCompletionDates = parserStates[sessionId]?.agentCompletionDates ?? [:]

        var results: [SubagentInfo] = []
        for file in files where file.hasPrefix("agent-") && file.hasSuffix(".jsonl") {
            let path = "\(subagentsDir)/\(file)"
            let agentId = String(file.dropFirst(6).dropLast(6))

            let state: SubagentParserState
            if let existing = subagentStates[path] {
                state = existing
            } else {
                state = SubagentParserState()
                subagentStates[path] = state
            }
            ConversationParser.parseSubagentIncremental(from: path, into: state)

            if var info = ConversationParser.subagentSnapshot(from: state, jsonlPath: path) {
                let parentCompleted = completedAgentIds.contains(agentId)
                    && SubagentStatusRules.completionIsCurrent(
                        completedAt: agentCompletionDates[agentId],
                        lastWrite: info.lastActiveDate
                    )
                if let parentDesc = agentDescs[agentId] {
                    info.description = parentDesc.description
                    if !parentDesc.subagentType.isEmpty { info.subagentType = parentDesc.subagentType }
                }
                if parentCompleted {
                    info.isActive = false
                    info.didComplete = true
                }
                results.append(info)
            }
        }
        return results
    }

    /// F-035: count workflow-tool agent spawns for weekly stats. Walks the FULL
    /// `subagents/workflows/*/agent-*.jsonl` set (uncapped — `workflowDisplayCap`
    /// only bounds the displayed/parsed set) and week-windows by file creation
    /// date, the stable on-disk proxy for transcript `startDate` (the workflow
    /// journal has no per-event timestamps). Recomputed as a level each call, so
    /// it cannot double-count across scans or accumulator merges; it is added on
    /// top of the parser's `Agent`-tool count, which never includes these agents.
    private func workflowWeeklySpawnedCount(
        sessionDirs: [String],
        weekStart: Date,
        weekEnd: Date? = nil
    ) async -> Int? {
        let fm = FileManager.default
        var startDates: [Date] = []
        for sessionDir in Set(sessionDirs) {
            let workflowsDir = "\(sessionDir)/subagents/workflows"
            let workflowScan = await claudeProviderScanner.authoritativeOptionalDirectoryContents(atPath: workflowsDir)
            let wfDirs: [String]
            switch workflowScan {
            case .contents(let contents): wfDirs = contents
            case .unavailable: return nil
            }
            for wfid in wfDirs {
                let wfDir = "\(workflowsDir)/\(wfid)"
                let entryScan = await claudeProviderScanner.authoritativeOptionalDirectoryContents(atPath: wfDir)
                let entries: [String]
                switch entryScan {
                case .contents(let contents): entries = contents
                case .unavailable: return nil
                }
                for file in entries where file.hasPrefix("agent-") && file.hasSuffix(".jsonl") {
                    guard let attrs = try? fm.attributesOfItem(atPath: "\(wfDir)/\(file)"),
                          let date = (attrs[.creationDate] as? Date) ?? (attrs[.modificationDate] as? Date)
                    else { continue }
                    startDates.append(date)
                }
            }
        }
        return SubagentStatusRules.workflowWeeklySpawnCount(
            agentStartDates: startDates,
            weekStart: weekStart,
            weekEnd: weekEnd
        )
    }

    /// #143: the entry each running Claude Code session gets in the week that
    /// just ended, or nil when this scan must not publish. Each session's
    /// transcripts are read again over that week only (`[ended week start,
    /// new week start)`), so usage after the boundary stays in the new week,
    /// where finalize counts it when the session ends. Same sources as the
    /// session's live row (its own and its live record's session folders);
    /// the parent is the one the live list uses. A session that finished and
    /// was resumed is read too: its fresh read replaces its finished entry
    /// when it holds more (`WeeklyRolloverEntries.endedWeek`).
    private func claudeRunningEntriesAtRollover(
        _ sessions: [ClaudeSession],
        knownAs: [String: [String]],
        generation: UInt64
    ) async -> [SessionSummary]? {
        let endedWeekStart = weeklyAccumulator.weekStart
        let weekEnd = WeeklyAccumulator.currentWeekStart()
        guard endedWeekStart < weekEnd else { return [] }
        var entries: [SessionSummary] = []
        for session in sessions {
            let jsonlPath = PathResolver.jsonlPath(cwd: session.cwd, sessionId: session.id)
            var ids = [session.id]
            for id in knownAs[session.id] ?? [] where !ids.contains(id) { ids.append(id) }
            let dirs = sessionDirs(cwd: session.cwd, sessionIds: ids)
            let stats = await transcriptParser.parseConversation(
                at: jsonlPath, weekStart: endedWeekStart, weekEnd: weekEnd, forceFinalizeOpenTurn: true
            )
            guard let workflowSpawned = await workflowWeeklySpawnedCount(
                sessionDirs: dirs, weekStart: endedWeekStart, weekEnd: weekEnd
            ) else { return nil }
            let subagents = await transcriptParser.subagentWeeklyUsage(
                sessionDirs: dirs, weekStart: endedWeekStart, weekEnd: weekEnd
            )
            guard permitsPublication(generation) else { return nil }
            entries.append(WeeklyRolloverEntries.runningEntry(
                id: session.id,
                displayName: session.displayName,
                startedAt: session.startedAt,
                stats: stats,
                subagents: subagents,
                workflowSpawned: workflowSpawned,
                peakContextUsed: session.usage?.contextWindowUsed,
                peakContextTotal: session.usage?.contextWindowLimit,
                subprocessParentId: weeklySubprocessParentOf[session.id] ?? stats.subprocessParentSessionId
            ))
        }
        return entries
    }

    /// Session transcript dir (`<projectsDir>/<projDir>/<sessionId>`) for the
    /// given ids — the parent of the `subagents/` tree.
    private func sessionDirs(cwd: String, sessionIds: [String]) -> [String] {
        let projDirName = PathResolver.projectDirName(from: cwd)
        return sessionIds.map { "\(PathResolver.projectsDir(forSession: $0))/\(projDirName)/\($0)" }
    }

    /// F-036: journal completion sets, re-read only when the journal file's
    /// (modDate, size) changed. Workflow journals are append-only, so an
    /// unchanged stat means an unchanged `result` set. A missing journal (the
    /// workflow just started) is not cached, so it is re-checked next scan.
    private func workflowCompletedIds(journalPath: String) -> Set<String> {
        let attrs = try? FileManager.default.attributesOfItem(atPath: journalPath)
        let modDate = attrs?[.modificationDate] as? Date
        let size = (attrs?[.size] as? Int) ?? 0
        if let cached = workflowJournalCache[journalPath],
           cached.modDate == modDate, cached.size == size {
            return cached.completedIds
        }
        let journalLines = (try? String(contentsOfFile: journalPath, encoding: .utf8))?
            .split(whereSeparator: \.isNewline).map(String.init) ?? []
        let completedIds = SubagentStatusRules.workflowCompletedAgentIds(journalLines: journalLines)
        if let modDate {
            workflowJournalCache[journalPath] = (modDate, size, completedIds)
        }
        return completedIds
    }

    /// F-036: drop subagent parser states and journal caches belonging to a
    /// session's transcript tree. Keys are paths under
    /// `<projDir>/<sessionId>/subagents/...`, and session ids are UUIDs, so the
    /// substring match is unambiguous.
    private func evictSubagentCaches(sessionId: String) {
        let marker = "/\(sessionId)/subagents/"
        for key in subagentStates.keys where key.contains(marker) {
            subagentStates.removeValue(forKey: key)
        }
        for key in workflowJournalCache.keys where key.contains(marker) {
            workflowJournalCache.removeValue(forKey: key)
        }
    }

    /// Workflow-tool subagents are written under
    /// `subagents/workflows/<wfid>/agent-*.jsonl` — a nested layout the regular
    /// `subagents/agent-*.jsonl` glob in `scanSubagentDirectory` never descends
    /// into, which is why a running `Workflow` fan-out showed "Active Agents:
    /// None". They are not spawned via the parent's `Agent` tool, so completion
    /// comes from the per-workflow `journal.jsonl` (`{"type":"result",agentId}`)
    /// rather than a parent tool_result. We parse the same subagent transcript
    /// format, tag them `subagentType == "workflow"`, and cap the parsed set by
    /// recency so a large fan-out cannot blow up the per-scan cost.
    private func scanWorkflowSubagentDirectory(cwd: String, sessionId: String) async -> [SubagentInfo]? {
        let projDirName = PathResolver.projectDirName(from: cwd)
        let workflowsDir = "\(PathResolver.projectsDir(forSession: sessionId))/\(projDirName)/\(sessionId)/subagents/workflows"
        let workflowScan = await claudeProviderScanner.authoritativeOptionalDirectoryContents(atPath: workflowsDir)
        let wfDirs: [String]
        switch workflowScan {
        case .contents(let contents): wfDirs = contents
        case .unavailable: return nil
        }

        let fm = FileManager.default
        var results: [SubagentInfo] = []

        for wfid in wfDirs {
            let wfDir = "\(workflowsDir)/\(wfid)"
            let entryScan = await claudeProviderScanner.authoritativeOptionalDirectoryContents(atPath: wfDir)
            let entries: [String]
            switch entryScan {
            case .contents(let contents): entries = contents
            case .unavailable: return nil
            }

            // The journal is the authoritative completion source for this workflow.
            let completedIds = workflowCompletedIds(journalPath: "\(wfDir)/journal.jsonl")

            // Bound transcript parses, but select uncompleted journal entries
            // before retained history. Recency alone could let 24 finished
            // transcripts evict a quiet agent running a foreground command.
            // The 200-live + 24-history ceiling matches peer child preflight.
            let candidates = entries
                .filter { $0.hasPrefix("agent-") && $0.hasSuffix(".jsonl") }
                .map { file -> (file: String, mod: Date) in
                    let path = "\(wfDir)/\(file)"
                    if let attrs = try? fm.attributesOfItem(atPath: path),
                       let mod = attrs[.modificationDate] as? Date {
                        return (file, mod)
                    }
                    return (file, .distantPast)
                }
                .sorted { lhs, rhs in
                    let lhsID = String(lhs.file.dropFirst(6).dropLast(6))
                    let rhsID = String(rhs.file.dropFirst(6).dropLast(6))
                    let lhsLive = !completedIds.contains(lhsID)
                    let rhsLive = !completedIds.contains(rhsID)
                    if lhsLive != rhsLive { return lhsLive }
                    return lhs.mod > rhs.mod
                }
                .prefix(SubagentStatusRules.liveChildSafetyCap + SubagentStatusRules.workflowDisplayCap)

            for candidate in candidates {
                let path = "\(wfDir)/\(candidate.file)"
                let agentId = String(candidate.file.dropFirst(6).dropLast(6))

                let state: SubagentParserState
                if let existing = subagentStates[path] {
                    state = existing
                } else {
                    state = SubagentParserState()
                    subagentStates[path] = state
                }
                ConversationParser.parseSubagentIncremental(from: path, into: state)

                guard let base = ConversationParser.subagentSnapshot(from: state, jsonlPath: path) else { continue }

                let fileAge = Date().timeIntervalSince(candidate.mod)
                let didComplete = SubagentStatusRules.didCompleteRegularSubagent(
                    parentResolved: completedIds.contains(agentId),
                    fileAge: fileAge,
                    hasOpenForegroundToolUse: state.hasOpenForegroundToolUse
                )
                let isActive = !didComplete
                    && fileAge < SubagentStatusRules.staleFileAge(hasOpenForegroundToolUse: state.hasOpenForegroundToolUse)

                results.append(
                    SubagentInfo(
                        id: agentId,
                        displayName: "",
                        description: base.description,
                        subagentType: "workflow",
                        model: base.model,
                        tokenCount: base.tokenCount,
                        estimatedCostUSD: base.estimatedCostUSD,
                        unpricedTokens: base.unpricedTokens,
                        isActive: isActive,
                        activeTools: base.activeTools,
                        startDate: base.startDate,
                        lastActiveDate: base.lastActiveDate,
                        didComplete: didComplete
                    )
                )
            }
        }
        return results
    }

    // MARK: - Bootstrap

    private func bootstrapFromHistory(generation: UInt64) async {
        let fm = FileManager.default
        let currentWeekStart = weeklyAccumulator.weekStart
        let calendar = Calendar.current
        guard let previousWeekStart = calendar.date(byAdding: .day, value: -7, to: currentWeekStart) else { return }
        let twoWeeksAgo = previousWeekStart.timeIntervalSince1970

        var aliveSessionIds = Set<String>()
        // #194: every Claude folder read for live sessions, the primary first.
        let homes = PathResolver.claudeHomes
        for home in homes {
            let sessionsDir = "\(home)/sessions"
            let initialSessionFiles = await claudeProviderScanner.directoryContents(atPath: sessionsDir)
            guard permitsPublication(generation) else { return }
            if let sessionFiles = initialSessionFiles {
                for file in sessionFiles where file.hasSuffix(".json") {
                    let filePath = "\(sessionsDir)/\(file)"
                    guard let data = fm.contents(atPath: filePath),
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let pid = json["pid"] as? Int,
                          let sessionId = json["sessionId"] as? String else { continue }
                    if Self.isAlive(pid: pid) { aliveSessionIds.insert(sessionId) }
                }
            }
        }

        var previousWeekTokens = 0
        var previousWeekActiveTime: TimeInterval = 0
        var previousWeekCost: Double = 0
        var sessionLogPaths: [String: String] = [:]
        var idsFromEarlierHomes = Set<String>()

        for home in homes {
            let projectsDir = "\(home)/projects"
            let scannedProjectDirs = await claudeProviderScanner.directoryContents(atPath: projectsDir)
            guard permitsPublication(generation) else { return }
            // Without T3 Code's folders, as before: no primary projects folder,
            // no bootstrap. With them, a missing folder is skipped on its own.
            guard let projectDirs = scannedProjectDirs else {
                if homes.count == 1 { return }
                continue
            }
            var idsInThisHome = Set<String>()
            for projectDir in projectDirs {
                let dirPath = "\(projectsDir)/\(projectDir)"
                let scannedFiles = await claudeProviderScanner.directoryContents(atPath: dirPath)
                guard permitsPublication(generation) else { return }
                guard let files = scannedFiles else { continue }
                for file in files where file.hasSuffix(".jsonl") {
                    let filePath = "\(dirPath)/\(file)"
                    guard let attrs = try? fm.attributesOfItem(atPath: filePath),
                          let modDate = attrs[.modificationDate] as? Date,
                          modDate.timeIntervalSince1970 >= twoWeeksAgo else { continue }
                    let sessionId = String(file.dropLast(6))
                    // #194: a transcript in two Claude folders counts once.
                    if idsFromEarlierHomes.contains(sessionId) { continue }
                    idsInThisHome.insert(sessionId)
                    sessionLogPaths[sessionId] = filePath
                    if aliveSessionIds.contains(sessionId) { continue }
                    if weeklyAccumulator.closedSessionIds.contains(sessionId) { continue }

                    // Bootstrap parses whole two-week-old transcripts — off-main
                    // (F-092); the autoreleasepool lives in the parse actor.
                    let currentStats = await transcriptParser.parseConversation(
                        at: filePath,
                        weekStart: currentWeekStart,
                        forceFinalizeOpenTurn: true
                    )
                    let currentSubagents = await transcriptParser.subagentWeeklyUsage(
                        sessionDirs: [String(filePath.dropLast(6))],
                        weekStart: currentWeekStart
                    )
                    guard permitsPublication(generation) else { return }
                    if currentStats.weeklyTokensConsumed > 0 || currentStats.weeklyCostUSD > 0 || currentSubagents.tokens > 0 {
                        weeklyAccumulator.addClosedSession(
                            id: sessionId, tokens: currentStats.weeklyTokensConsumed + currentSubagents.tokens,
                            activeTime: currentStats.weeklyActiveTime, cost: currentStats.weeklyCostUSD + currentSubagents.cost,
                            subprocessParentId: currentStats.subprocessParentSessionId
                        )
                    }

                    let prevStats = await transcriptParser.parseConversation(
                        at: filePath,
                        weekStart: previousWeekStart,
                        weekEnd: currentWeekStart,
                        forceFinalizeOpenTurn: true
                    )
                    let prevSubagents = await transcriptParser.subagentWeeklyUsage(
                        sessionDirs: [String(filePath.dropLast(6))],
                        weekStart: previousWeekStart,
                        weekEnd: currentWeekStart
                    )
                    guard permitsPublication(generation) else { return }
                    previousWeekTokens += prevStats.weeklyTokensConsumed + prevSubagents.tokens
                    previousWeekActiveTime += prevStats.weeklyActiveTime
                    previousWeekCost += prevStats.weeklyCostUSD + prevSubagents.cost
                }
            }
            idsFromEarlierHomes.formUnion(idsInThisHome)
        }

        for home in homes {
            let sessionsDir = "\(home)/sessions"
            let finalSessionFiles = await claudeProviderScanner.directoryContents(atPath: sessionsDir)
            guard permitsPublication(generation) else { return }
            if let sessionFiles = finalSessionFiles {
                for file in sessionFiles where file.hasSuffix(".json") {
                    let filePath = "\(sessionsDir)/\(file)"
                    guard let data = fm.contents(atPath: filePath),
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let pid = json["pid"] as? Int,
                          let sessionId = json["sessionId"] as? String,
                          let cwd = json["cwd"] as? String else { continue }
                    guard Self.isAlive(pid: pid) else { continue }
                    let jsonlPath = PathResolver.jsonlPath(home: home, cwd: cwd, sessionId: sessionId)
                    let prevStats = await transcriptParser.parseConversation(
                        at: jsonlPath,
                        weekStart: previousWeekStart,
                        weekEnd: currentWeekStart
                    )
                    let prevSubagents = await transcriptParser.subagentWeeklyUsage(
                        sessionDirs: [String(jsonlPath.dropLast(6))],
                        weekStart: previousWeekStart,
                        weekEnd: currentWeekStart
                    )
                    guard permitsPublication(generation) else { return }
                    previousWeekTokens += prevStats.weeklyTokensConsumed + prevSubagents.tokens
                    previousWeekActiveTime += prevStats.weeklyActiveTime
                    previousWeekCost += prevStats.weeklyCostUSD + prevSubagents.cost
                }
            }
        }

        await reconcileCurrentWeekClosedSummaries(
            currentWeekStart: currentWeekStart,
            aliveSessionIds: aliveSessionIds,
            sessionLogPaths: sessionLogPaths,
            generation: generation
        )
        guard permitsPublication(generation) else { return }

        if previousWeekTokens > 0 || previousWeekCost > 0 || previousWeekActiveTime > 0 {
            weeklyAccumulator.previousWeekTokens = previousWeekTokens
            weeklyAccumulator.previousWeekActiveTime = previousWeekActiveTime
            weeklyAccumulator.previousWeekCost = previousWeekCost
            weeklyAccumulator.previousWeekStart = previousWeekStart
        }
        weeklyAccumulator.save()
        await bootstrapCodexHistory(generation: generation)
    }

    private func reconcileCurrentWeekClosedSummaries(
        currentWeekStart: Date,
        aliveSessionIds: Set<String>,
        sessionLogPaths: [String: String],
        generation: UInt64
    ) async {
        guard let summaries = weeklyAccumulator.closedSessionSummaries, !summaries.isEmpty else { return }

        var reconciled: [SessionSummary] = []
        var didChange = false

        for summary in summaries {
            guard !aliveSessionIds.contains(summary.id),
                  let filePath = sessionLogPaths[summary.id] else {
                reconciled.append(summary)
                continue
            }

            let refreshed = await transcriptParser.parseConversation(
                at: filePath,
                weekStart: currentWeekStart,
                forceFinalizeOpenTurn: true
            )
            guard let reconciledWorkflowSpawned = await workflowWeeklySpawnedCount(
                sessionDirs: [String(filePath.dropLast(6))],
                weekStart: currentWeekStart
            ) else { return }
            let reconciledSubagentUsage = await transcriptParser.subagentWeeklyUsage(
                sessionDirs: [String(filePath.dropLast(6))],
                weekStart: currentWeekStart
            )
            guard permitsPublication(generation) else { return }

            // Re-parsing with the per-response rule (s127) is also what repairs
            // a week persisted by an older build that counted every line.
            let updated = WeeklySummaryReconciliation.reconciled(
                summary,
                with: .init(
                    stats: refreshed,
                    additionalSubagentsSpawned: reconciledWorkflowSpawned,
                    subagentUsage: reconciledSubagentUsage
                )
            )
            if WeeklySummaryReconciliation.differsMaterially(updated, from: summary) {
                didChange = true
            }

            reconciled.append(updated)
        }

        if didChange {
            weeklyAccumulator.replaceClosedSessionSummaries(reconciled)
        }
    }

    private func bootstrapCodexHistory(generation: UInt64) async {
        let fm = FileManager.default
        let currentWeekStart = codexWeeklyAccumulator.weekStart
        let calendar = Calendar.current
        guard let previousWeekStart = calendar.date(byAdding: .day, value: -7, to: currentWeekStart) else { return }
        let twoWeeksAgo = previousWeekStart.timeIntervalSince1970

        let codexRoots = CodexSessionRoots(registry: SourceRegistry.current)
        guard let aliveSessionIds = await currentLiveCodexSessionIds(
            roots: codexRoots,
            listed: Self.codexListedSessionRoots(codexRoots),
            weekStart: currentWeekStart
        ), let codexJsonlPaths = await codexProviderScanner.listCodexJsonlPaths(withinDays: 14) else {
            return
        }
        guard permitsPublication(generation) else { return }
        let sessionLogPaths = Dictionary(codexJsonlPaths.compactMap { path -> (String, String)? in
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  let modDate = attrs[.modificationDate] as? Date,
                  modDate.timeIntervalSince1970 >= twoWeeksAgo else { return nil }
            return (extractCodexSessionId(from: path), path)
        }, uniquingKeysWith: { first, _ in first })

        var previousWeekTokens = 0
        var previousWeekActiveTime: TimeInterval = 0
        var previousWeekCost: Double = 0

        for (sessionId, filePath) in sessionLogPaths {
            if !aliveSessionIds.contains(sessionId) && !codexWeeklyAccumulator.closedSessionIds.contains(sessionId) {
                let currentStats = await parseFullCodexStats(from: filePath, weekStart: currentWeekStart)
                guard permitsPublication(generation) else { return }
                if currentStats.weeklyTokensConsumed > 0 || currentStats.weeklyActiveTime > 0 || currentStats.weeklyCostUSD > 0 {
                    let identity = await transcriptParser.codexRolloutIdentity(from: filePath)
                    guard permitsPublication(generation) else { return }
                    let summary = SessionSummary(
                        id: sessionId,
                        displayName: identity.displayName ?? "Codex",
                        startedAt: identity.startedAt ?? Date(),
                        finishedAt: nil,
                        tokens: currentStats.weeklyTokensConsumed,
                        cost: currentStats.weeklyCostUSD,
                        activeTime: currentStats.weeklyActiveTime,
                        cacheCreation: currentStats.weeklyCacheCreation,
                        cacheRead: currentStats.weeklyCacheRead,
                        inputTokens: currentStats.weeklyInputTokens,
                        hookBlocks: 0,
                        subagentsSpawned: currentStats.weeklySubagentsSpawned,
                        compactions: currentStats.weeklyCompactionCount,
                        toolCounts: currentStats.weeklyToolCounts,
                        turnCount: currentStats.turns.count,
                        peakContextUsed: currentStats.usage?.contextWindowUsed,
                        peakContextTotal: currentStats.usage?.contextWindowLimit
                    )
                    codexWeeklyAccumulator.addClosedSession(summary)
                }
            }

            let prevStats = await parseFullCodexStats(from: filePath, weekStart: previousWeekStart, weekEnd: currentWeekStart)
            guard permitsPublication(generation) else { return }
            previousWeekTokens += prevStats.weeklyTokensConsumed
            previousWeekActiveTime += prevStats.weeklyActiveTime
            previousWeekCost += prevStats.weeklyCostUSD
        }

        await reconcileCurrentWeekClosedCodexSummaries(
            currentWeekStart: currentWeekStart,
            sessionLogPaths: sessionLogPaths,
            generation: generation
        )
        guard permitsPublication(generation) else { return }

        if previousWeekTokens > 0 || previousWeekActiveTime > 0 || previousWeekCost > 0 {
            codexWeeklyAccumulator.previousWeekTokens = previousWeekTokens
            codexWeeklyAccumulator.previousWeekActiveTime = previousWeekActiveTime
            codexWeeklyAccumulator.previousWeekCost = previousWeekCost
            codexWeeklyAccumulator.previousWeekStart = previousWeekStart
        }
        if (codexWeeklyAccumulator.codexArchiveBackfillVersion ?? 0) < codexArchiveBackfillVersion {
            await backfillCodexArchives(sessionLogPaths: sessionLogPaths, generation: generation)
            guard permitsPublication(generation) else { return }
            codexWeeklyAccumulator.codexArchiveBackfillVersion = codexArchiveBackfillVersion
        }
        codexWeeklyAccumulator.save()
    }

    private func currentLiveCodexSessionIds(
        roots: CodexSessionRoots,
        listed: [String],
        weekStart: Date
    ) async -> Set<String>? {
        await codexProviderScanner.currentLiveCodexSessionIds(
            roots: roots,
            listed: listed,
            weekStart: weekStart
        )
    }

    /// #194: the Codex `sessions` folders read this pass. Without T3 Code's
    /// own Codex folders, the primary folder alone, exactly as before. With
    /// them: the primary folder unless it is verifiably missing, and each of
    /// T3 Code's that is a folder that can be listed (one that cannot is left
    /// out on its own).
    nonisolated static func codexListedSessionRoots(_ roots: CodexSessionRoots) -> [String] {
        guard !roots.additional.isEmpty else { return [roots.primary] }
        let fm = FileManager.default
        var listed: [String] = []
        var isDirectory: ObjCBool = false
        var primaryInfo = stat()
        if !(lstat(roots.primary, &primaryInfo) != 0 && errno == ENOENT) { listed.append(roots.primary) }
        for folder in roots.additional
        where fm.fileExists(atPath: folder, isDirectory: &isDirectory) && isDirectory.boolValue
            && (try? fm.contentsOfDirectory(atPath: folder)) != nil {
            listed.append(folder)
        }
        return listed
    }

    private func backfillCodexArchives(sessionLogPaths: [String: String], generation: UInt64) async {
        let reportsDir = VisualizerPaths.file("codex-weekly-reports").path
        let fm = FileManager.default
        guard let files = await claudeProviderScanner.directoryContents(atPath: reportsDir) else { return }
        guard permitsPublication(generation) else { return }

        for file in files where file.hasSuffix(".json") {
                let filePath = "\(reportsDir)/\(file)"
                guard let data = fm.contents(atPath: filePath),
                      let snapshot = WeeklySnapshot.fromArchive(data: data),
                      snapshot.totalTokens > 0 else {
                    continue
                }

                let weekEnd = Calendar.current.date(byAdding: .day, value: 7, to: snapshot.weekStart) ?? snapshot.weekStart
                var didChange = false

                var updatedSummaries: [SessionSummary] = []
                for summary in snapshot.sessionSummaries {
                    guard let jsonlPath = sessionLogPaths[summary.id] else {
                        updatedSummaries.append(summary)
                        continue
                    }

                    let refreshed = await parseFullCodexStats(from: jsonlPath, weekStart: snapshot.weekStart, weekEnd: weekEnd)
                    guard permitsPublication(generation) else { return }
                    guard refreshed.weeklyTokensConsumed > 0 || refreshed.weeklyCostUSD > 0 || refreshed.weeklyActiveTime > 0 else {
                        updatedSummaries.append(summary)
                        continue
                    }

                    // Unified predicate (F-097 item 1): this site's local copy
                    // had drifted — it omitted turnCount/peakContext*, so an
                    // archive whose only correction was one of those fields
                    // was never rewritten.
                    let updated = WeeklySummaryReconciliation.reconciled(summary, with: .init(stats: refreshed))
                    if WeeklySummaryReconciliation.differsMaterially(updated, from: summary) {
                        didChange = true
                    }
                    updatedSummaries.append(updated)
                }

                guard didChange else { continue }

                let totals = WeeklySummaryReconciliation.aggregateTotals(of: updatedSummaries)
                let updatedSnapshot = WeeklySnapshot(
                    weekId: snapshot.weekId,
                    weekStart: snapshot.weekStart,
                    totalTokens: totals.tokens,
                    totalActiveTime: totals.activeTime,
                    totalCost: totals.cost,
                    totalSessionCount: snapshot.totalSessionCount,
                    peakConcurrentSessions: snapshot.peakConcurrentSessions,
                    totalHookBlocks: snapshot.totalHookBlocks,
                    totalSubagentsSpawned: totals.subagentsSpawned,
                    totalCacheCreation: totals.cacheCreation,
                    totalCacheRead: totals.cacheRead,
                    totalCompactions: totals.compactions,
                    toolCountsAggregate: totals.toolCounts,
                    sessionSummaries: updatedSummaries,
                    previousWeekTokens: snapshot.previousWeekTokens ?? 0,
                    previousWeekActiveTime: snapshot.previousWeekActiveTime ?? 0,
                    previousWeekCost: snapshot.previousWeekCost ?? 0,
                    // A rewrite keeps who saved the week (#143).
                    writtenAlongsideTranscriptLedger: snapshot.writtenAlongsideTranscriptLedger
                )

                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                guard let encoded = try? encoder.encode(updatedSnapshot) else { continue }
                try? SecureAtomicFileWriter.write(encoded, to: URL(fileURLWithPath: filePath))
        }
    }

    private func reconcileCurrentWeekClosedCodexSummaries(
        currentWeekStart: Date,
        sessionLogPaths: [String: String],
        generation: UInt64
    ) async {
        guard let summaries = codexWeeklyAccumulator.closedSessionSummaries, !summaries.isEmpty else { return }

        var reconciled: [SessionSummary] = []
        var didChange = false

        for summary in summaries {
            guard let filePath = sessionLogPaths[summary.id] else {
                reconciled.append(summary)
                continue
            }

            let refreshed = await parseFullCodexStats(from: filePath, weekStart: currentWeekStart)
            guard permitsPublication(generation) else { return }
            let updated = WeeklySummaryReconciliation.reconciled(summary, with: .init(stats: refreshed))
            if WeeklySummaryReconciliation.differsMaterially(updated, from: summary) {
                didChange = true
            }

            reconciled.append(updated)
        }

        if didChange {
            codexWeeklyAccumulator.replaceClosedSessionSummaries(reconciled)
        }
    }

    private func recordRecentEvents(
        previous: [String: ClaudeSession],
        current: [ClaudeSession],
        provider: SessionProvider = .claude
    ) {
        let canonicalBlockers = RecentSessionEventStore.canonicalBlockers(
            replacingProvider: provider.rawValue,
            current: current.map(\.recentEventSnapshot),
            claude: sessions.map(\.recentEventSnapshot),
            codex: codexSessions.map(\.recentEventSnapshot),
            hermes: hermesSessions.map(\.recentEventSnapshot),
            // OpenCode rows carry no recent-event lifecycle of their own (a
            // durable row never transitions working → idle), but they must still
            // be in the canonical roster: a provider omitted here would have its
            // rows dropped from the pane as soon as another lane published.
            opencode: opencodeSessions.map(\.recentEventSnapshot)
        )
        recentSessionEventStore.reconcile(
            previous: previous.mapValues(\.recentEventSnapshot),
            current: current.map(\.recentEventSnapshot),
            provider: provider.rawValue,
            activeBlockers: canonicalBlockers
        )
        assignIfChanged(\.recentSessionEvents, recentSessionEventStore.events)
    }

    /// The accomplishment stamp for a session if it fired within the export
    /// window; otherwise nil (and the stale entry is pruned).
    private func recentAccomplishedStamp(for id: String, now: Date) -> Date? {
        guard let ts = lastAccomplishedAt[id] else { return nil }
        if now.timeIntervalSince(ts) < DomainTiming.RecentEvents.accomplishedSignalWindow {
            return ts
        }
        lastAccomplishedAt.removeValue(forKey: id)
        return nil
    }

    /// Append a golden "accomplished" Recent Event (goal met / task list done).
    private func recordAccomplishedEvent(_ session: ClaudeSession, message: String) {
        recentSessionEventStore.appendAccomplishedEvent(
            for: session.recentEventSnapshot,
            message: message
        )
        assignIfChanged(\.recentSessionEvents, recentSessionEventStore.events)
    }

    @discardableResult
    private func removeAvailabilityEventsForActiveSessions(
        _ snapshots: [RecentSessionEventStore.SessionSnapshot],
        provider: SessionProvider? = nil
    ) -> Bool {
        let didChange = recentSessionEventStore.removeAvailabilityEventsForActiveSessions(
            snapshots,
            provider: provider?.rawValue
        )
        assignIfChanged(\.recentSessionEvents, recentSessionEventStore.events)
        return didChange
    }

    private func claudeSessionProcessState(pid: Int) -> (status: String?, updatedAt: Date?) {
        let file = "\(pid).json"
        // #137: a record caught mid-rewrite reports the last good status
        // rather than none (which would flip a working session to the
        // parser's guess for one tick).
        let path = Self.sessionFilePath(file, home: sessionFileHomes[file])
        guard let record = ClaudeSessionRecordRules.usableRecord(
            ClaudeSessionRecordRules.read(
                FileManager.default.contents(atPath: path),
                record: { Self.sessionMeta(from: $0) }
            ),
            lastGood: lastGoodSessionRecord(file, path: path),
            isAlive: { Self.isAlive(pid: $0.pid) }
        ) else {
            return (nil, nil)
        }
        return (record.status, record.updatedAt)
    }

    /// One `sessions/<pid>.json` object as a record, or nil when a field
    /// the scanner needs is missing.
    private static func sessionMeta(from json: [String: Any]) -> SessionMeta? {
        guard let pid = json["pid"] as? Int,
              let sessionId = json["sessionId"] as? String,
              let cwd = json["cwd"] as? String,
              let startedAtMs = json["startedAt"] as? Double else {
            return nil
        }
        return SessionMeta(
            pid: pid,
            sessionId: sessionId,
            cwd: cwd,
            startedAt: Date(timeIntervalSince1970: startedAtMs / 1000.0),
            entrypoint: json["entrypoint"] as? String,
            status: json["status"] as? String,
            updatedAt: (json["updatedAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000.0) }
        )
    }

    /// Liveness check for a PID read from external sidecar JSON. Rejects
    /// non-positive values up front: `kill(0, _)` signals every process in
    /// the caller's process group and `kill(-1, _)` signals every process
    /// the caller has permission to — both return success and would
    /// misleadingly mark a malformed sidecar's `pid` as "alive."
    private static func isAlive(pid: Int) -> Bool {
        guard pid > 0 else { return false }
        return Darwin.kill(pid_t(pid), 0) == 0
    }

    // MARK: - Codex Scanning

    private func codexFastScan(publicationRevision: UInt64) {
        guard codexPublicationRevision.permits(publicationRevision) else { return }
        let fm = FileManager.default
        var changed = false

        for i in codexSessions.indices {
            let session = codexSessions[i]
            let groupedIds = [session.id] + session.subagents
                .filter { $0.subagentType == "codex-session" }
                .map(\.id)
            var statusById: [String: (isActive: Bool, start: Date?, tools: [String], modDate: Date?)] = [:]

            for id in groupedIds {
                guard let state = codexParserStates[id] else { continue }
                let jsonlPath = codexJsonlPaths[id] ?? ""
                let attrs = try? fm.attributesOfItem(atPath: jsonlPath)
                let fileSize = attrs?[.size] as? Int ?? 0
                if state.byteOffset < fileSize {
                    CodexParser.parseIncremental(
                        from: jsonlPath,
                        into: state,
                        weekStart: codexWeeklyAccumulator.weekStart
                    )
                }

                let fileModDate = attrs?[.modificationDate] as? Date
                let fileAge = fileModDate.map { Date().timeIntervalSince($0) } ?? .infinity
                let isActive = CodexActivityRules.taskIsActive(
                    taskIsOpen: state.taskIsOpen,
                    fileAge: fileAge,
                    hasActiveTools: !state.activeTools.isEmpty,
                    isProcessOpen: codexOpenSessionIds.contains(id)
                )
                statusById[id] = (
                    isActive: isActive,
                    start: isActive ? state.currentTurnStartedAt : nil,
                    tools: isActive ? state.activeTools : [],
                    modDate: fileModDate
                )
            }

            let activeStatus = groupedIds.compactMap { statusById[$0] }.first { $0.isActive }
            let isNowActive = activeStatus != nil
            let activeStart = activeStatus?.start
            let activeTools = activeStatus?.tools ?? []

            if codexSessions[i].currentTaskIsActive != isNowActive
                || codexSessions[i].currentTaskStart != activeStart
                || codexSessions[i].activeTools != activeTools {
                codexSessions[i].currentTaskIsActive = isNowActive
                codexSessions[i].currentTaskStart = activeStart
                codexSessions[i].activeTools = activeTools
                changed = true
                codexScanGate.invalidate()
            }

            let parentOwnActive = statusById[session.id]?.isActive ?? false
            let parentModDate = statusById[session.id]?.modDate
            let updatedSubagents = session.subagents.map { agent in
                if agent.subagentType == "codex-session" {
                    let status = statusById[agent.id]
                    return updatedCodexSubagent(
                        agent,
                        isActive: status?.isActive ?? false,
                        activeTools: status?.tools ?? [],
                        lastActiveDate: status?.isActive == true ? Date() : (status?.modDate ?? agent.lastActiveDate),
                        // Match full-scan child liveness: idle ownership is
                        // availability, not completion.
                        didComplete: !codexOpenSessionIds.contains(agent.id)
                    )
                }

                guard let parentState = codexParserStates[session.id],
                      let spawned = parentState.spawnedAgents[agent.id] else {
                    return agent
                }
                let agentIsActive = CodexActivityRules.spawnedAgentIsActive(
                    isCompleted: spawned.isCompleted,
                    parentTaskIsActive: parentOwnActive
                )
                return updatedCodexSubagent(
                    agent,
                    isActive: agentIsActive,
                    activeTools: agentIsActive ? agent.activeTools : [],
                    lastActiveDate: agentIsActive ? Date() : (parentModDate ?? agent.lastActiveDate),
                    didComplete: !agentIsActive
                )
            }

            if zip(session.subagents, updatedSubagents).contains(where: { old, new in
                old.isActive != new.isActive
                    || old.activeTools != new.activeTools
                    || old.didComplete != new.didComplete
            }) {
                codexSessions[i].subagents = updatedSubagents
                changed = true
                codexScanGate.invalidate()
            }
        }

        if removeAvailabilityEventsForActiveSessions((sessions + codexSessions).map(\.recentEventSnapshot)) {
            changed = true
            codexScanGate.invalidate()
        }

        if changed {
            exportExternalState(onlyIfInputsChanged: true)
        }
    }

    private func updatedCodexSubagent(
        _ agent: SubagentInfo,
        isActive: Bool,
        activeTools: [String],
        lastActiveDate: Date?,
        didComplete: Bool
    ) -> SubagentInfo {
        SubagentInfo(
            id: agent.id,
            displayName: agent.displayName,
            description: agent.description,
            subagentType: agent.subagentType,
            model: agent.model,
            tokenCount: agent.tokenCount,
            estimatedCostUSD: agent.estimatedCostUSD,
            unpricedTokens: agent.unpricedTokens,
            isActive: isActive,
            activeTools: activeTools,
            startDate: agent.startDate,
            lastActiveDate: lastActiveDate,
            didComplete: didComplete,
            usageWasRead: agent.usageWasRead
        )
    }

    @ObservationIgnored private var codexJsonlPaths: [String: String] = [:]
    @ObservationIgnored private var codexOpenSessionIds: Set<String> = []
    /// Rollout path → modification date already folded into `codexRateLimits`
    /// by the no-live-process quota harvest, so finished rollouts are parsed
    /// once on change instead of on every three-second scan (F-078).
    @ObservationIgnored private var codexQuotaHarvestState: [String: Date] = [:]

    /// Plan 5 — the official app-server capacity lane. The coordinator owns no
    /// timer of its own: this scanner stays the sole orchestrator and asks it for
    /// a bounded read on the cadence it already runs. The lane contributes WINDOWS
    /// only (through the compatibility adapter), never execution usage.
    private let subscriptionConnectorCoordinator = SubscriptionConnectorCoordinator()
    private var codexAppServerRateLimits: RateLimits?
    private var codexAppServerAccountFingerprint: String?
    private var codexAppServerSource: String?
    private var codexAppServerState: SubscriptionConnectorState?
    private var glmCapacityPublishedObservation: SubscriptionCapacityObservation?
    private var kimiCapacityPublishedObservation: SubscriptionCapacityObservation?

    /// Plan 6 — one bounded experimental GLM capacity cycle, on the same scanner
    /// cadence and with the same "no second timer" rule as the Codex lane. With
    /// the connector disabled (or undisclosed) it performs ZERO auth-file reads
    /// and ZERO network requests, and DISPLAY remains independent of activity.
    private func refreshGLMCapacityConnector(generation: UInt64, now: Date) async {
        let preferences = DisplayPreferences.shared
        let toggles = preferences.glmConnectorToggles
        guard toggles.connectorEnabled, toggles.disclosureAccepted else {
            // Inactive or undisclosed: release the lane so a previous
            // observation cannot keep rendering as if the probe were running,
            // and so an unacknowledged toggle can never cause a read.
            assignIfChanged(\.glmCapacityPublishedObservation, nil)
            return
        }
        await subscriptionConnectorCoordinator.refreshGLMIfDue(toggles: toggles, now: now)
        guard permitsPublication(generation) else { return }
        assignIfChanged(\.glmCapacityPublishedObservation, subscriptionConnectorCoordinator
            .displayGLMObservation(now: now))
        if let observation = subscriptionConnectorCoordinator.latestGLMObservation { rememberQuota(observation, now: now) }
    }

    /// Plan 14 — one bounded opt-in Kimi capacity cycle, on the same scanner
    /// cadence and with the same "no second timer" rule as the other lanes. With
    /// the connector disabled (or undisclosed) it performs ZERO auth-file reads
    /// and ZERO network requests, and DISPLAY remains independent of activity.
    private func refreshKimiCapacityConnector(generation: UInt64, now: Date) async {
        let preferences = DisplayPreferences.shared
        let toggles = preferences.kimiConnectorToggles
        guard toggles.connectorEnabled, toggles.disclosureAccepted else {
            // Inactive or undisclosed: release the lane so a previous
            // observation cannot keep rendering as if the probe were running,
            // and so an unacknowledged toggle can never cause a read.
            assignIfChanged(\.kimiCapacityPublishedObservation, nil)
            return
        }
        await subscriptionConnectorCoordinator.refreshKimiIfDue(toggles: toggles, now: now)
        guard permitsPublication(generation) else { return }
        assignIfChanged(\.kimiCapacityPublishedObservation, subscriptionConnectorCoordinator
            .displayKimiObservation(now: now))
        if let observation = subscriptionConnectorCoordinator.latestKimiObservation { rememberQuota(observation, now: now) }
    }

    /// One bounded capacity cycle on the scanner's own cadence: activation and
    /// display are independent toggles, the cache TTL and failure backoff live in
    /// the coordinator, and a disabled connector performs no work at all.
    private func refreshSubscriptionCapacityConnector(generation: UInt64, now: Date) async {
        let preferences = DisplayPreferences.shared
        let toggles = preferences.connectorToggles
        guard toggles.connectorEnabled else {
            // Inactive: release the lane so a previous observation cannot keep
            // rendering as if the connector were still running.
            assignIfChanged(\.codexAppServerRateLimits, nil)
            assignIfChanged(\.codexAppServerAccountFingerprint, nil)
            assignIfChanged(\.codexAppServerSource, nil)
            assignIfChanged(\.codexAppServerState, nil)
            updateCodexRateLimits(nil, source: .appServer)
            return
        }
        await subscriptionConnectorCoordinator.refreshIfDue(
            toggles: toggles,
            providerVisible: preferences.showCodexProvider,
            now: now
        )
        guard permitsPublication(generation) else { return }
        let observation = subscriptionConnectorCoordinator.displayObservation(now: now)
        if let success = subscriptionConnectorCoordinator.latestObservation { rememberQuota(success, now: now) }
        assignIfChanged(\.codexAppServerState, observation?.state)
        assignIfChanged(\.codexAppServerAccountFingerprint, observation?.accountFingerprint?.digest)
        assignIfChanged(\.codexAppServerSource, observation.map {
            "\($0.sourceAuthority.disclosure) · \($0.state.rawValue)"
        })
        assignIfChanged(\.codexAppServerRateLimits, observation.flatMap {
            SubscriptionCapacityRules.compatibilityRateLimits($0, now: now)
        })
        updateCodexRateLimits(nil, source: .appServer)
    }

    /// Folds recent rollouts' account quota into `codexRateLimits` while no
    /// Codex process is running. Session rows are deliberately untouched — the
    /// caller clears them — because a finished rollout must not linger as a
    /// stale dashboard row; only the account-level windows survive.
    private func harvestCodexQuotaWithoutLiveProcess(
        codexSessionsDir: String,
        weekStart: Date,
        generation: UInt64
    ) async {
        let harvest = await codexProviderScanner.harvestQuotaFromRecentRollouts(
            codexSessionsDir: codexSessionsDir,
            weekStart: weekStart,
            alreadyHarvested: codexQuotaHarvestState,
            readingsCountFrom: codexRolloutReadingsCountFrom
        )
        guard permitsPublication(generation) else { return }
        codexQuotaHarvestState = harvest.harvested
        // Rollout harvest is a distinct provenance lane. Do not merge it into
        // an aggregate that may already contain a Hermes account API winner and
        // then relabel that exact window as rollout-sourced.
        updateCodexRateLimits(harvest.rateLimits, source: .rollout)
    }

    private func codexFullScan(generation: UInt64, processTable: [ProcessTableEntry]?) async {
        // Plan 5 keeps its connector work on the existing full-scan cadence.
        await refreshSubscriptionCapacityConnector(generation: generation, now: Date())
        let fm = FileManager.default
        // #194: the primary Codex folder and T3 Code's own.
        let codexRoots = CodexSessionRoots(registry: SourceRegistry.current)
        let codexSessionsDir = codexRoots.primary
        let codexListedRoots = Self.codexListedSessionRoots(codexRoots)
        let weekStart = codexWeeklyAccumulator.weekStart
        if let prev = lastCodexWeekStart, prev != weekStart {
            codexParserStates.removeAll()
        }
        lastCodexWeekStart = weekStart

        let sessionsDirectoryExists: Bool
        do {
            let attributes = try fm.attributesOfItem(atPath: codexSessionsDir)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { return }
            sessionsDirectoryExists = true
        } catch let error as NSError {
            if error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                sessionsDirectoryExists = false
            } else {
                // Permission and transient filesystem failures are unavailable
                // observations, not proof that all prior Codex sessions ended.
                return
            }
        }

        // With T3 Code's own Codex folders, a missing primary `sessions`
        // folder is empty: those folders are still read (#194).
        guard sessionsDirectoryExists || codexListedRoots.contains(where: { $0 != codexSessionsDir }) else {
            await finalizeDeadCodexSessions(activeIds: [], generation: generation)
            guard permitsPublication(generation) else { return }
            codexOpenSessionIds = []
            if !codexSessions.isEmpty {
                codexPublicationRevision.didPublish()
                codexScanGate.invalidate()
                codexSessions = []
            }
            exportExternalState(onlyIfInputsChanged: true)
            return
        }

        let codexPIDLookup = await codexProviderScanner.findCodexPid(processTable: processTable)
        guard permitsPublication(generation) else { return }
        let scannedCodexPid: Int?
        switch codexPIDLookup {
        case .observation(let pid):
            scannedCodexPid = pid
        case .unavailable:
            return
        }
        guard scannedCodexPid != nil else {
            // No live Codex process means no session ROWS — but the quota the
            // last turn reported is still the account's freshest reading, and
            // one-shot/headless Codex (`codex exec`, Hermes on the other Mac)
            // spends nearly all of its life in exactly this branch. Harvest
            // before clearing, or `rateLimits.codex` stays `{}` forever on a
            // machine that burns real quota (F-078).
            await harvestCodexQuotaWithoutLiveProcess(
                codexSessionsDir: codexSessionsDir,
                weekStart: weekStart,
                generation: generation
            )
            guard permitsPublication(generation) else { return }
            await finalizeDeadCodexSessions(activeIds: [], generation: generation)
            guard permitsPublication(generation) else { return }
            if !codexSessions.isEmpty {
                codexPublicationRevision.didPublish()
                codexScanGate.invalidate()
                codexSessions = []
                codexParserStates.removeAll()
                codexJsonlPaths.removeAll()
            }
            codexOpenSessionIds = []
            previousRawCodexSessions = [:]
            previousCodexSessions = [:]
            exportExternalState(onlyIfInputsChanged: true)
            return
        }

        let previousCodexSnapshot = previousCodexSessions
        let previousSessionIds = Set(previousRawCodexSessions.keys).union(codexParserStates.keys)
        guard let rolloutSelection = await codexProviderScanner.rolloutSelection(
            roots: codexRoots,
            listed: codexListedRoots,
            previousSessionIds: previousSessionIds,
            processTable: processTable
        ) else { return }
        guard permitsPublication(generation) else { return }
        let openRolloutPaths = rolloutSelection.openPaths
        let rolloutOwnerPids = rolloutSelection.ownerPids
        codexOpenSessionIds = Set(openRolloutPaths.map { extractCodexSessionId(from: $0) })
        let recentJsonls = rolloutSelection.visiblePaths
        let codexGoals = CodexGoalReader.readGoals()   // thread_id (== session id) → goal
        var newSessions: [ClaudeSession] = []
        var notificationOnlySessions: [ClaudeSession] = []
        var parsedRollouts: [CodexParsedRolloutState] = []
        var bestRateLimits: RateLimits?
        var quotaObservations: [ScannerDecisionRules.CodexQuotaObservation] = []

        // Two visible rollout files can share a trailing UUID (a resumed session
        // rewritten under a new timestamp prefix). Without this guard the second
        // file reused the first file's parser state — parsing from the wrong
        // byteOffset silently corrupts tokens/turns — and both rows then trapped
        // the id-keyed dictionary build below (s111).
        var processedCodexSessionIds = Set<String>()
        for jsonlPath in recentJsonls {
            let sessionId = extractCodexSessionId(from: jsonlPath)
            guard processedCodexSessionIds.insert(sessionId).inserted else { continue }

            let state = CodexRolloutVisibility.parserState(
                existing: codexParserStates[sessionId],
                previousPath: codexJsonlPaths[sessionId],
                selectedPath: jsonlPath
            )
            codexParserStates[sessionId] = state
            codexJsonlPaths[sessionId] = jsonlPath

            let fileSize = (try? fm.attributesOfItem(atPath: jsonlPath))?[.size] as? Int ?? 0
            if state.byteOffset < fileSize {
                CodexParser.parseIncremental(
                    from: jsonlPath, into: state, weekStart: weekStart
                )
            }

            let isOpenRollout = openRolloutPaths.contains(jsonlPath)
            let jsonlModDate = (try? fm.attributesOfItem(atPath: jsonlPath))?[.modificationDate] as? Date
            let jsonlFileAge = jsonlModDate.map { Date().timeIntervalSince($0) } ?? .infinity
            let stats = CodexParser.snapshot(
                from: state, jsonlPath: jsonlPath, weekStart: weekStart
            )
            let taskIsActive = CodexActivityRules.taskIsActive(
                taskIsOpen: state.taskIsOpen,
                fileAge: jsonlFileAge,
                hasActiveTools: !state.activeTools.isEmpty,
                isProcessOpen: isOpenRollout
            )
            let currentTaskStart = taskIsActive ? state.currentTurnStartedAt : nil
            let activeTools = taskIsActive ? state.activeTools : []
            let shouldDisplay = CodexRolloutVisibility.shouldDisplayParsedRollout(
                isOpen: isOpenRollout,
                currentTaskIsActive: taskIsActive
            )
            parsedRollouts.append(
                CodexParsedRolloutState(
                    path: jsonlPath,
                    sessionId: sessionId,
                    isOpen: isOpenRollout,
                    currentTaskIsActive: taskIsActive
                )
            )

            let subagents = state.spawnedAgents.values.enumerated().map { idx, agent in
                let agentIsActive = CodexActivityRules.spawnedAgentIsActive(
                    isCompleted: agent.isCompleted,
                    parentTaskIsActive: taskIsActive
                )
                return SubagentInfo(
                    id: agent.threadId,
                    displayName: agent.nickname.isEmpty ? "Agent \(idx + 1)" : agent.nickname,
                    description: String(agent.prompt.prefix(80)),
                    subagentType: agent.role.isEmpty ? "collab" : agent.role,
                    model: agent.model,
                    tokenCount: 0,
                    estimatedCostUSD: 0,
                    isActive: agentIsActive,
                    startDate: agent.spawnedAt,
                    lastActiveDate: agentIsActive ? Date() : (jsonlModDate ?? agent.spawnedAt),
                    didComplete: !agentIsActive,
                    // The parent's rollout records no usage for its agents.
                    usageWasRead: false
                )
            }

            let rolloutOwnerPid = rolloutOwnerPids[jsonlPath]
            var session = ClaudeSession(
                id: sessionId,
                pid: rolloutOwnerPid ?? 0,
                cwd: state.cwd ?? "Unknown",
                startedAt: state.startedAt ?? Date(),
                provider: .codex,
                usage: stats.usage,
                activeTime: stats.activeTime,
                currentTaskStart: currentTaskStart,
                currentTaskIsActive: taskIsActive,
                hasPendingToolCall: false,
                activeTools: activeTools,
                totalTokensConsumed: stats.totalTokensConsumed,
                estimatedCostUSD: stats.estimatedCostUSD,
                codexCostParts: stats.codexCostParts,
                unpricedTokens: stats.unpricedTokens,
                weeklyUnpricedTokens: stats.weeklyUnpricedTokens,
                weeklyTokensConsumed: stats.weeklyTokensConsumed,
                weeklyActiveTime: stats.weeklyActiveTime,
                weeklyCostUSD: stats.weeklyCostUSD,
                weeklyCacheCreation: stats.weeklyCacheCreation,
                weeklyCacheRead: stats.weeklyCacheRead,
                weeklyInputTokens: stats.weeklyInputTokens,
                weeklyToolCounts: stats.weeklyToolCounts,
                weeklyCompactionCount: stats.weeklyCompactionCount,
                weeklySubagentsSpawned: stats.weeklySubagentsSpawned,
                totalCacheCreation: 0,
                totalCacheRead: stats.totalCacheRead,
                totalInputTokens: stats.totalInputTokens,
                cacheVelocity: 0,
                hookBlockCount: 0,
                hookBlocks: [],
                isAlive: rolloutOwnerPid != nil,
                turns: stats.turns,
                subagents: subagents,
                toolCounts: stats.toolCounts,
                compactionCount: 0,
                contextVelocity: 0,
                longestTaskDuration: stats.longestTaskDuration,
                jsonlLastModifiedAt: jsonlModDate,
                jsonlFileAge: jsonlFileAge
            )
            session.lastEntryDate = stats.lastEntryDate
            session.gitBranch = state.gitBranch
            session.recordedTokenTotal = state.recordedTokenTotal
            // Robots: background commands the live Codex process still owns.
            session.backgroundTasks = CodexBackgroundCommandRules.tasks(
                open: state.openBackgroundCommands, ownerAlive: rolloutOwnerPid != nil)
            session.shellCount = session.backgroundTasks.count
            // Runtime capacity is carried independently from request usage.
            session.runtimeModel = state.model
            session.contextWindowLimitHint = state.contextWindowLimit
            // #194: goals and limits are the primary account's; a rollout in
            // a T3 Code folder can be another account's.
            let feedsAccount = codexRoots.feedsAccount(jsonlPath)
            if feedsAccount, let goal = codexGoals[sessionId] {
                session.goalActive = GoalRules.codexGoalIsActive(status: goal.status)
                session.goalObjective = goal.objective.isEmpty ? nil : goal.objective
            }

            if shouldDisplay {
                newSessions.append(session)
            } else if previousCodexSnapshot[sessionId]?.currentTaskIsActive == true {
                notificationOnlySessions.append(session)
            }

            // Quota is harvested from EVERY parsed candidate, displayable or
            // not: a finished/closed rollout still carries the provider's
            // authoritative `rate_limits` snapshot, and an account-level fact
            // must not be discarded because its session row is no longer shown
            // (F-078). Policy lives in `harvestCodexRateLimits`.
            if feedsAccount {
                quotaObservations.append(
                    ScannerDecisionRules.CodexQuotaObservation(
                        isDisplayable: shouldDisplay,
                        rateLimits: state.latestRateLimits
                    )
                )
            }
        }

        bestRateLimits = ScannerDecisionRules.harvestCodexRateLimits(
            base: bestRateLimits,
            observations: quotaObservations,
            readingsCountFrom: codexRolloutReadingsCountFrom
        )

        // Clean up stale parser states
        let displaySelection = CodexRolloutVisibility.selectDisplayableParsedRollouts(
            candidates: parsedRollouts,
            previousSessionIds: previousSessionIds
        )
        let activeIds = displaySelection.displaySessionIds
        await finalizeDeadCodexSessions(activeIds: activeIds, generation: generation)
        guard permitsPublication(generation) else { return }
        // Keep the parser state of every rollout still in the candidate set, even
        // when it is not displayed. Dropping a recent-but-idle rollout's state
        // made the next 3s scan re-parse it from byte zero on the main actor —
        // a finished 15 MB rollout inside the 2h window was re-read every scan,
        // which is what made the app sluggish (s120). A retained state only ever
        // reads new bytes; it never feeds rows, weekly totals or finalization.
        let candidateIds = processedCodexSessionIds
        for id in codexParserStates.keys where !activeIds.contains(id) && !candidateIds.contains(id) {
            codexParserStates.removeValue(forKey: id)
            codexJsonlPaths.removeValue(forKey: id)
        }
        // Retained idle candidates need their path identity too, or the next
        // scan cannot safely reuse their incremental state.
        for id in codexJsonlPaths.keys where !activeIds.contains(id) && !candidateIds.contains(id) {
            codexJsonlPaths.removeValue(forKey: id)
        }

        // #206: Codex's own names come before a row's folder. One look at
        // each Codex folder's index per scan; it is read again only when it
        // changed (`CodexThreadNames`).
        var idsByCodexFolder: [String: [String]] = [:]
        for session in newSessions {
            guard let path = codexJsonlPaths[session.id], let folder = codexRoots.root(of: path) else { continue }
            idsByCodexFolder[(folder as NSString).deletingLastPathComponent, default: []].append(session.id)
        }
        if !idsByCodexFolder.isEmpty {
            let names = codexThreadNames
            let folders = idsByCodexFolder
            let found = await Task.detached(priority: .utility) {
                folders.reduce(into: [String: String]()) { result, entry in
                    result.merge(names.names(sessionIDs: entry.value, codexFolder: entry.key)) { first, _ in first }
                }
            }.value
            guard permitsPublication(generation) else { return }
            for index in newSessions.indices {
                newSessions[index].toolTitle = SessionFolderName.toolTitle(found[newSessions[index].id])
            }
        }
        let conversations = await T3LocalSessionNaming.conversations(of: newSessions, titles: t3ThreadTitles)
        guard permitsPublication(generation) else { return }
        var visibleSessions = groupCodexSessionsByLineage(newSessions, conversations: conversations).sorted { s1, s2 in
            if s1.currentTaskIsActive != s2.currentTaskIsActive { return s1.currentTaskIsActive }
            let lhsDate = s1.lastEntryDate ?? s1.startedAt
            let rhsDate = s2.lastEntryDate ?? s2.startedAt
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return s1.id < s2.id
        }

        // #143: the week that ended keeps an entry for each rollout still
        // running, read over that week only, and all its saved totals (cache
        // and tools included) are its entries' sum. The rows above were read
        // from the ended week's start with no end, at this scan, so usage
        // after the boundary would count in both weeks; the accumulator's
        // cache and tool totals are from an earlier scan's reads.
        if codexWeeklyAccumulator.weekHasEnded {
            guard let entries = await codexRunningEntriesAtRollover(newSessions, generation: generation) else { return }
            updateWeekly(\.codexWeeklyAccumulator) { $0.rollOverIfNeeded(runningSessionSummaries: entries) }
        }

        visibleSessions = await T3LocalSessionNaming.applying(to: visibleSessions, titles: t3ThreadTitles)
        guard permitsPublication(generation) else { return }
        let liveToolCounts = visibleSessions.reduce(into: [String: Int]()) { result, session in
            for (tool, count) in session.weeklyToolCounts {
                result[tool, default: 0] += count
            }
        }
        let liveRows = visibleSessions
        updateWeekly(\.codexWeeklyAccumulator) {
            $0.updateLiveStats(
                sessionCount: liveRows.count,
                hookBlocks: 0,
                subagentCount: liveRows.reduce(0) { $0 + $1.weeklySubagentsSpawned },
                cacheCreation: liveRows.reduce(0) { $0 + $1.weeklyCacheCreation },
                cacheRead: liveRows.reduce(0) { $0 + $1.weeklyCacheRead },
                compactions: liveRows.reduce(0) { $0 + $1.weeklyCompactionCount },
                toolCounts: liveToolCounts
            )
        }
        saveWeekly(codexWeeklyAccumulator)

        // Golden "accomplished" events for Codex goals (status → complete).
        // Stamped BEFORE checkAndNotify (below) so the accomplished notification
        // (F-048) sees a fresh accomplishedAt on this same scan — mirroring the
        // Claude path, which also stamps before its own notify.
        let codexAccomplishNow = Date()
        for i in visibleSessions.indices {
            let s = visibleSessions[i]
            if GoalRules.goalJustAccomplished(
                previouslyActive: previousGoalActive[s.id],
                nowActive: s.goalActive,
                sessionAlive: s.isAlive
            ) {
                recordAccomplishedEvent(s, message: "goal accomplished")
                lastAccomplishedAt[s.id] = codexAccomplishNow
            }
            previousGoalActive[s.id] = s.goalActive
            visibleSessions[i].accomplishedAt = recentAccomplishedStamp(for: s.id, now: codexAccomplishNow)
        }

        var notificationPreviousSessions = previousCodexSnapshot
        for session in notificationOnlySessions where notificationPreviousSessions[session.id] == nil {
            if let previous = previousRawCodexSessions[session.id] {
                notificationPreviousSessions[session.id] = previous
            }
        }

        // Update the retained local pipeline before notifying so every consumer
        // sees the same account-gated quota snapshot.
        updateCodexRateLimits(bestRateLimits, source: .rollout)

        NotificationManager.shared.checkAndNotify(
            sessions: visibleSessions + notificationOnlySessions,
            previousSessions: notificationPreviousSessions,
            rateLimits: sharedCodexRateLimits,
            recentHookBlocks: [],
            provider: .codex
        )

        recordRecentEvents(
            previous: previousCodexSnapshot,
            current: visibleSessions,
            provider: .codex
        )

        previousRawCodexSessions = Dictionary(newSessions.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        codexPublicationRevision.didPublish()
        rememberObservedStamps(visibleSessions, provider: .codex)
        let listedSessions = visibleSessions.filter { !$0.leavesLiveList }
        if codexScanGate.admit(listedSessions) { codexSessions = listedSessions }
        previousCodexSessions = Dictionary(visibleSessions.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        exportExternalState(onlyIfInputsChanged: true)
    }

    /// Upper bound on `usageSessionDirectory`: a few weeks of Hermes and
    /// OpenCode sessions. Past it the oldest-started entries are dropped — an
    /// older session then reads as "<Profile> session #code" in reports.
    static let usageSessionDirectoryLimit = 4_000

    /// s127 — merges what one provider scan read into the session directory.
    /// Newer reads replace older entries for the same id (a title can appear
    /// after the first turn).
    private func rememberUsageSessions(_ entries: [UsageReportDashboard.SessionDirectoryEntry]) {
        guard !entries.isEmpty else { return }
        var directory = usageSessionDirectory
        for entry in entries where !entry.rawID.isEmpty {
            directory[entry.rawID] = entry
        }
        if directory.count > Self.usageSessionDirectoryLimit {
            let keep = directory.values
                .sorted { ($0.startedAt ?? .distantPast) > ($1.startedAt ?? .distantPast) }
                .prefix(Self.usageSessionDirectoryLimit)
            directory = Dictionary(keep.map { ($0.rawID, $0) }, uniquingKeysWith: { latest, _ in latest })
        }
        usageSessionDirectory = directory
    }

    private func hermesFullScan(generation: UInt64, processTable: [ProcessTableEntry]?) async {
        let scan = await hermesProviderScanner.scanGeneration(processTable: processTable)
        guard permitsPublication(generation) else { return }
        // Read BEFORE materializing: a rename that lands mid-round is then
        // seen as a difference next round, never lost.
        let selfHostedNames = HermesProviderScanService.materializationSelfHostedNames()
        if lastHermesScanRevision == scan.revision {
            // The active-time sampler must keep its existing cadence/cap, but
            // no unchanged record needs folding, materializing or hashing.
            let now = Date()
            hermesWeeklyLedger.fold(observations: [], activeProfiles: lastHermesActiveProfiles, now: now)
            persistHermesWeeklyLedgerIfNeeded(now: now)
            // A failed weekly-file write stays retryable on unchanged rounds.
            saveWeekly(hermesWeeklyAccumulator)
            if selfHostedNames != lastHermesMaterializationNames {
                // Materialization input (self-hosted route names) changed on
                // settled sessions: re-materialize the same scan, nothing more.
                lastHermesMaterializationNames = selfHostedNames
                let visibleSessions = HermesProviderScanService.materialize(
                    scan.snapshots,
                    weeklyByProfile: hermesWeeklyLedger.profiles,
                    machineID: Self.hermesLedgerMachineID
                )
                guard permitsPublication(generation) else { return }
                publishHermesSessions(visibleSessions)
                return
            }
            observedStamps[.hermes] = Dictionary(uniqueKeysWithValues: hermesSessions.map { ($0.id, Date()) })
            exportExternalState(onlyIfInputsChanged: true)
            return
        }
        lastHermesScanRevision = scan.revision
        lastHermesMaterializationNames = selfHostedNames
        let snapshots = scan.snapshots
        guard permitsPublication(generation) else {
            return
        }
        updateHermesWeekly(snapshots: snapshots, accounting: scan.accounting)
        // Durable database ingestion runs on the independent ledger clock.
        let visibleSessions = HermesProviderScanService.materialize(
            snapshots,
            weeklyByProfile: hermesWeeklyLedger.profiles,
            machineID: Self.hermesLedgerMachineID
        )
        guard permitsPublication(generation) else {
            return
        }
        publishHermesSessions(visibleSessions)
        rememberUsageSessions(snapshots.flatMap { snapshot in
            snapshot.records.map { record in
                UsageReportDashboard.SessionDirectoryEntry(
                    rawID: record.id,
                    tool: "Hermes",
                    group: record.profileName,
                    title: record.title,
                    startedAt: record.startedAt,
                    isDelegated: record.countsAsDelegation
                )
            }
        })

        exportExternalState(onlyIfInputsChanged: true)
    }

    /// The OpenCode lane's per-scan work: one bounded read-only pass over
    /// `opencode.db`, the generic weekly accumulator, and publication.
    ///
    /// There is no fast-scan component and no recent-event/notification path:
    /// these rows are durable conversations, so nothing here transitions from
    /// working to idle, and a database read that fails simply publishes no rows
    /// for that tick (the provider then reads as absent, never as zero usage).
    private func opencodeFullScan(generation: UInt64, processTable: [ProcessTableEntry]?) async {
        // Plan 6 keeps its GLM capacity read on this provider pass: Z.ai's GLM
        // Coding Plan is the account behind the OpenCode lane, so the probe
        // shares its cadence and adds no timer of its own. The two lanes stay
        // separate facts — this reads CAPACITY, the Plan 4 ledger reads execution
        // usage, and neither is ever combined with the other.
        await refreshGLMCapacityConnector(generation: generation, now: Date())
        // Plan 14 — the opt-in Kimi lane rides the same OpenCode provider pass:
        // the Kimi Code credential lives in the same OpenCode store, so its
        // bounded read shares this cadence and adds no timer of its own. It
        // stays a separate CAPACITY fact, never execution usage.
        await refreshKimiCapacityConnector(generation: generation, now: Date())
        guard permitsPublication(generation) else { return }
        let weekStart = WeeklyAccumulator.currentWeekStart()
        let snapshot = await opencodeProviderScanner.scan(weekStart: weekStart, processTable: processTable)
        guard permitsPublication(generation) else { return }

        let now = snapshot.observedAt
        if lastOpenCodeScanRevision == snapshot.revision {
            // The OpenCode database need not change when its T3 title changes.
            let namedSessions = await T3LocalSessionNaming.applying(to: scannedOpenCodeSessions, titles: t3ThreadTitles)
            guard permitsPublication(generation) else { return }
            scannedOpenCodeSessions = namedSessions
            let listedSessions = namedSessions.filter { !$0.leavesLiveList }
            if opencodeScanGate.admit(listedSessions) { opencodeSessions = listedSessions }
            // A failed weekly-file write stays retryable on unchanged rounds.
            saveWeekly(opencodeWeeklyAccumulator)
            observedStamps[.opencode] = Dictionary(uniqueKeysWithValues: opencodeSessions.map { ($0.id, now) })
            exportExternalState(onlyIfInputsChanged: true)
            return
        }
        lastOpenCodeScanRevision = snapshot.revision
        var visibleSessions = OpenCodeProviderScanService.materialize(
            snapshot,
            now: now
        )
        guard permitsPublication(generation) else { return }
        // #206: Usage names a session as the live list does.
        let usageRows = snapshot.roots + snapshot.childrenByParent.values.flatMap { $0 }
        let usageIDs = usageRows.map(\.id)
        let usageTitles = await Task.detached(priority: .utility) { [t3ThreadTitles] in
            t3ThreadTitles.titles(provider: "opencode", sessionIDs: usageIDs)
        }.value
        guard permitsPublication(generation) else { return }
        rememberUsageSessions(usageRows.map { row in
            UsageReportDashboard.SessionDirectoryEntry(
                rawID: row.id,
                tool: "OpenCode",
                group: nil,
                title: usageTitles[row.id] ?? row.title,
                startedAt: row.createdAt,
                isDelegated: row.parentID != nil
            )
        })

        // Week rollover archives the week that ENDED. The scan above already
        // read the NEW week, so handing `resetIfNeeded` this scan's totals (the
        // pre-s127 code) archived the new week's first, empty minutes beside the
        // old week's last cached-input snapshot — "0 tokens, 49.8M cached input,
        // Projects (0)". The finished week is re-read whole from the durable
        // store and closed into the accumulator first, the Hermes pattern.
        if opencodeWeeklyAccumulator.weekStart < weekStart {
            let finishedWeekStart = opencodeWeeklyAccumulator.weekStart
            if let finished = await opencodeProviderScanner.readWeek(weekStart: finishedWeekStart) {
                guard permitsPublication(generation) else { return }
                opencodeWeeklyAccumulator.replaceClosedSessionSummaries(finished.summaries)
                opencodeWeeklyAccumulator.updateLiveStats(
                    sessionCount: 0,
                    hookBlocks: 0,
                    subagentCount: 0,
                    cacheCreation: 0,
                    cacheRead: 0,
                    compactions: 0,
                    toolCounts: [:]
                )
                opencodeWeeklyAccumulator.totalSessionCount = max(
                    opencodeWeeklyAccumulator.totalSessionCount,
                    finished.sessionsWithUsage
                )
            }
        }
        let currentTotals = opencodeWeeklyAccumulator.weekStart < weekStart
            ? (
                tokens: opencodeWeeklyAccumulator.closedTokens,
                activeTime: opencodeWeeklyAccumulator.closedActiveTime,
                cost: opencodeWeeklyAccumulator.closedCost
            )
            : (
                tokens: opencodeWeeklyAccumulator.closedTokens
                    + visibleSessions.reduce(0) { $0 + $1.weeklyTokensConsumed },
                activeTime: opencodeWeeklyAccumulator.closedActiveTime
                    + visibleSessions.reduce(0) { $0 + $1.weeklyActiveTime },
                cost: opencodeWeeklyAccumulator.closedCost
                    + visibleSessions.reduce(0) { $0 + $1.weeklyCostUSD }
            )
        // #134: the per-scan updates run on a copy that is stored only when it
        // changed (`updateWeekly`), so an idle scan notifies no view.
        var opencodeWeekly = opencodeWeeklyAccumulator
        opencodeWeekly.resetIfNeeded(
            currentTotalTokens: currentTotals.tokens,
            currentTotalActiveTime: currentTotals.activeTime,
            currentTotalCost: currentTotals.cost
        )
        // A week whose message window could not be read contributes zero HERE,
        // by design: the accumulator is a running total and has no place to
        // carry per-session authority. That zero is therefore a LOWER BOUND, and
        // it must not leave the process as one: the export hands this lane's
        // rows' own `hasAuthoritativeWeeklyTelemetry` flags to the exporter
        // (`contributorWeeksAreExact`), so `weekly.opencode` publishes `null`
        // whenever a contributing session's week was not exact — the provider
        // level of the gate the rows already apply, never a confident zero
        // (`ExternalStateRules.weeklyPublication`).
        if let week = snapshot.week, week.weekStart == opencodeWeekly.weekStart {
            // The whole week, not the live roster: children, tool calls and
            // compactions included, and sessions that already closed.
            opencodeWeekly.updateLiveStats(
                sessionCount: visibleSessions.count,
                hookBlocks: 0,
                subagentCount: week.childSessions,
                cacheCreation: week.cacheWriteTokens,
                cacheRead: week.cacheReadTokens,
                compactions: week.compactions,
                toolCounts: week.toolCounts
            )
            opencodeWeekly.totalSessionCount = max(
                opencodeWeekly.totalSessionCount,
                week.sessionsWithUsage
            )
        } else {
            opencodeWeekly.updateLiveStats(
                sessionCount: visibleSessions.count,
                hookBlocks: 0,
                subagentCount: visibleSessions.reduce(0) { $0 + $1.weeklySubagentsSpawned },
                cacheCreation: visibleSessions.reduce(0) { $0 + $1.weeklyCacheCreation },
                cacheRead: visibleSessions.reduce(0) { $0 + $1.weeklyCacheRead },
                compactions: 0,
                toolCounts: [:]
            )
        }
        assignIfChanged(\.opencodeWeeklyAccumulator, opencodeWeekly)
        saveWeekly(opencodeWeeklyAccumulator)

        assignIfChanged(\.opencodeWeek, snapshot.week.flatMap { $0.weekStart == opencodeWeeklyAccumulator.weekStart ? $0 : nil })
        visibleSessions = await T3LocalSessionNaming.applying(to: visibleSessions, titles: t3ThreadTitles)
        guard permitsPublication(generation) else { return }
        rememberObservedStamps(visibleSessions, provider: .opencode)
        scannedOpenCodeSessions = visibleSessions
        let listedSessions = visibleSessions.filter { !$0.leavesLiveList }
        if opencodeScanGate.admit(listedSessions) { opencodeSessions = listedSessions }
        exportExternalState(onlyIfInputsChanged: true)

    }

    /// The Hermes weekly lane's per-scan work: week rollover (archive + reset),
    /// delta fold, aggregate refresh, and change-gated persistence.
    private func updateHermesWeekly(snapshots: [HermesProviderScanService.Snapshot],
                                     accounting: [HermesProviderScanService.ProfileAccounting]) {
        let now = Date()
        let currentWeekStart = WeeklyAccumulator.currentWeekStart()

        if hermesWeeklyLedger.needsRollover(currentWeekStart: currentWeekStart) {
            // Close every week bucket into the accumulator FIRST so the archive
            // and markdown report carry per-profile rows, then let the standard
            // rollover write them and reset. Baselines survive the rollover —
            // resetting them would recount lifetime totals into the new week.
            // Guard: fold into the accumulator only when IT will also roll
            // over — if its file was recreated on the current week while the
            // ledger still holds an old one, folding would misfile last week's
            // buckets into the current week instead of the archive.
            if hermesWeeklyAccumulator.weekStart < currentWeekStart {
                let finishedWeekStart = hermesWeeklyLedger.weekStart
                for (profileName, week) in hermesWeeklyLedger.profiles {
                    hermesWeeklyAccumulator.addClosedSession(SessionSummary(
                        hermesProfile: profileName,
                        week: week,
                        weekStart: finishedWeekStart
                    ))
                }
                hermesWeeklyAccumulator.resetIfNeeded(
                    currentTotalTokens: hermesWeeklyAccumulator.closedTokens,
                    currentTotalActiveTime: hermesWeeklyAccumulator.closedActiveTime,
                    currentTotalCost: hermesWeeklyAccumulator.closedCost
                )
            }
            hermesWeeklyLedger.startWeek(currentWeekStart)
        }

        let inputs = HermesProviderScanService.weeklyLedgerInputs(snapshots, accounting: accounting)
        lastHermesActiveProfiles = inputs.activeProfiles
        hermesWeeklyLedger.fold(
            observations: inputs.observations,
            activeProfiles: inputs.activeProfiles,
            turnLevels: inputs.turnLevels,
            now: now
        )

        let weeks = hermesWeeklyLedger.profiles.values
        var mergedToolCounts: [String: Int] = [:]
        for week in weeks {
            for (tool, count) in week.toolCounts {
                mergedToolCounts[tool, default: 0] += count
            }
        }
        // #134: updated on a copy, stored only when it changed.
        var profilesWeekly = hermesWeeklyAccumulator
        profilesWeekly.updateLiveStats(
            sessionCount: hermesWeeklyLedger.conversationCount,
            hookBlocks: 0,
            subagentCount: weeks.reduce(0) { $0 + $1.delegations },
            cacheCreation: weeks.reduce(0) { $0 + $1.cacheWriteTokens },
            cacheRead: weeks.reduce(0) { $0 + $1.cacheReadTokens },
            compactions: weeks.reduce(0) { $0 + $1.compactions },
            toolCounts: mergedToolCounts
        )
        if hermesWeeklyAccumulator != profilesWeekly { hermesWeeklyAccumulator = profilesWeekly }
        saveWeekly(hermesWeeklyAccumulator)

        persistHermesWeeklyLedgerIfNeeded(now: now)
    }

    private func persistHermesWeeklyLedgerIfNeeded(now: Date) {
        if hermesWeeklyLedger.needsPersistence(
            comparedTo: lastSavedHermesWeeklyLedger,
            savedAt: lastSavedHermesWeeklyLedgerAt,
            now: now
        ), HermesWeeklyLedgerStore.save(hermesWeeklyLedger) {
            lastSavedHermesWeeklyLedger = hermesWeeklyLedger
            lastSavedHermesWeeklyLedgerAt = now
        }
    }

    /// The DOCUMENTED live ledger location, wired here by Plan 3. Plan 2 only
    /// reserved the path and never opened it implicitly; this is the single
    /// place the app expands it, through the real home directory rather than a
    /// shell, and the store itself fails closed on anything it does not own.
    private static let hermesLedgerPath: String = {
        let relative = UsageLedgerStore.reservedLivePath
        let suffix = relative.hasPrefix("~/") ? String(relative.dropFirst(2)) : relative
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(suffix)
            .path
    }()

    /// Non-secret installation identity. s127: a digest of the hardware
    /// platform UUID (`UsageLedgerMachineIdentity`), never the UUID itself and
    /// never the network host name — macOS changes that with the network, and
    /// the host-name digest registered one Mac as three installations. The
    /// host name is only the fallback when the platform UUID is unreadable.
    private static let hermesLedgerMachineID = UsageLedgerMachineIdentity.stableMachineID(
        hostNameFallback: ProcessInfo.processInfo.hostName
    )
    private static let hermesLedgerInstallationID = HermesLedgerInstallationIdentity.installationID(
        machineID: hermesLedgerMachineID
    )

    private enum CodexQuotaSourceSlot {
        case rollout
        case hermes
        case appServer
    }

    private func updateCodexRateLimits(_ candidate: RateLimits?, source: CodexQuotaSourceSlot) {
        // #134: this runs on every three-second Codex scan, with or without a
        // live process. Each observed property below is written only when its
        // value changed, so an unchanged reading notifies no view.
        switch source {
        case .rollout:
            // The sticky accumulator may still hold the previous CLI login's
            // windows (issue #4); they leave it once a switch is seen.
            let since = codexRolloutReadingsCountFrom
            var rollout = codexRolloutRateLimits?.observed(since: since)
            if let candidate {
                rememberQuota(candidate.observed(since: since), provider: "codex", source: "rollout", account: codexCLIAccountFingerprint)
                rollout = ScannerDecisionRules.mergeRateLimits(
                    rollout,
                    candidate.observed(since: since)
                )
            }
            if codexRolloutRateLimits != rollout { codexRolloutRateLimits = rollout }
        case .hermes:
            // The Hermes scanner already performs last-good retention and emits
            // an explicit unavailable result when the intended account changes.
            if hermesCodexRateLimits != candidate { hermesCodexRateLimits = candidate }
        case .appServer:
            // Already adapter-mapped and account-gated by the caller.
            break
        }

        let selection = HermesCodexAccountSelectionRules.selectLocalRateLimits(
            rollout: codexRolloutRateLimits,
            hermes: hermesCodexRateLimits,
            hermesAccountFingerprint: hermesCodexWeeklyAccountFingerprint,
            appServer: codexAppServerRateLimits,
            appServerAccountFingerprint: codexAppServerAccountFingerprint,
            appServerState: codexAppServerState,
            rolloutAccountFingerprint: codexCLIAccountFingerprint
        )
        let weeklySource: String?
        let weeklyFetchedAt: Date?
        let weeklyAccountFingerprint: String?
        switch selection?.source {
        case .rollout:
            weeklySource = "Codex CLI rollout"
            weeklyFetchedAt = codexRolloutRateLimits?.sevenDay?.observedAt
            // Rollouts are written by the local Codex CLI under the local
            // ChatGPT login, so that login IS this window's account. Without
            // this the rollout path shipped no identity proof at all, and a Mac
            // reading quota from rollouts could never reconcile with a Mac
            // reading it from Hermes' account probe — the two machines sat on
            // divergent weekly percentages for the one shared subscription.
            weeklyAccountFingerprint = codexCLIAccountFingerprint
        case .appServer:
            weeklySource = codexAppServerSource
            weeklyFetchedAt = codexAppServerRateLimits?.sevenDay?.observedAt
            weeklyAccountFingerprint = selection?.accountFingerprint
        case .hermes:
            weeklySource = hermesCodexWeeklySource
            weeklyFetchedAt = hermesCodexRateLimits?.sevenDay?.observedAt
            weeklyAccountFingerprint = selection?.accountFingerprint
        case nil:
            weeklySource = nil
            weeklyFetchedAt = nil
            weeklyAccountFingerprint = nil
        }
        if codexRateLimits != selection?.rateLimits { codexRateLimits = selection?.rateLimits }
        if codexWeeklyQuotaSource != weeklySource { codexWeeklyQuotaSource = weeklySource }
        if codexWeeklyQuotaFetchedAt != weeklyFetchedAt { codexWeeklyQuotaFetchedAt = weeklyFetchedAt }
        if codexWeeklyQuotaAccountFingerprint != weeklyAccountFingerprint {
            codexWeeklyQuotaAccountFingerprint = weeklyAccountFingerprint
        }
    }

    private func publishHermesSessions(_ visibleSessions: [ClaudeSession]) {
        let previousSnapshot = previousHermesSessions
        recordRecentEvents(
            previous: previousSnapshot,
            current: visibleSessions,
            provider: .hermes
        )
        rememberObservedStamps(visibleSessions, provider: .hermes)
        if hermesScanGate.admit(visibleSessions) { hermesSessions = visibleSessions }
        NotificationManager.shared.checkAndNotify(
            sessions: visibleSessions,
            previousSessions: previousSnapshot,
            rateLimits: nil,
            recentHookBlocks: [],
            provider: .hermes
        )
        previousHermesSessions = Dictionary(visibleSessions.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        exportExternalState(onlyIfInputsChanged: true)
    }

    private func finalizeDeadCodexSessions(activeIds: Set<String>, generation: UInt64) async {
        let weekStart = codexWeeklyAccumulator.weekStart

        for (id, prevSession) in previousRawCodexSessions where !activeIds.contains(id) {
            let fallbackPath = await codexProviderScanner.findCodexJsonlPath(for: id)
            guard permitsPublication(generation) else { return }
            guard let jsonlPath = codexJsonlPaths[id] ?? fallbackPath else {
                evictSessionCaches(sessionId: id)
                continue
            }
            let finalStats = await parseFullCodexStats(from: jsonlPath, weekStart: weekStart)
            guard permitsPublication(generation) else { return }
            let summary = SessionSummary(
                id: id,
                displayName: prevSession.displayName,
                startedAt: prevSession.startedAt,
                finishedAt: Date(),
                tokens: finalStats.weeklyTokensConsumed,
                cost: finalStats.weeklyCostUSD,
                activeTime: finalStats.weeklyActiveTime,
                cacheCreation: finalStats.weeklyCacheCreation,
                cacheRead: finalStats.weeklyCacheRead,
                inputTokens: finalStats.weeklyInputTokens,
                hookBlocks: 0,
                subagentsSpawned: finalStats.weeklySubagentsSpawned,
                compactions: finalStats.weeklyCompactionCount,
                toolCounts: finalStats.weeklyToolCounts,
                turnCount: finalStats.turns.count,
                peakContextUsed: finalStats.usage?.contextWindowUsed ?? prevSession.usage?.contextWindowUsed,
                peakContextTotal: finalStats.usage?.contextWindowLimit ?? prevSession.usage?.contextWindowLimit
            )
            codexWeeklyAccumulator.addClosedSession(summary)
            if prevSession.currentTaskIsActive {
                recentSessionEventStore.appendDepartureEvent(
                    for: RecentSessionEventStore.SessionSnapshot(
                        id: id, provider: "codex",
                        displayName: prevSession.displayName,
                        logicalKey: prevSession.cwd,
                        isActive: false,
                        // Died mid-task: report its last real turn, not the moment
                        // the scanner noticed the process was gone (nor a phantom
                        // file-mtime touch). Session start is the non-phantom floor.
                        availableSince: prevSession.lastEntryDate ?? prevSession.startedAt
                    )
                )
                assignIfChanged(\.recentSessionEvents, recentSessionEventStore.events)
            }
            evictSessionCaches(sessionId: id)
        }
    }

    /// #143: the entry each Codex rollout still running gets in the week that
    /// just ended, or nil when this scan must not publish. Each rollout is
    /// read again over that week only, as finalize reads a finished one; the
    /// part after the boundary is counted when it finishes in the new week.
    /// A rollout that finished and was resumed is read too: its fresh read
    /// replaces its finished entry when it holds more (`endedWeek`).
    private func codexRunningEntriesAtRollover(_ sessions: [ClaudeSession], generation: UInt64) async -> [SessionSummary]? {
        let endedWeekStart = codexWeeklyAccumulator.weekStart
        let weekEnd = WeeklyAccumulator.currentWeekStart()
        guard endedWeekStart < weekEnd else { return [] }
        var entries: [SessionSummary] = []
        for session in sessions {
            guard let jsonlPath = codexJsonlPaths[session.id] else { continue }
            let stats = await parseFullCodexStats(from: jsonlPath, weekStart: endedWeekStart, weekEnd: weekEnd)
            guard permitsPublication(generation) else { return nil }
            entries.append(WeeklyRolloverEntries.runningEntry(
                id: session.id,
                displayName: session.displayName,
                startedAt: session.startedAt,
                stats: stats,
                peakContextUsed: stats.usage?.contextWindowUsed ?? session.usage?.contextWindowUsed,
                peakContextTotal: stats.usage?.contextWindowLimit ?? session.usage?.contextWindowLimit
            ))
        }
        return entries
    }

    private func groupCodexSessionsByLineage(_ sessions: [ClaudeSession],
                                             conversations: [String: String]) -> [ClaudeSession] {
        let sessionsById = Dictionary(
            sessions.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let groups = CodexRolloutVisibility.lineageGroups(nodes: sessions.map { session in
            CodexRolloutLineageNode(
                sessionId: session.id,
                parentThreadId: codexParserStates[session.id]?.parentThreadId,
                cwd: session.cwd,
                startedAt: session.startedAt,
                conversation: conversations[session.id]
            )
        })
        var result: [ClaudeSession] = []

        for lineage in groups {
            let group = lineage.memberSessionIds.compactMap { sessionsById[$0] }
            guard var parent = sessionsById[lineage.rootSessionId], !group.isEmpty else { continue }

            let sortedByActivity = group.sorted { lhs, rhs in
                let lhsDate = lhs.lastEntryDate ?? lhs.startedAt
                let rhsDate = rhs.lastEntryDate ?? rhs.startedAt
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.id < rhs.id
            }
            let active = group.filter(\.currentTaskIsActive).sorted {
                if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
                return $0.id < $1.id
            }
            let previousRepresentative = codexDisplayRepresentativeByRoot[parent.id]
            let activeRepresentative = previousRepresentative.flatMap { previous in
                active.first { $0.id == previous }
            } ?? active.first
            let displayRepresentative = activeRepresentative ?? parent
            codexDisplayRepresentativeByRoot[parent.id] = displayRepresentative.id

            parent.usage = displayRepresentative.usage ?? parent.usage
            parent.currentTaskStart = activeRepresentative?.currentTaskStart
            parent.currentTaskIsActive = activeRepresentative != nil
            parent.hasPendingToolCall = group.contains(where: \.hasPendingToolCall)
            parent.activeTools = activeRepresentative?.activeTools ?? []
            parent.contextVelocity = displayRepresentative.contextVelocity
            parent.isAlive = group.contains(where: \.isAlive)
            parent.pid = displayRepresentative.pid != 0
                ? displayRepresentative.pid
                : (group.first(where: { $0.pid != 0 })?.pid ?? parent.pid)
            parent.jsonlLastModifiedAt = sortedByActivity.first?.jsonlLastModifiedAt ?? parent.jsonlLastModifiedAt
            parent.jsonlFileAge = sortedByActivity.map(\.jsonlFileAge).min() ?? parent.jsonlFileAge
            parent.lastEntryDate = group.compactMap(\.lastEntryDate).max() ?? parent.lastEntryDate
            parent.longestTaskDuration = group.compactMap(\.longestTaskDuration).max()

            let codexChildren = sortedByActivity.filter { $0.id != parent.id }
            let codexNameMap: [String: String] = Dictionary(
                uniqueKeysWithValues: SameCwdGrouping.nameCodexChildren(
                    codexChildren.map { SameCwdGrouping.CodexChild(id: $0.id, startedAt: $0.startedAt) }
                ).map { ($0.id, $0.displayName) }
            )

            for child in codexChildren {
                parent.activeTime += child.activeTime
                parent.totalTokensConsumed += child.totalTokensConsumed
                parent.estimatedCostUSD += child.estimatedCostUSD
                parent.codexCostParts += child.codexCostParts
                parent.claudeCacheCosts += child.claudeCacheCosts
                parent.unpricedTokens += child.unpricedTokens
                parent.weeklyUnpricedTokens += child.weeklyUnpricedTokens
                parent.weeklyTokensConsumed += child.weeklyTokensConsumed
                parent.weeklyActiveTime += child.weeklyActiveTime
                parent.weeklyCostUSD += child.weeklyCostUSD
                parent.weeklyCacheCreation += child.weeklyCacheCreation
                parent.weeklyCacheRead += child.weeklyCacheRead
                parent.weeklyInputTokens += child.weeklyInputTokens
                parent.weeklyCompactionCount += child.weeklyCompactionCount
                parent.weeklySubagentsSpawned += child.weeklySubagentsSpawned
                parent.totalCacheRead += child.totalCacheRead
                parent.totalInputTokens += child.totalInputTokens
                parent.turns.append(contentsOf: child.turns)
                for (tool, count) in child.toolCounts {
                    parent.toolCounts[tool, default: 0] += count
                }
                for (tool, count) in child.weeklyToolCounts {
                    parent.weeklyToolCounts[tool, default: 0] += count
                }

                let toolTotal = child.toolCounts.values.reduce(0, +)
                var desc: [String] = []
                if !child.turns.isEmpty { desc.append("\(child.turns.count) turns") }
                if toolTotal > 0 { desc.append("\(toolTotal) tools") }
                if child.hasCompleteWeeklyCost && child.weeklyCostUSD > 0.01 {
                    desc.append(String(format: "$%.2f est.", child.weeklyCostUSD))
                }
                if desc.isEmpty { desc.append(child.currentTaskIsActive ? "working" : "idle") }

                let childAgent = SubagentInfo(
                    id: child.id,
                    displayName: codexNameMap[child.id] ?? "Rollout",
                    description: desc.joined(separator: ", "),
                    subagentType: "codex-session",
                    model: child.usage?.model ?? "gpt-5.4",
                    tokenCount: child.totalTokensConsumed,
                    estimatedCostUSD: child.estimatedCostUSD,
                    unpricedTokens: child.unpricedTokens,
                    isActive: child.currentTaskIsActive,
                    activeTools: child.activeTools,
                    startDate: child.startedAt,
                    lastActiveDate: child.currentTaskIsActive ? Date() : child.jsonlLastModifiedAt,
                    // Only open or active rollouts are displayed, so an idle one
                    // is still LIVE between turns. `!currentTaskIsActive` exported
                    // it `dead`, so its blob collapsed into the parent after every
                    // turn and re-spawned on the next (s125 audit).
                    didComplete: !child.isAlive,
                    contextWindowUsed: child.usage?.contextWindowUsed,
                    contextWindowLimit: child.provider == .codex ? child.resolvedContextWindowLimit : child.usage?.contextWindowLimit,
                    contextCapacitySource: child.contextCapacitySource,
                    usageWasRead: child.recordedTokenTotal
                )
                parent.subagents.removeAll { $0.id == child.id }
                parent.subagents.append(childAgent)
            }
            result.append(parent)
        }

        let rootIds = Set(result.map(\.id))
        codexDisplayRepresentativeByRoot = codexDisplayRepresentativeByRoot.filter {
            rootIds.contains($0.key)
        }
        return result
    }

    private func parseFullCodexStats(from jsonlPath: String, weekStart: Date, weekEnd: Date? = nil) async -> ConversationStats {
        await transcriptParser.parseFullCodexStats(from: jsonlPath, weekStart: weekStart, weekEnd: weekEnd)
    }

    private func extractCodexSessionId(from path: String) -> String {
        CodexRolloutVisibility.sessionId(fromRolloutPath: path)
    }

    @ObservationIgnored private let exportInputInvalidation = ScanInvalidation()
    @ObservationIgnored private var exportBuiltAt: Date?

    private func exportExternalState(onlyIfInputsChanged: Bool = false) {
        let now = Date()
        let heartbeatDue = exportBuiltAt.map {
            let age = now.timeIntervalSince($0)
            return age < 0 || age >= DomainTiming.ExternalState.unchangedRepublishInterval
        } ?? true
        // Explicit connector/settings/deadline calls still force evaluation.
        // Scan calls may skip before row projection and SemanticDigest.
        if onlyIfInputsChanged, !exportInputInvalidation.isDirty, !heartbeatDue,
           !allSessions.contains(where: { $0.runTimerStart != nil }) { return }
        applyLabelOrdinals()
        refreshQuotaDeadlineWake()
        externalStatePublication.schedule { [weak self] in
            guard let self else { return }
            self.exportInputInvalidation.clear()
            self.exportBuiltAt = Date()
            withObservationTracking {
                self.writeExternalState()
            } onChange: { [invalidation = self.exportInputInvalidation] in
                invalidation.markDirty()
            }
        }
    }

    private func writeExternalState() {
        // All four weekly totals come from the same ledger snapshot, not the
        // machine-local legacy accumulators used for archives.
        let ledgerWeekStart = publishedLedgerWeek.flatMap { AccountingCalendar.mondayStart(forWeekKey: $0) }
        externalStateExporter.export(
            claudeSessions: exportRows(sessions),
            codexSessions: exportRows(codexSessions),
            hermesSessions: exportRows(hermesSessions),
            opencodeSessions: exportRows(opencodeSessions),
            quotaHistory: exportedQuotaHistory,
            rateLimitRows: DisplayPreferences.shared.exportedRateLimitRows,
            codexAccounts: codexQuotaAccounts(includePeer: false),
            claudeRateLimits: rateLimits,
            displayedClaudeRateLimits: sharedRateLimits,
            claudeAccountFingerprint: claudeAccountFingerprint,
            claudeQuotaSignedOut: claudeQuotaSignedOut,
            claudeQuotaReadHealth: claudeQuotaReadHealth,
            codexRateLimits: codexRateLimits,
            displayedCodexRateLimits: sharedCodexRateLimits,
            codexWeeklyQuotaSource: codexWeeklyQuotaSource,
            codexQuotaFailure: codexQuotaFailure,
            codexWeeklyQuotaFetchedAt: codexWeeklyQuotaFetchedAt,
            codexWeeklyQuotaAccountFingerprint: codexWeeklyQuotaAccountFingerprint,
            claudeWeekly: ExternalStateExporter.WeeklyAggregate(
                tokens: weeklyTokens,
                costUSD: weeklyCost,
                costIsKnown: knownWeeklyCost(.claude) != nil,
                activeSeconds: weeklyActiveTime,
                weekStart: ledgerWeekStart
            ),
            codexWeekly: ExternalStateExporter.WeeklyAggregate(
                tokens: codexWeeklyTokens,
                costUSD: codexWeeklyCost,
                costIsKnown: knownWeeklyCost(.codex) != nil,
                activeSeconds: codexWeeklyActiveTime,
                weekStart: ledgerWeekStart
            ),
            hermesWeekly: ExternalStateExporter.WeeklyAggregate(
                tokens: hermesWeeklyTokens,
                costUSD: hermesWeeklyCost,
                costIsKnown: knownWeeklyCost(.hermes) != nil,
                activeSeconds: hermesWeeklyActiveTime,
                weekStart: ledgerWeekStart
            ),
            opencodeWeekly: ExternalStateExporter.WeeklyAggregate(
                tokens: opencodeWeeklyTokens,
                costUSD: opencodeWeeklyCost,
                costIsKnown: knownWeeklyCost(.opencode) != nil,
                activeSeconds: opencodeWeeklyActiveTime,
                weekStart: ledgerWeekStart,
                // The provider-level week is a LOWER BOUND until every
                // contributing read is exact. The totals come from the whole-week
                // read (`opencodeWeek`) when it exists and from the rows' own
                // splits otherwise, so BOTH authorities are passed: the rows'
                // flags, plus the whole-week read's own (s127). Any inexact
                // contributor makes `weekly.opencode` go out as `null` rather
                // than a confident number.
                contributorWeeksAreExact: scannedOpenCodeSessions.map(\.hasAuthoritativeWeeklyTelemetry)
                    + (opencodeWeek.map { [$0.isExact] } ?? [])
            ),
            // Plan 6 — capacity observations travel as CAPACITY, alongside
            // (never inside) the execution-usage aggregates above. Only an
            // active lane contributes, and neither the GLM nor the Kimi
            // correlator ever reaches this export.
            capacityObservations: [glmCapacityPublishedObservation, kimiCapacityPublishedObservation].compactMap { $0 },
            // Local reading only; a balance adopted from the peer is display-only.
            deepSeekBalance: DeepSeekBalanceCoordinator.latestLocalObservation,
            openRouterBalance: OpenRouterAccountCoordinator.latestLocalCredits,
            nousUsageWindow: NousPortalAccountCoordinator.shared.usageWindow
        )
    }

    private func evictSessionCaches(sessionId: String) {
        parserStates.removeValue(forKey: sessionId)
        codexParserStates.removeValue(forKey: sessionId)
        cacheHistory.removeValue(forKey: sessionId)
        contextHistory.removeValue(forKey: sessionId)
        previousGoalActive.removeValue(forKey: sessionId)
        previousTaskListDone.removeValue(forKey: sessionId)
        lastAccomplishedAt.removeValue(forKey: sessionId)
        jsonlEntrypointCache.removeValue(forKey: sessionId)
        jsonlEntrypointLastScannedSize.removeValue(forKey: sessionId)
        ClaudeTaskListReader.evict(sessionId: sessionId)
        evictSubagentCaches(sessionId: sessionId)
    }
}

/// Enrich freshly scanned roots before their publication gate. The native UI
/// and local state export consume the same rows; fast scans do no T3 I/O.
@MainActor
enum T3LocalSessionNaming {
    /// Everything else T3 may know a row's thread by: the session's other
    /// native ids (#206), then the rollouts grouped under a Codex root
    /// (`codex-session` children, #140).
    static func otherIDs(_ root: ClaudeSession) -> [String] {
        root.alsoKnownAs + root.subagents.filter { $0.subagentType == "codex-session" }.map(\.id)
    }

    /// The ids of each run the row stands for: its own, and every live
    /// session folded into it.
    static func runs(_ root: ClaudeSession) -> [[String]] {
        [[root.id] + root.alsoKnownAs] + root.subagents
            .filter { ($0.subagentType == "codex-session" || $0.subagentType == "process") && !$0.didComplete }
            .map { [$0.id] }
    }

    /// #206: each session's T3 conversation, before sessions that share a
    /// folder are grouped. Nothing is read while none do.
    static func conversations(of sessions: [ClaudeSession], titles: T3ThreadTitles) async -> [String: String] {
        guard let provider = sessions.first?.provider.rawValue,
              Set(sessions.map(\.cwd)).count < sessions.count else { return [:] }
        let ids = Dictionary(sessions.map { ($0.id, [$0.id] + $0.alsoKnownAs) }, uniquingKeysWith: { first, _ in first })
        return await Task.detached(priority: .utility) {
            titles.conversations(provider: provider, sessions: ids)
        }.value
    }

    static func applying(to roots: [ClaudeSession], titles: T3ThreadTitles) async -> [ClaudeSession] {
        let keys = Set(roots.flatMap { root in
            (otherIDs(root) + runs(root).joined()).compactMap {
                T3ThreadTitles.SessionKey(provider: root.provider.rawValue, sessionID: $0)
            }
        })
        guard !keys.isEmpty else { return roots }
        let folders = Set(roots.map(\.cwd))
        // The repository is the one Usage names (`UsageProjectResolver`, which
        // keeps its answers), read off the main thread with the titles.
        let (snapshot, projects) = await Task.detached(priority: .utility) {
            (titles.snapshot(for: keys), folders.reduce(into: [String: String]()) {
                $0[$1] = UsageProjectResolver.shared.projectID(forWorkingDirectory: $1)
            })
        }.value
        return roots.map { root in
            var named = root
            named.t3Title = snapshot.title(provider: root.provider.rawValue, sessionID: root.id,
                                           groupedSessionIDs: otherIDs(root))
            named.project = projects[root.cwd]
            named.isSettledInT3 = snapshot.isSettled(provider: root.provider.rawValue, runs: runs(root))
            named.hidesProviderTitle = root.provider == .opencode && (root.hidesProviderTitle
                || snapshot.hidesProviderTitle(provider: root.provider.rawValue, sessionID: root.id))
            return named
        }
    }
}

private extension ClaudeSession {
    var recentEventSnapshot: RecentSessionEventStore.SessionSnapshot {
        // Sticky-active: a branch is "not done" while main works, child agents
        // work, OR a goal is pending — so no premature "freed" event fires.
        // `hasActiveWork` is the shared turn-or-agents predicate (single source
        // of truth with the Active Tasks panel + completion notifications); the
        // goal stickiness is Recent-Events-only, added on top here.
        let stickyActive = hasActiveWork || goalActive
        return RecentSessionEventStore.SessionSnapshot(
            id: id,
            provider: provider.rawValue,
            displayName: displayName,
            logicalKey: cwd,
            isActive: stickyActive,
            // "Finished at" = the last REAL transcript turn, not the file mtime.
            // A still-open idle CLI rewrites untimestamped meta lines (and the
            // statusline hook touches the rate-limit file) hours after work ends,
            // bumping the mtime; using it dragged a long-idle branch's reported
            // finish forward to the touch time (the vector_09 "finished 08:08"
            // when it really stopped at 22:42 bug). `lastEntryDate` only advances
            // on timestamped entries, so it tracks the true end of work. Final
            // fallback is `startedAt` (session start), NOT the file mtime: with no
            // known real turn the mtime could itself be a phantom meta touch.
            availableSince: stickyActive || !hasAuthoritativeAvailabilityTimestamp ? nil : (lastEntryDate ?? endedAt),
            permitsAvailabilityEvent: hasAuthoritativeAvailabilityTimestamp
        )
    }
}
