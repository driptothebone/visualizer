import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// Full dashboard overview section — wider layout with side-by-side panels
struct DashboardOverviewView: View {
    let scanner: SessionScanner
    let activity: DashboardOverviewActivity

    var body: some View {
        // Active Tasks includes branches working via background agents/workflows
        // (main turn idle), not just the live main turn — so a long autonomous
        // run stays visible with its running timer even while it reads
        // "Available · N agents".
        let activeSessions = activity.tasks
        let agentSessions = activity.agentBranches
        let events = Array(scanner.recentSessionEvents.reversed().prefix(RecentSessionEventStore.displayMaxCount))

        // Two columns, not a 2x2 grid.
        //
        // The previous layout paired Active Tasks with Active Agents on one row
        // and Alerts with Recent Events on the next. All four panels are short —
        // usually one to three lines — so the grid left a wide empty gap under
        // the left column while squeezing the event feed into a half-width
        // column it had to truncate. Stacking the three "what is happening right
        // now" panels on the left hands the whole right half to the feed, which
        // is the only panel whose rows actually want the width.
        //
        // Active tasks and Active agents are STATUS panels and always render,
        // with a quiet empty line: s120 hid them when empty and the owner read
        // the missing panels as missing features ("where is my active
        // sessions?"). Alerts is a feed and still yields its space when empty.
        //
        // Recent events ALWAYS keeps its column (s124): the feed is in-memory,
        // so every relaunch/install empties it, and a yielded right column
        // collapsed the overview into one full-width stack — the owner read
        // that shape change as the overview having been redesigned.
        return HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 7) {
                overviewPanel(String(localized: "Active tasks", bundle: VisualizerLocalization.bundle), icon: "bolt.fill") {
                    if activeSessions.isEmpty {
                        emptyPanelLine(String(localized: "Nothing running", bundle: VisualizerLocalization.bundle))
                    } else {
                        ForEach(activity.taskRows) { OverviewActivityRow(entry: $0, agents: false) }
                        overflowLine(total: activeSessions.count)
                    }
                }

                Divider()

                overviewPanel(String(localized: "Active agents", bundle: VisualizerLocalization.bundle), icon: "person.fill") {
                    if agentSessions.isEmpty {
                        emptyPanelLine(String(localized: "No active agents", bundle: VisualizerLocalization.bundle))
                    } else {
                        ForEach(activity.agentRows) { OverviewActivityRow(entry: $0, agents: true) }
                        overflowLine(total: agentSessions.count)
                    }
                }

                SessionDisplayClock(deadlines: dashboardAlertDeadlines(for: scanner)) { now in
                    let alerts = dashboardAlerts(for: scanner, now: now)
                    if !alerts.isEmpty {
                        Divider()

                        overviewPanel(DashboardOverviewActivity.text("Alerts · this Mac"), icon: "exclamationmark.triangle.fill") {
                            ForEach(alerts.prefix(Self.panelRowCap)) { DashboardAlertRow(alert: $0) }
                            overflowLine(total: alerts.count)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            overviewPanel(DashboardOverviewActivity.text("Recent events · this Mac"), icon: "waveform") {
                if events.isEmpty {
                    emptyPanelLine(String(localized: "Nothing finished yet", bundle: VisualizerLocalization.bundle))
                } else {
                    ForEach(events) { event in
                        RecentEventCapsule(event: event, tint: color(from: event.color))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        // No HUD brackets of its own (#72): the Overview section around it
        // draws them, header included, like every other section.
    }

    @ViewBuilder
    private func overviewPanel<Content: View>(
        _ title: String,
        icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: icon)
                .themedText(.heading, standard: .panelTitle)
                .foregroundStyle(.secondary)
            content()
        }
    }

    /// Bounds each left-column panel so a busy set of sessions grows the overview by at
    /// most `panelRowCap` rows per panel instead of stretching the whole
    /// dashboard; the full lists always live in the provider sections below.
    /// Alerts keep their most-severe-first build order, so the capped rows are
    /// the ones that matter.
    private static let panelRowCap = DashboardOverviewActivity.panelRowCap

    private func emptyPanelLine(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.tertiary)
    }

    @ViewBuilder
    private func overflowLine(total: Int) -> some View {
        if total > Self.panelRowCap {
            Text("+ \(total - Self.panelRowCap) more")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func color(from name: String) -> Color {
        recentEventColor(name)
    }
}

/// Shared normalized row for the full panel and compact chip disclosure.
struct OverviewActivityRow: View {
    let entry: DashboardOverviewActivity.Entry
    let agents: Bool
    /// Compact mode's popover forces icon only; nil follows the dashboard mode.
    var compactTag: Bool? = nil

    var body: some View {
        Group {
            if let session = entry.localSession {
                if agents { ActiveAgentRow(session: session) } else { ActiveTaskRow(session: session) }
            } else {
                remoteRow
            }
        }
    }

    private var remoteRow: some View {
        HStack(spacing: 4) {
            Circle().fill(agents ? Color.cyan : Color.blue).frame(width: 5, height: 5)
            Text(entry.name).font(.caption).lineLimit(1).truncationMode(.tail).layoutPriority(1)
            if let label = entry.machineLabel { PeerTag(label: label, compact: compactTag) }
            Spacer(minLength: 4)
            if agents {
                Text(VisualizerLocalization.format(entry.activeAgents == 1 ? "%@ agent" : "%@ agents", VisualizerLocalization.argument(entry.activeAgents)))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            } else if entry.taskStartedAt == nil && entry.activeAgents > 0 {
                Text(entry.availabilityLabel).font(.caption2).foregroundStyle(.secondary)
            }
            if let start = agents ? entry.agentsStartedAt : entry.taskStartedAt {
                // #194: a view clock the energy saver can pause (was a
                // 1-second TimelineView that ran in a hidden window too).
                SessionDisplayClock(interval: 1) { now in
                    let seconds = now.timeIntervalSince(start)
                    if seconds >= 0 && seconds < 24 * 60 * 60 {
                        Text(ClaudeSession.formatDuration(seconds))
                            .font(.system(.caption2, design: .monospaced)).foregroundStyle(.blue)
                            .lineLimit(1).fixedSize()
                    }
                }
            }
        }
        .help(entry.name + (entry.machineLabel.map { " · " + $0 } ?? ""))
    }
}

/// Active task row with 1-second live duration via TimelineView
struct ActiveTaskRow: View {
    let session: ClaudeSession

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(session.operationalBadge?.tint ?? .blue)
                .frame(width: 5, height: 5)
            Text(session.displayName)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            Spacer(minLength: 4)
            if session.liveSnapshot.operationalState == "agentsWorking" {
                Text(session.liveSnapshot.availabilityLabel).font(.caption2).foregroundStyle(.secondary)
            }
            if session.runTimerStart != nil {
                SessionDisplayClock(interval: 1) { now in
                    Text(ClaudeSession.formatDuration(session.currentTaskDuration(at: now) ?? 0))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.blue)
                        .lineLimit(1).fixedSize()
                }
            }
        }
    }
}

/// Active agent row with 1-second live duration via TimelineView.
///
/// One count ("3 agents") instead of up to three unlabeled colored person
/// icons; the worktree/workflow/regular breakdown lives in the tooltip. The
/// leading dot keeps the agent-TYPE hue (teal worktree / indigo workflow /
/// blue regular) when a single type is running.
struct ActiveAgentRow: View {
    let session: ClaudeSession

    var body: some View {
        let activeWorktrees = session.subagents.filter { $0.isActive && $0.subagentType == "worktree" }.count
        let activeWorkflows = session.subagents.filter { $0.isActive && $0.subagentType == "workflow" }.count
        // Regular = everything else active (file-based Task + SDK/process children).
        let activeRegular = session.activeSubagentCount - activeWorktrees - activeWorkflows
        let accentColor: Color = activeWorktrees > 0 && activeRegular == 0 && activeWorkflows == 0
            ? .teal
            : (activeWorkflows > 0 && activeRegular == 0 && activeWorktrees == 0 ? .indigo : .blue)
        let total = session.activeSubagentCount
        HStack(spacing: 4) {
            Circle()
                .fill(accentColor)
                .frame(width: 5, height: 5)
            Text(session.displayName)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            Spacer(minLength: 4)
            Text("\(total) agent\(total == 1 ? "" : "s")")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let oldest = session.subagents.filter(\.isActive).compactMap(\.startDate).min() {
                SessionDisplayClock(interval: 1) { now in
                    Text(ClaudeSession.formatDuration(now.timeIntervalSince(oldest)))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(accentColor)
                }
            }
        }
        .help(Self.breakdown(regular: activeRegular, workflows: activeWorkflows, worktrees: activeWorktrees))
    }

    private static func breakdown(regular: Int, workflows: Int, worktrees: Int) -> String {
        var parts: [String] = []
        if regular > 0 { parts.append("\(regular) agent\(regular == 1 ? "" : "s")") }
        if workflows > 0 { parts.append(VisualizerLocalization.format("%@ workflow agent%@", VisualizerLocalization.argument(workflows), VisualizerLocalization.argument(workflows == 1 ? "" : "s"))) }
        if worktrees > 0 { parts.append(VisualizerLocalization.format("%@ worktree agent%@", VisualizerLocalization.argument(worktrees), VisualizerLocalization.argument(worktrees == 1 ? "" : "s"))) }
        return parts.joined(separator: " · ")
    }
}

/// One alert line. Shared so compact mode's Alerts popover renders exactly what
/// the full overview lists — the two must never describe the same number
/// differently.
struct DashboardAlertRow: View {
    let alert: DashboardAlert

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: alert.icon)
                .font(.caption2)
                .foregroundStyle(alert.color)
            Text(alert.sessionName)
                .font(.caption)
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            Text(alert.message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .help("\(alert.sessionName): \(alert.message)")
    }
}

/// One Recent Events row, tinted by the event's own color name.
///
/// The icon and tint already say what happened (green check = finished and
/// ready, gold seal = goal accomplished), so the row spends its width on the
/// session NAME — the one part that must never be the thing truncated — and
/// the plain-language phrase moves to the tooltip.
struct RecentEventCapsule: View {
    let event: RecentSessionEvent
    let tint: Color

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: event.icon)
                .font(.caption2)
                .foregroundStyle(tint)
            Text(event.sessionName)
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            Spacer(minLength: 6)
            // #177 D: wakes at local midnight only (today → yesterday → date).
            SessionDisplayClock(dayLabels: [event.timestamp]) { now in
                Text(RecentEventTimestampFormatter.string(event.timestamp, now: now, yesterday: String(localized: "Yesterday", bundle: VisualizerLocalization.bundle)))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule(style: .continuous).fill(tint.opacity(0.12)))
        .overlay(Capsule(style: .continuous).stroke(tint.opacity(0.25), lineWidth: 0.5))
        .help(recentEventDescription(event))
    }
}

/// Plain-language phrase for a Recent Event, used where the icon alone carries
/// the meaning on screen (tooltips, accessibility).
func recentEventDescription(_ event: RecentSessionEvent) -> String {
    let phrase: String
    switch event.message {
    case "available": phrase = "finished and ready"
    case "accomplished": phrase = "goal accomplished"
    default: phrase = event.message
    }
    return "\(event.sessionName) \(phrase) at \(event.timestamp.formatted(date: .abbreviated, time: .shortened))"
}
