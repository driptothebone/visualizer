#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(Security)
import Security
#endif

/// Web dashboard sign-in sessions (agent-cli lane).
///
/// Signing in at `/login` with a key issues a fresh random session id, bound to
/// that key and to the network the sign-in arrived on. The browser keeps it in
/// the `visualizer_dashboard` cookie, unchanged from 1.3.26.
///
/// Rules this type owns:
///
/// * an id is 32 random bytes, hex; the table stores only its SHA-256, so a
///   timing difference in the dictionary lookup says nothing about a real id;
/// * a session answers only on the network it was issued for — a cookie from
///   the local network does not open the Tailscale listener;
/// * the table is bounded: the oldest session is dropped when it is full, so a
///   client that signs in over and over cannot grow memory;
/// * the session only remembers WHICH key signed in. Whether that key is still
///   valid is asked of the key store on every request, so revoking or expiring
///   a key ends its sessions at the next request.
public final class DashboardAccessSessions: @unchecked Sendable {
    public static let capacity = 256
    public static let cookieName = "visualizer_dashboard"
    static let idBytes = 32

    private struct Entry {
        let identity: AccessKeyIdentity
        let scope: DashboardNetworkScope
    }

    private let lock = NSLock()
    private let limit: Int
    private var entries: [String: Entry] = [:]
    /// Digests in issue order, oldest first, for eviction.
    private var order: [String] = []

    public init(capacity: Int = DashboardAccessSessions.capacity) {
        self.limit = max(1, capacity)
    }

    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.count
    }

    /// A new session for a granted key, or nil when macOS could not produce
    /// random bytes (the sign-in then fails rather than issuing a weak id).
    public func issue(for identity: AccessKeyIdentity, scope: DashboardNetworkScope) -> String? {
        var bytes = [UInt8](repeating: 0, count: Self.idBytes)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let id = bytes.map { String(format: "%02x", $0) }.joined()
        let digest = Self.digest(id)
        lock.lock(); defer { lock.unlock() }
        while entries.count >= limit, let oldest = order.first {
            order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
        entries[digest] = Entry(identity: identity, scope: scope)
        order.append(digest)
        return id
    }

    /// The `Set-Cookie` value for a session id. Attributes are unchanged from
    /// 1.3.26: no Max-Age (a browser session), HttpOnly, SameSite=Strict.
    public static func setCookieValue(_ id: String) -> String {
        "\(cookieName)=\(id); HttpOnly; SameSite=Strict; Path=/"
    }

    /// The one `visualizer_dashboard` value in a `Cookie` header, or nil when
    /// there is none or more than one (an ambiguous header grants nothing).
    public static func sessionID(fromCookieHeader header: String?) -> String? {
        guard let header else { return nil }
        let prefix = cookieName + "="
        let values = header.split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix(prefix) }
        guard values.count == 1 else { return nil }
        let id = String(values[0].dropFirst(prefix.count))
        guard id.utf8.count == idBytes * 2, id.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else {
            return nil
        }
        return id
    }

    /// The key a session id was issued for, when it was issued on `scope`.
    public func identity(forSession id: String, scope: DashboardNetworkScope) -> AccessKeyIdentity? {
        let digest = Self.digest(id)
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[digest], entry.scope == scope else { return nil }
        return entry.identity
    }

    /// Ends one session (its key was revoked or expired).
    public func end(_ id: String) {
        let digest = Self.digest(id)
        lock.lock(); defer { lock.unlock() }
        guard entries.removeValue(forKey: digest) != nil else { return }
        order.removeAll { $0 == digest }
    }

    /// Ends every session: the listener stopped, or its network settings changed.
    public func removeAll() {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll()
        order.removeAll()
    }

    private static func digest(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// What the dashboard's request policy needs to judge keys: the store, the
/// session table, whether this Mac asks itself for a key, and the per-client
/// throttle for presented credentials on a network listener.
public struct DashboardKeyAccess {
    public let store: AccessKeyStore
    public let sessions: DashboardAccessSessions
    public let requireKeyOnThisMac: Bool
    public let backoff: DashboardLoginBackoff?

    public init(store: AccessKeyStore, sessions: DashboardAccessSessions,
                requireKeyOnThisMac: Bool, backoff: DashboardLoginBackoff? = nil) {
        self.store = store
        self.sessions = sessions
        self.requireKeyOnThisMac = requireKeyOnThisMac
        self.backoff = backoff
    }
}
