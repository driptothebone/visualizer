import Foundation

/// One entry in the owner's provider order (Round 2 2026-10-01; since #72 the
/// provider entries of Settings › Appearance › Sections, see
/// `DashboardSectionOrder`). "Other plans" is one entry because the dashboard
/// shows GLM, Kimi and the API balances (DeepSeek, OpenRouter, Nous Portal) as
/// one block, and the popover shows the GLM / Kimi bars in that same place.
public enum ProviderOrderItem: String, CaseIterable, Sendable, Identifiable {
    case claude
    case codex
    case otherPlans
    case hermes
    case opencode
    /// #11: after OpenCode. Not part of the web dashboard's `providerOrder`
    /// yet (`exportKeys`), so older web code keeps reading the order.
    case antigravity

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .otherPlans: return "Other plans"
        case .hermes: return "Hermes"
        case .opencode: return "OpenCode"
        case .antigravity: return "Antigravity"
        }
    }

    /// What the entry moves, in plain words, for the Settings row.
    public var detail: String {
        switch self {
        case .claude: return "Claude Code sessions and Claude limits"
        case .codex: return "Codex CLI sessions and Codex limits"
        case .otherPlans: return "GLM, Kimi, DeepSeek, OpenRouter, Nous Portal"
        case .hermes: return "Hermes Agent profiles"
        case .opencode: return "OpenCode sessions"
        case .antigravity: return "Antigravity sessions"
        }
    }

    /// Does this entry have session rows of its own (a "tool")? Other plans
    /// is accounts only, so tool-only lists skip it.
    public var isTool: Bool { self != .otherPlans }

    /// The entry a saved order from an older build places this one after
    /// (#5 design check 3). nil: after the last earlier default entry.
    public var addedAfter: ProviderOrderItem? {
        self == .antigravity ? .opencode : nil
    }
}

/// The ONE saved provider order. Every surface that lists providers as rows
/// (menu-bar popover, dashboard in both layouts, the limits block, the
/// Settings tool rows, analytics and the web dashboard through `state.json`)
/// reads this value and filters it to the entries it shows, so moving Codex
/// above Claude moves it everywhere at once.
///
/// The default is exactly the order every surface used before the setting
/// existed: Claude, Codex, Other plans, Hermes, OpenCode; Antigravity (#11)
/// follows OpenCode.
///
/// Stored in `UserDefaults` under `defaultsKey` as a comma-separated list.
/// Decoding never fails: unknown names and repeats are dropped, and an entry
/// missing from the stored list (a provider added in a later build) is put
/// back after the last entry that precedes it in the default order.
public struct ProviderOrder: RawRepresentable, Equatable, Sendable {
    public static let defaultsKey = "providerOrder"
    public static let standard = ProviderOrder(items: ProviderOrderItem.allCases)

    public private(set) var items: [ProviderOrderItem]

    public init(items: [ProviderOrderItem]) {
        self.items = Self.normalized(items)
    }

    public init?(rawValue: String) {
        let parsed = rawValue
            .split(separator: ",")
            .compactMap { ProviderOrderItem(rawValue: $0.trimmingCharacters(in: .whitespaces)) }
        self.init(items: parsed)
    }

    public var rawValue: String { items.map(\.rawValue).joined(separator: ",") }

    /// The saved order, for code outside a view (the state exporter). Views
    /// read the same key through `@AppStorage(ProviderOrder.defaultsKey)`.
    public static func stored(in defaults: UserDefaults = .standard) -> ProviderOrder {
        defaults.string(forKey: defaultsKey).flatMap(ProviderOrder.init(rawValue:)) ?? .standard
    }

    public var isDefault: Bool { items == ProviderOrderItem.allCases }

    /// 0-based position; every item has one.
    public func rank(of item: ProviderOrderItem) -> Int {
        items.firstIndex(of: item) ?? items.count
    }

    /// `values` in this order. Stable: values that map to the same entry keep
    /// their relative order.
    public func sorted<T>(_ values: [T], by item: (T) -> ProviderOrderItem) -> [T] {
        values.enumerated()
            .sorted { lhs, rhs in
                let left = rank(of: item(lhs.element)), right = rank(of: item(rhs.element))
                return left != right ? left < right : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// Only the tools (no "Other plans"), in this order.
    public var tools: [ProviderOrderItem] { items.filter(\.isTool) }

    // MARK: Reordering

    public func canMove(_ item: ProviderOrderItem, by offset: Int) -> Bool {
        guard let index = items.firstIndex(of: item) else { return false }
        return items.indices.contains(index + offset) && offset != 0
    }

    /// ↑ is `-1`, ↓ is `+1`. Out-of-range moves do nothing.
    public mutating func move(_ item: ProviderOrderItem, by offset: Int) {
        guard canMove(item, by: offset), let index = items.firstIndex(of: item) else { return }
        items.swapAt(index, index + offset)
    }

    /// Drag and drop: put `item` where `target` is now. Dropping on a row
    /// below moves the item under it; on a row above, above it — the same
    /// result as pressing ↑ / ↓ until it gets there.
    public mutating func move(_ item: ProviderOrderItem, to target: ProviderOrderItem) {
        guard item != target,
              let from = items.firstIndex(of: item),
              let to = items.firstIndex(of: target) else { return }
        items.remove(at: from)
        items.insert(item, at: to)
    }

    public func moving(_ item: ProviderOrderItem, by offset: Int) -> ProviderOrder {
        var copy = self
        copy.move(item, by: offset)
        return copy
    }

    public func moving(_ item: ProviderOrderItem, to target: ProviderOrderItem) -> ProviderOrder {
        var copy = self
        copy.move(item, to: target)
        return copy
    }

    // MARK: Web dashboard

    /// The entries the web dashboard knows. Its code refuses a whole
    /// `providerOrder` list with an unknown name (and falls back to the
    /// default order), so entries added after it stay out of the export
    /// until the page learns them (#5 design check 3: Antigravity).
    public static let webKnownItems: [ProviderOrderItem] = [.claude, .codex, .otherPlans, .hermes, .opencode]

    /// What `state.json` carries as `providerOrder`: the entry names the web
    /// dashboard knows, in order.
    public var exportKeys: [String] { items.filter(Self.webKnownItems.contains).map(\.rawValue) }

    /// Reads an exported `providerOrder` back. Anything that is not a list of
    /// known names gives nil, so a peer can never inject a value.
    public static func fromExport(_ raw: Any?) -> ProviderOrder? {
        guard let names = raw as? [String], !names.isEmpty, names.count <= 32 else { return nil }
        let known = names.compactMap(ProviderOrderItem.init(rawValue:))
        guard known.count == names.count else { return nil }
        return ProviderOrder(items: known)
    }

    // MARK: Analytics

    /// The order entry a usage-history series belongs to, by its key or its
    /// label (tool: Claude Code, Codex CLI, Hermes, OpenCode; provider family:
    /// Anthropic, OpenAI, Z.ai, Kimi, DeepSeek, OpenRouter, Nous Portal).
    /// Models, machines and anything else answer nil.
    public static func item(forUsageSeries keyOrLabel: String) -> ProviderOrderItem? {
        let folded = keyOrLabel.lowercased().filter { !$0.isWhitespace }
        switch folded {
        case "claudecode", "anthropic": return .claude
        case "codexcli", "openai": return .codex
        case "hermes": return .hermes
        case "opencode": return .opencode
        case "antigravity": return .antigravity
        case "zai", "z.ai", "glm", "kimi", "deepseek", "openrouter", "nous", "nousportal": return .otherPlans
        default: return nil
        }
    }

    /// Analytics series (stack and legend order). The default order leaves
    /// the chart exactly as before (largest first / palette order); a custom
    /// order puts the mapped series first, in the owner's order, and keeps
    /// every other series after them in their existing order.
    public func orderedUsageSeries<T>(_ series: [T], key: (T) -> String) -> [T] {
        guard !isDefault else { return series }
        return series.enumerated()
            .sorted { lhs, rhs in
                let left = Self.item(forUsageSeries: key(lhs.element)).map(rank(of:)) ?? items.count
                let right = Self.item(forUsageSeries: key(rhs.element)).map(rank(of:)) ?? items.count
                return left != right ? left < right : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    // MARK: -

    private static func normalized(_ raw: [ProviderOrderItem]) -> [ProviderOrderItem] {
        var seen = Set<ProviderOrderItem>()
        var result = raw.filter { seen.insert($0).inserted }
        // Put back any missing entry right after the last of the entries
        // that come before it in the default order. An entry added in a
        // later build with a named neighbour goes right after that neighbour
        // wherever the owner put it (#11: Antigravity follows OpenCode).
        for (index, item) in ProviderOrderItem.allCases.enumerated() where !seen.contains(item) {
            let predecessors = ProviderOrderItem.allCases[..<index]
            let anchor = item.addedAfter.flatMap { result.firstIndex(of: $0) }
                ?? predecessors.compactMap { result.firstIndex(of: $0) }.max()
            result.insert(item, at: anchor.map { $0 + 1 } ?? 0)
            seen.insert(item)
        }
        return result
    }
}
