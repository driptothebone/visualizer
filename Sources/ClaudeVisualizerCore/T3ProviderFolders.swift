#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// #194: T3 Code can run Claude Code with its own Claude folder
/// (`CLAUDE_CONFIG_DIR` set to a folder under `~/.t3/userdata/providers`).
/// Those folders are read together with the primary Claude folder, never
/// instead of it, and visualizer never writes to them.
///
/// A folder counts as a Claude folder by what it holds (a real `projects`
/// folder), not by its name. The listing is bounded: the `providers` folder
/// and one level below it, at most `maximumEntries` names each, no hidden
/// names, and no symbolic link anywhere on the way (`lstat`, as
/// `AntigravityRoots` does), so nothing outside T3 Code's folder is reached.
/// Only names and folder types are read: never a file's contents, never a
/// credential.
public enum T3ProviderFolders {
    /// T3 Code's provider folders, relative to the home folder.
    public static let relativePath = ".t3/userdata/providers"
    /// T3 Code's own folder, relative to the home folder.
    public static let t3RelativePath = ".t3"
    /// Names read per folder level.
    public static let maximumEntries = 64

    public static func providersFolder(home: URL) -> URL {
        home.appendingPathComponent(relativePath, isDirectory: true)
    }

    /// The Claude folders T3 Code keeps for itself: real folders directly
    /// under `providers`, or one level below, that hold a real `projects`
    /// folder. A folder that qualifies is not looked into further. Sorted by
    /// path, so the order is stable.
    public static func claudeHomes(home: URL) -> [URL] {
        var folder = home.standardizedFileURL
        for part in relativePath.split(separator: "/") {
            folder.appendPathComponent(String(part), isDirectory: true)
            guard isRealDirectory(folder.path) else { return [] }
        }
        var found: [URL] = []
        for name in names(in: folder) {
            let candidate = folder.appendingPathComponent(name, isDirectory: true)
            guard isRealDirectory(candidate.path) else { continue }
            if holdsProjects(candidate) {
                found.append(candidate)
                continue
            }
            for inner in names(in: candidate) {
                let nested = candidate.appendingPathComponent(inner, isDirectory: true)
                if isRealDirectory(nested.path), holdsProjects(nested) { found.append(nested) }
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    /// Whether `url` is inside T3 Code's provider folders. A string check on
    /// the standardized paths: it never touches the disk.
    public static func isProviderFolder(_ url: URL, home: URL) -> Bool {
        isInside(url, providersFolder(home: home))
    }

    /// Whether `url` is inside T3 Code's own folder (`~/.t3`), by its path or
    /// by where its links lead. visualizer never writes to such a folder.
    public static func isManagedByT3(_ url: URL, home: URL) -> Bool {
        let t3 = home.appendingPathComponent(t3RelativePath, isDirectory: true)
        if isInside(url, t3) { return true }
        return isInside(url.resolvingSymlinksInPath(), t3.resolvingSymlinksInPath())
    }

    /// `roots` without any folder that is `primary` or an earlier root, by
    /// where they lead (a folder reached through a link, a setting and the
    /// environment is one folder). The order is kept.
    public static func distinct(_ roots: [URL], excluding primary: URL?) -> [URL] {
        var seen = Set<String>()
        if let primary { seen.insert(canonicalPath(primary)) }
        var result: [URL] = []
        for root in roots where seen.insert(canonicalPath(root)).inserted {
            result.append(root.standardizedFileURL)
        }
        return result
    }

    /// The path a folder leads to, for comparing two folders.
    public static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// A short name for a T3 Code Claude folder: its path below `providers`
    /// (for example `claudeAgent`), or its last component when it is not
    /// below it.
    public static func instanceName(_ root: URL, home: URL) -> String {
        let base = providersFolder(home: home).standardizedFileURL.path + "/"
        let path = root.standardizedFileURL.path
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : root.lastPathComponent
    }

    private static func isInside(_ url: URL, _ folder: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let base = folder.standardizedFileURL.path
        return path == base || path.hasPrefix(base + "/")
    }

    private static func holdsProjects(_ folder: URL) -> Bool {
        isRealDirectory(folder.appendingPathComponent("projects", isDirectory: true).path)
    }

    private static func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("/") }
            .sorted()
            .prefix(maximumEntries)
            .map { $0 }
    }

    /// A folder that is not a symbolic link (`lstat`).
    static func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }
}
