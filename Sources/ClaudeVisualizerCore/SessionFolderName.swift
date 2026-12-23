import Foundation

/// #206: the name a session row may take from its working folder, when
/// neither T3 Code nor the tool gave the session a title. A folder a person
/// named is a name ("visualizer"); a folder a tool made for one session is
/// not: a dated folder, a hash and a worktree folder say nothing, so they are
/// never a row's title. Path text only: nothing is read from disk, and this
/// never decides which project the usage belongs to.
public enum SessionFolderName {
    /// The folder's own name; for a worktree folder the repository folder it
    /// was made for, when the path says so; nil when the path holds no name.
    public static func label(forWorkingDirectory cwd: String) -> String? {
        let parts = cwd.split(separator: "/").map(String.init)
        guard let last = parts.last, !last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let holder = parts.dropLast()
        // T3 Code's own folders: `.t3/scratch/<one session>`, and
        // `.t3/worktrees/<repository folder>/<worktree>`.
        if holder.suffix(2) == [".t3", "scratch"] { return nil }
        // `<repository>/.<tool>/worktrees/<worktree>`, as Claude Code makes
        // them. The home folder is no repository: its name is the account's.
        if holder.count >= 3, holder.last == "worktrees", let tool = holder.dropLast().last,
           tool.hasPrefix("."), tool != ".t3" {
            let repository = holder.dropLast(2)
            return "/" + repository.joined(separator: "/") == NSHomeDirectory() ? nil : repository.last.flatMap(named)
        }
        if holder.count >= 2, holder[holder.count - 2] == "worktrees",
           holder.dropLast(2).last == ".t3" || hasWorktreeFingerprint(last) {
            return named(holder[holder.count - 1])
        }
        return named(last)
    }

    /// The label of a row with no name at all, as the projection words it.
    public static func generic(provider: String) -> String {
        switch provider {
        case "claude": return "Claude session"
        case "codex": return "Codex session"
        case "hermes": return "Hermes session"
        case "opencode": return "OpenCode session"
        case "antigravity": return "Antigravity session"
        default: return "Session"
        }
    }

    private static func named(_ name: String) -> String? { isGenerated(name) ? nil : name }

    /// #206: a title a row may show: T3 Code's thread title or the tool's own
    /// (Claude Code's custom or generated title, Codex's thread name),
    /// trimmed. nil when it is empty or nothing but one generated name (a
    /// hash, an ID, a dated or worktree folder name), so the row falls back
    /// to the next name. A title with words in it is the person's or the
    /// tool's text and is kept as written: "2026-12-21 notes" is a title.
    public static func title(_ candidate: String?) -> String? {
        guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        if !trimmed.contains(where: \.isWhitespace), isGenerated(trimmed) { return nil }
        return trimmed
    }

    /// #206: a tool's own title as a live row shows it, on the Mac and the
    /// Linux collector alike: `title`, then cut before a private path
    /// (`T3DashboardTitles.shareable`). Worked out once when it is read.
    public static func toolTitle(_ raw: String?) -> String? {
        title(raw).flatMap(T3DashboardTitles.shareable)
    }

    /// A name a tool generated: it starts with a full date (`2026-12-21`,
    /// `2026.12.21`, `2026_12_21`), is made of hex groups (a hash, a UUID,
    /// `t3-1a2b3c4d`, in either case), or ends in the fingerprint T3 Code
    /// gives its worktree folders.
    static func isGenerated(_ name: String) -> Bool {
        if name.range(of: #"^(19|20)\d{2}([-._])(0[1-9]|1[0-2])\2(0[1-9]|[12]\d|3[01])(?!\d)"#, options: .regularExpression) != nil {
            return true
        }
        if hasWorktreeFingerprint(name) { return true }
        let bare = name.lowercased().hasPrefix("t3-") ? String(name.dropFirst(3)) : name
        guard bare.range(of: #"^[0-9a-fA-F]{7,}(-[0-9a-fA-F]{4,})*$"#, options: .regularExpression) != nil else { return false }
        // Eight hex characters or more are a hash even without a digit
        // ("deadbeefcafe"); a seven-character one (a short commit) mixes
        // digits and letters, so a plain number or a word stays a name.
        let first = bare.prefix { $0 != "-" }
        return first.count >= 8 || (first.contains(where: \.isNumber) && first.contains(where: \.isLetter))
    }

    /// `<branch>-<16 hex digits>`, with `-2`, `-3` … when that folder existed
    /// (`T3WorktreeEvidence`).
    private static func hasWorktreeFingerprint(_ name: String) -> Bool {
        name.range(of: #"-[0-9a-fA-F]{16}(-\d+)?$"#, options: .regularExpression) != nil
    }
}

/// #206: the names Codex itself gave its sessions (`thread_name` in
/// `session_index.jsonl`), read again only when that file changed. A live
/// row shows it before its folder's name; nothing else of the file is kept.
public final class CodexThreadNames: @unchecked Sendable {
    static let maximumBytes = 8 * 1024 * 1024
    private let lock = NSLock()
    private var files: [String: (size: Int, modified: Date, names: [String: String])] = [:]

    public init() {}

    /// `codexFolder` is the folder that holds `session_index.jsonl`.
    public func name(sessionID: String, codexFolder: String) -> String? {
        names(sessionIDs: [sessionID], codexFolder: codexFolder)[sessionID]
    }

    /// The names of `sessionIDs` in one Codex folder, with one `stat` of its
    /// index on a warm scan. A session without a usable name
    /// (`SessionFolderName.title`) is left out.
    public func names(sessionIDs: [String], codexFolder: String) -> [String: String] {
        guard !sessionIDs.isEmpty else { return [:] }
        let path = (codexFolder as NSString).appendingPathComponent("session_index.jsonl")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue,
              let modified = attributes[.modificationDate] as? Date else { return [:] }
        lock.lock(); defer { lock.unlock() }
        let names: [String: String]
        if let known = files[path], known.size == size, known.modified == modified {
            names = known.names
        } else {
            var read: [String: String] = [:]
            for row in UsageSessionMetadata.objects(URL(fileURLWithPath: path), maximumBytes: Self.maximumBytes, tail: false) {
                if let id = row["id"] as? String,
                   let name = SessionFolderName.title(UsageSessionMetadata.cleanTitle(row["thread_name"])) { read[id] = name }
            }
            files[path] = (size, modified, read)
            names = read
        }
        return sessionIDs.reduce(into: [String: String]()) { result, id in
            if let name = names[id] { result[id] = name }
        }
    }
}
