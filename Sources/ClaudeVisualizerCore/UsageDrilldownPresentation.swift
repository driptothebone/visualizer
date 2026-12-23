import Foundation
import VisualizerSearch

/// #211: names for everything in a `UsageDrilldownUsage`, made once per read.
/// Session names come from the same directory and fallback as the report's own.
public struct UsageDrilldownLabels: Sendable {
    private var titles: [UsageReportDimension: [String: String]] = [:]
    /// What a search compares, per value: its name, and a model's own id.
    private var searchTexts: [UsageReportDimension: [String: String]] = [:]

    public init(usage: UsageDrilldownUsage, directory: [UsageReportDashboard.SessionDirectoryEntry], machines: [String: String],
                timeZone: TimeZone = .current) {
        for dimension in UsageDrilldownUsage.dimensions where dimension != .childSession {
            let keys = usage.keys(dimension)
            switch dimension {
            case .project:
                titles[dimension] = Self.named(keys, UsageProjectAssignments.projectLabel)
            case .model:
                var short = Self.named(keys) { let name = ModelDisplayName.shortName(for: $0); return name.isEmpty ? $0 : name }
                // Two model ids with one short name keep their ids.
                let shared = Dictionary(grouping: short.keys, by: { short[$0]! }).values.filter { $0.count > 1 }
                for key in shared.joined() { short[key] = key }
                titles[dimension] = short
            case .harness: titles[dimension] = Self.named(keys, UsageReportDashboard.harnessTitle)
            case .profile: titles[dimension] = UsageReportDashboard.profileDisplayNames(keys)
            case .provider: titles[dimension] = Self.named(keys, UsageReportPresentationSnapshot.providerName)
            default: titles[dimension] = Self.named(keys) { machines[$0] ?? PeerMachineNaming.fallbackLabel }
            }
        }
        var shown: [UsageReportDimension: Set<String>] = [:]
        for (dimension, names) in titles {
            shown[dimension] = Set(names.keys.filter { key in
                Self.isShowable(key) && !Self.isPrivate(dimension, key)
            })
            for key in names.keys where shown[dimension]?.contains(key) != true {
                titles[dimension]?[key] = Self.isPrivate(dimension, key)
                    ? VisualizerLocalization.text("Other machine")
                    : UsageReportDashboard.unattributedRowLabel(dimension)
            }
        }
        let known = Dictionary(directory.map { ($0.rawID, $0) }, uniquingKeysWith: { first, _ in first })
        var items: [SessionLabelDisambiguator.Item] = []
        for session in usage.breakdown().sessions {
            guard let key = session.key else { continue }
            let start = session.firstMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
            let label: String
            if let entry = known[key], SessionFolderName.title(entry.title) != nil {
                label = UsageReportDashboard.sessionLabel(entry, timeZone: timeZone).title
            } else {
                func first(_ dimension: UsageReportDimension) -> String? {
                    session.parts[dimension]?.first {
                        shown[dimension]?.contains($0) == true && !(dimension == .project && $0.hasPrefix(UsageProjectAssignments.noProjectPrefix))
                    }
                }
                // The date has a dedicated place in the row. A peer's
                // session id is only a key, never part of its visible title.
                if let project = first(.project), let name = titles[.project]?[project] {
                    label = name
                } else if let profile = first(.profile), let name = titles[.profile]?[profile] {
                    label = VisualizerLocalization.format("%@ session", name)
                } else if let tool = first(.harness), let name = titles[.harness]?[tool] {
                    label = VisualizerLocalization.format("%@ session", name)
                } else {
                    label = VisualizerLocalization.text("Session")
                }
            }
            items.append(.init(key: key, label: label, startedAt: known[key]?.startedAt ?? start))
        }
        titles[.childSession] = SessionLabelDisambiguator.labels(items)
        for dimension in titles.keys { indexSearch(dimension, ids: dimension == .model ? shown[.model] ?? [] : []) }
    }

    private mutating func indexSearch(_ dimension: UsageReportDimension, ids: Set<String> = []) {
        searchTexts[dimension] = Dictionary(uniqueKeysWithValues: (titles[dimension] ?? [:]).map { key, title in
            (key, UsageDrilldownText.searchable(ids.contains(key) ? title + "\n" + key : title))
        })
    }

    func searchText(_ dimension: UsageReportDimension, _ key: String?) -> String {
        key.flatMap { searchTexts[dimension]?[$0] } ?? UsageDrilldownText.searchable(title(dimension, key))
    }

    private static func named(_ keys: [String], _ name: (String) -> String) -> [String: String] {
        Dictionary(uniqueKeysWithValues: keys.map { ($0, name($0)) })
    }

    private static func isPrivate(_ dimension: UsageReportDimension, _ key: String) -> Bool {
        if key == UsageHistoryDocument.otherMachineFold { return true }
        if dimension == .project { return UsageHistoryDocument.isPrivateProject(key) }
        return dimension == .profile && PeerUsageExchange.isOpaque(key)
    }

    /// A folder path or other private text is never shown, only counted.
    static func isShowable(_ key: String) -> Bool { UsageReportLabel.safe(key) != UsageReportLabel.unavailable }

    /// The name of one value. A value that has no usage in the range (a filter
    /// opened from elsewhere) still gets its plain name, never a raw session id.
    public func title(_ dimension: UsageReportDimension, _ key: String?) -> String {
        guard let key else { return UsageReportDashboard.unattributedRowLabel(dimension) }
        if let title = titles[dimension]?[key] { return title }
        if Self.isPrivate(dimension, key) { return VisualizerLocalization.text("Other machine") }
        let ledgerKey = UsageDrilldownUsage.ledgerKey(key, dimension: dimension)
        if let title = titles[dimension]?[ledgerKey] { return title }
        guard dimension == .childSession || Self.isShowable(key) else { return UsageReportDashboard.unattributedRowLabel(dimension) }
        switch dimension {
        case .project: return UsageProjectAssignments.projectLabel(ledgerKey)
        case .model:
            let name = ModelDisplayName.shortName(for: key)
            return name.isEmpty ? key : name
        case .harness: return UsageReportDashboard.harnessTitle(key)
        case .profile: return UsageReportDashboard.profileDisplayName(key)
        case .provider: return UsageReportPresentationSnapshot.providerName(ledgerKey)
        case .machine: return PeerMachineNaming.fallbackLabel
        default: return "Session outside this period"
        }
    }

    /// The same names after a machine was renamed; no ledger read.
    public func renamed(machines: [String: String]) -> Self {
        var copy = self
        for key in (copy.titles[.machine] ?? [:]).keys { copy.titles[.machine]?[key] = machines[key] ?? PeerMachineNaming.fallbackLabel }
        copy.indexSearch(.machine)
        return copy
    }
}

/// One line of a drill-down list.
public struct UsageDrilldownRow: Identifiable, Sendable {
    public let step: UsageDrilldownFilter.Step
    public let title: String
    /// What the title does not say: a session's tool, project, machine, model
    /// and the number of sessions any other row holds.
    public let detail: String
    /// Kept separate so a long name never truncates half a date.
    public let dates: String?
    public let amount: UsageDrilldownAmount
    /// Part of the tokens listed (0...1).
    public let share: Double
    public let lastMs: Int64?
    let searchText: String

    public var id: String { "\(step.dimension.rawValue)|\(step.key ?? "")" }
    /// Usage with no value recorded, or in no project.
    var isRemainder: Bool {
        step.key == nil || (step.dimension == .project && step.key?.hasPrefix(UsageProjectAssignments.noProjectPrefix) == true)
    }
    public var tokensText: String { UsageDrilldownText.tokens(amount.tokens) }
    public var priceText: String { UsageDrilldownText.price(amount) }
}

public struct UsageDrilldownSection: Identifiable, Sendable {
    public let dimension: UsageReportDimension
    public let rows: [UsageDrilldownRow]
    public var id: String { dimension.rawValue }

    /// The rows that contain every word of `query`, in their order.
    public func matching(_ query: String) -> [UsageDrilldownRow] {
        let search = MenuSearchQuery(query)
        guard !search.isEmpty else { return rows }
        return rows.filter { search.matchesIndexed($0.searchText) }
    }
}

public enum UsageDrilldownOrder: String, CaseIterable, Sendable { case price, tokens }

/// Everything one opened selection shows, ready to draw.
public struct UsageDrilldownPage: Sendable {
    public let filter: UsageDrilldownFilter
    public let breakdown: UsageDrilldownUsage.Breakdown
    /// The dimensions still open, then sessions; empty ones are left out.
    public let sections: [UsageDrilldownSection]
    /// Sessions the opened session started.
    public let started: [UsageDrilldownRow]
    /// The session that started the opened one, if it has usage in the range.
    public let startedBy: UsageDrilldownFilter.Step?

    public init(usage: UsageDrilldownUsage, labels: UsageDrilldownLabels, filter: UsageDrilldownFilter = .init(),
                scope: UsageBillingScope = .both, order: UsageDrilldownOrder = .price,
                hiddenProfiles: Set<String> = [], timeZone: TimeZone = AccountingCalendar.timeZone) {
        let breakdown = usage.breakdown(filter, scope: scope)
        self.filter = filter
        self.breakdown = breakdown
        var sections: [UsageDrilldownSection] = []
        for dimension in UsageDrilldownUsage.dimensions where filter.step(dimension) == nil && dimension != .childSession {
            var rows = breakdown.rows[dimension] ?? []
            // A dimension nothing here recorded (no profiles, say) is no breakdown.
            guard rows.contains(where: { $0.key != nil }) else { continue }
            if dimension == .profile { rows.removeAll { hiddenProfiles.contains(($0.key ?? "").lowercased()) } }
            let built = rows.map { row -> UsageDrilldownRow in
                let title = labels.title(dimension, row.key)
                return Self.row(.init(dimension, row.key), title: title, detail: UsageDrilldownText.sessions(row.sessions),
                                amount: row.amount, of: breakdown.total, search: labels.searchText(dimension, row.key))
            }
            if !built.isEmpty { sections.append(.init(dimension: dimension, rows: Self.ordered(built, order))) }
        }
        let dates = UsageDrilldownText.Dates(timeZone: timeZone)
        func sessionRows(_ sessions: [UsageDrilldownUsage.Session], of total: UsageDrilldownAmount) -> [UsageDrilldownRow] {
            Self.ordered(sessions.map { Self.row($0, labels: labels, of: total, dates: dates) }, order)
        }
        // An opened session is the selection; its own row would repeat it.
        if filter.step(.childSession) == nil, !breakdown.sessions.isEmpty {
            sections.append(.init(dimension: .childSession, rows: sessionRows(breakdown.sessions, of: breakdown.total)))
        }
        self.sections = sections
        started = sessionRows(breakdown.started, of: breakdown.started.reduce(into: .zero) { $0 += $1.amount })
        let parent = filter.step(.childSession)?.key == nil ? nil : breakdown.sessions.first?.parent
        startedBy = parent.flatMap { usage.hasSession($0, scope: scope) ? .init(.childSession, $0) : nil }
    }

    private static func row(_ step: UsageDrilldownFilter.Step, title: String, detail: String, amount: UsageDrilldownAmount,
                            of total: UsageDrilldownAmount, search: String, lastMs: Int64? = nil, dates: String? = nil) -> UsageDrilldownRow {
        .init(step: step, title: title, detail: detail, dates: dates, amount: amount,
              share: total.tokens > 0 ? Double(max(0, amount.tokens)) / Double(total.tokens) : 0,
              lastMs: lastMs, searchText: search)
    }

    private static func row(_ session: UsageDrilldownUsage.Session, labels: UsageDrilldownLabels, of total: UsageDrilldownAmount,
                            dates: UsageDrilldownText.Dates) -> UsageDrilldownRow {
        let title = labels.title(.childSession, session.key)
        var names: [String] = [], search = labels.searchText(.childSession, session.key)
        for dimension in [UsageReportDimension.harness, .project, .machine, .model, .profile, .provider] {
            let titles = (session.parts[dimension] ?? []).map { labels.title(dimension, $0) }
            for key in session.parts[dimension] ?? [] { search += "\n" + labels.searchText(dimension, key) }
            guard let first = titles.first, ![.profile, .provider].contains(dimension) else { continue }
            // An untitled session is named after its project already.
            if dimension == .project, titles.count == 1, title == first || title.hasPrefix(first + " · ") { continue }
            if dimension == .harness, session.launchedByT3, titles.count == 1 {
                names.append(VisualizerLocalization.format("%@ via T3 Code", first))
                search += "\n" + UsageDrilldownText.searchable("T3 Code")
                continue
            }
            names.append(titles.count > 1 ? "\(first) +\(titles.count - 1)" : first)
        }
        let span = dates.span(session.firstMs, session.lastMs)
        if let span { search += "\n" + UsageDrilldownText.searchable(span) }
        return row(.init(.childSession, session.key), title: title, detail: names.joined(separator: " · "),
                   amount: session.amount, of: total, search: search, lastMs: session.lastMs, dates: span)
    }

    /// Largest first; usage without a value always closes the list.
    private static func ordered(_ rows: [UsageDrilldownRow], _ order: UsageDrilldownOrder) -> [UsageDrilldownRow] {
        rows.map { row -> (UsageDrilldownRow, Int64, Int64) in
            let price = row.amount.price.microUSD, tokens = Int64(row.amount.tokens)
            return order == .price ? (row, price, tokens) : (row, tokens, price)
        }.sorted { lhs, rhs in
            if lhs.0.isRemainder != rhs.0.isRemainder { return rhs.0.isRemainder }
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            if lhs.2 != rhs.2 { return lhs.2 > rhs.2 }
            return (lhs.0.title, lhs.0.id) < (rhs.0.title, rhs.0.id)
        }.map(\.0)
    }
}

/// Which rows of a list are on screen.
public struct UsageDrilldownPager: Equatable, Sendable {
    public let count: Int
    public let pageSize: Int
    public let page: Int

    public init(count: Int, pageSize: Int, page: Int) {
        self.count = max(0, count)
        self.pageSize = max(1, pageSize)
        self.page = min(max(0, page), max(0, (max(0, count) - 1) / max(1, pageSize)))
    }

    public var range: Range<Int> { min(count, page * pageSize)..<min(count, (page + 1) * pageSize) }
    public var isNeeded: Bool { count > pageSize }
    public var hasPrevious: Bool { page > 0 }
    public var hasNext: Bool { range.upperBound < count }
}

public enum UsageDrilldownText {
    static func searchable(_ text: String) -> String {
        MenuSearchQuery.index(text)
    }

    public static func tokens(_ value: Int) -> String {
        let number = Double(value)
        if number >= 1_000_000_000 { return String(format: "%.1fB", number / 1_000_000_000) }
        if number >= 1_000_000 { return String(format: "%.1fM", number / 1_000_000) }
        if number >= 10_000 { return String(format: "%.0fK", number / 1_000) }
        return grouped(value)
    }

    /// The price at API rates. "+" when some of the usage has no price, "no
    /// price" when none of it has: an incomplete amount never looks complete.
    public static func price(_ amount: UsageDrilldownAmount) -> String {
        let micro = amount.price.microUSD
        let incomplete = amount.price.unpricedTokens > 0 || amount.unpricedRecords > 0
        if micro == 0 { return incomplete ? "no price" : (amount.tokens > 0 ? "$0" : "—") }
        return usd(micro) + (incomplete ? "+" : "")
    }

    public static func usd(_ micro: Int64) -> String {
        let usd = Double(micro) / 1_000_000
        if usd >= 100 { return "$" + grouped(Int(usd.rounded())) }
        if usd >= 0.01 { return String(format: "$%.2f", usd) }
        return "<$0.01"
    }

    /// "8,000", in any locale.
    private static func grouped(_ value: Int) -> String {
        var digits = String(value.magnitude), groups: [String] = []
        while digits.count > 3 { groups.insert(String(digits.suffix(3)), at: 0); digits.removeLast(3) }
        return (value < 0 ? "-" : "") + ([digits] + groups).joined(separator: ",")
    }

    /// Why part of the usage has no price, one line per reason.
    public static func unpriced(_ amount: UsageDrilldownAmount, model: String? = nil) -> [String] {
        UsagePricingResolution.Gap.allCases.compactMap { gap in
            let count = amount.records(with: gap)
            guard count > 0 else { return nil }
            var reason = VisualizerLocalization.text(gap.explanation)
            if gap == .rateMissing, let model, let known = ModelPricingRegistry.googleUnpricedReason(forModel: model) {
                reason += " — " + VisualizerLocalization.text(known)
            }
            return VisualizerLocalization.format("No price for %@ of %@ records: %@.", VisualizerLocalization.argument(count),
                                                 VisualizerLocalization.argument(amount.records), reason)
        }
    }

    static func sessions(_ count: Int) -> String { count == 0 ? "" : (count == 1 ? "1 session" : "\(count) sessions") }

    /// Accounting days, like the report's own periods.
    struct Dates {
        private let day: DayNames
        private let year: DayNames

        init(timeZone: TimeZone) {
            day = DayNames("d MMM", timeZone: timeZone)
            year = DayNames("d MMM yyyy", timeZone: timeZone)
        }

        func span(_ first: Int64?, _ last: Int64?) -> String? {
            guard let last = last ?? first else { return nil }
            let from = year.name(first ?? last), to = year.name(last)
            return from == to ? to : "\(day.name(first ?? last)) – \(to)"
        }
    }

    /// The name of each day, formatted once.
    final class DayNames {
        private let formatter = DateFormatter()
        private let timeZone: TimeZone
        private var names: [Int: String] = [:]

        init(_ format: String, timeZone: TimeZone) {
            formatter.locale = Locale(identifier: "en_GB")
            formatter.timeZone = timeZone
            formatter.dateFormat = format
            self.timeZone = timeZone
        }

        func name(_ milliseconds: Int64) -> String {
            let date = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
            let local = date.timeIntervalSince1970 + Double(timeZone.secondsFromGMT(for: date))
            let day = Int((local / 86_400).rounded(.down))
            if let name = names[day] { return name }
            let name = formatter.string(from: date)
            names[day] = name
            return name
        }
    }
}
