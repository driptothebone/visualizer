import ClaudeVisualizerCore
import Dispatch
import Foundation
import Glibc

/// The headless Linux collector (docs/LINUX-COLLECTOR-PLAN.md, P2): the
/// Mac's own Core pieces run against one private data folder.
///
/// - `PeerStateHTTPServer` (the Other Mac listener) on 8078, always on
///   loopback. Local network and Tailscale are bound only after the owner
///   enables each one (`CollectorSettings`), and, with the default key
///   policy, only while a valid peer-scoped key exists.
/// - The key list (`AccessKeyStore`, salted HMAC only) and the access log.
/// - The owner-only control socket (`control.sock`, peer UID checked with
///   `SO_PEERCRED`), answered by `CollectorRouter`, so the `visualizer`
///   command-line tool built for Linux manages keys and networks.
/// - `state.json`, written atomically from the injected collectors every
///   `collectInterval` seconds; the listener serves it through
///   `NetworkStateProjection`, as a Mac does.
/// - The usage ledger (P5, when configured): a round at startup,
///   then every `ledgerInterval` seconds, publishing `peer-usage.bin`
///   (with profile and project names only while `peer.share-names` is on),
///   which the listener serves at `/api/usage-facts` (same wire version;
///   unchanged bytes keep their ETag). Only the tool database reads
///   serialize with the session readers, for the lifetime of their locks.
///
/// Listener binds, its address timer, settings and every control command
/// share one owner queue, so a key created over the socket has rebound
/// the listener before the answer leaves. Tool readers never run there.
public final class CollectorDaemon: @unchecked Sendable {
    public struct Configuration {
        public var dataDirectory: URL
        /// 0 asks the kernel (tests).
        public var peerPort: UInt16
        public var machineName: String?
        public var collectors: [SessionCollector]
        public var processes: ProcessTable
        public var interfaceAddresses: () -> Set<String>
        public var collectInterval: TimeInterval
        /// The usage ledger (P5), or nil for a daemon that publishes no
        /// usage facts (then `/api/usage-facts` answers 503, as P2 did). Its
        /// `dataDirectory` is replaced by the daemon's own.
        public var usageLedger: CollectorUsageLedger.Configuration?
        /// Seconds between ledger rounds once caught up.
        public var ledgerInterval: TimeInterval
        /// Seconds between ledger rounds while transcripts are still waiting
        /// (the first run's bounded backfill).
        public var ledgerBacklogPause: TimeInterval
        /// One line per event worth a journal line (never a key).
        public var log: @Sendable (String) -> Void

        public init(dataDirectory: URL, peerPort: UInt16 = UInt16(PeerRules.appStatePort),
                    machineName: String? = CollectorDaemon.hostName(), collectors: [SessionCollector] = [],
                    processes: ProcessTable = LinuxProcessTable(),
                    interfaceAddresses: @escaping () -> Set<String> = LinuxNetworkInterfaces.activeAddresses,
                    collectInterval: TimeInterval = 15, usageLedger: CollectorUsageLedger.Configuration? = nil,
                    ledgerInterval: TimeInterval = 60, ledgerBacklogPause: TimeInterval = 1,
                    log: @escaping @Sendable (String) -> Void = { _ in }) {
            self.dataDirectory = dataDirectory
            self.peerPort = peerPort
            self.machineName = machineName
            self.collectors = collectors
            self.processes = processes
            self.interfaceAddresses = interfaceAddresses
            self.collectInterval = collectInterval
            self.usageLedger = usageLedger
            self.ledgerInterval = ledgerInterval
            self.ledgerBacklogPause = ledgerBacklogPause
            self.log = log
        }
    }

    public struct StartError: Error, Equatable {
        public let message: String
    }

    /// Release builds set the version; a source build says what it is.
    public static let version = "dev"

    public let configuration: Configuration
    public let dataDirectory: URL
    public let socketURL: URL
    public let keyStore: AccessKeyStore
    public let accessLog: ServerAccessLog
    public let writer: CollectorStateWriter
    /// The usage ledger lane, when configured. Runs on `ledgerQueue` only.
    let ledger: CollectorLedgerLane?
    let owner = DispatchQueue(label: "visualizer.collector.owner")
    let sessions: CollectorSessionPoller
    private let ledgerQueue = DispatchQueue(label: "visualizer.collector.ledger", qos: .utility)
    private let requirement: LocalKeyRequirement
    private let shareNames: LocalKeyRequirement
    /// `peer.share-names`: read by the ledger lane at each publication.
    private let shareUsageNames: LocalKeyRequirement
    private let settingsURL: URL
    // Set once in `init`; implicitly unwrapped only because its address
    // callback captures `self`.
    private(set) var peerServer: PeerStateHTTPServer!
    private var control: ControlServer?
    private var historyTimer: DispatchSourceTimer?
    private var flushTimer: DispatchSourceTimer?
    private var settings: CollectorSettings
    private(set) var settingsProblem: String?
    /// The descriptor holding the data folder's lock; -1 while not owned.
    private var ownership: Int32 = -1
    private var serving = false
    private var peerFailure: String?
    private var loggedAddresses: [String] = []
    /// The last ledger journal line (on `ledgerQueue` only).
    private var loggedLedger: String?

    /// Prepares the data folder (0700) and reads the settings; binds nothing.
    public init(_ configuration: Configuration) throws {
        self.configuration = configuration
        dataDirectory = configuration.dataDirectory.standardizedFileURL
        do {
            try CollectorDataFolder.prepare(dataDirectory)
        } catch let error as CollectorDataFolder.Unavailable {
            throw StartError(message: error.message)
        }
        socketURL = dataDirectory.appendingPathComponent(ControlChannel.socketFileName)
        settingsURL = dataDirectory.appendingPathComponent(CollectorDataFolder.settingsFileName)
        let loaded = CollectorSettings.load(from: settingsURL)
        settings = loaded.settings
        settingsProblem = loaded.problem
        requirement = LocalKeyRequirement(loaded.settings.requireKeyOnThisMachine)
        shareNames = LocalKeyRequirement(loaded.settings.shareSessionNames)
        let shareUsageNames = LocalKeyRequirement(loaded.settings.shareUsageNames)
        self.shareUsageNames = shareUsageNames
        keyStore = AccessKeyStore(directory: dataDirectory)
        accessLog = ServerAccessLog(url: dataDirectory.appendingPathComponent(CollectorDataFolder.accessLogPath))
        writer = CollectorStateWriter(stateURL: dataDirectory.appendingPathComponent(CollectorDataFolder.stateFileName),
                                      machineName: configuration.machineName, collectors: configuration.collectors,
                                      processes: configuration.processes)
        sessions = CollectorSessionPoller(writer: writer, collectors: configuration.collectors,
                                          processes: configuration.processes, interval: configuration.collectInterval)
        // One per daemon (#177 C5): what this daemon's ledger publishes, its
        // listener may serve without projecting it again.
        let verifiedBytes = PeerUsageVerifiedBytes()
        ledger = configuration.usageLedger.map { ledgerConfiguration in
            var ledgerConfiguration = ledgerConfiguration
            ledgerConfiguration.dataDirectory = configuration.dataDirectory.standardizedFileURL
            ledgerConfiguration.verifiedBytes = verifiedBytes
            // The owner's setting, not the configuration's, decides names.
            ledgerConfiguration.shareNames = shareUsageNames.isOn
            return CollectorLedgerLane(ledgerConfiguration, shareNames: shareUsageNames.reader)
        }
        let owner = self.owner
        let usageFacts = ledger?.usageFactsURL
        owner.sync {
            peerServer = PeerStateHTTPServer(
                port: configuration.peerPort, statePath: writer.stateURL, usageFactsPath: usageFacts, keyStore: keyStore,
                requireKeyOnThisMac: requirement.reader, shareSessionNames: shareNames.reader,
                accessLog: accessLog, interfaceAddresses: configuration.interfaceAddresses,
                onAddressesChanged: { [weak self] in self?.noteAddresses() }, ownerQueue: owner,
                verifiedUsageBytes: verifiedBytes, maximumStateAge: sessions.maximumAge)
        }
        if let problem = settingsProblem { configuration.log("visualizer-collector: \(problem)") }
    }

    /// Publish the initial reader status and start both sockets before
    /// dispatching any tool or ledger work. A second
    /// collector on the same folder, or another program on the port, makes
    /// this throw with one sentence.
    public func start() throws {
        // Own the data folder first. A copy that loses here has removed,
        // written and bound nothing, so it cannot disturb the one that won.
        switch CollectorDataFolder.takeOwnership(of: dataDirectory) {
        case .owned(let descriptor):
            ownership = descriptor
        case .heldElsewhere:
            throw StartError(message: "another visualizer-collector is already running on this data folder")
        case .failed:
            throw StartError(message: "the data folder could not be locked for this collector")
        }
        do {
            try startOwningFolder()
        } catch {
            shutDown()
            throw error
        }
    }

    private func startOwningFolder() throws {
        // Another copy already answering on this folder's socket: refuse
        // before touching its state file or its port.
        let control = ControlServer(socketURL: socketURL, router: CollectorRouter(daemon: self))
        if let location = try? ControlSocketLocation(socketURL: socketURL, create: false),
           case .ownSocket? = try? location.entry(), ControlServer.probe(location.routePath) == .answered {
            throw StartError(message: "another visualizer-collector is already running on this data folder")
        }
        guard writer.prepare() else {
            throw StartError(message: "the session state could not be initialized in the data folder")
        }
        var failure: String?
        owner.sync {
            var ready = false
            peerServer.start(network: settings.peerNetwork, onReady: { ready = true }, onFailure: { error in
                failure = PeerStateHTTPServer.startFailureSentence(error, port: self.configuration.peerPort)
            })
            serving = ready
            peerFailure = failure
        }
        if let failure { throw StartError(message: "the Other machines listener could not start: \(failure)") }
        do {
            try control.start()
        } catch let error as ControlSocketError {
            throw StartError(message: error == .alreadyRunning
                ? "another visualizer-collector is already running on this data folder"
                : "the control socket could not start: \(error.message)")
        } catch {
            throw StartError(message: "the control socket could not start")
        }
        self.control = control
        configuration.log("visualizer-collector: Other machines listener on loopback port \(boundPeerPort ?? configuration.peerPort); "
            + "local network \(settings.shareLAN ? "on" : "off"), Tailscale \(settings.shareTailscale ? "on" : "off")")

        sessions.start()
        if ledger != nil {
            let history = DispatchSource.makeTimerSource(queue: ledgerQueue)
            let interval = max(1, configuration.collectInterval)
            history.schedule(deadline: .now() + interval, repeating: interval)
            history.setEventHandler { [weak self] in self?.ledger?.refreshHistory() }
            history.resume()
            historyTimer = history
            scheduleLedgerRound(after: 0)
        }
        // The access log and the key list's last-use stamps reach disk often.
        let flush = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        flush.schedule(deadline: .now() + 5, repeating: 5)
        flush.setEventHandler { [weak self] in
            self?.accessLog.flush()
            self?.keyStore.flush()
        }
        flush.resume()
        flushTimer = flush
    }

    /// Stops the timers, ends publication (a pass still collecting writes
    /// nothing from here on), stops the control socket and the listener,
    /// flushes the access log and the key list, and releases the key list's
    /// lock and the data folder, in that order: the folder is given up only
    /// once nothing of this daemon can touch it.
    public func stop() {
        shutDown()
    }

    private func shutDown() {
        historyTimer?.cancel(); historyTimer = nil
        flushTimer?.cancel(); flushTimer = nil
        sessions.close()
        // Cancels a ledger round under way and waits for it; later rounds
        // (one may still be scheduled) do nothing.
        ledger?.close()
        control?.stop(); control = nil
        owner.sync { stopListener() }
        accessLog.flush()
        keyStore.flush()
        keyStore.close()
        if ownership >= 0 {
            _ = flock(ownership, LOCK_UN)
            close(ownership)
            ownership = -1
        }
    }

    /// The port the listener is bound to (the kernel's choice for 0).
    public var boundPeerPort: UInt16? { owner.sync { peerServer.boundPort } }

    // MARK: - The usage ledger (on `ledgerQueue`)

    /// Schedules one ledger round on `ledgerQueue`; each round schedules the
    /// next. A round after `stop()` does nothing and schedules nothing.
    private func scheduleLedgerRound(after delay: TimeInterval) {
        ledgerQueue.asyncAfter(deadline: .now() + max(0, delay)) { [weak self] in
            guard let self, let outcome = self.ledgerRoundOnLedgerQueue() else { return }
            self.scheduleLedgerRound(after: outcome.hasBacklog ? self.configuration.ledgerBacklogPause
                                                                : max(1, self.configuration.ledgerInterval))
        }
    }

    /// One round, then the listener re-reads `peer-usage.bin` at once (it
    /// also checks every 2 seconds). Same bytes keep the same ETag.
    private func ledgerRoundOnLedgerQueue() -> CollectorUsageLedger.RoundOutcome? {
        dispatchPrecondition(condition: .onQueue(ledgerQueue))
        guard let ledger, let outcome = ledger.runRound() else { return nil }
        peerServer.prepareUsageFactsIfChanged()
        noteLedger(outcome)
        return outcome
    }

    /// Tests: one ledger round now, on `ledgerQueue` (the scheduled rounds
    /// keep their own timing).
    @discardableResult
    func runLedgerRoundNow() -> CollectorUsageLedger.RoundOutcome? {
        ledgerQueue.sync { ledgerRoundOnLedgerQueue() }
    }

    /// One journal line per change of what the ledger round reports.
    private func noteLedger(_ outcome: CollectorUsageLedger.RoundOutcome) {
        let line: String
        if let failure = outcome.ledgerFailure {
            line = "usage ledger round failed (\(failure))"
        } else if let failure = outcome.historyFailure {
            line = "usage history not published (\(failure))"
        } else {
            switch outcome.publication {
            case .written, .unchanged: line = "usage facts published"
            case .notPublished(let reason): line = "usage facts not published (\(reason))"
            }
        }
        guard line != loggedLedger else { return }
        loggedLedger = line
        configuration.log("visualizer-collector: " + line)
    }

    // MARK: - Owner-queue state (CollectorRouter calls these inside `owner.sync`)

    var currentSettings: CollectorSettings { settings }
    var requireKeyOnThisMachine: Bool { requirement.isOn }
    var networkBindAttempts: Int { peerServer.networkBindAttempts }
    var listeningAddresses: [String] { serving ? peerServer.addresses : [] }

    /// Use the same deadline as the peer listener for status, doctor, limits
    /// and the provider directory. Preserve the last write time for diagnosis.
    var sessionStatus: (state: CollectorState?, writtenAt: Date?, problem: String?) {
        let last = writer.status
        guard let stamp = last.writtenAt else { return last }
        let age = -stamp.timeIntervalSinceNow
        guard age >= 0, age <= sessions.maximumAge else {
            return (nil, stamp, last.problem ?? "The last session snapshot is out of date.")
        }
        return last
    }

    /// Stores one setting the collector holds and applies it at once.
    /// Returns whether it changed; nothing changes when it cannot be saved.
    func set(_ id: String, _ on: Bool) -> Result<Bool, ControlFailure> {
        guard let current = settings.flag(id) else {
            return .failure(CollectorRouter.unavailable(id))
        }
        guard current != on else { return .success(false) }
        var next = settings
        next.set(id, on)
        do {
            try next.save(to: settingsURL)
        } catch {
            return .failure(.failed("settings_unavailable",
                                    "The setting could not be saved in the data folder; nothing changed."))
        }
        settings = next
        settingsProblem = nil
        requirement.isOn = next.requireKeyOnThisMachine
        shareNames.isOn = next.shareSessionNames
        shareUsageNames.isOn = next.shareUsageNames
        if serving { peerServer.update(network: next.peerNetwork) }
        peerServer.refreshAccess()
        configuration.log("visualizer-collector: \(id) \(on ? "on" : "off")")
        return .success(true)
    }

    /// The Other Mac listener, as `network status` and `status` show it.
    func listenerStatus() -> ListenerStatus {
        let network = settings.peerNetwork
        let networks = [DashboardNetworkScope.lan, .tailscale].map { scope -> NetworkReach in
            let status = serving ? peerServer.networkStatus(scope)
                : ListenerNetworkStatus(network: scope, wanted: network.allows(scope), addresses: [], closedReason: .listenerOff)
            return NetworkReach(network: status.network.rawValue, wanted: status.wanted, open: status.open,
                                addresses: status.addresses, closedReason: status.closedReason?.rawValue)
        }
        return ListenerStatus(name: "otherMac", enabled: true,
                              port: Int(peerServer.boundPort ?? configuration.peerPort), running: serving,
                              loopbackAddresses: serving ? ["127.0.0.1", "::1"] : [], networks: networks,
                              acceptedKeys: keyStore.validKeyCount(for: .peer),
                              failure: peerFailure ?? (serving ? peerServer.networkFailure : nil))
    }

    private func stopListener() {
        peerServer.stop()
        serving = false
    }

    /// One journal line per change of the addresses actually listening.
    private func noteAddresses() {
        let now = listeningAddresses
        guard now != loggedAddresses else { return }
        loggedAddresses = now
        configuration.log("visualizer-collector: Other machines network addresses: "
            + (now.isEmpty ? "none (loopback only)" : now.joined(separator: ", ")))
    }

    // MARK: - Machine name

    /// This machine's hostname, cut to what the Mac shows, or nil.
    public static func hostName() -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return nil }
        return PeerMachineName.sanitized(String(cString: buffer))
    }
}
