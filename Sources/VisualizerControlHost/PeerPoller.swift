import ClaudeVisualizerCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The test host's side of "Other Mac": every 2 seconds it reads the other
/// instance's `/api/state`, sending the key that instance issued in
/// `X-Visualizer-Peer-Token` — the same header and the same address rules
/// (`PeerRules`) as the app's own client.
///
/// It is deliberately simpler than the app's client: one address (the local
/// network one wins when both are set, as in the app), no port rotation, and
/// no ageing — the connection reads `live` after a good answer and
/// `unreachable` after a failed one, with the reason in `lastError`. Every
/// property is read and written on the owner queue only.
final class PeerPoller: NSObject, URLSessionTaskDelegate {
    static let interval: TimeInterval = 2
    static let keyHeader = "X-Visualizer-Peer-Token"

    private let owner: DispatchQueue
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 5
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // An IP literal is dialled directly, never through a system proxy.
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()
    private var timer: DispatchSourceTimer?
    private var inFlight = false
    /// Bumped on every change of target or key, so an answer to an older
    /// request is never published.
    private var generation = 0

    private(set) var lanAddress = ""
    private(set) var tailscaleAddress = ""
    /// The key the OTHER instance created for this one. Memory only: the test
    /// host never uses the Keychain and never writes it to disk.
    private(set) var outboundKey: String?
    private(set) var connection = "off"
    private(set) var activeAddress: String?
    private(set) var machineName: String?
    private(set) var lastError: String?
    /// Fed to the local dashboard's peer view, as the app does.
    var onSnapshot: ((_ enabled: Bool, _ status: String, _ state: Data?) -> Void)?

    var isRunning: Bool { timer != nil }

    init(owner: DispatchQueue) {
        self.owner = owner
        super.init()
    }

    func start() {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: owner)
        source.schedule(deadline: .now(), repeating: Self.interval)
        source.setEventHandler { [weak self] in self?.poll() }
        timer = source
        refreshTarget()
        source.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        generation &+= 1
        inFlight = false
        connection = "off"
        activeAddress = nil
        machineName = nil
        lastError = nil
        onSnapshot?(false, "off", nil)
    }

    func setAddresses(lan: String, tailscale: String) {
        lanAddress = lan
        tailscaleAddress = tailscale
        generation &+= 1
        inFlight = false
        machineName = nil
        lastError = nil
        refreshTarget()
        if isRunning { poll() }
    }

    func setOutboundKey(_ key: String?) {
        outboundKey = key
        generation &+= 1
        inFlight = false
        if isRunning { poll() }
    }

    /// The address the next poll dials, or `invalid` when none is usable.
    private func refreshTarget() {
        guard isRunning else { return }
        activeAddress = PeerRules.addressCandidates(lan: lanAddress, tailscale: tailscaleAddress).first
        if activeAddress == nil {
            connection = "invalid"
        } else if connection == "off" || connection == "invalid" {
            connection = "unreachable"
        }
    }

    private func poll() {
        guard isRunning, !inFlight else { return }
        refreshTarget()
        guard let address = activeAddress,
              case .success(let port) = HostSafety.pinnedTestPort(forPeerAddress: address),
              let url = PeerRules.stateURL(forPeerAddress: address, defaultPort: port) else {
            connection = "invalid"
            onSnapshot?(true, "invalid", nil)
            return
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        if let outboundKey { request.setValue(outboundKey, forHTTPHeaderField: Self.keyHeader) }
        inFlight = true
        let started = generation
        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            let status = (response as? HTTPURLResponse)?.statusCode
            let message = error?.localizedDescription
            self.owner.async {
                guard started == self.generation, self.isRunning else { return }
                self.inFlight = false
                self.finish(status: status, data: data, error: message)
            }
        }.resume()
    }

    private func finish(status: Int?, data: Data?, error: String?) {
        if let status, status == 200, let data, !data.isEmpty, let state = try? PeerState.decode(data) {
            connection = "live"
            machineName = state.machineName
            lastError = nil
            onSnapshot?(true, "live", data)
            return
        }
        connection = "unreachable"
        switch status {
        case 403?:
            lastError = "HTTP 403: that machine refused this Mac (no key, a wrong key, or a revoked or expired one)"
        case let code?:
            lastError = code == 200 ? "That machine's answer could not be read" : "HTTP \(code)"
        case nil:
            lastError = error ?? "No answer"
        }
        onSnapshot?(true, "unreachable", nil)
    }

    /// Never follow a redirect: the address allowlist applies to every request.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func invalidate() {
        session.invalidateAndCancel()
    }
}
