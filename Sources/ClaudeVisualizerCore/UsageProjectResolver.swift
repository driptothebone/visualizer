import Foundation
import SQLite3

/// Local filesystem only. No subprocess, remote lookup, transcript, or source path
/// is persisted. Successful and missing-path resolutions are cached per process.
public final class UsageProjectResolver: @unchecked Sendable {
    public static let shared = UsageProjectResolver()
    public struct RepositoryIdentity: Codable, Equatable, Sendable {
        public let commonDirectoryID: String
        public let name: String
    }
    private var recorded: [String: RepositoryIdentity] = [:]
    public var recordedRepositories: [String: RepositoryIdentity] {
        lock.lock(); defer { lock.unlock() }; return recorded
    }
    public func restoreRecordedRepositories(_ values: [String: RepositoryIdentity]) {
        lock.lock(); defer { lock.unlock() }
        var learned = false
        for (key, value) in values where PeerUsageExchange.safeName(value.name) != nil && recorded[key] != value {
            recorded[key] = value; registerGitProject(value.name); learned = true
        }
        // Restored identities can answer earlier misses. #150: only a restore
        // that taught something new drops the raw-path answers; a ledger open
        // re-restores the same rows every ingest round.
        if learned { rawAnswers.removeAll() }
    }
    private func pathKey(_ raw: String) -> String {
        ReadOnlyPseudonym.make("git-path", raw: URL(fileURLWithPath: raw).standardizedFileURL.resolvingSymlinksInPath().path)
    }
    public func repositoryIdentity(forWorkingDirectory raw: String) -> RepositoryIdentity? {
        _ = projectID(forWorkingDirectory: raw)
        lock.lock(); defer { lock.unlock() }
        guard let identity = recorded[pathKey(raw)],
              !isInheritedFromHome(identity, path: URL(fileURLWithPath: raw).standardizedFileURL.path) else { return nil }
        return identity
    }
    private let lock = NSRecursiveLock()
    private var cache: [String: (label: String?, git: Bool)] = [:]
    /// Answers keyed on the RAW path string, checked before any URL work:
    /// standardising a path and resolving symlinks both hit the disk, and
    /// doing that for every tool call every round was most of Visualizer's
    /// idle CPU (1.5.10). A miss is re-checked after ten minutes, so a folder
    /// that later becomes a repository is still picked up.
    private var rawAnswers: [String: (label: String?, checkedAt: Date)] = [:]
    static let missingRecheckInterval: TimeInterval = 10 * 60
    /// Automounter roots: every lookup under them can wait on autofs (~0.15 s
    /// on macOS), and they are never walked. On a Mac `/home` is one too, and
    /// paths there come from Linux machines (remote shells, VPS agents). On
    /// Linux `/home` holds every home folder, so it is walked there (#168);
    /// `/net` and `/Network` can be automount points on Linux too.
    #if os(macOS)
    public static let automountRoots = ["/home", "/net", "/Network"]
    #else
    public static let automountRoots = ["/net", "/Network"]
    #endif
    private var repositories: [String: String] = [:]

    private let searchBoundary: String?
    private let home: URL
    /// #185: the home folder, as given and with symlinks resolved. The walk
    /// stops there, so a Git repository in the home folder itself (tracked
    /// dotfiles, say) is never the project of the folders under it.
    private let homePaths: Set<String>
    /// The opaque identity of a repository in the home folder itself. Builds
    /// before #185 recorded it for plain folders under home.
    private let homeRepositoryID: String
    private let temporaryRoots: [String]
    private let configuredHomes: [String]?
    private let sourceRegistry: SourceRegistry
    /// Roots never walked (`automountRoots` by default; tests pass their own).
    private let skippedRoots: [String]
    /// #176: T3 Code's records of its worktree folders (this home's T3 Code).
    /// Tests point the shared resolver at a synthetic T3 home.
    public internal(set) var t3Worktrees: T3WorktreeProjects {
        get { lock.lock(); defer { lock.unlock() }; return t3Storage }
        set { lock.lock(); defer { lock.unlock() }; t3Storage = newValue; sessionAnswers.removeAll() }
    }
    private var t3Storage: T3WorktreeProjects
    /// Session-directory answers that needed T3 Code's records, by raw path.
    private var sessionAnswers: [String: (label: String?, checkedAt: TimeInterval)] = [:]
    /// Checkout folders walked for the T3 read `checkoutReadID`.
    private var checkoutAnswers: [String: String?] = [:]
    private var checkoutReadID = -1
    /// Disk checks and T3 Code lookups made for session folders (tests).
    private(set) var sessionFolderChecks = 0
    private(set) var sessionT3Lookups = 0
    public init(searchBoundary: URL? = nil, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
                terminalHomes: [String]? = nil, registry: SourceRegistry? = nil, temporaryRoots: [String] = ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders"],
                skippedRoots: [String] = UsageProjectResolver.automountRoots,
                t3Worktrees: T3WorktreeProjects? = nil) {
        self.skippedRoots = skippedRoots
        self.t3Storage = t3Worktrees ?? T3WorktreeProjects(home: homeDirectory)
        self.searchBoundary = searchBoundary?.standardizedFileURL.path
        let home = homeDirectory.standardizedFileURL
        self.home = home
        self.homePaths = [home.path, home.resolvingSymlinksInPath().path]
        self.homeRepositoryID = ReadOnlyPseudonym.make("git-common", raw: home.appendingPathComponent(".git").resolvingSymlinksInPath().path)
        self.configuredHomes = terminalHomes
        self.sourceRegistry = registry ?? (homeDirectory == FileManager.default.homeDirectoryForCurrentUser ? SourceRegistry.current : SourceRegistry(environment: [:], homeURL: homeDirectory))
        self.temporaryRoots = temporaryRoots
    }

    /// Read only terminal.cwd in the top-level terminal mapping. Never parse or
    /// return other config values (in particular credentials); no YAML dependency.
    public static func terminalWorkingDirectory(config: String, home: URL) -> String? {
        var inTerminal = false
        for line in config.components(separatedBy: .newlines) {
            if line.trimmingCharacters(in: .whitespaces).isEmpty || line.trimmingCharacters(in: .whitespaces).hasPrefix("#") { continue }
            if !line.hasPrefix(" ") && !line.hasPrefix("\t") {
                inTerminal = line.trimmingCharacters(in: .whitespaces) == "terminal:"
                continue
            }
            guard inTerminal else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("cwd:") else { continue }
            var value = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"") || value.hasPrefix("'") {
                let quote = value.removeFirst()
                guard let end = value.firstIndex(of: quote) else { return nil }
                value = String(value[..<end])
            } else if let comment = value.range(of: " #") { value = String(value[..<comment.lowerBound]).trimmingCharacters(in: .whitespaces) }
            if value == "~" { return home.path }
            if value.hasPrefix("~/") { return home.appendingPathComponent(String(value.dropFirst(2))).standardizedFileURL.path }
            return value.hasPrefix("/") ? URL(fileURLWithPath: value).standardizedFileURL.path : nil
        }
        return nil
    }

    private var terminalHomes: [String] {
        if let configuredHomes { return configuredHomes }
        return sourceRegistry.all(.hermes).map(\.root).compactMap { directory in
            guard let config = try? String(contentsOf: directory.appendingPathComponent("config.yaml"), encoding: .utf8) else { return nil }
            return Self.terminalWorkingDirectory(config: config, home: home)
        }
    }

    public func isNonProjectDirectory(_ raw: String, hermes: Bool = false) -> Bool {
        let path = URL(fileURLWithPath: raw).standardizedFileURL.resolvingSymlinksInPath().path
        func inside(_ root: String) -> Bool {
            let normalized = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
            return path == normalized || path.hasPrefix(normalized + "/")
        }
        if path == home.resolvingSymlinksInPath().path || temporaryRoots.contains(where: inside) { return true }
        if inside(sourceRegistry.primary(.hermes).root.path) { return true }
        if !hermes && sourceRegistry.sources.filter({ $0.kind != .hermes }).contains(where: { inside($0.root.path) }) { return true }
        if !hermes && [".claude", ".codex", ".config", ".local"].contains(where: { inside(home.appendingPathComponent($0).path) }) { return true }
        // Homes themselves are excluded, not all their descendants: a real
        // repository below an agent home still qualifies.
        return terminalHomes.contains { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path == path }
    }

    /// `projectID` already answers only repositories. #168: this used to read
    /// `cache` after it, which is cleared at 4096 folders while the raw-path
    /// answer stays, so on a machine with more Hermes folders than that most
    /// sessions lost their repository.
    public func hermesProjectID(forWorkingDirectory raw: String?) -> String? {
        projectID(forWorkingDirectory: raw)
    }

    public var gitProjectNames: [String] {
        lock.lock(); defer { lock.unlock() }
        return repositories.values.sorted()
    }

    public func registerGitProject(_ name: String) {
        guard PeerUsageExchange.safeName(name) != nil else { return }
        lock.lock(); defer { lock.unlock() }
        if repositories[name.lowercased()] == nil { repositories[name.lowercased()] = name }
    }

    /// The repository name `label` is already known as, or nil. A folder's
    /// base name alone never names a repository unless the walk recorded it.
    public func knownProject(_ label: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return repositories[label.lowercased()]
    }

    public func fold(_ label: String, worktree: Bool = false) -> String {
        lock.lock(); defer { lock.unlock() }
        return repositories[label.lowercased()] ?? label
    }

    /// Only for a source field explicitly recorded as a repository root, never
    /// an arbitrary cwd or a tool-touched folder. A saved common-dir wins.
    /// #185: the home folder is no project, even recorded as a root.
    public func projectID(forRecordedRepositoryRoot raw: String?) -> String? {
        if let resolved = projectID(forWorkingDirectory: raw) { return resolved }
        guard let raw, raw.hasPrefix("/"), let name = PeerUsageExchange.safeName(URL(fileURLWithPath: raw).lastPathComponent), !name.isEmpty,
              !isHomeFolder(URL(fileURLWithPath: raw).standardizedFileURL.path) else { return nil }
        registerGitProject(name)
        return fold(name)
    }

    /// What T3 Code's records say about a session folder that is gone.
    public enum T3WorktreeAnswer: Equatable, Sendable {
        /// T3 Code's records could not be read.
        case unavailable
        /// T3 Code records no thread in this exact folder.
        case notNamed
        /// T3 Code records this folder for two or more projects.
        case reusedPath
        /// The project's checkout is gone, outside Git, or not recorded.
        case checkoutGone
        /// The repository the project's checkout resolves to through Git now.
        case repository(String)
    }

    /// T3 Code's records now (cached; see `T3WorktreeProjects.snapshot()`).
    public func t3Snapshot() -> T3WorktreeProjects.Snapshot {
        t3Worktrees.snapshot()
    }

    /// #176: the repository of a gone session folder, from T3 Code's own
    /// record of that exact folder, joined with its project's checkout,
    /// which must exist and resolve through Git on disk now. Never inferred
    /// from the folder's name or place.
    public func t3WorktreeAnswer(forGoneDirectory raw: String, in snapshot: T3WorktreeProjects.Snapshot) -> T3WorktreeAnswer {
        guard snapshot.availability == .read else { return .unavailable }
        guard let record = snapshot.record(forFolder: raw) else { return .notNamed }
        guard record.projects == 1 else { return .reusedPath }
        guard let checkout = record.checkout,
              let name = checkoutRepository(checkout, readID: snapshot.readID) else { return .checkoutGone }
        return .repository(name)
    }

    /// The project of a Claude Code or Codex session's recorded folder: the
    /// repository it resolves to through Git, or (#176) when the folder is
    /// gone, the repository T3 Code's records name for that exact folder.
    /// Answers that needed T3 Code are kept for `missingRecheckInterval`.
    public func projectID(forSessionDirectory raw: String?) -> String? {
        if let name = projectID(forWorkingDirectory: raw) { return name }
        guard let raw, raw.hasPrefix("/"), !raw.hasPrefix("//"), raw.utf8.count <= 1024, !raw.contains("\n"),
              !skippedRoots.contains(where: { raw == $0 || raw.hasPrefix($0 + "/") }) else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if let answer = sessionAnswers[raw], now - answer.checkedAt < Self.missingRecheckInterval {
            lock.unlock(); return answer.label
        }
        lock.unlock()
        var label: String?
        lock.lock(); sessionFolderChecks += 1; lock.unlock()
        if !FileManager.default.fileExists(atPath: URL(fileURLWithPath: raw).standardizedFileURL.path) {
            lock.lock(); sessionT3Lookups += 1; lock.unlock()
            if case .repository(let name) = t3WorktreeAnswer(forGoneDirectory: raw, in: t3Snapshot()) { label = name }
        }
        lock.lock(); defer { lock.unlock() }
        if sessionAnswers.count >= 16384 { sessionAnswers.removeAll(keepingCapacity: true) }
        sessionAnswers[raw] = (label, now)
        return label
    }

    public func projectID(forWorkingDirectory raw: String?) -> String? {
        // Real paths are short and never start with `//`; anything else is
        // text that slipped through and must not be walked on disk.
        guard let raw, raw.hasPrefix("/"), !raw.hasPrefix("//"), raw.utf8.count <= 1024, !raw.contains("\n") else { return nil }
        // macOS automounter roots (`automountRoots`); none on Linux.
        if skippedRoots.contains(where: { raw == $0 || raw.hasPrefix($0 + "/") }) { return nil }
        lock.lock(); defer { lock.unlock() }
        if let answer = rawAnswers[raw],
           answer.label != nil || Date().timeIntervalSince(answer.checkedAt) < Self.missingRecheckInterval {
            return answer.label
        }
        if rawAnswers.count >= 16384 { rawAnswers.removeAll(keepingCapacity: true) }
        let label = resolveProjectID(raw)
        rawAnswers[raw] = (label, Date())
        return label
    }

    private func resolveProjectID(_ raw: String) -> String? {
        let path = URL(fileURLWithPath: raw).standardizedFileURL.path
        if let cached = cache[path], cached.git { return cached.label.map { fold($0) } }
        if cache.count >= 4096 { cache.removeAll(keepingCapacity: true) }
        if let name = walkToRepository(path) { return name }
        if let identity = recorded[pathKey(path)], !isInheritedFromHome(identity, path: path) { cache[path] = (identity.name, true); return identity.name }
        cache[path] = (nil, false)
        return nil
    }

    /// #185: whether a saved identity for `path` (standardized) only says that
    /// a walk from inside the home folder reached the home folder's own
    /// repository. Builds before #185 recorded that for every plain folder
    /// under home, and home itself; those records no longer answer. A walk
    /// from outside home never passes home, so there the home repository was
    /// recorded through a real linked worktree's own `.git` file, and that
    /// record still names the worktree's repository after it is removed.
    /// Disk checks only for the home repository's identity. Call with `lock`
    /// held.
    private func isInheritedFromHome(_ identity: RepositoryIdentity, path: String) -> Bool {
        guard identity.commonDirectoryID == homeRepositoryID else { return false }
        var directory = URL(fileURLWithPath: path, isDirectory: true)
        while true {
            if isHomeFolder(directory.path) { return true }
            if directory.path == "/" || directory.path.isEmpty { return false }
            directory.deleteLastPathComponent()
        }
    }

    /// Whether `path` is the home folder under any spelling: a symlink, or on
    /// a Mac other letter case, still leads to the same folder on disk.
    private func isHomeFolder(_ path: String) -> Bool {
        if homePaths.contains(path) { return true }
        var folder = stat(), homeFolder = stat()
        guard stat(path, &folder) == 0, stat(home.path, &homeFolder) == 0 else { return false }
        return folder.st_dev == homeFolder.st_dev && folder.st_ino == homeFolder.st_ino
    }

    /// The repository `path` is in, found by walking the disk now: never a
    /// remembered answer. Records the opaque identity, as every walk does.
    /// The walk ends at the home folder without looking at it (#185): home
    /// itself, and a folder with no repository between it and home, has none.
    /// Call with `lock` held.
    private func walkToRepository(_ path: String) -> String? {
        let fm = FileManager.default
        var directory = URL(fileURLWithPath: path, isDirectory: true)
        // A newly-written or removed file still belongs to its existing Git
        // ancestor. No basename or folder-layout inference is involved.
        do {
            while directory.path != "/", !homePaths.contains(directory.path) {
                let dotGit = directory.appendingPathComponent(".git")
                var isDirectory: ObjCBool = false
                if fm.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) {
                    // Home under another spelling: compared only here, so a
                    // folder without `.git` costs no extra disk check.
                    if isHomeFolder(directory.path) { break }
                    var common = dotGit
                    if !isDirectory.boolValue,
                       let content = try? String(contentsOf: dotGit, encoding: .utf8),
                       let reference = PathFormatting.gitDirReference(fromDotGitFileContent: content, relativeToDirectory: directory) {
                        common = URL(fileURLWithPath: reference)
                        if let relative = try? String(contentsOf: common.appendingPathComponent("commondir"), encoding: .utf8) {
                            let trimmed = relative.trimmingCharacters(in: .whitespacesAndNewlines)
                            common = trimmed.hasPrefix("/") ? URL(fileURLWithPath: trimmed) : common.appendingPathComponent(trimmed)
                        }
                        common = common.standardizedFileURL
                    }
                    if (isDirectory.boolValue || common != dotGit), common.lastPathComponent == ".git",
                       let label = PeerUsageExchange.safeName(common.deletingLastPathComponent().lastPathComponent) {
                        registerGitProject(label)
                        let name = fold(label)
                        let identity = RepositoryIdentity(commonDirectoryID: ReadOnlyPseudonym.make("git-common", raw: common.resolvingSymlinksInPath().path), name: name)
                        recorded[pathKey(path)] = identity
                        recorded[pathKey(directory.path)] = identity
                        cache[path] = (name, true)
                        return name
                    }
                }
                if directory.path == searchBoundary { break }
                directory.deleteLastPathComponent()
            }
        }
        return nil
    }

    /// #176: the repository a T3 Code project's checkout folder is in, by a
    /// walk of the disk, never a remembered answer (a refilled or cached
    /// resolution would outlive a removed `.git`). Kept for one T3 read.
    private func checkoutRepository(_ raw: String, readID: Int) -> String? {
        guard raw.hasPrefix("/"), !raw.hasPrefix("//"), raw.utf8.count <= 1024, !raw.contains("\n"),
              !skippedRoots.contains(where: { raw == $0 || raw.hasPrefix($0 + "/") }) else { return nil }
        lock.lock(); defer { lock.unlock() }
        if checkoutReadID != readID { checkoutAnswers.removeAll(); checkoutReadID = readID }
        if let answer = checkoutAnswers[raw] { return answer }
        let path = URL(fileURLWithPath: raw).standardizedFileURL.path
        let name = FileManager.default.fileExists(atPath: path) ? walkToRepository(path) : nil
        checkoutAnswers[raw] = .some(name)
        return name
    }
}

extension UsageLedgerStore {
    /// v6 is attribution-only. Provenance for local Hermes facts is re-read
    /// from the source's cwd, never inferred from tools or touched folders.
    func migrateNonProjectAttribution() throws {
        let resolver = UsageProjectResolver.shared
        for (_, name) in try metadataValues(withPrefix: "git_project.") { resolver.registerGitProject(name) }
        let registry = SourceRegistry.current
        let home = registry.homeURL
        let profiles = registry.all(.hermes)
        var excluded = Set(["profiles", "home", "scratch", "tmp", ".hermes", ".claude", ".codex", ".config", ".local", "cache", "agents", "worktrees", "folders", home.lastPathComponent.lowercased()])
        for dir in profiles.map(\.root) {
            if let config = try? String(contentsOf: dir.appendingPathComponent("config.yaml"), encoding: .utf8),
               let cwd = UsageProjectResolver.terminalWorkingDirectory(config: config, home: home) {
                excluded.insert(URL(fileURLWithPath: cwd).lastPathComponent.lowercased())
            }
        }
        let known = Set(resolver.gitProjectNames.map { $0.lowercased() })
        for label in excluded.subtracting(known) {
            try withStatement("UPDATE usage_fact SET project_id = NULL WHERE lower(project_id) = ?;") { statement in
                try bind(statement, 1, label); try stepToCompletion(statement)
            }
        }
        // No local filesystem can validate another Mac's cwd. Preserve its
        // explicit shared project, and leave unnamed imports unassigned.
        let rows = try withStatement("SELECT fact_id, profile_id, coalesce(child_session_id, parent_session_id) FROM usage_fact WHERE harness = 'hermes' AND source_event_id NOT LIKE 'peer-%';") { statement in
            var rows: [(Int64, String?, String?)] = []
            while try stepRow(statement) { rows.append((sqlite3_column_int64(statement, 0), columnText(statement, 1), columnText(statement, 2))) }
            return rows
        }
        var projectsByProfile: [String: [String: String]] = [:]
        for profile in Set(rows.compactMap { $0.1 }) where PeerUsageExchange.safeName(profile) != nil {
            guard let directory = profiles.first(where: { ($0.profileName ?? "default") == profile })?.root else { continue }
            var db: OpaquePointer?
            let path = directory.appendingPathComponent("state.db").path
            guard sqlite3_open_v2("file:" + path + "?mode=ro", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let db else { if let db { sqlite3_close(db) }; continue }
            defer { sqlite3_close(db) }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT id, cwd FROM sessions;", -1, &statement, nil) == SQLITE_OK, let statement else { continue }
            defer { sqlite3_finalize(statement) }
            var values: [String: String] = [:]
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let id = sqlite3_column_text(statement, 0), let cwd = sqlite3_column_text(statement, 1),
                      let project = resolver.hermesProjectID(forWorkingDirectory: String(cString: cwd)) else { continue }
                values[String(cString: id)] = project
            }
            projectsByProfile[profile] = values
        }
        for (id, profile, session) in rows {
            let project = profile.flatMap { projectsByProfile[$0] }.flatMap { values in session.flatMap { values[$0] } }
            try withStatement("UPDATE usage_fact SET project_id = ? WHERE fact_id = ?;") { statement in
                try bind(statement, 1, project); try bindInt64(statement, 2, id); try stepToCompletion(statement)
            }
        }
        for name in resolver.gitProjectNames { try writeMetadata(key: "git_project." + name.lowercased(), value: name) }
    }

    /// v5 attribution-only rewrite. Counts, money, source identities, revisions,
    /// cursors and import receipts are untouched. Non-Hermes digest normalization
    /// makes replay of the same old measurement a no-op, not a new measurement.
    func migrateProjectAttribution() throws {
        try execute("UPDATE usage_fact SET project_id = profile_id, profile_id = NULL WHERE harness != 'hermes';")
        let maximum = try queryText("SELECT coalesce(max(fact_id), 0) FROM usage_fact;") ?? "0"
        try writeMetadata(key: "legacy_project_max_fact_id", value: maximum)
        try reconcileProjectNames()
        let installations = try withStatement("SELECT installation_id FROM installation;") { statement in
            var ids: [String] = []
            while try stepRow(statement) { if let id = columnText(statement, 0) { ids.append(id) } }
            return ids
        }
        for installation in installations {
            for fact in try allFacts(installationID: installation, limit: UsageLedgerMachineImport.maximumFacts) where fact.harness != .hermes {
                try withStatement("UPDATE usage_fact SET content_digest = ? WHERE installation_id = ? AND measurement_source = ? AND source_event_id = ? AND period_grain = ?;") { statement in
                    try bind(statement, 1, fact.contentDigest)
                    try bind(statement, 2, fact.installationID)
                    try bind(statement, 3, fact.measurementSource)
                    try bind(statement, 4, fact.sourceEventID)
                    try bind(statement, 5, fact.periodGrain.rawValue)
                    try stepToCompletion(statement)
                }
            }
        }
    }

    /// Canonical bytes for new writes, but old key order alone is not a
    /// changed resolution. Both production writers use the same comparison.
    func gitResolutionUpdate(key: String, identity: UsageProjectResolver.RepositoryIdentity) throws -> (String, String)? {
        let metadataKey = "git_resolution." + key
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let value = String(decoding: try encoder.encode(identity), as: UTF8.self)
        if let stored = try metadataValue(forKey: metadataKey) {
            if stored == value { return nil }
            if let decoded = try? JSONDecoder().decode(UsageProjectResolver.RepositoryIdentity.self, from: Data(stored.utf8)),
               decoded == identity { return nil }
        }
        return (metadataKey, value)
    }

    func reconcileProjectNames() throws {
        for (key, identity) in UsageProjectResolver.shared.recordedRepositories {
            if let (metadataKey, value) = try gitResolutionUpdate(key: key, identity: identity) {
                try writeMetadata(key: metadataKey, value: value)
            }
            reconciledGitResolutions.insert(key)
        }
        for (_, name) in try metadataValues(withPrefix: "git_project.") { UsageProjectResolver.shared.registerGitProject(name) }
        for name in UsageProjectResolver.shared.gitProjectNames {
            try writeMetadata(key: "git_project." + name.lowercased(), value: name)
        }
        reconciledGitNames = Set(UsageProjectResolver.shared.gitProjectNames)
        let cutoff = Int64(try metadataValue(forKey: "legacy_project_max_fact_id") ?? "0") ?? 0
        let labels = try withStatement("SELECT DISTINCT project_id FROM usage_fact WHERE project_id IS NOT NULL AND fact_id <= \(cutoff);") { statement in
            var labels: [String] = []
            while try stepRow(statement) { if let label = columnText(statement, 0) { labels.append(label) } }
            return labels
        }
        for label in labels {
            let folded = UsageProjectResolver.shared.fold(label)
            guard folded != label else { continue }
            try withStatement("UPDATE usage_fact SET project_id = ? WHERE project_id = ? AND fact_id <= \(cutoff);") { statement in
                try bind(statement, 1, folded)
                try bind(statement, 2, label)
                try stepToCompletion(statement)
            }
        }
    }
}
