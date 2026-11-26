import Foundation

public enum PathFormatting {
    /// Longest project directory name Claude Code writes before it cuts the
    /// name and appends a hash.
    public static let claudeProjectDirNameLimit = 200

    /// Transforms a working directory path into the project directory name
    /// that Claude Code uses under ~/.claude/projects/ (#151).
    ///
    /// Claude Code's own rule (its bundled `sanitizePath`, checked in 2.1.319
    /// to 2.1.323): every UTF-16 code unit that is not an ASCII letter or
    /// digit becomes `-` (`.`, `_`, space and any other punctuation; a
    /// non-ASCII character one `-` per UTF-16 unit, so an emoji gives two).
    /// A result over 200 units keeps its first 200, then `-` and the base-36
    /// magnitude of a 32-bit `h = h * 31 + unit` hash of the ORIGINAL path.
    /// Example: "/srv/u/.t3/worktrees/x" → "-srv-u--t3-worktrees-x".
    public static func claudeProjectDirName(from cwd: String) -> String {
        let units = cwd.utf16
        var name = String.UnicodeScalarView()
        name.reserveCapacity(min(units.count, claudeProjectDirNameLimit))
        for unit in units.prefix(claudeProjectDirNameLimit) {
            name.append(isASCIIAlphanumeric(unit) ? Unicode.Scalar(UInt8(unit)) : "-")
        }
        guard units.count > claudeProjectDirNameLimit else { return String(name) }
        return String(name) + "-" + String(claudeProjectDirHash(cwd).magnitude, radix: 36)
    }

    /// Claude Code's 32-bit string hash (`h = (h << 5) - h + unit | 0` over
    /// the UTF-16 units), used only for over-long project directory names.
    static func claudeProjectDirHash(_ text: String) -> Int32 {
        var hash: Int32 = 0
        for unit in text.utf16 {
            hash = (hash &<< 5) &- hash &+ Int32(unit)
        }
        return hash
    }

    private static func isASCIIAlphanumeric(_ unit: UInt16) -> Bool {
        (unit >= 0x30 && unit <= 0x39) || (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A)
    }

    /// Converts a directory name to a title-cased display name.
    public static func worktreeDisplayName(from cwd: String) -> String {
        let name = (cwd as NSString).lastPathComponent
        return name
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    /// The project label a usage-ledger fact carries (s127): the working
    /// directory's last path component — the same name the weekly archive's
    /// session summaries use — or `tmp` for any macOS temporary directory, so
    /// throwaway SDK scratch dirs collapse into one label instead of one random
    /// name each. Nil when there is no usable name; never a path.
    public static func projectLabel(fromWorkingDirectory cwd: String) -> String? {
        let path = (cwd as NSString).standardizingPath
        let isTemporary = path == "/tmp" || path == "/private/tmp"
            || path.hasPrefix("/tmp/") || path.hasPrefix("/private/tmp/")
            || ((path.hasPrefix("/var/folders/") || path.hasPrefix("/private/var/folders/")) && path.contains("/T"))
        if isTemporary { return "tmp" }
        let name = (path as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != "/", name.count <= 200,
              name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return name
    }

    // MARK: - Git dir string resolution (F-097 item 6)
    //
    // The filesystem walk stays in the app's PathResolver; these pure string
    // rules resolve git directories without inferring parent-child relationships.

    /// Resolves a `.git` FILE's `gitdir:` reference (a worktree or submodule
    /// checkout) to an absolute git-dir path. Relative references resolve
    /// against the directory holding the `.git` file. Returns nil when the
    /// content carries no `gitdir:` line or an empty path.
    public static func gitDirReference(fromDotGitFileContent content: String, relativeToDirectory dir: URL) -> String? {
        let prefix = "gitdir:"
        guard let line = content
            .components(separatedBy: .newlines)
            .first(where: { $0.lowercased().hasPrefix(prefix) }) else {
            return nil
        }
        let rawPath = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawPath.isEmpty else { return nil }
        let url = rawPath.hasPrefix("/")
            ? URL(fileURLWithPath: rawPath)
            : dir.appendingPathComponent(rawPath)
        return url.standardizedFileURL.path
    }

    /// All worktrees of one repo share a common dir: a git dir of the form
    /// `<main>/.git/worktrees/<name>` maps to `<main>/.git`; a main checkout's
    /// git dir is already the common dir.
    public static func gitCommonDir(fromGitDir gitDir: String) -> String {
        let marker = "/.git/worktrees/"
        if let range = gitDir.range(of: marker) {
            return String(gitDir[..<range.lowerBound]) + "/.git"
        }
        return gitDir
    }

    /// A worktree's git dir lives under `.../worktrees/<name>`; the main
    /// working directory's does not.
    public static func isWorktreeGitDir(_ gitDir: String) -> Bool {
        gitDir.contains("/worktrees/")
    }
}

