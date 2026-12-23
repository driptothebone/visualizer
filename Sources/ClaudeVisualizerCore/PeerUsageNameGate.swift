import Foundation

/// Which profile and project names a publisher that shares names may put on
/// the wire, beyond `PeerUsageExchange.safeName`.
///
/// The Mac and Linux publishers both apply these rules when sharing names.
///
/// - a project name goes out only when it is a confirmed Git repository name
///   (`projects`: the ledger's `git_resolution.*` record of a `.git` found on
///   disk), never a bare working folder's or a merely recorded root's name;
/// - a profile name goes out only on a Hermes fact (a Hermes profile is a
///   profile the owner created and named in Hermes);
/// - neither goes out when it is one of `refused` (the home folder's and the
///   account's own names) or when the read-only privacy scan refuses it
///   (`ReadOnlyQueryPrivacy.valueRule`: key-shaped, raw identifiers, paths,
///   forbidden words), or when it looks generated rather than chosen (only
///   hex digits and dashes or underscores, with at least eight hex digits:
///   a worktree or checkout hash).
///
/// A name the gate keeps back is published exactly as with names off: the
/// fact keeps its pseudonymous project or profile, and the reading Mac counts
/// it under **Other machine project** / **Other machine · profile …**.
public struct PeerUsageNameGate: Equatable, Sendable {
    public static func refusedNames(homeURL: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        [homeURL.standardizedFileURL.lastPathComponent, NSUserName(),
         ProcessInfo.processInfo.environment["USER"] ?? "", ProcessInfo.processInfo.environment["LOGNAME"] ?? ""]
            .filter { !$0.isEmpty && $0 != "/" }
    }

    /// Lowercased confirmed repository names.
    public let projects: Set<String>
    /// Lowercased names never published (home folder, account name).
    public let refused: Set<String>
    private var aliases: [String: String] = [:]

    public init(projects: some Sequence<String>, refused: some Sequence<String>) {
        self.projects = Set(projects.map { $0.lowercased() })
        self.refused = Set(refused.map { $0.lowercased() }.filter { !$0.isEmpty })
    }

    /// The gate for a ledger: the repository names it recorded on finding a
    /// real `.git` on disk, and the names never to publish.
    ///
    /// Only `git_resolution.*` counts. The resolver writes one only from its
    /// own record of a folder whose `.git` (or the common `.git` a worktree's
    /// `.git` file points to) it found on disk, named after the folder that
    /// holds that `.git`; a worktree is therefore named after its main
    /// repository, never its own folder. `git_project.*` does NOT count: it
    /// also holds names registered from a path a tool merely recorded as a
    /// repository root (Hermes' `git_repo_root`), never checked on disk.
    public static func confirmed(in store: UsageLedgerStore, refused: some Sequence<String>) throws -> PeerUsageNameGate {
        let decoder = JSONDecoder()
        let names = try store.metadataValues(withPrefix: "git_resolution.", limit: UsageLedgerStore.projectMetadataRestoreLimit)
            .compactMap { key, value -> String? in
                guard key.hasPrefix("git-path-") else { return nil }
                return (try? decoder.decode(UsageProjectResolver.RepositoryIdentity.self, from: Data(value.utf8)))?.name
            }
        var gate = PeerUsageNameGate(projects: names, refused: refused)
        gate.aliases = try store.projectAliases()
        return gate
    }

    /// The project name to publish, or nil.
    public func project(_ name: String?) -> String? {
        guard let name = allowed(name, key: "projectName"), projects.contains(name.lowercased()) else { return nil }
        // Both spellings must independently pass the privacy checks.
        return allowed(aliases[name.lowercased()] ?? name, key: "projectName")
    }

    /// The profile name to publish for a fact of `harness`, or nil.
    public func profile(_ name: String?, harness: UsageHarness) -> String? {
        guard harness == .hermes else { return nil }
        return allowed(name, key: "profileName")
    }

    private func allowed(_ name: String?, key: String) -> String? {
        guard let name, Self.allowsLabel(name, key: key), !refused.contains(name.lowercased()) else { return nil }
        return name
    }

    /// Shared label checks, also used when projecting a received document.
    /// Only the publishing machine can prove Git ownership and exclude its own account name.
    static func allowsLabel(_ name: String, key: String) -> Bool {
        PeerUsageExchange.safeName(name) != nil &&
            ReadOnlyQueryPrivacy.valueRule(name, key: key, exemptIdentifiers: false) == nil && !looksGenerated(name)
    }

    /// Only hex digits and `-`/`_`, with at least eight hex digits.
    static func looksGenerated(_ name: String) -> Bool {
        var hex = 0
        for scalar in name.unicodeScalars {
            if CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains(scalar) { hex += 1 }
            else if scalar != "-" && scalar != "_" { return false }
        }
        return hex >= 8
    }
}
