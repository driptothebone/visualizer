import Foundation

public struct DeepSeekBalanceObservation: Sendable, Equatable {
    public struct CurrencyBalance: Sendable, Equatable {
        public let currency: String
        public let total: Decimal
        public let granted: Decimal
        public let toppedUp: Decimal

        public init(currency: String, total: Decimal, granted: Decimal, toppedUp: Decimal) {
            self.currency = currency
            self.total = total
            self.granted = granted
            self.toppedUp = toppedUp
        }
    }

    public let isAvailable: Bool
    public let balances: [CurrencyBalance]
    public let observedAt: Date

    public init(isAvailable: Bool, balances: [CurrencyBalance], observedAt: Date) {
        self.isAvailable = isAvailable
        self.balances = balances
        self.observedAt = observedAt
    }
}

public enum DeepSeekBalanceParseError: Error, Sendable, Equatable {
    case malformedResponse
    case invalidCurrency
    case invalidAmount(field: String)
}

public enum DeepSeekBalanceParser {
    private struct WireResponse: Decodable {
        struct WireBalance: Decodable {
            let currency: String
            let totalBalance: String
            let grantedBalance: String
            let toppedUpBalance: String

            enum CodingKeys: String, CodingKey {
                case currency
                case totalBalance = "total_balance"
                case grantedBalance = "granted_balance"
                case toppedUpBalance = "topped_up_balance"
            }
        }

        let isAvailable: Bool
        let balanceInfos: [WireBalance]

        enum CodingKeys: String, CodingKey {
            case isAvailable = "is_available"
            case balanceInfos = "balance_infos"
        }
    }

    public static func parse(_ data: Data, observedAt: Date) throws -> DeepSeekBalanceObservation {
        let wire: WireResponse
        do {
            wire = try JSONDecoder().decode(WireResponse.self, from: data)
        } catch {
            throw DeepSeekBalanceParseError.malformedResponse
        }

        let balances = try wire.balanceInfos.map { row -> DeepSeekBalanceObservation.CurrencyBalance in
            let currency = row.currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard currency.range(of: "^[A-Z]{3,8}$", options: .regularExpression) != nil else {
                throw DeepSeekBalanceParseError.invalidCurrency
            }
            return try DeepSeekBalanceObservation.CurrencyBalance(
                currency: currency,
                total: amount(row.totalBalance, field: "total_balance"),
                granted: amount(row.grantedBalance, field: "granted_balance"),
                toppedUp: amount(row.toppedUpBalance, field: "topped_up_balance")
            )
        }

        return DeepSeekBalanceObservation(
            isAvailable: wire.isAvailable,
            balances: balances,
            observedAt: observedAt
        )
    }

    private static func amount(_ raw: String, field: String) throws -> Decimal {
        guard raw.range(of: "^(0|[1-9][0-9]*)(\\.[0-9]+)?$", options: .regularExpression) != nil,
              let value = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")),
              value >= 0 else {
            throw DeepSeekBalanceParseError.invalidAmount(field: field)
        }
        return value
    }
}

/// When the dashboard may read the DeepSeek wallet on its own. Pure so the
/// regression runner can lock the cadence without a Keychain or a network.
public enum DeepSeekBalanceRefreshRules {
    /// A prepaid wallet moves slowly: at most one automatic read per 15
    /// minutes, measured from the last ATTEMPT (success or failure), so a
    /// revoked or mistyped key is retried on this cadence rather than on
    /// every dashboard tick.
    public static let staleAfter: TimeInterval = 15 * 60

    public static func shouldRefreshAutomatically(
        credentialStored: Bool,
        isRefreshing: Bool,
        lastAttemptAt: Date?,
        now: Date
    ) -> Bool {
        guard credentialStored, !isRefreshing else { return false }
        guard let lastAttemptAt else { return true }
        // A clock that moved backwards must not stall reads forever.
        let elapsed = now.timeIntervalSince(lastAttemptAt)
        return elapsed >= staleAfter || elapsed < 0
    }
}
