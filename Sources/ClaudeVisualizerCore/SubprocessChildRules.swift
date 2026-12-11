import Foundation

/// Claude Code sessions that another Claude Code session started as a
/// subprocess (#15), for example a script run from a session's shell that
/// starts `claude` several times, each in a fresh temporary folder.
///
/// Such a child's own live record says nothing about it: `kind` is
/// `interactive` and the `entrypoint` is the parent's. Its transcript names
/// the parent in a `derived-from` record:
/// `{"type":"derived-from","sessions":[{"type":"claude_code_session","id":"<parent session id>","via":"subprocess"}]}`.
/// Claude Code rewrites that record whenever the list grows (the newest one
/// holds the whole list). Other `via` values (`launch`, `clear`) and
/// entries of another `type` (`unknown`, no id) do not make a child.
///
/// A child whose parent is a listed session is not a session of its own: it
/// is listed under that parent the way a same-folder headless child is (a
/// `process` agent, its usage in the parent's totals), on the Mac and in the
/// Linux collector. A child whose parent is not listed stays a normal
/// session. The folder name never decides.
public enum SubprocessChildRules {
    /// The record type and the values that make a subprocess child.
    public static let recordType = "derived-from"
    static let sessionType = "claude_code_session"
    static let subprocessVia = "subprocess"

    /// The parent session id a `derived-from` record names as having
    /// started this session as a subprocess, or nil when the record names
    /// none (wrong record type, another `via`, an unknown parent).
    public static func parentSessionId(derivedFrom json: [String: Any]) -> String? {
        guard json["type"] as? String == recordType,
              let sessions = json["sessions"] as? [Any] else { return nil }
        for case let entry as [String: Any] in sessions {
            guard entry["type"] as? String == sessionType,
                  entry["via"] as? String == subprocessVia,
                  let id = entry["id"] as? String else { continue }
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// One listed Claude Code run.
    public struct Run: Equatable {
        /// The row's id (its transcript's session id).
        public let id: String
        /// Every session id this row is known as: its own and the one its
        /// live record names, when Claude Code rotated it onto a newer
        /// transcript (`/clear`).
        public let knownAs: [String]
        /// The parent its transcript's `derived-from` record names.
        public let parentSessionId: String?

        public init(id: String, knownAs: [String] = [], parentSessionId: String?) {
            self.id = id
            self.knownAs = knownAs
            self.parentSessionId = parentSessionId
        }
    }

    /// For each run that is a subprocess child of another listed run, the id
    /// of the run it is listed under: its parent, or the first ancestor that
    /// is not a listed child itself. Runs whose parent is not listed, names
    /// the run itself, or whose chain of parents loops are not in the map
    /// (they stay top-level).
    public static func owners(_ runs: [Run]) -> [String: String] {
        var rowFor: [String: String] = [:]
        for run in runs {
            for name in [run.id] + run.knownAs where !name.isEmpty {
                if rowFor[name] == nil || name == run.id { rowFor[name] = run.id }
            }
        }
        var parentRow: [String: String] = [:]
        for run in runs {
            guard let parent = run.parentSessionId, let row = rowFor[parent], row != run.id else { continue }
            parentRow[run.id] = row
        }
        var owners: [String: String] = [:]
        for run in runs {
            guard var current = parentRow[run.id] else { continue }
            var seen: Set<String> = [run.id]
            var looped = false
            while let next = parentRow[current] {
                guard seen.insert(current).inserted else { looped = true; break }
                current = next
            }
            if !looped, !seen.contains(current) { owners[run.id] = current }
        }
        return owners
    }

    /// Display names for the children listed under one parent, continuing
    /// that parent's `Headless agent N` numbering after its `existing`
    /// same-folder children (`SameCwdGrouping.nameClaudeChildren`).
    public static func childNames(_ children: [(id: String, pid: Int, startedAt: Date)],
                                  after existing: Int) -> [String: String] {
        let named = SameCwdGrouping.nameClaudeChildren(children.map {
            .init(id: $0.id, pid: $0.pid, startedAt: $0.startedAt)
        })
        return Dictionary(uniqueKeysWithValues: named.enumerated().map { index, child in
            (child.id, "Headless agent \(existing + index + 1)")
        })
    }
}
