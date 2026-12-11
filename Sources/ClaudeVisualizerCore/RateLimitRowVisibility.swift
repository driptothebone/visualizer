import Foundation

/// Pure decision for which account-level rate-limit rows to render, given the
/// user's per-row visibility preference and each window's current usage.
///
/// Customizable limit rows (productization P1): a user may show only the 5h row,
/// only the weekly row, both, or neither. The persisted preference lives in the
/// app layer (`DisplayPreferences`); this helper only decides visibility so the
/// rule is regression-testable without launching SwiftUI.
///
/// Safety rule (P1 acceptance — *"row collapsing must not hide error status"*):
/// a row the user has hidden is FORCE-SHOWN whenever its window is at or above
/// the alert floor, so turning a row off can never suppress an at-limit warning.
/// Crossing the usage floor forces the row back; mere staleness does not — a
/// reset/old window is informational, not an alert, and forcing on staleness
/// would defeat the toggle entirely. An absent window (nil percentage — never a
/// fabricated 0%) is never forced.
public enum RateLimitRowVisibility {
    /// Usage percentage at/above which a user-hidden row is force-shown. Matches
    /// the app-wide severity ramp's orange floor (80) used by `rateLimitColor`.
    public static let alertFloorPercent = 80

    public struct Decision: Equatable, Sendable {
        public let showFiveHour: Bool
        public let showWeekly: Bool
        public let showFable: Bool

        public init(showFiveHour: Bool, showWeekly: Bool, showFable: Bool = false) {
            self.showFiveHour = showFiveHour
            self.showWeekly = showWeekly
            self.showFable = showFable
        }

        /// True when no row will render — the caller may drop the whole
        /// rate-limit block rather than emit an empty container.
        public var isEmpty: Bool { !showFiveHour && !showWeekly && !showFable }
    }

    /// - Parameters:
    ///   - showFiveHour: user preference to show the 5h row.
    ///   - showWeekly: user preference to show the weekly row.
    ///   - fiveHourPercent: the 5h window's EFFECTIVE percentage, or nil when the
    ///     provider reports no such window (never fabricated).
    ///   - weeklyPercent: the weekly window's EFFECTIVE percentage, or nil.
    public static func decide(
        showFiveHour: Bool,
        showWeekly: Bool,
        showFable: Bool = false,
        fiveHourPercent: Int?,
        weeklyPercent: Int?,
        fablePercent: Int? = nil
    ) -> Decision {
        Decision(
            showFiveHour: showFiveHour || isAtOrAboveFloor(fiveHourPercent),
            showWeekly: showWeekly || isAtOrAboveFloor(weeklyPercent),
            showFable: showFable || isAtOrAboveFloor(fablePercent)
        )
    }

    private static func isAtOrAboveFloor(_ percent: Int?) -> Bool {
        guard let percent else { return false }
        return percent >= alertFloorPercent
    }

    /// Plan 5: the SAME rule applied to an ordered, provider-defined window
    /// collection instead of the legacy fixed slots.
    ///
    /// A connector may report one window, three windows, or a weekly limit in the
    /// primary slot, so visibility cannot be decided per legacy slot. The rules
    /// are unchanged: every reported account window is renderable, a hidden row is
    /// force-shown at/above the alert floor, model-specific buckets are not account
    /// quota, and an absent window is never fabricated.
    public struct OrderedDecision: Equatable, Sendable {
        public let visible: [SubscriptionCapacityWindow]
        public let isEmpty: Bool

        public init(visible: [SubscriptionCapacityWindow], isEmpty: Bool) {
            self.visible = visible
            self.isEmpty = isEmpty
        }
    }

    public static func decideOrdered(
        windows: [SubscriptionCapacityWindow],
        rowVisible: Bool,
        accountVisible: Bool,
        now: Date
    ) -> OrderedDecision {
        guard accountVisible else {
            return OrderedDecision(visible: [], isEmpty: true)
        }
        let visible = windows.filter { window in
            window.isAccountQuotaBucket
                && (rowVisible || isAtOrAboveFloor(window.effectivePercentage(now: now)))
        }
        return OrderedDecision(visible: visible, isEmpty: visible.isEmpty)
    }
}

/// Persistable provider-specific row choices. Claude and Codex are intentionally
/// independent; Hermes has no account-quota rows on this surface.
public struct ProviderRateLimitRowSelection: Equatable, Sendable, Codable {
    public var claudeFiveHour: Bool
    public var claudeWeekly: Bool
    public var claudeFable: Bool
    public var codexFiveHour: Bool
    public var codexWeekly: Bool
    public var nousGauges: Bool

    public init(
        claudeFiveHour: Bool = false,
        claudeWeekly: Bool = true,
        claudeFable: Bool = false,
        codexFiveHour: Bool = false,
        codexWeekly: Bool = true,
        nousGauges: Bool = true
    ) {
        self.claudeFiveHour = claudeFiveHour
        self.claudeWeekly = claudeWeekly
        self.claudeFable = claudeFable
        self.codexFiveHour = codexFiveHour
        self.codexWeekly = codexWeekly
        self.nousGauges = nousGauges
    }

    private enum CodingKeys: String, CodingKey {
        case claudeFiveHour
        case claudeWeekly
        case claudeFable
        case codexFiveHour
        case codexWeekly
        case nousGauges
        case showFiveHourRow
        case showWeeklyRow
        case showFable5Row
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        nousGauges = try container.decodeIfPresent(Bool.self, forKey: .nousGauges) ?? true
        let legacyFiveHour = try container.decodeIfPresent(Bool.self, forKey: .showFiveHourRow)
        let legacyWeekly = try container.decodeIfPresent(Bool.self, forKey: .showWeeklyRow)
        let legacyFable = try container.decodeIfPresent(Bool.self, forKey: .showFable5Row)
        // Claude stopped publishing a 5-hour window (late Oct 2026), as Codex
        // did earlier: the row stays available but starts off. A saved choice wins.
        claudeFiveHour = try container.decodeIfPresent(Bool.self, forKey: .claudeFiveHour)
            ?? legacyFiveHour ?? false
        claudeWeekly = try container.decodeIfPresent(Bool.self, forKey: .claudeWeekly)
            ?? legacyWeekly ?? true
        claudeFable = try container.decodeIfPresent(Bool.self, forKey: .claudeFable)
            ?? legacyFable ?? false
        codexFiveHour = try container.decodeIfPresent(Bool.self, forKey: .codexFiveHour)
            ?? legacyFiveHour ?? false
        codexWeekly = try container.decodeIfPresent(Bool.self, forKey: .codexWeekly)
            ?? legacyWeekly ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(claudeFiveHour, forKey: .claudeFiveHour)
        try container.encode(claudeWeekly, forKey: .claudeWeekly)
        try container.encode(claudeFable, forKey: .claudeFable)
        try container.encode(codexFiveHour, forKey: .codexFiveHour)
        try container.encode(codexWeekly, forKey: .codexWeekly)
        try container.encode(nousGauges, forKey: .nousGauges)
    }

    public func selection(for provider: SessionProvider) -> RateLimitRowVisibility.Decision {
        switch provider {
        case .claude:
            return .init(
                showFiveHour: claudeFiveHour,
                showWeekly: claudeWeekly,
                showFable: claudeFable
            )
        case .codex:
            return .init(showFiveHour: codexFiveHour, showWeekly: codexWeekly)
        case .hermes:
            return .init(showFiveHour: false, showWeekly: false)
        // OpenCode exposes no subscription windows at all, so its lane never
        // shows a quota row (nothing is ever fabricated for it).
        case .opencode:
            return .init(showFiveHour: false, showWeekly: false)
        // Issue #11: no source reports Google or Antigravity limits.
        case .antigravity:
            return .init(showFiveHour: false, showWeekly: false)
        }
    }
}
