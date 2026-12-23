import SwiftUI
import TicToolsTheme
import UserNotifications
import ClaudeVisualizerCore

@MainActor
final class AppActivationPolicyController {
    static let shared = AppActivationPolicyController()

    /// Settings › Display › "Show in Dock": on keeps the app `.regular` at all
    /// times; off keeps the window-open / permission-prompt rule below.
    private var showInDock = AppPresenceSettings.shared.showInDock
    private var detailWindowIsOpen = false
    private var blobWorldWindowIsOpen = false
    private var permissionPromptIsActive = false

    func setShowInDock(_ isOn: Bool) {
        showInDock = isOn
        apply()
    }

    func setDetailWindowOpen(_ isOpen: Bool) {
        detailWindowIsOpen = isOpen
        apply()
    }

    /// The detached Blob World window (round 2, #25) is a normal window too:
    /// while it is open the app sits in the Dock and ⌘-Tab like the dashboard.
    func setBlobWorldWindowOpen(_ isOpen: Bool) {
        blobWorldWindowIsOpen = isOpen
        apply()
    }

    func setPermissionPromptActive(_ isActive: Bool) {
        permissionPromptIsActive = isActive
        apply()
    }

    private func apply() {
        let useRegularPolicy = ActivationPolicyRules.shouldUseRegularPolicy(
            showInDock: showInDock,
            detailWindowIsOpen: detailWindowIsOpen || blobWorldWindowIsOpen,
            permissionPromptIsActive: permissionPromptIsActive
        )
        NSApplication.shared.setActivationPolicy(
            useRegularPolicy ? .regular : .accessory
        )
    }
}

/// The app's long-lived objects, created exactly ONCE per process (s128).
///
/// They used to be created inline as `@State` initial values. SwiftUI may
/// evaluate those initializers more than once and keeps only one set, so the
/// objects `init()` wired (the ledger-refresh hook, the peer resolvers, the
/// startup usage-summary publication) could be throwaway copies: after the
/// 1.2.6 install usage-history.json never refreshed and usage-summary.json was
/// never written until a window's `onAppear` wired the kept objects. With one
/// shared instance each, every evaluation — and `init()` — sees the same one.
@MainActor
private enum AppObjects {
    /// #63: one-time move of app data out of ~/.claude. Runs exactly once,
    /// before any object below reads a data path (the App's first stored
    /// property forces it). Failure keeps the legacy folder live.
    static let dataMigration: Void = {
        do { try VisualizerPaths.migrate() }
        catch { NSLog("Visualizer data migration unavailable: %@", String(describing: error)) }
    }()
    static let scanner = SessionScanner()
    static let quota = QuotaCoordinator()
    static let balances = BalanceRefreshCoordinator()
    static let navigation = NavigationState()
    static let services = ExternalServicesController()
    static let peer = PeerStateClient()
    /// #94: the machines read besides `peer`, which stays the first one.
    static let peers = PeerConnections(primary: peer)
    static let usageReports = UsageReportCoordinator()
    static let usageHistory = UsageHistoryPublisher()
    /// agent-cli: the `visualizer` CLI's private control socket, answered by
    /// the same objects as above. One per process; a second copy of the app
    /// (or a failed bind) runs on without one and says so in the log.
    static let controlHost = AppControlHost(scanner: scanner, services: services, peer: peer, peers: peers)
    static let controlServer: ControlServer? = {
        AppControlStaging.removeStaleExportFolders(in: VisualizerCLILocal.userTemporaryDirectory())
        let server = ControlServer(
            socketURL: ControlChannel.socketURL(flag: nil, environment: ProcessInfo.processInfo.environment),
            router: AppControlRouter(host: controlHost))
        do {
            try server.start()
        } catch let error as ControlSocketError {
            NSLog("Visualizer control channel unavailable: %@", error.message)
            return nil
        } catch {
            NSLog("Visualizer control channel unavailable: %@", String(describing: error))
            return nil
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in server.stop() }
        return server
    }()
}

@main
struct ClaudeVisualizerApp: App {
    /// Must stay the first stored property: data migration before any path read.
    private let dataMigration: Void = AppObjects.dataMigration
    /// Launch and Dock-click / Finder reopen (Show in Dock / Show in menu bar).
    @NSApplicationDelegateAdaptor(AppPresenceDelegate.self) private var presenceDelegate
    @State private var scanner = AppObjects.scanner
    @State private var navigation = AppObjects.navigation
    @State private var services = AppObjects.services
    @State private var peer = AppObjects.peer
    @State private var peers = AppObjects.peers
    /// The live usage-report lane, owned at the SAME lifetime as the scanner:
    /// one per process, constructed at launch, injected into the detail window.
    /// Constructing it reads nothing; the startup publication runs below.
    @State private var usageReports = AppObjects.usageReports
    /// The web dashboard's usage-history file (s127): same lifetime, same
    /// startup + post-ingestion refresh shape, coalesced to one rebuild per 10 min.
    @State private var usageHistory = AppObjects.usageHistory
    @AppStorage(VisualTheme.defaultsKey) private var visualTheme: VisualTheme = .defaultTheme
    @AppStorage(MenuBarIconStyle.defaultsKey) private var colourMenuBarIcon = true
    /// Settings › Display › "Show in menu bar". Read here so the icon hides
    /// and returns live; written only through `AppPresenceSettings`, independently
    /// of the Dock choice.
    @AppStorage(AppPresence.showInMenuBarKey) private var showInMenuBar = AppPresence.defaults.showInMenuBar

    init() {
        // Provision the rate-limit capture hook so the rate-limit bars work
        // out of the box on a dragged-in download (install.sh never runs in
        // that case). Idempotent + non-destructive — never overwrites an
        // existing custom statusLine.
        HookProvisioner.provision()

        // Publish the bounded current/near-history usage summary ONCE per
        // process, at startup — the dashboard's `/api/usage` route serves real
        // period data without anyone opening the detail window. The ledger is
        // read off-main inside the coordinator; a missing ledger is stated,
        // never invented over.
        // #138: the first machine's saved name is known before the first
        // report or history build, so neither is built twice at launch.
        FirstMachineName.shared.update(AppObjects.peer.knownName)
        usageReports.publishStartupSummary()
        usageHistory.publishAtStartup()
        AppObjects.quota.onSnapshot = { [weak scanner] snapshot in scanner?.acceptQuotaSnapshot(snapshot) }
        AppObjects.quota.onTick = { [weak scanner] in await scanner?.refreshQuotaCaptures() }
        AppObjects.quota.start()
        AppObjects.balances.start()
        // s128: wire the ledger-refresh hook, the peer resolvers and the shared
        // usage sync at LAUNCH. Wired only from the popover / dashboard
        // `onAppear`, a relaunch after an install left usage-history.json,
        // usage-summary.json and the other Mac's usage un-refreshed until
        // someone clicked the menu bar. Idempotent; the onAppear calls remain.
        wirePeerRateLimits()
        // The Dock-click / Finder reopen opens the dashboard through this.
        DashboardWindowOpener.navigation = AppObjects.navigation
        // agent-cli: start answering the `visualizer` CLI (stopped at quit).
        _ = AppObjects.controlServer
        // #194: Energy saver starts with the app (it follows Low Power Mode).
        _ = EnergySaver.shared

        // Request notification permission — needs .regular policy briefly
        // for the system dialog to appear
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            let activationPolicy = AppActivationPolicyController.shared
            if settings.authorizationStatus == .notDetermined {
                activationPolicy.setPermissionPromptActive(true)
                _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
                activationPolicy.setPermissionPromptActive(false)
            } else {
                activationPolicy.setPermissionPromptActive(false)
            }
        }
    }

    /// Give the scanner a way to read the peer's quota windows without teaching it
    /// about networking. Rate limits are the ONE thing that crosses the peer
    /// firewall, because a quota window is an account-level fact about a
    /// subscription both Macs share; session rows never cross. Idempotent. Also
    /// wires the usage-summary refresh hook: a committed ledger round is what a
    /// failed startup publication waits for, and the coordinator coalesces the
    /// burst on its own.
    private func wirePeerRateLimits() {
        services.dashboardPeerSnapshotProvider = { [weak peer] in
            peer?.dashboardSnapshot ?? (false, "off", nil)
        }
        wireAdditionalPeers()
        peer.tokenProvider = { [weak services] in services?.peerAccessToken }
        peer.credentialProblemProvider = { [weak services] in services?.peerCredentialProblem }
        if services.onPeerCredentialChange == nil {
            services.onPeerCredentialChange = { [weak peer] in peer?.credentialsDidChange() }
            peer.credentialsDidChange()
        }
        peer.onDashboardSnapshot = { [weak services, weak scanner, weak peer] enabled, status, raw in
            services?.updateDashboardPeer(enabled: enabled, status: status, rawState: raw, viewerLabel: peer?.localName)
            let revoked = peer.flatMap { peer in
                peer.authenticationRefused ? QuotaHistoryCapture.peerScope(enabled: peer.enabled,
                    lan: peer.lanAddress, tailscale: peer.address, authenticationRefused: false, credentialBlocked: false) : nil
            }
            scanner?.refreshPeerQuotaHistoryPresentation(refusedPeerID: revoked)
        }
        services.refreshStatuses()
        guard scanner.peerRateLimitsResolver == nil else { return }
        scanner.peerRateLimitsResolver = { [weak peer] provider in
            peer?.rateLimits(provider: provider)
        }
        scanner.linkedQuotaResolver = { [weak peers] provider in
            guard let peers else { return [] }
            return ([peers.primary] + peers.additional.map(\.client)).compactMap { client in
                guard let limits = client.rateLimits(provider: provider) else { return nil }
                return (PeerRules.peerAccountLabel(client.displayLabel), limits)
            }
        }
        scanner.peerDisplayLabelResolver = { [weak peer] in
            peer?.displayLabel ?? VisualizerLocalization.text("Other machine")
        }
        // #138 (PR #219 round 1): the first machine's usage stays stored under
        // the wire's "Other Mac"; its current name (the one the CLI's Shared
        // usage line and Settings show) names those rows at display time in
        // reports, their notes and the history chart.
        peer.onKnownNameChange = { FirstMachineName.shared.update($0) }
        FirstMachineName.shared.update(peer.knownName)
        // GLM/Kimi capacity (s126): same account-level exception, adopted only
        // when this Mac has no connector reading of its own.
        scanner.peerCapacityResolver = { [weak peer] provider in
            peer?.capacity(provider: provider)
        }
        scanner.ledgerIngestionObserver = { [weak usageReports, weak usageHistory] in
            usageReports?.noteLedgerIngested()
            usageHistory?.noteLedgerIngested()
        }
        // Shared usage (s128, F-121): the other Mac's own usage facts, fetched
        // over the same pairing and imported as a separate machine. An import
        // fires the ledger hook above, so reports and the chart refresh.
        if peer.usageSync == nil {
            peer.usageSync = PeerUsageSync(peer: peer) { [weak scanner] body in
                // #138 (PR #219 round 2): this is the FIRST connection; the
                // import records it, and only its machine takes the name.
                await scanner?.importPeerUsage(body, source: UsageLedgerMachineImport.Source.first) ?? .refused("app_closing")
            }
        }
        // Blob World peer blobs (s111, display-only): every published peer
        // snapshot is handed to the services controller, which maps it through
        // PeerBlobFeed and splices it into the loopback /state RESPONSE only —
        // the on-disk export never sees peer data.
        scanner.peerQuotaHistoryScopeResolver = { [weak peer] in
            guard let peer else { return nil }
            return QuotaHistoryCapture.peerScope(enabled: peer.enabled, lan: peer.lanAddress,
                tailscale: peer.address, authenticationRefused: peer.authenticationRefused,
                credentialBlocked: peer.credentialProblem != nil)
        }
        peer.onSnapshot = { [weak services, weak scanner, weak peer] state in
            services?.updatePeerBlobFeed(from: state, viewerLabel: peer?.localName)
            scanner?.rememberPeerQuota(state)
        }
        scanner.rememberPeerQuota(peer.freshness == .live ? peer.state : nil)
    }

    /// #94: each machine read besides the first gets its own web-dashboard
    /// entry, Blob World rows and usage sync, under its own name. Account-level
    /// balances and persisted quota history stay the first machine's. Idempotent (`PeerConnections.wire`).
    private func wireAdditionalPeers() {
        services.dashboardAdditionalPeerSnapshotsProvider = { [weak peers] in
            (peers?.additional ?? []).map { connection -> DashboardLocalHTTP.AdditionalPeerSnapshot in
                let snapshot = connection.client.dashboardSnapshot
                return DashboardLocalHTTP.AdditionalPeerSnapshot(id: connection.id, enabled: snapshot.enabled,
                    status: snapshot.status, state: snapshot.rawState, viewerLabel: connection.client.localName)
            }
        }
        peers.wire(connect: { [weak services, weak scanner] connection in
            let id = connection.id
            connection.client.onDashboardSnapshot = { [weak services, weak scanner, weak connection] enabled, status, raw in
                services?.updateDashboardPeer(id: id, enabled: enabled, status: status, rawState: raw,
                                              viewerLabel: connection?.client.localName)
                scanner?.refreshPeerQuotaHistoryPresentation()
            }
            connection.client.onSnapshot = { [weak services, weak connection] state in
                services?.updatePeerBlobFeed(id: id, from: state, viewerLabel: connection?.client.localName)
            }
            if connection.client.usageSync == nil {
                connection.client.usageSync = PeerUsageSync(peer: connection.client) { [weak scanner, weak connection] body in
                    guard let connection else { return .refused("app_closing") }
                    return await connection.importUsage(body, into: scanner)
                }
            }
            // Publish the current state once, so a machine added while the
            // dashboard runs is listed (or reported off) at once.
            let snapshot = connection.client.dashboardSnapshot
            services?.updateDashboardPeer(id: id, enabled: snapshot.enabled, status: snapshot.status,
                                          rawState: snapshot.rawState, viewerLabel: connection.client.localName)
        }, remove: { [weak services, weak scanner] id in
            services?.removeAdditionalPeer(id: id)
            scanner?.refreshPeerQuotaHistoryPresentation()
        })
    }

    var body: some Scene {
        // MenuBarExtra creates a menu bar icon. The .window style gives us
        // a popover where we can use any SwiftUI view (not just menu items).
        // "Show in menu bar" off hides the icon without quitting. A removal by
        // the system (⌘-drag) does not change the independent Dock choice.
        MenuBarExtra(isInserted: Binding(
            get: { showInMenuBar },
            set: { AppPresenceSettings.shared.showInMenuBar = $0 }
        )) {
            SessionListView(scanner: scanner, navigation: navigation, services: services)
                .onAppear { wirePeerRateLimits() }
                // 1.3.31: close like a native menu extra when another menu-bar
                // item or anything outside visualizer is clicked.
                .background(MenuBarPanelWindowReader())
        } label: {
            // Per theme (spec 2026-10-01): Retro = the pixel blob, eyes open
            // while any session has active work, closed + Z when none;
            // Standard = SF `brain.fill` while agents run, outline `brain` when
            // idle. In both themes Settings › Display › "Colour menu-bar icon"
            // picks purple (on) or a template the menu bar tints (off). Both
            // settings are @AppStorage, so a change swaps the icon live.
            let artwork = MenuBarIconStyle.artwork(retroTheme: visualTheme.isRetro)
            let state = MenuBarIconStyle.artworkState(
                activeSessions: scanner.allSessions.map(\.hasActiveWork)
            )
            let treatment = MenuBarIconStyle.treatment(colourEnabled: colourMenuBarIcon)
            Image(nsImage: MenuBarBlobImage.image(artwork: artwork, state: state, treatment: treatment))
                .accessibilityLabel("Visualizer")
                .accessibilityValue(state == .awake ? "Active sessions" : "All sessions idle")
        }
        .menuBarExtraStyle(.window)

        // Detail window — opened from the popover, shows expanded session info
        Window("Visualizer", id: "detail") {
            DetailWindowView(scanner: scanner, navigation: navigation, services: services, peer: peer, peers: peers, usageReports: usageReports)
                .onAppear {
                    wirePeerRateLimits()
                    peer.dashboardIsOpen = true
                    peers.setDashboardOpen(true)
                    // In the Dock while the window is open (always, with Show in Dock on)
                    AppActivationPolicyController.shared.setDetailWindowOpen(true)
                }
                .onDisappear {
                    // Leaves the Dock on close unless Show in Dock is on
                    peer.dashboardIsOpen = false
                    peers.setDashboardOpen(false)
                    AppActivationPolicyController.shared.setDetailWindowOpen(false)
                }
                // #194: on screen and not covered = looked at (draws nothing).
                .background(EnergySaverWindowReader(surface: .dashboard))
        }
        .defaultSize(width: 520, height: 500)
        .windowResizability(.contentSize)
        .commands {
            // Hands the app's openWindow to the reopen path (no menu items).
            DashboardWindowCommands()
            // Hide the redundant build suffix in About: both bundle version
            // fields now carry the same public 1.2.21 value.
            CommandGroup(replacing: .appInfo) {
                Button(String(localized: "About Visualizer", bundle: VisualizerLocalization.bundle)) {
                    NSApplication.shared.orderFrontStandardAboutPanel(options: [.version: ""])
                }
            }
        }

        // Round 2 (#25): Blob World in its own resizable window, opened from the
        // dashboard's Blob World row. `.contentMinSize` lets it grow freely.
        Window("Blob World", id: BlobWorldRuntimePolicy.windowID) {
            BlobWorldWindowView(services: services)
                .onAppear { AppActivationPolicyController.shared.setBlobWorldWindowOpen(true) }
                .onDisappear { AppActivationPolicyController.shared.setBlobWorldWindowOpen(false) }
                .background(EnergySaverWindowReader(surface: .blobWorldWindow))
        }
        .defaultSize(
            width: BlobWorldRuntimePolicy.windowDefaultSize.width,
            height: BlobWorldRuntimePolicy.windowDefaultSize.height
        )
        .windowResizability(.contentMinSize)
    }
}
