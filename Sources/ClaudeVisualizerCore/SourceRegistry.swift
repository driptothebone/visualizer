import Foundation

/// Bounded tool-home discovery. Paths stay local; only short labels/health may
/// cross a transport boundary. No session, process, credential or UI input.
public struct SourceRegistry: Sendable {
    public enum Kind: String, CaseIterable, Codable, Sendable { case claude, codex, hermes, opencode }
    public enum Health: String, Codable, Sendable { case found, missing, permissionDenied, unsupportedFormat }
    /// `t3Provider` (#194): a Claude or Codex folder T3 Code keeps for the
    /// tool it runs, read together with the primary folder, never written to
    /// and never used for the account or quota.
    public enum Provenance: String, Codable, Sendable { case userSetting, environment, conventional, profileHome, t3Provider }
    public struct Source: Sendable, Identifiable {
        public let id: String
        public let kind: Kind
        public let root: URL
        public let label: String
        public let profileName: String?
        public let provenance: Provenance
        public let health: Health
        public let claudeIdentityURL: URL?
    }
    public let homeURL: URL
    public let sources: [Source]
    public let configHome: URL
    public let cacheHome: URL
    public let hermesRuntime: URL?

    public init(environment: [String: String], homeURL: URL,
                overrides: [Kind: URL] = [:],
                health: (URL) -> Health = SourceRegistry.fileHealth,
                profileNames: (URL) -> [String] = SourceRegistry.directoryNames,
                fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
                t3ClaudeHomes: (URL) -> [T3ProviderFolders.Home] = T3ProviderFolders.claudeFolders,
                t3CodexHomes: (URL) -> [T3ProviderFolders.Home] = T3ProviderFolders.codexFolders) {
        self.homeURL = homeURL
        func envURL(_ key: String) -> URL? {
            guard let value = environment[key], value.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: value, isDirectory: true)
        }
        configHome = envURL("XDG_CONFIG_HOME") ?? homeURL.appendingPathComponent(".config")
        cacheHome = envURL("XDG_CACHE_HOME") ?? homeURL.appendingPathComponent(".cache")
        let defaults: [Kind: URL] = [
            .claude: homeURL.appendingPathComponent(".claude"),
            .codex: homeURL.appendingPathComponent(".codex"),
            .hermes: homeURL.appendingPathComponent(".hermes"),
            .opencode: homeURL.appendingPathComponent(".local/share/opencode")]
        // #194: a CLAUDE_CONFIG_DIR or CODEX_HOME inside T3 Code's provider
        // folders, or naming a folder T3 Code's settings give one of its
        // instances, was inherited from a shell T3 Code started; it names one
        // of T3 Code's own folders, not this Mac's choice. It is read as one
        // of them, and the primary folder stays what it would be otherwise,
        // so a launch from Finder and one from T3 Code read the same folders.
        // (T3 Code sets no other tool-home variable.) The same variable
        // naming a folder T3 Code does not declare is the user's own and
        // keeps its meaning; a folder chosen in Settings wins over both.
        let claudeHomes = t3ClaudeHomes(homeURL)
        let codexHomes = t3CodexHomes(homeURL)
        func ownEnvironment(_ key: String, homes: [T3ProviderFolders.Home]) -> (own: URL?, inherited: URL?) {
            guard let folder = envURL(key) else { return (nil, nil) }
            if T3ProviderFolders.isProviderFolder(folder, home: homeURL) { return (nil, folder.standardizedFileURL) }
            let canonical = T3ProviderFolders.canonicalPath(folder)
            if homes.contains(where: { T3ProviderFolders.canonicalPath($0.root) == canonical }) {
                return (nil, folder.standardizedFileURL)
            }
            return (folder, nil)
        }
        let claudeEnvironment = ownEnvironment("CLAUDE_CONFIG_DIR", homes: claudeHomes)
        let codexEnvironment = ownEnvironment("CODEX_HOME", homes: codexHomes)
        let declared: [Kind: URL?] = [
            .claude: claudeEnvironment.own, .codex: codexEnvironment.own,
            .hermes: envURL("HERMES_HOME"), .opencode: envURL("XDG_DATA_HOME")?.appendingPathComponent("opencode")]
        var resolved: [Source] = []
        for kind in Kind.allCases {
            let root = (overrides[kind] ?? (declared[kind] ?? nil) ?? defaults[kind]!).standardizedFileURL
            let provenance: Provenance = overrides[kind] != nil ? .userSetting : (declared[kind] ?? nil) != nil ? .environment : .conventional
            let identity = kind == .claude ? (provenance == .conventional ? homeURL.appendingPathComponent(".claude.json") : root.appendingPathComponent(".claude.json")) : nil
            resolved.append(Source(id: kind.rawValue, kind: kind, root: root,
                label: kind == .hermes ? "Hermes" : kind == .opencode ? "OpenCode" : kind.rawValue.capitalized,
                profileName: nil, provenance: provenance, health: health(root), claudeIdentityURL: identity))
        }
        // #194: T3 Code's own Claude and Codex folders, after the primary
        // ones. A folder reached twice (the primary folder, a link, the
        // environment, the settings) is listed once, so its files are read
        // once. A Codex folder whose `sessions` leads to one already listed
        // (T3 Code's shadow homes link it back to the shared home) adds
        // nothing, so it is left out too.
        func t3Sources(_ kind: Kind, inherited: URL?, homes: [T3ProviderFolders.Home], marker: String?) -> [Source] {
            // An inherited folder T3 Code's settings also declare is listed
            // as declared, under its instance name, as on a normal launch.
            let declaredAlready = inherited.map { folder in
                homes.contains { T3ProviderFolders.canonicalPath($0.root) == T3ProviderFolders.canonicalPath(folder) }
            } ?? false
            let inheritedHome = declaredAlready ? [] : inherited.map {
                [T3ProviderFolders.Home(name: T3ProviderFolders.instanceName($0, home: homeURL), root: $0)]
            } ?? []
            let candidates = inheritedHome + homes
            guard !candidates.isEmpty else { return [] }
            let primary = resolved.first { $0.kind == kind }!.root
            func key(_ root: URL) -> URL { marker.map { root.appendingPathComponent($0) } ?? root }
            var seen = Set([T3ProviderFolders.canonicalPath(key(primary))])
            var names = Set<String>()
            var result: [Source] = []
            for home in candidates where seen.insert(T3ProviderFolders.canonicalPath(key(home.root))).inserted {
                var name = home.name
                var suffix = 2
                while !names.insert(name).inserted { name = "\(home.name)-\(suffix)"; suffix += 1 }
                let label = kind == .claude ? "Claude" : "Codex"
                result.append(Source(id: "\(kind.rawValue):t3:\(name)", kind: kind, root: home.root,
                    label: "\(label) · T3 Code · \(name)", profileName: nil, provenance: .t3Provider,
                    health: health(home.root),
                    claudeIdentityURL: kind == .claude ? home.root.appendingPathComponent(".claude.json") : nil))
            }
            return result
        }
        resolved += t3Sources(.claude, inherited: claudeEnvironment.inherited, homes: claudeHomes, marker: nil)
        resolved += t3Sources(.codex, inherited: codexEnvironment.inherited, homes: codexHomes, marker: "sessions")
        let hermes = resolved.first { $0.kind == .hermes }!.root
        let profiles = hermes.appendingPathComponent("profiles")
        var seen = Set<String>()
        for name in profileNames(profiles).sorted() where !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && seen.insert(name).inserted {
            let root = profiles.appendingPathComponent(name)
            resolved.append(Source(id: "hermes:\(name)", kind: .hermes, root: root, label: "Hermes · \(name)", profileName: name, provenance: .profileHome, health: health(root), claudeIdentityURL: nil))
            let home = root.appendingPathComponent("home")
            for (kind, suffix) in [(Kind.claude, ".claude"), (.codex, ".codex"), (.opencode, ".local/share/opencode")] {
                let toolRoot = home.appendingPathComponent(suffix)
                resolved.append(Source(id: "\(kind.rawValue):hermes:\(name)", kind: kind, root: toolRoot,
                    label: "\(kind == .opencode ? "OpenCode" : kind.rawValue.capitalized) · \(name)", profileName: name, provenance: .profileHome,
                    health: health(toolRoot), claudeIdentityURL: kind == .claude ? home.appendingPathComponent(".claude.json") : nil))
            }
        }
        sources = resolved
        hermesRuntime = [hermes.appendingPathComponent("hermes-agent"), hermes].first {
            fileExists($0.appendingPathComponent("venv/bin/python")) && fileExists($0.appendingPathComponent("hermes_cli"))
        }
    }

    public func primary(_ kind: Kind) -> Source { sources.first { $0.kind == kind }! }
    public func all(_ kind: Kind) -> [Source] { sources.filter { $0.kind == kind } }
    /// #194: T3 Code's own Claude folders this registry reads.
    public var t3ClaudeSources: [Source] { t3Sources(.claude) }
    /// #194: T3 Code's own folders of one tool this registry reads.
    /// The tools T3 Code can run with folders of their own (#194), in the
    /// order `visualizer doctor` reports them.
    public static let t3Kinds: [Kind] = [.claude, .codex]

    public func t3Sources(_ kind: Kind) -> [Source] { sources.filter { $0.kind == kind && $0.provenance == .t3Provider } }
    /// #194: the Claude folders whose live sessions are read: the primary
    /// folder first, then T3 Code's own. (Hermes profile homes keep their
    /// own readers.)
    public var claudeSessionHomes: [Source] { [primary(.claude)] + t3ClaudeSources }

    /// Newly added/removed profiles and changed folder settings reconcile on
    /// the next read; the registry itself is rebuilt only when one of those
    /// moved or every `SourceRegistryCache.healthRefreshInterval` (#134).
    public static var current: SourceRegistry { SourceRegistryCache.shared.current() }

    public static func fileHealth(_ url: URL) -> Health {
        do {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isReadableKey])
            guard values.isDirectory == true else { return .unsupportedFormat }
            return values.isReadable == false ? .permissionDenied : .found
        } catch {
            let error = error as NSError
            return error.code == NSFileReadNoPermissionError ? .permissionDenied : .missing
        }
    }
    public static func directoryNames(_ url: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]))?
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }.map(\.lastPathComponent) ?? []
    }


}
