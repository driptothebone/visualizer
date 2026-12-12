import SwiftUI
import ClaudeVisualizerCore

/// Connections › Other machines: machines read BESIDES the first one (#94) — a
/// second Mac, or a Linux collector. Each has its own switch, name,
/// addresses and key, and its own status, so one being down never hides
/// another. Built from the same shared rows as the first machine, with no
/// theme branch: both themes draw it through their own skin.
struct AdditionalMachinesSettings: View {
    let peers: PeerConnections

    @State private var addressTarget: String?
    @State private var showAddressPrompt = false
    @State private var lanDraft = ""
    @State private var tailscaleDraft = ""
    @State private var removalTarget: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(peers.additional) { connection in
                machineGroup(connection)
            }
            SettingsGroup(note: String(localized: "Read another Mac or a Linux collector as well, each under its own name. Limits and balances come from the first machine in this list.", bundle: VisualizerLocalization.bundle)) {
                SettingsControlRow(title: String(localized: "Another machine to view", bundle: VisualizerLocalization.bundle)) {
                    // #125: always available; any number of machines.
                    Button(String(localized: "Add machine", bundle: VisualizerLocalization.bundle)) { _ = peers.addMachine() }
                        .settingsActionButton()
                }
            }
        }
        .alert(String(localized: "Machine addresses", bundle: VisualizerLocalization.bundle), isPresented: $showAddressPrompt) {
            TextField(String(localized: "Local network IP (e.g. 192.168.1.20)", bundle: VisualizerLocalization.bundle), text: $lanDraft)
            TextField(String(localized: "Tailscale IP (e.g. 100.64.0.42)", bundle: VisualizerLocalization.bundle), text: $tailscaleDraft)
            Button(String(localized: "Cancel", bundle: VisualizerLocalization.bundle), role: .cancel) { addressTarget = nil }
            Button(String(localized: "Save", bundle: VisualizerLocalization.bundle)) { saveAddresses() }
        } message: {
            Text(String(localized: "Enter that machine's IP addresses, not this Mac's. Both addresses must belong to the same computer. LAN is tried first, then Tailscale.", bundle: VisualizerLocalization.bundle))
        }
        .alert(String(localized: "Stop viewing this machine?", bundle: VisualizerLocalization.bundle), isPresented: removalPrompt) {
            Button(String(localized: "Remove machine", bundle: VisualizerLocalization.bundle), role: .destructive) { confirmRemoval() }
            Button(String(localized: "Cancel", bundle: VisualizerLocalization.bundle), role: .cancel) { removalTarget = nil }
        } message: {
            Text(String(localized: "This Mac stops reading it and forgets its addresses and saved key. Usage already imported from it stays in reports.", bundle: VisualizerLocalization.bundle))
        }
    }

    private var removalPrompt: Binding<Bool> {
        Binding(get: { removalTarget != nil }, set: { shown in if !shown { removalTarget = nil } })
    }

    /// #222: through `PeerConnections.saveAddresses`, which refuses a machine
    /// already in the list; the row shows the check and any refusal.
    private func saveAddresses() {
        if let id = addressTarget, peers.connection(id: id) != nil {
            let (lan, tailscale) = (lanDraft, tailscaleDraft)
            Task { _ = await peers.saveAddresses(connectionID: id, lan: lan, tailscale: tailscale) }
        }
        addressTarget = nil
    }

    private func confirmRemoval() {
        if let id = removalTarget { peers.removeMachine(id: id) }
        removalTarget = nil
    }

    private func editAddresses(_ connection: AdditionalPeerConnection) {
        addressTarget = connection.id
        lanDraft = connection.client.lanAddress
        tailscaleDraft = connection.client.address
        showAddressPrompt = true
    }

    @ViewBuilder
    private func machineGroup(_ connection: AdditionalPeerConnection) -> some View {
        let client = connection.client
        // #138: titled like the first machine, by its name and platform.
        SettingsGroup(title: PeerMachineNaming.listTitle(name: client.displayLabel, platform: client.state?.platform,
                                                         hasSnapshot: client.state != nil)) {
            SettingsSwitchRow(title: String(localized: "View this machine", bundle: VisualizerLocalization.bundle),
                              status: status(connection), icon: "server.rack",
                              isOn: Binding(get: { client.enabled }, set: { _ in client.toggle() }))
            PeerReadWarning(client: client)
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Name for this machine", bundle: VisualizerLocalization.bundle)) {
                TextField(String(localized: "e.g. Linux server", bundle: VisualizerLocalization.bundle),
                          text: Binding(get: { client.localName }, set: { client.setLocalName($0) }))
                    .frame(maxWidth: 180)
                    .help(String(localized: "Shown on this Mac next to this machine's sessions. Empty shows the name a Linux collector reports, else Other machine.", bundle: VisualizerLocalization.bundle))
                    .accessibilityLabel(String(localized: "Name for this machine", bundle: VisualizerLocalization.bundle))
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "LAN IP", bundle: VisualizerLocalization.bundle)) {
                Text(client.lanAddress.isEmpty ? String(localized: "Not entered", bundle: VisualizerLocalization.bundle) : client.lanAddress)
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Tailscale IP", bundle: VisualizerLocalization.bundle)) {
                Text(client.address.isEmpty ? String(localized: "Not entered", bundle: VisualizerLocalization.bundle) : client.address)
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Change this machine's addresses", bundle: VisualizerLocalization.bundle)) {
                Button(String(localized: "Edit addresses…", bundle: VisualizerLocalization.bundle)) { editAddresses(connection) }
                    .settingsActionButton()
            }
            SettingsRowDivider()
            OtherMacOutboundKeyRow(
                stored: connection.tokenStored,
                save: { _ = connection.saveToken($0) },
                remove: { _ = connection.removeToken() }
            )
            if connection.tokenStored {
                SettingsControlRow(title: String(localized: "Saved key access", bundle: VisualizerLocalization.bundle)) {
                    Button(String(localized: "Retry saved key", bundle: VisualizerLocalization.bundle)) { _ = connection.retrySavedToken() }
                        .settingsActionButton()
                }
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Stop viewing this machine", bundle: VisualizerLocalization.bundle)) {
                Button(String(localized: "Remove machine…", bundle: VisualizerLocalization.bundle)) { removalTarget = connection.id }
                    .settingsActionButton()
            }
        }
        // A machine kept because its saved key could not be deleted says so
        // here; "Remove machine…" above retries the deletion.
        if let error = connection.removalError ?? connection.tokenError { SettingsNote(error, tint: .orange) }
        AddressCheckNote(check: peers.addressChecks[connection.id])
        // #139: one error only when every path failed; while one path answers,
        // a skipped path is a quiet detail line.
        if client.enabled && client.freshness == .live, let note = client.pathNote {
            SettingsNote(note)
        }
        if client.enabled && client.freshness == .unreachable && client.hasFinishedRound && client.credentialProblem == nil
            && !client.authenticationRefused && (!client.address.isEmpty || !client.lanAddress.isEmpty) {
            SettingsNote(String(localized: "No response from this machine. Make sure Visualizer or its collector is running there with sharing turned on.", bundle: VisualizerLocalization.bundle), tint: .orange)
                .help(client.lastError ?? "")
        }
        if client.authenticationRefused && client.credentialProblem == nil, let error = client.lastError {
            SettingsNote(error, tint: .orange)
        }
        if let usage = client.usageSync, let text = usage.statusText {
            switch usage.status {
            case .failed, .peerNeedsUpdate: SettingsNote(text, tint: .orange)
            default: EmptyView()
            }
        }
    }

    /// Same order of verdicts as the first machine's row: a local key problem and
    /// a refusal come before reachability.
    private func status(_ connection: AdditionalPeerConnection) -> SettingsStatus {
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
            return SettingsStatus(text: String(localized: "Can't reach", bundle: VisualizerLocalization.bundle), tone: .warning, help: client.lastError ?? client.activeAddress)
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
        if let message { SettingsNote(message, tint: .orange).padding(.bottom, 7) }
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
