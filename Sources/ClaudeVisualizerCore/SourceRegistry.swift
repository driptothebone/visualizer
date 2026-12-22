import Foundation

/// Bounded tool-home discovery. Paths stay local; only short labels/health may
/// cross a transport boundary. No session, process, credential or UI input.
public struct SourceRegistry: Sendable {
    public enum Kind: String, CaseIterable, Codable, Sendable { case claude, codex, hermes, opencode }
    public enum Health: String, Codable, Sendable { case found, missing, permissionDenied, unsupportedFormat }
    /// `t3Provider` (#194): a Claude folder T3 Code keeps for the Claude Code
    /// it runs, read together with the primary folder, never written to.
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
                t3ClaudeHomes: (URL) -> [URL] = T3ProviderFolders.claudeHomes) {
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
        // #194: a CLAUDE_CONFIG_DIR inside T3 Code's provider folders was
        // inherited from a shell T3 Code started; it names one of T3 Code's
        // own Claude folders, not this Mac's choice. It is read as one of
        // them, and the primary folder stays what it would be otherwise.
        var claudeEnvironment = envURL("CLAUDE_CONFIG_DIR")
        var inheritedT3Claude: URL?
        if let folder = claudeEnvironment, T3ProviderFolders.isProviderFolder(folder, home: homeURL) {
            inheritedT3Claude = folder.standardizedFileURL
            claudeEnvironment = nil
        }
        let declared: [Kind: URL?] = [
            .claude: claudeEnvironment, .codex: envURL("CODEX_HOME"),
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
        // #194: T3 Code's own Claude folders, after the primary one. A folder
        // reached twice (the primary folder, a link, the environment) is
        // listed once, so its files are read once.
        let primaryClaude = resolved.first { $0.kind == .claude }!.root
        let t3Candidates = (inheritedT3Claude.map { [$0] } ?? []) + t3ClaudeHomes(homeURL)
        if !t3Candidates.isEmpty {
            for root in T3ProviderFolders.distinct(t3Candidates, excluding: primaryClaude) {
                let name = T3ProviderFolders.instanceName(root, home: homeURL)
                resolved.append(Source(id: "claude:t3:\(name)", kind: .claude, root: root,
                    label: "Claude · T3 Code · \(name)", profileName: nil, provenance: .t3Provider,
                    health: health(root), claudeIdentityURL: root.appendingPathComponent(".claude.json")))
            }
        }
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
    public var t3ClaudeSources: [Source] { sources.filter { $0.kind == .claude && $0.provenance == .t3Provider } }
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
