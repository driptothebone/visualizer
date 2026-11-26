#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
#if canImport(Security)
import Security
#endif

/// Named access keys for visualizer's network listeners (agent-cli lane).
///
/// A key is how ANOTHER device proves it may use one of this Mac's listeners:
/// a phone signing in to the web dashboard, the other Mac reading this Mac's
/// sessions. Keys replace the single shared dashboard token and the single
/// Other Mac token on remote listeners.
///
/// Rules this file owns:
///
/// * a secret is shown once, at creation, and never stored: the store keeps a
///   per-key random salt and an HMAC-SHA256 of the secret, compared in constant
///   time;
/// * a key carries scopes, and a scope names a listener, never an admin power —
///   no key can change a setting;
/// * a revoked key keeps its hash so a later attempt with it is logged as
///   "revoked" rather than "wrong", and its name stays readable in the log;
/// * a legacy shared token can be imported ONCE per kind, so an upgrade keeps an
///   existing phone or Mac working; a revoked import is never re-imported, not
///   even after the key file is lost (a second marker lives outside it);
/// * an unreadable store fails closed: no key is valid until the owner creates
///   a new one, and the unreadable file is set aside rather than overwritten;
/// * one writer: a store holds an exclusive lock on the list for its life, and
///   a second store (a second running copy of the app) only reads.
public enum AccessKeyScope: String, Codable, CaseIterable, Sendable, Comparable {
    /// The web dashboard: sign in at `/login`, or a `Bearer` key on its read routes.
    case dashboard
    /// The Other Mac exchange (`/api/state` and shared usage on port 8078).
    case peer

    /// The scope the retired read-only agent API used (#192). It is no longer
    /// a scope: the key list drops it when it reads a saved key, and a key
    /// that had no other scope is dropped with it.
    public static let retiredScopeNames: Set<String> = ["api-read"]

    public var title: String {
        switch self {
        case .dashboard: return "Web dashboard"
        case .peer: return PeerMachineNaming.sectionTitle
        }
    }

    public static func < (lhs: AccessKeyScope, rhs: AccessKeyScope) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }

    /// Accepts the wire name and a few spoken spellings ("web",
    /// "other-machines"; the pre-#138 "other-mac" stays an alias).
    public static func parse(_ text: String) -> AccessKeyScope? {
        switch text.lowercased() {
        case "dashboard", "web", "web-dashboard": return .dashboard
        case "peer", "other-machines", "other-machine", "othermachines",
             "other-mac", "othermac", "mac": return .peer
        default: return nil
        }
    }
}

/// How one request's credential was judged. These fixed labels are what the
/// access log stores; a secret never reaches it.
public enum AccessKeyOutcome: String, Codable, CaseIterable, Sendable {
    /// Loopback, and this Mac does not require a key from itself.
    case sameMac = "same_mac"
    /// Read request trusted through an opted-in keyless LAN/Tailscale network.
    case keyless
    /// A valid key was presented.
    case key
    /// A valid dashboard sign-in cookie, issued for a key that is still valid.
    case session
    /// No credential where one was required.
    case missing
    /// A credential that matches no key.
    case wrong
    case expired
    case revoked
    /// A real, valid key — for another listener.
    case wrongScope = "wrong_scope"

    public var isGranted: Bool { self == .sameMac || self == .keyless || self == .key || self == .session }
}

public struct AccessKeyIdentity: Equatable, Hashable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public enum AccessKeyVerdict: Equatable, Sendable {
    case granted(AccessKeyIdentity)
    /// `name` is set when the presented secret matched a known key.
    case refused(AccessKeyOutcome, name: String?)

    public var identity: AccessKeyIdentity? {
        if case .granted(let identity) = self { return identity }
        return nil
    }

    public var outcome: AccessKeyOutcome {
        switch self {
        case .granted: return .key
        case .refused(let outcome, _): return outcome
        }
    }

    public var keyName: String? {
        switch self {
        case .granted(let identity): return identity.name
        case .refused(_, let name): return name
        }
    }
}

/// What a listing shows. Never a secret, a salt or a hash.
public struct AccessKeySummary: Equatable, Sendable {
    public enum State: String, Sendable { case active, expired, revoked }
    public enum Origin: String, Codable, Sendable {
        case generated
        /// Imported once from an older version's shared token.
        case legacy
    }

    public let name: String
    public let scopes: [AccessKeyScope]
    public let createdAt: Date
    public let expiresAt: Date?
    public let revokedAt: Date?
    public let lastUsedAt: Date?
    /// `loopback`, `lan` or `tailscale`.
    public let lastClientKind: String?
    /// `dashboard`, `peer` or `api`.
    public let lastListener: String?
    public let origin: Origin

    public func state(at now: Date) -> State {
        if revokedAt != nil { return .revoked }
        if let expiresAt, expiresAt <= now { return .expired }
        return .active
    }
}

/// What `AccessKeyStore.revokeIfNeeded(name:)` did.
public enum AccessKeyRevocation: Equatable, Sendable {
    /// The name's active key is revoked now.
    case revoked(AccessKeySummary)
    /// Every key with that name was revoked before; nothing changed.
    case alreadyRevoked(AccessKeySummary)

    public var summary: AccessKeySummary {
        switch self {
        case .revoked(let summary), .alreadyRevoked(let summary): return summary
        }
    }

    /// False when the key was already revoked.
    public var changed: Bool {
        if case .revoked = self { return true }
        return false
    }
}

public struct AccessKeyCreated: Sendable {
    public let summary: AccessKeySummary
    /// Shown once. The store keeps only its salted hash.
    public let secret: String
}

public enum AccessKeyError: Error, Equatable, Sendable {
    case invalidName(String)
    case nameTaken(String)
    case notFound(String)
    case noScopes
    case tooManyKeys
    case expiryInPast
    case randomUnavailable
    case storeUnavailable

    /// Stable, documented machine code.
    public var code: String {
        switch self {
        case .invalidName: return "invalid_name"
        case .nameTaken: return "name_taken"
        case .notFound: return "key_not_found"
        case .noScopes: return "scope_required"
        case .tooManyKeys: return "too_many_keys"
        case .expiryInPast: return "expiry_in_past"
        case .randomUnavailable: return "random_unavailable"
        case .storeUnavailable: return "key_store_unavailable"
        }
    }

    public var message: String {
        switch self {
        // Names are ASCII only (`isValidName`), so "a–z" rather than "lowercase
        // letters", which would invite "é". An EXPIRED key is not revoked: it
        // still holds its name and its slot, so those two messages do not say
        // "active" (a listing calls an expired key "expired").
        case .invalidName(let name):
            // A name shaped like a secret is never quoted back: it is most
            // likely a key pasted into the name field.
            if AccessKeySecret.canonical(name) != nil {
                return "A key's name cannot be an access key: names are shown in lists and in the access log. Pick a name such as phone or laptop."
            }
            if AccessKeyStore.nameLooksLikeSecret(name) {
                return "A key's name cannot look like a key or token: names are shown in lists and in the access log. Pick a name such as phone or laptop."
            }
            return "\"\(name)\" is not a valid key name. Use 1–40 characters from a–z, 0–9, dots, dashes or underscores, starting with a letter or digit."
        case .nameTaken(let name):
            return "A key named \"\(name)\" already exists. Pick another name, or revoke that key first."
        case .notFound(let name): return "No active key is named \"\(name)\"."
        case .noScopes: return "Choose at least one scope: dashboard or peer."
        case .tooManyKeys: return LocalMachineWording.adapt("This Mac already has \(AccessKeyStore.maximumActiveKeys) keys that are not revoked (expired keys count too). Revoke one first.")
        case .expiryInPast: return "The expiry must be in the future."
        case .randomUnavailable: return "macOS could not produce random bytes for a new key. Nothing was created."
        case .storeUnavailable: return "The key file could not be saved. Nothing was changed."
        }
    }
}

/// New secrets are 32 CSPRNG bytes encoded as unpadded URL-safe base64.
/// Existing `vz-` Crockford keys remain valid with their original forgiving
/// spelling rules; base64 secrets are case-sensitive and must be copied exactly.
public enum AccessKeySecret {
    public static let prefix = "vz"
    public static let alphabet = Array("0123456789abcdefghjkmnpqrstvwxyz")
    public static let randomBytes = 32
    public static let bodyCharacters = 24
    /// The longest credential any listener will hash (the old token limit).
    public static let maximumPresentedBytes = 512

    /// A fresh secret, or nil when the system random source failed.
    public static func generate() -> String? {
        var bytes = [UInt8](repeating: 0, count: randomBytes)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func encode(_ bytes: [UInt8]) -> String {
        var output = ""
        var buffer = 0
        var bits = 0
        for byte in bytes {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                output.append(alphabet[(buffer >> bits) & 31])
            }
        }
        if bits > 0 { output.append(alphabet[(buffer << (5 - bits)) & 31]) }
        return output
    }

    static func display(body: String) -> String {
        let characters = Array(body)
        var groups: [String] = []
        var index = 0
        while index < characters.count {
            groups.append(String(characters[index..<min(index + 6, characters.count)]))
            index += 6
        }
        return ([prefix] + groups).joined(separator: "-")
    }

    /// The canonical spelling a generated key is hashed under, or nil when the
    /// text is not shaped like a generated key.
    public static func canonical(_ presented: String) -> String? {
        guard presented.utf8.count <= maximumPresentedBytes else { return nil }
        let trimmed = presented.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.utf8.count == 43,
           trimmed.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
               || (48...57).contains($0) || $0 == 45 || $0 == 95 }) {
            let encoded = trimmed.replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/") + "="
            // Reject noncanonical pad bits rather than accepting aliases.
            if let bytes = Data(base64Encoded: encoded), bytes.count == randomBytes,
               bytes.base64EncodedString() == encoded { return trimmed }
            return nil
        }
        var text = ""
        for character in presented.lowercased() {
            // `isWhitespace`, not a list of spaces: Swift reads "\r\n" as ONE
            // Character, which matches neither "\r" nor "\n", so a key pasted
            // from a file with Windows line endings (or with a phone's
            // no-break space) was refused as wrong.
            if character.isWhitespace || character == "-" || character == "_" { continue }
            switch character {
            case "i", "l": text.append("1")
            case "o": text.append("0")
            default: text.append(character)
            }
        }
        guard text.hasPrefix(prefix) else { return nil }
        let body = text.dropFirst(prefix.count)
        guard body.count == bodyCharacters, body.allSatisfy({ alphabet.contains($0) }) else { return nil }
        return text
    }

    /// The exact spelling an imported legacy token is hashed under: the old
    /// listeners trimmed surrounding whitespace and compared the rest exactly.
    public static func legacy(_ presented: String) -> String? {
        let trimmed = presented.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maximumPresentedBytes else { return nil }
        return trimmed
    }

    static func mac(_ input: String, salt: Data) -> Data {
        let code = HMAC<SHA256>.authenticationCode(
            for: Data(("visualizer-access-key-v1|" + input).utf8),
            using: SymmetricKey(data: salt)
        )
        return Data(code)
    }

    /// Compares every byte, whatever the lengths.
    public static func constantTimeEqual(_ left: Data, _ right: Data) -> Bool {
        let a = [UInt8](left), b = [UInt8](right)
        var difference = a.count ^ b.count
        for index in 0..<max(a.count, b.count) {
            difference |= Int((index < a.count ? a[index] : 0) ^ (index < b.count ? b[index] : 0))
        }
        return difference == 0
    }
}

/// Parses the expiry a person or agent types: `never`, `30d`, `12h`, `2w`, a
/// date (`2026-12-31`, valid through the end of that day on this Mac) or a full
/// ISO-8601 time.
public enum AccessKeyExpiry {
    public enum ParseError: Error, Equatable { case malformed(String) }

    public static func parse(_ text: String, now: Date = Date(), calendar: Calendar = .current) -> Result<Date?, ParseError> {
        let value = text.trimmingCharacters(in: .whitespaces).lowercased()
        if value.isEmpty || value == "never" || value == "none" { return .success(nil) }
        if let unit = value.last, let amount = Int(value.dropLast()), amount > 0, amount <= 3_650 {
            let seconds: Double
            switch unit {
            case "h": seconds = Double(amount) * 3_600
            case "d": seconds = Double(amount) * 86_400
            case "w": seconds = Double(amount) * 7 * 86_400
            default: return .failure(.malformed(text))
            }
            return .success(now.addingTimeInterval(seconds))
        }
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
           let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) {
            var components = DateComponents()
            components.year = year
            components.month = month
            components.day = day
            // `date(from:)` rolls 2026-13-01 into 2027 and 2026-02-31 into
            // March; reading the parts back refuses both.
            guard (1...12).contains(month), (1...31).contains(day),
                  let start = calendar.date(from: components),
                  calendar.component(.year, from: start) == year,
                  calendar.component(.month, from: start) == month,
                  calendar.component(.day, from: start) == day,
                  let end = calendar.date(byAdding: .day, value: 1, to: start) else {
                return .failure(.malformed(text))
            }
            return .success(end)
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: text.trimmingCharacters(in: .whitespaces)) { return .success(date) }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text.trimmingCharacters(in: .whitespaces)) { return .success(date) }
        return .failure(.malformed(text))
    }
}

/// A second record of which old shared tokens were handled, kept OUTSIDE the
/// key file. The marker in `access-keys.json` is lost with the file (a reset,
/// a deleted folder); this one is not, so a token the owner revoked never
/// comes back as a key. The app keeps it in its defaults
/// (`UserDefaultsAccessKeyLegacyMarkers`).
public protocol AccessKeyLegacyMarkers: AnyObject {
    func isHandled(_ kind: AccessKeyStore.LegacyKind) -> Bool
    func setHandled(_ kind: AccessKeyStore.LegacyKind)
}

/// The app's second marker: `accessKeysLegacyHandled.dashboard` and
/// `accessKeysLegacyHandled.peer` in its defaults. Set once, never cleared.
public final class UserDefaultsAccessKeyLegacyMarkers: AccessKeyLegacyMarkers, @unchecked Sendable {
    public static func defaultsKey(_ kind: AccessKeyStore.LegacyKind) -> String {
        "accessKeysLegacyHandled.\(kind.rawValue)"
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public func isHandled(_ kind: AccessKeyStore.LegacyKind) -> Bool {
        defaults.bool(forKey: Self.defaultsKey(kind))
    }

    public func setHandled(_ kind: AccessKeyStore.LegacyKind) {
        defaults.set(true, forKey: Self.defaultsKey(kind))
    }
}

/// The on-disk key list. One writer: the store that holds `access-keys.lock`
/// (the app, or an isolated test host).
public final class AccessKeyStore: @unchecked Sendable {
    public static let fileName = "access-keys.json"
    /// Held with an exclusive `flock` for the store's life (released by
    /// `close()`, `deinit` or the process ending). A second store on the same
    /// folder — a second running copy of visualizer — finds it taken and
    /// only reads.
    public static let lockFileName = "access-keys.lock"
    /// The recovery note of a store whose list another store owns.
    public static let anotherOwnerNote = "Another copy of visualizer owns the key list; keys can only be changed there."
    public static let format = "visualizer-access-keys"
    public static let maximumActiveKeys = 32
    public static let maximumRevokedKeys = 64
    /// The names a migrated legacy token is given.
    public static let legacyPeerKeyName = "legacy-shared-token"
    public static let legacyDashboardKeyName = "legacy-dashboard-token"
    /// Last-use stamps are coalesced: at most one write per key per minute.
    static let lastUseGranularity: TimeInterval = 60

    public enum LegacyKind: String, Codable, Sendable, CaseIterable {
        case dashboard, peer
    }

    struct Record: Codable, Equatable {
        var id: String
        var name: String
        var scopes: [AccessKeyScope]
        var createdAt: Date
        var expiresAt: Date?
        var revokedAt: Date?
        var lastUsedAt: Date?
        var lastClientKind: String?
        var lastListener: String?
        var origin: AccessKeySummary.Origin
        var salt: Data
        var hash: Data

        var summary: AccessKeySummary {
            AccessKeySummary(
                name: name, scopes: scopes.sorted(), createdAt: createdAt, expiresAt: expiresAt,
                revokedAt: revokedAt, lastUsedAt: lastUsedAt, lastClientKind: lastClientKind,
                lastListener: lastListener, origin: origin
            )
        }

        func isActive(at now: Date) -> Bool {
            revokedAt == nil && (expiresAt.map { $0 > now } ?? true)
        }

        private enum CodingKeys: String, CodingKey {
            case id, name, scopes, createdAt, expiresAt, revokedAt, lastUsedAt, lastClientKind, lastListener, origin, salt, hash
        }

        init(id: String, name: String, scopes: [AccessKeyScope], createdAt: Date, expiresAt: Date?, revokedAt: Date?,
             lastUsedAt: Date?, lastClientKind: String?, lastListener: String?, origin: AccessKeySummary.Origin,
             salt: Data, hash: Data) {
            self.id = id
            self.name = name
            self.scopes = scopes
            self.createdAt = createdAt
            self.expiresAt = expiresAt
            self.revokedAt = revokedAt
            self.lastUsedAt = lastUsedAt
            self.lastClientKind = lastClientKind
            self.lastListener = lastListener
            self.origin = origin
            self.salt = salt
            self.hash = hash
        }

        /// A saved key may still carry the retired agent-API scope (#192).
        /// That one name is dropped here instead of failing the whole list,
        /// which would set every key aside and close every network. Any other
        /// unknown scope still fails the read, as before.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            name = try container.decode(String.self, forKey: .name)
            let names = try container.decode([String].self, forKey: .scopes)
            var kept: [AccessKeyScope] = []
            for scopeName in names where !AccessKeyScope.retiredScopeNames.contains(scopeName) {
                guard let scope = AccessKeyScope(rawValue: scopeName) else {
                    throw DecodingError.dataCorruptedError(forKey: .scopes, in: container,
                                                           debugDescription: "unknown scope")
                }
                kept.append(scope)
            }
            scopes = kept
            createdAt = try container.decode(Date.self, forKey: .createdAt)
            expiresAt = try container.decodeIfPresent(Date.self, forKey: .expiresAt)
            revokedAt = try container.decodeIfPresent(Date.self, forKey: .revokedAt)
            lastUsedAt = try container.decodeIfPresent(Date.self, forKey: .lastUsedAt)
            lastClientKind = try container.decodeIfPresent(String.self, forKey: .lastClientKind)
            lastListener = try container.decodeIfPresent(String.self, forKey: .lastListener)
            origin = try container.decode(AccessKeySummary.Origin.self, forKey: .origin)
            salt = try container.decode(Data.self, forKey: .salt)
            hash = try container.decode(Data.self, forKey: .hash)
        }
    }

    struct Document: Codable {
        var format: String
        var version: Int
        var legacyImported: [String: Bool]
        var keys: [Record]
    }

    private let directory: URL
    private let now: () -> Date
    private let legacyMarkers: AccessKeyLegacyMarkers?
    private let lock = NSLock()
    private var records: [Record] = []
    private var legacyImported: [String: Bool] = [:]
    private var observers: [UUID: () -> Void] = [:]
    private var pendingUseWrite = false
    /// The last-use stamp each key has ON DISK, for write coalescing.
    private var persistedUse: [String: Date] = [:]
    private let writeQueue = DispatchQueue(label: "visualizer.access-keys.write", qos: .utility)
    /// Set when the file existed but could not be read. It was moved aside and
    /// the store started empty, so every remote listener stays closed. Also
    /// set when another store owns the list (`anotherOwnerNote`).
    public private(set) var recoveryNote: String?
    /// False when the list could not be opened safely, or recovery could not
    /// check the quarantine evidence and persist the migration markers.
    private var opened = true
    /// The descriptor holding `access-keys.lock`; -1 when this store does not
    /// own the list (another store does, the lock could not be taken, or
    /// `close()` let it go).
    private var lockDescriptor: Int32 = -1
    /// True while this store could own the list but another copy (or a lock
    /// that could not be taken) stopped it at launch. Such a store keeps
    /// trying, at most every `ownershipRetryInterval`: a copy opened while the
    /// previous one was still quitting must not stay locked out, with every
    /// network address closed, until the next restart.
    private var ownershipRetryable = false
    private var lastOwnershipAttempt = Date.distantPast
    /// Set by `close()`: a store that let go on purpose never takes it back.
    private var closed = false
    public static let ownershipRetryInterval: TimeInterval = 2

    /// False when this store may not change the key list: it could not be
    /// opened at launch (its folder or file is not private to this user, or
    /// it could not be read and could not be set aside either), or another
    /// store — a second running copy of visualizer — owns it. No key opens a
    /// network address and none can be created, revoked or renamed here; a
    /// list another copy owns is still read, so `verify` answers from it.
    /// Listeners report the closed reason `key_store_unavailable` instead of
    /// `no_key`, so the fix offered is never "create a key first" when
    /// creating one would fail.
    public var isAvailable: Bool {
        lock.lock(); defer { lock.unlock() }
        retryOwnershipIfDueLocked()
        return writableLocked
    }

    /// One non-blocking try to take the list over, while holding `lock`.
    /// When it wins, the file is read again under the lock, so this store
    /// starts from whatever the previous owner last wrote.
    private func retryOwnershipIfDueLocked() {
        guard ownershipRetryable, !closed, opened, lockDescriptor < 0 else { return }
        let moment = now()
        guard moment.timeIntervalSince(lastOwnershipAttempt) >= Self.ownershipRetryInterval else { return }
        lastOwnershipAttempt = moment
        guard let folder = try? SecureDirectory(directory, create: false),
              case .owned(let descriptor) = Self.takeLock(in: folder) else { return }
        var adopted = false
        defer {
            if !adopted {
                _ = flock(descriptor, LOCK_UN)
                Darwin.close(descriptor)
            }
        }
        let exists: Bool
        do { exists = try folder.regular(Self.fileName) } catch {
            records.removeAll()
            markAllLegacyHandledInMemory()
            markAllLegacyHandledExternally()
            opened = false
            recoveryNote = "The key list is not a private file; no key is accepted."
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if exists {
            guard let data = try? folder.read(Self.fileName), data.count <= 1_048_576,
                  let document = try? decoder.decode(Document.self, from: data),
                  document.format == Self.format, document.version == 1 else {
                // Unreadable now: leave it for a full launch to set aside.
                return
            }
            records = document.keys.filter { Self.isValidName($0.name) && $0.salt.count == 16 && $0.hash.count == 32 && !$0.scopes.isEmpty }
            legacyImported = document.legacyImported
        } else {
            // Never revive the reader's cached keys after the owner lost or
            // quarantined the file (including revocations since we read it).
            records.removeAll()
            legacyImported.removeAll()
        }
        persistedUse.removeAll()
        for record in records { if let used = record.lastUsedAt { persistedUse[record.id] = used } }
        // The previous owner handled the old tokens; a store that takes over
        // later never imports one. Make that decision durable in BOTH markers.
        markAllLegacyHandledInMemory()
        lockDescriptor = descriptor
        adopted = true
        ownershipRetryable = false
        recoveryNote = nil
        if !exists { recoverMissingKeyFile(in: folder) }
        if opened && recoveryNote == nil { persistRecoveryState() }
    }

    private var writableLocked: Bool { opened && lockDescriptor >= 0 }

    /// `legacyMarkers` is the second "legacy token handled" record, kept
    /// outside the key file (the app passes its defaults). Without one, only
    /// the marker in the key file counts.
    public init(directory: URL, now: @escaping () -> Date = Date.init, legacyMarkers: AccessKeyLegacyMarkers? = nil) {
        self.directory = directory
        self.now = now
        self.legacyMarkers = legacyMarkers
        load()
    }

    deinit {
        if lockDescriptor >= 0 {
            _ = flock(lockDescriptor, LOCK_UN)
            Darwin.close(lockDescriptor)
        }
    }

    /// Writes any pending last-use stamps, then lets go of the list so another
    /// store (the next launch, a test) can own it. Afterwards this store
    /// changes nothing on disk and opens no network address.
    public func close() {
        flush()
        lock.lock()
        let descriptor = lockDescriptor
        lockDescriptor = -1
        closed = true
        lock.unlock()
        guard descriptor >= 0 else { return }
        _ = flock(descriptor, LOCK_UN)
        Darwin.close(descriptor)
    }

    // MARK: - Observing

    /// Called (on the mutating thread) after every create, revoke, rename or
    /// import, so listeners can open or close their network addresses at once.
    @discardableResult
    public func addObserver(_ block: @escaping () -> Void) -> UUID {
        lock.lock(); defer { lock.unlock() }
        let token = UUID()
        observers[token] = block
        return token
    }

    public func removeObserver(_ token: UUID) {
        lock.lock(); defer { lock.unlock() }
        observers.removeValue(forKey: token)
    }

    private func notify() {
        lock.lock()
        let blocks = Array(observers.values)
        lock.unlock()
        for block in blocks { block() }
    }

    // MARK: - Reading

    public func list(includeRevoked: Bool = false) -> [AccessKeySummary] {
        lock.lock(); defer { lock.unlock() }
        return records
            .filter { includeRevoked || $0.revokedAt == nil }
            .sorted { $0.createdAt == $1.createdAt ? $0.name < $1.name : $0.createdAt < $1.createdAt }
            .map(\.summary)
    }

    /// Whether at least one unrevoked, unexpired key carries this scope. A
    /// remote listener binds a network address only while this is true.
    /// Always false in a store that does not own the list: a second copy of
    /// the app never opens a network address with keys it cannot revoke.
    public func hasValidKey(for scope: AccessKeyScope) -> Bool {
        let moment = now()
        lock.lock(); defer { lock.unlock() }
        // The listeners ask every two seconds, so a copy locked out at launch
        // takes the list over within seconds of the other copy quitting.
        retryOwnershipIfDueLocked()
        guard writableLocked else { return false }
        return records.contains { $0.isActive(at: moment) && $0.scopes.contains(scope) }
    }

    public func validKeyCount(for scope: AccessKeyScope) -> Int {
        let moment = now()
        lock.lock(); defer { lock.unlock() }
        return records.filter { $0.isActive(at: moment) && $0.scopes.contains(scope) }.count
    }

    /// Whether the old token of this kind was handled: the marker in the key
    /// file, OR the second marker outside it — so a lost key file never
    /// re-imports a token the owner revoked.
    public func isLegacyImported(_ kind: LegacyKind) -> Bool {
        if legacyMarkers?.isHandled(kind) == true { return true }
        lock.lock(); defer { lock.unlock() }
        return legacyImported[kind.rawValue] == true
    }

    // MARK: - Verifying

    /// Judges a presented credential for one listener. Pure: it records nothing.
    ///
    /// `allowLegacy: false` ignores imported legacy tokens. The dashboard's
    /// `Authorization: Bearer` path passes it: 1.3.26 accepted its token only
    /// at `/login`, where sign-in attempts are throttled, and an imported
    /// token may be short, so it must not gain a second, faster door.
    public func verify(_ presented: String?, scope: AccessKeyScope, allowLegacy: Bool = true) -> AccessKeyVerdict {
        guard let presented, !presented.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .refused(.missing, name: nil)
        }
        guard presented.utf8.count <= AccessKeySecret.maximumPresentedBytes else {
            return .refused(.wrong, name: nil)
        }
        let canonical = AccessKeySecret.canonical(presented)
        let legacy = AccessKeySecret.legacy(presented)
        let moment = now()
        lock.lock()
        let snapshot = records
        lock.unlock()
        // Every record is hashed, match or not, so timing says little about
        // which key (if any) the credential came close to.
        var verdicts: [(record: Record, verdict: AccessKeyVerdict)] = []
        for record in snapshot where allowLegacy || record.origin != .legacy {
            let input = record.origin == .legacy ? legacy : canonical
            guard let input else { continue }
            if AccessKeySecret.constantTimeEqual(AccessKeySecret.mac(input, salt: record.salt), record.hash) {
                verdicts.append((record, judge(record, scope: scope, at: moment)))
            }
        }
        // One secret can match two keys (an upgrade that imported the same old
        // token for the dashboard and for the Other Mac). A key that grants
        // this listener wins; otherwise the refusal about THIS listener's key
        // (revoked, expired) says more than "that key is for another listener".
        if let granted = verdicts.first(where: { $0.verdict.identity != nil }) { return granted.verdict }
        if let ownScope = verdicts.first(where: { $0.record.scopes.contains(scope) }) { return ownScope.verdict }
        return verdicts.first?.verdict ?? .refused(.wrong, name: nil)
    }

    /// Re-judges a key already known by identity (a dashboard session's key).
    public func validity(of identity: AccessKeyIdentity, scope: AccessKeyScope) -> AccessKeyVerdict {
        let moment = now()
        lock.lock()
        let record = records.first { $0.id == identity.id }
        lock.unlock()
        guard let record else { return .refused(.revoked, name: identity.name) }
        return judge(record, scope: scope, at: moment)
    }

    private func judge(_ record: Record, scope: AccessKeyScope, at moment: Date) -> AccessKeyVerdict {
        if record.revokedAt != nil { return .refused(.revoked, name: record.name) }
        if let expiresAt = record.expiresAt, expiresAt <= moment { return .refused(.expired, name: record.name) }
        guard record.scopes.contains(scope) else { return .refused(.wrongScope, name: record.name) }
        return .granted(AccessKeyIdentity(id: record.id, name: record.name))
    }

    /// Stamps a key's last use. Coalesced: memory at once, disk at most every
    /// minute per key, so a polling Mac does not rewrite the file each poll.
    public func recordUse(_ identity: AccessKeyIdentity, clientKind: String, listener: String) {
        let moment = now()
        lock.lock()
        // A store that does not own the list keeps no stamps: the owner's are
        // the ones on disk.
        guard writableLocked, let index = records.firstIndex(where: { $0.id == identity.id }) else { lock.unlock(); return }
        let changedKind = records[index].lastClientKind != clientKind || records[index].lastListener != listener
        records[index].lastUsedAt = moment
        records[index].lastClientKind = clientKind
        records[index].lastListener = listener
        // Measured from the last stamp WRITTEN, not the last use: a Mac that
        // polls every 15 seconds still gets its stamp on disk once a minute.
        let due = changedKind || persistedUse[identity.id].map { moment.timeIntervalSince($0) >= Self.lastUseGranularity } ?? true
        let schedule = due && !pendingUseWrite
        if schedule { pendingUseWrite = true }
        lock.unlock()
        guard schedule else { return }
        writeQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.flush()
        }
    }

    /// Writes any pending last-use stamps now (orderly shutdown, tests).
    ///
    /// The snapshot is taken AND written under the store's lock, so a delayed
    /// stamp write can never land after — and undo — a revoke or create.
    public func flush() {
        lock.lock()
        defer { lock.unlock() }
        pendingUseWrite = false
        guard writableLocked, (try? write(documentLocked())) != nil else { return }
        for record in records { if let used = record.lastUsedAt { persistedUse[record.id] = used } }
    }

    // MARK: - Changing

    /// ASCII only, compared byte by byte: a Character range would let a
    /// letter with a combining mark ("e" + U+0301) through.
    ///
    /// Never a secret: a name is stored in plain text, listed, shown in
    /// Settings and written to the access log on every request, so a name
    /// shaped like a key or token (someone pasted a secret into the name
    /// field) is refused — see `nameLooksLikeSecret`.
    public static func isValidName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard (1...40).contains(bytes.count) else { return false }
        func letterOrDigit(_ b: UInt8) -> Bool { (0x61...0x7a).contains(b) || (0x30...0x39).contains(b) }
        guard bytes.allSatisfy({ letterOrDigit($0) || $0 == 0x2d || $0 == 0x5f || $0 == 0x2e }) else { return false }
        return letterOrDigit(bytes[0]) && !nameLooksLikeSecret(name)
    }

    /// The run of letters and digits (mixing both) that makes a name look
    /// like a provider key or token. Longer than the CLI's 16 for a typed
    /// word, so ordinary device names (`iphone15promax2024`, `laptop-2026`)
    /// stay valid while a DeepSeek-style key (a two-letter prefix, a dash and
    /// 32 hex characters) is refused.
    public static let secretRunInName = 24

    /// Whether a name is shaped like a secret: an access key in any spelling
    /// `AccessKeySecret.canonical` accepts, or a provider key or token
    /// (`VisualizerCLIParser.looksLikeSecret` with `secretRunInName`). Such a
    /// name is refused and never quoted back.
    public static func nameLooksLikeSecret(_ name: String) -> Bool {
        AccessKeySecret.canonical(name) != nil
            || VisualizerCLIParser.looksLikeSecret(name, minimumRun: secretRunInName)
    }

    public func create(name: String, scopes: [AccessKeyScope], expiresAt: Date?) throws -> AccessKeyCreated {
        guard Self.isValidName(name) else { throw AccessKeyError.invalidName(name) }
        let scopeSet = Array(Set(scopes)).sorted()
        guard !scopeSet.isEmpty else { throw AccessKeyError.noScopes }
        let moment = now()
        if let expiresAt, expiresAt <= moment { throw AccessKeyError.expiryInPast }
        guard let secret = AccessKeySecret.generate(), let canonical = AccessKeySecret.canonical(secret),
              let salt = Self.randomData(16), let id = Self.randomData(8) else {
            throw AccessKeyError.randomUnavailable
        }
        let record = Record(
            id: id.map { String(format: "%02x", $0) }.joined(), name: name, scopes: scopeSet,
            createdAt: moment, expiresAt: expiresAt, revokedAt: nil, lastUsedAt: nil,
            lastClientKind: nil, lastListener: nil, origin: .generated,
            salt: salt, hash: AccessKeySecret.mac(canonical, salt: salt)
        )
        try mutate { records in
            guard !records.contains(where: { $0.name == name && $0.revokedAt == nil }) else {
                throw AccessKeyError.nameTaken(name)
            }
            guard records.filter({ $0.revokedAt == nil }).count < Self.maximumActiveKeys else {
                throw AccessKeyError.tooManyKeys
            }
            records.append(record)
        }
        return AccessKeyCreated(summary: record.summary, secret: secret)
    }

    @discardableResult
    public func revoke(name: String) throws -> AccessKeySummary {
        var revoked: Record?
        let moment = now()
        try mutate { records in
            guard let index = records.firstIndex(where: { $0.name == name && $0.revokedAt == nil }) else {
                throw AccessKeyError.notFound(name)
            }
            records[index].revokedAt = moment
            revoked = records[index]
            // Keep the newest revoked keys so the log can still name them.
            let revokedIDs = records.filter { $0.revokedAt != nil }
                .sorted { ($0.revokedAt ?? .distantPast) < ($1.revokedAt ?? .distantPast) }
                .map(\.id)
            if revokedIDs.count > Self.maximumRevokedKeys {
                let drop = Set(revokedIDs.prefix(revokedIDs.count - Self.maximumRevokedKeys))
                records.removeAll { drop.contains($0.id) }
            }
        }
        return revoked!.summary
    }

    /// `revoke(name:)` for a command that may be retried (an agent that
    /// timed out and asks again): a name whose keys are all revoked already
    /// answers `.alreadyRevoked` with its newest revoked key, and changes
    /// nothing. A name no key ever had is still `notFound`.
    public func revokeIfNeeded(name: String) throws -> AccessKeyRevocation {
        do {
            return .revoked(try revoke(name: name))
        } catch AccessKeyError.notFound(let missing) {
            lock.lock(); defer { lock.unlock() }
            guard let newest = records.filter({ $0.name == name && $0.revokedAt != nil })
                .max(by: { ($0.revokedAt ?? .distantPast) < ($1.revokedAt ?? .distantPast) }) else {
                throw AccessKeyError.notFound(missing)
            }
            return .alreadyRevoked(newest.summary)
        }
    }

    @discardableResult
    public func rename(from old: String, to new: String) throws -> AccessKeySummary {
        guard Self.isValidName(new) else { throw AccessKeyError.invalidName(new) }
        var renamed: Record?
        try mutate { records in
            guard let index = records.firstIndex(where: { $0.name == old && $0.revokedAt == nil }) else {
                throw AccessKeyError.notFound(old)
            }
            if old != new, records.contains(where: { $0.name == new && $0.revokedAt == nil }) {
                throw AccessKeyError.nameTaken(new)
            }
            records[index].name = new
            renamed = records[index]
        }
        return renamed!.summary
    }

    /// Imports an older version's shared token ONCE per kind. Returns true when
    /// a key was added. The once-per-kind rule is enforced HERE, under the
    /// store's lock: a kind already handled (in the key file or in the second
    /// marker) is never imported again — not after its key was revoked or
    /// renamed, and not after the key file was lost. Callers need not check
    /// `isLegacyImported` first.
    ///
    /// A token of ANY shape is imported, a generated-shape (`vz-…`) one too: a
    /// 1.3.26 Mac paired with a newer one holds the key the newer Mac created
    /// as its shared token (the documented mixed-version pairing), and must
    /// keep accepting it once it updates. This Mac's OWN outbound key never
    /// gets here: the app closes the import (`markLegacyChecked(.peer)`)
    /// before it ever writes the Other Mac item, and imports only from the
    /// launch-time read. The token is hashed exactly as the old listeners
    /// compared it (`AccessKeySecret.legacy`), which is what the old client
    /// sends.
    @discardableResult
    public func importLegacy(token: String, kind: LegacyKind) throws -> Bool {
        if isLegacyImported(kind) { return false }
        guard let input = AccessKeySecret.legacy(token), let salt = Self.randomData(16),
              let id = Self.randomData(8) else { return false }
        let name = kind == .peer ? Self.legacyPeerKeyName : Self.legacyDashboardKeyName
        let scope: AccessKeyScope = kind == .peer ? .peer : .dashboard
        var added = false
        let moment = now()
        try mutate { records in
            if legacyImported[kind.rawValue] == true { return }
            legacyImported[kind.rawValue] = true
            guard !records.contains(where: { $0.name == name && $0.revokedAt == nil }) else { return }
            records.append(Record(
                id: id.map { String(format: "%02x", $0) }.joined(), name: name, scopes: [scope],
                createdAt: moment, expiresAt: nil, revokedAt: nil, lastUsedAt: nil,
                lastClientKind: nil, lastListener: nil, origin: .legacy,
                salt: salt, hash: AccessKeySecret.mac(input, salt: salt)
            ))
            added = true
        }
        // Saved in the key file; now in the second marker too.
        legacyMarkers?.setHandled(kind)
        return added
    }

    /// Marks a kind as handled without importing anything (no legacy token, or
    /// the owner replaced it). The second marker is set first, so it holds
    /// even where the key file cannot be written (another copy owns it).
    /// Returns false when no marker could be saved, so the next launch simply
    /// tries again.
    @discardableResult
    public func markLegacyChecked(_ kind: LegacyKind) -> Bool {
        legacyMarkers?.setHandled(kind)
        lock.lock()
        let inFile = writableLocked && legacyImported[kind.rawValue] == true
        lock.unlock()
        if inFile { return true }
        let saved = (try? mutate { _ in legacyImported[kind.rawValue] = true }) != nil
        return saved || legacyMarkers != nil
    }

    public enum LegacyMigrationOutcome: String, Equatable, Sendable {
        /// The old token is now a named key.
        case imported
        /// There was no old token; nothing to import, now or later.
        case nothingToImport
        /// Already handled on an earlier launch.
        case alreadyDone
        /// The Keychain could not be read (prompt denied, keychain locked) or
        /// the key list could not be saved. Nothing is marked: the next launch,
        /// which reads the item anyway, tries again. `doctor` reports it.
        case retryLater
    }

    /// One migration step for one legacy token, with the Keychain reads passed
    /// in (`CachedSecretStore.isStored` / `secret`), so the rule is testable
    /// without a Keychain. A failed READ is never mistaken for "no token":
    /// that would cut off an older paired Mac for good.
    public func migrateLegacy(_ kind: LegacyKind, isStored: () throws -> Bool,
                              read: () throws -> String?) -> LegacyMigrationOutcome {
        if isLegacyImported(kind) { return .alreadyDone }
        let stored: Bool
        do { stored = try isStored() } catch { return .retryLater }
        guard stored else { return markLegacyChecked(kind) ? .nothingToImport : .retryLater }
        let token: String?
        do { token = try read() } catch { return .retryLater }
        guard let token, AccessKeySecret.legacy(token) != nil else {
            // Stored but empty: there is nothing a peer could be sending.
            return markLegacyChecked(kind) ? .nothingToImport : .retryLater
        }
        do {
            return try importLegacy(token: token, kind: kind) ? .imported : .alreadyDone
        } catch {
            return .retryLater
        }
    }

    // MARK: - Persistence

    /// Applies a change to a copy, writes it, and only then adopts it. A failed
    /// write changes nothing in memory, so memory never claims a key the file
    /// does not hold.
    private func mutate(_ change: (inout [Record]) throws -> Void) throws {
        lock.lock()
        retryOwnershipIfDueLocked()
        // A list that could not be opened is never written: the write would
        // replace (or go through) the file the owner has to look at. Nor is
        // a list another store owns: its next write would undo this one.
        guard writableLocked else {
            lock.unlock()
            throw AccessKeyError.storeUnavailable
        }
        var copy = records
        let previousLegacy = legacyImported
        do {
            try change(&copy)
        } catch {
            legacyImported = previousLegacy
            lock.unlock()
            throw error
        }
        let document = Document(format: Self.format, version: 1, legacyImported: legacyImported, keys: copy)
        do {
            try write(document)
        } catch {
            legacyImported = previousLegacy
            lock.unlock()
            throw AccessKeyError.storeUnavailable
        }
        records = copy
        for record in copy { if let used = record.lastUsedAt { persistedUse[record.id] = used } }
        lock.unlock()
        notify()
    }

    private func documentLocked() -> Document {
        Document(format: Self.format, version: 1, legacyImported: legacyImported, keys: records)
    }

    private func write(_ document: Document) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(document)
        try SecureAtomicFileWriter.write(data, to: directory.appendingPathComponent(Self.fileName), createPrivateParent: true)
    }

    private enum ListLock {
        /// This store holds the lock (the descriptor) and may write.
        case owned(Int32)
        /// Another store holds it: read, never write.
        case heldElsewhere
        /// The lock file could not be opened or locked (a read-only folder, a
        /// lock file that is not a private regular file): never write.
        case failed
    }

    /// Opens `access-keys.lock` through the pinned folder (never following a
    /// link) and takes an exclusive, non-blocking `flock` on it. The lock
    /// belongs to the open file, so a second store in the SAME process is
    /// refused as surely as a second app.
    private static func takeLock(in folder: SecureDirectory) -> ListLock {
        let descriptor = openat(folder.descriptor, lockFileName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return .failed }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else {
            Darwin.close(descriptor)
            return .failed
        }
        var result = flock(descriptor, LOCK_EX | LOCK_NB)
        while result != 0 && errno == EINTR { result = flock(descriptor, LOCK_EX | LOCK_NB) }
        if result == 0 { return .owned(descriptor) }
        // A home folder on a network volume may not support flock at all.
        // Refusing there would close every network listener for good, so the
        // store owns the list as it did before the lock existed.
        if errno == ENOTSUP || errno == EOPNOTSUPP || errno == ENOLCK { return .owned(descriptor) }
        let busy = errno == EWOULDBLOCK
        Darwin.close(descriptor)
        return busy ? .heldElsewhere : .failed
    }

    private func load() {
        let folder: SecureDirectory
        do {
            folder = try SecureDirectory(directory, create: true)
        } catch {
            recoveryNote = "The folder holding the key list is not private; no key is accepted."
            opened = false
            markAllLegacyHandledInMemory()
            return
        }
        let listLock = Self.takeLock(in: folder)
        var heldElsewhere = false
        switch listLock {
        case .owned(let descriptor): lockDescriptor = descriptor
        case .heldElsewhere: heldElsewhere = true
        case .failed: break
        }
        let owner = lockDescriptor >= 0
        ownershipRetryable = !owner
        // What a store that does not own the list says: another copy owns it,
        // or (no lock at all) the list cannot be changed.
        let notOwnerNote = heldElsewhere ? Self.anotherOwnerNote
            : "The key list could not be locked for changes, so this copy cannot change keys or open network access."
        let exists: Bool
        do { exists = try folder.regular(Self.fileName) } catch {
            recoveryNote = "The key list is not a private file; no key is accepted."
            opened = false
            markAllLegacyHandledInMemory()
            return
        }
        guard exists else {
            guard owner else {
                // Readers never import, enumerate recovery evidence or write.
                recoveryNote = notOwnerNote
                markAllLegacyHandledInMemory()
                return
            }
            recoverMissingKeyFile(in: folder)
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? folder.read(Self.fileName), data.count <= 1_048_576,
           let document = try? decoder.decode(Document.self, from: data),
           document.format == Self.format, document.version == 1 {
            records = document.keys.filter { Self.isValidName($0.name) && $0.salt.count == 16 && $0.hash.count == 32 && !$0.scopes.isEmpty }
            legacyImported = document.legacyImported
            for record in records { if let used = record.lastUsedAt { persistedUse[record.id] = used } }
            guard owner else {
                recoveryNote = notOwnerNote
                markAllLegacyHandledInMemory()
                return
            }
            _ = fchmodat(folder.descriptor, Self.fileName, 0o600, AT_SYMLINK_NOFOLLOW)
            // The two markers are kept in step both ways: the file's go to the
            // second marker, and a kind the second marker knows (a file that
            // was lost and made again) goes back into the file, so losing
            // either one later never re-imports a token handled here.
            var regained = false
            for kind in LegacyKind.allCases {
                if legacyImported[kind.rawValue] == true { legacyMarkers?.setHandled(kind) }
                else if legacyMarkers?.isHandled(kind) == true { legacyImported[kind.rawValue] = true; regained = true }
            }
            if regained { _ = try? write(documentLocked()) }
            return
        }
        // Unreadable: set it aside, never overwrite it, and start with no keys.
        // Fail closed either way: a lost list must not bring back an old
        // token the owner revoked, nor import the Other Mac item (which may
        // now hold the key the OTHER Mac issued). Old tokens are treated as
        // handled.
        markAllLegacyHandledInMemory()
        guard owner else {
            // Only the owner may move the file; another copy may be using it.
            recoveryNote = heldElsewhere ? Self.anotherOwnerNote
                : "The key list could not be read or set aside; no key is accepted."
            return
        }
        let stamp = Int(now().timeIntervalSince1970)
        let aside = "access-keys.unreadable-\(stamp).json"
        guard renameat(folder.descriptor, Self.fileName, folder.descriptor, aside) == 0 else {
            // It could not be moved, so a fresh list would overwrite it.
            recoveryNote = "The key list could not be read or set aside; no key is accepted."
            opened = false
            return
        }
        recoveryNote = "The key list could not be read and was set aside as \(aside). Create new keys."
        persistRecoveryState()
    }

    /// Only the owner calls this, at launch or after taking the lock over.
    private func recoverMissingKeyFile(in folder: SecureDirectory) {
        // A crash after quarantine rename is not a fresh install: the old
        // Keychain token may have been revoked in the lost list.
        do {
            guard try hasQuarantinedKeyFile(in: folder) else { return }
            markAllLegacyHandledInMemory()
            recoveryNote = "A previous key-list recovery was interrupted. Create new keys."
            persistRecoveryState()
        } catch {
            markAllLegacyHandledInMemory()
            markAllLegacyHandledExternally()
            opened = false
            recoveryNote = "The key-list recovery state could not be checked; no key is accepted."
        }
    }

    private func markAllLegacyHandledExternally() {
        for kind in LegacyKind.allCases { legacyMarkers?.setHandled(kind) }
    }

    private func persistRecoveryState() {
        // Record the decision outside the file BEFORE its replacement write.
        // Even if that fails and the quarantine is later removed, a revoked
        // token must never return. Readers never reach this owner-only path.
        markAllLegacyHandledExternally()
        do {
            try write(documentLocked())
        } catch {
            opened = false
            recoveryNote = "The key-list recovery state could not be saved; no key is accepted. Fix the folder and restart visualizer."
        }
    }

    /// Enumerate the held directory, not its replaceable pathname. Any
    /// quarantine-shaped entry counts, even an unreadable or redirected one;
    /// uncertainty must never enable legacy migration.
    private func hasQuarantinedKeyFile(in folder: SecureDirectory) throws -> Bool {
        let descriptor = openat(folder.descriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        guard let stream = fdopendir(descriptor) else {
            Darwin.close(descriptor)
            throw POSIXError(.EIO)
        }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw POSIXError(.EIO) }
                return false
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            if name.hasPrefix("access-keys.unreadable-"), name.hasSuffix(".json") { return true }
        }
    }

    private func markAllLegacyHandledInMemory() {
        for kind in LegacyKind.allCases { legacyImported[kind.rawValue] = true }
    }

    static func randomData(_ count: Int) -> Data? {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { return nil }
        return Data(bytes)
    }
}
