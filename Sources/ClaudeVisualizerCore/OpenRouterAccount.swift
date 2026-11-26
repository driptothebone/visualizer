import Foundation

// F-124 (s129) — OpenRouter account balance and per-key spend.
//
// Two reads, both documented at https://openrouter.ai/docs (re-verified
// 2026-09-25):
//   GET https://openrouter.ai/api/v1/key      (the key itself)
//     → data.usage / usage_daily / usage_weekly / usage_monthly (USD; the
//       current UTC day, UTC Monday-Sunday week and UTC month), data.limit /
//       limit_remaining (USD, null when the key has no limit), limit_reset.
//   GET https://openrouter.ai/api/v1/credits  (a MANAGEMENT key only; any
//       other key gets 403)
//     → data.total_credits / data.total_usage (USD). Balance = the difference.
//
// `data.label` on the key endpoint is a masked copy of the key itself
// ("sk-or-v1-au7...890"), so it is deliberately never decoded.

/// One key's spend, as OpenRouter reports it for the key itself.
public struct OpenRouterKeyUsage: Sendable, Equatable {
    public let usageTotal: Decimal
    public let usageDaily: Decimal
    public let usageWeekly: Decimal
    public let usageMonthly: Decimal
    /// The key's own spending limit in USD, nil when it has none.
    public let limit: Decimal?
    /// What is left of that limit in USD, nil when the key has no limit.
    public let limitRemaining: Decimal?
    /// "daily" / "weekly" / "monthly" when the limit resets, else nil.
    public let limitReset: String?
    public let observedAt: Date

    public init(
        usageTotal: Decimal,
        usageDaily: Decimal,
        usageWeekly: Decimal,
        usageMonthly: Decimal,
        limit: Decimal?,
        limitRemaining: Decimal?,
        limitReset: String?,
        observedAt: Date
    ) {
        self.usageTotal = usageTotal
        self.usageDaily = usageDaily
        self.usageWeekly = usageWeekly
        self.usageMonthly = usageMonthly
        self.limit = limit
        self.limitRemaining = limitRemaining
        self.limitReset = limitReset
        self.observedAt = observedAt
    }
}

/// The account's prepaid balance. From this Mac's own read it carries the
/// two totals it was computed from; adopted from the other Mac it carries
/// only the balance that Mac exported.
public struct OpenRouterCreditsObservation: Sendable, Equatable {
    /// USD. May be slightly negative: OpenRouter lets usage run a little past
    /// the credits before it stops a key.
    public let balance: Decimal
    public let totalCredits: Decimal?
    public let totalUsage: Decimal?
    public let observedAt: Date

    public init(balance: Decimal, totalCredits: Decimal?, totalUsage: Decimal?, observedAt: Date) {
        self.balance = balance
        self.totalCredits = totalCredits
        self.totalUsage = totalUsage
        self.observedAt = observedAt
    }

    /// Balance = credits bought − credits used.
    public init(totalCredits: Decimal, totalUsage: Decimal, observedAt: Date) {
        self.init(
            balance: totalCredits - totalUsage,
            totalCredits: totalCredits,
            totalUsage: totalUsage,
            observedAt: observedAt
        )
    }
}

public enum OpenRouterAccountParseError: Error, Sendable, Equatable {
    case malformedResponse
    case invalidAmount(field: String)
}

public enum OpenRouterAccountParser {
    /// Amounts beyond this are not a real OpenRouter account; refusing them
    /// keeps a garbled payload from rendering as a plausible number.
    static let maxAmount: Decimal = 100_000_000

    private struct KeyEnvelope: Decodable {
        struct Data: Decodable {
            let usage: Decimal
            let usageDaily: Decimal
            let usageWeekly: Decimal
            let usageMonthly: Decimal
            let limit: Decimal?
            let limitRemaining: Decimal?
            let limitReset: String?

            enum CodingKeys: String, CodingKey {
                case usage
                case usageDaily = "usage_daily"
                case usageWeekly = "usage_weekly"
                case usageMonthly = "usage_monthly"
                case limit
                case limitRemaining = "limit_remaining"
                case limitReset = "limit_reset"
            }
        }
        let data: Data
    }

    private struct CreditsEnvelope: Decodable {
        struct Data: Decodable {
            let totalCredits: Decimal
            let totalUsage: Decimal

            enum CodingKeys: String, CodingKey {
                case totalCredits = "total_credits"
                case totalUsage = "total_usage"
            }
        }
        let data: Data
    }

    public static func parseKey(_ data: Data, observedAt: Date) throws -> OpenRouterKeyUsage {
        let wire: KeyEnvelope.Data
        do {
            wire = try JSONDecoder().decode(KeyEnvelope.self, from: data).data
        } catch {
            throw OpenRouterAccountParseError.malformedResponse
        }
        return OpenRouterKeyUsage(
            usageTotal: try spend(wire.usage, field: "usage"),
            usageDaily: try spend(wire.usageDaily, field: "usage_daily"),
            usageWeekly: try spend(wire.usageWeekly, field: "usage_weekly"),
            usageMonthly: try spend(wire.usageMonthly, field: "usage_monthly"),
            limit: try wire.limit.map { try spend($0, field: "limit") },
            limitRemaining: try wire.limitRemaining.map { try signed($0, field: "limit_remaining") },
            limitReset: resetLabel(wire.limitReset),
            observedAt: observedAt
        )
    }

    public static func parseCredits(_ data: Data, observedAt: Date) throws -> OpenRouterCreditsObservation {
        let wire: CreditsEnvelope.Data
        do {
            wire = try JSONDecoder().decode(CreditsEnvelope.self, from: data).data
        } catch {
            throw OpenRouterAccountParseError.malformedResponse
        }
        return OpenRouterCreditsObservation(
            totalCredits: try spend(wire.totalCredits, field: "total_credits"),
            totalUsage: try spend(wire.totalUsage, field: "total_usage"),
            observedAt: observedAt
        )
    }

    /// A non-negative, finite, sane USD amount.
    private static func spend(_ value: Decimal, field: String) throws -> Decimal {
        guard !value.isNaN, value >= 0, value <= maxAmount else {
            throw OpenRouterAccountParseError.invalidAmount(field: field)
        }
        return value
    }

    /// `limit_remaining` can dip below zero when a key overspends slightly.
    private static func signed(_ value: Decimal, field: String) throws -> Decimal {
        guard !value.isNaN, value >= -maxAmount, value <= maxAmount else {
            throw OpenRouterAccountParseError.invalidAmount(field: field)
        }
        return value
    }

    /// Only a short lowercase word is shown; anything else is dropped.
    private static func resetLabel(_ raw: String?) -> String? {
        guard let raw, (1...16).contains(raw.count),
              raw.allSatisfy({ $0.isASCII && $0.isLowercase }) else { return nil }
        return raw
    }
}

/// When the dashboard may read OpenRouter on its own: the same cadence and
/// attempt throttle as the DeepSeek wallet (at most one automatic read per
/// 15 minutes, measured from the last ATTEMPT, so a revoked key is retried on
/// that cadence rather than on every dashboard tick). Applied separately to
/// the balance read and to the per-key spend reads.
public enum OpenRouterRefreshRules {
    public static let staleAfter: TimeInterval = DeepSeekBalanceRefreshRules.staleAfter

    public static func shouldRefreshAutomatically(
        credentialStored: Bool,
        isRefreshing: Bool,
        lastAttemptAt: Date?,
        now: Date
    ) -> Bool {
        DeepSeekBalanceRefreshRules.shouldRefreshAutomatically(
            credentialStored: credentialStored,
            isRefreshing: isRefreshing,
            lastAttemptAt: lastAttemptAt,
            now: now
        )
    }
}

/// Where the Hermes profiles' OpenRouter keys come from (s129, F-124): Hermes
/// loads `OPENROUTER_API_KEY` from each profile's `.env`
/// (`~/.hermes/profiles/<name>/.env`, the `default` profile's at
/// `~/.hermes/.env`); its `auth.json` credential pool records only
/// `source: env:OPENROUTER_API_KEY`, never the key. The app reads that one
/// line READ-ONLY, holds the value only for the request it authorizes, and
/// never stores, logs or exports it.
public enum HermesOpenRouterKeys {
    public static let variableName = "OPENROUTER_API_KEY"
    /// A `.env` bigger than this is not a Hermes profile's; skip it.
    public static let maxEnvFileBytes = 1 << 20

    /// The last assignment of `name` in dotenv text (a later line overrides an
    /// earlier one, as in python-dotenv). Handles `export NAME=…`, single and
    /// double quotes, and an unquoted value's trailing ` # comment`. Returns
    /// nil for a missing, empty or implausible value.
    public static func envValue(named name: String, in text: String) -> String? {
        var found: String?
        for rawLine in text.split(whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") {
                line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
            }
            guard let equals = line.firstIndex(of: "=") else { continue }
            guard line[..<equals].trimmingCharacters(in: .whitespaces) == name else { continue }
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if let quote = value.first, quote == "\"" || quote == "'" {
                let body = value.dropFirst()
                guard let close = body.firstIndex(of: quote) else { found = nil; continue }
                value = String(body[..<close])
            } else if let comment = value.range(of: " #") {
                value = value[..<comment.lowerBound].trimmingCharacters(in: .whitespaces)
            }
            found = isPlausibleKey(value) ? value : nil
        }
        return found
    }

    /// Printable ASCII with no whitespace, of a length a real key has. The
    /// value only ever goes into one `Authorization` header.
    public static func isPlausibleKey(_ value: String) -> Bool {
        (8...512).contains(value.count)
            && value.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }

    /// One entry per distinct key: two profiles sharing a key are read once
    /// and shown as one line ("C001, P01"). Profiles sorted, groups ordered by
    /// their first profile.
    public static func groupedByKey(_ keys: [(profile: String, key: String)]) -> [(profiles: [String], key: String)] {
        var byKey: [String: [String]] = [:]
        for entry in keys {
            byKey[entry.key, default: []].append(entry.profile)
        }
        return byKey
            .map { (profiles: Array(Set($0.value)).sorted(), key: $0.key) }
            .sorted { $0.profiles.first ?? "" < $1.profiles.first ?? "" }
    }

    /// "p01" → "P01", "local-worker" → "Local-worker".
    public static func displayName(forProfile profile: String) -> String {
        guard let first = profile.first else { return profile }
        return first.uppercased() + profile.dropFirst()
    }
}
