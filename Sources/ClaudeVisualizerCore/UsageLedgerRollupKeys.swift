import Foundation

/// #177 C2 (design 3.1): what a completed period's read depends on,
/// discovered from ALL its facts (closed, dirty, unbuilt days and week
/// facts alike, never from rollup rows alone) and resolved against the
/// CURRENT settings. A period key built from it replaces the old
/// fingerprint, which hashed every assignment and every Hermes database's
/// file stamp, so any Hermes write re-read every finished period.
struct UsageLedgerPeriodDependencies: Equatable {
    /// `day=rev` of every day the read can see, `week=rev` of its weeks.
    var dayRevisions = ""
    var weekRevisions = ""
    /// Each Hermes profile with facts in the period and the project
    /// settings its resolution reads (`UsageLedgerRollups.projectDependencySQL`).
    var profiles: [String] = []
    var profileDependencies: [String] = []
    /// The period's profiles' own assignments and archive state.
    var assignments: [String: String] = [:]
    var archived: [String] = []
    /// Route key, model and complete current configuration of every
    /// self-hosted model the period's facts use.
    var selfHosted: [String] = []
    /// An older writer changed self-hosted metadata nobody has explained.
    var selfHostedUnexplained = false
    /// The period has legacy week facts: composition and the weekly notes
    /// then read the composed weeks' every day.
    var hasWeekFacts = false
    /// `installation=machine` of every installation with facts in the
    /// period, in order: what the machine grouping resolves.
    var installationMachines = ""
    var machineLabels = ""

    /// The attribution and project part (the read model's revision vector).
    var projectKey: String {
        ([dayRevisions, weekRevisions] + zip(profiles, profileDependencies).map { "\($0)=\($1)" }).joined(separator: "\u{1f}")
    }
}

extension UsageLedgerStore {
    /// The dependencies of `period`'s read, in one snapshot.
    func periodDependencies(period: UsageReportPeriod) throws -> UsageLedgerPeriodDependencies {
        let query = UsageReportLedgerSource.queryWindow(for: period)
        guard let window = UsageReportLedgerSource.liftWindow(for: period),
              let firstWeek = UsageLedgerWeekSpan(weekKey: window.weekFrom),
              let lastWeek = UsageLedgerWeekSpan(weekKey: window.weekTo) else {
            throw UsageLedgerError.invalidArgument("period has no accounting window")
        }
        let ownsSnapshot = isAutocommitting
        if ownsSnapshot { try withStatement("BEGIN DEFERRED") { try stepToCompletion($0) } }
        defer { if ownsSnapshot { try? withStatement("ROLLBACK") { try stepToCompletion($0) } } }
        var out = UsageLedgerPeriodDependencies()
        func text(_ sql: String, _ bindings: [UsageLedgerBinding]) throws -> String {
            try withStatement(sql) { statement in
                try bindAll(statement, bindings)
                return try stepRow(statement) ? (columnText(statement, 0) ?? "") : ""
            }
        }
        out.hasWeekFacts = try text("SELECT count(*) FROM usage_fact WHERE period_grain = 'week' AND week_key BETWEEN ? AND ?",
                                    [.text(window.weekFrom), .text(window.weekTo)]) != "0"
        // Without week facts the read sees only the period's own days.
        let dayFrom = out.hasWeekFacts ? min(window.dayFrom, firstWeek.firstDayKey) : query.from
        let dayTo = out.hasWeekFacts ? max(window.dayTo, lastWeek.lastDayKey) : query.to
        let facts = "((f.period_grain = 'day' AND f.day_key BETWEEN ? AND ?) OR (f.period_grain = 'week' AND f.week_key BETWEEN ? AND ?))"
        let span: [UsageLedgerBinding] = [.text(dayFrom), .text(dayTo), .text(window.weekFrom), .text(window.weekTo)]
        if rollupsReadable() {
            out.dayRevisions = try text("SELECT coalesce(group_concat(day_key || '=' || rev, ','), '') FROM (SELECT day_key, rev FROM usage_day_state WHERE day_key BETWEEN ? AND ? ORDER BY day_key)",
                                        [.text(dayFrom), .text(dayTo)])
            out.weekRevisions = try text("SELECT coalesce(group_concat(week_key || '=' || rev, ','), '') FROM (SELECT week_key, rev FROM usage_week_state WHERE week_key BETWEEN ? AND ? ORDER BY week_key)",
                                         [.text(window.weekFrom), .text(window.weekTo)])
            out.selfHostedUnexplained = try text("SELECT value FROM rollup_state WHERE key = 'sh_rev'", []) != text("SELECT value FROM rollup_state WHERE key = 'sh_explained'", [])
        }
        let assignments = UsageLedgerSettings.assignments()
        let assignmentsJSON = UsageLedgerSettings.json(assignments)
        let groupsJSON = UsageLedgerSettings.json(UsageLedgerSettings.normalized(UsageLedgerSettings.groups()))
        try withStatement("SELECT p.profile_id, \(UsageLedgerRollups.projectDependencySQL(profile: "p.profile_id")) FROM (SELECT DISTINCT f.profile_id FROM usage_fact f WHERE f.harness = 'hermes' AND f.profile_id IS NOT NULL AND \(facts)) p ORDER BY p.profile_id") { statement in
            try bindAll(statement, [.text(assignmentsJSON), .text(groupsJSON)] + span)
            while try stepRow(statement) {
                guard let profile = columnText(statement, 0) else { continue }
                out.profiles.append(profile)
                out.profileDependencies.append(columnText(statement, 1) ?? "")
            }
        }
        let lowered = Set(out.profiles.map { $0.lowercased() })
        out.assignments = assignments.filter { lowered.contains($0.key.lowercased()) }
        out.archived = UsageLedgerSettings.archived().filter { lowered.contains($0) }.sorted()
        let host = "coalesce((SELECT m.value FROM ledger_metadata m WHERE m.key = r.k),'')"
        try withStatement("SELECT r.k || '|' || \(UsageLedgerRollups.selfHostedDependencySQL(host: host, model: "r.m")) FROM (SELECT DISTINCT \(UsageLedgerRollups.routeKeySQL) k, f.model m FROM usage_fact f WHERE f.billing_class = 'localSelfHosted' AND \(facts)) r ORDER BY 1") { statement in
            try bindAll(statement, span)
            while try stepRow(statement) { out.selfHosted.append(columnText(statement, 0) ?? "") }
        }
        // Every installation the period's facts name, with the machine the
        // machine grouping resolves it to (`none`: no installation row); other
        // installations never move the key.
        out.installationMachines = try text("SELECT coalesce(group_concat(m, ';'), '') FROM (SELECT DISTINCT f.installation_id || '=' || coalesce((SELECT i.machine_id FROM installation i WHERE i.installation_id = f.installation_id), char(0) || 'none') m FROM usage_fact f WHERE \(facts) ORDER BY 1)", span)
        out.machineLabels = try text("SELECT coalesce(group_concat(key || '=' || value, ';'), '') FROM (SELECT key, value FROM ledger_metadata WHERE key >= 'machine_import.label.' AND key < 'machine_import.label/' ORDER BY key)", [])
        return out
    }

    /// The narrow key of a completed period's read: equal keys mean an equal
    /// read. `nil` when no exact key exists (no rollup revisions on this
    /// ledger, an unexplained self-hosted write, a forced inexact discovery):
    /// the caller then reads the period again, never reuses it.
    func completedPeriodKey(period: UsageReportPeriod, measurementSources: [String], notes: () -> [String]) throws -> String? {
        guard !UsageLedgerRollupControl.forcesInexactKeys, rollupsReadable() else { return nil }
        let ownsSnapshot = isAutocommitting
        if ownsSnapshot { try withStatement("BEGIN DEFERRED") { try stepToCompletion($0) } }
        defer { if ownsSnapshot { try? withStatement("ROLLBACK") { try stepToCompletion($0) } } }
        return try completedPeriodKey(period: period, measurementSources: measurementSources,
                                      dependencies: try periodDependencies(period: period), notes: notes)
    }

    /// `completedPeriodKey` over dependencies the caller discovered in the
    /// same snapshot (a read model's own).
    func completedPeriodKey(period: UsageReportPeriod, measurementSources: [String],
                            dependencies: UsageLedgerPeriodDependencies, notes: () -> [String]) throws -> String? {
        guard !UsageLedgerRollupControl.forcesInexactKeys, rollupsReadable() else { return nil }
        guard !dependencies.selfHostedUnexplained || dependencies.selfHosted.isEmpty else { return nil }
        // Scope counters can rewind in a restored database. Carry only its
        // validated incarnation, NOT the global counter (unrelated-day writes
        // must keep scoped reuse). Stripped/uncovered archives have no key.
        guard let revision = try publicationContentRevision() else { return nil }
        let incarnation = revision.split(separator: ":").dropLast().joined(separator: ":")
        var parts = ["c2", incarnation, UsageLedgerRollups.format, UsageLedgerRollups.epoch, "\(period.grain.rawValue):\(period.key)",
                     measurementSources.sorted().joined(separator: ","), dependencies.projectKey,
                     dependencies.archived.joined(separator: ","), dependencies.selfHosted.joined(separator: ";"),
                     dependencies.installationMachines, dependencies.machineLabels]
        // The weekly notes also read days after the period; their own
        // output is exact and cheap when week facts exist.
        if dependencies.hasWeekFacts { parts.append(notes().joined(separator: ";")) }
        return CLILedgerText.sha256Hex(parts.joined(separator: "\u{1e}"))
    }
}
