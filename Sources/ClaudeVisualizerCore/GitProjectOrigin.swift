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
    static func read(commonDirectory: URL) -> Self? {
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
        return parse(text)
    }

    static func parse(_ config: String) -> Self? {
        var inside = false
        var found: Self?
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
            guard found == nil, let origin = parseURL(url) else { return nil }
            found = origin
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
enum GitProjectNames {
    static let prefix = "git_alias."

    static func aliases(records: some Sequence<UsageProjectResolver.RepositoryIdentity>,
                        known: [String]) -> [String: String] {
        typealias Identity = UsageProjectResolver.RepositoryIdentity
        var latest: [String: Identity] = [:]
        var ambiguous = Set<String>()
        for record in records where record.ownMarker != true && record.reused != true {
            let common = record.commonDirectoryID
            if let prior = latest[common] {
                if (record.seenMs ?? 0) < (prior.seenMs ?? 0) { continue }
                if prior.seenMs == record.seenMs, prior.origin != record.origin {
                    ambiguous.insert(common)
                    continue
                }
            }
            latest[common] = record
        }
        var origins: [String: Set<String>] = [:]
        var alias: [String: String] = [:]
        var standalone = Set<String>()
        for (id, record) in latest {
            let key = record.name.lowercased()
            guard !ambiguous.contains(id), let origin = record.origin, GitProjectOrigin.safeLabel(origin.name) else {
                standalone.insert(key)
                continue
            }
            origins[key, default: []].insert(origin.repositoryID)
            origins[origin.name.lowercased(), default: []].insert(origin.repositoryID)
            alias[key] = origin.name
        }
        alias = alias.filter { key, name in
            let target = name.lowercased()
            return key != target && !standalone.contains(key) && !standalone.contains(target)
                && origins[key]?.count == 1 && origins[target]?.count == 1
        }
        // Some older tools recorded a repository root without punctuation.
        // Use that spelling only when exactly one verified checkout matches.
        // Two distinct checkouts are never joined by spelling alone.
        let verified = Set(latest.values.map { $0.name.lowercased() })
        var bySpelling: [String: Set<String>] = [:]
        for record in latest.values {
            let name = alias[record.name.lowercased()] ?? record.name
            guard GitProjectOrigin.safeLabel(name) else { continue }
            for label in [record.name, name] {
                bySpelling[spelling(label), default: []].insert(name)
            }
        }
        for label in known where !verified.contains(label.lowercased()) && GitProjectOrigin.safeLabel(label) {
            let key = spelling(label)
            guard key.count >= 4, let names = bySpelling[key], names.count == 1,
                  let canonical = names.first, canonical.lowercased() != label.lowercased() else { continue }
            alias[label.lowercased()] = canonical
        }
        return alias
    }

    private static func spelling(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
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

    /// Update just the changed aliases in the same transaction as the proof.
    /// This also drops an old decision if another checkout made it ambiguous.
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
        let known = try metadataValues(withPrefix: "git_project.", limit: Self.projectMetadataRestoreLimit).map(\.1)
        let aliases = GitProjectNames.aliases(records: identities, known: known)
        let previous = try projectAliases()
        UsageProjectResolver.shared.rememberDisplayNames(aliases.values)
        for (key, name) in aliases where previous[key] != name {
            try writeMetadata(key: GitProjectNames.prefix + key, value: name)
        }
        for key in previous.keys where aliases[key] == nil {
            try withStatement("DELETE FROM ledger_metadata WHERE key = ?") { statement in
                try bind(statement, 1, GitProjectNames.prefix + key)
                try stepToCompletion(statement)
            }
        }
    }
}
