import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// What Settings › Connections reads from and asks of the services
/// controller. `ExternalServicesController` is the one implementation in the
/// app; a test passes a fixture, so the pages render with synthetic values and
/// no listener, key file or Keychain item.
@MainActor
protocol ConnectionSettingsServices: AnyObject {
    var accessKeysRevision: Int { get }
    var accessKeySummaries: [AccessKeySummary] { get }
    var accessKeyRecoveryNote: String? { get }
    func createAccessKey(name: String, scopes: [AccessKeyScope], expiresAt: Date?) throws -> AccessKeyCreated
    func revokeAccessKey(name: String) throws -> AccessKeyRevocation
    func renameAccessKey(from old: String, to new: String) throws -> AccessKeySummary
    func validAccessKeyCount(for scope: AccessKeyScope) -> Int
    var requireKeyOnThisMac: Bool { get }
    func setRequireKeyOnThisMac(_ on: Bool) -> [AccessKeyScope]

    var dashboardEnabled: Bool { get }
    var dashboardReachable: Bool { get }
    var dashboardFailure: String? { get }
    var dashboardRemoteURLs: [ListenerURL] { get }
    var dashboardNetwork: DashboardNetworkSettings { get }
    var dashboardNetworkFailure: String? { get }
    var dashboardAddresses: [String] { get }
    func dashboardNetworkStatus(_ scope: DashboardNetworkScope) -> ListenerNetworkStatus
    func toggleDashboard()
    func openDashboardInBrowser() -> Bool
    func setDashboardLAN(_ enabled: Bool)
    func setDashboardRequireKeyOnLAN(_ enabled: Bool)
    func setDashboardTailscale(_ enabled: Bool)
    func setDashboardRequireKeyOnTailscale(_ enabled: Bool)

    var blobWorldEnabled: Bool { get }
    var blobWorldReachable: Bool { get }
    var blobWorldFailure: String? { get }
    var blobWorldPort: Int { get }
    var peerBlobsEnabled: Bool { get }
    func toggleBlobWorld()
    func togglePeerBlobs()

    var peerNetwork: PeerNetworkSettings { get }
    var peerServingActive: Bool { get }
    var peerServingFailure: String? { get }
    var peerNetworkFailure: String? { get }
    var peerShareSessionNames: Bool { get }
    func peerNetworkStatus(_ scope: DashboardNetworkScope) -> ListenerNetworkStatus
    func setPeerLAN(_ enabled: Bool)
    func setPeerRequireKeyOnLAN(_ enabled: Bool)
    func setPeerTailscale(_ enabled: Bool)
    func setPeerRequireKeyOnTailscale(_ enabled: Bool)
    func setPeerShareSessionNames(_ on: Bool)
    func setPeerServing(_ on: Bool)

    var peerTokenStored: Bool { get }
    var peerTokenError: String? { get }
    var peerTokenReadStatus: PeerCredentialRecovery.Status { get }
    func savePeerToken(_ text: String) -> Bool
    func removePeerToken() -> Bool
    func retrySavedPeerToken() -> Bool

    var commandLineTool: CommandLineToolCoordinator { get }
}

extension ExternalServicesController: ConnectionSettingsServices {
    var accessKeySummaries: [AccessKeySummary] { accessKeyList() }
    var accessKeyRecoveryNote: String? { accessKeys.recoveryNote }
}

/// The pages reached from Connections.
enum ConnectionPage: Hashable, Identifiable {
    case machine(String)
    case shareThisMac
    case webDashboard
    case blobWorld
    case agentAccess
    case accessKeys
    case selfHostedNames

    var id: String {
        switch self {
        case .machine(let id): "machine:\(id)"
        case .shareThisMac: "shareThisMac"
        case .webDashboard: "webDashboard"
        case .blobWorld: "blobWorld"
        case .agentAccess: "agentAccess"
        case .accessKeys: "accessKeys"
        case .selfHostedNames: "selfHostedNames"
        }
    }

    var title: String {
        switch self {
        case .machine: String(localized: "Other machines", bundle: VisualizerLocalization.bundle)
        case .shareThisMac: String(localized: "Share this Mac", bundle: VisualizerLocalization.bundle)
        case .webDashboard: String(localized: "Web dashboard", bundle: VisualizerLocalization.bundle)
        case .blobWorld: "Blob World"
        case .agentAccess: String(localized: "Agent access", bundle: VisualizerLocalization.bundle)
        case .accessKeys: String(localized: "Access keys", bundle: VisualizerLocalization.bundle)
        case .selfHostedNames: String(localized: "Self-hosted", bundle: VisualizerLocalization.bundle)
        }
    }
}

/// Settings › Connections (#65, #209): each machine is one row with its name
/// and state, its details one click away; sharing this Mac is one page; then
/// the web dashboard, Blob World, keys, agent access and self-hosted names;
/// the access log; and the longer help collapsed at the bottom. Every
/// connection is off until the owner turns it on.
struct ConnectionsSettingsView: View {
    let services: any ConnectionSettingsServices
    let peer: PeerStateClient
    /// #94: the machines read besides `peer`.
    let peers: PeerConnections
    /// Tests start on a page and skip work that reads this Mac.
    var initialPage: ConnectionPage? = nil
    var readsLocalState = true

    @AppStorage("peerShareNames") private var peerShareNames = false
    @State private var selectedPage: ConnectionPage?
    @State private var didApplyInitialPage = false
    /// The page Access keys was opened from, so its back row returns there.
    @State private var accessKeysReturn: ConnectionPage?
    @State private var keyCreationContext: AccessKeyCreationContext?
    @State private var showPeerAddressPrompt = false
    @State private var peerAddressDraft = ""
    @State private var peerLANAddressDraft = ""
    @State private var showClearAccessLogConfirmation = false
    @State private var accessEvents: [ServerAccessEvent] = []
    /// How many access events the opened log lists: a page at a time (#65).
    @State private var accessLogVisibleCount = ConnectionsSettingsView.accessLogPageSize

    var body: some View {
        content
            .onAppear {
                if !didApplyInitialPage {
                    didApplyInitialPage = true
                    selectedPage = initialPage
                }
            }
            .alert(String(localized: "Machine addresses", bundle: VisualizerLocalization.bundle), isPresented: $showPeerAddressPrompt) {
                TextField(String(localized: "Local network IP (e.g. 192.168.1.20)", bundle: VisualizerLocalization.bundle), text: $peerLANAddressDraft)
                TextField(String(localized: "Tailscale IP (e.g. 100.64.0.42)", bundle: VisualizerLocalization.bundle), text: $peerAddressDraft)
                Button(String(localized: "Cancel", bundle: VisualizerLocalization.bundle), role: .cancel) {}
                Button(String(localized: "Save", bundle: VisualizerLocalization.bundle)) {
                    // #222: refused when the machine is already in the list.
                    let (lan, tailscale) = (peerLANAddressDraft, peerAddressDraft)
                    Task { _ = await peers.saveAddresses(connectionID: PeerConnectionList.primaryID, lan: lan, tailscale: tailscale) }
                }
            } message: {
                Text(String(localized: "Enter that machine's IP addresses, not this Mac's. Both addresses must belong to the same computer. LAN is tried first, then Tailscale. Enable matching sharing on that machine.", bundle: VisualizerLocalization.bundle))
            }
            .sheet(item: $keyCreationContext) { context in
                AccessKeysCreateSheet(
                    existingNames: Set(accessKeyListing.map(\.name)), context: context,
                    create: { name, scopes, expiresAt in
                        let created = try services.createAccessKey(name: name, scopes: scopes, expiresAt: expiresAt)
                        return AccessKeysCreatedSecret(created, reach: dashboardReach)
                    },
                    close: { keyCreationContext = nil }
                )
                .themeRoot(brand: .visualizer, allowsSweep: false)
            }
            .confirmationDialog(String(localized: "Clear access log?", bundle: VisualizerLocalization.bundle), isPresented: $showClearAccessLogConfirmation) {
                Button(String(localized: "Clear access log", bundle: VisualizerLocalization.bundle), role: .destructive) {
                    ServerAccessLog.shared.clear()
                    accessEvents = ServerAccessLog.shared.recent()
                }
            } message: {
                Text(String(localized: "Removes recent dashboard and Other machines access events from this Mac.", bundle: VisualizerLocalization.bundle))
            }
    }

    @ViewBuilder
    private var content: some View {
        switch selectedPage {
        case .machine(let id)?:
            connectionPage(peerMachineTitle(id)) {
                if id == PeerConnectionList.primaryID {
                    firstMachineSection
                } else if let connection = peers.connection(id: id) {
                    AdditionalMachineDetail(peers: peers, connection: connection) {
                        withAnimation(.snappy(duration: 0.15)) { selectedPage = nil }
                    }
                }
            }
        case .shareThisMac?:
            connectionPage(ConnectionPage.shareThisMac.title) { sharingSection }
        case .webDashboard?:
            connectionPage(ConnectionPage.webDashboard.title) { webDashboardSection }
        case .blobWorld?:
            connectionPage(ConnectionPage.blobWorld.title) { blobWorldSection }
        case .agentAccess?:
            connectionPage(ConnectionPage.agentAccess.title) {
                CommandLineToolSettingsView(coordinator: services.commandLineTool, refreshesOnAppear: readsLocalState)
            }
        case .accessKeys?:
            connectionPage(ConnectionPage.accessKeys.title, back: accessKeysReturn) { accessKeysPage }
        case .selfHostedNames?:
            connectionPage(ConnectionPage.selfHostedNames.title) { SelfHostedNamesSettingsView(loadsLedger: readsLocalState) }
        case nil:
            connectionList
        }
    }

    // MARK: The list

    private var connectionList: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup(title: String(localized: "Other machines", bundle: VisualizerLocalization.bundle)) {
                SettingsSwitchRow(
                    title: String(localized: "Other machines", bundle: VisualizerLocalization.bundle),
                    icon: "laptopcomputer.and.arrow.down",
                    isOn: peerBinding
                )
                if peer.enabled {
                    SettingsRowDivider()
                    SettingsNavigationRow(title: peerMachineTitle(PeerConnectionList.primaryID),
                                          icon: "desktopcomputer", status: peerStatus) {
                        open(.machine(PeerConnectionList.primaryID))
                    }
                }
                // #94: more machines, listed after the first. Hidden while
                // the switch is off and none was added.
                ForEach(peers.additional) { connection in
                    SettingsRowDivider()
                    SettingsNavigationRow(title: peerMachineTitle(connection.id), icon: "server.rack",
                                          status: AdditionalMachineDetail.status(connection)) {
                        open(.machine(connection.id))
                    }
                }
                if peer.enabled || !peers.additional.isEmpty {
                    SettingsRowDivider()
                    HStack {
                        Spacer()
                        // #125: always available; any number of machines.
                        Button(String(localized: "Add machine", bundle: VisualizerLocalization.bundle)) {
                            if let added = peers.addMachine() { open(.machine(added.id)) }
                        }
                        .settingsActionButton()
                    }
                    .padding(.vertical, 7)
                }
                if peer.enabled {
                    SettingsRowDivider()
                    SettingsNavigationRow(title: ConnectionPage.shareThisMac.title, icon: "square.and.arrow.up",
                                          status: sharingStatus) {
                        open(.shareThisMac)
                    }
                }
            }
            SettingsGroup {
                SettingsNavigationRow(title: ConnectionPage.webDashboard.title, icon: "globe", status: dashboardStatus) {
                    open(.webDashboard)
                }
                SettingsRowDivider()
                SettingsNavigationRow(title: "Blob World", icon: "circle.hexagongrid.fill", status: blobWorldStatus) {
                    open(.blobWorld)
                }
                SettingsRowDivider()
                SettingsNavigationRow(title: ConnectionPage.accessKeys.title, icon: "key",
                                      status: AccessKeysWording.listStatus(accessKeyListing, now: Date())) {
                    openAccessKeys(from: nil)
                }
                SettingsRowDivider()
                SettingsNavigationRow(title: ConnectionPage.agentAccess.title, icon: "terminal", status: agentAccessStatus) {
                    open(.agentAccess)
                }
                SettingsRowDivider()
                SettingsNavigationRow(title: ConnectionPage.selfHostedNames.title, icon: "server.rack") {
                    open(.selfHostedNames)
                }
            }
            accessLogSection
            SettingsGuide(topics: [
                (String(localized: "Guided setup", bundle: VisualizerLocalization.bundle),
                 String(localized: "1. On the machine to view, enable Other machines (or run the Linux collector) and allow LAN or Tailscale. 2. Here, enter that machine's matching IP. 3. Check Receiving. If approved device/key protection is on there, create a peer key there and save it here. No Web dashboard is needed for this link.", bundle: VisualizerLocalization.bundle)),
                (String(localized: "Connection details", bundle: VisualizerLocalization.bundle),
                 VisualizerLocalization.format("Connected means a fresh snapshot from that machine reached this display. Usage refreshes separately. LAN and Tailscale are two routes to the same machine; LAN is tried first. Local Blob World on/off does not stop Other machines sharing. Other machines port: %@", VisualizerLocalization.argument(PeerRules.appStatePort))),
                (String(localized: "Older-version compatibility", bundle: VisualizerLocalization.bundle), ConnectionKeyNotes.pairing),
            ])
        }
    }

    private func open(_ page: ConnectionPage) {
        withAnimation(.snappy(duration: 0.15)) { selectedPage = page }
    }

    /// Access keys opens from the list and from the Web dashboard and Share
    /// this Mac pages; its back row returns to where it was opened.
    private func openAccessKeys(from page: ConnectionPage?) {
        accessKeysReturn = page
        open(.accessKeys)
    }

    /// A page: the way back, then its groups. The first group names the
    /// page, so the page adds no second title.
    private func connectionPage<Content: View>(_ title: String, back: ConnectionPage? = nil,
                                               @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsBackRow(title: back?.title ?? String(localized: "Connections", bundle: VisualizerLocalization.bundle)) {
                withAnimation(.snappy(duration: 0.15)) { selectedPage = back }
            }
            content()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    /// A machine's name and platform, as every list titles it (`PeerMachineNaming`).
    private func peerMachineTitle(_ id: String) -> String {
        if id == PeerConnectionList.primaryID {
            return PeerMachineNaming.listTitle(name: peer.displayLabel, platform: peer.state?.platform, hasSnapshot: peer.state != nil)
        }
        guard let client = peers.connection(id: id)?.client else { return ConnectionPage.machine(id).title }
        return PeerMachineNaming.listTitle(name: client.displayLabel, platform: client.state?.platform, hasSnapshot: client.state != nil)
    }

    // MARK: Access keys

    /// Active and expired keys, never a secret. Reading `accessKeysRevision`
    /// ties the list to key changes (from here or from the CLI).
    private var accessKeyListing: [AccessKeySummary] {
        _ = services.accessKeysRevision
        return services.accessKeySummaries
    }

    /// The page itself is `AccessKeysSettingsView`; this wires its actions to
    /// the one key list. A new key's secret passes straight through to the
    /// create sheet's own state and is kept nowhere here.
    private var accessKeysPage: some View {
        AccessKeysSettingsView(
            keys: accessKeyListing,
            requireKeyOnThisMac: services.requireKeyOnThisMac,
            creationContext: accessKeysReturn == .shareThisMac ? .otherMac : (accessKeysReturn == .webDashboard ? .webDashboard : .accessKeys),
            recoveryNote: services.accessKeyRecoveryNote,
            now: Date(),
            actions: AccessKeysSettingsActions(
                create: { name, scopes, expiresAt in
                    let created = try services.createAccessKey(name: name, scopes: scopes, expiresAt: expiresAt)
                    // Read after the create: the listeners rebind before it returns.
                    return AccessKeysCreatedSecret(created, reach: dashboardReach)
                },
                revoke: { name in _ = try services.revokeAccessKey(name: name) },
                rename: { old, new in _ = try services.renameAccessKey(from: old, to: new) },
                setRequireKeyOnThisMac: { on in _ = services.setRequireKeyOnThisMac(on) }
            )
        )
    }

    /// Where a phone can open the dashboard now, or why it can't yet.
    private var dashboardReach: AccessKeysDashboardReach {
        AccessKeysDashboardReach.make(
            dashboardEnabled: services.dashboardEnabled,
            dashboardRunning: services.dashboardReachable,
            dashboardFailure: services.dashboardFailure,
            urls: services.dashboardRemoteURLs,
            statuses: [services.dashboardNetworkStatus(.lan), services.dashboardNetworkStatus(.tailscale)]
        )
    }

    /// #192: the command-line tool is on by default; the row says whether
    /// it is linked.
    private var agentAccessStatus: SettingsStatus {
        switch services.commandLineTool.state {
        case .linked:
            return SettingsStatus(text: String(localized: "On", bundle: VisualizerLocalization.bundle), tone: .good,
                                  help: CommandLineToolLink.displayPath)
        case .otherCopy, .foreign:
            return SettingsStatus(text: String(localized: "Another copy", bundle: VisualizerLocalization.bundle), tone: .warning)
        case .missing:
            return SettingsStatus(text: String(localized: "Off", bundle: VisualizerLocalization.bundle), tone: .off)
        }
    }

    // MARK: The first machine

    /// The first machine this Mac views: where it is, and the key it gave
    /// this Mac (outbound).
    @ViewBuilder
    private var firstMachineSection: some View {
        SettingsGroup(title: peerMachineTitle(PeerConnectionList.primaryID)) {
            SettingsControlRow(title: String(localized: "Receiving", bundle: VisualizerLocalization.bundle)) {
                SettingsStatusLine(status: peerStatus)
            }
            PeerReadWarning(client: peer)
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Name for this machine", bundle: VisualizerLocalization.bundle)) {
                TextField(String(localized: "e.g. Office Mac", bundle: VisualizerLocalization.bundle),
                          text: Binding(get: { peer.localName }, set: { peer.setLocalName($0) }))
                    .textFieldStyle(.themed)
                    .frame(width: 150)
                    .help(String(localized: "Shown on this Mac next to this machine's sessions and limits. Empty shows the name a Linux collector reports, else Other machine.", bundle: VisualizerLocalization.bundle))
                    .accessibilityLabel(String(localized: "Name for this machine", bundle: VisualizerLocalization.bundle))
            }
            SettingsRowDivider()
            SettingsValueRow(title: String(localized: "LAN IP", bundle: VisualizerLocalization.bundle),
                             value: peer.lanAddress.isEmpty ? String(localized: "Not entered", bundle: VisualizerLocalization.bundle) : peer.lanAddress)
            SettingsRowDivider()
            SettingsValueRow(title: String(localized: "Tailscale IP", bundle: VisualizerLocalization.bundle),
                             value: peer.address.isEmpty ? String(localized: "Not entered", bundle: VisualizerLocalization.bundle) : peer.address)
            HStack {
                Spacer()
                Button(String(localized: "Edit addresses…", bundle: VisualizerLocalization.bundle)) {
                    peerLANAddressDraft = peer.lanAddress
                    peerAddressDraft = peer.address
                    showPeerAddressPrompt = true
                }
                .settingsActionButton()
            }
            .padding(.bottom, 7)
            SettingsRowDivider()
            OtherMacOutboundKeyRow(
                stored: services.peerTokenStored,
                save: { _ = services.savePeerToken($0) },
                remove: { _ = services.removePeerToken() }
            )
            if services.peerTokenStored {
                SettingsControlRow(title: String(localized: "Saved key", bundle: VisualizerLocalization.bundle)) {
                    Button(String(localized: "Retry saved key", bundle: VisualizerLocalization.bundle)) { _ = services.retrySavedPeerToken() }
                        .settingsActionButton()
                }
            }
        }
        if let error = services.peerTokenError { SettingsNote(error, tint: .orange) }
        AddressCheckNote(check: peers.addressChecks[PeerConnectionList.primaryID])
        // #139: one error only when every path failed; while one path
        // answers, a skipped path is a quiet detail line.
        if peer.freshness == .live, let note = peer.pathNote {
            SettingsNote(note)
        }
        if peer.freshness == .unreachable && peer.hasFinishedRound && peer.credentialProblem == nil && !peer.authenticationRefused && (!peer.address.isEmpty || !peer.lanAddress.isEmpty) {
            SettingsNote(
                String(localized: "No response from this machine. Make sure Visualizer or its collector is running there with sharing turned on.", bundle: VisualizerLocalization.bundle),
                tint: .orange
            )
            .help(peer.lastError ?? "")
        }
        if peer.authenticationRefused && peer.credentialProblem == nil, let error = peer.lastError {
            SettingsNote(error, tint: .orange)
        }
        if let usage = peer.usageSync, let text = usage.statusText {
            switch usage.status {
            case .failed, .peerNeedsUpdate:
                SettingsNote(text, tint: .orange)
            default:
                SettingsNote(text)
            }
        }
    }

    // MARK: Share this Mac

    private var sharingStatus: SettingsStatus {
        ConnectionKeyNotes.sharingStatus(
            [services.peerNetworkStatus(.lan), services.peerNetworkStatus(.tailscale)],
            servingActive: services.peerServingActive,
            failure: services.peerServingFailure ?? services.peerNetworkFailure)
    }

    /// Incoming access to this Mac: its networks, what it shares, its
    /// addresses and the keys it accepts (s113: one switch, both directions).
    @ViewBuilder
    private var sharingSection: some View {
        SettingsGroup(title: ConnectionPage.shareThisMac.title) {
            SettingsControlRow(title: String(localized: "Sharing", bundle: VisualizerLocalization.bundle)) {
                SettingsStatusLine(status: sharingStatus)
                    .help(String(localized: "Ready means this Mac can be read, not that another machine is displaying it.", bundle: VisualizerLocalization.bundle))
            }
            SettingsRowDivider()
            SettingsSwitchRow(title: String(localized: "Allow LAN", bundle: VisualizerLocalization.bundle),
                icon: "wifi", isOn: Binding(get: { services.peerNetwork.lan }, set: { services.setPeerLAN($0) }),
                accessibilityName: String(localized: "Other machines local network", bundle: VisualizerLocalization.bundle))
            SettingsRowDivider()
            SettingsSwitchRow(title: String(localized: "Require approved device/key on LAN", bundle: VisualizerLocalization.bundle),
                isOn: Binding(get: { services.peerNetwork.requireKeyOnLAN }, set: { services.setPeerRequireKeyOnLAN($0) }))
            SettingsRowDivider()
            SettingsSwitchRow(title: String(localized: "Allow Tailscale", bundle: VisualizerLocalization.bundle),
                icon: "network", isOn: Binding(get: { services.peerNetwork.tailscale }, set: { services.setPeerTailscale($0) }),
                accessibilityName: String(localized: "Other machines Tailscale", bundle: VisualizerLocalization.bundle))
            SettingsRowDivider()
            SettingsSwitchRow(title: String(localized: "Require approved device/key on Tailscale", bundle: VisualizerLocalization.bundle),
                isOn: Binding(get: { services.peerNetwork.requireKeyOnTailscale }, set: { services.setPeerRequireKeyOnTailscale($0) }))
            SettingsRowDivider()
            SettingsSwitchRow(title: String(localized: "Share session names", bundle: VisualizerLocalization.bundle),
                isOn: Binding(get: { services.peerShareSessionNames }, set: { services.setPeerShareSessionNames($0) }))
            SettingsRowDivider()
            // Usage labels only, never paths or raw session identities.
            SettingsSwitchRow(title: String(localized: "Share profile and project names", bundle: VisualizerLocalization.bundle),
                isOn: $peerShareNames)
            SettingsRowDivider()
            SettingsValueRow(title: String(localized: "This Mac LAN address", bundle: VisualizerLocalization.bundle),
                             value: sharingAddress(.lan))
            SettingsRowDivider()
            SettingsValueRow(title: String(localized: "This Mac Tailscale address", bundle: VisualizerLocalization.bundle),
                             value: sharingAddress(.tailscale))
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Key for a machine that views this Mac", bundle: VisualizerLocalization.bundle)) {
                Button(String(localized: "Create key…", bundle: VisualizerLocalization.bundle)) { keyCreationContext = .otherMac }
                    .settingsActionButton()
            }
            SettingsRowDivider()
            OtherMacAcceptedKeysRow(count: peerKeyCount) {
                openAccessKeys(from: .shareThisMac)
            }
        }
        ForEach(ConnectionKeyNotes.closedNetworks(
            [services.peerNetworkStatus(.lan), services.peerNetworkStatus(.tailscale)],
            noKeyHint: ConnectionKeyNotes.otherMacNoKeyHint
        ), id: \.self) { note in
            SettingsNote(note, tint: .orange)
        }
        if services.peerNetwork.lan {
            SettingsNote(String(localized: "Local network sharing uses unencrypted HTTP. A key restricts who can read, but does not hide traffic on this network.", bundle: VisualizerLocalization.bundle), tint: .orange)
        }
        if let error = services.peerNetworkFailure { SettingsNote(error, tint: .orange) }
        // Pairing is two-way: the same switch also shares this Mac's
        // sessions with the peer. Surface that half's health here.
        if let failure = services.peerServingFailure {
            SettingsNote(String(localized: "This Mac can't share its sessions right now.", bundle: VisualizerLocalization.bundle), tint: .orange)
                .help(failure)
        }
    }

    /// Only addresses actually accepting peer reads, never a destination IP.
    private func sharingAddress(_ network: DashboardNetworkScope) -> String {
        let addresses = services.peerNetworkStatus(network).addresses
        return addresses.isEmpty
            ? String(localized: "Not listening", bundle: VisualizerLocalization.bundle)
            : addresses.joined(separator: ", ")
    }

    // MARK: Web dashboard

    private var webDashboardSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup {
                SettingsSwitchRow(title: String(localized: "Web dashboard", bundle: VisualizerLocalization.bundle),
                                  detail: "localhost:8077", status: dashboardStatus, icon: "globe", isOn: dashboardBinding)
                if services.dashboardReachable {
                    SettingsRowDivider()
                    HStack {
                        Spacer()
                        Button(String(localized: "Open in browser", bundle: VisualizerLocalization.bundle)) { services.openDashboardInBrowser() }
                            .settingsActionButton()
                    }
                    .padding(.vertical, 7)
                }
            }
            if let failure = services.dashboardFailure {
                SettingsNote(failure, tint: .orange)
            }
            if services.dashboardEnabled {
                SettingsGroup(title: String(localized: "Other devices", bundle: VisualizerLocalization.bundle)) {
                    SettingsSwitchRow(title: String(localized: "Local network (Wi-Fi/LAN)", bundle: VisualizerLocalization.bundle),
                                      icon: "wifi",
                                      isOn: Binding(get: { services.dashboardNetwork.lan }, set: { services.setDashboardLAN($0) }))
                    SettingsRowDivider()
                    SettingsSwitchRow(title: String(localized: "Require approved device/key on LAN", bundle: VisualizerLocalization.bundle),
                        isOn: Binding(get: { services.dashboardNetwork.requireKeyOnLAN }, set: { services.setDashboardRequireKeyOnLAN($0) }))
                    SettingsRowDivider()
                    SettingsSwitchRow(title: "Tailscale",
                                      detail: String(localized: "Allow your tailnet devices without a key by default", bundle: VisualizerLocalization.bundle),
                                      icon: "network",
                                      isOn: Binding(get: { services.dashboardNetwork.tailscale }, set: { services.setDashboardTailscale($0) }))
                    SettingsRowDivider()
                    SettingsSwitchRow(title: String(localized: "Require approved device/key on Tailscale", bundle: VisualizerLocalization.bundle),
                        isOn: Binding(get: { services.dashboardNetwork.requireKeyOnTailscale }, set: { services.setDashboardRequireKeyOnTailscale($0) }))
                    SettingsRowDivider()
                    SettingsControlRow(title: String(localized: "New dashboard key", bundle: VisualizerLocalization.bundle)) {
                        Button(String(localized: "Create key…", bundle: VisualizerLocalization.bundle)) { keyCreationContext = .webDashboard }
                            .settingsActionButton()
                    }
                    SettingsRowDivider()
                    DashboardKeysRow(
                        count: dashboardKeyCount,
                        networkWanted: (services.dashboardNetwork.lan && services.dashboardNetwork.requireKeyOnLAN) ||
                            (services.dashboardNetwork.tailscale && services.dashboardNetwork.requireKeyOnTailscale)
                    ) {
                        openAccessKeys(from: .webDashboard)
                    }
                }
                if let failure = services.dashboardNetworkFailure {
                    SettingsNote(failure, tint: .orange)
                }
                // Each wanted network that is still closed says why, from the
                // listener's own reason ("Create a key first."); that reason
                // replaces the generic "no address" line below.
                let closedNotes = ConnectionKeyNotes.closedNetworks(
                    [services.dashboardNetworkStatus(.lan), services.dashboardNetworkStatus(.tailscale)],
                    noKeyHint: ConnectionKeyNotes.dashboardNoKeyHint
                )
                ForEach(closedNotes, id: \.self) { note in
                    SettingsNote(note, tint: .orange)
                }
                if services.dashboardNetwork.lan {
                    SettingsNote(String(localized: "Local network sharing uses unencrypted HTTP. A key restricts who can read, but does not hide traffic on this network.", bundle: VisualizerLocalization.bundle), tint: .orange)
                }
                if services.dashboardReachable {
                    if services.dashboardAddresses.isEmpty && closedNotes.isEmpty
                        && (services.dashboardNetwork.lan || services.dashboardNetwork.tailscale) {
                        SettingsNote(String(localized: "No matching network address is available yet.", bundle: VisualizerLocalization.bundle))
                    }
                    ForEach(services.dashboardAddresses, id: \.self) { address in
                        let host = address.contains(":") ? "[\(address)]" : address
                        Text(VisualizerLocalization.format("Open on another device: http://%@:8077/", VisualizerLocalization.argument(host)))
                            .font(.caption).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                SettingsGuide(topics: [
                    (String(localized: "Which Mac runs it", bundle: VisualizerLocalization.bundle),
                     String(localized: "Enable this only on the Mac hosting the browser dashboard. Another Mac viewing that dashboard does not need its own dashboard enabled. Devices on a key-required network sign in at /login.", bundle: VisualizerLocalization.bundle)),
                ])
            }
        }
    }

    // MARK: Access log

    private static let accessLogPageSize = 10
    /// The most the log lists here; the full log stays on disk.
    private static let accessLogLimit = 50

    /// One summary row, collapsed by default (#65). Opened, it shows Refresh
    /// / Clear and the latest 10 rows, with Show more up to 50.
    private var accessLogSection: some View {
        SettingsGroup {
            SettingsDisclosureRow(
                title: String(localized: "Access log", bundle: VisualizerLocalization.bundle),
                icon: "list.bullet.rectangle",
                summary: ServerAccessLogPresentation.summary(accessEvents, now: Date())
            ) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Button(String(localized: "Refresh", bundle: VisualizerLocalization.bundle)) { accessEvents = ServerAccessLog.shared.recent() }
                            .settingsActionButton()
                        Button(String(localized: "Clear", bundle: VisualizerLocalization.bundle)) { showClearAccessLogConfirmation = true }
                            .settingsActionButton()
                            .disabled(accessEvents.isEmpty)
                        Spacer()
                    }
                    .padding(.vertical, 4)
                    if accessEvents.isEmpty {
                        SettingsNote(String(localized: "No requests yet.", bundle: VisualizerLocalization.bundle))
                    } else {
                        let now = Date()
                        ForEach(Array(accessEvents.prefix(min(accessLogVisibleCount, Self.accessLogLimit)).enumerated()), id: \.offset) { _, event in
                            AccessLogEventRow(event: event, now: now)
                        }
                        let listed = min(accessLogVisibleCount, Self.accessLogLimit, accessEvents.count)
                        if accessEvents.count > listed {
                            HStack(spacing: 8) {
                                SettingsNote(VisualizerLocalization.format("Showing the latest %@ of %@ events.", VisualizerLocalization.argument(listed), VisualizerLocalization.argument(accessEvents.count)))
                                if listed < Self.accessLogLimit {
                                    Button(String(localized: "Show more", bundle: VisualizerLocalization.bundle)) { accessLogVisibleCount += Self.accessLogPageSize }
                                        .settingsActionButton()
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
        }
        .onAppear {
            guard readsLocalState else { return }
            accessEvents = ServerAccessLog.shared.recent()
            accessLogVisibleCount = Self.accessLogPageSize
        }
    }

    // MARK: Blob World

    private var blobWorldSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsGroup {
                SettingsSwitchRow(title: "Blob World", status: blobWorldStatus, icon: "circle.hexagongrid.fill", isOn: blobWorldBinding)
                    .help(VisualizerLocalization.format("Runs inside Visualizer on port %@", VisualizerLocalization.argument(services.blobWorldPort)))
                if services.blobWorldEnabled {
                    SettingsRowDivider()
                    SettingsSwitchRow(title: String(localized: "Other machines' blobs", bundle: VisualizerLocalization.bundle),
                                      icon: "laptopcomputer", isOn: peerBlobsBinding)
                }
            }
            if services.blobWorldEnabled {
                // A real privacy consequence (AGENTS.md: Blob World is exempt from keys).
                SettingsNote(String(localized: "While it is on, programs on this Mac can read its session state without a key.", bundle: VisualizerLocalization.bundle))
            }
        }
    }

    // MARK: Statuses and bindings

    /// Valid keys per listener. Reading `accessKeysRevision` ties the count to
    /// the key list, so the row updates when a key is created or revoked.
    private var dashboardKeyCount: Int {
        _ = services.accessKeysRevision
        return services.validAccessKeyCount(for: .dashboard)
    }

    private var peerKeyCount: Int {
        _ = services.accessKeysRevision
        return services.validAccessKeyCount(for: .peer)
    }

    private var dashboardStatus: SettingsStatus {
        guard services.dashboardEnabled else { return SettingsStatus(text: String(localized: "Off", bundle: VisualizerLocalization.bundle), tone: .off) }
        if services.dashboardReachable { return SettingsStatus(text: String(localized: "Running", bundle: VisualizerLocalization.bundle), tone: .good) }
        return SettingsStatus(text: String(localized: "Couldn't start", bundle: VisualizerLocalization.bundle), tone: .warning,
                              help: services.dashboardFailure ?? String(localized: "Dashboard is unavailable", bundle: VisualizerLocalization.bundle))
    }

    private var blobWorldStatus: SettingsStatus {
        let port = VisualizerLocalization.format("Built into Visualizer · port %@", VisualizerLocalization.argument(services.blobWorldPort))
        guard services.blobWorldEnabled else { return SettingsStatus(text: String(localized: "Off", bundle: VisualizerLocalization.bundle), tone: .off, help: port) }
        if services.blobWorldReachable { return SettingsStatus(text: String(localized: "Running", bundle: VisualizerLocalization.bundle), tone: .good, help: port) }
        if let failure = services.blobWorldFailure {
            return SettingsStatus(text: String(localized: "Couldn't start", bundle: VisualizerLocalization.bundle), tone: .warning, help: failure)
        }
        return SettingsStatus(text: String(localized: "Starting…", bundle: VisualizerLocalization.bundle), tone: .warning, help: port)
    }

    private var peerStatus: SettingsStatus {
        guard peer.enabled else { return SettingsStatus(text: String(localized: "Off", bundle: VisualizerLocalization.bundle), tone: .off) }
        if peer.address.isEmpty && peer.lanAddress.isEmpty { return SettingsStatus(text: String(localized: "No address set", bundle: VisualizerLocalization.bundle), tone: .warning) }
        if peer.addressIsInvalid { return SettingsStatus(text: String(localized: "Invalid IP address", bundle: VisualizerLocalization.bundle), tone: .warning) }
        if let problem = peer.credentialProblem {
            let title = services.peerTokenReadStatus == .missing ? String(localized: "Key needed", bundle: VisualizerLocalization.bundle)
                : services.peerTokenReadStatus == .approvalNeeded ? String(localized: "Keychain approval needed", bundle: VisualizerLocalization.bundle) : String(localized: "Saved key unavailable", bundle: VisualizerLocalization.bundle)
            return SettingsStatus(text: title, tone: .warning, help: problem.message)
        }
        if peer.authenticationRefused { return SettingsStatus(text: String(localized: "Key refused", bundle: VisualizerLocalization.bundle), tone: .warning, help: peer.lastError) }
        switch peer.freshness {
        case .live: return SettingsStatus(text: PeerPathRules.connectedText(via: peer.activeNetwork), tone: .good, help: peer.activeAddress)
        case .stale: return SettingsStatus(text: String(localized: "Out of date", bundle: VisualizerLocalization.bundle), tone: .warning, help: String(localized: "That machine answers, but its data stopped updating.", bundle: VisualizerLocalization.bundle))
        case .unreachable:
            guard peer.hasFinishedRound else { return SettingsStatus(text: String(localized: "Checking…", bundle: VisualizerLocalization.bundle), tone: .warning) }
            return SettingsStatus(text: String(localized: "Can't reach", bundle: VisualizerLocalization.bundle), tone: .warning, help: peer.lastError ?? peer.activeAddress)
        }
    }

    private var dashboardBinding: Binding<Bool> {
        Binding(get: { services.dashboardEnabled }, set: { _ in services.toggleDashboard() })
    }

    private var blobWorldBinding: Binding<Bool> {
        Binding(get: { services.blobWorldEnabled }, set: { _ in services.toggleBlobWorld() })
    }

    private var peerBlobsBinding: Binding<Bool> {
        Binding(get: { services.peerBlobsEnabled }, set: { _ in services.togglePeerBlobs() })
    }

    /// One switch, both directions (s113): poll the other Mac AND share this
    /// Mac's sessions with it.
    private var peerBinding: Binding<Bool> {
        Binding(get: { peer.enabled }, set: { _ in
            peer.toggle()
            services.setPeerServing(peer.enabled)
        })
    }
}
