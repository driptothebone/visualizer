import ClaudeVisualizerCore
import SwiftUI

/// Displays a single Claude session with context window, active time, and current task.
///
/// The popover is ~308pt of content wide, so the header carries only what must
/// be read at a glance — the name, ONE status pill and the running-task timer.
/// Secondary signals (goal, agents, background shells, fast token use, blocked
/// actions) sit on their own line below, and any signal the pill already states
/// ("Available · 2 agents") is not repeated there.
struct SessionRowView: View {
    let session: ClaudeSession
    var navigation: NavigationState?
    var openDashboard: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Name, status pill, running-task timer
            HStack(spacing: 6) {
                Text(session.displayName)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                if !session.hasAuthoritativeOperationalStatus {
                    badge(
                        String(localized: "Status unknown", bundle: VisualizerLocalization.bundle),
                        color: .gray,
                        tooltip: String(localized: "Can't read live status for this session.", bundle: VisualizerLocalization.bundle)
                    )
                } else if let operationalBadge = session.operationalBadge {
                    badge(
                        operationalBadgeText(for: operationalBadge),
                        color: operationalBadge.tint,
                        tooltip: operationalTooltip(for: operationalBadge)
                    )
                }

                Spacer(minLength: 4)

                SessionDisplayClock(interval: session.runTimerStart == nil ? nil : 3) { now in
                    if let running = session.currentTaskDuration(at: now) {
                        Text(ClaudeSession.formatDuration(running))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                            .help(VisualizerLocalization.format("Current task has been running for %@", VisualizerLocalization.argument(ClaudeSession.formatDuration(running))))
                    }
                }
            }

            if hasSecondarySignals {
                secondarySignals
            }

            if let usage = session.usage, usage.contextUsageFraction != nil {
                // Context window progress bar
                ThemedContextProgress(value: usage.usageFraction, tint: progressColor())

                // "412K of 1M · Opus 4.5 · high"            41%
                HStack(spacing: 6) {
                    Text(contextLine(for: usage))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Text((session.contextCapacitySource == .estimated ? String(localized: "Est.", bundle: VisualizerLocalization.bundle) + " " : "") + "\(Int(usage.usageFraction * 100))%")
                        .font(.system(.subheadline, design: .monospaced))
                        .fontWeight(.bold)
                        .foregroundStyle(progressColor())
                        .lineLimit(1)
                        .fixedSize()
                        .help(session.healthTooltip)
                }
            } else if let usage = session.usage {
                Text("\(shortTokens(usage.contextWindowUsed)) tokens · \(String(localized: "Context capacity unavailable", bundle: VisualizerLocalization.bundle))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(session.healthTooltip)
            // Hermes and OpenCode both publish rows without a context-window
            // reading; showing the model beats leaving the line empty.
            } else if session.provider == .hermes || session.provider == .opencode,
                      let model = session.resolvedModel {
                Text(VisualizerLocalization.format("Model: %@%@", VisualizerLocalization.argument(fallbackPrefix), VisualizerLocalization.argument(ModelDisplayName.shortName(for: model)))
                     + (session.resolvedEffort.map { " · \($0)" } ?? ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else if session.provider == .codex {
                Text(String(localized: "Context capacity unavailable", bundle: VisualizerLocalization.bundle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(session.isAlive ? String(localized: "Starting…", bundle: VisualizerLocalization.bundle) : String(localized: "Ended", bundle: VisualizerLocalization.bundle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Secondary line

    /// The pill already reads "Available · N agents/shells" in the cyan state,
    /// so the agent and shell counts only get their own chip when it does not.
    private var pillStatesBackgroundWork: Bool {
        session.hasAuthoritativeOperationalStatus
            && session.operationalBadge == .availableWorkersWorking
    }

    private var showsAgentChip: Bool {
        session.activeSubagentCount > 0 && !pillStatesBackgroundWork
    }

    private var showsBackgroundChips: Bool {
        (session.shellCount > 0 || session.monitorCount > 0) && !pillStatesBackgroundWork
    }

    private var hasSecondarySignals: Bool {
        session.goalActive
            || showsAgentChip
            || showsBackgroundChips
            || session.cacheVelocity > 200_000
            || !session.hookBlocks.isEmpty
    }

    private var secondarySignals: some View {
        HStack(spacing: 10) {
            // Goal active (orthogonal to the operational dot)
            if session.goalActive {
                chip(systemImage: "target", text: String(localized: "Goal", bundle: VisualizerLocalization.bundle), color: accomplishedGold)
                    .help(session.goalObjective.map { VisualizerLocalization.format("Goal: %@", VisualizerLocalization.argument($0)) } ?? String(localized: "Goal active", bundle: VisualizerLocalization.bundle))
            }

            // Agent chip — clickable, opens dashboard agents section
            if showsAgentChip {
                Button {
                    navigation?.navigate(to: session.id, section: "agents")
                    openDashboard?()
                } label: {
                    chip(systemImage: "person.fill", text: plural(session.activeSubagentCount, "agent"), color: .secondary)
                }
                .buttonStyle(.plain)
                .help(VisualizerLocalization.format("%@ running — click to view", VisualizerLocalization.argument(plural(session.activeSubagentCount, "agent"))))
                .accessibilityLabel(VisualizerLocalization.format("%@ active agents", VisualizerLocalization.argument(session.displayName)))
                .accessibilityValue("\(session.activeSubagentCount)")
                .accessibilityHint(String(localized: "Opens active agent details", bundle: VisualizerLocalization.bundle))
            }

            // Background shells / monitors (labels only — never change state)
            if showsBackgroundChips {
                if session.shellCount > 0 {
                    chip(systemImage: "terminal", text: plural(session.shellCount, "shell"), color: .secondary)
                        .help("\(plural(session.shellCount, "background shell")) running")
                }
                if session.monitorCount > 0 {
                    chip(systemImage: "eye", text: plural(session.monitorCount, "monitor"), color: .secondary)
                        .help("\(plural(session.monitorCount, "monitor")) running")
                }
            }

            // Fast token use — same orange glyph as the dashboard header.
            if session.cacheVelocity > 200_000 {
                chip(systemImage: "exclamationmark.triangle.fill", text: String(localized: "Fast", bundle: VisualizerLocalization.bundle), color: .orange)
                    .help(String(localized: "Using tokens fast", bundle: VisualizerLocalization.bundle))
            }

            // Blocked actions — clickable, opens dashboard hooks section
            if !session.hookBlocks.isEmpty {
                Button {
                    navigation?.navigate(to: session.id, section: "hooks")
                    openDashboard?()
                } label: {
                    SessionDisplayClock(deadlines: [session.hookExpiry].compactMap { $0 }) { now in
                        chip(
                            systemImage: "shield.slash.fill",
                            text: "\(session.hookBlockCount) blocked",
                            color: session.hasRecentHook(at: now) ? .red : staleHookGray
                        )
                    }
                }
                .buttonStyle(.plain)
                .help(VisualizerLocalization.format("%@ action%@ blocked — click to view", VisualizerLocalization.argument(session.hookBlockCount), VisualizerLocalization.argument(session.hookBlockCount == 1 ? "" : "s")))
                .accessibilityLabel(VisualizerLocalization.format("%@ blocked actions", VisualizerLocalization.argument(session.displayName)))
                .accessibilityHint(String(localized: "Opens blocked action details", bundle: VisualizerLocalization.bundle))
            }

            Spacer(minLength: 0)
        }
    }

    // MARK: - Helpers

    private func contextLine(for usage: TokenUsage) -> String {
        var line = "\(shortTokens(usage.contextWindowUsed)) of \(shortTokens(usage.contextWindowLimit))"
        let model = ModelDisplayName.shortName(for: usage.model)
        if !model.isEmpty { line += " · \(fallbackPrefix)\(model)" }
        if let effort = usage.effort { line += " · \(effort)" }
        return line
    }

    /// "Fallback · " while a Hermes profile runs on a configured fallback
    /// (s129). Plain text: a status hue here would collide with channel 1.
    private var fallbackPrefix: String {
        session.runtimeRouting?.onFallback == true ? "Fallback · " : ""
    }

    private func progressColor() -> Color {
        healthColor(session.healthPhase)
    }

    /// "412K", "1M", "1.2M" — the popover has no room for 1,000,000.
    private func shortTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            let text = String(format: "%.1f", Double(count) / 1_000_000)
            return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + "M"
        }
        if count >= 1_000 { return String(format: "%.0fK", Double(count) / 1_000) }
        return "\(count)"
    }

    private func plural(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }

    private func healthColor(_ phase: ClaudeSession.HealthPhase) -> Color {
        switch phase {
        case .unavailable: return .secondary
        case .fresh: return .green
        case .warm: return .yellow
        case .heavy: return .orange
        case .critical: return .red
        }
    }

    private func operationalTooltip(for badge: ClaudeSession.OperationalBadge) -> String {
        switch badge {
        case .working:
            return String(localized: "Working on a reply", bundle: VisualizerLocalization.bundle)
        case .available:
            return String(localized: "Waiting for you", bundle: VisualizerLocalization.bundle)
        case .availableWorkersWorking:
            return VisualizerLocalization.format("Waiting for you · %@", VisualizerLocalization.argument(session.availableBusyDetail))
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

    private func badge(_ text: String, color: Color, tooltip: String) -> some View {
        Text(text)
            .font(.system(.caption2, design: .rounded))
            .fontWeight(.medium)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(color.opacity(0.2))
            .foregroundStyle(color)
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .help(tooltip)
    }

    private func chip(systemImage: String, text: String, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: systemImage)
            Text(text)
                .lineLimit(1)
        }
        .font(.caption2)
        .foregroundStyle(color)
        .fixedSize()
    }
}
