import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Safe, bounded diagnostics. Never include Foundation errors, bodies, paths or credentials.
public enum HermesCodexQuotaFailure: String, Error, Sendable, Codable {
    case localSourceUnavailable = "local_source_unavailable"
    case signInRequired = "sign_in_required"
    case ambiguousAccount = "ambiguous_account"
    case timeout
    case cancelled
    case providerUnavailable = "provider_unavailable"
    case incompatiblePayload = "incompatible_payload"

    public var help: String {
        switch self {
        case .localSourceUnavailable: return "Codex account source unavailable"
        case .signInRequired: return "Waiting for Hermes Codex sign-in"
        case .ambiguousAccount: return "Hermes Codex account is ambiguous"
        case .timeout: return "Codex account request timed out"
        case .cancelled: return "Codex account request cancelled"
        case .providerUnavailable: return "Codex account provider unavailable"
        case .incompatiblePayload: return "Codex account response incompatible"
        }
    }
}

/// A test seam, not an alternate endpoint: the reader always constructs the fixed HTTPS request.
public protocol HermesCodexQuotaTransport: Sendable {
    func fetch(_ request: URLRequest, timeout: TimeInterval) async throws -> Data
}

/// Production orchestration shared by the app and synthetic fixture runner.
/// Reads only explicitly supplied Hermes roots; never imports or launches Hermes/Codex.
public actor HermesCodexQuotaReader {
    public struct Observation: Sendable {
        public let rateLimits: RateLimits
        public let source: String
        public let fetchedAt: Date
        public let accountFingerprint: String?
        public let targetProfileName: String
    }
    public struct Result: Sendable {
        public let observation: Observation?
        public let failure: HermesCodexQuotaFailure?
    }
    public static let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    public static let maximumBytes = 1024 * 1024
    private let root: URL
    private let transport: any HermesCodexQuotaTransport
    private var lastAttemptAt: Date?
    private var lastTarget: String?
    private var lastAttemptFingerprint: String?
    private var cached: Observation?
    private var lastFailure: HermesCodexQuotaFailure?
    private var inFlight = false

    public init(hermesRootURL: URL, transport: any HermesCodexQuotaTransport = HermesCodexURLSessionTransport()) {
        root = hermesRootURL
        self.transport = transport
    }

    public func scanIfNeeded(orderedProfileNames: [String], now: Date = Date()) async -> Result {
        guard !Task.isCancelled else { return Result(observation: nil, failure: .cancelled) }
        var seen = Set<String>()
        let names = orderedProfileNames.filter { seen.insert($0).inserted }
        guard let target = names.first, names.count <= 32,
              names.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 && $0 != "." && $0 != ".."
                && !$0.contains("/") && !$0.contains("\\") }) else {
            cached = nil
            return Result(observation: nil, failure: .localSourceUnavailable)
        }
        // Identity is checked even on throttled ticks: account switches cannot
        // inherit a cached value or wait five minutes for invalidation.
        let accounts = names.map { name in
            do { return try loadAccount(profile: name, now: now) }
            catch {
                // Only inherited components depend on global state. Broken
                // unrelated siblings cannot veto the intended local account.
                return Account(profile: name, fingerprint: nil, token: nil,
                               accountID: nil, failure: .localSourceUnavailable)
            }
        }
        guard let intended = accounts.first else { return Result(observation: nil, failure: .localSourceUnavailable) }
        guard let fingerprint = intended.fingerprint else {
            cached = nil
            return Result(observation: nil, failure: intended.failure ?? .signInRequired)
        }
        if cached?.targetProfileName != target || cached?.accountFingerprint != fingerprint { cached = nil }
        guard !inFlight else { return Result(observation: cached, failure: lastFailure ?? .providerUnavailable) }
        let fresh = cached.map { now.timeIntervalSince($0.fetchedAt) >= 0
            && now.timeIntervalSince($0.fetchedAt) <= DomainTiming.Codex.hermesQuotaCacheTTL } ?? false
        if HermesCodexAccountSelectionRules.shouldThrottleAttempt(lastAttemptAt: lastAttemptAt,
            lastAttemptTargetProfileName: lastTarget, targetProfileName: target, now: now,
            retryInterval: fresh ? DomainTiming.Codex.hermesQuotaPollInterval : 30),
            lastAttemptFingerprint == fingerprint {
            return Result(observation: cached, failure: lastFailure)
        }
        lastAttemptAt = now
        lastTarget = target
        lastAttemptFingerprint = fingerprint
        // One request on success. Only an authentication rejection may try a
        // different token for the same proven account, within one deadline.
        var seenTokens = Set<String>()
        let credentials = accounts.filter {
            $0.fingerprint == fingerprint && $0.token.map { seenTokens.insert($0).inserted } == true
        }
        guard !credentials.isEmpty else {
            lastFailure = .signInRequired
            return Result(observation: cached, failure: lastFailure)
        }
        inFlight = true
        defer { inFlight = false }
        do {
            let (credential, data) = try await fetch(credentials: credentials)
            guard !Task.isCancelled else { throw HermesCodexQuotaFailure.cancelled }
            // Await is a reentrancy boundary and the source can change while the
            // network is pending. Re-prove the intended account before publishing.
            let current: Account
            do { current = try loadAccount(profile: target, now: now) }
            catch {
                cached = nil
                throw HermesCodexQuotaFailure.localSourceUnavailable
            }
            guard current.fingerprint == fingerprint else {
                cached = nil
                throw current.failure ?? HermesCodexQuotaFailure.signInRequired
            }
            guard data.count <= Self.maximumBytes,
                  var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw HermesCodexQuotaFailure.incompatiblePayload
            }
            // Only the allowed quota fields reach the model. Raw response/body
            // and provider error text never leave this scope.
            object = ["ok": true, "rate_limit": object["rate_limit"] ?? NSNull()]
            let sanitized = try JSONSerialization.data(withJSONObject: object)
            guard let limits = HermesCodexUsageRules.decodeRateLimits(sanitized, observedAt: now) else {
                throw HermesCodexQuotaFailure.incompatiblePayload
            }
            // Retain the existing intended-account selection seam.
            guard let selection = HermesCodexAccountSelectionRules.select(orderedProfiles: names,
                probes: accounts.map { .init(profileName: $0.profile, accountFingerprint: $0.fingerprint,
                    rateLimits: $0.profile == credential.profile ? limits : nil) }) else {
                throw HermesCodexQuotaFailure.ambiguousAccount
            }
            let observation = Observation(rateLimits: selection.rateLimits,
                source: "Hermes Codex account API", fetchedAt: now,
                accountFingerprint: selection.accountFingerprint, targetProfileName: target)
            cached = observation
            lastFailure = nil
            return Result(observation: observation, failure: nil)
        } catch {
            let failure: HermesCodexQuotaFailure
            if Task.isCancelled || error is CancellationError { failure = .cancelled }
            else if let typed = error as? HermesCodexQuotaFailure { failure = typed }
            else if let url = error as? URLError, url.code == .timedOut { failure = .timeout }
            else { failure = .providerUnavailable }
            lastFailure = failure
            // Cancellation never publishes a value for the cancelled generation.
            return Result(observation: failure == .cancelled ? nil : cached, failure: failure)
        }
    }

    private struct Account {
        let profile: String
        let fingerprint: String?
        let token: String?
        let accountID: String?
        let failure: HermesCodexQuotaFailure?
    }

    /// Account-first output; credential references and paths never leave the reader.
    public struct AccountResult: Sendable {
        public let accountFingerprint: String
        public let label: String
        public let sourceLabels: [String]
        public let observation: Observation?
        public let failure: HermesCodexQuotaFailure?
    }
    private var accountCache: [String: Observation] = [:]
    private var accountAttempts: [String: Date] = [:]
    private var accountFailures: [String: HermesCodexQuotaFailure] = [:]
    private var accountsInFlight = false

    /// Every discovered sign-in, including the global Hermes home. Discovery
    /// never consults model configuration, DB recency, processes or display rows.
    public func scanAccounts(registry: SourceRegistry, now: Date = Date()) async -> [AccountResult] {
        guard !accountsInFlight, !Task.isCancelled else { return [] }
        accountsInFlight = true
        defer { accountsInFlight = false }
        // #194: T3 Code's own Codex folders are read for usage only; their
        // sign-in is never read and their account never polled here.
        let sources = registry.sources.filter { $0.kind != .claude && $0.provenance != .t3Provider }
        var grouped: [String: [(SourceRegistry.Source, Account)]] = [:]
        for source in sources {
            guard let credentials = try? loadAccounts(source: source, global: registry.primary(.hermes).root, now: now) else { continue }
            for credential in credentials {
                guard let fingerprint = credential.fingerprint else { continue }
                grouped[fingerprint, default: []].append((source, credential))
            }
        }
        accountCache = accountCache.filter { grouped[$0.key] != nil }
        var results: [AccountResult] = []
        for fingerprint in grouped.keys.sorted() {
            guard let references = grouped[fingerprint], let first = references.first else { continue }
            let siblings = grouped.keys.sorted().filter { grouped[$0]?.first?.0.label == first.0.label }
            let label = siblings.count > 1
                ? first.0.label + " · account " + String((siblings.firstIndex(of: fingerprint) ?? 0) + 1)
                : first.0.label
            let labels = Array(Set(references.map { $0.0.label })).sorted()
            let fresh = accountCache[fingerprint].map { now.timeIntervalSince($0.fetchedAt) >= 0 && now.timeIntervalSince($0.fetchedAt) <= DomainTiming.Codex.hermesQuotaCacheTTL } ?? false
            let interval = fresh && accountFailures[fingerprint] == nil ? DomainTiming.Codex.hermesQuotaPollInterval : 30
            if accountAttempts[fingerprint].map({ now.timeIntervalSince($0) >= 0 && now.timeIntervalSince($0) < interval }) != true {
                accountAttempts[fingerprint] = now
                do {
                    var seen = Set<String>()
                    let credentials = references.map { $0.1 }.filter { $0.token.map { seen.insert($0).inserted } == true }
                    let (credential, data) = try await fetch(credentials: credentials)
                    guard !Task.isCancelled else { throw HermesCodexQuotaFailure.cancelled }
                    // Re-prove the exact selected source after await. A removed,
                    // switched or unreadable login cannot publish its old result.
                    guard let selectedSource = references.first(where: { $0.1.profile == credential.profile && $0.1.token == credential.token })?.0 else {
                        throw HermesCodexQuotaFailure.signInRequired
                    }
                    let current = try loadAccounts(source: selectedSource, global: registry.primary(.hermes).root, now: now)
                    guard current.contains(where: { $0.fingerprint == fingerprint }) else {
                        accountCache[fingerprint] = nil
                        throw HermesCodexQuotaFailure.signInRequired
                    }
                    guard data.count <= Self.maximumBytes,
                          let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw HermesCodexQuotaFailure.incompatiblePayload }
                    let sanitized = try JSONSerialization.data(withJSONObject: ["ok": true, "rate_limit": object["rate_limit"] ?? NSNull()])
                    guard let limits = HermesCodexUsageRules.decodeRateLimits(sanitized, observedAt: now) else { throw HermesCodexQuotaFailure.incompatiblePayload }
                    accountCache[fingerprint] = Observation(rateLimits: limits, source: "Codex account API", fetchedAt: now, accountFingerprint: fingerprint, targetProfileName: first.0.id)
                    accountFailures[fingerprint] = nil
                } catch {
                    accountFailures[fingerprint] = Task.isCancelled ? .cancelled : (error as? HermesCodexQuotaFailure ?? .providerUnavailable)
                }
            }
            let cached = accountCache[fingerprint]
            results.append(AccountResult(accountFingerprint: fingerprint, label: label, sourceLabels: labels,
                observation: cached, failure: accountFailures[fingerprint]))
        }
        return results.sorted { $0.label == $1.label ? $0.accountFingerprint < $1.accountFingerprint : $0.label < $1.label }
    }

    private func loadAccounts(source: SourceRegistry.Source, global: URL, now: Date) throws -> [Account] {
        let store = try loadStore(source.root)
        switch source.kind {
        case .hermes:
            let inherited = source.root == global ? [:] : (try? loadStore(global)) ?? [:]
            return hermesAccounts(profile: source.id, store: store, global: inherited, now: now)
        case .codex, .opencode:
            let tokens = store["tokens"] as? [String: Any]
            let oauth = store["openai"] as? [String: Any]
            let token = source.kind == .codex ? trimmed(tokens?["access_token"])
                : (oauth?["type"] as? String == "oauth" ? trimmed(oauth?["access"]) : nil)
            let proof = source.kind == .codex ? (trimmed(tokens?["id_token"]) ?? token) : token
            let identity = proof.map { self.identity($0) }
            let fingerprint = identity?.stable.flatMap { AccountFingerprintRules.fingerprint(forStableIdentity: $0) }
            // If access carries identity too it must agree with the ID-token proof.
            if let token {
                let access = self.identity(token)
                let conflicts: Bool
                if let a = access.accountID, let b = identity?.accountID { conflicts = a != b }
                else if let a = access.subject, let b = identity?.subject { conflicts = a != b }
                else { conflicts = false }
                if conflicts { return [Account(profile: source.id, fingerprint: nil, token: nil, accountID: nil, failure: .ambiguousAccount)] }
            }
            return [Account(profile: source.id, fingerprint: fingerprint, token: token, accountID: identity?.accountID,
                failure: fingerprint == nil ? .signInRequired : nil)]
        case .claude:
            return []
        }
    }

    /// Pool entries are independent sign-ins, not votes for one intended account.
    /// Keep all proven identities, but never send a dead or cooling-down token.
    /// The legacy profile-selection reader below retains its ambiguity contract.
    private func hermesAccounts(profile: String, store: [String: Any], global: [String: Any], now: Date) -> [Account] {
        let providers = store["providers"] as? [String: Any]
        let inheritedProviders = global["providers"] as? [String: Any]
        let provider = providers?["openai-codex"] as? [String: Any] ?? inheritedProviders?["openai-codex"] as? [String: Any]
        let singleton = trimmed((provider?["tokens"] as? [String: Any])?["access_token"])
        let localPool = (store["credential_pool"] as? [String: Any])?["openai-codex"] as? [Any]
        let pool = (localPool?.isEmpty == false ? localPool : (global["credential_pool"] as? [String: Any])?["openai-codex"] as? [Any]) ?? []
        var entries: [(priority: Int, index: Int, token: String, eligible: Bool)] = []
        if let singleton { entries.append((Int.min, -1, singleton, true)) }
        for (index, value) in pool.enumerated() {
            guard let entry = value as? [String: Any],
                  (entry["last_status"] as? String)?.lowercased() != "dead",
                  let token = trimmed(entry["access_token"]) else { continue }
            entries.append((entry["priority"] as? Int ?? 0, index, token,
                (entry["last_error_reset_at"] as? Double ?? 0) <= now.timeIntervalSince1970))
        }
        return entries.sorted { $0.priority == $1.priority ? $0.index < $1.index : $0.priority < $1.priority }.compactMap { entry in
            let proof = identity(entry.token)
            guard let stable = proof.stable, let fingerprint = AccountFingerprintRules.fingerprint(forStableIdentity: stable) else { return nil }
            return Account(profile: profile, fingerprint: fingerprint, token: entry.eligible ? entry.token : nil,
                accountID: proof.accountID, failure: entry.eligible ? nil : .signInRequired)
        }
    }

    private func fetch(credentials: [Account]) async throws -> (Account, Data) {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        for credential in credentials.prefix(3) {
            guard !Task.isCancelled else { throw HermesCodexQuotaFailure.cancelled }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw HermesCodexQuotaFailure.timeout }
            guard let token = credential.token else { continue }
            var request = URLRequest(url: Self.usageURL, cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = "GET"
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("codex-cli", forHTTPHeaderField: "User-Agent")
            if let accountID = credential.accountID { request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id") }
            do { return (credential, try await transport.fetch(request, timeout: remaining)) }
            catch HermesCodexQuotaFailure.signInRequired { continue }
        }
        throw HermesCodexQuotaFailure.signInRequired
    }

    private func loadAccount(profile: String, now: Date) throws -> Account {
        let home = profile == "default" ? root : root.appendingPathComponent("profiles").appendingPathComponent(profile)
        let store = try loadStore(home)
        let localProvider = (store["providers"] as? [String: Any])?["openai-codex"] as? [String: Any]
        let localPool = (store["credential_pool"] as? [String: Any])?["openai-codex"] as? [Any]
        let independentlyLocal = localProvider != nil && localPool?.isEmpty == false
        let global = profile == "default" ? store : independentlyLocal ? [:] : try loadStore(root)
        return try account(profile: profile, store: store, global: global, now: now)
    }

    private func loadStore(_ home: URL) throws -> [String: Any] {
        let url = home.appendingPathComponent("auth.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw HermesCodexQuotaFailure.localSourceUnavailable
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maximumBytes + 1) ?? Data()
        guard data.count <= Self.maximumBytes,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HermesCodexQuotaFailure.localSourceUnavailable
        }
        return object
    }

    private func account(profile: String, store: [String: Any], global: [String: Any], now: Date) throws -> Account {
        let providers = store["providers"] as? [String: Any]
        let globalProviders = global["providers"] as? [String: Any]
        // A profile provider dictionary (including an empty one) shadows global.
        let state = providers?["openai-codex"] as? [String: Any] ?? globalProviders?["openai-codex"] as? [String: Any]
        let tokens = state?["tokens"] as? [String: Any]
        let singleton = trimmed(tokens?["access_token"])
        let pool = store["credential_pool"] as? [String: Any]
        let globalPool = global["credential_pool"] as? [String: Any]
        let localEntries = pool?["openai-codex"] as? [Any]
        let entries = (localEntries?.isEmpty == false ? localEntries : globalPool?["openai-codex"] as? [Any]) ?? []
        var candidates = singleton.map { [$0] } ?? []
        var eligible: [(Int, Int, String)] = []
        for (index, value) in entries.enumerated() {
            guard let entry = value as? [String: Any],
                  (entry["last_status"] as? String)?.lowercased() != "dead",
                  let token = trimmed(entry["access_token"]) else { continue }
            candidates.append(token)
            if (entry["last_error_reset_at"] as? Double ?? 0) <= now.timeIntervalSince1970 {
                eligible.append((entry["priority"] as? Int ?? 0, index, token))
            }
        }
        let identities = Set(candidates.compactMap { identity($0).stable })
        guard !candidates.isEmpty else { return Account(profile: profile, fingerprint: nil, token: nil, accountID: nil, failure: .signInRequired) }
        guard candidates.allSatisfy({ identity($0).stable != nil }), identities.count == 1,
              let stable = identities.first else {
            return Account(profile: profile, fingerprint: nil, token: nil, accountID: nil, failure: .ambiguousAccount)
        }
        let token = singleton ?? eligible.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }.first?.2
        return Account(profile: profile, fingerprint: AccountFingerprintRules.fingerprint(forStableIdentity: stable),
                       token: token, accountID: token.flatMap { identity($0).accountID }, failure: nil)
    }

    private func trimmed(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func identity(_ token: String) -> (stable: String?, accountID: String?, subject: String?) {
        guard let data = AccountFingerprintRules.decodeJWTPayload(token),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, nil, nil) }
        let auth = claims["https://api.openai.com/auth"] as? [String: Any]
        let accountID = trimmed(auth?["chatgpt_account_id"])
        let subject = trimmed(claims["sub"])
        return (AccountFingerprintRules.codexStableIdentity(chatGPTAccountID: accountID, subject: subject), accountID, subject)
    }
}
