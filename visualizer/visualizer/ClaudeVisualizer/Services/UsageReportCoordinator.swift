import Foundation
import ClaudeVisualizerCore

/// The live usage-report lane: the app-owned coordinator that turns the usage
/// ledger into the typed read models the dashboard's "Usage reports" section
/// renders, and publishes the versioned, privacy-reduced dashboard payload
/// (`usage-summary.json`) on startup.
///
/// Ownership and lifetime, deliberately mirror-imaging `SessionScanner`:
/// `ClaudeVisualizerApp` owns exactly one instance alongside the scanner,
/// injects it into `DetailWindowView`, and neither the menu-bar popover nor
/// anything else constructs one. It is `@Observable` so SwiftUI tracks the
/// published state directly — no `@State` mirror, no render-loop polling.
///
/// What it guarantees:
///  - Reports are READ-ONLY over the ledger: every open goes through
///    `UsageLedgerStore.openReadOnly(path:)`, which creates no database, no WAL
///    or SHM sidecar, performs no migration and writes nothing. Absence is a
///    typed failure, never a zero total.
///  - The read runs OFF-MAIN: the `@MainActor` loop must never block on SQLite.
///    The work happens in a detached task wrapped in a cancellation handler, and
///    a generation check decides what may publish — a request superseded by a
///    newer one can never land stale state over fresh state.
///  - Failures are typed (`UsageReportLaneFailure`), stated in the UI, and
///    never papered over with invented numbers.
@Observable
@MainActor
final class UsageReportCoordinator {
    // MARK: - Presented state

    /// The read model for the selected period, `nil` until one is loaded or
    /// when the period has nothing to report.
    private(set) var model: UsageReportReadModel?
    /// Off-main presentation work, published atomically with its model.
    private(set) var presentation: UsageReportPresentationSnapshot?
    /// True while a read for the SELECTED period is in flight.
    private(set) var isLoading = false
    private(set) var isEnriching = false
    /// The typed failure of the last selected-period read, if it failed.
    private(set) var failure: UsageReportLaneFailure?
    /// The digest of the last published dashboard payload, for diagnostics.
    private(set) var lastPublishedDigest: String?
    /// s127 — cross-dimension detail for the selected period (billing split,
    /// models inside each row, a session's profile/tool, what the unclassified
    /// bucket holds). `nil` when it could not be read: the section then shows
    /// the report without it rather than failing.
    private(set) var details: UsageReportDetails?
    /// s127 — the previous period's headline, for the "vs last week" row.
    private(set) var previousSummary: UsageReportDashboard.Summary?
    /// s127 — human labels for the session pseudonyms this report carries,
    /// resolved from what the provider scans know about live sessions.
    private(set) var sessionLabels: [String: UsageReportDashboard.SessionLabel] = [:]
    /// s127 — machine names for the report's machine keys.
    private(set) var machineLabels: [String: String] = [:]
    /// s127 — names of the machines imported from another Mac's dropped
    /// folder, by machine key (for the report's coverage note).
    private(set) var importedMachineNames: [String: String] = [:]

    // MARK: - Wiring

    /// The live ledger path, expanded in the app layer exactly once — the same
    static var liveLedgerPath: String {
        let relative = UsageLedgerStore.reservedLivePath
        let suffix = relative.hasPrefix("~/") ? String(relative.dropFirst(2)) : relative
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(suffix)
            .path
    }

    /// Every measurement source a report may read. The ledger refuses an
    /// implicit source set, so a lane that starts writing facts must be named
    /// here before its numbers can reach a report — a new lane is never
    static let measurementSources: [String] =
        HermesLedgerMeasurementSource.all
        + OpenCodeLedgerMeasurementSource.all
        + CLILedgerMeasurementSource.all
        + MachineHistoryMeasurementSource.all
        + UsageLedgerLegacyLane.allCases.map(\.measurementSource)
        // Issue #5: Antigravity calls, this Mac's own and another machine's.
        + AntigravityRoots.measurementSources

    /// The ledger's machine key for THIS Mac — the same stable digest the
    /// ledger lanes register (s127: of the hardware platform UUID, never the
    /// network host name, which macOS changes with the network) — so the
    /// report can name it instead of a hash.
    nonisolated static let localLedgerMachineID: String =
        UsageLedgerMachineIdentity.stableMachineID(hostNameFallback: ProcessInfo.processInfo.hostName)

    /// The scope every live report is read under: THIS installation's local
    /// scope, computed from the same token Core mints for the scheduled lane
    /// (the stable machine id digested, never stored raw), so a changed host
    /// name no longer mints a new scope. A schedule stored under an older
    /// host-name scope is migrated on load (`UsageReportScopeMigration`).
    /// `nonisolated` because the off-main read tasks consult it.
    nonisolated static let localReportScope: UsageReportScope =
        .local(installation: UsageReportScopeToken.token(from: "installation:" + localLedgerMachineID))

    /// This Mac's user-facing name ("Studio Mac"), read once, the same way the
    /// state export names it. nil falls back to "This Mac".
    nonisolated static let localMachineName: String? = {
        if let name = Host.current().localizedName, !name.isEmpty { return name }
        return nil
    }()

    private let ledgerPath: String
    private let reportSessionMetadata: UsageSessionMetadata
    private let exportService: UsageReportExportService
    /// The minimum interval between ledger-ingestion refresh triggers. A scan
    /// burst fans out one event per generation; this collapses them so the
    /// off-main read and the payload write run at most once per cooldown.
    /// Busy agents add facts every round, so the live week/month/day reports
    /// were re-aggregated over the whole ledger every 30 s: about half of
    /// Visualizer's idle CPU (1.5.10). Usage reports are not a live view;
    /// two minutes is fresh enough. Live rows and limits are unaffected.
    static let refreshCooldown: TimeInterval = 120
    /// Monotonic request generation: every read bumps it, and only the read
    /// that still owns the latest generation may publish state.
    private var readGeneration: UInt64 = 0
    /// Closed periods can reuse the expensive detail reads while their ledger
    /// revision vector is unchanged. A live period is always read afresh.
    private var closedPeriodReads: [ClosedPeriodKey: CachedReads] = [:]
    private var closedPeriodOrder: [ClosedPeriodKey] = []
    private static let closedPeriodCacheLimit = 8
    private struct ClosedPeriodKey: Hashable {
        let period: UsageReportPeriod
        let scope: String
    }
    private struct CachedReads: Sendable {
        let revisionVector: [String: String]
        /// #177 C2: the read's complete dependency key (`detailReuseKey`);
        /// a cached drill-down is reused only for an equal non-nil key.
        let reuseKey: String?
        let details: UsageReportDetails
    }
    /// Performance pass (round 4): the background publication re-read every
    /// startup period every 30 s — ~0.9 s of CPU per pass on a real ledger —
    /// and first tried 25 drill-down rows, which no longer fit the 2 MiB bound,
    /// so it read everything TWICE. A completed period is now reused while its
    /// ledger fingerprint is unchanged, and the row cap that fit last is tried
    /// first (the larger caps are re-tried every `capRecheckInterval`).
    private var publishedCompletedReads: [String: (fingerprint: String, model: UsageReportReadModel)] = [:]
    private var publishedCapIndex = 0
    private struct PublicationInputs: Equatable, Sendable {
        let revision: String
        let settings: Data
        let labels: [UsageReportDashboard.SessionDirectoryEntry]
        let hour: Date
        let periods: [UsageReportPeriod]
        let sources: [String]
        let scope: UsageReportScope
        let labelLocale: String
        let labelTimeZone: String
        /// #241: the summary names its machines, so a rename republishes it.
        var firstMachineName: String?
        var importedMachines = UsageLedgerMachineImport.ImportedMachines()
    }
    private var publishedInputs: PublicationInputs?

    nonisolated private static func publicationInputs(path: String, metadata: UsageSessionMetadata, now: Date) -> PublicationInputs? {
        guard let store = try? UsageLedgerStore.openReadOnly(path: path) else { return nil }
        defer { store.close() }
        guard let revision = try? store.publicationContentRevision(),
              let settings = try? UsageReportLedgerSource.publicationSettings() else { return nil }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = AccountingCalendar.timeZone
        guard let hour = calendar.dateInterval(of: .hour, for: now)?.start else { return nil }
        return PublicationInputs(revision: revision, settings: settings, labels: metadata.directory(),
                                 hour: hour, periods: UsageReportsPresentation.startupPeriods(now: now),
                                 sources: measurementSources, scope: localReportScope,
                                 labelLocale: Locale.current.identifier, labelTimeZone: TimeZone.current.identifier,
                                 firstMachineName: FirstMachineName.shared.current,
                                 importedMachines: (try? UsageLedgerMachineImport.importedMachines(store: store)) ?? .init())
    }
    /// The last full row-cap probe (independent of content reuse).
    private var publishedCapCheckedAt: Date?
    static let capRecheckInterval: TimeInterval = 30 * 60
    /// Whether a publication attempt has already happened in this process (it
    /// may FAIL — the bounded refresh below is what retries after ingestion).
    private var attemptedStartupPublication = false
    /// Monotonic publication generation: every refresh attempt bumps it, and
    /// only the attempt that still owns the latest may write state or payload.
    private var publicationGeneration: UInt64 = 0
    /// The wall-clock instant of the last refresh TRIGGER (not completion), used
    /// to coalesce a storm of ingestion events into bounded refreshes.
    private var lastRefreshRequestAt: Date?
    /// The typed failure of the last publication attempt, if it failed. This is
    /// diagnostics, not UI state: it exists so a silent give-up is impossible.
    private(set) var lastPublicationFailure: UsageReportPublicationFailure?
    /// Whether a bounded refresh is currently in flight.
    private(set) var isRefreshingPublication = false

    /// - Parameters:
    ///   - ledgerPath: override for tests. Default is the live ledger.
    ///   - exportService: override for tests. Default resolves the live roots.
    @ObservationIgnored private var projectsObserver: NSObjectProtocol?
    @ObservationIgnored private var selfHostedObserver: NSObjectProtocol?
    @ObservationIgnored private var firstMachineObserver: NSObjectProtocol?
    /// #138: what the report on screen was named from, so a rename of the
    /// first machine re-labels it without a read (`firstMachineNameDidChange`).
    @ObservationIgnored private var presentedEnrichment: Enrichment?

    init(ledgerPath: String? = nil, exportService: UsageReportExportService? = nil) {
        self.ledgerPath = ledgerPath ?? Self.liveLedgerPath
        // An explicit ledger override is a test/copy boundary: title lookups
        // must not escape it into the installed app's real tool homes.
        self.reportSessionMetadata = ledgerPath.map {
            UsageSessionMetadata(home: URL(fileURLWithPath: $0).deletingLastPathComponent(), minimumInterval: 0)
        } ?? .shared
        self.exportService = exportService ?? UsageReportExportService()
        // #177 C2: a settings change re-checks every period but evicts none:
        // each cached read carries a complete scoped key, so only a period
        // whose own inputs changed is read again.
        selfHostedObserver = NotificationCenter.default.addObserver(forName: SelfHostedModels.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lastRefreshRequestAt = nil
                self.noteLedgerIngested()
            }
        }
        projectsObserver = NotificationCenter.default.addObserver(forName: UsageProjectAssignments.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lastRefreshRequestAt = nil
                self.noteLedgerIngested()
            }
        }
        // #138: a rename re-labels the open report. #241: the web payload
        // this lane publishes names its machines too, so it is published
        // again (its reads are reused; only the names change).
        firstMachineObserver = NotificationCenter.default.addObserver(forName: FirstMachineName.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.firstMachineNameDidChange()
                self?.republishForMachineNames()
            }
        }
    }

    // MARK: - Startup publication and bounded refresh

    /// Publishes the bounded current/near-history `usage-summary.json`, at app
    /// startup — not when the DetailWindow is opened. The payload covers the
    /// live week, month and day plus their immediate predecessors (Core's
    /// `UsageReportsPresentation.startupPeriods`), so the dashboard's
    /// `/api/usage` route has real, versioned data without anyone opening the
    /// dashboard window.
    ///
    /// The one-shot contract this replaces silently gave up when the ledger was
    /// absent before the first ingestion — the common case on a fresh machine —
    /// and never wrote a payload for the rest of the process. Now a missing
    /// ledger is a STATED failure (`lastPublicationFailure`) and the lane stays
    /// eligible for the bounded refresh: the scan loop calls
    /// `noteLedgerIngested()` after a successful commit, and the first events
    /// are coalesced into one refresh after `refreshCooldown`.
    ///
    /// The ledger is read off-main; the write goes through the export service's
    /// bound-checked atomic publisher. Web publication is fully independent of
    /// opening the DetailWindow.
    func publishStartupSummary(now: Date = Date()) {
        guard !attemptedStartupPublication else { return }
        attemptedStartupPublication = true
        attemptPublication(reason: .startup, now: now)
    }

    /// The scan loop's hook: the Hermes/OpenCode ledger round committed at
    /// least one receipt (or registered the installation), so the ledger now
    /// EXISTS or has NEW facts — exactly the two conditions a failed startup
    /// publication was waiting for. Coalesced by the minimum interval below so
    /// a burst of scan generations cannot hammer SQLite or the payload write.
    func noteLedgerIngested(now: Date = Date()) {
        attemptPublication(reason: .ledgerIngested, now: now)
    }

    /// Why one publication attempt exists. Diagnostics only.
    enum PublicationTrigger: String, Equatable, Sendable {
        case startup
        case ledgerIngested
    }

    /// #241: a machine name changed. The summary is published again once a
    /// first publication has been attempted; before that, startup names it.
    private func republishForMachineNames() {
        guard lastRefreshRequestAt != nil else { return }
        lastRefreshRequestAt = nil
        attemptPublication(reason: .ledgerIngested, now: Date())
    }

    /// The shared attempt path for startup and refresh. The generation guard
    /// decides what may land: a superseded attempt can never write stale state
    /// or an older payload over a newer one.
    private func attemptPublication(reason: PublicationTrigger, now: Date) {
        // Coalescing/minimum interval: refresh triggers inside the cooldown are
        // dropped unless none has ever succeeded. Startup itself is never
        // coalesced away — it is the attempt the cooldown exists to protect.
        if reason == .ledgerIngested, let lastRefreshRequestAt,
           now.timeIntervalSince(lastRefreshRequestAt) < Self.refreshCooldown {
            return
        }
        lastRefreshRequestAt = now
        publicationGeneration &+= 1
        let generation = publicationGeneration
        let periods = UsageReportsPresentation.startupPeriods(now: now)
        guard !periods.isEmpty else { return }
        isRefreshingPublication = true
        lastPublicationFailure = nil
        let ledgerPath = ledgerPath
        let sessionMetadata = reportSessionMetadata
        let measurementSources = Self.measurementSources
        let nowDate = now
        // Off-main SQLite; nothing here can publish after a superseding call
        // because every write is gated on owning the latest generation.
        let exportService = exportService
        let reuse = publishedCompletedReads
        let previousInputs = publishedInputs
        let recheckCaps = publishedCapCheckedAt.map { now.timeIntervalSince($0) >= Self.capRecheckInterval } ?? true
        let firstCap = recheckCaps ? 0 : publishedCapIndex
        Task.detached(priority: .utility) { [weak self] in
            // Guard the work itself: a superseded attempt's read is abandoned
            // before it even opens the ledger.
            guard await self?.ownsPublicationGeneration(generation) == true else { return }
            // A durable transaction-coupled revision, actual preferences/labels,
            // scope and accounting hour authorize whole-publication admission.
            // Old/unverified ledgers have no key and always rebuild. Cap probes
            // are capacity policy, not permission to rewrite unchanged content.
            let inputs = Self.publicationInputs(path: ledgerPath, metadata: sessionMetadata, now: nowDate)
            // A whole-file restore/coverage repair starts another incarnation.
            // Its scoped day revisions may repeat, so old period caches cannot
            // cross that boundary; unverified ledgers get no reuse at all.
            let sameIncarnation = inputs != nil && previousInputs != nil
                && inputs?.revision.split(separator: ":").dropLast() == previousInputs?.revision.split(separator: ":").dropLast()
            let completedReuse = sameIncarnation ? reuse : [:]
            if let inputs, inputs == previousInputs,
               FileManager.default.fileExists(atPath: exportService.dashboardSourceURL.path) {
                await self?.finishPublication(generation: generation)
                return
            }
            // s128: the payload has a hard 2 MiB bound (the web service refuses
            // more), and since the Claude Code / Codex lanes joined the ledger
            // 500 drill-down rows per section made it ~14 MB — every publish was
            // refused and the web "Usage reports" section froze on old data.
            // Rows are capped per section and the cap tightens until the payload
            // fits; each drill-down level prints the labelled remainder, so the
            // rows left out stay counted, never dropped.
            var completedReads: [String: (fingerprint: String, model: UsageReportReadModel)] = [:]
            for (index, maximumRows) in Self.publishedRowCaps.enumerated() where index >= firstCap {
            var models: [UsageReportReadModel] = []
            var readFailure: UsageReportPublicationFailure?
            for period in periods {
                // A completed period whose read inputs did not change since
                // the last publication reuses that read (same rows cap). #177
                // C2: the key is the period's own day/week revisions and
                // settings (`completedPeriodKey`), never attribution stamps;
                // the reused read takes the current session titles again.
                let cacheKey = "\(period.grain.rawValue):\(period.key):\(maximumRows)"
                var source = UsageReportLedgerSource(
                    ledgerPath: ledgerPath,
                    measurementSources: measurementSources,
                    // The default selection queries the separately labelled
                    // unknown bucket; the assembler never sums it into a scope
                    // total, so publishing it here can never inflate one.
                    billing: UsageBillingSelection(scope: .both, includesUnknownBucket: true),
                    maximumRows: maximumRows
                )
                source.sessionMetadata = sessionMetadata
                let fingerprint = period.status(now: nowDate) == .completed
                    ? UsageReportLedgerSource.periodFingerprint(ledgerPath: ledgerPath, period: period, measurementSources: measurementSources) : nil
                if inputs != nil, let fingerprint, let cached = completedReuse[cacheKey] ?? completedReads[cacheKey],
                   cached.fingerprint == fingerprint {
                    completedReads[cacheKey] = cached
                    if cached.model.overall.factCount > 0 || cached.model.unknownBucket.factCount > 0 {
                        models.append(source.refreshingSessionLabels(cached.model))
                    }
                    continue
                }
                do {
                    let model = try source.readModel(
                        scope: Self.localReportScope,
                        period: period,
                        now: nowDate
                    )
                    // Cache under the key from the model's own SQLite snapshot,
                    // never the earlier probe if a writer ran between them.
                    if let key = model.detailReuseKey { completedReads[cacheKey] = (key, model) }
                    // An empty period is skipped, matching the scheduled lane's
                    // own `refusedEmpty` semantics: the payload never carries a
                    // zeroed period dressed up as data.
                    if model.overall.factCount > 0 || model.unknownBucket.factCount > 0 {
                        models.append(model)
                    }
                } catch let error as UsageReportSourceError {
                    // The FIRST period that cannot be read states why and stops:
                    // a missing ledger means every period would fail the same
                    // way, and no file may be fabricated to fill its place.
                    if readFailure == nil { readFailure = UsageReportPublicationFailure(error, trigger: reason) }
                    break
                } catch {
                    if readFailure == nil {
                        readFailure = UsageReportPublicationFailure(
                            .reportSourceUnavailable("ledger_unavailable"), trigger: reason
                        )
                    }
                    break
                }
            }
            guard await self?.ownsPublicationGeneration(generation) == true else { return }
            if let readFailure {
                await self?.recordPublicationFailure(readFailure, generation: generation)
                return
            }
            guard !models.isEmpty else {
                // Every period read fine but none has facts yet: a real state
                // (a ledger that exists and is empty), not a failure — nothing
                // is published and nothing is fabricated.
                await self?.finishPublication(generation: generation)
                return
            }
            do {
                // Never attach a pre-read key to six independent snapshots if a
                // writer/settings/label change occurred during their assembly.
                let after = Self.publicationInputs(path: ledgerPath, metadata: sessionMetadata, now: nowDate)
                let stableInputs = inputs != nil && inputs == after ? inputs : nil
                guard await self?.ownsPublicationGeneration(generation) == true else { return }
                // #241: machines go out under their names, never their
                // ledger keys. Named here, after any reused read, from the
                // names as they are now.
                let digest = try exportService.publishDashboardPayload(
                    periods: UsageReportMachineNames.namingSummaryPeriods(
                        models,
                        imported: after?.importedMachines ?? UsageLedgerMachineImport.importedMachines(ledgerPath: ledgerPath),
                        localMachineID: Self.localLedgerMachineID,
                        firstMachineName: after.map(\.firstMachineName) ?? FirstMachineName.shared.current),
                    generatedAt: nowDate
                )
                let reads = completedReads.filter { $0.key.hasSuffix(":\(maximumRows)") }
                await MainActor.run { [weak self] in
                    guard let self, self.ownsCurrentPublicationGeneration(generation) else { return }
                    self.publishedInputs = stableInputs
                    self.publishedCompletedReads = reads
                    self.publishedCapIndex = index
                    if recheckCaps { self.publishedCapCheckedAt = nowDate }
                }
                await self?.recordPublicationSuccess(digest: digest, generation: generation)
                return
            } catch UsageReportError.unboundedReport where index + 1 < Self.publishedRowCaps.count {
                continue
            } catch {
                // A bound-exceeded or un-writable payload is stated, not fatal:
                // the failure is typed and the next ingestion retries the lane.
                await self?.recordPublicationFailure(
                    UsageReportPublicationFailure(
                        reason: "payload_write_failed",
                        detail: String(describing: error),
                        trigger: reason
                    ),
                    generation: generation
                )
                return
            }
            }
        }
    }

    /// Drill-down rows per section in the web payload, tightest last (s128).
    nonisolated static let publishedRowCaps = [25, 12, 6, 3]

    private func ownsPublicationGeneration(_ generation: UInt64) async -> Bool {
        await MainActor.run { [weak self] in
            guard let self else { return false }
            return self.publicationGeneration == generation && !Task.isCancelled
        }
    }

    private func recordPublicationSuccess(digest: String, generation: UInt64) async {
        await MainActor.run { [weak self] in
            guard let self, self.ownsCurrentPublicationGeneration(generation) else { return }
            self.lastPublishedDigest = digest
            self.lastPublicationFailure = nil
            self.isRefreshingPublication = false
        }
    }

    private func recordPublicationFailure(_ failure: UsageReportPublicationFailure, generation: UInt64) async {
        await MainActor.run { [weak self] in
            guard let self, self.ownsCurrentPublicationGeneration(generation) else { return }
            self.lastPublicationFailure = failure
            self.isRefreshingPublication = false
        }
    }

    private func finishPublication(generation: UInt64) async {
        await MainActor.run { [weak self] in
            guard let self, self.ownsCurrentPublicationGeneration(generation) else { return }
            self.isRefreshingPublication = false
        }
    }

    private func ownsCurrentPublicationGeneration(_ generation: UInt64) -> Bool {
        publicationGeneration == generation && !Task.isCancelled
    }

    // MARK: - Selected-period reads

    /// Loads the read model for one period. Every change of period, grain or
    /// billing scope routes through here — the view never renders a model it
    /// computed itself, and never polls.
    ///
    /// `sessionDirectory` is what the provider scans know about live sessions;
    /// it is only used, off main, to name the session pseudonyms the report
    /// carries, and never leaves memory.
    func load(
        period: UsageReportPeriod,
        billing: UsageBillingSelection,
        sessionDirectory: [UsageReportDashboard.SessionDirectoryEntry] = []
    ) {
        readGeneration &+= 1
        let generation = readGeneration
        isLoading = true
        isEnriching = false
        failure = nil
        let ledgerPath = ledgerPath
        let sessionMetadata = reportSessionMetadata
        let measurementSources = Self.measurementSources
        let now = Date()
        // #138: the name at the start; `publish` re-checks it on main, so a
        // rename during the read never lands the old name.
        let firstMachineName = FirstMachineName.shared.current
        Task.detached(priority: .utility) { [weak self] in
            // Guard the work itself: a superseded generation's read is
            // abandoned before it even opens the ledger.
            guard await self?.ownsGeneration(generation) == true else { return }
            var source = UsageReportLedgerSource(
                ledgerPath: ledgerPath,
                measurementSources: measurementSources,
                billing: billing
            )
            source.sessionMetadata = sessionMetadata
            do {
                let model = try source.readModel(
                    scope: Self.localReportScope,
                    period: period,
                    now: now
                )
                let enrichment = Self.enrichment(
                    model: model,
                    directory: sessionDirectory,
                    importedMachines: UsageLedgerMachineImport.ImportedMachines(),
                    firstMachineName: firstMachineName
                )
                let basePresentation = Self.presentation(
                    model: model, details: nil, previousSummary: nil, enrichment: enrichment
                )
                await self?.publish(
                    model: model,
                    presentation: basePresentation,
                    details: nil,
                    previousSummary: nil,
                    enrichment: enrichment,
                    isEnriching: true,
                    generation: generation
                )
                guard await self?.ownsGeneration(generation) == true else { return }
                let cached = await self?.cachedReads(for: model, scope: billing.scope)
                // Enrichments are independent: the base period is already
                // visible, and either read may fail without hiding it.
                let detailSource = UsageReportDetailSource(
                    ledgerPath: ledgerPath, measurementSources: measurementSources
                )
                let details = cached?.details ?? (try? detailSource.read(
                    period: period, scope: billing.scope, includeBreakdowns: true
                ))
                // #138 (PR #219 round 2): the stored labels AND the
                // connection markers, in one ledger read: which machine is
                // the first one comes from its import, never its label.
                let imported = UsageLedgerMachineImport.importedMachines(ledgerPath: ledgerPath)
                let detailedEnrichment = Self.enrichment(
                    model: model, directory: sessionDirectory, importedMachines: imported,
                    firstMachineName: firstMachineName
                )
                let detailedPresentation = Self.presentation(
                    model: model, details: details, previousSummary: nil, enrichment: detailedEnrichment
                )
                await self?.publish(
                    model: model, presentation: detailedPresentation, details: details,
                    previousSummary: nil, enrichment: detailedEnrichment,
                    isEnriching: true, generation: generation
                )
                guard await self?.ownsGeneration(generation) == true else { return }
                // This result depends on a DIFFERENT period. The selected
                // period's exact key cannot authorize its comparison. Read the
                // small headline independently (also fail closed on read error).
                let previousSummary = period.previous
                    .flatMap { try? detailSource.read(period: $0, scope: billing.scope, includeBreakdowns: false) }
                    .map { UsageReportDashboard.summary(details: $0, scope: billing.scope) }
                if let details, cached == nil, let key = model.detailReuseKey,
                   key == UsageReportLedgerSource.periodFingerprint(ledgerPath: ledgerPath, period: period, measurementSources: measurementSources) {
                    await self?.storeClosedPeriodReads(
                        CachedReads(revisionVector: model.revisionVector, reuseKey: model.detailReuseKey, details: details),
                        period: period, scope: billing.scope, generation: generation
                    )
                }
                let completePresentation = Self.presentation(
                    model: model, details: details, previousSummary: previousSummary,
                    enrichment: detailedEnrichment
                )
                await self?.publish(
                    model: model, presentation: completePresentation, details: details,
                    previousSummary: previousSummary, enrichment: detailedEnrichment,
                    isEnriching: false, generation: generation
                )
            } catch let error as UsageReportSourceError {
                await self?.publish(
                    failure: UsageReportLaneFailure(error),
                    generation: generation
                )
            } catch {
                await self?.publish(
                    failure: UsageReportLaneFailure(.reportSourceUnavailable("ledger_unavailable")),
                    generation: generation
                )
            }
        }
    }

    private func ownsGeneration(_ generation: UInt64) async -> Bool {
        await MainActor.run { [weak self] in
            guard let self else { return false }
            return self.readGeneration == generation && !Task.isCancelled
        }
    }

    private func cachedReads(for model: UsageReportReadModel, scope: UsageBillingScope) -> CachedReads? {
        guard model.periodStatus == .completed else { return nil }
        let key = ClosedPeriodKey(period: model.period, scope: scope.rawValue)
        // #177 C2: fail closed. No exact dependency key (inexact or
        // unexplained discovery) means no reuse; an equal key covers the
        // period's facts, prices, epoch, mappings and settings.
        guard let reuseKey = model.detailReuseKey,
              let cached = closedPeriodReads[key], cached.reuseKey == reuseKey,
              cached.revisionVector == model.revisionVector else { return nil }
        return cached
    }

    private func storeClosedPeriodReads(
        _ reads: CachedReads, period: UsageReportPeriod,
        scope: UsageBillingScope, generation: UInt64
    ) {
        guard ownsCurrentGeneration(generation), period.status(now: Date()) == .completed else { return }
        let key = ClosedPeriodKey(period: period, scope: scope.rawValue)
        closedPeriodReads[key] = reads
        closedPeriodOrder.removeAll { $0 == key }
        closedPeriodOrder.append(key)
        if closedPeriodOrder.count > Self.closedPeriodCacheLimit {
            closedPeriodReads.removeValue(forKey: closedPeriodOrder.removeFirst())
        }
    }

    /// Session labels and machine names for one model, resolved off main.
    nonisolated struct Enrichment: Sendable {
        let sessionLabels: [String: UsageReportDashboard.SessionLabel]
        /// #138 (PR #219 rounds 1-2): the machine names, made from the read's
        /// machine keys, stored labels and connection markers plus the first
        /// machine's name, which is applied at display time (`renamed`).
        let machines: UsageReportMachineNames
        var machineLabels: [String: String] { machines.labels }
        /// Display names of the imported machines, for the coverage notes.
        var importedMachineNames: [String: String] { machines.displayNames }

        /// The same report for another first-machine name. No ledger read:
        /// only the text changes, the rows keep their stored keys.
        func renamed(_ name: String?) -> Enrichment {
            Enrichment(sessionLabels: sessionLabels, machines: machines.renamed(name))
        }
    }

    nonisolated static func enrichment(
        model: UsageReportReadModel,
        directory: [UsageReportDashboard.SessionDirectoryEntry],
        importedMachines: UsageLedgerMachineImport.ImportedMachines,
        firstMachineName: String? = nil
    ) -> Enrichment {
        let wanted = Set(
            model.sections
                .filter { $0.dimension.isIdentifierDimension }
                .flatMap(\.rows)
                .compactMap(\.key)
        )
        return Enrichment(
            sessionLabels: model.sessionLabels.merging(UsageReportDashboard.sessionLabels(directory: directory, wanted: wanted)) { _, live in live },
            machines: UsageReportMachineNames(
                machineKeys: UsageReportMachineNames.machineKeys(of: model),
                imported: importedMachines,
                localMachineID: localLedgerMachineID,
                localName: localMachineName,
                firstMachineName: firstMachineName
            )
        )
    }

    nonisolated static func presentation(
        model: UsageReportReadModel,
        details: UsageReportDetails?,
        previousSummary: UsageReportDashboard.Summary?,
        enrichment: Enrichment
    ) -> UsageReportPresentationSnapshot {
        UsageReportPresentationSnapshot(
            model: model, details: details, previousSummary: previousSummary,
            sessionLabels: enrichment.sessionLabels, machineLabels: enrichment.machineLabels,
            localMachineID: localLedgerMachineID
        )
    }

    private func publish(
        model: UsageReportReadModel,
        presentation: UsageReportPresentationSnapshot,
        details: UsageReportDetails?,
        previousSummary: UsageReportDashboard.Summary?,
        enrichment: Enrichment,
        isEnriching: Bool,
        generation: UInt64
    ) async {
        await MainActor.run { [weak self] in
            guard let self, self.ownsCurrentGeneration(generation) else { return }
            // #138: machine names are presentation, taken AFTER the read (and
            // any cached detail it reused): the first machine's name as it is
            // now, never as it was when the read started.
            var enrichment = enrichment
            var presentation = presentation
            let current = FirstMachineName.shared.current
            if !enrichment.machines.isNamed(for: current) {
                enrichment = enrichment.renamed(current)
                presentation = Self.presentation(model: model, details: details,
                                                 previousSummary: previousSummary, enrichment: enrichment)
            }
            self.model = model
            self.presentation = presentation
            self.details = details
            self.previousSummary = previousSummary
            self.sessionLabels = enrichment.sessionLabels
            self.machineLabels = enrichment.machineLabels
            self.importedMachineNames = enrichment.importedMachineNames
            self.presentedEnrichment = enrichment
            self.failure = nil
            self.isLoading = false
            self.isEnriching = isEnriching
        }
    }

    /// #138 (PR #219 round 1): the first machine was renamed (or its name
    /// became known or unknown). The report on screen takes the new name
    /// now, from what it already read: no ledger read, no reload, and the
    /// rows keep their stored keys, so a rename never merges or splits one.
    func firstMachineNameDidChange() {
        guard let model, let enrichment = presentedEnrichment else { return }
        let current = FirstMachineName.shared.current
        guard !enrichment.machines.isNamed(for: current) else { return }
        let renamed = enrichment.renamed(current)
        presentation = Self.presentation(model: model, details: details,
                                         previousSummary: previousSummary, enrichment: renamed)
        machineLabels = renamed.machineLabels
        importedMachineNames = renamed.importedMachineNames
        presentedEnrichment = renamed
    }

    private func publish(failure: UsageReportLaneFailure, generation: UInt64) async {
        await MainActor.run { [weak self] in
            guard let self, self.ownsCurrentGeneration(generation) else { return }
            self.model = nil
            self.presentation = nil
            self.details = nil
            self.previousSummary = nil
            self.presentedEnrichment = nil
            self.failure = failure
            self.isLoading = false
            self.isEnriching = false
        }
    }

    private func ownsCurrentGeneration(_ generation: UInt64) -> Bool {
        readGeneration == generation && !Task.isCancelled
    }
}

/// The typed failure a live report PUBLICATION can surface. This is
/// diagnostics for the web-publication lane specifically — distinct from the
/// view-facing `UsageReportLaneFailure` — so a failed startup/refresh attempt
/// is never swallowed: the reason, the trigger and the error detail are all
/// named, and the reason vocabulary is Core's `UsageReportSourceError` tokens.
// nonisolated: built and compared inside the detached ledger read.
nonisolated struct UsageReportPublicationFailure: Equatable {
    /// Core's failure token (`ledger_unavailable`, …) or `payload_write_failed`.
    let reason: String
    /// Optional underlying error detail (never a path, never a credential).
    let detail: String?
    /// What started the attempt that failed.
    let trigger: UsageReportCoordinator.PublicationTrigger

    init(reason: String, detail: String? = nil, trigger: UsageReportCoordinator.PublicationTrigger) {
        self.reason = reason
        self.detail = detail
        self.trigger = trigger
    }

    init(_ error: UsageReportSourceError, trigger: UsageReportCoordinator.PublicationTrigger) {
        switch error {
        case let .reportSourceUnavailable(reason):
            self.init(reason: reason, trigger: trigger)
        case .invalidScopeToken:
            self.init(reason: "report_unavailable", trigger: trigger)
        }
    }

    var displayText: String {
        switch reason {
        case "ledger_unavailable":
            return "The usage ledger is not available yet, so no dashboard payload was published. The next successful ingestion retries."
        default:
            return "The usage-summary publication failed (\(reason)); the next successful ingestion retries."
        }
    }
}

/// The typed failure a live report read can surface. Built from Core's
/// `UsageReportSourceError` so the reason is the SAME vocabulary the scheduled
/// lane refuses with — no parallel taxonomy.
struct UsageReportLaneFailure: Equatable {
    let reason: String

    init(_ error: UsageReportSourceError) {
        switch error {
        case let .reportSourceUnavailable(reason):
            self.reason = reason
        case .invalidScopeToken:
            self.reason = "report_unavailable"
        }
    }

    /// True when there is simply nothing to read yet (no ledger on this Mac),
    /// which the section shows as a quiet empty state rather than an error.
    var isNotYetAvailable: Bool { reason == "ledger_unavailable" }

    /// Human-facing one-liner for the dashboard section.
    var displayText: String {
        isNotYetAvailable ? "Usage data isn't available yet." : "Couldn't load this report."
    }

    /// The technical reason behind `displayText`, shown only as a tooltip.
    var detailText: String {
        switch reason {
        case "ledger_unavailable":
            return "The usage ledger does not exist on this Mac yet."
        case "no_measurement_sources_named":
            return "No measurement source is enabled for reports."
        default:
            return "Reason: \(reason)"
        }
    }
}
