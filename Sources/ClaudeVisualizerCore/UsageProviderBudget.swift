import Foundation

// MARK: - API provider budgets (owner-approved accounting slice)

/// One provider's monthly USD budget.
///
/// A budget is scoped to a NORMALIZED METERED-API PROVIDER ROUTE and to nothing
/// else: never a model family, never subscription capacity, never
/// `subscriptionAPIEquivalent` money, never a fixed subscription fee and never
/// the `sourceReportedUnknown` bucket. Actual API spend (`MoneyKind.actualAPI`
/// on `.meteredAPI` facts) drives the budget's primary progress; estimated API
/// spend is a separate, clearly labelled secondary amount and is never silently
/// added to actual.
public struct UsageProviderBudget: Sendable, Equatable, Codable {
    /// The budget schema. A file written by a newer schema is refused, not
    /// half-understood.
    public static let schemaVersion = 1
    /// Hard bounds. A file that exceeds a bound is refused unread rather than
    /// normalized, so a hand-edited or hostile settings file can never make the
    /// budget set unbounded.
    public static let maximumRouteIDLength = 200
    public static let maximumBudgets = 64
    public static let maximumMonthlyMicroUSD: Int64 = 1_000_000_000_000 // $1,000,000.00
    public static let maximumStateBytes = 64 * 1024

    /// The normalized metered-API provider route this budget is keyed by
    /// (for example `nous-portal`). Never a model family.
    public let providerRouteID: String
    /// Non-negative monthly USD limit in fixed-point micro-USD.
    public let monthlyLimitMicroUSD: Int64

    public init(providerRouteID: String, monthlyLimitMicroUSD: Int64) throws {
        let normalized = try Self.normalizeRouteID(providerRouteID)
        guard normalized.isEmpty == false else {
            throw UsageProviderBudgetError.blankRouteID
        }
        guard monthlyLimitMicroUSD >= 0 else {
            throw UsageProviderBudgetError.negativeBudget
        }
        guard monthlyLimitMicroUSD <= Self.maximumMonthlyMicroUSD else {
            throw UsageProviderBudgetError.budgetOverBound
        }
        self.providerRouteID = normalized
        self.monthlyLimitMicroUSD = monthlyLimitMicroUSD
    }

    /// Route normalization: trimmed, case-folded, and bounded to the same
    /// identifier shape the ledger itself accepts. Normalization is the KEY
    /// contract: the budget is keyed by the normalized provider route, so the
    /// same provider spelled differently in the ledger still matches one budget.
    static func normalizeRouteID(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw UsageProviderBudgetError.blankRouteID }
        guard trimmed.count <= maximumRouteIDLength else {
            throw UsageProviderBudgetError.routeIDOverBound
        }
        guard !trimmed.contains(where: { $0.isNewline || $0 == "\0" }) else {
            throw UsageProviderBudgetError.malformedRouteID
        }
        return trimmed.lowercased()
    }

    // MARK: Coding

    private enum CodingKeys: String, CodingKey {
        case providerRouteID, monthlyLimitMicroUSD
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let route = try container.decode(String.self, forKey: .providerRouteID)
        let limit = try container.decode(Int64.self, forKey: .monthlyLimitMicroUSD)
        // Decode goes through the same validation as init: a stored budget is
        // re-validated, never trusted because it is on disk.
        try self.init(providerRouteID: route, monthlyLimitMicroUSD: limit)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(providerRouteID, forKey: .providerRouteID)
        try container.encode(monthlyLimitMicroUSD, forKey: .monthlyLimitMicroUSD)
    }
}

public enum UsageProviderBudgetError: Error, Equatable, Sendable, CustomStringConvertible {
    case blankRouteID
    case routeIDOverBound
    case malformedRouteID
    case negativeBudget
    case budgetOverBound
    case duplicateRouteID(String)
    case tooManyBudgets(Int)
    case unsupportedSchema(Int)
    case stateOverBound
    case stateUnreadable

    public var description: String {
        switch self {
        case .blankRouteID: return "a provider budget needs a provider route"
        case .routeIDOverBound: return "the provider route is longer than the ledger's identifier bound"
        case .malformedRouteID: return "the provider route carries control characters"
        case .negativeBudget: return "a monthly budget cannot be negative"
        case .budgetOverBound: return "the monthly budget exceeds the fixed-point bound"
        case .duplicateRouteID(let route): return "two budgets name the same provider route '\(route)'"
        case .tooManyBudgets(let count): return "too many provider budgets (\(count))"
        case .unsupportedSchema(let version): return "budget settings schema \(version) is not supported"
        case .stateOverBound: return "the budget settings file exceeds its byte bound"
        case .stateUnreadable: return "the budget settings file is unreadable"
        }
    }
}

// MARK: - Settings file

/// The durable budget set. Defaults EMPTY and OFF: a build that never opened
/// Settings has no budget file, and an empty file budgets nothing.
///
/// Core never resolves a home directory: the store receives an injected URL, so
/// every test runs against a temp path and nothing in the suite can touch real
/// state. The app layer owns the live path (the same mirror-image split
public struct UsageProviderBudgetSettings: Sendable, Equatable, Codable {
    public var schemaVersion: Int
    /// One budget per normalized provider route, at most.
    public var budgets: [UsageProviderBudget]

    public init(schemaVersion: Int = UsageProviderBudget.schemaVersion, budgets: [UsageProviderBudget] = []) throws {
        guard schemaVersion == UsageProviderBudget.schemaVersion else {
            throw UsageProviderBudgetError.unsupportedSchema(schemaVersion)
        }
        var seen: Set<String> = []
        for budget in budgets {
            guard seen.insert(budget.providerRouteID).inserted else {
                throw UsageProviderBudgetError.duplicateRouteID(budget.providerRouteID)
            }
        }
        guard budgets.count <= UsageProviderBudget.maximumBudgets else {
            throw UsageProviderBudgetError.tooManyBudgets(budgets.count)
        }
        self.schemaVersion = schemaVersion
        self.budgets = budgets.sorted { $0.providerRouteID < $1.providerRouteID }
    }

    /// Replaces (or removes, with `nil`) the budget for one route and returns
    /// the new settings. The route is normalized through the same rule the
    /// budget itself uses, so a caller cannot create a near-duplicate that
    /// differs only by case or whitespace.
    public func replacing(providerRouteID rawRoute: String, monthlyLimitMicroUSD: Int64?) throws -> UsageProviderBudgetSettings {
        let route = try UsageProviderBudget.normalizeRouteID(rawRoute)
        var next = budgets.filter { $0.providerRouteID != route }
        if let monthlyLimitMicroUSD {
            next.append(try UsageProviderBudget(providerRouteID: route, monthlyLimitMicroUSD: monthlyLimitMicroUSD))
        }
        return try UsageProviderBudgetSettings(budgets: next)
    }

    /// The budget keyed by a provider route, normalized on lookup.
    public func budget(forProviderRoute rawRoute: String) -> UsageProviderBudget? {
        guard let route = try? UsageProviderBudget.normalizeRouteID(rawRoute) else { return nil }
        return budgets.first { $0.providerRouteID == route }
    }

    // MARK: Coding / bounds

    /// Decoding goes through the same validation as init: a stored settings
    /// document is re-validated, never trusted because it is on disk. A file
    /// written by a NEWER schema is refused as a typed unsupportedSchema — never
    /// half-understood and never silently accepted.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        let decodedBudgets = try container.decode([UsageProviderBudget].self, forKey: .budgets)
        try self.init(schemaVersion: version, budgets: decodedBudgets)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> UsageProviderBudgetSettings {
        guard data.count <= UsageProviderBudget.maximumStateBytes else {
            throw UsageProviderBudgetError.stateOverBound
        }
        do {
            return try JSONDecoder().decode(UsageProviderBudgetSettings.self, from: data)
        } catch let error as UsageProviderBudgetError {
            throw error
        } catch let error as DecodingError {
            // A schema-1 file that cannot re-validate through init surfaces the
            // typed reason it was refused; anything else is unreadable.
            if case let .dataCorrupted(context) = error,
               context.debugDescription.contains("schema") {
                throw UsageProviderBudgetError.unsupportedSchema(0)
            }
            throw UsageProviderBudgetError.stateUnreadable
        } catch {
            throw UsageProviderBudgetError.stateUnreadable
        }
    }
}

public enum UsageProviderBudgetStore {
    public static let fileName = "api-provider-budgets.json"

    /// Absent is its own outcome, distinct from "empty": a build that never
    /// wrote the file states that rather than pretending a zeroed file exists.
    public enum LoadOutcome: Sendable, Equatable {
        case absent
        case loaded(UsageProviderBudgetSettings)
        case unreadable(reason: String)

        public var settings: UsageProviderBudgetSettings? {
            if case let .loaded(settings) = self { return settings }
            return nil
        }
    }

    public static func load(from url: URL) -> UsageProviderBudgetStore.LoadOutcome {
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        guard let data = try? Data(contentsOf: url) else {
            return .unreadable(reason: "budget_state_unreadable")
        }
        do {
            return .loaded(try UsageProviderBudgetSettings.decode(data))
        } catch let error as UsageProviderBudgetError {
            switch error {
            case .unsupportedSchema(let version):
                return .unreadable(reason: "budget_state_schema_\(version)")
            case .stateOverBound:
                return .unreadable(reason: "budget_state_over_bound")
            default:
                return .unreadable(reason: "budget_state_invalid")
            }
        } catch {
            return .unreadable(reason: "budget_state_unreadable")
        }
    }

    /// Writes the budgets privately and atomically through
    /// `SecureAtomicFileWriter` (parent 0700, file 0600, same-directory
    /// temporary file), so an interrupted write never leaves a half-written or
    /// world-readable settings file behind.
    public static func write(_ settings: UsageProviderBudgetSettings, to url: URL) throws {
        try SecureAtomicFileWriter.ensurePrivateDirectory(at: url.deletingLastPathComponent())
        try SecureAtomicFileWriter.write(try settings.encoded(), to: url)
    }
}

public struct UsageProviderBudgetSaveReceipt: Sendable, Equatable {
    public enum Action: String, Sendable {
        case saved
        case removed
    }

    public let action: Action
    public let providerRouteID: String
    public let monthlyLimitMicroUSD: Int64?
    public let savedAt: Date
    public let verifiedReadBack: Bool

    public init(
        action: Action,
        providerRouteID: String,
        monthlyLimitMicroUSD: Int64?,
        savedAt: Date,
        verifiedReadBack: Bool
    ) {
        self.action = action
        self.providerRouteID = providerRouteID
        self.monthlyLimitMicroUSD = monthlyLimitMicroUSD
        self.savedAt = savedAt
        self.verifiedReadBack = verifiedReadBack
    }
}

// MARK: - Evaluation

/// One budget's evaluated progress for one accounting month. The two amounts
/// are structurally separate FOREVER: `actualMicroUSD` drives the progress
/// fraction and is money the source recorded as billed; `estimatedMicroUSD` is
/// a priced estimate and is rendered only as its own labelled secondary amount.
public struct UsageProviderBudgetProgress: Sendable, Equatable {
    public let providerRouteID: String
    public let monthlyLimitMicroUSD: Int64
    /// Actual API spend attributed to this provider route in the month.
    public let actualMicroUSD: Int64
    /// Estimated API spend for the same route — a SEPARATE amount, never added
    /// into `actualMicroUSD` by any surface.
    public let estimatedMicroUSD: Int64

    public init(
        providerRouteID: String,
        monthlyLimitMicroUSD: Int64,
        actualMicroUSD: Int64,
        estimatedMicroUSD: Int64
    ) {
        self.providerRouteID = providerRouteID
        self.monthlyLimitMicroUSD = monthlyLimitMicroUSD
        self.actualMicroUSD = actualMicroUSD
        self.estimatedMicroUSD = estimatedMicroUSD
    }

    /// Primary progress: actual spend against the limit, in whole percent
    /// (0…100+). Actual is the ONLY amount that drives this.
    public var actualUsedPercent: Int {
        guard monthlyLimitMicroUSD > 0 else { return 0 }
        return Int((actualMicroUSD * 100 + monthlyLimitMicroUSD / 2) / monthlyLimitMicroUSD)
    }

    /// Secondary progress for the labelled estimate, computed independently.
    public var estimatedUsedPercent: Int {
        guard monthlyLimitMicroUSD > 0 else { return 0 }
        return Int((estimatedMicroUSD * 100 + monthlyLimitMicroUSD / 2) / monthlyLimitMicroUSD)
    }

    /// Actual spend still inside the budget. Zero when actual has met or passed
    /// the limit; never negative, so a surface can never print an invented
    /// credit.
    public var actualRemainingMicroUSD: Int64 {
        max(0, monthlyLimitMicroUSD - actualMicroUSD)
    }

    /// True when the budget exists but actual spend has not reached it. A zero
    /// limit is never "under": a $0 budget is met by definition.
    public var isUnderBudget: Bool {
        actualMicroUSD < monthlyLimitMicroUSD
    }
}

/// The pure evaluator. It takes an already-fetched, already-scoped money total
/// per provider route and the month key, and produces one progress row per
/// budget. It performs no I/O and opens no ledger — the caller (a Core seam
/// test or the app) supplies the totals, which keeps the money semantics in the
/// query layer where the billing classes live.
public enum UsageProviderBudgetEvaluator {
    /// Evaluates one budget against one route's month totals.
    public static func progress(
        budget: UsageProviderBudget,
        actualMicroUSD: Int64,
        estimatedMicroUSD: Int64
    ) -> UsageProviderBudgetProgress {
        UsageProviderBudgetProgress(
            providerRouteID: budget.providerRouteID,
            monthlyLimitMicroUSD: budget.monthlyLimitMicroUSD,
            actualMicroUSD: max(0, actualMicroUSD),
            estimatedMicroUSD: max(0, estimatedMicroUSD)
        )
    }

    /// The accounting-zone accounting month containing an instant.
    public static func monthKey(for date: Date) -> String {
        AccountingCalendar.monthKey(for: date)
    }
}
