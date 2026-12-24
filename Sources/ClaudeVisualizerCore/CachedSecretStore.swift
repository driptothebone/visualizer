import Foundation

/// Safe, typed failures crossing a credential boundary. Never forward arbitrary
/// backend descriptions: they may contain private paths or credential material.
public enum SecretStoreError: Error, LocalizedError, Equatable, Sendable {
    case notAllowed(keyName: String)
    case status(Int32)
    case unavailable

    /// The name a person reads for a saved key from another machine (the
    /// first machine's and every added one's; #138: never "Other Mac").
    /// Display only: the Keychain item is found by service and account.
    public static let peerKeyName = "Other machine access key"
    /// The optional balance keys Settings → Providers can retry (#123).
    /// Display only, like `peerKeyName`.
    public static let providerBalanceKeyNames: Set<String> = ["DeepSeek key", "OpenRouter management key"]

    public static func safe(_ error: Error) -> SecretStoreError {
        (error as? SecretStoreError) ?? .unavailable
    }

    public var errorDescription: String? {
        switch self {
        case .notAllowed(let keyName):
            let recovery = keyName == Self.peerKeyName
                ? "then open Settings → Connections, select the machine by name and click Retry saved key."
                : Self.providerBalanceKeyNames.contains(keyName)
                    ? "then choose Retry in Settings → Providers, or restart visualizer."
                    : "then restart visualizer."
            return "Keychain approval is needed for the \(keyName). Approve visualizer for this item in Keychain Access, \(recovery) Local monitoring remains available."
        case .status(let status): return "Keychain operation failed (\(status))."
        case .unavailable: return "The saved key could not be read. Retry after checking Keychain Access."
        }
    }
}

/// The raw operations on one stored secret (s129). The app's DeepSeek key
/// implements this over the login keychain; the regression runner implements
/// it with counters, so "how many times did we touch the secret?" is tested
/// without a Keychain.
///
/// The split between `itemExists` and `readSecret` is the point: on the
/// login (file-based) keychain, reading an item's ATTRIBUTES is not gated by
/// the item's access control, while reading its DATA is — and an ad-hoc
/// build that is not on the item's access list gets a password prompt for
/// EVERY data read the owner answers with "Allow" rather than "Always
/// Allow". Verified on macOS 27: an attributes-only `SecItemCopyMatching`
/// against an item trusted only by `/usr/bin/security` returned at once,
/// while the same query with `kSecReturnData` blocked on a prompt.
public protocol SecretItemBackend: AnyObject, Sendable {
    /// Whether the item exists. MUST NOT read the secret data.
    func itemExists() throws -> Bool
    /// Reads the secret data (may present the keychain access prompt).
    /// `nil` when no item is stored.
    func readSecret() throws -> String?
    func writeSecret(_ value: String) throws
    func deleteSecret() throws
}

/// Migrates an older service item on first secret read, without reading data
/// during the presence probe. A successful primary write precedes legacy removal;
/// failures leave the legacy item intact for a later retry.
public final class MigratingSecretItemBackend: SecretItemBackend, @unchecked Sendable {
    private let primary: SecretItemBackend
    private let legacy: SecretItemBackend
    private let lock = NSLock()

    public init(primary: SecretItemBackend, legacy: SecretItemBackend) {
        self.primary = primary
        self.legacy = legacy
    }

    public func itemExists() throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        return try primary.itemExists() || legacy.itemExists()
    }

    public func readSecret() throws -> String? {
        lock.lock(); defer { lock.unlock() }
        if let value = try primary.readSecret() { return value }
        guard let value = try legacy.readSecret() else { return nil }
        try primary.writeSecret(value)
        try legacy.deleteSecret()
        return value
    }

    public func writeSecret(_ value: String) throws {
        lock.lock(); defer { lock.unlock() }
        try primary.writeSecret(value)
        try legacy.deleteSecret()
    }

    public func deleteSecret() throws {
        lock.lock(); defer { lock.unlock() }
        try primary.deleteSecret()
        try legacy.deleteSecret()
    }
}

/// Reads a secret from its backend at most once per process. Presence probes
/// never read data; a successful read is cached until save or deletion.
public final class CachedSecretStore: @unchecked Sendable {
    private let backend: SecretItemBackend
    private let lock = NSLock()
    private var cached: String?

    public init(backend: SecretItemBackend) {
        self.backend = backend
    }

    /// Whether a secret is stored, without reading it: served from the cache
    /// when a value is held, otherwise from the backend's presence probe.
    public func isStored() throws -> Bool {
        lock.lock()
        let held = cached != nil
        lock.unlock()
        if held { return true }
        return try backend.itemExists()
    }

    /// The secret, read from the backend only when no value is cached yet.
    /// An empty stored value reads as `nil` and is not cached.
    public func secret() throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        guard let loaded = try backend.readSecret(), !loaded.isEmpty else { return nil }
        cached = loaded
        return loaded
    }

    /// Writes the secret and keeps the written value as the cache, so the
    /// balance read that follows a save never goes back to the keychain.
    /// On a failed write the old cache is dropped: what the store now holds
    /// is unknown (a save may have removed the old item without adding the
    /// new one, #231), and the next read or presence probe must find out.
    public func save(_ value: String) throws {
        lock.lock()
        defer { lock.unlock() }
        do {
            try backend.writeSecret(value)
            cached = value.isEmpty ? nil : value
        } catch {
            cached = nil
            throw error
        }
    }

    /// Removes the secret and forgets the cached value, even when the
    /// removal fails (the next read must then ask the store again).
    public func delete() throws {
        lock.lock()
        defer { lock.unlock() }
        cached = nil
        try backend.deleteSecret()
    }
}
