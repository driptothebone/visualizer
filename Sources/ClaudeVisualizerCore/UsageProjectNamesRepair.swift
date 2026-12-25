import Foundation

/// #205: the one-time regrouping of saved usage under verified project names.
///
/// Nothing is rewritten. Every fact keeps the folder name its source
/// recorded, its tokens and its money; what changes is which names count as
/// projects (`GitProjectNames.catalog`, kept as `git_verified.*`). Usage
/// under a name that is no verified repository is then counted under "No
/// project", and comes back under its name by itself when a walk of the disk
/// confirms the repository.
///
/// The repair runs once per ledger, when a build with #205 first opens it
/// for writing, and keeps what it found as counts only (never a name or a
/// path): how many names usage was listed under and how many Settings
/// offered, before and after, with the rows and tokens that have a project
/// and the totals, which it must leave equal.
public enum UsageProjectNamesRepair {
    public static let progressKey = "project_names_repair.v1"

    public struct Counts: Codable, Equatable, Sendable {
        /// Names usage is listed under (the Analytics Project choices of all time).
        public var projects = 0
        /// Names Settings offers for assignments and groups.
        public var choices = 0
        public var rowsWithProject = 0
        public var tokensWithProject: Int64 = 0
        /// Every row and token of the ledger, with or without a project.
        public var rows = 0
        public var tokens: Int64 = 0

        public var rowsWithoutProject: Int { rows - rowsWithProject }
        public var tokensWithoutProject: Int64 { tokens - tokensWithProject }
    }

    public struct Record: Codable, Equatable, Sendable {
        public var done = true
        public var before = Counts()
        public var after = Counts()

        /// The totals are the same rows and tokens on both sides.
        public var totalsUnchanged: Bool { before.rows == after.rows && before.tokens == after.tokens }
    }

    /// What usage counted as a project before #205: a name the ledger had
    /// registered (`git_project.*`, which also held roots a tool merely
    /// recorded) for this machine's Claude Code, Codex and oldest rows, and
    /// any name at all for the rest and for another machine's rows.
    static let earlierRepositorySQL = """
        CASE WHEN f.source_event_id NOT LIKE 'peer-%' AND (
                 f.measurement_source IN ('\(CLILedgerMeasurementSource.claudeCode)','\(CLILedgerMeasurementSource.codexCLI)')
                 OR f.fact_id <= coalesce((SELECT CAST(value AS INTEGER) FROM ledger_metadata WHERE key = 'git_only_project_cutoff_v1'),0))
             AND lower(f.project_id) NOT IN (SELECT lower(value) FROM ledger_metadata WHERE key LIKE 'git_project.%')
        THEN NULL ELSE \(GitProjectNames.lookupSQL("f.project_id")) END
        """

    public static func record(in store: UsageLedgerStore) throws -> Record? {
        guard let text = try store.metadataValue(forKey: progressKey) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: Data(text.utf8))
    }

    static func line(_ record: Record) -> String {
        func side(_ counts: Counts) -> String {
            "\(counts.projects) names listed, \(counts.choices) offered in Settings, "
                + "\(counts.rowsWithProject) of \(counts.rows) rows and \(counts.tokensWithProject) of \(counts.tokens) tokens under a project"
        }
        return "before: \(side(record.before)); after: \(side(record.after)); totals \(record.totalsUnchanged ? "unchanged" : "CHANGED")"
    }
}

extension UsageLedgerStore {
    /// The counts of `UsageProjectNamesRepair.Counts` for one rule
    /// (`repositorySQL` over `usage_fact f`) and one list of offered names.
    func projectNameCounts(repositorySQL: String, choices: Int) throws -> UsageProjectNamesRepair.Counts {
        var counts = UsageProjectNamesRepair.Counts()
        counts.choices = choices
        try withStatement("""
            SELECT count(DISTINCT lower(r.repository)), coalesce(sum(r.repository IS NOT NULL), 0),
                   coalesce(sum(CASE WHEN r.repository IS NOT NULL THEN r.tokens ELSE 0 END), 0), count(*), coalesce(sum(r.tokens), 0)
            FROM (SELECT coalesce(f.total_tokens, 0) tokens, \(repositorySQL) repository FROM usage_fact f) r;
            """) { statement in
            guard try stepRow(statement) else { return }
            counts.projects = Int(columnInt64(statement, 0) ?? 0)
            counts.rowsWithProject = Int(columnInt64(statement, 1) ?? 0)
            counts.tokensWithProject = columnInt64(statement, 2) ?? 0
            counts.rows = Int(columnInt64(statement, 3) ?? 0)
            counts.tokens = columnInt64(statement, 4) ?? 0
        }
        return counts
    }

    /// Runs the repair when this ledger has no record of it. Call inside a
    /// transaction, with every `git_resolution.*` record in `records`.
    func repairProjectNamesOnce(using records: [String: UsageProjectResolver.RepositoryIdentity]) throws {
        guard try metadataValue(forKey: UsageProjectNamesRepair.progressKey) == nil else { return }
        var record = UsageProjectNamesRepair.Record()
        let aliases = try projectAliases()
        let earlier = Set(try metadataValues(withPrefix: "git_project.", limit: Self.projectMetadataRestoreLimit)
            .map { (aliases[$0.1.lowercased()] ?? $0.1).lowercased() })
        record.before = try projectNameCounts(repositorySQL: UsageProjectNamesRepair.earlierRepositorySQL, choices: earlier.count)
        try reconcileProjectAliases(using: records)
        record.after = try projectNameCounts(repositorySQL: UsageLedgerLift.resolvedRepositorySQL, choices: try offeredProjectNames().count)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try writeMetadata(key: UsageProjectNamesRepair.progressKey, value: String(decoding: try encoder.encode(record), as: UTF8.self))
        if record.before.rows > 0 {
            NSLog("Usage project names repair: %@", UsageProjectNamesRepair.line(record))
        }
    }
}
