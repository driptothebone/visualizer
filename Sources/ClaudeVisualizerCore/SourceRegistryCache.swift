import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// #134: `SourceRegistry.current` used to be REBUILT on every read: a copy of
/// the process environment, four defaults reads, a listing of the Hermes
/// `profiles` folder and one `resourceValues` call per source (four per
/// profile). The scanner reads it for every path it builds (each Claude
/// session's transcript path, every second; each Codex PID, twice), so an idle
/// Mac rebuilt it hundreds of times a minute (the 1.5.21 sample: the `current`
/// getter 271 samples, `SourceRegistry.init` 360, `fileHealth` 136).
///
/// The registry is now kept and rebuilt only when what it was built from can
/// have changed:
/// - a folder setting (`sources.<kind>.root`) changed — read on every access,
///   so a change in Settings applies to the very next read, as before;
/// - the Hermes `profiles` folder's stamp (inode + modification time) moved —
///   a profile added, removed or renamed is picked up on the next read, as
///   before;
/// - `healthRefreshInterval` passed — the health labels, a tool folder that
///   appears inside an existing profile, the Hermes runtime, T3 Code's own
///   Claude and Codex folders (#194; its settings file only when its stamp
///   moved) and the process environment are re-read at that cadence instead
///   of on every read.
public final class SourceRegistryCache: @unchecked Sendable {
    public static let healthRefreshInterval: TimeInterval = 10
    public static let shared = SourceRegistryCache()

    /// Everything the cache reads, injectable for tests.
    public struct Inputs {
        public var overrides: () -> [SourceRegistry.Kind: URL]
        public var environment: () -> [String: String]
        public var homeURL: () -> URL
        public var folderStamp: (URL) -> String?
        public var now: () -> Date
        public var build: (_ environment: [String: String], _ homeURL: URL,
                           _ overrides: [SourceRegistry.Kind: URL]) -> SourceRegistry

        public init(overrides: @escaping () -> [SourceRegistry.Kind: URL],
                    environment: @escaping () -> [String: String],
                    homeURL: @escaping () -> URL,
                    folderStamp: @escaping (URL) -> String? = SourceRegistryCache.folderStamp,
                    now: @escaping () -> Date = Date.init,
                    build: @escaping (_ environment: [String: String], _ homeURL: URL,
                                      _ overrides: [SourceRegistry.Kind: URL]) -> SourceRegistry = {
                        SourceRegistry(environment: $0, homeURL: $1, overrides: $2)
                    }) {
            self.overrides = overrides
            self.environment = environment
            self.homeURL = homeURL
            self.folderStamp = folderStamp
            self.now = now
            self.build = build
        }

        /// The app's inputs: the per-kind folder settings in standard
        /// defaults, the process environment and the user's home folder.
        public static var live: Inputs {
            Inputs(
                overrides: {
                    Dictionary(uniqueKeysWithValues: SourceRegistry.Kind.allCases.compactMap { kind -> (SourceRegistry.Kind, URL)? in
                        guard let path = UserDefaults.standard.string(forKey: "sources.\(kind.rawValue).root"), path.hasPrefix("/") else { return nil }
                        return (kind, URL(fileURLWithPath: path, isDirectory: true))
                    })
                },
                environment: { ProcessInfo.processInfo.environment },
                homeURL: { FileManager.default.homeDirectoryForCurrentUser })
        }
    }

    private struct Entry {
        let overrides: [SourceRegistry.Kind: URL]
        let profilesFolder: URL
        let profilesStamp: String?
        let registry: SourceRegistry
        let builtAt: Date
    }

    /// The tool whose `profiles` folder the registry lists.
    private static let profileHomeKind = SourceRegistry.Kind(rawValue: "hermes")!
    private let lock = NSLock()
    private let inputs: Inputs
    private var entry: Entry?
    private var buildCount = 0
    private var reuseCount = 0

    public init(inputs: Inputs = .live) {
        self.inputs = inputs
    }

    /// Counted for tests and measurements.
    public var builds: Int { lock.lock(); defer { lock.unlock() }; return buildCount }
    public var reuses: Int { lock.lock(); defer { lock.unlock() }; return reuseCount }

    public func current() -> SourceRegistry {
        let overrides = inputs.overrides()
        let now = inputs.now()
        lock.lock(); defer { lock.unlock() }
        if let entry, entry.overrides == overrides {
            let age = now.timeIntervalSince(entry.builtAt)
            if age >= 0, age < Self.healthRefreshInterval,
               inputs.folderStamp(entry.profilesFolder) == entry.profilesStamp {
                reuseCount += 1
                return entry.registry
            }
        }
        let environment = inputs.environment()
        let home = inputs.homeURL()
        // The profiles folder is resolved without touching the disk, and its
        // stamp is taken BEFORE the build lists it: a profile added while the
        // registry is being built moves the stamp past this one, so the next
        // read rebuilds instead of keeping a listing that missed it.
        let folder = SourceRegistry(environment: environment, homeURL: home, overrides: overrides,
                                    health: { _ in .missing }, profileNames: { _ in [] }, fileExists: { _ in false },
                                    t3ClaudeHomes: { _ in [] }, t3CodexHomes: { _ in [] })
            .primary(Self.profileHomeKind).root.appendingPathComponent("profiles")
        let stamp = inputs.folderStamp(folder)
        let registry = inputs.build(environment, home, overrides)
        entry = Entry(overrides: overrides, profilesFolder: folder, profilesStamp: stamp,
                      registry: registry, builtAt: now)
        buildCount += 1
        return registry
    }

    /// Drops the kept registry; the next read rebuilds it.
    public func invalidate() {
        lock.lock(); defer { lock.unlock() }
        entry = nil
    }

    /// Inode and modification time of a folder, or nil when it cannot be read.
    /// Adding, removing or renaming an entry moves the folder's modification
    /// time; replacing the folder moves its inode.
    public static func folderStamp(_ url: URL) -> String? {
        #if canImport(Darwin)
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return "\(info.st_ino):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
        #else
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate.bitPattern ?? 0
        return "\(inode):\(modified)"
        #endif
    }
}
