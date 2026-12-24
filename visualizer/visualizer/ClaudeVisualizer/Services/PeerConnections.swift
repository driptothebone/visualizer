import Foundation
import ClaudeVisualizerCore

/// Every other machine this Mac reads (#94): for example another Mac over
/// Tailscale or a Linux collector, each under its own name.
///
/// The FIRST machine is the app's one `PeerStateClient` of every earlier
/// build, in its exact legacy keys and Keychain item, and it keeps everything
/// it always fed: the shared quota, balances, quota history, the Other Mac
/// pairing switch that also serves this Mac, and the command-line tool.
/// Nothing about it is moved or rewritten, so a one-peer setup is unchanged.
///
/// Each ADDITIONAL machine (`PeerConnectionList`) is a read-only destination
/// with its own `PeerStateClient` (own addresses, name and poll), its own
/// outbound key in its own Keychain item, and its own usage sync. One machine
/// being down, refused or unconfigured never hides another: their session
/// rows, web-dashboard entries and Blob World rows are kept per machine.
@Observable
@MainActor
final class PeerConnections {
    /// The first machine: the legacy Other Mac connection.
    let primary: PeerStateClient
    /// The machines read besides the first, in the order they were added.
    private(set) var additional: [AdditionalPeerConnection] = []

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let configuration: URLSessionConfiguration?
    @ObservationIgnored private let automaticallyPoll: Bool
    @ObservationIgnored private let credentialStore: (String) -> CachedSecretStore
    @ObservationIgnored private var onConnect: ((AdditionalPeerConnection) -> Void)?
    @ObservationIgnored private var onRemove: ((String) -> Void)?
    /// Whether the dashboard window is open now, for every machine. Kept here
    /// so a machine added while it is open starts at the open cadence.
    @ObservationIgnored private(set) var dashboardOpen: Bool

    init(primary: PeerStateClient,
         defaults: UserDefaults = .standard,
         configuration: URLSessionConfiguration? = nil,
         automaticallyPoll: Bool = true,
         credentialStore: ((String) -> CachedSecretStore)? = nil) {
        self.primary = primary
        self.dashboardOpen = primary.dashboardIsOpen
        self.defaults = defaults
        self.configuration = configuration
        self.automaticallyPoll = automaticallyPoll
        self.credentialStore = credentialStore ?? { PeerConnections.keychainStore($0) }
        additional = PeerConnectionList.additionalIDs(defaults).map { makeConnection(id: $0) }
    }

    /// Each additional machine's outbound key: the same Keychain service as
    /// the first machine's, under its own account. Read without any UI.
    static func keychainStore(_ id: String) -> CachedSecretStore {
        CachedSecretStore(backend: LoginKeychainSecretItem(
            service: PeerConnectionList.keychainService,
            account: PeerConnectionList.keychainAccount(for: id),
            keyName: SecretStoreError.peerKeyName))
    }

    /// The key is read and handed to the client BEFORE its first poll, so a
    /// machine with a saved key is never dialled without it. The window's current cadence is applied before polling starts, so a
    /// machine added while the dashboard is open polls at the open rate.
    private func makeConnection(id: String) -> AdditionalPeerConnection {
        let client = PeerStateClient(defaults: defaults, configuration: configuration,
                                     automaticallyPoll: false, connectionID: id)
        client.dashboardIsOpen = dashboardOpen
        let connection = AdditionalPeerConnection(id: id, client: client, store: credentialStore(id))
        if automaticallyPoll { client.startPolling() }
        return connection
    }

    /// The app wires each additional machine once, like the first one:
    /// dashboard entry, Blob World rows, usage sync. Idempotent; machines
    /// added later are wired as they are added.
    func wire(connect: @escaping (AdditionalPeerConnection) -> Void, remove: @escaping (String) -> Void) {
        guard onConnect == nil else { return }
        onConnect = connect
        onRemove = remove
        additional.forEach(connect)
    }

    /// Adds one machine to read. It has no address yet, so nothing is dialled
    /// until the owner enters one. There is no count cap (#125): each machine
    /// is bounded on its own (`PeerConnectionList.perMachine`).
    @discardableResult
    func addMachine() -> AdditionalPeerConnection? {
        guard let id = PeerConnectionList.addAdditional(defaults) else { return nil }
        let connection = makeConnection(id: id)
        additional.append(connection)
        onConnect?(connection)
        return connection
    }

    /// Stops reading one additional machine and forgets its settings and its
    /// saved key. Usage already imported from it stays in reports, like a
    /// machine whose address was changed.
    ///
    /// The saved key is deleted FIRST. If that fails, nothing is forgotten:
    /// the machine, its stored id and its settings stay, `removalError` says
    /// why, and calling this again retries the deletion. Removing the id
    /// first would leave a key in the Keychain with no account handle to
    /// delete it by. Returns true once the machine is gone (or already was).
    @discardableResult
    func removeMachine(id: String) -> Bool {
        guard let connection = additional.first(where: { $0.id == id }) else { return true }
        guard connection.deleteKeyForRemoval() else { return false }
        additional.removeAll { $0.id == id }
        connection.client.usageSync?.stop()
        connection.client.stop()
        addressChecks[id] = nil
        PeerConnectionList.removeAdditional(defaults, id: id)
        onRemove?(id)
        return true
    }

    func connection(id: String) -> AdditionalPeerConnection? {
        additional.first { $0.id == id }
    }

    // MARK: - Saving a machine's addresses (#222)

    /// A row's note while its save is checked, or why it was refused.
    enum AddressCheck: Equatable {
        case checking
        case refused(String)
    }

    enum AddressSave: Equatable {
        case unchanged
        case saved
        /// Nothing was saved: the machine is already in the list (the text says as which).
        case refused(String)
        /// A newer save of the same row started while this one was checked; it decides.
        case superseded
        /// The row was removed while this save was checked.
        case removed
    }

    /// Per row (connection id): the note Settings shows under it.
    private(set) var addressChecks: [String: AddressCheck] = [:]
    @ObservationIgnored private var addressSaveGenerations: [String: Int] = [:]

    /// The first machine (`PeerConnectionList.primaryID`) or an added one.
    func client(connectionID: String) -> PeerStateClient? {
        connectionID == PeerConnectionList.primaryID ? primary : connection(id: connectionID)?.client
    }

    /// Every row, the first machine first, as `PeerAddressSave` sees it.
    func listedMachines() -> [PeerAddressSave.ListedMachine] {
        ([(PeerConnectionList.primaryID, primary)] + additional.map { ($0.id, $0.client) }).map { id, client in
            PeerAddressSave.ListedMachine(id: id, name: client.displayLabel, lanAddress: client.lanAddress,
                                          tailscaleAddress: client.address, enabled: client.enabled,
                                          identity: client.usageSync?.knownIdentity)
        }
    }

    /// The ONE way a machine's addresses are saved: Settings (every row and
    /// the first machine's fields) and the CLI (`peer address`, `settings
    /// set network.other-mac.*-address`). nil keeps that address. A machine
    /// already in the list, under the same address or (asked at Save) the
    /// same usage identity, is refused and nothing is saved
    /// (`PeerAddressSave.check`).
    func saveAddresses(connectionID id: String, lan: String?, tailscale: String?) async -> AddressSave {
        guard let client = client(connectionID: id) else { return .removed }
        let generation = (addressSaveGenerations[id] ?? 0) &+ 1
        addressSaveGenerations[id] = generation
        guard let request = PeerAddressSave.request(connectionID: id, currentLAN: client.lanAddress,
                                                    currentTailscale: client.address, lan: lan, tailscale: tailscale) else {
            addressChecks[id] = nil
            return .unchanged
        }
        addressChecks[id] = .checking
        // PR #226 round 1: every other row with no identity remembered for
        // its current addresses is asked by this Save itself, at the
        // addresses the Save read (a poll of that row that is running is
        // neither awaited nor a reason to skip it). Every answer carries the
        // address that gave it.
        let evidence = await PeerAddressSave.gather(
            request,
            list: { [weak self] in self?.listedMachines() ?? [] },
            probeAdded: { [weak client] addresses in await client?.usageSync?.probeInstallation(at: addresses) },
            probeListed: { [weak self] machine in
                await self?.client(connectionID: machine.id)?.usageSync?.probeIdentity(
                    lan: machine.lanAddress, tailscale: machine.tailscaleAddress)
            })
        // One step from here on, no await: a newer save of this row, the
        // row's removal, and the verdict on the list as it is now (an answer
        // from addresses a row no longer has counts for nothing).
        guard addressSaveGenerations[id] == generation else { return .superseded }
        guard let current = self.client(connectionID: id), current === client else {
            addressChecks[id] = nil
            return .removed
        }
        switch PeerAddressSave.verdict(request, evidence: evidence, list: listedMachines()) {
        case .refused(_, let message):
            addressChecks[id] = .refused(message)
            return .refused(message)
        case .save(let identity):
            addressChecks[id] = nil
            client.setLANAddress(request.lanAddress)
            client.setAddress(request.tailscaleAddress)
            // The old addresses' identity goes; the new one's, if read, stays.
            client.usageSync?.rememberSavedIdentity(identity)
            return .saved
        }
    }

    /// The dashboard window's cadence, for every machine.
    func setDashboardOpen(_ open: Bool) {
        dashboardOpen = open
        primary.dashboardIsOpen = open
        for connection in additional { connection.client.dashboardIsOpen = open }
    }

    /// True while any machine is being read (drives the rows' elapsed labels).
    var anyEnabled: Bool {
        primary.enabled || additional.contains { $0.client.enabled }
    }

    /// Cap this tool independently on each machine. Only additional
    /// machines need a tag, even when two machines send the same row id.
    func liveSessions(provider: SessionProvider) -> [PeerSession] {
        primary.liveSessions(provider: provider) + additional.flatMap { connection in
            PeerConnectionList.tagged(connection.client.liveSessions(provider: provider),
                                      connectionID: connection.id)
        }
    }

    /// Every additional machine's live rows, marked.
    var additionalVisibleSessions: [PeerSession] {
        additional.flatMap { PeerConnectionList.tagged($0.client.visibleSessions, connectionID: $0.id) }
    }

    /// The machine tag for one group of rows (`PeerConnectionList.groups`).
    func displayLabel(connectionID: String) -> String {
        connection(id: connectionID)?.client.displayLabel ?? primary.displayLabel
    }

    func displayLabel(for session: PeerSession) -> String {
        displayLabel(connectionID: PeerConnectionList.connectionID(of: session))
    }
}

/// One machine read besides the first (#94): its client and its outbound key.
@Observable
@MainActor
final class AdditionalPeerConnection: Identifiable {
    let id: String
    let client: PeerStateClient
    private(set) var tokenStored = false
    /// Settings handles an approval denial next to the connection status.
    /// Other errors (including invalid edits while denied) keep their note.
    private(set) var tokenNote: String?
    var tokenError: String? { tokenNote ?? credentials.errorMessage }
    private(set) var tokenReadStatus: PeerCredentialRecovery.Status = .missing
    @ObservationIgnored private var token: String?
    @ObservationIgnored private let credentials: PeerCredentialRecovery

    init(id: String, client: PeerStateClient, store: CachedSecretStore) {
        self.id = id
        self.client = client
        self.credentials = PeerCredentialRecovery(store: store)
        reloadToken()
        client.tokenProvider = { [weak self] in self?.token }
        client.credentialProblemProvider = { [weak self] in self?.credentialProblem }
    }

    /// Same wording rules as the first machine's key
    /// (`ExternalServicesController.peerCredentialProblem`).
    var credentialProblem: (status: String, message: String)? {
        switch tokenReadStatus {
        case .ready: return nil
        case .missing: return ("missing_key", "Save a peer-scoped key created on that machine to read it here.")
        case .approvalNeeded: return ("key_approval_needed", tokenError ?? "Approve the saved key in Keychain Access, then click Retry saved key.")
        case .unavailable: return ("key_unavailable", tokenError ?? "The saved key could not be read. Click Retry saved key after checking Keychain Access.")
        }
    }

    /// The name its usage is imported under: the name given here, else a
    /// Linux collector's hostname, else nil (the document's own name).
    var usageLabel: String? {
        PeerConnectionList.machineLabel(viewerName: client.localName, platform: client.state?.platform,
                                        reportedName: client.state?.machineName)
    }

    /// Imports this machine's usage document under this machine's name.
    func importUsage(_ body: Data, into scanner: SessionScanner?) async -> PeerUsageExchange.ImportReceipt {
        guard let scanner else { return .refused("app_closing") }
        // #138 (PR #219 round 2): recorded as THIS added connection, so its
        // rows never take the first machine's name, even with no name here.
        return await scanner.importPeerUsage(body, machineLabel: usageLabel,
                                             source: UsageLedgerMachineImport.Source.added(id))
    }

    private func reloadToken() {
        removalError = nil // a fresh look at the key supersedes an old removal failure
        credentials.reload()
        tokenStored = credentials.stored
        token = credentials.token
        tokenNote = credentials.status == .approvalNeeded ? nil : credentials.errorMessage
        tokenReadStatus = credentials.status
    }

    /// User-requested only, like `retrySavedPeerToken`: never prompts.
    func retrySavedToken() -> PeerCredentialRecovery.Status {
        let hadToken = token != nil
        reloadToken()
        // A second denial leaves the request unchanged. Keep any live
        // keyless snapshot and avoid sending another unauthenticated request.
        if hadToken || token != nil { client.credentialsDidChange() }
        return tokenReadStatus
    }

    /// Saves the key that machine created for this Mac (16–512 characters).
    @discardableResult
    func saveToken(_ text: String) -> Bool {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count >= 16 && value.utf8.count <= 512 else {
            tokenNote = "Enter the key from that machine (16–512 characters)."
            return false
        }
        do {
            try credentials.save(value)
            reloadToken()
            client.credentialsDidChange()
            return true
        } catch {
            token = nil
            // A failed save can leave no item (#231): say so, not "stored".
            tokenStored = credentials.stored
            tokenReadStatus = credentials.status
            tokenNote = SecretStoreError.safe(error).localizedDescription
            client.credentialsDidChange()
            return false
        }
    }

    /// Removes the saved key. The keys other machines use to read THIS Mac
    /// are untouched.
    @discardableResult
    func removeToken() -> Bool {
        do {
            try credentials.delete()
            reloadToken()
            client.credentialsDidChange()
            return true
        } catch {
            token = nil
            tokenReadStatus = credentials.status
            tokenNote = SecretStoreError.safe(error).localizedDescription
            client.credentialsDidChange()
            return false
        }
    }

    /// Why the last attempt to remove this machine kept it: its saved key
    /// could not be deleted. Cleared by a removal that succeeds.
    private(set) var removalError: String?

    /// Removing the machine also removes its saved key first. Nothing is
    /// removed when the key stays: the failure is recorded in `removalError`
    /// and the machine keeps the account it needs for a retry. A presence
    /// that is unknown (an unreadable item) counts as present.
    fileprivate func deleteKeyForRemoval() -> Bool {
        guard credentials.stored else {
            token = nil
            removalError = nil
            return true
        }
        do {
            try credentials.delete()
            token = nil
            removalError = nil
            return true
        } catch {
            let safe = SecretStoreError.safe(error)
            token = nil
            tokenReadStatus = credentials.status
            tokenNote = safe.localizedDescription
            let summary = String(localized: "The saved key could not be deleted, so this machine was kept and nothing was forgotten. Choose Remove machine again to retry.", bundle: VisualizerLocalization.bundle)
            removalError = summary + " " + safe.localizedDescription
            client.credentialsDidChange()
            return false
        }
    }
}
