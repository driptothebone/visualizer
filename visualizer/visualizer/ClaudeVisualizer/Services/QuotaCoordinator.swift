import Foundation
import ClaudeVisualizerCore

/// App-owned collection clock. This type deliberately has no session, window,
/// visibility or ledger input. Each source owns its cache/failure domain.
@MainActor
final class QuotaCoordinator {
    struct ClaudeResult: Sendable {
        let sourceID: String
        let label: String
        let accountFingerprint: String?
        let result: ClaudeQuotaScanService.ScanResult
        let health: ClaudeQuotaReadHealth?
    }
    struct Snapshot: Sendable {
        let claude: [ClaudeResult]
        let codex: [HermesCodexQuotaReader.AccountResult]
    }
    private let registry: @Sendable () -> SourceRegistry
    private let codex: HermesCodexQuotaReader
    private let claudeProbe: (@Sendable (URL) -> Data?)?
    private var claudeReaders: [String: ClaudeQuotaScanService] = [:]
    private var loop: Task<Void, Never>?
    private var refreshing = false
    private var latest = Snapshot(claude: [], codex: [])
    var onSnapshot: ((Snapshot) -> Void)?
    var onTick: (() async -> Void)?

    init(registry: @escaping @Sendable () -> SourceRegistry = { SourceRegistry.current },
         transport: any HermesCodexQuotaTransport = HermesCodexURLSessionTransport(),
         claudeProbe: (@Sendable (URL) -> Data?)? = nil) {
        self.registry = registry
        self.claudeProbe = claudeProbe
        codex = HermesCodexQuotaReader(hermesRootURL: URL(fileURLWithPath: "/unused"), transport: transport)
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                _ = await self.refresh(now: Date())
                await self.onTick?()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }
    func stop() { loop?.cancel(); loop = nil }

    @discardableResult
    func refresh(now: Date) async -> Snapshot {
        guard !refreshing else { return latest }
        refreshing = true
        defer { refreshing = false }
        let sources = registry()
        async let accounts = codex.scanAccounts(registry: sources, now: now)
        var claude: [ClaudeResult] = []
        var seenAccounts = Set<String>()
        // #194: T3 Code's own Claude folders are read for usage and live
        // sessions only. Their limits are not polled here: the probe would
        // read that folder's sign-in, and a second account's limits must
        // never be mixed into this Mac's.
        let homes = sources.all(.claude).filter { $0.provenance != .t3Provider }
            .filter { $0.profileName == nil || $0.health == .found || $0.claudeIdentityURL.map { FileManager.default.fileExists(atPath: $0.path) } == true }
        for source in homes {
            let fingerprint = Self.claudeIdentity(source)
            // Same subscription in several tool homes is still one account.
            if let fingerprint, !seenAccounts.insert(fingerprint).inserted { continue }
            let reader = claudeReaders[source.id] ?? ClaudeQuotaScanService(probe: claudeProbe)
            claudeReaders[source.id] = reader
            let result = await reader.scanIfNeeded(claudeHome: source.root, scope: fingerprint ?? "unverified", now: now)
            let health = await reader.health
            guard !Task.isCancelled else { return latest }
            // Account identity is re-proved at the same publication boundary.
            guard Self.claudeIdentity(source) == fingerprint else { continue }
            claude.append(ClaudeResult(sourceID: source.id, label: source.label, accountFingerprint: fingerprint, result: result, health: health))
        }
        let results = await accounts
        guard !Task.isCancelled else { return latest }
        latest = Snapshot(claude: claude, codex: results)
        onSnapshot?(latest)
        return latest
    }

    private static func claudeIdentity(_ source: SourceRegistry.Source) -> String? {
        guard let url = source.claudeIdentityURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int, size <= 1024 * 1024,
              let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = object["oauthAccount"] as? [String: Any] else { return nil }
        return AccountFingerprintRules.fingerprint(forStableIdentity: account["accountUuid"] as? String)
    }
}

/// The existing services enforce consent, noninteractive secret access and their
/// own 15-minute throttle. Display visibility is not a collection setting.
@MainActor
final class BalanceRefreshCoordinator {
    /// Creating a shared reader can touch the Keychain, discover profiles or
    /// start a ledger read. Snapshot consumers must only see running readers.
    private(set) static var readers: (deepSeek: DeepSeekBalanceCoordinator,
                                     openRouter: OpenRouterAccountCoordinator,
                                     nous: NousPortalAccountCoordinator)?

    private var loop: Task<Void, Never>?
    func start() {
        guard loop == nil else { return }
        loop = Task {
            while !Task.isCancelled {
                DeepSeekBalanceCoordinator.shared.refreshIfStale()
                OpenRouterAccountCoordinator.shared.refreshIfStale()
                NousPortalAccountCoordinator.shared.refreshIfStale()
                if Self.readers == nil {
                    Self.readers = (.shared, .shared, .shared)
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }
    func stop() { loop?.cancel(); loop = nil }
}
