import Foundation

// MARK: - Presentation seam

/// Plan 8 pass 2 — the pure mapping the native usage-reports surface and the web
/// dashboard both render from.
///
/// Nothing here writes, queries or opens a file: it turns a typed read model into
/// the exact strings, badges, orderings and render decisions a surface prints.
/// Because it is pure, the whole presentation contract is executable in the
/// regression suite — a view cannot silently drift from the labels, the period
/// navigation rules or the capacity decisions.
public enum UsageReportsPresentation {

    /// A single session forest. Missing parents remain visible roots; cycles
    /// are broken deterministically so no measured session disappears.
    public struct SessionTree: Sendable {
        public let roots: [String]
        public let children: [String: [String]]
        public static let pageSize = 50

        public init(keys: [String], parents: [String: String]) {
            let keys = Array(Set(keys)).sorted()
            let known = Set(keys)
            var links = parents.filter { known.contains($0.key) && $0.key != $0.value }
            for key in keys {
                var seen: Set<String> = [key]
                var cursor = key
                while let parent = links[cursor] {
                    if !seen.insert(parent).inserted { links.removeValue(forKey: key); break }
                    cursor = parent
                }
            }
            var children: [String: [String]] = [:]
            for key in keys {
                if let parent = links[key] { children[parent, default: []].append(key) }
            }
            self.children = children
            self.roots = Array(Set(keys.filter { links[$0] == nil })
                .union(children.keys.filter { !known.contains($0) })).sorted()
        }

        public var pageCount: Int { max(1, (roots.count + Self.pageSize - 1) / Self.pageSize) }
        public func page(_ requested: Int) -> [String] {
            let page = min(max(0, requested), pageCount - 1)
            return Array(roots.dropFirst(page * Self.pageSize).prefix(Self.pageSize))
        }

        public func visible(page: Int, expanded: Set<String>) -> [(key: String, depth: Int)] {
            var output: [(String, Int)] = []
            func visit(_ key: String, _ depth: Int) {
                output.append((key, depth))
                if expanded.contains(key) { for child in children[key] ?? [] { visit(child, depth + 1) } }
            }
            for root in self.page(page) { visit(root, 0) }
            return output
        }
    }

    // MARK: - Startup publication

    /// The bounded set of periods the app publishes to
    /// `~/Library/Application Support/visualizer/usage-summary.json` on startup: the LIVE period for
    /// each grain (week, then month, then day) plus its immediate PREDECESSOR,
    /// so a freshly launched dashboard answers "how is this week going" and
    /// "what did the last one close at" without opening the archive. The set is
    /// deduplicated and ordered week → month → day, and its size is bounded —
    /// six periods at the very most — so the payload can never grow with the
    /// archive.
    public static func startupPeriods(now: Date) -> [UsageReportPeriod] {
        var periods: [UsageReportPeriod] = []
        for grain in [UsageReportGrain.week, .month, .day] {
            guard let live = UsageReportPeriod.containing(now, grain: grain) else { continue }
            periods.append(live)
            if let previous = live.previous {
                periods.append(previous)
            }
        }
        return periods
    }

    // MARK: - Weekly-total coverage notes (s127)

    /// Plain-language notes for the weeks a tool can only report as a weekly
    /// total (the app's weekly archive from before its transcripts): which
    /// weeks a Week/Month total took from that archive, or — on a Day report —
    /// that the day has no daily detail. Built from the
    /// `UsageReportLedgerSource.weeklyTotalNotes` tokens in
    /// `qualityWarnings`; an empty list means every figure has daily detail.
    public static func coverageNotes(
        for model: UsageReportReadModel,
        importedMachineNames: [String: String]
    ) -> [String] {
        coverageNotes(for: model) + importedMachineNotes(for: model, importedMachineNames: importedMachineNames)
    }

    /// s127 — one note per machine in the report whose data was IMPORTED from
    /// its dropped Visualizer folder (`UsageLedgerMachineImport`): named, and
    /// "approximate" when any of its figures came from its weekly summaries
    /// (the corrected Claude Code / Codex CLI weekly archive).
    /// #138: `importedMachineNames` are display names: the first machine's
    /// note shows its current name when the app passes
    /// `UsageReportMachineNames.displayNames` (`PeerMachineNaming.importedNames`).
    public static func importedMachineNotes(
        for model: UsageReportReadModel,
        importedMachineNames: [String: String]
    ) -> [String] {
        guard !importedMachineNames.isEmpty else { return [] }
        let weeklySources = Set(UsageLedgerLegacyLane.allCases.map(\.measurementSource))
        // A machine can have one row per billing class: one note per machine.
        var order: [String] = []
        var sources: [String: Set<String>] = [:]
        for section in model.sections where section.dimension == .machine {
            for row in section.sortedRows {
                guard let key = row.key, importedMachineNames[key] != nil else { continue }
                if sources[key] == nil { order.append(key) }
                sources[key, default: []].formUnion(row.measurementSources)
            }
        }
        var notes: [String] = []
        for key in order {
            // #138: the stored wire label "Other Mac" reads as "Other machine".
            // The first machine's name follows the Settings display-name
            // policy ("Studio / Lab"), not the stored-label one.
            guard let name = importedMachineNames[key].flatMap(PeerMachineNaming.importedDisplayName)
                .map(PeerMachineNaming.displayLabel) else { continue }
            if sources[key]?.contains(where: weeklySources.contains) == true {
                notes.append("\(name): imported from its weekly summaries, approximate (and from its own usage ledger "
                    + "where it kept daily detail).")
            } else {
                notes.append("\(name): imported from its own usage ledger (a copy of that machine's data).")
            }
        }
        return notes
    }

    public static func coverageNotes(for model: UsageReportReadModel) -> [String] {
        var weeklyOnly: [String: [String]] = [:]
        var dayUnavailable: [String: [String]] = [:]
        var approximate: [String: Set<String>] = [:]
        var dailyFrom: [String: String] = [:]
        var notRead: [String] = []
        for token in model.qualityWarnings {
            let parts = token.split(separator: ":", maxSplits: 2).map(String.init)
            guard parts.count == 3 else { continue }
            switch parts[0] {
            case HermesLedgerStalls.warningKind:
                // #244: a profile whose usage is not being read.
                if let note = HermesLedgerStalls.note(forWarningValue: parts[2], shortDay: shortDay) { notRead.append(note) }
            case "weekly_total_only": weeklyOnly[parts[1], default: []].append(parts[2])
            case "daily_detail_unavailable": dayUnavailable[parts[1], default: []].append(parts[2])
            case "approximate_weekly_total": approximate[parts[1], default: []].insert(parts[2])
            case "daily_detail_from": dailyFrom[parts[1]] = parts[2]
            default: continue
            }
        }
        // Missing usage first: it changes what every figure below means.
        var notes: [String] = notRead
        for harness in weeklyOnly.keys.sorted() {
            let all = (weeklyOnly[harness] ?? []).sorted()
            let rough = all.filter { approximate[harness]?.contains($0) == true }
            let exact = all.filter { approximate[harness]?.contains($0) != true }
            if !rough.isEmpty {
                // s127: the corrected Claude Code archive.
                let before = dailyFrom[harness].map { " before \(shortDay($0))" } ?? ""
                notes.append("\(harnessName(harness))\(before): approximate — corrected from weekly summaries "
                    + "that over-counted (\(rough.joined(separator: ", ")); weekly totals only).")
            }
            if !exact.isEmpty {
                var note = "\(harnessName(harness)): weekly totals only for \(exact.joined(separator: ", "))"
                if let from = dailyFrom[harness] { note += " (daily detail starts \(from))" }
                notes.append(note + ".")
            }
        }
        for harness in dayUnavailable.keys.sorted() {
            let all = (dayUnavailable[harness] ?? []).sorted()
            let weeks = all.joined(separator: ", ")
            var note = "\(harnessName(harness)): no daily detail for this day; its usage is inside the \(weeks) weekly total"
            if all.contains(where: { approximate[harness]?.contains($0) == true }) {
                note += ", which is approximate — corrected from weekly summaries that over-counted"
            }
            if let from = dailyFrom[harness] { note += " (daily detail starts \(from))" }
            notes.append(note + ".")
        }
        return notes
    }

    /// `2026-08-24` → `24 Aug` (fixed English month names; no locale).
    static func shortDay(_ dayKey: String) -> String {
        let parts = dayKey.split(separator: "-")
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard parts.count == 3, let month = Int(parts[1]), (1...12).contains(month), let day = Int(parts[2]) else {
            return dayKey
        }
        return "\(day) \(months[month - 1])"
    }

    static func harnessName(_ raw: String) -> String {
        switch UsageHarness(rawValue: raw) {
        case .claudeCode: return "Claude Code"
        case .codexCLI: return "Codex CLI"
        case .hermes: return "Hermes"
        case .opencode: return "OpenCode"
        case .antigravity: return "Antigravity"
        case .unknown, nil: return raw
        }
    }

    // MARK: - Period navigation

    /// One period's navigation state. A surface renders `<` / `>` from this and
    /// never derives its own boundary arithmetic.
    public struct PeriodNavigation: Sendable, Equatable {
        public let period: UsageReportPeriod
        public let status: UsageReportPeriodStatus
        /// `Completed` or `Live` — a live period is never presented as final.
        public let statusLabel: String
        public let boundaryLabel: String
        public let dayCount: Int
        public let previous: UsageReportPeriod?
        /// `nil` when the next period has not begun yet: a period that has not
        /// started cannot be reported on, so navigation never offers it.
        public let next: UsageReportPeriod?
        /// Only a completed period may be sealed as a canonical report.
        public let isReportable: Bool
        public let grainLabel: String

        public var key: String { period.key }
    }

    public static func navigation(
        for period: UsageReportPeriod,
        now: Date
    ) -> PeriodNavigation {
        let status = period.status(now: now)
        let days = period.dayKeys
        // A period has begun exactly when the period before it has completed
        // (`completed` is defined as `now >= next boundary`). So the next period
        // is offered only while THIS one is already completed — which is the same
        // statement as "now is at or past the next period's own start".
        let next = status == .completed ? period.next : nil
        return PeriodNavigation(
            period: period,
            status: status,
            statusLabel: status == .completed ? "Completed" : "Live",
            boundaryLabel: boundaryLabel(for: period, dayCount: days.count),
            dayCount: days.count,
            previous: period.previous,
            next: next,
            isReportable: status == .completed,
            grainLabel: period.grain.displayName
        )
    }

    static func boundaryLabel(for period: UsageReportPeriod, dayCount: Int) -> String {
        guard let first = period.dayKeys.first, let last = period.dayKeys.last else {
            return "\(period.grain.displayName) \(period.key)"
        }
        switch period.grain {
        case .day:
            return "\(first) · one accounting day"
        case .week:
            return "\(first) … \(last) · ISO week, \(dayCount) days"
        case .month:
            // A month is queried at DAY grain, so it can never borrow a 7-day
            // bucket that straddles its own boundary.
            return "\(first) … \(last) · calendar month, \(dayCount) days"
        }
    }

    // MARK: - Billing filters

    /// One selectable billing filter. The scope picks ROWS, not labels: the
    /// classes it includes are the real `BillingClass` values the query selects.
    public struct BillingOption: Sendable, Equatable {
        public let scope: UsageBillingScope
        public let title: String
        public let detail: String
        public let includedClasses: [BillingClass]
        public let includesUnknownBucket: Bool
    }

    public static func billingOptions(
        selection: UsageBillingSelection
    ) -> [BillingOption] {
        UsageBillingScope.allCases.map { scope in
            let classes = scope.includedBillingClasses
            let names = classes.map(\.rawValue).joined(separator: ", ")
            // `unknown` is never silently folded in: it is a separate, labelled
            // bucket and only an explicit opt-in queries it at all.
            let unknownNote = selection.includesUnknownBucket && scope == selection.scope
                ? " · unknown bucket queried separately, never summed in"
                : " · unknown excluded"
            return BillingOption(
                scope: scope,
                title: scope.displayName,
                detail: names + unknownNote,
                includedClasses: classes,
                includesUnknownBucket: selection.includesUnknownBucket && scope == selection.scope
            )
        }
    }

    // MARK: - Drill-down

    /// A section in render order, with the drill-down path's own ordering so the
    /// profile → parent → child → provider → model expansion is stable.
    public struct OrderedSection: Sendable, Equatable {
        public let dimension: UsageReportDimension
        public let title: String
        public let position: Int
        public let isDrillDown: Bool
        public let section: UsageReportSection
    }

    public static func orderedSections(_ model: UsageReportReadModel) -> [OrderedSection] {
        let path = UsageReportDimension.drillDownPath
        let remainder = UsageReportDimension.allCases.filter { !path.contains($0) && $0 != .parentSession }
        return model.sections.filter { $0.dimension != .parentSession }
            .map { section -> OrderedSection in
                let index = path.firstIndex(of: section.dimension)
                    ?? (path.count + (remainder.firstIndex(of: section.dimension) ?? 0))
                return OrderedSection(
                    dimension: section.dimension,
                    title: section.dimension.displayName,
                    position: index,
                    isDrillDown: path.contains(section.dimension),
                    section: section
                )
            }
            .sorted { lhs, rhs in
                if lhs.position != rhs.position { return lhs.position < rhs.position }
                return lhs.dimension.rawValue < rhs.dimension.rawValue
            }
    }

    /// The labelled unreconciled difference. It is its own row and is NEVER
    /// added into any total: a surface that sums the two authorities is wrong.
    public struct ReconciliationRow: Sendable, Equatable {
        public let label: String
        public let additiveSource: String
        public let fallbackSource: String
        public let additiveTotalTokens: Int
        public let fallbackTotalTokens: Int
        public let differenceTokens: Int
        /// Always false. Published so a surface can assert it rather than trust it.
        public let isSummed: Bool

        public var differenceLabel: String {
            differenceTokens < 0
                ? "−\(abs(differenceTokens)) tokens"
                : "+\(differenceTokens) tokens"
        }
    }

    public static func reconciliationRow(_ model: UsageReportReadModel) -> ReconciliationRow? {
        guard let reconciliation = model.reconciliation else { return nil }
        return ReconciliationRow(
            label: UsageReconciliation.label,
            additiveSource: reconciliation.additiveSource,
            fallbackSource: reconciliation.fallbackSource,
            additiveTotalTokens: reconciliation.additiveTotalTokens,
            fallbackTotalTokens: reconciliation.fallbackTotalTokens,
            differenceTokens: reconciliation.differenceTokens,
            isSummed: false
        )
    }

    // MARK: - Money

    /// One money line, already carrying its honest label and its billing
    /// semantics, so no surface can render an estimate as a charge.
    public struct MoneyRow: Sendable, Equatable {
        public let kind: MoneyKind?
        public let label: String
        public let microUSD: Int64
        /// Display form. The artifact keeps the exact 6-decimal value.
        public let displayUSD: String
        /// True only for money the provider actually billed.
        public let isCharge: Bool
        /// True for an API-price equivalent, which is never a charge.
        public let isEquivalent: Bool
        public let isPresent: Bool
        public var parts: [UsageMoneyBasis.Part] = []
    }

    public static func moneyRows(for totals: UsageReportTotals) -> [MoneyRow] {
        var rows: [MoneyRow] = []
        for kind in MoneyKind.factAttachableKinds {
            let amount = totals.amount(kind)
            let parts = totals.moneyBasis.parts(for: kind, amount: amount)
            guard let label = UsageMoneyLabel.label(for: kind, hasBreakdown: !parts.isEmpty) else { continue }
            rows.append(
                MoneyRow(
                    kind: kind,
                    label: label,
                    microUSD: amount.value,
                    displayUSD: displayUSD(amount),
                    isCharge: kind == .actualAPI,
                    isEquivalent: kind == .subscriptionAPIEquivalent,
                    isPresent: amount.value != 0,
                    parts: parts
                )
            )
        }
        let combined = totals.combinedAPIEquivalent
        rows.append(
            MoneyRow(
                kind: nil,
                label: UsageMoneyLabel.combinedAPIEquivalent,
                microUSD: combined.value,
                displayUSD: displayUSD(combined),
                // The combined figure is always an equivalent, never a charge.
                isCharge: false,
                isEquivalent: true,
                isPresent: combined.value != 0
            )
        )
        return rows
    }

    public static func displayUSD(_ amount: MicroUSD) -> String {
        let negative = amount.value < 0
        let magnitude = amount.value.magnitude
        let cents = (magnitude + 5_000) / 10_000
        let text = String(format: "%llu.%02llu", cents / 100, cents % 100)
        return negative ? "−$\(text)" : "$\(text)"
    }

    // MARK: - Provider API budgets

    /// One rendered budget progress row for the reports surface.
    public struct BudgetRow: Sendable, Equatable {
        public let providerRouteID: String
        public let limitDisplay: String
        /// PRIMARY progress: actual API spend. It is the only amount that
        /// drives the rendered percentage and the under/over verdict.
        public let actualDisplay: String
        public let actualUsedPercent: Int
        /// SECONDARY amount: the estimated API spend, rendered separately and
        /// always labelled. It is never summed into the actual amount.
        public let estimatedDisplay: String?
        public let estimatedUsedPercent: Int?
        public let isUnderBudget: Bool
        /// The verdict a surface prints. Actual-only wording, estimate named.
        public var verdict: String {
            let primary = isUnderBudget
                ? "\(actualUsedPercent)% of the monthly budget used (actual API spend)"
                : "monthly budget reached — \(actualUsedPercent)% of actual API spend"
            if let estimatedDisplay, let estimatedUsedPercent {
                return primary + "; estimated API spend \(estimatedDisplay) (\(estimatedUsedPercent)%) is shown separately and is not added to actual"
            }
            return primary + "; no estimated API spend recorded"
        }
    }

    /// The budget rows a report renders: ONLY budgets whose key matches a
    /// metered-API provider group in the model's provider section. A budget for
    /// a provider with no metered-API facts renders nothing (there is nothing
    /// to compare), and a subscription or unknown-bucket amount never matches.
    ///
    /// `budgets` is the owner's configured set; `providerRows` is the model's
    /// provider dimension section. The mapping is pure, so the whole contract —
    /// which budgets appear, what actual and estimated each contribute — is
    /// executable in the regression suite.
    public static func budgetRows(
        budgets: [UsageProviderBudget],
        providerRows: [UsageReportRow]
    ) -> [BudgetRow] {
        guard !budgets.isEmpty else { return [] }
        // The metered-API provider groups: the row's provider key, normalized
        // the same way the budget layer normalizes route ids, with ONLY
        // actual/estimated money. A group whose money is entirely
        // `subscriptionAPIEquivalent`, fixed-fee or `sourceReportedUnknown` is
        // not a metered-API group and matches no budget.
        var meteredGroups: [String: (actual: Int64, estimated: Int64)] = [:]
        for row in providerRows {
            guard let key = row.key else { continue }
            let route = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !route.isEmpty else { continue }
            let actual = row.totals.moneyByKind[.actualAPI]?.value ?? 0
            let estimated = row.totals.moneyByKind[.estimatedAPI]?.value ?? 0
            // A provider group is a budget's counterpart only when the money
            // on it is metered-API money. Subscription equivalents and
            // source-reported unknowns can never satisfy a budget.
            let hasMeteredMoney = actual != 0 || estimated != 0
            guard hasMeteredMoney else { continue }
            let existing = meteredGroups[route] ?? (0, 0)
            meteredGroups[route] = (existing.actual + actual, existing.estimated + estimated)
        }
        var rows: [BudgetRow] = []
        for budget in budgets.sorted(by: { $0.providerRouteID < $1.providerRouteID }) {
            guard let totals = meteredGroups[budget.providerRouteID] else { continue }
            let progress = UsageProviderBudgetEvaluator.progress(
                budget: budget,
                actualMicroUSD: totals.actual,
                estimatedMicroUSD: totals.estimated
            )
            // Every value here is validated non-negative before this point
            // (budget init and the evaluator clamp), so the fallback never
            // fires; the throwing init is still the one true constructor.
            let limit = (try? MicroUSD(budget.monthlyLimitMicroUSD)) ?? .zero
            let actual = (try? MicroUSD(progress.actualMicroUSD)) ?? .zero
            let estimated = (try? MicroUSD(progress.estimatedMicroUSD)) ?? .zero
            rows.append(
                BudgetRow(
                    providerRouteID: budget.providerRouteID,
                    limitDisplay: displayUSD(limit),
                    actualDisplay: displayUSD(actual),
                    actualUsedPercent: progress.actualUsedPercent,
                    estimatedDisplay: progress.estimatedMicroUSD == 0
                        ? nil
                        : displayUSD(estimated),
                    estimatedUsedPercent: progress.estimatedMicroUSD == 0
                        ? nil
                        : progress.estimatedUsedPercent,
                    isUnderBudget: progress.isUnderBudget
                )
            )
        }
        return rows
    }

    // MARK: - Quality

    public struct QualityBadge: Sendable, Equatable {
        public let quality: MeasurementQuality
        public let label: String
        public let factCount: Int
        public let isPresent: Bool
    }

    public static func qualityBadges(for totals: UsageReportTotals) -> [QualityBadge] {
        UsageQualityLabel.ordered.map { quality in
            let count = totals.qualityCounts[quality] ?? 0
            return QualityBadge(
                quality: quality,
                label: UsageQualityLabel.label(for: quality),
                factCount: count,
                isPresent: count > 0
            )
        }
    }

    /// The block's own quality: the LOWEST contributing quality, and
    /// `Unavailable` when nothing reported.
    public static func blockQualityLabel(for totals: UsageReportTotals) -> String {
        totals.qualityLabel
    }

    // MARK: - Capacity

    /// One capacity row's render decision, shared by the native surface and the
    /// dashboard's `data-*` attributes so the two cannot disagree.
    public struct CapacityPresentationRow: Sendable, Equatable {
        public let provider: UsageCapacityProvider
        public let title: String
        public let isExperimental: Bool
        public let typedState: String
        public let publicState: String
        public let rendersPercentage: Bool
        public let detail: String
        public let windows: [UsageCapacityWindowRow]

        /// The `data-*` attribute values the dashboard publishes for this row.
        public var dataPublicState: String { publicState }
        public var dataRendersPercent: String { rendersPercentage ? "true" : "false" }
    }

    public static func capacityRows(_ rows: [UsageCapacityRow]) -> [CapacityPresentationRow] {
        rows.map { row in
            CapacityPresentationRow(
                provider: row.provider,
                // The experimental GLM row carries the owner-mandated title
                // verbatim; the Kimi row carries its subscription-limit title.
                title: row.providerLabel,
                isExperimental: row.isExperimental,
                typedState: row.typedState,
                publicState: row.publicState.rawValue,
                rendersPercentage: row.rendersPercentage,
                detail: row.detail,
                windows: row.windows
            )
        }
    }

    /// True only for the Kimi membership-capacity row while it renders the typed
    /// `unavailable` state: a provider is still spoken about even when its
    /// connector reports no capacity, so the row prints its typed state instead
    /// of a number — never a fabricated zero and never hidden.
    ///
    /// Deliberately NOT keyed on the public triad alone. `disabled`, `starting`,
    /// `failed`, `authenticationRequired` and `unsupported` all map onto the same
    /// `unavailable` triad, so a triad-only rule also flags "the user turned the
    /// connector off" and "the connector outcome is genuinely unsupported" — facts
    /// that are not "this read produced no capacity". The rule is therefore pinned
    /// to the exact row it describes, all five conditions at once: provider `kimi`,
    /// the typed `unavailable` state, the `unavailable` public triad, no rendered
    /// percentage and no windows.
    public static func isKimiCapacityUnavailableRow(_ row: CapacityPresentationRow) -> Bool {
        row.provider == .kimi
            && row.typedState == SubscriptionConnectorState.unavailable.rawValue
            && row.publicState == SubscriptionConnectorState.PublicTriad.unavailable.rawValue
            && !row.rendersPercentage
            && row.windows.isEmpty
    }
}
