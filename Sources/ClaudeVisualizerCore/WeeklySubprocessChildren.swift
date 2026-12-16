import Foundation

/// Claude Code subprocess children in weekly history (#26).
///
/// The live list puts a session that another listed session started as a
/// subprocess under that session: it is not a session of its own, and its
/// usage counts in the parent's totals (#15, `SubprocessChildRules`). Weekly
/// history keeps that after the child exits. A finished child's entry goes
/// under its parent's entry, whether the parent is still running or finished
/// earlier this week, and it adds nothing to the week's session count. A
/// child whose parent is nowhere in this week's history stays an entry of its
/// own, as it stays a row of its own in the live list.
///
/// Sessions that only share a folder are separate sessions here: each is
/// its own entry and counts once.
public enum WeeklySubprocessChildren {
    /// For each entry that folds into another, the id of the entry it goes
    /// under: its parent, or the parent's own parent when that is a child too.
    /// `live` adds the sessions running now, with the parent each names, so a
    /// finished child of a running session folds too. Same owner rule as the
    /// live list.
    public static func owners(of summaries: [SessionSummary],
                              live: [SubprocessChildRules.Run] = []) -> [String: String] {
        SubprocessChildRules.owners(summaries.map {
            SubprocessChildRules.Run(id: $0.id, parentSessionId: $0.subprocessParentId)
        } + live)
    }

    /// The week's entries with every child folded into the entry it goes
    /// under. Order is kept; entries that fold disappear.
    public static func folded(_ summaries: [SessionSummary]) -> [SessionSummary] {
        let owners = owners(of: summaries)
        guard !owners.isEmpty else { return summaries }
        var children: [String: [SessionSummary]] = [:]
        for summary in summaries {
            if let owner = owners[summary.id] { children[owner, default: []].append(summary) }
        }
        var folded: [SessionSummary] = []
        var seen: Set<String> = []
        for summary in summaries where owners[summary.id] == nil {
            // A session stored twice (finished, then resumed) keeps both
            // entries as before; its children are added to the first only.
            let isFirst = seen.insert(summary.id).inserted
            folded.append(isFirst
                ? SessionSummaryMerging.folding(children[summary.id] ?? [], into: summary)
                : summary)
        }
        return folded
    }

    /// The sessions the week counts: every finished or running session that
    /// does not go under another session of the week. `live` holds every
    /// running Claude Code session before any grouping, with the parent its
    /// transcript names, so a running child counts as little as a finished
    /// one, and sessions that share a folder count once each.
    public static func sessionIds(closed: [SessionSummary],
                                  live: [SubprocessChildRules.Run]) -> Set<String> {
        let owners = owners(of: closed, live: live)
        return Set((closed.map(\.id) + live.map(\.id)).filter { owners[$0] == nil })
    }
}
