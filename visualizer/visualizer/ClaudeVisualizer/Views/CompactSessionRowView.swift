import ClaudeVisualizerCore
import SwiftUI

/// Layout shared by `CompactSessionRowView` and `CompactPeerSessionRowView`, so
/// the local and remote compact rows keep identical columns.
///
/// The name column is the flexible one and gets the room: the old separate
/// context-token column was dropped (the tooltip carries the numbers) and the
/// context bar narrowed, which roughly doubled the width a session name gets
/// inside the fixed 520pt window.
enum CompactRowLayout {
    static let modelWidth: CGFloat = 70
    static let barWidth: CGFloat = 56
    static let percentWidth: CGFloat = 34
    static let agentsWidth: CGFloat = 30
    static let activityWidth: CGFloat = 52

    /// "42s", "12m", "1h 59m". Nothing under five seconds — a timer that has
    /// just started flickering "0s…4s" read as noise.
    static func duration(_ seconds: TimeInterval) -> String? {
        let total = max(0, Int(seconds))
        guard total >= 5 else { return nil }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m" }
        return "\(total)s"
    }
}

/// Dense dashboard row for multi-session monitoring.
struct CompactSessionRowView: View {
    let session: ClaudeSession
    var concurrentSessions: [ClaudeSession] = []
    var profileExpanded: Bool? = nil

    var compactDisplayName: String { HermesProfilePresentation.compactLabel(for: session, in: concurrentSessions) }

    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        SessionDisplayClock(deadlines: [session.hookExpiry].compactMap { $0 }) { now in
            row(at: now)
        }
    }

    private func row(at now: Date) -> some View {
        HStack(spacing: 8) {
            providerMark
            statusDot(at: now)

            if let profileExpanded {
                Image(systemName: profileExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption2).foregroundStyle(.secondary).frame(width: 8)
            }
            Text(compactDisplayName)
                .font(.system(.caption, design: .rounded))
                .fontWeight(.semibold)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)

            modelBadge
                .frame(width: CompactRowLayout.modelWidth, alignment: .trailing)

            contextBar
                .frame(width: CompactRowLayout.barWidth, height: 5)

            Text(contextPercentText)
                .font(.system(.caption2, design: .monospaced))
                .fontWeight(.semibold)
                .foregroundStyle(contextColor)
                .frame(width: CompactRowLayout.percentWidth, alignment: .trailing)

            // Keep the status next to the percentage. The agent-count slot
            // belongs after it, so an empty slot cannot look like a wide gap.
            HStack(spacing: 0) {
                activityValue(at: now)
                Spacer(minLength: 0)
            }
            .frame(width: CompactRowLayout.activityWidth)

            agentsBadge
                .frame(width: CompactRowLayout.agentsWidth, alignment: .trailing)
        }
        .frame(height: 30)
        .contentShape(Rectangle())
        .help(tooltipText(at: now))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText(at: now))
    }

    private var providerMark: some View {
        Text(providerShortMark)
            .font(.system(size: 10, weight: .bold, design: .rounded))
            .foregroundStyle(providerColor)
            .frame(width: 18, height: 18)
            .background(providerColor.opacity(0.16))
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .help(providerName)
    }

    private func statusDot(at now: Date) -> some View {
        Circle()
            .fill(statusColor)
            .frame(width: 7, height: 7)
            .frame(width: 10)
            .help(statusText(at: now))
    }

    private var contextBar: some View {
        // Capsule in Standard, square block segments in Retro (s127).
        ThemedMeterBar(fraction: clampedContextFraction, color: contextColor)
            .opacity((session.provider == .codex || session.provider == .hermes)
                && session.usage?.contextUsageFraction == nil ? 0 : 1)
    }

    /// Model column (s111 handoff). 70pt at caption2 fits the live short names
    /// ("GPT-5.6-terra", "Fable 5 · high"); longer combinations (e.g.
    /// "Sonnet 4.6 · high") truncate and the full model id lives in the help
    /// tooltip. A session with no reported model renders nothing —
    /// `contextPercentText` already shows `--` and two placeholders in one row
    /// reads as breakage.
    @ViewBuilder
    private var modelBadge: some View {
        if let text = modelText {
            Text(text)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(modelTooltip)
        } else {
            Text("")
        }
    }

    private var modelText: String? {
        guard let model = session.resolvedModel, !model.isEmpty else { return nil }
        let short = ModelDisplayName.shortName(for: model)
        guard !short.isEmpty else { return nil }
        // Only Claude logs a reasoning effort; Codex/Hermes render the bare
        // model with no trailing separator.
        if session.provider == .claude, let effort = session.resolvedEffort, !effort.isEmpty {
            return "\(short) \u{00B7} \(effort)"
        }
        // A Hermes profile on its fallback says so (s129); the tooltip names it.
        if session.runtimeRouting?.onFallback == true {
            return "FB \u{00B7} \(short)"
        }
        return short
    }

    private var modelTooltip: String {
        guard let model = session.resolvedModel else { return "" }
        if let fallback = session.runtimeRouting?.summary {
            return fallback + (session.runtimeRouting?.primaryText.map { VisualizerLocalization.format("\nPrimary: %@", VisualizerLocalization.argument($0)) } ?? "")
        }
        if let effort = session.resolvedEffort, !effort.isEmpty {
            return "\(model) \u{00B7} \(effort)"
        }
        return model
    }

    @ViewBuilder
    private var agentsBadge: some View {
        if session.activeSubagentCount > 0 {
            HStack(spacing: 3) {
                Image(systemName: "person.fill")
                    .font(.system(size: 9))
                Text("\(session.activeSubagentCount)")
                    .font(.system(.caption2, design: .monospaced))
                    .fontWeight(.medium)
            }
            .foregroundStyle(.secondary)
            .help(VisualizerLocalization.format("%@ active agent%@", VisualizerLocalization.argument(session.activeSubagentCount), VisualizerLocalization.argument(session.activeSubagentCount == 1 ? "" : "s")))
        } else {
            Text("")
        }
    }

    // Missing task timing is not an idle observation. This is common for
    // Hermes roots, whose operational state is authoritative without a timer.
    var showsIdleActivity: Bool {
        session.hasAuthoritativeOperationalStatus && session.isAlive && !session.hasActiveWork
    }

    @ViewBuilder
    private func activityValue(at now: Date) -> some View {
        // Risk signals are small symbols in their established colors rather
        // than the old HOOK / CTX / HOT codes; the tooltip names each one.
        // Near-limit context (red gauge) and cache velocity (orange flame) stay
        // two distinct glyphs — one word for two risks was the F-048 confusion.
        if profileExpanded != nil, let time = session.liveSnapshot.lastActivityAt {
            // #177 D: the tooltip's day word changes at local midnight only.
            SessionDisplayClock(dayLabels: [time]) { now in
                Text(time.formatted(.dateTime.hour().minute()))
                    .font(.caption2).foregroundStyle(.secondary)
                    .help(RecentEventTimestampFormatter.string(time, now: now))
            }
        } else if session.hasRecentHook(at: now) {
            riskSymbol("shield.slash.fill", color: .red, help: String(localized: "A hook blocked a command recently", bundle: VisualizerLocalization.bundle))
        } else if session.healthPhase == .critical || clampedContextFraction >= 0.9 {
            riskSymbol("gauge.medium", color: .red, help: String(localized: "Context nearly full", bundle: VisualizerLocalization.bundle))
        } else if session.cacheVelocity > 200_000 {
            riskSymbol("flame.fill", color: .orange, help: String(localized: "Using tokens fast", bundle: VisualizerLocalization.bundle))
        } else if session.hasActiveWork, session.runTimerStart != nil {
            // `hasActiveWork`: the run timer, not the bare "agents" label, even
            // when the main turn is idle but background agents/workflows churn —
            // the owner wants the elapsed active-task time, not just a count.
            SessionDisplayClock(interval: 1) { now in
                Text(CompactRowLayout.duration(session.currentTaskDuration(at: now) ?? 0) ?? "")
                    .font(.system(.caption2, design: .monospaced))
                    .fontWeight(.medium)
                    .foregroundStyle(.blue)
                    .lineLimit(1)
            }
        } else if !session.hasAuthoritativeOperationalStatus {
            // Status unknown: the grey dot and the tooltip say so; a word here
            // added nothing.
            Text("")
        } else if session.isAlive {
            if showsIdleActivity {
                Text(String(localized: "Available", bundle: VisualizerLocalization.bundle))
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("ended")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func riskSymbol(_ name: String, color: Color, help: String) -> some View {
        Image(systemName: name)
            .font(.caption)
            .foregroundStyle(color)
            .help(help)
            .accessibilityLabel(help)
    }

    private var providerShortMark: String {
        switch session.provider {
        case .claude: return "C"
        case .codex: return "X"
        case .hermes: return "H"
        case .opencode: return "O"
        case .antigravity: return "A"
        }
    }

    private var providerName: String {
        switch session.provider {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .hermes: return "Hermes"
        case .opencode: return "OpenCode"
        case .antigravity: return "Antigravity"
        }
    }

    private var providerColor: Color {
        switch session.provider {
        case .claude: return claudeMark
        case .codex: return codexMark
        case .hermes: return .indigo
        case .opencode: return openCodeMark
        // Issue #11: no identity hue yet; the neutral mark, never another tool's.
        case .antigravity: return .gray
        }
    }

    private var statusColor: Color {
        // Operational channel only: blue=working, cyan=agents, green=free, gray=dead.
        // Risk (hook / near-limit) is surfaced by the activity column + context bar,
        // not by overloading the operational dot.
        guard session.hasAuthoritativeOperationalStatus else { return .secondary }
        return session.operationalBadge?.tint ?? deadTint
    }

    private func statusText(at now: Date) -> String {
        // Unknown must never render as Available/Idle.
        guard session.hasAuthoritativeOperationalStatus else { return String(localized: "Status unknown", bundle: VisualizerLocalization.bundle) }
        guard session.isAlive else { return String(localized: "Ended", bundle: VisualizerLocalization.bundle) }
        var parts: [String] = []
        switch session.operationalBadge {
        case .working: parts.append(String(localized: "Working", bundle: VisualizerLocalization.bundle))
        case .availableWorkersWorking:
            parts.append(VisualizerLocalization.format("Available · %@", VisualizerLocalization.argument(session.availableBusyDetail)))
        case .available: parts.append(String(localized: "Available", bundle: VisualizerLocalization.bundle))
        case .none: parts.append(String(localized: "Ended", bundle: VisualizerLocalization.bundle))
        }
        if session.hasRecentHook(at: now) { parts.append(String(localized: "recent hook block", bundle: VisualizerLocalization.bundle)) }
        else if session.healthPhase == .critical || clampedContextFraction >= 0.9 { parts.append("context nearly full") }
        else if session.cacheVelocity > 200_000 { parts.append(String(localized: "using tokens fast", bundle: VisualizerLocalization.bundle)) }
        return parts.joined(separator: " · ")
    }

    private var contextPercentText: String {
        guard session.usage?.contextUsageFraction != nil else { return "--" }
        return (session.contextCapacitySource == .estimated ? String(localized: "Est.", bundle: VisualizerLocalization.bundle) + " " : "") + "\(Int(clampedContextFraction * 100))%"
    }

    private var contextTokensText: String {
        guard let usage = session.usage else { return "" }
        return formatTokensCompact(usage.contextWindowUsed)
    }

    private var clampedContextFraction: Double {
        min(max(session.usage?.usageFraction ?? 0, 0), 1)
    }

    private var contextColor: Color {
        switch session.healthPhase {
        case .unavailable: return .secondary
        case .fresh: return .green
        case .warm: return .yellow
        case .heavy: return .orange
        case .critical: return .red
        }
    }

    private func tooltipText(at now: Date) -> String {
        var context = "context \(contextPercentText)"
        if !contextTokensText.isEmpty { context += " (\(contextTokensText))" }
        let lineage = session.hermesConversation?.kind == .unresolved
            ? "\n" + String(localized: "Ancestry unavailable", bundle: VisualizerLocalization.bundle) : ""
        let title = session.hermesConversation?.title.map { "\n" + $0 } ?? ""
        return VisualizerLocalization.format("%@ %@ — %@, %@, %@ active agents", VisualizerLocalization.argument(providerName), VisualizerLocalization.argument(session.displayName), VisualizerLocalization.argument(statusText(at: now)), VisualizerLocalization.argument(context), VisualizerLocalization.argument(session.activeSubagentCount)) + lineage + title
    }

    private func accessibilityText(at now: Date) -> String {
        VisualizerLocalization.format("%@, %@, %@, context %@, %@ active agents", VisualizerLocalization.argument(session.displayName), VisualizerLocalization.argument(session.provider.rawValue), VisualizerLocalization.argument(statusText(at: now)), VisualizerLocalization.argument(contextPercentText), VisualizerLocalization.argument(session.activeSubagentCount))
    }

    private func formatTokensCompact(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000)
        }
        if count >= 1_000 {
            // Round like formatTokensShort — truncation showed 1,950 as "1K"
            // while a detail/alert row rendered the same session's "2K".
            return String(format: "%.0fK", Double(count) / 1_000)
        }
        return "\(count)"
    }
}
