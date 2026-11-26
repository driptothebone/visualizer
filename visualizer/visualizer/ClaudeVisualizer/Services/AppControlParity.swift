import Foundation
import ClaudeVisualizerCore

/// The Settings actions the CLI reaches through these commands (#192 parity):
/// every machine this Mac views and its saved key, Appearance › Reset to
/// defaults, and a self-hosted model's name and prices. Each one calls the
/// object the Settings window calls (`PeerConnections`, `PeerStateClient`,
/// `AdditionalPeerConnection`, `ExternalServicesController`,
/// `DisplayPreferences`, `SelfHostedModels`), never a file behind it, so an
/// open window shows the change at once.
///
/// A secret that arrives here goes straight to its Keychain owner and is
/// never logged, echoed or kept.
@MainActor
extension AppControlHost {

    // MARK: - Machines

    /// The first machine's id in `peer machines` and `--machine`.
    static let firstMachineID = PeerMachineRow.firstID

    private func machineRow(id: String, client: PeerStateClient, keyStored: Bool, keyStatus: String) -> PeerMachineRow {
        PeerMachineRow(id: id, name: DashboardSafeLabel.label(client.displayLabel, dimension: "machine"),
                       localName: client.localName, enabled: client.enabled, lanAddress: client.lanAddress,
                       tailscaleAddress: client.address, keyStored: keyStored, keyStatus: keyStatus,
                       connection: client.enabled ? client.freshness.rawValue : nil)
    }

    func machineRows() -> [PeerMachineRow] {
        var rows = [machineRow(id: Self.firstMachineID, client: peer, keyStored: services.peerTokenStored,
                               keyStatus: services.peerTokenReadStatus.rawValue)]
        rows += peers.additional.map {
            machineRow(id: $0.id, client: $0.client, keyStored: $0.tokenStored, keyStatus: $0.tokenReadStatus.rawValue)
        }
        return rows
    }

    /// The machine `--machine` names: nil for the first machine (no option, or
    /// `first`), the added machine's connection otherwise, or a refusal for an
    /// id nothing has.
    func machineTarget(_ args: [String: Any]) -> Result<AdditionalPeerConnection?, ControlFailure> {
        guard let id = AppControlArgs.string(args, "machine"), id != Self.firstMachineID else { return .success(nil) }
        guard PeerConnectionList.isValidAdditionalID(id), let connection = peers.connection(id: id) else {
            return .failure(.usage("unknown_machine", "No machine has the id \"\(String(id.prefix(40)))\". peer machines lists them."))
        }
        return .success(connection)
    }

    func peerMachines(_ command: String, _ args: [String: Any]) -> ControlReply {
        switch command {
        case "peer.machines.list":
            return .ok(PeerMachinesResult(machines: machineRows(), changed: false).json)
        case "peer.machines.add":
            guard let connection = peers.addMachine() else {
                return .failure(.failed("machine_not_added", "The machine could not be added."))
            }
            return .ok(PeerMachinesResult(machines: machineRows(), changed: true, machine: connection.id).json)
        case "peer.machines.remove": return removeMachine(args)
        default: return setMachine(args)
        }
    }

    private func removeMachine(_ args: [String: Any]) -> ControlReply {
        let id = AppControlArgs.string(args, "id") ?? ""
        guard id != Self.firstMachineID else {
            return .failure(.usage("invalid_value", "The first machine cannot be removed. peer off stops reading it; peer address --lan \"\" --tailscale \"\" forgets its addresses."))
        }
        guard PeerConnectionList.isValidAdditionalID(id) else {
            return .failure(.usage("unknown_machine", "No machine has the id \"\(String(id.prefix(40)))\". peer machines lists them."))
        }
        // Already gone: the same answer as a removal that just happened.
        guard let connection = peers.connection(id: id) else {
            return .ok(PeerMachinesResult(machines: machineRows(), changed: false, machine: id).json)
        }
        // The saved key is deleted first; if that fails nothing is forgotten.
        guard peers.removeMachine(id: id) else {
            return .failure(.failed("machine_not_removed", connection.removalError ?? "The machine's saved key could not be deleted, so it was kept. Run the command again to retry."))
        }
        return .ok(PeerMachinesResult(machines: machineRows(), changed: true, machine: id).json)
    }

    /// `peer machines set ID [--name NAME] [--view on|off]`. The first machine
    /// takes a name here too; reading it is `peer on` / `peer off`.
    private func setMachine(_ args: [String: Any]) -> ControlReply {
        let id = AppControlArgs.string(args, "id") ?? ""
        let name = AppControlArgs.string(args, "name")
        let view = AppControlArgs.string(args, "view")
        guard name != nil || view != nil else {
            return .failure(.usage("missing_option", "peer machines set needs --name NAME, --view on|off, or both."))
        }
        let client: PeerStateClient
        if id == Self.firstMachineID {
            guard view == nil else {
                return .failure(.usage("invalid_value", "The first machine is read by the Other machines switch: peer on or peer off."))
            }
            client = peer
        } else {
            guard PeerConnectionList.isValidAdditionalID(id), let connection = peers.connection(id: id) else {
                return .failure(.usage("unknown_machine", "No machine has the id \"\(String(id.prefix(40)))\". peer machines lists them."))
            }
            client = connection.client
        }
        var newName: String?
        if let name {
            guard let spec = SettingsCatalog.spec("network.other-mac.name") else { return .failure(Self.unknownSetting("network.other-mac.name")) }
            switch SettingsCatalog.parse(name, for: spec) {
            case .failure(let failure): return .failure(failure)
            case .success(.string(let text)): newName = text
            case .success: return .failure(.usage("invalid_value", "--name takes a name."))
            }
        }
        var wantOn: Bool?
        if let view {
            switch view.lowercased() {
            case "on": wantOn = true
            case "off": wantOn = false
            default: return .failure(.usage("invalid_value", "--view takes on or off; got \"\(String(view.prefix(40)))\"."))
            }
        }
        var changed = false
        if let newName, newName != client.localName {
            client.setLocalName(newName)
            changed = true
        }
        // Never a blind toggle: asking twice cannot flip it back.
        if let wantOn, client.enabled != wantOn {
            client.toggle()
            changed = true
        }
        return .ok(PeerMachinesResult(machines: machineRows(), changed: changed, machine: id).json)
    }

    // MARK: - An added machine's addresses and key

    func setAdditionalAddress(_ connection: AdditionalPeerConnection, _ args: [String: Any]) async -> ControlReply {
        let client = connection.client
        func parsed(_ key: String, _ id: String) -> Result<String?, ControlFailure> {
            guard let text = AppControlArgs.string(args, key) else { return .success(nil) }
            guard let spec = SettingsCatalog.spec(id) else { return .failure(Self.unknownSetting(id)) }
            switch SettingsCatalog.parse(text, for: spec) {
            case .failure(let failure): return .failure(failure)
            case .success(.string(let address)): return .success(address)
            case .success: return .failure(.usage("invalid_value", "\(id) takes an IP address."))
            }
        }
        let lan: String?
        let tailscale: String?
        switch (parsed("lan", "network.other-mac.lan-address"), parsed("tailscale", "network.other-mac.tailscale-address")) {
        case (.failure(let failure), _), (_, .failure(let failure)): return .failure(failure)
        case (.success(let first), .success(let second)): (lan, tailscale) = (first, second)
        }
        guard lan != nil || tailscale != nil else {
            return .failure(.usage("missing_option", "peer address needs --lan IP, --tailscale IP, or both."))
        }
        // #222: the same save as Settings, refused for a machine already listed.
        let changed: Bool
        switch Self.addressSaveReply(await peers.saveAddresses(connectionID: connection.id, lan: lan, tailscale: tailscale)) {
        case .failure(let failure): return .failure(failure)
        case .success(let saved): changed = saved
        }
        return .ok(PeerAddressResult(lanAddress: client.lanAddress, tailscaleAddress: client.address, changed: changed,
                                     machine: connection.id).json)
    }

    func setAdditionalKey(_ connection: AdditionalPeerConnection, _ args: [String: Any]) -> ControlReply {
        let secret = (AppControlArgs.string(args, "secret") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty else {
            return .failure(.usage("secret_required", "No key arrived. Pipe it on standard input: pbpaste | visualizer peer key set --machine ID --yes"))
        }
        guard (16...512).contains(secret.utf8.count) else {
            return .failure(.usage("invalid_value", "The key from that machine is 16 to 512 characters long."))
        }
        guard connection.saveToken(secret) else {
            return .failure(.failed("key_not_saved", connection.tokenError ?? "The key from that machine could not be saved."))
        }
        return .ok(PeerKeyResult(stored: connection.tokenStored, changed: true, machine: connection.id).json)
    }

    func removeAdditionalKey(_ connection: AdditionalPeerConnection) -> ControlReply {
        guard connection.tokenStored else { return .ok(PeerKeyResult(stored: false, changed: false, machine: connection.id).json) }
        guard connection.removeToken() else {
            return .failure(.failed("key_not_removed", connection.tokenError ?? "The key from that machine could not be removed."))
        }
        return .ok(PeerKeyResult(stored: connection.tokenStored, changed: true, machine: connection.id).json)
    }

    /// Settings › Other machines › Retry saved key: reads the saved key from
    /// the Keychain again, after the person approved visualizer for the item
    /// in Keychain Access. Only on request, like the button; never a prompt.
    func retrySavedKey(_ args: [String: Any]) -> ControlReply {
        switch machineTarget(args) {
        case .failure(let failure): return .failure(failure)
        case .success(let connection?):
            guard connection.tokenStored else {
                return .ok(PeerKeyRetryResult(machine: connection.id, stored: false, readStatus: connection.tokenReadStatus.rawValue,
                                              ready: false, problem: connection.tokenError).json)
            }
            let ready = connection.retrySavedToken()
            return .ok(PeerKeyRetryResult(machine: connection.id, stored: connection.tokenStored,
                                          readStatus: connection.tokenReadStatus.rawValue, ready: ready,
                                          problem: connection.tokenError).json)
        case .success(nil):
            guard services.peerTokenStored else {
                return .ok(PeerKeyRetryResult(machine: nil, stored: false, readStatus: services.peerTokenReadStatus.rawValue,
                                              ready: false, problem: services.peerTokenError).json)
            }
            let ready = services.retrySavedPeerToken()
            return .ok(PeerKeyRetryResult(machine: nil, stored: services.peerTokenStored,
                                          readStatus: services.peerTokenReadStatus.rawValue, ready: ready,
                                          problem: services.peerTokenError).json)
        }
    }

    // MARK: - Appearance › Reset to defaults

    /// The Appearance button's own call (or, with `--sections`, the Sections
    /// group's). Each is offered only while something differs, so an
    /// already-default answer is `changed: false` and changes nothing.
    func displayReset(_ args: [String: Any]) -> ControlReply {
        let prefs = DisplayPreferences.shared
        if AppControlArgs.flag(args, "sections") {
            // The Sections group's own button: the order, and every section on Auto.
            let alreadyDefault = prefs.sectionOrder.isDefault
                && DashboardSection.allCases.allSatisfy { prefs.visibility(for: $0) == .auto }
            if !alreadyDefault {
                prefs.sectionOrder = .standard
                for section in DashboardSection.allCases { prefs.setVisibility(.auto, for: section) }
            }
            return .ok(DisplayResetResult(changed: !alreadyDefault).json)
        }
        let changed = !prefs.isDefault
        if changed { prefs.resetToDefaults() }
        return .ok(DisplayResetResult(changed: changed).json)
    }

    // MARK: - Web dashboard › Open in browser (#200)

    /// The button's own call (`services.openDashboardInBrowser()`). The
    /// button shows only while the dashboard answers; the command says why
    /// when it does not, and opens nothing then.
    func openDashboard() -> ControlReply {
        if let refusal = DashboardOpenRules.refusal(enabled: services.dashboardEnabled,
                                                    reachable: services.dashboardReachable) {
            return .failure(refusal)
        }
        guard services.openDashboardInBrowser() else { return .failure(DashboardOpenRules.browserFailure) }
        return .ok(DashboardOpenResult(opened: true, url: services.dashboardOpenURL.absoluteString).json)
    }

    // MARK: - Self-hosted model names and prices

    func listModelNames() -> ControlReply {
        var detected = SelfHostedModels.liveModels()
        // Like the Self-hosted page: what the usage ledger has seen too.
        if let store = try? UsageLedgerStore.openReadOnly(path: UsageReportCoordinator.liveLedgerPath) {
            defer { store.close() }
            for row in (try? store.detectedSelfHostedModels()) ?? [] {
                if let index = detected.firstIndex(where: { $0.id == row.id }) {
                    detected[index].tokens = max(detected[index].tokens, row.tokens)
                } else {
                    detected.append(row)
                }
            }
        }
        return .ok(ModelNamesResult(models: SelfHostedModelSettings.rows(detected: detected, defaults: .standard)).json)
    }

    func setModelName(_ args: [String: Any]) -> ControlReply {
        let host = AppControlArgs.string(args, "host") ?? ""
        let model = AppControlArgs.string(args, "model") ?? ""
        let name = AppControlArgs.string(args, "name") ?? ""
        let prices = ["input", "output", "cache-read", "cache-write"].map { AppControlArgs.string(args, $0) ?? "" }
        switch SelfHostedModelSettings.set(host: host, model: model, name: name, prices: prices, defaults: .standard) {
        case .failure(let failure): return .failure(failure)
        case .success(let saved):
            return .ok(ModelNameChangeResult(host: saved.row.host, modelID: model, model: saved.row, changed: saved.changed).json)
        }
    }

    func removeModelName(_ args: [String: Any]) -> ControlReply {
        let model = AppControlArgs.string(args, "model") ?? ""
        switch SelfHostedModelSettings.remove(host: AppControlArgs.string(args, "host") ?? "", model: model, defaults: .standard) {
        case .failure(let failure): return .failure(failure)
        case .success(let removed):
            return .ok(ModelNameChangeResult(host: removed.host, modelID: model, model: nil, changed: removed.changed).json)
        }
    }
}
