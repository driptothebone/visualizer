import Foundation
import ClaudeVisualizerCore

/// Read-only reader for the local provider logins, producing the non-secret
/// account fingerprints that gate cross-machine quota reconciliation.
///
/// Nothing here writes, refreshes, or transmits a credential: the files are
/// opened read-only, only the account identity is taken out, and only its
/// truncated digest ever leaves the process (see `AccountFingerprintRules`).
///
/// Both files are rewritten by their CLIs constantly while the account inside
/// them rarely changes, so each read is cached behind a modification-date
/// check AND a re-read interval. `~/.claude.json` in particular is a ~200 KB
/// file the CLI touches every few seconds; re-parsing it on every 3-second scan
/// would be pure waste.
///
/// Each lane also keeps an `AccountSwitchRules.Record` (issue #4): when the
/// login changes to a different account, limit readings taken before the
/// change stop counting, so the previous subscription's windows can never be
/// shown or exported as the new one's.
actor AccountIdentityService {
    private struct CacheEntry {
        let fingerprint: String?
        let modifiedAt: Date?
        let readAt: Date
    }

    /// The account behind a login changes only when the owner signs in to
    /// another one. Re-reading once a minute bounds how long readings of a
    /// just-switched account are attributed to the previous one (issue #4: it
    /// was ten minutes) at the cost of one small JSON parse a minute.
    private static let rereadInterval: TimeInterval = 60
    static let claudeSwitchDefaultsKey = "accountSwitch.claude"
    static let codexSwitchDefaultsKey = "accountSwitch.codex"
    /// Neither identity file is large; a bigger one is not something to parse.
    private static let maximumFileBytes = 8 * 1024 * 1024

    private let fileManager: FileManager
    private let claudeConfigURL: URL
    private let codexAuthURL: URL
    private let defaults: UserDefaults
    private var claudeCache: CacheEntry?
    private var codexCache: CacheEntry?
    private var claudeSwitch: AccountSwitchRules.Record?
    private var codexSwitch: AccountSwitchRules.Record?

    init(
        fileManager: FileManager = .default,
        claudeConfigURL: URL = SourceRegistry.current.primary(.claude).claudeIdentityURL!,
        codexAuthURL: URL = SourceRegistry.current.primary(.codex).root.appendingPathComponent("auth.json"),
        defaults: UserDefaults = .standard
    ) {
        self.fileManager = fileManager
        self.claudeConfigURL = claudeConfigURL
        self.codexAuthURL = codexAuthURL
        self.defaults = defaults
        self.claudeSwitch = Self.loadSwitch(defaults, key: Self.claudeSwitchDefaultsKey)
        self.codexSwitch = Self.loadSwitch(defaults, key: Self.codexSwitchDefaultsKey)
    }

    /// Claude limit readings observed before this date belong to an account
    /// this Mac was signed in to earlier; nil when no switch was ever seen.
    /// Current as of the last `claudeAccountFingerprint` call.
    var claudeReadingsCountFrom: Date? { claudeSwitch?.readingsCountFrom }
    /// The same cut-off for Codex rollout readings (the local CLI login).
    var codexReadingsCountFrom: Date? { codexSwitch?.readingsCountFrom }

    /// Digest of the Anthropic account this Mac is signed in to.
    func claudeAccountFingerprint(now: Date = Date()) -> String? {
        let fingerprint = resolve(url: claudeConfigURL, cache: &claudeCache, now: now) { json in
            let account = json["oauthAccount"] as? [String: Any]
            return AccountFingerprintRules.fingerprint(
                forStableIdentity: account?["accountUuid"] as? String
            )
        }
        recordSwitch(&claudeSwitch, fingerprint: fingerprint, now: now, key: Self.claudeSwitchDefaultsKey)
        return fingerprint
    }

    /// Digest of the ChatGPT account the Codex CLI is signed in to.
    ///
    /// Codex rollouts — the source of the CLI-derived weekly quota — are written
    /// by this CLI under this login, so this is the account that quota belongs
    /// to. Deriving it here is what lets a machine reading quota from rollouts
    /// reconcile with a machine reading it from Hermes' account probe: both
    /// digest the same ChatGPT account id and therefore agree.
    func codexAccountFingerprint(now: Date = Date()) -> String? {
        let fingerprint = resolve(url: codexAuthURL, cache: &codexCache, now: now) { json in
            let tokens = json["tokens"] as? [String: Any]
            guard let payload = AccountFingerprintRules.decodeJWTPayload(
                tokens?["id_token"] as? String
            ),
                let claims = try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
            else { return nil }
            let auth = claims["https://api.openai.com/auth"] as? [String: Any]
            return AccountFingerprintRules.fingerprint(
                forStableIdentity: AccountFingerprintRules.codexStableIdentity(
                    chatGPTAccountID: auth?["chatgpt_account_id"] as? String,
                    subject: claims["sub"] as? String
                )
            )
        }
        recordSwitch(&codexSwitch, fingerprint: fingerprint, now: now, key: Self.codexSwitchDefaultsKey)
        return fingerprint
    }

    /// Digest of the account the OFFICIAL app-server reports.
    ///
    /// The official `account/rateLimits/read` carries a documented, stable,
    /// non-secret `accountId`. Digesting it with the same rule used for the CLI
    /// login artifact is what makes the official lane and the accepted local
    /// lane comparable: one account yields one digest on both paths (verified in
    /// the Plan 5 Step 0 receipt). No file is read here and no credential is
    /// involved — the raw id is not retained by the caller either.
    nonisolated static func codexAppServerAccountFingerprint(accountID: String?) -> String? {
        AccountFingerprintRules.fingerprint(forStableIdentity: accountID)
    }

    private func recordSwitch(
        _ record: inout AccountSwitchRules.Record?,
        fingerprint: String?,
        now: Date,
        key: String
    ) {
        let next = AccountSwitchRules.advance(record, fingerprint: fingerprint, now: now)
        guard next != record else { return }
        record = next
        if let next, let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: key)
        }
    }

    private static func loadSwitch(_ defaults: UserDefaults, key: String) -> AccountSwitchRules.Record? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(AccountSwitchRules.Record.self, from: $0) }
    }

    private func resolve(
        url: URL,
        cache: inout CacheEntry?,
        now: Date,
        extract: ([String: Any]) -> String?
    ) -> String? {
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        let modifiedAt = attributes?[.modificationDate] as? Date
        if let cache,
           cache.modifiedAt == modifiedAt || now.timeIntervalSince(cache.readAt) < Self.rereadInterval {
            return cache.fingerprint
        }

        var fingerprint: String?
        if let size = attributes?[.size] as? Int,
           size > 0,
           size <= Self.maximumFileBytes,
           let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            fingerprint = extract(json)
        }
        cache = CacheEntry(fingerprint: fingerprint, modifiedAt: modifiedAt, readAt: now)
        return fingerprint
    }
}
