import Foundation

extension UsageLedgerStore {
    struct SubagentHistory {
        var byProfile: [String: [UsageReportDetails.Subagent]] = [:]
        /// Profiles whose list may be missing sub-agents: a read hit the
        /// group limit. Their count is a lower bound, never a full figure.
        var incompleteProfiles: Set<String> = []
    }

    /// Period-scoped, read-only history. Parent ancestry alone is not evidence
    /// of delegation (Hermes continuations also have a parent).
    ///
    /// #231: a busy month holds more session x model groups than one report
    /// query returns (5,359 on the Mini in Nov 2026 vs 2,000), so Hermes is
    /// read one profile at a time at the engine's own maximum (the Mini's
    /// busiest profile: 860). Each read is one statement, so one consistent
    /// ledger state, and a group's profile never changes, so the reads are
    /// disjoint: nothing is skipped or counted twice by a concurrent write.
    func subagentHistory(filters: [UsageLedgerFilter], groupLimit: Int = UsageLedgerQueryLimits.maximumLimit) throws -> SubagentHistory {
        let records = try hermesAttributionMetadata().filter(\.isSubagent)
        guard !records.isEmpty else { return SubagentHistory() }
        struct Accumulation {
            var profile: String
            var start: Int64?
            var totals = UsageReportTotals.zero
            var models: [String: UsageReportTotals] = [:]
        }
        func key(installation: String, harness: String, profile: String?, session: String) -> String {
            [installation, harness, harness == UsageHarness.hermes.rawValue ? profile ?? "" : "", session].joined(separator: "\u{1f}")
        }
        func harness(of record: UsageSessionAttribution) -> String { record.harness ?? UsageHarness.hermes.rawValue }
        let directory = Dictionary(records.map { record in
            (key(installation: record.installationID, harness: harness(of: record), profile: record.profileID, session: record.sessionID), record)
        }, uniquingKeysWith: { first, _ in first })
        let hermesProfiles = Set(records.filter { harness(of: $0) == UsageHarness.hermes.rawValue }.map(\.profileID)).sorted()
        let grouping: [UsageLedgerGrouping] = [.installation, .profile, .childSession, .model]

        var history = SubagentHistory()
        var sessions: [String: Accumulation] = [:]
        for tool in [UsageHarness.hermes, .claudeCode, .codexCLI] {
            for base in filters {
                var filter = base; filter.harness = tool
                let scoped: [UsageLedgerFilter] = tool == .hermes
                    ? hermesProfiles.map { profile in var one = filter; one.profileID = profile; return one }
                    : [filter]
                for read in scoped {
                    let result = try query(read, grouping: grouping, limit: groupLimit)
                    if result.truncated {
                        history.incompleteProfiles.formUnion(records.filter {
                            harness(of: $0) == tool.rawValue && (read.profileID == nil || $0.profileID == read.profileID)
                        }.map(\.profileID))
                    }
                    for aggregate in result.aggregates {
                        guard let installation = aggregate.groupKey[0], let session = aggregate.groupKey[2] else { continue }
                        let id = key(installation: installation, harness: tool.rawValue, profile: aggregate.groupKey[1], session: session)
                        guard let record = directory[id] else { continue }
                        var current = sessions[id] ?? Accumulation(profile: record.profileID, start: record.startedAtMs ?? aggregate.earliestSourceAtMs)
                        let totals = UsageReportReadModelAssembler.totals(aggregate)
                        current.totals = current.totals.adding(totals)
                        if let model = aggregate.groupKey[3] { current.models[model] = (current.models[model] ?? .zero).adding(totals) }
                        sessions[id] = current
                    }
                }
            }
        }
        for (id, session) in sessions {
            let models = UsageReportDetailSource.ordered(session.models.map { .init(key: $0.key, totals: $0.value) })
            history.byProfile[session.profile, default: []].append(.init(id: UsageReportPseudonym.make(id), startedAtMs: session.start, totals: session.totals, models: models))
        }
        history.byProfile = history.byProfile.mapValues { rows in rows.sorted {
            $0.startedAtMs == $1.startedAtMs ? $0.id < $1.id : ($0.startedAtMs ?? 0) > ($1.startedAtMs ?? 0)
        } }
        return history
    }
}
