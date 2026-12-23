import Foundation
import ClaudeVisualizerCore

/// Resolves file paths for Claude Code's data directory structure
@MainActor
enum PathResolver {

    /// The base Claude data directory (the primary folder): ~/.claude
    static var claudeHome: String {
        SourceRegistry.current.primary(.claude).root.path
    }

    /// Directory containing active session files (the primary folder's)
    static var sessionsDir: String {
        claudeHome + "/sessions"
    }

    /// Directory containing project conversation logs (the primary folder's)
    static var projectsDir: String {
        claudeHome + "/projects"
    }

    // MARK: - #194: T3 Code's own Claude folders

    /// T3 Code's own Claude folders, read for live sessions after the
    /// primary one (`SourceRegistry.claudeSessionHomes`).
    static var additionalClaudeHomes: [String] {
        SourceRegistry.current.t3ClaudeSources.map(\.root.path)
    }

    /// Every Claude folder whose live sessions are read, the primary first.
    static var claudeHomes: [String] { [claudeHome] + additionalClaudeHomes }

    /// The Claude folder each session was found in, for the sessions that
    /// are not in the primary folder. Kept after a session ends, so its
    /// transcript is still found when it is finalized; bounded by
    /// `beginSessionHomeScan`.
    private static var sessionHomes: [String: String] = [:]
    private static let sessionHomeCap = 2048

    /// Called once at the start of each full scan, before it notes the live
    /// sessions again: past the cap the notes are dropped and rebuilt.
    static func beginSessionHomeScan() {
        if sessionHomes.count > sessionHomeCap { sessionHomes.removeAll(keepingCapacity: true) }
    }

    /// Records the Claude folder a session's files are in.
    static func noteSessionHome(_ sessionId: String, home: String) {
        if home == claudeHome {
            sessionHomes.removeValue(forKey: sessionId)
        } else {
            sessionHomes[sessionId] = home
        }
    }

    /// The Claude folder a session's files are in: the one it was found in,
    /// else the primary folder.
    static func claudeHome(forSession sessionId: String) -> String {
        sessionHomes[sessionId] ?? claudeHome
    }

    /// The project logs folder of the Claude folder a session is in.
    static func projectsDir(forSession sessionId: String) -> String {
        claudeHome(forSession: sessionId) + "/projects"
    }

    /// A transcript path in one given Claude folder.
    static func jsonlPath(home: String, cwd: String, sessionId: String) -> String {
        "\(home)/projects/\(projectDirName(from: cwd))/\(sessionId).jsonl"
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

    /// Returns the full path to a session's JSONL conversation log, in the
    /// Claude folder the session was found in (#194).
    static func jsonlPath(cwd: String, sessionId: String) -> String {
        jsonlPath(home: claudeHome(forSession: sessionId), cwd: cwd, sessionId: sessionId)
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
