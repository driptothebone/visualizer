import Foundation

/// Pure notification trigger rules.
///
/// This type decides which notification candidates should be delivered. Native
/// macOS delivery stays in the app target; tests can exercise these rules
/// without `UNUserNotificationCenter` or a running app.
public enum NotificationDecisionRules {
    public enum Sound: String, Equatable, Sendable {
        case glass
        case hero
        case funk
        case morse
    }

    public enum Reason: String, Equatable, Sendable {
        case contextMilestone
        case cacheVelocity
        case cacheHigh
        case cacheCritical
        case rateLimit
        case hookBlock
        case claudeTaskCompletion
        case sessionDeath
        case codexTaskCompletion
        case hermesTaskCompletion
        /// OpenCode's durable rows publish no live working state, so this
        /// candidate is never emitted today; the case exists so the provider
        /// switch stays exhaustive if that lane ever gains live status.
        case opencodeTaskCompletion
        case accomplished
    }

    public struct Settings: Equatable {
        public var contextMilestones: Bool
        public var cacheHigh: Bool
        public var cacheCritical: Bool
        public var cacheVelocity: Bool
        public var rateLimitFiveHour: Bool
        public var rateLimitWeekly: Bool
        public var rateLimitFable: Bool
        public var hookBlocks: Bool
        public var claudeTaskCompletion: Bool
        public var sessionDeath: Bool
        public var codexTaskCompletion: Bool
        public var hermesTaskCompletion: Bool
        public var accomplished: Bool

        public init(
            contextMilestones: Bool = true,
            cacheHigh: Bool = true,
            cacheCritical: Bool = true,
            cacheVelocity: Bool = true,
            rateLimitFiveHour: Bool = true,
            rateLimitWeekly: Bool = true,
            rateLimitFable: Bool = true,
            hookBlocks: Bool = true,
            claudeTaskCompletion: Bool = true,
            sessionDeath: Bool = true,
            codexTaskCompletion: Bool = true,
            hermesTaskCompletion: Bool = true,
            accomplished: Bool = true
        ) {
            self.contextMilestones = contextMilestones
            self.cacheHigh = cacheHigh
            self.cacheCritical = cacheCritical
            self.cacheVelocity = cacheVelocity
            self.rateLimitFiveHour = rateLimitFiveHour
            self.rateLimitWeekly = rateLimitWeekly
            self.rateLimitFable = rateLimitFable
            self.hookBlocks = hookBlocks
            self.claudeTaskCompletion = claudeTaskCompletion
            self.sessionDeath = sessionDeath
            self.codexTaskCompletion = codexTaskCompletion
            self.hermesTaskCompletion = hermesTaskCompletion
            self.accomplished = accomplished
        }
    }

    public struct SessionSnapshot: Equatable {
        public let id: String
        public let displayName: String
        public let contextWindowUsed: Int?
        public let contextUsageFraction: Double?
        public let cacheVelocity: Double
        public let totalCacheCreation: Int
        public let activeSubagentCount: Int
        public let currentTaskIsActive: Bool
        public let currentTaskStart: Date?
        public let jsonlLastModifiedAt: Date?
        /// Timestamp of the last REAL transcript turn (not advanced by
        /// untimestamped meta-line rewrites). Used for the completion dedup
        /// stamp so a phantom file-mtime bump can't mint a fresh notification id.
        public let lastEntryDate: Date?
        public let estimatedCostUSD: Double?
        public let turnCount: Int
        public let accomplishedAt: Date?
        public let hasAuthoritativeOperationalStatus: Bool

        public init(
            id: String,
            displayName: String,
            contextWindowUsed: Int? = nil,
            contextUsageFraction: Double? = nil,
            cacheVelocity: Double = 0,
            totalCacheCreation: Int = 0,
            activeSubagentCount: Int = 0,
            currentTaskIsActive: Bool = false,
            currentTaskStart: Date? = nil,
            jsonlLastModifiedAt: Date? = nil,
            lastEntryDate: Date? = nil,
            estimatedCostUSD: Double? = 0,
            turnCount: Int = 0,
            accomplishedAt: Date? = nil,
            hasAuthoritativeOperationalStatus: Bool = true
        ) {
            self.id = id
            self.displayName = displayName
            self.contextWindowUsed = contextWindowUsed
            self.contextUsageFraction = contextUsageFraction
            self.cacheVelocity = cacheVelocity
            self.totalCacheCreation = totalCacheCreation
            self.activeSubagentCount = activeSubagentCount
            self.currentTaskIsActive = currentTaskIsActive
            self.currentTaskStart = currentTaskStart
            self.jsonlLastModifiedAt = jsonlLastModifiedAt
            self.lastEntryDate = lastEntryDate
            self.estimatedCostUSD = estimatedCostUSD
            self.turnCount = turnCount
            self.accomplishedAt = accomplishedAt
            self.hasAuthoritativeOperationalStatus = hasAuthoritativeOperationalStatus
        }
    }

    public struct Candidate: Equatable, Sendable {
        public let id: String
        public let title: String
        public let body: String
        public let sound: Sound?
        public let reason: Reason

        public init(id: String, title: String, body: String, sound: Sound?, reason: Reason) {
            self.id = id
            self.title = title
            self.body = body
            self.sound = sound
            self.reason = reason
        }
    }

    /// Build notification candidates.
    ///
    /// `hasBaseline` must be `false` on the very first call per provider after
    /// app launch — `previousSessions`, `previousHookBlockKey`, and the
    /// in-memory dedup set are all empty at startup, so threshold rules like
    /// "context just crossed 200K", "cache went over 3M", "rate limit above
    /// 80%", and "a new hook block arrived" would otherwise misfire for
    /// state that hasn't actually changed since the previous run. When
    /// `hasBaseline` is `false`, suppress all candidates; the caller still
    /// updates its baseline trackers so the next call fires real transitions.
    public static func candidates(
        sessions: [SessionSnapshot],
        previousSessions: [String: SessionSnapshot],
        rateLimits: RateLimits?,
        previousRateLimits: RateLimits? = nil,
        latestHookBlock: HookBlockEntry?,
        previousHookBlockKey: String?,
        provider: SessionProvider,
        settings: Settings,
        now: Date,
        resetTimeText: (Date) -> String,
        hasBaseline: Bool = true
    ) -> [Candidate] {
        guard hasBaseline else { return [] }
        var candidates: [Candidate] = []

        for session in sessions {
            let previous = previousSessions[session.id]
            candidates.append(contentsOf: sessionCandidates(
                session: session,
                previous: previous,
                provider: provider,
                settings: settings,
                now: now
            ))
        }

        // OpenCode rows leave the roster only by being archived or by falling
        // past the bounded read cap — never because a process ended — so a
        // "session ended" alert for them would be noise, not news.
        if settings.sessionDeath, provider != .opencode {
            let currentIds = Set(sessions.map(\.id))
            for (id, previous) in previousSessions where !currentIds.contains(id) {
                candidates.append(sessionDeathCandidate(id: id, previous: previous, provider: provider))
            }
        }

        if provider == .claude,
           settings.hookBlocks,
           let latestHookBlock,
           latestHookBlock.notificationKey != previousHookBlockKey {
            candidates.append(Candidate(
                id: "hook-\(latestHookBlock.notificationIdentifier)",
                title: VisualizerLocalization.format("Action blocked in %@", VisualizerLocalization.argument(latestHookBlock.sessionName)),
                body: truncated(latestHookBlock.cleanDescription, to: 80),
                sound: .funk,
                reason: .hookBlock
            ))
        }

        candidates.append(contentsOf: rateLimitCandidates(
            rateLimits: rateLimits,
            previousRateLimits: previousRateLimits,
            provider: provider,
            settings: settings,
            now: now,
            resetTimeText: resetTimeText
        ))

        return candidates
    }

    private static func sessionCandidates(
        session: SessionSnapshot,
        previous: SessionSnapshot?,
        provider: SessionProvider,
        settings: Settings,
        now: Date
    ) -> [Candidate] {
        var candidates: [Candidate] = []

        if let candidate = contextMilestoneCandidate(
            session: session,
            previous: previous,
            settings: settings
        ) {
            candidates.append(candidate)
        }

        if let candidate = accomplishedCandidate(
            session: session,
            previous: previous,
            settings: settings
        ) {
            candidates.append(candidate)
        }

        switch provider {
        case .claude:
            candidates.append(contentsOf: cacheCandidates(
                session: session,
                previous: previous,
                settings: settings
            ))
            if let candidate = taskCompletionCandidate(
                session: session,
                previous: previous,
                enabled: settings.claudeTaskCompletion,
                provider: provider,
                now: now
            ) {
                candidates.append(candidate)
            }
        case .codex:
            if let candidate = taskCompletionCandidate(
                session: session,
                previous: previous,
                enabled: settings.codexTaskCompletion,
                provider: provider,
                now: now
            ) {
                candidates.append(candidate)
            }
        case .hermes:
            if let candidate = taskCompletionCandidate(
                session: session,
                previous: previous,
                enabled: settings.hermesTaskCompletion,
                provider: provider,
                now: now
            ) {
                candidates.append(candidate)
            }
        case .opencode:
            // Durable database rows are published as idle, so there is no
            // working→idle transition here to announce.
            break
        case .antigravity:
            // Issue #11: no notification setting exists for Antigravity, and
            // this PR adds none, so nothing is announced for it.
            break
        }

        return candidates
    }

    private static func contextMilestoneCandidate(
        session: SessionSnapshot,
        previous: SessionSnapshot?,
        settings: Settings
    ) -> Candidate? {
        guard settings.contextMilestones,
              let tokens = session.contextWindowUsed,
              let milestone = contextMilestone(for: tokens) else {
            return nil
        }
        let previousTokens = previous?.contextWindowUsed ?? 0
        let previousMilestone = contextMilestone(for: previousTokens) ?? 0
        guard milestone > previousMilestone else { return nil }

        // The snapshot carries the fraction, not the window, so the window is
        // recovered from the two; without a fraction the body names only the
        // amount rather than inventing a limit.
        let body: String
        if let fraction = session.contextUsageFraction, fraction > 0 {
            let limit = Int((Double(tokens) / fraction).rounded())
            body = "\(formatTokens(tokens)) of \(formatTokens(limit)) context used (\(Int(fraction * 100))%)."
        } else {
            body = VisualizerLocalization.format("%@ of context used.", VisualizerLocalization.argument(formatTokens(tokens)))
        }
        return Candidate(
            id: "ctx-\(session.id)-\(milestone)",
            title: VisualizerLocalization.format("%@: conversation getting long", VisualizerLocalization.argument(session.displayName)),
            body: body,
            sound: .glass,
            reason: .contextMilestone
        )
    }

    /// Fire the golden "accomplished" notification when a goal/task-list just
    /// completed. The scanner stamps `accomplishedAt` (fresh for ~12s) BEFORE
    /// `checkAndNotify` runs, so a stamp that is newly set — or strictly newer
    /// than the previous snapshot's stamp — marks a fresh accomplishment. The
    /// stamp's epoch goes into the id so the multiple 3s scans that share the
    /// sticky window can't re-deliver it (mirrors task completion dedup).
    /// Provider-agnostic: both Claude and Codex stamp `accomplishedAt` (F-048).
    private static func accomplishedCandidate(
        session: SessionSnapshot,
        previous: SessionSnapshot?,
        settings: Settings
    ) -> Candidate? {
        guard settings.accomplished, let stamp = session.accomplishedAt else { return nil }
        if let previousStamp = previous?.accomplishedAt, previousStamp >= stamp {
            return nil
        }
        let eventStamp = Int(stamp.timeIntervalSince1970)
        return Candidate(
            id: "accomplished-\(session.id)-\(eventStamp)",
            title: VisualizerLocalization.format("Goal complete — %@", VisualizerLocalization.argument(session.displayName)),
            body: String(localized: "Goal or task list finished", bundle: VisualizerLocalization.bundle),
            sound: .hero,
            reason: .accomplished
        )
    }

    private static func cacheCandidates(
        session: SessionSnapshot,
        previous: SessionSnapshot?,
        settings: Settings
    ) -> [Candidate] {
        var candidates: [Candidate] = []

        // Crossing-epoch discriminator (s111): `sentNotifications` is permanent,
        // so a bare per-session id fires ONCE per app launch and every later
        // genuine re-crossing (velocity spiking again hours later, cache re-
        // crossing 3M after /clear resets the accumulators) goes silent — the
        // F-072 mute class, session-scoped. `lastEntryDate` is the last REAL
        // transcript turn: stable within a scan, and necessarily different
        // across re-crossings because cache creation only grows via new
        // entries. The upward-crossing guards still gate emission, so a stable
        // reading cannot re-notify just because the stamp moved.
        let crossingStamp = Int(session.lastEntryDate?.timeIntervalSince1970 ?? 0)

        let previousVelocity = previous?.cacheVelocity ?? 0
        if settings.cacheVelocity,
           session.cacheVelocity > 200_000,
           previousVelocity <= 200_000 {
            candidates.append(Candidate(
                id: "cache-vel-\(session.id)-\(crossingStamp)",
                title: VisualizerLocalization.format("%@ is using tokens fast", VisualizerLocalization.argument(session.displayName)),
                body: VisualizerLocalization.format("About %@ tokens a minute.", VisualizerLocalization.argument(formatTokens(Int(session.cacheVelocity)))),
                sound: nil,
                reason: .cacheVelocity
            ))
        }

        let previousCache = previous?.totalCacheCreation ?? 0
        if settings.cacheCritical,
           session.totalCacheCreation >= 6_000_000,
           previousCache < 6_000_000 {
            candidates.append(Candidate(
                id: "cache-crit-\(session.id)-\(crossingStamp)",
                title: VisualizerLocalization.format("%@ is getting expensive", VisualizerLocalization.argument(session.displayName)),
                body: VisualizerLocalization.format("Very large context (%@ cached tokens). A fresh session will cut cost.", VisualizerLocalization.argument(formatTokens(session.totalCacheCreation))),
                sound: .morse,
                reason: .cacheCritical
            ))
        } else if settings.cacheHigh,
                  session.totalCacheCreation >= 3_000_000,
                  previousCache < 3_000_000 {
            candidates.append(Candidate(
                id: "cache-high-\(session.id)-\(crossingStamp)",
                title: VisualizerLocalization.format("%@ is getting expensive", VisualizerLocalization.argument(session.displayName)),
                body: VisualizerLocalization.format("Large context (%@ cached tokens). A fresh session will cut cost.", VisualizerLocalization.argument(formatTokens(session.totalCacheCreation))),
                sound: nil,
                reason: .cacheHigh
            ))
        }

        return candidates
    }

    private static func sessionDeathCandidate(
        id: String,
        previous: SessionSnapshot,
        provider: SessionProvider
    ) -> Candidate {
        Candidate(
            id: "\(provider.rawValue)-death-\(id)",
            title: VisualizerLocalization.format("%@ session ended — %@", VisualizerLocalization.argument(providerName(provider)), VisualizerLocalization.argument(previous.displayName)),
            body: previous.estimatedCostUSD.map {
                VisualizerLocalization.format("%@ turn%@ · about %@", VisualizerLocalization.argument(previous.turnCount),
                                              VisualizerLocalization.argument(previous.turnCount == 1 ? "" : "s"),
                                              VisualizerLocalization.argument(formatCost($0)))
            } ?? VisualizerLocalization.text("No price"),
            sound: nil,
            reason: .sessionDeath
        )
    }

    private static func taskCompletionCandidate(
        session: SessionSnapshot,
        previous: SessionSnapshot?,
        enabled: Bool,
        provider: SessionProvider,
        now: Date
    ) -> Candidate? {
        guard enabled,
              let previous,
              previous.hasAuthoritativeOperationalStatus,
              session.hasAuthoritativeOperationalStatus else { return nil }
        // Fire only when the branch transitions from doing work (its own turn OR
        // background agents/workflows) to FULLY idle — no turn, no agents. A long
        // autonomous run pauses its main turn between workflow phases while the
        // agents keep churning; gating on the bare main turn fired a false
        // "completed after 1h55" the instant the turn idled even though the
        // branch never stopped (constant noise as the branch didn't move). The
        // run is one continuous active task until the agents drain too.
        let previousActive = previous.currentTaskIsActive || previous.activeSubagentCount > 0
        let nowActive = session.currentTaskIsActive || session.activeSubagentCount > 0
        guard previousActive, !nowActive else { return nil }
        // Stamp from the last REAL turn, not the file mtime: a meta-line touch
        // bumps the mtime and would mint a fresh dedup id → duplicate notify.
        let stampDate = session.lastEntryDate ?? session.jsonlLastModifiedAt ?? now
        let eventStamp = Int(stampDate.timeIntervalSince1970)
        let duration = previous.currentTaskStart.map { now.timeIntervalSince($0) }

        let reason: Reason
        switch provider {
        case .claude: reason = .claudeTaskCompletion
        case .codex: reason = .codexTaskCompletion
        case .hermes: reason = .hermesTaskCompletion
        case .opencode: reason = .opencodeTaskCompletion
        // No setting and no reason exist for Antigravity (#11): never announced.
        case .antigravity: return nil
        }
        return Candidate(
            id: "\(provider.rawValue)-task-done-\(session.id)-\(eventStamp)",
            title: VisualizerLocalization.format("%@ finished — %@", VisualizerLocalization.argument(providerName(provider)), VisualizerLocalization.argument(session.displayName)),
            body: duration.map { VisualizerLocalization.format("Took %@", VisualizerLocalization.argument(formatDuration($0))) } ?? String(localized: "Task finished", bundle: VisualizerLocalization.bundle),
            sound: nil,
            reason: reason
        )
    }

    private static func rateLimitCandidates(
        rateLimits: RateLimits?,
        previousRateLimits: RateLimits?,
        provider: SessionProvider,
        settings: Settings,
        now: Date,
        resetTimeText: (Date) -> String
    ) -> [Candidate] {
        guard let rateLimits else { return [] }
        var candidates: [Candidate] = []
        let prefix = provider.rawValue
        let name = providerName(provider)

        if settings.rateLimitFiveHour,
           let fiveHour = rateLimits.fiveHour {
            let percentage = fiveHour.effectivePercentage(now: now)
            let previousPercentage = previousRateLimits?.fiveHour?.effectivePercentage(now: now) ?? 0
            if crossedRateLimitBucket(current: percentage, previous: previousPercentage) {
                candidates.append(Candidate(
                    id: "\(prefix)-rate-5h-\(percentage / 10)-\(ratePeriodStamp(fiveHour.resetsAt))",
                    title: "\(name): \(percentage)% of 5-hour limit used",
                    body: resetBody(fiveHour.resetsAt, includesWeekday: false, now: now, resetTimeText: resetTimeText),
                    // Urgent severity → .morse (shared with cacheCritical), NOT
                    // the celebratory .hero, so an emergency never sounds like a
                    // completion (F-048).
                    sound: percentage > 90 ? .morse : nil,
                    reason: .rateLimit
                ))
            }
        }

        if settings.rateLimitWeekly,
           let sevenDay = rateLimits.sevenDay {
            let percentage = sevenDay.effectivePercentage(now: now)
            let previousPercentage = previousRateLimits?.sevenDay?.effectivePercentage(now: now) ?? 0
            if crossedRateLimitBucket(current: percentage, previous: previousPercentage) {
                candidates.append(Candidate(
                    id: "\(prefix)-rate-7d-\(percentage / 10)-\(ratePeriodStamp(sevenDay.resetsAt))",
                    title: "\(name): \(percentage)% of weekly limit used",
                    body: resetBody(sevenDay.resetsAt, includesWeekday: true, now: now, resetTimeText: resetTimeText),
                    sound: percentage > 90 ? .morse : nil,
                    reason: .rateLimit
                ))
            }
        }

        if provider == .claude,
           settings.rateLimitFable,
           let fable = rateLimits.fableWeekly,
           let previousFable = previousRateLimits?.fableWeekly {
            let percentage = fable.effectivePercentage(now: now)
            let previousPercentage = previousFable.effectivePercentage(now: now)
            if crossedRateLimitBucket(current: percentage, previous: previousPercentage) {
                candidates.append(Candidate(
                    id: "claude-rate-fable-\(percentage / 10)-\(ratePeriodStamp(fable.resetsAt))",
                    title: "\(name): \(percentage)% of Fable · weekly used",
                    body: resetBody(fable.resetsAt, includesWeekday: true, now: now, resetTimeText: resetTimeText),
                    sound: percentage > 90 ? .morse : nil,
                    reason: .rateLimit
                ))
            }
        }

        return candidates
    }

    private static func crossedRateLimitBucket(current: Int, previous: Int) -> Bool {
        guard current > 80 else { return false }
        return previous <= 80 || current / 10 > previous / 10
    }

    /// Reset-period discriminator for rate-limit notification ids (F-072).
    ///
    /// `NotificationManager.sentNotifications` is a permanent, never-pruned set,
    /// so an id encoding only provider + window + decade bucket yields just twelve
    /// possible rate-limit ids for the whole process lifetime — each one fires ONCE
    /// per app launch and every later quota window is then silently dropped. The
    /// app runs for days while the 5h window resets several times a day, so in
    /// practice rate-limit warnings went mute after the first crossing. Stamping
    /// the id with the window's `resetsAt` gives every quota period its own id, so
    /// a new window notifies again. It also keeps Notification Center from
    /// collapsing successive windows onto a single entry, since a
    /// `UNNotificationRequest` replaces any existing request sharing its identifier.
    ///
    /// This is the inverse of F-053(C): there a completion id was too volatile and
    /// re-fired on a phantom mtime bump; here the id was too stable and went silent.
    /// `Int(exactly:)` rather than `Int(_:)` because the latter traps on NaN, on
    /// infinity, AND on any finite Double past `Int64.max` — and `resetsAt` is
    /// built from an unvalidated raw JSON number in both provider loaders. A
    /// nonsense timestamp should degrade to an unstamped id, never crash the app.
    private static func ratePeriodStamp(_ resetsAt: Date) -> Int {
        Int(exactly: resetsAt.timeIntervalSince1970.rounded()) ?? 0
    }

    /// "Resets 3:00 PM (in 1h 20m)". A weekly window can reset on any day of
    /// the next week, so its reset names the weekday ("Resets Thu 9:00 AM") —
    /// a bare time there read as "later today".
    private static func resetBody(
        _ resetsAt: Date,
        includesWeekday: Bool,
        now: Date,
        resetTimeText: (Date) -> String
    ) -> String {
        var text = String(localized: "Resets ", bundle: VisualizerLocalization.bundle)
        if includesWeekday {
            text += weekdayFormatter.string(from: resetsAt) + " "
        }
        text += resetTimeText(resetsAt)
        let remaining = resetsAt.timeIntervalSince(now)
        if remaining >= 60 {
            text += VisualizerLocalization.format(" (in %@)", VisualizerLocalization.argument(formatRemaining(remaining)))
        }
        return text
    }

    private static let weekdayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.setLocalizedDateFormatFromTemplate("EEE")
        return formatter
    }()

    /// "2d 4h", "1h 20m", "12m".
    private static func formatRemaining(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let days = total / 86_400
        let hours = (total % 86_400) / 3600
        let minutes = (total % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }

    private static func providerName(_ provider: SessionProvider) -> String {
        switch provider {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .hermes: return "Hermes"
        case .opencode: return "OpenCode"
        case .antigravity: return "Antigravity"
        }
    }

    /// Caps a banner line and says so with an ellipsis instead of cutting a
    /// word off mid-stream.
    static func truncated(_ value: String, to maximum: Int) -> String {
        guard value.count > maximum, maximum > 1 else { return value }
        return String(value.prefix(maximum - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// "250K", "1.2M", "1M" — no trailing ".0".
    private static func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            let text = String(format: "%.1f", Double(count) / 1_000_000)
            return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + "M"
        }
        if count >= 1_000 { return String(format: "%.0fK", Double(count) / 1_000) }
        return "\(count)"
    }

    private static func contextMilestone(for tokens: Int) -> Int? {
        let milestone = (tokens / 100_000) * 100_000
        return milestone >= 200_000 ? milestone : nil
    }

    private static func formatCost(_ cost: Double) -> String {
        if cost >= 1.0 { return String(format: "$%.0f", cost) }
        return String(format: "$%.2f", cost)
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m \(secs)s" }
        return "\(secs)s"
    }
}
