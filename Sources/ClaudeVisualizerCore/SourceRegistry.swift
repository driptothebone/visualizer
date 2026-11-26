import Foundation

/// Bounded tool-home discovery. Paths stay local; only short labels/health may
/// cross a transport boundary. No session, process, credential or UI input.
public struct SourceRegistry: Sendable {
    public enum Kind: String, CaseIterable, Codable, Sendable { case claude, codex, hermes, opencode }
    public enum Health: String, Codable, Sendable { case found, missing, permissionDenied, unsupportedFormat }
    public enum Provenance: String, Codable, Sendable { case userSetting, environment, conventional, profileHome }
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
                fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) {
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
        let declared: [Kind: URL?] = [
            .claude: envURL("CLAUDE_CONFIG_DIR"), .codex: envURL("CODEX_HOME"),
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
