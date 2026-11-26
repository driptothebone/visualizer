import Foundation

/// Settings › Appearance › Dashboard › Overview (#180): which overview the
/// desktop dashboard draws. Its own `UserDefaults` key beside
/// `dashboardCompactMode`, so the density toggle never rewrites it and it
/// never rewrites the density. The web dashboard does not read it.
public enum DashboardOverviewStyle: String, CaseIterable, Sendable, Identifiable {
    /// Today's behaviour and the default: compact mode draws the one-line
    /// overview strip, detailed mode the large overview panel.
    case followDensity = "follow"
    /// The large overview panel in both densities. Session rows, limit rows
    /// and every other compact-mode piece still follow the density toggle.
    case alwaysLarge

    /// The `@AppStorage` key the dashboard and Settings read.
    public static let defaultsKey = "dashboardOverviewStyle"
    public static let defaultStyle: DashboardOverviewStyle = .followDensity

    public var id: String { rawValue }

    /// A stored value, or the default when it is missing or unknown (the same
    /// fallback `@AppStorage` applies to a raw value it cannot decode).
    public init(storedValue: String?) {
        self = storedValue.flatMap(DashboardOverviewStyle.init(rawValue:)) ?? .defaultStyle
    }

    /// The saved choice in `defaults`.
    public static func load(from defaults: UserDefaults) -> DashboardOverviewStyle {
        DashboardOverviewStyle(storedValue: defaults.string(forKey: defaultsKey))
    }
}

/// What the overview section draws under its header (#180).
public enum DashboardOverviewPresentation: Equatable, Sendable {
    /// The one-line chips (tasks, agents, the alert/risk chip) and the
    /// compact Recent events capsules.
    case compactStrip
    /// The large overview panel: Active tasks, Active agents, Alerts and
    /// Recent events.
    case largePanel
}

/// Which overview pieces the dashboard draws (#180). The compact chips and
/// their popovers follow the density toggle alone; the Overview setting only
/// picks the large panel and, with it, drops the one chip that would repeat
/// the panel's Alerts list.
public struct DashboardOverviewLayout: Equatable, Sendable {
    /// The compact task/agent chips and their popovers: exactly in compact mode.
    public let showsCompactChips: Bool
    /// The compact alert/risk chip: only with the strip, never next to the panel.
    public let showsCompactAlertChip: Bool
    /// The compact Recent events capsules: only with the strip (the panel
    /// has its own Recent events).
    public let showsCompactRecentEvents: Bool
    /// The large overview panel, with its own Alerts and Recent events.
    public let showsLargePanel: Bool

    public init(showsCompactChips: Bool, showsCompactAlertChip: Bool,
                showsCompactRecentEvents: Bool, showsLargePanel: Bool) {
        self.showsCompactChips = showsCompactChips
        self.showsCompactAlertChip = showsCompactAlertChip
        self.showsCompactRecentEvents = showsCompactRecentEvents
        self.showsLargePanel = showsLargePanel
    }
}

public enum DashboardOverviewRules {
    /// The overview's form for a style and the dashboard's density. Only the
    /// overview block reads this; everything else follows `isCompactMode`.
    public static func presentation(style: DashboardOverviewStyle, isCompactMode: Bool) -> DashboardOverviewPresentation {
        switch style {
        case .followDensity: return isCompactMode ? .compactStrip : .largePanel
        case .alwaysLarge: return .largePanel
        }
    }

    /// The compact alert/risk chip shows only with the strip. With the large
    /// panel (detailed mode, or compact + Always large) the panel's own
    /// Alerts list is the one place alerts appear, so nothing shows twice.
    /// The task/agent chips are not affected (see `layout`).
    public static func showsCompactAlertChip(style: DashboardOverviewStyle, isCompactMode: Bool) -> Bool {
        presentation(style: style, isCompactMode: isCompactMode) == .compactStrip
    }

    /// The overview pieces for a style and the dashboard's density (#180).
    /// Follow: compact = chips + alert chip + compact events, detailed =
    /// panel only, as before. Always large + compact keeps the task/agent
    /// chips and popovers (they follow the density toggle) and adds the
    /// panel, without the alert chip or the compact events the panel
    /// already shows.
    public static func layout(style: DashboardOverviewStyle, isCompactMode: Bool) -> DashboardOverviewLayout {
        let form = presentation(style: style, isCompactMode: isCompactMode)
        return DashboardOverviewLayout(
            showsCompactChips: isCompactMode,
            showsCompactAlertChip: isCompactMode && showsCompactAlertChip(style: style, isCompactMode: isCompactMode),
            showsCompactRecentEvents: form == .compactStrip,
            showsLargePanel: form == .largePanel)
    }
}
