import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Names for one generation of the legacy state file. Older servers serve it
/// as-is and must never see names, even when sharing is enabled.
public struct T3DashboardTitles: Codable, Sendable {
    public static let fileName = "dashboard-titles/state-t3-titles.json"
    /// Hard write/read limit for the UTF-8 JSON, also enforced by dashboard/server.py.
    public static let maximumBytes = 512 * 1024

    public struct Entry: Codable, Sendable {
        public let provider: String
        public let id: String
        private let title: String?
        private let ordinary: String?
        private let children: [String: String]?
        private let scope: HermesConversationMetadata?

        public init(provider: String, id: String, title: String? = nil, ordinary: String? = nil,
                    children: [String: String] = [:], scope: HermesConversationMetadata? = nil) {
            self.provider = provider
            self.id = id
            self.title = title
            self.ordinary = ordinary
            self.children = children.isEmpty ? nil : children
            self.scope = scope
        }

        fileprivate func apply(to row: inout [String: Any]) -> Bool {
            var changed = false
            if let title, T3ThreadTitles.canName(provider: provider, sessionID: id), T3DashboardTitles.allowsTitle(title) {
                row["displayName"] = title
                row["displayNameSource"] = "t3"
                changed = true
            } else if title == nil, let ordinary, T3DashboardTitles.allowsTitle(ordinary) {
                row["displayName"] = ordinary
                row.removeValue(forKey: "displayNameSource")
                changed = true
            }
            if provider == "hermes", let safe = scope?.forPeer(shareSessionNames: true),
               let generic = row["hermesConversation"] as? [String: Any],
               let bytes = try? JSONSerialization.data(withJSONObject: generic),
               let base = try? JSONDecoder().decode(HermesConversationMetadata.self, from: bytes),
               base.profileID == safe.profileID, base.kind == safe.kind, base.ordinal == safe.ordinal,
               let named = try? JSONEncoder().encode(safe), let block = try? JSONSerialization.jsonObject(with: named) {
                row["displayName"] = safe.rowName
                row["hermesConversation"] = block
                changed = true
            }
            // The generation-matched export's child roster is the shared bound:
            // restore only its rows, regardless of the size of the bounded map.
            if let children, var rows = row["children"] as? [[String: Any]] {
                for index in rows.indices {
                    guard rows[index]["provider"] as? String == provider,
                          let id = rows[index]["id"] as? String, let name = children[id],
                          T3DashboardTitles.allowsTitle(name) else { continue }
                    rows[index]["displayName"] = name
                    rows[index].removeValue(forKey: "displayNameSource")
                    changed = true
                }
                row["children"] = rows
            }
            return changed
        }
    }

    private let stateSHA256: String
    private let titles: [Entry]

    public init(state: Data, titles: [Entry]) {
        stateSHA256 = Self.digest(state)
        self.titles = titles
    }

    public static func allowsTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && title.utf8.count <= 256
            && DashboardSafeLabel.allows(title) && DashboardSafeLabel.allows(trimmed)
            && !title.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// #206: the form of a session title that may leave this process: the
    /// title itself when `allowsTitle` accepts it, else what is left without
    /// the part that reads as a path. A title that starts with a slash
    /// command ("/review the parser") loses the slash; one that names a path
    /// further on is cut before it. nil when nothing safe is left, so a row
    /// falls back to its ordinary name. The result always passes
    /// `allowsTitle`, which every reader (older ones too) still applies.
    public static func shareable(_ title: String) -> String? {
        if allowsTitle(title) { return title }
        guard title.utf8.count <= 256,
              !title.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        var words = title.split(whereSeparator: \.isWhitespace).map(String.init)
        if let first = words.first, first.range(of: #"^/[A-Za-z][A-Za-z0-9:_-]*$"#, options: .regularExpression) != nil {
            words[0] = String(first.dropFirst())
        }
        // Everything from the first path on is dropped, not only that word: a
        // path may hold spaces, and its tail is as private as its head.
        var kept: [String] = []
        for word in words {
            guard !word.contains("\\"), !word.contains("~/"),
                  word.range(of: #"(^|[^A-Za-z0-9])/[^/\s]"#, options: .regularExpression) == nil,
                  DashboardSafeLabel.allows(word) else { break }
            kept.append(word)
        }
        guard kept.contains(where: { $0.contains(where: \.isLetter) }) else { return nil }
        let result = kept.joined(separator: " ") + (kept.count < words.count ? "…" : "")
        return allowsTitle(result) ? result : nil
    }

    public static func isProvider(_ provider: String?) -> Bool {
        provider == "claude" || provider == "codex" || provider == "opencode" || provider == "antigravity"
    }

    public func applying(to state: Data) -> Data? {
        guard !titles.isEmpty, titles.count <= 64, stateSHA256 == Self.digest(state),
              var root = (try? JSONSerialization.jsonObject(with: state)) as? [String: Any],
              var sessions = root["sessions"] as? [[String: Any]], sessions.count <= 64 else { return nil }
        let byProvider = Dictionary(grouping: titles, by: \.provider)
        var changed = false
        for index in sessions.indices {
            guard sessions[index]["role"] as? String == "session",
                  let provider = sessions[index]["provider"] as? String,
                  let id = sessions[index]["id"] as? String,
                  let matches = byProvider[provider]?.filter({ $0.id == id }), matches.count == 1 else { continue }
            changed = matches[0].apply(to: &sessions[index]) || changed
        }
        guard changed else { return nil }
        root["sessions"] = sessions
        return try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func digest(_ state: Data) -> String {
        SHA256.hash(data: state).map { String(format: "%02x", $0) }.joined()
    }
}

extension SessionFolderName {
    /// #206: a tool's own title as a live row shows it, on the Mac and the
    /// Linux collector alike: `title`, then cut before a private path
    /// (`T3DashboardTitles.shareable`). Worked out once when it is read.
    public static func toolTitle(_ raw: String?) -> String? {
        title(raw).flatMap(T3DashboardTitles.shareable)
    }
}
