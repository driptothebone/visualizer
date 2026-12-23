import SwiftUI
import TicToolsTheme
import AppKit
import ClaudeVisualizerCore

/// Full-featured resizable window with provider-grouped details.
struct DetailWindowView: View {
    let scanner: SessionScanner
    let navigation: NavigationState
    let services: ExternalServicesController
    let peer: PeerStateClient
    /// #94: the machines read besides `peer`. Their rows join each tool's
    /// rows under their own machine tags; account-level readings (limits,
    /// balances) stay `peer`'s.
    let peers: PeerConnections
    /// The app-owned live usage-report lane. Owned by `ClaudeVisualizerApp` at
    /// the same lifetime as the scanner and injected here — this view never
    /// constructs its own, so state survives window reopen and reload.
    let usageReports: UsageReportCoordinator
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var showClaudeWeeklyStats = false
    @State private var showCodexWeeklyStats = false
    @State private var showOpenCodeWeeklyStats = false
    @State private var showBlobWorldSection = false
    @State private var showFullBlobWorld = false
    /// Hide sleeping/idle blobs in Blob World (s111 owner toggle). Persisted
    /// and shared with the full-field page via the same defaults key.
    @AppStorage(BlobWorldRuntimePolicy.awakeOnlyDefaultsKey) private var blobWorldAwakeOnly = BlobWorldRuntimePolicy.awakeOnlyByDefault
    /// Round 2 (#24/#25): "Hide names" beside Hide idle, and the detachable
    /// window — while it is open this row shows a note, not a second scene.
    @AppStorage(BlobWorldRuntimePolicy.hideNamesDefaultsKey) private var blobWorldHideNames = BlobWorldRuntimePolicy.hideNamesByDefault
    @State private var blobWorldWindow = BlobWorldWindowState.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    // Fresh-open posture (owner-directed, s112): the dashboard opens as a quota
    // cockpit — Claude and Codex sections open on their rate-limit bars, the
    // per-branch session rows collapsed, Hermes and Blob World collapsed. All
    // of this is per-window @State, NOT persisted: "open the dashboard" should
    // land on the same calm view every time, and one click expands any of it.
    /// #72: the overview is a collapsible section like every other, open on
    /// every dashboard open.
    @State private var showOverviewSection = true
    @State private var showClaudeSection = true
    @State private var showCodexSection = true
    @State private var showConnectorSection = true
    /// s131 (owner): DeepSeek / OpenRouter / Nous under one String(localized: "API balances", bundle: VisualizerLocalization.bundle)
    /// disclosure, apart from the coding plans' bars. Closed on every open —
    /// its header still carries the amounts.
    @State private var showAPIBalances = false
    @State private var showHermesSection = false
    @State private var showClaudeSessionRows = false
    @State private var showCodexSessionRows = false
    @State private var showHermesSessionRows = false
    @State private var showOpenCodeSection = false
    @State private var showOpenCodeSessionRows = false
    /// #11: the Antigravity section, collapsed on every open like OpenCode's.
    @State private var showAntigravitySection = false
    @State private var showAntigravitySessionRows = false
    @State private var isShowingWeeklyDetail = false
    @State private var showSettings = false
    /// Compact mode's risk-chip alert list.
    @State private var showCompactAlerts = false
    @State private var showCompactTasks = false
    @State private var showCompactAgents = false
    @State private var weeklyProvider: SessionProvider = .claude
    /// Plan 8: the local usage reports section. Dense accounting lives in this
    /// full window — the menu-bar popover deliberately stays unchanged.
    @State private var showUsageReportsSection = false
    /// Round 2 (owner): Analytics is a collapsible row like every other
    /// section, collapsed on every open, directly before Usage reports. The
    /// model outlives a collapse, so the choices and the summary stay.
    @State private var showAnalyticsSection = false
    @State private var usageAnalytics = UsageAnalyticsModel()
    @State private var chartSessions: UsageChartSessions?
    @State private var usageReportGrain: UsageReportGrain = .week
    @State private var usageReportPeriodKey = ""
    @State private var usageBillingScope: UsageBillingScope = .both
    /// #211: chosen dates or all time instead of a calendar period.
    @State private var usageReportSpan: UsageReportSpan?
    @State private var usageExplorer = UsageExplorerModel()
    /// The one live root resolver. Constructing it only builds URLs; it reads and
    /// writes nothing until a report is explicitly built or sealed.
    @State private var usageReportService = UsageReportExportService()
    @AppStorage("dashboardCompactMode") private var isCompactMode = false
    /// Settings › Appearance › Overview (#180): its own key, so the density
    /// toggle below never changes it. Read only by `overviewSection`.
    @AppStorage(DashboardOverviewStyle.defaultsKey) private var overviewStyle: DashboardOverviewStyle = .defaultStyle
    @AppStorage(DashboardLayout.defaultsKey) private var dashboardLayout: DashboardLayout = .byProvider
    /// The provider entries of the saved section order (Settings › Appearance ›
    /// Sections, #72): the limits block and its summary list accounts in it.
    private var providerOrder: ProviderOrder { prefs.sectionOrder.providerOrder }
    /// The window's skin (Standard / Retro CRT). A skin only: every layout and
    /// density renders the same rows in both.
    @AppStorage(VisualTheme.defaultsKey) private var visualTheme: VisualTheme = .defaultTheme
    /// The limits-first layout's one "Limits" block. Open on every dashboard
    /// open, like the per-provider sections: the dashboard lands on the quota
    /// cockpit, with session groups collapsed below.
    @State private var showLimitsBlock = true
    @State private var deepSeek = DeepSeekBalanceCoordinator.shared
    @State private var openRouter = OpenRouterAccountCoordinator.shared
    @State private var nous = NousPortalAccountCoordinator.shared
    /// Display preferences (which rate-limit rows show, provider visibility).
    /// Session-row collapse is deliberately NOT in here — it is per-window-open
    /// transient state above, so every dashboard open starts collapsed.
    @Bindable private var prefs = DisplayPreferences.shared

    var body: some View {
        Group {
            if showFullBlobWorld {
                BlobWorldPageView(services: services) {
                    showFullBlobWorld = false
                }
            } else if isShowingWeeklyDetail {
                WeeklyDetailView(scanner: scanner, provider: weeklyProvider, isShowing: $isShowingWeeklyDetail)
            } else {
                dashboardContent
            }
        }
        // The suite skin (Settings › Appearance): Retro CRT by
        // default, with the refresh sweep when its switch is on. Blob World's
        // web views draw their own CRT and carve themselves out of the glass.
        // #194: the sweep's own key-window check is not proof of being seen
        // (a key window can be fully covered), so the energy saver's pause
        // gates its admission too; Standard draws no glass either way.
        .themeRoot(brand: .visualizer, allowsSweep: EnergySaverRules.admitsSweep(pausesDisplay: EnergySaver.shared.pausesDisplay))
        .background(VisualizerWindowChrome(theme: visualTheme))
        // One live Blob World at a time (#25): detaching leaves the full page.
        .onChange(of: blobWorldWindow.isDetached) { _, detached in
            if detached { showFullBlobWorld = false }
        }
        // The popover's gear (suite rule): the window opens on Settings, or
        // switches to it from any page when it is already open.
        .onAppear { showRequestedSettings() }
        .onChange(of: navigation.settingsRequested) { _, requested in
            if requested { showRequestedSettings() }
        }
    }

    private func showRequestedSettings() {
        guard navigation.takeSettingsRequest() else { return }
        showFullBlobWorld = false
        isShowingWeeklyDetail = false
        showSettings = true
    }

    private var dashboardContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header

                if showSettings {
                    Divider()
                    SettingsDirectoryView(scanner: scanner, services: services, peer: peer, peers: peers)
                } else {
                    Divider()

                    // #72: every section — the overview included — in the
                    // saved order, each kept or dropped by its Show / Auto /
                    // Hide. Each visibility verdict is read once per render;
                    // a divider sits only between two visible blocks.
                    let limitsOnTop = dashboardLayout == .limitsFirst
                    let blocks = DashboardSectionOrder.blocks(
                        for: prefs.sectionOrder.items.filter(isSectionVisible),
                        limitsOnTop: limitsOnTop
                    )
                    ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                        if index > 0 {
                            // Adjacent tool groups of Limits on top sit
                            // together under an inset divider, as before.
                            if limitsOnTop && block.isToolGroup && blocks[index - 1].isToolGroup {
                                Divider().padding(.horizontal, 16)
                            } else {
                                Divider()
                            }
                        }
                        dashboardBlock(block)
                    }
                }

                Spacer(minLength: 8)
            }
        }
        .scrollIndicators(.never)
        .frame(width: 520)
        .frame(minHeight: 400)
        .background(FixedWidthWindowAccessor(width: 520))
        // #127: the peer rows' elapsed labels tick inside `PeerRowClock`, one
        // row at a time. A once-a-second `@State` tick here re-evaluated this
        // whole dashboard body every second while any peer was enabled.
    }

    // MARK: Sections

    /// Show / Auto / Hide for one section (#72). The tools keep their own
    /// evidence rules; Other plans follows its readings and balances, Blob
    /// World its on/off switch, and the rest have no idle state (Auto = Show).
    private func isSectionVisible(_ section: DashboardSection) -> Bool {
        let mode = prefs.visibility(for: section)
        switch section {
        case .claude: return shouldShowClaudeProvider
        case .codex: return shouldShowCodexProvider
        case .hermes: return shouldShowHermesProvider
        case .opencode: return shouldShowOpenCodeProvider
        case .antigravity: return shouldShowAntigravityProvider
        case .otherPlans:
            return DashboardSectionVisibilityRules.isVisible(mode, hasContent: showsConnectorLimits)
        case .blobWorld:
            return DashboardSectionVisibilityRules.isVisible(mode, hasContent: services.blobWorldEnabled)
        case .overview, .analytics, .usageReports:
            return DashboardSectionVisibilityRules.isVisible(mode, hasContent: true)
        }
    }

    /// One block of the dashboard. By provider, each provider section holds
    /// its limits and sessions; Limits on top draws the accounts as ONE
    /// limits block and the tools as groups of week usage and sessions.
    /// Both are built from the same pieces, so the two layouts show
    /// identical rows.
    @ViewBuilder
    private func dashboardBlock(_ block: DashboardBlock) -> some View {
        let limitsOnTop = dashboardLayout == .limitsFirst
        switch block {
        case .limits:
            limitsBlock(
                showClaude: isSectionVisible(.claude),
                showCodex: isSectionVisible(.codex),
                showConnectors: isSectionVisible(.otherPlans)
            )
            .hudBrackets()
        case .section(let section):
            switch section {
            case .overview: overviewSection.hudBrackets()
            case .claude:
                if limitsOnTop { claudeToolGroup(usageTitle: Self.toolUsageTitle) } else { claudeSection.hudBrackets() }
            case .codex:
                if limitsOnTop { codexToolGroup(usageTitle: Self.toolUsageTitle) } else { codexSection.hudBrackets() }
            case .otherPlans: connectorLimitsSection.hudBrackets()
            case .hermes:
                if limitsOnTop { hermesToolGroup(usageTitle: Self.toolUsageTitle) } else { hermesSection.hudBrackets() }
            case .opencode:
                if limitsOnTop { opencodeToolGroup(usageTitle: Self.toolUsageTitle) } else { opencodeSection.hudBrackets() }
            case .antigravity:
                if limitsOnTop { antigravityToolGroup } else { antigravitySection.hudBrackets() }
            case .blobWorld: blobWorldSection.hudBrackets()
            case .analytics: analyticsSection.hudBrackets()
            case .usageReports: usageReportsSection.hudBrackets()
            }
        }
    }

    /// The overview (tasks, agents, alerts, recent events) under a header like
    /// every other section; compact mode keeps its one-line chips inside.
    /// Settings › Appearance › Overview (#180) only picks the large panel:
    /// compact + Always large keeps the task/agent chips and popovers (they
    /// follow the density toggle), draws the panel, and hides just the
    /// alert/risk chip and the compact events the panel already shows.
    private var overviewSection: some View {
        let activity = DashboardOverviewActivity(local: scanner.allSessions,
            // #139: identities from the configured addresses, never the path
            // in use, so a LAN/Tailscale switch keeps every row's identity.
            visiblePeerSessions: peer.visibleSessions, peerIdentity: peer.machineIdentity, peerLabel: peer.displayLabel,
            additionalPeers: peers.additional.map { connection in
                DashboardOverviewActivity.PeerMachine(identity: connection.id + "@" + connection.client.machineIdentity,
                    label: connection.client.displayLabel, sessions: connection.client.visibleSessions)
            })
        let layout = DashboardOverviewRules.layout(style: overviewStyle, isCompactMode: isCompactMode)
        return VStack(alignment: .leading, spacing: 0) {
            SessionDisplayClock(deadlines: dashboardAlertDeadlines(for: scanner)) { now in
                let summary = activity.summary(alertCount: dashboardAlerts(for: scanner, now: now).count)
                providerHeaderRow(
                    title: String(localized: "Overview", bundle: VisualizerLocalization.bundle),
                    isExpanded: $showOverviewSection,
                    summary: summary,
                    accessibilityNoun: "section"
                )
                .padding(.horizontal, 16)
            }

            if showOverviewSection {
                if layout.showsCompactChips {
                    compactOverviewRow(activity: activity, showsAlertChip: layout.showsCompactAlertChip)
                }
                if layout.showsCompactRecentEvents {
                    compactRecentEventsRow
                }
                if layout.showsLargePanel {
                    DashboardOverviewView(scanner: scanner, activity: activity)
                }
            }
        }
    }

    // MARK: Limits-first layout

    /// Tool groups title weekly usage distinctly from the Weekly limit bar.
    private static let toolUsageTitle = String(localized: "This week's usage", bundle: VisualizerLocalization.bundle)

    private func limitsBlock(showClaude: Bool, showCodex: Bool, showConnectors: Bool) -> some View {
        let now = Date()
        let observations = showConnectors ? connectorObservations(now: now) : []
        return VStack(alignment: .leading, spacing: 0) {
            providerHeaderRow(
                title: String(localized: "Limits & balances", bundle: VisualizerLocalization.bundle),
                isExpanded: $showLimitsBlock,
                summary: limitsBlockSummary(showClaude: showClaude, showCodex: showCodex, connectors: observations, now: now),
                accessibilityNoun: "limits"
            )
            .padding(.horizontal, 16)

            if showLimitsBlock {
                // Accounts in the saved provider order (tools without limits
                // never appear here).
                ForEach(providerOrder.items) { item in
                    switch item {
                    case .claude:
                        if showClaude {
                            limitGroupLabel("Claude", peerRateLimits: scanner.sharedClaudePeerRateLimits)
                            claudeLimitContent
                        }
                    case .codex:
                        if showCodex {
                            limitGroupLabel("Codex", provider: .codex, rateLimits: scanner.sharedCodexRateLimits,
                                            peerRateLimits: scanner.sharedCodexPeerRateLimits,
                                            peerAccountShown: scanner.displaysPeerOnlyCodexAccount)
                            codexLimitContent
                        }
                    case .otherPlans:
                        if showConnectors && observations.isEmpty && otherPlanHistory.isEmpty && !showsAnyAPIBalance && !hasNousUsageWindows {
                            limitGroupLabel(String(localized: "Other plans", bundle: VisualizerLocalization.bundle))
                            emptyProviderState(Self.noOtherPlansText)
                        }
                        // GLM and Kimi rows carry their own name.
                        if showConnectors {
                            connectorLimitRows(observations, now: now)
                        }
                        if showsAnyAPIBalance {
                            let claudeAbove = showClaude && providerOrder.rank(of: .claude) < providerOrder.rank(of: .otherPlans)
                            let codexAbove = showCodex && providerOrder.rank(of: .codex) < providerOrder.rank(of: .otherPlans)
                            if claudeAbove || codexAbove || !observations.isEmpty { subscriptionAPIDivider }
                            apiBalancesGroup
                        }
                    case .hermes, .opencode, .antigravity:
                        EmptyView()
                    }
                }
            }
        }
        .padding(.bottom, 4)
    }

    /// Collapsed, the block still says where each account stands: the weekly
    /// percentage per provider that has a usable reading.
    private func limitsBlockSummary(
        showClaude: Bool,
        showCodex: Bool,
        connectors: [SubscriptionCapacityObservation],
        now: Date
    ) -> String {
        var parts: [String] = []
        for item in providerOrder.items {
            switch item {
            case .claude:
                if showClaude, let percent = RateLimitDisplayValue(window: scanner.sharedRateLimits?.sevenDay, now: now).percentage {
                    parts.append("Claude \(percent)%")
                }
            case .codex:
                if showCodex, let percent = RateLimitDisplayValue(window: scanner.sharedCodexRateLimits?.sevenDay, now: now).percentage {
                    parts.append("Codex \(percent)%")
                }
            case .otherPlans:
                for observation in connectors where connectorDisplay(observation, now: now) == .bars {
                    if let window = observation.windows.max(by: { ($0.durationMinutes ?? 0) < ($1.durationMinutes ?? 0) }) {
                        parts.append("\(observation.providerID.connectorDisplayName) \(window.usedPercent)%")
                    }
                }
            case .hermes, .opencode, .antigravity:
                break
            }
        }
        // Plan percentages only (owner, s131): the API balances have their
        // own header inside the block, and a long line of dollar amounts here
        // cut off the plans.
        return parts.joined(separator: " \u{00B7} ")
    }

    /// An account's name inside the limits block — the same weight as the
    /// GLM/Kimi/DeepSeek names, so every account reads as a sibling.
    private func limitGroupLabel(_ title: String, provider: SessionProvider = .claude, rateLimits: RateLimits? = nil,
                                 peerRateLimits: RateLimits? = nil, peerAccountShown: Bool = false) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(.primary)
                .lineLimit(1)
            if peerAccountShown {
                PeerTag(label: scanner.codexQuotaAccountLabel, accessibilityText: scanner.codexQuotaAccountLabel)
            } else {
                QuotaPeerTag(label: provider == .claude ? scanner.claudeQuotaAccountLabel : scanner.codexQuotaAccountLabel, rateLimits: rateLimits ?? scanner.sharedRateLimits,
                             peerRateLimits: peerRateLimits, provider: provider, quotaClock: scanner.quotaClockTick)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func claudeToolGroup(usageTitle: String) -> some View {
        toolGroup(
            title: "Claude Code",
            isExpanded: $showClaudeSessionRows,
            summary: providerSummaryText(local: scanner.sessions, remote: peerClaudeSessions),
            isEmpty: scanner.sessions.isEmpty && peerClaudeSessions.isEmpty,
            emptyText: String(localized: "No Claude Code sessions", bundle: VisualizerLocalization.bundle)
        ) {
            claudeWeeklyContent(title: usageTitle)
        } rows: {
            providerSessionRows(scanner.sessions, remote: peerClaudeSessions)
        }
    }

    private func codexToolGroup(usageTitle: String) -> some View {
        toolGroup(
            title: "Codex CLI",
            isExpanded: $showCodexSessionRows,
            summary: codexSummaryText,
            isEmpty: scanner.codexSessions.isEmpty && peerCodexSessions.isEmpty,
            emptyText: String(localized: "No Codex CLI sessions", bundle: VisualizerLocalization.bundle)
        ) {
            codexWeeklyContent(title: usageTitle)
        } rows: {
            providerSessionRows(scanner.codexSessions, remote: peerCodexSessions)
        }
    }

    private func hermesToolGroup(usageTitle: String) -> some View {
        let roster = hermesRoster
        return toolGroup(
            title: "Hermes",
            isExpanded: $showHermesSessionRows,
            summary: providerSummaryText(local: roster.summaryLocal, remote: roster.summaryRemote),
            isEmpty: roster.total == 0,
            emptyText: String(localized: "No Hermes sessions", bundle: VisualizerLocalization.bundle)
        ) {
        } rows: {
            hermesSessionRows(roster)
        }
    }

    private func opencodeToolGroup(usageTitle: String) -> some View {
        toolGroup(
            title: "OpenCode",
            isExpanded: $showOpenCodeSessionRows,
            summary: providerSummaryText(local: scanner.opencodeSessions, remote: peerOpenCodeSessions),
            isEmpty: scanner.opencodeSessions.isEmpty && peerOpenCodeSessions.isEmpty,
            emptyText: String(localized: "No OpenCode sessions", bundle: VisualizerLocalization.bundle)
        ) {
            opencodeWeeklyContent(title: usageTitle)
        } rows: {
            providerSessionRows(scanner.opencodeSessions, remote: peerOpenCodeSessions)
        }
    }

    /// #11: Antigravity's tool group. No week block (the Mac has no
    /// Antigravity week lane) and no limits (no source reports Google's). The
    /// rows are another machine's T3 Antigravity rows; this Mac has no live
    /// Antigravity reader, so there are no local rows yet.
    private var antigravityToolGroup: some View {
        let remote = peerAntigravitySessions
        return toolGroup(
            title: "Antigravity",
            isExpanded: $showAntigravitySessionRows,
            summary: providerSummaryText(local: [], remote: remote),
            isEmpty: remote.isEmpty,
            emptyText: String(localized: "No Antigravity sessions", bundle: VisualizerLocalization.bundle)
        ) {
        } rows: {
            providerSessionRows([], remote: remote)
        }
    }

    private func toolGroup<Usage: View, Rows: View>(
        title: String,
        isExpanded: Binding<Bool>,
        summary: String,
        isEmpty: Bool,
        emptyText: String,
        @ViewBuilder usage: () -> Usage,
        @ViewBuilder rows: () -> Rows
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            providerHeaderRow(title: title, isExpanded: isExpanded, summary: summary)
                .padding(.horizontal, 16)
            if isExpanded.wrappedValue {
                usage()
                if isEmpty {
                    emptyProviderState(emptyText)
                } else {
                    rows()
                }
            }
        }
        .hudBrackets()
    }

    private var shouldShowClaudeProvider: Bool {
        let limits = scanner.sharedRateLimits
        let hasFreshLimit = [limits?.fiveHour, limits?.sevenDay, limits?.fableWeekly]
            .compactMap { $0 }
            .contains { RateLimitDisplayValue(window: $0, now: Date()).percentage != nil }
        return ActivitySourceVisibilityRules.isVisible(
            source: .claude,
            mode: prefs.claudeProviderVisibility,
            evidence: ActivitySourceEvidence(
                hasLiveActivity: scanner.sessions.contains(where: \.isAlive),
                hasFreshLimit: hasFreshLimit,
                // Any session (retained or idle), any limit reading at all, or
                // usage recorded this week or last keeps the header in Auto.
                hasFootprint: !scanner.sessions.isEmpty
                    || !peerClaudeSessions.isEmpty
                    || Self.hasAnyWindow(limits)
                    || !quotaHistoryRows(provider: "claude").isEmpty
                    || scanner.weeklyTokens > 0
                    || scanner.weeklyAccumulator.previousWeekTokens > 0
            )
        )
    }

    private var shouldShowCodexProvider: Bool {
        let limits = scanner.sharedCodexRateLimits
        let hasFreshLimit = [limits?.fiveHour, limits?.sevenDay]
            .compactMap { $0 }
            .contains { RateLimitDisplayValue(window: $0, now: Date()).percentage != nil }
        return ActivitySourceVisibilityRules.isVisible(
            source: .codex,
            mode: prefs.codexProviderVisibility,
            evidence: ActivitySourceEvidence(
                hasLiveActivity: scanner.codexSessions.contains(where: \.isAlive),
                hasFreshLimit: hasFreshLimit,
                hasFootprint: !scanner.codexSessions.isEmpty
                    || !peerCodexSessions.isEmpty
                    || Self.hasAnyWindow(limits)
                    || !quotaHistoryRows(provider: "codex").isEmpty
                    || scanner.hermesUsesCodex
                    || scanner.codexWeeklyTokens > 0
                    || scanner.codexWeeklyAccumulator.previousWeekTokens > 0
            )
        )
    }

    private var shouldShowHermesProvider: Bool {
        ActivitySourceVisibilityRules.isVisible(
            source: .hermes,
            mode: prefs.hermesProviderVisibility,
            evidence: ActivitySourceEvidence(
                hasEngagedProfile: scanner.hermesSessions.contains(where: \.isEngagedHermesProfile)
                    || peerHermesSessions.contains(where: PeerRules.isEngagedHermesProfile),
                // Discovered profiles (local or on the other Mac) are a footprint
                // even when every one of them is idle.
                hasFootprint: !scanner.hermesSessions.isEmpty
                    || !peerHermesSessions.isEmpty
                    || scanner.hermesWeeklyTokens > 0
                    || scanner.hermesWeeklyAccumulator.previousWeekTokens > 0
            )
        )
    }

    private var shouldShowOpenCodeProvider: Bool {
        ActivitySourceVisibilityRules.isVisible(
            source: .opencode,
            mode: prefs.openCodeProviderVisibility,
            evidence: ActivitySourceEvidence(
                hasLiveActivity: !scanner.opencodeSessions.isEmpty || !peerOpenCodeSessions.isEmpty,
                hasFootprint: scanner.opencodeWeeklyTokens > 0
                    || scanner.opencodeWeeklyAccumulator.previousWeekTokens > 0
            )
        )
    }

    /// #11: Auto shows the section while any Antigravity row is listed
    /// (working, waiting, finished or idle), the same rule as OpenCode's.
    private var shouldShowAntigravityProvider: Bool {
        ActivitySourceVisibilityRules.isVisible(
            source: .antigravity,
            mode: prefs.antigravityProviderVisibility,
            evidence: ActivitySourceEvidence(hasLiveActivity: !peerAntigravitySessions.isEmpty)
        )
    }

    /// True when the provider has reported ANY window, fresh or stale.
    private static func hasAnyWindow(_ limits: RateLimits?) -> Bool {
        guard let limits else { return false }
        return limits.fiveHour != nil || limits.sevenDay != nil || limits.fableWeekly != nil
    }

    private var header: some View {
        HStack {
            ThemedBrandHeader(brand: .visualizer) { AppGlyph() }
            Spacer()
            Text(globalSessionSummaryText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            // A density toggle, not a filter: the glyph shows what a click does
            // (expand rows back out, or compress them). Neutral tint — green is
            // the operational "free" color and must not decorate a mode switch.
            Button {
                withAnimation(.snappy(duration: 0.15)) { isCompactMode.toggle() }
            } label: {
                Image(systemName: isCompactMode ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isCompactMode ? String(localized: "Show detailed dashboard rows", bundle: VisualizerLocalization.bundle) : String(localized: "Show compact dashboard rows", bundle: VisualizerLocalization.bundle))
            .accessibilityLabel(isCompactMode ? String(localized: "Switch to detailed dashboard", bundle: VisualizerLocalization.bundle) : String(localized: "Switch to compact dashboard", bundle: VisualizerLocalization.bundle))
            // Always-present web-dashboard opener (s127, owner ask).
            WebDashboardButton(services: services)
            // Owner 2026-10-09: inside the desktop dashboard the gear stays a bare
            // icon like its neighbours (compact, web dashboard); the boxed suite
            // gear is for the menu-bar panels only.
            Button {
                withAnimation(.snappy(duration: 0.15)) { showSettings.toggle() }
            } label: {
                Image(systemName: showSettings ? "gearshape.fill" : "gearshape")
                    .font(.subheadline)
                    .foregroundStyle(showSettings ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Settings", bundle: VisualizerLocalization.bundle))
            .accessibilityLabel(showSettings ? String(localized: "Hide settings", bundle: VisualizerLocalization.bundle) : String(localized: "Settings", bundle: VisualizerLocalization.bundle))
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }


    private var blobWorldSection: some View {
        return VStack(alignment: .leading, spacing: 0) {
            providerHeaderRow(
                title: "Blob World",
                isExpanded: $showBlobWorldSection,
                summary: blobWorldSummaryText,
                accessibilityNoun: "section"
            )
            .padding(.horizontal, 16)

            if showBlobWorldSection && blobWorldWindow.isDetached {
                BlobWorldDetachedPlaceholder(
                    onShowWindow: { openWindow(id: BlobWorldRuntimePolicy.windowID) },
                    onReattach: { dismissWindow(id: BlobWorldRuntimePolicy.windowID) }
                )
            } else if showBlobWorldSection {
                HStack {
                    Spacer()
                    BlobWorldDisplayToggles(
                        awakeOnly: $blobWorldAwakeOnly,
                        hideNames: $blobWorldHideNames,
                        font: .caption
                    )
                    Button {
                        openWindow(id: BlobWorldRuntimePolicy.windowID)
                    } label: {
                        Label(String(localized: "Own window", bundle: VisualizerLocalization.bundle), systemImage: "macwindow.badge.plus")
                            .font(.caption)
                    }
                    .buttonStyle(.themed)
                    .help(String(localized: "Open Blob World in its own resizable window", bundle: VisualizerLocalization.bundle))
                    .accessibilityLabel(String(localized: "Open Blob World in its own window", bundle: VisualizerLocalization.bundle))
                    Button {
                        showFullBlobWorld = true
                    } label: {
                        Label(String(localized: "Open larger", bundle: VisualizerLocalization.bundle), systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.caption)
                    }
                    .buttonStyle(.themed)
                    .accessibilityLabel(String(localized: "Open Blob World full-size view", bundle: VisualizerLocalization.bundle))
                }
                .controlSize(.small)
                .padding(.horizontal, 16)
                .padding(.bottom, 6)

                blobWorldContent
                    .frame(height: 420)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.secondary.opacity(0.16), lineWidth: 1)
                    )
                    // The Retro skin's scanline glass never covers the web view:
                    // Blob World paints its own CRT.
                    .crtGlassExclusion()
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder
    private var blobWorldContent: some View {
        if services.blobWorldReachable {
            BlobWorldView(compact: true, awakeOnly: blobWorldAwakeOnly, hideNames: blobWorldHideNames)
        } else {
            blobWorldOfflinePlaceholder
        }
    }

    private var blobWorldOfflinePlaceholder: some View {
        // The kit's empty state. Shown (Show) while switched off: say it is
        // off, not broken.
        ThemedEmptyState(services.blobWorldEnabled ? String(localized: "Blob World isn't running.", bundle: VisualizerLocalization.bundle) : String(localized: "Blob World is off.", bundle: VisualizerLocalization.bundle),
                         message: services.blobWorldEnabled ? String(localized: "Restart it in Settings.", bundle: VisualizerLocalization.bundle) : String(localized: "Turn it on in Settings › Connections.", bundle: VisualizerLocalization.bundle),
                         systemImage: "circle.hexagongrid")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The technical reason (port, listener error) stays reachable on hover
        // without printing a loopback address at the owner.
        .help(services.blobWorldFailure ?? String(localized: "Blob World isn't running.", bundle: VisualizerLocalization.bundle))
        // Adaptive background: the hardcoded near-black starfield color put
        // .secondary/.tertiary text (dark gray in light mode) on a dark ground
        // — the full-page placeholder in BlobWorldView already does this.
        // Retro: the kit's raised panel, not a grey system slab.
        .background(visualTheme.isRetro ? CRTPalette.panel : Color(nsColor: .windowBackgroundColor))
    }

    /// Round 2 — the usage history chart (the web dashboard's, native), from
    /// the same `usage-history.json` the web chart reads. The header's summary
    /// is the selected range's total; the refresh loop runs while the window
    /// is open, collapsed or not, like the web page's poll.
    private var analyticsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            providerHeaderRow(
                title: String(localized: "Analytics", bundle: VisualizerLocalization.bundle),
                isExpanded: $showAnalyticsSection,
                summary: usageAnalytics.summary,
                accessibilityNoun: String(localized: "usage chart", bundle: VisualizerLocalization.bundle)
            )
            .padding(.horizontal, 16)

            if showAnalyticsSection {
                UsageAnalyticsView(model: usageAnalytics) { request in
                    chartSessions = UsageChartSessions(request: request)
                }
                .padding(.bottom, 12)
            }
        }
        .sheet(item: $chartSessions) { selection in
            UsageChartSessionSheet(request: selection.request, sessionDirectory: Array(scanner.usageSessionDirectory.values))
        }
        // #194: the 5-minute chart refresh stops while the energy saver
        // pauses display work; the next look reads the history at once.
        .task(id: EnergySaver.shared.pausesDisplay) {
            guard !EnergySaver.shared.pausesDisplay else { return }
            await usageAnalytics.keepFresh()
        }
    }

    /// Plan 8 — the local usage reports section.
    ///
    /// Full-window only: the plan puts dense accounting in the dashboard, not in
    /// the menu-bar popover, so `SessionListView` is deliberately untouched. The
    /// section reads nothing on its own — `UsageReportsView` renders the typed
    /// read model it is handed and reports period/billing choices back here.
    private var usageReportsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            providerHeaderRow(
                title: String(localized: "Usage reports", bundle: VisualizerLocalization.bundle),
                isExpanded: $showUsageReportsSection,
                summary: usageReportsSummaryText,
                accessibilityNoun: String(localized: "usage reports", bundle: VisualizerLocalization.bundle)
            )
            .padding(.horizontal, 16)

            if showUsageReportsSection {
                if let period = usageReportPeriod {
                    UsageReportsView(
                        service: usageReportService,
                        model: usageReports.model,
                        presentation: usageReports.presentation,
                        details: usageReports.details,
                        previousSummary: usageReports.previousSummary,
                        importedMachineNames: usageReports.importedMachineNames,
                        period: period,
                        billing: UsageBillingSelection(
                            scope: usageBillingScope,
                            includesUnknownBucket: true
                        ),
                        isLoading: usageReports.isLoading,
                        isEnriching: usageReports.isEnriching,
                        failureText: usageReports.failure.flatMap { $0.isNotYetAvailable ? nil : $0.displayText },
                        failureDetail: usageReports.failure?.detailText,
                        unavailableReason: usageReports.failure.flatMap { $0.isNotYetAvailable ? $0.displayText : nil },
                        explorer: usageExplorer,
                        span: usageReportSpan,
                        onSelectSpan: { usageReportSpan = $0 },
                        onSelectGrain: { grain in
                            usageReportSpan = nil
                            usageReportGrain = grain
                            usageReportPeriodKey = UsageReportPeriod
                                .containing(Date(), grain: grain)?.key ?? ""
                        },
                        onNavigate: { destination in
                            usageReportGrain = destination.grain
                            usageReportPeriodKey = destination.key
                        },
                        onSelectBilling: { selection in
                            usageBillingScope = selection.scope
                        }
                    )
                    .task(id: "\(usageReportGrain.rawValue)|\(usageReportPeriodKey)|\(usageBillingScope.rawValue)|\(reportProjectAssignments)") {
                        // Reload from the coordinator whenever the displayed
                        // period, grain or billing scope changes — never a body
                        // render loop: `.task(id:)` fires on identity change only.
                        reloadUsageReport()
                    }
                    // Who used what, for the dates on screen: one read per
                    // range. Billing scope, search and opened rows add up what
                    // was read.
                    .task(id: UsageExplorerRequest(range: usageReportSpan?.range ?? .period(period), projects: reportProjectAssignments)) {
                        await usageExplorer.load(usageReportSpan?.range ?? .period(period),
                                                 sessionDirectory: Array(scanner.usageSessionDirectory.values))
                    }
                    .onDisappear { usageExplorer.release() }
                    .padding(.bottom, 12)
                } else {
                    Text(String(localized: "Couldn't determine the current period.", bundle: VisualizerLocalization.bundle))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }
            }
        }
    }

    /// The period the section is showing: the explicitly navigated one, else the
    /// period containing now for the selected grain. `nil` only when the
    /// accounting calendar itself cannot resolve a key, which is stated rather
    /// than papered over with a placeholder period.
    private var usageReportPeriod: UsageReportPeriod? {
        if !usageReportPeriodKey.isEmpty,
           let explicit = try? UsageReportPeriod(grain: usageReportGrain, key: usageReportPeriodKey) {
            return explicit
        }
        return UsageReportPeriod.containing(Date(), grain: usageReportGrain)
    }

    private var usageReportsSummaryText: String {
        switch usageReportSpan {
        case .dates(let from, let to): return UsageReportsView.daysTitle(from: from, to: to)
        case .allTime: return String(localized: "All time", bundle: VisualizerLocalization.bundle)
        case nil: break
        }
        guard let period = usageReportPeriod else { return VisualizerLocalization.text("unavailable") }
        return UsageReportsView.periodTitle(period)
    }

    /// Every displayed period, grain or billing-scope change reloads from the
    /// coordinator — never a body render loop. The reload happens at most once
    /// per identity of (grain, period key, scope), and the coordinator's
    /// generation guard collapses a rapid storm into one published read.
    @AppStorage(UsageProjectAssignments.defaultsKey) private var reportProjectAssignments = ""

    private struct UsageExplorerRequest: Equatable {
        let range: UsageDrilldownRange
        let projects: String
    }

    private func reloadUsageReport() {
        guard let period = usageReportPeriod else { return }
        usageReports.load(
            period: period,
            // The default report selection includes the separately labelled
            // unknown bucket: it is queried, shown as its own bucket, and never
            // summed into the subscription/API totals.
            billing: UsageBillingSelection(scope: usageBillingScope, includesUnknownBucket: true),
            // Names the report's session pseudonyms (s127). Read here, in the
            // task, never in `body`, so the 3-second scans cause no re-render.
            sessionDirectory: Array(scanner.usageSessionDirectory.values)
        )
    }

    private var claudeSection: some View {
        let remoteSessions = peerClaudeSessions
        let total = scanner.sessions.count + remoteSessions.count
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                providerHeaderRow(
                    title: "Claude",
                    isExpanded: $showClaudeSection,
                    summary: providerSummaryText(local: scanner.sessions, remote: remoteSessions)
                )
                QuotaPeerTag(label: scanner.claudeQuotaAccountLabel, rateLimits: scanner.sharedRateLimits, peerRateLimits: scanner.sharedClaudePeerRateLimits,
                             quotaClock: scanner.quotaClockTick)
            }
            .padding(.horizontal, 16)

            if showClaudeSection {
                claudeLimitContent
                claudeWeeklyContent(title: String(localized: "Weekly", bundle: VisualizerLocalization.bundle))

                if total == 0 {
                    emptyProviderState(String(localized: "No Claude sessions", bundle: VisualizerLocalization.bundle))
                } else {
                    sessionRowsHeader(count: total, isExpanded: $showClaudeSessionRows)
                    if showClaudeSessionRows {
                        providerSessionRows(scanner.sessions, remote: remoteSessions)
                    }
                }
            }
        }
    }

    private var claudeShowsLoginWaiting: Bool {
        let limits = scanner.sharedRateLimits
        return scanner.claudeQuotaSignedOut && quotaHistoryRows(provider: "claude").isEmpty
            && [limits?.fiveHour, limits?.sevenDay, limits?.fableWeekly].allSatisfy {
                RateLimitDisplayValue(window: $0).percentage == nil
            }
    }

    /// Claude's limit bars only — shared by both layouts.
    @ViewBuilder
    private var claudeLimitContent: some View {
        let limits = scanner.sharedRateLimits
        let history = quotaHistoryRows(provider: "claude")
        if isCompactMode {
            compactProviderRateLimitBlock(rateLimits: limits, provider: .claude,
                                          signedOut: claudeShowsLoginWaiting,
                                          peerRateLimits: scanner.sharedClaudePeerRateLimits, history: history)
        } else {
            RateLimitsView(rateLimits: limits, provider: .claude,
                           signedOut: claudeShowsLoginWaiting,
                           peerRateLimits: scanner.sharedClaudePeerRateLimits,
                           peerLabel: scanner.claudeQuotaAccountLabel, history: history)
        }
        ForEach(Array(scanner.otherClaudeQuotaAccounts.enumerated()), id: \.offset) { _, account in
            RateLimitsView(rateLimits: account.limits, provider: .claude, providerLabel: "Claude · " + account.label)
        }
    }

    /// Claude's week of usage (tokens, time, cost) behind one disclosure.
    /// The by-provider layout titles it String(localized: "Weekly", bundle: VisualizerLocalization.bundle) under the bars; the
    /// limits-first layout says String(localized: "This week's usage", bundle: VisualizerLocalization.bundle) so it is never confused
    /// with the Weekly LIMIT bar.
    @ViewBuilder
    private func claudeWeeklyContent(title: String) -> some View {
        if !isCompactMode {
            weeklyDisclosureHeader($showClaudeWeeklyStats, title: title)
            if showClaudeWeeklyStats {
                weeklySummaryRow(
                    provider: .claude,
                    totalTokens: scanner.weeklyTokens,
                    totalActiveTime: scanner.weeklyActiveTime,
                    totalCost: scanner.knownWeeklyCost(.claude),
                    previousWeekTokens: scanner.weeklyAccumulator.previousWeekTokens,
                    previousWeekActiveTime: scanner.weeklyAccumulator.previousWeekActiveTime,
                    previousWeekCost: scanner.weeklyAccumulator.previousWeekCost,
                    hasPreviousWeek: scanner.weeklyAccumulator.previousWeekStart != nil
                )
                peerWeeklyRow(provider: .claude)
            }
        }
    }

    /// Session rows at the current density (compact or detailed).
    @ViewBuilder
    private func providerSessionRows(_ sessions: [ClaudeSession], remote: [PeerSession]) -> some View {
        if isCompactMode {
            compactSessionRows(sessions, remote: remote)
        } else {
            detailedSessionRows(sessions, remote: remote)
        }
    }

    private var codexSection: some View {
        let remoteSessions = peerCodexSessions
        let total = scanner.codexSessions.count + remoteSessions.count
        return VStack(alignment: .leading, spacing: 0) {
            providerHeaderRow(
                title: "Codex",
                isExpanded: $showCodexSection,
                summary: codexSummaryText
            )
            .padding(.horizontal, 16)

            if showCodexSection {
                codexLimitContent
                codexWeeklyContent(title: String(localized: "Weekly", bundle: VisualizerLocalization.bundle))

                if total == 0 {
                    emptyProviderState(String(localized: "No Codex sessions", bundle: VisualizerLocalization.bundle))
                } else {
                    sessionRowsHeader(count: total, isExpanded: $showCodexSessionRows)
                    if showCodexSessionRows {
                        providerSessionRows(scanner.codexSessions, remote: remoteSessions)
                    }
                }
            }
        }
    }

    private var codexSummaryText: String {
        HermesCodexUsageRules.collapsedSummary(
            fallback: providerSummaryText(local: scanner.codexSessions, remote: peerCodexSessions),
            hermesUsesCodex: scanner.hermesUsesCodex,
            rateLimits: scanner.sharedCodexRateLimits
        )
    }

    @ViewBuilder
    private var codexLimitContent: some View {
        if !scanner.displayedCodexQuotaAccounts.isEmpty {
            // Owner (1.5.2): collapsed = the one-line compact row for every
            // provider, expanded = the full row. Codex accounts follow Claude.
            if isCompactMode {
                compactCodexAccountBlock(scanner.displayedCodexQuotaAccounts)
            } else {
                CodexQuotaAccountsView(values: scanner.displayedCodexQuotaAccounts, peerLabel: scanner.codexQuotaAccountLabel,
                                       localAccounts: scanner.codexLocalQuotaAccounts)
            }
        } else if isCompactMode {
            compactProviderRateLimitBlock(rateLimits: scanner.sharedCodexRateLimits, provider: .codex)
        } else {
            RateLimitsView(rateLimits: scanner.sharedCodexRateLimits, provider: .codex)
        }
    }

    @ViewBuilder
    private func codexWeeklyContent(title: String) -> some View {
        if !isCompactMode {
            weeklyDisclosureHeader($showCodexWeeklyStats, title: title)
            if showCodexWeeklyStats {
                weeklySummaryRow(
                    provider: .codex,
                    totalTokens: scanner.codexWeeklyTokens,
                    totalActiveTime: scanner.codexWeeklyActiveTime,
                    totalCost: scanner.knownWeeklyCost(.codex),
                    previousWeekTokens: scanner.codexWeeklyAccumulator.previousWeekTokens,
                    previousWeekActiveTime: scanner.codexWeeklyAccumulator.previousWeekActiveTime,
                    previousWeekCost: scanner.codexWeeklyAccumulator.previousWeekCost,
                    hasPreviousWeek: scanner.codexWeeklyAccumulator.previousWeekStart != nil
                )
                peerWeeklyRow(provider: .codex)
            }
        }
    }

    /// GLM and Kimi own subscription windows but have no session section of
    /// their own, so their limit rows sit together under the Codex section.
    private var showsConnectorLimits: Bool {
        let now = Date()
        return showsDeepSeekBalance || showsOpenRouterAccount || hasNousUsageWindows
            || !otherPlanHistory.isEmpty
            || [scanner.glmCapacityObservation, scanner.kimiCapacityObservation]
            .compactMap { $0 }
            .contains { connectorDisplay($0, now: now) != .hidden }
    }

    /// DeepSeek has a prepaid BALANCE, not a percentage window, so it is its
    /// own row rather than a capacity observation. It shows once a key is
    /// stored; before s124 the balance lived only in Settings and was read
    /// only when the owner clicked Refresh there.
    ///
    /// A Mac with no key of its own shows the live other Mac's last reading
    /// instead (s126) — display-only, never re-exported.
    private var showsDeepSeekBalance: Bool {
        deepSeekKeyIsStoredHere || peerDeepSeekBalance != nil
    }

    private var deepSeekKeyIsStoredHere: Bool {
        deepSeek.credentialState == .stored
    }

    private var peerDeepSeekBalance: DeepSeekBalanceObservation? {
        guard !deepSeekKeyIsStoredHere else { return nil }
        return PeerRules.deepSeekBalance(from: peer.balance(provider: "deepseek"), peerFreshness: .live)
    }

    /// The reading the row shows: this Mac's own when it holds a key,
    /// otherwise the other Mac's.
    private var displayedDeepSeekObservation: DeepSeekBalanceObservation? {
        deepSeekKeyIsStoredHere ? deepSeek.observation : peerDeepSeekBalance
    }

    private var deepSeekBalanceHelp: String {
        if !deepSeekKeyIsStoredHere, let observation = peerDeepSeekBalance {
            let time = observation.observedAt.formatted(date: .omitted, time: .shortened)
            return VisualizerLocalization.format("Prepaid balance read on %@ at %@", VisualizerLocalization.argument(peer.displayLabel), VisualizerLocalization.argument(time))
        }
        return deepSeek.message ?? String(localized: "Prepaid balance, read from DeepSeek every 15 minutes while shown", bundle: VisualizerLocalization.bundle)
    }

    /// Laid out like a limit window so the accounts read as one list: the
    /// account name in the same label Claude/Codex use, then one row per
    /// currency — "API balance … US$ 7.88 · read 08:40" — mirroring
    /// "Weekly … 20% · resets Wed 04:00". There is no bar: a prepaid balance
    /// has no ceiling to measure against.
    private var deepSeekBalanceRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("DeepSeek")
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(.primary)
                .lineLimit(1)
            if deepSeekBalanceIsReadable, let observation = displayedDeepSeekObservation {
                ForEach(Array(observation.balances.enumerated()), id: \.offset) { _, balance in
                    HStack(spacing: 4) {
                        Text(String(localized: "API balance", bundle: VisualizerLocalization.bundle))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(balance.total.formatted(.currency(code: balance.currency)))
                            .font(.system(.caption, design: .monospaced))
                            .fontWeight(.semibold)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text("\u{00B7}")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text("read \(observation.observedAt.formatted(date: .omitted, time: .shortened))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            } else {
                HStack(spacing: 4) {
                    Text(String(localized: "API balance", bundle: VisualizerLocalization.bundle))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(deepSeekBalanceText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .help(deepSeekBalanceHelp)
    }

    // MARK: API balances group (s131, owner)

    private var showsAnyAPIBalance: Bool {
        showsDeepSeekBalance || showsOpenRouterAccount || nous.hasSomethingToShow
    }

    /// "DeepSeek US$ 6.86 · OpenRouter US$ 9.81 · Nous US$ 18.49".
    private var apiBalancesSummary: String {
        [deepSeekSummaryPart, openRouterSummaryPart, nousSummaryPart]
            .compactMap { $0 }
            .joined(separator: " \u{00B7} ")
    }

    /// The pay-as-you-go accounts behind one disclosure, so the coding plans'
    /// bars stay short. The header carries every balance, so closed it still
    /// answers "how much is left". The refresh loop lives HERE, not on the
    /// rows: the header is on screen even while the rows are hidden, and one
    /// loop per group lifetime (a Combine timer built in `body` is re-created
    /// on every scanner re-render and never fires). Each account reads at
    /// most every 15 minutes.
    private var apiBalancesGroup: some View {
        VStack(alignment: .leading, spacing: 0) {
            nestedDisclosureRow(
                title: String(localized: "API balances", bundle: VisualizerLocalization.bundle),
                detail: apiBalancesSummary.isEmpty ? nil : apiBalancesSummary,
                isExpanded: $showAPIBalances,
                accessibilityLabel: showAPIBalances ? String(localized: "Hide API balances", bundle: VisualizerLocalization.bundle) : String(localized: "Show API balances", bundle: VisualizerLocalization.bundle)
            )
            if showAPIBalances {
                if showsDeepSeekBalance { deepSeekBalanceRow }
                if showsOpenRouterAccount { openRouterAccountRow }
                if nous.hasSomethingToShow { nousPortalAccountRow }
            }
        }
    }

    /// Subscriptions (a plan with limit windows) above, pay-as-you-go API
    /// accounts below — the same hairline the overview puts between panels.
    private var subscriptionAPIDivider: some View {
        Divider()
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
    }

    /// "DeepSeek $12.40" for a collapsed header, when a balance is readable.
    private var deepSeekSummaryPart: String? {
        guard showsDeepSeekBalance, deepSeekBalanceIsReadable,
              let balance = displayedDeepSeekObservation?.balances.first else { return nil }
        return "DeepSeek \(balance.total.formatted(.currency(code: balance.currency)))"
    }

    // MARK: OpenRouter (s129, F-124)

    /// OpenRouter is a pay-as-you-go account like DeepSeek: a prepaid balance
    /// (read with a management key pasted in Settings) and, per Hermes
    /// profile that routes through it, that key's own spend. The row shows
    /// once either exists, or when the live other Mac reports a balance.
    private var showsOpenRouterAccount: Bool {
        openRouterKeyIsStoredHere || !openRouter.keyProfiles.isEmpty || peerOpenRouterBalance != nil
    }

    private var openRouterKeyIsStoredHere: Bool {
        openRouter.credentialState == .stored
    }

    private var peerOpenRouterBalance: OpenRouterCreditsObservation? {
        guard !openRouterKeyIsStoredHere else { return nil }
        return PeerRules.openRouterBalance(from: peer.balance(provider: "openrouter"), peerFreshness: .live)
    }

    /// This Mac's own balance when it holds a management key, otherwise the
    /// other Mac's (display-only, never re-exported).
    private var displayedOpenRouterBalance: OpenRouterCreditsObservation? {
        openRouterKeyIsStoredHere ? openRouter.credits : peerOpenRouterBalance
    }

    private var openRouterBalanceHelp: String {
        if !openRouterKeyIsStoredHere, let observation = peerOpenRouterBalance {
            let time = observation.observedAt.formatted(date: .omitted, time: .shortened)
            return VisualizerLocalization.format("Prepaid balance read on %@ at %@", VisualizerLocalization.argument(peer.displayLabel), VisualizerLocalization.argument(time))
        }
        if openRouter.credentialState == .missing {
            return String(localized: "Paste an OpenRouter management key in Settings › Providers › OpenRouter to see the account balance", bundle: VisualizerLocalization.bundle)
        }
        return openRouter.message ?? String(localized: "Prepaid balance, read from OpenRouter every 15 minutes while shown", bundle: VisualizerLocalization.bundle)
    }

    /// The balance line's text when there is no balance to show.
    private var openRouterBalanceText: String {
        if openRouter.credentialState == .missing { return "Needs a management key" }
        if openRouter.isRefreshing { return "Checking\u{2026}" }
        return openRouter.message == nil ? "\u{2014}" : "Couldn't read balance"
    }

    private func usdText(_ value: Decimal) -> String {
        value.formatted(.currency(code: "USD"))
    }

    /// Same shape as the DeepSeek row: the account name, then
    /// "API balance … US$ 12.40 · read 08:40", then one line per Hermes key:
    /// "P01 key … $0.12 today · $1.40 week · $3.10 month". No bar — a prepaid
    /// balance has no ceiling — and no status color.
    private var openRouterAccountRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("OpenRouter")
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(.primary)
                .lineLimit(1)
            HStack(spacing: 4) {
                Text(String(localized: "API balance", bundle: VisualizerLocalization.bundle))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let balance = displayedOpenRouterBalance {
                    Text(usdText(balance.balance))
                        .font(.system(.caption, design: .monospaced))
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("\u{00B7}")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("read \(balance.observedAt.formatted(date: .omitted, time: .shortened))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(openRouterBalanceText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .help(openRouterBalanceHelp)
            if openRouter.keySpends.isEmpty, !openRouter.keyProfiles.isEmpty {
                openRouterKeyLine(
                    label: openRouter.keyProfiles.map(HermesOpenRouterKeys.displayName(forProfile:)).joined(separator: ", "),
                    text: openRouter.isRefreshingKeys ? "Checking\u{2026}" : "\u{2014}",
                    help: "Spend of each Hermes profile's own OpenRouter key"
                )
            }
            ForEach(openRouter.keySpends) { spend in
                openRouterKeyLine(
                    label: spend.label,
                    text: openRouterSpendText(spend),
                    help: openRouterSpendHelp(spend)
                )
                if let usage = spend.usage, let limit = usage.limit {
                    HStack(spacing: 4) {
                        Spacer(minLength: 4)
                        Text(openRouterLimitText(limit: limit, usage: usage))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func openRouterKeyLine(label: String, text: String, help: String) -> some View {
        HStack(spacing: 4) {
            Text("\(label) key")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(text)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .help(help)
    }

    private func openRouterSpendText(_ spend: OpenRouterAccountCoordinator.KeySpend) -> String {
        guard let usage = spend.usage else {
            return spend.failure == nil ? "\u{2014}" : "Couldn't read spend"
        }
        return "\(usdText(usage.usageDaily)) today \u{00B7} \(usdText(usage.usageWeekly)) week \u{00B7} \(usdText(usage.usageMonthly)) month"
    }

    private func openRouterSpendHelp(_ spend: OpenRouterAccountCoordinator.KeySpend) -> String {
        var parts = ["Spend of the OpenRouter key in this Hermes profile's .env (UTC day, Monday-Sunday week, month)"]
        if let usage = spend.usage {
            parts.append("all time \(usdText(usage.usageTotal)) \u{00B7} read \(usage.observedAt.formatted(date: .omitted, time: .shortened))")
        }
        if let failure = spend.failure { parts.append(failure) }
        return parts.joined(separator: "\n")
    }

    private func openRouterLimitText(limit: Decimal, usage: OpenRouterKeyUsage) -> String {
        var text = "limit \(usdText(limit))"
        if let remaining = usage.limitRemaining { text += " \u{00B7} \(usdText(remaining)) left" }
        if let reset = usage.limitReset { text += " (\(reset))" }
        return text
    }

    private var sharedNousUsageWindow: NousUsageWindowObservation? {
        let clients = [peer] + peers.additional.map(\.client)
        let remote = clients.compactMap { client -> NousUsageWindowObservation? in
            guard client.enabled, var window = client.state?.nousUsageWindow, window.hasContent else { return nil }
            if client.freshness != .live { window.currentUnknown = true }
            return window
        }
        let now = Date()
        return ([nous.usageWindow].compactMap { $0 } + remote)
            .filter { $0.hasContent && $0.observedAt <= now }
            .max {
                if $0.isCurrent(now: now) != $1.isCurrent(now: now) { return $1.isCurrent(now: now) }
                return $0.observedAt < $1.observedAt
            }
    }

    private var hasNousUsageWindows: Bool { sharedNousUsageWindow != nil }

    // MARK: Nous Portal (s131, F-126)

    /// "Nous $18.40" for a collapsed header, when a balance is known.
    private var nousSummaryPart: String? {
        guard nous.hasSomethingToShow, let balance = nous.balance else { return nil }
        return "Nous \(usdText(balance.balance))"
    }

    private var nousBalanceText: String {
        switch nous.signInState {
        case .signedOut: return "Not signed in"
        case .expired: return "Sign-in expired"
        case .unknown, .signedIn:
            if nous.isRefreshing { return "Checking\u{2026}" }
            return nous.message == nil ? "\u{2014}" : "Couldn't read balance"
        }
    }

    private var nousBalanceHelp: String {
        switch nous.signInState {
        case .signedOut:
            return "Sign in once in Settings › Providers › Nous Portal to see the balance"
        case .expired:
            return nous.message ?? "Sign in again in Settings › Providers › Nous Portal"
        case .unknown, .signedIn:
            guard let balance = nous.balance else {
                return nous.message ?? "Balance read through Hermes every 15 minutes while shown"
            }
            var parts: [String] = []
            if let subscription = balance.subscriptionRemaining { parts.append("subscription \(usdText(subscription))") }
            if let purchased = balance.purchasedRemaining { parts.append("purchased \(usdText(purchased))") }
            if let rollover = balance.rolloverCredits, rollover != 0 { parts.append("rollover \(usdText(rollover))") }
            var text = parts.isEmpty ? "Nous Portal balance" : parts.joined(separator: " \u{00B7} ")
            if let plan = balance.plan { text += "\nplan \(plan)" }
            if let end = balance.periodEnd { text += "\nperiod ends \(end)" }
            if let message = nous.message { text += "\n\(message)" }
            return text
        }
    }

    private func microUSDText(_ micros: Int64) -> String {
        usdText(Decimal(micros) / 1_000_000)
    }

    /// Same shape as the OpenRouter row: "Balance … US$ 18.40 · read 13:40",
    /// then one line per Hermes profile that spent on Nous:
    /// "P01 … $0.12 today · $1.40 week · $3.76 month". No bar, no status color.
    private var nousPortalAccountRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Nous Portal")
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(.primary)
                .lineLimit(1)
            HStack(spacing: 4) {
                Text("Balance")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let balance = nous.balance {
                    Text(usdText(balance.balance))
                        .font(.system(.caption, design: .monospaced))
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("\u{00B7}")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("read \(balance.observedAt.formatted(date: .omitted, time: .shortened))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(nousBalanceText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .help(nousBalanceHelp)
            ForEach(nous.spends) { spend in
                HStack(spacing: 4) {
                    Text(HermesOpenRouterKeys.displayName(forProfile: spend.profile))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("\(microUSDText(spend.todayMicroUSD)) today \u{00B7} \(microUSDText(spend.weekMicroUSD)) week \u{00B7} \(microUSDText(spend.monthMicroUSD)) month")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .help((spend.isEstimated
                    ? "Nous spend of this Hermes profile, from Hermes' own cost estimate (today, Monday-Sunday week, month)"
                    : "Nous spend of this Hermes profile (today, Monday-Sunday week, month)") + " " + CostEstimateCopy.help)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    /// "OpenRouter $12.40" for a collapsed header, when a balance is known.
    private var openRouterSummaryPart: String? {
        guard showsOpenRouterAccount, let balance = displayedOpenRouterBalance else { return nil }
        return "OpenRouter \(usdText(balance.balance))"
    }

    private var deepSeekBalanceIsReadable: Bool {
        guard let observation = displayedDeepSeekObservation else { return false }
        return observation.isAvailable && !observation.balances.isEmpty
    }

    /// The row's text when there is no readable balance to show.
    private var deepSeekBalanceText: String {
        if displayedDeepSeekObservation != nil { return "No balance reported" }
        if deepSeek.isRefreshing { return "Checking\u{2026}" }
        return deepSeek.message == nil ? "\u{2014}" : "Couldn't read balance"
    }

    private enum ConnectorDisplay { case hidden, bars, noRecentReading }

    /// What one GLM/Kimi observation shows on the dashboard. A usable reading
    /// renders its bars; a reading that WAS observed but has aged out says
    /// "No recent reading" instead of vanishing. Failure states (signed out,
    /// unsupported, read failed) stay out of the everyday list — they belong to
    /// Settings › Diagnostics, never a fake limit row.
    private func connectorDisplay(_ observation: SubscriptionCapacityObservation, now: Date) -> ConnectorDisplay {
        guard prefs.connectorRowVisible(for: observation.providerID) else { return .hidden }
        if observation.rendersAnyPercentage(now: now) { return .bars }
        switch observation.refreshedState(now: now) {
        case .stale:
            return .noRecentReading
        case .fresh, .partial:
            return observation.windows.isEmpty ? .hidden : .noRecentReading
        default:
            return .hidden
        }
    }

    private static let noOtherPlansText = "No other plans connected. Add one in Settings › Providers."

    /// GLM and Kimi limits under one small String(localized: "Other plans", bundle: VisualizerLocalization.bundle) header, so they read
    /// as their own group rather than as more Codex rows.
    private var connectorLimitsSection: some View {
        let now = Date()
        let observations = connectorObservations(now: now)
        // Collapsed, the header still says where each plan stands: the longest
        // (weekly) window's percentage per provider that has a usable reading.
        let connectorParts = observations.compactMap { observation -> String? in
            guard connectorDisplay(observation, now: now) == .bars,
                  let window = observation.windows.max(by: { ($0.durationMinutes ?? 0) < ($1.durationMinutes ?? 0) })
            else { return nil }
            return "\(observation.providerID.connectorDisplayName) \(window.usedPercent)%"
        }
        // Plan percentages only (owner, s131); the balances sit on the
        // String(localized: "API balances", bundle: VisualizerLocalization.bundle) header inside.
        let summary = connectorParts.joined(separator: " \u{00B7} ")
        return VStack(alignment: .leading, spacing: 0) {
            providerHeaderRow(
                title: String(localized: "Other plans", bundle: VisualizerLocalization.bundle),
                isExpanded: $showConnectorSection,
                summary: summary,
                accessibilityNoun: "limits"
            )
            .padding(.horizontal, 16)
            if showConnectorSection {
                // Shown (Show) before any plan has a reading: say so.
                if observations.isEmpty && otherPlanHistory.isEmpty && !showsAnyAPIBalance && !hasNousUsageWindows {
                    emptyProviderState(Self.noOtherPlansText)
                }
                connectorLimitRows(observations, now: now)
                if showsAnyAPIBalance {
                    if !observations.isEmpty { subscriptionAPIDivider }
                    apiBalancesGroup
                }
            }
        }
        .padding(.bottom, 4)
    }

    private func connectorObservations(now: Date) -> [SubscriptionCapacityObservation] {
        [scanner.glmCapacityObservation, scanner.kimiCapacityObservation]
            .compactMap { $0 }
            .filter { connectorDisplay($0, now: now) != .hidden }
    }

    /// One block per GLM/Kimi observation: its bars, or "No recent reading".
    @ViewBuilder
    private func connectorLimitRows(_ observations: [SubscriptionCapacityObservation], now: Date) -> some View {
        ForEach(observations, id: \.providerID) { observation in
            if connectorDisplay(observation, now: now) == .bars {
                if isCompactMode {
                    compactConnectorBlock(observation, now: now)
                } else {
                    RateLimitsView(rateLimits: nil, provider: .opencode, connector: observation)
                }
            } else {
                HStack {
                    Text(observation.providerID.connectorDisplayName)
                        .font(.caption)
                        .fontWeight(.medium)
                    Spacer()
                    Text("No recent reading")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
        }
        if let window = sharedNousUsageWindow {
            NousUsageWindowRows(observation: window, enabled: prefs.showNousGauges, now: now)
                .padding(.horizontal, 16).padding(.vertical, 8)
        }
        historicalLimitRows(otherPlanHistory)
    }

    private var otherPlanHistory: [QuotaHistoryPresentation] {
        quotaHistoryRows(provider: "glm") + quotaHistoryRows(provider: "kimi")
    }

    private func quotaHistoryRows(provider: String) -> [QuotaHistoryPresentation] {
        QuotaHistoryRowsView.visibleRows(scanner.displayedQuotaHistory, provider: provider, prefs: prefs)
    }

    private func historicalLimitRows(_ rows: [QuotaHistoryPresentation]) -> some View {
        QuotaHistoryRowsView(rows: rows)
    }

    /// Retain every live conversation for detail; headers count the top-level presentation rows.
    private struct HermesRoster {
        let local: [ClaudeSession]
        let remote: [PeerSession]
        var summaryLocal: [ClaudeSession] { HermesProfilePresentation.plan(local).summaryRows }
        // #94: per machine, like the rows, so two machines' profiles never merge.
        var summaryRemote: [PeerSession] {
            PeerConnectionList.groups(remote).flatMap { HermesProfilePresentation.plan($0.sessions).summaryRows }
        }
        var total: Int { summaryLocal.count + summaryRemote.count }
    }

    private var hermesRoster: HermesRoster {
        HermesRoster(
            local: ExternalStateRules.liveRows(scanner.hermesSessions, status: { $0.liveRosterStatus }),
            remote: ExternalStateRules.liveRows(peerHermesSessions, status: { $0.status })
        )
    }

    private var hermesSection: some View {
        let roster = hermesRoster
        return VStack(alignment: .leading, spacing: 0) {
            providerHeaderRow(
                title: "Hermes",
                isExpanded: $showHermesSection,
                summary: providerSummaryText(local: roster.summaryLocal, remote: roster.summaryRemote)
            )
            .padding(.horizontal, 16)

            if showHermesSection {
                if roster.total == 0 {
                    emptyProviderState(String(localized: "No Hermes sessions", bundle: VisualizerLocalization.bundle))
                } else {
                    sessionRowsHeader(count: roster.total, isExpanded: $showHermesSessionRows)
                    if showHermesSessionRows {
                        hermesSessionRows(roster)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func hermesSessionRows(_ roster: HermesRoster) -> some View {
        if isCompactMode {
            compactSessionRows(roster.local, remote: roster.remote)
        } else {
            detailedSessionRows(roster.local, remote: roster.remote)
        }
    }

    /// OpenCode's lane: durable SQLite sessions, newest activity first, read
    /// read-only from `opencode.db`. There is no rate-limit strip (the provider
    /// publishes no subscription windows) and no quota row of any kind — the
    /// weekly lane hangs off a labeled disclosure header like Hermes', because
    /// there are no bars to nest it under. Rows are published idle — a durable
    /// conversation has no process to observe — so the header reads available
    /// rather than working. Another Mac's rows and week ride the peer feed in the
    /// same section, machine-labeled, exactly like every other provider.
    private var opencodeSection: some View {
        let remoteSessions = peerOpenCodeSessions
        let sessions = scanner.opencodeSessions
        let total = sessions.count + remoteSessions.count

        return VStack(alignment: .leading, spacing: 0) {
            providerHeaderRow(
                title: "OpenCode",
                isExpanded: $showOpenCodeSection,
                summary: providerSummaryText(local: sessions, remote: remoteSessions)
            )
            .padding(.horizontal, 16)

            if showOpenCodeSection {
                opencodeWeeklyContent(title: String(localized: "Weekly", bundle: VisualizerLocalization.bundle))

                if total == 0 {
                    emptyProviderState(String(localized: "No OpenCode sessions", bundle: VisualizerLocalization.bundle))
                } else {
                    sessionRowsHeader(count: total, isExpanded: $showOpenCodeSessionRows)
                    if showOpenCodeSessionRows {
                        providerSessionRows(sessions, remote: remoteSessions)
                    }
                }
            }
        }
    }

    /// #11: Antigravity by provider: a header and the rows, nothing else (no
    /// limits, no week). Each row reads its T3 lifecycle (working, waiting
    /// for you, completed, failed) and its machine tag.
    private var antigravitySection: some View {
        let remoteSessions = peerAntigravitySessions
        let total = remoteSessions.count

        return VStack(alignment: .leading, spacing: 0) {
            providerHeaderRow(
                title: "Antigravity",
                isExpanded: $showAntigravitySection,
                summary: providerSummaryText(local: [], remote: remoteSessions)
            )
            .padding(.horizontal, 16)

            if showAntigravitySection {
                if total == 0 {
                    emptyProviderState(String(localized: "No Antigravity sessions", bundle: VisualizerLocalization.bundle))
                } else {
                    sessionRowsHeader(count: total, isExpanded: $showAntigravitySessionRows)
                    if showAntigravitySessionRows {
                        providerSessionRows([], remote: remoteSessions)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func opencodeWeeklyContent(title: String) -> some View {
        if !isCompactMode {
            weeklyDisclosureHeader($showOpenCodeWeeklyStats, title: title)
            if showOpenCodeWeeklyStats {
                weeklySummaryRow(
                    provider: .opencode,
                    totalTokens: scanner.opencodeWeeklyTokens,
                    totalActiveTime: scanner.opencodeWeeklyActiveTime,
                    totalCost: scanner.knownWeeklyCost(.opencode),
                    previousWeekTokens: scanner.opencodeWeeklyAccumulator.previousWeekTokens,
                    previousWeekActiveTime: scanner.opencodeWeeklyAccumulator.previousWeekActiveTime,
                    previousWeekCost: scanner.opencodeWeeklyAccumulator.previousWeekCost,
                    hasPreviousWeek: scanner.opencodeWeeklyAccumulator.previousWeekStart != nil
                )
                peerWeeklyRow(provider: .opencode)
            }
        }
    }

    private func providerHeaderRow(
        title: String,
        isExpanded: Binding<Bool>,
        summary: String,
        accessibilityNoun: String = "sessions"
    ) -> some View {
        // The kit's dashboard section header (pixel chevron + pixel title in
        // Retro, SF chevron + subheadline semibold in Standard), keeping
        // Visualizer's spoken labels ("Expand Claude sessions").
        ThemedSectionHeader(title, summary: summary, isExpanded: isExpanded)
            .accessibilityLabel(
                isExpanded.wrappedValue
                    ? "Collapse \(title) \(accessibilityNoun)"
                    : "Expand \(title) \(accessibilityNoun)"
            )
            .accessibilityValue(summary)
    }

    /// Inline collapse for just the per-branch session rows, sitting between the
    /// weekly bars and the rows. Lets the user drop the session list while keeping
    /// the rate-limit + weekly bars ("I just want the weekly"). Its disclosure
    /// glyph shares the provider header's column; typography conveys the nesting.
    private func sessionRowsHeader(count: Int, isExpanded: Binding<Bool>) -> some View {
        nestedDisclosureRow(
            title: "Sessions",
            detail: "\(count)",
            isExpanded: isExpanded,
            accessibilityLabel: isExpanded.wrappedValue ? "Hide session rows" : "Show \(count) session rows"
        )
    }

    /// The String(localized: "Weekly", bundle: VisualizerLocalization.bundle) disclosure, styled like `sessionRowsHeader` so the nesting
    /// reads the same way (String(localized: "Weekly", bundle: VisualizerLocalization.bundle) and "Sessions" are siblings). Every provider
    /// uses this one labeled row — Claude and Codex hang it under their bars
    /// instead of making the whole bar block a button with a lone chevron.
    private func weeklyDisclosureHeader(_ isShowing: Binding<Bool>, title: String = String(localized: "Weekly", bundle: VisualizerLocalization.bundle)) -> some View {
        nestedDisclosureRow(
            title: title,
            detail: nil,
            isExpanded: isShowing,
            accessibilityLabel: isShowing.wrappedValue ? "Hide weekly summary" : "Show weekly summary"
        )
    }

    /// One nested disclosure row (String(localized: "Weekly", bundle: VisualizerLocalization.bundle), "Sessions 4"): a chevron in the
    /// provider header's column, a caption title and an optional count. No
    /// "hidden" suffix — the chevron already says collapsed.
    private func nestedDisclosureRow(
        title: String,
        detail: String?,
        isExpanded: Binding<Bool>,
        accessibilityLabel: String
    ) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.15)) { isExpanded.wrappedValue.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8))
                    .foregroundStyle(.secondary)
                    .frame(width: 8)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer()
            }
            .padding(.leading, 28)
            .padding(.trailing, 16)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    private func compactOverviewRow(activity: DashboardOverviewActivity, showsAlertChip: Bool) -> some View {
        // `hasActiveWork`, not `currentTaskIsActive` — the same predicate the full
        // overview's Active Tasks panel uses. Counting only the live main turn made
        // compact read "0 tasks" while the overview listed two, because a branch
        // orchestrating background agents has an idle main turn by definition.
        let agentSessions = activity.agentBranches
        let activeAgents = activity.activeAgentCount

        return HStack(spacing: 14) {
            // A count answers "how many" but never "which", and in compact mode
            // that used to mean leaving compact mode to find out. Each chip now
            // opens the SAME rows the full overview renders, so the two surfaces
            // can never describe one number differently.
            compactDetailChip(
                icon: "bolt.fill",
                value: "\(activity.tasks.count)",
                label: VisualizerLocalization.text("Active tasks"),
                tint: activity.tasks.isEmpty ? .secondary : .blue,
                isEmpty: activity.tasks.isEmpty,
                emptyHelp: "No active tasks",
                help: "Show what is running",
                isPresented: $showCompactTasks
            ) {
                ForEach(activity.taskRows) { OverviewActivityRow(entry: $0, agents: false, compactTag: true) }
                overviewOverflow(total: activity.tasks.count)
            }

            compactDetailChip(
                icon: "person.fill",
                value: activity.agentCountText,
                label: VisualizerLocalization.text("Active agents"),
                tint: activeAgents == 0 ? .secondary : .cyan,
                isEmpty: agentSessions.isEmpty,
                emptyHelp: "No active agents",
                help: "Show which branches have agents running",
                isPresented: $showCompactAgents
            ) {
                ForEach(activity.agentRows) { OverviewActivityRow(entry: $0, agents: true, compactTag: true) }
                overviewOverflow(total: agentSessions.count)
            }

            // Hidden (not restyled) beside the large panel, whose Alerts list
            // already shows the same rows (#180).
            if showsAlertChip {
                SessionDisplayClock(deadlines: dashboardAlertDeadlines(for: scanner)) { now in
                    let alerts = dashboardAlerts(for: scanner, now: now)
                    compactDetailChip(
                        icon: "exclamationmark.triangle.fill",
                        value: "\(alerts.count)",
                        label: DashboardOverviewActivity.alertLabel(count: alerts.count),
                        tint: alerts.contains { $0.color == .red } ? .red : (alerts.isEmpty ? .secondary : .orange),
                        isEmpty: alerts.isEmpty,
                        emptyHelp: DashboardOverviewActivity.text("No alerts on this Mac"),
                        help: DashboardOverviewActivity.text("Show alerts on this Mac"),
                        isPresented: $showCompactAlerts
                    ) {
                        ForEach(alerts) { DashboardAlertRow(alert: $0) }
                    }
                }
            }

            // The header's density button is the one place to leave compact
            // mode; a second monospaced "compact" toggle here was a duplicate.
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
    }

    @ViewBuilder
    private func overviewOverflow(total: Int) -> some View {
        if total > DashboardOverviewActivity.panelRowCap {
            Text("+ \(total - DashboardOverviewActivity.panelRowCap) more")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    /// A compact metric that opens its own detail list.
    ///
    /// The popover is anchored to a chip whose contents can empty out while it is
    /// open (the last alert clears, the last agent finishes), so every chip closes
    /// itself in that case rather than leaving an orphaned popover on screen.
    @ViewBuilder
    private func compactDetailChip<Content: View>(
        icon: String,
        value: String,
        label: String,
        tint: Color,
        isEmpty: Bool,
        emptyHelp: String,
        help: String,
        isPresented: Binding<Bool>,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        Button {
            if !isEmpty { isPresented.wrappedValue.toggle() }
        } label: {
            compactMetric(icon: icon, value: value, label: label, color: tint)
                // A zero chip recedes so the ones with something to say stand out.
                .opacity(isEmpty ? 0.55 : 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isEmpty)
        .help(isEmpty ? emptyHelp : help)
        .accessibilityLabel("\(value) \(label)")
        .popover(isPresented: isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 5) {
                content()
            }
            .padding(12)
            .frame(minWidth: 230, alignment: .leading)
        }
        .onChange(of: isEmpty) { _, nowEmpty in
            if nowEmpty { isPresented.wrappedValue = false }
        }
    }

    /// Recent finishes, compact mode's one concession to the full overview.
    ///
    /// Compact mode drops `DashboardOverviewView` wholesale, which also drops
    /// Recent Events — and that feed is how the owner learns an agent is done.
    /// Losing it is why the wide view had to be reopened just to answer "did
    /// anything finish?". Two columns give each session name room to be read
    /// (three squeezed them to a few letters); the store caps the feed at six,
    /// so it still fits in three short rows and the session rows and the Blob
    /// World scene below stay on screen, which is the point of compact mode.
    ///
    /// The row hides itself when the feed is empty rather than holding space for
    /// a "None" placeholder.
    private var compactRecentEventsRow: some View {
        // Newest first, matching the full overview's ordering.
        let events = Array(scanner.recentSessionEvents.reversed().prefix(RecentSessionEventStore.displayMaxCount))
        return Group {
            if !events.isEmpty {
                // A hairline between the metric chips and the feed, matching the
                // separation the session rows below already use. Without it the
                // chips and the capsules read as one undifferentiated band.
                Divider()
                    .padding(.horizontal, 16)
                    .padding(.bottom, 5)

                Text(DashboardOverviewActivity.text("Recent events · this Mac"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .padding(.horizontal, 16)

                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(.flexible(), spacing: 6, alignment: .leading),
                        count: 2
                    ),
                    alignment: .leading,
                    spacing: 4
                ) {
                    ForEach(events) { event in
                        compactEventCapsule(event)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 7)
            }
        }
    }

    private func compactEventCapsule(_ event: RecentSessionEvent) -> some View {
        let tint = recentEventColor(event.color)
        return HStack(spacing: 5) {
            Image(systemName: event.icon)
                .font(.caption2)
                .foregroundStyle(tint)
            Text(event.sessionName)
                .font(.caption)
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            Spacer(minLength: 4)
            // #177 D: wakes at local midnight only (today → yesterday → date);
            // an unchanged scan no longer repaints this capsule.
            SessionDisplayClock(dayLabels: [event.timestamp]) { now in
                Text(RecentEventTimestampFormatter.string(event.timestamp, now: now, yesterday: String(localized: "Yesterday", bundle: VisualizerLocalization.bundle)))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(
            Capsule(style: .continuous).fill(tint.opacity(0.12))
        )
        .help(recentEventDescription(event))
    }

    private func compactMetric(icon: String, value: String, label: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(color)
            Text(value)
                .themedText(.count)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func compactProviderRateLimitBlock(
        rateLimits: RateLimits?,
        provider: SessionProvider,
        signedOut: Bool = false,
        peerRateLimits: RateLimits? = nil,
        history: [QuotaHistoryPresentation] = []
    ) -> some View {
        // Honor the same Display preferences as the full rows so a hidden row does
        // not silently reappear when the user switches to compact mode — and so the
        // 80%-floor force-show safety rule applies here too.
        let prefs = DisplayPreferences.shared
        let requested = prefs.rateLimitSelection(for: provider)
        let visibility = RateLimitRowVisibility.decide(
            showFiveHour: requested.showFiveHour,
            showWeekly: requested.showWeekly,
            showFable: requested.showFable,
            fiveHourPercent: RateLimitDisplayValue(window: rateLimits?.fiveHour).percentage,
            weeklyPercent: RateLimitDisplayValue(window: rateLimits?.sevenDay).percentage,
            fablePercent: RateLimitDisplayValue(window: rateLimits?.fableWeekly).percentage
        )
        let shownRows = [
            visibility.showFiveHour ? (VisualizerLocalization.text("5-hour"), rateLimits?.fiveHour) : nil,
            visibility.showWeekly ? (String(localized: "Weekly", bundle: VisualizerLocalization.bundle), rateLimits?.sevenDay) : nil,
            visibility.showFable ? ("Fable · weekly", rateLimits?.fableWeekly) : nil,
        ].compactMap { $0 }.map { (label: $0.0, value: RateLimitDisplayValue(window: $0.1)) }
        let waitingLabel = ClaudeQuotaLoginRules.combinedWaitingLabel(signedOut: signedOut, rows: shownRows)
        return VStack(spacing: 4) {
            // Same vocabulary as the detailed bars: "5-hour" above String(localized: "Weekly", bundle: VisualizerLocalization.bundle).
            if waitingLabel != nil && history.isEmpty {
                // Every shown line waits for the Claude sign-in: say it once
                // (the 52pt label column cannot hold "5-hour · Weekly").
                compactLimitLine(label: VisualizerLocalization.text("Limits"), percentage: nil, trailing: "", waiting: true)
            } else {
                if visibility.showFiveHour {
                    compactRateLimitLine(label: VisualizerLocalization.text("5-hour"), window: rateLimits?.fiveHour, signedOut: signedOut, peerWindow: peerRateLimits?.fiveHour, history: history, windowID: "fiveHour")
                }
                if visibility.showWeekly {
                    compactRateLimitLine(label: VisualizerLocalization.text("Weekly (compact)"), window: rateLimits?.sevenDay, signedOut: signedOut, peerWindow: peerRateLimits?.sevenDay, history: history, windowID: "weekly")
                }
                if visibility.showFable {
                    compactRateLimitLine(label: VisualizerLocalization.text("Fable · weekly"), window: rateLimits?.fableWeekly, signedOut: signedOut, peerWindow: peerRateLimits?.fableWeekly, history: history, windowID: "fableWeekly")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    /// Codex per-account readings as compact lines (label · bar · % · reset),
    /// honoring the same visibility choices as the expanded account rows. A
    /// reading that is no longer current keeps its last-known percentage and
    /// says so instead of a reset time.
    private func compactCodexAccountBlock(_ values: [QuotaAccountProjection.Value]) -> some View {
        let selection = DisplayPreferences.shared.rateLimitSelection(for: .codex)
        let visibleValues = values.filter { CodexQuotaAccountsView.isVisible($0, selection: selection, now: Date()) }
        return SessionDisplayClock(deadlines: visibleValues.flatMap { QuotaDisplayDeadlines.edges(of: $0) },
                                   quotaLabels: QuotaLabelClockPlan(
                                       resets: visibleValues.filter(\.isCurrent).map(\.resetsAt),
                                       relativeAgeStarts: visibleValues.map { $0.isCurrent ? $0.validUntil : .distantPast })) { now in
            compactCodexAccountContent(values, now: now)
        }
    }

    private func compactCodexAccountContent(_ values: [QuotaAccountProjection.Value], now: Date) -> some View {
        let selection = DisplayPreferences.shared.rateLimitSelection(for: .codex)
        let multipleAccounts = Set(values.map(\.account)).count > 1
        let shown = values.filter { CodexQuotaAccountsView.isVisible($0, selection: selection, now: now) }
        return VStack(spacing: 4) {
            ForEach(shown) { value in
                let current = value.isCurrent && value.validUntil > now
                compactLimitLine(
                    label: CodexQuotaAccountsView.compactLabel(value, multipleAccounts: multipleAccounts),
                    percentage: value.percentage,
                    trailing: current ? compactResetText(value.resetsAt, isStale: false, now: now)
                                      : VisualizerLocalization.text("Last known"),
                    historical: !current
                )
                .help(CodexQuotaAccountsView.readingHelp(value, peerLabel: scanner.codexQuotaAccountLabel,
                                                         localAccounts: scanner.codexLocalQuotaAccounts, now: now))
                if !current {
                    Text(CodexQuotaAccountsView.historyStatus(value, now: now))
                        .font(.caption2).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    private func compactRateLimitLine(label: String, window: RateLimits.RateWindow?, signedOut: Bool = false,
                                      peerWindow: RateLimits.RateWindow? = nil, history: [QuotaHistoryPresentation] = [],
                                      windowID: String = "") -> some View {
        SessionDisplayClock(deadlines: QuotaDisplayDeadlines.edges(of: window)
                            + history.flatMap { QuotaDisplayDeadlines.edges(of: $0) }) { now in
            let display = RateLimitDisplayValue(window: window, now: now)
            let saved = display.percentage == nil ? RateLimitsView.savedWindow(history, id: windowID, now: now) : nil
            let reset = saved?.resetsAt ?? window?.resetsAt
            let observed = saved?.observedAt ?? window?.observedAt
            let historical = saved.map { $0.weeklyPercentage(now: now) == nil } ?? false
            let ageStarts = observed.map { historical ? $0 : $0.addingTimeInterval(15 * 60) }
            SessionDisplayClock(quotaLabels: QuotaLabelClockPlan(
                resets: reset.map { [$0] } ?? [], relativeAgeStarts: ageStarts.map { [$0] } ?? [])) { labelNow in
                VStack(spacing: 3) {
                    compactLimitLine(
                        label: label,
                        percentage: saved.map { $0.weeklyPercentage(now: now) ?? $0.percentage } ?? display.percentage,
                        trailing: reset.map { compactResetText($0, isStale: false, now: labelNow) }
                            ?? (display.isStale ? VisualizerLocalization.text("No recent reading") : ""),
                        waiting: saved == nil && ClaudeQuotaLoginRules.showsWaiting(signedOut: signedOut, value: display),
                        historical: historical,
                        peerWindow: display.percentage == nil ? nil : peerWindow
                    )
                    if let observed, let ageStarts, labelNow >= ageStarts {
                        Text(SharedQuotaLimitRow.observationAge(observed, historical: historical, now: labelNow))
                            .font(.caption2).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    /// Compact mode's GLM / Kimi block (s131, owner: compact changed nothing
    /// for them): the plan name, then one line per window in the same
    /// label · bar · % · reset shape as the Claude and Codex lines.
    private func compactConnectorBlock(_ observation: SubscriptionCapacityObservation, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(observation.providerID.connectorDisplayName)
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(.primary)
                .lineLimit(1)
            ForEach(Array(RateLimitsView.visibleConnectorWindows(observation, now: now).enumerated()), id: \.offset) { _, window in
                SessionDisplayClock(quotaLabels: QuotaLabelClockPlan(resets: window.resetsAt.map { [$0] } ?? [])) { labelNow in
                    compactLimitLine(
                        label: compactConnectorLabel(window),
                        percentage: window.usedPercent,
                        trailing: window.resetsAt.map { compactResetText($0, isStale: false, now: labelNow) } ?? ""
                    )
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    /// "5-hour" / String(localized: "Weekly", bundle: VisualizerLocalization.bundle) by the window's length, so the compact label
    /// column matches Claude's; anything else keeps the plan's own name.
    private func compactConnectorLabel(_ window: SubscriptionCapacityWindow) -> String {
        switch window.durationMinutes {
        case 300: return VisualizerLocalization.text("5-hour")
        case 10_080: return VisualizerLocalization.text("Weekly (compact)")
        default:
            let name = window.limitName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.isEmpty ? VisualizerLocalization.text("Limit") : name
        }
    }

    private func compactLimitLine(label: String, percentage: Int?, trailing: String, waiting: Bool = false, historical: Bool = false, peerWindow: RateLimits.RateWindow? = nil) -> some View {
        let displayColor = historical ? Color.secondary : (percentage.map { rateLimitColor(percent: Double($0)) } ?? Color.secondary)

        return HStack(spacing: 8) {
            Text(label)
                .font(.caption2)
                .fontWeight(.medium)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(minWidth: 52, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    ThemedBarShape(retro: visualTheme.isRetro)
                        .fill(Color.secondary.opacity(0.18))
                    // Same unfocused desaturation as RateLimitsView's bars —
                    // compact mode's rate lines staying colored while the
                    // detailed mode's fade was the F-048-style inconsistency.
                    ThemedBarShape(retro: visualTheme.isRetro)
                        .fill(controlActiveState == .key ? displayColor : Color.secondary.opacity(0.5))
                        .retroMeterFill(glow: controlActiveState == .key && !historical ? displayColor : .clear)
                        .frame(width: max(0, geo.size.width * CGFloat(min(max(percentage ?? 0, 0), 100)) / 100.0))
                }
                // 1.3.30: a Claude line waiting for its sign-in shows the state
                // where the empty bar was (same slot, so nothing jumps).
                .opacity(waiting ? 0 : 1)
            }
            .frame(height: 4)
            .overlay(alignment: .leading) {
                Text(waiting ? ClaudeQuotaLoginRules.waitingText : "")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            Text(waiting ? "" : (percentage.map { "\($0)%" } ?? "—"))
                .font(.system(.caption2, design: .monospaced))
                .fontWeight(.medium)
                .foregroundStyle(displayColor)
                .frame(width: 36, alignment: .trailing)
            // Owner (1.5.2): "· resets …" like the full row. The dot hugs the
            // right-aligned reset text; its few points come from the flexible bar.
            HStack(spacing: 3) {
                if !waiting && !trailing.isEmpty {
                    Text("·").font(.caption2).foregroundStyle(.secondary)
                }
                Text(waiting ? "" : trailing)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 124, alignment: .trailing)
        }
        .help(peerWindow.flatMap { QuotaPeerTag.readingHelp(label: scanner.claudeQuotaAccountLabel, window: $0) } ?? "")
    }

    private func compactSessionRows(_ sessions: [ClaudeSession], remote: [PeerSession]) -> some View {
        // #94: each machine's rows are grouped and named on their own, under
        // their own tag; one machine (the usual case) is one group.
        let remoteGroups = PeerConnectionList.groups(remote)
        // #127: the order (risks on top) depends on hook recency, so it is computed
        // inside the roster's own deadline clock and re-sorted when a hook
        // expires, with no scanner republication needed.
        return CompactRosterClock(sessions: sessions) { ordered in
            let localPlan = HermesProfilePresentation.plan(ordered)
            LazyVStack(spacing: 0) {
                ForEach(localPlan.sections) { section in
                    HermesProfileSection(heading: section.heading, summary: { expanded in
                        if let aggregate = section.aggregate {
                            CompactSessionRowView(session: aggregate, concurrentSessions: sessions, profileExpanded: expanded)
                                .padding(.horizontal, 16)
                        }
                    }) {
                        ForEach(section.rows) { session in
                            CompactSessionRowView(session: session, concurrentSessions: sessions)
                                .padding(.horizontal, 16)
                            if session.id != section.rows.last?.id { Divider().padding(.horizontal, 16) }
                        }
                    }
                }
                ForEach(remoteGroups) { group in
                    compactPeerRows(group.sessions, peerLabel: peers.displayLabel(connectionID: group.id))
                }
            }
        }
        .padding(.bottom, 6)
    }

    /// One machine's compact remote rows.
    @ViewBuilder
    private func compactPeerRows(_ remote: [PeerSession], peerLabel: String) -> some View {
        let remotePlan = HermesProfilePresentation.plan(remote)
        ForEach(remotePlan.sections) { section in
            HermesProfileSection(heading: section.heading, summary: { expanded in
                if let aggregate = section.aggregate {
                    PeerRowClock(showsElapsedTime: PeerRowClockRules.compactRowShowsElapsedTime(aggregate, profileExpanded: expanded)) { now in
                        CompactPeerSessionRowView(session: aggregate, now: now, peerLabel: peerLabel, profileExpanded: expanded)
                    }
                    .padding(.horizontal, 16)
                }
            }) {
                ForEach(section.rows) { session in
                    PeerRowClock(showsElapsedTime: PeerRowClockRules.compactRowShowsElapsedTime(session, profileExpanded: nil)) { now in
                        CompactPeerSessionRowView(session: session, now: now, peerLabel: peerLabel)
                    }
                    .padding(.horizontal, 16)
                    if session.id != section.rows.last?.id { Divider().padding(.horizontal, 16) }
                }
            }
        }
    }

    private func detailedSessionRows(_ sessions: [ClaudeSession], remote: [PeerSession]) -> some View {
        let localPlan = HermesProfilePresentation.plan(sessions)
        let remoteGroups = PeerConnectionList.groups(remote)
        return VStack(spacing: 2) {
            ForEach(localPlan.sections) { section in
                HermesProfileSection(heading: section.heading, summary: { expanded in
                    if let aggregate = section.aggregate {
                        DetailSessionRowView(session: aggregate, navigation: navigation, profileExpanded: expanded)
                            .padding(.horizontal, 16)
                    }
                }) {
                    ForEach(section.rows) { session in
                        DetailSessionRowView(session: session, navigation: navigation)
                            .padding(.horizontal, 16)
                        if session.id != section.rows.last?.id { Divider().padding(.horizontal, 16) }
                    }
                }
            }
            ForEach(remoteGroups) { group in
                detailedPeerRows(group.sessions, peerLabel: peers.displayLabel(connectionID: group.id))
            }
        }
        .padding(.vertical, 8)
    }

    /// One machine's detailed remote rows.
    @ViewBuilder
    private func detailedPeerRows(_ remote: [PeerSession], peerLabel: String) -> some View {
        let remotePlan = HermesProfilePresentation.plan(remote)
        ForEach(remotePlan.sections) { section in
            HermesProfileSection(heading: section.heading, summary: { expanded in
                if let aggregate = section.aggregate {
                    PeerRowClock(showsElapsedTime: PeerRowClockRules.detailedRowShowsElapsedTime(aggregate, profileExpanded: expanded)) { now in
                        PeerSessionRowView(session: aggregate, now: now, peerLabel: peerLabel, profileExpanded: expanded)
                    }
                    .padding(.horizontal, 16)
                }
            }) {
                ForEach(section.rows) { session in
                    PeerRowClock(showsElapsedTime: PeerRowClockRules.detailedRowShowsElapsedTime(session, profileExpanded: nil)) { now in
                        PeerSessionRowView(session: session, now: now, peerLabel: peerLabel)
                    }
                    .padding(.horizontal, 16)
                    if session.id != section.rows.last?.id { Divider().padding(.horizontal, 16) }
                }
            }
        }
    }

    private func weeklySummaryRow(
        provider: SessionProvider,
        totalTokens: Int,
        totalActiveTime: TimeInterval,
        totalCost: Double?,
        previousWeekTokens: Int,
        previousWeekActiveTime: TimeInterval,
        previousWeekCost: Double,
        hasPreviousWeek: Bool
    ) -> some View {
        Button {
            weeklyProvider = provider
            withAnimation(.snappy(duration: 0.15)) { isShowingWeeklyDetail = true }
        } label: {
            HStack(spacing: 4) {
                WeeklySummaryView(
                    totalTokens: totalTokens,
                    totalActiveTime: totalActiveTime,
                    totalCost: totalCost,
                    previousWeekTokens: previousWeekTokens,
                    previousWeekActiveTime: previousWeekActiveTime,
                    previousWeekCost: previousWeekCost,
                    hasPreviousWeek: hasPreviousWeek,
                    // Claude's amount is the API's own reading; an OpenCode
                    // amount is the PROVIDER'S own report whose billing
                    // semantics are unknown; everything else is a Visualizer
                    // estimate. The labels come from one vocabulary so a surface
                    // cannot drift from the ledger's own money kind.
                    costLabel: provider == .claude
                        ? "API cost"
                        : (provider == .opencode
                            ? OpenCodeSessionRules.Money.displayLabel
                            : "est. cost")
                )
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.trailing, 12)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open \(providerDisplayName(provider)) weekly details")
    }

    /// The other Mac's week-to-date line for one provider, machine-labeled and
    /// DISPLAY-ONLY (F-096 part 3): peer values never fold into local
    /// accumulators, exports, or notifications — this row is the entire extent
    /// of cross-machine stat "grouping". Hidden when the peer is not live or
    /// its lane has nothing to say.
    @ViewBuilder
    private func peerWeeklyRow(provider: SessionProvider) -> some View {
        if let weekly = peer.weekly(provider: provider.rawValue),
           (weekly.tokens ?? 0) > 0 || (weekly.costUSD ?? 0) > 0 || (weekly.activeSeconds ?? 0) > 0 {
            HStack(spacing: 6) {
                PeerTag(label: peer.displayLabel)
                Text(peerWeeklySummaryText(weekly, provider: provider))
                    .help(CostEstimateCopy.help)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.leading, 28)
            .padding(.trailing, 16)
            .padding(.vertical, 3)
            .accessibilityLabel("\(peer.displayLabel) \(providerDisplayName(provider)) weekly: \(peerWeeklySummaryText(weekly, provider: provider))")
        }
        // #94: one more line per other machine read here, each under its own
        // tag and gated on its own freshness. None with one machine.
        ForEach(peers.additional) { connection in
            additionalPeerWeeklyRow(connection.client, provider: provider)
        }
    }

    /// The same display-only line for one machine read besides the first.
    @ViewBuilder
    private func additionalPeerWeeklyRow(_ client: PeerStateClient, provider: SessionProvider) -> some View {
        if let weekly = client.weekly(provider: provider.rawValue),
           (weekly.tokens ?? 0) > 0 || (weekly.costUSD ?? 0) > 0 || (weekly.activeSeconds ?? 0) > 0 {
            HStack(spacing: 6) {
                PeerTag(label: client.displayLabel)
                Text(peerWeeklySummaryText(weekly, provider: provider))
                    .help(CostEstimateCopy.help)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.leading, 28)
            .padding(.trailing, 16)
            .padding(.vertical, 3)
            .accessibilityLabel("\(client.displayLabel) \(providerDisplayName(provider)) weekly: \(peerWeeklySummaryText(weekly, provider: provider))")
        }
    }

    private func peerWeeklySummaryText(_ weekly: PeerWeekly, provider: SessionProvider) -> String {
        var parts: [String] = []
        if let tokens = weekly.tokens, tokens > 0 {
            parts.append("\(formatTokensShort(tokens)) tok")
        }
        if let seconds = weekly.activeSeconds, seconds > 0 {
            parts.append(ClaudeSession.formatDuration(seconds))
        }
        if let cost = weekly.costUSD, cost > 0 {
            let formatted = String(format: "$%.2f", cost)
            // Same money vocabulary as the ledger: Claude's amount is the API's
            // own reading, OpenCode's is a source report, the rest are estimates.
            let suffix: String
            switch provider {
            case .claude: suffix = ""
            case .opencode: suffix = " \(OpenCodeSessionRules.Money.sessionSuffix)"
            default: suffix = " est."
            }
            parts.append(formatted + suffix)
        }
        return parts.isEmpty ? "no usage this week" : parts.joined(separator: " · ")
    }

    private func formatTokensShort(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.0fK", Double(count) / 1_000) }
        return "\(count)"
    }

    private func providerDisplayName(_ provider: SessionProvider) -> String {
        switch provider {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .hermes: return "Hermes"
        case .opencode: return "OpenCode"
        case .antigravity: return "Antigravity"
        }
    }

    private func emptyProviderState(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
    }

    private var globalSessionSummaryText: String {
        let remote = peer.visibleSessions + peers.additionalVisibleSessions
        return SessionAvailabilityRules.globalSummary(
            ready: readyCount(scanner.allSessions, remote: remote),
            working: workingCount(scanner.allSessions, remote: remote)
        )
    }

    private func providerSummaryText(local: [ClaudeSession], remote: [PeerSession]) -> String {
        SessionAvailabilityRules.providerSummary(
            ready: readyCount(local, remote: remote),
            working: workingCount(local, remote: remote)
        )
    }

    /// Live sessions OBSERVED ready for input. A row whose status is unknown is
    /// neither ready nor working — it never becomes available by subtraction.
    private func readyCount(_ local: [ClaudeSession], remote: [PeerSession]) -> Int {
        local.filter(\.isAvailableForInput).filter(\.hasAuthoritativeOperationalStatus).count
            + remote.filter { PeerRules.operationalAvailability($0) == .available }.count
    }

    /// Live sessions OBSERVED running their own turn.
    private func workingCount(_ local: [ClaudeSession], remote: [PeerSession]) -> Int {
        local.filter { $0.isAlive && $0.currentTaskIsActive && $0.hasAuthoritativeOperationalStatus }.count
            + remote.filter { PeerRules.operationalAvailability($0) == .working }.count
    }

    // Each tool's remote rows: the first machine's (unmarked), then each other
    // machine's (#94), marked so every row keeps its own machine tag.
    private var peerClaudeSessions: [PeerSession] {
        peers.liveSessions(provider: .claude)
    }

    private var peerCodexSessions: [PeerSession] {
        peers.liveSessions(provider: .codex)
    }

    private var peerHermesSessions: [PeerSession] {
        peers.liveSessions(provider: .hermes)
    }

    private var peerOpenCodeSessions: [PeerSession] {
        peers.liveSessions(provider: .opencode)
    }

    private var peerAntigravitySessions: [PeerSession] {
        peers.liveSessions(provider: .antigravity)
    }

    private var blobWorldSummaryText: String {
        if blobWorldWindow.isDetached { return VisualizerLocalization.text("In its own window") }
        return services.blobWorldReachable ? VisualizerLocalization.text("Running") : VisualizerLocalization.text("Off")
    }

    private func compactResetText(_ date: Date, isStale: Bool, now: Date) -> String {
        if isStale { return VisualizerLocalization.text("No recent reading") }
        let remaining = date.timeIntervalSince(now)
        if remaining <= 0 { return VisualizerLocalization.text("reset passed") }
        if remaining < 24 * 60 * 60 {
            let hours = Int(remaining) / 3600
            let minutes = (Int(remaining) % 3600) / 60
            if hours > 0 { return VisualizerLocalization.format("compact.resets in %@h %@m", VisualizerLocalization.argument(hours), VisualizerLocalization.argument(minutes)) }
            return VisualizerLocalization.format("compact.resets in %@m", VisualizerLocalization.argument(minutes))
        }
        // Beyond a day: the weekday, so a weekly reset is never ambiguous.
        return VisualizerLocalization.format("compact.resets %@", date.formatted(.dateTime.weekday(.abbreviated).hour().minute()))
    }
}

struct FixedWidthWindowAccessor: NSViewRepresentable {
    let width: CGFloat

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.minSize.width = width
            window.maxSize.width = width
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            window.minSize.width = width
            window.maxSize.width = width
        }
    }
}
