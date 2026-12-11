import Foundation

public enum ActivitySourceID: String, Codable, CaseIterable, Sendable {
    case claude
    case codex
    case hermes
    case opencode
    /// #11: T3 Code's Antigravity rows (from another machine today).
    case antigravity
}

public enum ActivitySourceVisibilityMode: String, Codable, CaseIterable, Sendable {
    case auto
    case show
    case hide

    public var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .show: return "Show"
        case .hide: return "Hide"
        }
    }

    public static func migrated(fromLegacyVisible value: Bool?) -> Self {
        guard let value else { return .auto }
        return value ? .auto : .hide
    }
}

public struct ActivitySourceEvidence: Equatable, Sendable {
    public let hasLiveActivity: Bool
    public let hasFreshLimit: Bool
    public let hasEngagedProfile: Bool
    /// The source has SOME presence on this machine even though nothing is live
    /// right now: retained or idle sessions, discovered profiles, a limit reading
    /// (fresh or not), or usage recorded this week or last. Auto keeps such a
    /// source's header visible with an idle summary instead of dropping it.
    public let hasFootprint: Bool

    public init(
        hasLiveActivity: Bool = false,
        hasFreshLimit: Bool = false,
        hasEngagedProfile: Bool = false,
        hasFootprint: Bool = false
    ) {
        self.hasLiveActivity = hasLiveActivity
        self.hasFreshLimit = hasFreshLimit
        self.hasEngagedProfile = hasEngagedProfile
        self.hasFootprint = hasFootprint
    }
}

public enum ActivitySourceVisibilityRules {
    public static func isVisible(
        source: ActivitySourceID,
        mode: ActivitySourceVisibilityMode,
        evidence: ActivitySourceEvidence
    ) -> Bool {
        switch mode {
        case .show:
            return true
        case .hide:
            return false
        case .auto:
            // Owner rule (s120): a provider that exists on this machine must not
            // vanish silently just because nothing is running this minute — that
            // read as "providers missing". Auto hides only a source with no
            // footprint at all; Hide remains the explicit way to remove one.
            if evidence.hasFootprint { return true }
            switch source {
            case .claude, .codex:
                return evidence.hasLiveActivity || evidence.hasFreshLimit
            case .hermes:
                return evidence.hasEngagedProfile
            case .opencode:
                return evidence.hasLiveActivity
            case .antigravity:
                // Like OpenCode: shown while any Antigravity row is listed,
                // working or not (a finished run stays listed).
                return evidence.hasLiveActivity
            }
        }
    }
}
