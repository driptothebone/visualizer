import Foundation
import Observation
import ClaudeVisualizerCore

/// The OpenRouter MANAGEMENT key's login-keychain item (s129, F-124): one
/// fixed, this-device-only, never-synced generic password, read through
/// `CachedSecretStore` exactly like the DeepSeek key — at most one data read
/// (one possible keychain prompt) per process, presence never reads data.
enum OpenRouterManagementKeyStore {
    static let service = "com.driptothebone.visualizer.openrouter"
    static let account = "management-key"

    static func item() -> SecretItemBackend {
        LoginKeychainSecretItem(service: service, account: account, keyName: "OpenRouter management key")
    }
}

/// Network + file side of F-124. Keys enter this actor only as call
/// arguments or as values read from a Hermes `.env`, go into one
/// `Authorization` header, and are never stored, logged or returned.
actor OpenRouterAccountService {
    enum FetchError: Error, LocalizedError {
        case invalidEndpoint
        case invalidResponse
        case responseTooLarge
        case notManagementKey
        case http(status: Int, retryAfter: String?)

        var errorDescription: String? {
            switch self {
            case .invalidEndpoint: return "The fixed OpenRouter endpoint is invalid."
            case .invalidResponse: return "OpenRouter returned an invalid response."
            case .responseTooLarge: return "OpenRouter returned more data than expected."
            case .notManagementKey:
                return "OpenRouter says this is not a management key. Create one under Settings › Management Keys on openrouter.ai."
            case .http(let status, let retryAfter):
                if status == 429, let retryAfter, !retryAfter.isEmpty {
                    return "OpenRouter rate-limited the check. Retry after \(retryAfter)."
                }
                if status == 401 { return "OpenRouter rejected the key." }
                return "OpenRouter request failed (HTTP \(status))."
            }
        }
    }

    /// One distinct key's spend, labelled by the profiles that use it. The
    /// key itself is not part of the result.
    struct KeySpendResult: Sendable {
        let profiles: [String]
        let usage: OpenRouterKeyUsage?
        /// Plain-language failure; never contains the key.
        let failure: String?
    }

    private static let keyEndpoint = URL(string: "https://openrouter.ai/api/v1/key")!
    private static let creditsEndpoint = URL(string: "https://openrouter.ai/api/v1/credits")!
    private static let responseLimit = 64 * 1024

    private let hermesRoot: URL

    init(hermesRoot: URL = SourceRegistry.current.primary(.hermes).root) {
        self.hermesRoot = hermesRoot
    }

    // MARK: Hermes profile keys

    /// Profiles whose `.env` carries an OpenRouter key — names only, the
    /// values are dropped here. Decides whether the dashboard row shows.
    func discoverKeyProfiles() -> [String] {
        profileKeys().map(\.profile).sorted()
    }

    /// Reads every profile's key and asks OpenRouter for its spend, one
    /// request per DISTINCT key. Returns spend only.
    func readHermesKeySpend(now: Date = Date()) async -> [KeySpendResult] {
        var results: [KeySpendResult] = []
        for group in HermesOpenRouterKeys.groupedByKey(profileKeys()) {
            do {
                let data = try await get(Self.keyEndpoint, bearer: group.key)
                results.append(KeySpendResult(
                    profiles: group.profiles,
                    usage: try OpenRouterAccountParser.parseKey(data, observedAt: now),
                    failure: nil
                ))
            } catch {
                results.append(KeySpendResult(profiles: group.profiles, usage: nil, failure: error.localizedDescription))
            }
        }
        return results
    }

    /// `~/.hermes/profiles/<name>/.env` for each profile directory, plus the
    /// `default` profile's `~/.hermes/.env`. Read-only; only the
    /// `OPENROUTER_API_KEY` line is kept.
    private func profileKeys() -> [(profile: String, key: String)] {
        var candidates: [(String, URL)] = [("default", hermesRoot.appendingPathComponent(".env"))]
        let profilesURL = hermesRoot.appendingPathComponent("profiles", isDirectory: true)
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: profilesURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        for entry in entries where (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            let name = entry.lastPathComponent.lowercased()
            guard !name.isEmpty, name != "default" else { continue }
            candidates.append((name, entry.appendingPathComponent(".env")))
        }

        var keys: [(profile: String, key: String)] = []
        for (profile, url) in candidates {
            guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                  size <= HermesOpenRouterKeys.maxEnvFileBytes,
                  let text = try? String(contentsOf: url, encoding: .utf8),
                  let key = HermesOpenRouterKeys.envValue(named: HermesOpenRouterKeys.variableName, in: text)
            else { continue }
            keys.append((profile, key))
        }
        return keys
    }

    // MARK: Account balance

    func fetchCredits(managementKey: String, now: Date = Date()) async throws -> OpenRouterCreditsObservation {
        let data: Data
        do {
            data = try await get(Self.creditsEndpoint, bearer: managementKey)
        } catch FetchError.http(let status, _) where status == 403 {
            throw FetchError.notManagementKey
        }
        return try OpenRouterAccountParser.parseCredits(data, observedAt: now)
    }

    // MARK: Transport

    /// One GET to a fixed `https://openrouter.ai` endpoint: ephemeral session
    /// (no cookies, cache or credential store), redirects refused, hard
    /// timeouts, and a body cap enforced while streaming.
    private func get(_ url: URL, bearer: String) async throws -> Data {
        guard url.scheme == "https", url.host == "openrouter.ai" else { throw FetchError.invalidEndpoint }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirectDelegate.shared)
        guard let http = response as? HTTPURLResponse else { throw FetchError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw FetchError.http(status: http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
        guard http.expectedContentLength <= Int64(Self.responseLimit) else { throw FetchError.responseTooLarge }

        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.responseLimit else { throw FetchError.responseTooLarge }
            data.append(byte)
        }
        return data
    }
}

@MainActor
@Observable
final class OpenRouterAccountCoordinator {
    static let shared = OpenRouterAccountCoordinator()

    enum CredentialState: Equatable {
        case missing
        case stored
        case unavailable(String)
    }

    /// One distinct Hermes key's spend. `usage` keeps the last good reading
    /// when a later read fails; `failure` says why the latest one did.
    struct KeySpend: Identifiable, Equatable {
        let profiles: [String]
        let usage: OpenRouterKeyUsage?
        let failure: String?
        var id: String { profiles.joined(separator: ",") }
        var label: String { profiles.map(HermesOpenRouterKeys.displayName(forProfile:)).joined(separator: ", ") }
    }

    // MARK: Account balance (management key)

    private(set) var credentialState: CredentialState = .missing
    private(set) var credits: OpenRouterCreditsObservation? {
        didSet { Self.latestLocalCredits = credits }
    }
    /// The last LOCAL balance, for the state export. Static so the scanner
    /// reads it without touching `shared` — creating the coordinator probes
    /// the keychain, which must never happen just to export.
    private(set) static var latestLocalCredits: OpenRouterCreditsObservation?
    private(set) var isRefreshing = false
    private(set) var message: String?
    private var lastAttemptAt: Date?
    /// Bumped whenever the management key changes, so a read of the OLD key
    /// that lands after a save/remove never publishes.
    private var generation = 0

    // MARK: Per-key spend (Hermes profiles' own keys)

    /// Profiles found with an OpenRouter key in their `.env` (names only).
    private(set) var keyProfiles: [String] = []
    private(set) var keySpends: [KeySpend] = []
    private(set) var isRefreshingKeys = false
    private var keysLastAttemptAt: Date?

    /// The management key, read from the keychain at most once per process.
    private let credentials: CachedSecretStore
    private let service: OpenRouterAccountService

    private init(credentials: CachedSecretStore, service: OpenRouterAccountService) {
        self.credentials = credentials
        self.service = service
        refreshCredentialState()
        // Names only, off the main actor, so the row knows whether to show.
        Task { [service] in
            let names = await service.discoverKeyProfiles()
            self.keyProfiles = names
        }
    }

    convenience init() {
        self.init(
            credentials: CachedSecretStore(backend: OpenRouterManagementKeyStore.item()),
            service: OpenRouterAccountService()
        )
    }

    @discardableResult
    func save(managementKey: String) -> Bool {
        let trimmed = managementKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            message = "Enter an OpenRouter management key before saving."
            return false
        }
        do {
            try credentials.save(trimmed)
            credentialState = .stored
            invalidateInFlightRead()
            credits = nil
            refresh()
            message = "OpenRouter management key saved in this Mac's Keychain."
            return true
        } catch {
            // A save removes the old item before it adds the new one (#231),
            // so a failed save can leave no key: ask for presence again.
            if (try? credentials.isStored()) == false {
                credentialState = .missing
                invalidateInFlightRead()
                credits = nil
            } else {
                credentialState = .unavailable(error.localizedDescription)
            }
            message = error.localizedDescription
            return false
        }
    }

    func deleteCredential() {
        do {
            try credentials.delete()
            credentialState = .missing
            invalidateInFlightRead()
            credits = nil
            message = "OpenRouter management key removed from this Mac's Keychain."
        } catch {
            credentialState = .unavailable(error.localizedDescription)
            message = error.localizedDescription
        }
    }

    /// Reads the account balance with the stored management key.
    func refresh() {
        guard !isRefreshing else { return }
        lastAttemptAt = Date()
        let key: String
        do {
            // Served from memory after the first successful read.
            guard let loaded = try credentials.secret(), !loaded.isEmpty else {
                credentialState = .missing
                message = "Save an OpenRouter management key to read the account balance."
                return
            }
            key = loaded
            credentialState = .stored
        } catch {
            credentialState = .unavailable(error.localizedDescription)
            message = error.localizedDescription
            return
        }

        isRefreshing = true
        message = nil
        let readGeneration = generation
        Task {
            let result: Result<OpenRouterCreditsObservation, Error>
            do {
                result = .success(try await service.fetchCredits(managementKey: key))
            } catch {
                result = .failure(error)
            }
            guard readGeneration == generation else { return }
            isRefreshing = false
            switch result {
            case .success(let fresh):
                credits = fresh
                message = nil
            case .failure(let error):
                message = error.localizedDescription
            }
        }
    }

    /// Reads each Hermes profile key's spend (re-discovering the profiles).
    func refreshKeys() {
        guard !isRefreshingKeys else { return }
        keysLastAttemptAt = Date()
        isRefreshingKeys = true
        Task { [service] in
            let names = await service.discoverKeyProfiles()
            let results = await service.readHermesKeySpend()
            let previous = Dictionary(keySpends.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            keyProfiles = names
            keySpends = results.map { entry in
                KeySpend(
                    profiles: entry.profiles,
                    usage: entry.usage ?? previous[entry.profiles.joined(separator: ",")]?.usage,
                    failure: entry.failure
                )
            }
            isRefreshingKeys = false
        }
    }

    /// Safe on every appearance/tick: each half reads at most once per
    /// `OpenRouterRefreshRules.staleAfter` (15 minutes) from its last attempt.
    func refreshIfStale(now: Date = Date()) {
        if OpenRouterRefreshRules.shouldRefreshAutomatically(
            credentialStored: credentialState == .stored,
            isRefreshing: isRefreshing,
            lastAttemptAt: lastAttemptAt,
            now: now
        ) {
            refresh()
        }
        if OpenRouterRefreshRules.shouldRefreshAutomatically(
            credentialStored: !keyProfiles.isEmpty,
            isRefreshing: isRefreshingKeys,
            lastAttemptAt: keysLastAttemptAt,
            now: now
        ) {
            refreshKeys()
        }
    }

    private func invalidateInFlightRead() {
        generation += 1
        isRefreshing = false
        lastAttemptAt = nil
    }

    /// Presence only — never the key's data.
    private func refreshCredentialState() {
        do {
            credentialState = try credentials.isStored() ? .stored : .missing
        } catch {
            credentialState = .unavailable(error.localizedDescription)
        }
    }
}
