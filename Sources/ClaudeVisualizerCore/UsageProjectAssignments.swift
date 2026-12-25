import Foundation

/// Owner preferences, not source facts. A fresh snapshot is bound into each
/// query, so edits reattribute history without changing a measurement/revision.
public enum UsageProjectAssignments {
    public static let didChange = Notification.Name("visualizer.projects.changed")
    public static let defaultsKey = "hermesProjectAssignments"
    public static let noProjectPrefix = "no-project:"

    public static func parse(_ text: String) -> [String: String]? {
        if text.isEmpty { return [:] }
        var result: [String: String] = [:]
        for item in text.split(separator: ",", omittingEmptySubsequences: false) {
            let parts = item.split(separator: "=", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let profile = PeerUsageExchange.safeName(String(parts[0])),
                  let project = PeerUsageExchange.safeName(String(parts[1])),
                  !profile.contains(":"), !project.hasPrefix(noProjectPrefix),
                  result[profile.lowercased()] == nil else { return nil }
            result[profile.lowercased()] = project
        }
        return result.count <= 256 ? result : nil
    }

    public static func load(defaults: UserDefaults = .standard) -> [String: String] {
        parse(defaults.string(forKey: defaultsKey) ?? "") ?? [:]
    }

    public static func text(_ values: [String: String]) -> String {
        values.keys.sorted().map { "\($0)=\(values[$0]!)" }.joined(separator: ",")
    }

    public static func projectLabel(_ key: String?) -> String {
        guard let key else { return "Unknown project" }
        if key.hasPrefix(noProjectPrefix) {
            return "No project"
        }
        // Grouping is case-insensitive (lowercased keys); the generic peer
        // label keeps its published capitalisation. The stored key stays
        // "Other Mac project" (ledger rows, migration-free); #138 only shows
        // it in today's wording.
        if key.hasPrefix("pu2-") || key.lowercased() == "other mac project" { return "Other machine project" }
        if let group = UsageProjectPreferences().groups.keys.first(where: { $0.lowercased() == key.lowercased() }) { return group }
        return UsageProjectResolver.shared.displayName(key)
    }
}

/// Local owner preferences. Only safe basenames cross the query/export boundary.
/// Groups and assignments share UserDefaults; source facts remain immutable.
public final class UsageProjectPreferences {
    public static let groupsKey = "usageProjectGroups"
    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public var groups: [String: [String]] {
        guard let data = defaults.data(forKey: Self.groupsKey),
              let raw = try? JSONDecoder().decode([String: [String]].self, from: data) else { return [:] }
        return raw.filter { Self.valid($0.key) && $0.value.allSatisfy(Self.valid) }
    }
    private static func valid(_ value: String) -> Bool {
        UsageProjectAssignments.parse("profile=" + value) != nil && !value.contains(":")
    }
    private func save(_ groups: [String: [String]], assignments: [String: String]? = nil) throws {
        guard groups.count <= 256 else { throw UsageLedgerError.invalidArgument("At most 256 groups are supported.") }
        defaults.set(try JSONEncoder().encode(groups), forKey: Self.groupsKey)
        if let assignments { defaults.set(UsageProjectAssignments.text(assignments), forKey: UsageProjectAssignments.defaultsKey) }
        NotificationCenter.default.post(name: UsageProjectAssignments.didChange, object: nil)
    }
    /// Why a group name is refused, in words the Settings field can show
    /// (1.5.2: the bare refusal surfaced as "UsageLedgerError error 0").
    private func checkGroupName(_ name: String, replacing current: String? = nil) throws {
        guard Self.valid(name) else {
            throw UsageLedgerError.invalidArgument("Use a simple group name, not a path.")
        }
        if UsageProjectResolver.shared.gitProjectNames.contains(where: { $0.lowercased() == name.lowercased() }) {
            throw UsageLedgerError.invalidArgument("'\(name)' is already a repository name. Pick another group name.")
        }
        if groups.keys.contains(where: { $0.lowercased() == name.lowercased() && $0 != current }) {
            throw UsageLedgerError.invalidArgument("A group named '\(name)' already exists.")
        }
    }
    public func createGroup(_ name: String, repositories: [String] = []) throws {
        try checkGroupName(name)
        guard repositories.allSatisfy(Self.valid) else {
            throw UsageLedgerError.invalidArgument("Choose known Git repositories for the group.")
        }
        var values = groups; values[name] = Array(Set(repositories.map { $0.lowercased() })).sorted(); try save(values)
    }
    public func renameGroup(_ name: String, to newName: String) throws {
        guard let members = groups[name] else {
            throw UsageLedgerError.invalidArgument("That group no longer exists.")
        }
        try checkGroupName(newName, replacing: name)
        var values = groups; values.removeValue(forKey: name); values[newName] = members
        let assignments = UsageProjectAssignments.load(defaults: defaults).mapValues { $0.lowercased() == name.lowercased() ? newName : $0 }
        try save(values, assignments: assignments)
    }
    public func deleteGroup(_ name: String) throws {
        var values = groups; values.removeValue(forKey: name)
        let assignments = UsageProjectAssignments.load(defaults: defaults).filter { $0.value.lowercased() != name.lowercased() }
        try save(values, assignments: assignments)
    }
    public func addRepository(_ repository: String, to group: String, knownRepositories: [String]) throws {
        guard groups[group] != nil, knownRepositories.contains(where: { $0.lowercased() == repository.lowercased() }), Self.valid(repository) else {
            throw UsageLedgerError.invalidArgument("Choose a known Git repository and group.")
        }
        var values = groups; values[group] = Array(Set((values[group] ?? []) + [repository.lowercased()])).sorted(); try save(values)
    }
    public func removeRepository(_ repository: String, from group: String, aliases: [String: String] = [:]) throws {
        guard groups[group] != nil else { throw UsageLedgerError.invalidArgument("Unknown group.") }
        var values = groups
        values[group]?.removeAll { (aliases[$0.lowercased()] ?? $0).lowercased() == repository.lowercased() }
        try save(values)
    }
    public func assign(_ profile: String, to target: String?, knownRepositories: [String]) throws {
        try assign([profile], to: target, knownRepositories: knownRepositories)
    }

    public func assign(_ profiles: [String], to target: String?, knownRepositories: [String]) throws {
        let groups = self.groups
        guard profiles.allSatisfy(Self.valid), target == nil || (knownRepositories + Array(groups.keys)).contains(where: { $0.lowercased() == target?.lowercased() }) else {
            throw UsageLedgerError.invalidArgument("Choose a known Git repository or group.")
        }
        var assignments = UsageProjectAssignments.load(defaults: defaults)
        for profile in profiles { assignments[profile.lowercased()] = target }
        guard UsageProjectAssignments.parse(UsageProjectAssignments.text(assignments)) == assignments else {
            throw UsageLedgerError.invalidArgument("Use at most 256 profile assignments with simple names.")
        }
        try save(groups, assignments: assignments)
    }
}

/// Archiving is a local visibility preference, never a ledger deletion or filter.
public enum UsageProfileArchive {
    public static let defaultsKey = "usageArchivedProfiles"
    public static func load(defaults: UserDefaults = .standard) -> Set<String> {
        Set((defaults.string(forKey: defaultsKey) ?? "").split(separator: ",").map { String($0).lowercased() })
    }
    public static func setArchived(_ profile: String, archived: Bool, defaults: UserDefaults = .standard) throws {
        try setArchived([profile], archived: archived, defaults: defaults)
    }
    public static func setArchived(_ profiles: [String], archived: Bool, defaults: UserDefaults = .standard) throws {
        guard profiles.allSatisfy({ UsageProjectAssignments.parse($0 + "=project") != nil }) else {
            throw UsageLedgerError.invalidArgument("Use a safe profile name.")
        }
        var values = load(defaults: defaults)
        let names = profiles.map { $0.lowercased() }
        if archived { values.formUnion(names) } else { values.subtract(names) }
        defaults.set(values.sorted().joined(separator: ","), forKey: defaultsKey)
        NotificationCenter.default.post(name: UsageProjectAssignments.didChange, object: nil)
    }
    public static func visible(_ profiles: [String], archived: Set<String> = load(), includeArchived: Bool = false) -> [String] {
        profiles.filter { includeArchived || !archived.contains($0.lowercased()) }
    }
    public static var knownProfiles: [String] { SourceRegistry.current.all(.hermes).compactMap(\.profileName) }
    public static func isFound(_ profile: String, registry: SourceRegistry = .current) -> Bool {
        let root = profile.lowercased() == "default" ? registry.primary(.hermes).root : registry.all(.hermes).first { $0.profileName?.lowercased() == profile.lowercased() }?.root
        return root.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }
}

extension UsageLedgerStore {
    public func projectSettingsInventory(includeArchived: Bool = false) throws -> (profiles: [String], projects: [String]) {
        let profiles = try withStatement("SELECT DISTINCT profile_id FROM usage_fact WHERE harness = 'hermes' AND profile_id IS NOT NULL AND profile_id NOT LIKE 'pu2-%' AND profile_id != 'Other Mac profile' ORDER BY profile_id LIMIT 256;") { statement in
            var values: [String] = []
            while try stepRow(statement) {
                if let value = columnText(statement, 0), PeerUsageExchange.safeName(value) != nil,
                   value != "Other Mac profile" { values.append(value) }
            }
            return values
        }
        return (UsageProfileArchive.visible(profiles, includeArchived: includeArchived), try offeredProjectNames())
    }

    /// #205: the repositories a person can pick for an assignment or a
    /// group: every verified name (`GitProjectNames.catalog`) once, under
    /// the name its usage is shown under. Never a name a tool merely
    /// recorded, a scratch copy's or a historic cwd label. A record saved by
    /// 1.5.38 or earlier says nothing about its folder (#200): its name is
    /// offered only while usage is recorded under it, until a walk finds the
    /// repository again.
    func offeredProjectNames() throws -> [String] {
        func names(_ sql: String) throws -> Set<String> {
            try withStatement(sql) { statement in
                var values = Set<String>()
                while try stepRow(statement) { if let value = columnText(statement, 0) { values.insert(value) } }
                return values
            }
        }
        let walked = try names("""
            SELECT DISTINCT lower(json_extract(value, '$.name')) FROM ledger_metadata
            WHERE key LIKE 'git_resolution.git-path-%' AND json_valid(value) AND json_extract(value, '$.seenMs') IS NOT NULL;
            """)
        let used = try names("SELECT DISTINCT lower(project_id) FROM usage_fact WHERE project_id IS NOT NULL;")
        let verified = try verifiedProjectNames().filter { walked.contains($0.key) || used.contains($0.key) }
        return GitProjectNames.Catalog(verified: verified, aliases: try projectAliases()).listed
            .filter { PeerUsageExchange.safeName($0) != nil }
    }
}
