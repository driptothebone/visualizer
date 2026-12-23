import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

#if DEBUG
/// Native regression probes only; no reporting or state in release builds.
struct AnalyticsPickerFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}
#endif

private extension View {
    @ViewBuilder func analyticsPickerFrame(_ title: String) -> some View {
#if DEBUG
        background(GeometryReader { proxy in
            Color.clear.preference(key: AnalyticsPickerFrames.self,
                                   value: [title: proxy.frame(in: .global)])
        })
#else
        self
#endif
    }
}

/// The desktop Analytics row's state: the SAME `usage-history.json` the web
/// dashboard's Usage history chart reads, plus the viewer's choices.
///
/// Owned by the dashboard window (`DetailWindowView`), so the row's summary
/// can show the selected range's total while the row is collapsed, and the
/// choices survive collapsing and reopening the row. The presentation is
/// computed when the document or the selection changes — never in a body that
/// the 3-second scanner re-renders.
@Observable @MainActor
final class UsageAnalyticsModel {
    private(set) var analytics: DesktopUsageAnalytics?
    private(set) var presentation: DesktopUsageAnalytics.Presentation?
    /// Why there is no chart, or why the chart shown is the last good copy.
    var notice: String? {
        let parts = [historyNotice, filterNotice].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
    private(set) var historyNotice: String?
    /// #170: why the chosen Tool/Profile/Project could not be shown.
    private(set) var filterNotice: String?
    /// #170: the choice whose history is being read, if any.
    private(set) var loadingFilter: DesktopUsageAnalytics.FilterChoice?
    @ObservationIgnored private var failedFilter: DesktopUsageAnalytics.FilterChoice?
    /// #170: the last history read for a choice. A new publication carries no
    /// choice histories; until the choice is read again its last answer stays
    /// on screen, like the history keeps its last good copy (no blanking).
    @ObservationIgnored private var lastChosen: (choice: DesktopUsageAnalytics.FilterChoice, document: DesktopUsageAnalytics)?
    @ObservationIgnored private var filterRead: Task<Void, Never>?
    /// #170: counts history documents read; a choice read for an older one
    /// is shown as its last copy and read again, never as current.
    @ObservationIgnored private var historyGeneration = 0
    private(set) var isLoading = false
    /// #203: the Tool, Profile and Project menus (choices with usage in the
    /// chosen range, most usage first, the current choice always), computed
    /// with the presentation, never in a body the scanner re-renders.
    private(set) var filterMenus: [String: [DesktopUsageAnalytics.MachineOption]] = [:]
    /// #203: each menu's longest label over the whole history, so a menu
    /// keeps its width when the range shortens its list.
    private(set) var filterWidthLabels: [String: String] = [:]
    var selection = DesktopUsageAnalytics.Selection() {
        didSet { if selection != oldValue { recompute() } }
    }

    /// The web chart polls every five minutes; the desktop row does the same
    /// while the dashboard window is open.
    static let refreshInterval: Duration = .seconds(5 * 60)

    @ObservationIgnored private let historyURL: URL
    /// #170: reads one choice's history when it is chosen.
    @ObservationIgnored private let filterReader: UsageHistoryFilterReader
    /// This Mac's own name ("Studio Mac"), so the machine menu says
    /// which Mac "This Mac" is (round 4).
    @ObservationIgnored private let localMachineName: String? = Host.current().localizedName
    @ObservationIgnored private let clock: @Sendable () -> Date
    /// #198: one history read at a time; a request that arrives during a read
    /// (it may hold the older document) gets one trailing read, which waits
    /// while the energy saver pauses the display.
    @ObservationIgnored private(set) var reads: CoalescedRefresh!

    init(historyURL: URL = UsageHistoryPublisher.liveFileURL,
         fixture: DesktopUsageAnalytics? = nil,
         selection: DesktopUsageAnalytics.Selection = .init(),
         filterReader: UsageHistoryFilterReader? = nil,
         clock: @escaping @Sendable () -> Date = { Date() }) {
        self.historyURL = historyURL
        self.filterReader = filterReader ?? (historyURL == UsageHistoryPublisher.liveFileURL
            ? UsageHistoryPublisher.filterReader
            : UsageHistoryFilterReader(ledgerURL: historyURL.deletingLastPathComponent().appendingPathComponent("usage-ledger.db"),
                                       localMachineID: UsageReportCoordinator.localLedgerMachineID,
                                       firstMachineName: { FirstMachineName.shared.current }))
        self.clock = clock
        self.analytics = fixture
        self.selection = selection
        reads = CoalescedRefresh(continues: { !EnergySaver.shared.pausesDisplay },
                                 read: { [weak self] in await self?.readHistory() })
        recompute()
    }

    /// The collapsed row's summary: the selected range and its total.
    var summary: String {
        if analytics == nil, notice != nil { return "History unavailable — totals unknown" }
        if let presentation { return (analytics?.isStale == true ? "Stale · " : "") + presentation.compactSummary }
        return isLoading || loadingFilter != nil ? String(localized: "Loading…", bundle: VisualizerLocalization.bundle) : VisualizerLocalization.text("unavailable")
    }

    func recompute() {
        if let profile = selection.profile, !selection.includeArchived,
           analytics?.filterOptions("profile").contains(where: { $0.key == profile }) == false {
            selection.profile = nil; return
        }
        if let machine = selection.machine,
           analytics?.machineOptions.contains(where: { $0.key == machine }) == false {
            selection.machine = nil  // that Mac left the document; didSet recomputes
            return
        }
        // #170: a Tool or Project that left the lists reads as all of them.
        if let tool = selection.tool, analytics?.filterOptions("tool").contains(where: { $0.key == tool }) == false {
            selection.tool = nil; return
        }
        if let project = selection.project, analytics?.filterOptions("project").contains(where: { $0.key == project }) == false {
            selection.project = nil; return
        }
        updateFilterMenus()
        // #170: the chosen Tool/Profile/Project is read when chosen. Until it
        // arrives the chart shows that choice's last answer, if one was read,
        // and otherwise nothing: never another choice's numbers.
        if let analytics, let pending = analytics.pendingFilter(for: selection) {
            if let last = lastChosen, last.choice == pending {
                presentation = analytics.attaching(parsed: last.document, for: pending).present(selection, now: clock())
            } else {
                presentation = nil
            }
            if pending != failedFilter { readFilter(pending) }
            return
        }
        filterNotice = nil
        presentation = analytics?.present(selection, now: clock())
    }

    private func updateFilterMenus() {
        var menus: [String: [DesktopUsageAnalytics.MachineOption]] = [:]
        var widths: [String: String] = [:]
        if let analytics {
            let archived = UsageProfileArchive.load(), now = clock()
            for (kind, current) in [("tool", selection.tool), ("profile", selection.profile), ("project", selection.project)] {
                menus[kind] = analytics.filterOptions(kind, includeArchived: selection.includeArchived, archivedProfiles: archived,
                                                      range: selection.range, now: now, keeping: current)
                widths[kind] = analytics.filterOptions(kind, includeArchived: true, archivedProfiles: archived)
                    .map(\.label).max { $0.count < $1.count }
            }
        }
        if menus != filterMenus { filterMenus = menus }
        if widths != filterWidthLabels { filterWidthLabels = widths }
    }

    /// #170: reads one choice's history off the main actor, then attaches it
    /// to the document and shows it. A failure says so and is not retried
    /// until the next history read (the reload button, the poll).
    private func readFilter(_ choice: DesktopUsageAnalytics.FilterChoice) {
        guard loadingFilter != choice else { return }
        filterRead?.cancel()
        loadingFilter = choice
        filterNotice = nil
        let reader = filterReader
        let now = clock()
        let generation = historyGeneration
        filterRead = Task { [weak self] in
            // Read and parse off the main actor: a Tool's answer can be
            // several hundred kilobytes.
            let result = await Task.detached(priority: .utility) { () -> Result<DesktopUsageAnalytics?, Error> in
                do {
                    let data = try reader.document(for: choice, now: now)
                    return .success(try? DesktopUsageAnalytics.chosenDocument(data))
                } catch { return .failure(error) }
            }.value
            guard let self, !Task.isCancelled, self.loadingFilter == choice else { return }
            self.loadingFilter = nil
            let showsLast = self.lastChosen?.choice == choice
            let unreadable = showsLast
                ? "This choice's history could not be refreshed; its last copy is shown. Use the reload button to try again."
                : "This choice's history could not be read. Totals for all usage are not affected; use the reload button to try again."
            switch result {
            case .success(let parsed):
                if let parsed, generation != self.historyGeneration {
                    // Read for an older history: keep it on screen as the
                    // last copy; `recompute` reads the choice again.
                    self.lastChosen = (choice, parsed)
                } else if let parsed, let analytics = self.analytics {
                    self.analytics = analytics.attaching(parsed: parsed, for: choice)
                    self.lastChosen = (choice, parsed)
                } else {
                    self.failedFilter = choice
                    self.filterNotice = unreadable
                }
            case .failure(let error):
                self.failedFilter = choice
                switch error as? UsageHistoryFilterReader.Failure {
                case .unknownChoice:
                    self.filterNotice = "That choice is no longer in the history, so all usage is shown."
                    self.failedFilter = nil
                    if showsLast { self.lastChosen = nil }
                    self.selection.tool = nil; self.selection.profile = nil; self.selection.project = nil
                case .busy:
                    self.filterNotice = showsLast
                        ? "Another Analytics choice is still being read, so this chart is the choice's last copy. Use the reload button in a moment."
                        : "Another Analytics choice is still being read. Use the reload button in a moment."
                default:
                    self.filterNotice = unreadable
                }
            }
            self.recompute()
        }
    }

    /// A read that starts after this call (the button, the five-minute poll,
    /// a publication and the resume catch-up). Returns when it has finished.
    func refresh() async {
        await reads.refresh()
    }

    /// Reads the document off the main actor. A failed refresh keeps the last
    /// good copy and says so, like the web chart. Only `reads` calls this.
    private func readHistory() async {
        isLoading = true
        let url = historyURL
        let localName = localMachineName
        let result = await Task.detached(priority: .utility) { () -> Result<DesktopUsageAnalytics, Error> in
            do {
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                let current = try UsageHistoryPublication.annotated(data,
                    ledgerURL: url.deletingLastPathComponent().appendingPathComponent("usage-ledger.db"), historyURL: url)
                return .success(try DesktopUsageAnalytics(data: current, localMachineName: localName))
            } catch {
                return .failure(error)
            }
        }.value
        isLoading = false
        switch result {
        case .success(let value):
            analytics = value
            historyGeneration += 1
            // #170: a notice no longer clears the choices; a choice that left
            // the lists is cleared by `recompute`, and a failed read is
            // tried again with the new document.
            failedFilter = nil
            historyNotice = value.isStale ? "Usage history is stale; these are the last projected totals, not current usage." : value.detailNotice
        case .failure(let error):
            analytics = nil
            presentation = nil
            if error is UsageHistoryPublication.FreshnessError {
                historyNotice = "Usage history is stale; totals are unknown until the ledger projection succeeds."
                break
            }
            let missing = (error as? CocoaError)?.code == .fileReadNoSuchFile
            if analytics == nil {
                historyNotice = missing
                    ? String(localized: "No usage history yet — Visualizer writes it after its first ledger read.", bundle: VisualizerLocalization.bundle)
                    : (error as? DesktopUsageAnalytics.Failure)?.explanation
                        ?? String(localized: "Usage history is unavailable because its file could not be read.", bundle: VisualizerLocalization.bundle)
            } else {
                historyNotice = missing ? nil : String(localized: "History refresh failed; showing the last good copy.", bundle: VisualizerLocalization.bundle)
            }
        }
        recompute()
    }

    /// The loop's first read: joins the read in flight (or the trailing read
    /// a newer request already asked for) instead of starting another. A
    /// publication and the resume catch-up use `refresh()`, so an older read
    /// in flight is followed by one trailing read and never wins (#198).
    func refreshUnlessLoading() async {
        await reads.refreshUnlessLoading()
    }

    /// Lifetime-bound refresh loop (`.task`): reads now, then every five minutes.
    func keepFresh() async {
        var first = true
        while !Task.isCancelled {
            if first { await refreshUnlessLoading() } else { await refresh() }
            first = false
            try? await Task.sleep(for: Self.refreshInterval)
        }
    }
}

/// The expanded Analytics row: the web dashboard's Usage history chart, native.
/// Range, grain, metric, grouping and machine controls; a stacked bar chart
/// with a per-column hover tooltip carrying the web's numbers; a legend that
/// hides and shows series; the notes; and a table view. Today and Yesterday
/// draw the same chart hour by hour (round 3).
struct UsageAnalyticsView: View {
    @Bindable var model: UsageAnalyticsModel
    @Environment(\.visualTheme) private var theme
    @State private var hoverIndex: Int?
    @State private var showTable: Bool
    /// The open Retro menu's title (round 3): one at a time, raised above its
    /// neighbours and the chart.
    @State private var openMenu: String?
    /// #194: the history-publication refresh, deferred while the display is paused.
    @State private var historySubscription: PausableRefreshSubscription?
    /// Provider and Tool series stack, list and tooltip in the saved provider
    /// order (Settings › Appearance); the default order leaves the chart as it was.
    @AppStorage(ProviderOrder.defaultsKey) private var providerOrder: ProviderOrder = .standard

    private var ordersSeries: Bool {
        model.selection.dimension == .provider || model.selection.dimension == .tool
    }
    private func ordered(_ series: [DesktopUsageAnalytics.SeriesItem]) -> [DesktopUsageAnalytics.SeriesItem] {
        ordersSeries ? providerOrder.orderedUsageSeries(series, key: \.label) : series
    }

    init(model: UsageAnalyticsModel, hoverIndex: Int? = nil, showTable: Bool = false, openMenu: String? = nil) {
        self.model = model
        _hoverIndex = State(initialValue: hoverIndex)
        _showTable = State(initialValue: showTable)
        _openMenu = State(initialValue: openMenu)
    }

    /// The web's validated categorical palette (HISTORY_PALETTE), by
    /// Core-assigned slot; "Other" is the neutral HISTORY_OTHER_COLOR.
    static let palette: [Color] = [0x8a63de, 0x849f2e, 0xbc3e79, 0x00a695, 0xb1632f, 0x798ddc, 0x94468f].map(hex)
    static let otherColor = hex(0x5d5775)

    static func color(slot: Int) -> Color { palette.indices.contains(slot) ? palette[slot] : otherColor }

    private static func hex(_ value: Int) -> Color {
        Color(red: Double((value >> 16) & 0xff) / 255, green: Double((value >> 8) & 0xff) / 255,
              blue: Double(value & 0xff) / 255)
    }

    private var isRetro: Bool { theme.isRetro }
    private var line: Color { isRetro ? CRTPalette.line : Color.secondary.opacity(0.22) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            controls
                .zIndex(openMenu == nil ? 0 : 1)
            if let notice = model.notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(model.analytics == nil ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
            }
            if let analytics = model.analytics, let presentation = model.presentation {
                content(analytics, presentation)
            } else if model.notice == nil {
                Text(String(localized: "Loading usage history…", bundle: VisualizerLocalization.bundle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
            }
        }
        .padding(.horizontal, 16)
        .onReceive(NotificationCenter.default.publisher(for: UsageProjectAssignments.didChange)) { _ in model.recompute() }
        // #194: a history publication refreshes the chart while the display
        // runs. While the energy saver pauses it, the publication is only
        // remembered (the publisher keeps collecting and writing) and one
        // catch-up read follows when the display resumes. Both ask for a read
        // that starts after them, so an older read in flight never wins (#198).
        .onAppear {
            guard historySubscription == nil else { return }
            historySubscription = PausableRefreshSubscription(
                publication: UsageHistoryDocument.didPublish,
                isPaused: { EnergySaver.shared.pausesDisplay },
                reads: model.reads)
        }
        .onDisappear {
            historySubscription?.stop()
            historySubscription = nil
        }
    }

    // MARK: Controls

    /// The web's controls, laid out for the 520pt window: range + grain (+ the
    /// machine when it fits) on the first line, metric + grouping on the second.
    /// Round 3: in Retro every menu is the skin's pixel button and panel
    /// (`ThemedMenuPicker`); Standard keeps the native menus.
    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    rangePicker
                    grainPicker
                    machinePicker
                    Spacer(minLength: 0)
                    refreshButton
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        rangePicker
                        grainPicker
                        Spacer(minLength: 0)
                        refreshButton
                    }
                    .zIndex(openMenu == "Range" ? 1 : 0)
                    machinePicker
                }
            }
            .zIndex(openMenu == "Range" || openMenu == "Machine" ? 1 : 0)
            HStack(spacing: 10) {
                filterPicker("tool", title: "Tool", selection: $model.selection.tool)
                filterPicker("profile", title: "Profile", selection: $model.selection.profile)
                Spacer(minLength: 0)
            }
            .zIndex(openMenu == "Tool" || openMenu == "Profile" ? 1 : 0)
            HStack(spacing: 10) {
                filterPicker("project", title: "Project", selection: $model.selection.project)
                Toggle("Include archived", isOn: $model.selection.includeArchived).toggleStyle(.themedSwitch).font(.caption2)
                Spacer(minLength: 0)
            }.zIndex(openMenu == "Project" ? 1 : 0)
            HStack(spacing: 10) {
                labeled(String(localized: "Show", bundle: VisualizerLocalization.bundle)) {
                    ThemedMenuPicker(String(localized: "Show", bundle: VisualizerLocalization.bundle), selection: $model.selection.metric,
                                     options: DesktopUsageAnalytics.Metric.allCases.map { ($0, $0.label) },
                                     openMenu: $openMenu)
                        .controlSize(.small)
                        .analyticsPickerFrame("Show")
                }
                labeled(String(localized: "Group by", bundle: VisualizerLocalization.bundle)) {
                    ThemedMenuPicker(String(localized: "Group by", bundle: VisualizerLocalization.bundle),
                                     selection: Binding(get: { model.selection.dimension },
                                                        set: { model.selection.choose(dimension: $0) }),
                                     options: DesktopUsageAnalytics.Dimension.allCases.map { ($0, $0.label) },
                                     openMenu: $openMenu)
                        .controlSize(.small)
                        .analyticsPickerFrame("Group by")
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.bottom, 2)
    }

    private var rangePicker: some View {
        labeled(String(localized: "Range", bundle: VisualizerLocalization.bundle)) {
            ThemedMenuPicker(String(localized: "Range", bundle: VisualizerLocalization.bundle),
                             selection: Binding(get: { model.selection.range },
                                                set: { model.selection.choose(range: $0) }),
                             options: DesktopUsageAnalytics.Range.allCases.map { ($0, $0.label) },
                             openMenu: $openMenu)
                .controlSize(.small)
                .analyticsPickerFrame("Range")
        }
    }

    /// Day / Week / Month — only where there is more than one day to bucket
    /// (the web hides it for Today and Yesterday too).
    @ViewBuilder
    private var grainPicker: some View {
        if !(model.presentation?.isSingleDay ?? false) {
            // Round 4: pixel segments in Retro, the native control in Standard.
            ThemedSegmentedPicker(String(localized: "Grain", bundle: VisualizerLocalization.bundle),
                                  selection: Binding(get: { model.presentation?.grain ?? .day },
                                                     set: { model.selection.grain = $0 }),
                                  options: DesktopUsageAnalytics.Grain.allCases.map { ($0, $0.label) })
                .controlSize(.small)
                .analyticsPickerFrame("Grain")
        }
    }

    /// The web's machine tab: all machines, or one Mac's own history. Its
    /// choices ("All machines", "This Mac (its own name)", a peer's name) name
    /// themselves.
    private var machinePicker: some View {
        ThemedMenuPicker(String(localized: "Machine", bundle: VisualizerLocalization.bundle), selection: $model.selection.machine,
                         options: (model.analytics?.machineOptions ?? [.init(key: nil, label: String(localized: "All machines", bundle: VisualizerLocalization.bundle))])
                             .map { ($0.key, $0.label) },
                         openMenu: $openMenu, allowsCompression: true)
            .controlSize(.small)
            .accessibilityLabel(String(localized: "Machine", bundle: VisualizerLocalization.bundle))
            .analyticsPickerFrame("Machine")
    }

    private func filterPicker(_ kind: String, title: String, selection: Binding<String?>) -> some View {
        labeled(title) {
            ThemedMenuPicker(title, selection: selection,
                options: (model.filterMenus[kind] ?? [.init(key: nil, label: "All")]).map { ($0.key, $0.label) },
                openMenu: $openMenu, allowsCompression: true, widthLabel: model.filterWidthLabels[kind],
                alwaysSearchable: kind == "project" || kind == "model")
                .controlSize(.small)
                .analyticsPickerFrame(title)
        }
    }

    private var refreshButton: some View {
        Button {
            Task { await model.refresh() }
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .disabled(model.isLoading)
        .help(String(localized: "Reload the usage history", bundle: VisualizerLocalization.bundle))
        .accessibilityLabel(String(localized: "Reload usage history", bundle: VisualizerLocalization.bundle))
        .analyticsPickerFrame("Refresh")
    }

    private func labeled<Content: View>(_ title: String, @ViewBuilder _ picker: () -> Content) -> some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .textCase(isRetro ? .uppercase : nil)
                .lineLimit(1)
                .fixedSize()
            picker()
        }
        .zIndex(openMenu == title ? 1 : 0)
    }

    // MARK: Chart, legend, notes

    @ViewBuilder
    private func content(_ analytics: DesktopUsageAnalytics, _ p: DesktopUsageAnalytics.Presentation) -> some View {
        let metric = model.selection.metric
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(p.headline)
                    .font(isRetro ? .system(.callout, design: .monospaced).weight(.bold) : .callout.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(p.headlineDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text([p.activity, p.historySpan].compactMap { $0 }.joined(separator: "  ·  "))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.top, 10)
        .help(metric.isMoney ? CostEstimateCopy.help : "")
        .accessibilityElement(children: .combine)

        if let reason = p.unavailableReason {
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
        } else if let message = p.hourly?.chartUnavailable {
            // Today / Yesterday with nothing to draw by the hour: say why,
            // never an empty chart that reads as zero.
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
        } else {
            UsageHistoryChartCanvas(presentation: p, metric: metric, isRetro: isRetro,
                                    order: ordersSeries ? providerOrder : .standard,
                                    hoverIndex: $hoverIndex)
                .frame(height: UsageHistoryChartCanvas.height)
                .padding(.top, 6)
                .zIndex(0.5) // above legend/notes, below the open controls (1)
        }

        legend(p)
            .padding(.top, 8)

        tableView(p, metric: metric)
            .padding(.top, 6)
    }

    private func legend(_ p: DesktopUsageAnalytics.Presentation) -> some View {
        Group {
            if p.series.isEmpty {
                Text(String(localized: "No series in this dimension yet.", bundle: VisualizerLocalization.bundle))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                FlowLayout(spacing: 6) {
                    ForEach(ordered(p.series)) { item in
                        let off = model.selection.hidden.contains(item.key)
                        Button {
                            model.selection.toggle(series: item.key)
                        } label: {
                            HStack(spacing: 6) {
                                Rectangle()
                                    .fill(Self.color(slot: item.slot))
                                    .frame(width: 9, height: 9)
                                    .opacity(off ? 0.25 : 1)
                                Text(item.label)
                                    .strikethrough(off)
                                    .foregroundStyle(off ? .tertiary : .primary)
                                    .lineLimit(1)
                            }
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(isRetro ? CRTPalette.panel : Color.secondary.opacity(0.07),
                                        in: RoundedRectangle(cornerRadius: isRetro ? 0 : 5))
                            .overlay(RoundedRectangle(cornerRadius: isRetro ? 0 : 5).strokeBorder(line))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(off ? VisualizerLocalization.format("Show %@", VisualizerLocalization.argument(item.label)) : VisualizerLocalization.format("Hide %@", VisualizerLocalization.argument(item.label)))
                        .accessibilityLabel(item.label)
                        .accessibilityValue(off ? "hidden" : "shown")
                    }
                }
            }
        }
    }

    private func tableView(_ p: DesktopUsageAnalytics.Presentation, metric: DesktopUsageAnalytics.Metric) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.snappy(duration: 0.15)) { showTable.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showTable ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8))
                        .frame(width: 8)
                    Text(String(localized: "Table view", bundle: VisualizerLocalization.bundle)).font(.caption)
                    Spacer()
                }
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showTable ? String(localized: "Hide table view", bundle: VisualizerLocalization.bundle) : String(localized: "Show table view", bundle: VisualizerLocalization.bundle))

            if showTable {
                let shown = ordered(p.series).filter { !model.selection.hidden.contains($0.key) }
                // Today / Yesterday: the hours, then the day's usage that has
                // no hour, so the rows add up to the headline.
                let rows = (p.stacks + [p.hourly?.unplaced].compactMap { $0 }).filter { $0.total > 0 || $0.unpricedTokens > 0 }
                if rows.isEmpty {
                    Text(String(localized: "Nothing in this view.", bundle: VisualizerLocalization.bundle)).font(.caption).foregroundStyle(.tertiary)
                } else {
                    ScrollView(.horizontal) {
                        Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 4) {
                            GridRow {
                                Text(String(localized: "Period", bundle: VisualizerLocalization.bundle)).gridColumnAlignment(.leading)
                                ForEach(shown) { Text($0.label).lineLimit(1) }
                                Text(String(localized: "Total", bundle: VisualizerLocalization.bundle))
                            }
                            .foregroundStyle(.secondary)
                            Divider()
                            ForEach(rows) { stack in
                                GridRow {
                                    Text(DesktopUsageAnalytics.tableLabel(stack)).foregroundStyle(.secondary)
                                    ForEach(shown) { item in
                                        let value = DesktopUsageAnalytics.value(of: item.key, in: stack)
                                        analyticsPriceCell(value: value, metric: metric,
                                                           unpriced: stack.unpricedBySeries[item.key] ?? 0)
                                    }
                                    analyticsPriceCell(value: stack.total, metric: metric, unpriced: stack.unpricedTokens)
                                        .fontWeight(.medium)
                                }
                            }
                        }
                        .font(.caption2.monospacedDigit())
                        .padding(.bottom, 4)
                    }
                    .scrollIndicators(.automatic)
                }
            }
        }
    }
    private func analyticsPriceCell(value: Double, metric: DesktopUsageAnalytics.Metric, unpriced: Int64) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(value > 0 ? DesktopUsageAnalytics.format(metric, value) : "·")
            if let coverage = UsagePricingResolution.unpricedLabel(unpriced) {
                Text(coverage).foregroundStyle(.secondary)
            }
        }
    }
}

/// The stacked bar chart, drawn like the web's SVG: a "nice" four-step axis,
/// bars at most 56pt wide centred in their slot, a 1pt gap between stacked
/// series, hatched week-only parts, a hover cursor over the whole column and
/// a tooltip beside (never over) the hovered column.
struct UsageHistoryChartCanvas: View {
    let presentation: DesktopUsageAnalytics.Presentation
    let metric: DesktopUsageAnalytics.Metric
    let isRetro: Bool
    var order: ProviderOrder = .standard
    @Binding var hoverIndex: Int?

    static let height: CGFloat = 200
    // The web uses 44 at this width; SF Mono is wider than the web's mono, so
    // "500.0M" needs a few more points to clear the edge.
    private static let left: CGFloat = 52
    private static let right: CGFloat = 8
    private static let top: CGFloat = 10
    private static let bottom: CGFloat = 26
    private static let tipWidth: CGFloat = 214

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let stacks = presentation.stacks
            let plotW = width - Self.left - Self.right
            let slot = plotW / CGFloat(max(1, stacks.count))
            Canvas { context, size in draw(in: &context, size: size, slot: slot) }
                .accessibilityLabel(VisualizerLocalization.format("Stacked %@ per %@ by series", VisualizerLocalization.argument(metric.label), VisualizerLocalization.argument(presentation.hourly == nil ? presentation.grain.rawValue : "hour")))
                .help(metric.isMoney ? CostEstimateCopy.help : "")
                // An overlay cannot enlarge the Canvas or change its scale/layout
                // when a hovered column contains many models.
                .overlay(alignment: .topLeading) {
                    if let index = hoverIndex, stacks.indices.contains(index) {
                        let tipWidth = min(Self.tipWidth, max(0, width - 8))
                        let x = Self.left + (CGFloat(index) + 0.5) * slot
                        let beside = x < width / 2 ? x + slot / 2 + 10 : x - slot / 2 - tipWidth - 10
                        tooltip(stacks[index])
                            .frame(width: tipWidth, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .offset(x: max(4, min(width - tipWidth - 4, beside)), y: 8)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        let index = Int(((point.x - Self.left) / slot).rounded(.down))
                        hoverIndex = point.x >= Self.left && stacks.indices.contains(index) ? index : nil
                    case .ended:
                        hoverIndex = nil
                    }
                }
        }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, slot: CGFloat) {
        let stacks = presentation.stacks
        let scale = presentation.scale
        let plotH = size.height - Self.top - Self.bottom
        let gridColor = isRetro ? CRTPalette.line : Color.secondary.opacity(0.22)
        let axisColor = Color.secondary
        let axisFont = Font.system(size: 10, design: .monospaced)
        func y(_ value: Double) -> CGFloat { Self.top + plotH - CGFloat(value / scale.max) * plotH }

        for tick in scale.ticks {
            var rule = Path()
            rule.move(to: CGPoint(x: Self.left, y: y(tick)))
            rule.addLine(to: CGPoint(x: size.width - Self.right, y: y(tick)))
            context.stroke(rule, with: .color(gridColor), lineWidth: 1)
            context.draw(Text(DesktopUsageAnalytics.format(metric, tick)).font(axisFont).foregroundStyle(axisColor),
                         at: CGPoint(x: Self.left - 8, y: y(tick)), anchor: .trailing)
        }

        if let index = hoverIndex, stacks.indices.contains(index) {
            let cursor = CGRect(x: Self.left + CGFloat(index) * slot, y: Self.top, width: slot, height: plotH)
            context.fill(Path(cursor), with: .color(isRetro ? Color(red: 236 / 255, green: 233 / 255, blue: 1).opacity(0.07)
                                                         : Color.primary.opacity(0.06)))
        }

        let gap: CGFloat = slot >= 6 ? min(4, slot * 0.2) : (slot >= 3 ? 1 : 0)
        let barW = min(56, max(0.6, slot - gap))
        for (i, stack) in stacks.enumerated() {
            var base = 0.0
            let x = Self.left + CGFloat(i) * slot + (slot - barW) / 2
            for (s, segment) in order.orderedUsageSeries(stack.segments, key: \.label).enumerated() {
                let y0 = y(base), y1 = y(base + segment.value)
                let h = max(0, y0 - y1 - (s > 0 ? 1 : 0))
                if h > 0 {
                    let rect = CGRect(x: x, y: y1, width: barW, height: h)
                    context.fill(Path(rect), with: .color(UsageAnalyticsView.color(slot: segment.slot)))
                    if segment.weekOnly { hatch(rect, in: &context) }
                }
                base += segment.value
            }
        }

        let every = max(1, Int((Double(stacks.count) / Double(max(2, Int(size.width / 110)))).rounded(.up)))
        for (i, stack) in stacks.enumerated() where i % every == 0 {
            let label = presentation.grain == .month ? stack.bucket.label
                : stack.bucket.label.replacingOccurrences(of: String(localized: "Week of ", bundle: VisualizerLocalization.bundle), with: "")
            context.draw(Text(label).font(axisFont).foregroundStyle(axisColor),
                         at: CGPoint(x: Self.left + CGFloat(i) * slot + slot / 2, y: size.height - 12), anchor: .center)
        }

        var baseline = Path()
        baseline.move(to: CGPoint(x: Self.left, y: Self.top + plotH))
        baseline.addLine(to: CGPoint(x: size.width - Self.right, y: Self.top + plotH))
        context.stroke(baseline, with: .color(isRetro ? Color(red: 0.24, green: 0.20, blue: 0.38) : Color.secondary.opacity(0.45)),
                       lineWidth: 1)
    }

    /// The web's 45° hatch over a week-only part.
    private func hatch(_ rect: CGRect, in context: inout GraphicsContext) {
        context.drawLayer { layer in
            layer.clip(to: Path(rect))
            var stripes = Path()
            var offset = -rect.height
            while offset < rect.width {
                stripes.move(to: CGPoint(x: rect.minX + offset, y: rect.maxY))
                stripes.addLine(to: CGPoint(x: rect.minX + offset + rect.height, y: rect.minY))
                offset += 6
            }
            layer.stroke(stripes, with: .color(Color(red: 6 / 255, green: 5 / 255, blue: 11 / 255).opacity(0.55)),
                         lineWidth: 2)
        }
    }

    private func tooltip(_ stack: DesktopUsageAnalytics.Stack) -> some View {
        let tip = DesktopUsageAnalytics.tooltip(stack, metric: metric)
        let bounded = DesktopUsageAnalytics.desktopTooltipRows(stack, metric: metric)
        // Small lists keep the saved provider order; overflowing lists show
        // the largest six raw values, followed by the omitted rows' subtotal.
        let rows = bounded.remainder != nil || order.isDefault ? bounded.rows
            : order.orderedUsageSeries(bounded.rows.reversed(), key: \.label).reversed()
        return VStack(alignment: .leading, spacing: 3) {
            Text(tip.title)
                .fontWeight(.bold)
                .foregroundStyle(.primary)
                .padding(.bottom, 2)
            if tip.rows.isEmpty && tip.unpricedLabel == nil {
                Text(tip.emptyText).foregroundStyle(.tertiary)
            }
            ForEach(rows) { row in
                HStack(spacing: 7) {
                    Rectangle().fill(UsageAnalyticsView.color(slot: row.slot)).frame(width: 9, height: 9)
                    Text(row.label).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 4)
                    Text(row.value).fontWeight(.semibold).foregroundStyle(.primary)
                }
            }
            if let remainder = bounded.remainder {
                Text(remainder)
            }
            Divider().padding(.vertical, 2)
            HStack {
                Text(tip.totalLabel)
                Spacer(minLength: 4)
                Text(tip.total).fontWeight(.semibold).foregroundStyle(.primary)
            }
            if let coverage = tip.unpricedLabel {
                Text(coverage)
            }
        }
        .font(.caption)
        .lineLimit(1) // titles, totals and remainder must fit the chart's row budget
        .foregroundStyle(isRetro ? AnyShapeStyle(CRTPalette.muted) : AnyShapeStyle(.secondary))
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background {
            if isRetro {
                // The kit's floating-panel look (ThemedTooltip / Retro menu):
                // panel over the opaque floor, accent hairline and glow.
                Rectangle().fill(CRTPalette.panel).background(CRTPalette.overlay)
                    .overlay(Rectangle().strokeBorder(TicToolsBrand.visualizer.accentColor.opacity(0.85)))
            } else {
                RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .windowBackgroundColor))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.secondary.opacity(0.2)))
            }
        }
        .shadow(color: .black.opacity(isRetro ? 0.6 : 0.15), radius: isRetro ? 8 : 6, y: isRetro ? 3 : 2)
        .shadow(color: isRetro ? TicToolsBrand.visualizer.accentColor.opacity(0.25) : .clear, radius: 6)
        .accessibilityElement(children: .combine)
    }
}

/// Left-to-right wrapping row of fixed-size children (the legend keys).
private struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? maxX, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
