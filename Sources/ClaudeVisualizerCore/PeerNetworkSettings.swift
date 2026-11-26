import Foundation

/// Peer exposure is independent of the web dashboard. Legacy paired installs
/// retain only their existing tailnet exposure; a new install exposes neither.
public struct PeerNetworkSettings: Equatable {
    public static let lanKey = "peerAllowLocalNetwork"
    public static let tailscaleKey = "peerAllowTailscale"
    public static let legacyPairingKey = "peerStateEnabled"
    public static let requireKeyOnLANKey = "peerRequireKeyOnLAN"
    public var requireKeyOnLAN: Bool
    public static let requireKeyOnTailscaleKey = "peerRequireKeyOnTailscale"
    public var requireKeyOnTailscale: Bool
    public var lan: Bool
    public var tailscale: Bool

    public init(lan: Bool = false, tailscale: Bool = false, requireKeyOnLAN: Bool = false, requireKeyOnTailscale: Bool = false) {
        self.requireKeyOnLAN = requireKeyOnLAN
        self.requireKeyOnTailscale = requireKeyOnTailscale
        self.lan = lan
        self.tailscale = tailscale
    }

    public init(defaults: UserDefaults) {
        lan = defaults.bool(forKey: Self.lanKey)
        // Before this setting existed, the enabled Other Mac listener always
        // served Tailscale, even on a hub with no outbound peer address.
        // The controller persists this migration result at first launch, so a
        // newly enabled pairing cannot accidentally trigger it on next launch.
        let legacyTailnet = defaults.bool(forKey: Self.legacyPairingKey)
        tailscale = (defaults.object(forKey: Self.tailscaleKey) as? Bool) ?? legacyTailnet
        // Only pre-existing exposure inherits mandatory authentication. Persist
        // this result before any new switch is enabled; never touch stored keys.
        requireKeyOnLAN = (defaults.object(forKey: Self.requireKeyOnLANKey) as? Bool) ?? lan
        requireKeyOnTailscale = (defaults.object(forKey: Self.requireKeyOnTailscaleKey) as? Bool) ?? tailscale
    }

    public func save(defaults: UserDefaults) {
        defaults.set(requireKeyOnLAN, forKey: Self.requireKeyOnLANKey)
        defaults.set(requireKeyOnTailscale, forKey: Self.requireKeyOnTailscaleKey)
        defaults.set(lan, forKey: Self.lanKey)
        defaults.set(tailscale, forKey: Self.tailscaleKey)
    }

    public func requiresKey(_ scope: DashboardNetworkScope) -> Bool {
        switch scope {
        case .loopback: false // Local protection is evaluated separately per request.
        case .lan: requireKeyOnLAN
        case .tailscale: requireKeyOnTailscale
        }
    }

    public func permitsKeyless(_ scope: DashboardNetworkScope) -> Bool {
        scope != .loopback && allows(scope) && !requiresKey(scope)
    }

    public func allows(_ scope: DashboardNetworkScope) -> Bool {
        switch scope {
        case .loopback: true
        case .lan: lan
        case .tailscale: tailscale
        }
    }

    public func addresses(from active: Set<String>) -> Set<String> {
        Set(["127.0.0.1", "::1"]).union(active.filter {
            guard let scope = DashboardNetworkScope.classify($0), scope != .loopback else { return false }
            return allows(scope)
        })
    }

    public func authorizedAddresses(from active: Set<String>, token: String?) -> Set<String> {
        authorizedAddresses(from: active, hasValidKey: DashboardRemoteAuthorization.hasToken(token))
    }

    /// Bind an opted-in network if keyless, or if a valid peer key exists.
    /// Existing enabled networks migrate to protected mode.
    public func authorizedAddresses(from active: Set<String>, hasValidKey: Bool) -> Set<String> {
        Self(lan: lan && (hasValidKey || !requireKeyOnLAN),
             tailscale: tailscale && (hasValidKey || !requireKeyOnTailscale),
             requireKeyOnLAN: requireKeyOnLAN, requireKeyOnTailscale: requireKeyOnTailscale).addresses(from: active)
    }
}
