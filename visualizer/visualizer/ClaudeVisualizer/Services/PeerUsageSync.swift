import Foundation
import ClaudeVisualizerCore

/// Fetches the paired Mac's usage document and imports it into this Mac's
/// ledger as a separate machine (s128, F-121), so usage reports and the web
/// history chart cover both Macs live.
///
/// Rides the existing pairing: it only runs while the ONE "Other Mac" switch is
/// on and the peer snapshot is `live` (so a frozen or unreachable peer costs
/// nothing), dials the peer's own Visualizer listener
/// (`PeerRules.usageFactsURL`), and asks at most every
/// `DomainTiming.Peer.usageSyncInterval`. An unchanged document is a 304 via
/// its entity tag; a changed one REPLACES that Mac's previous import in one
/// transaction (`PeerUsageExchange.importDocument`), never adds to it.
///
/// Same network posture as `PeerStateClient`: an ephemeral session with no
/// cookies, cache, credentials or proxies, redirects refused, a hard resource
/// timeout, and the body ceiling enforced while it streams.
@Observable
@MainActor
final class PeerUsageSync: NSObject {
    enum Status: Equatable {
        case idle
        case waitingForPeer
        case syncing
        case synced(at: Date, label: String, factCount: Int?)
        case peerNeedsUpdate
        case failed(String)
    }

    private(set) var status: Status = .idle

    /// The last sync that succeeded, and what its document held. An unchanged
    /// document (304) moves only `at`; a failed sync changes nothing here.
    struct LastSync: Equatable {
        var at: Date
        let label: String
        let projectNames: PeerUsageExchange.NameArrival?
        let profileNames: PeerUsageExchange.NameArrival?
        let skippedFacts: Int
    }

    /// Nil until a sync succeeds for the machine's current addresses, key
    /// and switch (`contextDidChange`).
    private(set) var lastSync: LastSync?
    /// The address a sync could not connect to, while that is the last result.
    private var unreachedAddress: String?

    @ObservationIgnored private weak var peer: PeerStateClient?
    @ObservationIgnored private let importer: (Data) async -> PeerUsageExchange.ImportReceipt
    @ObservationIgnored private var session: URLSession!
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private let startedAt = Date()
    @ObservationIgnored private var lastAttemptAt: Date?
    @ObservationIgnored private var inFlight = false
    /// The entity tag of the last document IMPORTED (or found unchanged) from
    /// `entityTagAddress`. Only a successful import sets it, so a failed import
    /// is fetched in full again next time.
    @ObservationIgnored private var entityTag: String?
    @ObservationIgnored private var entityTagAddress: String?
    /// #222: the wire `installationID` of the last usage document read from
    /// this machine, with the address that served it and the machine's two
    /// addresses then (`PeerAddressIdentity`). Memory only; Settings' Save
    /// compares it (`PeerAddressSave`).
    @ObservationIgnored private var identityMemory: PeerAddressIdentity?

    init(peer: PeerStateClient, configuration: URLSessionConfiguration? = nil, automaticallyPoll: Bool = true,
         importer: @escaping (Data) async -> PeerUsageExchange.ImportReceipt) {
        self.peer = peer
        self.importer = importer
        super.init()
        let config = configuration ?? URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = DomainTiming.Peer.usageRequestTimeout
        config.timeoutIntervalForResource = PeerConnectionList.perMachine.usageResourceTimeout
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        guard automaticallyPoll else { return }
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// #94: a removed machine's sync stops for good.
    func stop() {
        timer?.invalidate()
        timer = nil
        status = .idle
        lastSync = nil
    }

    /// The machine's addresses, key or switch changed, or it refused the key:
    /// what the previous context gave says nothing about the new one. The tag
    /// goes too, so the next answer is a whole document that says what it
    /// holds. Called by `PeerStateClient` where it drops its own snapshot.
    func contextDidChange() {
        // A different machine or a retried key must not inherit the
        // previous attempt's fifteen-minute wait.
        lastAttemptAt = nil
        lastSync = nil
        entityTag = nil
        unreachedAddress = nil
        status = peer?.enabled == true ? .waitingForPeer : .idle
    }

    // MARK: Which machine this is (#222)

    /// The identity remembered for this machine's CURRENT addresses in this
    /// run; nil when none was read yet or the addresses changed since.
    var knownIdentity: PeerAddressIdentity? {
        guard let peer else { return nil }
        return identityMemory?.remembered(lan: peer.lanAddress, tailscale: peer.address)
    }

    var knownInstallation: String? { knownIdentity?.installation }

    /// Settings' Save applied new addresses: their identity when the Save
    /// read one, else nil, which drops what was remembered for the old ones.
    func rememberSavedIdentity(_ identity: PeerAddressIdentity?) {
        identityMemory = identity
    }

    /// Keeps `answer`, read while the machine had `lan`/`tailscale`, only if
    /// it still has exactly those addresses.
    private func remember(_ answer: PeerAddressIdentity.Answer, lan: String, tailscale: String) {
        guard let peer, peer.lanAddress == lan, peer.address == tailscale else { return }
        identityMemory = PeerAddressIdentity(answer, lanAddress: lan, tailscaleAddress: tailscale)
    }

    /// One usage-document fetch from `addresses`, in order, until one serves
    /// a document: its `installationID` and the address that served it, or
    /// nil when none could be read (not reachable, no usage route, nothing
    /// published, a refused key). The same session, key and bounds as a
    /// sync; nothing is imported.
    func probeInstallation(at addresses: [String]) async -> PeerAddressIdentity.Answer? {
        for address in addresses {
            guard let url = PeerRules.usageFactsURL(forPeerAddress: address) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            if let token = peer?.tokenProvider() { request.setValue(token, forHTTPHeaderField: "X-Visualizer-Peer-Token") }
            request.cachePolicy = .reloadIgnoringLocalCacheData
            if case .body(_, _, let installation?) = await Self.fetch(request, session: session) {
                return PeerAddressIdentity.Answer(installation: installation, address: address)
            }
        }
        return nil
    }

    /// Settings' Save asks this machine itself, at `lan`/`tailscale` (its
    /// addresses as the Save read them): its own request, whether or not a
    /// sync fetch is in flight (that one is neither awaited nor a reason to
    /// skip). Nil while it is off or nothing was read. The answer is kept
    /// for later saves only while the machine still has those addresses.
    func probeIdentity(lan: String, tailscale: String) async -> PeerAddressIdentity.Answer? {
        guard let peer, peer.enabled else { return nil }
        let addresses = PeerRules.addressCandidates(lan: lan, tailscale: tailscale)
        guard !addresses.isEmpty, let answer = await probeInstallation(at: addresses) else { return nil }
        remember(answer, lan: lan, tailscale: tailscale)
        return answer
    }

    /// Plain-language line for the Other Mac settings row.
    var statusText: String? {
        switch status {
        case .idle:
            return nil
        case .waitingForPeer:
            return "Usage sharing waits for that machine"
        case .syncing:
            return "Fetching that machine's usage…"
        case .synced(let at, let label, let count):
            // #138: the machine's own name (as the CLI head and the Settings
            // row show it), never the import label: the first machine's is
            // the wire's fixed "Other Mac".
            return PeerMachineNaming.usageSharedText(machine: peer?.displayLabel ?? label,
                                                     entries: count?.formatted(),
                                                     time: at.formatted(date: .omitted, time: .shortened))
        case .peerNeedsUpdate:
            return "That machine needs this Visualizer version to share usage"
        case .failed(let reason):
            if let unreachedAddress, let peer, peer.activeAddress != unreachedAddress { return nil }
            return "Usage sharing: \(reason)"
        }
    }

    /// What Settings shows when a sync needs the person, in their language;
    /// `statusText` is the command line's and stays English. Nil for a
    /// connection that failed on a path the machine no longer uses: it
    /// answers on its other path, where the next sync goes.
    var problemText: String? {
        switch status {
        case .idle, .waitingForPeer, .syncing, .synced:
            return nil
        case .peerNeedsUpdate:
            return VisualizerLocalization.text("That machine needs this Visualizer version to share usage")
        case .failed(let reason):
            if let unreachedAddress, let peer, peer.activeAddress != unreachedAddress { return nil }
            return VisualizerLocalization.format("Usage sharing: %@", VisualizerLocalization.text(reason))
        }
    }

    // Internal clock seam permits isolated transport checks without a live peer or timer.
    func tick(now: Date = Date()) {
        guard let peer, peer.enabled else {
            status = .idle
            return
        }
        guard peer.freshness == .live, let url = PeerRules.usageFactsURL(forPeerAddress: peer.activeAddress) else {
            if case .synced = status { return }
            status = .waitingForPeer
            return
        }
        guard !inFlight, now.timeIntervalSince(startedAt) >= DomainTiming.Peer.usageSyncFirstDelay else { return }
        let retryOnWorkingPath = unreachedAddress.map { $0 != peer.activeAddress } ?? false
        if let lastAttemptAt, !retryOnWorkingPath,
           now.timeIntervalSince(lastAttemptAt) < PeerConnectionList.perMachine.usageSyncInterval { return }
        lastAttemptAt = now
        inFlight = true
        if case .synced = status {} else { status = .syncing }

        let address = peer.activeAddress
        let addresses = (lan: peer.lanAddress, tailscale: peer.address)
        let generation = peer.authorizationGeneration
        if entityTagAddress != address {
            entityTag = nil
            entityTagAddress = address
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        if let token = peer.tokenProvider() { request.setValue(token, forHTTPHeaderField: "X-Visualizer-Peer-Token") }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let entityTag { request.setValue(entityTag, forHTTPHeaderField: "If-None-Match") }
        let urlSession: URLSession = session
        Task { [weak self] in
            let outcome = await Self.fetch(request, session: urlSession)
            guard let self else { return }
            // A refusal/credential/target change while usage was in flight must
            // not import bytes under the superseded authorization context.
            guard let peer = self.peer, peer.enabled, peer.freshness == .live,
                  peer.activeAddress == address, peer.authorizationGeneration == generation else {
                self.inFlight = false
                self.status = .waitingForPeer
                return
            }
            await self.finish(outcome, address: address, lan: addresses.lan, tailscale: addresses.tailscale,
                              generation: generation)
        }
    }

    private enum FetchOutcome: Sendable {
        case body(Data, entityTag: String?, installation: String?)
        case notModified
        case notServed
        case failure(String)
        /// The connection itself failed: no HTTP answer.
        case unreached(String)
    }

    private func finish(_ outcome: FetchOutcome, address: String, lan: String, tailscale: String, generation: Int) async {
        defer { inFlight = false }
        unreachedAddress = nil
        switch outcome {
        case .notModified:
            // Only an import sets the tag, and `contextDidChange` drops both,
            // so a 304 without a last sync answers nothing this Mac asked.
            guard var last = lastSync else {
                status = .failed(Self.refusalText("unreadable"))
                return
            }
            last.at = Date()
            lastSync = last
            status = .synced(at: last.at, label: last.label, factCount: nil)
        case .unreached(let message):
            unreachedAddress = address
            status = .failed(message)
        case .notServed:
            status = .peerNeedsUpdate
        case .failure(let message):
            status = .failed(message)
        case .body(let data, let tag, let installation):
            // #222: tagged with the address that served it and the
            // machine's addresses when this poll started.
            if let installation {
                remember(PeerAddressIdentity.Answer(installation: installation, address: address), lan: lan, tailscale: tailscale)
            }
            let receipt = await importer(data)
            // The context changed while the ledger worked: `contextDidChange`
            // already set the status, and this result is the old context's.
            guard peer?.authorizationGeneration == generation else { return }
            switch receipt.result {
            case .imported(let count, let label, _):
                synced(receipt, label: label, factCount: count, tag: tag, address: address)
            case .unchanged(let label):
                synced(receipt, label: label, factCount: nil, tag: tag, address: address)
            case .refused(let reason):
                status = .failed(Self.refusalText(reason))
            }
        }
    }

    private func synced(_ receipt: PeerUsageExchange.ImportReceipt, label: String, factCount: Int?, tag: String?, address: String) {
        let at = Date()
        lastSync = LastSync(at: at, label: label, projectNames: receipt.projectNames,
                            profileNames: receipt.profileNames, skippedFacts: receipt.skippedFacts)
        status = .synced(at: at, label: label, factCount: factCount)
        if address == entityTagAddress { entityTag = tag }
    }

    private static func refusalText(_ reason: String) -> String {
        switch reason {
        case "own_data": return "that machine reports this Mac's own ledger"
        case "nothing_to_import": return "that machine has no usage yet"
        case "newer_ledger_schema": return "that machine runs a newer Visualizer"
        case "too_large": return "that machine's usage is too large"
        case "peer_version_mismatch_update_both_macs": return "update Visualizer on both Macs to share usage"
        case "unreadable": return "could not read that machine's usage"
        default: return "import failed (\(reason))"
        }
    }

    private nonisolated static func fetch(_ request: URLRequest, session: URLSession) async -> FetchOutcome {
        let maxBytes = PeerConnectionList.perMachine.maxUsageBytes
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                bytes.task.cancel()
                return .failure("no response")
            }
            switch http.statusCode {
            case 200:
                break
            case 304:
                bytes.task.cancel()
                return .notModified
            case 404, 405:
                // An older peer build has no usage route.
                bytes.task.cancel()
                return .notServed
            case 503:
                bytes.task.cancel()
                return .failure("that machine has not published its usage yet")
            default:
                bytes.task.cancel()
                return .failure("HTTP \(http.statusCode)")
            }
            if response.expectedContentLength > Int64(maxBytes) {
                bytes.task.cancel()
                return .failure("that machine's usage is too large")
            }
            var data = Data()
            var chunk = [UInt8]()
            chunk.reserveCapacity(64 * 1024)
            for try await byte in bytes {
                chunk.append(byte)
                if chunk.count == 64 * 1024 {
                    data.append(contentsOf: chunk)
                    chunk.removeAll(keepingCapacity: true)
                    if data.count > maxBytes {
                        bytes.task.cancel()
                        return .failure("that machine's usage is too large")
                    }
                }
            }
            data.append(contentsOf: chunk)
            guard !data.isEmpty, data.count <= maxBytes else { return .failure("empty or oversized response") }
            // #222: read here, off the main actor, like the transfer itself.
            return .body(data, entityTag: http.value(forHTTPHeaderField: "ETag"),
                         installation: PeerUsageExchange.installationIdentity(data))
        } catch {
            return .unreached("no response")
        }
    }
}

/// Refuses redirects, exactly like `PeerStateClient`: the host allowlist is
/// only enforced on the first request, so a redirect could send the fetch
/// anywhere.
extension PeerUsageSync: URLSessionTaskDelegate {
    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
