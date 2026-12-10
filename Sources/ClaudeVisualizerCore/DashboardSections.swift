import Foundation

/// One section of the dashboard window, as listed in Settings › Appearance ›
/// Sections (#72, owner 2026-10-02: "one list" where every section can be
/// dragged into place and set to Show / Auto / Hide). It replaces the two
/// lists that were there before: Tools (Show / Auto / Hide, fixed order) and
/// Provider order (reorderable, no hide).
public enum DashboardSection: String, CaseIterable, Sendable, Identifiable {
    case overview
    case claude
    case codex
    case otherPlans
    case hermes
    case opencode
    /// #11: Antigravity sessions (T3 Code's Gemini driver), today only from
    /// another machine's collector. Right after OpenCode; a saved order from
    /// an older build gets it there through `normalized`.
    case antigravity
    case blobWorld
    case analytics
    case usageReports

    public var id: String { rawValue }

    /// The section's name, as its header reads in the dashboard.
    public var title: String {
        switch self {
        case .overview: return "Overview"
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .otherPlans: return "Other plans"
        case .hermes: return "Hermes"
        case .opencode: return "OpenCode"
        case .antigravity: return "Antigravity"
        case .blobWorld: return "Blob World"
        case .analytics: return "Analytics"
        case .usageReports: return "Usage reports"
        }
    }

    /// What the section holds and what Auto does with it, for the Settings
    /// row. A section that always has something to show says Auto is Show.
    public var detail: String {
        switch self {
        case .overview: return "Tasks, agents, alerts and recent events. Auto is the same as Show."
        case .claude: return "Claude Code sessions and limits. Auto shows it once Claude Code is used here."
        case .codex: return "Codex CLI sessions and limits. Auto shows it once Codex is used here."
        case .otherPlans: return "GLM, Kimi, DeepSeek, OpenRouter, Nous Portal. Auto shows it once one has a reading."
        case .hermes: return "Hermes Agent profiles. Auto shows it once a profile is found."
        case .opencode: return "OpenCode sessions. Auto shows it once OpenCode is used here."
        case .antigravity: return "Antigravity sessions run through T3 Code. Auto shows it while one is listed."
        case .blobWorld: return "The blob scene. Auto shows it while Blob World is on in Connections."
        case .analytics: return "The usage chart. Auto is the same as Show."
        case .usageReports: return "Day, week and month reports. Auto is the same as Show."
        }
    }

    /// False when the section has no "nothing to show yet" state, so Auto
    /// behaves exactly like Show.
    public var autoFollowsActivity: Bool {
        switch self {
        case .overview, .analytics, .usageReports: return false
        case .claude, .codex, .otherPlans, .hermes, .opencode, .antigravity, .blobWorld: return true
        }
    }

    /// The provider-order entry this section stands for, if it is one.
    public var providerItem: ProviderOrderItem? {
        switch self {
        case .claude: return .claude
        case .codex: return .codex
        case .otherPlans: return .otherPlans
        case .hermes: return .hermes
        case .opencode: return .opencode
        case .antigravity: return .antigravity
        case .overview, .blobWorld, .analytics, .usageReports: return nil
        }
    }

    public init(_ provider: ProviderOrderItem) {
        switch provider {
        case .claude: self = .claude
        case .codex: self = .codex
        case .otherPlans: self = .otherPlans
        case .hermes: self = .hermes
        case .opencode: self = .opencode
        case .antigravity: self = .antigravity
        }
    }

    /// A tool: a section with session rows of its own.
    public var isTool: Bool { providerItem?.isTool == true }

    /// An account with limits or a balance (the "Limits on top" block).
    public var hasLimits: Bool { self == .claude || self == .codex || self == .otherPlans }
}

/// The ONE saved section order. The dashboard lists its sections in it, in
/// both layouts and both densities; its provider entries, in the same order,
/// are the `ProviderOrder` the menu-bar popover, analytics and the web
/// dashboard read.
///
/// The default is the order the dashboard used before the setting existed:
/// Overview, Claude, Codex, Other plans, Hermes, OpenCode, Antigravity (#11),
/// Blob World, Analytics, Usage reports.
///
/// Decoding never fails: unknown names and repeats are dropped, and a missing
/// entry is put back after the last entry that precedes it in the default
/// order — which is also how an old provider order migrates (Overview first,
/// the providers as the owner left them, the rest after them).
public struct DashboardSectionOrder: RawRepresentable, Equatable, Sendable {
    public static let standard = DashboardSectionOrder(items: DashboardSection.allCases)

    public private(set) var items: [DashboardSection]

    public init(items: [DashboardSection]) {
        self.items = Self.normalized(items)
    }

    public init?(rawValue: String) {
        let parsed = rawValue
            .split(separator: ",")
            .compactMap { DashboardSection(rawValue: $0.trimmingCharacters(in: .whitespaces)) }
        self.init(items: parsed)
    }

    public var rawValue: String { items.map(\.rawValue).joined(separator: ",") }

    /// A saved section order when there is one; otherwise the old provider
    /// order (Settings › Appearance › Provider order, Round 2) carried over.
    public static func resolved(stored: String?, legacyProviderOrder: ProviderOrder) -> DashboardSectionOrder {
        if let stored, let order = DashboardSectionOrder(rawValue: stored) { return order }
        return migrated(from: legacyProviderOrder)
    }

    public static func migrated(from providerOrder: ProviderOrder) -> DashboardSectionOrder {
        DashboardSectionOrder(items: providerOrder.items.map(DashboardSection.init))
    }

    /// The provider entries, in this order.
    public var providerOrder: ProviderOrder {
        ProviderOrder(items: items.compactMap(\.providerItem))
    }

    public var isDefault: Bool { items == DashboardSection.allCases }

    /// 0-based position; every item has one.
    public func rank(of item: DashboardSection) -> Int {
        items.firstIndex(of: item) ?? items.count
    }

    // MARK: Reordering

    public func canMove(_ item: DashboardSection, by offset: Int) -> Bool {
        guard let index = items.firstIndex(of: item) else { return false }
        return items.indices.contains(index + offset) && offset != 0
    }

    /// ↑ is `-1`, ↓ is `+1`. Out-of-range moves do nothing.
    public mutating func move(_ item: DashboardSection, by offset: Int) {
        guard canMove(item, by: offset), let index = items.firstIndex(of: item) else { return }
        items.swapAt(index, index + offset)
    }

    /// Drag and drop: put `item` where `target` is now — the same result as
    /// pressing ↑ / ↓ until it gets there.
    public mutating func move(_ item: DashboardSection, to target: DashboardSection) {
        guard item != target,
              let from = items.firstIndex(of: item),
              let to = items.firstIndex(of: target) else { return }
        items.remove(at: from)
        items.insert(item, at: to)
    }

    public func moving(_ item: DashboardSection, by offset: Int) -> DashboardSectionOrder {
        var copy = self
        copy.move(item, by: offset)
        return copy
    }

    public func moving(_ item: DashboardSection, to target: DashboardSection) -> DashboardSectionOrder {
        var copy = self
        copy.move(item, to: target)
        return copy
    }

    // MARK: Layout

    /// What the dashboard draws, top to bottom, for the sections that are
    /// visible (already in this order).
    ///
    /// By provider: one block per section. Limits on top: the accounts' limits
    /// become ONE block, placed where the first provider section would be;
    /// Claude, Codex, Hermes, OpenCode and Antigravity then appear as their
    /// tool groups in their own places, and Other plans lives only inside the
    /// limits block. Antigravity has no limits: no source reports Google's.
    public static func blocks(for visible: [DashboardSection], limitsOnTop: Bool) -> [DashboardBlock] {
        guard limitsOnTop else { return visible.map(DashboardBlock.section) }
        let hasLimits = visible.contains(where: \.hasLimits)
        var blocks: [DashboardBlock] = []
        var placedLimits = false
        for section in visible {
            if section.providerItem != nil, hasLimits, !placedLimits {
                blocks.append(.limits)
                placedLimits = true
            }
            if section != .otherPlans { blocks.append(.section(section)) }
        }
        return blocks
    }

    // MARK: -

    private static func normalized(_ raw: [DashboardSection]) -> [DashboardSection] {
        var seen = Set<DashboardSection>()
        var result = raw.filter { seen.insert($0).inserted }
        for (index, item) in DashboardSection.allCases.enumerated() where !seen.contains(item) {
            let predecessors = DashboardSection.allCases[..<index]
            // #11: a provider added in a later build with a named neighbour
            // (Antigravity → OpenCode) follows that neighbour's saved place.
            let neighbour = item.providerItem?.addedAfter.map(DashboardSection.init)
            let anchor = neighbour.flatMap { result.firstIndex(of: $0) }
                ?? predecessors.compactMap { result.firstIndex(of: $0) }.max()
            result.insert(item, at: anchor.map { $0 + 1 } ?? 0)
            seen.insert(item)
        }
        return result
    }
}

/// One block of the dashboard: a section, or the "Limits & balances" block of
/// the Limits on top layout.
public enum DashboardBlock: Hashable, Sendable, Identifiable {
    case section(DashboardSection)
    case limits

    public var id: String {
        switch self {
        case .section(let section): return section.rawValue
        case .limits: return "limits"
        }
    }

    /// Tool groups of the Limits on top layout sit closer together (an inset
    /// divider) than top-level sections.
    public var isToolGroup: Bool {
        if case .section(let section) = self { return section.isTool }
        return false
    }
}

public enum DashboardSectionVisibilityRules {
    /// Show and Hide are absolute; Auto shows the section when it has
    /// something to show. A section whose Auto is Show passes `true`.
    public static func isVisible(_ mode: ActivitySourceVisibilityMode, hasContent: Bool) -> Bool {
        switch mode {
        case .show: return true
        case .hide: return false
        case .auto: return hasContent
        }
    }

    /// The Overview header's summary, open or collapsed.
    public static func overviewSummary(tasks: Int, agents: Int, alerts: Int) -> String {
        if tasks == 0 && agents == 0 && alerts == 0 { return VisualizerLocalization.text("Nothing running") }
        func count(_ n: Int, _ one: String, _ many: String) -> String { VisualizerLocalization.format(n == 1 ? one : many, VisualizerLocalization.argument(n)) }
        return [
            count(tasks, "%@ task", "%@ tasks"),
            count(agents, "%@ agent", "%@ agents"),
            count(alerts, "%@ alert", "%@ alerts"),
        ].joined(separator: " \u{00B7} ")
    }
}
