import Foundation
import ClaudeVisualizerCore

/// Client for ANOTHER machine's exported state, fetched over Tailscale from
/// that machine's own Visualizer listener (`PeerRules.appStatePort`, s113) or,
/// as a fallback, its externally-run legacy dashboard service (:8077).
///
@Observable
@MainActor
final class PeerStateClient: NSObject {
    /// Persisted local switch. Default OFF on a fresh install.
    private(set) var enabled: Bool {
        didSet { defaults.set(enabled, forKey: keys.enabled) }
    }

    /// Persisted peer address — a canonical IP literal with optional port. Empty
    /// by default; hostnames are rejected so the validated destination is pinned.
    private(set) var address: String {
        didSet { defaults.set(address, forKey: keys.address) }
    }

    private(set) var lanAddress: String {
        didSet { defaults.set(lanAddress, forKey: keys.lanAddress) }
    }

    /// 1.5.16 — what THIS Mac calls the other Mac ("Studio", "build-box").
    /// Named by the viewer, so it works with any peer version and no protocol
    /// change. Empty shows the neutral "Other Mac".
    private(set) var localName: String {
        didSet {
            defaults.set(localName, forKey: keys.localName)
            onKnownNameChange?(knownName)
        }
    }

    func setLocalName(_ newValue: String) {
        let value = String(newValue.prefix(PeerMachineName.maximumLength))
        guard value != localName else { return }
        localName = value
    }
    /// Legacy address remains the Tailscale address, preserving paired upgrades.
    /// #139: the address of the path that answered last, else the preferred
    /// one. A round that is still trying paths never changes it, so usage
    /// sync and the Overview stay on the path that works.
    var activeAddress: String {
        if let answeredPath, paths.contains(answeredPath) { return answeredPath.address }
        let routes = PeerRules.addressCandidates(lan: lanAddress, tailscale: address)
        return routes.first ?? address
    }

    /// #139: every way to dial this machine, LAN first (`PeerPathRules`).
    var paths: [PeerPathRules.Path] { PeerPathRules.paths(lan: lanAddress, tailscale: address) }
    /// The path that answered last; a round starts there (`roundOrder`).
    private(set) var answeredPath: PeerPathRules.Path?
    /// The network the machine answers on now, for "Connected via …".
    var activeNetwork: DashboardNetworkScope? {
        guard let answeredPath, paths.contains(answeredPath) else { return nil }
        return answeredPath.network
    }
    /// Quiet detail while a less-preferred path answers ("LAN: no answer,
    /// using Tailscale"). Never an error: the machine is connected.
    private(set) var pathNote: String?
    /// False until the first round since the target changed has finished,
    /// so the very first round reads as checking, not as "no response".
    private(set) var hasFinishedRound = false
    /// Stable across path switches (#139): the configured addresses.
    var machineIdentity: String { PeerPathRules.machineIdentity(lan: lanAddress, tailscale: address) }
    @ObservationIgnored private var successesOffPreferred = 0

    /// Latest decoded snapshot, or nil if never successfully fetched.
    private(set) var state: PeerState? {
        // #138: a Linux collector's reported hostname comes with it.
        didSet { onKnownNameChange?(knownName) }
    }
    /// #138 (PR #219 round 1): called with `knownName` whenever it may have
    /// changed (a rename, a snapshot, a reset). The app feeds the FIRST
    /// machine's into `FirstMachineName`, which names its stored usage rows
    /// in reports and the history chart.
    @ObservationIgnored var onKnownNameChange: ((String?) -> Void)?
    /// Called on every snapshot publish or clear. Wired by the app to feed the
    /// Blob World server its display-only peer rows — the client itself stays
    /// ignorant of what consumers do with the snapshot.
    /// Receives each polled snapshot while it is LIVE, and nil otherwise.
    /// Consumers that keep peer data on screen (Blob World's peer blobs) must
    /// not outlive the snapshot's freshness: a frozen peer file keeps answering
    /// HTTP 200 forever, and re-publishing it on every poll kept a hung Mac's
    /// "working" blobs up indefinitely while the dashboard pane read stale
    /// (s125 audit).
    @ObservationIgnored var onSnapshot: ((PeerState?) -> Void)?
    /// Same bounded bytes from the existing poll, handed to the local dashboard.
    @ObservationIgnored var onDashboardSnapshot: ((Bool, String, Data?) -> Void)?
    private var dashboardRawState: Data?
    var dashboardSnapshot: (enabled: Bool, status: String, rawState: Data?) {
        guard enabled else { return (false, "off", nil) }
        if addressIsInvalid { return (true, "invalid", nil) }
        if let problem = credentialProblem { return (true, problem.status, nil) }
        if authenticationRefused { return (true, "auth_refused", nil) }
        switch freshness {
        case .live: return (true, "live", dashboardRawState)
        case .stale: return (true, "stale", nil)
        case .unreachable: return (true, "unreachable", nil)
        }
    }
    private func publishDashboardSnapshot() {
        let snapshot = dashboardSnapshot
        onDashboardSnapshot?(snapshot.enabled, snapshot.status, snapshot.rawState)
    }
    /// Last decode/transport failure, for the pane's placeholder text.
    private(set) var lastError: String?
    /// A reachable listener refused this pairing. Never downgrade to a dashboard
    /// after this verdict, even if the next request suffers packet loss.
    private(set) var authenticationRefused = false
    /// s128 (F-121): the shared-usage fetch that rides this pairing. Set once
    /// by the app; the settings row reads its status through here.
    var usageSync: PeerUsageSync?

    // Freshness inputs, all stamped on the LOCAL clock. See `PeerRules.freshness`:
    // the verdict is derived from whether the peer's snapshot is still ADVANCING,
    // never from an absolute comparison against the peer's own timestamp, because
    // a fast peer clock would otherwise keep a frozen snapshot looking live.
    private var lastSuccessAt: Date?
    private var lastAdvanceAt: Date?
    private var lastSeenGeneratedAt: Date?

    /// Bumped whenever the target changes, so a response from the previous peer
    /// can never be published under the new peer's label.
    @ObservationIgnored private var requestGeneration = 0
    var authorizationGeneration: Int { requestGeneration }

    // #139: which port and address a poll dials is `PeerPathRules`: a bare
    // address tries the peer Visualizer's own listener (:8078, s113) and then
    // the legacy dashboard service (:8077), within the same round, so a peer
    // running either is found in one poll. An address typed with an explicit
    // port has a single candidate.

    @ObservationIgnored var tokenProvider: () -> String? = { nil }
    /// Memory-only credential verdict supplied by the owner. Polling must never
    /// retry Keychain reads or turn a local denial into remote reachability.
    @ObservationIgnored var credentialProblemProvider: () -> (status: String, message: String)? = {
        ("missing_key", "Save a peer-scoped key created on that machine to read it here.")
    }
    var credentialProblem: (status: String, message: String)? {
        // A local credential failure says nothing about a keyless peer's policy.
        // Surface it only once the real endpoint has required authentication.
        authenticationRefused ? credentialProblemProvider() : nil
    }

    /// The port candidates this pane may dial right now, through the ONE policy
    /// that owns the rule. Never re-derived here.
    var portCandidates: [Int] {
        PeerRules.portCandidates(forPeerAddress: activeAddress)
    }

    /// True while the legacy dashboard port is still one of this pane's
    /// candidates. Explicit ports never rotate.
    var legacyDashboardPortIsCandidate: Bool {
        portCandidates.contains(PeerRules.legacyDashboardPort)
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var inFlight = false
    @ObservationIgnored private var fetchTask: Task<Void, Never>?
    @ObservationIgnored private var lastFetchStartedAt: Date?
    /// Set by the dashboard window. While it is closed the session rows are not on
    /// screen and only the shared quota still matters, so polling backs off.
    @ObservationIgnored var dashboardIsOpen = false
    /// Dedicated ephemeral session: no shared cookie jar, no credential store, no
    /// on-disk cache, and (via the delegate below) no redirect following.
    @ObservationIgnored private var session: URLSession!

    /// #125: every machine's client builds its OWN session from this, with
    /// that machine's bounds (`PeerConnectionList.perMachine`), so a slow or
    /// unreachable machine never shares a connection pool or timeout with another.
    static func makeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        // Empty, explicit proxy configuration prevents CFNetwork from routing
        // private peer telemetry through macOS System Configuration proxies.
        config.connectionProxyDictionary = [:]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = PeerConnectionList.perMachine.requestTimeout
        // `timeoutIntervalForRequest` is only the max gap BETWEEN bytes. Without a
        // resource ceiling a trickling peer could hold the single in-flight slot
        // open indefinitely and silently stop all polling.
        config.timeoutIntervalForResource = PeerConnectionList.perMachine.requestResourceTimeout
        return config
    }

    /// The ONE pairing switch (s113): "Other Mac" means communicate both ways —
    /// this client polls the peer, and `ExternalServicesController` serves our
    /// state to them, both driven by this same persisted key. The controller
    /// reads it at launch so serving starts without any UI having appeared.
    nonisolated static let pairingEnabledDefaultsKey = "peerStateEnabled"

    /// #94: which of this Mac's peer connections this client reads. The first
    /// (`PeerConnectionList.primaryID`, the default) is the one Other Mac
    /// connection of every earlier build, in its exact legacy keys
    /// (`peerStateEnabled`, `peerStateAddress`, `peerLANAddress` and the
    /// viewer-side name). Any other id reads its own suffixed keys.
    let connectionID: String
    @ObservationIgnored private let keys: PeerConnectionList.Keys

    init(defaults: UserDefaults = .standard,
         configuration: URLSessionConfiguration? = nil,
         automaticallyPoll: Bool = true,
         connectionID: String = PeerConnectionList.primaryID) {
        let keys = PeerConnectionList.keys(for: connectionID)
        self.defaults = defaults
        self.connectionID = connectionID
        self.keys = keys
        self.enabled = defaults.bool(forKey: keys.enabled)
        self.address = defaults.string(forKey: keys.address) ?? ""
        self.lanAddress = defaults.string(forKey: keys.lanAddress) ?? ""
        // Only the first connection ever had a 1.5.15 sender-side name to adopt.
        self.localName = connectionID == PeerConnectionList.primaryID
            ? PeerMachineName.migrated(defaults) ?? ""
            : PeerMachineName.sanitized(defaults.string(forKey: keys.localName)) ?? ""
        super.init()
        session = URLSession(
            configuration: configuration ?? Self.makeSessionConfiguration(),
            delegate: self,
            delegateQueue: nil
        )
        if automaticallyPoll { startPolling() }
    }

    var stateURL: URL? { PeerRules.stateURL(forPeerAddress: activeAddress) }

    /// This machine's own session settings (#125), for checks.
    var sessionConfiguration: URLSessionConfiguration { session.configuration }

    /// This machine's poll cadence right now: open or idle dashboard window.
    var pollInterval: TimeInterval {
        dashboardIsOpen ? PeerConnectionList.perMachine.openPollInterval : PeerConnectionList.perMachine.idlePollInterval
    }

    /// Human label for this peer, rendered in every machine tag: the name the
    /// owner gave it on THIS Mac; else, for a Linux collector only, the
    /// hostname it reports (`PeerState.reportedMachineLabel`, P6); otherwise
    /// the neutral "Other Mac". A Mac peer's self-reported name is never shown
    /// (1.5.16: the viewer names the peer; its listener sends "Other Mac").
    var displayLabel: String {
        PeerMachineName.sanitized(localName) ?? state?.reportedMachineLabel ?? VisualizerLocalization.text("Other machine")
    }

    /// #138 (PR #219 round 1): the name `displayLabel` shows when the app
    /// knows one (the name given here, else a Linux collector's hostname),
    /// nil otherwise. Same order as `displayLabel`, without its fallback.
    var knownName: String? {
        PeerMachineName.sanitized(localName) ?? state?.reportedMachineLabel
    }

    /// True when the switch is on but the address cannot be turned into a legal
    /// peer URL — surfaced in the UI so a typo is visible rather than silent.
    var addressIsInvalid: Bool {
        enabled && (!address.isEmpty || !lanAddress.isEmpty) &&
            PeerRules.addressCandidates(lan: lanAddress, tailscale: address).isEmpty
    }

    /// Computed at read time from local-clock stamps, so the safety gate never
    /// depends on a UI timer running — the dashboard window is opened and closed
    /// like a normal app window, and a view-owned tick would freeze the verdict
    /// whenever it is shut.
    var freshness: PeerRules.Freshness {
        guard enabled, credentialProblem == nil, !authenticationRefused else { return .unreachable }
        return PeerRules.freshness(
            PeerRules.FreshnessInputs(
                lastSuccessAt: lastSuccessAt,
                lastAdvanceAt: lastAdvanceAt,
                hasTimestamp: lastSeenGeneratedAt != nil
            ),
            now: Date()
        )
    }

    /// Distinguishes the two ways a snapshot can be `.stale`, so the pane can say
    /// which one happened instead of asserting a diagnosis that may be wrong.
    var staleBecauseNoTimestamp: Bool {
        state != nil && lastSeenGeneratedAt == nil
    }

    /// Combined live rows for Overview and the global summary.
    var visibleSessions: [PeerSession] {
        guard freshness == .live, let state else { return [] }
        return PeerRules.visibleSessions(state.sessions)
    }

    /// A live-only section starts from the full, fresh snapshot so another
    /// tool cannot use up its display cap.
    func liveSessions(provider: SessionProvider) -> [PeerSession] {
        guard freshness == .live, let state else { return [] }
        return PeerRules.visibleSessions(state.sessions, provider: provider)
    }

    /// Antigravity also lists threads T3 reported ended (#11).
    var listedSessions: [PeerSession] {
        guard freshness == .live, let state else { return [] }
        return PeerRules.listedSessions(state.sessions)
    }

    /// Weekly account readings survive a temporarily offline peer. Short
    /// windows still require a live snapshot; changing/removing a peer clears state.
    func rateLimits(provider: String) -> PeerRateLimits? {
        guard enabled, !authenticationRefused, answeredPath?.port != PeerRules.legacyDashboardPort,
              let limits = state?.rateLimits?[provider], !limits.isDashboardObservation else { return nil }
        if freshness == .live { return limits }
        return PeerRateLimits(weekly: limits.weekly, fableWeekly: limits.fableWeekly,
            weeklySource: limits.weeklySource, weeklyFetchedAt: limits.weeklyFetchedAt,
            weeklyAccountFingerprint: limits.weeklyAccountFingerprint, failureCode: limits.failureCode)
    }

    /// Peer capacity export for one GLM/Kimi lane, or nil when the peer is not
    /// live (s126). Display-only; never re-exported.
    func capacity(provider: SubscriptionConnectorProviderID) -> PeerCapacity? {
        guard freshness == .live else { return nil }
        return state?.capacity?[provider.rawValue]
    }

    /// Peer prepaid balance for one provider (`deepseek`), or nil when the
    /// peer is not live (s126). Display-only; never re-exported.
    func balance(provider: String) -> PeerBalance? {
        guard freshness == .live else { return nil }
        return state?.balances?[provider]
    }

    /// Peer week-to-date aggregate for one provider, or nil when the peer is
    /// not live. Display-only by contract (F-096): these values are rendered
    /// machine-labeled and must never fold into local accumulators or exports.
    func weekly(provider: String) -> PeerWeekly? {
        guard freshness == .live else { return nil }
        return state?.weekly?[provider]
    }

    func toggle() {
        enabled.toggle()
        clearSnapshot()
        fetchNow()
    }

    /// #94: ends this client for good (a removed machine). The poll timer
    /// stops, an in-flight request is cancelled and every published snapshot
    /// is revoked. Nothing is written to its preferences.
    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        clearSnapshot()
    }

    func setAddress(_ newValue: String) {
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != address else { return }
        address = trimmed
        clearSnapshot()
        fetchNow()
    }

    func setLANAddress(_ newValue: String) {
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != lanAddress else { return }
        lanAddress = trimmed
        clearSnapshot()
        fetchNow()
    }

    /// A saved/retried/removed key changes the authorization context. Discard an
    /// in-flight old-key response and re-evaluate the real peer endpoint now.
    func credentialsDidChange() {
        // Retry/new credentials are not evidence that a reachable peer now
        // accepts us. Keep its refusal and route until that endpoint succeeds.
        clearSnapshot(resetAuthorization: !authenticationRefused)
        fetchNow()
    }

    private func clearSnapshot(resetAuthorization: Bool = true) {
        // Invalidate any in-flight response so the previous peer's data can never
        // land under the new peer's label — and cancel the transfer itself, so
        // the superseded request stops consuming the network rather than running
        // to its resource timeout.
        requestGeneration &+= 1
        fetchTask?.cancel()
        fetchTask = nil
        inFlight = false
        lastFetchStartedAt = nil
        if resetAuthorization {
            answeredPath = nil
            successesOffPreferred = 0
            pathNote = nil
            hasFinishedRound = false
            authenticationRefused = false
            lastError = nil
        }
        state = nil
        lastSuccessAt = nil
        lastAdvanceAt = nil
        lastSeenGeneratedAt = nil
        dashboardRawState = nil
        onSnapshot?(nil)
        publishDashboardSnapshot()
    }

    /// Internal (#94) so an additional machine's client starts polling only
    /// after its key provider is wired. Call at most once.
    func startPolling() {
        guard pollTimer == nil else { return }
        fetchNow()
        let timer = Timer(timeInterval: PeerConnectionList.perMachine.openPollInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.fetchIfDue() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    /// Fetch respecting the current cadence. The timer ticks at the fast rate;
    /// this is what actually decides whether a request goes out.
    private func fetchIfDue() {
        let interval = pollInterval
        if let last = lastFetchStartedAt, Date().timeIntervalSince(last) < interval - 0.5 { return }
        fetchNow()
    }

    func fetchNow() {
        // #139: one round tries every path (LAN, then Tailscale; the app's
        // listener before the compatibility dashboard) until one answers.
        let paths = self.paths
        guard enabled, !paths.isEmpty else { return }
        // One request at a time: a sleeping peer can hang until timeout, and
        // stacking requests behind it would pile up. The round dials its paths
        // one after another, and the resource timeout above guarantees each
        // request, and so the slot, is always released.
        guard !inFlight else { return }
        inFlight = true
        lastFetchStartedAt = Date()
        let generation = requestGeneration
        let order = PeerPathRules.roundOrder(paths, lastAnswered: answeredPath,
                                             successesOffPreferred: successesOffPreferred)
        let token = tokenProvider()
        let alreadyRefused = authenticationRefused
        let urlSession: URLSession = session

        fetchTask = Task { [weak self] in
            let result = await PeerPathRules.runRound(order, alreadyRefused: alreadyRefused) {
                (path: PeerPathRules.Path) async -> PeerPathRules.Attempt<Fetched> in
                guard let url = PeerRules.stateURL(forPeerAddress: path.address, defaultPort: path.port) else {
                    return .failed("Invalid peer address")
                }
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                if let token, !token.isEmpty {
                    request.setValue(token, forHTTPHeaderField: "X-Visualizer-Peer-Token")
                }
                request.timeoutInterval = PeerConnectionList.perMachine.requestTimeout
                request.cachePolicy = .reloadIgnoringLocalCacheData
                return await PeerStateClient.performFetch(request, session: urlSession)
            }
            guard let self else { return }
            // Discard anything that belongs to a superseded target.
            guard generation == self.requestGeneration else { return }
            self.inFlight = false
            self.fetchTask = nil
            guard self.enabled else { return }
            switch result {
            case .answered(let fetched, let via, let misses):
                let peerState = fetched.state
                let now = Date()
                self.state = peerState
                self.dashboardRawState = fetched.raw
                self.lastError = nil
                self.authenticationRefused = false
                self.lastSuccessAt = now
                // Advance-detection: only move the stamp when the peer's own
                // timestamp actually CHANGED. A frozen file keeps returning the
                // same value, so this stops moving and the pane decays to stale.
                if let generated = peerState.generatedAt {
                    if generated != self.lastSeenGeneratedAt {
                        self.lastSeenGeneratedAt = generated
                        self.lastAdvanceAt = now
                    }
                } else {
                    self.lastSeenGeneratedAt = nil
                    self.lastAdvanceAt = nil
                }
                // Sticky on the path that answered. A less-preferred path (the
                // dashboard port, or Tailscale while LAN is down) is left for
                // the preferred one every 12 answers, inside one round: a
                // dashboard fallback has sessions but no account proof, and
                // staying there forever silently strands Claude quota.
                self.successesOffPreferred = PeerPathRules.successesOffPreferred(
                    after: via, order: order, paths: paths, previous: self.successesOffPreferred)
                self.answeredPath = via
                self.pathNote = PeerPathRules.fallbackNote(via: via, misses: misses, previous: self.pathNote)
                self.hasFinishedRound = true
                self.onSnapshot?(self.freshness == .live ? peerState : nil)
                self.publishDashboardSnapshot()
            case .refused(let status, _):
                // No path answered and one refused the key. Unlike transient
                // packet loss, a definitive refusal revokes all previously
                // published state, including quota and Blob World.
                self.clearSnapshot(resetAuthorization: false)
                self.answeredPath = nil
                self.pathNote = nil
                self.hasFinishedRound = true
                self.authenticationRefused = true
                self.lastError = "That machine refused this key (HTTP \(status)). Save a valid peer-scoped key created on that machine."
                self.publishDashboardSnapshot()
            case .unreachable(let misses):
                // Every path failed. No hysteresis needed here: `freshness`
                // already ages out from `lastSuccessAt`, so one dropped packet
                // cannot collapse the pane to offline and snap the shared
                // quota back to local-only.
                self.hasFinishedRound = true
                if !self.authenticationRefused { self.lastError = PeerPathRules.failureText(misses) ?? self.lastError }
                self.publishDashboardSnapshot()
            case .cancelled:
                self.publishDashboardSnapshot()
            }
        }
    }

    /// One answer's decoded state and the exact bytes it came in.
    private struct Fetched: Sendable {
        let state: PeerState
        let raw: Data
    }

    /// Streams the response and enforces the payload ceiling DURING the download.
    ///
    /// The previous completion-handler data task buffered the entire body in
    /// memory before either size check could run, so the "ceiling" only guarded
    /// the decode — a hostile or runaway peer streaming a chunked body (no
    /// Content-Length to inspect) could still balloon RAM for the full resource
    /// timeout on every poll (s101 re-audit). Here the transfer is cancelled the
    /// moment the running count crosses the cap, and a non-200 or oversized
    /// declared length stops the body from being read at all.
    private nonisolated static func performFetch(
        _ request: URLRequest,
        session: URLSession
    ) async -> PeerPathRules.Attempt<Fetched> {
        let maxBytes = PeerConnectionList.perMachine.maxPayloadBytes
        do {
            let (bytes, response) = try await session.bytes(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                // 403 is the peer's own allowlist refusing us; 404 is its service
                // running with no state.json yet. Both are "reachable but no data"
                // and must NOT read as success — copying the plain reachability
                // probe here would show a green peer next to an empty list.
                bytes.task.cancel()
                if http.statusCode == 401 || http.statusCode == 403 {
                    return .refused(status: http.statusCode)
                }
                if [404, 410, 503].contains(http.statusCode) {
                    return .unavailable("HTTP \(http.statusCode)")
                }
                return .failed("HTTP \(http.statusCode)")
            }
            if response.expectedContentLength > Int64(maxBytes) {
                bytes.task.cancel()
                return .failed("Peer payload too large")
            }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxBytes {
                    bytes.task.cancel()
                    return .failed("Peer payload too large")
                }
            }
            guard !data.isEmpty else { return .failed("Empty response") }
            do { return .answered(Fetched(state: try PeerState.decode(data), raw: data)) }
            catch { return .failed("Could not read peer state") }
        } catch is CancellationError {
            return .cancelled
        } catch {
            if (error as NSError).code == NSURLErrorCancelled { return .cancelled }
            return .unavailable("Could not connect to that machine.")
        }
    }
}

/// Refuses redirects. Without this, the host allowlist would only be enforced on
/// the FIRST request: a peer response carrying a 302 would redirect the recurring
/// 5-second poll to any host and any scheme, turning a validated tailnet address
/// into an outbound request to somewhere else entirely.
extension PeerStateClient: URLSessionTaskDelegate {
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
