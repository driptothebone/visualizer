import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// #211: "who used what". Every project, model, tool, profile, provider,
/// machine and session with usage in the range, searchable. Opening a row
/// shows its breakdown by everything else and the sessions behind it; rows
/// open inside each other, and each opened one can be taken off again.
struct UsageExplorerView: View {
    @Bindable var model: UsageExplorerModel
    /// What only a calendar report knows about a profile or a project group.
    var reportDetails: UsageReportDetails? = nil
    /// Scales the cost colours, as in the report.
    var grain: UsageReportGrain = .month
    /// Opening a chart goes straight to the matching sessions.
    var sessionsFirst = false

    /// Lists the person closed or opened; the rest follow `isOpenByDefault`.
    @State private var toggled: [UsageReportDimension: Bool] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(String(localized: "Search projects, models and sessions", bundle: VisualizerLocalization.bundle), text: $model.query)
                .textFieldStyle(.themed)
                .accessibilityLabel(String(localized: "Search projects, models and sessions", bundle: VisualizerLocalization.bundle))
            if !model.filter.steps.isEmpty { path }
            if let failure = model.failure {
                Text(failure).font(.caption).foregroundStyle(.secondary)
            } else if let page = model.page {
                if model.isLoading { loading }
                VStack(alignment: .leading, spacing: 8) { content(page) }
                    // Numbers of the range before never pass for the new one's.
                    .opacity(model.isStale ? 0.4 : 1)
                    .disabled(model.isStale)
            } else if model.isLoading {
                loading.frame(maxWidth: .infinity, minHeight: 120, alignment: .topLeading)
            }
        }
    }

    private var loading: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(String(localized: "Loading…", bundle: VisualizerLocalization.bundle)).font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Opened rows

    /// One chip per opened row. They wrap, so a long name never pushes another out.
    private var path: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { chips }.fixedSize()
            VStack(alignment: .leading, spacing: 4) { chips }
        }
    }

    private var chips: some View {
        ForEach(model.filter.steps, id: \.dimension) { step in
            let title = model.labels?.title(step.dimension, step.key) ?? "…"
            Button { model.close(step.dimension) } label: {
                HStack(spacing: 5) {
                    Image(systemName: Self.icon(step.dimension)).foregroundStyle(.secondary)
                    Text(title).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "xmark").foregroundStyle(.secondary)
                }
                .font(.caption)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.secondary.opacity(0.14))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(VisualizerLocalization.format("Stop showing only %@", title))
        }
    }

    // MARK: Content

    @ViewBuilder
    private func content(_ page: UsageDrilldownPage) -> some View {
        if page.breakdown.total.isEmpty {
            Text(String(localized: "No usage recorded for this period.", bundle: VisualizerLocalization.bundle))
                .font(.caption).foregroundStyle(.secondary)
        } else {
            if sessionsFirst || !page.filter.steps.isEmpty {
                selection(page)
            } else if let unclassified = page.breakdown.classes[.unknown]?.tokens, unclassified > 0 {
                // The headline leaves this usage out; these lists do not.
                Text(VisualizerLocalization.format("%@ of the tokens listed here aren't marked as subscription or pay-per-use.",
                                                   UsageDrilldownText.tokens(unclassified)))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                let sections = sessionsFirst
                    ? page.sections.filter { $0.dimension == .childSession } + page.sections.filter { $0.dimension != .childSession }
                    : page.sections
                ForEach(sections) { section in
                    let rows = model.rows[section.dimension] ?? []
                    if !rows.isEmpty { list(section, rows: rows) }
                }
            }
            if !model.query.isEmpty, model.rows.values.allSatisfy(\.isEmpty) {
                Text(String(localized: "Nothing matches this search.", bundle: VisualizerLocalization.bundle))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if page.breakdown.unlisted.records > 0 {
                Text(VisualizerLocalization.format("%@ tokens in the smallest sessions are counted but not listed.",
                                                   UsageDrilldownText.tokens(page.breakdown.unlisted.tokens)))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The opened selection: its totals, what they consist of and, where part
    /// of it has no price, why.
    private func selection(_ page: UsageDrilldownPage) -> some View {
        let amount = page.breakdown.total, totals = amount.totals
        let sessions = page.breakdown.sessions.filter { $0.key != nil }.count
        let money = UsageReportsPresentation.moneyRows(for: totals).filter { $0.isPresent && $0.kind != nil }
        let unclassified = page.breakdown.classes[.unknown]?.tokens ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 18) {
                ReportStatItem(value: UsageDrilldownText.tokens(amount.tokens), label: "tokens")
                ReportStatItem(value: UsageDrilldownText.price(amount), label: String(localized: "at API prices", bundle: VisualizerLocalization.bundle))
                    .help(CostEstimateCopy.help)
                if page.filter.step(.childSession) == nil, sessions > 0 {
                    ReportStatItem(value: "\(sessions)", label: sessions == 1 ? "session" : "sessions")
                }
            }
            ReportMetricGrid {
                if page.filter.step(.childSession)?.key != nil, page.breakdown.sessions.first?.launchedByT3 == true {
                    ReportDetailStat(label: String(localized: "launched by", bundle: VisualizerLocalization.bundle), value: "T3 Code")
                }
                stat(totals.inputTokens, "input")
                stat(totals.outputTokens, "output")
                stat(totals.cacheReadTokens, String(localized: "cache read", bundle: VisualizerLocalization.bundle))
                stat(totals.cacheWriteTokens, String(localized: "cache write", bundle: VisualizerLocalization.bundle))
                stat(totals.apiCalls, "calls")
                stat(totals.toolCalls, String(localized: "tool calls", bundle: VisualizerLocalization.bundle))
                if totals.activeMilliseconds > 0 {
                    ReportDetailStat(label: "active", value: ClaudeSession.formatDuration(Double(totals.activeMilliseconds) / 1000))
                }
                stat(unclassified, String(localized: "not classified", bundle: VisualizerLocalization.bundle))
                ForEach(money.filter { $0.parts.isEmpty }, id: \.kind) { item in
                    ReportDetailStat(label: UsageReportsView.shortMoneyLabel(item), value: UsageDrilldownText.usd(item.microUSD))
                }
            }
            ForEach(money.flatMap(\.parts), id: \.basis) { part in
                UsagePriceSourceLine(part: part, subtotal: false)
            }
            ForEach(UsageDrilldownText.unpriced(amount, model: page.filter.step(.model)?.key), id: \.self) { reason in
                Text(reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if page.filter.steps.count == 1, let step = page.filter.steps.first, let key = step.key, let reportDetails {
                reportOnly(step.dimension, key: key, details: reportDetails)
            }
            if let parent = page.startedBy {
                heading(String(localized: "Started by", bundle: VisualizerLocalization.bundle))
                Button { model.select(.init([parent])) } label: {
                    Text(model.labels?.title(.childSession, parent.key) ?? "").font(.caption).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.blue).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if !page.started.isEmpty {
                heading(VisualizerLocalization.format("Started %@ sessions, counted on their own", VisualizerLocalization.argument(page.started.count)))
                table(page.started, dimension: .parentSession, pageSize: Self.sessionsPerPage) { model.select(.init([$0])) }
            }
        }
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private func stat(_ value: Int, _ label: String) -> some View {
        if value > 0 { ReportDetailStat(label: label, value: UsageDrilldownText.tokens(value)) }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 2)
    }

    /// Facts of a calendar report that no breakdown row carries.
    @ViewBuilder
    private func reportOnly(_ dimension: UsageReportDimension, key: String, details: UsageReportDetails) -> some View {
        if dimension == .profile {
            if let own = details.ownWorkByProfile[key] {
                Text(VisualizerLocalization.format("Own work · %@ tokens", UsageDrilldownText.tokens(own.totalTokens)))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ProfileSubagentHistoryView(entries: details.subagentsByProfile[key] ?? [],
                                       isIncomplete: details.subagentHistoryIncompleteProfiles.contains(key))
        }
        if dimension == .project, let members = details.projectMembers[key.lowercased()], !members.isEmpty {
            heading(VisualizerLocalization.text("Repositories · estimated split"))
            Text(VisualizerLocalization.format("Mixed sessions · %@ of tokens", UsageReportsView.percent(details.projectMixedTokenShare[key.lowercased()] ?? 0)))
                .font(.caption).foregroundStyle(.secondary)
            let largest = max(1, members.map(\.tokens).max() ?? 1)
            ForEach(Array(members.enumerated()), id: \.offset) { _, share in
                ReportShareBarRow(label: UsageProjectAssignments.projectLabel(share.key), fraction: Double(max(0, share.tokens)) / Double(largest),
                                  value: UsageDrilldownText.tokens(share.tokens), fill: Color.purple.opacity(0.25), retroFill: .purple, labelWidth: 130)
            }
        }
    }

    // MARK: Lists

    static let rowsPerPage = 6
    static let sessionsPerPage = 10

    private func isOpen(_ dimension: UsageReportDimension) -> Bool {
        if !model.query.isEmpty { return true }
        if sessionsFirst && model.filter.steps.isEmpty { return toggled[dimension] ?? (dimension == .childSession) }
        return toggled[dimension] ?? (!model.filter.steps.isEmpty || [.project, .model, .harness, .childSession].contains(dimension))
    }

    private func list(_ section: UsageDrilldownSection, rows: [UsageDrilldownRow]) -> some View {
        let dimension = section.dimension
        let count = rows.count == section.rows.count ? "\(rows.count)" : VisualizerLocalization.format("%@ of %@", "\(rows.count)", "\(section.rows.count)")
        let top = section.rows[0], share = UsageReportsView.percent(top.share)
        return ReportCollapsibleSection(
            title: "\(UsageReportDashboard.tableTitle(dimension)) (\(count))",
            icon: Self.icon(dimension),
            isOpen: Binding(get: { isOpen(dimension) }, set: { toggled[dimension] = $0 }),
            summary: isOpen(dimension) ? nil : (section.rows.count == 1 ? top.title : "\(top.title) · \(share)")
        ) {
            table(rows, dimension: dimension, pageSize: dimension == .childSession ? Self.sessionsPerPage : Self.rowsPerPage) { model.open($0) }
                .padding(.bottom, 6)
        }
    }

    private enum Column {
        static let bar: CGFloat = 44
        static let tokens: CGFloat = 54
        static let price: CGFloat = 62
        static let row: CGFloat = 34
    }

    private func table(_ rows: [UsageDrilldownRow], dimension: UsageReportDimension, pageSize: Int,
                       open: @escaping (UsageDrilldownFilter.Step) -> Void) -> some View {
        let pager = UsageDrilldownPager(count: rows.count, pageSize: pageSize, page: model.pageNumbers[dimension] ?? 0)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                orderButton(String(localized: "Tokens", bundle: VisualizerLocalization.bundle), .tokens).frame(width: Column.tokens + 14, alignment: .trailing)
                orderButton(String(localized: "API price", bundle: VisualizerLocalization.bundle), .price).frame(width: Column.price + 6, alignment: .trailing)
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(rows[pager.range]) { row in line(row, open: open) }
            }
            // The last, shorter page keeps the height, so the page buttons
            // stay under the pointer.
            .frame(minHeight: pager.isNeeded ? Column.row * CGFloat(pageSize) : nil, alignment: .top)
            if pager.isNeeded {
                HStack(spacing: 4) {
                    Spacer(minLength: 0)
                    Text(VisualizerLocalization.format("%@–%@ of %@", "\(pager.range.lowerBound + 1)", "\(pager.range.upperBound)", "\(pager.count)"))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    pageButton("chevron.left", String(localized: "Previous page", bundle: VisualizerLocalization.bundle), enabled: pager.hasPrevious) {
                        model.turnPage(dimension, to: pager.page - 1)
                    }
                    pageButton("chevron.right", String(localized: "Next page", bundle: VisualizerLocalization.bundle), enabled: pager.hasNext) {
                        model.turnPage(dimension, to: pager.page + 1)
                    }
                }
            }
        }
    }

    private func orderButton(_ title: String, _ order: UsageDrilldownOrder) -> some View {
        Button { model.order = order } label: {
            HStack(spacing: 2) {
                Image(systemName: "arrow.down").font(.system(size: 8)).opacity(model.order == order ? 1 : 0)
                Text(title).lineLimit(1).minimumScaleFactor(0.8)
            }
            .font(.caption).foregroundStyle(.secondary).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(VisualizerLocalization.format("Largest %@ first", title))
        .accessibilityAddTraits(model.order == order ? .isSelected : [])
    }

    private func pageButton(_ icon: String, _ label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.caption).frame(width: 24, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .foregroundStyle(enabled ? Color.primary : Color.secondary.opacity(0.4))
        .accessibilityLabel(label)
    }

    /// One height and one type size for every row of every list.
    private func line(_ row: UsageDrilldownRow, open: @escaping (UsageDrilldownFilter.Step) -> Void) -> some View {
        Button { open(row.step) } label: {
            Group {
                if row.step.dimension == .childSession {
                    // The date and title each have a full line to share.
                    // Keep the figures aligned with the sortable columns.
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(row.title)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            figures(row)
                        }
                        HStack(spacing: 6) {
                            Text(row.detail)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if let dates = row.dates { Text(dates).fixedSize() }
                        }
                        .foregroundStyle(.secondary)
                    }
                } else {
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.title).truncationMode(.middle)
                            if !row.detail.isEmpty { Text(row.detail).foregroundStyle(.secondary).truncationMode(.tail) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        ReportMeterBar(fraction: row.share, fill: Color.purple.opacity(0.55), retroFill: .purple,
                                       track: Color.secondary.opacity(0.12))
                            .frame(width: Column.bar, height: 5)
                        figures(row)
                    }
                }
            }
            .font(.caption)
            .lineLimit(1)
            .frame(height: Column.row)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help(row))
        .accessibilityLabel([row.title, row.detail, row.dates, "\(row.tokensText) tokens", row.priceText]
            .compactMap { $0 }.joined(separator: ", "))
    }

    @ViewBuilder private func figures(_ row: UsageDrilldownRow) -> some View {
        Text(row.tokensText).monospacedDigit().minimumScaleFactor(0.85).frame(width: Column.tokens, alignment: .trailing)
        Text(row.priceText).monospacedDigit().minimumScaleFactor(0.85).frame(width: Column.price, alignment: .trailing)
            .foregroundStyle(row.amount.price.isPresent
                ? UsageReportsView.costColor(UsageReportDashboard.costSeverity(row.amount.price, grain: grain)) : Color.secondary)
        Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.tertiary)
    }

    /// What the row has no room for: exact figures and how they were measured.
    private func help(_ row: UsageDrilldownRow) -> String {
        let totals = row.amount.totals
        var lines = [row.title]
        if row.step.dimension == .childSession, !row.detail.isEmpty { lines.append(row.detail) }
        lines.append(VisualizerLocalization.format("%@ tokens · %@ of this list", VisualizerLocalization.argument(row.amount.tokens),
                                                  UsageReportsView.percent(row.share)))
        if row.amount.price.isPresent {
            lines.append(VisualizerLocalization.format("%@ at API prices", UsageReportsPresentation.displayUSD((try? MicroUSD(row.amount.price.microUSD)) ?? .zero))
                + (row.amount.price.includesEstimate ? " (estimated)" : ""))
            lines.append(CostEstimateCopy.help)
        }
        lines += UsageDrilldownText.unpriced(row.amount, model: row.step.dimension == .model ? row.step.key : nil)
        lines.append(VisualizerLocalization.format("Measured: %@", VisualizerLocalization.argument(totals.qualityLabel)))
        if totals.userPricedFacts > 0, let label = totals.selfHostedPriceLabel { lines.append(label) }
        return lines.joined(separator: "\n")
    }

    static func icon(_ dimension: UsageReportDimension) -> String {
        switch dimension {
        case .profile: return "person.crop.circle"
        case .project: return "folder"
        case .childSession, .parentSession: return "text.bubble"
        case .provider: return "building.2"
        case .model: return "cpu"
        case .harness: return "hammer"
        case .machine: return "desktopcomputer"
        default: return "list.number"
        }
    }
}

/// "$1.20 Estimated by visualizer": where one part of a price comes from.
struct UsagePriceSourceLine: View {
    let part: UsageMoneyBasis.Part
    let subtotal: Bool

    var body: some View {
        let label = VisualizerLocalization.text(part.basis.label)
        HStack(spacing: 6) {
            Text(part.microUSD < 10_000 ? UsageDrilldownText.usd(part.microUSD) : UsageReportsPresentation.displayUSD((try? MicroUSD(part.microUSD)) ?? .zero))
                .monospacedDigit()
                .fixedSize()
                .frame(minWidth: 74, alignment: .trailing)
            Text(subtotal ? VisualizerLocalization.format("of which %@", VisualizerLocalization.argument(label)) : label)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityHint(String(localized: "not a charge", bundle: VisualizerLocalization.bundle))
    }
}

/// Holds a snapshot of the chart selection. A history refresh behind the
/// sheet cannot move the selection to another day or switch its filters.
struct UsageChartSessions: Identifiable {
    let request: DesktopUsageAnalytics.DrilldownRequest
    var id: DesktopUsageAnalytics.DrilldownRequest { request }
}

struct UsageChartSessionSheet: View {
    let request: DesktopUsageAnalytics.DrilldownRequest
    var sessionDirectory: [UsageReportDashboard.SessionDirectoryEntry]
    var explorer: UsageExplorerModel? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(request.label)
                        .font(.headline).lineLimit(2).truncationMode(.middle)
                    let dates = request.fromDay == request.toDay ? request.fromDay : "\(request.fromDay) – \(request.toDay)"
                    Text([dates, request.machineLabel].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 0)
                Button(String(localized: "Done", bundle: VisualizerLocalization.bundle)) { dismiss() }
                    .buttonStyle(.themed).keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            ScrollView {
                UsageSessionDrilldownView(analytics: request, sessionDirectory: sessionDirectory, model: explorer)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 430, idealWidth: 560, minHeight: 330, idealHeight: 560)
        .themeRoot(brand: .visualizer, allowsSweep: false)
    }
}

/// Reads an accounting range and its matching sessions. Chart choices use
/// public keys. Direct callers can also pass exact ledger keys.
struct UsageSessionDrilldownView: View {
    private let range: UsageDrilldownRange
    private let filter: UsageDrilldownFilter
    private let sessionDirectory: [UsageReportDashboard.SessionDirectoryEntry]
    @State private var explorer: UsageExplorerModel

    init(analytics request: DesktopUsageAnalytics.DrilldownRequest,
         sessionDirectory: [UsageReportDashboard.SessionDirectoryEntry], model: UsageExplorerModel? = nil) {
        range = .analytics(request)
        filter = .init()
        self.sessionDirectory = sessionDirectory
        _explorer = State(initialValue: model ?? UsageExplorerModel())
    }

    init(fromDay: String, toDay: String, machine: String? = nil, harness: String? = nil, profile: String? = nil, project: String? = nil,
         model: String? = nil, provider: String? = nil, sessionDirectory: [UsageReportDashboard.SessionDirectoryEntry] = [], ledgerPath: String? = nil) {
        range = .days(from: fromDay, to: toDay)
        filter = .init(machine: machine, harness: harness, profile: profile, project: project, model: model, provider: provider)
        self.sessionDirectory = sessionDirectory
        _explorer = State(initialValue: UsageExplorerModel(ledgerPath: ledgerPath))
    }

    private struct Request: Equatable { let range: UsageDrilldownRange; let filter: UsageDrilldownFilter }

    var body: some View {
        UsageExplorerView(model: explorer, sessionsFirst: true)
            .task(id: Request(range: range, filter: filter)) {
                explorer.select(filter)
                if explorer.range != range { await explorer.load(range, sessionDirectory: sessionDirectory) }
            }
    }
}
