import Foundation
import SQLite3

/// Local filesystem only. No subprocess, remote lookup, transcript, or source path
/// is persisted. Successful and missing-path resolutions are cached per process.
public final class UsageProjectResolver: @unchecked Sendable {
    public static let shared = UsageProjectResolver()
    public struct RepositoryIdentity: Codable, Equatable, Sendable {
        public let commonDirectoryID: String
        public let name: String
        /// Display only. The folder name and the time evidence below stay
        /// independent of any rename or new remote.
        var origin: GitProjectOrigin?
        /// #185: set (true) only on a record of the home folder's own
        /// repository, when a linked worktree's own `.git` file is known to
        /// be its source. Builds before #185 recorded that repository for
        /// plain folders under home too, without telling the two apart.
        public let ownMarker: Bool?
        /// #200: the folder is in its repository's own checkout (a `.git`
        /// folder above it): its path names the repository.
        public let ownCheckout: Bool?
        /// #200: for a linked worktree, when it became this repository's
        /// (ms): the newest write of its `.git` file and of Git's `commondir`
        /// and `gitdir` for it, which must lead back to it. Git writes them
        /// at `git worktree add`; a move, repair or copy writes a newer time
        /// or breaks the way back. Nil when not known: a record saved before
        /// #200, a separate Git directory, or files that disagree.
        public let linkedSinceMs: Int64?
        /// #200: when a walk last found this (ms). A saved record says
        /// nothing about the folder after that.
        public let seenMs: Int64?
        /// #200: a walk found another repository at this path than the one
        /// recorded before, so the path alone does not say which it was.
        public let reused: Bool?
        /// #205: whether the repository's own checkout (the folder that
        /// holds its `.git`) lies in a coding tool's own data folder
        /// (`scratchFolders`): a copy a tool made to work in. Such a
        /// repository is a project only through its origin. Nil when no
        /// walk has said (a record saved before #205).
        public let scratch: Bool?

        public init(commonDirectoryID: String, name: String, ownMarker: Bool? = nil,
                    ownCheckout: Bool? = nil, linkedSinceMs: Int64? = nil, seenMs: Int64? = nil, reused: Bool? = nil,
                    scratch: Bool? = nil) {
            self.commonDirectoryID = commonDirectoryID
            self.name = name
            self.ownMarker = ownMarker
            self.ownCheckout = ownCheckout
            self.linkedSinceMs = linkedSinceMs
            self.seenMs = seenMs
            self.reused = reused
            self.scratch = scratch
        }

        fileprivate func with(ownMarker: Bool? = nil, reused: Bool? = nil, seenMs: Int64? = nil) -> RepositoryIdentity {
            var result = RepositoryIdentity(commonDirectoryID: commonDirectoryID, name: name, ownMarker: ownMarker ?? self.ownMarker,
                                            ownCheckout: ownCheckout, linkedSinceMs: linkedSinceMs,
                                            seenMs: seenMs ?? self.seenMs, reused: reused ?? self.reused, scratch: scratch)
            result.origin = origin
            return result
        }

        /// The same record with what is known about where its checkout lies.
        func located(scratch: Bool) -> RepositoryIdentity {
            var result = RepositoryIdentity(commonDirectoryID: commonDirectoryID, name: name, ownMarker: ownMarker,
                                            ownCheckout: ownCheckout, linkedSinceMs: linkedSinceMs,
                                            seenMs: seenMs, reused: reused, scratch: scratch)
            result.origin = origin
            return result
        }

        fileprivate var marked: RepositoryIdentity { with(ownMarker: true) }

        fileprivate var reusing: RepositoryIdentity { with(reused: true) }

        /// #200: the same record but for when a walk last found it: a time
        /// alone is nothing learned, and nothing a report shows.
        public func sameRecord(_ other: RepositoryIdentity?) -> Bool {
            guard let other else { return false }
            return commonDirectoryID == other.commonDirectoryID && name == other.name && ownMarker == other.ownMarker
                && ownCheckout == other.ownCheckout && linkedSinceMs == other.linkedSinceMs && reused == other.reused
                && origin == other.origin && scratch == other.scratch
        }

        /// #200: how far `seenMs` moves on before it is saved again.
        public static let seenSavingIntervalMs: Int64 = 24 * 3600 * 1000

        /// #200: whether this record must be written over `stored`, what the
        /// ledger holds: another record, or a last walk at least
        /// `seenSavingIntervalMs` later (a rewrite of saved usage trusts a
        /// saved record only up to its last walk).
        public func needsSaving(over stored: RepositoryIdentity?) -> Bool {
            guard let stored, sameRecord(stored) else { return true }
            guard let seen = seenMs else { return false }
            return seen - (stored.seenMs ?? 0) >= Self.seenSavingIntervalMs
        }

        /// What can change a report or a filter: the record without its
        /// #200 times and flags, which only decide rewrites of saved usage
        /// and new usage (that changes the ledger itself). Encodes as a
        /// record saved before #200 did.
        public struct ReportFields: Codable, Equatable, Sendable {
            public let commonDirectoryID: String
            public let name: String
            public let ownMarker: Bool?
        }

        public var reportFields: ReportFields {
            ReportFields(commonDirectoryID: commonDirectoryID, name: name, ownMarker: ownMarker)
        }

        /// #200: whether this answer for a folder shows the folder was in
        /// this repository at `at` (ms), for a permanent rewrite: a folder in
        /// its repository's own checkout, at a path no other repository was
        /// seen at, or a linked worktree that already was this repository's
        /// at `at`. A `saved` record (the folder is not on disk now) shows
        /// nothing after a walk last found it. Nothing else (an unknown time
        /// included) shows it.
        public func shows(at: Int64?, saved: Bool) -> Bool {
            if saved {
                guard let at, let seen = seenMs, at <= seen else { return false }
            }
            if ownCheckout == true { return reused != true }
            guard let since = linkedSinceMs, let at else { return false }
            return since <= at
        }
    }
    private var recorded: [String: RepositoryIdentity] = [:]
    private var origins: [String: (checkedAt: TimeInterval, origin: GitProjectOrigin?)] = [:]
    private var lastCheckoutRefresh: TimeInterval?
    /// #200: paths a walk in this process recorded. A ledger restore, which
    /// is older, never replaces them.
    private var walked: Set<String> = []
    public var recordedRepositories: [String: RepositoryIdentity] {
        lock.lock(); defer { lock.unlock() }; return recorded
    }
    public func restoreRecordedRepositories(_ values: [String: RepositoryIdentity]) {
        lock.lock(); defer { lock.unlock() }
        var learned = false
        for (key, value) in values where PeerUsageExchange.safeName(value.name) != nil && recorded[key] != value {
            // #200: a time alone is nothing learned. The later walk is kept.
            if let current = recorded[key], current.sameRecord(value) {
                if let seen = value.seenMs, seen > current.seenMs ?? 0 {
                    recorded[key] = current.with(seenMs: seen)
                }
                continue
            }
            // What is known about a record's source is never forgotten again.
            if recorded[key]?.ownMarker == true, recorded[key]?.sameRecord(value.marked) == true { continue }
            // #200: a walk in this process is newer than the ledger. A saved
            // record of another repository there is not forgotten either.
            if walked.contains(key), let current = recorded[key] {
                if current.reused != true, value.reused == true || !Self.sameName(current, value) {
                    recorded[key] = current.reusing; learned = true
                }
                continue
            }
            recorded[key] = value; registerGitProject(value.name); learned = true
        }
        if learned { markHomeWorktrees() }
        // Restored identities can answer earlier misses. #150: only a restore
        // that taught something new drops the raw-path answers; a ledger open
        // re-restores the same rows every ingest round.
        if learned { rawAnswers.removeAll() }
    }
    /// #185: tells restored records of the home folder's own repository that
    /// came from a real linked worktree from those an older build inherited
    /// for a plain folder. Only what is on record or on disk decides:
    /// - every walk also recorded the folder that holds the `.git` it found.
    ///   With no record of the home folder itself, no walk ever ended there,
    ///   so each of these records came from a worktree's own `.git` file;
    /// - Git's list of the repository's linked worktrees names the rest that
    ///   still exist, or were deleted without `git worktree remove`.
    /// The answer is kept on the record, so it outlives the worktree. Call
    /// with `lock` held.
    private func markHomeWorktrees() {
        let unmarked = recorded.filter { homeRepositoryIDs.contains($0.value.commonDirectoryID) && $0.value.ownMarker != true }
        guard let sample = unmarked.first?.value else { return }
        if recorded[pathKey(home.path)] == nil {
            for (key, identity) in unmarked { recorded[key] = identity.marked }
            return
        }
        guard let common = homeCommonDirectory else { return }
        let admin = common.appendingPathComponent("worktrees", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: admin.path)) ?? []
        for name in names.sorted().prefix(Self.maximumHomeWorktrees) {
            let folder = admin.appendingPathComponent(name, isDirectory: true)
            guard let content = try? String(contentsOf: folder.appendingPathComponent("gitdir"), encoding: .utf8) else { continue }
            // One line, `<worktree>/.git`; relative to the admin folder with
            // `worktree.useRelativePaths`.
            let line = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, line.utf8.count <= 1024, !line.contains("\n"), !line.hasPrefix("//") else { continue }
            let marker = (line.hasPrefix("/") ? URL(fileURLWithPath: line) : folder.appendingPathComponent(line)).standardizedFileURL
            let worktree = marker.deletingLastPathComponent().path
            guard marker.lastPathComponent == ".git", !isSkipped(worktree), !isHomeFolder(worktree) else { continue }
            // #195: Git's list names a path, not what was there: a walk's
            // record of another repository at that path is never replaced.
            if let known = recorded[pathKey(worktree)], !homeRepositoryIDs.contains(known.commonDirectoryID) { continue }
            // #200: the list says nothing about since when. The worktree's
            // own `.git` file, leading back here, and Git's files for it do;
            // without them the record is never enough for a permanent rewrite.
            let since = Self.linkedSince(dotGit: marker, gitDirectory: folder)
            recorded[pathKey(worktree)] = RepositoryIdentity(commonDirectoryID: Self.commonDirectoryID(common), name: sample.name,
                                                             ownMarker: true, linkedSinceMs: since,
                                                             seenMs: since == nil ? nil : Self.nowMs(),
                                                             reused: recorded[pathKey(worktree)]?.reused)
        }
    }
    private static let maximumHomeWorktrees = 1000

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
    /// #200: a live answer, with since when the linked worktree it came
    /// from has been that repository's (`RepositoryIdentity.linkedSinceMs`)
    /// and the folder whose `.git` the walk found.
    private struct Live {
        var label: String?
        var linkedSinceMs: Int64? = nil
        var root: String? = nil
        /// A saved record (the folder is gone) of a path where a walk found
        /// two repositories, and that record's last walk.
        var reused = false
        var seenMs: Int64? = nil

        /// #200: whether the answer is known to be wrong for usage at `at`
        /// (ms): the linked worktree became this repository's after it, or
        /// the folder is gone and its path was seen in two repositories,
        /// unless the record shows `at` (a linked worktree's time up to its
        /// last walk). Otherwise it answers as before #200: a saved record
        /// after its last walk too (new usage of a removed worktree read
        /// after a restart keeps its repository), and a record with no time.
        func isKnownWrong(at: Int64?) -> Bool {
            guard let at else { return false }
            if let since = linkedSinceMs, since > at { return true }
            guard reused else { return false }
            guard linkedSinceMs != nil, let seen = seenMs else { return true }
            return at > seen
        }
    }
    private var cache: [String: (answer: Live, git: Bool)] = [:]
    /// Answers keyed on the RAW path string, checked before any URL work:
    /// standardising a path and resolving symlinks both hit the disk, and
    /// doing that for every tool call every round was most of Visualizer's
    /// idle CPU (1.5.10). A miss is re-checked after ten minutes, so a folder
    /// that later becomes a repository is still picked up.
    private var rawAnswers: [String: (answer: Live, checkedAt: Date)] = [:]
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
    private var displayNames: [String: String] = [:]

    private let searchBoundary: String?
    private let home: URL
    /// #185: the home folder, as given and with symlinks resolved. The walk
    /// stops there, so a Git repository in the home folder itself (tracked
    /// dotfiles, say) is never the project of the folders under it.
    private let homePaths: Set<String>
    /// The Git common directory of a repository in the home folder itself
    /// (elsewhere when home's `.git` is a file), and its opaque identities.
    /// Builds before #185 recorded one for plain folders under home.
    private let homeCommonDirectory: URL?
    private let homeRepositoryIDs: Set<String>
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
        self.homeCommonDirectory = Self.commonDirectory(in: home)
        self.homeRepositoryIDs = Set([home.appendingPathComponent(".git"), homeCommonDirectory].compactMap { $0 }.map(Self.commonDirectoryID))
        self.configuredHomes = terminalHomes
        self.sourceRegistry = registry ?? (homeDirectory == FileManager.default.homeDirectoryForCurrentUser ? SourceRegistry.current : SourceRegistry(environment: [:], homeURL: homeDirectory))
        self.temporaryRoots = temporaryRoots
    }

    /// #205: folders under the home folder that belong to a coding tool or
    /// to the system, not to the person's work. A repository whose own
    /// checkout lies in one is a copy a tool made (a task workspace, a
    /// review clone, a plugin): `RepositoryIdentity.scratch`.
    public static let scratchFolders = [
        ".hermes", ".claude", ".codex", ".config", ".local", ".cache", ".t3", ".gemini", ".antigravity", ".opencode",
        "Library/Application Support", "Library/Caches",
    ]

    /// `scratchFolders` under this home and every registered tool folder,
    /// as given and with symlinks resolved. Call with `lock` held.
    private lazy var scratchRoots: [String] = {
        var roots = Self.scratchFolders.map { home.appendingPathComponent($0).path }
        roots += sourceRegistry.sources.map(\.root.standardizedFileURL.path).filter { !homePaths.contains($0) && $0 != "/" }
        return Array(Set(roots.flatMap { [$0, URL(fileURLWithPath: $0).resolvingSymlinksInPath().path] }))
    }()

    /// Whether `path` (a checkout folder) lies in a tool's own data folder.
    /// Call with `lock` held.
    private func isScratch(_ path: String) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return scratchRoots.contains { root in
            path == root || path.hasPrefix(root + "/") || resolved == root || resolved.hasPrefix(root + "/")
        }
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
    public func hermesProjectID(forWorkingDirectory raw: String?, at: Int64? = nil) -> String? {
        projectID(forWorkingDirectory: raw, at: at)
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

    /// Keep a canonical label's case for grouped SQL keys. Never grant the
    /// label the status of a verified working directory.
    func rememberDisplayNames(_ names: some Sequence<String>) {
        lock.withLock {
            for name in names where GitProjectOrigin.safeLabel(name) { displayNames[name.lowercased()] = name }
        }
    }

    func displayName(_ key: String) -> String {
        lock.withLock { displayNames[key.lowercased()] ?? repositories[key.lowercased()] ?? key }
    }

    public func fold(_ label: String, worktree: Bool = false) -> String {
        lock.lock(); defer { lock.unlock() }
        return repositories[label.lowercased()] ?? label
    }

    /// Only for a source field explicitly recorded as a repository root, never
    /// an arbitrary cwd or a tool-touched folder. A saved common-dir wins.
    /// #185: the home folder is no project, even recorded as a root.
    public func projectID(forRecordedRepositoryRoot raw: String?, at: Int64? = nil) -> String? {
        projectID(forWorkingDirectory: raw, at: at) ?? recordedRootName(raw)
    }

    /// The folder name of a recorded repository root that is not home.
    /// #205: a tool's record of a root is no walk of the disk. The name is
    /// kept on the usage for a later walk to confirm, and is no project
    /// until one does (`GitProjectNames.catalog`).
    private func recordedRootName(_ raw: String?) -> String? {
        guard let raw, raw.hasPrefix("/"), let name = PeerUsageExchange.safeName(URL(fileURLWithPath: raw).lastPathComponent), !name.isEmpty,
              !isHome(recordedRoot: raw) else { return nil }
        return fold(name)
    }

    /// Under a skipped root the path alone is compared: a disk check there
    /// can wait on the automounter.
    private func isHome(recordedRoot raw: String) -> Bool {
        let path = URL(fileURLWithPath: raw).standardizedFileURL.path
        return isSkipped(raw) ? homePaths.contains(path) : isHomeFolder(path)
    }

    private func isSkipped(_ raw: String) -> Bool {
        skippedRoots.contains { raw == $0 || raw.hasPrefix($0 + "/") }
    }

    /// An older ledger may never see another transcript in a verified root.
    /// T3 supplies candidate paths only. Recheck Git and the saved identity.
    func refreshRecordedCheckouts(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let due: (database: URL?, hermes: Bool)? = lock.withLock {
            guard !recorded.isEmpty, now - (lastCheckoutRefresh ?? -.infinity) >= 600 else { return nil }
            lastCheckoutRefresh = now
            defer { hermesFoldersWalked = true }
            return (t3Storage.databaseURL, !hermesFoldersWalked)
        }
        guard let due else { return false }
        let located = due.hermes ? locateHermesFolders() : false
        guard let database = due.database else { return located }
        return refreshT3Checkouts(database, now: now) || located
    }

    /// #205: once per process, the folders Hermes agents keep their working
    /// copies in (`hermesWorkFolders`, under each Hermes home) are walked
    /// when a saved record of one does not say where its checkout lies
    /// (`RepositoryIdentity.scratch`: a record saved before #205). Without
    /// this such a copy stayed a project until a session touched it again.
    /// Only folders that exist and already have a record are walked.
    private var hermesFoldersWalked = false
    static let hermesWorkFolders: [(folder: String, depth: Int)] = [("cache/scratch", 2), ("kanban/workspaces", 1)]
    private func locateHermesFolders() -> Bool {
        let fm = FileManager.default
        var folders: [String] = []
        func list(_ folder: URL, depth: Int) {
            guard depth > 0, folders.count < 2048,
                  let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return }
            for name in names.sorted().prefix(512) where !name.hasPrefix(".") {
                let child = folder.appendingPathComponent(name, isDirectory: true)
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
                folders.append(child.path)
                list(child, depth: depth - 1)
            }
        }
        for root in Set(sourceRegistry.all(.hermes).prefix(256).map(\.root.standardizedFileURL)) where !isSkipped(root.path) {
            for work in Self.hermesWorkFolders { list(root.appendingPathComponent(work.folder, isDirectory: true), depth: work.depth) }
        }
        var changed = false
        for path in folders {
            lock.withLock {
                guard let prior = recorded[pathKey(path)], prior.scratch == nil, prior.ownMarker != true,
                      let found = walkToIdentity(path), !found.identity.sameRecord(prior) else { return }
                changed = true
            }
        }
        return changed
    }

    private func refreshT3Checkouts(_ database: URL, now: TimeInterval) -> Bool {
        struct Checkout: Decodable { let root: String }
        let sql = """
            SELECT DISTINCT workspace_root AS root FROM projection_projects
            WHERE typeof(workspace_root) = 'text' AND length(workspace_root) BETWEEN 2 AND 1024
            ORDER BY workspace_root LIMIT 512
            """
        guard let rows = T3WorktreeProjects.bracketedRead(
            database, sql: sql, startingAt: T3ThreadTitles.Generation(database.path),
            decode: { try? JSONDecoder().decode([Checkout].self, from: Data($0.utf8)) }
        ) else { return false }
        var changed = false
        for row in rows {
            let path = row.root
            guard path.hasPrefix("/"), !path.hasPrefix("//"), path.utf8.count <= 1024,
                  !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !isSkipped(path) else { continue }
            let root = URL(fileURLWithPath: path).standardizedFileURL
            guard !isSkipped(root.path) else { continue }
            let key = pathKey(root.path)
            guard let prior = lock.withLock({ recorded[key] }),
                  prior.ownMarker != true, prior.reused != true, !isHomeFolder(root.path),
                  let link = Self.gitLink(in: root), link.ownCheckout,
                  prior.commonDirectoryID == Self.commonDirectoryID(link.common),
                  prior.name.lowercased() == root.lastPathComponent.lowercased() else { continue }
            lock.withLock {
                origins[prior.commonDirectoryID] = (now, originOf(commonDirectory: link.common, id: prior.commonDirectoryID))
                // #205: the walk records what a record saved earlier lacks
                // (where the checkout lies, that it is its own) with the origin.
                guard recorded[key] == prior, let found = walkToIdentity(root.path),
                      !found.identity.sameRecord(prior) else { return }
                changed = true
            }
        }
        return changed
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
        /// #195: nothing shows the folder belongs to the repository the
        /// checkout resolves to today (`T3WorktreeEvidence`).
        case notEstablished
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
    /// #195: T3 Code's records are today's (a project can be pointed at
    /// another checkout), so the folder must also be shown to belong to that
    /// repository. `durable` (a rewrite of saved usage) walks the checkout on
    /// disk now, never the answer kept for this T3 read. With `thread`, that
    /// thread must also be one of those shown to have run there (one with a
    /// run, naming the folder).
    public func t3WorktreeAnswer(forGoneDirectory raw: String, in snapshot: T3WorktreeProjects.Snapshot,
                                 durable: Bool = false, thread: String? = nil) -> T3WorktreeAnswer {
        guard snapshot.availability == .read else { return .unavailable }
        guard let record = snapshot.record(forFolder: raw) else { return .notNamed }
        guard record.projects == 1 else { return .reusedPath }
        guard let checkout = record.checkout,
              let name = checkoutRepository(checkout, readID: snapshot.readID, durable: durable) else { return .checkoutGone }
        guard T3WorktreeEvidence.establishes(folder: raw, checkout: checkout, repository: name, threads: record.threads),
              thread.map({ id in record.threads?.contains { $0.id == id && !$0.runs.isEmpty } == true }) ?? true else {
            return .notEstablished
        }
        return .repository(name)
    }

    /// #200: what a rewrite of saved usage may take for a folder.
    public enum DurableAnswer: Equatable, Sendable {
        /// The repository the folder was in when the session was seen there.
        case repository(String)
        /// The folder became its repository's linked worktree after that.
        case newer
        /// Nothing shows which repository the folder was in then: a linked
        /// worktree whose start cannot be read (moved, copied, a separate Git
        /// directory), a path another repository was seen at, a session time
        /// that is not known, or a saved record from before #200.
        case unproven
        /// No repository on disk now, and no saved record of the folder.
        case none
    }

    /// #195, for a rewrite of saved usage: the repository `raw` is in by a
    /// walk of the disk now, else visualizer's own saved record of that exact
    /// folder. Never a cached answer. #200: either one only counts when it
    /// shows the folder was in that repository at `at` (ms), the earliest
    /// time the session is known to be there (`RepositoryIdentity.shows`).
    public func durableAnswer(forWorkingDirectory raw: String?, seenAt at: Int64?) -> DurableAnswer {
        durableLookup(forWorkingDirectory: raw, seenAt: at).answer
    }

    /// `durableAnswer`, with the folder whose `.git` a walk found (nil for a
    /// saved record).
    func durableLookup(forWorkingDirectory raw: String?, seenAt at: Int64?) -> (answer: DurableAnswer, root: String?) {
        guard let raw, raw.hasPrefix("/"), !raw.hasPrefix("//"), raw.utf8.count <= 1024, !raw.contains("\n"),
              !skippedRoots.contains(where: { raw == $0 || raw.hasPrefix($0 + "/") }) else { return (.none, nil) }
        lock.lock(); defer { lock.unlock() }
        let path = URL(fileURLWithPath: raw).standardizedFileURL.path
        let walked = walkToIdentity(path)
        guard let identity = walked?.identity ?? savedIdentity(path) else { return (.none, nil) }
        if identity.shows(at: at, saved: walked == nil) { return (.repository(identity.name), walked?.root) }
        if let since = identity.linkedSinceMs, let at, since > at { return (.newer, walked?.root) }
        return (.unproven, walked?.root)
    }

    /// `durableAnswer`'s repository, or nil.
    public func durableProjectID(forWorkingDirectory raw: String?, seenAt at: Int64?) -> String? {
        if case .repository(let name) = durableAnswer(forWorkingDirectory: raw, seenAt: at) { return name }
        return nil
    }

    /// #195: `projectID(forRecordedRepositoryRoot:)` for a rewrite of saved
    /// usage: the disk now or a saved record, never a cached answer. The home
    /// folder is no project here either (#185). #200: a root on disk that
    /// does not show its repository at `at` gives only its folder name, as
    /// when it is gone: the session recorded that root itself.
    public func durableProjectID(forRecordedRepositoryRoot raw: String?, seenAt at: Int64?) -> String? {
        durableProjectID(forWorkingDirectory: raw, seenAt: at) ?? recordedRootName(raw)
    }

    /// The saved identity for `path` (standardized), unless it only says
    /// that a walk ended at the home folder's own repository (#185). Call
    /// with `lock` held.
    private func savedIdentity(_ path: String) -> RepositoryIdentity? {
        guard let identity = recorded[pathKey(path)], !isInheritedFromHome(identity, path: path) else { return nil }
        return identity
    }

    /// The saved identity's name for `path` (standardized). Call with `lock`
    /// held.
    private func savedRepository(_ path: String) -> String? {
        savedIdentity(path)?.name
    }

    /// #195: visualizer's own saved record of the repository of this exact
    /// folder. It names a path: the session-link repair uses it only to veto.
    public func recordedRepository(forFolder raw: String) -> String? {
        guard raw.hasPrefix("/"), !raw.hasPrefix("//"), raw.utf8.count <= 1024, !raw.contains("\n") else { return nil }
        lock.lock(); defer { lock.unlock() }
        return savedRepository(URL(fileURLWithPath: raw).standardizedFileURL.path)
    }

    /// The project of a Claude Code or Codex session's recorded folder: the
    /// repository it resolves to through Git, or (#176) when the folder is
    /// gone, the repository T3 Code's records name for that exact folder.
    /// Answers that needed T3 Code are kept for `missingRecheckInterval`.
    /// #200: `at` is the time of the transcript line (ms). An answer known
    /// to be wrong then (`Live.isKnownWrong`: a linked worktree that became
    /// its repository's after it, as when an old transcript is read late)
    /// names the repository only when T3 Code's checkpoints show it for
    /// that folder; otherwise the line keeps its folder's name. The answer
    /// is kept per folder, like the gone folders' answers: T3 Code's proof
    /// does not depend on the line.
    public func projectID(forSessionDirectory raw: String?, at: Int64? = nil) -> String? {
        if let found = liveAnswer(forWorkingDirectory: raw), let name = found.label {
            guard found.isKnownWrong(at: at), let folder = found.root ?? raw else { return name }
            // Kept like the gone folders' answers, by the worktree's folder.
            let key = "\u{1F}" + folder
            let now = ProcessInfo.processInfo.systemUptime
            lock.lock()
            if let answer = sessionAnswers[key], now - answer.checkedAt < Self.missingRecheckInterval {
                lock.unlock(); return answer.label
            }
            lock.unlock()
            var label: String?
            if case .repository(let shown) = t3WorktreeAnswer(forGoneDirectory: folder, in: t3Snapshot()) { label = shown }
            lock.lock(); defer { lock.unlock() }
            if sessionAnswers.count >= 16384 { sessionAnswers.removeAll(keepingCapacity: true) }
            sessionAnswers[key] = (label, now)
            return label
        }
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

    /// #200: with `at`, the time of the usage (ms), nil when the answer is
    /// known to be wrong then (`Live.isKnownWrong`): a source read late
    /// keeps no repository its folder joined later.
    public func projectID(forWorkingDirectory raw: String?, at: Int64? = nil) -> String? {
        guard let found = liveAnswer(forWorkingDirectory: raw), let name = found.label, !found.isKnownWrong(at: at) else { return nil }
        return name
    }

    private func liveAnswer(forWorkingDirectory raw: String?) -> Live? {
        // Real paths are short and never start with `//`; anything else is
        // text that slipped through and must not be walked on disk.
        guard let raw, raw.hasPrefix("/"), !raw.hasPrefix("//"), raw.utf8.count <= 1024, !raw.contains("\n") else { return nil }
        // macOS automounter roots (`automountRoots`); none on Linux.
        if skippedRoots.contains(where: { raw == $0 || raw.hasPrefix($0 + "/") }) { return nil }
        lock.lock(); defer { lock.unlock() }
        if let answer = rawAnswers[raw],
           answer.answer.label != nil || Date().timeIntervalSince(answer.checkedAt) < Self.missingRecheckInterval {
            return answer.answer
        }
        if rawAnswers.count >= 16384 { rawAnswers.removeAll(keepingCapacity: true) }
        let answer = resolveProjectID(raw)
        rawAnswers[raw] = (answer, Date())
        return answer
    }

    private func resolveProjectID(_ raw: String) -> Live {
        let path = URL(fileURLWithPath: raw).standardizedFileURL.path
        if let cached = cache[path], cached.git {
            var answer = cached.answer
            answer.label = answer.label.map { fold($0) }
            return answer
        }
        if cache.count >= 4096 { cache.removeAll(keepingCapacity: true) }
        if let found = walkToIdentity(path) {
            return Live(label: found.identity.name, linkedSinceMs: found.identity.linkedSinceMs, root: found.root)
        }
        if let identity = savedIdentity(path) {
            let answer = Live(label: identity.name, linkedSinceMs: identity.linkedSinceMs, reused: identity.reused == true,
                              seenMs: identity.seenMs)
            cache[path] = (answer, true)
            return answer
        }
        cache[path] = (Live(), false)
        return Live()
    }

    /// #185: whether a saved identity for `path` (standardized) may only say
    /// that a walk from inside the home folder reached the home folder's own
    /// repository. Builds before #185 recorded that for every plain folder
    /// under home, and home itself; those records no longer answer. A record
    /// still answers for a real linked worktree of that repository:
    /// - outside home, where no walk ever passes home;
    /// - inside home, when it or a folder above it is known to come from the
    ///   worktree's own `.git` file (`ownMarker`).
    /// Disk checks only for the home repository's identity. Call with `lock`
    /// held.
    private func isInheritedFromHome(_ identity: RepositoryIdentity, path: String) -> Bool {
        guard homeRepositoryIDs.contains(identity.commonDirectoryID), identity.ownMarker != true else { return false }
        var directory = URL(fileURLWithPath: path, isDirectory: true)
        while true {
            if isHomeFolder(directory.path) { return true }
            if directory.path == "/" || directory.path.isEmpty { return false }
            if let above = recorded[pathKey(directory.path)], above.ownMarker == true,
               homeRepositoryIDs.contains(above.commonDirectoryID) { return false }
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

    /// The Git common directory of the repository whose `.git` is in
    /// `directory`: that `.git` folder, or where a `.git` file (a linked
    /// worktree, a separate Git directory) leads. Nil when there is none, or
    /// it is not a folder named `.git`.
    private static func commonDirectory(in directory: URL) -> URL? {
        gitLink(in: directory)?.common
    }

    /// #200: what `directory`'s `.git` says: the common directory, whether
    /// it is the folder's own (`.git` is a folder), and for a linked
    /// worktree since when it is this repository's (`linkedSince`).
    struct GitLink {
        let common: URL
        let ownCheckout: Bool
        let linkedSinceMs: Int64?
    }

    static func gitLink(in directory: URL) -> GitLink? {
        let dotGit = directory.appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else { return nil }
        if isDirectory.boolValue { return GitLink(common: dotGit, ownCheckout: true, linkedSinceMs: nil) }
        guard let content = try? String(contentsOf: dotGit, encoding: .utf8),
              let reference = PathFormatting.gitDirReference(fromDotGitFileContent: content, relativeToDirectory: directory) else { return nil }
        let gitDirectory = URL(fileURLWithPath: reference)
        var common = gitDirectory
        var linked = false
        if let relative = try? String(contentsOf: common.appendingPathComponent("commondir"), encoding: .utf8) {
            let trimmed = relative.trimmingCharacters(in: .whitespacesAndNewlines)
            common = trimmed.hasPrefix("/") ? URL(fileURLWithPath: trimmed) : common.appendingPathComponent(trimmed)
            linked = true
        }
        common = common.standardizedFileURL
        guard common != dotGit, common.lastPathComponent == ".git" else { return nil }
        return GitLink(common: common, ownCheckout: false,
                       linkedSinceMs: linked ? linkedSince(dotGit: dotGit, gitDirectory: gitDirectory) : nil)
    }

    /// #200: since when the linked worktree whose `.git` file is `dotGit`
    /// has been the worktree of the repository whose Git keeps
    /// `gitDirectory` for it (ms, rounded up): the newest write of that
    /// `.git` file and of Git's `commondir` and `gitdir` there. `git worktree
    /// add` writes all three; a move, a repair or a copy without its times
    /// writes a newer one. Git's `gitdir` must lead back to `dotGit`, which
    /// must lead to `gitDirectory`: a copied or moved folder breaks one of
    /// them. Nil when any of it is missing or disagrees.
    static func linkedSince(dotGit: URL, gitDirectory: URL) -> Int64? {
        let back = gitDirectory.appendingPathComponent("gitdir")
        guard let content = try? String(contentsOf: back, encoding: .utf8) else { return nil }
        let line = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, line.utf8.count <= 1024, !line.contains("\n"), !line.hasPrefix("//") else { return nil }
        let named = (line.hasPrefix("/") ? URL(fileURLWithPath: line) : gitDirectory.appendingPathComponent(line)).standardizedFileURL
        guard named.resolvingSymlinksInPath().path == dotGit.standardizedFileURL.resolvingSymlinksInPath().path,
              let marker = try? String(contentsOf: dotGit, encoding: .utf8),
              let reference = PathFormatting.gitDirReference(fromDotGitFileContent: marker, relativeToDirectory: dotGit.deletingLastPathComponent()),
              URL(fileURLWithPath: reference).resolvingSymlinksInPath().path == gitDirectory.standardizedFileURL.resolvingSymlinksInPath().path else {
            return nil
        }
        var newest: Int64 = 0
        for file in [dotGit, gitDirectory.appendingPathComponent("commondir"), back] {
            guard let modified = modifiedMs(file) else { return nil }
            newest = max(newest, modified)
        }
        return newest
    }

    static func nowMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) }

    /// A file's last write (ms, rounded up), never following a link.
    static func modifiedMs(_ file: URL) -> Int64? {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & 0o170000 == 0o100000 else { return nil }
        #if canImport(Darwin)
        let time = info.st_mtimespec
        #else
        let time = info.st_mtim
        #endif
        let nanoseconds = Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec)
        return nanoseconds / 1_000_000 + (nanoseconds % 1_000_000 > 0 ? 1 : 0)
    }

    private static func commonDirectoryID(_ common: URL) -> String {
        ReadOnlyPseudonym.make("git-common", raw: common.resolvingSymlinksInPath().path)
    }

    /// The repository `path` is in, found by walking the disk now: never a
    /// remembered answer. Records the opaque identity, as every walk does.
    /// The walk ends at the home folder without looking at it (#185): home
    /// itself, and a folder with no repository between it and home, has none.
    /// Call with `lock` held.
    private func walkToRepository(_ path: String) -> String? {
        walkToIdentity(path)?.identity.name
    }

    /// #200: records what a walk found at a path. A path that a walk finds
    /// in another repository than its record named is remembered as
    /// reused, for good. Call with `lock` held.
    private func record(_ identity: RepositoryIdentity, at key: String) -> RepositoryIdentity {
        var identity = identity
        if let old = recorded[key], old.reused == true || !Self.sameName(old, identity) { identity = identity.reusing }
        recorded[key] = identity
        walked.insert(key)
        return identity
    }

    static func sameName(_ one: RepositoryIdentity, _ other: RepositoryIdentity) -> Bool {
        one.name.lowercased() == other.name.lowercased()
    }

    /// `walkToRepository`, with what was recorded for `path` and the folder
    /// whose `.git` it found.
    private func walkToIdentity(_ path: String) -> (identity: RepositoryIdentity, root: String)? {
        let fm = FileManager.default
        var directory = URL(fileURLWithPath: path, isDirectory: true)
        // A newly-written or removed file still belongs to its existing Git
        // ancestor. No basename or folder-layout inference is involved.
        while directory.path != "/", !homePaths.contains(directory.path) {
            if fm.fileExists(atPath: directory.appendingPathComponent(".git").path) {
                // Home under another spelling: compared only here, so a
                // folder without `.git` costs no extra disk check.
                if isHomeFolder(directory.path) { break }
                if let link = Self.gitLink(in: directory),
                   let label = PeerUsageExchange.safeName(link.common.deletingLastPathComponent().lastPathComponent) {
                    registerGitProject(label)
                    let name = fold(label)
                    let id = Self.commonDirectoryID(link.common)
                    var identity = RepositoryIdentity(commonDirectoryID: id, name: name, ownMarker: homeRepositoryIDs.contains(id) ? true : nil,
                                                      ownCheckout: link.ownCheckout ? true : nil, linkedSinceMs: link.linkedSinceMs,
                                                      seenMs: Self.nowMs(),
                                                      scratch: isScratch(link.common.deletingLastPathComponent().path))
                    if identity.ownMarker != true {
                        let now = ProcessInfo.processInfo.systemUptime
                        if now - (origins[id]?.checkedAt ?? -.infinity) >= 600 {
                            origins[id] = (now, originOf(commonDirectory: link.common, id: id))
                        }
                        identity.origin = origins[id]?.origin
                    }
                    let found = record(identity, at: pathKey(path))
                    _ = record(identity, at: pathKey(directory.path))
                    cache[path] = (Live(label: name, linkedSinceMs: found.linkedSinceMs, root: directory.path), true)
                    return (found, directory.path)
                }
            }
            if directory.path == searchBoundary { break }
            directory.deleteLastPathComponent()
        }
        return nil
    }

    /// The origin of the repository whose Git directory is `common`: its
    /// remote, or (#205) for a clone of a repository on this disk, that
    /// repository's origin, or the repository itself when it has none. A
    /// clone of a clone is followed once more and no further. The source
    /// must be a checkout a walk finds now, never a name. Call with `lock`
    /// held.
    private func originOf(commonDirectory common: URL, id: String) -> GitProjectOrigin? {
        if let remote = GitProjectOrigin.read(commonDirectory: common) { return remote }
        guard localOriginDepth < 2, let source = GitProjectOrigin.localSource(commonDirectory: common),
              !isSkipped(source) else { return nil }
        var folder = URL(fileURLWithPath: source).standardizedFileURL
        if folder.lastPathComponent == ".git" { folder.deleteLastPathComponent() }
        guard !isSkipped(folder.path) else { return nil }
        localOriginDepth += 1
        defer { localOriginDepth -= 1 }
        guard let found = walkToIdentity(folder.path),
              URL(fileURLWithPath: found.root).resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path,
              found.identity.commonDirectoryID != id, found.identity.ownMarker != true else { return nil }
        if let origin = found.identity.origin { return origin }
        guard GitProjectOrigin.safeLabel(found.identity.name) else { return nil }
        return GitProjectOrigin(name: found.identity.name, repositoryID: found.identity.commonDirectoryID)
    }
    private var localOriginDepth = 0

    /// #185: the home folder's own repository, for a T3 Code project whose
    /// checkout is home or a plain folder under it. T3 Code made a worktree
    /// from that checkout, so the checkout is in a repository, and this is
    /// the one Git finds above it. Nothing is recorded for the checkout: it
    /// is still no project of its own. Home's Git directory is read now, like
    /// the walk it stands in for: one removed since the app started names
    /// nothing. Call with `lock` held.
    private func homeRepositoryName(aboveCheckout path: String) -> String? {
        var directory = URL(fileURLWithPath: path, isDirectory: true)
        while !isHomeFolder(directory.path) {
            if directory.path == "/" || directory.path.isEmpty { return nil }
            directory.deleteLastPathComponent()
        }
        guard let common = Self.commonDirectory(in: home),
              let label = PeerUsageExchange.safeName(common.deletingLastPathComponent().lastPathComponent) else { return nil }
        registerGitProject(label)
        return fold(label)
    }

    /// #176: the repository a T3 Code project's checkout folder is in, by a
    /// walk of the disk, never a remembered answer (a refilled or cached
    /// resolution would outlive a removed `.git`). Kept for one T3 read.
    private func checkoutRepository(_ raw: String, readID: Int, durable: Bool = false) -> String? {
        guard raw.hasPrefix("/"), !raw.hasPrefix("//"), raw.utf8.count <= 1024, !raw.contains("\n"),
              !skippedRoots.contains(where: { raw == $0 || raw.hasPrefix($0 + "/") }) else { return nil }
        lock.lock(); defer { lock.unlock() }
        if checkoutReadID != readID { checkoutAnswers.removeAll(); checkoutReadID = readID }
        if !durable, let answer = checkoutAnswers[raw] { return answer }
        let path = URL(fileURLWithPath: raw).standardizedFileURL.path
        let name = FileManager.default.fileExists(atPath: path) ? walkToRepository(path) ?? homeRepositoryName(aboveCheckout: path) : nil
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
            // #200: with the session's start, when Hermes records one.
            let started = (HermesLedgerSourceReader.tableColumns(db, table: "sessions") ?? []).contains("started_at") ? "started_at" : "NULL"
            guard sqlite3_prepare_v2(db, "SELECT id, cwd, \(started) FROM sessions;", -1, &statement, nil) == SQLITE_OK, let statement else { continue }
            defer { sqlite3_finalize(statement) }
            var values: [String: String] = [:]
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let id = sqlite3_column_text(statement, 0), let cwd = sqlite3_column_text(statement, 1),
                      // #195: a rewrite of saved rows: the disk now, never a
                      // cached answer; #200: one that shows the repository then.
                      let project = resolver.durableProjectID(forWorkingDirectory: String(cString: cwd),
                                                              seenAt: HermesLedgerSourceReader.milliseconds(fromEpochSeconds: HermesLedgerSourceReader.double(statement, 2))) else { continue }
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
    /// changed resolution, nor (#200) a last walk less than a day later.
    /// Both production writers use the same comparison.
    func gitResolutionUpdate(key: String, identity: UsageProjectResolver.RepositoryIdentity) throws -> (String, String)? {
        let metadataKey = "git_resolution." + key
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let value = String(decoding: try encoder.encode(identity), as: UTF8.self)
        if let stored = try metadataValue(forKey: metadataKey) {
            if stored == value { return nil }
            if let decoded = try? JSONDecoder().decode(UsageProjectResolver.RepositoryIdentity.self, from: Data(stored.utf8)),
               !identity.needsSaving(over: decoded) { return nil }
        }
        return (metadataKey, value)
    }

    func reconcileProjectNames() throws {
        for (key, identity) in UsageProjectResolver.shared.recordedRepositories {
            if let (metadataKey, value) = try gitResolutionUpdate(key: key, identity: identity) {
                try writeMetadata(key: metadataKey, value: value)
                savedGitResolutions[key] = identity
            }
            reconciledGitResolutions.insert(key)
        }
        for (_, name) in try metadataValues(withPrefix: "git_project.") { UsageProjectResolver.shared.registerGitProject(name) }
        for name in UsageProjectResolver.shared.gitProjectNames {
            try writeMetadata(key: "git_project." + name.lowercased(), value: name)
        }
        reconciledGitNames = Set(UsageProjectResolver.shared.gitProjectNames)
        try reconcileProjectAliases()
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
