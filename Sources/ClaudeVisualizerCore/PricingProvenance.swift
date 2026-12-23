#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// One immutable pricing-provenance row: the exact integer rate for one registry
/// entry/matcher pair, plus the provenance needed to audit where the rate came
/// from.
///
/// Rates are integer micro-USD per million tokens, taken from the registry's
/// PUBLISHED decimal rates. `Plan 2` never converts a `Double` rate at runtime:
/// the table below is written as integer literals whose doc comments record the
/// published decimal, and the regression suite proves every literal equals the
/// registry's own value exactly (`Int64((rate * 1_000_000).rounded())`).
public struct UsageLedgerPricingRow: Equatable, Sendable {
    /// Registry content digest this row belongs to. NOT part of any digest
    /// input: it is stamped onto the row after the digest is computed.
    public var registryVersion: String
    /// Registry provider raw value: "claude" or "openAI".
    public let provider: String
    public let entryID: String
    public let entryOrdinal: Int
    public let matcherOrdinal: Int
    public let modelMatcher: String
    public let inputRate: MicroUSDRatePerMillionTokens
    public let outputRate: MicroUSDRatePerMillionTokens
    public let cacheReadRate: MicroUSDRatePerMillionTokens?
    public let cacheWriteRate: MicroUSDRatePerMillionTokens?
    public let reasoningRate: MicroUSDRatePerMillionTokens?
    public let longContextThresholdTokens: Int64?
    /// Long-context multipliers are stored as exact micro units (1.0 == 1_000_000)
    /// rather than doubles, for the same reason the rates are integers.
    public let longContextInputMultiplierMicroUnits: Int64?
    public let longContextOutputMultiplierMicroUnits: Int64?
    /// Only ever the registry's own verified per-entry limit, never a Plan 2
    /// constant and never a heuristic guess.
    public let contextWindowLimitTokens: Int64?
    public let sourceURL: String
    public let verifiedDate: String
    /// A dated row's window (#6). Each value is the UTC midnight of an
    /// accounting-calendar DAY KEY, not an instant: the row applies from the
    /// `effectiveFromMs` day and stops on the `effectiveUntilMs` day
    /// (exclusive). Usage is matched by its own day key, so the boundary
    /// follows the ledger's accounting calendar. Nil on undated rows.
    public let effectiveFromMs: Int64?
    public let effectiveUntilMs: Int64?

    /// Identity-specific metadata: historical non-promotional snapshots are
    /// never relabelled merely because they used the same model matcher.
    public var promotion: ModelPricingPromotion? {
        [PricingProvenance.gpt56SolPromotionEntryID, PricingProvenance.daybreakBlueSnapshotEntryID].contains(entryID)
            ? ModelPricingRegistry.gpt56SolPromotion : nil
    }

    /// True for a row that belongs to a dated change (it has a window).
    public var isDated: Bool { effectiveFromMs != nil || effectiveUntilMs != nil }
    /// The window as day keys (`YYYY-MM-DD`); see `effectiveFromMs`.
    public var effectiveFromDay: String? { effectiveFromMs.map(PricingProvenance.dayKey(utcMidnightMs:)) }
    public var effectiveUntilDay: String? { effectiveUntilMs.map(PricingProvenance.dayKey(utcMidnightMs:)) }

    /// Whether this row prices usage on `date`. Undated rows price every day.
    /// A dated row prices `.current` only when it has no end (the latest
    /// published rate), and an unknown day never.
    public func applies(on date: UsagePricingDate) -> Bool {
        guard isDated else { return true }
        switch date.resolved {
        case .current:
            return effectiveUntilMs == nil
        case .unknown, .periodKey:
            return false
        case let .days(first, last):
            if let from = effectiveFromDay, first < from { return false }
            if let until = effectiveUntilDay, last >= until { return false }
            return true
        }
    }

    public init(
        registryVersion: String = "",
        provider: String,
        entryID: String,
        entryOrdinal: Int,
        matcherOrdinal: Int,
        modelMatcher: String,
        inputRate: MicroUSDRatePerMillionTokens,
        outputRate: MicroUSDRatePerMillionTokens,
        cacheReadRate: MicroUSDRatePerMillionTokens? = nil,
        cacheWriteRate: MicroUSDRatePerMillionTokens? = nil,
        reasoningRate: MicroUSDRatePerMillionTokens? = nil,
        longContextThresholdTokens: Int64? = nil,
        longContextInputMultiplierMicroUnits: Int64? = nil,
        longContextOutputMultiplierMicroUnits: Int64? = nil,
        contextWindowLimitTokens: Int64? = nil,
        sourceURL: String,
        verifiedDate: String,
        effectiveFromMs: Int64? = nil,
        effectiveUntilMs: Int64? = nil
    ) {
        self.registryVersion = registryVersion
        self.provider = provider
        self.entryID = entryID
        self.entryOrdinal = entryOrdinal
        self.matcherOrdinal = matcherOrdinal
        self.modelMatcher = modelMatcher
        self.inputRate = inputRate
        self.outputRate = outputRate
        self.cacheReadRate = cacheReadRate
        self.cacheWriteRate = cacheWriteRate
        self.reasoningRate = reasoningRate
        self.longContextThresholdTokens = longContextThresholdTokens
        self.longContextInputMultiplierMicroUnits = longContextInputMultiplierMicroUnits
        self.longContextOutputMultiplierMicroUnits = longContextOutputMultiplierMicroUnits
        self.contextWindowLimitTokens = contextWindowLimitTokens
        self.sourceURL = sourceURL
        self.verifiedDate = verifiedDate
        self.effectiveFromMs = effectiveFromMs
        self.effectiveUntilMs = effectiveUntilMs
    }

    /// Test/support seam: a copy with one rate shifted by a micro-USD, so the
    /// content-addressing contract can be probed without mutating the table.
    public func replacing(inputRateMicro: Int64) -> UsageLedgerPricingRow {
        UsageLedgerPricingRow(
            registryVersion: registryVersion,
            provider: provider,
            entryID: entryID,
            entryOrdinal: entryOrdinal,
            matcherOrdinal: matcherOrdinal,
            modelMatcher: modelMatcher,
            inputRate: (try? MicroUSDRatePerMillionTokens(microUSDPerMillionTokens: inputRateMicro)) ?? inputRate,
            outputRate: outputRate,
            cacheReadRate: cacheReadRate,
            cacheWriteRate: cacheWriteRate,
            reasoningRate: reasoningRate,
            longContextThresholdTokens: longContextThresholdTokens,
            longContextInputMultiplierMicroUnits: longContextInputMultiplierMicroUnits,
            longContextOutputMultiplierMicroUnits: longContextOutputMultiplierMicroUnits,
            contextWindowLimitTokens: contextWindowLimitTokens,
            sourceURL: sourceURL,
            verifiedDate: verifiedDate,
            effectiveFromMs: effectiveFromMs,
            effectiveUntilMs: effectiveUntilMs
        )
    }

    public func replacing(sourceURL newValue: String) -> UsageLedgerPricingRow {
        UsageLedgerPricingRow(
            registryVersion: registryVersion,
            provider: provider,
            entryID: entryID,
            entryOrdinal: entryOrdinal,
            matcherOrdinal: matcherOrdinal,
            modelMatcher: modelMatcher,
            inputRate: inputRate,
            outputRate: outputRate,
            cacheReadRate: cacheReadRate,
            cacheWriteRate: cacheWriteRate,
            reasoningRate: reasoningRate,
            longContextThresholdTokens: longContextThresholdTokens,
            longContextInputMultiplierMicroUnits: longContextInputMultiplierMicroUnits,
            longContextOutputMultiplierMicroUnits: longContextOutputMultiplierMicroUnits,
            contextWindowLimitTokens: contextWindowLimitTokens,
            sourceURL: newValue,
            verifiedDate: verifiedDate,
            effectiveFromMs: effectiveFromMs,
            effectiveUntilMs: effectiveUntilMs
        )
    }

    /// Rate-table line: identity, ordering and rates. Excludes provenance text
    /// and the stamped registry version.
    var rateTableLine: String {
        let identity: [String] = [provider, entryID, String(entryOrdinal), String(matcherOrdinal)]
        let rates: [String] = [
            String(inputRate.microUSDPerMillionTokens),
            String(outputRate.microUSDPerMillionTokens),
            cacheReadRate.map { String($0.microUSDPerMillionTokens) } ?? "-",
            cacheWriteRate.map { String($0.microUSDPerMillionTokens) } ?? "-",
            reasoningRate.map { String($0.microUSDPerMillionTokens) } ?? "-",
        ]
        let context: [String] = [
            longContextThresholdTokens.map { String($0) } ?? "-",
            longContextInputMultiplierMicroUnits.map { String($0) } ?? "-",
            longContextOutputMultiplierMicroUnits.map { String($0) } ?? "-",
            contextWindowLimitTokens.map { String($0) } ?? "-",
        ]
        // A window decides which rate prices a day, so it is part of the rate
        // table. Undated rows keep their exact pre-#6 line.
        let window: [String] = isDated
            ? [effectiveFromMs.map(String.init) ?? "-", effectiveUntilMs.map(String.init) ?? "-"] : []
        return (identity + rates + context + window).joined(separator: "|")
    }

    /// Full row line: everything persisted for the row, including provenance.
    var persistedLine: String {
        [
            rateTableLine,
            modelMatcher,
            sourceURL,
            verifiedDate,
            effectiveFromMs.map(String.init) ?? "-",
            effectiveUntilMs.map(String.init) ?? "-",
        ].joined(separator: "|")
    }
}

/// A materialized, content-addressed view of the pricing registry.
public struct UsageLedgerPricingSnapshot: Equatable, Sendable {
    public let snapshotID: String
    public let registryVersion: String
    public let rows: [UsageLedgerPricingRow]
    /// True only for `PricingProvenance.current` itself. A snapshot that merely
    /// shares its ID (a strict or otherwise altered row set) is never memoized
    /// against the build table; it resolves through its own rows.
    private(set) var isBuildCurrentTable = false

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.snapshotID == rhs.snapshotID && lhs.registryVersion == rhs.registryVersion && lhs.rows == rhs.rows
    }

    func markedBuildCurrent() -> Self {
        var copy = self
        copy.isBuildCurrentTable = true
        return copy
    }

    public init(snapshotID: String, registryVersion: String, rows: [UsageLedgerPricingRow]) {
        self.snapshotID = snapshotID
        self.registryVersion = registryVersion
        self.rows = rows
    }

    /// First-match-wins resolution inside one provider lane, mirroring
    /// `ModelPricingRegistry.claudeEntry(forModel:)` / `codexEntry(forModel:)`.
    ///
    /// The registry's fallback is a CATCH-ALL, not a matcher: it is returned
    /// when nothing matches. The snapshot preserves that shape — matcher rows
    /// are exactly the published matchers — and identifies the catch-all by the
    /// `<provider>.fallback` entry id, which the store resolves the same way.
    ///
    /// Without a date this is the latest published rate (`.current`). Pass the
    /// usage's day for anything that prices recorded usage.
    public func entry(provider: String, model: String) -> UsageLedgerPricingRow? {
        entry(provider: provider, model: model, on: .current)
    }

    /// #6: a matcher with dated rows owns its model on EVERY day. The row
    /// whose window holds `date` prices it; when none does (an unknown day,
    /// a week across the change) the model stays unpriced and never falls
    /// through to a broader matcher or the lane's catch-all.
    public func entry(provider: String, model: String, on date: UsagePricingDate) -> UsageLedgerPricingRow? {
        matchedRow(provider: provider, model: model).flatMap { PricingProvenance.dated($0, among: rows, on: date) }
    }

    /// The first matching row (or the catch-all), before any date choice.
    func matchedRow(provider: String, model: String) -> UsageLedgerPricingRow? {
        let normalized = model.lowercased()
        if let matched = rows.first(where: { $0.provider == provider && ModelPricingRegistry.matches(model: normalized, matcher: $0.modelMatcher)
            && ($0.entryID != "zai.glm-4.6" || normalized.split(separator: "/").last == "glm-4.6")
            && ($0.entryID != "xai.grok-4.3" || normalized.split(separator: "/").last == "grok-4.3") }) {
            return matched
        }
        return rows.first { $0.provider == provider && $0.entryID == PricingProvenance.fallbackEntryID(provider: provider) }
    }

    public func entries(provider: String) -> [UsageLedgerPricingRow] {
        rows.filter { $0.provider == provider }
    }

    public func row(entryID: String, matcher: String) -> UsageLedgerPricingRow? {
        rows.first { $0.entryID == entryID && $0.modelMatcher == matcher }
    }
}

/// Which day a price is looked up for (#6). Undated rows ignore it; it only
/// chooses among the rows of a dated change (GPT-5.6 Sol's promotion end).
public enum UsagePricingDate: Hashable, Sendable {
    /// The latest published rate: live readouts that price "now".
    case current
    /// The accounting-calendar days (`YYYY-MM-DD`, inclusive) the usage
    /// covers. A dated row prices it only when its window holds all of them.
    case days(first: String, last: String)
    /// The usage's day cannot be proven: no dated row prices it.
    case unknown
    /// A fact's raw period key (day or week key), parsed only when a dated
    /// row has to be chosen: the SQL read path passes one for every fact,
    /// and almost every model has no dated rows.
    case periodKey(String)

    /// `.periodKey` parsed as `.period(_:)`; every other case as is.
    var resolved: UsagePricingDate {
        if case let .periodKey(key) = self { return .period(key) }
        return self
    }

    /// One accounting-calendar day.
    public static func day(_ dayKey: String) -> UsagePricingDate {
        AccountingCalendar.isValidDayKey(dayKey) ? .days(first: dayKey, last: dayKey) : .unknown
    }

    /// A fact's period key: its day key, or a week key covering Monday to
    /// Sunday in the accounting calendar.
    public static func period(_ key: String?) -> UsagePricingDate {
        guard let key else { return .unknown }
        if AccountingCalendar.isValidDayKey(key) { return .days(first: key, last: key) }
        if AccountingCalendar.isValidWeekKey(key), let monday = AccountingCalendar.mondayStart(forWeekKey: key) {
            let first = AccountingCalendar.dayKey(for: monday)
            if let last = AccountingCalendar.dayKey(first, shiftedByDays: 6) { return .days(first: first, last: last) }
        }
        return .unknown
    }

    public static func fact(_ fact: UsageLedgerFact) -> UsagePricingDate {
        period(fact.dayKey ?? fact.weekKey)
    }
}

/// The pricing provenance table. Order is semantic: rows are digest inputs in
/// array order, and first-match-wins resolution depends on that order, so
/// reordering the table MUST change the digest.
///
/// The table materializes the registry's Claude lane (entries in registry order,
/// then the published fallback) followed by the Codex lane the same way.
public enum PricingProvenance {
    public static let gpt56SolPromotionEntryID = "openAI.gpt-5.6-sol.promotion-guaranteed-through-2026-11-21"
    public static let daybreakBlueSnapshotEntryID = "openAI.gpt-daybreak-blue-latest.gpt-5.6-sol.verified-2026-10-26"
    /// #6: the list-rate rows of the same dated change, from 1 December 2026.
    public static let gpt56SolListEntryID = "openAI.gpt-5.6-sol.list-from-2026-12-01"
    public static let daybreakBlueListEntryID = "openAI.gpt-daybreak-blue-latest.gpt-5.6-sol.list-from-2026-12-01"
    /// 1.0 as a micro-scaled multiplier.
    public static let multiplierOneMicroUnits: Int64 = 1_000_000

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    /// The UTC midnight that stands for `dayKey` in a row's window.
    static func utcMidnightMs(ofDay dayKey: String) -> Int64 {
        let parts = dayKey.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, AccountingCalendar.isValidDayKey(dayKey),
              let date = utcCalendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else {
            fatalError("invalid day key in the pricing provenance table: \(dayKey)")
        }
        return Int64(date.timeIntervalSince1970) * 1000
    }

    /// The day key a window value stands for (UTC calendar day of the value).
    static func dayKey(utcMidnightMs ms: Int64) -> String {
        let components = utcCalendar.dateComponents([.year, .month, .day],
                                                    from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }

    /// The row that prices `date` for `matched`'s model. An undated match is
    /// returned as is; a dated one is replaced by the row of the same matcher
    /// whose window holds `date`, or nil when there is none.
    static func dated(_ matched: UsageLedgerPricingRow, among rows: [UsageLedgerPricingRow],
                      on date: UsagePricingDate) -> UsageLedgerPricingRow? {
        guard matched.isDated else { return matched }
        return rows.first {
            $0.provider == matched.provider && $0.modelMatcher == matched.modelMatcher && $0.isDated && $0.applies(on: date)
        }
    }

    /// Entry id for a provider's catch-all fallback entry. The fallback is what
    /// the registry returns when no matcher matches, so it is addressed by id
    /// rather than by matcher.
    public static func fallbackEntryID(provider: String) -> String {
        "\(provider).fallback"
    }

    /// The UI's default cost preview and the Linux snapshot both contain
    /// the legacy Sonnet row. Only known IDs can use that row as money.
    static func hasNamedRate(_ row: UsageLedgerPricingRow, for model: String) -> Bool {
        let fallback = fallbackEntryID(provider: row.provider)
        guard row.entryID == fallback || row.entryID == fallback + ".named" else { return true }
        guard row.provider == "claude", row.modelMatcher == "sonnet",
              let id = model.lowercased().split(separator: "/").last else { return false }
        switch id {
        case "claude-sonnet-4-5", "claude-sonnet-4-5-20250929", "sonnet-4-5",
             "claude-sonnet-4", "claude-sonnet-4-20250514",
             "claude-3-7-sonnet-20250219", "claude-3-5-sonnet-20241022", "claude-3-5-sonnet-20240620":
            return true
        default: return false
        }
    }

    private static func r(_ microUSDPerMillionTokens: Int64) -> MicroUSDRatePerMillionTokens {
        guard let rate = try? MicroUSDRatePerMillionTokens(
            microUSDPerMillionTokens: microUSDPerMillionTokens
        ) else {
            // Unreachable for the literal table below (all literals are >= 0).
            fatalError("negative pricing literal in the Plan 2 provenance table")
        }
        return rate
    }

    /// Materializes one registry entry into its matcher rows.
    private static func entry(
        provider: String,
        entryID: String,
        entryOrdinal: Int,
        matchers: [String],
        inputMicroUSDPerMTok: MicroUSDRatePerMillionTokens,
        outputMicroUSDPerMTok: MicroUSDRatePerMillionTokens,
        cacheReadMicroUSDPerMTok: MicroUSDRatePerMillionTokens?,
        cacheWriteMicroUSDPerMTok: MicroUSDRatePerMillionTokens?,
        longContextThresholdTokens: Int64?,
        longContextInputMultiplierMicroUnits: Int64?,
        longContextOutputMultiplierMicroUnits: Int64?,
        contextWindowLimitTokens: Int64?,
        sourceURL: String,
        verifiedDate: String,
        effectiveFromDay: String? = nil,
        effectiveUntilDay: String? = nil
    ) -> [UsageLedgerPricingRow] {
        matchers.enumerated().map { index, matcher in
            UsageLedgerPricingRow(
                provider: provider,
                entryID: entryID,
                entryOrdinal: entryOrdinal,
                matcherOrdinal: index,
                modelMatcher: matcher,
                inputRate: inputMicroUSDPerMTok,
                outputRate: outputMicroUSDPerMTok,
                cacheReadRate: cacheReadMicroUSDPerMTok,
                cacheWriteRate: cacheWriteMicroUSDPerMTok,
                reasoningRate: nil,
                longContextThresholdTokens: longContextThresholdTokens,
                longContextInputMultiplierMicroUnits: longContextInputMultiplierMicroUnits,
                longContextOutputMultiplierMicroUnits: longContextOutputMultiplierMicroUnits,
                contextWindowLimitTokens: contextWindowLimitTokens,
                sourceURL: sourceURL,
                verifiedDate: verifiedDate,
                effectiveFromMs: effectiveFromDay.map { utcMidnightMs(ofDay: $0) },
                effectiveUntilMs: effectiveUntilDay.map { utcMidnightMs(ofDay: $0) }
            )
        }
    }

    /// The ordered rate table, transcribed from the registry's published
    /// decimal rates (see the `$x/MTok` comments).
    private static let entries: [[UsageLedgerPricingRow]] = [
        entry(
            provider: "claude",
            entryID: "claude.mythos-5-1",
            entryOrdinal: 0,
            matchers: ["mythos-5-1"],
            inputMicroUSDPerMTok: r(10_000_000),  // $10.0/MTok
            outputMicroUSDPerMTok: r(50_000_000),  // $50.0/MTok
            cacheReadMicroUSDPerMTok: r(250_000),  // $0.25/MTok
            cacheWriteMicroUSDPerMTok: r(12_500_000),  // $12.50/MTok
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.anthropicPricingSourceURL,
            verifiedDate: ModelPricingRegistry.claudeS125VerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.mythos-5-2",
            entryOrdinal: 1,
            matchers: ["claude-mythos-5-2"],
            inputMicroUSDPerMTok: r(8_000_000),  // $8/MTok
            outputMicroUSDPerMTok: r(40_000_000),  // $40/MTok
            cacheReadMicroUSDPerMTok: r(200_000),  // $0.20/MTok
            cacheWriteMicroUSDPerMTok: r(10_000_000),  // $10/MTok (5m)
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.claudeMythos52SourceURL,
            verifiedDate: ModelPricingRegistry.decemberPricingVerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.mythos",
            entryOrdinal: 2,
            matchers: ["mythos", "mythos-5"],
            inputMicroUSDPerMTok: r(10_000_000),  // $10.0/MTok
            outputMicroUSDPerMTok: r(50_000_000),  // $50.0/MTok
            cacheReadMicroUSDPerMTok: r(1_000_000),  // $1.0/MTok
            cacheWriteMicroUSDPerMTok: r(12_500_000),  // $12.50/MTok
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.anthropicPricingSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.sonnet-5-5",
            entryOrdinal: 3,
            matchers: ["sonnet-5-5"],
            inputMicroUSDPerMTok: r(2_000_000),  // $2.00/MTok
            outputMicroUSDPerMTok: r(10_000_000),  // $10.00/MTok
            cacheReadMicroUSDPerMTok: r(100_000),  // $0.10/MTok
            cacheWriteMicroUSDPerMTok: r(2_500_000),  // $2.50/MTok (5m)
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.anthropicCorrectionsSourceURL,
            verifiedDate: ModelPricingRegistry.pricingCorrectionsVerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.sonnet-5",
            entryOrdinal: 4,
            matchers: ["sonnet-5"],
            inputMicroUSDPerMTok: r(2_000_000),  // $2.0/MTok
            outputMicroUSDPerMTok: r(10_000_000),  // $10.0/MTok
            cacheReadMicroUSDPerMTok: r(200_000),  // $0.20/MTok
            cacheWriteMicroUSDPerMTok: r(2_500_000),  // $2.50/MTok
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.anthropicPricingSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.fable-5-1",
            entryOrdinal: 5,
            matchers: ["fable-5-1"],
            inputMicroUSDPerMTok: r(10_000_000),  // $10.0/MTok
            outputMicroUSDPerMTok: r(50_000_000),  // $50.0/MTok
            cacheReadMicroUSDPerMTok: r(250_000),  // $0.25/MTok
            cacheWriteMicroUSDPerMTok: r(12_500_000),  // $12.50/MTok
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.anthropicPricingSourceURL,
            verifiedDate: ModelPricingRegistry.claudeS125VerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.fable-5-2",
            entryOrdinal: 6,
            matchers: ["claude-fable-5-2"],
            inputMicroUSDPerMTok: r(8_000_000),
            outputMicroUSDPerMTok: r(40_000_000),
            cacheReadMicroUSDPerMTok: r(200_000),
            cacheWriteMicroUSDPerMTok: r(10_000_000), // 5-minute basis
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.claudeFable52SourceURL,
            verifiedDate: ModelPricingRegistry.december23PricingVerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.fable",
            entryOrdinal: 7,
            matchers: ["fable", "fable-5"],
            inputMicroUSDPerMTok: r(10_000_000),  // $10.0/MTok
            outputMicroUSDPerMTok: r(50_000_000),  // $50.0/MTok
            cacheReadMicroUSDPerMTok: r(1_000_000),  // $1.0/MTok
            cacheWriteMicroUSDPerMTok: r(12_500_000),  // $12.50/MTok
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.anthropicPricingSourceURL,
            verifiedDate: "2026-06-10"
        ),
        entry(
            provider: "claude",
            entryID: "claude.opus-5-6",
            entryOrdinal: 8,
            matchers: ["claude-opus-5-6", "claude-opus-5-6[1m]"],
            inputMicroUSDPerMTok: r(4_000_000),
            outputMicroUSDPerMTok: r(20_000_000),
            cacheReadMicroUSDPerMTok: r(200_000),
            cacheWriteMicroUSDPerMTok: r(5_000_000),
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.claudeOpus56SourceURL,
            verifiedDate: ModelPricingRegistry.december23PricingVerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.opus-5-5",
            entryOrdinal: 9,
            matchers: ["opus-5-5"],
            inputMicroUSDPerMTok: r(4_000_000),  // $4.0/MTok
            outputMicroUSDPerMTok: r(20_000_000),  // $20.0/MTok
            cacheReadMicroUSDPerMTok: r(200_000),  // $0.20/MTok
            cacheWriteMicroUSDPerMTok: r(5_000_000),  // $5.00/MTok
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.anthropicPricingSourceURL,
            verifiedDate: ModelPricingRegistry.december23PricingVerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.opus-5",
            entryOrdinal: 10,
            matchers: ["opus-5"],
            inputMicroUSDPerMTok: r(5_000_000),  // $5.0/MTok
            outputMicroUSDPerMTok: r(25_000_000),  // $25.0/MTok
            cacheReadMicroUSDPerMTok: r(500_000),  // $0.50/MTok
            cacheWriteMicroUSDPerMTok: r(6_250_000),  // $6.25/MTok
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.anthropicPricingSourceURL,
            verifiedDate: ModelPricingRegistry.claudeS125VerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.opus-4-8",
            entryOrdinal: 11,
            matchers: ["opus-4-8", "opus-4-7", "opus-4-6", "opus-4-5"],
            inputMicroUSDPerMTok: r(5_000_000),  // $5.0/MTok
            outputMicroUSDPerMTok: r(25_000_000),  // $25.0/MTok
            cacheReadMicroUSDPerMTok: r(500_000),  // $0.50/MTok
            cacheWriteMicroUSDPerMTok: r(6_250_000),  // $6.25/MTok
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.anthropicPricingSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.opus-4-1",
            entryOrdinal: 12,
            matchers: ["opus-4-1", "opus-4"],
            inputMicroUSDPerMTok: r(15_000_000),  // $15.0/MTok
            outputMicroUSDPerMTok: r(75_000_000),  // $75.0/MTok
            cacheReadMicroUSDPerMTok: r(1_500_000),  // $1.50/MTok
            cacheWriteMicroUSDPerMTok: r(18_750_000),  // $18.75/MTok
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: nil,
            sourceURL: ModelPricingRegistry.anthropicPricingSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.opus",
            entryOrdinal: 13,
            matchers: ["opus"],
            inputMicroUSDPerMTok: r(15_000_000),  // $15.0/MTok
            outputMicroUSDPerMTok: r(75_000_000),  // $75.0/MTok
            cacheReadMicroUSDPerMTok: r(1_500_000),  // $1.50/MTok
            cacheWriteMicroUSDPerMTok: r(18_750_000),  // $18.75/MTok
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: nil,
            sourceURL: ModelPricingRegistry.anthropicPricingSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.sonnet-4-6",
            entryOrdinal: 14,
            matchers: ["sonnet-4-6"],
            inputMicroUSDPerMTok: r(3_000_000),  // $3.0/MTok
            outputMicroUSDPerMTok: r(15_000_000),  // $15.0/MTok
            cacheReadMicroUSDPerMTok: r(300_000),  // $0.30/MTok
            cacheWriteMicroUSDPerMTok: r(3_750_000),  // $3.75/MTok
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.anthropicPricingSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.haiku-5-5",
            entryOrdinal: 15,
            matchers: ["haiku-5-5"],
            inputMicroUSDPerMTok: r(100_000),  // $0.10/MTok
            outputMicroUSDPerMTok: r(500_000),  // $0.50/MTok
            cacheReadMicroUSDPerMTok: r(10_000),  // $0.01/MTok
            cacheWriteMicroUSDPerMTok: r(125_000),  // $0.125/MTok (5m estimate basis; TTL unreported)
            longContextThresholdTokens: 100_000,
            longContextInputMultiplierMicroUnits: 5_000_000,
            longContextOutputMultiplierMicroUnits: 5_000_000,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.anthropicCorrectionsSourceURL,
            verifiedDate: ModelPricingRegistry.pricingCorrectionsVerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.haiku-4-5",
            entryOrdinal: 16,
            matchers: ["haiku-4-5"],
            inputMicroUSDPerMTok: r(1_000_000),  // $1.0/MTok
            outputMicroUSDPerMTok: r(5_000_000),  // $5.0/MTok
            cacheReadMicroUSDPerMTok: r(100_000),  // $0.10/MTok
            cacheWriteMicroUSDPerMTok: r(1_250_000),  // $1.25/MTok
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 200_000,
            sourceURL: ModelPricingRegistry.anthropicPricingSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.haiku-3-5",
            entryOrdinal: 17,
            matchers: ["haiku-3-5"],
            inputMicroUSDPerMTok: r(800_000),  // $0.8/MTok
            outputMicroUSDPerMTok: r(4_000_000),  // $4.0/MTok
            cacheReadMicroUSDPerMTok: r(80_000),  // $0.08/MTok
            cacheWriteMicroUSDPerMTok: r(1_000_000),  // $1.0/MTok
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 200_000,
            sourceURL: ModelPricingRegistry.anthropicPricingSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.haiku",
            entryOrdinal: 18,
            matchers: ["haiku"],
            inputMicroUSDPerMTok: r(250_000),  // $0.25/MTok
            outputMicroUSDPerMTok: r(1_250_000),  // $1.25/MTok
            cacheReadMicroUSDPerMTok: r(30_000),  // $0.03/MTok
            cacheWriteMicroUSDPerMTok: r(300_000),  // $0.30/MTok
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 200_000,
            sourceURL: ModelPricingRegistry.anthropicPricingSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "claude",
            entryID: "claude.fallback",
            entryOrdinal: 19,
            matchers: ["sonnet"],
            inputMicroUSDPerMTok: r(3_000_000),  // $3.0/MTok
            outputMicroUSDPerMTok: r(15_000_000),  // $15.0/MTok
            cacheReadMicroUSDPerMTok: r(300_000),  // $0.30/MTok
            cacheWriteMicroUSDPerMTok: r(3_750_000),  // $3.75/MTok
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 200_000,
            sourceURL: ModelPricingRegistry.anthropicPricingSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-6.1-terra",
            entryOrdinal: 0,
            matchers: ["gpt-6.1-terra"],
            inputMicroUSDPerMTok: r(1_000_000),
            outputMicroUSDPerMTok: r(5_000_000),
            cacheReadMicroUSDPerMTok: r(50_000),
            cacheWriteMicroUSDPerMTok: r(1_250_000), // verified 30-minute write; long tier is $2.50
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: nil,
            sourceURL: ModelPricingRegistry.openAIPricingSourceURL,
            verifiedDate: ModelPricingRegistry.december23PricingVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-6.1-sol",
            entryOrdinal: 1,
            matchers: ["gpt-6.1-sol"],
            inputMicroUSDPerMTok: r(2_000_000),  // $2.00/MTok
            outputMicroUSDPerMTok: r(10_000_000),  // $10.00/MTok
            cacheReadMicroUSDPerMTok: r(100_000),  // $0.10/MTok
            cacheWriteMicroUSDPerMTok: r(2_500_000),  // $2.50/MTok
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: 1_050_000,
            sourceURL: ModelPricingRegistry.openAIGPT61SolModelSourceURL,
            verifiedDate: ModelPricingRegistry.newModelsVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-6-astra",
            entryOrdinal: 2,
            matchers: ["gpt-6-astra"],
            inputMicroUSDPerMTok: r(10_000_000),  // $10.00/MTok
            outputMicroUSDPerMTok: r(50_000_000),  // $50.00/MTok
            cacheReadMicroUSDPerMTok: r(1_000_000),  // $1.00/MTok
            cacheWriteMicroUSDPerMTok: r(12_500_000),
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: 1_050_000,
            sourceURL: ModelPricingRegistry.openAICorrectionsSourceURL,
            verifiedDate: ModelPricingRegistry.pricingCorrectionsVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-6-sol",
            entryOrdinal: 3,
            matchers: ["gpt-6-sol"],
            inputMicroUSDPerMTok: r(2_000_000),  // $2.00/MTok
            outputMicroUSDPerMTok: r(10_000_000),  // $10.00/MTok
            cacheReadMicroUSDPerMTok: r(200_000),  // $0.20/MTok
            cacheWriteMicroUSDPerMTok: r(2_500_000),
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: 1_050_000,
            sourceURL: ModelPricingRegistry.openAICorrectionsSourceURL,
            verifiedDate: ModelPricingRegistry.december23PricingVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-6-luna",
            entryOrdinal: 4,
            matchers: ["gpt-6-luna"],
            inputMicroUSDPerMTok: r(100_000),  // $0.10/MTok
            outputMicroUSDPerMTok: r(500_000),  // $0.50/MTok
            cacheReadMicroUSDPerMTok: r(10_000),  // $0.01/MTok
            cacheWriteMicroUSDPerMTok: r(125_000),
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: 1_050_000,
            sourceURL: ModelPricingRegistry.openAICorrectionsSourceURL,
            verifiedDate: ModelPricingRegistry.pricingCorrectionsVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-5.6-terra",
            entryOrdinal: 5,
            matchers: ["gpt-5.6-terra"],
            inputMicroUSDPerMTok: r(2_000_000),  // $2.00/MTok
            outputMicroUSDPerMTok: r(12_000_000),  // $12.00/MTok
            cacheReadMicroUSDPerMTok: r(200_000),  // $0.20/MTok
            cacheWriteMicroUSDPerMTok: r(2_500_000),
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: 1_050_000,
            sourceURL: ModelPricingRegistry.openAICorrectionsSourceURL,
            verifiedDate: ModelPricingRegistry.pricingCorrectionsVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-5.6-luna",
            entryOrdinal: 6,
            matchers: ["gpt-5.6-luna"],
            inputMicroUSDPerMTok: r(200_000),  // $0.20/MTok
            outputMicroUSDPerMTok: r(1_200_000),  // $1.20/MTok
            cacheReadMicroUSDPerMTok: r(20_000),  // $0.02/MTok
            cacheWriteMicroUSDPerMTok: r(250_000),
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: 1_050_000,
            sourceURL: ModelPricingRegistry.openAICorrectionsSourceURL,
            verifiedDate: ModelPricingRegistry.pricingCorrectionsVerifiedDate
        ),
        // #6: one dated change. List rates from 1 December 2026 (accounting
        // day), the promotional rates through 30 November 2026.
        entry(
            provider: "openAI",
            entryID: gpt56SolListEntryID,
            entryOrdinal: 7,
            matchers: ["gpt-5.6-sol"],
            inputMicroUSDPerMTok: r(5_000_000),  // $5.00/MTok
            outputMicroUSDPerMTok: r(30_000_000),  // $30.00/MTok
            cacheReadMicroUSDPerMTok: r(500_000),  // $0.50/MTok
            cacheWriteMicroUSDPerMTok: r(6_250_000),  // $6.25/MTok (30 minutes)
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: 1_050_000,
            sourceURL: ModelPricingRegistry.gpt56SolPricingSourceURL,
            verifiedDate: ModelPricingRegistry.december23PricingVerifiedDate,
            effectiveFromDay: ModelPricingRegistry.gpt56SolListPricingFromDay
        ),
        entry(
            provider: "openAI",
            entryID: gpt56SolPromotionEntryID,
            entryOrdinal: 8,
            matchers: ["gpt-5.6-sol"],
            inputMicroUSDPerMTok: r(4_000_000),  // $4.00/MTok (promotional)
            outputMicroUSDPerMTok: r(20_000_000),  // $20.00/MTok (promotional)
            cacheReadMicroUSDPerMTok: r(400_000),  // $0.40/MTok (promotional)
            cacheWriteMicroUSDPerMTok: r(5_000_000),
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: 1_050_000,
            sourceURL: ModelPricingRegistry.openAICorrectionsSourceURL,
            verifiedDate: ModelPricingRegistry.pricingCorrectionsVerifiedDate,
            effectiveUntilDay: ModelPricingRegistry.gpt56SolListPricingFromDay
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-5.6.alias-of-sol",
            entryOrdinal: 9,
            matchers: ["gpt-5.6"],
            inputMicroUSDPerMTok: r(5_000_000),  // $5.00/MTok
            outputMicroUSDPerMTok: r(30_000_000),  // $30.00/MTok
            cacheReadMicroUSDPerMTok: r(500_000),  // $0.50/MTok
            cacheWriteMicroUSDPerMTok: r(6_250_000),
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: 1_050_000,
            sourceURL: ModelPricingRegistry.openAIGPT56ModelSourceURL,
            verifiedDate: ModelPricingRegistry.december23PricingVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-5.6-sol",
            entryOrdinal: 10,
            matchers: ["gpt-5.6-codex"],
            inputMicroUSDPerMTok: r(5_000_000),  // $5.00/MTok
            outputMicroUSDPerMTok: r(30_000_000),  // $30.00/MTok
            cacheReadMicroUSDPerMTok: r(500_000),  // $0.50/MTok
            cacheWriteMicroUSDPerMTok: nil,
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: 1_050_000,
            sourceURL: ModelPricingRegistry.openAIGPT56ModelSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-5.5",
            entryOrdinal: 11,
            matchers: ["gpt-5.5"],
            inputMicroUSDPerMTok: r(5_000_000),  // $5.00/MTok
            outputMicroUSDPerMTok: r(30_000_000),  // $30.00/MTok
            cacheReadMicroUSDPerMTok: r(500_000),  // $0.50/MTok
            cacheWriteMicroUSDPerMTok: nil,
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.openAICorrectionsSourceURL,
            verifiedDate: ModelPricingRegistry.pricingCorrectionsVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-5.4-mini",
            entryOrdinal: 12,
            matchers: ["gpt-5.4-mini"],
            inputMicroUSDPerMTok: r(750_000),  // $0.75/MTok
            outputMicroUSDPerMTok: r(4_500_000),  // $4.50/MTok
            cacheReadMicroUSDPerMTok: r(75_000),  // $0.075/MTok
            cacheWriteMicroUSDPerMTok: nil,
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 400_000,
            sourceURL: ModelPricingRegistry.openAIPricingSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-5.4-nano",
            entryOrdinal: 13,
            matchers: ["gpt-5.4-nano"],
            inputMicroUSDPerMTok: r(200_000),  // $0.20/MTok
            outputMicroUSDPerMTok: r(1_250_000),  // $1.25/MTok
            cacheReadMicroUSDPerMTok: r(20_000),  // $0.02/MTok
            cacheWriteMicroUSDPerMTok: nil,
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 400_000,
            sourceURL: ModelPricingRegistry.openAINanoModelSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-5.4",
            entryOrdinal: 14,
            matchers: ["gpt-5.4"],
            inputMicroUSDPerMTok: r(2_500_000),  // $2.50/MTok
            outputMicroUSDPerMTok: r(15_000_000),  // $15.00/MTok
            cacheReadMicroUSDPerMTok: r(250_000),  // $0.25/MTok
            cacheWriteMicroUSDPerMTok: nil,
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.openAICorrectionsSourceURL,
            verifiedDate: ModelPricingRegistry.pricingCorrectionsVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-5.2",
            entryOrdinal: 15,
            matchers: ["gpt-5.2", "gpt-5.3-codex"],
            inputMicroUSDPerMTok: r(1_750_000),  // $1.75/MTok
            outputMicroUSDPerMTok: r(14_000_000),  // $14.00/MTok
            cacheReadMicroUSDPerMTok: r(175_000),  // $0.175/MTok
            cacheWriteMicroUSDPerMTok: nil,
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 258_400,
            sourceURL: ModelPricingRegistry.openAIPricingSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-5-mini",
            entryOrdinal: 16,
            matchers: ["gpt-5-mini"],
            inputMicroUSDPerMTok: r(250_000),  // $0.25/MTok
            outputMicroUSDPerMTok: r(2_000_000),  // $2.00/MTok
            cacheReadMicroUSDPerMTok: r(25_000),  // $0.025/MTok
            cacheWriteMicroUSDPerMTok: nil,
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 400_000,
            sourceURL: ModelPricingRegistry.openAIPricingSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-5-nano",
            entryOrdinal: 17,
            matchers: ["gpt-5-nano", "nano"],
            inputMicroUSDPerMTok: r(50_000),  // $0.05/MTok
            outputMicroUSDPerMTok: r(400_000),  // $0.40/MTok
            cacheReadMicroUSDPerMTok: r(5_000),  // $0.005/MTok
            cacheWriteMicroUSDPerMTok: nil,
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 400_000,
            sourceURL: ModelPricingRegistry.openAIPricingSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: daybreakBlueListEntryID,
            entryOrdinal: 18,
            matchers: ["gpt-daybreak-blue-latest"],
            inputMicroUSDPerMTok: r(5_000_000),  // $5.00/MTok
            outputMicroUSDPerMTok: r(30_000_000),  // $30.00/MTok
            cacheReadMicroUSDPerMTok: r(500_000),  // $0.50/MTok
            cacheWriteMicroUSDPerMTok: r(6_250_000),  // $6.25/MTok
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: 1_050_000,
            sourceURL: ModelPricingRegistry.daybreakBluePricingSourceURL,
            verifiedDate: ModelPricingRegistry.decemberPricingVerifiedDate,
            effectiveFromDay: ModelPricingRegistry.gpt56SolListPricingFromDay
        ),
        entry(
            provider: "openAI",
            entryID: daybreakBlueSnapshotEntryID,
            entryOrdinal: 19,
            matchers: ["gpt-daybreak-blue-latest"],
            inputMicroUSDPerMTok: r(4_000_000),
            outputMicroUSDPerMTok: r(20_000_000),
            cacheReadMicroUSDPerMTok: r(400_000),
            cacheWriteMicroUSDPerMTok: r(5_000_000),
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: 1_050_000,
            sourceURL: ModelPricingRegistry.daybreakBluePricingSourceURL,
            verifiedDate: ModelPricingRegistry.daybreakBlueVerifiedDate,
            effectiveUntilDay: ModelPricingRegistry.gpt56SolListPricingFromDay
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-6.2-sol",
            entryOrdinal: 20,
            matchers: ["gpt-6.2-sol"],
            inputMicroUSDPerMTok: r(2_000_000),
            outputMicroUSDPerMTok: r(10_000_000),
            cacheReadMicroUSDPerMTok: r(100_000),
            cacheWriteMicroUSDPerMTok: r(2_500_000), // 30-minute basis
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: nil,
            sourceURL: ModelPricingRegistry.gpt62SolSourceURL,
            verifiedDate: ModelPricingRegistry.december23PricingVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-6.2-astra",
            entryOrdinal: 21,
            matchers: ["gpt-6.2-astra"],
            inputMicroUSDPerMTok: r(8_000_000),
            outputMicroUSDPerMTok: r(40_000_000),
            cacheReadMicroUSDPerMTok: r(400_000),
            cacheWriteMicroUSDPerMTok: r(10_000_000), // 30-minute basis
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: nil,
            sourceURL: ModelPricingRegistry.gpt62AstraSourceURL,
            verifiedDate: ModelPricingRegistry.novemberPricingVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.gpt-6.3-astra",
            entryOrdinal: 22,
            matchers: ["gpt-6.3-astra"],
            inputMicroUSDPerMTok: r(8_000_000),
            outputMicroUSDPerMTok: r(40_000_000),
            cacheReadMicroUSDPerMTok: r(400_000),
            cacheWriteMicroUSDPerMTok: r(10_000_000), // 30-minute basis
            longContextThresholdTokens: 272_000,
            longContextInputMultiplierMicroUnits: 2_000_000,
            longContextOutputMultiplierMicroUnits: 1_500_000,
            contextWindowLimitTokens: nil,
            sourceURL: ModelPricingRegistry.gpt63AstraSourceURL,
            verifiedDate: ModelPricingRegistry.december23PricingVerifiedDate
        ),
        entry(
            provider: "openAI",
            entryID: "openAI.fallback",
            entryOrdinal: 23,
            matchers: ["gpt-5.4", "default"],
            inputMicroUSDPerMTok: r(2_500_000),  // $2.50/MTok
            outputMicroUSDPerMTok: r(15_000_000),  // $15.00/MTok
            cacheReadMicroUSDPerMTok: r(250_000),  // $0.25/MTok
            cacheWriteMicroUSDPerMTok: nil,
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.openAIPricingSourceURL,
            verifiedDate: ModelPricingRegistry.lastVerifiedDate
        ),
        // Local-only equivalents: sources and approximation in the display registry.
        entry(
            provider: "qwen-local-equivalent", entryID: "qwen-local.3.8-flash", entryOrdinal: 0, matchers: ["qwen3.8-flash"],
            inputMicroUSDPerMTok: r(113_000), outputMicroUSDPerMTok: r(382_000),
            cacheReadMicroUSDPerMTok: r(14_000), cacheWriteMicroUSDPerMTok: r(177_000),
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil, longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: "https://www.alibabacloud.com/help/en/model-studio/qwen3-8-flash", verifiedDate: "2026-10-02"
        ),
        entry(
            provider: "qwen-local-equivalent", entryID: "qwen-local.3.6-35b", entryOrdinal: 1, matchers: ["qwen3.6-35b-a3b"],
            inputMicroUSDPerMTok: r(50_000), outputMicroUSDPerMTok: r(700_000),
            cacheReadMicroUSDPerMTok: r(50_000), cacheWriteMicroUSDPerMTok: r(50_000),
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil, longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 262_144,
            sourceURL: "https://openrouter.ai/qwen/qwen3.6-35b-a3b", verifiedDate: "2026-10-02"
        ),
        // Official prices, 2026-10-02: https://docs.x.ai/developers/pricing
        // and https://docs.z.ai/guides/overview/pricing. No fallback.
        entry(
            provider: "xai", entryID: "xai.grok-4.3", entryOrdinal: 0, matchers: ["grok-4.3"],
            inputMicroUSDPerMTok: r(1_250_000), outputMicroUSDPerMTok: r(2_500_000),
            cacheReadMicroUSDPerMTok: r(200_000), cacheWriteMicroUSDPerMTok: r(1_250_000),
            longContextThresholdTokens: 199_999,
            longContextInputMultiplierMicroUnits: 2_000_000, longContextOutputMultiplierMicroUnits: 2_000_000,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: "https://docs.x.ai/developers/pricing", verifiedDate: "2026-10-02"
        ),
        entry(
            provider: "zai", entryID: "zai.glm-4.6", entryOrdinal: 0, matchers: ["glm-4.6"],
            inputMicroUSDPerMTok: r(600_000), outputMicroUSDPerMTok: r(2_200_000),
            cacheReadMicroUSDPerMTok: r(110_000), cacheWriteMicroUSDPerMTok: r(600_000),
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil, longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 200_000,
            sourceURL: ModelPricingRegistry.zaiPricingSourceURL, verifiedDate: "2026-10-02"
        ),
        // s127: API-price equivalents (`ModelPricingRegistry.apiEquivalentEntries`),
        // one lane per provider, ordinals per lane, NO fallback row in any of
        // them — an unmatched model stays unpriced.
        // #6: exact identifiers before the "glm-5.3-flash" matcher.
        entry(
            provider: "zai",
            entryID: "zai.glm-5.4",
            entryOrdinal: 1,
            matchers: ["glm-5.4"],
            inputMicroUSDPerMTok: r(1_400_000),  // $1.40/MTok
            outputMicroUSDPerMTok: r(4_400_000),  // $4.40/MTok
            cacheReadMicroUSDPerMTok: r(260_000),  // $0.26/MTok
            cacheWriteMicroUSDPerMTok: r(1_400_000),  // billed as input
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.zaiPricingSourceURL,
            verifiedDate: ModelPricingRegistry.decemberPricingVerifiedDate
        ),
        entry(
            provider: "zai",
            entryID: "zai.glm-5.3-flashx",
            entryOrdinal: 2,
            matchers: ["glm-5.3-flashx"],
            inputMicroUSDPerMTok: r(370_000),  // $0.37/MTok
            outputMicroUSDPerMTok: r(1_250_000),  // $1.25/MTok
            cacheReadMicroUSDPerMTok: r(75_000),  // $0.075/MTok
            cacheWriteMicroUSDPerMTok: r(370_000),  // billed as input
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.zaiPricingSourceURL,
            verifiedDate: ModelPricingRegistry.decemberPricingVerifiedDate
        ),
        entry(
            provider: "zai",
            entryID: "zai.glm-5.3-flash",
            entryOrdinal: 3,
            matchers: ["glm-5.3-flash"],
            inputMicroUSDPerMTok: r(150_000),  // $0.15/MTok
            outputMicroUSDPerMTok: r(500_000),  // $0.50/MTok
            cacheReadMicroUSDPerMTok: r(30_000),  // $0.03/MTok
            cacheWriteMicroUSDPerMTok: r(150_000),  // billed as input
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.zaiPricingSourceURL,
            verifiedDate: ModelPricingRegistry.apiEquivalentVerifiedDate
        ),
        entry(
            provider: "zai",
            entryID: "zai.glm-5.3",
            entryOrdinal: 4,
            matchers: ["glm-5.3"],
            inputMicroUSDPerMTok: r(1_400_000),  // $1.40/MTok
            outputMicroUSDPerMTok: r(4_400_000),  // $4.40/MTok
            cacheReadMicroUSDPerMTok: r(260_000),  // $0.26/MTok
            cacheWriteMicroUSDPerMTok: r(1_400_000),  // billed as input
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.zaiPricingSourceURL,
            verifiedDate: ModelPricingRegistry.apiEquivalentVerifiedDate
        ),
        // #6: exact identifier before the "kimi-k3"/"k3" matchers.
        entry(
            provider: "moonshot",
            entryID: "moonshot.kimi-k3.1-pro",
            entryOrdinal: 0,
            matchers: ["kimi-k3.1-pro"],
            inputMicroUSDPerMTok: r(2_000_000),  // $2.00/MTok
            outputMicroUSDPerMTok: r(10_000_000),  // $10.00/MTok
            cacheReadMicroUSDPerMTok: r(200_000),  // $0.20/MTok
            cacheWriteMicroUSDPerMTok: r(2_000_000),  // $2.00/MTok (5-minute TTL)
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_048_576,
            sourceURL: ModelPricingRegistry.kimiPricingSourceURL,
            verifiedDate: ModelPricingRegistry.decemberPricingVerifiedDate
        ),
        entry(
            provider: "moonshot",
            entryID: "moonshot.kimi-k3",
            entryOrdinal: 1,
            matchers: ["kimi-k3", "k3"],
            inputMicroUSDPerMTok: r(3_000_000),  // $3.00/MTok
            outputMicroUSDPerMTok: r(15_000_000),  // $15.00/MTok
            cacheReadMicroUSDPerMTok: r(300_000),  // $0.30/MTok
            cacheWriteMicroUSDPerMTok: r(3_000_000),  // $3.00/MTok (5-minute TTL)
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_048_576,
            sourceURL: ModelPricingRegistry.kimiPricingSourceURL,
            verifiedDate: ModelPricingRegistry.apiEquivalentVerifiedDate
        ),
        entry(
            provider: "deepseek",
            entryID: "deepseek.v4-pro",
            entryOrdinal: 0,
            matchers: ["deepseek-v4-pro"],
            inputMicroUSDPerMTok: r(1_320_000),  // $1.32/MTok (peak)
            outputMicroUSDPerMTok: r(3_960_000),  // $3.96/MTok (peak)
            cacheReadMicroUSDPerMTok: r(44_000),  // $0.044/MTok (peak)
            cacheWriteMicroUSDPerMTok: r(1_320_000),  // billed as input
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.deepSeekPricingSourceURL,
            verifiedDate: ModelPricingRegistry.apiEquivalentVerifiedDate
        ),
        entry(
            provider: "deepseek",
            entryID: "deepseek.flash",
            entryOrdinal: 1,
            matchers: ["deepseek-flash", "deepseek-v4-flash", "deepseek-v4.1-flash"],
            inputMicroUSDPerMTok: r(300_000),  // $0.30/MTok (peak)
            outputMicroUSDPerMTok: r(1_200_000),  // $1.20/MTok (peak)
            cacheReadMicroUSDPerMTok: r(6_000),  // $0.006/MTok (peak)
            cacheWriteMicroUSDPerMTok: r(300_000),  // billed as input
            longContextThresholdTokens: nil,
            longContextInputMultiplierMicroUnits: nil,
            longContextOutputMultiplierMicroUnits: nil,
            contextWindowLimitTokens: 1_000_000,
            sourceURL: ModelPricingRegistry.deepSeekPricingSourceURL,
            verifiedDate: ModelPricingRegistry.apiEquivalentVerifiedDate
        ),
    ] + googleEntries

    /// Issue #5: Google Gemini Developer API, Standard paid tier, checked
    /// 2026-12-10. Implicit caching only (no write surcharge, so the write
    /// rate is the input rate). No fallback row: an unmatched Gemini model
    /// stays unpriced. Only 3.1 Pro publishes a >200K prompt tier.
    private static let googleEntries: [[UsageLedgerPricingRow]] = {
        func google(_ ordinal: Int, _ id: String, input: Int64, cacheRead: Int64, output: Int64,
                    longContext: Bool = false, context: Int64? = nil) -> [UsageLedgerPricingRow] {
            entry(
                provider: "google", entryID: "google.\(id)", entryOrdinal: ordinal, matchers: [id],
                inputMicroUSDPerMTok: r(input), outputMicroUSDPerMTok: r(output),
                cacheReadMicroUSDPerMTok: r(cacheRead), cacheWriteMicroUSDPerMTok: r(input),
                longContextThresholdTokens: longContext ? 200_000 : nil,
                longContextInputMultiplierMicroUnits: longContext ? 2_000_000 : nil,
                longContextOutputMultiplierMicroUnits: longContext ? 1_500_000 : nil,
                contextWindowLimitTokens: context,
                sourceURL: ModelPricingRegistry.googlePricingSourceURL,
                verifiedDate: ModelPricingRegistry.googlePricingVerifiedDate
            )
        }
        return [
            google(0, "gemini-4-neon", input: 3_000_000, cacheRead: 150_000, output: 15_000_000, context: 1_048_576),
            google(1, "gemini-4-carbon", input: 4_000_000, cacheRead: 200_000, output: 20_000_000),
            google(2, "gemini-4-hydrogen", input: 1_500_000, cacheRead: 75_000, output: 7_500_000),
            google(3, "gemini-4-argon", input: 4_000_000, cacheRead: 200_000, output: 20_000_000),
            // $2.00 / $0.20 / $12.00; >200K prompt: $4.00 / $0.40 / $18.00.
            google(4, "gemini-3.1-pro-preview", input: 2_000_000, cacheRead: 200_000, output: 12_000_000, longContext: true),
            google(5, "gemini-3.5-flash-lite", input: 300_000, cacheRead: 30_000, output: 2_500_000),
            google(6, "gemini-3.1-flash-lite", input: 250_000, cacheRead: 25_000, output: 1_500_000),
            google(7, "gemini-3-flash-preview", input: 500_000, cacheRead: 50_000, output: 3_000_000),
            google(8, "gemini-2.5-flash-lite", input: 100_000, cacheRead: 10_000, output: 400_000),
        ]
    }()

    /// The flattened, ordered rate table: one row per registry entry/matcher.
    public static let rows: [UsageLedgerPricingRow] = entries.flatMap { $0 }

    /// Digest of the ORDERED rate table: identity, ordering and rates only.
    /// Provenance text (source URL, verification date, effective window) is not
    /// part of this digest, so a source-URL edit is a different SNAPSHOT but not
    /// a different rate table.
    public static func registryVersion(for rows: [UsageLedgerPricingRow]) -> String {
        digest(rows.map(\.rateTableLine).joined(separator: "\n"))
    }

    /// Digest of everything the snapshot persists, in row order.
    public static func snapshotID(for rows: [UsageLedgerPricingRow]) -> String {
        digest(rows.map(\.persistedLine).joined(separator: "\n"))
    }

    private static func digest(_ canonical: String) -> String {
        SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Builds a snapshot: compute both digests over the given row order, then
    /// stamp every row with the registry version.
    public static func makeSnapshot(rows: [UsageLedgerPricingRow]) -> UsageLedgerPricingSnapshot {
        let version = registryVersion(for: rows)
        let addressed = snapshotID(for: rows)
        let stamped = rows.map { row -> UsageLedgerPricingRow in
            var copy = row
            copy.registryVersion = version
            return copy
        }
        return UsageLedgerPricingSnapshot(snapshotID: addressed, registryVersion: version, rows: stamped)
    }

    /// The snapshot this build writes into a ledger.
    public static let current: UsageLedgerPricingSnapshot = makeSnapshot(rows: rows).markedBuildCurrent()
    private final class ResolutionCache: @unchecked Sendable {
        let lock = NSLock()
        var values: [[String]: UsageLedgerPricingRow?] = [:]
    }
    private static let resolutionCache = ResolutionCache()
    /// Cache rate selection, never token-dependent amounts or preference data.
    /// The cache keeps the matched row per model; a dated change's row for
    /// the day is chosen after it (#6), so days never multiply the cache.
    static func currentEntry(provider: String, model: String, on date: UsagePricingDate = .current) -> UsageLedgerPricingRow? {
        let key = [current.snapshotID, provider, model.lowercased()]
        let matched: UsageLedgerPricingRow?
        resolutionCache.lock.lock()
        if let result = resolutionCache.values[key] {
            matched = result
        } else {
            SettledWork.shared.add(.pricingResolutions)
            matched = current.matchedRow(provider: provider, model: model)
            if resolutionCache.values.count >= 2048 { resolutionCache.values.removeAll() }
            resolutionCache.values[key] = .some(matched)
        }
        resolutionCache.lock.unlock()
        return matched.flatMap { dated($0, among: current.rows, on: date) }
    }
}
