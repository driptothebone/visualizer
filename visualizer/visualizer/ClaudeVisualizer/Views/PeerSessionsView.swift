import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// A full dashboard row for a session exported by another Mac.
///
/// The renderer intentionally accepts `PeerSession`, never `ClaudeSession`. That
/// keeps remote data out of local notifications, hooks, weekly totals, and state
/// exports while allowing it to share the local rows' visual hierarchy.
struct PeerSessionRowView: View {
    let session: PeerSession
    let now: Date
    let peerLabel: String
    var profileExpanded: Bool? = nil

    @State private var isExpanded = false
    @State private var showAgents = false
    @State private var showTools = false

    // Injectable initial disclosure state also supports isolated headless layout tests.
    init(session: PeerSession, now: Date, peerLabel: String, profileExpanded: Bool? = nil,
         initiallyExpanded: Bool = false, agentsExpanded: Bool = false, toolsExpanded: Bool = false) {
        self.session = session
        self.now = now
        self.peerLabel = peerLabel
        self.profileExpanded = profileExpanded
        _isExpanded = State(initialValue: initiallyExpanded)
        _showAgents = State(initialValue: agentsExpanded)
        _showTools = State(initialValue: toolsExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: toggleExpanded) {
                HStack(spacing: 6) {
                    Image(systemName: (profileExpanded ?? isExpanded) ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Text(session.name)
                        .help(session.hermesConversation?.title ?? session.name)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                        // The working directory is reference detail, not a row.
                        .help(session.cwd.map { "\(session.name)\n\($0)" } ?? session.name)
                    PeerTag(label: peerLabel)
                    if session.goalActive == true {
                        Image(systemName: "target")
                            .font(.caption2)
                            .foregroundStyle(accomplishedGold)
                            .help(session.goalObjective.map { VisualizerLocalization.format("Goal: %@", VisualizerLocalization.argument($0)) } ?? String(localized: "Goal active", bundle: VisualizerLocalization.bundle))
                    }
                    if workingChildCount > 0 {
                        countChip(systemImage: "person.fill", count: workingChildCount)
                    }
                    if (session.shellCount ?? 0) > 0 {
                        countChip(systemImage: "terminal", count: session.shellCount ?? 0)
                    }
                    if (session.monitorCount ?? 0) > 0 {
                        countChip(systemImage: "eye", count: session.monitorCount ?? 0)
                    }
                    Spacer(minLength: 4)
                    if profileExpanded != nil, let time = session.timestamps?.lastActiveAt {
                        // #177 D: wakes at local midnight only.
                        SessionDisplayClock(dayLabels: [time]) { now in
                            Text(RecentEventTimestampFormatter.string(time, now: now))
                                .font(.caption).foregroundStyle(.secondary).fixedSize()
                        }
                    } else if let active = session.activeSeconds {
                        HStack(spacing: 4) {
                            Image(systemName: "bolt.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(formatDuration(active))
                                .font(.system(.caption, design: .monospaced))
                                .fontWeight(.medium)
                            if let wallDuration {
                                Text("/ \(formatDuration(wallDuration))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else if let wallDuration {
                        Text(formatDuration(wallDuration))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? VisualizerLocalization.format("Collapse remote %@ session", VisualizerLocalization.argument(session.name)) : VisualizerLocalization.format("Expand remote %@ session", VisualizerLocalization.argument(session.name)))

            Button(action: toggleExpanded) {
                VStack(alignment: .leading, spacing: 6) {
                    operationalStatusLine
                    if let fraction = session.contextFraction {
                        ThemedContextProgress(value: clamped(fraction), tint: contextColor)
                        HStack {
                            if let used = session.contextUsed {
                                Text(formatTokens(used))
                                    .font(.system(.caption, design: .monospaced))
                            }
                            if let limit = session.contextLimit {
                                Text("/")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(formatTokens(limit))
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text((session.contextCapacitySource == .estimated ? String(localized: "Est.", bundle: VisualizerLocalization.bundle) + " " : "") + "\(Int(clamped(fraction) * 100))%")
                                .help(session.contextCapacitySource == .estimated ? String(localized: "Estimated context capacity — registered model maximum, not an observed session limit", bundle: VisualizerLocalization.bundle) : "")
                                .font(.system(.caption, design: .monospaced))
                                .fontWeight(.medium)
                                .foregroundStyle(contextColor)
                            if let model = session.model, !model.isEmpty {
                                Text("·").foregroundStyle(.secondary)
                                Text(session.fallbackPrefix + ModelDisplayName.shortName(for: model))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            if let cost = session.costs?.totalUSD, cost > 0 {
                                Text("·").foregroundStyle(.secondary)
                                Text(formatCost(cost))
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    // Another Mac runs OpenCode while this Mac
                                    // watches: a peer amount from that lane is
                                    // the PROVIDER'S own report, so the cell
                                    // names it as one instead of letting a bare
                                    // dollar figure read as proven spend.
                                    .help(OpenCodeSessionRules.Money.costCellLabel(peerProvider: session.provider) + " " + CostEstimateCopy.help)
                            }
                        }
                    } else if session.provider == "codex", !session.isDead {
                        Text((session.contextUsed.map { "\(formatTokens($0)) tokens · " } ?? "") + String(localized: "Context capacity unavailable", bundle: VisualizerLocalization.bundle))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if !session.isDead, let model = session.model, !model.isEmpty {
                        // No context reading yet: the model is the one useful
                        // fact. A retained-dead snapshot adds nothing beyond
                        // the "Ended" status line above.
                        Text(session.fallbackPrefix + ModelDisplayName.shortName(for: model))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(session.routing?.summary ?? model)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                expandedDetails
            }
        }
        .padding(.vertical, 6)
    }

    private var operationalStatusLine: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(statusColor)
                .frame(width: 6, height: 6)
            Text(operationalLabel)
                .font(.caption)
                .fontWeight(runElapsed == nil ? .regular : .medium)
                .foregroundStyle(statusColor)
            if let elapsed = runElapsed {
                Text("·")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(elapsed)
                    .font(.system(.caption, design: .monospaced))
                    .fontWeight(.medium)
                    .foregroundStyle(statusColor)
            }
        }
    }

    private var expandedDetails: some View {
        VStack(alignment: .leading, spacing: 7) {
            // P6: where it ran is the machine tag, the tool is the lane and the
            // model is on the row; route and backend are their own lines, each
            // only when the peer read it (never filled from the tool or model).
            // Same "Route"/"Provider" words as the local Hermes runtime rows.
            if session.onLinuxPeer, let route = session.route, !route.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                detailLine(icon: "arrow.triangle.branch", title: String(localized: "Route", bundle: VisualizerLocalization.bundle), value: route)
            }
            if session.onLinuxPeer, let backend = session.backendProvider {
                detailLine(icon: "server.rack", title: String(localized: "Provider", bundle: VisualizerLocalization.bundle), value: backend)
            }
            if let objective = session.goalObjective, !objective.isEmpty {
                detailLine(icon: "target", title: String(localized: "Goal", bundle: VisualizerLocalization.bundle), value: objective)
            }
            if let children = session.children, !children.isEmpty {
                collapsibleSection(
                    title: VisualizerLocalization.format("Agents (%@ active / %@ shown)", VisualizerLocalization.argument(workingChildCount), VisualizerLocalization.argument(children.count)),
                    icon: "cpu.fill", isOpen: $showAgents
                ) {
                    ForEach(children) { child in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(child.isWorking ? Color.blue : Color.gray)
                                    .frame(width: 5, height: 5)
                                Text(child.displayName ?? child.id)
                                    .font(.caption2)
                                    .lineLimit(1)
                                Text(childStatusLabel(child))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                if let role = child.role {
                                    Text(role)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                if let model = child.model, !model.isEmpty {
                                    Text("·").foregroundStyle(.tertiary)
                                    Text(ModelDisplayName.shortName(for: model))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .help(model)
                                }
                            }
                            if child.tokens?.total != nil || child.toolCallCount != nil {
                                HStack(spacing: 12) {
                                    if let total = child.tokens?.total {
                                        miniStat(icon: "text.bubble", text: "\(formatTokens(total)) tokens")
                                    }
                                    if let calls = child.toolCallCount {
                                        miniStat(icon: "wrench", text: "\(calls) calls")
                                    }
                                }
                                .lineLimit(1)
                            }
                            if let tools = child.toolCounts, !tools.isEmpty {
                                Text(tools.keys.sorted().map { "\($0): \(tools[$0]!)" }.joined(separator: " · "))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            if let active = child.activeTools, !active.isEmpty {
                                detailLine(icon: "wrench.fill", title: String(localized: "Active", bundle: VisualizerLocalization.bundle), value: active.joined(separator: " · "))
                            }
                        }
                        .padding(.leading, 12)
                    }
                }
            }
            if !(session.toolCounts ?? [:]).isEmpty || !(session.activeTools ?? []).isEmpty {
                collapsibleSection(
                    title: String(localized: "Tools", bundle: VisualizerLocalization.bundle),
                    icon: "wrench", isOpen: $showTools
                ) {
                    if let active = session.activeTools, !active.isEmpty {
                        detailLine(icon: "wrench.fill", title: String(localized: "Active", bundle: VisualizerLocalization.bundle), value: active.joined(separator: " · "))
                    }
                    ForEach((session.toolCounts ?? [:]).keys.sorted(), id: \.self) { name in
                        HStack {
                            Text(name).lineLimit(1).truncationMode(.tail)
                            Spacer()
                            Text("\(session.toolCounts?[name] ?? 0)")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption2)
                    }
                }
            }
            HStack(spacing: 12) {
                if let total = session.tokens?.total {
                    miniStat(icon: "text.bubble", text: "\(formatTokens(total)) tokens")
                }
                if let calls = session.toolCallCount {
                    miniStat(icon: "wrench", text: "\(calls) calls")
                }
                if let role = session.role, !role.isEmpty {
                    miniStat(icon: "person.crop.circle", text: role)
                }
            }
        }
        .padding(.leading, 12)
        .padding(.top, 4)
    }

    private func collapsibleSection<Content: View>(
        title: String, icon: String, isOpen: Binding<Bool>,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Button {
                withAnimation(.snappy(duration: 0.15)) { isOpen.wrappedValue.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isOpen.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8))
                        .foregroundStyle(.tertiary)
                        .frame(width: 8)
                    Image(systemName: icon)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(title)
                        .themedText(.heading, standard: .panelTitle)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: 8)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isOpen.wrappedValue
                ? VisualizerLocalization.format("Collapse %@", VisualizerLocalization.argument(title))
                : VisualizerLocalization.format("Expand %@", VisualizerLocalization.argument(title)))
            if isOpen.wrappedValue { content().padding(.leading, 12) }
        }
        .padding(.leading, 12)
        .padding(.top, 4)
    }

    private func detailLine(icon: String, title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 11)
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    private func miniStat(icon: String, text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 9))
            Text(text).font(.system(.caption2, design: .monospaced))
        }
        .foregroundStyle(.secondary)
    }

    private func countChip(systemImage: String, count: Int) -> some View {
        HStack(spacing: 2) {
            Image(systemName: systemImage).font(.system(size: 9))
            Text("\(count)").font(.system(.caption2, design: .monospaced))
        }
        .foregroundStyle(.secondary)
    }

    private func childStatusLabel(_ child: PeerChild) -> String {
        switch child.status {
        case "working": return String(localized: "Working", bundle: VisualizerLocalization.bundle)
        case "available": return String(localized: "Available", bundle: VisualizerLocalization.bundle)
        case "dead": return String(localized: "Ended", bundle: VisualizerLocalization.bundle)
        default: return String(localized: "Status unknown", bundle: VisualizerLocalization.bundle)
        }
    }

    private var workingChildCount: Int {
        (session.children ?? []).filter(\.isWorking).count
    }

    private var operationalLabel: String {
        if session.isDead { return String(localized: "Ended", bundle: VisualizerLocalization.bundle) }
        switch PeerRules.operationalAvailability(session) {
        case .working:
            return String(localized: "Working", bundle: VisualizerLocalization.bundle)
        case .available:
            // #11: the tool's own lifecycle (a T3 Antigravity thread waiting
            // on an approval, completed, failed or idle) refines "Available".
            if let lifecycle = PeerRules.lifecycleLabel(session) { return VisualizerLocalization.text(lifecycle) }
            guard session.operationalState?.lowercased() == "agentsworking" else {
                return String(localized: "Available", bundle: VisualizerLocalization.bundle)
            }
            if workingChildCount > 0 {
                return VisualizerLocalization.format("Available · %@ agent%@ working", VisualizerLocalization.argument(workingChildCount), VisualizerLocalization.argument(workingChildCount == 1 ? "" : "s"))
            }
            // Same words as local rows (`OperationalRules.availableBusyDetail`).
            let background = (session.shellCount ?? 0) + (session.monitorCount ?? 0)
            return background > 0
                ? VisualizerLocalization.format("Available · %@ background task%@", VisualizerLocalization.argument(background), VisualizerLocalization.argument(background == 1 ? "" : "s"))
                : String(localized: "Available · background work", bundle: VisualizerLocalization.bundle)
        case .unavailable:
            // Unknown must never claim to be resting.
            return String(localized: "Status unknown", bundle: VisualizerLocalization.bundle)
        }
    }

    private var statusColor: Color {
        if session.isDead { return deadTint }
        switch PeerRules.operationalAvailability(session) {
        case .working:
            return ClaudeSession.OperationalBadge.working.tint
        case .available:
            return session.operationalState?.lowercased() == "agentsworking"
                ? ClaudeSession.OperationalBadge.availableWorkersWorking.tint
                : ClaudeSession.OperationalBadge.available.tint
        case .unavailable:
            return Color.secondary
        }
    }

    private var contextColor: Color {
        if session.provider == "codex", session.contextFraction == nil { return .secondary }
        switch PeerRules.healthBand(session.healthPhase) {
        case "fresh": return Severity.ok.color
        case "warm": return Severity.elevated.color
        case "heavy": return Severity.high.color
        case "critical": return Severity.critical.color
        default: return usageSeverity(percent: (session.contextFraction ?? 0) * 100).color
        }
    }

    private var wallDuration: TimeInterval? {
        guard let started = session.timestamps?.startedAt else { return nil }
        return max(0, now.timeIntervalSince(started))
    }

    private var runElapsed: String? {
        guard let start = session.runTimerStart else { return nil }
        let seconds = now.timeIntervalSince(start)
        guard seconds >= 0, seconds < 24 * 60 * 60 else { return nil }
        return formatDuration(seconds)
    }

    private func toggleExpanded() {
        withAnimation(.snappy(duration: 0.15)) { isExpanded.toggle() }
    }

    private func clamped(_ value: Double) -> Double { min(max(value, 0), 1) }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        ClaudeSession.formatDuration(max(0, seconds))
    }

    private func formatTokens(_ count: Int) -> String {
        count.formatted(.number.grouping(.automatic))
    }

    private func formatCost(_ cost: Double) -> String {
        cost >= 1 ? String(format: "$%.0f", cost) : String(format: "$%.2f", cost)
    }
}

#if DEBUG
// Test-only input seam: render the same view after opening its parent without
// global events, activating the app, or reading a real peer snapshot.
extension PeerSessionRowView {
    init(session: PeerSession, now: Date, peerLabel: String, initiallyExpanded: Bool,
         agentsInitiallyExpanded: Bool = false, toolsInitiallyExpanded: Bool = false) {
        self.session = session
        self.now = now
        self.peerLabel = peerLabel
        self._isExpanded = State(initialValue: initiallyExpanded)
        self._showAgents = State(initialValue: agentsInitiallyExpanded)
        self._showTools = State(initialValue: toolsInitiallyExpanded)
    }
}
#endif

/// Compact-mode counterpart with the same columns as `CompactSessionRowView`.
struct CompactPeerSessionRowView: View {
    let session: PeerSession
    let now: Date
    let peerLabel: String
    var profileExpanded: Bool? = nil

    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        HStack(spacing: 8) {
            providerMark
            Circle().fill(statusColor).frame(width: 7, height: 7).frame(width: 10)
            if let profileExpanded {
                Image(systemName: profileExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption2).foregroundStyle(.secondary).frame(width: 8)
            }
            Text(session.name)
                .help(session.hermesConversation?.title ?? session.name)
                .font(.system(.caption, design: .rounded))
                .fontWeight(.semibold)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
            // Icon-only machine marker: every peer row still carries its origin
            // (same repo names run on both Macs), but the machine name lives in
            // the tooltip so it never squeezes the session name.
            PeerTag(label: peerLabel, compact: true)
            modelBadge
                .frame(width: CompactRowLayout.modelWidth, alignment: .trailing)
            contextBar.frame(width: CompactRowLayout.barWidth, height: 5)
            Text(percentText)
                .font(.system(.caption2, design: .monospaced))
                .fontWeight(.semibold)
                .foregroundStyle(contextColor)
                .frame(width: CompactRowLayout.percentWidth, alignment: .trailing)
            agentBadge.frame(width: CompactRowLayout.agentsWidth, alignment: .trailing)
            Text(activityText)
                .font(session.runTimerStart == nil ? .caption2 : .system(.caption2, design: .monospaced))
                .fontWeight(session.runTimerStart == nil ? .regular : .medium)
                .foregroundStyle(session.runTimerStart == nil ? Color.secondary : Color.blue)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(width: CompactRowLayout.activityWidth, alignment: .trailing)
        }
        .frame(height: 30)
        .contentShape(Rectangle())
        .help(compactHelp)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(VisualizerLocalization.format("Remote %@ on %@, %@, %@ context", VisualizerLocalization.argument(session.name), VisualizerLocalization.argument(peerLabel), VisualizerLocalization.argument(statusText), VisualizerLocalization.argument(percentText)))
    }

    private var statusText: String {
        if session.isDead { return String(localized: "Ended", bundle: VisualizerLocalization.bundle) }
        switch PeerRules.operationalAvailability(session) {
        case .working: return String(localized: "Working", bundle: VisualizerLocalization.bundle)
        case .available:
            // #11: the tool's own lifecycle refines "Available".
            if let lifecycle = PeerRules.lifecycleLabel(session) { return VisualizerLocalization.text(lifecycle) }
            return String(localized: "Available", bundle: VisualizerLocalization.bundle)
        case .unavailable: return String(localized: "Status unknown", bundle: VisualizerLocalization.bundle)
        }
    }

    private var compactHelp: String {
        var context = "context \(percentText)"
        if !tokensText.isEmpty { context += " (\(tokensText))" }
        var text = "\(session.name) on \(peerLabel) — \(statusText), \(context)"
        // The backend is its own fact (P6), shown only when the peer read it.
        if session.onLinuxPeer, let backend = session.backendProvider {
            text += "\n" + String(localized: "Provider", bundle: VisualizerLocalization.bundle) + ": " + backend
        }
        if let cwd = session.cwd, !cwd.isEmpty { text += "\n\(cwd)" }
        if session.hermesConversation?.kind == .unresolved {
            text += "\n" + String(localized: "Ancestry unavailable", bundle: VisualizerLocalization.bundle)
        }
        return text
    }

    private var providerMark: some View {
        let provider = session.provider?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let style: (mark: String, color: Color)
        switch provider {
        case "claude": style = ("C", claudeMark)
        case "codex": style = ("X", codexMark)
        case "hermes": style = ("H", .indigo)
        // Another Mac runs OpenCode while this Mac watches: without this case an
        // OpenCode peer row fell through to the Claude mark and read as a
        // provider this Mac actually runs. Same identity hue as the app's local
        // OpenCode rows and the browser dashboard.
        case "opencode": style = ("O", openCodeMark)
        // Issue #11: another machine's T3 Antigravity rows; a neutral mark,
        // never Claude's.
        case "antigravity": style = ("A", .gray)
        default: style = ("C", claudeMark)
        }
        return Text(style.mark)
            .font(.system(size: 10, weight: .bold, design: .rounded))
            .foregroundStyle(style.color)
            .frame(width: 18, height: 18)
            .background(style.color.opacity(0.16))
            .clipShape(RoundedRectangle(cornerRadius: 3))
    }

    private var contextBar: some View {
        // Same unfocused desaturation as the local compact row directly
        // above — a peer bar staying green while its neighbors gray out
        // read as a different kind of data. Retro draws square blocks (s127).
        ThemedMeterBar(fraction: fraction, color: contextColor)
            .opacity(session.provider == "codex" && session.contextFraction == nil ? 0 : 1)
    }

    /// Same model column as `CompactSessionRowView.modelBadge` (62pt, 9pt
    /// rounded). Peer exports carry no effort field, so this is always the
    /// bare model; an unreported model renders nothing.
    @ViewBuilder
    private var modelBadge: some View {
        if let model = session.model, !model.isEmpty {
            let short = ModelDisplayName.shortName(for: model)
            if !short.isEmpty {
                Text(session.routing?.onFallback == true ? "FB \u{00B7} \(short)" : short)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(session.routing?.summary ?? model)
            } else {
                Text("")
            }
        } else {
            Text("")
        }
    }

    @ViewBuilder
    private var agentBadge: some View {
        let count = (session.children ?? []).filter(\.isWorking).count
        if count > 0 {
            HStack(spacing: 3) {
                Image(systemName: "person.fill").font(.system(size: 9))
                Text("\(count)").font(.system(.caption2, design: .monospaced))
            }
            .foregroundStyle(.secondary)
        } else {
            Text("")
        }
    }

    private var fraction: Double { min(max(session.contextFraction ?? 0, 0), 1) }
    private var percentText: String { session.contextFraction == nil ? "--" : (session.contextCapacitySource == .estimated ? String(localized: "Est.", bundle: VisualizerLocalization.bundle) + " " : "") + "\(Int(fraction * 100))%" }
    private var tokensText: String { session.contextUsed.map(formatTokensCompact) ?? "" }
    private var activityText: String {
        if profileExpanded != nil, let time = session.timestamps?.lastActiveAt {
            return time.formatted(.dateTime.hour().minute())
        }
        if let start = session.runTimerStart {
            return CompactRowLayout.duration(now.timeIntervalSince(start)) ?? ""
        }
        if session.isDead { return VisualizerLocalization.text("ended") }
        // Status unknown: the grey dot and tooltip carry it; no "n/a" code.
        guard PeerRules.operationalAvailability(session) == .available else { return "" }
        // #11: the tool's own lifecycle refines "Available".
        if let lifecycle = PeerRules.lifecycleLabel(session) { return VisualizerLocalization.text(lifecycle) }
        return String(localized: "Available", bundle: VisualizerLocalization.bundle)
    }
    private var statusColor: Color {
        if session.isDead { return deadTint }
        switch PeerRules.operationalAvailability(session) {
        case .working:
            return ClaudeSession.OperationalBadge.working.tint
        case .available:
            return session.operationalState?.lowercased() == "agentsworking"
                ? ClaudeSession.OperationalBadge.availableWorkersWorking.tint
                : ClaudeSession.OperationalBadge.available.tint
        case .unavailable:
            return Color.secondary
        }
    }
    private var contextColor: Color {
        if session.provider == "codex", session.contextFraction == nil { return .secondary }
        switch PeerRules.healthBand(session.healthPhase) {
        case "fresh": return .green
        case "warm": return .yellow
        case "heavy": return .orange
        case "critical": return .red
        default: return usageSeverity(percent: fraction * 100).color
        }
    }
    private func formatTokensCompact(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.0fK", Double(count) / 1_000) }
        return "\(count)"
    }
}

private extension PeerSession {
    /// "Fallback · " while the peer's Hermes profile runs on a configured
    /// fallback (s129) — plain text, like the local row.
    var fallbackPrefix: String {
        routing?.onFallback == true ? "Fallback · " : ""
    }
}
