import AppKit
import Foundation
import UserNotifications
import ClaudeVisualizerCore

/// The app's side of the local control channel (agent-cli lane).
///
/// `ControlServer` (Core) owns the socket and calls this router off the main
/// thread; the router hops to the main actor and hands each command to
/// `AppControlHost`, which answers it through the SAME objects the Settings
/// window uses — `DisplayPreferences`, `NotificationManager`,
/// `ExternalServicesController`, `PeerStateClient` and the read-only usage
/// query service — so a change made from the CLI is exactly the change the
/// matching switch makes, and the window shows it at once.
///
/// It answers every id in `VisualizerCommands.routedIDs` with the typed result
/// `VisualizerCLIResults.appResultType(for:)` names. Secrets that arrive here
/// (`peer key set`, `providers key set`) go straight to their Keychain owner
/// and are never logged, echoed or kept.
nonisolated final class AppControlRouter: ControlRouter {
    private let host: AppControlHost

    init(host: AppControlHost) {
        self.host = host
    }

    func handle(command: String, args: [String: Any]) async -> ControlReply {
        await handle(command: command, args: args, operation: ControlOperation())
    }

    func handle(command: String, args: [String: Any], operation: ControlOperation) async -> ControlReply {
        await host.handle(command: command, arguments: AppControlArguments(values: args), operation: operation)
    }
}

/// Decoded JSON arguments are plain Foundation values, read only on the main
/// actor once they arrive there.
nonisolated struct AppControlArguments: @unchecked Sendable {
    let values: [String: Any]
}

/// One read-only query, run off the main thread: the query service is
/// thread-safe.
nonisolated struct AppControlQueryJob: @unchecked Sendable {
    let service: ReadOnlyQueryService
    let request: ReadOnlyQueryRequest

    func run() -> ReadOnlyQueryResponse {
        service.handle(request, caller: .loopback())
    }
}

/// Weekly archive values as `history` reports them. Every conversion is
/// checked (finite, in range, exact), so an edited or damaged archive gives
/// null for that value instead of trapping, which would quit the app from a
/// read command.
nonisolated enum AppControlHistoryValues {
    /// A billion dollars: far above any real week, and far below the range
    /// where micro-dollar arithmetic could overflow.
    static let maximumCostUSD = 1_000_000_000.0
    /// Ten years of active time.
    static let maximumSeconds = 315_360_000.0

    /// Dollars as a decimal string ("12.35"), or nil.
    static func costUSD(_ dollars: Double) -> String? {
        guard dollars.isFinite, dollars >= 0, dollars <= maximumCostUSD,
              let micros = Int64(exactly: (dollars * 1_000_000).rounded()) else { return nil }
        return AppControlMoney.usd(micros: micros)
    }

    /// Whole seconds, or nil.
    static func seconds(_ interval: Double) -> Int? {
        guard interval.isFinite, interval >= 0, interval <= maximumSeconds else { return nil }
        return Int(exactly: interval.rounded(.down))
    }

    /// A count that cannot be negative, or nil.
    static func count(_ value: Int) -> Int? {
        value >= 0 ? value : nil
    }
}

@MainActor
final class AppControlHost {
    let scanner: SessionScanner
    let services: ExternalServicesController
    let peer: PeerStateClient
    /// The machines read besides `peer` (#94): Settings › Other machines.
    let peers: PeerConnections

    /// The last state export (the same bytes the web dashboard reads), kept
    /// as it is published.
    private(set) var latestExport: Data?
    /// What that export's caps left out (every session, every running
    /// agent), from the same notification; never on disk.
    private var latestTotals: SessionExportTotals?
    private var displayedRateLimits: [ReadOnlyCapacityState]?
    private var exportGeneration = 0
    private var exportObserver: NSObjectProtocol?

    /// Keep cursors and request limits across calls. Each usage query opens
    /// its own read-only ledger on the detached job.
    private var queryService: ReadOnlyQueryService?
    private var querySourcesStamp: QuerySourcesStamp?

    private struct QuerySourcesStamp: Equatable {
        let exportGeneration: Int
        let pricing: ReadOnlyPricingHealth?
    }

    static let notReadyMessage = "visualizer has not finished its first scan yet; try again in a few seconds."

    /// Why a published export could not be listed, in plain words; never
    /// "the first scan". The CLI's own projection (`AppControlSessions.rows`)
    /// refuses no export for its size, so a big fan-out is never the reason.
    static func unreadableExportMessage(_ data: Data) -> String {
        AppControlSessions.unreadableReason(export: data)
    }

    init(scanner: SessionScanner, services: ExternalServicesController, peer: PeerStateClient, peers: PeerConnections) {
        self.scanner = scanner
        self.services = services
        self.peer = peer
        self.peers = peers
        exportObserver = NotificationCenter.default.addObserver(
            forName: ExternalStateExporter.didPublish, object: nil, queue: .main
        ) { [weak self] note in
            guard let data = note.userInfo?["data"] as? Data else { return }
            let displayed = note.userInfo?["displayedRateLimits"] as? [ReadOnlyCapacityState]
            let totals = note.userInfo?[SessionExportTotals.userInfoKey] as? SessionExportTotals
            MainActor.assumeIsolated {
                guard let self else { return }
                // One publication: the export and its totals change together.
                if self.latestExport == nil { self.scanner.hasPublishedLocalSnapshot = true }
                self.latestExport = data
                self.latestTotals = totals
                self.displayedRateLimits = displayed
                self.exportGeneration &+= 1
            }
        }
    }

    // MARK: - Dispatch

    func handle(command: String, arguments: AppControlArguments, operation: ControlOperation) async -> ControlReply {
        // This must run AFTER the main-actor hop, immediately before dispatch.
        guard operation.beginDispatch() else { return .failure(ControlOperation.cancelled) }
        let args = arguments.values
        // The CLI asks for --yes before it sends a destructive command; the
        // app checks again, whoever sent it.
        if let refusal = AppControlGate.confirmationFailure(command: command, args: args) {
            return .failure(refusal)
        }
        switch command {
        case "status": return await status()
        case "sessions.list": return sessions(args)
        case "usage": return await query(command, args)
        case "series": return await query(command, args)
        case "pricing": return await query(command, args)
        case "reports.list": return await query(command, args)
        case "reports.show": return await query(command, args)
        case "limits": return limits()
        case "balances": return balances()
        case "history": return await history(args)
        case "peer.status": return peerStatus()
        case "access-log.list": return accessLog(args)
        case "access-log.clear": return clearAccessLog()
        case "blob-world.status": return blobWorldStatus()
        case "projects.group.create": return projectGroups(command, args)
        case "projects.group.rename": return projectGroups(command, args)
        case "projects.group.add": return projectGroups(command, args)
        case "projects.group.remove": return projectGroups(command, args)
        case "projects.group.delete": return projectGroups(command, args)
        case "projects.group.list": return projectGroups(command, args)
        case "profiles.list": return profileArchives(command, args)
        case "profiles.archive": return profileArchives(command, args)
        case "profiles.unarchive": return profileArchives(command, args)
        case "projects.list": return projects(command, args)
        case "projects.assign": return projects(command, args)
        case "projects.unassign": return projects(command, args)
        case "settings.list": return listSettings(args)
        case "settings.get": return getSetting(args)
        case "settings.set": return await setSetting(args)
        case "settings.reset": return await resetSettings(args)
        case "network.status": return networkStatus()
        case "dashboard.open": return openDashboard()
        case "peer.address": return await setPeerAddress(args)
        case "peer.key.set": return setPeerKey(args)
        case "peer.key.remove": return removePeerKey(args)
        case "peer.key.retry": return retrySavedKey(args)
        case "peer.machines.list": return peerMachines(command, args)
        case "peer.machines.add": return peerMachines(command, args)
        case "peer.machines.remove": return peerMachines(command, args)
        case "peer.machines.set": return peerMachines(command, args)
        case "display.reset": return displayReset(args)
        case "keys.list": return listKeys(args)
        case "keys.create": return createKey(args)
        case "keys.revoke": return revokeKey(args)
        case "keys.rename": return renameKey(args)
        case "providers.directory": return providerDirectory()
        case "providers.list": return listProviders()
        case "providers.key.set": return setProviderKey(args)
        case "providers.key.remove": return removeProviderKey(args)
        case "providers.refresh": return await refreshProviders(args)
        case "budgets.list": return listBudgets()
        case "budgets.set": return setBudget(args)
        case "budgets.remove": return removeBudget(args)
        case "names.list": return listNames()
        case "names.set": return setName(args)
        case "names.remove": return removeName(args)
        case "names.models.list": return listModelNames()
        case "names.models.set": return setModelName(args)
        case "names.models.remove": return removeModelName(args)
        case "backups.list": return listBackups()
        case "backups.create": return await createBackup()
        case "backups.import": return await importBackup(args)
        case "backups.restore": return restoreBackup(args)
        case "history.clear": return clearHistory()
        case "history.recheck": return await recheckHistory()
        case "app.quit": return quit()
        case "app.doctor": return await doctor()
        case "app.version": return .ok(VersionResult(app: appInfo()).json)
        case "cli.status", "cli.install", "cli.remove": return services.commandLineTool.reply(to: command)
        default: return .failure(AppControlGate.unknownCommand(command))
        }
    }

    // MARK: - Shared readings

    func appInfo() -> AppInfo {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        return AppInfo(version: version, build: build, bundleIdentifier: bundle.bundleIdentifier)
    }

    func liveSnapshot() -> ReadOnlyLiveSnapshot? {
        latestExport.flatMap { ReadOnlyLiveSnapshot(export: $0, displayedRateLimits: displayedRateLimits) }
    }

    func keyCounts() -> KeyCounts {
        KeyCounts(dashboard: services.validAccessKeyCount(for: .dashboard),
                  peer: services.validAccessKeyCount(for: .peer),
                  requireKeyOnThisMac: services.requireKeyOnThisMac)
    }

    /// The three listeners, as `network status` reports them.
    func listenerStatuses() -> [ListenerStatus] {
        let loopback = ["127.0.0.1", "::1"]
        let networks: [DashboardNetworkScope] = [.lan, .tailscale]
        return [
            ListenerStatus(name: "dashboard", enabled: services.dashboardEnabled, port: services.dashboardPort,
                           running: services.dashboardReachable,
                           loopbackAddresses: services.dashboardReachable ? loopback : [],
                           networks: networks.map { AppControlListeners.reach(services.dashboardNetworkStatus($0)) },
                           acceptedKeys: services.validAccessKeyCount(for: .dashboard),
                           failure: services.dashboardFailure ?? services.dashboardNetworkFailure),
            ListenerStatus(name: "otherMac", enabled: peer.enabled, port: PeerRules.appStatePort,
                           running: services.peerServingActive,
                           loopbackAddresses: services.peerServingActive ? loopback : [],
                           networks: networks.map { AppControlListeners.reach(services.peerNetworkStatus($0)) },
                           acceptedKeys: services.validAccessKeyCount(for: .peer),
                           failure: services.peerServingFailure ?? services.peerNetworkFailure),
            ListenerStatus(name: "blobWorld", enabled: services.blobWorldEnabled, port: services.blobWorldPort,
                           running: services.blobWorldReachable,
                           loopbackAddresses: services.blobWorldReachable ? ["127.0.0.1"] : [],
                           networks: [], acceptedKeys: nil, failure: services.blobWorldFailure),
        ]
    }

    // MARK: - status, sessions, limits, balances

    private func status() async -> ControlReply {
        var counts: SessionCounts?
        var reason: String?
        var note: String?
        if let data = latestExport {
            if let projected = AppControlSessions.rows(export: data, includeEnded: false, totals: latestTotals) {
                // Every session, also those the export's cap left out.
                counts = projected.counts
                note = projected.note
            } else {
                // The export exists but cannot be listed: say why. Status
                // still answers, partial, with every other part.
                reason = Self.unreadableExportMessage(data)
            }
        } else {
            reason = Self.notReadyMessage
        }
        let snapshot = liveSnapshot()
        let usage = await statusUsage()
        let result = StatusResult(
            app: appInfo(), sessions: counts, sessionsUnavailableReason: reason, sessionsNote: note,
            limits: snapshot.map(AppControlLiveRows.limits) ?? [],
            balances: balanceRows(snapshot),
            listeners: listenerStatuses(), keys: keyCounts(), usage: usage,
            alerts: overviewAlerts(), recentEvents: AppControlOverview.recentEvents(scanner.recentSessionEvents))
        return .ok(result.json, partial: result.isPartial)
    }

    /// The Overview's Alerts panel, from the very builder the dashboard and
    /// the compact risk chip use, so the three can never disagree.
    private func overviewAlerts() -> [OverviewAlert] {
        dashboardAlerts(for: scanner).map { alert in
            AppControlOverview.alert(critical: alert.isCritical, sessionName: alert.sessionName,
                                     provider: alert.provider, accountLevel: alert.accountLevel,
                                     message: alert.message)
        }
    }

    /// Today and the last seven days, from the same series the dashboard's
    /// usage chart reads.
    private func statusUsage() async -> StatusUsage {
        switch await queryReply("series", ["grain": "day", "last": "7"]) {
        case .ok(let result, _):
            guard let document = QueryDocumentResult(json: result)?.document else {
                return StatusUsage(today: nil, last7Days: nil, unavailableReason: "The usage answer could not be read.")
            }
            let summaries = AppControlQuery.usageSummaries(seriesDocument: document)
            return StatusUsage(today: summaries.today, last7Days: summaries.last7Days,
                               unavailableReason: summaries.today == nil ? "No usage history yet." : nil)
        case .failure(let failure):
            return StatusUsage(today: nil, last7Days: nil, unavailableReason: failure.message)
        }
    }

    private func sessions(_ args: [String: Any]) -> ControlReply {
        let includeEnded = AppControlArgs.flag(args, "all")
        guard let data = latestExport else {
            let empty = SessionsResult(observedAt: nil, counts: SessionCounts(working: 0, available: 0, total: 0),
                                       sessions: [], unavailableReason: Self.notReadyMessage)
            return .ok(empty.json, partial: true)
        }
        guard let projected = AppControlSessions.rows(export: data, includeEnded: includeEnded,
                                                      totals: latestTotals) else {
            // Waiting will not help here, so this is not the first-scan answer.
            return .failure(.unavailable("state_unavailable", Self.unreadableExportMessage(data)))
        }
        var rows = projected.rows
        // This Mac's counts cover every session, also those the export's cap
        // left out; the other Mac's rows add their own.
        var counts = projected.counts
        var reasons: [String] = []
        var peerNote: String?
        if AppControlArgs.includesOtherMachines(args) {
            if !peer.enabled {
                reasons.append("Other machines is off, so their sessions are not listed.")
            } else if peer.freshness != .live {
                reasons.append("The first machine is not answering right now, so its sessions are not listed.")
            } else if let state = peer.state {
                // Not `peer.visibleSessions`: that is the pane's display list,
                // capped for the screen. An answer about counts takes them all.
                let peerSessions = AppControlSessions.peerSessionsForCLI(state.sessions, includeEnded: includeEnded)
                let peerRows = AppControlSessions.peerRows(peerSessions, machine: peer.displayLabel,
                                                           includeEnded: includeEnded)
                rows += peerRows
                counts = AppControlSessions.counts(counts, adding: AppControlSessions.counts(peerRows))
                peerNote = AppControlSessions.peerCapNote(state.sessions)
            }
        }
        // A list shorter than its counts (the export's cap, or past the row
        // limit) is partial (exit 5) with a note, never unavailable.
        let listed = AppControlSessions.listed(rows, total: counts.total)
        let reason = reasons.isEmpty ? nil : reasons.joined(separator: " ")
        let note = [listed.note, peerNote].compactMap { $0 }.joined(separator: " ")
        let result = SessionsResult(observedAt: projected.observedAt, counts: counts,
                                    sessions: listed.rows, unavailableReason: reason,
                                    note: note.isEmpty ? nil : note)
        return .ok(result.json, partial: reason != nil || !note.isEmpty)
    }

    private func limits() -> ControlReply {
        guard let snapshot = liveSnapshot() else {
            return .failure(.unavailable("state_unavailable", Self.notReadyMessage))
        }
        return .ok(LimitsResult(limits: AppControlLiveRows.limits(snapshot)).json)
    }

    private func balances() -> ControlReply {
        guard let snapshot = liveSnapshot() else {
            return .failure(.unavailable("state_unavailable", Self.notReadyMessage))
        }
        return .ok(BalancesResult(balances: balanceRows(snapshot)).json)
    }

    /// DeepSeek and OpenRouter from the export; Nous Portal from its own
    /// coordinator, which the export does not carry.
    private func balanceRows(_ snapshot: ReadOnlyLiveSnapshot?) -> [BalanceRow] {
        var rows = snapshot.map(AppControlLiveRows.balances) ?? []
        if let nous = NousPortalAccountCoordinator.shared.balance {
            rows.append(BalanceRow(provider: "nous",
                                   amounts: [CLIAmount(currency: "USD", total: AppControlMoney.decimalText(nous.balance))],
                                   observedAt: nous.observedAt))
        }
        return rows
    }

    // MARK: - Read-only queries

    private func query(_ command: String, _ args: [String: Any]) async -> ControlReply {
        await queryReply(command, args)
    }

    func queryReply(_ command: String, _ args: [String: Any]) async -> ControlReply {
        let request: ReadOnlyQueryRequest
        switch AppControlQuery.request(for: command, args: args) {
        case .failure(let failure): return .failure(failure)
        case .success(let parsed): request = parsed
        }
        let job = AppControlQueryJob(service: preparedQueryService(), request: request)
        let response = await Task.detached(priority: .userInitiated) { job.run() }.value
        return AppControlQuery.reply(response)
    }

    private func preparedQueryService() -> ReadOnlyQueryService {
        let pricing = scanner.pricingHealth.snapshot.map { snapshot in
            ReadOnlyPricingHealth(
                checkedAtMs: Int64(snapshot.checkedAt.timeIntervalSince1970 * 1000),
                catalogSource: snapshot.catalogSource,
                catalogObservedAtMs: snapshot.catalogObservedAt.map { Int64($0.timeIntervalSince1970 * 1000) },
                flags: snapshot.flags)
        }
        let stamp = QuerySourcesStamp(exportGeneration: exportGeneration, pricing: pricing)
        let sources = ReadOnlyQueryService.Sources(
            reports: UsageReportArchive(root: UsageReportExportService.liveArchiveRoot),
            localCapacity: [], liveSnapshot: liveSnapshot(), localLedgerRevision: 0,
            pricingHealth: pricing, seriesMeasurementSources: UsageReportCoordinator.measurementSources)
        if let queryService {
            if querySourcesStamp != stamp {
                queryService.update(sources: sources)
                querySourcesStamp = stamp
            }
            return queryService
        }
        let service = ReadOnlyQueryService(sources: sources, liveLedgerPath: UsageReportCoordinator.liveLedgerPath)
        queryService = service
        querySourcesStamp = stamp
        return service
    }

    // MARK: - history

    /// Weekly totals per tool: this week from the live accumulators, earlier
    /// weeks from the weekly archives the dashboard's week browser reads.
    private func history(_ args: [String: Any]) async -> ControlReply {
        let weeks: Int
        switch AppControlArgs.count(args, "weeks", fallback: 8, maximum: 104) {
        case .failure(let failure): return .failure(failure)
        case .success(let value): weeks = value
        }
        let providers = ["claude", "codex", "hermes", "opencode"].compactMap(SessionProvider.init(rawValue:))
        var byWeek: [String: (start: Date, tools: [HistoryToolRow])] = [:]
        func add(_ snapshot: WeeklySnapshot, _ provider: SessionProvider) {
            // Archives are files on disk: a value that is not a sane number
            // becomes null rather than a trap that would quit the app.
            let row = HistoryToolRow(tool: provider.rawValue,
                                     tokens: AppControlHistoryValues.count(snapshot.totalTokens),
                                     costUSD: snapshot.knownTotalCost.flatMap { AppControlHistoryValues.costUSD($0) },
                                     sessions: AppControlHistoryValues.count(snapshot.totalSessionCount),
                                     activeSeconds: AppControlHistoryValues.seconds(snapshot.totalActiveTime))
                // #234: a saved week whose usage is unknown has no numbers.
                .applying(ledgerCheck: snapshot.ledgerCheck)
            var entry = byWeek[snapshot.weekId] ?? (snapshot.weekStart, [])
            entry.tools.append(row)
            byWeek[snapshot.weekId] = entry
        }
        for provider in providers {
            add(WeeklySnapshot.fromLive(scanner: scanner, provider: provider), provider)
            for archive in WeeklySnapshot.availableArchiveWeeks(provider: provider).prefix(weeks) {
                if let snapshot = await WeeklyArchiveLoader.load(from: archive.url, provider: provider),
                   byWeek[snapshot.weekId]?.tools.contains(where: { $0.tool == provider.rawValue }) != true {
                    add(snapshot, provider)
                }
            }
        }
        let rows = byWeek.sorted { $0.key > $1.key }.prefix(weeks).map { weekID, entry in
            HistoryWeek(weekId: weekID, weekStart: entry.start, tools: entry.tools)
        }
        let result = HistoryResult(weeks: Array(rows), unavailableReason: rows.isEmpty ? "No weekly history yet." : nil)
        return .ok(result.json)
    }

    // MARK: - Other Mac, access log, Blob World

    private func peerStatus() -> ControlReply {
        let connection = peer.dashboardSnapshot.status
        let sharing = listenerStatuses().first { $0.name == "otherMac" }!
        let machine = peer.state == nil ? nil : DashboardSafeLabel.label(peer.displayLabel, dimension: "machine")
        let result = PeerStatus(
            enabled: peer.enabled, lanAddress: peer.lanAddress, tailscaleAddress: peer.address,
            activeAddress: peer.enabled && !peer.activeAddress.isEmpty ? peer.activeAddress : nil,
            connection: connection, machineName: peer.enabled ? machine : nil, lastError: peer.credentialProblem?.message ?? peer.lastError,
            usageSharing: peer.usageSync?.statusText, outboundKeyStored: services.peerTokenStored,
            sharing: sharing, acceptedKeys: services.validAccessKeyCount(for: .peer),
            outboundKeyReadStatus: services.peerTokenReadStatus.rawValue, outboundKeyProblem: services.peerTokenError)
        return .ok(result.json)
    }

    private func accessLog(_ args: [String: Any]) -> ControlReply {
        let limit: Int
        switch AppControlArgs.count(args, "limit", fallback: 50, maximum: ServerAccessLog.capacity) {
        case .failure(let failure): return .failure(failure)
        case .success(let value): limit = value
        }
        let listener = AppControlArgs.string(args, "listener")
        let events = ServerAccessLog.shared.recent()
            .filter { listener == nil || $0.listener == listener }
            .prefix(limit)
            .map { event in
                AccessLogEvent(time: event.time, listener: event.listener, network: event.networkKind,
                               client: event.client, route: event.route, status: event.status, count: event.count,
                               key: event.key, auth: event.auth)
            }
        return .ok(AccessLogResult(events: Array(events)).json)
    }

    private func clearAccessLog() -> ControlReply {
        ServerAccessLog.shared.clear()
        return .ok(AccessLogClearResult(cleared: true).json)
    }

    private func blobWorldStatus() -> ControlReply {
        let defaults = UserDefaults.standard
        let result = BlobWorldStatus(
            enabled: services.blobWorldEnabled, running: services.blobWorldReachable, port: services.blobWorldPort,
            url: services.blobWorldURL.absoluteString, otherMacBlobs: services.peerBlobsEnabled,
            hideIdle: defaults.object(forKey: BlobWorldRuntimePolicy.awakeOnlyDefaultsKey) as? Bool
                ?? BlobWorldRuntimePolicy.awakeOnlyByDefault,
            hideNames: defaults.object(forKey: BlobWorldRuntimePolicy.hideNamesDefaultsKey) as? Bool
                ?? BlobWorldRuntimePolicy.hideNamesByDefault,
            blobs: latestExport.flatMap(AppControlSessions.blobCounts),
            failure: services.blobWorldFailure)
        return .ok(result.json)
    }

    // MARK: - App

    /// Answers first, then quits: the reply is on its way before the app
    /// starts shutting down.
    private func quit() -> ControlReply {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            MainActor.assumeIsolated { NSApplication.shared.terminate(nil) }
        }
        return .ok(QuitResult(quitting: true).json)
    }

    /// The app's own checks. Nothing here prompts: the notification line
    /// reads the current permission, and the Keychain line reads what the
    /// launch-time import already recorded instead of touching the Keychain.
    private func doctor() async -> ControlReply {
        var checks = AppControlDoctor.listenerChecks(listenerStatuses())
        checks.append(AppControlDoctor.keysCheck(keyCounts(), recoveryNote: services.accessKeys.recoveryNote,
                                                 storeAvailable: services.accessKeys.isAvailable))
        checks.append(AppControlDoctor.notificationsCheck(await notificationPermission()))
        // A saved provider key whose balance was read in this run was read
        // from the Keychain already (once per run); one not read yet may
        // still be waiting for an approval, which only a read would show.
        let deepSeek = DeepSeekBalanceCoordinator.shared
        let openRouter = OpenRouterAccountCoordinator.shared
        let providerKeyReadsKnown = (deepSeek.credentialState == .missing || deepSeek.observation != nil)
            && (openRouter.credentialState == .missing || openRouter.credits != nil)
        // A refused read is known: the provider's own state says so.
        var refused: [String] = []
        if case .unavailable = deepSeek.credentialState { refused.append("DeepSeek") }
        if case .unavailable = openRouter.credentialState { refused.append("OpenRouter") }
        checks.append(AppControlDoctor.keychainCheck(
            pendingImports: services.legacyMigrationPending.map { $0 == .peer ? "peer" : "dashboard" },
            machineKeys: [services.peerTokenReadStatus] + peers.additional.map(\.tokenReadStatus),
            providerKeyReadsKnown: providerKeyReadsKnown,
            refusedProviders: refused))
        checks.append(AppControlDoctor.localNetworkCheck)
        checks += AppControlDoctor.sourcesChecks(SourceRegistry.current)
        // #244: a Hermes profile whose usage is not being read, with the
        // reason the ledger round recorded. Read only, counts only.
        if let hermes = HermesLedgerStalls.doctorCheck(
            registry: SourceRegistry.current, ledgerPath: UsageReportCoordinator.liveLedgerPath) {
            checks.append(hermes)
        }
        return .ok(DoctorResult(checks: checks).json)
    }

    private func notificationPermission() async -> String {
        // The notification center exists only for a real app bundle.
        guard Bundle.main.bundleURL.pathExtension == "app" else { return "unknown" }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized: return "authorized"
        case .provisional: return "provisional"
        case .denied: return "denied"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }
}
