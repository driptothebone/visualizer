import SwiftUI
import ClaudeVisualizerCore

/// A local read has its own result. Only the peer's response can establish
/// that the machine is connected. Never keep a key or a backend error here.
struct PeerKeyRetryReceipt: Equatable {
    let status: PeerCredentialRecovery.Status
    let checkedAt: Date

    var result: SettingsStatus {
        switch status {
        case .ready: SettingsStatus(text: String(localized: "Key read again", bundle: VisualizerLocalization.bundle), tone: .good)
        case .approvalNeeded: SettingsStatus(text: String(localized: "Keychain still blocks access", bundle: VisualizerLocalization.bundle), tone: .warning)
        case .unavailable: SettingsStatus(text: String(localized: "Couldn’t read the saved key", bundle: VisualizerLocalization.bundle), tone: .warning)
        case .missing: SettingsStatus(text: String(localized: "No saved key found", bundle: VisualizerLocalization.bundle), tone: .warning)
        }
    }
}

/// Kept in the hierarchy even if the key disappears during the read, so
/// that the person can still see the result of that click.
struct PeerKeyRetryRow: View {
    let machineID: String
    let status: PeerCredentialRecovery.Status
    let retry: () -> PeerCredentialRecovery.Status
    @State var receipt: PeerKeyRetryReceipt?
    @State private var showHelp = false

    #if DEBUG
    /// The in-process click test uses the real button position at each
    /// theme's font size. No hard-coded click coordinates or external UI.
    struct ButtonFrame: PreferenceKey {
        static var defaultValue: CGRect? { nil }
        static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
            if let frame = nextValue(), !frame.isEmpty { value = frame }
        }
    }
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if status == .approvalNeeded || status == .unavailable {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actions }
                    VStack(alignment: .leading, spacing: 6) { actions }
                }
                .popover(isPresented: $showHelp) {
                    PeerKeyAccessHelp(machineID: machineID)
                }
                .padding(.bottom, 4)
            }
            if let receipt, receipt.status == status {
                HStack(spacing: 8) {
                    SettingsStatusLine(status: receipt.result)
                    Spacer(minLength: 0)
                    Text(receipt.checkedAt.formatted(date: .omitted, time: .standard))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("peer-key-retry-result")
                .id(receipt.checkedAt)
                .padding(.bottom, 7)
            }
        }
        .onChange(of: status) { _, current in
            if receipt?.status != current { receipt = nil }
        }
    }

    @ViewBuilder
    private var actions: some View {
        Button(String(localized: "Retry saved key", bundle: VisualizerLocalization.bundle)) {
            let read = PeerKeyRetryReceipt(status: retry(), checkedAt: Date())
            withAnimation(.easeInOut(duration: 0.16)) { receipt = read }
            AccessibilityNotification.Announcement(read.result.text).post()
        }
        .settingsActionButton()
        .accessibilityIdentifier("peer-key-retry")
        #if DEBUG
        .background(GeometryReader { proxy in
            Color.clear.preference(key: ButtonFrame.self, value: proxy.frame(in: .global))
        })
        #endif
        Button(String(localized: "Keychain help", bundle: VisualizerLocalization.bundle)) { showHelp = true }
            .settingsActionButton()
    }
}

/// The search term is the login item's account label, unique to this
/// machine. Only the explicit copy action puts it on the pasteboard.
struct PeerKeyAccessHelp: View {
    let machineID: String
    @State private var copied = false
    @State private var openFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: String(localized: "Allow this copy of visualizer", bundle: VisualizerLocalization.bundle))
            SettingsNote(String(localized: "If macOS offers Passwords, choose Open Keychain Access. In the login keychain, search for the copied account name and open this item.", bundle: VisualizerLocalization.bundle))
            Text(verbatim: PeerConnectionList.keychainService)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
            Button(copied ? String(localized: "Account name copied", bundle: VisualizerLocalization.bundle)
                          : String(localized: "Copy account name", bundle: VisualizerLocalization.bundle)) {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                copied = pasteboard.setString(PeerConnectionList.keychainAccount(for: machineID), forType: .string)
            }
            .settingsActionButton()
            Button(String(localized: "Open Keychain Access", bundle: VisualizerLocalization.bundle)) {
                // Only open the system utility, including its earlier location.
                let locations = ["/System/Library/CoreServices/Applications", "/System/Applications/Utilities"]
                openFailed = !locations.contains { directory in
                    let url = URL(fileURLWithPath: directory).appendingPathComponent("Keychain Access.app")
                    return Bundle(url: url)?.bundleIdentifier == "com.apple.keychainaccess" && NSWorkspace.shared.open(url)
                }
            }
            .settingsActionButton()
            if openFailed {
                SettingsNote(String(localized: "Open Keychain Access from Spotlight.", bundle: VisualizerLocalization.bundle), tint: .orange)
            }
            SettingsNote(String(localized: "In Access Control, if visualizer is already listed, remove only that app with −, save, then reopen the item. Keep the key.", bundle: VisualizerLocalization.bundle))
            SettingsNote(String(localized: "Use + to add the running copy of visualizer. Save Changes, then return here and choose Retry saved key.", bundle: VisualizerLocalization.bundle))
            Button(String(localized: "Show visualizer in Finder", bundle: VisualizerLocalization.bundle)) {
                NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
            }
            .settingsActionButton()
        }
        .padding(14)
        .frame(width: 310, alignment: .leading)
    }
}

/// Connections › one machine read BESIDES the first one (#94, #209): a second
/// Mac or a Linux collector, with its own switch, name, addresses and key, and
/// its own status, so one being down never hides another. Built from the same
/// shared rows as the first machine, with no theme branch.
struct AdditionalMachineDetail: View {
    let peers: PeerConnections
    let connection: AdditionalPeerConnection
    /// Called after the machine was removed, to leave its page.
    var removed: () -> Void = {}

    @State private var showAddressPrompt = false
    @State private var lanDraft = ""
    @State private var tailscaleDraft = ""
    @State private var confirmRemoval = false

    var body: some View {
        let client = connection.client
        VStack(alignment: .leading, spacing: 14) {
            // #138: titled like the first machine, by its name and platform.
            SettingsGroup(title: PeerMachineNaming.listTitle(name: client.displayLabel, platform: client.state?.platform,
                                                             hasSnapshot: client.state != nil)) {
                SettingsSwitchRow(title: String(localized: "View this machine", bundle: VisualizerLocalization.bundle),
                                  status: Self.status(connection), icon: "server.rack",
                                  isOn: Binding(get: { client.enabled }, set: { _ in client.toggle() }))
                PeerKeyRetryRow(machineID: connection.id, status: connection.tokenReadStatus) {
                    connection.retrySavedToken()
                }
                .id(connection.id)
                PeerReadWarning(client: client)
                SettingsRowDivider()
                SettingsControlRow(title: String(localized: "Name for this machine", bundle: VisualizerLocalization.bundle)) {
                    TextField(String(localized: "e.g. Linux server", bundle: VisualizerLocalization.bundle),
                              text: Binding(get: { client.localName }, set: { client.setLocalName($0) }))
                        .textFieldStyle(.themed)
                        .frame(width: 150)
                        .help(String(localized: "Shown on this Mac next to this machine's sessions. Empty shows the name a Linux collector reports, else Other machine.", bundle: VisualizerLocalization.bundle))
                        .accessibilityLabel(String(localized: "Name for this machine", bundle: VisualizerLocalization.bundle))
                }
                SettingsRowDivider()
                SettingsValueRow(title: String(localized: "LAN IP", bundle: VisualizerLocalization.bundle),
                                 value: client.lanAddress.isEmpty ? String(localized: "Not entered", bundle: VisualizerLocalization.bundle) : client.lanAddress)
                SettingsRowDivider()
                SettingsValueRow(title: String(localized: "Tailscale IP", bundle: VisualizerLocalization.bundle),
                                 value: client.address.isEmpty ? String(localized: "Not entered", bundle: VisualizerLocalization.bundle) : client.address)
                HStack {
                    Spacer()
                    Button(String(localized: "Edit addresses…", bundle: VisualizerLocalization.bundle)) { editAddresses() }
                        .settingsActionButton()
                }
                .padding(.bottom, 7)
                SettingsRowDivider()
                OtherMacOutboundKeyRow(
                    stored: connection.tokenStored,
                    save: { _ = connection.saveToken($0) },
                    remove: { _ = connection.removeToken() }
                )
                SettingsRowDivider()
                HStack {
                    Spacer()
                    Button(String(localized: "Remove machine…", bundle: VisualizerLocalization.bundle)) { confirmRemoval = true }
                        .settingsActionButton()
                }
                .padding(.vertical, 7)
            }
            PeerUsageSyncGroup(client: client)
            notes(client)
        }
        .alert(String(localized: "Machine addresses", bundle: VisualizerLocalization.bundle), isPresented: $showAddressPrompt) {
            TextField(String(localized: "Local network IP (e.g. 192.168.1.20)", bundle: VisualizerLocalization.bundle), text: $lanDraft)
            TextField(String(localized: "Tailscale IP (e.g. 100.64.0.42)", bundle: VisualizerLocalization.bundle), text: $tailscaleDraft)
            Button(String(localized: "Cancel", bundle: VisualizerLocalization.bundle), role: .cancel) {}
            Button(String(localized: "Save", bundle: VisualizerLocalization.bundle)) { saveAddresses() }
        } message: {
            Text(String(localized: "Enter that machine's IP addresses, not this Mac's. Both addresses must belong to the same computer. LAN is tried first, then Tailscale.", bundle: VisualizerLocalization.bundle))
        }
        .alert(String(localized: "Stop viewing this machine?", bundle: VisualizerLocalization.bundle), isPresented: $confirmRemoval) {
            Button(String(localized: "Remove machine", bundle: VisualizerLocalization.bundle), role: .destructive) {
                if peers.removeMachine(id: connection.id) { removed() }
            }
            Button(String(localized: "Cancel", bundle: VisualizerLocalization.bundle), role: .cancel) {}
        } message: {
            Text(String(localized: "This Mac stops reading it and forgets its addresses and saved key. Usage already imported from it stays in reports.", bundle: VisualizerLocalization.bundle))
        }
    }

    @ViewBuilder
    private func notes(_ client: PeerStateClient) -> some View {
        // A machine kept because its saved key could not be deleted says so
        // here; "Remove machine…" above retries the deletion.
        if let error = connection.removalError {
            SettingsNote(error, tint: .orange)
        } else if let error = connection.tokenNote {
            SettingsNote(error, tint: .orange)
        }
        AddressCheckNote(check: peers.addressChecks[connection.id])
        // #139: one error only when every path failed; while one path answers,
        // a skipped path is a quiet detail line.
        if client.enabled && client.freshness == .live, let note = client.pathNote {
            SettingsNote(note)
        }
        if client.enabled && client.freshness == .unreachable && client.hasFinishedRound && client.credentialProblem == nil
            && !client.authenticationRefused && (!client.address.isEmpty || !client.lanAddress.isEmpty) {
            SettingsNote(PeerPathRules.noResponseText(paths: client.paths), tint: .orange)
                .help(client.lastError ?? "")
        }
        if client.authenticationRefused && client.credentialProblem == nil, let error = client.lastError {
            SettingsNote(error, tint: .orange)
        }
        if let problem = client.usageSync?.problemText { SettingsNote(problem, tint: .orange) }
    }

    /// #222: through `PeerConnections.saveAddresses`, which refuses a machine
    /// already in the list; the page shows the check and any refusal.
    private func saveAddresses() {
        guard peers.connection(id: connection.id) != nil else { return }
        let (id, lan, tailscale) = (connection.id, lanDraft, tailscaleDraft)
        Task { _ = await peers.saveAddresses(connectionID: id, lan: lan, tailscale: tailscale) }
    }

    private func editAddresses() {
        lanDraft = connection.client.lanAddress
        tailscaleDraft = connection.client.address
        showAddressPrompt = true
    }

    /// Same order of verdicts as the first machine's row: a local key problem and
    /// a refusal come before reachability.
    @MainActor
    static func status(_ connection: AdditionalPeerConnection) -> SettingsStatus {
        let client = connection.client
        guard client.enabled else { return SettingsStatus(text: String(localized: "Off", bundle: VisualizerLocalization.bundle), tone: .off) }
        if client.address.isEmpty && client.lanAddress.isEmpty { return SettingsStatus(text: String(localized: "No address set", bundle: VisualizerLocalization.bundle), tone: .warning) }
        if client.addressIsInvalid { return SettingsStatus(text: String(localized: "Invalid IP address", bundle: VisualizerLocalization.bundle), tone: .warning) }
        if let problem = client.credentialProblem {
            let title = connection.tokenReadStatus == .missing ? String(localized: "Key needed", bundle: VisualizerLocalization.bundle)
                : connection.tokenReadStatus == .approvalNeeded ? String(localized: "Keychain approval needed", bundle: VisualizerLocalization.bundle) : String(localized: "Saved key unavailable", bundle: VisualizerLocalization.bundle)
            return SettingsStatus(text: title, tone: .warning, help: problem.message)
        }
        if client.authenticationRefused { return SettingsStatus(text: String(localized: "Key refused", bundle: VisualizerLocalization.bundle), tone: .warning, help: client.lastError) }
        switch client.freshness {
        case .live: return SettingsStatus(text: PeerPathRules.connectedText(via: client.activeNetwork), tone: .good, help: client.activeAddress)
        case .stale: return SettingsStatus(text: String(localized: "Out of date", bundle: VisualizerLocalization.bundle), tone: .warning, help: String(localized: "That machine answers, but its data stopped updating.", bundle: VisualizerLocalization.bundle))
        case .unreachable:
            guard client.hasFinishedRound else { return SettingsStatus(text: String(localized: "Checking…", bundle: VisualizerLocalization.bundle), tone: .warning) }
            return SettingsStatus(text: String(localized: "Can't reach", bundle: VisualizerLocalization.bundle), tone: .warning, help: client.lastError)
        }
    }
}

/// A live machine can still be missing sessions. Keep this beside its
/// connection status even when there are no session rows to show.
struct PeerReadWarning: View {
    let client: PeerStateClient

    @MainActor
    var message: String? {
        client.state?.sessionCoverageWarning(freshness: client.freshness)
    }

    var body: some View {
        if let message, let state = client.state {
            let hasFailure = state.unreadProviders != state.readingProviders
            SettingsNote(message, tint: hasFailure ? .orange : nil).padding(.bottom, 7)
        }
    }
}

/// What the last successful usage sync from one machine brought (#205): when,
/// whether project and profile names came with it, and records this Mac could
/// not read. The same group on the first machine's page and every added one.
struct PeerUsageSyncGroup: View {
    let client: PeerStateClient

    var body: some View {
        if client.enabled, let usage = client.usageSync {
            SettingsGroup(title: String(localized: "Usage from this machine", bundle: VisualizerLocalization.bundle)) {
                PeerUsageSyncRows(last: usage.lastSync)
            }
        }
    }
}

struct PeerUsageSyncRows: View {
    let last: PeerUsageSync.LastSync?

    var body: some View {
        SettingsValueRow(title: String(localized: "Last sync", bundle: VisualizerLocalization.bundle),
                         value: last?.at.formatted(date: .abbreviated, time: .shortened)
                            ?? String(localized: "Not yet", bundle: VisualizerLocalization.bundle))
        if let names = last?.projectNames {
            nameRow(String(localized: "Project names", bundle: VisualizerLocalization.bundle), names)
        }
        if let names = last?.profileNames {
            nameRow(String(localized: "Profile names", bundle: VisualizerLocalization.bundle), names)
        }
        if let last, last.skippedFacts > 0 {
            SettingsRowDivider()
            SettingsValueRow(title: String(localized: "Unreadable records", bundle: VisualizerLocalization.bundle),
                             value: last.skippedFacts.formatted(), tint: .orange)
                .help(String(localized: "This Mac could not read these records, so reports leave them out.", bundle: VisualizerLocalization.bundle))
        }
    }

    @ViewBuilder
    private func nameRow(_ title: String, _ names: PeerUsageExchange.NameArrival) -> some View {
        SettingsRowDivider()
        SettingsValueRow(title: title, value: Self.text(names))
            .help(names == .received ? "" : String(localized: "A machine sends these names only while Share profile and project names (peer.share-names on Linux) is on there, and only for confirmed Git repositories and Hermes profiles. Usage without a name still counts.", bundle: VisualizerLocalization.bundle))
    }

    static func text(_ names: PeerUsageExchange.NameArrival) -> String {
        switch names {
        case .received: return String(localized: "Received", bundle: VisualizerLocalization.bundle)
        case .partlyReceived: return String(localized: "Partly received", bundle: VisualizerLocalization.bundle)
        case .noneReceived: return String(localized: "None received", bundle: VisualizerLocalization.bundle)
        }
    }
}

/// #222: a row's address save while it is checked, or why it was refused
/// ("<name> is already in the list"). Used by every machine's row, the first
/// one included. Draws nothing otherwise.
struct AddressCheckNote: View {
    let check: PeerConnections.AddressCheck?

    var body: some View {
        switch check {
        case .checking: SettingsNote(PeerMachineNaming.addressCheckText)
        case .refused(let message): SettingsNote(message, tint: .orange)
        case nil: EmptyView()
        }
    }
}
