import Foundation

/// Subtotals of existing money kinds, never additional costs. Provider IDs
/// cannot distinguish a custom Gemini endpoint from a redirected stock route.
public struct UsageMoneyBasis: Equatable, Sendable {
    public let toolEstimate: MicroUSD
    public let visualizerEstimate: MicroUSD
    public let visualizerEquivalent: MicroUSD
    public let unattributedEquivalent: MicroUSD

    public init(toolEstimate: MicroUSD = .zero, visualizerEstimate: MicroUSD = .zero,
                visualizerEquivalent: MicroUSD = .zero, unattributedEquivalent: MicroUSD = .zero) {
        self.toolEstimate = toolEstimate
        self.visualizerEstimate = visualizerEstimate
        self.visualizerEquivalent = visualizerEquivalent
        self.unattributedEquivalent = unattributedEquivalent
    }

    func adding(_ other: Self) -> Self {
        Self(toolEstimate: UsageReportMoneyMath.add(toolEstimate, other.toolEstimate),
             visualizerEstimate: UsageReportMoneyMath.add(visualizerEstimate, other.visualizerEstimate),
             visualizerEquivalent: UsageReportMoneyMath.add(visualizerEquivalent, other.visualizerEquivalent),
             unattributedEquivalent: UsageReportMoneyMath.add(unattributedEquivalent, other.unattributedEquivalent))
    }

    public enum Basis: String, Codable, Sendable {
        case toolReported, visualizerEstimate, unattributedEstimate
        case visualizerListPrice, unattributedEquivalent, otherEquivalent

        public var label: String {
            switch self {
            case .toolReported: return "Reported by the tool (its own rates)"
            case .visualizerEstimate: return "Estimated by visualizer"
            case .unattributedEstimate: return "Estimate (price source unknown)"
            case .visualizerListPrice: return "API-price equivalent (visualizer list price)"
            case .unattributedEquivalent: return "API-price equivalent (price source unknown)"
            case .otherEquivalent: return "Other API-price equivalent"
            }
        }
    }

    public struct Part: Equatable, Codable, Sendable {
        public let basis: Basis
        public let microUSD: Int64
    }

    /// Partition a kind only when the ledger supplied a breakdown. An
    /// unmatched remainder is never assigned to either price source.
    public func parts(for kind: MoneyKind, amount: MicroUSD) -> [Part] {
        let known: [(Basis, MicroUSD)]
        let remainder: Basis
        switch kind {
        case .estimatedAPI:
            known = [(.toolReported, toolEstimate), (.visualizerEstimate, visualizerEstimate)]
            remainder = .unattributedEstimate
        case .subscriptionAPIEquivalent:
            known = [(.visualizerListPrice, visualizerEquivalent), (.unattributedEquivalent, unattributedEquivalent)]
            remainder = .otherEquivalent
        default: return []
        }
        var left = amount.value
        var parts: [Part] = []
        for (basis, value) in known where value.value > 0 {
            guard value.value <= left else { return [] }
            parts.append(Part(basis: basis, microUSD: value.value))
            left -= value.value
        }
        if !parts.isEmpty && left > 0 { parts.append(Part(basis: remainder, microUSD: left)) }
        return parts
    }
}
