import Foundation

/// #194: the Codex `sessions` folders whose rollouts are live rows: the
/// primary Codex folder's, then those of T3 Code's own Codex folders that
/// hold sessions of their own (a T3 Code shadow home whose `sessions` links
/// back to the primary one is the primary folder, read once). The Mac and the
/// Linux collector take these decisions from here:
///
/// - which folders are listed (`all`), each once by where it leads;
/// - which folder an open file is in, matched on each folder's real path and
///   published in the configured spelling (`OpenFileMatcher`);
/// - which rollouts may feed the account: only the primary folder's
///   (`feedsAccount`). A T3 Code folder can belong to another account, so its
///   rollouts never feed the Codex limits or goals;
/// - one copy per rollout file name across folders (`distinctByFileName`),
///   the primary folder's first.
///
/// Without T3 Code's Codex folders `all` is the primary folder alone, so the
/// work and the result are what they were.
public struct CodexSessionRoots: Equatable, Sendable {
    /// The primary Codex folder's `sessions`, as configured.
    public let primary: String
    /// T3 Code's own Codex folders' `sessions`, as configured, without any
    /// that leads to the primary one or to one listed before.
    public let additional: [String]

    public init(primary: String, additional: [String] = [], canonical: (String) -> String = CodexSessionRoots.canonicalPath) {
        let primary = Self.trimmed(primary)
        self.primary = primary
        var seen: Set<String> = [canonical(primary)]
        var kept: [String] = []
        for folder in additional.map(Self.trimmed) where seen.insert(canonical(folder)).inserted {
            kept.append(folder)
        }
        self.additional = kept
    }

    /// The primary Codex folder and T3 Code's own (`SourceRegistry.t3Sources`).
    public init(registry: SourceRegistry) {
        self.init(primaryRoot: registry.primary(.codex).root,
                  additionalRoots: registry.t3Sources(.codex).map(\.root))
    }

    /// From tool folders: each one's `sessions`.
    public init(primaryRoot: URL, additionalRoots: [URL]) {
        self.init(primary: primaryRoot.appendingPathComponent("sessions").standardizedFileURL.path,
                  additional: additionalRoots.map { $0.appendingPathComponent("sessions").standardizedFileURL.path })
    }

    /// Every folder, the primary first.
    public var all: [String] { [primary] + additional }

    /// The folder `path` is in: the longest one that contains it.
    public func root(of path: String) -> String? {
        all.filter { path.hasPrefix($0 + "/") }.max { $0.count < $1.count }
    }

    /// Whether a rollout may feed the account's limits and goals: only a
    /// rollout of the primary folder.
    public func feedsAccount(_ path: String) -> Bool {
        root(of: path) == primary
    }

    /// Maps the paths a process has open (as the kernel reports them: real
    /// paths) to rollout paths in the configured spelling.
    public struct OpenFileMatcher: Sendable {
        /// (prefix to match, configured prefix), longest match first.
        let prefixes: [(match: String, configured: String)]

        /// The rollout path in the configured spelling, or nil when `path`
        /// is not a `.jsonl` file in one of the folders.
        public func configuredPath(forOpenPath path: String) -> String? {
            guard path.hasSuffix(".jsonl") else { return nil }
            for prefix in prefixes where path.hasPrefix(prefix.match) {
                return prefix.configured + path.dropFirst(prefix.match.count)
            }
            return nil
        }
    }

    /// A matcher for the `listed` folders (a subset of `all`).
    /// - Parameters:
    ///   - realPath: the path the kernel reports for a folder, or nil when it
    ///     cannot be resolved.
    ///   - matchConfiguredSpelling: also match the configured spelling itself
    ///     (the Linux collector's `/proc` reports either).
    /// - Returns: nil when the primary folder is listed and cannot be
    ///   resolved (the pass is unread, as before). Another folder that cannot
    ///   be resolved is left out on its own.
    public func openFileMatcher(listed: [String], realPath: (String) -> String?,
                                matchConfiguredSpelling: Bool = false) -> OpenFileMatcher? {
        var prefixes: [(match: String, configured: String)] = []
        for folder in listed {
            guard let real = realPath(folder) else {
                if folder == primary { return nil }
                continue
            }
            prefixes.append((Self.trimmed(real) + "/", folder + "/"))
            if matchConfiguredSpelling { prefixes.append((folder + "/", folder + "/")) }
        }
        return OpenFileMatcher(prefixes: prefixes.sorted { $0.match.count > $1.match.count })
    }

    /// One item per rollout file name, the first kept (list the primary
    /// folder's first): a rollout copied into two folders is one rollout.
    public static func distinctByFileName<Item>(_ items: [Item], path: (Item) -> String) -> [Item] {
        var seen = Set<String>()
        return items.filter { seen.insert((path($0) as NSString).lastPathComponent).inserted }
    }

    /// Where a folder leads, for telling two folders apart.
    public static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func trimmed(_ path: String) -> String {
        var path = path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }
}
