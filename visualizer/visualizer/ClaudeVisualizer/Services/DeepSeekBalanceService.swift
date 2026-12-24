import Foundation
import Observation
import ClaudeVisualizerCore

/// The DeepSeek key's login-keychain item: one fixed, this-device-only,
/// never-synced generic password (`LoginKeychainSecretItem`). The app goes
/// through `CachedSecretStore` (Core, s129), which reads the key's data at
/// most once per process and answers "is a key stored?" with `itemExists`,
/// which never touches the data.
enum DeepSeekCredentialStore {
    static let service = "com.driptothebone.visualizer.deepseek"
    static let account = "account-balance"

    static func item() -> SecretItemBackend {
        LoginKeychainSecretItem(service: service, account: account, keyName: "DeepSeek key")
    }
}

actor DeepSeekBalanceService {
    enum FetchError: Error, LocalizedError {
        case invalidEndpoint
        case invalidResponse
        case responseTooLarge
        case http(status: Int, retryAfter: String?)

        var errorDescription: String? {
            switch self {
            case .invalidEndpoint: return "The fixed DeepSeek balance endpoint is invalid."
            case .invalidResponse: return "DeepSeek returned an invalid response."
            case .responseTooLarge: return "DeepSeek returned more balance data than expected."
            case .http(let status, let retryAfter):
                if status == 429, let retryAfter, !retryAfter.isEmpty {
                    return "DeepSeek rate-limited the balance check. Retry after \(retryAfter)."
                }
                if status == 401 || status == 403 { return "DeepSeek rejected the stored API key."
                }
                return "DeepSeek balance request failed (HTTP \(status))."
            }
        }
    }

    private static let endpoint = URL(string: "https://api.deepseek.com/user/balance")!
    private static let responseLimit = 64 * 1024

    func fetch(apiKey: String, now: Date = Date()) async throws -> DeepSeekBalanceObservation {
        guard Self.endpoint.scheme == "https", Self.endpoint.host == "api.deepseek.com" else {
            throw FetchError.invalidEndpoint
        }

        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirectDelegate.shared)
        guard let http = response as? HTTPURLResponse else { throw FetchError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw FetchError.http(status: http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }

        var data = Data()
        data.reserveCapacity(min(Self.responseLimit, Int(http.expectedContentLength > 0 ? http.expectedContentLength : 0)))
        for try await byte in bytes {
            guard data.count < Self.responseLimit else { throw FetchError.responseTooLarge }
            data.append(byte)
        }
        return try DeepSeekBalanceParser.parse(data, observedAt: now)
    }
}

@MainActor
@Observable
final class DeepSeekBalanceCoordinator {
    static let shared = DeepSeekBalanceCoordinator()

    enum CredentialState: Equatable {
        case missing
        case stored
        case unavailable(String)
    }

    private(set) var credentialState: CredentialState = .missing
    private(set) var observation: DeepSeekBalanceObservation? {
        didSet { Self.latestLocalObservation = observation }
    }
    /// The last LOCAL reading, for the state export (s126). Static so the
    /// scanner can read it without touching `shared` — creating the
    /// coordinator probes the Keychain, which must not happen just to export.
    private(set) static var latestLocalObservation: DeepSeekBalanceObservation?
    private(set) var isRefreshing = false
    private(set) var message: String?
    /// When the last read was started, success or not — so a failing key is
    /// retried on the stale cadence, not on every dashboard tick.
    private var lastAttemptAt: Date?
    /// Bumped whenever the key changes (save/remove). A read started under an
    /// older generation never publishes: without it, replacing or removing the
    /// key mid-read would land the OLD key's balance after the change.
    private var generation = 0

    /// The key, read from the keychain at most once per process (s129). Every
    /// data read of an item whose access list lacks this ad-hoc build is a
    /// keychain password prompt; before s129 the coordinator's creation, the
    /// dashboard row's first appearance, every 15-minute refresh and every
    /// Settings Refresh each read the data, so an owner answering "Allow"
    /// was asked again and again.
    private let credentials: CachedSecretStore
    private let service: DeepSeekBalanceService

    private init(
        credentials: CachedSecretStore,
        service: DeepSeekBalanceService
    ) {
        self.credentials = credentials
        self.service = service
        refreshCredentialState()
    }

    convenience init() {
        self.init(
            credentials: CachedSecretStore(backend: DeepSeekCredentialStore.item()),
            service: DeepSeekBalanceService()
        )
    }

    @discardableResult
    func save(apiKey: String) -> Bool {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            message = "Enter a DeepSeek API key before saving."
            return false
        }
        do {
            try credentials.save(trimmed)
            credentialState = .stored
            invalidateInFlightRead()
            observation = nil
            // Read the balance right away: before s124 a saved key showed
            // nothing until the owner found the Refresh button.
            refresh()
            message = "DeepSeek API key saved in this Mac's Keychain."
            return true
        } catch {
            // A save removes the old item before it adds the new one (#231),
            // so a failed save can leave no key: ask for presence again.
            if (try? credentials.isStored()) == false {
                credentialState = .missing
                invalidateInFlightRead()
                observation = nil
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
            observation = nil
            message = "DeepSeek API key removed from this Mac's Keychain."
        } catch {
            credentialState = .unavailable(error.localizedDescription)
            message = error.localizedDescription
        }
    }

    func refresh() {
        guard !isRefreshing else { return }
        lastAttemptAt = Date()
        let key: String
        do {
            // Served from memory after the first successful read; a save
            // caches the value it wrote, so this never reads back a new key.
            guard let loaded = try credentials.secret(), !loaded.isEmpty else {
                credentialState = .missing
                message = "Save a DeepSeek API key to read the account wallet."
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
            let result: Result<DeepSeekBalanceObservation, Error>
            do {
                result = .success(try await service.fetch(apiKey: key))
            } catch {
                result = .failure(error)
            }
            // The key changed while this read was in flight: drop it. The
            // change already cleared `isRefreshing` for the new generation.
            guard readGeneration == generation else { return }
            isRefreshing = false
            switch result {
            case .success(let fresh):
                observation = fresh
                message = nil
            case .failure(let error):
                message = error.localizedDescription
            }
        }
    }

    /// Reads the balance when a key is stored and the last attempt is older
    /// than `DeepSeekBalanceRefreshRules.staleAfter` (15 minutes). Safe to
    /// call on every appearance/tick.
    func refreshIfStale(now: Date = Date()) {
        guard DeepSeekBalanceRefreshRules.shouldRefreshAutomatically(
            credentialStored: credentialState == .stored,
            isRefreshing: isRefreshing,
            lastAttemptAt: lastAttemptAt,
            now: now
        ) else { return }
        refresh()
    }

    private func invalidateInFlightRead() {
        generation += 1
        isRefreshing = false
        lastAttemptAt = nil
    }

    /// Presence only — never the key's data, so creating the coordinator
    /// (any dashboard or Settings view) cannot show the keychain prompt.
    private func refreshCredentialState() {
        do {
            credentialState = try credentials.isStored() ? .stored : .missing
        } catch {
            credentialState = .unavailable(error.localizedDescription)
        }
    }
}
