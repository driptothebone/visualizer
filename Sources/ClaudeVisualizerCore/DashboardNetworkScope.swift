import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Listener and peer must agree. A remote address cannot borrow another scope's switch.
public enum DashboardNetworkScope: String, Hashable, Sendable {
    case loopback, lan, tailscale

    public static func classify(_ literal: String) -> Self? {
        // Refuse scoped literals: a link-local address without an interface is ambiguous.
        guard !literal.contains("%") else { return nil }
        var v4 = in_addr()
        if literal.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            return classifyV4(withUnsafeBytes(of: &v4) { Array($0) })
        }
        var v6 = in6_addr()
        guard literal.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &v6) { Array($0) }
        if Array(bytes.prefix(12)) == [UInt8](repeating: 0, count: 10) + [0xff, 0xff] {
            return classifyV4(Array(bytes[12..<16]))
        }
        if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return .loopback }
        if Array(bytes.prefix(6)) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] { return .tailscale }
        if bytes[0] == 0xfc || bytes[0] == 0xfd { return .lan }
        return nil
    }

    private static func classifyV4(_ b: [UInt8]) -> Self? {
        if b[0] == 127 { return .loopback }
        if b[0] == 100 && (b[1] & 0xc0) == 0x40 { return .tailscale }
        if b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) ||
            (b[0] == 192 && b[1] == 168) { return .lan }
        return nil
    }
}

public struct DashboardNetworkSettings: Equatable {
    public static let lanKey = "webDashboardAllowLAN"
    public static let tailscaleKey = "webDashboardAllowTailscale"
    public static let requireKeyOnTailscaleKey = "webDashboardRequireKeyOnTailscale"
    public var requireKeyOnTailscale: Bool
    public static let requireKeyOnLANKey = "webDashboardRequireKeyOnLAN"
    public var requireKeyOnLAN: Bool
    public var lan: Bool
    public var tailscale: Bool

    public init(lan: Bool = false, tailscale: Bool = false, requireKeyOnLAN: Bool = false, requireKeyOnTailscale: Bool = false) {
        self.requireKeyOnLAN = requireKeyOnLAN
        self.requireKeyOnTailscale = requireKeyOnTailscale
        self.lan = lan
        self.tailscale = tailscale
    }

    public init(defaults: UserDefaults) {
        // Never migrate exposure from an earlier connect or server preference.
        self.init(lan: defaults.bool(forKey: Self.lanKey), tailscale: defaults.bool(forKey: Self.tailscaleKey),
                  requireKeyOnLAN: (defaults.object(forKey: Self.requireKeyOnLANKey) as? Bool) ?? defaults.bool(forKey: Self.lanKey),
                  requireKeyOnTailscale: defaults.bool(forKey: Self.requireKeyOnTailscaleKey))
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

    /// Set-based diff: only changed addresses close/open; loopback is never removed.
    public func addresses(from active: Set<String>) -> Set<String> {
        Set(["127.0.0.1", "::1"]).union(active.filter {
            guard let scope = DashboardNetworkScope.classify($0), scope != .loopback else { return false }
            return allows(scope)
        })
    }

    public func authorizedAddresses(from active: Set<String>, token: String?) -> Set<String> {
        authorizedAddresses(from: active, hasValidKey: DashboardRemoteAuthorization.hasToken(token))
    }

    /// Exposure and optional key requirements are independent per network.
    /// Existing enabled LAN exposure migrates to protected mode.
    public func authorizedAddresses(from active: Set<String>, hasValidKey: Bool) -> Set<String> {
        Self(lan: lan && (hasValidKey || !requireKeyOnLAN), tailscale: tailscale && (hasValidKey || !requireKeyOnTailscale),
             requireKeyOnLAN: requireKeyOnLAN, requireKeyOnTailscale: requireKeyOnTailscale).addresses(from: active)
    }

    /// Used only by the dashboard, never by Other Mac pairing.
    public func permitsKeylessTailscale(_ scope: DashboardNetworkScope) -> Bool {
        scope == .tailscale && permitsKeyless(scope)
    }

    public static func rebind(from old: Set<String>, to new: Set<String>) -> (close: Set<String>, open: Set<String>) {
        (old.subtracting(new), new.subtracting(old))
    }
}

public enum DashboardRemoteAuthorization {
    public static func hasToken(_ token: String?) -> Bool {
        guard let token else { return false }
        return !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Compare all positions even for differently sized candidates.
    public static func equal(_ a: String, _ b: String) -> Bool {
        let left = Array(a.utf8), right = Array(b.utf8)
        var difference = left.count ^ right.count
        for index in 0..<max(left.count, right.count) {
            difference |= Int((index < left.count ? left[index] : 0) ^ (index < right.count ? right[index] : 0))
        }
        return difference == 0
    }

    public static func authorized(cookie: String?, session: String) -> Bool {
        guard let cookie else { return false }
        let values = cookie.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        let matches = values.filter { $0.hasPrefix("visualizer_dashboard=") }
        guard matches.count == 1 else { return false }
        return equal(String(matches[0].dropFirst("visualizer_dashboard=".count)), session)
    }
}
