import Foundation

/// Pure same-project summary merging (F-097 items 3/4). The weekly browser's
/// `groupedSessions()` carried this 13-field merge inside an unrunnable
/// SwiftUI file, as an independent sibling of the accumulator's closed-totals
/// rebuild — two more copies of summary-merge semantics next to the
/// reconciliation pass. One Core home keeps them from drifting.
public enum SessionSummaryMerging {

    /// Merge one display-name group into a single row: earliest start, latest
    /// finish, summed stats, best context peaks, per-model tokens merged.
    /// The group is first ordered deterministically by `(startedAt, id)` so
    /// merged output cannot depend on dictionary iteration order.
    ///
    /// A single-row group returns that row untouched. The merge MUTATES A COPY
    /// of the group's first row rather than reconstructing field by field, so
    /// a field added to `SessionSummary` later defaults to the lead row's
    /// value instead of being silently dropped (the s109 lesson) — any field
    /// that should combine differently must then be added here explicitly.
    public static func merged(groupNamed name: String, group: [SessionSummary]) -> SessionSummary? {
        guard !group.isEmpty else { return nil }
        let ordered = group.sorted { lhs, rhs in
            if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
            return lhs.id < rhs.id
        }
        guard ordered.count > 1 else { return ordered[0] }

        var merged = summed(ordered, onto: ordered[0])
        merged.id = "group:\(name)"
        merged.displayName = "\(name) (\(ordered.count))"
        merged.startedAt = ordered.map(\.startedAt).min() ?? ordered[0].startedAt
        merged.finishedAt = ordered.compactMap(\.finishedAt).max()
        merged.peakContextUsed = ordered.compactMap(\.peakContextUsed).max()
        merged.peakContextTotal = ordered.compactMap(\.peakContextTotal).max()
        return merged
    }

    /// One session's weekly entry with the entries of the subprocess children
    /// it started added in (#26). The session keeps its own identity, times
    /// and context peaks (a child's context is not the session's); the usage
    /// and activity fields are summed exactly as `merged` sums them.
    public static func folding(_ children: [SessionSummary], into root: SessionSummary) -> SessionSummary {
        guard !children.isEmpty else { return root }
        return summed([root] + children, onto: root)
    }

    /// Sums the usage and activity fields of `ordered` onto a copy of `lead`.
    private static func summed(_ ordered: [SessionSummary], onto lead: SessionSummary) -> SessionSummary {
        var merged = lead
        merged.tokens = ordered.reduce(0) { $0 + $1.tokens }
        merged.cost = ordered.reduce(0) { $0 + $1.cost }
        merged.activeTime = ordered.reduce(0) { $0 + $1.activeTime }
        merged.cacheCreation = ordered.reduce(0) { $0 + $1.cacheCreation }
        merged.cacheRead = ordered.reduce(0) { $0 + $1.cacheRead }
        merged.inputTokens = ordered.reduce(0) { $0 + ($1.inputTokens ?? 0) }
        merged.hookBlocks = ordered.reduce(0) { $0 + $1.hookBlocks }
        merged.subagentsSpawned = ordered.reduce(0) { $0 + ($1.subagentsSpawned ?? 0) }
        merged.compactions = ordered.reduce(0) { $0 + $1.compactions }
        merged.toolCounts = ordered.reduce(into: [String: Int]()) { result, s in
            for (tool, count) in s.toolCounts { result[tool, default: 0] += count }
        }
        merged.turnCount = ordered.reduce(0) { $0 + $1.turnCount }
        let mergedModels = ordered.reduce(into: [String: Int]()) { result, s in
            for (model, tokens) in s.modelTokens ?? [:] { result[model, default: 0] += tokens }
        }
        merged.modelTokens = mergedModels.isEmpty ? nil : mergedModels
        return merged
    }

    /// The weekly browser's display order: Claude ranks by cost, other
    /// providers by tokens (Codex/Hermes costs are estimates), with stable
    /// deterministic tie-breaks so expanding one row never reshuffles others.
    public static func displayOrdered(_ summaries: [SessionSummary], providerIsClaude: Bool) -> [SessionSummary] {
        summaries.sorted { lhs, rhs in
            if providerIsClaude {
                if lhs.cost != rhs.cost { return lhs.cost > rhs.cost }
            } else {
                if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
            }
            if lhs.activeTime != rhs.activeTime { return lhs.activeTime > rhs.activeTime }
            if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
            if lhs.displayName != rhs.displayName {
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }
}
