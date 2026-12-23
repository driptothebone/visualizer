import Foundation

/// Readable names for sessions that would otherwise share one label.
///
/// Every provider (Claude Code, Codex, Hermes, OpenCode, peer rows) can show
/// two live sessions with the same visible name: two Claude sessions in one
/// folder, two Hermes conversations with one title. Opaque hash prefixes made
/// those rows unreadable and Blob World truncated the label down to the hash.
/// Instead the earliest session keeps the plain name and later ones get a
/// trailing ordinal ("visualizer 2"), which Blob World's truncation preserves.
public enum SessionLabelDisambiguator {
    public struct Item: Equatable, Sendable {
        public let key: String
        public let label: String
        public let startedAt: Date?

        public init(key: String, label: String, startedAt: Date? = nil) {
            self.key = key
            self.label = label
            self.startedAt = startedAt
        }
    }

    /// The ordinal (2, 3, …) for each key whose label collides, keyed by `key`.
    /// Unique labels and the earliest member of each collision get no entry.
    /// Comparison ignores case and surrounding whitespace; ordering is by start
    /// time, then key, so the assignment is stable across refreshes.
    public static func ordinals(_ items: [Item]) -> [String: Int] {
        var groups: [String: [Item]] = [:]
        for item in items {
            let normalized = item.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            groups[normalized, default: []].append(item)
        }
        var result: [String: Int] = [:]
        for (_, members) in groups where members.count > 1 {
            let ordered = members.sorted { a, b in
                switch (a.startedAt, b.startedAt) {
                case let (x?, y?) where x != y: return x < y
                case (_?, nil): return true
                case (nil, _?): return false
                default: return a.key < b.key
                }
            }
            for (index, item) in ordered.enumerated() where index > 0 {
                result[item.key] = index + 1
            }
        }
        return result
    }

    /// One live root row of a machine's own list, as its reader named it.
    public struct LiveRow: Equatable, Sendable {
        public let provider: String
        public let id: String
        /// The name the row shows before any ordinal.
        public let name: String
        /// The name is shown exactly as it is: T3 Code's thread title, or
        /// "Session" where T3's title is known but cannot be shown. Such a row
        /// is never numbered and never makes another row numbered.
        public let keepsExactName: Bool
        public let startedAt: Date?

        public init(provider: String, id: String, name: String, keepsExactName: Bool, startedAt: Date?) {
            self.provider = provider
            self.id = id
            self.name = name
            self.keepsExactName = keepsExactName
            self.startedAt = startedAt
        }
    }

    /// The `liveRowOrdinals` key of a row: ids are only unique per tool.
    public static func liveRowKey(provider: String, id: String) -> String { provider + "\u{1F}" + id }

    /// The ordinals of one machine's live rows across every tool, by
    /// `liveRowKey`: the one rule of the Mac's scanner and the Linux
    /// collector (#178).
    public static func liveRowOrdinals(_ rows: [LiveRow]) -> [String: Int] {
        ordinals(rows.filter { !$0.keepsExactName }.map {
            Item(key: liveRowKey(provider: $0.provider, id: $0.id), label: $0.name, startedAt: $0.startedAt)
        })
    }

    /// Labels with ordinals applied, keyed by `key`.
    public static func labels(_ items: [Item]) -> [String: String] {
        let ordinals = ordinals(items)
        var result: [String: String] = [:]
        for item in items {
            result[item.key] = ordinals[item.key].map { "\(item.label) \($0)" } ?? item.label
        }
        return result
    }
}
