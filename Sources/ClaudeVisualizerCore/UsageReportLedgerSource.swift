import Foundation

/// The built-in report source: one completed period, read straight from the
/// local usage ledger and assembled into Plan 8's typed read model.
///
/// It is deliberately in Core, not in the app, so the exact path a scheduled
/// report takes — query, assemble, seal — is exercised by the regression suite
/// against an injected temporary ledger. The app layer only supplies the live
/// ledger path and the machine's measurement-source allowlist.
///
/// The ledger refuses an implicit source set by design, so this source refuses a
/// report it cannot bound: an empty allowlist is an error, never a zero total.
public struct UsageReportLedgerSource {
    /// `~/Library/Application Support/visualizer/usage-ledger.db` in the app; a temp path in tests.
    public let ledgerPath: String
    /// The measurement sources this report is allowed to read.
    public let measurementSources: [String]
    public let billing: UsageBillingSelection
    public let authority: UsageMeasurementAuthority
    /// Capacity rows the app already holds. A report never observes a provider
    /// itself, so a source that has none states that rather than inventing one.
    public let capacity: [UsageCapacityRow]
    /// Rows LISTED per drill-down section: the largest ones. Every group of
    /// the period is read and ranked first (#241), and the rest is summed in
    /// the section's `omitted`.
    public let maximumRows: Int
    /// Where session titles come from. The app reads the real tool homes;
    /// tests and benchmarks point it at a fixture home.
    public var sessionMetadata: UsageSessionMetadata = .shared
    /// Where self-hosted names and rates are read (the app: `.standard`).
    public var selfHostedDefaults: UserDefaults = .standard

    public init(
        ledgerPath: String,
        measurementSources: [String],
        billing: UsageBillingSelection = UsageBillingSelection(scope: .both),
        authority: UsageMeasurementAuthority = .additive,
        capacity: [UsageCapacityRow] = [],
        maximumRows: Int = 500
    ) {
        self.ledgerPath = ledgerPath
        self.measurementSources = measurementSources
        self.billing = billing
        self.authority = authority
        self.capacity = capacity
        self.maximumRows = min(max(1, maximumRows), UsageLedgerQueryLimits.maximumLimit)
    }

    /// The accounting window a report grain is queried over, always at day
    /// grain: a day is its single day, a week its seven Monday..Sunday days and
    /// a month its OWN days (never a borrowed week bucket). See
    /// `UsageReportGrain.ledgerGrain` for why weeks stopped asking for week buckets.
    public static func queryWindow(
        for period: UsageReportPeriod
    ) -> (grain: UsageLedgerPeriodGrain, from: String, to: String) {
        switch period.grain {
        case .day:
            return (period.grain.ledgerGrain, period.key, period.key)
        case .week, .month:
            let days = period.dayKeys
            return (period.grain.ledgerGrain, days.first ?? period.key, days.last ?? period.key)
        }
    }

    /// The ISO weeks whose WEEK-grain totals a period may fold in (s127): none
    /// for a day, the week itself for a week, and for a month the weeks that
    /// START in it. A week total is used only for an installation + harness
    /// with no day facts in that week (`UsageLedgerWeekComposition`), so a
    /// week is read from its days or from its weekly total, never both.
    public static func uncoveredWeeks(for period: UsageReportPeriod) -> [UsageLedgerWeekSpan] {
        switch period.grain {
        case .day: return []
        case .week: return UsageLedgerWeekSpan(weekKey: period.key).map { [$0] } ?? []
        case .month: return UsageLedgerWeekComposition.weeks(forMonthKey: period.key)
        }
    }

    public func readModel(
        scope: UsageReportScope,
        period: UsageReportPeriod,
        now: Date
    ) throws -> UsageReportReadModel {
        guard !measurementSources.isEmpty else {
            throw UsageReportSourceError.reportSourceUnavailable("no_measurement_sources_named")
        }
        // A manual report is a READER. `UsageLedgerStore(path:)` CREATES a
        // missing ledger owner-only and migrates it in place, so a report for a
        // period predating the ledger would silently bring an empty ledger into
        // existence and then describe it. The report therefore opens the ledger
        // through `UsageLedgerStore.openReadOnly(path:)`, which creates no
        // database, no WAL or SHM sidecar, performs no migration and writes
        // nothing at all. Absence is still stated as a missing source instead —
        // the period is retried, never sealed as a zero.
        guard FileManager.default.fileExists(atPath: ledgerPath) else {
            throw UsageReportSourceError.reportSourceUnavailable("ledger_unavailable")
        }
        let window = Self.queryWindow(for: period)
        let store: UsageLedgerStore
        do {
            store = try UsageLedgerStore.openReadOnly(path: ledgerPath, selfHostedDefaults: selfHostedDefaults)
        } catch {
            throw UsageReportSourceError.reportSourceUnavailable("ledger_unavailable")
        }
        defer { store.close() }
        // #177 C1: every statement below folds ONE lift of the period's facts,
        // built once in one read snapshot.
        let settingsBefore = UsageLedgerSettings.reuseGuard(selfHostedDefaults: selfHostedDefaults)
        var result = try store.withLiftedWindow(Self.liftWindow(for: period)) {
            try model(store: store, period: period, now: now, window: window)
        }
        if settingsBefore != UsageLedgerSettings.reuseGuard(selfHostedDefaults: selfHostedDefaults) { result.detailReuseKey = nil }
        return result
    }

    /// The facts one read model reads, lifted once (#177 C1): the query
    /// window's days, the days of every week it composes (a month's last
    /// week may end in the next month, and its notes read all of it), and
    /// the week facts of the weeks those days touch (a day report's notes
    /// read its own week's weekly totals). Anything else a read model asks
    /// for (a note's later-detail probe) lifts inline.
    static func liftWindow(for period: UsageReportPeriod) -> UsageLedgerLift.Window? {
        let window = queryWindow(for: period)
        let weeks = uncoveredWeeks(for: period)
        var dayFrom = window.from, dayTo = window.to
        if let first = weeks.first?.firstDayKey, first < dayFrom { dayFrom = first }
        if let last = weeks.last?.lastDayKey, last > dayTo { dayTo = last }
        return UsageLedgerLift.Window(dayFrom: dayFrom, dayTo: dayTo)
    }

    private func model(
        store: UsageLedgerStore,
        period: UsageReportPeriod,
        now: Date,
        window: (grain: UsageLedgerPeriodGrain, from: String, to: String)
    ) throws -> UsageReportReadModel {
        let weeks = Self.uncoveredWeeks(for: period)
        var bundles: [UsageReportQueryBundle] = []
        var rawParents: [String: String] = [:]
        for billingClass in billing.queriedBillingClasses {
            let filter = UsageLedgerFilter(
                grain: window.grain,
                periodFrom: window.from,
                periodTo: window.to,
                measurementSources: measurementSources,
                billingClass: billingClass,
                uncoveredWeeks: weeks
            )
            let overall = try store.query(filter, grouping: [], limit: 1)
            var sections: [UsageReportDimension: UsageLedgerQueryResult] = [:]
            // #241: every group, so the assembler can rank them by size
            // before it keeps `maximumRows`. A read cut here returned the
            // first groups in key order. The unknown class is in no section;
            // only its tools are read, to name them beside its bucket.
            let dimensions = billingClass == .unknown ? [UsageReportDimension.harness] : UsageReportReadModelAssembler.defaultDimensions
            for dimension in dimensions {
                sections[dimension] = try store.queryAllGroups(filter, grouping: [dimension.ledgerGrouping])
            }
            if billingClass != .unknown {
                // Which session has which parent: the keys alone, no sums.
                for pair in try store.queryGroupKeys(filter, grouping: [.childSession, .parentSession]).keys {
                    guard let child = pair[0], let parent = pair[1], child != parent else { continue }
                    rawParents[child] = parent
                }
            }
            // Only the sources that actually contributed facts are claimed. An
            // allowed source that reported nothing is not coverage.
            let contributing = Set(overall.aggregates.flatMap(\.measurementSources)).sorted()
            bundles.append(
                UsageReportQueryBundle(
                    billingClass: billingClass,
                    overall: overall,
                    sections: sections,
                    measurementSources: contributing
                )
            )
        }

        var model = try UsageReportReadModelAssembler.model(
            period: period,
            status: period.status(now: now),
            billing: billing,
            authority: authority,
            bundles: bundles,
            capacity: capacity,
            generatedAt: now,
            // Provenance is named by SCHEMA, never by file: "usage-ledger" is
            // on the redaction scan's forbidden-path list, so the same fact
            // travels under the schema name instead.
            sourceVersions: ["usage_ledger_schema": "\(UsageLedgerStore.currentSchemaVersion)"],
            qualityWarnings: weeklyTotalNotes(store: store, period: period)
                + hermesNotReadNotes(store: store, lastDayKey: window.grain == .day ? window.to
                    : (HermesLedgerStalls.lastDayKey(ofPeriod: window.to, grain: window.grain) ?? window.to)),
            reconciliation: try reconciliation(store: store, window: window, weeks: weeks),
            maximumRows: maximumRows
        )
        // #177 C2: the settings and revisions of THIS period only (its
        // profiles' assignments and groups, its days' and weeks' revisions),
        // never every assignment or the Hermes databases' file stamps.
        let dependencies = try? store.periodDependencies(period: period)
        model.revisionVector["project_assignments"] = UsageProjectAssignments.text(dependencies?.assignments ?? [:])
        model.revisionVector["project_attribution"] = ReadOnlyPseudonym.make("attribution", raw: dependencies?.projectKey ?? "")
        model.revisionVector["archived_profiles"] = (dependencies?.archived ?? []).joined(separator: ",")
        // #177 C2: the complete inputs of this read, resolved in the same
        // snapshot. `nil` (discovery failed, no exact key) means no cached
        // drill-down is ever reused for it.
        let notes = model.qualityWarnings
        model.detailReuseKey = nil
        if let dependencies, let key = try? store.completedPeriodKey(period: period, measurementSources: measurementSources, dependencies: dependencies, notes: { notes }) {
            model.detailReuseKey = key
        }
        // The parents of the sessions that are listed; a link of a session
        // with no row would point at nothing. Listed sessions are matched
        // by their ledger keys, so only they are digested.
        let listed: [UsageLedgerGrouping: Set<String>] = [
            .childSession: UsageReportReadModelAssembler.listedKeys(dimension: .childSession, bundles: bundles, billing: billing, maximumRows: maximumRows),
            .parentSession: UsageReportReadModelAssembler.listedKeys(dimension: .parentSession, bundles: bundles, billing: billing, maximumRows: maximumRows),
        ]
        for child in listed[.childSession] ?? [] {
            if let parent = rawParents[child] { model.sessionParents[UsageReportPseudonym.make(child)] = UsageReportPseudonym.make(parent) }
        }
        // A session listed under either dimension takes its fallback title
        // from the first read that names it, as before.
        let listedSessions = (listed[.childSession] ?? []).union(listed[.parentSession] ?? [])
        for section in model.sections where section.dimension.isIdentifierDimension {
            for row in section.rows { if let key = row.key { model.sessionRowBaseLabels["\(section.dimension.rawValue)|\(key)"] = row.label } }
        }
        let metadata = sessionMetadata.directory()
        let wanted = Set(model.sections.filter { $0.dimension.isIdentifierDimension }.flatMap(\.rows).compactMap(\.key))
        var labels = UsageReportDashboard.sessionLabels(directory: metadata, wanted: wanted)
        var fallbacks: [String: UsageReportDashboard.SessionLabel] = [:]
        for dimension in [UsageLedgerGrouping.childSession, .parentSession] {
            for billingClass in billing.scope.includedBillingClasses {
                let filter = UsageLedgerFilter(grain: window.grain, periodFrom: window.from, periodTo: window.to,
                                               measurementSources: measurementSources, billingClass: billingClass, uncoveredWeeks: weeks)
                // #241: read for every session and kept for the listed
                // ones. Cut to its first rows in key order, this read rarely
                // held a listed session, so its row fell back to a bare
                // "Tool session" with no project or day.
                let result = try store.queryAllGroups(filter, grouping: [dimension, .harness, .project, .profile])
                for aggregate in result.aggregates {
                    guard let raw = aggregate.groupKey[0], listedSessions.contains(raw) else { continue }
                    let key = UsageReportPseudonym.make(raw)
                    guard fallbacks[key] == nil else { continue }
                    let project = aggregate.groupKey[2].flatMap { $0.hasPrefix(UsageProjectAssignments.noProjectPrefix) ? nil : $0 }
                    fallbacks[key] = UsageReportDashboard.fallbackSessionLabel(
                        pseudonym: raw, profile: aggregate.groupKey[1] == "hermes" ? aggregate.groupKey[3] : nil, harness: aggregate.groupKey[1],
                        startedAt: aggregate.earliestSourceAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }, project: project)
                }
            }
        }
        for (key, label) in fallbacks where labels[key] == nil { labels[key] = label }
        model.sessionLabelKeys = wanted.sorted()
        model.sessionLabelFallbacks = fallbacks
        Self.apply(labels, to: &model)
        return model
    }

    /// Session titles, disambiguated, on the model and on its identifier rows.
    private static func apply(_ labels: [String: UsageReportDashboard.SessionLabel], to model: inout UsageReportReadModel) {
        let distinct = SessionLabelDisambiguator.labels(labels.map { .init(key: $0.key, label: $0.value.title) })
        model.sessionLabels = labels.mapValues { $0 }
        for (key, label) in labels { model.sessionLabels[key] = .init(title: distinct[key] ?? label.title, subtitle: label.subtitle) }
        let titles = model.sessionLabels
        let bases = model.sessionRowBaseLabels
        model.sections = model.sections.map { section in
            guard section.dimension.isIdentifierDimension else { return section }
            return UsageReportSection(dimension: section.dimension, rows: section.rows.map { row in
                // A row no title covers returns to the label its fresh read
                // gives it, never to a title a previous refresh applied.
                let base = row.key.flatMap { bases["\(row.dimension.rawValue)|\($0)"] } ?? row.label
                return UsageReportRow(dimension: row.dimension, key: row.key, label: row.key.flatMap { titles[$0]?.title } ?? base,
                               totals: row.totals, measurementSources: row.measurementSources)
            }, truncated: section.truncated, omitted: section.omitted)
        }
    }

    /// #177 C2: a completed period's reused read with its session titles
    /// read again from the current session metadata (renames, new titles,
    /// disambiguation), so no stale label travels with a reused aggregate.
    /// The ledger-derived fallback titles come from the read itself; its
    /// period key moves whenever they could.
    public func refreshingSessionLabels(_ model: UsageReportReadModel) -> UsageReportReadModel {
        var model = model
        var labels = UsageReportDashboard.sessionLabels(directory: sessionMetadata.directory(), wanted: Set(model.sessionLabelKeys))
        for (key, label) in model.sessionLabelFallbacks where labels[key] == nil { labels[key] = label }
        Self.apply(labels, to: &model)
        return model
    }

    /// Coverage notes for weeks a harness can report only as a weekly total
    /// (the legacy archive, before its transcripts), as bounded tokens that
    /// `UsageReportsPresentation.coverageNotes(for:)` turns into text:
    ///
    /// - `weekly_total_only:<harness>:<week>` — a Week/Month report counted
    ///   that week from its weekly total (no daily detail exists);
    /// - `daily_detail_unavailable:<harness>:<week>` — a Day report inside such
    ///   a week: the day's usage is inside the week total and cannot be shown;
    /// - `daily_detail_from:<harness>:<day>` — the first day with daily detail
    ///   after those weeks;
    /// - `approximate_weekly_total:<harness>:<week>` — that weekly total is an
    ///   `estimated` (corrected) figure, not a measurement.
    ///
    /// Best effort: a failed probe states nothing rather than failing the report.
    /// #244: `hermes_not_read:hermes:<since day>|<profiles>|<reasons>` when
    /// the report reaches past the last successful read of a Hermes profile
    /// whose usage is not being read. Its totals lack that usage, and the
    /// report says so instead of presenting a smaller complete figure.
    func hermesNotReadNotes(store: UsageLedgerStore, lastDayKey: String) -> [String] {
        let stalls = HermesLedgerStalls.affecting(
            HermesLedgerStalls.current(store: store), harness: nil,
            measurementSources: measurementSources, lastDayKey: lastDayKey
        )
        return HermesLedgerStalls.warningToken(stalls).map { [$0] } ?? []
    }

    func weeklyTotalNotes(store: UsageLedgerStore, period: UsageReportPeriod) -> [String] {
        let weeks: [UsageLedgerWeekSpan]
        let isDayReport: Bool
        switch period.grain {
        case .day:
            guard let date = AccountingCalendar.date(fromDayKey: period.key),
                  let span = UsageLedgerWeekSpan(weekKey: AccountingCalendar.weekKey(for: date)) else { return [] }
            weeks = [span]
            isDayReport = true
        case .week, .month:
            weeks = Self.uncoveredWeeks(for: period)
            isDayReport = false
        }
        guard !weeks.isEmpty else { return [] }
        func harnesses(_ filter: UsageLedgerFilter) -> Set<String> {
            let result = try? store.query(filter, grouping: [.harness], limit: 32)
            return Set((result?.aggregates ?? []).compactMap { $0.groupKey.first ?? nil })
        }
        var tokens: [String] = []
        // Per harness, the last day of its latest weekly-only week.
        var noted: [String: String] = [:]
        for span in weeks {
            let weekly = harnesses(UsageLedgerFilter(
                grain: .week, periodFrom: span.weekKey, periodTo: span.weekKey,
                measurementSources: measurementSources
            ))
            guard !weekly.isEmpty else { continue }
            let daily = harnesses(UsageLedgerFilter(
                grain: .day, periodFrom: span.firstDayKey, periodTo: span.lastDayKey,
                measurementSources: measurementSources
            ))
            // Weekly totals labelled `estimated` are the CORRECTED Claude Code
            // archive (s127): they are approximate, and the note says so.
            let approximate = harnesses(UsageLedgerFilter(
                grain: .week, periodFrom: span.weekKey, periodTo: span.weekKey,
                measurementSources: measurementSources, quality: .estimated
            ))
            for harness in weekly.subtracting(daily).sorted() {
                let kind = isDayReport ? "daily_detail_unavailable" : "weekly_total_only"
                tokens.append("\(kind):\(harness):\(span.weekKey)")
                if approximate.contains(harness) {
                    tokens.append("approximate_weekly_total:\(harness):\(span.weekKey)")
                }
                noted[harness] = max(noted[harness] ?? span.lastDayKey, span.lastDayKey)
            }
        }
        // The first day with daily detail after each harness's LAST weekly-only
        // week (not after the period: a later week of the period may already
        // have daily detail).
        for (harness, lastWeekly) in noted.sorted(by: { $0.key < $1.key }) {
            guard let from = AccountingCalendar.dayKey(lastWeekly, shiftedByDays: 1),
                  let to = AccountingCalendar.dayKey(from, shiftedByDays: UsageLedgerQueryLimits.maximumDayRange - 1),
                  let raw = UsageHarness(rawValue: harness) else { continue }
            let later = try? store.query(
                UsageLedgerFilter(grain: .day, periodFrom: from, periodTo: to, measurementSources: measurementSources,
                                  harness: raw),
                grouping: [], limit: 1
            )
            if let earliest = later?.aggregates.first?.earliestSourceAtMs {
                tokens.append("daily_detail_from:\(harness):\(AccountingCalendar.dayKey(forMs: earliest))")
            }
        }
        return tokens
    }

    /// The labelled unreconciled difference between the two measurement
    /// authorities. It exists only when BOTH are in the allowlist: one authority
    /// alone cannot state a difference, and an invented one would be a number no
    /// source reported. Each half is queried in its own call, so an authority
    /// that reported nothing contributes a zero FACT COUNT rather than a zero
    /// total dressed up as data.
    func reconciliation(
        store: UsageLedgerStore,
        window: (grain: UsageLedgerPeriodGrain, from: String, to: String),
        weeks: [UsageLedgerWeekSpan] = []
    ) throws -> UsageReconciliation? {
        let additiveSource = UsageMeasurementAuthority.additive.measurementSource
        let fallbackSource = UsageMeasurementAuthority.reconciliationFallback.measurementSource
        guard measurementSources.contains(additiveSource),
              measurementSources.contains(fallbackSource) else { return nil }

        func tokens(for source: String) -> Int {
            let filter = UsageLedgerFilter(
                grain: window.grain,
                periodFrom: window.from,
                periodTo: window.to,
                measurementSources: [source],
                uncoveredWeeks: weeks
            )
            guard let result = try? store.query(filter, grouping: [], limit: 1) else { return 0 }
            return result.aggregates.first.map { Int($0.counters.totalTokens ?? 0) } ?? 0
        }
        return UsageReconciliation(
            additiveTotalTokens: tokens(for: additiveSource),
            fallbackTotalTokens: tokens(for: fallbackSource)
        )
    }
}

// MARK: - Round 4: a cheap "did this period change?" check

extension UsageReportLedgerSource {
    /// The narrow key of a COMPLETED period's read (#177 C2, design 3.1):
    /// the revisions of the days and weeks the read can see (any fact,
    /// money, attribution or Git-project change moves them, in the writer's
    /// transaction), the current project settings of the period's own
    /// Hermes profiles, the current configuration of its own self-hosted
    /// models, the archive state of its profiles, machine names, the
    /// installation count, the pricing epoch and the rollup format. Equal
    /// keys mean an equal read, so the background publication reuses it
    /// (with `refreshingSessionLabels`). Attribution file stamps, other
    /// profiles' or models' settings and today's growth leave it unchanged.
    /// `nil` when no exact key can be derived: the period is read again.
    public static func periodFingerprint(ledgerPath: String, period: UsageReportPeriod,
                                         measurementSources: [String] = UsageLedgerMeasurementSources.supported,
                                         selfHostedDefaults: UserDefaults = .standard) -> String? {
        guard FileManager.default.fileExists(atPath: ledgerPath),
              let store = try? UsageLedgerStore.openReadOnly(path: ledgerPath, selfHostedDefaults: selfHostedDefaults) else { return nil }
        defer { store.close() }
        let source = UsageReportLedgerSource(ledgerPath: ledgerPath, measurementSources: measurementSources)
        let before = UsageLedgerSettings.reuseGuard(selfHostedDefaults: selfHostedDefaults)
        let key = (try? store.completedPeriodKey(period: period, measurementSources: measurementSources) {
            source.weeklyTotalNotes(store: store, period: period)
        }) ?? nil
        guard before == UsageLedgerSettings.reuseGuard(selfHostedDefaults: selfHostedDefaults) else { return nil }
        return key
    }
}
