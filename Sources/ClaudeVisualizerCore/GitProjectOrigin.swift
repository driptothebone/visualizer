import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A display hint for a repository that Git discovery already proved. This
/// never establishes membership in a repository, including for deleted folders.
/// Only the basename and an opaque local equality key can enter the ledger.
struct GitProjectOrigin: Codable, Equatable, Sendable {
    let name: String
    let repositoryID: String

    static let maximumBytes = 256 * 1024

    /// No Git subprocess, config includes, network lookups or credential helpers.
    /// Do not follow a replaced config, or ever wait on a pipe in a checkout.
    private static func config(commonDirectory: URL) -> String? {
        let directory = open(commonDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        let fd = openat(directory, "config", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= maximumBytes else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? file.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    static func read(commonDirectory: URL) -> Self? {
        config(commonDirectory: commonDirectory).flatMap(parse)
    }

    /// #205: the folder on this disk a repository was cloned from: its one
    /// origin URL when that is an absolute path (or a `file://` URL of one).
    /// Only the resolver reads it, to find that repository by a walk; the
    /// path itself is never kept.
    static func localSource(commonDirectory: URL) -> String? {
        config(commonDirectory: commonDirectory).flatMap(localSource)
    }

    static func localSource(_ config: String) -> String? {
        guard let urls = originURLs(config), urls.count == 1, var path = urls.first else { return nil }
        if path.hasPrefix("file://") { path = String(path.dropFirst(7)) }
        guard path.hasPrefix("/"), !path.hasPrefix("//"), path.utf8.count <= 1024, !path.contains("\\"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return path
    }

    static func parse(_ config: String) -> Self? {
        guard let urls = originURLs(config), urls.count == 1, let url = urls.first else { return nil }
        return parseURL(url)
    }

    /// Every `url` of `[remote "origin"]`, in order.
    private static func originURLs(_ config: String) -> [String]? {
        var inside = false
        var found: [String] = []
        for raw in config.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inside = line == "[remote \"origin\"]"
                continue
            }
            guard inside, let equals = line.firstIndex(of: "="),
                  line[..<equals].trimmingCharacters(in: .whitespaces).lowercased() == "url" else { continue }
            var url = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if url.count > 1, url.first == "\"", url.last == "\"" { url = String(url.dropFirst().dropLast()) }
            found.append(url)
        }
        return found
    }

    private static func parseURL(_ url: String) -> Self? {
        // Accept common HTTPS, SSH and scp spellings. Local paths, URL
        // credentials, escape sequences and ambiguous config stay local.
        guard url.utf8.count <= 2048, !url.contains("%"), !url.contains("\\"),
              !url.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        let transport: String
        if !url.contains("://"), url.hasPrefix("git@"), let colon = url.firstIndex(of: ":") {
            transport = "ssh://" + url[..<colon] + "/" + url[url.index(after: colon)...]
        } else {
            transport = url
        }
        guard let parts = URLComponents(string: transport),
              let scheme = parts.scheme?.lowercased(), ["https", "ssh", "git", "http"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil || (scheme == "ssh" && parts.user == "git"),
              parts.password == nil, parts.query == nil, parts.fragment == nil else { return nil }
        var path = parts.path.split(separator: "/").map(String.init)
        guard path.count >= 2 else { return nil }
        var name = path.removeLast()
        if name.hasSuffix(".git") { name.removeLast(4) }
        let chars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard (path + [name]).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && chars.isSuperset(of: CharacterSet(charactersIn: $0)) }),
              Self.safeLabel(name) else { return nil }
        let port = parts.port.map { ":\($0)" } ?? ""
        let identity = host + port + "/" + (path + [name]).joined(separator: "/")
        return Self(name: name, repositoryID: ReadOnlyPseudonym.make("git-origin", raw: identity))
    }

    static func safeLabel(_ value: String) -> Bool {
        PeerUsageExchange.safeName(value) != nil && !value.hasPrefix(".") && !value.contains(":")
            && !PeerUsageNameGate.looksGenerated(value)
            && ReadOnlyQueryPrivacy.valueRule(value, key: "projectName", exemptIdentifiers: false) == nil
    }
}

/// Resolve names separately from the raw folder and the dated worktree proof.
/// A changed display name can regroup past usage without rewriting an event.
///
/// #205: which names are projects. Only Git records decide (the ledger's
/// `git_resolution.*`, each written when a walk found a `.git` on disk):
/// - a name is a project when a repository recorded under it is not a
///   scratch copy (`RepositoryIdentity.scratch`: its checkout lies in a
///   coding tool's own data folder) with no origin, the name was not
///   generated by a tool (`looksGenerated`), and the name stands for one
///   repository: a single Git directory, or several of which one is anchored
///   by an origin or by its own checkout outside every tool folder;
/// - two names are one project only on a recorded fact: the repository
///   recorded under one has the origin of a repository recorded under the
///   other, or is a clone of it (`aliases`). Never on spelling.
/// Everything else (a folder outside Git, a tool's recorded root that no walk
/// confirmed, a name another machine sent without saying it checked) is not
/// a project, and its usage counts under "No project".
enum GitProjectNames {
    static let prefix = "git_alias."
    /// Lowercased verified name -> its recorded spelling.
    static let verifiedPrefix = "git_verified."

    typealias Identity = UsageProjectResolver.RepositoryIdentity

    struct Catalog: Equatable, Sendable {
        /// Names a fact may carry and be counted under a project: the
        /// lowercased folder name of a recorded repository -> its spelling.
        var verified: [String: String] = [:]
        /// Lowercased name -> the name its usage is shown under.
        var aliases: [String: String] = [:]

        /// What a person can choose: every verified name under its alias.
        var listed: [String] {
            Array(Dictionary(verified.map { key, name in
                let shown = aliases[key] ?? name
                return (shown.lowercased(), shown)
            }, uniquingKeysWith: { first, second in min(first, second) }).values)
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
    }

    /// The newest record of each Git directory, and the Git directories two
    /// records of the same time disagree about.
    private static func newest(_ records: some Sequence<Identity>) -> (latest: [String: Identity], ambiguous: Set<String>) {
        var latest: [String: Identity] = [:]
        var ambiguous = Set<String>()
        // What is known about where a repository lies is never forgotten: an
        // older record of the same Git directory can hold it.
        var scratch: [String: Bool] = [:]
        for record in records where record.ownMarker != true && record.reused != true {
            let common = record.commonDirectoryID
            if let known = record.scratch { scratch[common] = (scratch[common] ?? false) || known }
            if let prior = latest[common] {
                if (record.seenMs ?? 0) < (prior.seenMs ?? 0) { continue }
                if (prior.seenMs ?? 0) == (record.seenMs ?? 0) {
                    if prior.origin != record.origin { ambiguous.insert(common) }
                    // Two records of one time: which one stands must not
                    // depend on the order they are read in.
                    if !tieOrder(prior, record) { continue }
                }
            }
            latest[common] = record
        }
        for (common, known) in scratch {
            guard let record = latest[common], record.scratch != known else { continue }
            latest[common] = record.located(scratch: known)
        }
        return (latest, ambiguous)
    }

    /// Whether `second` stands over `first` when both were seen at one time.
    private static func tieOrder(_ first: Identity, _ second: Identity) -> Bool {
        func key(_ record: Identity) -> (String, String, Int, Int64) {
            (record.name, record.origin?.repositoryID ?? "", record.ownCheckout == true ? 1 : 0, record.linkedSinceMs ?? 0)
        }
        return key(first) < key(second)
    }

    static func catalog(records: some Sequence<Identity>) -> Catalog {
        let (latest, ambiguous) = newest(records)
        var byName: [String: [(id: String, record: Identity)]] = [:]
        for (id, record) in latest { byName[record.name.lowercased(), default: []].append((id, record)) }
        func origin(_ item: (id: String, record: Identity)) -> GitProjectOrigin? {
            guard !ambiguous.contains(item.id), let origin = item.record.origin, GitProjectOrigin.safeLabel(origin.name) else { return nil }
            return origin
        }
        // The origins that go by each name, and the identities (its origin
        // and its own Git directory) of every repository recorded under it.
        var originsNamed: [String: Set<String>] = [:]
        var identities: [String: Set<String>] = [:]
        for (name, items) in byName {
            for item in items {
                identities[name, default: []].insert(item.id)
                guard let origin = origin(item) else { continue }
                identities[name, default: []].insert(origin.repositoryID)
                originsNamed[origin.name.lowercased(), default: []].insert(origin.repositoryID)
            }
        }
        var catalog = Catalog()
        for (name, items) in byName {
            // One origin for every repository recorded under the name.
            let origins = items.map(origin)
            guard let first = origins.first, let target = first, origins.allSatisfy({ $0?.repositoryID == target.repositoryID }) else { continue }
            let shown = target.name.lowercased()
            guard shown != name else { continue }
            // The other name is this repository's: one recorded under it has
            // this origin (or is the clone's source). With none recorded
            // under it, the origin's own name is taken when only one origin
            // goes by it.
            let proven = identities[shown]?.contains(target.repositoryID) == true
            let free = byName[shown] == nil && originsNamed[shown]?.count == 1
            if proven || free { catalog.aliases[name] = target.name }
        }
        for (name, items) in byName {
            guard let spelling = items.map(\.record.name).min() else { continue }
            // An origin's name alone verifies nothing: usage recorded
            // under it came from a folder of that name, not from this
            // repository, unless one is recorded under that name too.
            if catalog.aliases[name] != nil {
                catalog.verified[name] = spelling
                continue
            }
            // Whether a name may be shown is the privacy rules' question,
            // asked where it is shown: a repository they refuse is still a
            // project (the "Name not shown" choice).
            guard PeerUsageExchange.safeName(spelling) != nil, !spelling.hasPrefix("."), !looksGenerated(spelling) else { continue }
            let usable = items.filter { !($0.record.scratch == true && $0.record.origin == nil) }
            guard !usable.isEmpty else { continue }
            let anchored = usable.contains { $0.record.origin != nil || ($0.record.ownCheckout == true && $0.record.scratch == false) }
            guard items.count == 1 || anchored else { continue }
            catalog.verified[name] = spelling
        }
        return catalog
    }

    static func aliases(records: some Sequence<Identity>) -> [String: String] {
        catalog(records: records).aliases
    }

    /// A folder name a tool made, not a person: the wire rule (only hex
    /// digits and dashes or underscores), or one part of the name is a hash
    /// (eight or more hex digits, letters and digits both). Such a name is a
    /// project only through its repository's origin.
    static func looksGenerated(_ name: String) -> Bool {
        if PeerUsageNameGate.looksGenerated(name) { return true }
        let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        let digits = CharacterSet(charactersIn: "0123456789")
        for part in name.unicodeScalars.split(whereSeparator: { !CharacterSet.alphanumerics.contains($0) }) {
            guard part.count >= 8, part.allSatisfy(hex.contains) else { continue }
            let numbers = part.filter(digits.contains).count
            if numbers > 0, numbers < part.count { return true }
        }
        return false
    }

    static func lookupSQL(_ expression: String) -> String {
        "coalesce((SELECT alias.value FROM ledger_metadata alias WHERE alias.key = 'git_alias.' || lower(\(expression))), \(expression))"
    }
}

extension UsageLedgerStore {
    public func projectAliases() throws -> [String: String] {
        Dictionary(try metadataValues(withPrefix: GitProjectNames.prefix, limit: Self.projectMetadataRestoreLimit),
                   uniquingKeysWith: { first, _ in first })
    }

    /// #205: the verified names the ledger holds (lowercased -> spelling).
    public func verifiedProjectNames() throws -> [String: String] {
        Dictionary(try metadataValues(withPrefix: GitProjectNames.verifiedPrefix, limit: Self.projectMetadataRestoreLimit),
                   uniquingKeysWith: { first, _ in first })
    }

    /// Update just the changed aliases in the same transaction as the proof.
    /// This also drops an old decision if another checkout made it ambiguous.
    /// #205: and just the changed verified names (`GitProjectNames.catalog`).
    func reconcileProjectAliases(using records: [String: UsageProjectResolver.RepositoryIdentity]? = nil) throws {
        let identities: [UsageProjectResolver.RepositoryIdentity]
        if let records {
            identities = Array(records.values)
        } else {
            let decoder = JSONDecoder()
            identities = try metadataValues(withPrefix: "git_resolution.", limit: Self.projectMetadataRestoreLimit)
                .compactMap { key, value in
                    guard key.hasPrefix("git-path-") else { return nil }
                    return try? decoder.decode(UsageProjectResolver.RepositoryIdentity.self, from: Data(value.utf8))
                }
        }
        let catalog = GitProjectNames.catalog(records: identities)
        UsageProjectResolver.shared.rememberDisplayNames(catalog.aliases.values)
        try replaceMetadata(prefix: GitProjectNames.prefix, with: catalog.aliases, previous: try projectAliases())
        try replaceMetadata(prefix: GitProjectNames.verifiedPrefix, with: catalog.verified, previous: try verifiedProjectNames())
    }

    /// Fixtures: the record a walk of the disk leaves for a repository in a
    /// checkout of its own, one per name, as the only way a name becomes a
    /// project. A name `GitProjectNames.catalog` refuses stays refused.
    @_spi(LedgerOracle) public func recordRepositoriesForTesting(_ names: some Sequence<String>) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try inTransaction {
            for name in names {
                let identity = UsageProjectResolver.RepositoryIdentity(
                    commonDirectoryID: "fixture-" + name.lowercased(), name: name, ownCheckout: true, seenMs: 1, scratch: false)
                try writeMetadata(key: "git_resolution.git-path-fixture-" + name.lowercased(),
                                  value: String(decoding: try encoder.encode(identity), as: UTF8.self))
            }
            try reconcileProjectAliases()
        }
    }

    /// Writes only the entries that differ and removes the ones that left.
    private func replaceMetadata(prefix: String, with values: [String: String], previous: [String: String]) throws {
        for (key, value) in values where previous[key] != value {
            try writeMetadata(key: prefix + key, value: value)
        }
        for key in previous.keys where values[key] == nil {
            try withStatement("DELETE FROM ledger_metadata WHERE key = ?") { statement in
                try bind(statement, 1, prefix + key)
                try stepToCompletion(statement)
            }
        }
    }
}
