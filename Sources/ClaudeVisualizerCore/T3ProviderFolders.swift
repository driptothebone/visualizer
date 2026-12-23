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
    /// instances, after the folder checks.
    public struct Configured: Equatable, Sendable {
        public var claude: [Home] = []
        public var codex: [Home] = []
        public init(claude: [Home] = [], codex: [Home] = []) {
            self.claude = claude
            self.codex = codex
        }
    }

    /// What is decoded for one instance, and all that is kept: its id, its
    /// driver and the folder T3 Code runs it with, as written (before `~` is
    /// expanded and before any folder check).
    public struct Declared: Equatable, Sendable {
        public let name: String
        public let driver: String
        public let path: String
    }

    /// T3 Code's settings file (`~/.t3/userdata/settings.json`).
    public static func settingsURL(home: URL) -> URL {
        home.appendingPathComponent(".t3/userdata/settings.json", isDirectory: false)
    }

    /// T3 Code's driver kinds for Claude Code and Codex, and the variable
    /// each one's folder is passed in.
    static let claudeDriver = "claudeAgent"
    static let codexDriver = "codex"
    static func folderVariable(driver: String) -> String? {
        driver == claudeDriver ? "CLAUDE_CONFIG_DIR" : driver == codexDriver ? "CODEX_HOME" : nil
    }
    /// Far above any settings file T3 Code writes; a bigger one is not read.
    static let maximumSettingsBytes = 4 << 20
    static let maximumInstances = 64
    static let maximumNameBytes = 64
    static let maximumEnvironmentEntries = 256

    /// Only these fields of T3 Code's settings are decoded. Everything else
    /// (sign-in, models, every other environment entry) is dropped unread,
    /// and an entry of the wrong shape is skipped, never an error.
    private struct SettingsFile: Decodable {
        let providerInstances: [String: Instance]?
        private enum Keys: String, CodingKey { case providerInstances }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            providerInstances = try? container.decodeIfPresent([String: Instance].self, forKey: .providerInstances)
        }
    }

    /// One instance: its driver, its `config.homePath`, and, for Claude Code
    /// or Codex only, the value of its own `CLAUDE_CONFIG_DIR` or
    /// `CODEX_HOME` environment entry. Each environment entry's name is
    /// decoded first; a value only for that one name, and never for an entry
    /// marked sensitive or redacted or kept as a secret reference.
    private struct Instance: Decodable {
        let driver: String?
        let homePath: String?
        let environmentPath: String?
        private enum Keys: String, CodingKey { case driver, config, environment }
        private enum ConfigKeys: String, CodingKey { case homePath }
        init(from decoder: Decoder) throws {
            guard let container = try? decoder.container(keyedBy: Keys.self) else {
                driver = nil
                homePath = nil
                environmentPath = nil
                return
            }
            driver = try? container.decodeIfPresent(String.self, forKey: .driver)
            let config = try? container.nestedContainer(keyedBy: ConfigKeys.self, forKey: .config)
            homePath = (try? config?.decodeIfPresent(String.self, forKey: .homePath)) ?? nil
            var found: String?
            if let wanted = driver.flatMap(T3ProviderFolders.folderVariable(driver:)),
               var entries = try? container.nestedUnkeyedContainer(forKey: .environment) {
                var read = 0
                while !entries.isAtEnd, read < T3ProviderFolders.maximumEnvironmentEntries,
                      let entry = try? entries.superDecoder() {
                    read += 1
                    // As T3 Code applies them: a later entry of the same name
                    // replaces an earlier one; one whose value is not read
                    // leaves no folder.
                    switch EnvironmentEntry.read(entry, wanted: wanted) {
                    case .other: break
                    case .unread: found = nil
                    case .value(let value): found = value
                    }
                }
            }
            environmentPath = found
        }
    }

    private enum EnvironmentEntry {
        case other
        case unread
        case value(String)

        private enum Keys: String, CodingKey { case name, value, sensitive, valueRedacted, secret }

        static func read(_ decoder: Decoder, wanted: String) -> EnvironmentEntry {
            guard let container = try? decoder.container(keyedBy: Keys.self),
                  let name = try? container.decode(String.self, forKey: .name) else { return .other }
            guard name.trimmingCharacters(in: .whitespaces) == wanted else { return .other }
            for flag in [Keys.sensitive, .valueRedacted] where container.contains(flag) {
                guard (try? container.decode(Bool.self, forKey: flag)) == false else { return .unread }
            }
            guard !container.contains(.secret),
                  let value = try? container.decode(String.self, forKey: .value) else { return .unread }
            return .value(value)
        }
    }

    /// The instances T3 Code's settings declare for Claude Code and Codex,
    /// with the folder T3 Code runs each with: `config.homePath` when set,
    /// else the instance's own `CLAUDE_CONFIG_DIR` / `CODEX_HOME` entry
    /// (T3 Code's own order). The file is read only as a regular file (no
    /// link followed) of at most `maximumSettingsBytes`, inside real `~/.t3`
    /// and `~/.t3/userdata` folders. Nothing else from it is kept, logged or
    /// shown.
    public static func declared(settingsURL: URL, home: URL) -> [Declared] {
        let t3 = home.standardizedFileURL.appendingPathComponent(t3RelativePath, isDirectory: true)
        guard isRealDirectory(t3.path),
              isRealDirectory(settingsURL.deletingLastPathComponent().path),
              let data = boundedRegularFile(settingsURL, maximumBytes: maximumSettingsBytes),
              let file = try? JSONDecoder().decode(SettingsFile.self, from: data),
              let instances = file.providerInstances else { return [] }
        declaredLock.lock(); decodes += 1; declaredLock.unlock()
        var result: [Declared] = []
        for id in instances.keys.sorted().prefix(maximumInstances) {
            guard isShortName(id), let instance = instances[id], let driver = instance.driver,
                  folderVariable(driver: driver) != nil else { continue }
            let home = instance.homePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let environment = instance.environmentPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let path = home.isEmpty ? environment : home
            guard !path.isEmpty else { continue }
            result.append(Declared(name: id, driver: driver, path: path))
        }
        return result
    }

    /// The declared folders that are there now: `~` expanded, absolute, an
    /// existing folder holding a `projects` folder (Claude) or a `sessions`
    /// folder (Codex). Codex's shadow homes are not declared here: T3 Code
    /// links their session folders to the shared home, which is read instead.
    public static func checked(_ declared: [Declared], home: URL) -> Configured {
        var result = Configured()
        for entry in declared {
            guard let root = expandedFolder(entry.path, home: home) else { continue }
            if entry.driver == claudeDriver, holdsFolder(root, "projects") {
                result.claude.append(Home(name: entry.name, root: root))
            } else if entry.driver == codexDriver, holdsFolder(root, "sessions") {
                result.codex.append(Home(name: entry.name, root: root))
            }
        }
        return result
    }

    /// `declared` and `checked` together, uncached.
    public static func configured(settingsURL: URL, home: URL) -> Configured {
        checked(declared(settingsURL: settingsURL, home: home), home: home)
    }

    private struct DeclaredEntry {
        let stamp: String
        let value: [Declared]
    }
    private static let declaredLock = NSLock()
    nonisolated(unsafe) private static var declaredCache: [String: DeclaredEntry] = [:]

    /// The settings file is decoded again only when its stamp (inode, size,
    /// modification time) moved; the folder checks run on every call, so an
    /// instance whose folder appears or goes later is picked up without a
    /// settings change. The callers ask at most every
    /// `SourceRegistryCache.healthRefreshInterval`.
    public static func configuredCached(home: URL) -> Configured {
        let url = settingsURL(home: home)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return Configured() }
        #if canImport(Darwin)
        let stamp = "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
        #else
        let stamp = "\(info.st_ino):\(info.st_size):\(info.st_mtim.tv_sec):\(info.st_mtim.tv_nsec)"
        #endif
        declaredLock.lock()
        let kept = declaredCache[url.path].flatMap { $0.stamp == stamp ? $0.value : nil }
        declaredLock.unlock()
        let declared: [Declared]
        if let kept {
            declared = kept
        } else {
            declared = Self.declared(settingsURL: url, home: home)
            declaredLock.lock()
            declaredCache[url.path] = DeclaredEntry(stamp: stamp, value: declared)
            declaredLock.unlock()
        }
        return checked(declared, home: home)
    }

    /// How many times the settings file was decoded (for tests).
    static var decodeCount: Int { declaredLock.lock(); defer { declaredLock.unlock() }; return decodes }
    nonisolated(unsafe) private static var decodes = 0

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
