import ClaudeVisualizerCore
import Foundation

/// Answers the control socket for the test host with the SAME typed results
/// the app's router uses (`VisualizerCLIResults`), so the real `visualizer`
/// CLI renders them exactly as it would the app's.
///
/// Every command runs on the owner queue: a key created here has rebound both
/// listeners before the answer is written.
final class HostRouter: ControlRouter, @unchecked Sendable {
    private let host: HostState
    private let owner: DispatchQueue
    private let onQuit: () -> Void

    init(host: HostState, owner: DispatchQueue, onQuit: @escaping () -> Void) {
        self.host = host
        self.owner = owner
        self.onQuit = onQuit
    }

    func handle(command: String, args: [String: Any]) async -> ControlReply {
        owner.sync { route(command, args) }
    }

    static func unavailable(_ command: String) -> ControlReply {
        .failure(ControlFailure(
            code: "unavailable_in_test_host",
            message: "The isolated test host answers keys, network, Other machines, access-log, version, doctor and quit only; \(command) needs the real app.",
            exit: .unavailable))
    }

    private func route(_ command: String, _ args: [String: Any]) -> ControlReply {
        // Like the app: a command that shares a secret or grants access
        // (#192) runs only when the CLI sent --yes.
        if AppControlGate.sharesSecretOrGrantsAccess(command: command, args: args),
           let refusal = AppControlGate.confirmationFailure(command: command, args: args) {
            return .failure(refusal)
        }
        switch command {
        case "keys.list": return keysList(args)
        case "keys.create": return keysCreate(args)
        case "keys.revoke": return keysRevoke(args)
        case "keys.rename": return keysRename(args)
        case "settings.list": return settingsList(args)
        case "settings.get": return settingsGet(args)
        case "settings.set": return settingsSet(args)
        case "network.status":
            return .ok(NetworkStatusResult(requireKeyOnThisMac: host.requirement.isOn,
                                           listeners: [host.dashboardStatus(), host.otherMacStatus()],
                                           warnings: host.requireKeyWarnings()).json)
        case "peer.status": return .ok(peerStatus().json)
        case "peer.address": return peerAddress(args)
        case "peer.key.set": return peerKeySet(args)
        case "peer.key.remove": return peerKeyRemove(args)
        case "access-log.list": return accessLogList(args)
        case "app.version":
            return .ok(VersionResult(app: AppInfo(version: "isolated test host", build: "test")).json)
        case "app.doctor": return .ok(doctor().json)
        case "app.quit":
            say("visualizer-control-host: quit requested")
            onQuit()
            return .ok(QuitResult(quitting: true).json)
        default:
            return Self.unavailable(command)
        }
    }

    // MARK: - Arguments

    private func string(_ args: [String: Any], _ name: String) -> String? { args[name] as? String }

    private func strings(_ args: [String: Any], _ name: String) -> [String] {
        if let list = args[name] as? [String] { return list }
        return (args[name] as? String).map { [$0] } ?? []
    }

    private func flag(_ args: [String: Any], _ name: String) -> Bool { args[name] as? Bool ?? false }

    private func confirmed(_ args: [String: Any], _ what: String) -> ControlReply? {
        guard flag(args, "confirmed") else {
            return .failure(.refused(ControlClientError.confirmationRequired, "\(what) needs --yes."))
        }
        return nil
    }

    // MARK: - Keys

    private func keysList(_ args: [String: Any]) -> ControlReply {
        let rows = host.keyStore.list(includeRevoked: flag(args, "all")).map { KeyRow($0) }
        return .ok(KeysResult(keys: rows, requireKeyOnThisMac: host.requirement.isOn,
                              recoveryNote: host.keyStore.recoveryNote).json)
    }

    private func keysCreate(_ args: [String: Any]) -> ControlReply {
        let name = string(args, "name") ?? ""
        var scopes: [AccessKeyScope] = []
        for text in strings(args, "scope") {
            guard let scope = AccessKeyScope.parse(text) else {
                return .failure(.usage("invalid_value", "--scope takes dashboard or peer; got \"\(text.prefix(40))\"."))
            }
            scopes.append(scope)
        }
        var expiresAt: Date?
        if let text = string(args, "expires") {
            switch AccessKeyExpiry.parse(text) {
            case .failure:
                return .failure(.usage("invalid_value", "--expires takes never, 30d, 12h, 2w, YYYY-MM-DD or an ISO time."))
            case .success(let date):
                expiresAt = date
            }
        }
        let created: AccessKeyCreated
        do {
            created = try host.keyStore.create(name: name, scopes: scopes, expiresAt: expiresAt)
        } catch let error as AccessKeyError {
            return .failure(.from(error))
        } catch {
            return .failure(.failed("key_store_unavailable", "The key could not be created."))
        }
        // The key list's observers have already rebound both listeners on
        // this queue; the addresses below are the ones listening now.
        say("visualizer-control-host: created key \(created.summary.name) [\(scopes.map(\.rawValue).sorted().joined(separator: ", "))]")
        let dashboard = scopes.contains(.dashboard) ? dashboardNextSteps() : nil
        let peer = scopes.contains(.peer) ? peerNextSteps() : nil
        return .ok(KeyCreatedResult(key: KeyRow(created.summary), secret: created.secret,
                                    dashboard: dashboard, peer: peer).json)
    }

    private func networkTitle(_ network: String) -> String {
        network == "lan" ? "Local network" : "Tailscale"
    }

    private func dashboardNextSteps() -> KeyCreatedDashboard {
        let status = host.dashboardStatus()
        let urls = host.dashboardURLs().map { DashboardURL(network: $0.network.rawValue, url: $0.url.absoluteString) }
        let closed = status.networks.filter { $0.wanted && !$0.open }.map {
            "\(networkTitle($0.network)): " + (ListenerClosedReason(rawValue: $0.closedReason ?? "")?.message ?? "Closed.")
        }
        var steps: [String] = []
        if !status.enabled {
            steps.append("Turn the web dashboard on: visualizer network dashboard on")
        }
        if !status.networks.contains(where: \.wanted) {
            steps.append("Open it to another device: visualizer network dashboard tailscale on (or: lan on)")
        }
        if !urls.isEmpty {
            steps.append("On the other device, open an address above and enter the secret at the sign-in page.")
        }
        return KeyCreatedDashboard(enabled: status.enabled, urls: urls, closedReasons: closed, nextSteps: steps)
    }

    private func peerNextSteps() -> KeyCreatedPeer {
        let status = host.otherMacStatus()
        var steps = ["On the Mac that will view this one, save the secret: visualizer peer key set (it reads the key from standard input)."]
        if !status.enabled {
            steps.append("Turn Other machines on here: visualizer network other-machines on")
        }
        if !status.networks.contains(where: \.wanted) {
            steps.append("Share this Mac: visualizer network other-mac tailscale on (or: lan on)")
        }
        for network in status.networks where network.open {
            for address in network.addresses {
                let option = network.network == "lan" ? "--lan" : "--tailscale"
                steps.append("On the viewing Mac: visualizer peer address \(option) \(DashboardLocalHTTP.authority(address, port: UInt16(status.port)))")
            }
        }
        return KeyCreatedPeer(nextSteps: steps)
    }

    private func keysRevoke(_ args: [String: Any]) -> ControlReply {
        if let refusal = confirmed(args, "keys revoke") { return refusal }
        do {
            // Retry-safe: a key revoked before answers ok, changed false.
            let revocation = try host.keyStore.revokeIfNeeded(name: string(args, "name") ?? "")
            say("visualizer-control-host: key \(revocation.summary.name) \(revocation.changed ? "revoked" : "was already revoked")")
            return .ok(KeyChangeResult(revocation).json)
        } catch let error as AccessKeyError {
            return .failure(.from(error))
        } catch {
            return .failure(.failed("key_store_unavailable", "The key could not be revoked."))
        }
    }

    private func keysRename(_ args: [String: Any]) -> ControlReply {
        do {
            let renamed = try host.keyStore.rename(from: string(args, "old") ?? "", to: string(args, "new") ?? "")
            return .ok(KeyChangeResult(key: KeyRow(renamed)).json)
        } catch let error as AccessKeyError {
            return .failure(.from(error))
        } catch {
            return .failure(.failed("key_store_unavailable", "The key could not be renamed."))
        }
    }

    // MARK: - Settings (the network page only)

    private func networkSpec(_ id: String) -> Result<SettingSpec, ControlFailure> {
        guard let spec = SettingsCatalog.spec(id) else {
            return .failure(.notFound("unknown_setting", "There is no setting \"\(id.prefix(80))\"."))
        }
        guard spec.page == "network" else {
            return .failure(ControlFailure(code: "unavailable_in_test_host",
                                           message: "The isolated test host holds only the network settings; \(id) needs the real app.",
                                           exit: .unavailable))
        }
        return .success(spec)
    }

    private func settingsList(_ args: [String: Any]) -> ControlReply {
        if let page = string(args, "page"), page != "network" {
            return .failure(ControlFailure(code: "unavailable_in_test_host",
                                           message: "The isolated test host holds only the network settings.",
                                           exit: .unavailable))
        }
        let rows = SettingsCatalog.all.filter { $0.page == "network" }.map { SettingRow(spec: $0, value: host.value($0.id)) }
        return .ok(SettingsListResult(settings: rows).json)
    }

    private func settingsGet(_ args: [String: Any]) -> ControlReply {
        switch networkSpec(string(args, "id") ?? "") {
        case .failure(let failure): return .failure(failure)
        case .success(let spec): return .ok(SettingResult(setting: SettingRow(spec: spec, value: host.value(spec.id))).json)
        }
    }

    private func settingsSet(_ args: [String: Any]) -> ControlReply {
        let spec: SettingSpec
        switch networkSpec(string(args, "id") ?? "") {
        case .failure(let failure): return .failure(failure)
        case .success(let found): spec = found
        }
        let value: SettingValue
        switch SettingsCatalog.parse(string(args, "value") ?? "", for: spec) {
        case .failure(let failure): return .failure(failure)
        case .success(let parsed): value = parsed
        }
        if case .string(let address) = value, !address.isEmpty,
           spec.id == "network.other-mac.lan-address" || spec.id == "network.other-mac.tailscale-address",
           case .failure(let failure) = HostSafety.pinnedTestPort(forPeerAddress: address) {
            return .failure(failure)
        }
        let changed = host.set(spec.id, value)
        var warnings = spec.id == "network.require-key-on-this-mac" ? host.requireKeyWarnings() : []
        // Not recorded as on: the same command tries again.
        if let failure = host.startFailure { warnings.append(failure + " Nothing was turned on; run the command again to retry.") }
        if ["network.blob-world", "network.blob-world.other-mac-blobs"].contains(spec.id) {
            warnings.append("The isolated test host keeps this value but runs no Blob World scene.")
        }
        return .ok(SettingChangeResult(setting: SettingRow(spec: spec, value: host.value(spec.id)), changed: changed,
                                       warnings: warnings,
                                       listeners: [host.dashboardStatus(), host.otherMacStatus()]).json)
    }

    // MARK: - Other Mac

    private func peerStatus() -> PeerStatus {
        let poller = host.poller
        return PeerStatus(enabled: host.flag("network.other-mac"),
                          lanAddress: host.text("network.other-mac.lan-address"),
                          tailscaleAddress: host.text("network.other-mac.tailscale-address"),
                          activeAddress: poller.isRunning ? poller.activeAddress : nil,
                          connection: host.flag("network.other-mac") ? poller.connection : "off",
                          machineName: poller.machineName, lastError: poller.lastError, usageSharing: nil,
                          outboundKeyStored: poller.outboundKey != nil, sharing: host.otherMacStatus(),
                          acceptedKeys: host.keyStore.validKeyCount(for: .peer))
    }

    private func peerAddress(_ args: [String: Any]) -> ControlReply {
        var updates: [(String, SettingValue)] = []
        for (option, id) in [("lan", "network.other-mac.lan-address"), ("tailscale", "network.other-mac.tailscale-address")] {
            guard let text = string(args, option), let spec = SettingsCatalog.spec(id) else { continue }
            switch SettingsCatalog.parse(text, for: spec) {
            case .failure(let failure):
                return .failure(failure)
            case .success(let value):
                if case .string(let address) = value, !address.isEmpty,
                   case .failure(let failure) = HostSafety.pinnedTestPort(forPeerAddress: address) {
                    return .failure(failure)
                }
                updates.append((id, value))
            }
        }
        guard !updates.isEmpty else {
            return .failure(.usage("missing_option", "peer address needs --lan IP, --tailscale IP, or both."))
        }
        var changed = false
        for (id, value) in updates {
            if host.set(id, value) { changed = true }
        }
        return .ok(PeerAddressResult(lanAddress: host.text("network.other-mac.lan-address"),
                                     tailscaleAddress: host.text("network.other-mac.tailscale-address"),
                                     changed: changed).json)
    }

    private func peerKeySet(_ args: [String: Any]) -> ControlReply {
        let secret = (string(args, "secret") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard (16...512).contains(secret.utf8.count), ListenerAccess.isSendableKey(secret) else {
            return .failure(.usage("invalid_value", "The key from the first machine must be 16 to 512 printable characters on one line."))
        }
        let changed = host.poller.outboundKey != secret
        host.poller.setOutboundKey(secret)
        say("visualizer-control-host: key from the first machine \(changed ? "saved" : "unchanged") (kept in memory only)")
        return .ok(PeerKeyResult(stored: true, changed: changed).json)
    }

    private func peerKeyRemove(_ args: [String: Any]) -> ControlReply {
        if let refusal = confirmed(args, "peer key remove") { return refusal }
        let changed = host.poller.outboundKey != nil
        host.poller.setOutboundKey(nil)
        return .ok(PeerKeyResult(stored: false, changed: changed).json)
    }

    // MARK: - Access log

    private func accessLogList(_ args: [String: Any]) -> ControlReply {
        // Persist first, so the file a harness reads next matches this answer.
        host.accessLog.flush()
        let limit = string(args, "limit").flatMap(Int.init) ?? 50
        let listener = string(args, "listener")
        let events = host.accessLog.recent()
            .filter { listener == nil || $0.listener == listener }
            .prefix(max(1, limit))
            .map {
                AccessLogEvent(time: $0.time, listener: $0.listener, network: $0.networkKind, client: $0.client,
                               route: $0.route, status: $0.status, count: $0.count, key: $0.key, auth: $0.auth)
            }
        return .ok(AccessLogResult(events: Array(events)).json)
    }

    // MARK: - Doctor (the app's own areas this host can judge)

    private func doctor() -> DoctorResult {
        var checks: [DoctorCheck] = []
        for listener in [host.dashboardStatus(), host.otherMacStatus()] {
            let title = listener.name == "dashboard" ? "Web dashboard" : "Other machines"
            let id = "listeners." + (listener.name == "dashboard" ? "dashboard" : "other-mac")
            let closed = listener.networks.filter { $0.wanted && !$0.open }
            if !listener.enabled {
                checks.append(DoctorCheck(id: id, area: "listeners", status: "ok", summary: "\(title) is off."))
            } else if !listener.running {
                checks.append(DoctorCheck(id: id, area: "listeners", status: "action_needed",
                                          summary: "\(title) is on but not running" + (listener.failure.map { ": \($0)" } ?? ".")))
            } else if closed.isEmpty {
                let open = listener.networks.filter(\.open).map { networkTitle($0.network) }
                checks.append(DoctorCheck(id: id, area: "listeners", status: "ok",
                                          summary: "\(title) is running on this Mac" + (open.isEmpty ? "." : " and on \(open.joined(separator: ", ")).")))
            } else {
                let reasons = closed.map {
                    "\(networkTitle($0.network)) closed: " + VisualizerCLIRender.closedReason($0.closedReason ?? "listener_off")
                }
                checks.append(DoctorCheck(id: id, area: "listeners", status: "warning",
                                          summary: "\(title): " + reasons.joined(separator: "; ") + "."))
            }
        }
        for scope in [AccessKeyScope.dashboard, .peer] {
            let count = host.keyStore.validKeyCount(for: scope)
            checks.append(DoctorCheck(id: "keys.\(scope.rawValue)", area: "keys", status: "ok",
                                      summary: "\(count) valid key\(count == 1 ? "" : "s") with the \(scope.rawValue) scope."))
        }
        checks.append(DoctorCheck(id: "keychain.test-host", area: "keychain", status: "ok",
                                  summary: "The isolated test host never uses the Keychain; the key from the first machine stays in memory."))
        return DoctorResult(checks: checks)
    }
}
