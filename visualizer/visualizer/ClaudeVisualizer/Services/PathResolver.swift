import Foundation
import ClaudeVisualizerCore

/// Resolves file paths for Claude Code's data directory structure
@MainActor
enum PathResolver {

    /// The base Claude data directory: ~/.claude
    static var claudeHome: String {
        SourceRegistry.current.primary(.claude).root.path
    }

    /// Directory containing active session files
    static var sessionsDir: String {
        claudeHome + "/sessions"
    }

    /// Directory containing project conversation logs
    static var projectsDir: String {
        claudeHome + "/projects"
    }

    /// Transforms a working directory path into the project directory name
    /// that Claude Code uses under ~/.claude/projects/
    ///
    /// Claude Code's rule, shared with the Linux collector in Core (#151):
    /// every character that is not an ASCII letter or digit becomes `-`
    /// (dots included), and over-long names get Claude's hash suffix.
    /// Example: "/Users/example/Projects/my project" → "-Users-example-Projects-my-project"
    static func projectDirName(from cwd: String) -> String {
        PathFormatting.claudeProjectDirName(from: cwd)
    }

    /// Returns the full path to a session's JSONL conversation log
    static func jsonlPath(cwd: String, sessionId: String) -> String {
        let dirName = projectDirName(from: cwd)
        return "\(projectsDir)/\(dirName)/\(sessionId).jsonl"
    }

    // MARK: - Git Worktree Detection

    /// The memo caches are keyed by CWD with nothing evicting per-key (a CWD
    /// is not a session), and the app runs for weeks — so they are BOUNDED
    /// instead (F-095): past the cap the whole cache is dropped and lazily
    /// rebuilt, which is correct because entries are pure recomputable memos.
    private static let cacheCap = 256

    /// Cache of CWD → git common dir (nil = not a git repo or detection failed)
    private static var gitCommonDirCache: [String: String?] = [:]

    /// Returns the git common directory for a CWD, or nil if not a git repo.
    /// All worktrees of the same repo share the same common dir.
    /// Results are cached — git repos don't move during runtime.
    static func gitCommonDir(for cwd: String) -> String? {
        if let cached = gitCommonDirCache[cwd] {
            return cached
        }
        let result = gitDir(for: cwd).map(PathFormatting.gitCommonDir(fromGitDir:))
        if gitCommonDirCache.count >= cacheCap {
            gitCommonDirCache.removeAll(keepingCapacity: true)
        }
        gitCommonDirCache[cwd] = result
        return result
    }

    /// Cache of CWD → isWorktree result
    private static var isWorktreeCache: [String: Bool] = [:]

    /// Returns true if the CWD is a git worktree (not the main working directory).
    /// Main workdir: `git rev-parse --git-dir` returns `<cwd>/.git`
    /// Worktree: returns `<main>/.git/worktrees/<name>`
    /// Results are cached.
    static func isWorktree(cwd: String) -> Bool {
        if let cached = isWorktreeCache[cwd] {
            return cached
        }
        if isWorktreeCache.count >= cacheCap {
            isWorktreeCache.removeAll(keepingCapacity: true)
        }
        guard let gitDir = gitDir(for: cwd) else {
            isWorktreeCache[cwd] = false
            return false
        }
        let result = PathFormatting.isWorktreeGitDir(gitDir)
        isWorktreeCache[cwd] = result
        return result
    }

    /// Converts a directory name to a display name:
    /// "content_intelligence" → "Content Intelligence"
    static func worktreeDisplayName(from cwd: String) -> String {
        PathFormatting.worktreeDisplayName(from: cwd)
    }

    private static func gitDir(for cwd: String) -> String? {
        let fm = FileManager.default
        var url = URL(fileURLWithPath: cwd, isDirectory: true).standardizedFileURL

        while true {
            let dotGit = url.appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) {
                if isDirectory.boolValue {
                    return dotGit.standardizedFileURL.path
                }
                if let data = fm.contents(atPath: dotGit.path),
                   let content = String(data: data, encoding: .utf8) {
                    // Pure string resolution lives in Core (F-097 item 6).
                    return PathFormatting.gitDirReference(fromDotGitFileContent: content, relativeToDirectory: url)
                }
            }

            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { return nil }
            url = parent
        }
    }
}
