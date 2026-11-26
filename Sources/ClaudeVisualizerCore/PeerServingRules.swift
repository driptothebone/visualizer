import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Pure decisions for Visualizer's OWN peer-state listener (s113).
///
/// The app serves its already-exported `state.json` at `/api/state` on
/// `PeerRules.appStatePort` so two Visualizers can peer with no external
/// service installed on either Mac. These rules decide who may read it and
/// which requests are legal (since s128 also `PeerUsageExchange.route`, this
/// Mac's own usage facts — never an imported fact); the socket shell in the app target
/// (`PeerStateHTTPServer`) contains no policy of its own.
///
/// Client and server recognize canonical loopback, RFC1918/ULA local-network,
/// and Tailscale IP literals; each remote scope needs its own explicit switch.
/// Only selected interface addresses are bound; public IPs and DNS are refused.
/// On remote listeners a shared token is required; it does not encrypt HTTP.
/// Per-request admission is gated by the independently selected listener and
public enum PeerServingRules {
    /// The 1.3.26 single shared-token rule. Kept for its regression checks;
    /// the listener itself judges named keys with `authorizesKey`.
    public static func authorizesToken(_ headers: [String], expected: String?, listenerHost: String) -> Bool {
        if let expected, DashboardRemoteAuthorization.hasToken(expected) {
            return headers.count == 1 && DashboardRemoteAuthorization.equal(headers[0], expected)
        }
        return DashboardNetworkScope.classify(listenerHost) == .loopback && headers.isEmpty
    }

    /// The header the other Mac sends its key in. The name is unchanged from
    /// the shared-token era, so an older Mac keeps talking to a newer one.
    public static let keyHeader = "x-visualizer-peer-token"

    /// How one request's `X-Visualizer-Peer-Token` headers were judged.
    public struct KeyDecision: Equatable, Sendable {
        public let outcome: AccessKeyOutcome
        /// The key's NAME when the credential matched a known key.
        public let keyName: String?
        /// Set only when the request may be served by a key (not same-Mac).
        public let identity: AccessKeyIdentity?

        public var granted: Bool { outcome.isGranted }
    }

    /// The named-key rule (agent-cli) for the Other Mac listener.
    ///
    /// * On a network listener exactly one header is required and judged with
    ///   the peer scope (an imported 1.3.26 shared token counts).
    /// * On loopback no key is needed — the Mac is reading itself — and a header
    ///   sent along is ignored, unless this Mac asks itself for a key: then
    ///   loopback is judged exactly like a network listener.
    /// * Two headers are ambiguous and refused as a wrong key.
    public static func authorizesKey(_ headers: [String], listenerHost: String, requireKeyOnThisMac: Bool,
                                     network: PeerNetworkSettings = .init(requireKeyOnLAN: true, requireKeyOnTailscale: true),
                                     verify: (String) -> AccessKeyVerdict) -> KeyDecision {
        let scope = normalized(listenerHost).flatMap(DashboardNetworkScope.classify)
        guard let scope else { return KeyDecision(outcome: .missing, keyName: nil, identity: nil) }
        if network.permitsKeyless(scope) {
            return KeyDecision(outcome: .keyless, keyName: nil, identity: nil)
        }
        guard ListenerAccess.keyRequired(listenerScope: scope, requireKeyOnThisMac: requireKeyOnThisMac) else {
            return KeyDecision(outcome: .sameMac, keyName: nil, identity: nil)
        }
        guard !headers.isEmpty else { return KeyDecision(outcome: .missing, keyName: nil, identity: nil) }
        guard headers.count == 1 else { return KeyDecision(outcome: .wrong, keyName: nil, identity: nil) }
        let verdict = verify(headers[0])
        return KeyDecision(outcome: verdict.outcome, keyName: verdict.keyName, identity: verdict.identity)
    }

    /// What the server should do with one parsed request.
    public enum Decision: Equatable, Sendable {
        /// Remote address (or Host header) outside the allowlist → 403.
        case forbidden
        /// Serve the state file (GET).
        case state
        /// Serve the state response's headers only (HEAD).
        case stateHeadersOnly
        /// Serve this Mac's shared-usage document (s128, F-121).
        case usageFacts
        /// Its headers only (HEAD).
        case usageFactsHeadersOnly
        /// Wrong method → 405.
        case methodNotAllowed
        /// Any other path → 404. No static files, no siblings, no listings.
        case notFound
    }

    public static func decision(method: String, path: String, remoteHost: String,
                                listenerHost: String? = nil,
                                network: PeerNetworkSettings = .init(tailscale: true)) -> Decision {
        guard allows(remoteHost: remoteHost, listenerHost: listenerHost ?? remoteHost, network: network) else { return .forbidden }
        guard method == "GET" || method == "HEAD" else { return .methodNotAllowed }
        let route = path.split(separator: "?").first.map(String.init) ?? path
        if route == PeerUsageExchange.route {
            return method == "HEAD" ? .usageFactsHeadersOnly : .usageFacts
        }
        guard route == "/api/state" || route == "/state" else { return .notFound }
        return method == "HEAD" ? .stateHeadersOnly : .state
    }

    /// Whether a connection from this remote address may be answered at all.
    ///
    /// Network.framework reports the literal peer address; on a dual-stack
    /// listener an IPv4 client can surface as an IPv4-mapped IPv6 literal
    /// (`::ffff:100.64.0.72`), so that form is unwrapped before the shared
    /// range check. Scoped literals (`%en0`) stay rejected by the underlying
    /// rule — link-local is LAN, and LAN is outside the trust boundary.
    public static func allows(remoteHost: String, listenerHost: String,
                              network: PeerNetworkSettings) -> Bool {
        guard let remote = normalized(remoteHost), let listener = normalized(listenerHost),
              let remoteScope = DashboardNetworkScope.classify(remote),
              let listenerScope = DashboardNetworkScope.classify(listener),
              network.allows(remoteScope) else { return false }
        return remoteScope == listenerScope
    }

    private static func normalized(_ host: String) -> String? {
        var text = host.lowercased()
        if text.hasPrefix("[") && text.hasSuffix("]") {
            text = String(text.dropFirst().dropLast())
        }
        if text.hasPrefix("::ffff:") && text.dropFirst(7).contains(".") {
            text = String(text.dropFirst(7))
        }
        return PeerRules.isAllowedPeerHost(text) ? text : nil
    }

    public static func isAllowedRemote(_ host: String) -> Bool {
        normalized(host) != nil
    }

    /// Host part of an HTTP `Host` header value (`100.64.0.7:8078`,
    /// `[fd7a:115c:a1e0::1]:8078`), parsed with URLComponents rather than a
    /// hand-split on ":" — a bracketed IPv6 literal has many colons. Nil when
    /// the value does not parse as a plain authority.
    public static func hostHeaderHost(_ value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !text.contains("/"), !text.contains("@") else { return nil }
        guard let components = URLComponents(string: "http://\(text)"),
              components.user == nil, components.password == nil,
              components.path.isEmpty, components.query == nil, components.fragment == nil,
              let host = components.host?.removingPercentEncoding, !host.isEmpty else { return nil }
        return host
    }

    /// Compare numeric addresses so equivalent IPv6 spellings still match.
    private static func sameLiteral(_ left: String, _ right: String) -> Bool {
        if left == right { return true }
        if left.contains(":") != right.contains(":") { return false }
        if left.contains(":") {
            var a = in6_addr(), b = in6_addr()
            guard left.withCString({ inet_pton(AF_INET6, $0, &a) }) == 1,
                  right.withCString({ inet_pton(AF_INET6, $0, &b) }) == 1 else { return false }
            return withUnsafeBytes(of: a) { Array($0) } == withUnsafeBytes(of: b) { Array($0) }
        }
        var a = in_addr(), b = in_addr()
        guard left.withCString({ inet_pton(AF_INET, $0, &a) }) == 1,
              right.withCString({ inet_pton(AF_INET, $0, &b) }) == 1 else { return false }
        return a.s_addr == b.s_addr
    }

    /// Require the Host header to name the literal listener IP. A DNS name or
    /// public IP may indicate rebinding and is refused.
    public static func isAllowedHostHeader(_ value: String, listenerHost: String? = nil,
                                           network: PeerNetworkSettings = .init(tailscale: true)) -> Bool {
        guard let host = hostHeaderHost(value), let normalizedHost = normalized(host) else { return false }
        guard let listenerHost else { return true } // Compatibility for pure legacy callers.
        guard let listener = normalized(listenerHost),
              let scope = DashboardNetworkScope.classify(listener),
              DashboardNetworkScope.classify(normalizedHost) == scope,
              network.allows(scope) else { return false }
        return sameLiteral(normalizedHost, listener)
    }
}
