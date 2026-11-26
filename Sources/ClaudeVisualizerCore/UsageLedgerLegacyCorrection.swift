import Foundation

/// Versioned corrections for legacy Claude weekly archives produced by the
/// per-line parser. Repeated message.usage observations inflated those totals.
/// Fixed factors approximate the per-line / per-response ratio, and corrected
/// facts retain estimated quality with roughly ±15% uncertainty.
///
/// Where the archive's token vector identifies one historical price level,
/// re-price corrected usage with the current model rate. Ambiguous or mixed
/// models use the measured cost ratio and retain the unspecified model label.
/// The correction version participates in the content digest, so importing
/// corrected facts replaces the previous import instead of adding to it.
public struct UsageLedgerLegacyCorrection: Equatable, Sendable {
    /// Mixed into the import's content digest, so a corrected import SUPERSEDES
    /// the uncorrected facts of the same file (never adds to them).
    public let version: String
    public let input: Double
    public let cacheWrite: Double
    public let cacheRead: Double
    public let output: Double
    public let inputPlusOutput: Double
    public let cost: Double
    /// v3 (s128): an UNSPLIT week whose own cache fields are smaller than its
    /// sessions' (the oldest archives, W13–W21 on one Mac) corrects its
    /// tokens by its sessions' own kind mix instead of the week's broken cache
    /// fields — see `claudeArchiveOvercountV3`.
    public let unsplitWeeksUseSessionMix: Bool

    public init(
        version: String,
        input: Double,
        cacheWrite: Double,
        cacheRead: Double,
        output: Double,
        inputPlusOutput: Double,
        cost: Double,
        unsplitWeeksUseSessionMix: Bool = false
    ) {
        self.version = version
        self.input = input
        self.cacheWrite = cacheWrite
        self.cacheRead = cacheRead
        self.output = output
        self.inputPlusOutput = inputPlusOutput
        self.cost = cost
        self.unsplitWeeksUseSessionMix = unsplitWeeksUseSessionMix
    }

    /// v2: the v1 factors with the $15 and $3 price-level traps corrected
    /// (see above). A new version supersedes every v1 import (never adds).
    public static let claudeArchiveOvercountV2 = UsageLedgerLegacyCorrection(
        version: "claude-archive-overcount-v2",
        input: 1.9116,
        cacheWrite: 2.4250,
        cacheRead: 1.8829,
        output: 2.4342,
        inputPlusOutput: 2.4325,
        cost: 2.0443
    )

    /// v3 (s128): the v2 factors unchanged, plus the unsplit-week token fix.
    ///
    /// The oldest archives (one Mac's W13–W21) are UNSPLIT: their weekly
    /// `totalCacheRead` / `totalCacheCreation` are near zero (W15: 0 against
    /// 2 190M in its sessions) while `totalTokens` is the real whole. v2
    /// therefore corrected almost the whole week as input + output (÷ 2.4325)
    /// although ~98 % of it is cache read (÷ 1.8829): those weeks read ~30 %
    /// low in tokens, with almost no cache read at all. v3 corrects such a week
    /// by the ratio its OWN sessions' corrected totals bear to their archived
    /// tokens (1.83–1.90 on those weeks; every split week of both Macs lands
    /// at 1.89–1.95 by the same computation), and states its cache kinds from
    /// the sessions' corrected kinds scaled to the whole. Costs are unchanged
    /// (they already followed the sessions, v2). Measured on that Mac's
    /// archive: W13–W20 7.61B → 9.93B tokens.
    public static let claudeArchiveOvercountV3 = UsageLedgerLegacyCorrection(
        version: "claude-archive-overcount-v3",
        input: 1.9116,
        cacheWrite: 2.4250,
        cacheRead: 1.8829,
        output: 2.4342,
        inputPlusOutput: 2.4325,
        cost: 2.0443,
        unsplitWeeksUseSessionMix: true
    )

    /// The correction every Claude weekly archive is imported with.
    public static let current = claudeArchiveOvercountV3

    /// How one session's cost was corrected.
    public enum CostMethod: Equatable, Sendable {
        /// Re-priced at today's rate for the model its archived price implied.
        case repriced(model: String)
        /// Scaled by the measured cost ratio (no unique price level).
        case scaled
    }

    public struct Corrected: Equatable, Sendable {
        public var input: Int64?
        public var cacheWrite: Int64
        public var cacheRead: Int64
        public var output: Int64?
        /// All four kinds (input + output are corrected together when the
        /// archive has no input split).
        public var total: Int64
        public var costMicro: Int64
        public var method: CostMethod
    }

    static func divide(_ value: Int64, by factor: Double) -> Int64 {
        guard value > 0, factor > 0 else { return max(0, value) }
        return Int64((Double(value) / factor).rounded())
    }

    /// One archived session, corrected.
    public func correct(
        input archivedInput: Int64?,
        cacheWrite archivedCacheWrite: Int64,
        cacheRead archivedCacheRead: Int64,
        total archivedTotal: Int64,
        costMicro archivedCost: Int64,
        weekKey: String,
        pricing: UsageLedgerPricingSnapshot = PricingProvenance.current
    ) -> Corrected {
        let cacheWrite = Self.divide(archivedCacheWrite, by: self.cacheWrite)
        let cacheRead = Self.divide(archivedCacheRead, by: self.cacheRead)
        let inputAndOutput = max(0, archivedTotal - archivedCacheWrite - archivedCacheRead)
        var corrected: Corrected
        if let archivedInput, archivedInput <= inputAndOutput {
            let input = Self.divide(archivedInput, by: self.input)
            let output = Self.divide(inputAndOutput - archivedInput, by: self.output)
            corrected = Corrected(
                input: input, cacheWrite: cacheWrite, cacheRead: cacheRead, output: output,
                total: input + cacheWrite + cacheRead + output, costMicro: 0, method: .scaled
            )
        } else {
            let rest = Self.divide(inputAndOutput, by: inputPlusOutput)
            corrected = Corrected(
                input: nil, cacheWrite: cacheWrite, cacheRead: cacheRead, output: nil,
                total: rest + cacheWrite + cacheRead, costMicro: 0, method: .scaled
            )
        }
        if let archivedInput, let model = Self.impliedModel(
            input: archivedInput, cacheWrite: archivedCacheWrite, cacheRead: archivedCacheRead,
            output: inputAndOutput - archivedInput, costMicro: archivedCost, weekKey: weekKey
        ), let row = pricing.entry(provider: "claude", model: model),
           let input = corrected.input, let output = corrected.output {
            var components: [UsageLedgerMoneyMath.Component] = []
            if input > 0 { components.append((input, row.inputRate)) }
            if output > 0 { components.append((output, row.outputRate)) }
            if cacheWrite > 0, let rate = row.cacheWriteRate { components.append((cacheWrite, rate)) }
            if cacheRead > 0, let rate = row.cacheReadRate { components.append((cacheRead, rate)) }
            if let amount = try? UsageLedgerMoneyMath.roundedMicroUSD(components: components) {
                corrected.costMicro = amount
                corrected.method = .repriced(model: model)
                return corrected
            }
        }
        // v2: the oldest archives (before ~2026-04-20) record no input split.
        // Input is a few hundred tokens against millions of output, so the
        // price level is read with input 0 — a match inside the 0.5 % band is
        // itself the proof that input is negligible — and the unsplit rest is
        // priced at the output rate.
        if archivedInput == nil, let model = Self.impliedModel(
            input: 0, cacheWrite: archivedCacheWrite, cacheRead: archivedCacheRead,
            output: inputAndOutput, costMicro: archivedCost, weekKey: weekKey
        ), let row = pricing.entry(provider: "claude", model: model) {
            let rest = corrected.total - cacheWrite - cacheRead
            var components: [UsageLedgerMoneyMath.Component] = []
            if rest > 0 { components.append((rest, row.outputRate)) }
            if cacheWrite > 0, let rate = row.cacheWriteRate { components.append((cacheWrite, rate)) }
            if cacheRead > 0, let rate = row.cacheReadRate { components.append((cacheRead, rate)) }
            if let amount = try? UsageLedgerMoneyMath.roundedMicroUSD(components: components) {
                corrected.costMicro = amount
                corrected.method = .repriced(model: model)
                return corrected
            }
        }
        corrected.costMicro = Self.divide(archivedCost, by: cost)
        return corrected
    }

    /// A weekly total (or its remainder beyond the session parts) with no
    /// per-session detail: cache kinds by their own factors, input + output
    /// together, cost by the measured cost ratio.
    public func correctWhole(
        total: Int64?,
        cacheWrite: Int64?,
        cacheRead: Int64?,
        costMicro: Int64?
    ) -> (total: Int64?, cacheWrite: Int64?, cacheRead: Int64?, costMicro: Int64?) {
        let write = cacheWrite.map { Self.divide($0, by: self.cacheWrite) }
        let read = cacheRead.map { Self.divide($0, by: self.cacheRead) }
        let corrected = total.map { total -> Int64 in
            let rest = max(0, total - (cacheWrite ?? 0) - (cacheRead ?? 0))
            return Self.divide(rest, by: inputPlusOutput) + (write ?? 0) + (read ?? 0)
        }
        return (corrected, write, read, costMicro.map { Self.divide($0, by: cost) })
    }

    // MARK: Price-level inference

    /// The input price levels (USD / MTok) of the Claude registry in force
    /// before 2026-09-23, each with the model it stood for in the owner's use.
    /// Every level shares one shape (cache write 1.25×, cache read 0.1×,
    /// output 5× input), so a session's cost ÷ weighted tokens names its level;
    /// the legacy Opus vector (cache read 0.125×, until 2026-05-02) names $15.
    public static func impliedModel(
        input: Int64,
        cacheWrite: Int64,
        cacheRead: Int64,
        output: Int64,
        costMicro: Int64,
        weekKey: String
    ) -> String? {
        guard costMicro > 0, output >= 0, let span = UsageLedgerWeekSpan(weekKey: weekKey) else { return nil }
        func level(cacheReadShare: Double) -> Double? {
            let weight = Double(input) + 1.25 * Double(cacheWrite) + cacheReadShare * Double(cacheRead)
                + 5 * Double(output)
            return weight > 0 ? Double(costMicro) / weight : nil
        }
        var matched: Double?
        if let current = level(cacheReadShare: 0.1) {
            let matches = [15.0, 10, 5, 3, 2, 1, 0.8, 0.25].filter { abs(current - $0) / $0 < 0.005 }
            if matches.count == 1 { matched = matches[0] }
        }
        if matched == nil, let legacy = level(cacheReadShare: 0.125), abs(legacy - 15) / 15 < 0.005 {
            matched = 15
        }
        guard let matched else { return nil }
        switch matched {
        case 15: return unlistedOpus(span)
        case 10: return "claude-fable-5"
        case 5: return "claude-opus-4-8"
        case 3: return sonnetAtThreeDollars(span) ? "claude-sonnet-4-6" : nil
        case 2: return "claude-sonnet-5"
        case 1: return "claude-haiku-4-5"
        case 0.8: return "claude-haiku-3-5"
        default: return "claude-haiku-3"
        }
    }

    /// The Opus the generic $15 matcher caught in one week: the newest Opus in
    /// use that the registry had not listed yet (table above). Opus 4/4.1's own
    /// rate only where no such model existed.
    static func unlistedOpus(_ span: UsageLedgerWeekSpan) -> String {
        if span.lastDayKey >= opusFiveFirstSeenDayKey { return "claude-opus-5" }
        if span.firstDayKey < opusFourEightListedDayKey, span.lastDayKey >= opusFourEightFirstSeenDayKey {
            return "claude-opus-4-8"
        }
        if span.firstDayKey < opusFourSevenListedDayKey, span.lastDayKey >= opusFourSevenFirstSeenDayKey {
            return "claude-opus-4-7"
        }
        if span.firstDayKey < opusFourSixListedDayKey, span.lastDayKey >= opusFourSixFirstSeenDayKey {
            return "claude-opus-4-6"
        }
        return "claude-opus-4-1"
    }

    /// $3 is Sonnet 4.6 only in a week where neither mis-priced Fable 5
    /// (Sonnet fallback until 2026-06-10) nor Haiku 4.5 (until 2026-04-12)
    /// could have produced it.
    static func sonnetAtThreeDollars(_ span: UsageLedgerWeekSpan) -> Bool {
        if span.firstDayKey >= fableFixWeekStartDayKey { return true }
        return span.firstDayKey >= haikuFourFiveListedDayKey && span.lastDayKey < fableFirstSeenDayKey
    }

    /// Statusline first-seen dates (both Macs) and registry listing dates.
    public static let opusFourSixFirstSeenDayKey = "2026-03-24"
    public static let opusFourSixListedDayKey = "2026-04-12"
    public static let opusFourSevenFirstSeenDayKey = "2026-04-17"
    public static let opusFourSevenListedDayKey = "2026-05-02"
    public static let opusFourEightFirstSeenDayKey = "2026-05-29"
    public static let opusFourEightListedDayKey = "2026-06-10"
    public static let haikuFourFiveListedDayKey = "2026-04-12"
    public static let fableFirstSeenDayKey = "2026-06-10"

    /// The first day either Mac's statusline snapshots show Opus 5 (the
    /// first Mac; the other first on 2026-08-09).
    public static let opusFiveFirstSeenDayKey = "2026-07-26"
    /// First Monday after the registry learned Fable 5 (2026-06-10).
    public static let fableFixWeekStartDayKey = "2026-06-15"
}
