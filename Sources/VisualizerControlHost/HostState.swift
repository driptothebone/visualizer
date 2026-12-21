import ClaudeVisualizerCore
import Foundation

/// The test host's settings and listeners. Every method runs on the owner
/// queue (`HostRouter` calls in with `owner.sync`), which is also the queue
/// both listeners were built with, so a key-list change rebinds them at once.
///
/// Only the `network` page of the settings catalogue is live here, held in
/// memory with the catalogue's defaults (everything off, as on a fresh
/// install). The Blob World switches are kept and reported but run nothing:
/// this host has no Blob World scene.
final class HostState {
    let keyStore: AccessKeyStore
    let accessLog: ServerAccessLog
    let requirement = LocalKeyRequirement(false)
    private let dashboardPort: UInt16
    private let peerPort: UInt16
    // Set once in `init`; implicitly unwrapped only because their address
    // callbacks capture `self`.
    private(set) var dashboard: DashboardLocalHTTPServer!
    private(set) var peerServer: PeerStateHTTPServer!
    let poller: PeerPoller
    private var settings: [String: SettingValue] = [:]
    private var peerServing = false
    private var peerFailure: String?
    private var historyTimer: DispatchSourceTimer?
    private var loggedDashboardAddresses: [String] = []
    private var loggedPeerAddresses: [String] = []

    init(dataDirectory: URL, dashboardPort: UInt16, peerPort: UInt16, page: URL?, keyStore: AccessKeyStore,
         accessLog: ServerAccessLog, owner: DispatchQueue) {
        self.keyStore = keyStore
        self.accessLog = accessLog
        self.dashboardPort = dashboardPort
        self.peerPort = peerPort
        poller = PeerPoller(owner: owner)
        for spec in SettingsCatalog.all where spec.page == "network" { settings[spec.id] = spec.defaultValue }
        let history = UsageHistoryPublication(ledgerURL: dataDirectory.appendingPathComponent("usage-ledger.db"),
            fileURL: dataDirectory.appendingPathComponent(UsageHistoryDocument.fileName))
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "control-host.history", qos: .utility))
        timer.setEventHandler { history.refresh() }
        timer.schedule(deadline: .now(), repeating: 5, leeway: .seconds(1))
        historyTimer = timer
        timer.resume()
        let state = dataDirectory.appendingPathComponent("state.json")
        dashboard = DashboardLocalHTTPServer(
            onAddressesChanged: { [weak self] in self?.noteAddresses() },
            port: dashboardPort, keyStore: keyStore, requireKeyOnThisMac: requirement.reader,
            statePath: state,
            usagePath: dataDirectory.appendingPathComponent("usage-summary.json"),
            historyPath: dataDirectory.appendingPathComponent("usage-history.json"),
            historyFilter: UsageHistoryFilterReader(ledgerURL: dataDirectory.appendingPathComponent("usage-ledger.db")),
            page: page, blobRoot: nil, accessLog: accessLog, ownerQueue: owner)
        peerServer = PeerStateHTTPServer(
            port: peerPort, statePath: state, keyStore: keyStore, requireKeyOnThisMac: requirement.reader,
            accessLog: accessLog, onAddressesChanged: { [weak self] in self?.noteAddresses() }, ownerQueue: owner)
        poller.onSnapshot = { [weak self] enabled, status, data in
            self?.dashboard.updatePeer(enabled: enabled, status: status, rawState: data)
        }
    }

    func shutdown() {
        historyTimer?.cancel()
        historyTimer = nil
        poller.stop()
        poller.invalidate()
        dashboard.stop()
        peerServer.stop()
        peerServing = false
    }

    // MARK: - Settings

    func value(_ id: String) -> SettingValue? { settings[id] }

    func flag(_ id: String) -> Bool {
        if case .bool(let on)? = settings[id] { return on }
        return false
    }

    func text(_ id: String) -> String {
        if case .string(let value)? = settings[id] { return value }
        return ""
    }

    var dashboardNetwork: DashboardNetworkSettings {
        DashboardNetworkSettings(lan: flag("network.dashboard.lan"), tailscale: flag("network.dashboard.tailscale"),
                                 requireKeyOnLAN: flag("network.dashboard.lan-require-key"),
                                 requireKeyOnTailscale: flag("network.dashboard.tailscale-require-key"))
    }

    var peerNetwork: PeerNetworkSettings {
        PeerNetworkSettings(lan: flag("network.other-mac.share-lan"), tailscale: flag("network.other-mac.share-tailscale"),
                            requireKeyOnLAN: flag("network.other-mac.lan-require-key"),
                            requireKeyOnTailscale: flag("network.other-mac.tailscale-require-key"))
    }

    /// Why the last switch-on could not start its listener, for the answer's
    /// warnings. Nil after any other change.
    private(set) var startFailure: String?

    /// Stores one network setting and runs what it owns. Returns whether it
    /// changed; asking for the value it already has does nothing. A listener
    /// that could not start is NOT recorded as on, so asking again tries
    /// again (a port another program held a moment ago may be free now).
    @discardableResult
    func set(_ id: String, _ value: SettingValue) -> Bool {
        // Cleared first: a request that changes nothing must not repeat an
        // earlier "could not start" warning.
        startFailure = nil
        guard settings[id] != value else { return false }
        let previous = settings[id]
        settings[id] = value
        switch id {
        case "network.dashboard":
            if flag(id) {
                let status = dashboard.start(network: dashboardNetwork)
                say("visualizer-control-host: web dashboard \(status == .ready ? "listening on loopback" : "could not start")")
                if case .unavailable(let reason) = status {
                    settings[id] = previous
                    startFailure = "The web dashboard could not start: \(reason)"
                    return false
                }
            } else {
                dashboard.stop()
                say("visualizer-control-host: web dashboard stopped")
                noteAddresses()
            }
        case "network.dashboard.lan", "network.dashboard.tailscale", "network.dashboard.lan-require-key", "network.dashboard.tailscale-require-key":
            dashboard.update(network: dashboardNetwork)
        case "network.other-mac":
            if flag(id) {
                guard startPeerServing() else {
                    settings[id] = previous
                    startFailure = "The Other machines listener could not start: \(peerFailure ?? "unknown reason")"
                    return false
                }
                poller.start()
            } else {
                poller.stop()
                peerServer.stop()
                peerServing = false
                say("visualizer-control-host: Other machines stopped")
                noteAddresses()
            }
        case "network.other-mac.share-lan", "network.other-mac.share-tailscale", "network.other-mac.lan-require-key", "network.other-mac.tailscale-require-key":
            if peerServing { peerServer.update(network: peerNetwork) }
        case "network.other-mac.lan-address", "network.other-mac.tailscale-address":
            poller.setAddresses(lan: text("network.other-mac.lan-address"), tailscale: text("network.other-mac.tailscale-address"))
        case "network.require-key-on-this-mac":
            requirement.isOn = flag(id)
            dashboard.refreshAccess()
            peerServer.refreshAccess()
        default:
            break
        }
        return true
    }

    /// Whether the Other Mac listener is serving afterwards.
    private func startPeerServing() -> Bool {
        guard !peerServing else { return true }
        peerFailure = nil
        var ready = false
        peerServer.start(network: peerNetwork, onReady: { ready = true },
                         onFailure: { [weak self] error in self?.peerFailure = (error as NSError).localizedDescription })
        peerServing = ready
        say("visualizer-control-host: Other machines listener \(ready ? "listening on loopback" : "could not start")")
        return ready
    }

    /// The warnings a person must see when this Mac asks itself for a key.
    func requireKeyWarnings() -> [String] {
        guard requirement.isOn else { return [] }
        return AccessKeyScope.allCases.filter { !keyStore.hasValidKey(for: $0) }.map { scope in
            "No valid key has the \(scope.rawValue) scope, so this Mac's own \(scope.title) clients are refused "
                + "until one exists. " + AccessKeyHints.create(scope: scope.rawValue)
        }
    }

    // MARK: - Listener status

    private func reach(_ status: ListenerNetworkStatus) -> NetworkReach {
        NetworkReach(network: status.network.rawValue, wanted: status.wanted, open: status.open,
                     addresses: status.addresses, closedReason: status.closedReason?.rawValue)
    }

    func dashboardStatus() -> ListenerStatus {
        let running = dashboard.status == .ready
        let networks = [DashboardNetworkScope.lan, .tailscale].map { scope -> NetworkReach in
            reach(running ? dashboard.networkStatus(scope)
                          : ListenerNetworkStatus(network: scope, wanted: dashboardNetwork.allows(scope), addresses: [],
                                                  closedReason: .listenerOff))
        }
        var failure = dashboard.networkFailure
        if case .unavailable(let message) = dashboard.status { failure = message }
        return ListenerStatus(name: "dashboard", enabled: flag("network.dashboard"),
                              port: Int(dashboard.boundPort ?? dashboardPort), running: running,
                              loopbackAddresses: running ? ["127.0.0.1", "::1"] : [], networks: networks,
                              acceptedKeys: keyStore.validKeyCount(for: .dashboard), failure: failure)
    }

    func otherMacStatus() -> ListenerStatus {
        let networks = [DashboardNetworkScope.lan, .tailscale].map { scope -> NetworkReach in
            reach(peerServing ? peerServer.networkStatus(scope)
                              : ListenerNetworkStatus(network: scope, wanted: peerNetwork.allows(scope), addresses: [],
                                                      closedReason: .listenerOff))
        }
        return ListenerStatus(name: "otherMac", enabled: flag("network.other-mac"),
                              port: Int(peerServer.boundPort ?? peerPort), running: peerServing,
                              loopbackAddresses: peerServing ? ["127.0.0.1", "::1"] : [], networks: networks,
                              acceptedKeys: keyStore.validKeyCount(for: .peer),
                              failure: peerFailure ?? (peerServing ? peerServer.networkFailure : nil))
    }

    /// The dashboard addresses another device can open now.
    func dashboardURLs() -> [ListenerURL] {
        guard dashboard.status == .ready, let port = dashboard.boundPort else { return [] }
        return ListenerURL.dashboard(addresses: dashboard.addresses, port: port)
    }

    /// One line per change of the network addresses actually listening, so
    /// the harness log shows each open and close. Addresses only, never keys.
    private func noteAddresses() {
        let dashboardNow = dashboard.status == .ready ? dashboard.addresses : []
        if dashboardNow != loggedDashboardAddresses {
            loggedDashboardAddresses = dashboardNow
            say("visualizer-control-host: web dashboard network addresses: "
                + (dashboardNow.isEmpty ? "none (loopback only)" : dashboardNow.joined(separator: ", ")))
        }
        let peerNow = peerServing ? peerServer.addresses : []
        if peerNow != loggedPeerAddresses {
            loggedPeerAddresses = peerNow
            say("visualizer-control-host: Other machines network addresses: "
                + (peerNow.isEmpty ? "none (loopback only)" : peerNow.joined(separator: ", ")))
        }
    }
}
