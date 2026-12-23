import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// Expanded session row for the detail window — includes turn history and subagent list
struct DetailSessionRowView: View {
    let session: ClaudeSession
    let navigation: NavigationState
    var profileExpanded: Bool? = nil
    @State private var isExpanded = false
    @State private var showTurns = false
    @State private var showSubagents = false
    @State private var showAllAgents = false
    @State private var showCache = false
    @State private var showHooks = false
    @State private var showTools = false
    @State private var showRuntime = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Header row — tapping this toggles expand/collapse
            HStack(spacing: 6) {
                Button {
                    toggleExpanded()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: (profileExpanded ?? isExpanded) ? "chevron.down" : "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(width: 10)

                        Text(session.displayName)
                            .help(profileExpanded == nil ? session.rowFacts(shownName: session.displayName, rowShowsUsage: true) : "")
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(profileExpanded == nil ? .tail : .middle)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // The name is the one thing on this line that must stay readable.
                .layoutPriority(1)
                .accessibilityLabel(isExpanded ? VisualizerLocalization.format("Collapse %@ session", VisualizerLocalization.argument(session.displayName)) : VisualizerLocalization.format("Expand %@ session", VisualizerLocalization.argument(session.displayName)))

                // At most ONE risk marker: the most severe of a recent hook
                // block, critical context, or cache heat/velocity (heavy band
                // and up). The Alerts panel lists every one of them in words.
                SessionDisplayClock(deadlines: [session.hookExpiry].compactMap { $0 }) { now in
                    riskMarkerView(at: now)
                }
                // Agent icon — clickable, toggles agents section
                if !session.subagents.isEmpty {
                    Button {
                        withAnimation(.snappy(duration: 0.15)) {
                            isExpanded = true
                            showSubagents.toggle()
                        }
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "person.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text("\(session.subagents.count)")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .help(VisualizerLocalization.format("%@ agents (%@ active) — click to toggle", VisualizerLocalization.argument(session.subagents.count), VisualizerLocalization.argument(session.activeSubagentCount)))
                    .accessibilityLabel("\(session.displayName) agents")
                    .accessibilityValue(VisualizerLocalization.format("%@ active of %@", VisualizerLocalization.argument(session.activeSubagentCount), VisualizerLocalization.argument(session.subagents.count)))
                    .accessibilityHint(String(localized: "Toggles agent details", bundle: VisualizerLocalization.bundle))
                }

                // The gap between the name block and the timings is part of the
                // header, so it toggles too. Tapping a row must not depend on
                // hitting the chevron or a label — this is a gesture on the
                // existing Spacer rather than a Spacer inside the header Button,
                // because a greedy button label would push the hook/agent chips
                // to the right edge and change the layout.
                Spacer(minLength: 4)
                    .contentShape(Rectangle())
                    .onTapGesture { toggleExpanded() }

                // Active time vs wall clock. A Hermes profile with no local
                // timeline shows nothing here (the reason is in the status
                // tooltip) rather than a line of apology text.
                if profileExpanded != nil, let time = session.liveSnapshot.lastActivityAt {
                    // #177 D: wakes at local midnight only.
                    SessionDisplayClock(dayLabels: [time]) { now in
                        Text(RecentEventTimestampFormatter.string(time, now: now))
                            .font(.caption).foregroundStyle(.secondary).fixedSize()
                    }
                } else if showsTimeline {
                    // The live wall-clock denominator is itself a running
                    // timer even when the task is idle. Ended sessions stop.
                    SessionDisplayClock(interval: session.endedAt == nil ? 3 : nil) { now in
                        Button {
                            toggleExpanded()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "bolt.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(session.activeTimeString)
                                    .font(.system(.caption, design: .monospaced))
                                    .fontWeight(.medium)
                                Text("/ \(ClaudeSession.formatDuration(session.duration(at: now)))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .lineLimit(1)
                            .fixedSize()
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Active time / time since the session started", bundle: VisualizerLocalization.bundle))
                        .accessibilityLabel(isExpanded ? VisualizerLocalization.format("Collapse %@ session", VisualizerLocalization.argument(session.displayName)) : VisualizerLocalization.format("Expand %@ session", VisualizerLocalization.argument(session.displayName)))
                    }
                }
            }

            // Active task + context area — also tappable for expand/collapse
            Button {
                toggleExpanded()
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    // Operational state — always rendered so the row height never changes
                    operationalStatusLine

                    // Context window. Rows with no context reading (idle
                    // Hermes/OpenCode) already carry their model on the status
                    // line above, so they add no second line here.
                    if let usage = session.usage, usage.contextUsageFraction != nil {
                        ThemedContextProgress(value: usage.usageFraction, tint: progressColor())

                        HStack(spacing: 4) {
                            Text(shortTokens(usage.contextWindowUsed))
                                .font(.system(.caption, design: .monospaced))
                            Text("/ \(shortTokens(usage.contextWindowLimit))")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 6)
                            Text((session.contextCapacitySource == .estimated ? String(localized: "Est.", bundle: VisualizerLocalization.bundle) + " " : "") + "\(Int(usage.usageFraction * 100))%")
                                .font(.system(.caption, design: .monospaced))
                                .fontWeight(.medium)
                                .foregroundStyle(progressColor())
                                .help(session.healthTooltip)
                            Text("\u{00B7}")
                                .foregroundStyle(.secondary)
                            Text(ModelDisplayName.shortName(for: usage.model)
                                 + (usage.effort.map { " \u{00B7} \($0)" } ?? ""))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if session.provider == .claude {
                                Text("\u{00B7}")
                                    .foregroundStyle(.secondary)
                                Text(session.hasCompleteCost ? formatCost(session.estimatedCostUSD)
                                     : UsagePricingResolution.unpricedLabel(Int64(session.unpricedTokens)) ?? VisualizerLocalization.text("No price"))
                                    .help(CostEstimateCopy.help)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .help(VisualizerLocalization.format("%@ of %@ context tokens", VisualizerLocalization.argument(formatTokens(usage.contextWindowUsed)), VisualizerLocalization.argument(formatTokens(usage.contextWindowLimit))))
                    } else if let usage = session.usage {
                        Text("\(shortTokens(usage.contextWindowUsed)) tokens · \(String(localized: "Context capacity unavailable", bundle: VisualizerLocalization.bundle))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help(session.healthTooltip)
                    } else if session.provider == .codex {
                        Text(String(localized: "Context capacity unavailable", bundle: VisualizerLocalization.bundle))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? VisualizerLocalization.format("Collapse %@ session", VisualizerLocalization.argument(session.displayName)) : VisualizerLocalization.format("Expand %@ session", VisualizerLocalization.argument(session.displayName)))

            // Expanded sections — each independently collapsible
            if isExpanded {
                if session.provider == .hermes {
                    collapsibleSection(
                        title: String(localized: "Runtime", bundle: VisualizerLocalization.bundle),
                        icon: "cpu",
                        isOpen: $showRuntime,
                        summary: hermesRuntimeSummary
                    ) {
                        hermesRuntimeContent
                    }
                }

                // Turn history
                if !session.turns.isEmpty {
                    collapsibleSection(
                        title: VisualizerLocalization.format("Turns (%@)", VisualizerLocalization.argument(session.turns.count)),
                        icon: "arrow.triangle.2.circlepath",
                        isOpen: $showTurns,
                        summary: turnSummaryText
                    ) {
                        turnHistoryContent
                    }
                }

                // Subagents
                if !session.subagents.isEmpty {
                    collapsibleSection(
                        title: VisualizerLocalization.format("Agents (%@ active / %@ total)", VisualizerLocalization.argument(session.activeSubagentCount), VisualizerLocalization.argument(session.subagents.count)),
                        icon: "cpu.fill",
                        isOpen: $showSubagents,
                        summary: nil
                    ) {
                        subagentContent
                    }
                }

                // Cache breakdown
                if session.totalCacheCreation > 0 || session.totalCacheRead > 0 {
                    collapsibleSection(
                        title: session.provider == .codex ? "Cached input" : "Cache",
                        icon: "memorychip.fill",
                        isOpen: $showCache,
                        summary: session.provider == .codex
                            ? "\(formatTokensShort(session.totalCacheRead)) cached"
                            : "\(formatTokensShort(session.totalCacheCreation)) created"
                    ) {
                        cacheBreakdownContent
                    }
                }

                // Hook blocks
                if !session.hookBlocks.isEmpty {
                    collapsibleSection(
                        title: VisualizerLocalization.format("Hooks (%@ blocked)", VisualizerLocalization.argument(session.hookBlockCount)),
                        icon: "shield.slash.fill",
                        isOpen: $showHooks,
                        summary: nil
                    ) {
                        hookBlocksContent
                    }
                }

                // Tool breakdown
                if !session.toolCounts.isEmpty || (session.authoritativeToolCallCount ?? 0) > 0 {
                    collapsibleSection(
                        title: VisualizerLocalization.format("Tools (%@ calls)", VisualizerLocalization.argument(HermesSessionRules.displayedToolCallCount(authoritative: session.authoritativeToolCallCount, breakdown: session.toolCounts))),
                        icon: "wrench.fill",
                        isOpen: $showTools,
                        summary: session.toolCounts.sorted(by: { $0.value > $1.value }).prefix(3).map { "\($0.key): \($0.value)" }.joined(separator: " \u{00B7} ")
                    ) {
                        toolBreakdownContent
                    }
                }

                // Compaction + context velocity + tokens/turn as inline stats
                if session.compactionCount > 0 || session.contextVelocity > 0 || session.tokensPerTurn != nil {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 12) {
                            if session.compactionCount > 0 {
                                HStack(spacing: 3) {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                        .font(.system(size: 9))
                                        .foregroundStyle(.secondary)
                                    Text("\(session.compactionCount) compaction\(session.compactionCount == 1 ? "" : "s")")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if session.contextVelocity > 0 {
                                HStack(spacing: 3) {
                                    Image(systemName: "gauge.medium")
                                        .font(.system(size: 9))
                                        .foregroundStyle(.secondary)
                                    Text("+\(formatTokensShort(Int(session.contextVelocity)))/min")
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let tpt = session.tokensPerTurn {
                                HStack(spacing: 3) {
                                    Image(systemName: "text.bubble")
                                        .font(.system(size: 9))
                                        .foregroundStyle(.secondary)
                                    Text("\(formatTokensShort(tpt))/turn")
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .padding(.leading, 12)
                    .padding(.top, 4)
                }
            }
        }
        .padding(.vertical, 6)
        .onChange(of: navigation.targetSessionId) { _, newValue in
            guard newValue == session.id else { return }
            withAnimation(.snappy(duration: 0.15)) {
                isExpanded = true
                switch navigation.targetSection {
                case "hooks": showHooks = true
                case "agents": showSubagents = true
                case "turns": showTurns = true
                case "cache": showCache = true
                case "tools": showTools = true
                default: break
                }
            }
            // Clear navigation after handling
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                navigation.clear()
            }
        }
    }

    // MARK: - Collapsible Section Helper

    private func toggleExpanded() {
        withAnimation(.snappy(duration: 0.15)) {
            isExpanded.toggle()
        }
    }

    private func collapsibleSection<Content: View>(
        title: String,
        icon: String,
        isOpen: Binding<Bool>,
        summary: String?,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Button {
                withAnimation(.snappy(duration: 0.15)) {
                    isOpen.wrappedValue.toggle()
                }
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
                    if let summary {
                        Text(summary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle()) // after the padding, so the whole row clicks
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isOpen.wrappedValue ? VisualizerLocalization.format("Collapse %@", VisualizerLocalization.argument(title)) : VisualizerLocalization.format("Expand %@", VisualizerLocalization.argument(title)))

            if isOpen.wrappedValue {
                content()
                    .padding(.leading, 12)
            }
        }
        .padding(.leading, 12)
        .padding(.top, 4)
    }

    // MARK: - Turn History

    private var turnSummaryText: String {
        var parts: [String] = []
        if let last = session.lastTurnDuration { parts.append(VisualizerLocalization.format("Last: %@", VisualizerLocalization.argument(ClaudeSession.formatDuration(last)))) }
        if let best = session.longestTurnDuration { parts.append(VisualizerLocalization.format("Best: %@", VisualizerLocalization.argument(ClaudeSession.formatDuration(best)))) }
        if let avg = session.averageTurnDuration { parts.append(VisualizerLocalization.format("Avg: %@", VisualizerLocalization.argument(ClaudeSession.formatDuration(avg)))) }
        return parts.joined(separator: " \u{00B7} ")
    }

    private var turnHistoryContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(session.turns.enumerated()), id: \.offset) { idx, turn in
                HStack {
                    Text("#\(idx + 1)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .frame(width: 24, alignment: .trailing)
                    Text(turn.startDate, style: .time)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(ClaudeSession.formatDuration(turn.durationSeconds))
                        .font(.system(.caption2, design: .monospaced))
                    let maxTurn = session.turns.map(\.durationSeconds).max() ?? 1
                    if maxTurn > 0 {
                        GeometryReader { geo in
                            RoundedRectangle(cornerRadius: 2)
                                .fill(.blue.opacity(0.3))
                                .frame(width: geo.size.width * turn.durationSeconds / maxTurn)
                        }
                        .frame(height: 4)
                    }
                    Spacer()
                }
            }
        }
    }

    // MARK: - Subagents

    /// The agents table, two lines per agent (s125 owner ask: the model was
    /// cut to "z-ai/glm-…" in a 66pt column while the name column sat half
    /// empty, and there was no start time). Line 1 carries the numbers — name,
    /// start, duration, tokens, tools/cost; line 2 gives the model its full
    /// width with the route and effort beside it. The agent TYPE lives in the
    /// dot color and the tooltip.
    var visibleAgents: [SubagentInfo] {
        guard session.provider == .hermes else { return session.subagents }
        return showAllAgents ? session.subagents : Array(session.subagents.prefix(10))
    }

    private var subagentContent: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 0) {
                Text("")
                    .frame(width: 10)
                Text(String(localized: "Name", bundle: VisualizerLocalization.bundle))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(String(localized: "Started", bundle: VisualizerLocalization.bundle))
                    .frame(width: 58, alignment: .trailing)
                Text(String(localized: "Time", bundle: VisualizerLocalization.bundle))
                    .frame(width: 58, alignment: .trailing)
                Text(String(localized: "Tokens", bundle: VisualizerLocalization.bundle))
                    .frame(width: 52, alignment: .trailing)
                Text(session.provider == .hermes ? "Tools" : "Cost")
                    .frame(width: 46, alignment: .trailing)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            ForEach(visibleAgents) { agent in
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 0) {
                        Circle()
                            .fill(agent.isActive
                                ? (agent.subagentType == "worktree" ? .teal
                                    : (agent.subagentType == "workflow" ? .indigo : .blue))
                                : .gray)
                            .frame(width: 5, height: 5)
                            .frame(width: 10)
                        Text(agent.displayName)
                            .font(.caption)
                            .fontWeight(.medium)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .layoutPriority(1)
                            .help(agentHelp(agent))
                        Text(agent.startDate.map(agentStartLabel) ?? "—")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(width: 58, alignment: .trailing)
                            .help(agentTimesHelp(agent))
                        Text(agent.duration.map { ClaudeSession.formatDuration($0) } ?? "—")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(width: 58, alignment: .trailing)
                        Text(agent.readTokenCount.map(formatTokensShort) ?? "—")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 52, alignment: .trailing)
                        if session.provider == .hermes {
                            Text("\(agent.toolUseCount)")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 46, alignment: .trailing)
                                .help(VisualizerLocalization.format("%@ tool calls", VisualizerLocalization.argument(agent.toolUseCount)))
                        } else {
                            let complete = agent.usageWasRead && agent.hasCompleteCost(provider: session.provider.rawValue)
                            let unpriced = UsagePricingResolution.unpricedLabel(Int64(agent.unpricedTokens))
                                ?? VisualizerLocalization.text("No price")
                            let missing = agent.usageWasRead ? unpriced : VisualizerLocalization.text("No reading")
                            Text(complete ? formatCost(agent.estimatedCostUSD) : "—")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 46, alignment: .trailing)
                                // The column is too narrow for the money vocabulary,
                                // but the semantics still have to be reachable: an
                                // OpenCode amount is the PROVIDER'S own report whose
                                // billing class is unproved, so it is named as a
                                // report and never as a Visualizer estimate.
                                .help(complete ? moneyHelp(session.provider) : missing)
                        }
                    }
                    Text(agentModelLine(agent))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.leading, 10)
                        .help(agentModelLine(agent))
                    if let fraction = agent.contextFraction {
                        agentContextBar(agent, fraction: fraction)
                    }
                }
            }
            if session.provider == .hermes, session.subagents.count > 10 {
                Button {
                    showAllAgents.toggle()
                } label: {
                    Text(showAllAgents ? String(localized: "Show newest 10", bundle: VisualizerLocalization.bundle)
                         : VisualizerLocalization.format("Show all (%@)", VisualizerLocalization.argument(session.subagents.count)))
                }
                .buttonStyle(.plain)
                .font(.caption)
            }
        }
    }

    /// "z-ai/glm-5.3-flash · Nous Portal · high" — the full model id (no
    /// shortening: the provider prefix is part of what tells GLM routes apart),
    /// then the route and effort when known.
    private func agentModelLine(_ agent: SubagentInfo) -> String {
        [agent.routing?.onFallback == true ? "Fallback" : nil,
         agent.model.isEmpty ? nil : agent.model, agent.route, agent.effort]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    /// "14:32" today, "Tue 14:32" this week, "Sep 12" older.
    private func agentStartLabel(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
        }
        if let days = calendar.dateComponents([.day], from: date, to: Date()).day, days < 7 {
            return date.formatted(.dateTime.weekday(.abbreviated).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
        }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    private func agentTimesHelp(_ agent: SubagentInfo) -> String {
        var lines: [String] = []
        if let start = agent.startDate {
            lines.append(String(localized: "Started ", bundle: VisualizerLocalization.bundle) + start.formatted(date: .abbreviated, time: .shortened))
        }
        if agent.didComplete, let end = agent.lastActiveDate {
            lines.append(String(localized: "Finished ", bundle: VisualizerLocalization.bundle) + end.formatted(date: .abbreviated, time: .shortened))
        } else if agent.isActive {
            lines.append(String(localized: "Still running", bundle: VisualizerLocalization.bundle))
        }
        return lines.joined(separator: "\n")
    }

    /// A child's own context against its OWN model's window (a 64K bonsai
    /// under a 400K deepseek parent), on the shared usage-severity ramp.
    /// Rendered only when both numbers are real — never a guessed window.
    private func agentContextBar(_ agent: SubagentInfo, fraction: Double) -> some View {
        let percent = fraction * 100
        return HStack(spacing: 6) {
            ThemedMeterBar(
                fraction: fraction,
                color: rateLimitColor(percent: percent),
                minimumFill: 2,
                desaturatesWhenInactive: false
            )
            .frame(height: 3)
            Text("\(Int(percent.rounded()))%")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
        .padding(.leading, 10)
        .help(VisualizerLocalization.format("Context: %@ of %@", VisualizerLocalization.argument(formatTokens(agent.contextWindowUsed ?? 0)), VisualizerLocalization.argument(formatTokens(agent.contextWindowLimit ?? 0))))
    }

    /// Name-cell tooltip: what the agent was asked to do, plus the type and
    /// reasoning effort that no longer have columns of their own.
    private func agentHelp(_ agent: SubagentInfo) -> String {
        var lines: [String] = []
        if !agent.description.isEmpty { lines.append(agent.description) }
        var facts = [VisualizerLocalization.format("Type: %@", VisualizerLocalization.argument(agent.subagentType))]
        if let effort = agent.effort { facts.append(VisualizerLocalization.format("Reasoning: %@", VisualizerLocalization.argument(effort))) }
        lines.append(facts.joined(separator: " · "))
        if let routing = agent.routing, routing.onFallback {
            lines.append(routing.servingText + (routing.primaryText.map { " · primary \($0)" } ?? ""))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Hermes Runtime

    private var hermesRuntimeSummary: String {
        [session.runtimeRouting?.onFallback == true ? "Fallback" : nil,
         session.resolvedModel, session.runtimeRoute ?? session.runtimeProvider, session.resolvedEffort]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    private var hermesRuntimeContent: some View {
        VStack(alignment: .leading, spacing: 3) {
            // Only values this Mac actually knows. A row reading "Unknown" or
            // "Unavailable" said nothing and pushed the real values apart.
            if let model = session.resolvedModel { runtimeRow(String(localized: "Model", bundle: VisualizerLocalization.bundle), model) }
            // Route = where the calls actually went (endpoint + billing mode);
            // Provider = the raw id Hermes recorded, kept for diagnosis.
            if let route = session.runtimeRoute { runtimeRow(String(localized: "Route", bundle: VisualizerLocalization.bundle), route) }
            // Primary vs fallback, from what Hermes recorded (s129).
            if let routing = session.runtimeRouting {
                runtimeRow(String(localized: "Serving", bundle: VisualizerLocalization.bundle), routing.servingText)
                if routing.onFallback, let primary = routing.primaryText {
                    runtimeRow(String(localized: "Primary", bundle: VisualizerLocalization.bundle), primary)
                }
            }
            if let provider = session.runtimeProvider { runtimeRow(String(localized: "Provider", bundle: VisualizerLocalization.bundle), provider) }
            if let effort = session.resolvedEffort { runtimeRow(String(localized: "Reasoning", bundle: VisualizerLocalization.bundle), effort) }
            if let limit = session.contextWindowLimitHint {
                runtimeRow(String(localized: "Model window", bundle: VisualizerLocalization.bundle), formatTokens(limit))
            }
            if let threshold = session.contextCompressionThreshold {
                runtimeRow(String(localized: "Compacts near", bundle: VisualizerLocalization.bundle), formatTokens(threshold))
            }
            if let usage = session.usage {
                runtimeRow(String(localized: "Current context", bundle: VisualizerLocalization.bundle), formatTokens(usage.contextWindowUsed))
            } else if let contextAtEnd = session.contextAtEnd {
                runtimeRow(String(localized: "Context at end", bundle: VisualizerLocalization.bundle), formatTokens(contextAtEnd))
            }
            if session.hasAuthoritativeUsageTelemetry {
                runtimeRow(String(localized: "API calls", bundle: VisualizerLocalization.bundle), "\(session.apiCallCount)")
                runtimeRow(String(localized: "Reasoning tokens", bundle: VisualizerLocalization.bundle), formatTokens(session.reasoningTokens))
            }
            if let source = session.sessionSource { runtimeRow(String(localized: "Source", bundle: VisualizerLocalization.bundle), source) }
            if let activity = session.activityDetail { runtimeRow(String(localized: "Activity", bundle: VisualizerLocalization.bundle), activity) }
        }
    }

    private func runtimeRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label + ":")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 92, alignment: .leading)
            Text(value)
                .font(.system(.caption2, design: .monospaced))
                .lineLimit(2)
                .textSelection(.enabled)
        }
    }

    // MARK: - Tool Breakdown

    private var toolBreakdownContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            let sorted = session.toolCounts.sorted(by: { $0.value > $1.value })
            let maxCount = sorted.first?.value ?? 1
            if sorted.isEmpty {
                Text(String(localized: "No tool details", bundle: VisualizerLocalization.bundle))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            ForEach(sorted, id: \.key) { tool, count in
                HStack(spacing: 6) {
                    Text(tool)
                        .font(.caption2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(width: 90, alignment: .leading)
                        .help(tool)
                    GeometryReader { geo in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(.blue.opacity(0.3))
                            .frame(width: geo.size.width * Double(count) / Double(maxCount))
                    }
                    .frame(height: 4)
                    Text("\(count)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 30, alignment: .trailing)
                }
            }
        }
    }

    // MARK: - Cache Breakdown

    @ViewBuilder
    private var cacheBreakdownContent: some View {
        if session.provider == .codex {
            // Accrued per event at its own dated rate, like the session total
            // (#22); today's rate x lifetime tokens mis-priced older usage.
            let lines = CodexCostParts.detailLines(model: session.usage?.model ?? "", parts: session.codexCostParts)
            let uncachedInput = max(session.totalInputTokens - session.totalCacheRead, 0)
            VStack(alignment: .leading, spacing: 3) {
                statRow(String(localized: "Input:", bundle: VisualizerLocalization.bundle), tokens: uncachedInput, cost: session.hasCompleteCost ? lines.input : nil)
                statRow(String(localized: "Cached input:", bundle: VisualizerLocalization.bundle), tokens: session.totalCacheRead, cost: session.hasCompleteCost ? lines.cachedInput : nil)
            }
        } else {
            let costs = session.hasCompleteCost ? session.claudeCacheCosts : nil
            VStack(alignment: .leading, spacing: 3) {
                statRow(String(localized: "Cache creation:", bundle: VisualizerLocalization.bundle), tokens: session.totalCacheCreation, cost: costs?.creationUSD)
                statRow(String(localized: "Cache read:", bundle: VisualizerLocalization.bundle), tokens: session.totalCacheRead, cost: costs?.readUSD)
                if let ratio = session.cacheHitRatio {
                    HStack {
                        Text(String(localized: "Read share:", bundle: VisualizerLocalization.bundle))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.1f%%", ratio * 100))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(ratio > 0.9 ? .green : ratio > 0.5 ? .yellow : .red)
                    }
                }
                if session.cacheVelocity > 0 {
                    HStack {
                        Text(String(localized: "Velocity:", bundle: VisualizerLocalization.bundle))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text("\(formatTokensShort(Int(session.cacheVelocity)))/min")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(session.cacheVelocity > 200_000 ? .orange : .secondary)
                    }
                }
            }
        }
    }

    private func statRow(_ label: String, tokens: Int, cost: Double?) -> some View {
        HStack {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 95, alignment: .leading)
            Text(formatTokens(tokens))
                .font(.system(.caption2, design: .monospaced))
            Text(cost.map { "(\(formatCost($0)))" } ?? "(Unpriced — no verified model rate)")
                .help(CostEstimateCopy.help)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: - Hook Blocks

    private var hookBlocksContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(session.hookBlocks.suffix(10).reversed()) { entry in
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .trailing, spacing: 1) {
                        if !Calendar.current.isDateInToday(entry.timestamp) {
                            Text(entry.timestamp, format: .dateTime.month(.abbreviated).day())
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(entry.timestamp, style: .time)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .frame(width: 56, alignment: .trailing)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.displaySummary)
                            .font(.caption2)
                            .fontWeight(.medium)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)

                        if let detail = entry.displayDetail {
                            Text(detail)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(entry.cleanDescription)
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - Helpers

    private func healthColor(_ phase: ClaudeSession.HealthPhase) -> Color {
        switch phase {
        case .unavailable: return .secondary
        case .fresh: return .green
        case .warm: return .yellow
        case .heavy: return .orange
        case .critical: return .red
        }
    }

    private func progressColor() -> Color {
        healthColor(session.healthPhase)
    }

    private func operationalTooltip(for badge: ClaudeSession.OperationalBadge) -> String {
        switch badge {
        case .working:
            return String(localized: "Working — this branch is actively processing", bundle: VisualizerLocalization.bundle)
        case .available:
            return String(localized: "Available — idle and ready for input", bundle: VisualizerLocalization.bundle)
        case .availableWorkersWorking:
            return VisualizerLocalization.format("Available — ready for input · %@", VisualizerLocalization.argument(session.availableBusyDetail))
        }
    }

    private func operationalBadgeText(for badge: ClaudeSession.OperationalBadge) -> String {
        switch badge {
        case .working: return String(localized: "Working", bundle: VisualizerLocalization.bundle)
        case .available: return String(localized: "Available", bundle: VisualizerLocalization.bundle)
        case .availableWorkersWorking:
            return VisualizerLocalization.format("Available · %@", VisualizerLocalization.argument(session.availableBusyDetail))
        }
    }

    // MARK: - Operational status line (always rendered → constant row height)

    private var statusLineColor: Color {
        if !session.hasAuthoritativeOperationalStatus { return .gray }
        return session.operationalBadge?.tint ?? deadTint
    }

    /// Hermes/OpenCode rows that carry no context reading collapse to ONE grey
    /// line — "Available · GPT-5.6-sol" — instead of a status line, a
    /// "Context unavailable" line and a timeline apology.
    private var isNoContextRow: Bool {
        session.usage == nil && (session.provider == .hermes || session.provider == .opencode)
    }

    private var showsTimeline: Bool {
        guard session.provider == .hermes else { return true }
        return HermesSessionRules.shouldDisplayTimeline(
            hasAuthoritativeTimeline: session.hasAuthoritativeTimeline
        )
    }

    private var statusLineLabel: String {
        // Unknown must never claim to be resting: an unreported row says so.
        if !session.hasAuthoritativeOperationalStatus { return String(localized: "Status unknown", bundle: VisualizerLocalization.bundle) }
        guard let badge = session.operationalBadge else { return String(localized: "Ended", bundle: VisualizerLocalization.bundle) }
        return operationalBadgeText(for: badge)
    }

    /// "GPT-5.6-sol · high" for the one-line no-context row, else nil.
    private var noContextModelText: String? {
        guard isNoContextRow, let model = session.resolvedModel, !model.isEmpty else { return nil }
        return ModelDisplayName.shortName(for: model)
            + (session.resolvedEffort.map { " \u{00B7} \($0)" } ?? "")
    }

    private var statusHelp: String {
        var text = session.hasAuthoritativeOperationalStatus
            ? (session.operationalBadge.map { operationalTooltip(for: $0) } ?? String(localized: "Session ended", bundle: VisualizerLocalization.bundle))
            : String(localized: "Status unknown — No verified Hermes provider activity is available for this profile on this Mac.", bundle: VisualizerLocalization.bundle)
        if !showsTimeline {
            text += String(localized: "\nNo local timeline: no authoritative Hermes history is available for this profile on this Mac.", bundle: VisualizerLocalization.bundle)
        }
        return text
    }

    @ViewBuilder
    private var operationalStatusLine: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(statusLineColor)
                .frame(width: 6, height: 6)
            Text(statusLineLabel)
                .font(.caption)
                .fontWeight(session.hasActiveWork ? .medium : .regular)
                // The no-context row is one quiet grey line; the dot alone
                // carries the operational color.
                .foregroundStyle(isNoContextRow ? Color.secondary : statusLineColor)
                .lineLimit(1)
            if let model = noContextModelText {
                Text("\u{00B7} \(model)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            // `hasActiveWork`: show the run timer even when the main turn is idle
            // but background agents/workflows are still working (the branch reads
            // "Available · N agents" but is still one continuous active task).
            if session.hasActiveWork, session.runTimerStart != nil {
                Text("\u{00B7}")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SessionDisplayClock(interval: 1) { now in
                    Text(ClaudeSession.formatDuration(session.currentTaskDuration(at: now) ?? 0))
                        .font(.system(.caption, design: .monospaced))
                        .fontWeight(.medium)
                        .foregroundStyle(statusLineColor)
                }
            }
        }
        .help(statusHelp)
    }

    // MARK: - Risk marker (at most one per row)

    private enum RiskMarker {
        case hook, context, cacheCritical, velocity, cacheHigh
    }

    /// The single most severe risk on this row, or nil. Order: a recent hook
    /// block, critical context, critical cache heat, cache velocity, then high
    /// cache heat. Below the heavy band nothing is marked.
    private func riskMarker(at now: Date) -> RiskMarker? {
        if session.hasRecentHook(at: now) { return .hook }
        if session.healthPhase == .critical { return .context }
        let heat = cacheHeatSeverity(creationTokens: session.totalCacheCreation)
        if heat == .critical { return .cacheCritical }
        if session.cacheVelocity > 200_000 { return .velocity }
        if heat == .high { return .cacheHigh }
        return nil
    }

    @ViewBuilder
    private func riskMarkerView(at now: Date) -> some View {
        switch riskMarker(at: now) {
        case .hook:
            // Still the shortcut into the hook list.
            Button {
                withAnimation(.snappy(duration: 0.15)) {
                    isExpanded = true
                    showHooks.toggle()
                }
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "shield.slash.fill")
                        .font(.caption2)
                    Text("\(session.hookBlockCount)")
                        .font(.system(.caption2, design: .monospaced))
                }
                .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .help(String(localized: "A hook blocked a command in the last few minutes — click to show hook blocks", bundle: VisualizerLocalization.bundle))
            .accessibilityLabel(VisualizerLocalization.format("%@ hook blocks", VisualizerLocalization.argument(session.displayName)))
            .accessibilityValue("\(session.hookBlockCount)")
            .accessibilityHint(String(localized: "Toggles hook block details", bundle: VisualizerLocalization.bundle))
        case .context:
            riskIcon("gauge.medium", color: .red, help: String(localized: "Context nearly full", bundle: VisualizerLocalization.bundle))
        case .cacheCritical:
            riskIcon("memorychip.fill", color: .red, help: VisualizerLocalization.format("Very heavy cache use — %@", VisualizerLocalization.argument(cacheHeatTooltip)))
        case .velocity:
            riskIcon("flame.fill", color: .orange,
                     help: VisualizerLocalization.format("Using tokens fast: %@/min", VisualizerLocalization.argument(formatTokensShort(Int(session.cacheVelocity)))))
        case .cacheHigh:
            riskIcon("memorychip.fill", color: .orange, help: VisualizerLocalization.format("Heavy cache use — %@", VisualizerLocalization.argument(cacheHeatTooltip)))
        case .none:
            EmptyView()
        }
    }

    private func riskIcon(_ systemName: String, color: Color, help: String) -> some View {
        Image(systemName: systemName)
            .font(.caption2)
            .foregroundStyle(color)
            .help(help)
            .accessibilityLabel(help)
    }

    private var cacheHeatTooltip: String {
        session.provider == .codex
            ? VisualizerLocalization.format("Cached input: %@ tokens", VisualizerLocalization.argument(formatTokensShort(session.totalCacheRead)))
            : VisualizerLocalization.format("Cache creation: %@ tokens", VisualizerLocalization.argument(formatTokensShort(session.totalCacheCreation)))
    }

    /// "123K", "1M", "1.05M" — short context numbers that fit beside the model.
    private func shortTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            var text = String(format: "%.2f", Double(count) / 1_000_000)
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
            return text + "M"
        }
        if count >= 1_000 { return String(format: "%.0fK", Double(count) / 1_000) }
        return "\(count)"
    }

    private func formatTokens(_ count: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        return formatter.string(from: NSNumber(value: count)) ?? "\(count)"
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

    /// What a cost cell's amount actually IS, per lane.
    ///
    /// The vocabulary is the ledger's own (`OpenCodeSessionRules.Money`) so a row
    /// can never describe an OpenCode report as a Visualizer estimate: the route
    /// name proves no billing class, no subscription and no charge.
    private func moneyHelp(_ provider: SessionProvider) -> String {
        OpenCodeSessionRules.Money.costCellLabel(provider: provider) + " " + CostEstimateCopy.help
    }
}
