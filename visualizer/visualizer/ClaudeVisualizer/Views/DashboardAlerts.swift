import SwiftUI
import Observation
import ClaudeVisualizerCore

/// One row of the dashboard's Alerts panel.
///
/// Shared by the detailed overview and the compact header's risk chip so the
/// two surfaces can never disagree about what is wrong. They used to answer
/// different questions with the same word: compact counted RISK SESSIONS
/// (critical health, >=90% context, cache velocity, a recent hook block) while
/// the overview listed ALERTS, which also include account-level rate limits
/// belonging to no session at all. Both happened to read "1" while describing
/// different things, and compact offered no way to find out which.
struct DashboardAlert: Identifiable {
    let sessionName: String
    let message: String
    let color: Color
    /// SF Symbol name.
    let icon: String
    /// The session's provider (`claude`, `codex`, …), or the account's for a
    /// limit row. Read by `visualizer status`; the panel does not show it.
    var provider: String? = nil
    /// A limit row: it belongs to an account, not to a session, so
    /// `visualizer status` gives it no project.
    var accountLevel = false

    /// Red: what the panel sorts first and `visualizer status` calls critical.
    var isCritical: Bool { color == .red }

    /// Content-derived so recomputation every scan tick doesn't mint new
    /// identities and churn ForEach diffing (a fresh UUID per rebuild would
    /// misfire any future row transition animation). Each category appends at
    /// most one row per session, so the pair is unique.
    var id: String { "\(sessionName)|\(icon)|\(message)" }
}

/// A view-owned clock, never a scanner/export input. No repeating task exists
/// without a displayed elapsed timer; hook-only consumers sleep to each expiry
/// exactly once. SwiftUI cancels the task when the leaf disappears or inputs change.
struct SessionDisplayClockPlan: Equatable {
    var interval: TimeInterval? = nil
    var deadlines: [Date] = []
    var quotaLabels = QuotaLabelClockPlan()
    /// #177 D: the event times of the recent-event labels this leaf shows
    /// (`RecentEventTimestampFormatter`). Each changes text at local midnight
    /// (today → yesterday → date) and never again; the wake is computed from the
    /// calendar at the time it is asked, not stored.
    var dayLabels: [Date] = []
    /// Moves when the calendar, time zone, locale or wall clock changed under a
    /// leaf with `dayLabels`, so a task sleeping towards a boundary of the old
    /// calendar restarts. Always 0 for a leaf without day labels.
    var calendarEpoch = 0
    /// #194 Energy saver (`EnergySaver.pausesDisplay`): nothing of visualizer
    /// is looked at, so this leaf neither wakes nor publishes a catch-up. The
    /// flip back is a new plan: the task restarts, publishes once if a
    /// deadline passed meanwhile, and the leaf re-evaluates at the wall clock.
    var paused = false

    func nextWake(after now: Date, calendar: Calendar = .current) -> Date? {
        guard !paused else { return nil }
        let deadline = (deadlines.filter { $0 > now } + [
            quotaLabels.nextWake(after: now),
            RecentEventTimestampFormatter.nextTextChange(of: dayLabels, after: now, calendar: calendar)
        ].compactMap { $0 }).min()
        guard let interval, interval > 0 else { return deadline }
        let tick = now.addingTimeInterval(interval)
        return deadline.map { min($0, tick) } ?? tick
    }

    /// A deadline passed after the leaf's last evaluation and before the task
    /// began (`DisplayClockCatchUp`).
    func crossedDeadline(evaluatedAt: Date, now: Date, calendar: Calendar = .current) -> Bool {
        guard !paused else { return false }
        return DisplayClockCatchUp.crossedDeadline(deadlines, evaluatedAt: evaluatedAt, now: now)
            || quotaLabels.nextWake(after: evaluatedAt).map { $0 <= now } == true
            || RecentEventTimestampFormatter.nextTextChange(of: dayLabels, after: evaluatedAt, calendar: calendar)
                .map { $0 <= now } == true
    }
}

@MainActor
@Observable
final class SessionDisplayClockSource {
    private(set) var now: Date
    /// When the leaf last evaluated its content. Never observed: recording an
    /// evaluation must not invalidate the leaf that makes it.
    @ObservationIgnored private var lastEvaluation: Date?
    /// Read only by a leaf with day labels (`SessionDisplayClock`); moved by a
    /// calendar, time-zone, locale or wall-clock change while such a task runs.
    private(set) var calendarEpoch = 0

    init(now: Date = Date()) { self.now = now }

    /// What invalidates a sleep towards a local-midnight boundary.
    static let calendarChangeNotifications: [Notification.Name] = [
        .NSCalendarDayChanged, .NSSystemTimeZoneDidChange, .NSSystemClockDidChange,
        NSLocale.currentLocaleDidChangeNotification
    ]

    /// A change of calendar, time zone, locale or wall clock: the leaf asks its
    /// content for the current time again (the text may differ now) and its
    /// plan is recomputed, because the epoch is part of the plan.
    func calendarChanged(wall: Date = Date()) {
        calendarEpoch &+= 1
        if wall != now { now = wall }
    }

    /// The time the leaf evaluates its content at: never earlier than the last
    /// published wake, never earlier than the wall clock. Remembered so a task
    /// that starts later can tell which deadlines the content has not seen.
    func evaluationTime(wall: Date = Date()) -> Date {
        let evaluated = max(now, wall)
        if evaluated > (lastEvaluation ?? .distantPast) { lastEvaluation = evaluated }
        return evaluated
    }

    func run(_ plan: SessionDisplayClockPlan,
             date: () -> Date = { Date() },
             sleepUntil: (Date) async throws -> Void = { deadline in
                 try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
             },
             calendar: () -> Calendar = { .current },
             idleUntilCancelled: () async throws -> Void = {
                 try await Task.sleep(for: .seconds(31_536_000))
             }) async {
        // Starting (or restarting for a new plan) publishes nothing unless a
        // deadline of this plan passed after the leaf last evaluated, which
        // neither that evaluation nor a later wake would ever show: one
        // publication then. A plan without a wake, a deadline already expired
        // at the evaluation and a deadline still ahead cost nothing here.
        var current = date()
        let evaluated = max(lastEvaluation ?? now, now)
        // Only a leaf with day labels listens for calendar changes, and only
        // while this task lives (a cancelled or restarted task removes them).
        // #194: a paused leaf does not listen either; resuming restarts it.
        let observers: [NSObjectProtocol] = plan.dayLabels.isEmpty || plan.paused ? [] : Self.calendarChangeNotifications.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.calendarChanged() }
            }
        }
        defer { observers.forEach { NotificationCenter.default.removeObserver($0) } }
        if plan.crossedDeadline(evaluatedAt: evaluated, now: current, calendar: calendar()) {
            if current != now { now = current }
            lastEvaluation = current
        }
        while !Task.isCancelled, let deadline = plan.nextWake(after: current, calendar: calendar()) {
            do { try await sleepUntil(deadline) } catch { return }
            guard !Task.isCancelled else { return }
            // Never earlier than the deadline it slept for: one wake per
            // deadline, and the leaf sees the state that begins there.
            current = max(date(), deadline)
            if current != now { now = current }
        }
        // Labels that will never change text again still listen for a calendar
        // change (a time zone moving "now" back across a day) until the leaf
        // goes away or its plan restarts.
        while !plan.dayLabels.isEmpty, !plan.paused, !Task.isCancelled {
            do { try await idleUntilCancelled() } catch { return }
        }
    }
}

/// Only this leaf observes `now`; its parent does not acquire a clock dependency.
/// No extra layout or theme modifiers: both skins retain the existing content.
/// Content is evaluated at the current time, whatever caused the evaluation;
/// the clock only guarantees an evaluation at each wake of its plan.
/// Give it a single view (a stack, a row): a modifier on a multi-view list
/// applies to each element, which would run one task per element.
@MainActor
struct SessionDisplayClock<Content: View>: View {
    var interval: TimeInterval? = nil
    var deadlines: [Date] = []
    var quotaLabels = QuotaLabelClockPlan()
    /// Event times of recent-event labels in `content` (see
    /// `SessionDisplayClockPlan.dayLabels`): wakes at local midnight only.
    var dayLabels: [Date] = []
    @ViewBuilder var content: (Date) -> Content
    @State private var clock = SessionDisplayClockSource()

    var body: some View {
        let plan = SessionDisplayClockPlan(
            interval: interval, deadlines: deadlines, quotaLabels: quotaLabels, dayLabels: dayLabels,
            calendarEpoch: dayLabels.isEmpty ? 0 : clock.calendarEpoch,
            paused: EnergySaver.shared.pausesDisplay)
        content(clock.evaluationTime())
            .task(id: plan) { await clock.run(plan) }
    }
}

/// #127: the compact roster in display order. Hook recency puts a row first
/// and its expiry takes it out again, so the order is computed here, at the
/// roster's own deadlines (`CompactRosterOrder.deadlines`), never from a
/// parent's evaluation time. An idle roster has no deadline and no task wake.
@MainActor
struct CompactRosterClock<Content: View>: View {
    let sessions: [ClaudeSession]
    @ViewBuilder let content: ([ClaudeSession]) -> Content

    var body: some View {
        let entries = sessions.map(\.compactRosterEntry)
        SessionDisplayClock(deadlines: CompactRosterOrder.deadlines(entries)) { now in
            content(CompactRosterOrder.order(entries, at: now).map { sessions[$0] })
        }
    }
}

/// #127: one peer row's clock. A row that displays changing elapsed time
/// (`PeerRowClockRules`) ticks once a second; any other row gets no schedule
/// and is re-evaluated only when its session changes. SwiftUI cancels the
/// tick when the row leaves the dashboard. The freshness verdict itself is
/// computed at read time inside PeerStateClient, so no safety gate depends on
/// this clock running.
@MainActor
struct PeerRowClock<Content: View>: View {
    let showsElapsedTime: Bool
    @ViewBuilder let content: (Date) -> Content

    var body: some View {
        SessionDisplayClock(interval: PeerRowClockRules.tickInterval(showsElapsedTime: showsElapsedTime)) { now in
            content(now)
        }
    }
}

/// Every instant at which `dashboardAlerts` can change with nothing else
/// changing: a hook block's expiry, and (#134) the account-limit alerts'
/// own deadlines. An unchanged limits publication no longer redraws these
/// leaves, so with no session at all a 90% alert would otherwise outlive its
/// window's reset until unrelated state changed. The alerts read exactly the
/// two shared limits below (`appendRateAlert`).
@MainActor
func dashboardAlertDeadlines(for scanner: SessionScanner) -> [Date] {
    scanner.allSessions.compactMap(\.hookExpiry)
        + QuotaDisplayDeadlines.edges(of: scanner.sharedRateLimits)
        + QuotaDisplayDeadlines.edges(of: scanner.sharedCodexRateLimits)
}

@MainActor
func dashboardAlerts(for scanner: SessionScanner, now: Date = Date()) -> [DashboardAlert] {
    func formatTokensShort(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.0fK", Double(count) / 1_000) }
        return "\(count)"
    }


        var alerts: [DashboardAlert] = []

        // ALL providers: the compact rows show a Codex/Hermes session's red
        // "CTX" badge and sort it risk-first, so the Alerts panel and risk chip
        // directly above them must count the same session — iterating only the
        // Claude array had the chip reading "0" beside a visibly critical row.
        for session in scanner.allSessions {
            if let recentHook = session.hookBlocks.last, session.hasRecentHook(at: now) {
                alerts.append(DashboardAlert(
                    sessionName: session.displayName,
                    // The normalized one-line summary the Hooks section also
                    // shows — never the raw blocked command.
                    message: recentHook.displaySummary,
                    color: .red,
                    icon: "shield.slash.fill",
                    provider: session.provider.rawValue
                ))
            }

            // Context alerts key off the session's own healthPhase — the same
            // provider-aware bands every other context-risk surface uses.
            // Absolute 500K/700K thresholds were unreachable for Codex/Hermes
            // (~258-272K windows) and lagged Claude's own Critical band (300K).
            if let usage = session.usage, session.contextCapacitySource != .estimated {
                let tokens = usage.contextWindowUsed
                switch session.healthPhase {
                case .critical:
                    alerts.append(DashboardAlert(
                        sessionName: session.displayName,
                        message: VisualizerLocalization.format("Context %@%% full (%@)", VisualizerLocalization.argument(Int(usage.usageFraction * 100)), VisualizerLocalization.argument(formatTokensShort(tokens))),
                        color: .red, icon: "gauge.medium", provider: session.provider.rawValue
                    ))
                case .heavy:
                    alerts.append(DashboardAlert(
                        sessionName: session.displayName,
                        message: VisualizerLocalization.format("Context %@%% full (%@)", VisualizerLocalization.argument(Int(usage.usageFraction * 100)), VisualizerLocalization.argument(formatTokensShort(tokens))),
                        color: .orange, icon: "gauge.medium", provider: session.provider.rawValue
                    ))
                case .fresh, .warm, .unavailable:
                    break
                }
            }

            // Cache heat alerts
            if session.totalCacheCreation >= 6_000_000 {
                alerts.append(DashboardAlert(
                    sessionName: session.displayName,
                    message: String(localized: "Very heavy cache use", bundle: VisualizerLocalization.bundle),
                    color: .red, icon: "memorychip.fill", provider: session.provider.rawValue
                ))
            } else if session.totalCacheCreation >= 3_000_000 {
                alerts.append(DashboardAlert(
                    sessionName: session.displayName,
                    message: String(localized: "Heavy cache use", bundle: VisualizerLocalization.bundle),
                    color: .orange, icon: "memorychip.fill", provider: session.provider.rawValue
                ))
            }

            // Cache velocity — orange everywhere (the F-048 "HOT" hue); yellow
            // here made one semantic state wear three colors across surfaces.
            if session.cacheVelocity > 200_000 {
                alerts.append(DashboardAlert(
                    sessionName: session.displayName,
                    message: VisualizerLocalization.format("Using tokens fast (%@/min)", VisualizerLocalization.argument(formatTokensShort(Int(session.cacheVelocity)))),
                    color: .orange, icon: "flame.fill", provider: session.provider.rawValue
                ))
            }
        }

        // Rate limit alerts. Thresholds come from the shared severity ramp
        // (>=80 orange, >=90 red) so the alert row can never disagree with the
        // bar beside it — the old `> 80`/`> 90` left exactly-90% bars red with
        // an orange alert. The Fable · weekly pool alerts like any other window; it
        // rendered as a bar and had a notification toggle but no alert path.
        func appendRateAlert(provider: String, label: String, window: RateLimits.RateWindow?) {
            guard let window else { return }
            let percent = window.effectivePercentage
            let severity = usageSeverity(percent: Double(percent))
            guard severity == .high || severity == .critical else { return }
            alerts.append(DashboardAlert(
                sessionName: provider,
                // Same words as the bar beside it: "Claude 5-hour limit at 85%".
                message: VisualizerLocalization.format("%@ limit at %@%%", VisualizerLocalization.argument(label), VisualizerLocalization.argument(percent)),
                color: rateLimitColor(percent: Double(percent)),
                icon: "speedometer",
                provider: provider.lowercased(),
                accountLevel: true
            ))
        }

        if let rl = scanner.sharedRateLimits {
            appendRateAlert(provider: "Claude", label: VisualizerLocalization.text("5-hour"), window: rl.fiveHour)
            appendRateAlert(provider: "Claude", label: VisualizerLocalization.text("weekly"), window: rl.sevenDay)
            appendRateAlert(provider: "Claude", label: "Fable · weekly", window: rl.fableWeekly)
        }

        if let rl = scanner.sharedCodexRateLimits {
            appendRateAlert(provider: "Codex", label: VisualizerLocalization.text("5-hour"), window: rl.fiveHour)
            appendRateAlert(provider: "Codex", label: VisualizerLocalization.text("weekly"), window: rl.sevenDay)
        }

    // Most-severe-first, stable within a severity tier. The overview panel caps
    // its list, so build order alone would let session-scoped orange rows push a
    // red account-level rate alert (appended last) past the cap.
    return alerts.enumerated()
        .sorted { a, b in
            let aRed = a.element.color == .red
            let bRed = b.element.color == .red
            if aRed != bRed { return aRed }
            return a.offset < b.offset
        }
        .map(\.element)
}
