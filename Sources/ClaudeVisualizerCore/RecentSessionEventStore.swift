import Foundation

/// Equatable over every stored field, `id` included (#177 D): two feeds are
/// equal only when they hold the same event values, so an unchanged feed can be
/// left alone instead of being written back to the observed scanner property,
/// while a re-created event (new `id`) still counts as a change.
public struct RecentSessionEvent: Identifiable, Equatable {
    public let id = UUID()
    public let sessionId: String
    public let provider: String
    public let timestamp: Date
    public let sessionName: String
    public let logicalKey: String
    public let message: String
    public let icon: String
    public let color: String

    public init(
        sessionId: String,
        provider: String = "claude",
        timestamp: Date,
        sessionName: String,
        logicalKey: String? = nil,
        message: String,
        icon: String,
        color: String
    ) {
        self.sessionId = sessionId
        self.provider = provider
        self.timestamp = timestamp
        self.sessionName = sessionName
        self.logicalKey = logicalKey ?? sessionId
        self.message = message
        self.icon = icon
        self.color = color
    }

    fileprivate var stableKey: String {
        "\(provider.lowercased()):\(logicalKey)"
    }
}

/// Maintains dashboard Recent Events from explicit session state transitions.
public struct RecentSessionEventStore {
    public struct SessionSnapshot {
        public let id: String
        public let provider: String
        public let displayName: String
        public let logicalKey: String
        public let isActive: Bool
        public let availableSince: Date?
        public let permitsAvailabilityEvent: Bool

        public init(
            id: String,
            provider: String = "claude",
            displayName: String,
            logicalKey: String? = nil,
            isActive: Bool,
            availableSince: Date? = nil,
            permitsAvailabilityEvent: Bool = true
        ) {
            self.id = id
            self.provider = provider
            self.displayName = displayName
            self.logicalKey = logicalKey ?? id
            self.isActive = isActive
            self.availableSince = availableSince
            self.permitsAvailabilityEvent = permitsAvailabilityEvent
        }

        fileprivate var stableKey: String {
            "\(provider.lowercased()):\(logicalKey)"
        }
    }

    /// Retain twenty finishes; each dashboard displays only the newest six.
    public static let defaultMaxCount = 20
    public static let displayMaxCount = 6
    private var liveKeys: Set<String> = []
    private var goneSince: [String: Date] = [:]

    public private(set) var events: [RecentSessionEvent] = []
    public let maxAge: TimeInterval
    public let maxCount: Int

    public init(
        events: [RecentSessionEvent] = [],
        maxAge: TimeInterval = DomainTiming.RecentEvents.closedSessionEventMaxAge,
        maxCount: Int = defaultMaxCount
    ) {
        self.events = events
        self.maxAge = maxAge
        self.maxCount = maxCount
    }

    /// Canonical full-scan roster. Keeping this in one helper prevents a newly
    /// added provider from being omitted from `activeBlockers`, which would
    /// make that provider's Recent Events rows disappear until its next
    /// provider-specific reconciliation pass.
    public static func combinedActiveBlockers(
        claude: [SessionSnapshot],
        codex: [SessionSnapshot],
        hermes: [SessionSnapshot],
        opencode: [SessionSnapshot] = []
    ) -> [SessionSnapshot] {
        claude + codex + hermes + opencode
    }

    /// Build the all-provider roster for a provider publication while replacing
    /// that provider's previous snapshot with the newly scanned rows.
    public static func canonicalBlockers(
        replacingProvider provider: String,
        current: [SessionSnapshot],
        claude: [SessionSnapshot],
        codex: [SessionSnapshot],
        hermes: [SessionSnapshot],
        opencode: [SessionSnapshot] = []
    ) -> [SessionSnapshot] {
        switch provider.lowercased() {
        case "claude": return current + codex + hermes + opencode
        case "codex": return claude + current + hermes + opencode
        case "hermes": return claude + codex + current + opencode
        case "opencode": return claude + codex + hermes + current
        default: return current + claude + codex + hermes + opencode
        }
    }

    public mutating func reconcile(
        previous: [String: SessionSnapshot],
        current: [SessionSnapshot],
        provider: String? = nil,
        activeBlockers: [SessionSnapshot] = [],
        now: Date = Date()
    ) {
        // Display names of every session that still exists this scan, across
        // both providers (`current` is this provider; `activeBlockers` carries
        // the other provider's live sessions). A session that still exists keeps
        // its finish event regardless of age — only events whose session is gone
        // (a closed branch) age out. Without this, an open-but-long-idle branch
        // lost its "finished at HH:MM" event after the fixed window.
        let liveKeys = Set(current.map(\.stableKey))
            .union(activeBlockers.map(\.stableKey))

        prune(now: now, liveKeys: liveKeys)
        removeAvailabilityEventsForActiveSessions(activeBlockers, provider: nil)
        removeAvailabilityEventsForActiveSessions(current, provider: provider)

        let hadPreviousState = !previous.isEmpty
        let activeBlockedKeys = Set(activeBlockers.filter(\.isActive).map(\.stableKey))
        for session in current where !session.isActive {
            if activeBlockedKeys.contains(session.stableKey) { continue }
            if !session.permitsAvailabilityEvent { continue }
            // Stamp/refresh the finish event for any still-present idle session.
            // `appendAvailabilityEvent` is a no-op for an unchanged same-session
            // row (so an open branch's recorded finish time never drifts), recovers
            // a missing row from the transcript finish time, and replaces a stale
            // same-name row left by a gone/rotated namesake. A working→idle
            // transition (was active) always stamps the fresh finish; an
            // already-idle session does so only when it has a known finish time, so
            // an idle session with nothing to report stays silent (the
            // fast-scan-race / cold-start guard).
            if let prev = previous[session.id] {
                if prev.isActive || session.availableSince != nil {
                    appendAvailabilityEvent(for: session, availableSince: session.availableSince, fallback: now)
                }
            } else if hadPreviousState || session.availableSince != nil {
                appendAvailabilityEvent(for: session, availableSince: session.availableSince, fallback: now)
            }
        }

        prune(now: now, liveKeys: liveKeys)
        capEvents()
    }

    @discardableResult
    public mutating func removeAvailabilityEventsForActiveSessions(
        _ sessions: [SessionSnapshot],
        provider: String? = nil
    ) -> Bool {
        let activeSessions = sessions.filter(\.isActive)
        let activeSessionIds = Set(activeSessions.map(\.id))
        let activeStableKeys = Set(activeSessions.map(\.stableKey))
        guard !activeSessionIds.isEmpty || !activeStableKeys.isEmpty else { return false }

        let previousCount = events.count
        events.removeAll {
            // Only availability ("freed") events are cleared when a session is
            // active again. A gold "accomplished" row is left alone — it's the
            // branch's last finish and stays until a newer finish overrides it
            // (in capEvents) or it scrolls off the cap.
            $0.message == "available"
            && (provider == nil || $0.provider == provider)
            && (activeSessionIds.contains($0.sessionId)
                || activeStableKeys.contains($0.stableKey))
        }
        return events.count != previousCount
    }

    /// Append a golden "accomplished" event (goal met / task list completed).
    /// Orthogonal to availability events — it survives the session staying active.
    public mutating func appendAccomplishedEvent(
        for session: SessionSnapshot,
        message: String,
        timestamp: Date = Date()
    ) {
        if session.isActive || liveKeys.contains(session.stableKey) {
            liveKeys.insert(session.stableKey)
            goneSince.removeValue(forKey: session.stableKey)
        }
        if let last = events.last,
           last.stableKey == session.stableKey,
           last.message == message {
            return
        }
        events.append(
            RecentSessionEvent(
                sessionId: session.id,
                provider: session.provider,
                timestamp: timestamp,
                sessionName: session.displayName,
                logicalKey: session.logicalKey,
                message: message,
                icon: "checkmark.seal.fill",
                color: "gold"
            )
        )
        capEvents()
    }

    public mutating func appendDepartureEvent(for snapshot: SessionSnapshot, timestamp: Date = Date()) {
        guard snapshot.permitsAvailabilityEvent else { return }
        appendAvailabilityEvent(for: snapshot, availableSince: timestamp, fallback: timestamp)
        capEvents()
    }

    /// Age out events. A session that still exists keeps its finish event
    /// regardless of age — `liveKeys` carries the display names of all
    /// currently-present sessions (both providers). Only events whose session is
    /// gone (a closed branch) age out past `maxAge`. This is what keeps an
    /// open-but-long-idle branch's "finished at HH:MM" visible instead of
    /// vanishing once it crosses the window. A bare `prune(now:)` call (no
    /// `liveKeys`) marks previously-live rows gone now; seeded unknown rows use
    /// their event timestamp until a canonical roster establishes their lifetime.
    public mutating func prune(now: Date = Date(), liveKeys: Set<String> = []) {
        for event in events {
            if liveKeys.contains(event.stableKey) {
                goneSince.removeValue(forKey: event.stableKey)
            } else if self.liveKeys.contains(event.stableKey), goneSince[event.stableKey] == nil {
                goneSince[event.stableKey] = now
            }
        }
        self.liveKeys = liveKeys
        events.removeAll { event in
            !liveKeys.contains(event.stableKey)
                && now.timeIntervalSince(goneSince[event.stableKey] ?? event.timestamp) > maxAge
        }
        let retained = Set(events.map(\.stableKey))
        goneSince = goneSince.filter { retained.contains($0.key) }
    }

    /// Normalize the feed to ONE row per branch — its most recent event — then
    /// keep the newest `maxCount` rows TOTAL. A new finish overrides a branch's
    /// previous row (no stacking, no stale rows); on an exact tie a gold
    /// "accomplished" outranks a simultaneous green "available" (a completed goal
    /// shows gold), but a strictly-newer normal finish overrides an older gold.
    /// The result is a simple scrolling list of the most recent finishes across
    /// branches, capped at `maxCount` total across both colors.
    private mutating func capEvents() {
        var latest: [RecentSessionEvent] = []
        for event in events {
            if let idx = latest.firstIndex(where: { $0.stableKey == event.stableKey }) {
                if recentEventOutranks(event, latest[idx]) { latest[idx] = event }
            } else {
                latest.append(event)
            }
        }
        // Evict gone conversations first, oldest first; protect live finishes.
        let survivors = latest.sorted { lhs, rhs in
            let l = liveKeys.contains(lhs.stableKey), r = liveKeys.contains(rhs.stableKey)
            if l != r { return !l }
            return lhs.timestamp == rhs.timestamp ? lhs.stableKey < rhs.stableKey : lhs.timestamp < rhs.timestamp
        }.suffix(max(0, maxCount))
        events = survivors
            .sorted { lhs, rhs in
                lhs.timestamp != rhs.timestamp
                    ? lhs.timestamp < rhs.timestamp
                    : lhs.sessionName < rhs.sessionName
            }
            .map { $0 }
    }

    /// `true` when `candidate` should replace `current` as a branch's single
    /// row: newer wins; on an exact timestamp tie a gold accomplishment beats a
    /// green availability (so a just-completed goal shows gold, not green).
    private func recentEventOutranks(_ candidate: RecentSessionEvent, _ current: RecentSessionEvent) -> Bool {
        if candidate.timestamp != current.timestamp {
            return candidate.timestamp > current.timestamp
        }
        return candidate.color == "gold" && current.color != "gold"
    }

    /// Record (or refresh) a session's "available"/finished event.
    ///
    /// - No row yet for this session/display name → create one stamped with the
    ///   real finish time (`availableSince`), or `fallback` (usually `now`) when
    ///   no finish time is known.
    /// - A row already exists for the SAME session id → keep it untouched, so an
    ///   open branch's recorded finish time does not creep forward when its
    ///   transcript is merely touched while idle.
    /// - A row exists but belongs to a DIFFERENT (gone/rotated) session that
    ///   shared this display name AND we have a strictly-newer real finish time →
    ///   replace it, so a stale namesake can't pin an open branch to a wrong,
    ///   older "finished at" time (events de-dup by display name).
    private mutating func appendAvailabilityEvent(
        for session: SessionSnapshot,
        availableSince: Date?,
        fallback: Date
    ) {
        if let existing = events.first(where: {
            $0.message == "available"
            && ($0.sessionId == session.id || $0.stableKey == session.stableKey)
        }) {
            guard existing.sessionId != session.id,
                  let since = availableSince,
                  since > existing.timestamp else { return }
            events.removeAll {
                $0.message == "available"
                && ($0.sessionId == session.id || $0.stableKey == session.stableKey)
            }
            appendNewAvailability(for: session, timestamp: since)
        } else {
            appendNewAvailability(for: session, timestamp: availableSince ?? fallback)
        }
    }

    private mutating func appendNewAvailability(for session: SessionSnapshot, timestamp: Date) {
        events.append(
            RecentSessionEvent(
                sessionId: session.id,
                provider: session.provider,
                timestamp: timestamp,
                sessionName: session.displayName,
                logicalKey: session.logicalKey,
                message: "available",
                icon: "checkmark.circle.fill",
                color: "green"
            )
        )
    }
}
