import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// Plan 8 pass 2, redesigned in s127 — the full-window "Usage reports" section:
/// every tool and machine combined, answering "if everything were paid at API
/// prices, what would it cost", for a Day, Week or Month.
///
/// Modelled on the per-tool weekly browser (`WeeklyDetailView`) and built from
/// its components (`ReportComponents.swift`): a headline stat grid with a
/// "vs last week" row, a billing split, then one table per breakdown whose rows
/// expand in place — opening one row closes the previously open one — with
/// "Show all" for long lists. Accuracy, counting methods and sources live in
/// a quiet "About these numbers" disclosure at the bottom: nothing that used to
/// be here is gone, it just no longer sits on the main surface.
///
/// This is a DASHBOARD section, never a menu-bar popover row. The view owns no
/// query of its own: it renders the typed read model and details it is handed
/// and reports period / billing selections back through closures. Every number
/// and ordering comes from Core (`UsageReportsPresentation`,
/// `UsageReportDashboard`); this view only picks words, fonts and colors.
///
/// A period with nothing to show says so. A failure says what failed. Neither
/// case ever renders a zeroed or invented number.
struct UsageReportsView: View {
    /// The app-side service. The view never resolves a path of its own.
    let service: UsageReportExportService

    /// The selected period's state. `model == nil` with no failure and no
    /// loading means the period has nothing to report yet.
    let model: UsageReportReadModel?
    var presentation: UsageReportPresentationSnapshot? = nil
    /// s127 — cross-dimension detail (billing split, models inside rows, a
    /// session's profile, what the unclassified bucket holds). Optional: the
    /// report renders without it.
    var details: UsageReportDetails? = nil
    /// s127 — the previous period's headline, for the comparison row.
    var previousSummary: UsageReportDashboard.Summary? = nil
    /// s127 — human names for session pseudonyms and machine keys.
    var sessionLabels: [String: UsageReportDashboard.SessionLabel] = [:]
    var machineLabels: [String: String] = [:]
    /// s127 — machines imported from another Mac's dropped folder, by key.
    var importedMachineNames: [String: String] = [:]
    let period: UsageReportPeriod
    let billing: UsageBillingSelection
    let isLoading: Bool
    let isEnriching: Bool
    let failureText: String?
    /// The technical reason behind `failureText`, shown only as a tooltip.
    var failureDetail: String? = nil
    /// Stated reason the surface has no data source at all yet.
    let unavailableReason: String?

    let onSelectGrain: (UsageReportGrain) -> Void
    let onNavigate: (UsageReportPeriod) -> Void
    let onSelectBilling: (UsageBillingSelection) -> Void

    /// Single-open: the ONE expanded row across every table. Opening a row
    /// closes whichever was open, so the section never piles up open rows.
    @State private var expandedRowID: String?
    /// Which tables are open. Profiles and Models open by default, the rest
    /// collapse to a one-line header with their largest row as the summary.
    @State private var openTables: Set<String> = [
        UsageReportDimension.profile.rawValue, UsageReportDimension.model.rawValue,
    ]
    @State private var showAllRows: Set<String> = []
    @State private var showUnclassified = false
    @State private var includeArchived = false
    @AppStorage(UsageProfileArchive.defaultsKey) private var archivedProfilesText = ""
    @State private var showAccountingDetails = false
    @State private var sealedEntries: [UsageReportPeriod: UsageReportArchiveEntry] = [:]
    @State private var checkedSealPeriods: Set<UsageReportPeriod> = []

    /// Rows a table shows before "Show all".
    static let collapsedRowLimit = 5

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            periodControls
            Toggle("Include archived", isOn: $includeArchived).toggleStyle(.themedSwitch).font(.caption)
            content
                // Navigation must not collapse the outer dashboard ScrollView to
                // a one-line spinner, so the viewport holds its height while the
                // off-main read changes periods. A settled empty or error state
                // is one line and takes only the room it needs.
                .frame(maxWidth: .infinity, minHeight: isLoading ? 260 : nil, alignment: .topLeading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .task(id: showAccountingDetails ? period : nil) {
            guard showAccountingDetails, !checkedSealPeriods.contains(period) else { return }
            let selectedPeriod = period
            let archiveService = service
            let entry = await Task.detached(priority: .utility) {
                let entries = try? archiveService.currentReports(grains: [selectedPeriod.grain])
                return entries?.first {
                    $0.period == selectedPeriod && $0.completeness == UsageReportCompleteness.complete.rawValue
                } ?? entries?.first { $0.period == selectedPeriod }
            }.value
            if let entry { sealedEntries[selectedPeriod] = entry }
            checkedSealPeriods.insert(selectedPeriod)
        }
    }

    // MARK: - Period navigation

    private var navigation: UsageReportsPresentation.PeriodNavigation {
        UsageReportsPresentation.navigation(for: period, now: Date())
    }

    private var periodControls: some View {
        let nav = navigation
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                // Pixel segments in Retro, the native segmented control in Standard.
                ThemedSegmentedPicker(String(localized: "Grain", bundle: VisualizerLocalization.bundle), selection: grainBinding,
                                      options: UsageReportGrain.allCases.map { ($0, $0.displayName) })
                // Natural width, never a fixed one: a fixed width narrower than
                // the control's own (180 vs 188 pt) let AppKit flip it between
                // the two sizes on re-render, so the bar visibly grew and shrank.
                .fixedSize()
                .accessibilityLabel(String(localized: "Report grain", bundle: VisualizerLocalization.bundle))
                Spacer()
            }

            HStack(spacing: 8) {
                navigationButton(
                    systemImage: "chevron.left",
                    help: VisualizerLocalization.format("Previous %@", VisualizerLocalization.argument(nav.grainLabel.lowercased())),
                    enabled: nav.previous != nil,
                    destination: nav.previous
                )
                Text(Self.periodTitle(period))
                    .font(.caption)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(nav.grainLabel) \(nav.key), \(nav.boundaryLabel), \(nav.statusLabel)")
                statusBadge(nav)
                navigationButton(
                    systemImage: "chevron.right",
                    help: VisualizerLocalization.format("Next %@", VisualizerLocalization.argument(nav.grainLabel.lowercased())),
                    enabled: nav.next != nil,
                    destination: nav.next
                )
            }
        }
    }

    /// A human period title: "Mon 21 Sep", "Week 38 · 14 – 20 Sep", "September 2026".
    /// Falls back to the raw key if the key is not in a shape this knows.
    static func periodTitle(_ period: UsageReportPeriod) -> String {
        let key = period.key
        let zone = AccountingCalendar.timeZone
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = zone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = zone
        let parse = DateFormatter()
        parse.locale = Locale(identifier: "en_US_POSIX")
        parse.timeZone = zone
        switch period.grain {
        case .day:
            parse.dateFormat = "yyyy-MM-dd"
            guard let date = parse.date(from: key) else { return key }
            formatter.dateFormat = "EEE d MMM yyyy"
            return formatter.string(from: date)
        case .month:
            parse.dateFormat = "yyyy-MM"
            guard let date = parse.date(from: key) else { return key }
            formatter.dateFormat = "LLLL yyyy"
            return formatter.string(from: date)
        case .week:
            let parts = key.split(separator: "-W")
            guard parts.count == 2, let year = Int(parts[0]), let week = Int(parts[1]),
                  let start = calendar.date(from: DateComponents(weekday: 2, weekOfYear: week, yearForWeekOfYear: year)),
                  let end = calendar.date(byAdding: .day, value: 6, to: start) else { return key }
            formatter.dateFormat = "d MMM"
            return VisualizerLocalization.format("Week %@ · %@ – %@", VisualizerLocalization.argument(week), VisualizerLocalization.argument(formatter.string(from: start)), VisualizerLocalization.argument(formatter.string(from: end)))
        }
    }

    private var grainBinding: Binding<UsageReportGrain> {
        Binding(
            get: { period.grain },
            set: { onSelectGrain($0) }
        )
    }

    @ViewBuilder
    private func navigationButton(
        systemImage: String,
        help: String,
        enabled: Bool,
        destination: UsageReportPeriod?
    ) -> some View {
        Button {
            guard let destination else { return }
            onNavigate(destination)
        } label: {
            Image(systemName: systemImage)
                .font(.caption2)
                .frame(width: 22, height: 18)
                // The whole chevron cell is the hit target, not the glyph.
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled || destination == nil)
        .foregroundStyle(enabled ? Color.primary : Color.secondary.opacity(0.4))
        .accessibilityLabel(VisualizerLocalization.format("%@ report period", VisualizerLocalization.argument(help)))
    }

    /// A live period says "so far"; a finished one needs no badge at all.
    @ViewBuilder
    private func statusBadge(_ nav: UsageReportsPresentation.PeriodNavigation) -> some View {
        if !nav.isReportable {
            Text(String(localized: "so far", bundle: VisualizerLocalization.bundle))
                .font(.caption2)
                .foregroundStyle(Color.blue)
                .help(String(localized: "This period is still going; numbers are not final.", bundle: VisualizerLocalization.bundle))
                .accessibilityLabel(VisualizerLocalization.format("Period status: %@", VisualizerLocalization.argument(nav.statusLabel)))
        }
    }

    /// The canonical current artifact for this period, named through Core's own
    /// archive vocabulary. Reading it is how the view knows a report exists —
    /// it never opens an archive directory itself.
    @ViewBuilder
    private var sealedSummary: some View {
        let entry = sealedEntry
        if let entry {
            HStack(spacing: 4) {
                Image(systemName: "lock.doc")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(
                    VisualizerLocalization.format("Saved report: %@ · ", VisualizerLocalization.argument(entry.completeness))
                        + "\(entry.revisionCount) \(entry.revisionCount == 1 ? "version" : "versions")"
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            .help(
                "\(UsageReportArchive.currentJSONName) · sealed \(entry.sealedAt) · digest \(entry.digest.prefix(12))"
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                VisualizerLocalization.format("A saved %@ report exists for %@ with %@ versions", VisualizerLocalization.argument(entry.completeness), VisualizerLocalization.argument(entry.key), VisualizerLocalization.argument(entry.revisionCount))
            )
        } else if navigation.isReportable {
            Text(String(localized: "No saved report for this period yet.", bundle: VisualizerLocalization.bundle))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var sealedEntry: UsageReportArchiveEntry? {
        sealedEntries[period]
    }

    // MARK: - Billing filter

    /// The API / Subscription / Both filter. It sits on the "Where it went"
    /// header so the choice reads against the split it filters.
    private var billingPicker: some View {
        HStack(spacing: 6) {
            Text(String(localized: "Include", bundle: VisualizerLocalization.bundle))
                .font(.caption2)
                .foregroundStyle(.secondary)
            ThemedSegmentedPicker(String(localized: "Billing scope", bundle: VisualizerLocalization.bundle), selection: billingScopeBinding,
                                  options: UsageBillingScope.allCases.map { ($0, $0.displayName) })
            .controlSize(.small)
            .fixedSize()
            .accessibilityLabel(String(localized: "Billing scope", bundle: VisualizerLocalization.bundle))
        }
        // The whole group at its natural size too: without it the segmented
        // control reported a ~75 pt ideal height beside the title and pushed
        // the split bar far down.
        .fixedSize()
        .help(billingHelp)
    }

    /// The exact billing classes each option selects, in plain words. Built
    /// from Core's options so the tooltip cannot drift from what is queried.
    private var billingHelp: String {
        UsageReportsPresentation.billingOptions(selection: billing)
            .map { option in
                let classes = option.includedClasses.map(Self.billingClassName).joined(separator: ", ")
                return "\(option.title): \(classes)"
            }
            .joined(separator: "\n")
            + String(localized: "\nUsage with an unknown billing type is always listed separately.", bundle: VisualizerLocalization.bundle)
    }

    nonisolated private static func billingClassName(_ billingClass: BillingClass) -> String {
        switch billingClass {
        case .meteredAPI: return String(localized: "pay-per-use API", bundle: VisualizerLocalization.bundle)
        case .localSelfHosted: return String(localized: "local models", bundle: VisualizerLocalization.bundle)
        case .subscriptionIncluded: return String(localized: "subscription plans", bundle: VisualizerLocalization.bundle)
        case .unknown: return "unknown"
        }
    }

    private var billingScopeBinding: Binding<UsageBillingScope> {
        Binding(
            get: { billing.scope },
            set: { onSelectBilling(UsageBillingSelection(scope: $0, includesUnknownBucket: true)) }
        )
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isLoading, let model, let presentation {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(model.period == period
                         ? String(localized: "Updating report… showing previous selection", bundle: VisualizerLocalization.bundle)
                         : VisualizerLocalization.format("Loading %@… showing %@", VisualizerLocalization.argument(Self.periodTitle(period)), VisualizerLocalization.argument(Self.periodTitle(model.period))))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel(String(localized: "Loading the selected usage period; showing the previous report", bundle: VisualizerLocalization.bundle))
                reportBody(model, presentation: presentation)
            } else if isLoading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "Loading…", bundle: VisualizerLocalization.bundle))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel(String(localized: "Loading the selected usage period", bundle: VisualizerLocalization.bundle))
            } else if let failureText {
                usageReportErrorState(failureText)
            } else if let unavailableReason {
                usageReportEmptyState(unavailableReason)
            } else if let model, let presentation {
                if model.overall.factCount == 0 && model.unknownBucket.factCount == 0 {
                    usageReportEmptyState(nil)
                } else {
                    reportBody(model, presentation: presentation)
                }
            } else {
                usageReportEmptyState(nil)
            }
        }
    }

    /// An explicit empty state. It never renders a zero in place of "no data".
    private func usageReportEmptyState(_ reason: String?) -> some View {
        let text = reason ?? String(localized: "No usage recorded for this period.", bundle: VisualizerLocalization.bundle)
        return Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .help(failureDetail ?? "")
            .accessibilityLabel(text)
    }

    /// An explicit error state, named rather than swallowed. The technical
    /// reason lives in the tooltip.
    private func usageReportErrorState(_ reason: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .help(failureDetail ?? reason)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(reason)
    }

    @ViewBuilder
    private func reportBody(_ model: UsageReportReadModel, presentation: UsageReportPresentationSnapshot) -> some View {
        if isEnriching {
            Text(String(localized: "Finishing breakdown…", bundle: VisualizerLocalization.bundle))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        summaryBlock(presentation.summary, delta: presentation.delta, priceReady: !isEnriching || details != nil)
        Divider()
        splitBlock(model)
        Divider()
        tablesBlock(presentation, grain: model.period.grain)
        // Budgets are monthly limits: comparing them against a week's or a
        // day's spend would read as progress it is not, so they appear only on
        // the month view.
        if model.period.grain == .month {
            budgetsBlock(model)
        }
        aboutBlock(model)
    }

    // MARK: - Summary

    /// The headline: tokens and their value at API prices in large type, then
    /// the weekly browser's stat row (real API spend, calls, sessions, active
    /// time when recorded) and its "vs last week" row. A stat that was not
    /// recorded is left out rather than printed as "—".
    private func summaryBlock(
        _ summary: UsageReportDashboard.Summary,
        delta: UsageReportDashboard.Delta?,
        priceReady: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 22) {
                heroStat(
                    usageReportShortCount(summary.totalTokens),
                    label: "tokens",
                    help: "\(usageReportInteger(summary.totalTokens)) tokens"
                )
                if priceReady && summary.apiPrice.isPresent {
                    heroStat(
                        Self.heroUSD(summary.apiPrice.microUSD),
                        label: summary.apiPrice.includesEstimate ? String(localized: "at API prices (est.)", bundle: VisualizerLocalization.bundle) : String(localized: "at API prices", bundle: VisualizerLocalization.bundle),
                        help: Self.apiPriceHelp(summary.apiPrice)
                    )
                }
                Spacer(minLength: 0)
            }

            spacedStatRow(secondaryStats(summary))

            if let delta {
                deltaRow(delta)
            }
        }
    }

    private struct StatSpec {
        let value: String
        let label: String
        var icon: String? = nil
        var help: String? = nil
    }

    private func secondaryStats(_ summary: UsageReportDashboard.Summary) -> [StatSpec] {
        var stats: [StatSpec] = []
        if let spend = summary.payPerUse {
            stats.append(StatSpec(
                value: Self.cellUSD(spend.microUSD),
                label: spend.isEstimate ? String(localized: "est. API spend", bundle: VisualizerLocalization.bundle) : String(localized: "API spend", bundle: VisualizerLocalization.bundle),
                help: (spend.isEstimate
                    ? String(localized: "Pay-per-use usage, estimated at API prices (the source recorded no charge).", bundle: VisualizerLocalization.bundle)
                    : String(localized: "Pay-per-use charges recorded in local logs.", bundle: VisualizerLocalization.bundle)) + " " + CostEstimateCopy.help
            ))
        }
        if summary.calls > 0 {
            stats.append(StatSpec(value: usageReportInteger(summary.calls), label: "calls", help: String(localized: "Model calls", bundle: VisualizerLocalization.bundle)))
        }
        if let sessions = summary.sessions, sessions > 0 {
            stats.append(StatSpec(
                value: "\(sessions)\(summary.sessionsIsLowerBound ? "+" : "")",
                label: sessions == 1 ? "session" : "sessions",
                help: String(localized: "Distinct sessions, top-level and delegated", bundle: VisualizerLocalization.bundle)
            ))
        }
        // Hermes and OpenCode record no active time; a "0s" or "—" would read
        // as a measurement, so the stat appears only when something recorded it.
        if summary.activeMilliseconds > 0 {
            stats.append(StatSpec(
                value: ClaudeSession.formatDuration(Double(summary.activeMilliseconds) / 1000),
                label: "active"
            ))
        } else if summary.toolCalls > 0 {
            stats.append(StatSpec(value: usageReportInteger(summary.toolCalls), label: String(localized: "tool calls", bundle: VisualizerLocalization.bundle), icon: "wrench.fill"))
        }
        return stats
    }

    @ViewBuilder
    private func spacedStatRow(_ stats: [StatSpec]) -> some View {
        if !stats.isEmpty {
            HStack(spacing: 0) {
                ForEach(Array(stats.enumerated()), id: \.offset) { index, stat in
                    ReportStatItem(value: stat.value, label: stat.label, icon: stat.icon)
                        .help(stat.help ?? "")
                    if index < stats.count - 1 {
                        Spacer(minLength: 8)
                    }
                }
                if stats.count == 1 { Spacer(minLength: 0) }
            }
        }
    }

    private func deltaRow(_ delta: UsageReportDashboard.Delta) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 0) {
                if let cost = delta.apiPriceMicroUSD {
                    ReportDeltaItem(
                        value: ReportDeltaFormat.cost(Double(cost) / 1_000_000),
                        label: String(localized: "at API prices", bundle: VisualizerLocalization.bundle),
                        tint: cost <= 0 ? .green : .red
                    )
                    Spacer()
                }
                // More tokens or calls is neither good nor bad on its own — neutral.
                ReportDeltaItem(value: ReportDeltaFormat.tokens(delta.tokens), label: "tokens", tint: nil)
                Spacer()
                if let active = delta.activeMilliseconds {
                    ReportDeltaItem(
                        value: ReportDeltaFormat.time(Double(active) / 1000),
                        label: "active",
                        tint: active >= 0 ? .green : .red
                    )
                } else {
                    ReportDeltaItem(value: ReportDeltaFormat.tokens(delta.calls), label: "calls", tint: nil)
                }
            }
            HStack {
                Spacer()
                Text(UsageReportDashboard.comparisonLabel(period.grain) + (navigation.isReportable ? "" : String(localized: " (so far)", bundle: VisualizerLocalization.bundle)))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(.top, 2)
        .accessibilityElement(children: .combine)
    }

    private func heroStat(_ value: String, label: String, help: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.system(.title2, design: .rounded))
                .fontWeight(.semibold)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .help(help)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(value) \(label)")
    }

    private static func apiPriceHelp(_ price: UsageReportDashboard.APIPrice) -> String {
        var lines = [String(localized: "What this usage would cost if every token were billed at the provider's API price.", bundle: VisualizerLocalization.bundle), CostEstimateCopy.help]
        if price.recordedMicroUSD > 0 {
            lines.append(String(localized: "API charges + usage at API prices: ", bundle: VisualizerLocalization.bundle)
                + UsageReportsPresentation.displayUSD(microUSD(price.recordedMicroUSD)))
        }
        if price.estimatedMicroUSD > 0 {
            lines.append(String(localized: "Estimated where nothing was charged (by the tool or by Visualizer): ", bundle: VisualizerLocalization.bundle)
                + UsageReportsPresentation.displayUSD(microUSD(price.estimatedMicroUSD)))
        }
        if price.reportedMicroUSD > 0 {
            lines.append(String(localized: "Reported by the source, billing meaning unknown: ", bundle: VisualizerLocalization.bundle)
                + UsageReportsPresentation.displayUSD(microUSD(price.reportedMicroUSD)))
        }
        return lines.joined(separator: "\n")
    }

    private static func microUSD(_ value: Int64) -> MicroUSD {
        (try? MicroUSD(value)) ?? .zero
    }

    // MARK: - Billing split

    /// "Where it went": the period's tokens split into Subscription, API
    /// (pay-per-use), Local models and Not classified. It always shows every
    /// class — a class the filter leaves out is dimmed and marked, so the
    /// filter reads as a choice about the totals, not as missing data.
    @ViewBuilder
    private func splitBlock(_ model: UsageReportReadModel) -> some View {
        let segments = details.map {
            UsageReportDashboard.billingSplit(classTotals: $0.classTotals, scope: billing.scope)
        } ?? []
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(String(localized: "Where it went", bundle: VisualizerLocalization.bundle))
                    .themedText(.heading, standard: .panelTitle)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                billingPicker
            }
            if !segments.isEmpty {
                splitBar(segments)
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 200), spacing: 12, alignment: .leading)],
                    alignment: .leading,
                    spacing: 4
                ) {
                    ForEach(segments, id: \.billingClass) { segment in
                        splitLegendItem(segment)
                    }
                }
            }
            if model.unknownBucket.factCount > 0 || model.unknownBucket.totalTokens > 0 {
                unclassifiedRow(model.unknownBucket)
            }
            coverageNotesBlock(model)
        }
    }

    /// s127 — where a tool's figures come from a weekly total with no daily
    /// detail ("Claude Code: weekly totals only for 2026-W34 (daily detail
    /// starts 2026-08-24)."). Quiet secondary text, nothing when every figure
    /// has daily detail.
    @ViewBuilder
    private func coverageNotesBlock(_ model: UsageReportReadModel) -> some View {
        let notes = UsageReportsPresentation.coverageNotes(for: model)
            + UsageReportsPresentation.importedMachineNotes(for: model, importedMachineNames: importedMachineNames)
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(notes, id: \.self) { note in
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 2)
            .help(String(localized: "Figures for these weeks come from a weekly total recorded before daily detail was kept.", bundle: VisualizerLocalization.bundle))
            .accessibilityElement(children: .combine)
        }
    }

    private func splitBar(_ segments: [UsageReportDashboard.SplitSegment]) -> some View {
        GeometryReader { geo in
            let gaps = CGFloat(max(0, segments.count - 1))
            let usable = max(0, geo.size.width - gaps)
            HStack(spacing: 1) {
                ForEach(segments, id: \.billingClass) { segment in
                    // The unclassified segment is hatched, so a large one
                    // reads as "usage with no billing type", not as an empty
                    // track.
                    let isUnclassified = segment.billingClass == .unknown
                    Rectangle()
                        .fill(UsageBillingPalette.color(segment.billingClass)
                            .opacity(isUnclassified ? 1 : (segment.isCounted ? 1 : 0.3)))
                        .overlay(
                            UsageHatch(spacing: 4)
                                .stroke(Color.secondary.opacity(isUnclassified ? 0.55 : 0), lineWidth: 1)
                        )
                        .clipped()
                        .frame(width: max(segment.tokens > 0 ? 3 : 0, usable * segment.fraction))
                        .retroMeterFill(glow: UsageBillingPalette.color(segment.billingClass))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
        }
        .frame(height: 10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            String(localized: "Usage by billing type: ", bundle: VisualizerLocalization.bundle) + segments.map {
                "\($0.title) \(Int(($0.fraction * 100).rounded())) percent"
            }.joined(separator: ", ")
        )
    }

    private func splitLegendItem(_ segment: UsageReportDashboard.SplitSegment) -> some View {
        let percent = Int((segment.fraction * 100).rounded())
        return HStack(spacing: 5) {
            Circle()
                .fill(UsageBillingPalette.color(segment.billingClass).opacity(segment.isCounted ? 1 : 0.35))
                .frame(width: 7, height: 7)
            Text(segment.title)
                .font(.caption2)
                .foregroundStyle(segment.isCounted ? .primary : .secondary)
                .lineLimit(1)
            Text(usageReportShortCount(segment.tokens))
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if segment.apiPrice.isPresent {
                Text("· " + Self.cellUSD(segment.apiPrice.microUSD))
                    .help(CostEstimateCopy.help)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if !segment.isCounted {
                Text(segment.billingClass == .unknown ? "kept apart" : "not included")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .fixedSize()
        .help(
            VisualizerLocalization.format("%@: %@ tokens (%@%% of all usage) · ", VisualizerLocalization.argument(segment.title), VisualizerLocalization.argument(usageReportInteger(segment.tokens)), VisualizerLocalization.argument(percent))
                + "\(usageReportInteger(segment.factCount)) records"
                + (segment.isCounted ? "" : segment.billingClass == .unknown
                    ? String(localized: "\nNever part of the totals above.", bundle: VisualizerLocalization.bundle)
                    : String(localized: "\nLeft out of the totals above by the Include filter.", bundle: VisualizerLocalization.bundle))
        )
        .accessibilityElement(children: .combine)
    }

    /// The unknown billing bucket in plain words, with what it contains one
    /// click away. It never enters a total; saying so is the whole point.
    private func unclassifiedRow(_ bucket: UsageReportTotals) -> some View {
        let shares = details?.unknownShares ?? [:]
        let hasBreakdown = shares.values.contains { !$0.isEmpty }
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                guard hasBreakdown else { return }
                withAnimation(.snappy(duration: 0.15)) { showUnclassified.toggle() }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "questionmark.circle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(
                        VisualizerLocalization.format("%@ tokens aren't marked as subscription or ", VisualizerLocalization.argument(usageReportShortCount(bucket.totalTokens)))
                            + String(localized: "pay-per-use yet, so they're kept out of the totals.", bundle: VisualizerLocalization.bundle)
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if hasBreakdown {
                        HStack(spacing: 2) {
                            Text(showUnclassified ? String(localized: "Hide", bundle: VisualizerLocalization.bundle) : String(localized: "What's in it", bundle: VisualizerLocalization.bundle))
                            Image(systemName: showUnclassified ? "chevron.up" : "chevron.down")
                                .font(.system(size: 8))
                        }
                        .font(.caption2)
                        .foregroundStyle(.blue)
                        .fixedSize()
                    }
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(VisualizerLocalization.format("%@ tokens in %@ records with no billing type.", VisualizerLocalization.argument(usageReportInteger(bucket.totalTokens)), VisualizerLocalization.argument(usageReportInteger(bucket.factCount))))
            .accessibilityLabel(
                VisualizerLocalization.format("%@ tokens have no billing type and are kept out of the totals", VisualizerLocalization.argument(usageReportInteger(bucket.totalTokens)))
                    + (hasBreakdown ? (showUnclassified ? String(localized: ". Hide what's in it", bundle: VisualizerLocalization.bundle) : String(localized: ". Show what's in it", bundle: VisualizerLocalization.bundle)) : "")
            )

            if showUnclassified && hasBreakdown {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach([UsageReportDimension.harness, .profile, .model], id: \.rawValue) { dimension in
                        let list = Array((shares[dimension] ?? []).filter { dimension != .profile || includeArchived || !UsageProfileArchive.load().contains(($0.key ?? "").lowercased()) }.prefix(4))
                        if !list.isEmpty {
                            innerShareList(
                                title: UsageReportDashboard.tableTitle(dimension),
                                dimension: dimension,
                                shares: list,
                                fill: UsageBillingPalette.color(.unknown)
                            )
                        }
                    }
                }
                .padding(.leading, 16)
            }
        }
    }

    // MARK: - Breakdown tables

    /// One table per breakdown, in Core's drill-down order
    /// (`UsageReportDimension.drillDownPath`, then tool and machine).
    @ViewBuilder
    private func tablesBlock(_ presentation: UsageReportPresentationSnapshot, grain: UsageReportGrain) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(presentation.visibleTables(includeArchived: includeArchived, archivedProfiles: Set(archivedProfilesText.split(separator: ",").map(String.init))), id: \.dimension.rawValue) { table in
                tableSection(table, grain: grain)
            }
        }
        .help(UsageReportDimension.drillDownPath.map(\.displayName).joined(separator: " → "))
    }

    @State private var sessionPage = 0
    @State private var expandedSessions: Set<String> = []

    private func tableSection(_ table: UsageReportPresentationSnapshot.Table, grain: UsageReportGrain) -> some View {
        let dimension = table.dimension
        let rows = table.rows
        let showsAll = showAllRows.contains(dimension.rawValue)
        let tree = UsageReportsPresentation.SessionTree(keys: rows.compactMap(\.key), parents: details?.parentBySession ?? [:])
        let sessionEntries = tree.visible(page: sessionPage, expanded: expandedSessions)
        let byKey = Dictionary(rows.compactMap { row in row.key.map { ($0, row) } }, uniquingKeysWith: { first, _ in first })
        let visible = showsAll ? rows : Array(rows.prefix(Self.collapsedRowLimit))
        let byCost = table.byCost
        let title = table.title
        return ReportCollapsibleSection(
            title: "\(title) (\(rows.count)\(table.truncated ? "+" : ""))",
            icon: Self.tableIcon(dimension),
            isOpen: tableBinding(dimension),
            summary: table.summary
        ) {
            LazyVStack(alignment: .leading, spacing: 0) {
                tableHeader(firstColumn: Self.firstColumnTitle(dimension), byCost: byCost)
                if dimension == .childSession {
                    ForEach(sessionEntries, id: \.key) { entry in
                        if let row = byKey[entry.key] {
                            tableRow(row, label: table.labels[row.id], dimension: dimension, grain: grain, showsPrice: byCost)
                                .padding(.leading, CGFloat(entry.depth) * 16)
                        } else {
                            Button((expandedSessions.contains(entry.key) ? "▾ " : "▸ ") + UsageReportDashboard.earlierPartLabel(
                                label: sessionLabels[entry.key] ?? model?.sessionLabels[entry.key], sourceAtMs: details?.sessionDates[entry.key])) {
                                if !expandedSessions.insert(entry.key).inserted { expandedSessions.remove(entry.key) }
                            }
                            .buttonStyle(.plain)
                            .padding(.leading, CGFloat(entry.depth) * 16)
                        }
                    }
                    ForEach(rows.filter { $0.key == nil }, id: \.id) { row in
                        tableRow(row, label: table.labels[row.id], dimension: dimension, grain: grain, showsPrice: byCost)
                    }
                    HStack {
                        Button("Previous") { sessionPage = max(0, sessionPage - 1) }.disabled(sessionPage <= 0)
                        Text("Page \(min(sessionPage + 1, tree.pageCount)) of \(tree.pageCount)").font(.caption)
                        Button("Next") { sessionPage += 1 }.disabled(sessionPage + 1 >= tree.pageCount)
                    }
                } else {
                    ForEach(visible, id: \.id) { row in
                        tableRow(row, label: table.labels[row.id], dimension: dimension, grain: grain, showsPrice: byCost)
                    }
                }
                if dimension != .childSession && rows.count > Self.collapsedRowLimit {
                    Button {
                        withAnimation(.snappy(duration: 0.15)) {
                            if showsAll {
                                showAllRows.remove(dimension.rawValue)
                            } else {
                                showAllRows.insert(dimension.rawValue)
                            }
                        }
                    } label: {
                        Text(showsAll ? String(localized: "Show less", bundle: VisualizerLocalization.bundle) : VisualizerLocalization.format("Show all %@ %@", VisualizerLocalization.argument(rows.count), VisualizerLocalization.argument(title.lowercased())))
                            .font(.caption2)
                            .foregroundStyle(.blue)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if table.truncated {
                    Text(String(localized: "Only the largest groups are listed.", bundle: VisualizerLocalization.bundle))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.bottom, 4)
        }
        .onChange(of: rows.map(\.id)) { _, _ in
            if dimension == .childSession {
                sessionPage = 0
                expandedSessions.removeAll()
            }
        }
    }

    private func tableBinding(_ dimension: UsageReportDimension) -> Binding<Bool> {
        Binding(
            get: { openTables.contains(dimension.rawValue) },
            set: { isOpen in
                if isOpen {
                    openTables.insert(dimension.rawValue)
                } else {
                    openTables.remove(dimension.rawValue)
                }
            }
        )
    }

    /// Fixed value columns so header and rows line up (the weekly browser's
    /// `Column` idea).
    private enum Column {
        static let bar: CGFloat = 64
        static let tokens: CGFloat = 52
        static let price: CGFloat = 60
    }

    private func tableHeader(firstColumn: String, byCost: Bool) -> some View {
        HStack(spacing: 4) {
            Text(firstColumn)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(byCost ? String(localized: "By cost", bundle: VisualizerLocalization.bundle) : String(localized: "Share", bundle: VisualizerLocalization.bundle))
                .frame(width: Column.bar, alignment: .leading)
            Text(String(localized: "Tokens", bundle: VisualizerLocalization.bundle))
                .frame(width: Column.tokens, alignment: .trailing)
            // A table with no money anywhere drops the column rather than
            // printing a stack of dashes.
            if byCost {
                Text(String(localized: "API price", bundle: VisualizerLocalization.bundle))
                    .frame(width: Column.price, alignment: .trailing)
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(.vertical, 2)
    }

    private func tableRow(
        _ row: UsageReportDashboard.TableRow,
        label: UsageReportDashboard.SessionLabel?,
        dimension: UsageReportDimension,
        grain: UsageReportGrain,
        showsPrice: Bool
    ) -> some View {
        let isExpanded = expandedRowID == row.id
        let title = label?.title ?? row.coreLabel
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.15)) {
                    // Single-open: opening this row closes whichever was open.
                    expandedRowID = isExpanded ? nil : row.id
                    if dimension == .childSession, let key = row.key {
                        if !expandedSessions.insert(key).inserted { expandedSessions.remove(key) }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .frame(width: 10)
                        if dimension.isIdentifierDimension {
                            ReportSessionLabelView(label: label ?? .init(title: title, subtitle: nil), sourceAtMs: row.key.flatMap { details?.sessionDates[$0] })
                        } else {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title).lineLimit(1).truncationMode(.tail).layoutPriority(1)
                                if showsPrice, let pricing = row.totals.selfHostedPriceLabel {
                                    Text(pricing).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            if let subtitle = label?.subtitle {
                                Text(subtitle).font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.12))
                        Capsule()
                            .fill(Color.purple.opacity(0.55))
                            .frame(width: max(2, Column.bar * row.barFraction))
                            .retroMeterFill(glow: .purple)
                    }
                    .frame(width: Column.bar, height: 5)

                    Text(usageReportShortCount(row.totals.totalTokens))
                        .frame(width: Column.tokens, alignment: .trailing)
                    if showsPrice {
                        Text(row.totals.noPriceTokens > 0 && row.apiPrice.microUSD == 0 ? "no price" : (row.apiPrice.isPresent ? Self.cellUSD(row.apiPrice.microUSD) : "—"))
                            .help(CostEstimateCopy.help)
                            .frame(width: Column.price, alignment: .trailing)
                            .foregroundStyle(
                                row.apiPrice.isPresent
                                    ? Self.costColor(UsageReportDashboard.costSeverity(row.apiPrice, grain: grain))
                                    : Color.secondary
                            )
                    }
                }
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Self.rowHelp(row, title: title))
            .accessibilityLabel(
                "\(isExpanded ? "Collapse" : "Expand") \(title): \(usageReportInteger(row.totals.totalTokens)) tokens"
                    + (row.apiPrice.isPresent ? VisualizerLocalization.format(", %@ at API prices", VisualizerLocalization.argument(Self.cellUSD(row.apiPrice.microUSD))) : "")
            )

            if let note = row.modelPricingNote() {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 20)
                    .padding(.bottom, 4)
            }

            if isExpanded {
                rowDetail(row, dimension: dimension)
                    .padding(.leading, 20)
                    .padding(.top, 4)
                    .padding(.bottom, 8)
            }
        }
    }

    /// The expanded row: a session's owner, the token and money composition,
    /// and the models (or, for a model, the providers) inside it.
    private func rowDetail(_ row: UsageReportDashboard.TableRow, dimension: UsageReportDimension) -> some View {
        let totals = row.totals
        let inner = UsageReportDetails.innerDimension(for: dimension)
        let shares = Array((details?.innerShares[dimension]?[row.key ?? ""] ?? []).prefix(4))
        return VStack(alignment: .leading, spacing: 4) {
            if dimension == .profile, let key = row.key {
                Text(UsageReportDashboard.profileDisplayName(key) + " own work · " + usageReportShortCount(details?.ownWorkByProfile[key]?.totalTokens ?? 0) + " tokens")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if dimension == .profile, let key = row.key {
                ProfileSubagentHistoryView(entries: details?.subagentsByProfile[key] ?? [],
                                           isIncomplete: details?.subagentHistoryIncompleteProfiles.contains(key) == true)
            }
            if dimension == .project, let key = row.key, let members = details?.projectMembers[key], !members.isEmpty {
                Text("mixed sessions: " + Self.percent(details?.projectMixedTokenShare[key] ?? 0) + " of tokens")
                    .font(.caption2).foregroundStyle(.secondary)
                innerShareList(title: "Repositories · estimated split", dimension: .project, shares: members, fill: Color.purple.opacity(0.25), retroFill: .purple)
            }
            if dimension.isIdentifierDimension, let owner = sessionOwnerLine(row.key) {
                Text(owner)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            ReportMetricGrid {
                ReportDetailStat(label: String(localized: "of all tokens", bundle: VisualizerLocalization.bundle), value: Self.percent(row.share))
                if totals.inputTokens > 0 {
                    ReportDetailStat(label: "input", value: usageReportShortCount(totals.inputTokens))
                }
                if totals.outputTokens > 0 {
                    ReportDetailStat(label: "output", value: usageReportShortCount(totals.outputTokens))
                }
                if totals.cacheReadTokens > 0 {
                    ReportDetailStat(label: String(localized: "cache read", bundle: VisualizerLocalization.bundle), value: usageReportShortCount(totals.cacheReadTokens))
                }
                if totals.cacheWriteTokens > 0 {
                    ReportDetailStat(label: String(localized: "cache write", bundle: VisualizerLocalization.bundle), value: usageReportShortCount(totals.cacheWriteTokens))
                }
                if totals.apiCalls > 0 {
                    ReportDetailStat(label: "calls", value: usageReportInteger(totals.apiCalls))
                }
                if totals.toolCalls > 0 {
                    ReportDetailStat(label: String(localized: "tool calls", bundle: VisualizerLocalization.bundle), value: usageReportInteger(totals.toolCalls))
                }
                if totals.activeMilliseconds > 0 {
                    ReportDetailStat(
                        label: "active",
                        value: ClaudeSession.formatDuration(Double(totals.activeMilliseconds) / 1000)
                    )
                }
                ForEach(Self.moneyParts(totals, dimension: dimension, key: row.key), id: \.label) { part in
                    ReportDetailStat(label: part.label, value: part.value)
                }
            }
            if !shares.isEmpty {
                innerShareList(
                    title: UsageReportDashboard.tableTitle(inner),
                    dimension: inner,
                    shares: shares,
                    fill: Color.purple.opacity(0.25),
                    retroFill: .purple
                )
            }
        }
    }

    /// "P01 · Hermes" for a session row, from the ledger's own dimensions.
    private func sessionOwnerLine(_ key: String?) -> String? {
        guard let key, let details else { return nil }
        let parts = [
            details.profileBySession[key].map(UsageReportDashboard.profileDisplayName),
            details.harnessBySession[key].map(UsageReportDashboard.harnessTitle),
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func innerShareList(
        title: String,
        dimension: UsageReportDimension,
        shares: [UsageReportDetails.Share],
        fill: Color,
        retroFill: Color? = nil
    ) -> some View {
        let largest = max(1, shares.map(\.tokens).max() ?? 1)
        return VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.top, 2)
            ForEach(Array(shares.enumerated()), id: \.offset) { _, share in
                ReportShareBarRow(
                    label: share.key.map { innerLabel($0, dimension: dimension) }
                        ?? UsageReportDashboard.unattributedRowLabel(dimension),
                    help: share.key ?? UsageReportRow.unattributedLabel,
                    fraction: Double(max(0, share.tokens)) / Double(largest),
                    value: usageReportShortCount(share.tokens),
                    fill: fill,
                    retroFill: retroFill,
                    labelWidth: 130
                )
            }
        }
    }

    private func innerLabel(_ key: String, dimension: UsageReportDimension) -> String {
        switch dimension {
        case .model:
            let short = ModelDisplayName.shortName(for: key)
            return short.isEmpty ? key : short
        case .provider: return Self.providerDisplayName(key)
        case .profile: return UsageReportDashboard.profileDisplayName(key)
        case .project: return UsageProjectAssignments.projectLabel(key)
        case .harness: return UsageReportDashboard.harnessTitle(key)
        case .machine: return machineLabels[key] ?? String(localized: "Other machine", bundle: VisualizerLocalization.bundle)
        default: return key
        }
    }

    // MARK: - Row labels

    /// Plain-language names for one table's rows. Where two different model
    /// ids share one short name, those rows keep their raw id so they stay
    /// distinguishable. Sessions read from the app's session directory, then
    /// fall back to "<Profile> session #code" — never the bare pseudonym.
    private func rowLabels(
        _ rows: [UsageReportDashboard.TableRow],
        dimension: UsageReportDimension
    ) -> [String: UsageReportDashboard.SessionLabel] {
        var labels: [String: UsageReportDashboard.SessionLabel] = [:]
        let profileNames = UsageReportDashboard.profileDisplayNames(rows.compactMap(\.key))
        for row in rows {
            guard let key = row.key else {
                labels[row.id] = .init(title: UsageReportDashboard.unattributedRowLabel(dimension), subtitle: nil)
                continue
            }
            switch dimension {
            case .childSession, .parentSession:
                labels[row.id] = sessionLabels[key] ?? UsageReportDashboard.fallbackSessionLabel(
                    pseudonym: key,
                    profile: details?.profileBySession[key],
                    harness: details?.harnessBySession[key]
                )
            case .machine:
                labels[row.id] = .init(
                    title: machineLabels[key] ?? String(localized: "Other machine", bundle: VisualizerLocalization.bundle),
                    subtitle: key == UsageReportCoordinator.localLedgerMachineID ? "this Mac" : nil
                )
            case .profile:
                labels[row.id] = .init(title: profileNames[key] ?? UsageReportDashboard.profileDisplayName(key), subtitle: nil)
            case .model:
                labels[row.id] = .init(title: innerLabel(key, dimension: .model), subtitle: nil)
            default:
                labels[row.id] = .init(title: innerLabel(key, dimension: dimension), subtitle: nil)
            }
        }
        // Two model ids with one short name keep their raw ids.
        if dimension == .model {
            var counts: [String: Int] = [:]
            for label in labels.values { counts[label.title, default: 0] += 1 }
            for row in rows where (counts[labels[row.id]?.title ?? ""] ?? 0) > 1 {
                if let key = row.key { labels[row.id] = .init(title: key, subtitle: nil) }
            }
        }
        return labels
    }

    private static func firstColumnTitle(_ dimension: UsageReportDimension) -> String {
        switch dimension {
        case .profile: return String(localized: "Profile", bundle: VisualizerLocalization.bundle)
        case .project: return "Project"
        case .parentSession: return String(localized: "Parent session", bundle: VisualizerLocalization.bundle)
        case .childSession: return String(localized: "Session", bundle: VisualizerLocalization.bundle)
        case .provider: return String(localized: "Provider", bundle: VisualizerLocalization.bundle)
        case .model: return String(localized: "Model", bundle: VisualizerLocalization.bundle)
        case .harness: return String(localized: "Tool", bundle: VisualizerLocalization.bundle)
        case .machine: return "Mac"
        default: return dimension.displayName
        }
    }

    private static func tableIcon(_ dimension: UsageReportDimension) -> String {
        switch dimension {
        case .profile: return "person.crop.circle"
        case .project: return "folder"
        case .parentSession: return "arrow.triangle.branch"
        case .childSession: return "text.bubble"
        case .provider: return "building.2"
        case .model: return "cpu"
        case .harness: return "hammer"
        case .machine: return "desktopcomputer"
        default: return "list.number"
        }
    }

    private static func rowHelp(_ row: UsageReportDashboard.TableRow, title: String) -> String {
        var lines = [
            title,
            VisualizerLocalization.format("%@ tokens · %@ of this table", VisualizerLocalization.argument(usageReportInteger(row.totals.totalTokens)), VisualizerLocalization.argument(percent(row.share))),
        ]
        if row.apiPrice.isPresent {
            lines.append(CostEstimateCopy.help)
            lines.append(
                VisualizerLocalization.format("%@ at API prices", VisualizerLocalization.argument(UsageReportsPresentation.displayUSD(microUSD(row.apiPrice.microUSD))))
                    + (row.apiPrice.includesEstimate ? " (estimated)" : "")
            )
        }
        // Accuracy lives here and in "About these numbers", not on the row.
        lines.append(VisualizerLocalization.format("Measured: %@", VisualizerLocalization.argument(row.totals.qualityLabel)))
        if let label = row.totals.selfHostedPriceLabel { lines.append(label) }
        if row.coreLabel != title { lines.append(row.coreLabel) }
        return lines.joined(separator: "\n")
    }

    // MARK: - Names

    private static let knownProviderNames: [String: String] = [
        "openai-codex": "OpenAI Codex",
        "openai": "OpenAI",
        "openrouter": "OpenRouter",
        "kimi-code-plan-global": "Kimi",
        "zai-coding-plan": "GLM",
        "anthropic": "Anthropic",
        "deepseek": "DeepSeek",
        "nous-portal": "Nous Portal",
    ]

    static func providerDisplayName(_ key: String) -> String {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let known = knownProviderNames[normalized] { return known }
        return normalized
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    // MARK: - Money formatting and severity

    /// "$32.18" / "$1,204" — the headline figure.
    private static func heroUSD(_ microUSD: Int64) -> String {
        let usd = Double(microUSD) / 1_000_000
        let formatter = usd >= 1_000 ? UsageReportNumberFormats.currencyWhole : UsageReportNumberFormats.currencyCents
        return formatter.string(from: NSNumber(value: usd)) ?? String(format: "$%.2f", usd)
    }

    /// The weekly browser's compact cost: "$123", "$12.3", "$0.42".
    private static func cellUSD(_ microUSD: Int64) -> String {
        let usd = Double(microUSD) / 1_000_000
        if usd >= 100 { return String(format: "$%.0f", usd) }
        if usd >= 1 { return String(format: "$%.1f", usd) }
        if usd >= 0.01 { return String(format: "$%.2f", usd) }
        return "<$0.01"
    }

    /// The weekly browser's cost coloring: primary, then orange, then red
    /// (Channel 2 — severity), with bands scaled to the period.
    private static func costColor(_ severity: UsageReportDashboard.CostSeverity) -> Color {
        switch severity {
        case .normal: return .primary
        case .elevated: return .orange
        case .high: return .red
        }
    }

    private static func percent(_ fraction: Double) -> String {
        let value = fraction * 100
        if value > 0 && value < 1 { return "<1%" }
        return "\(Int(value.rounded()))%"
    }

    private struct MoneyPart {
        let label: String
        let value: String
    }

    /// One row's money, kind by kind, in plain words. Never merged. On a
    /// Gemini API-key provider row the estimate and the equivalent say who
    /// priced them (issue #32, `UsageMoneyBasis`).
    private static func moneyParts(_ totals: UsageReportTotals, dimension: UsageReportDimension, key: String?) -> [MoneyPart] {
        [
            (MoneyKind.actualAPI, String(localized: "API spend", bundle: VisualizerLocalization.bundle)),
            (.estimatedAPI, String(localized: "est. API cost", bundle: VisualizerLocalization.bundle)),
            (.subscriptionAPIEquivalent, String(localized: "subscription value", bundle: VisualizerLocalization.bundle)),
            (.sourceReportedUnknown, String(localized: "reported cost", bundle: VisualizerLocalization.bundle)),
        ].map { kind, label in
            (kind, UsageMoneyBasis.basis(of: kind, dimension: dimension, key: key).map(basisShortLabel) ?? label)
        }.compactMap { kind, label in
            let amount = totals.amount(kind)
            guard amount.value > 0 else { return nil }
            return MoneyPart(label: label, value: cellUSD(amount.value))
        }
    }

    // MARK: - Budgets

    private func budgetsBlock(_ model: UsageReportReadModel) -> some View {
        // The budgets shown here are ONLY the ones whose key matches a
        // metered-API provider group in this model's provider section; the
        // whole decision is Core's pure mapping, so this surface cannot
        // silently render a subscription or unknown-bucket amount against a
        // budget. No configured budget matching this period renders nothing.
        let providerRows = model.sections.first { $0.dimension == .provider }?.rows ?? []
        let rows = UsageReportsPresentation.budgetRows(
            budgets: UsageProviderBudgetCoordinator.shared.budgets,
            providerRows: providerRows
        )
        return Group {
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(String(localized: "Budgets", bundle: VisualizerLocalization.bundle))
                        .themedText(.heading, standard: .panelTitle)
                        .foregroundStyle(.secondary)
                    ForEach(rows, id: \.providerRouteID) { row in
                        let name = Self.providerDisplayName(row.providerRouteID)
                        let amount = "\(Self.trimCents(row.actualDisplay)) of \(Self.trimCents(row.limitDisplay)) "
                            + "(\(row.actualUsedPercent)%)"
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(name)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .layoutPriority(1)
                                Spacer()
                                Text(amount)
                                    .font(.caption)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .foregroundStyle(row.isUnderBudget ? Color.primary : Color.orange)
                            }
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.secondary.opacity(0.15))
                                    Capsule()
                                        .fill(row.isUnderBudget ? Color.purple.opacity(0.55) : Color.orange)
                                        .frame(width: geo.size.width * CGFloat(min(100, max(0, row.actualUsedPercent))) / 100)
                                }
                            }
                            .frame(height: 4)
                        }
                        .contentShape(Rectangle())
                        .help(Self.budgetHelp(row))
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(name) budget: \(amount)")
                    }
                }
            }
        }
    }

    private static func budgetHelp(_ row: UsageReportsPresentation.BudgetRow) -> String {
        var lines = [String(localized: "Actual API spend recorded in local logs this month.", bundle: VisualizerLocalization.bundle), CostEstimateCopy.help]
        if let estimated = row.estimatedDisplay, let percent = row.estimatedUsedPercent {
            lines.append(VisualizerLocalization.format("Estimated API spend: %@ (%@%%), shown separately and not added to actual.", VisualizerLocalization.argument(estimated), VisualizerLocalization.argument(percent)))
        }
        if !row.isUnderBudget {
            lines.append(String(localized: "Budget reached.", bundle: VisualizerLocalization.bundle))
        }
        return lines.joined(separator: "\n")
    }

    /// "$50.00" → "$50"; any real cents are kept.
    private static func trimCents(_ display: String) -> String {
        display.hasSuffix(".00") ? String(display.dropLast(3)) : display
    }

    // MARK: - About these numbers

    /// Everything about HOW the numbers were produced — accuracy, the two
    /// counting methods, sources, the exact money labels, the saved report and
    /// subscription limits — kept, but out of the way. UI cleanups declutter;
    /// they never delete a capability.
    @ViewBuilder
    private func aboutBlock(_ model: UsageReportReadModel) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.15)) {
                showAccountingDetails.toggle()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: showAccountingDetails ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .frame(width: 10)
                Image(systemName: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Text(String(localized: "About these numbers", bundle: VisualizerLocalization.bundle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(showAccountingDetails ? String(localized: "Hide about these numbers", bundle: VisualizerLocalization.bundle) : String(localized: "Show about these numbers", bundle: VisualizerLocalization.bundle))

        if showAccountingDetails {
            VStack(alignment: .leading, spacing: 12) {
                Text(
                    String(localized: "“At API prices” is what this usage would cost if every token were billed at the provider's ", bundle: VisualizerLocalization.bundle)
                        + String(localized: "API price. Subscription usage counts at its API-price equivalent; pay-per-use counts ", bundle: VisualizerLocalization.bundle)
                        + String(localized: "what was actually charged, or Visualizer's estimate when nothing was recorded. ", bundle: VisualizerLocalization.bundle)
                        + String(localized: "Local models are free and count at their API-price equivalent. ", bundle: VisualizerLocalization.bundle)
                        + String(localized: "Include: API = pay-per-use keys only, Subscription = plans like ", bundle: VisualizerLocalization.bundle)
                        + String(localized: "Claude Max or Codex, Both = everything, local models included.", bundle: VisualizerLocalization.bundle)
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                sealedSummary
                totalsBlock(model)
                moneyBlock(model)
                qualityBlock(model)
                if let reconciliation = UsageReportsPresentation.reconciliationRow(model) {
                    reconciliationBlock(reconciliation)
                }
                capacityBlock(model)
            }
            .padding(.leading, 17)
        }
    }

    private func totalsBlock(_ model: UsageReportReadModel) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 14) {
                metric(usageReportInteger(model.overall.totalTokens), label: "tokens")
                // Hermes and OpenCode record no active time; "0s" would read as a measurement.
                metric(
                    model.overall.activeMilliseconds > 0
                        ? ClaudeSession.formatDuration(Double(model.overall.activeMilliseconds) / 1000)
                        : "—",
                    label: String(localized: "active time", bundle: VisualizerLocalization.bundle)
                )
                .help(model.overall.activeMilliseconds > 0 ? "" : String(localized: "No active time was recorded for this period.", bundle: VisualizerLocalization.bundle))
                metric(usageReportInteger(model.overall.apiCalls), label: "calls")
                metric(usageReportInteger(model.overall.factCount), label: "records")
            }
            Text(String(localized: "Sources: ", bundle: VisualizerLocalization.bundle) + (model.measurementSources.isEmpty ? "none" : model.measurementSources.joined(separator: ", ")))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            // Reasoning is evidence about how the provider reported output, never
            // a component of the token total.
            if model.overall.reasoningTokens > 0 {
                Text(
                    VisualizerLocalization.format("Reasoning: %@ tokens ", VisualizerLocalization.argument(usageReportInteger(model.overall.reasoningTokens)))
                        + String(localized: "(included in model output, not added again)", bundle: VisualizerLocalization.bundle)
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func moneyBlock(_ model: UsageReportReadModel) -> some View {
        let rows = UsageReportsPresentation.moneyRows(for: model.overall).filter(\.isPresent)
        let googleSplit = UsageMoneyBasis.googleAPIKeySplit(sections: model.sections)
        return VStack(alignment: .leading, spacing: 3) {
            Text(String(localized: "Costs by kind", bundle: VisualizerLocalization.bundle))
                .themedText(.heading, standard: .panelTitle)
                .foregroundStyle(.secondary)
            if rows.isEmpty {
                Text(String(localized: "No costs recorded.", bundle: VisualizerLocalization.bundle))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 6) {
                    Text(row.displayUSD)
                        .font(.caption)
                        .monospacedDigit()
                        .lineLimit(1)
                        .frame(width: 74, alignment: .trailing)
                    Text(Self.detailMoneyLabel(row))
                        .font(.caption)
                        .lineLimit(1)
                        .layoutPriority(1)
                    if row.isCharge {
                        Text("charge")
                            .font(.caption2.weight(.semibold))
                    } else if !row.isEquivalent {
                        Text(String(localized: "not a charge", bundle: VisualizerLocalization.bundle))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .help(row.label + " " + CostEstimateCopy.help)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    "\(row.label): \(row.displayUSD), "
                        + (row.isCharge ? String(localized: "a charge", bundle: VisualizerLocalization.bundle) : (row.isEquivalent ? String(localized: "an equivalent, not a charge", bundle: VisualizerLocalization.bundle) : String(localized: "not a charge", bundle: VisualizerLocalization.bundle)))
                )
            }
            // Issue #32: the Gemini API-key part of the lines above, by who
            // priced it (the tool at its own rates, or Visualizer's list price).
            ForEach(Self.googleSplitLines(googleSplit), id: \.label) { line in
                HStack(spacing: 6) {
                    Text(line.value)
                        .font(.caption2)
                        .monospacedDigit()
                        .lineLimit(1)
                        .frame(width: 74, alignment: .trailing)
                    Text(line.label)
                        .font(.caption2)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer()
                }
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(line.label): \(line.value)")
            }
        }
    }

    private static func basisShortLabel(_ basis: UsageMoneyBasis.Basis) -> String {
        switch basis {
        case .toolReported: return String(localized: "reported by the tool", bundle: VisualizerLocalization.bundle)
        case .visualizerListPrice: return String(localized: "Visualizer list price", bundle: VisualizerLocalization.bundle)
        }
    }

    private static func googleSplitLines(_ split: UsageMoneyBasis.GoogleAPIKeySplit) -> [MoneyPart] {
        var lines: [MoneyPart] = []
        if split.toolReportedMicroUSD > 0 {
            lines.append(MoneyPart(
                label: String(localized: "of which Gemini API key, reported by the tool (its own rates)", bundle: VisualizerLocalization.bundle),
                value: UsageReportsPresentation.displayUSD(microUSD(split.toolReportedMicroUSD))
            ))
        }
        if split.visualizerListPriceMicroUSD > 0 {
            lines.append(MoneyPart(
                label: String(localized: "of which Gemini API key, API-price equivalent (Visualizer list price)", bundle: VisualizerLocalization.bundle),
                value: UsageReportsPresentation.displayUSD(microUSD(split.visualizerListPriceMicroUSD))
            ))
        }
        return lines
    }

    /// Plain-language money labels. Core's exact label is the tooltip.
    private static func detailMoneyLabel(_ row: UsageReportsPresentation.MoneyRow) -> String {
        switch row.kind {
        case .actualAPI: return String(localized: "API spend", bundle: VisualizerLocalization.bundle)
        case .estimatedAPI: return String(localized: "Estimated API cost", bundle: VisualizerLocalization.bundle)
        case .subscriptionAPIEquivalent: return String(localized: "Subscription value at API prices", bundle: VisualizerLocalization.bundle)
        case .sourceReportedUnknown: return String(localized: "Reported cost", bundle: VisualizerLocalization.bundle)
        case .fixedSubscriptionFee: return String(localized: "Subscription fee", bundle: VisualizerLocalization.bundle)
        case nil: return String(localized: "Total at API prices", bundle: VisualizerLocalization.bundle)
        default: return row.label
        }
    }

    private func qualityBlock(_ model: UsageReportReadModel) -> some View {
        let badges = UsageReportsPresentation.qualityBadges(for: model.overall).filter(\.isPresent)
        return VStack(alignment: .leading, spacing: 3) {
            Text(String(localized: "How precisely it was measured", bundle: VisualizerLocalization.bundle))
                .themedText(.heading, standard: .panelTitle)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                ForEach(Array(badges.enumerated()), id: \.offset) { _, badge in
                    Text("\(badge.label) \(usageReportInteger(badge.factCount))")
                        .font(.caption2)
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(
                            badge.quality == model.overall.worstQuality ? Color.primary : Color.secondary
                        )
                        .accessibilityLabel("\(badge.label) for \(badge.factCount) records")
                }
                Spacer()
            }
            .help(String(localized: "How each record was measured, and how many records had each accuracy.", bundle: VisualizerLocalization.bundle))
            Text(VisualizerLocalization.format("Overall: %@", VisualizerLocalization.argument(UsageReportsPresentation.blockQualityLabel(for: model.overall))))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .help(String(localized: "The least precise accuracy among the records counted.", bundle: VisualizerLocalization.bundle))
        }
    }

    private func reconciliationBlock(_ row: UsageReportsPresentation.ReconciliationRow) -> some View {
        let sign = row.differenceTokens < 0 ? "−" : "+"
        let difference = sign + usageReportShortCount(abs(row.differenceTokens))
        return VStack(alignment: .leading, spacing: 3) {
            Text(String(localized: "Hermes counts usage two ways", bundle: VisualizerLocalization.bundle))
                .themedText(.heading, standard: .panelTitle)
                .foregroundStyle(.secondary)
            Text(
                VisualizerLocalization.format("Per model: %@ · per session: ", VisualizerLocalization.argument(usageReportShortCount(row.additiveTotalTokens)))
                    + "\(usageReportShortCount(row.fallbackTotalTokens)) · difference \(difference) tokens. "
                    + String(localized: "The totals above use the per-model count; the two are never added together.", bundle: VisualizerLocalization.bundle)
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
        }
        .help(
            "\(row.label)\n"
                + "\(usageReportInteger(row.additiveTotalTokens)) (\(row.additiveSource)) − "
                + "\(usageReportInteger(row.fallbackTotalTokens)) (\(row.fallbackSource)) = \(row.differenceLabel)\n"
                + String(localized: "Never summed: the two methods are shown side by side.", bundle: VisualizerLocalization.bundle)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(VisualizerLocalization.format("Difference between the two counting methods: %@. Never summed.", VisualizerLocalization.argument(row.differenceLabel)))
    }

    private func capacityBlock(_ model: UsageReportReadModel) -> some View {
        // The typed Core rows are named here and then handed to the one
        // presentation mapping, so this surface cannot render a capacity row
        // that the dashboard's `data-*` attributes disagree with.
        let capacityRows: [UsageCapacityRow] = model.capacity
        let rows = UsageReportsPresentation.capacityRows(capacityRows)
        return VStack(alignment: .leading, spacing: 5) {
            Text(String(localized: "Subscription limits", bundle: VisualizerLocalization.bundle))
                .themedText(.heading, standard: .panelTitle)
                .foregroundStyle(.secondary)
            if rows.isEmpty {
                Text(String(localized: "No subscription limits available.", bundle: VisualizerLocalization.bundle))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                let state = Self.capacityStateLabel(row.typedState)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(row.title)
                            .font(.caption)
                            .lineLimit(1)
                            .layoutPriority(1)
                        if row.isExperimental {
                            Text("experimental")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                        Text(state)
                            .font(.caption2)
                            .lineLimit(1)
                            .foregroundStyle(row.rendersPercentage ? .primary : .secondary)
                    }
                    ForEach(Array(row.windows.enumerated()), id: \.offset) { _, window in
                        Text(capacityWindowText(window))
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(window.rendersPercentage ? Color.primary : Color.secondary)
                    }
                }
                .contentShape(Rectangle())
                .help(VisualizerLocalization.format("%@\nState: %@ · %@", VisualizerLocalization.argument(row.detail), VisualizerLocalization.argument(row.typedState), VisualizerLocalization.argument(row.publicState)))
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    VisualizerLocalization.format("%@, %@, public state %@, ", VisualizerLocalization.argument(row.title), VisualizerLocalization.argument(state), VisualizerLocalization.argument(row.publicState))
                        + (row.rendersPercentage ? String(localized: "percentage shown", bundle: VisualizerLocalization.bundle) : String(localized: "no percentage shown", bundle: VisualizerLocalization.bundle))
                )
            }
        }
    }

    /// Plain words for the connector lifecycle state. The raw state stays in
    /// the row's tooltip.
    private static func capacityStateLabel(_ typedState: String) -> String {
        switch SubscriptionConnectorState(rawValue: typedState) {
        case .fresh: return String(localized: "Up to date", bundle: VisualizerLocalization.bundle)
        case .stale: return String(localized: "Out of date", bundle: VisualizerLocalization.bundle)
        case .partial: return String(localized: "Partial", bundle: VisualizerLocalization.bundle)
        case .disabled: return String(localized: "Off", bundle: VisualizerLocalization.bundle)
        case .starting: return String(localized: "Checking…", bundle: VisualizerLocalization.bundle)
        case .unsupported: return String(localized: "Not supported", bundle: VisualizerLocalization.bundle)
        case .authenticationRequired: return String(localized: "Sign-in needed", bundle: VisualizerLocalization.bundle)
        case .unavailable: return String(localized: "Unavailable", bundle: VisualizerLocalization.bundle)
        case .failed: return String(localized: "Couldn't read", bundle: VisualizerLocalization.bundle)
        case nil: return typedState
        }
    }

    private func capacityWindowText(_ window: UsageCapacityWindowRow) -> String {
        let reset = window.resetsAt.map { UsageReportDateFormatter.resetLabel($0) }
        guard window.rendersPercentage else {
            // A withheld window says so instead of printing a percentage —
            // never a fabricated zero.
            return [window.windowLabel, window.isStale ? String(localized: "Out of date", bundle: VisualizerLocalization.bundle) : String(localized: "No reading", bundle: VisualizerLocalization.bundle), reset]
                .compactMap { $0 }
                .joined(separator: " · ")
        }
        return [window.windowLabel, "\(window.usedPercent)%", reset]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    private func metric(_ value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value)
                .font(.caption)
                .fontWeight(.medium)
                .monospacedDigit()
                .lineLimit(1)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(value) \(label)")
    }
}

/// s127 — the billing-class hues for the "Where it went" split. They are
/// DATA-CATEGORY colors, so they deliberately avoid every hue the three color
/// channels own: no blue/cyan/green (operational), no yellow/orange/red
/// (severity), no gold (accomplishment), no teal/indigo (agent types), no brown
/// (the Codex mark).
///  - Subscription → brand purple, the hue every Usage-report bar already uses.
///  - API (pay-per-use) → magenta (hue ≈ 320°), the one region of the wheel
///    no channel owns. NOT the system `.pink`: that renders at ≈ 349°, close
///    enough to red to read as a severity warning next to the cost column.
///  - Local models → a desaturated slate, cool and quiet: it costs nothing.
///  - Not classified → a neutral grey track tint: it is the ABSENCE of a
///    class, so it gets no hue at all.
enum UsageBillingPalette {
    static let subscription = Color.purple
    static let payPerUse = Color(red: 0.85, green: 0.27, blue: 0.66)
    static let local = Color(red: 0.49, green: 0.56, blue: 0.68)
    static let unclassified = Color.secondary.opacity(0.35)

    static func color(_ billingClass: BillingClass) -> Color {
        switch billingClass {
        case .subscriptionIncluded: return subscription
        case .meteredAPI: return payPerUse
        case .localSelfHosted: return local
        case .unknown: return unclassified
        }
    }
}

/// Diagonal hatching for the "Not classified" split segment.
private struct UsageHatch: Shape {
    let spacing: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += spacing
        }
        return path
    }
}

/// Display-only formatting for the reports surface. Kept here so a shared
/// formatter elsewhere cannot silently change what a report prints.
enum UsageReportDateFormatter {
    /// "resets Tue 14:00" within the coming week, "resets 29 Sep 14:00"
    /// further out, in the accounting zone.
    static func resetLabel(_ date: Date, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = AccountingCalendar.timeZone
        let withinWeek = date > now && date.timeIntervalSince(now) < 6 * 24 * 3600
        formatter.dateFormat = withinWeek ? "EEE HH:mm" : "d MMM HH:mm"
        return "resets \(formatter.string(from: date))"
    }
}

@MainActor
func usageReportShortCount(_ value: Int) -> String {
    let number = Double(value)
    if number >= 1_000_000_000 { return String(format: "%.1fB", number / 1_000_000_000) }
    if number >= 1_000_000 { return String(format: "%.1fM", number / 1_000_000) }
    if number >= 10_000 { return String(format: "%.0fK", number / 1_000) }
    return usageReportInteger(value)
}

@MainActor
private enum UsageReportNumberFormats {
    static let integer: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        return formatter
    }()
    static let currencyCents = currency(fractionDigits: 2)
    static let currencyWhole = currency(fractionDigits: 0)

    private static func currency(fractionDigits: Int) -> NumberFormatter {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.currencySymbol = "$"
        formatter.locale = Locale(identifier: "en_US")
        formatter.maximumFractionDigits = fractionDigits
        formatter.minimumFractionDigits = fractionDigits
        return formatter
    }
}

@MainActor
private func usageReportInteger(_ value: Int) -> String {
    UsageReportNumberFormats.integer.string(from: NSNumber(value: value)) ?? String(value)
}
