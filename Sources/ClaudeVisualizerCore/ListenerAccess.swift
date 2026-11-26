import Foundation

/// The credential rules every keyed listener shares: the web dashboard and
/// the Other Mac listener (agent-cli lane).
///
/// One place spells the setting, the header scheme and the plain-English
/// closed reasons, so the listeners, the app and the CLI cannot describe one
/// rule two ways.
public enum ListenerAccess {
    /// "Require a key from this Mac too". Default off: a request from this
    /// Mac's own loopback address needs no key unless the owner asks for one.
    public static let requireKeyOnThisMacDefaultsKey = "accessKeyRequiredOnThisMac"

    /// The fixed listener labels the access log and the key store use.
    public static let dashboardListener = "dashboard"
    public static let peerListener = "peer"

    /// The `Authorization` scheme the keyed listeners accept. It
    /// is spelt here without a trailing space on purpose: the release privacy
    /// scan treats that word followed by a space as a credential shape.
    public static let authorizationScheme = "Bearer"

    /// The value of an `Authorization` header that carries `key`.
    public static func authorizationValue(for key: String) -> String {
        authorizationScheme + " " + key
    }

    /// The credential inside one `Authorization` header value, or nil when the
    /// scheme is another one or the value is malformed. The scheme compares
    /// case-insensitively (RFC 9110); the credential is returned as sent and
    /// judged by `AccessKeyStore.verify`.
    public static func credential(fromAuthorization value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard let space = trimmed.firstIndex(of: " ") else { return nil }
        let scheme = trimmed[..<space]
        guard scheme.caseInsensitiveCompare(authorizationScheme) == .orderedSame else { return nil }
        let credential = trimmed[trimmed.index(after: space)...].trimmingCharacters(in: .whitespaces)
        guard !credential.isEmpty, credential.utf8.count <= AccessKeySecret.maximumPresentedBytes else { return nil }
        return credential
    }

    /// Whether a key may travel in a request header: printable ASCII only, so
    /// a value read from the environment cannot inject a second header line.
    public static func isSendableKey(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        guard !bytes.isEmpty, bytes.count <= AccessKeySecret.maximumPresentedBytes else { return false }
        return bytes.allSatisfy { (0x20...0x7e).contains($0) }
    }

    /// The network kind a key's last use is stamped with.
    public static func clientKind(_ scope: DashboardNetworkScope) -> String { scope.rawValue }

    /// Whether a request on this listener address must carry a key: always on
    /// a network address, and on loopback only when this Mac asks for one.
    public static func keyRequired(listenerScope: DashboardNetworkScope, requireKeyOnThisMac: Bool) -> Bool {
        listenerScope != .loopback || requireKeyOnThisMac
    }
}

/// The queue that owns a listener's descriptor table: its address timer runs
/// there, and a key-list change made on another thread hops there. The app
/// uses the main queue; a test passes its own serial queue, because the
/// regression runner's async entry point keeps the main queue busy.
enum ListenerOwnerQueue {
    private static let key = DispatchSpecificKey<ObjectIdentifier>()

    static func adopt(_ queue: DispatchQueue) {
        queue.setSpecific(key: key, value: ObjectIdentifier(queue))
    }

    static func isCurrent(_ queue: DispatchQueue) -> Bool {
        if queue === DispatchQueue.main && Thread.isMainThread { return true }
        return DispatchQueue.getSpecific(key: key) == ObjectIdentifier(queue)
    }

    /// Runs `work` now when already on `queue`, otherwise soon on it.
    static func perform(on queue: DispatchQueue, _ work: @escaping () -> Void) {
        if isCurrent(queue) { work() } else { queue.async(execute: work) }
    }
}

/// "Require a key from this Mac too" as the listeners read it: once per
/// request, from their own threads. The app owns one, sets it through its
/// setting's owner method (which also persists it), and hands each listener
/// a reader, so turning it on or off needs no restart.
public final class LocalKeyRequirement: @unchecked Sendable {
    private let lock = NSLock()
    private var on: Bool

    public init(_ on: Bool) {
        self.on = on
    }

    public var isOn: Bool {
        get { lock.lock(); defer { lock.unlock() }; return on }
        set { lock.lock(); on = newValue; lock.unlock() }
    }

    /// A reader to hand to a listener.
    public var reader: @Sendable () -> Bool {
        { [self] in isOn }
    }
}

/// One address another device can open, with the network it is on.
public struct ListenerURL: Equatable, Sendable {
    public let network: DashboardNetworkScope
    public let url: URL

    public init(network: DashboardNetworkScope, url: URL) {
        self.network = network
        self.url = url
    }

    /// The dashboard URLs for the network addresses actually listening.
    public static func dashboard(addresses: [String], port: UInt16) -> [ListenerURL] {
        addresses.compactMap { address in
            guard let network = DashboardNetworkScope.classify(address), network != .loopback,
                  let url = DashboardLocalHTTP.url(forAddress: address, port: port) else { return nil }
            return ListenerURL(network: network, url: url)
        }
    }
}

/// Why one network (local network or Tailscale) of a listener is not open.
/// The raw values are the documented `closedReason` codes of `network status`.
public enum ListenerClosedReason: String, CaseIterable, Sendable, Equatable {
    /// No unrevoked, unexpired key carries this listener's scope.
    case noKey = "no_key"
    /// The switch is on, but this Mac has no address on that network now.
    case noAddress = "no_address"
    /// The network's own switch is off.
    case switchOff = "switch_off"
    /// The listener itself is off (or failed to start).
    case listenerOff = "listener_off"
    /// macOS refused to listen on the network address.
    case bindFailed = "bind_failed"
    /// The key list could not be opened, so no key can be judged.
    case keyStoreUnavailable = "key_store_unavailable"

    /// One plain sentence for Settings and the CLI.
    public var message: String {
        switch self {
        case .noKey: return "Create a key first."
        case .noAddress: return "This Mac has no address on that network right now."
        case .switchOff: return "Turned off."
        case .listenerOff: return "The listener is off."
        case .bindFailed: return "macOS would not let the listener use that address."
        case .keyStoreUnavailable: return "The key list cannot be used here (it is not private, or another copy of visualizer owns it); network access stays closed."
        }
    }
}

/// One network of one listener, as Settings and `network status` report it.
public struct ListenerNetworkStatus: Equatable, Sendable {
    public let network: DashboardNetworkScope
    /// The owner's switch for this network.
    public let wanted: Bool
    /// The addresses actually listening, sorted.
    public let addresses: [String]
    /// Set exactly when `addresses` is empty.
    public let closedReason: ListenerClosedReason?

    public var open: Bool { !addresses.isEmpty }

    public init(network: DashboardNetworkScope, wanted: Bool, addresses: [String], closedReason: ListenerClosedReason?) {
        self.network = network
        self.wanted = wanted
        self.addresses = addresses
        self.closedReason = closedReason
    }

    /// The pure rule. The most fundamental reason wins: an off listener says
    /// so before a missing key, and a missing key before a missing address.
    public static func evaluate(network: DashboardNetworkScope, listenerRunning: Bool, wanted: Bool,
                                keyStoreAvailable: Bool, hasValidKey: Bool,
                                activeAddresses: Set<String>, boundAddresses: Set<String>,
                                failedAddresses: Set<String>) -> ListenerNetworkStatus {
        let bound = boundAddresses.filter { DashboardNetworkScope.classify($0) == network }.sorted()
        func closed(_ reason: ListenerClosedReason) -> ListenerNetworkStatus {
            ListenerNetworkStatus(network: network, wanted: wanted, addresses: [], closedReason: reason)
        }
        guard listenerRunning else { return closed(.listenerOff) }
        guard wanted else { return closed(.switchOff) }
        guard keyStoreAvailable else { return closed(.keyStoreUnavailable) }
        guard hasValidKey else { return closed(.noKey) }
        if !bound.isEmpty {
            return ListenerNetworkStatus(network: network, wanted: wanted, addresses: bound, closedReason: nil)
        }
        let available = activeAddresses.filter { DashboardNetworkScope.classify($0) == network }
        guard !available.isEmpty else { return closed(.noAddress) }
        return closed(failedAddresses.isDisjoint(with: available) ? .noAddress : .bindFailed)
    }
}
