import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// Compact menu-bar surface: Claude/Codex/GLM/Kimi quota first, with session rows
/// available only after an explicit click on the provider's header. Hermes and
/// OpenCode activity belongs in the dashboard and never becomes a quota row here.
struct SessionListView: View {
    let scanner: SessionScanner
    let navigation: NavigationState
    /// Only for the footer's web-dashboard button (s127).
    let services: ExternalServicesController

    @Environment(\.openWindow) private var openWindow
    @State private var showClaudeSessions = false
    @State private var showCodexSessions = false
    @Bindable private var prefs = DisplayPreferences.shared
    /// The owner's provider order: the provider entries of Settings › Display ›
    /// Sections (#72), kept in this key by `DisplayPreferences`.
    @AppStorage(ProviderOrder.defaultsKey) private var providerOrder: ProviderOrder = .standard

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            if !hasVisibleProvider {
                hiddenProvidersState
            } else {
                providerSections
            }

            Divider()
            footer
        }
        .frame(width: 340)
        // The suite skin (Settings › Display › Appearance). Retro stays
        // still here (no sweep): the popover is a glance surface.
        .themeRoot(brand: .visualizer, allowsSweep: false)
    }

    private var header: some View {
        HStack {
            ThemedBrandHeader(brand: .visualizer) { AppGlyph() }
            Spacer()
            // Suite rule (owner 2026-10-06): the gear opens the app's real
            // Settings, the dashboard window on its Settings view.
            TicToolsSettingsButton(help: String(localized: "Settings", bundle: VisualizerLocalization.bundle)) {
                openSettings()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var hiddenProvidersState: some View {
        Text(String(localized: "No providers are shown. Turn them on in the dashboard's Settings.", bundle: VisualizerLocalization.bundle))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 80)
            .padding()
    }

    private var hasVisibleProvider: Bool {
        prefs.showClaudeProvider || prefs.showCodexProvider
            || showsGLMCapacityRow || showsKimiCapacityRow
    }

    /// Plan 6 — the experimental GLM capacity row. It has no session provider
    /// section of its own (GLM execution already lives in the OpenCode lane), so
    /// the row is driven purely by the observation the scanner published and its
    /// own display switch: hiding it never stops the connector, and it never
    /// invents a provider section.
    private var showsGLMCapacityRow: Bool {
        (scanner.glmCapacityObservation?.rendersAnyPercentage(now: Date()) == true
            || !quotaHistoryRows(provider: "glm").isEmpty)
            && prefs.connectorRowVisible(for: .glm)
    }

    /// Plan 14 — the opt-in Kimi capacity row. Same rule as the GLM sibling:
    /// driven purely by the published observation and its own display switch.
    private var showsKimiCapacityRow: Bool {
        (scanner.kimiCapacityObservation?.rendersAnyPercentage(now: Date()) == true
            || !quotaHistoryRows(provider: "kimi").isEmpty)
            && prefs.connectorRowVisible(for: .kimi)
    }

    /// One block per provider: a single header naming the provider (which is
    /// also the session disclosure), its limit bars, then — only after an
    /// explicit click — its session rows. The provider is named once; the limit
    /// bars below it carry no second provider label. The blocks follow the
    /// saved provider order; Hermes and OpenCode have no block here.
    private var providerSections: some View {
        let visible = providerOrder.items.filter { item in
            switch item {
            case .claude: return prefs.showClaudeProvider
            case .codex: return prefs.showCodexProvider
            // Hide in Settings › Display › Sections hides it here too (#72).
            case .otherPlans: return prefs.otherPlansVisibility != .hide && (showsGLMCapacityRow || showsKimiCapacityRow)
            case .hermes, .opencode, .antigravity: return false
            }
        }
        return VStack(spacing: 0) {
            ForEach(visible) { item in
                if item != visible.first {
                    Divider()
                        .padding(.horizontal, 16)
                }
                switch item {
                case .claude:
                    providerSection(
                        title: "Claude",
                        sessions: scanner.sessions,
                        provider: .claude,
                        rateLimits: scanner.sharedRateLimits,
                        isShowingSessions: $showClaudeSessions
                    )
                case .codex:
                    providerSection(
                        title: "Codex",
                        sessions: scanner.codexSessions,
                        provider: .codex,
                        rateLimits: scanner.sharedCodexRateLimits,
                        isShowingSessions: $showCodexSessions
                    )
                case .otherPlans:
                    connectorLimitsSection
                case .hermes, .opencode, .antigravity:
                    EmptyView()
                }
            }
        }
        .padding(.vertical, 8)
        // Owner (1.5.18): one pair of Retro corner brackets frames the whole
        // provider limits block (Claude, Codex, other plans), not one row.
        .hudBrackets(horizontal: 5, vertical: 2)
    }

    /// Quota is the first glanceable surface. Activity sources are a separate
    /// axis: Hermes/OpenCode may run work, but only Claude, Codex, GLM and Kimi
    /// own subscription-limit windows. GLM and Kimi have no session section, so
    /// their capacity rows are one "Other plans" block in the provider order.
    @ViewBuilder
    private var connectorLimitsSection: some View {
        if showsGLMCapacityRow || showsKimiCapacityRow {
            if let observation = scanner.glmCapacityObservation,
               observation.rendersAnyPercentage(now: Date()),
               prefs.connectorRowVisible(for: .glm) {
                RateLimitsView(rateLimits: nil, provider: .opencode, connector: observation)
            }
            if let observation = scanner.kimiCapacityObservation,
               observation.rendersAnyPercentage(now: Date()),
               prefs.connectorRowVisible(for: .kimi) {
                RateLimitsView(rateLimits: nil, provider: .opencode, connector: observation)
            }
            QuotaHistoryRowsView(rows: quotaHistoryRows(provider: "glm") + quotaHistoryRows(provider: "kimi"))
        }
    }

    private func quotaHistoryRows(provider: String) -> [QuotaHistoryPresentation] {
        QuotaHistoryRowsView.visibleRows(scanner.displayedQuotaHistory, provider: provider, prefs: prefs)
    }

    private func providerSection(
        title: String,
        sessions: [ClaudeSession],
        provider: SessionProvider,
        rateLimits: RateLimits?,
        isShowingSessions: Binding<Bool>
    ) -> some View {
        let visible = Array(recentSessions(sessions).prefix(maxVisibleSessions(for: provider)))
        let overflow = max(sessions.count - visible.count, 0)
        let history = quotaHistoryRows(provider: provider == .claude ? "claude" : "codex")

        return VStack(spacing: 0) {
            providerHeader(
                title: title,
                sessionCount: sessions.count,
                isShowingSessions: isShowingSessions,
                rateLimits: rateLimits,
                peerRateLimits: provider == .claude ? scanner.sharedClaudePeerRateLimits : scanner.sharedCodexPeerRateLimits,
                provider: provider,
                // #115: same rule as the dashboard heading: only another
                // machine's Codex account row carries the badge.
                peerAccountShown: provider == .codex && !scanner.displayedCodexQuotaAccounts.isEmpty
                    && scanner.displaysPeerOnlyCodexAccount
            )
            .padding(.horizontal, 16)

            // The same customizable 5h / weekly / Fable · weekly rows as the dashboard.
            if provider == .codex && !scanner.displayedCodexQuotaAccounts.isEmpty {
                CodexQuotaAccountsView(values: scanner.displayedCodexQuotaAccounts, peerLabel: scanner.codexQuotaAccountLabel,
                                       localAccounts: scanner.codexLocalQuotaAccounts)
            } else {
                RateLimitsView(
                    rateLimits: rateLimits,
                    provider: provider,
                    signedOut: provider == .claude && scanner.claudeQuotaSignedOut && history.isEmpty,
                    peerRateLimits: provider == .claude ? scanner.sharedClaudePeerRateLimits : nil,
                    peerLabel: provider == .claude ? scanner.claudeQuotaAccountLabel : scanner.codexQuotaAccountLabel,
                    history: history
                )
            }
            if provider == .claude {
                ForEach(Array(scanner.otherClaudeQuotaAccounts.enumerated()), id: \.offset) { _, account in
                    RateLimitsView(rateLimits: account.limits, provider: .claude, providerLabel: account.label)
                }
            }

            if isShowingSessions.wrappedValue, !sessions.isEmpty {
                sessionRows(visible)
                providerOverflowRow(overflow: overflow)
            }
        }
    }

    /// The provider's name on the left; the whole row toggles its sessions.
    private func providerHeader(
        title: String,
        sessionCount: Int,
        isShowingSessions: Binding<Bool>,
        rateLimits: RateLimits? = nil,
        peerRateLimits: RateLimits? = nil,
        provider: SessionProvider = .claude,
        peerAccountShown: Bool = false
    ) -> some View {
        Button {
            guard sessionCount > 0 else { return }
            withAnimation(.snappy(duration: 0.15)) {
                isShowingSessions.wrappedValue.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .themedText(.heading, standard: .panelTitle)
                    .foregroundStyle(.secondary)
                if peerAccountShown {
                    PeerTag(label: scanner.codexQuotaAccountLabel, compact: true, accessibilityText: scanner.codexQuotaAccountLabel)
                } else {
                    QuotaPeerTag(label: provider == .claude ? scanner.claudeQuotaAccountLabel : scanner.codexQuotaAccountLabel, rateLimits: rateLimits, peerRateLimits: peerRateLimits, provider: provider, compact: true,
                                 quotaClock: scanner.quotaClockTick)
                }
                Spacer()
                if sessionCount == 0 {
                    Text(String(localized: "No sessions", bundle: VisualizerLocalization.bundle))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(isShowingSessions.wrappedValue
                         ? String(localized: "Hide sessions", bundle: VisualizerLocalization.bundle)
                         : VisualizerLocalization.format("Show %@ session%@", VisualizerLocalization.argument(sessionCount), VisualizerLocalization.argument(sessionCount == 1 ? "" : "s")))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Image(systemName: isShowingSessions.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .padding(.top, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            isShowingSessions.wrappedValue
                ? VisualizerLocalization.format("Hide %@ sessions", VisualizerLocalization.argument(title))
                : VisualizerLocalization.format("Show %@ sessions", VisualizerLocalization.argument(title))
        )
        .accessibilityValue("\(sessionCount)")
    }

    private func sessionRows(_ sessions: [ClaudeSession]) -> some View {
        VStack(spacing: 2) {
            ForEach(sessions) { session in
                SessionRowView(
                    session: session,
                    navigation: navigation,
                    openDashboard: openDashboard
                )
                .padding(.horizontal, 16)
                if session.id != sessions.last?.id {
                    Divider()
                        .padding(.horizontal, 16)
                }
            }
        }
    }

    @ViewBuilder
    private func providerOverflowRow(overflow: Int) -> some View {
        if overflow > 0 {
            Divider().padding(.horizontal, 16)
            Button {
                openDashboard()
            } label: {
                Text(VisualizerLocalization.format("%@ more in Dashboard", VisualizerLocalization.argument(overflow)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var footer: some View {
        HStack(spacing: 0) {
            TicToolsFooterLink(String(localized: "Dashboard", bundle: VisualizerLocalization.bundle)) {
                openDashboard()
            }
            Spacer()

            // The web dashboard opener the owner missed (s127): always shown,
            // offline state on the glyph.
            WebDashboardButton(services: services)
                .padding(.trailing, 8)

            TicToolsFooterLink(String(localized: "Quit", bundle: VisualizerLocalization.bundle)) {
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    /// Closes the panel first, then brings the dashboard forward — the same
    /// path as Settings, so both buttons behave alike.
    private func openDashboard() {
        MenuBarPanelCloser.shared.closeNow()
        openWindow(id: "detail")
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    /// Closes the panel first, then brings the dashboard forward on Settings.
    private func openSettings() {
        MenuBarPanelCloser.shared.closeNow()
        navigation.requestSettings()
        openWindow(id: "detail")
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    private func recentSessions(_ sessions: [ClaudeSession]) -> [ClaudeSession] {
        sessions.sorted {
            let lhsDate = $0.jsonlLastModifiedAt ?? $0.startedAt
            let rhsDate = $1.jsonlLastModifiedAt ?? $1.startedAt
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            if $0.currentTaskIsActive != $1.currentTaskIsActive { return $0.currentTaskIsActive }
            return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    /// Hard cap of 4 visible session rows TOTAL (height discipline — the
    /// popover is a plain VStack under a screen-height cap): with both provider
    /// disclosures open each gets the 2 most-recent rows; a provider whose
    /// sibling is collapsed or hidden can use all 4 slots. A flat 4-per-provider
    /// cap let both sections stack 8 rows.
    private func maxVisibleSessions(for provider: SessionProvider) -> Int {
        let otherSectionShowsSessions: Bool
        switch provider {
        case .claude:
            otherSectionShowsSessions = prefs.showCodexProvider && showCodexSessions
        default:
            otherSectionShowsSessions = prefs.showClaudeProvider && showClaudeSessions
        }
        return otherSectionShowsSessions ? 2 : 4
    }
}
