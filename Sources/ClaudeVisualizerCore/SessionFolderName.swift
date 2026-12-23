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

    /// A name a tool generated: it starts with a full date, is made of hex
    /// groups (a hash, a UUID, `t3-1a2b3c4d`), or ends in the fingerprint T3
    /// Code gives its worktree folders.
    static func isGenerated(_ name: String) -> Bool {
        if name.range(of: #"^(19|20)\d{2}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])(?!\d)"#, options: .regularExpression) != nil {
            return true
        }
        if hasWorktreeFingerprint(name) { return true }
        let bare = name.lowercased().hasPrefix("t3-") ? String(name.dropFirst(3)) : name
        // At least one digit: "facade" and "deadbeef" can be real names.
        return bare.range(of: #"^[0-9a-fA-F]{8,}(-[0-9a-fA-F]{4,})*$"#, options: .regularExpression) != nil
            && bare.contains(where: \.isNumber)
    }

    /// `<branch>-<16 hex digits>`, with `-2`, `-3` … when that folder existed
    /// (`T3WorktreeEvidence`).
    private static func hasWorktreeFingerprint(_ name: String) -> Bool {
        name.range(of: #"-[0-9a-f]{16}(-\d+)?$"#, options: .regularExpression) != nil
    }
}

/// #206: the names Codex itself gave its sessions (`thread_name` in
/// `session_index.jsonl`), read again only when that file changed. Used for a
/// live row whose folder is no name; nothing else of the file is kept.
public final class CodexThreadNames: @unchecked Sendable {
    static let maximumBytes = 8 * 1024 * 1024
    private let lock = NSLock()
    private var files: [String: (size: Int, modified: Date, names: [String: String])] = [:]

    public init() {}

    /// `codexFolder` is the folder that holds `session_index.jsonl`.
    public func name(sessionID: String, codexFolder: String) -> String? {
        let path = (codexFolder as NSString).appendingPathComponent("session_index.jsonl")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let known = files[path], known.size == size, known.modified == modified { return known.names[sessionID] }
        var names: [String: String] = [:]
        for row in UsageSessionMetadata.objects(URL(fileURLWithPath: path), maximumBytes: Self.maximumBytes, tail: false) {
            if let id = row["id"] as? String, let name = UsageSessionMetadata.cleanTitle(row["thread_name"]) { names[id] = name }
        }
        files[path] = (size, modified, names)
        return names[sessionID]
    }
}
