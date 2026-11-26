// Frozen production surfaces from before named access keys (base 0ef7432):
// the Web dashboard page's "Access token" rows and the Other Mac page's
// "Shared access token" rows. The view bodies are copied from that commit's
// SettingsDirectoryView.swift; `services` and `peer` are fixture values with
// the same member names, and the token rows are opened (`initiallyExpanded`)
// so the screenshot shows the field the owner used. Nothing here is live.
import SwiftUI
import ClaudeVisualizerCore

/// The members of `ExternalServicesController` the old rows read, as fixture values.
final class BeforeServicesFixture {
    struct Network { var lan: Bool; var tailscale: Bool }

    var dashboardEnabled = true
    var dashboardReachable = true
    var dashboardFailure: String?
    var dashboardNetwork = Network(lan: false, tailscale: true)
    var dashboardTokenStored = false
    var dashboardTokenError: String?
    var dashboardNetworkFailure: String?
    var dashboardAddresses: [String] = []

    var peerNetwork = Network(lan: false, tailscale: true)
    var peerTokenStored = true
    var peerTokenError: String?
    var peerNetworkFailure: String?
    var peerAddresses = ["100.64.0.17"]
    var peerServingFailure: String?
    var peerServingActive = true

    func openDashboardInBrowser() {}
    func setDashboardLAN(_ on: Bool) { dashboardNetwork.lan = on }
    func setDashboardTailscale(_ on: Bool) { dashboardNetwork.tailscale = on }
    func saveDashboardToken(_ text: String) {}
    func removeDashboardToken() {}
    func setPeerLAN(_ on: Bool) { peerNetwork.lan = on }
    func setPeerTailscale(_ on: Bool) { peerNetwork.tailscale = on }
    func savePeerToken(_ text: String) {}
    func removePeerToken() {}
}

/// The members of `PeerStateClient` the old Other Mac rows read.
final class BeforePeerFixture {
    enum Freshness { case live, stale, unreachable }
    struct UsageSync { let statusText: String }

    var enabled = true
    var lanAddress = "192.168.1.20"
    var address = "100.64.0.42"
    var freshness = Freshness.live
    var lastError: String?
    var usageSync: UsageSync?
    var activeAddress = "100.64.0.42"
}

struct BeforeWebDashboardSection: View {
    let services = BeforeServicesFixture()
    @State private var dashboardTokenDraft = ""

    var body: some View { webDashboardSection }

    private var dashboardStatus: SettingsStatus {
        guard services.dashboardEnabled else { return SettingsStatus(text: "Off", tone: .off) }
        if services.dashboardReachable { return SettingsStatus(text: "Running", tone: .good) }
        return SettingsStatus(text: "Couldn't start", tone: .warning,
                              help: services.dashboardFailure ?? "Dashboard is unavailable")
    }

    private var dashboardBinding: Binding<Bool> { .constant(services.dashboardEnabled) }

    private func connectionRow(title: String, detail: String, icon: String, status: SettingsStatus?,
                               isOn: Binding<Bool>) -> some View {
        SettingsSwitchRow(title: title, detail: detail, status: status, icon: icon, isOn: isOn)
    }

    private var webDashboardSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup {
                connectionRow(
                    title: "Web dashboard",
                    detail: "View this dashboard in a browser on this Mac at http://localhost:8077",
                    icon: "globe",
                    status: dashboardStatus,
                    isOn: dashboardBinding
                )
                if services.dashboardReachable {
                    SettingsRowDivider()
                    SettingsControlRow(title: "Open it now") {
                        Button("Open in browser") { services.openDashboardInBrowser() }
                            .settingsActionButton()
                    }
                }
            }
            if let failure = services.dashboardFailure {
                SettingsNote(failure)
            }
            if services.dashboardEnabled {
                SettingsGroup(title: "Other devices", note: "Off unless you turn one on.") {
                    connectionRow(title: "Local network (Wi-Fi/LAN)",
                                  detail: "Allow other devices on your local network",
                                  icon: "wifi", status: nil,
                                  isOn: Binding(get: { services.dashboardNetwork.lan },
                                                set: { services.setDashboardLAN($0) }))
                    SettingsRowDivider()
                    connectionRow(title: "Tailscale",
                                  detail: "Allow devices on your Tailscale network",
                                  icon: "network", status: nil,
                                  isOn: Binding(get: { services.dashboardNetwork.tailscale },
                                                set: { services.setDashboardTailscale($0) }))
                    SettingsRowDivider()
                    SettingsDisclosureRow(
                        title: "Access token",
                        detail: "Asked for at /login on another device",
                        summary: services.dashboardTokenStored ? "Saved" : "None (local only)",
                        initiallyExpanded: true
                    ) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                SecureField("Access token", text: $dashboardTokenDraft)
                                    .textFieldStyle(.roundedBorder)
                                Button("Save") {
                                    services.saveDashboardToken(dashboardTokenDraft)
                                    dashboardTokenDraft = ""
                                }
                                .disabled(dashboardTokenDraft.isEmpty)
                                .settingsActionButton()
                                if services.dashboardTokenStored {
                                    Button("Remove") { services.removeDashboardToken() }
                                        .settingsActionButton()
                                }
                            }
                            if services.dashboardTokenStored {
                                SettingsNote("An access token is saved on this Mac. Enter it at /login on another device. Use a long, unpredictable token.")
                            } else {
                                SettingsNote("Use a long, unpredictable access token before allowing other devices.")
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                if let reason = services.dashboardTokenError {
                    SettingsNote(reason, tint: .orange)
                }
                if let failure = services.dashboardNetworkFailure {
                    SettingsNote(failure, tint: .orange)
                }
                if (services.dashboardNetwork.lan || services.dashboardNetwork.tailscale) && !services.dashboardTokenStored {
                    SettingsNote("Save an access token to start sharing on the enabled network. Traffic is not encrypted.", tint: .orange)
                }
                if services.dashboardReachable {
                    if services.dashboardAddresses.isEmpty && (services.dashboardNetwork.lan || services.dashboardNetwork.tailscale) {
                        SettingsNote("No matching network address is available yet.")
                    }
                    ForEach(services.dashboardAddresses, id: \.self) { address in
                        let host = address.contains(":") ? "[\(address)]" : address
                        Text("Open on another device: http://\(host):8077/")
                            .font(.caption).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }
}

struct BeforeOtherMacSection: View {
    let services = BeforeServicesFixture()
    let peer = BeforePeerFixture()
    @State private var peerTokenDraft = ""
    @State private var peerLANAddressDraft = ""
    @State private var peerAddressDraft = ""
    @State private var showPeerAddressPrompt = false

    var body: some View { otherMacSection }

    private var peerStatus: SettingsStatus {
        guard peer.enabled else { return SettingsStatus(text: "Off", tone: .off) }
        switch peer.freshness {
        case .live: return SettingsStatus(text: "Connected", tone: .good, help: peer.activeAddress)
        case .stale: return SettingsStatus(text: "Out of date", tone: .warning)
        case .unreachable: return SettingsStatus(text: "Can't reach", tone: .warning, help: peer.lastError)
        }
    }

    private var peerBinding: Binding<Bool> { .constant(peer.enabled) }

    private func connectionRow(title: String, detail: String, icon: String, status: SettingsStatus?,
                               isOn: Binding<Bool>) -> some View {
        SettingsSwitchRow(title: title, detail: detail, status: status, icon: icon, isOn: isOn)
    }

    private var otherMacSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup {
                connectionRow(
                    title: "Other Mac",
                    detail: "See the other Mac's sessions here and share this Mac's with it",
                    icon: "laptopcomputer.and.arrow.down",
                    status: peerStatus,
                    isOn: peerBinding
                )
            }
            if peer.enabled {
                SettingsGroup(title: "Addresses", note: "Local network is tried first; Tailscale is used if it cannot connect.") {
                    SettingsControlRow(title: "Local network") {
                        Text(peer.lanAddress.isEmpty ? "Not set" : peer.lanAddress)
                            .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    SettingsRowDivider()
                    SettingsControlRow(title: "Tailscale") {
                        Text(peer.address.isEmpty ? "Not set" : peer.address)
                            .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    SettingsRowDivider()
                    SettingsControlRow(title: "Change the other Mac's addresses") {
                        Button("Set addresses…") {
                            peerLANAddressDraft = peer.lanAddress
                            peerAddressDraft = peer.address
                            showPeerAddressPrompt = true
                        }
                        .settingsActionButton()
                    }
                }
                if peer.freshness == .unreachable && (!peer.address.isEmpty || !peer.lanAddress.isEmpty) {
                    SettingsNote(
                        "No response from the other Mac. Make sure Visualizer is running there with Other Mac turned on.",
                        tint: .orange
                    )
                    .help(peer.lastError ?? "")
                }

                SettingsGroup(title: "Share this Mac", note: "How the other Mac may reach this one.") {
                    SettingsSwitchRow(title: "Local network", detail: "Allow this Mac to share with other devices on your Wi-Fi or wired network.",
                        status: SettingsStatus(text: services.peerNetwork.lan ? "On" : "Off", tone: services.peerNetwork.lan ? .good : .off),
                        icon: "wifi", isOn: Binding(get: { services.peerNetwork.lan }, set: { services.setPeerLAN($0) }),
                        accessibilityName: "Other Mac local network")
                    SettingsRowDivider()
                    SettingsSwitchRow(title: "Tailscale", detail: "Allow this Mac to share over your private Tailscale network.",
                        status: SettingsStatus(text: services.peerNetwork.tailscale ? "On" : "Off", tone: services.peerNetwork.tailscale ? .good : .off),
                        icon: "network", isOn: Binding(get: { services.peerNetwork.tailscale }, set: { services.setPeerTailscale($0) }),
                        accessibilityName: "Other Mac Tailscale")
                    SettingsRowDivider()
                    SettingsDisclosureRow(
                        title: "Shared access token",
                        detail: "Required to share over a network. Set the same token on both Macs.",
                        summary: services.peerTokenStored ? "Saved" : "None",
                        initiallyExpanded: true
                    ) {
                        HStack(spacing: 8) {
                            SecureField("16+ characters", text: $peerTokenDraft)
                                .textFieldStyle(.roundedBorder)
                            Button("Save token") { services.savePeerToken(peerTokenDraft); peerTokenDraft = "" }
                                .disabled(peerTokenDraft.isEmpty)
                                .settingsActionButton()
                            if services.peerTokenStored {
                                Button("Remove token") { services.removePeerToken() }.settingsActionButton()
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                if services.peerNetwork.lan {
                    SettingsNote(services.peerTokenStored
                        ? "Local network sharing uses unencrypted HTTP. The token restricts who can read, but does not hide traffic on this network."
                        : "Save a shared access token on both Macs to start network sharing. Local network traffic is unencrypted.", tint: .orange)
                }
                if let error = services.peerTokenError { SettingsNote(error, tint: .orange) }
                if let error = services.peerNetworkFailure { SettingsNote(error, tint: .orange) }
                if !services.peerAddresses.isEmpty {
                    SettingsNote("Sharing on: \(services.peerAddresses.joined(separator: ", "))")
                }
                // Pairing is two-way: the same switch also shares this Mac's
                // sessions with the peer. Surface that half's health here.
                if let failure = services.peerServingFailure {
                    SettingsNote("This Mac can't share its sessions right now.", tint: .orange)
                        .help(failure)
                } else if services.peerServingActive {
                    SettingsNote("Sharing this Mac's sessions and usage with the other Mac.")
                        .help("Served on port \(PeerRules.appStatePort) at the addresses shown above; local network and Tailscale are separate switches.")
                }
                // s128 (F-121): the other Mac's usage in this Mac's reports.
                if let usageText = peer.usageSync?.statusText {
                    SettingsNote(usageText)
                }
            }
        }
    }
}
