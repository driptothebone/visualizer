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
/// Folding is for showing a week only (the weekly list and the Markdown
/// report). What is stored, this week's file and the weekly archive, keeps
/// every session's own entry with the parent it names: the usage ledger and
/// the history importers read those ids, projects and amounts.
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

    /// The entry each child is shown under. As `owners`, except that a child
    /// with a name never goes under an entry without one: the weekly list does
    /// not show a nameless entry, so the child would vanish with it. It goes
    /// under its highest named ancestor, or stays an entry of its own.
    static func displayOwners(of summaries: [SessionSummary]) -> [String: String] {
        let all = owners(of: summaries)
        guard !all.isEmpty else { return all }
        let nameless = Set(summaries.filter(\.hasNoDisplayName).map(\.id))
        var kept = summaries
        var named = all
        while true {
            let tops = nameless.intersection(kept.map(\.id)).filter { named[$0] == nil }
            if tops.isEmpty { break }
            kept.removeAll { tops.contains($0.id) }
            named = owners(of: kept)
        }
        // What is left without a named ancestor folds only if nameless itself.
        return named.merging(all.filter { nameless.contains($0.key) }) { current, _ in current }
    }

    /// The entries with each parent that has no entry of its own replaced by
    /// the row it is shown under now (`rows`: id to row id). While two
    /// sessions share a folder only the older one has a row, so a finished
    /// child of the newer one goes under that row; the same for a parent that
    /// changed its id with `/clear`. For showing the running week only.
    public static func relinked(_ summaries: [SessionSummary], toRows rows: [String: String]) -> [SessionSummary] {
        let ids = Set(summaries.map(\.id))
        return summaries.map { summary in
            guard let parent = summary.subprocessParentId, !ids.contains(parent),
                  let row = rows[parent], row != summary.id else { return summary }
            var copy = summary
            copy.subprocessParentId = row
            return copy
        }
    }

    /// The week's entries with every child folded into the entry it goes
    /// under. Order is kept; entries that fold disappear. For display only.
    public static func folded(_ summaries: [SessionSummary]) -> [SessionSummary] {
        let owners = displayOwners(of: summaries)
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
