import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// Full weekly stats browser — drills down from the dashboard's quick stats.
/// Shows current week (live) or past weeks (from JSON archive).
struct WeeklyDetailView: View {
    let scanner: SessionScanner
    let provider: SessionProvider
    @Binding var isShowing: Bool

    @State private var selectedWeekId: String?  // nil = current week
    @State private var cachedSnapshot: WeeklySnapshot?
    @State private var showSessions = true
    @State private var showTools = false
    @State private var showCache = false
    @State private var showAllTools = false
    @State private var expandedSessionId: String?  // tapped session for drill-down
    @State private var moreDetailSessionId: String?  // drill-down "More details" open
    @State private var availableWeeks: [(weekId: String, url: URL)] = []

    private var snapshot: WeeklySnapshot {
        cachedSnapshot ?? WeeklySnapshot.fromLive(scanner: scanner, provider: provider)
    }

    private var isCurrentWeek: Bool {
        selectedWeekId == nil
    }

    private var providerTitle: String {
        switch provider {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .hermes: return "Hermes"
        case .opencode: return "OpenCode"
        case .antigravity: return "Antigravity"
        }
    }

    /// Claude reports its own API cost; OpenCode's amount is the provider's
    /// own report; every other lane is a Visualizer estimate.
    private var costLabel: String {
        switch provider {
        case .claude: return String(localized: "API cost", bundle: VisualizerLocalization.bundle)
        case .opencode: return OpenCodeSessionRules.Money.displayLabel
        case .codex, .hermes, .antigravity: return "est. cost"
        }
    }

    private var liveSessionsForProvider: [ClaudeSession] {
        switch provider {
        case .claude: return scanner.sessions
        case .codex: return scanner.codexSessions
        case .hermes: return scanner.hermesSessions
        case .opencode: return scanner.opencodeSessions
        // Issue #11: no local Antigravity rows on the Mac.
        case .antigravity: return []
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                backButton
                Divider()

                weekHeader
                WeeklyCoverageNotice()
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                Divider()

                summaryStats
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                Divider()

                // Sessions by cost — keyed to week so SwiftUI rebuilds instead of diffing
                sessionsSection
                    .id(snapshot.weekId)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                Divider()

                // Cache breakdown
                cacheSection
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                Divider()

                // Tool usage
                toolsSection
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)

                Spacer(minLength: 8)
            }
        }
        .scrollIndicators(.never)
        .frame(minWidth: 480, idealWidth: 560, minHeight: 400)
        .onAppear {
            availableWeeks = WeeklySnapshot.availableArchiveWeeks(provider: provider)
            if isCurrentWeek { cachedSnapshot = WeeklySnapshot.fromLive(scanner: scanner, provider: provider) }
        }
        .onChange(of: scanner.ledgerWeeklyTotals[provider]) {
            if isCurrentWeek { cachedSnapshot = WeeklySnapshot.fromLive(scanner: scanner, provider: provider) }
        }
    }

    // MARK: - Back Button

    private var backButton: some View {
        HStack(spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.15)) { isShowing = false }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.caption)
                    Text(String(localized: "Dashboard", bundle: VisualizerLocalization.bundle))
                        .font(.subheadline)
                    Spacer()
                }
                .foregroundStyle(.blue)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Back to dashboard", bundle: VisualizerLocalization.bundle))

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 38)
    }

    // MARK: - Week Header

    private var weekHeader: some View {
        HStack(spacing: 0) {
            // Left half — go back
            Button {
                navigateToPreviousWeek()
            } label: {
                HStack {
                    Image(systemName: "chevron.left")
                        .font(.caption)
                        .foregroundStyle(canGoBack ? .blue : Color.gray.opacity(0.3))
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canGoBack)
            .accessibilityLabel(String(localized: "Previous week", bundle: VisualizerLocalization.bundle))

            // Center — week info: the dates are the headline; the ISO week id
            // is on hover for anyone matching it against an archive file.
            VStack(spacing: 2) {
                Text(weekDateRange)
                    .themedText(.heading)
                    .lineLimit(1)
                    .help(VisualizerLocalization.format("Week %@", VisualizerLocalization.argument(snapshot.weekId)))
                HStack(spacing: 4) {
                    Text(providerTitle)
                        .foregroundStyle(.secondary)
                    if isCurrentWeek {
                        Text("·")
                            .foregroundStyle(.secondary)
                        Text(String(localized: "This week", bundle: VisualizerLocalization.bundle))
                            .foregroundStyle(.green)
                    }
                }
                .font(.caption)
                .lineLimit(1)
            }
            .fixedSize()

            // Right half — go forward
            Button {
                navigateToNextWeek()
            } label: {
                HStack {
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(canGoForward ? .blue : Color.gray.opacity(0.3))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canGoForward)
            .accessibilityLabel(String(localized: "Next week", bundle: VisualizerLocalization.bundle))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Summary Stats

    private var summaryStats: some View {
        VStack(spacing: 6) {
            // Row 1
            HStack(spacing: 0) {
                statItem(formatTokensShort(snapshot.totalTokens), label: "tokens")
                Spacer()
                statItem("\(snapshot.totalSessionCount)", label: "sessions")
                Spacer()
                // The OpenCode amount is the PROVIDER'S own report: `costLabel`
                // says reported, because "estimated" would claim a Visualizer
                // calculation this lane never made.
                statItem(snapshot.knownTotalCost.map { formatCost($0) } ?? "—", label: costLabel, color: .primary)
                    .help(CostEstimateCopy.help)
            }

            // Row 2
            HStack(spacing: 0) {
                if provider == .claude {
                    statItem(String(format: "%.0f%%", snapshot.cacheHitRatio), label: String(localized: "cache reuse", bundle: VisualizerLocalization.bundle))
                        .help(String(localized: "Share of input tokens served from the prompt cache", bundle: VisualizerLocalization.bundle))
                } else {
                    statItem(formatTokensShort(snapshot.totalCacheRead), label: String(localized: "cached input", bundle: VisualizerLocalization.bundle))
                }
                Spacer()
                statItem("\(snapshot.peakConcurrentSessions)", label: String(localized: "at once (peak)", bundle: VisualizerLocalization.bundle))
                    .help(String(localized: "Most sessions running at the same time this week", bundle: VisualizerLocalization.bundle))
                Spacer()
                statItem(ClaudeSession.formatDuration(snapshot.totalActiveTime), label: "active")
            }

            // Row 3: blocked actions (Claude/Codex) or tool calls (Hermes),
            // context resets, agents. A zero says nothing, so zeros are hidden
            // and the row disappears when every count is zero.
            let toolCallTotal = snapshot.toolCountsAggregate.values.reduce(0, +)
            let showsToolCalls = provider == .hermes || provider == .opencode
            let showsFirstSlot = showsToolCalls ? toolCallTotal > 0 : snapshot.totalHookBlocks > 0
            if showsFirstSlot || snapshot.totalCompactions > 0 || snapshot.totalSubagentsSpawned > 0 {
                HStack(spacing: 16) {
                    if showsToolCalls {
                        // Hermes and OpenCode have no hook source; the owner reads
                        // these lanes for usage VOLUME, so the slot carries total
                        // tool calls instead.
                        if toolCallTotal > 0 {
                            statItem("\(toolCallTotal)", label: String(localized: "tool calls", bundle: VisualizerLocalization.bundle), icon: "wrench.fill", iconColor: .secondary)
                        }
                    } else if snapshot.totalHookBlocks > 0 {
                        statItem("\(snapshot.totalHookBlocks)", label: String(localized: "blocked actions", bundle: VisualizerLocalization.bundle), icon: "shield.slash.fill", iconColor: .red)
                            .help(String(localized: "Actions a hook refused to run", bundle: VisualizerLocalization.bundle))
                    }
                    if snapshot.totalCompactions > 0 {
                        statItem("\(snapshot.totalCompactions)", label: String(localized: "context resets", bundle: VisualizerLocalization.bundle), icon: "arrow.triangle.2.circlepath", iconColor: .secondary)
                            .help(String(localized: "Times a conversation was compacted to free context", bundle: VisualizerLocalization.bundle))
                    }
                    // Both providers count spawned agents. The Codex branch used to
                    // repeat row 2's cached-input value under a second label ("cache
                    // read" — also the label the Codex naming rule forbids).
                    if snapshot.totalSubagentsSpawned > 0 {
                        statItem("\(snapshot.totalSubagentsSpawned)", label: "agents", icon: "person.fill", iconColor: .blue)
                    }
                    Spacer(minLength: 0)
                }
            }

            // Previous week deltas
            if let prevCost = snapshot.previousWeekCost,
               prevCost > 0 || (snapshot.previousWeekTokens ?? 0) > 0 || (snapshot.previousWeekActiveTime ?? 0) > 0 {
                previousWeekDeltas(prevCost: prevCost)
            }
        }
    }

    private func previousWeekDeltas(prevCost: Double) -> some View {
        // An unavailable current cost has no honest delta against last week.
        let costDelta = snapshot.knownTotalCost.map { $0 - prevCost }
        let tokenDelta = snapshot.totalTokens - (snapshot.previousWeekTokens ?? 0)
        let timeDelta = snapshot.totalActiveTime - (snapshot.previousWeekActiveTime ?? 0)
        return VStack(spacing: 2) {
            HStack(spacing: 0) {
                deltaItem(costDelta.map { formatCostDelta($0) } ?? "—", label: costLabel, tint: costDelta.map { $0 <= 0 ? Color.green : Color.red })
                    .help(CostEstimateCopy.help)
                Spacer()
                // More tokens is neither good nor bad on its own — neutral.
                deltaItem(formatTokensDelta(tokenDelta), label: "tokens", tint: nil)
                Spacer()
                deltaItem(formatTimeDelta(timeDelta), label: "active", tint: timeDelta >= 0 ? .green : .red)
            }
            HStack {
                Spacer()
                Text(String(localized: "vs last week", bundle: VisualizerLocalization.bundle))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(.top, 2)
    }

    // MARK: - Sessions Section

    /// Group sessions by project name — merge duplicates into single rows.
    /// The 13-field merge and the deterministic display order live in Core
    /// (`SessionSummaryMerging`, F-097 item 4); this view only filters.
    private func groupedSessions() -> [SessionSummary] {
        let sessions = snapshot.sessionsSortedByCost
            .filter { $0.displayName != "unknown" && ($0.tokens > 0 || $0.cost > 0 || $0.activeTime > 0) }
            .filter { provider != .claude || !$0.isSyntheticClaudeSdkTemporarySummary }

        var groups: [String: [SessionSummary]] = [:]
        for s in sessions { groups[s.displayName, default: []].append(s) }

        let merged = groups.keys.sorted().compactMap { name in
            groups[name].flatMap { SessionSummaryMerging.merged(groupNamed: name, group: $0) }
        }
        return SessionSummaryMerging.displayOrdered(merged, providerIsClaude: provider == .claude)
    }

    private var sessionsSection: some View {
        let detailed = groupedSessions()

        return collapsibleSection(
            title: provider == .claude ? "Projects by cost (\(detailed.count))" : "Projects (\(detailed.count))",
            icon: "list.number",
            isOpen: $showSessions,
            summary: nil
        ) {
            if detailed.isEmpty {
                Text(VisualizerLocalization.text(isCurrentWeek ? WeeklyCoverageNotice.emptySessionsText : "No local sessions recorded for that week"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                // Column headers
                sessionTableHeader

                // Session rows
                ForEach(detailed, id: \.id) { session in
                    VStack(alignment: .leading, spacing: 0) {
                        Button {
                            withAnimation(.snappy(duration: 0.15)) {
                                expandedSessionId = expandedSessionId == session.id ? nil : session.id
                            }
                        } label: {
                            sessionRow(session: session)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(expandedSessionId == session.id ? "Collapse \(session.displayName) details" : "Expand \(session.displayName) details")

                        // Expanded detail
                        if expandedSessionId == session.id {
                            sessionDetail(session)
                                .padding(.leading, 20)
                                .padding(.top, 4)
                                .padding(.bottom, 6)
                        }
                    }
                }
            }
        }
    }

    private var sessionTableHeader: some View {
        HStack(spacing: 4) {
            Text(String(localized: "Project", bundle: VisualizerLocalization.bundle))
                .frame(maxWidth: .infinity, alignment: .leading)
            if provider == .claude {
                Text(String(localized: "Cost/min", bundle: VisualizerLocalization.bundle))
                    .help(CostEstimateCopy.help)
                    .frame(width: Column.rate, alignment: .trailing)
                Text(String(localized: "Active", bundle: VisualizerLocalization.bundle))
                    .frame(width: Column.active, alignment: .trailing)
                Text(String(localized: "Cost", bundle: VisualizerLocalization.bundle))
                    .help(CostEstimateCopy.help)
                    .frame(width: Column.amount, alignment: .trailing)
            } else {
                Text(String(localized: "Tokens/min", bundle: VisualizerLocalization.bundle))
                    .frame(width: Column.rate, alignment: .trailing)
                Text(String(localized: "Active", bundle: VisualizerLocalization.bundle))
                    .frame(width: Column.active, alignment: .trailing)
                Text(String(localized: "Tokens", bundle: VisualizerLocalization.bundle))
                    .frame(width: Column.amount, alignment: .trailing)
            }
            Text(String(localized: "Context", bundle: VisualizerLocalization.bundle))
                .frame(width: Column.context, alignment: .trailing)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(.vertical, 2)
    }

    /// Fixed widths for the value columns so header and rows line up.
    private enum Column {
        static let rate: CGFloat = 64
        static let active: CGFloat = 56
        static let amount: CGFloat = 52
        static let context: CGFloat = 52
    }

    private func sessionRow(session: SessionSummary) -> some View {
        let activeStr = ClaudeSession.formatDuration(session.activeTime)
        let costStr = formatCostShort(session.cost)
        let ctxStr = session.contextFillPercent.map { "\($0)%" } ?? "—"
        let isExpanded = expandedSessionId == session.id
        let cpm = session.costPerMinute

        return HStack(spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .frame(width: 10)
                Text(session.displayName)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                if session.isHighContextFill {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                        .help(String(localized: "Context almost full", bundle: VisualizerLocalization.bundle))
                }
                if let cpm, cpm > 2.0 {
                    Image(systemName: "flame.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.red)
                        .help(String(localized: "Over $2/min", bundle: VisualizerLocalization.bundle))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Group {
                if provider == .claude {
                    if let cpm {
                        Text(String(format: "$%.1f", cpm))
                            .help(CostEstimateCopy.help)
                            .frame(width: Column.rate, alignment: .trailing)
                            .foregroundStyle(cpm > 2.0 ? .red : .secondary)
                    } else {
                        Text("—")
                            .frame(width: Column.rate, alignment: .trailing)
                            .foregroundStyle(.secondary)
                    }
                } else if let tpm = session.tokensPerMinute {
                    Text(formatTokensShort(Int(tpm)))
                        .frame(width: Column.rate, alignment: .trailing)
                        .foregroundStyle(.secondary)
                } else {
                    Text("—")
                        .frame(width: Column.rate, alignment: .trailing)
                        .foregroundStyle(.secondary)
                }

                Text(activeStr)
                    .frame(width: Column.active, alignment: .trailing)

                Text(provider == .claude ? costStr : formatTokensShort(session.tokens))
                    .help(provider == .claude ? CostEstimateCopy.help : "")
                    .frame(width: Column.amount, alignment: .trailing)
                    .foregroundStyle(provider == .claude ? (session.cost > 100 ? .red : session.cost > 50 ? .orange : .primary) : .primary)

                Text(ctxStr)
                    .frame(width: Column.context, alignment: .trailing)
                    .foregroundStyle(session.isHighContextFill ? .orange : .secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
        .font(.system(.caption, design: .monospaced))
        .padding(.vertical, 2)
    }

    // MARK: - Session Drill-Down

    /// "Sep 14, 3:04 – 5:10 PM"; the second date appears only when the
    /// session ran past midnight ("Sep 14, 11:50 PM – Sep 15, 1:10 AM").
    private static let detailRangeFmt: DateIntervalFormatter = {
        let fmt = DateIntervalFormatter()
        fmt.locale = .autoupdatingCurrent
        fmt.timeZone = .autoupdatingCurrent
        fmt.dateTemplate = "MMMdjmm"
        return fmt
    }()

    private static func detailStartText(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    /// Cached input as a share of ALL input. Codex's `inputTokens` already
    /// includes the cached part; Hermes' and OpenCode's are the UNCACHED input
    /// only, so dividing by them alone read thousands of percent (s127).
    private func cachedInputSharePercent(_ session: SessionSummary) -> Double? {
        switch provider {
        case .hermes, .opencode:
            return CacheMetrics.cachedInputShare(
                totalInput: (session.inputTokens ?? 0) + session.cacheRead,
                cachedInput: session.cacheRead
            ).map { $0 * 100 }
        case .claude, .codex:
            return session.cachedInputShare
        // Issue #11: what its input count includes is not known: no share.
        case .antigravity:
            return nil
        }
    }

    private func sessionDetail(_ session: SessionSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            // Timeline: started → finished
            let isLive = isCurrentWeek && liveSessionsForProvider.contains(where: { $0.id == session.id })
            HStack(spacing: 6) {
                Image(systemName: "clock")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if isLive {
                    Text(Self.detailStartText(session.startedAt))
                        .foregroundStyle(.secondary)
                    Text(String(localized: "· still running", bundle: VisualizerLocalization.bundle))
                        .foregroundStyle(.blue)
                } else if let finished = session.finishedAt {
                    Text(Self.detailRangeFmt.string(from: session.startedAt, to: max(finished, session.startedAt)))
                        .foregroundStyle(.secondary)
                } else {
                    Text(Self.detailStartText(session.startedAt))
                        .foregroundStyle(.secondary)
                    Text("· ended")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption2)
            .lineLimit(1)

            // The four numbers people read first; everything else is one click
            // away under "More details" instead of a wall of small metrics.
            detailMetricGrid {
                detailStat("turns", "\(session.turnCount)")
                detailStat("tokens", formatTokensShort(session.tokens))
                detailStat(costLabel, formatCost(session.cost))
                    .help(CostEstimateCopy.help)
                if provider == .claude, let cpt = session.costPerTurn {
                    detailStat(String(localized: "per turn", bundle: VisualizerLocalization.bundle), String(format: "$%.2f", cpt))
                        .help(CostEstimateCopy.help)
                }
            }

            let showsMore = moreDetailSessionId == session.id
            Button {
                withAnimation(.snappy(duration: 0.15)) {
                    moreDetailSessionId = showsMore ? nil : session.id
                }
            } label: {
                HStack(spacing: 3) {
                    Text(showsMore ? String(localized: "Fewer details", bundle: VisualizerLocalization.bundle) : String(localized: "More details", bundle: VisualizerLocalization.bundle))
                    Image(systemName: showsMore ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9))
                    Spacer(minLength: 0)
                }
                .font(.caption2)
                .foregroundStyle(.blue)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showsMore ? VisualizerLocalization.format("Hide more details for %@", VisualizerLocalization.argument(session.displayName)) : VisualizerLocalization.format("Show more details for %@", VisualizerLocalization.argument(session.displayName)))

            if showsMore {
                detailMetricGrid {
                    if session.hookBlocks > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "shield.slash.fill")
                                .font(.caption2)
                                .foregroundStyle(.red)
                            Text(VisualizerLocalization.format("%@ blocked actions", VisualizerLocalization.argument(session.hookBlocks)))
                                .font(.caption2)
                                .foregroundStyle(.red)
                                .lineLimit(1)
                        }
                    }
                    if session.compactions > 0 {
                        detailStat(String(localized: "context resets", bundle: VisualizerLocalization.bundle), "\(session.compactions)")
                    }
                    if let tpm = session.tokensPerMinute {
                        detailStat("tokens/min", formatTokensShort(Int(tpm)))
                    }
                    if provider == .claude, let cpm = session.costPerMinute {
                        HStack(spacing: 3) {
                            if cpm > 2.0 {
                                Image(systemName: "flame.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                                    .help(String(localized: "Over $2/min", bundle: VisualizerLocalization.bundle))
                            }
                            Text(String(format: "$%.2f", cpm))
                                .help(CostEstimateCopy.help)
                                .font(.system(.caption2, design: .monospaced))
                                .fontWeight(.medium)
                                .foregroundStyle(cpm > 2.0 ? .red : .primary)
                            Text("cost/min")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                    }
                    if let tpt = session.tokensPerTurn {
                        detailStat("tokens/turn", formatTokensShort(tpt))
                    }
                }

                detailMetricGrid {
                    if provider == .claude {
                        // "cache reuse" (a %) and the two token counts are
                        // different metrics — the percentage never shares a name
                        // with a token count.
                        detailStat(String(localized: "cache reuse", bundle: VisualizerLocalization.bundle), session.sessionCacheReadShare > 0 ? String(format: "%.0f%%", session.sessionCacheReadShare) : "—")
                        detailStat(String(localized: "cache write tokens", bundle: VisualizerLocalization.bundle), formatTokensShort(session.cacheCreation))
                        detailStat(String(localized: "cache read tokens", bundle: VisualizerLocalization.bundle), formatTokensShort(session.cacheRead))
                    } else {
                        detailStat(String(localized: "cached input share", bundle: VisualizerLocalization.bundle), cachedInputSharePercent(session).map { String(format: "%.0f%%", $0) } ?? "—")
                        detailStat(String(localized: "cached input", bundle: VisualizerLocalization.bundle), formatTokensShort(session.cacheRead))
                    }
                }
            }

            // Context fill bar
            if let pct = session.contextFillPercent {
                HStack(spacing: 6) {
                    Text(String(localized: "Context", bundle: VisualizerLocalization.bundle))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 50, alignment: .leading)
                    ReportMeterBar(fraction: Double(pct) / 100.0, fill: contextColor(pct),
                                   track: Color.gray.opacity(0.15))
                    .frame(height: 6)
                    if let used = session.peakContextUsed, let total = session.peakContextTotal {
                        Text("\(formatTokensShort(used)) of \(formatTokensShort(total))")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
            }

            // Per-model token split (Hermes: a delegating profile's children
            // carry their own models, so the week divides across them).
            if let modelTokens = session.modelTokens, !modelTokens.isEmpty {
                let sortedModels = modelTokens.sorted { $0.value > $1.value }
                let maxTokens = sortedModels.first?.value ?? 1
                VStack(alignment: .leading, spacing: 1) {
                    Text(String(localized: "Models", bundle: VisualizerLocalization.bundle))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                    ForEach(sortedModels.prefix(4), id: \.key) { model, tokens in
                        ReportShareBarRow(
                            label: ModelDisplayName.shortName(for: model),
                            help: model,
                            fraction: Double(tokens) / Double(maxTokens),
                            value: formatTokensShort(tokens),
                            fill: .purple.opacity(0.25),
                            retroFill: .purple
                        )
                    }
                }
            }

            // Top tools
            if !session.toolCounts.isEmpty {
                let sorted = session.toolCounts.sorted { $0.value > $1.value }
                let maxCount = sorted.first?.value ?? 1
                VStack(alignment: .leading, spacing: 1) {
                    Text(String(localized: "Tools", bundle: VisualizerLocalization.bundle))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                    ForEach(sorted.prefix(6), id: \.key) { tool, count in
                        ReportShareBarRow(
                            label: Self.friendlyToolName(tool),
                            help: tool,
                            fraction: Double(count) / Double(maxCount),
                            value: "\(count)",
                            fill: .blue.opacity(0.25),
                            retroFill: .blue,
                            labelWidth: 130,
                            valueWidth: 36,
                            truncation: .middle
                        )
                    }
                }
            }
        }
    }

    private func detailStat(_ label: String, _ value: String) -> some View {
        ReportDetailStat(label: label, value: value)
    }

    private func detailMetricGrid<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ReportMetricGrid(content: content)
    }

    private func contextColor(_ pct: Int) -> Color {
        // The unified severity ramp — a private 30/70/85 ramp here colored 65%
        // yellow while every other usage surface calls <60 green.
        usageSeverity(percent: Double(pct)).color
    }

    // MARK: - Cache Section

    private var cacheSection: some View {
        collapsibleSection(
            title: provider == .claude ? "Cache performance" : "Cached input",
            icon: "memorychip.fill",
            isOpen: $showCache,
            summary: provider == .claude
                ? String(format: "%.0f%% cache reuse", snapshot.cacheHitRatio)
                : formatTokensShort(snapshot.totalCacheRead)
        ) {
            VStack(alignment: .leading, spacing: 4) {
                if provider == .claude {
                    HStack(spacing: 16) {
                        cacheStatView(String(localized: "cache write tokens", bundle: VisualizerLocalization.bundle), tokens: snapshot.totalCacheCreation, color: .orange)
                        cacheStatView(String(localized: "cache read tokens", bundle: VisualizerLocalization.bundle), tokens: snapshot.totalCacheRead, color: .green)
                    }

                    // Cache-reuse bar
                    HStack(spacing: 6) {
                        Text(String(localized: "Cache reuse", bundle: VisualizerLocalization.bundle))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(width: 80, alignment: .leading)
                        ReportMeterBar(fraction: snapshot.cacheHitRatio / 100.0, fill: .green.opacity(0.5),
                                       retroFill: .green, track: Color.gray.opacity(0.15))
                        .frame(height: 6)
                        Text(String(format: "%.0f%%", snapshot.cacheHitRatio))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    cacheStatView(String(localized: "cached input", bundle: VisualizerLocalization.bundle), tokens: snapshot.totalCacheRead, color: .green)
                    let totalInput = snapshot.sessionSummaries.reduce(0) { $0 + ($1.inputTokens ?? 0) }
                    if totalInput > 0 {
                        HStack(spacing: 6) {
                            Text(String(localized: "Cached input share", bundle: VisualizerLocalization.bundle))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .frame(width: 110, alignment: .leading)
                            ReportMeterBar(fraction: Double(snapshot.totalCacheRead) / Double(totalInput), fill: .green.opacity(0.5),
                                           retroFill: .green, track: Color.gray.opacity(0.15))
                            .frame(height: 6)
                            Text(String(format: "%.0f%%", Double(snapshot.totalCacheRead) / Double(totalInput) * 100))
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    private func cacheStatView(_ label: String, tokens: Int, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color.opacity(0.5))
                .frame(width: 6, height: 6)
            Text(formatTokensShort(tokens))
                .font(.system(.caption2, design: .monospaced))
                .fontWeight(.medium)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
    }

    // MARK: - Tools Section

    private var toolsSection: some View {
        let tools = snapshot.topTools

        return collapsibleSection(
            title: VisualizerLocalization.format("Tool usage (%@ calls)", VisualizerLocalization.argument(tools.reduce(0) { $0 + $1.count })),
            icon: "wrench.fill",
            isOpen: $showTools,
            summary: nil
        ) {
            if tools.isEmpty {
                Text(String(localized: "No tool calls", bundle: VisualizerLocalization.bundle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                let visibleTools = showAllTools ? tools : Array(tools.prefix(12))
                VStack(alignment: .leading, spacing: 2) {
                    let maxCount = tools.first?.count ?? 1
                    ForEach(visibleTools, id: \.tool) { tool, count in
                        toolBar(tool: tool, count: count, maxCount: maxCount)
                    }
                    if tools.count > 12 {
                        Button {
                            withAnimation(.snappy(duration: 0.15)) {
                                showAllTools.toggle()
                            }
                        } label: {
                            Text(showAllTools ? String(localized: "Show less", bundle: VisualizerLocalization.bundle) : VisualizerLocalization.format("Show all %@ tools", VisualizerLocalization.argument(tools.count)))
                                .font(.caption2)
                                .foregroundStyle(.blue)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func toolBar(tool: String, count: Int, maxCount: Int) -> some View {
        HStack(spacing: 6) {
            Text(Self.friendlyToolName(tool))
                .font(.caption2)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 150, alignment: .leading)
                .help(tool)
            ReportMeterBar(fraction: Double(count) / Double(maxCount), fill: .blue.opacity(0.3), retroFill: .blue)
                .frame(height: 4)
            Text("\(count)")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 44, alignment: .trailing)
        }
    }

    /// "mcp__claude_ai_Gmail__search_threads" → "Gmail · search threads".
    /// Built-in tool names ("Bash", "Read") pass through unchanged.
    static func friendlyToolName(_ raw: String) -> String {
        guard raw.hasPrefix("mcp__") else { return raw }
        let parts = raw.dropFirst("mcp__".count)
            .components(separatedBy: "__")
            .map { $0.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard var server = parts.first else { return raw }
        if server.lowercased().hasPrefix("claude ai ") {
            server = String(server.dropFirst("claude ai ".count))
        }
        return ([server] + parts.dropFirst()).joined(separator: " · ")
    }

    // MARK: - Collapsible Section Helper

    private func collapsibleSection<Content: View>(
        title: String,
        icon: String,
        isOpen: Binding<Bool>,
        summary: String?,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        ReportCollapsibleSection(title: title, icon: icon, isOpen: isOpen, summary: summary, content: content)
    }

    // MARK: - Week Navigation

    private var canGoBack: Bool {
        if isCurrentWeek { return !availableWeeks.isEmpty }
        guard let currentIdx = availableWeeks.firstIndex(where: { $0.weekId == selectedWeekId }) else {
            return false
        }
        return currentIdx < availableWeeks.count - 1
    }

    private var canGoForward: Bool {
        !isCurrentWeek
    }

    private func navigateToPreviousWeek() {
        availableWeeks = WeeklySnapshot.availableArchiveWeeks(provider: provider)
        if isCurrentWeek {
            if let first = availableWeeks.first {
                loadArchive(first)
            }
        } else if let currentIdx = availableWeeks.firstIndex(where: { $0.weekId == selectedWeekId }),
                  currentIdx < availableWeeks.count - 1 {
            loadArchive(availableWeeks[currentIdx + 1])
        }
    }

    private func navigateToNextWeek() {
        guard !isCurrentWeek else { return }
        if let currentIdx = availableWeeks.firstIndex(where: { $0.weekId == selectedWeekId }) {
            if currentIdx == 0 {
                selectedWeekId = nil
                cachedSnapshot = WeeklySnapshot.fromLive(scanner: scanner, provider: provider)
            } else {
                loadArchive(availableWeeks[currentIdx - 1])
            }
        } else {
            selectedWeekId = nil
            cachedSnapshot = WeeklySnapshot.fromLive(scanner: scanner, provider: provider)
        }
    }

    private func loadArchive(_ week: (weekId: String, url: URL)) {
        Task {
            guard let loaded = await WeeklyArchiveLoader.load(from: week.url, provider: provider) else { return }
            expandedSessionId = nil
            selectedWeekId = week.weekId
            cachedSnapshot = loaded
        }
    }

    // MARK: - Date Formatting

    /// "Sep 14 – 20, 2026", "Sep 28 – Oct 4, 2026", "Dec 29, 2025 – Jan 4, 2026".
    private var weekDateRange: String {
        let calendar = Calendar.current
        let start = snapshot.weekStart
        let end = snapshot.weekEnd
        let startYear = calendar.component(.year, from: start)
        let endYear = calendar.component(.year, from: end)
        if startYear != endYear {
            let startText = start.formatted(.dateTime.month(.abbreviated).day().year())
            let endText = end.formatted(.dateTime.month(.abbreviated).day().year())
            return "\(startText) – \(endText)"
        }
        let startText = start.formatted(.dateTime.month(.abbreviated).day())
        let endText = calendar.component(.month, from: start) == calendar.component(.month, from: end)
            ? end.formatted(.dateTime.day())
            : end.formatted(.dateTime.month(.abbreviated).day())
        return "\(startText) – \(endText), \(startYear)"
    }

    // MARK: - Formatting Helpers

    // The stat, delta, detail-stat, metric-grid, share-bar and collapsible
    // section pieces live in `ReportComponents.swift` (s127) so the Usage
    // reports section renders the same components.
    private func statItem(_ value: String, label: String, color: Color = .primary, icon: String? = nil, iconColor: Color = .secondary) -> some View {
        ReportStatItem(value: value, label: label, color: color, icon: icon, iconColor: iconColor)
    }

    /// `tint` colors the change: lower cost is green, higher red; more active
    /// time is green; a token change is neutral (more tokens is not good or bad
    /// on its own). The +/− sign already lives in `value`.
    private func deltaItem(_ value: String, label: String, tint: Color?) -> some View {
        ReportDeltaItem(value: value, label: label, tint: tint)
    }

    private func formatTokensShort(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.0fK", Double(count) / 1_000) }
        return "\(count)"
    }

    private func formatCost(_ cost: Double) -> String {
        if cost >= 1.0 { return String(format: "$%.0f", cost) }
        return String(format: "$%.2f", cost)
    }

    private func formatCostShort(_ cost: Double) -> String {
        if cost >= 100 { return String(format: "$%.0f", cost) }
        if cost >= 1 { return String(format: "$%.1f", cost) }
        return String(format: "$%.2f", cost)
    }

    /// Every delta carries an explicit sign ahead of the magnitude — "+$5",
    /// "−$5" (a true minus), never "$-5", and a drop never loses its sign.
    private static func signPrefix(_ isNegative: Bool) -> String {
        isNegative ? "\u{2212}" : "+"
    }

    private func formatCostDelta(_ delta: Double) -> String {
        let magnitude = abs(delta)
        let sign = Self.signPrefix(delta < 0)
        if magnitude >= 1 { return "\(sign)\(String(format: "$%.0f", magnitude))" }
        return "\(sign)\(String(format: "$%.2f", magnitude))"
    }

    private func formatTokensDelta(_ delta: Int) -> String {
        let magnitude = abs(delta)
        let sign = Self.signPrefix(delta < 0)
        if magnitude >= 1_000_000 { return "\(sign)\(String(format: "%.1fM", Double(magnitude) / 1_000_000))" }
        if magnitude >= 1_000 { return "\(sign)\(String(format: "%.0fK", Double(magnitude) / 1_000))" }
        return "\(sign)\(magnitude)"
    }

    private func formatTimeDelta(_ delta: TimeInterval) -> String {
        "\(Self.signPrefix(delta < 0))\(ClaudeSession.formatDuration(abs(delta)))"
    }
}

/// Scope, not an inferred machine-wide zero: peer facts belong to Usage reports,
/// never this local weekly accumulator or its archives.
struct WeeklyCoverageNotice: View {
    static var scopeTitle: String { "This Mac only" }
    static var emptySessionsText: String { "No local sessions recorded for this week" }
    static var coverageText: String { "Recorded local usage only. Collection coverage and other machines' totals are unknown here. For usage across linked machines, open Usage reports." }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(VisualizerLocalization.text(Self.scopeTitle))
                .themedText(.heading, standard: .caption.weight(.semibold))
            Text(VisualizerLocalization.text(Self.coverageText))
                .font(.caption2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
