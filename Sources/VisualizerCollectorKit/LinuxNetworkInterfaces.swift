import ClaudeVisualizerCore
import Foundation
import Glibc

/// This machine's local-network and Tailscale addresses, by Linux interface
/// names (the Mac's rule keys on `utun`, which Linux does not have).
///
/// - A Tailscale-range address (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`)
///   counts only on a `tailscale*` interface (tailscaled's `tailscale0`).
/// - A private-range address counts as the local network only on an
///   interface that is not a tunnel, VPN, container or VM bridge: binding a
///   Docker bridge or a WireGuard tunnel would expose the listener to
///   whatever sits behind it, which is not "the local network".
/// - Loopback and public addresses never count.
public enum LinuxNetworkInterfaces {
    /// Interface-name prefixes that are never the local network.
    public static let virtualPrefixes = [
        "tailscale", "tun", "tap", "wg", "utun", "zt", "docker", "br-", "veth", "virbr", "vnet",
        "lxc", "lxd", "incus", "podman", "cni", "flannel", "cali", "vxlan", "kube", "cilium",
    ]

    public static func permits(address: String, interface name: String) -> Bool {
        switch DashboardNetworkScope.classify(address) {
        case .tailscale: return name.hasPrefix("tailscale")
        case .lan: return !virtualPrefixes.contains { name.hasPrefix($0) }
        default: return false
        }
    }

    /// The addresses of up, running, non-loopback interfaces that
    /// `permits` accepts.
    public static func activeAddresses() -> Set<String> {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var addresses = Set<String>()
        var item = list
        while let interface = item?.pointee {
            defer { item = interface.ifa_next }
            let flags = UInt32(IFF_UP | IFF_RUNNING)
            guard interface.ifa_flags & flags == flags,
                  interface.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let address = interface.ifa_addr,
                  let literal = literal(address) else { continue }
            if permits(address: literal, interface: String(cString: interface.ifa_name)) {
                addresses.insert(literal)
            }
        }
        return addresses
    }

    private static func literal(_ address: UnsafeMutablePointer<sockaddr>) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            var ip = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            guard inet_ntop(AF_INET, &ip, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        case AF_INET6:
            var ip = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
            guard inet_ntop(AF_INET6, &ip, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        default:
            return nil
        }
        return String(cString: buffer)
    }
}
