import ClaudeVisualizerCore
import Foundation

/// The popover of a live row on this Mac or another machine (#206): what
/// `SessionRowFacts` allows, from what the row's session knows.
extension ClaudeSession {
    /// - Parameter rowShowsUsage: the detail row prints the context (and
    ///   Claude's cost) itself; the compact row only a percentage.
    func rowFacts(shownName: String, rowShowsUsage: Bool) -> String {
        let tokens = hasAuthoritativeUsageTelemetry && totalTokensConsumed > 0 ? totalTokensConsumed : nil
        var cost: SessionRowFacts.Cost?
        if tokens != nil, !(rowShowsUsage && provider.rawValue == "claude" && usage?.contextUsageFraction != nil) {
            if !ModelPricingRegistry.isPriced(provider: provider.rawValue, model: usage?.model ?? runtimeModel) {
                cost = ["claude", "codex"].contains(provider.rawValue) ? .notFullyPriced : nil
            } else if estimatedCostUSD > 0 {
                cost = .amount(SessionRowFactsFormat.cost(estimatedCostUSD))
            }
        }
        var notes: [String] = []
        if !hasAuthoritativeOperationalStatus, !rowShowsUsage { notes.append(VisualizerLocalization.text("Status unknown")) }
        if hermesConversation?.kind == .unresolved { notes.append(VisualizerLocalization.text("Ancestry unavailable")) }
        return SessionRowFacts.text(
            shownName: shownName,
            fullTitle: hermesConversation?.title ?? displayName,
            project: project,
            branch: gitBranch,
            started: SessionRowFactsFormat.date(startedAt),
            tokens: tokens.map(SessionRowFactsFormat.tokens),
            context: rowShowsUsage ? nil : SessionRowFactsFormat.context(
                used: usage?.contextWindowUsed, limit: resolvedContextWindowLimit),
            cost: cost,
            notes: notes)
    }
}

extension PeerSession {
    /// - Parameter machine: the machine's name, for a row that shows only its
    ///   icon.
    func rowFacts(machine: String?, rowShowsUsage: Bool) -> String {
        let total = tokens?.total.flatMap { $0 > 0 ? $0 : nil }
        var cost: SessionRowFacts.Cost?
        if total != nil {
            if let amount = costs?.totalUSD {
                cost = amount > 0 && !rowShowsUsage ? .amount(SessionRowFactsFormat.cost(amount)) : nil
            } else if provider == "claude" || provider == "codex" {
                cost = .notFullyPriced
            }
        }
        var notes: [String] = []
        if !isDead, !rowShowsUsage, PeerRules.operationalAvailability(self) == .unavailable {
            notes.append(VisualizerLocalization.text("Status unknown"))
        }
        if hermesConversation?.kind == .unresolved { notes.append(VisualizerLocalization.text("Ancestry unavailable")) }
        return SessionRowFacts.text(
            shownName: name,
            fullTitle: hermesConversation?.title,
            machine: machine,
            started: timestamps?.startedAt.map(SessionRowFactsFormat.date),
            tokens: total.map(SessionRowFactsFormat.tokens),
            context: rowShowsUsage ? nil : SessionRowFactsFormat.context(used: contextUsed, limit: contextLimit),
            cost: cost,
            // The backend is its own fact (P6), only when the machine read it.
            backend: onLinuxPeer ? backendProvider : nil,
            notes: notes)
    }
}

enum SessionRowFactsFormat {
    static func tokens(_ count: Int) -> String { count.formatted(.number.grouping(.automatic)) }

    static func cost(_ amount: Double) -> String { String(format: "$%.2f", amount) }

    /// The full date: a day word ("Yesterday") would need the row's day clock.
    static func date(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }

    static func context(used: Int?, limit: Int?) -> String? {
        guard let used, used > 0 else { return nil }
        return tokens(used) + (limit.map { " / " + tokens($0) } ?? "")
    }
}
