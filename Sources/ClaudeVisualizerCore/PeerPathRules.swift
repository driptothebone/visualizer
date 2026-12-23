import Foundation

// MARK: - One machine's paths: LAN first, Tailscale as fallback (#139)

/// How ONE machine (the Other Mac, or any added machine) is reached when it
/// has a LAN address and a Tailscale address for the same computer.
///
/// Every poll is one ROUND. A round tries the machine's paths in order and
/// stops at the first one that answers, so a closed or unplugged LAN path
/// never shows the machine as unreachable while Tailscale answers. Earlier
/// builds tried ONE path per poll and moved on only at the next poll: with
/// the LAN path closed, a machine read "Can't reach" / "No response" for two
/// polls (two minutes with the dashboard closed) after its LAN address was
/// entered, and again whenever the LAN path was re-tried, although Tailscale
/// answered every time. Those gaps also let its rows drop out and come back.
///
/// The rules, all here so Linux tests replay them:
/// - Order (`paths`): the app's own listener on LAN, then on Tailscale, then
///   the legacy dashboard port on LAN, then on Tailscale. A port typed with
///   the address is the only port for that address.
/// - Sticky (`roundOrder`): a round starts on the path that answered last.
///   While that is not the preferred path, the preferred one is tried first
///   again after `preferredRetryAfterSuccesses` answers, in the same round as
///   the fallback, so going back to LAN never leaves a gap.
/// - No downgrade (`runRound`): the legacy dashboard port is tried only for
///   an address whose own listener is not there (connection failed, 404, 410
///   or 503), and never once any path refused the key in this round or since
///   the last answer. A refusal on LAN still lets Tailscale answer.
/// - One error (`RoundResult`): the round is a failure only when every path
///   failed. A path that failed while another answered is a quiet detail
///   line (`fallbackNote`), never the machine's error state.
public enum PeerPathRules {
    /// Answers on a less-preferred path before a round tries the preferred
    /// path first again (the same 12 polls as every earlier build).
    public static let preferredRetryAfterSuccesses = 12

    /// One way to dial the machine.
    public struct Path: Hashable, Sendable {
        public let address: String
        public let port: Int
        public let network: DashboardNetworkScope
        /// The legacy dashboard port, tried after the app's own listener on
        /// the same address. Never true for a port typed with the address.
        public let isPortFallback: Bool

        public init(address: String, port: Int, network: DashboardNetworkScope, isPortFallback: Bool) {
            self.address = address
            self.port = port
            self.network = network
            self.isPortFallback = isPortFallback
        }
    }

    /// What one request to one path gave.
    public enum Attempt<Answer: Sendable>: Sendable {
        /// Usable state.
        case answered(Answer)
        /// The machine is there and refused this Mac's key (401/403).
        case refused(status: Int)
        /// Nothing usable listens there: the connection failed, or the route
        /// is missing (404, 410, 503). The address's next port may be tried.
        case unavailable(String)
        /// Something answered, but not with usable state (another HTTP
        /// status, too large, unreadable). Never a reason to downgrade ports.
        case failed(String)
        /// The round was given up (the target changed or the app stopped it).
        case cancelled
    }

    /// Why one path did not answer in a round.
    public enum MissKind: Equatable, Sendable {
        case refused(status: Int)
        case unavailable
        case failed
    }

    public struct Miss: Equatable, Sendable {
        public let path: Path
        public let kind: MissKind
        public let message: String

        public init(path: Path, kind: MissKind, message: String) {
            self.path = path
            self.kind = kind
            self.message = message
        }
    }

    /// What one round gave.
    public enum RoundResult<Answer: Sendable>: Sendable {
        /// One path answered. `misses` are the paths tried before it.
        case answered(Answer, via: Path, misses: [Miss])
        /// No path answered and at least one refused the key.
        case refused(status: Int, misses: [Miss])
        /// No path answered and none refused.
        case unreachable(misses: [Miss])
        case cancelled
    }

    /// Every path for these addresses, in preference order (see the type's
    /// comment). Empty when neither address is a usable literal of its kind.
    public static func paths(lan: String, tailscale: String) -> [Path] {
        var own: [Path] = []
        var legacy: [Path] = []
        let routes: [(String, DashboardNetworkScope)] = [
            (PeerRules.addressCandidates(lan: lan, tailscale: "").first, .lan),
            (PeerRules.addressCandidates(lan: "", tailscale: tailscale).first, .tailscale)
        ].compactMap { address, network in address.map { ($0, network) } }
        for (address, network) in routes {
            let ports = PeerRules.portCandidates(forPeerAddress: address)
            guard let first = ports.first else { continue }
            own.append(Path(address: address, port: first, network: network, isPortFallback: false))
            legacy += ports.dropFirst().map { Path(address: address, port: $0, network: network, isPortFallback: true) }
        }
        return own + legacy
    }

    /// The order one round tries `paths` in: the path that answered last
    /// first, then the rest in preference order. Once the last answer came
    /// from a less-preferred path `successesOffPreferred` times, the round
    /// starts on the preferred path again.
    public static func roundOrder(_ paths: [Path], lastAnswered: Path?, successesOffPreferred: Int) -> [Path] {
        guard let last = lastAnswered, let preferred = paths.first, last != preferred, paths.contains(last),
              successesOffPreferred < preferredRetryAfterSuccesses else { return paths }
        return [last] + paths.filter { $0 != last }
    }

    /// How many answers the round just finished has counted off the
    /// preferred path: 0 on the preferred path; 1 when this round started on
    /// the preferred path and fell back; else one more than before.
    public static func successesOffPreferred(after via: Path, order: [Path], paths: [Path], previous: Int) -> Int {
        guard let preferred = paths.first, via != preferred else { return 0 }
        return order.first == preferred ? 1 : previous + 1
    }

    /// Runs one round: tries `order` one path at a time (one request in
    /// flight per machine, #125) until one answers.
    ///
    /// - Parameter alreadyRefused: the machine refused the key since its last
    ///   answer; the legacy dashboard port stays out of the round.
    public static func runRound<Answer: Sendable>(
        _ order: [Path],
        alreadyRefused: Bool,
        attempt: @Sendable (Path) async -> Attempt<Answer>
    ) async -> RoundResult<Answer> {
        var misses: [Miss] = []
        var unavailableAddresses = Set<String>()
        var refusal: Int?
        for (index, path) in order.enumerated() {
            if path.isPortFallback {
                // Never a downgrade from a refusal; only a stand-in for an
                // address whose own listener is not there. A sticky legacy
                // path (it answered last round) leads the round.
                guard !alreadyRefused, refusal == nil else { continue }
                guard index == 0 || unavailableAddresses.contains(path.address) else { continue }
            }
            if Task.isCancelled { return .cancelled }
            switch await attempt(path) {
            case .answered(let answer):
                return .answered(answer, via: path, misses: misses)
            case .refused(let status):
                refusal = refusal ?? status
                misses.append(Miss(path: path, kind: .refused(status: status), message: "HTTP \(status)"))
            case .unavailable(let message):
                unavailableAddresses.insert(path.address)
                misses.append(Miss(path: path, kind: .unavailable, message: message))
            case .failed(let message):
                misses.append(Miss(path: path, kind: .failed, message: message))
            case .cancelled:
                return .cancelled
            }
        }
        if let refusal { return .refused(status: refusal, misses: misses) }
        return .unreachable(misses: misses)
    }

    /// The quiet detail line after a round answered on `via`: why the more
    /// preferred network was skipped ("LAN: no answer, using Tailscale").
    /// Nil once the preferred network answers; `previous` when this round did
    /// not try a more preferred network (it started on the sticky fallback).
    public static func fallbackNote(via: Path, misses: [Miss], previous: String?) -> String? {
        guard via.network == .tailscale else { return nil }
        let skipped = misses.filter { $0.path.network == .lan }
        guard !skipped.isEmpty else { return previous }
        if skipped.contains(where: { if case .refused = $0.kind { return true } else { return false } }) {
            return VisualizerLocalization.text("LAN: key refused, using Tailscale")
        }
        return VisualizerLocalization.text("LAN: no answer, using Tailscale")
    }

    /// The machine's one error after a round in which no path answered:
    /// the shared reason when every path failed the same way, else each
    /// network's reason ("LAN: …; Tailscale: …").
    public static func failureText(_ misses: [Miss]) -> String? {
        guard let last = misses.last else { return nil }
        var order: [DashboardNetworkScope] = []
        var reasons: [DashboardNetworkScope: String] = [:]
        for miss in misses {
            if reasons[miss.path.network] == nil { order.append(miss.path.network) }
            // A network's last word wins: the legacy port's answer follows its own.
            reasons[miss.path.network] = miss.message
        }
        if Set(reasons.values).count <= 1 { return last.message }
        return order.map { networkName($0) + ": " + (reasons[$0] ?? "") }.joined(separator: "; ")
    }

    /// The visible line when a whole round got no usable answer (#18): with
    /// two routes it says both were tried. `paths` are the machine's own; a
    /// round without an answer always tries every network in them. No address
    /// is named; each route's reason stays in `failureText`.
    public static func noResponseText(paths: [Path]) -> String {
        let networks = Set(paths.map(\.network))
        return networks.isSuperset(of: [.lan, .tailscale])
            ? VisualizerLocalization.text("No response from this machine over LAN or Tailscale. Make sure Visualizer or its collector is running there with sharing turned on.")
            : VisualizerLocalization.text("No response from this machine. Make sure Visualizer or its collector is running there with sharing turned on.")
    }

    /// The status word for a machine that answers: through which network.
    public static func connectedText(via network: DashboardNetworkScope?) -> String {
        switch network {
        case .lan?: return VisualizerLocalization.text("Connected via LAN")
        case .tailscale?: return VisualizerLocalization.text("Connected via Tailscale")
        default: return VisualizerLocalization.text("Connected")
        }
    }

    /// A machine's identity for lists that must not reset when it switches
    /// paths: its configured addresses, never the path in use.
    public static func machineIdentity(lan: String, tailscale: String) -> String {
        "lan=" + lan + "|tailscale=" + tailscale
    }

    private static func networkName(_ network: DashboardNetworkScope) -> String {
        switch network {
        case .lan: return "LAN"
        case .tailscale: return "Tailscale"
        case .loopback: return "This Mac"
        }
    }
}
