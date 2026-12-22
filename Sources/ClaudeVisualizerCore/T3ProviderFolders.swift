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
/// Only names and folder types are read there: never a file's contents,
/// never a credential.
///
/// A Claude or Codex instance can also have its own folder anywhere
/// (`homePath` in T3 Code's settings). Those are read from the settings file
/// as `configured(settingsURL:home:)` says: only each instance's driver and
/// home path are decoded.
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

    // MARK: Folders named in T3 Code's settings

    /// A T3 Code folder visualizer reads: a short name (the instance id, or
    /// the path below `providers`) and where it is.
    public struct Home: Equatable, Sendable {
        public let name: String
        public let root: URL
        public init(name: String, root: URL) {
            self.name = name
            self.root = root.standardizedFileURL
        }
    }

    /// The folders T3 Code's own settings name for its Claude and Codex
    /// instances (`providerInstances.<id>.config.homePath`).
    public struct Configured: Equatable, Sendable {
        public var claude: [Home] = []
        public var codex: [Home] = []
        public init(claude: [Home] = [], codex: [Home] = []) {
            self.claude = claude
            self.codex = codex
        }
    }

    /// T3 Code's settings file (`~/.t3/userdata/settings.json`).
    public static func settingsURL(home: URL) -> URL {
        home.appendingPathComponent(".t3/userdata/settings.json", isDirectory: false)
    }

    /// T3 Code's driver kinds for Claude Code and Codex.
    static let claudeDriver = "claudeAgent"
    static let codexDriver = "codex"
    /// Far above any settings file T3 Code writes; a bigger one is not read.
    static let maximumSettingsBytes = 4 << 20
    static let maximumInstances = 64
    static let maximumNameBytes = 64

    /// Only these fields of T3 Code's settings are decoded. Everything else
    /// (environment values, sign-in, models) is dropped unread, and an entry
    /// of the wrong shape is skipped, never an error.
    private struct SettingsFile: Decodable {
        let providerInstances: [String: Instance]?
        private enum Keys: String, CodingKey { case providerInstances }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            providerInstances = try? container.decodeIfPresent([String: Instance].self, forKey: .providerInstances)
        }
    }

    private struct Instance: Decodable {
        let driver: String?
        let homePath: String?
        private enum Keys: String, CodingKey { case driver, config }
        private enum ConfigKeys: String, CodingKey { case homePath }
        init(from decoder: Decoder) throws {
            guard let container = try? decoder.container(keyedBy: Keys.self) else {
                driver = nil
                homePath = nil
                return
            }
            driver = try? container.decodeIfPresent(String.self, forKey: .driver)
            let config = try? container.nestedContainer(keyedBy: ConfigKeys.self, forKey: .config)
            homePath = (try? config?.decodeIfPresent(String.self, forKey: .homePath)) ?? nil
        }
    }

    /// The Claude and Codex folders T3 Code's settings name, read from the
    /// file only: a regular file (no link followed) of at most
    /// `maximumSettingsBytes`, inside real `~/.t3` and `~/.t3/userdata`
    /// folders. A home path may start with `~`; it must then be absolute and
    /// lead to an existing folder holding a `projects` folder (Claude) or a
    /// `sessions` folder (Codex). Codex's shadow homes are left out: T3 Code
    /// links their session folders to the shared home, which is read instead.
    /// Nothing else from the file is kept, logged or shown.
    public static func configured(settingsURL: URL, home: URL) -> Configured {
        let t3 = home.standardizedFileURL.appendingPathComponent(t3RelativePath, isDirectory: true)
        guard isRealDirectory(t3.path),
              isRealDirectory(settingsURL.deletingLastPathComponent().path),
              let data = boundedRegularFile(settingsURL, maximumBytes: maximumSettingsBytes),
              let file = try? JSONDecoder().decode(SettingsFile.self, from: data),
              let instances = file.providerInstances else { return Configured() }
        var result = Configured()
        for id in instances.keys.sorted().prefix(maximumInstances) {
            guard isShortName(id), let instance = instances[id], let driver = instance.driver,
                  driver == claudeDriver || driver == codexDriver,
                  let root = expandedFolder(instance.homePath, home: home) else { continue }
            if driver == claudeDriver, holdsFolder(root, "projects") {
                result.claude.append(Home(name: id, root: root))
            } else if driver == codexDriver, holdsFolder(root, "sessions") {
                result.codex.append(Home(name: id, root: root))
            }
        }
        return result
    }

    private struct ConfiguredEntry {
        let stamp: String
        let value: Configured
    }
    private static let configuredLock = NSLock()
    nonisolated(unsafe) private static var configuredCache: [String: ConfiguredEntry] = [:]

    /// `configured(settingsURL:home:)`, read again only when the settings
    /// file's stamp (inode, size, modification time) moved. The callers ask at
    /// most every `SourceRegistryCache.healthRefreshInterval`.
    public static func configuredCached(home: URL) -> Configured {
        let url = settingsURL(home: home)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return Configured() }
        #if canImport(Darwin)
        let stamp = "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
        #else
        let stamp = "\(info.st_ino):\(info.st_size):\(info.st_mtim.tv_sec):\(info.st_mtim.tv_nsec)"
        #endif
        configuredLock.lock()
        if let entry = configuredCache[url.path], entry.stamp == stamp {
            configuredLock.unlock()
            return entry.value
        }
        configuredLock.unlock()
        let value = configured(settingsURL: url, home: home)
        configuredLock.lock()
        configuredCache[url.path] = ConfiguredEntry(stamp: stamp, value: value)
        configuredLock.unlock()
        return value
    }

    /// Every T3 Code Claude folder: those found in its provider folders, then
    /// those its settings name.
    public static func claudeFolders(home: URL) -> [Home] {
        claudeHomes(home: home).map { Home(name: instanceName($0, home: home), root: $0) }
            + configuredCached(home: home).claude
    }

    /// Every T3 Code Codex folder its settings name.
    public static func codexFolders(home: URL) -> [Home] {
        configuredCached(home: home).codex
    }

    private static func isShortName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= maximumNameBytes
            && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == "." }
            && !name.hasPrefix(".")
    }

    private static func expandedFolder(_ value: String?, home: URL) -> URL? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        let path: String
        if value == "~" {
            path = home.path
        } else if value.hasPrefix("~/") {
            path = home.appendingPathComponent(String(value.dropFirst(2))).path
        } else {
            path = value
        }
        guard path.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return url
    }

    private static func holdsFolder(_ root: URL, _ name: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// A regular file's bytes (no link followed), at most `maximumBytes`.
    static func boundedRegularFile(_ url: URL, maximumBytes: Int) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maximumBytes,
              let data = try? handle.read(upToCount: maximumBytes + 1), data.count <= maximumBytes else { return nil }
        return data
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
