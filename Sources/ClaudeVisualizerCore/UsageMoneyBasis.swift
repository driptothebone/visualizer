import Foundation

/// Issue #32: who priced an amount on a usage report.
///
/// On a Gemini API-key call (Google's price lane) the two price sources land
/// in different money kinds. An amount the tool reported is `estimatedAPI`
/// (`UsageRouteMoney.reportedKind`; Visualizer never writes that kind on this
/// lane), and Visualizer's own list price is `subscriptionAPIEquivalent`
/// (`UsageRouteMoney.estimateKind`). A tool's rates can be older than
/// Visualizer's list price (Hermes kept Gemini 4's introductory rates after
/// Google doubled them on 2026-12-01), so two calls of the same model can be
/// priced differently. The report names the basis of each instead of calling
/// the tool's amount Visualizer's estimate and the list price a subscription
/// value. Stored amounts, kinds, spend and budgets are unchanged.
///
/// A provider row keyed by one of Hermes' Gemini API-key route ids holds only
/// those calls, so its two kinds are labelled exactly. Any other row (a model
/// reached through several providers, a profile, the period total) can mix
/// routes and keeps its ordinary label; the period total instead lists the
/// Google API-key part "of which", summed from those provider rows, which
/// partition the period's facts.
public enum UsageMoneyBasis {
    /// The tool's own amount, priced at the tool's rates.
    public static let toolReported = "Reported by the tool (its own rates)"
    /// Visualizer's list price for a metered call: an equivalent, not spend.
    public static let visualizerListPrice = "API-price equivalent (Visualizer list price)"
    /// Short forms for the compact row grid.
    public static let toolReportedShort = "reported by the tool"
    public static let visualizerListPriceShort = "Visualizer list price"

    /// True for a provider row that holds only Gemini API-key calls.
    public static func isGoogleAPIKeyRow(dimension: UsageReportDimension, key: String?) -> Bool {
        guard dimension == .provider, let key else { return false }
        return UsageBillingRouteRules.geminiAPIKeyProviders.contains(key.lowercased())
    }

    /// The basis of `kind` on one row, or nil when the row keeps its ordinary
    /// label (any kind other than these two, or a row that can mix routes).
    public enum Basis: Sendable, Equatable {
        case toolReported
        case visualizerListPrice

        public var label: String {
            switch self {
            case .toolReported: return UsageMoneyBasis.toolReported
            case .visualizerListPrice: return UsageMoneyBasis.visualizerListPrice
            }
        }

        public var shortLabel: String {
            switch self {
            case .toolReported: return UsageMoneyBasis.toolReportedShort
            case .visualizerListPrice: return UsageMoneyBasis.visualizerListPriceShort
            }
        }
    }

    public static func basis(of kind: MoneyKind, dimension: UsageReportDimension, key: String?) -> Basis? {
        guard isGoogleAPIKeyRow(dimension: dimension, key: key) else { return nil }
        switch kind {
        case .estimatedAPI: return .toolReported
        case .subscriptionAPIEquivalent: return .visualizerListPrice
        default: return nil
        }
    }

    /// The Google API-key part of a period's estimate and equivalent, summed
    /// from its provider rows. Zero when the period has none.
    public struct GoogleAPIKeySplit: Sendable, Equatable {
        public var toolReportedMicroUSD: Int64
        public var visualizerListPriceMicroUSD: Int64

        public init(toolReportedMicroUSD: Int64 = 0, visualizerListPriceMicroUSD: Int64 = 0) {
            self.toolReportedMicroUSD = toolReportedMicroUSD
            self.visualizerListPriceMicroUSD = visualizerListPriceMicroUSD
        }

        public var isEmpty: Bool { toolReportedMicroUSD == 0 && visualizerListPriceMicroUSD == 0 }
    }

    public static func googleAPIKeySplit(providerRows: [UsageReportRow]) -> GoogleAPIKeySplit {
        var tool = MicroUSD.zero
        var list = MicroUSD.zero
        for row in providerRows where isGoogleAPIKeyRow(dimension: row.dimension, key: row.key) {
            tool = UsageReportMoneyMath.add(tool, row.totals.amount(.estimatedAPI))
            list = UsageReportMoneyMath.add(list, row.totals.amount(.subscriptionAPIEquivalent))
        }
        return GoogleAPIKeySplit(toolReportedMicroUSD: tool.value, visualizerListPriceMicroUSD: list.value)
    }

    public static func googleAPIKeySplit(sections: [UsageReportSection]) -> GoogleAPIKeySplit {
        googleAPIKeySplit(providerRows: sections.first { $0.dimension == .provider }?.rows ?? [])
    }
}
