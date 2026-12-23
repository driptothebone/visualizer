import Foundation
import UserNotifications
import ClaudeVisualizerCore

/// Manages native macOS notifications for session events.
/// Users configure sound, banner style, etc. in System Settings > Notifications.
@MainActor
class NotificationManager {
    static let shared = NotificationManager()

    private enum NotificationSound {
        case glass
        case hero
        case funk
        case morse

        var name: UNNotificationSoundName {
            switch self {
            case .glass: return UNNotificationSoundName("Glass.aiff")
            case .hero: return UNNotificationSoundName("Hero.aiff")
            case .funk: return UNNotificationSoundName("Funk.aiff")
            case .morse: return UNNotificationSoundName("Morse.aiff")
            }
        }

        init(_ sound: NotificationDecisionRules.Sound) {
            switch sound {
            case .glass: self = .glass
            case .hero: self = .hero
            case .funk: self = .funk
            case .morse: self = .morse
            }
        }
    }

    /// Track which notifications have been sent to avoid duplicates
    private var sentNotifications: Set<String> = []
    /// Track latest hook event identity to detect new blocks even when the displayed list is capped.
    private var previousHookBlockKey: String?
    /// Per-provider baseline flag. `false` on the very first `checkAndNotify`
    /// after app launch — used to suppress threshold-crossing notifications
    /// for state that already existed before the previous run exited.
    private var hasBaselineByProvider: [SessionProvider: Bool] = [:]
    /// Last observed provider limits used to emit only real threshold/bucket crossings.
    private var previousRateLimitsByProvider: [SessionProvider: RateLimits] = [:]
    /// Per-trigger settings
    var settings: NotificationSettings = NotificationSettings.load()

    private init() {}

    /// Request notification permission on first launch
    func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    /// Check all sessions and fire notifications for state changes
    func checkAndNotify(
        sessions: [ClaudeSession],
        previousSessions: [String: ClaudeSession],
        rateLimits: RateLimits?,
        recentHookBlocks: [HookBlockEntry],
        provider: SessionProvider = .claude
    ) {
        let now = Date()
        let hasBaseline = hasBaselineByProvider[provider] ?? false
        let candidates = NotificationDecisionRules.candidates(
            sessions: sessions.map(Self.notificationSnapshot(for:)),
            previousSessions: previousSessions.mapValues(Self.notificationSnapshot(for:)),
            rateLimits: rateLimits,
            previousRateLimits: previousRateLimitsByProvider[provider],
            latestHookBlock: provider == .claude ? recentHookBlocks.last : nil,
            previousHookBlockKey: previousHookBlockKey,
            provider: provider,
            settings: settings.decisionSettings,
            now: now,
            resetTimeText: { Self.timeFormatter.string(from: $0) },
            hasBaseline: hasBaseline
        )

        for candidate in candidates {
            send(candidate)
        }

        if provider == .claude {
            previousHookBlockKey = recentHookBlocks.last?.notificationKey
        }
        hasBaselineByProvider[provider] = true
        if let rateLimits {
            previousRateLimitsByProvider[provider] = rateLimits
        }
    }

    /// A price-list flag (s125, `PricingHealthMonitor`). Opt-in: the monitor
    /// only calls this when the owner turned price notifications on, and it
    /// keeps its own durable record of which flags were already announced.
    func deliverPricingFlag(id: String, summary: String) {
        send(id: "pricing-\(id)", title: "Price list needs a check", body: summary, sound: nil)
    }

    private static func notificationSnapshot(for session: ClaudeSession) -> NotificationDecisionRules.SessionSnapshot {
        NotificationDecisionRules.SessionSnapshot(
            id: session.id,
            displayName: session.displayName,
            contextWindowUsed: session.usage?.contextWindowUsed,
            contextUsageFraction: session.contextCapacitySource == .estimated ? nil : session.usage?.contextUsageFraction,
            cacheVelocity: session.cacheVelocity,
            totalCacheCreation: session.totalCacheCreation,
            activeSubagentCount: session.activeSubagentCount,
            currentTaskIsActive: session.currentTaskIsActive,
            currentTaskStart: session.currentTaskStart,
            jsonlLastModifiedAt: session.jsonlLastModifiedAt,
            lastEntryDate: session.lastEntryDate,
            estimatedCostUSD: session.hasCompleteCost ? session.estimatedCostUSD : nil,
            turnCount: session.totalTurnCount,
            accomplishedAt: session.accomplishedAt,
            hasAuthoritativeOperationalStatus: session.hasAuthoritativeOperationalStatus
        )
    }

    // MARK: - Send

    private func send(_ candidate: NotificationDecisionRules.Candidate) {
        send(
            id: candidate.id,
            title: candidate.title,
            body: candidate.body,
            sound: candidate.sound.map(NotificationSound.init)
        )
    }

    private func send(id: String, title: String, body: String, sound: NotificationSound?) {
        guard !sentNotifications.contains(id) else { return }
        sentNotifications.insert(id)

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let sound {
            content.sound = UNNotificationSound(named: sound.name)
        }

        let request = UNNotificationRequest(
            identifier: "claude-viz-\(id)",
            content: content,
            trigger: nil // deliver immediately
        )
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Helpers

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.timeZone = .autoupdatingCurrent
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

}

private extension NotificationSettings {
    var decisionSettings: NotificationDecisionRules.Settings {
        NotificationDecisionRules.Settings(
            contextMilestones: contextMilestones,
            cacheHigh: cacheHigh,
            cacheCritical: cacheCritical,
            cacheVelocity: cacheVelocity,
            rateLimitFiveHour: rateLimitFiveHour,
            rateLimitWeekly: rateLimitWeekly,
            rateLimitFable: rateLimitFable,
            hookBlocks: hookBlocks,
            claudeTaskCompletion: claudeTaskCompletion,
            sessionDeath: sessionDeath,
            codexTaskCompletion: codexTaskCompletion,
            hermesTaskCompletion: hermesTaskCompletion,
            accomplished: accomplished
        )
    }
}
