import Foundation
import AppKit
import ClaudeVisualizerCore

/// Owns Visualizer's optional local surfaces.
///
/// Visualizer owns its opt-in dashboard, Blob World and peer listeners.
/// Dashboard exposure is controlled by independent LAN/Tailscale preferences.
///
/// Network access (agent-cli): this controller owns the ONE access key list.
/// A local-network or Tailscale address of the dashboard or the Other Mac
/// listener opens only while a valid key carries that listener's scope; the
/// listeners watch the list themselves, so creating or revoking a key rebinds
/// them at once. Blob World is exempt: it is the app's own scene, served on
/// loopback only and display-only.
@Observable
@MainActor
final class ExternalServicesController {
    let dashboardPort = 8077
    let blobWorldPort = BlobWorldRuntimePolicy.port

    /// The access keys other devices use to reach this Mac's listeners. One
    /// list per app; tests use their own isolated stores.
    @ObservationIgnored let accessKeys: AccessKeyStore
    /// Bumped on every key change so views that show key counts refresh.
    private(set) var accessKeysRevision = 0
    /// "Require a key from this Mac too": loopback requests to the dashboard
    /// and the Other Mac listener need a key as well.
    private(set) var requireKeyOnThisMac: Bool
    /// The same switch as the listeners read it, per request, off the main thread.
    @ObservationIgnored private let localKeyRequirement: LocalKeyRequirement
    /// Off by default; enabling it shares privacy-filtered display labels only
    /// through the existing scoped Other Mac listener.
    private(set) var peerShareSessionNames: Bool
    @ObservationIgnored private let peerSessionNames: LocalKeyRequirement
    /// Old shared tokens whose one-time import could not finish because the
    /// Keychain could not be read (the owner denied the prompt). The next
    /// launch tries again; `doctor` reports it.
    private(set) var legacyMigrationPending: [AccessKeyStore.LegacyKind] = []
    @ObservationIgnored private var accessKeysObserver: UUID?

    private let dashboardLifecycle: DashboardSwitchLifecycle
    private(set) var dashboardEnabled: Bool
    private(set) var dashboardState: DashboardSwitchLifecycle.State = .stopped
    var dashboardReachable: Bool { dashboardState == .ready }
    var dashboardFailure: String? {
        if case .unavailable(let reason) = dashboardState { return reason }
        return nil
    }
    private var dashboardServer: DashboardLocalHTTPServer?
    private(set) var dashboardNetwork: DashboardNetworkSettings
    private(set) var dashboardAddresses: [String] = []
    private(set) var dashboardNetworkFailure: String?
    /// 1.3.26's single dashboard token. Read ONCE, where 1.3.26 read it (the
    /// dashboard starting), and imported as the key `legacy-dashboard-token`.
    /// The Keychain item is left in place so a rollback to 1.3.26 still works;
    /// after the import this app never reads it again.
    @ObservationIgnored private let dashboardCredentials = CachedSecretStore(backend:
        LoginKeychainSecretItem(service: "com.driptothebone.visualizer.dashboard", account: "network-access", keyName: "dashboard access token"))
    @ObservationIgnored var dashboardPeerSnapshotProvider: (() -> (enabled: Bool, status: String, rawState: Data?))?
    private(set) var blobWorldEnabled: Bool {
        didSet { defaults.set(blobWorldEnabled, forKey: Keys.blobWorld) }
    }
    /// Owner-requested (s111): render the peer Mac's sessions as machine-tagged
    /// blobs inside the local Blob World. Display-only — the rows are spliced
    /// into the loopback `/state` response, never the on-disk export. Defaults
    /// ON: the feature was explicitly asked for, and the toggle exists to turn
    /// it off per machine.
    private(set) var peerBlobsEnabled: Bool {
        didSet { defaults.set(peerBlobsEnabled, forKey: Keys.peerBlobs) }
    }
    /// Owner-requested (s113): Visualizer serves its own exported state at
    /// `/api/state` on `PeerRules.appStatePort` so the OTHER Mac's peer pane
    /// works with no external service here. NOT a separate switch — serving is
    /// half of the ONE "Other Mac" pairing toggle (owner: "if the Macs are
    /// paired they should just communicate"), so this mirrors the client's
    /// `peerStateEnabled` key (read at launch and updated via `setPeerServing`).
    /// Independent LAN/Tailscale switches gate all remote binds; this
    /// master switch also controls the loopback listener.
    ///
    /// The Keychain item below is the "key from the other Mac": the key the
    /// OTHER Mac created for this one, sent as `X-Visualizer-Peer-Token` when
    /// this Mac reads it. Before keys it was the shared token both Macs used
    /// both ways, so at the first launch it is also imported once as the key
    /// `legacy-shared-token`, letting an older paired Mac keep reading this one.
    @ObservationIgnored private let peerCredentials = PeerCredentialRecovery(store: CachedSecretStore(backend:
        LoginKeychainSecretItem(service: "com.driptothebone.visualizer.peer", account: "shared-token", keyName: SecretStoreError.peerKeyName)))
    private(set) var peerTokenStored = false
    /// Settings handles an approval denial next to the connection status.
    /// Other errors (including invalid edits while denied) keep their note.
    private(set) var peerTokenNote: String?
    var peerTokenError: String? { peerTokenNote ?? peerCredentials.errorMessage }
    private(set) var peerTokenReadStatus: PeerCredentialRecovery.Status = .missing
    @ObservationIgnored var onPeerCredentialChange: (() -> Void)?
    @ObservationIgnored private var peerToken: String?
    var peerAccessToken: String? { peerToken }
    var peerCredentialProblem: (status: String, message: String)? {
        switch peerTokenReadStatus {
        case .ready: return nil
        case .missing: return ("missing_key", "Save a peer-scoped key created on that machine to read it here.")
        case .approvalNeeded: return ("key_approval_needed", peerTokenError ?? "Approve the saved key in Keychain Access, then click Retry saved key.")
        case .unavailable: return ("key_unavailable", peerTokenError ?? "The saved key could not be read. Click Retry saved key after checking Keychain Access.")
        }
    }
    private var peerServingWanted: Bool
    private(set) var peerNetwork: PeerNetworkSettings
    private(set) var peerAddresses: [String] = []
    var peerNetworkFailure: String? { peerStateServer?.networkFailure }

    private(set) var blobWorldReachable = false
    private(set) var blobWorldFailure: String?
    private(set) var peerServingActive = false
    private(set) var peerServingFailure: String?

    private let defaults: UserDefaults
    @ObservationIgnored private var dashboardQuitObserver: NSObjectProtocol?
    private var blobWorldServer: BlobWorldHTTPServer?
    /// #188: Blob World's one `/state` document and the other machines' rows
    /// in it, shared by this Mac's Blob World listener and the web
    /// dashboard's, so both show the same machines. It outlives either
    /// listener: the feed is kept up to date whichever of them runs.
    @ObservationIgnored let blobWorldScene = BlobWorldSceneState(
        peerFeedStaleAfter: DomainTiming.Peer.snapshotStaleAfter
    )
    private var peerStateServer: PeerStateHTTPServer?
    /// #192: the `visualizer` command in ~/.local/bin, linked at launch.
    let commandLineTool: CommandLineToolCoordinator
    /// Last peer-derived blob rows, retained across server restarts so flipping
    /// the Blob World switch (or the peer-blobs toggle) does not have to wait
    /// for the next peer poll to repopulate the field.
    private var lastPeerBlobRows: [[String: Any]] = []
    private var lastPeerBlobRowsAt: Date?
    /// #94: the same, per machine read besides the first, in the order they
    /// first published.
    @ObservationIgnored private var additionalPeerBlobRows: [String: (rows: [[String: Any]], at: Date?)] = [:]
    @ObservationIgnored private var additionalPeerBlobOrder: [String] = []
    /// #94: each additional machine's current dashboard snapshot, read when the
    /// web dashboard (re)starts, like `dashboardPeerSnapshotProvider`.
    @ObservationIgnored var dashboardAdditionalPeerSnapshotsProvider: (() -> [DashboardLocalHTTP.AdditionalPeerSnapshot])?

    private enum Keys {
        static let blobWorld = "serviceBlobWorldEnabled"
        static let peerBlobs = "serviceBlobWorldPeerEnabled"
        static let peerSessionNames = "peerShareSessionNames"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // The "old token handled" markers also live in the defaults, so a
        // lost key file never re-imports a token the owner revoked.
        let keys = AccessKeyStore(directory: VisualizerPaths.liveDirectory,
                                  legacyMarkers: UserDefaultsAccessKeyLegacyMarkers(defaults: defaults))
        let requireKey = defaults.bool(forKey: ListenerAccess.requireKeyOnThisMacDefaultsKey)
        let requirement = LocalKeyRequirement(requireKey)
        self.accessKeys = keys
        self.requireKeyOnThisMac = requireKey
        self.localKeyRequirement = requirement
        let shareNames = defaults.bool(forKey: Keys.peerSessionNames)
        self.peerShareSessionNames = shareNames
        self.peerSessionNames = LocalKeyRequirement(shareNames)
        self.dashboardLifecycle = DashboardSwitchLifecycle(defaults: defaults)
        self.dashboardEnabled = dashboardLifecycle.enabled
        self.dashboardNetwork = DashboardNetworkSettings(defaults: defaults)
        self.blobWorldEnabled = BlobWorldRuntimePolicy.isEnabled(storedValue: defaults.object(forKey: Keys.blobWorld) as? Bool)
        self.peerBlobsEnabled = (defaults.object(forKey: Keys.peerBlobs) as? Bool) ?? true
        self.peerServingWanted = defaults.bool(forKey: PeerStateClient.pairingEnabledDefaultsKey)
        self.peerNetwork = PeerNetworkSettings(defaults: defaults)
        // #192: the read-only agent API is retired. A stored "on" starts
        // nothing and is removed here, once, with its pricing switch.
        RetiredSettings.clean(defaults)
        self.commandLineTool = CommandLineToolCoordinator(defaults: defaults)
        // Freeze the migration result now. A fresh install enabling Other Mac
        // later must not be mistaken for an upgraded, already-paired install.
        self.peerNetwork.save(defaults: defaults)
        self.dashboardNetwork.save(defaults: defaults)
        // The launch-time read 1.3.26 already did; it also carries the one
        // legacy import of the shared token. No other Keychain data read.
        refreshPeerToken(migrateLegacy: true)
        accessKeysObserver = accessKeys.addObserver { [weak self] in
            // The list calls back on the thread that changed it.
            Task { @MainActor in self?.accessKeysChanged() }
        }
        scheduleKeyExpiryRefresh()
        reconcileDashboard()
        dashboardQuitObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopDashboardOnQuit() }
        }
        reconcileBlobWorldServer()
        reconcilePeerStateServer()
        // #192: on by default. Never fails the launch; a removal is kept.
        commandLineTool.linkAtLaunch()
    }

    var dashboardURL: URL { URL(string: "http://127.0.0.1:\(dashboardPort)/")! }
    var dashboardOpenURL: URL { dashboardURL }
    var blobWorldURL: URL { BlobWorldRuntimePolicy.serviceURL }

    /// The addresses another device can open, one per network address the
    /// dashboard is listening on now (empty while no network is open).
    var dashboardRemoteURLs: [ListenerURL] {
        ListenerURL.dashboard(addresses: dashboardAddresses,
                              port: dashboardServer?.boundPort ?? UInt16(dashboardPort))
    }

    // MARK: - Access keys

    /// Creates a key. The secret in the result is shown once and kept nowhere.
    /// The listeners rebind before this returns, so a dashboard key opens the
    /// enabled networks at once.
    @discardableResult
    func createAccessKey(name: String, scopes: [AccessKeyScope], expiresAt: Date?) throws -> AccessKeyCreated {
        let created = try accessKeys.create(name: name, scopes: scopes, expiresAt: expiresAt)
        refreshKeyedListeners()
        return created
    }

    /// Revokes a key; its sessions end at their next request, and a listener
    /// left with no valid key closes its network addresses at once. Safe to
    /// repeat: a name left only on keys that are already revoked answers
    /// `.alreadyRevoked` and changes nothing, so the listeners are rebound
    /// only when a key was revoked now. A name no key ever had throws
    /// `notFound`.
    @discardableResult
    func revokeAccessKey(name: String) throws -> AccessKeyRevocation {
        let revocation = try accessKeys.revokeIfNeeded(name: name)
        if revocation.changed { refreshKeyedListeners() }
        return revocation
    }

    @discardableResult
    func renameAccessKey(from old: String, to new: String) throws -> AccessKeySummary {
        let renamed = try accessKeys.rename(from: old, to: new)
        refreshKeyedListeners()
        return renamed
    }

    func accessKeyList(includeRevoked: Bool = false) -> [AccessKeySummary] {
        accessKeys.list(includeRevoked: includeRevoked)
    }

    func validAccessKeyCount(for scope: AccessKeyScope) -> Int {
        accessKeys.validKeyCount(for: scope)
    }

    /// Turns "Require a key from this Mac too" on or off. Returns the scopes
    /// that have no valid key while it is on — a warning, since this Mac then
    /// cannot use that listener itself until a key exists.
    @discardableResult
    func setRequireKeyOnThisMac(_ on: Bool) -> [AccessKeyScope] {
        if on != requireKeyOnThisMac {
            requireKeyOnThisMac = on
            localKeyRequirement.isOn = on
            defaults.set(on, forKey: ListenerAccess.requireKeyOnThisMacDefaultsKey)
            refreshKeyedListeners()
        }
        guard on else { return [] }
        return AccessKeyScope.allCases.filter { !accessKeys.hasValidKey(for: $0) }
    }

    /// Read per request by the listeners, from their own threads.
    private var requireKeyProvider: @Sendable () -> Bool { localKeyRequirement.reader }

    private func accessKeysChanged() {
        accessKeysRevision &+= 1
        updateDashboardAddresses()
        peerAddresses = peerStateServer?.addresses ?? []
        scheduleKeyExpiryRefresh()
    }

    /// A key that expires changes no file, and unless it was the last key a
    /// listener had (which rebinds it and bumps the revision through
    /// `onAddressesChanged`) nothing else notices. This one-shot timer bumps
    /// the revision just after the next expiry, so key counts and the Access
    /// keys rows refresh then, and re-arms for the one after.
    ///
    /// It counts wall-clock time (`wallDeadline`), so a Mac that sleeps past
    /// the expiry refreshes as soon as it wakes. A run-loop `Timer` stops
    /// counting while the Mac sleeps and would fire late by the time slept.
    @ObservationIgnored private var keyExpiryTimer: DispatchSourceTimer?

    private func scheduleKeyExpiryRefresh(now: Date = Date()) {
        keyExpiryTimer?.cancel()
        keyExpiryTimer = nil
        guard let next = accessKeys.list().compactMap(\.expiresAt).filter({ $0 > now }).min() else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(wallDeadline: .now() + max(0, next.addingTimeInterval(1).timeIntervalSince(now)))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.accessKeysRevision &+= 1
                self.scheduleKeyExpiryRefresh()
            }
        }
        timer.resume()
        keyExpiryTimer = timer
    }

    private func refreshKeyedListeners() {
        dashboardServer?.refreshAccess()
        peerStateServer?.refreshAccess()
        accessKeysChanged()
    }

    /// Why the dashboard's local-network or Tailscale address is closed (or
    /// which addresses are open).
    func dashboardNetworkStatus(_ scope: DashboardNetworkScope) -> ListenerNetworkStatus {
        if let dashboardServer, dashboardReachable { return dashboardServer.networkStatus(scope) }
        return ListenerNetworkStatus(network: scope, wanted: dashboardNetwork.allows(scope), addresses: [],
                                     closedReason: .listenerOff)
    }

    /// The same for the Other Mac listener ("Share this Mac").
    func peerNetworkStatus(_ scope: DashboardNetworkScope) -> ListenerNetworkStatus {
        if let peerStateServer { return peerStateServer.networkStatus(scope) }
        return ListenerNetworkStatus(network: scope, wanted: peerNetwork.allows(scope), addresses: [],
                                     closedReason: .listenerOff)
    }

    private func noteLegacyMigration(_ outcome: AccessKeyStore.LegacyMigrationOutcome, _ kind: AccessKeyStore.LegacyKind) {
        legacyMigrationPending.removeAll { $0 == kind }
        if outcome == .retryLater { legacyMigrationPending.append(kind) }
    }

    // MARK: - Web dashboard

    func toggleDashboard() {
        setDashboardEnabled(!dashboardEnabled)
    }

    /// Idempotent: asking for the state it is already in changes nothing.
    func setDashboardEnabled(_ on: Bool) {
        dashboardLifecycle.setEnabled(on, start: { startDashboard() }, stop: { stopDashboard() })
        dashboardEnabled = dashboardLifecycle.enabled
        dashboardState = dashboardLifecycle.state
    }

    private func reconcileDashboard() {
        dashboardLifecycle.reconcile(start: { startDashboard() }, stop: { stopDashboard() })
        dashboardState = dashboardLifecycle.state
    }

    func setDashboardLAN(_ enabled: Bool) {
        dashboardNetwork.lan = enabled
        applyDashboardNetwork()
    }

    func setDashboardTailscale(_ enabled: Bool) {
        dashboardNetwork.tailscale = enabled
        applyDashboardNetwork()
    }

    func setDashboardRequireKeyOnTailscale(_ enabled: Bool) {
        dashboardNetwork.requireKeyOnTailscale = enabled
        applyDashboardNetwork()
    }

    func setDashboardRequireKeyOnLAN(_ enabled: Bool) {
        dashboardNetwork.requireKeyOnLAN = enabled
        applyDashboardNetwork()
    }

    private func applyDashboardNetwork() {
        dashboardNetwork.save(defaults: defaults)
        dashboardServer?.update(network: dashboardNetwork)
        updateDashboardAddresses()
    }

    private func updateDashboardAddresses() {
        dashboardAddresses = dashboardServer?.addresses ?? []
        dashboardNetworkFailure = dashboardServer?.networkFailure
    }

    /// 1.3.26 read its dashboard token when the dashboard started. The import
    /// happens at that same point, once; afterwards nothing reads the item.
    private func migrateLegacyDashboardToken() {
        guard !accessKeys.isLegacyImported(.dashboard) else { return }
        let credentials = dashboardCredentials
        let outcome = accessKeys.migrateLegacy(.dashboard,
                                               isStored: { try credentials.isStored() },
                                               read: { try credentials.secret() })
        noteLegacyMigration(outcome, .dashboard)
    }

    private func startDashboard() -> DashboardSwitchLifecycle.State {
        migrateLegacyDashboardToken()
        let server = dashboardServer ?? DashboardLocalHTTPServer(onAddressesChanged: { [weak self] in
            // The periodic interface check runs on main. Keep Settings in sync.
            self?.updateDashboardAddresses()
            // A rebind is also how an EXPIRED key shows up (the key list
            // itself does not change), so key counts refresh with it.
            self?.accessKeysRevision &+= 1
        }, keyStore: accessKeys, requireKeyOnThisMac: requireKeyProvider,
           shareSessionNames: peerSessionNames.reader,
           // #170: one Analytics choice's history, read when the page asks.
           historyFilter: UsageHistoryPublisher.filterReader,
           page: Bundle.main.url(forResource: "index", withExtension: "html"),
           blobRoot: Bundle.main.resourceURL?.appendingPathComponent("BlobWorldWeb", isDirectory: true),
           blobWorldScene: blobWorldScene,
           // #188: the same launch-owned snapshot the desktop Blob World reads,
           // for `/state` only; the other dashboard routes keep state.json.
           blobWorldStatePath: BlobWorldProcessState.stateURL,
           // #194: a connected web-dashboard client counts as looking.
           clientActivity: EnergySaver.shared.webClients)
        dashboardServer = server
        if let peer = dashboardPeerSnapshotProvider?() {
            server.updatePeer(enabled: peer.enabled, status: peer.status, rawState: peer.rawState)
        }
        for extra in dashboardAdditionalPeerSnapshotsProvider?() ?? [] {
            server.updatePeer(id: extra.id, enabled: extra.enabled, status: extra.status,
                              rawState: extra.state, viewerLabel: extra.viewerLabel)
        }
        switch server.start(network: dashboardNetwork) {
        case .ready:
            updateDashboardAddresses()
            return .ready
        case .stopped: return .stopped
        case .unavailable(let reason):
            dashboardServer = nil
            return .unavailable(reason)
        }
    }

    private func stopDashboard() {
        dashboardServer?.stop()
        dashboardServer = nil
        updateDashboardAddresses()
    }

    func stopDashboardOnQuit() {
        dashboardLifecycle.shutdown { stopDashboard() }
        dashboardState = .stopped
        // Let go of the key list (close also flushes), so a copy opened right
        // after this one quits owns it at once.
        accessKeys.close()
    }

    /// Push only the existing peer client's polled bytes, never fetch a second time.
    /// `viewerLabel`: the name the owner gave the other machine on this Mac
    /// (P6); only a Linux peer is shown by it.
    func updateDashboardPeer(enabled: Bool, status: String, rawState: Data?, viewerLabel: String? = nil) {
        dashboardServer?.updatePeer(enabled: enabled, status: status, rawState: rawState, viewerLabel: viewerLabel)
    }

    /// #94: the same for one machine read besides the first, by its id.
    func updateDashboardPeer(id: String, enabled: Bool, status: String, rawState: Data?, viewerLabel: String?) {
        dashboardServer?.updatePeer(id: id, enabled: enabled, status: status, rawState: rawState, viewerLabel: viewerLabel)
    }

    /// #94: a removed machine leaves the web dashboard and Blob World at once.
    func removeAdditionalPeer(id: String) {
        dashboardServer?.removePeer(id: id)
        additionalPeerBlobRows[id] = nil
        additionalPeerBlobOrder.removeAll { $0 == id }
        pushPeerBlobFeedToServer()
    }

    // MARK: - Blob World

    func toggleBlobWorld() {
        setBlobWorldEnabled(!blobWorldEnabled)
    }

    /// Idempotent: asking for the state it is already in changes nothing.
    func setBlobWorldEnabled(_ on: Bool) {
        guard on != blobWorldEnabled else { return }
        blobWorldEnabled = on
        reconcileBlobWorldServer()
    }

    func togglePeerBlobs() {
        setPeerBlobsEnabled(!peerBlobsEnabled)
    }

    /// Idempotent: asking for the state it is already in changes nothing.
    func setPeerBlobsEnabled(_ on: Bool) {
        guard on != peerBlobsEnabled else { return }
        peerBlobsEnabled = on
        pushPeerBlobFeedToServer()
    }

    // MARK: - Other Mac

    /// Updates the request-time projection policy without restarting listeners
    /// or changing addresses, keys, scopes or network access.
    func setPeerShareSessionNames(_ on: Bool) {
        guard on != peerShareSessionNames else { return }
        peerShareSessionNames = on
        peerSessionNames.isOn = on
        defaults.set(on, forKey: Keys.peerSessionNames)
    }

    /// Called by the "Other Mac" pairing toggle (and at launch via init) —
    /// serving is the inbound half of that single switch.
    func setPeerServing(_ on: Bool) {
        guard on != peerServingWanted else { return }
        peerServingWanted = on
        reconcilePeerStateServer()
    }

    /// Reads the key from the other Mac. `migrateLegacy` is passed ONLY by the
    /// launch call: that read is the one 1.3.26 already made, and it doubles
    /// as the one-time import of the old shared token. A failed read is never
    /// taken for "no token" (the import is retried at the next launch).
    private func refreshPeerToken(migrateLegacy: Bool = false) {
        peerCredentials.reload()
        peerTokenStored = peerCredentials.stored
        peerToken = peerCredentials.token
        peerTokenNote = peerCredentials.status == .approvalNeeded ? nil : peerCredentials.errorMessage
        peerTokenReadStatus = peerCredentials.status
        if migrateLegacy {
            let outcome = accessKeys.migrateLegacy(.peer, isStored: { try self.peerCredentials.isStored() },
                                                   read: { try self.peerCredentials.secret() })
            noteLegacyMigration(outcome, .peer)
        }
    }

    /// User-requested only. Still forbids Keychain authentication UI; grant item
    /// access manually first. Neither peer polling nor status reads call this.
    func retrySavedPeerToken() -> PeerCredentialRecovery.Status {
        let hadToken = peerToken != nil
        refreshPeerToken()
        // No change in credentials on a repeated denial. A peer which
        // allows keyless reads may still be serving a live snapshot.
        if hadToken || peerToken != nil { onPeerCredentialChange?() }
        return peerTokenReadStatus
    }

    /// Saves the key from the other Mac: the key the OTHER Mac created for
    /// this one (16–512 characters), in the same Keychain item 1.3.26 used for
    /// its shared token. Returns false and sets `peerTokenError` on failure.
    @discardableResult
    func savePeerToken(_ text: String) -> Bool {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count >= 16 && value.utf8.count <= 512 else {
            peerTokenNote = "Enter the key from the other machine (16–512 characters)."
            return false
        }
        // Once this item holds the other Mac's key, it must never be taken for
        // this Mac's old shared token, so the one-time import is closed first
        // — in the key file and in the second marker, every time, before the
        // item is written. (The import itself runs only from the launch-time
        // read in init.)
        guard accessKeys.markLegacyChecked(.peer) || accessKeys.isLegacyImported(.peer) else {
            peerTokenNote = "The key list could not be updated, so the key was not saved."
            return false
        }
        noteLegacyMigration(.alreadyDone, .peer)
        do {
            try peerCredentials.save(value)
            refreshPeerToken()
            onPeerCredentialChange?()
            return true
        } catch {
            peerToken = nil
            // A failed save can leave no item (#231): say so, not "stored".
            peerTokenStored = peerCredentials.stored
            peerTokenReadStatus = peerCredentials.status
            peerTokenNote = SecretStoreError.safe(error).localizedDescription
            onPeerCredentialChange?()
            return false
        }
    }

    /// Removes the key from the other Mac. This Mac stops sending a key; the
    /// keys other Macs use to read THIS Mac are untouched.
    @discardableResult
    func removePeerToken() -> Bool {
        do {
            try peerCredentials.delete()
            refreshPeerToken()
            onPeerCredentialChange?()
            return true
        } catch {
            peerToken = nil
            peerTokenReadStatus = peerCredentials.status
            peerTokenNote = SecretStoreError.safe(error).localizedDescription
            onPeerCredentialChange?()
            return false
        }
    }

    func setPeerRequireKeyOnLAN(_ enabled: Bool) {
        peerNetwork.requireKeyOnLAN = enabled
        peerNetwork.save(defaults: defaults)
        peerStateServer?.update(network: peerNetwork)
        peerAddresses = peerStateServer?.addresses ?? []
    }

    func setPeerRequireKeyOnTailscale(_ enabled: Bool) {
        peerNetwork.requireKeyOnTailscale = enabled
        peerNetwork.save(defaults: defaults)
        peerStateServer?.update(network: peerNetwork)
        peerAddresses = peerStateServer?.addresses ?? []
    }

    func setPeerLAN(_ enabled: Bool) {
        peerNetwork.lan = enabled
        peerNetwork.save(defaults: defaults)
        peerStateServer?.update(network: peerNetwork)
        peerAddresses = peerStateServer?.addresses ?? []
    }

    func setPeerTailscale(_ enabled: Bool) {
        peerNetwork.tailscale = enabled
        peerNetwork.save(defaults: defaults)
        peerStateServer?.update(network: peerNetwork)
        peerAddresses = peerStateServer?.addresses ?? []
    }

    /// Called by the peer-state wiring whenever a snapshot is published (or
    /// cleared). The mapping runs through `PeerBlobFeed.sessions`, which
    /// filters through the same chokepoint as the dashboard's peer pane, so a
    /// row this Mac already renders locally is never duplicated by the peer's
    /// unobserved echo of it.
    func updatePeerBlobFeed(from state: PeerState?, viewerLabel: String? = nil) {
        let rows = PeerBlobFeed.sessions(from: state, viewerLabel: viewerLabel)
        lastPeerBlobRows = Self.jsonRows(from: rows)
        lastPeerBlobRowsAt = rows.isEmpty ? nil : Date()
        pushPeerBlobFeedToServer()
    }

    /// #94: one machine read besides the first. Its rows carry their own ids
    /// and name (`PeerBlobFeed.sessions(…connectionID:)`).
    func updatePeerBlobFeed(id: String, from state: PeerState?, viewerLabel: String?) {
        let rows = PeerBlobFeed.sessions(from: state, viewerLabel: viewerLabel, connectionID: id)
        if additionalPeerBlobRows[id] == nil { additionalPeerBlobOrder.append(id) }
        additionalPeerBlobRows[id] = (Self.jsonRows(from: rows), rows.isEmpty ? nil : Date())
        pushPeerBlobFeedToServer()
    }

    private func pushPeerBlobFeedToServer() {
        // #188: the scene is shared with the web dashboard's Blob World, so it
        // is updated whether or not this Mac's Blob World listener runs.
        // #135: an open Blob World fetches the new feed at once.
        defer { NotificationCenter.default.post(name: BlobWorldRuntimePolicy.stateChangedNotification, object: nil) }
        guard peerBlobsEnabled else { blobWorldScene.clearPeerFeed(); return }
        // #94: one group per machine, each stamped with ITS OWN last
        // publication. The server ages every group out on its own clock when
        // it answers, so a machine that went silent never keeps (or takes
        // down) another machine's rows, and that holds between two polls.
        var groups: [PeerBlobFeedGroup] = []
        if let at = lastPeerBlobRowsAt {
            groups.append(PeerBlobFeedGroup(key: PeerBlobFeedGroup.primaryKey, rows: lastPeerBlobRows, at: at))
        }
        for id in additionalPeerBlobOrder {
            guard let entry = additionalPeerBlobRows[id], let at = entry.at else { continue }
            groups.append(PeerBlobFeedGroup(key: id, rows: entry.rows, at: at))
        }
        blobWorldScene.setPeerFeed(groups: groups)
    }

    private static func jsonRows(from rows: [PeerBlobFeed.Session]) -> [[String: Any]] {
        guard !rows.isEmpty,
              let data = try? JSONEncoder().encode(rows),
              let decoded = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return decoded
    }

    func refreshStatuses() {
        reconcileDashboard()
        reconcileBlobWorldServer()
        reconcilePeerStateServer()
    }

    /// Settings › Open in browser, the toolbar globe and `visualizer dashboard
    /// open` (#200). Whether macOS handed the address to a browser.
    @discardableResult
    func openDashboardInBrowser() -> Bool {
        guard dashboardReachable else { return false }
        return NSWorkspace.shared.open(dashboardOpenURL)
    }

    private func reconcileBlobWorldServer() {
        if blobWorldEnabled {
            startBlobWorldServer()
        } else {
            stopBlobWorldServer()
        }
    }

    private func startBlobWorldServer() {
        guard blobWorldServer == nil else { return }
        guard let resources = Bundle.main.resourceURL?.appendingPathComponent(
            "BlobWorldWeb",
            isDirectory: true
        ), FileManager.default.fileExists(atPath: resources.path) else {
            blobWorldReachable = false
            blobWorldFailure = "Bundled Blob World resources are missing."
            return
        }

        let server: BlobWorldHTTPServer
        do {
            server = try BlobWorldHTTPServer(
                port: UInt16(blobWorldPort),
                webRoot: resources,
                statePath: BlobWorldProcessState.stateURL,
                scene: blobWorldScene
            )
        } catch {
            blobWorldReachable = false
            blobWorldFailure = "Could not prepare Blob World: \(error.localizedDescription)"
            return
        }

        blobWorldFailure = nil
        blobWorldServer = server
        // Re-seed the peer feed on (re)start so an existing peer snapshot shows
        // up without waiting for the next poll.
        pushPeerBlobFeedToServer()
        server.start(
            onReady: { [weak self, weak server] in
                Task { @MainActor in
                    guard let self, let server, self.blobWorldServer === server else { return }
                    self.blobWorldReachable = self.blobWorldEnabled
                    self.blobWorldFailure = nil
                }
            },
            onFailure: { [weak self, weak server] error in
                Task { @MainActor in
                    guard let self, let server, self.blobWorldServer === server else { return }
                    self.blobWorldServer = nil
                    self.blobWorldReachable = false
                    self.blobWorldFailure = "Blob World could not listen on port \(self.blobWorldPort): \(error.localizedDescription)"
                }
            }
        )
    }

    private func stopBlobWorldServer() {
        let server = blobWorldServer
        blobWorldServer = nil
        blobWorldReachable = false
        blobWorldFailure = nil
        server?.stop()
    }

    // MARK: - Peer-state serving (s113)

    private func reconcilePeerStateServer() {
        if peerServingWanted {
            startPeerStateServer()
        } else {
            stopPeerStateServer()
        }
    }

    private func startPeerStateServer() {
        guard peerStateServer == nil else { return }
        let server = PeerStateHTTPServer(
            statePath: BlobWorldProcessState.stateURL,
            usageFactsPath: UsageHistoryPublisher.peerUsageFileURL,
            keyStore: accessKeys,
            requireKeyOnThisMac: requireKeyProvider,
            shareSessionNames: peerSessionNames.reader,
            onAddressesChanged: { [weak self] in
                self?.peerAddresses = self?.peerStateServer?.addresses ?? []
                // An expired peer key closes the addresses here; refresh counts.
                self?.accessKeysRevision &+= 1
            }
        )
        peerServingFailure = nil
        peerStateServer = server
        server.start(network: peerNetwork,
            onReady: { [weak self, weak server] in
                Task { @MainActor in
                    guard let self, let server, self.peerStateServer === server else { return }
                    self.peerServingActive = self.peerServingWanted
                    self.peerServingFailure = nil
                    self.peerAddresses = server.addresses
                }
            },
            onFailure: { [weak self, weak server] error in
                Task { @MainActor in
                    guard let self, let server, self.peerStateServer === server else { return }
                    self.peerStateServer = nil
                    self.peerServingActive = false
                    self.peerAddresses = []
                    // "Port 8078 is in use by another program" is already a
                    // sentence; only other failures get the port in front.
                    self.peerServingFailure = PeerStateHTTPServer.startFailureSentence(
                        error, port: UInt16(PeerRules.appStatePort))
                }
            }
        )
    }

    private func stopPeerStateServer() {
        let server = peerStateServer
        peerStateServer = nil
        peerServingActive = false
        peerServingFailure = nil
        peerAddresses = []
        server?.stop()
    }
}
