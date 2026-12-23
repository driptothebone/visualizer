import Foundation

/// The desktop Analytics row's reader of the SAME `usage-history.json` document
/// the web dashboard's "Usage history" chart reads (`/api/usage-history`).
///
/// Round 2 (owner, 2026-10-01): the first desktop chart offered only
/// daily/monthly, tokens/cost and provider/model, with no hover — "a simplified
/// version to what we already had in the web dashboard". This type is a 1:1
/// port of the web page's `history-contract` block (`dashboard/index.html`):
/// the same range presets, grains, metrics, grouping dimensions, machine
/// slices, bucket folding (week-only totals never spread across days), stacked
/// segments, axis scale, number formatting and notes — so a bar's hover shows
/// the numbers the web tooltip shows. There is no second ledger query: the
/// document is the only input. Pure and Sendable; the app draws it.
public struct DesktopUsageAnalytics: Sendable {

    // MARK: - Controls (the web's HISTORY_* constants)

    public enum Range: String, CaseIterable, Sendable {
        case today, yesterday
        case sevenDays = "7d"
        case thirtyDays = "30d"
        case ninetyDays = "90d"
        case month, lastMonth
        case threeMonths = "3months"
        case all

        public var label: String {
            switch self {
            case .today: return String(localized: "Today", bundle: VisualizerLocalization.bundle)
            case .yesterday: return String(localized: "Yesterday", bundle: VisualizerLocalization.bundle)
            case .sevenDays: return String(localized: "7 days", bundle: VisualizerLocalization.bundle)
            case .thirtyDays: return String(localized: "30 days", bundle: VisualizerLocalization.bundle)
            case .ninetyDays: return String(localized: "90 days", bundle: VisualizerLocalization.bundle)
            case .month: return String(localized: "This month", bundle: VisualizerLocalization.bundle)
            case .lastMonth: return String(localized: "Last month", bundle: VisualizerLocalization.bundle)
            case .threeMonths: return String(localized: "Last 3 months", bundle: VisualizerLocalization.bundle)
            case .all: return String(localized: "All time", bundle: VisualizerLocalization.bundle)
            }
        }
    }

    public enum Grain: String, CaseIterable, Sendable {
        case day, week, month
        public var label: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    }

    public enum Metric: String, CaseIterable, Sendable {
        case total, tokens, spend, reported, calls

        public var label: String {
            switch self {
            case .total: return String(localized: "Total at API prices", bundle: VisualizerLocalization.bundle)
            case .tokens: return String(localized: "Tokens", bundle: VisualizerLocalization.bundle)
            case .spend: return String(localized: "API spend (pay-per-use)", bundle: VisualizerLocalization.bundle)
            case .reported: return String(localized: "Reported cost", bundle: VisualizerLocalization.bundle)
            case .calls: return String(localized: "Calls", bundle: VisualizerLocalization.bundle)
            }
        }
        /// The document columns the metric sums, by NAME.
        public var fields: [String] {
            switch self {
            case .total: return ["apiPriceMicros"]
            case .tokens: return ["tokens"]
            case .spend: return ["payPerUseMicros"]
            case .reported: return ["reportedUnknownMicros"]
            case .calls: return ["calls"]
            }
        }
        public var isMoney: Bool { self == .total || self == .spend || self == .reported }
        var estimateField: String? {
            switch self {
            case .total: return UsageHistoryMetrics.apiEstimatedMetric
            case .spend: return "payPerUseEstimatedMicros"
            default: return nil
            }
        }
        public var note: String? {
            switch self {
            case .total:
                return String(localized: "every fact at API prices — actual metered spend where it exists, otherwise the published-rate estimate or subscription API-price equivalent; one figure per fact, never two", bundle: VisualizerLocalization.bundle)
            case .tokens: return nil
            case .spend:
                return String(localized: "money on pay-per-use API routes only (DeepSeek, Nous Portal, OpenRouter…) — the amount billed where the source recorded it, otherwise its estimate at API prices; subscription and local usage are never in it", bundle: VisualizerLocalization.bundle)
            case .reported: return String(localized: "amounts a tool reported whose billing is not established", bundle: VisualizerLocalization.bundle)
            case .calls: return String(localized: "API calls, where the source records them", bundle: VisualizerLocalization.bundle)
            }
        }
        /// The label inside a sentence ("Total at API prices" → "total at API
        /// prices"); an acronym that opens a label keeps its case.
        public var inlineLabel: String {
            let text = label
            guard let first = text.first, first.isUppercase,
                  text.count > 1, text[text.index(after: text.startIndex)].isLowercase else { return text }
            return first.lowercased() + text.dropFirst()
        }
    }

    public enum Dimension: String, CaseIterable, Sendable {
        case provider, tool, model, billing, machine
        public var label: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    }

    public static let defaultRange: Range = .sevenDays
    public static let defaultMetric: Metric = .total
    public static let defaultDimension: Dimension = .provider

    /// What the viewer chose. Mirrors the web's `state`: changing the range
    /// returns the grain to automatic; changing the grouping shows every series.
    public struct Selection: Equatable, Sendable {
        public var range: Range
        /// `nil` = automatic (the web's `historyAutoGrain`).
        public var grain: Grain?
        public var metric: Metric
        public var dimension: Dimension
        /// A machine series key, or `nil` for all machines.
        public var machine: String?
        public var tool: String?
        public var profile: String?
        /// Reserved for explicit projectID facts, never inferred from paths.
        public var project: String?
        public var includeArchived = false
        public var hidden: Set<String>

        public init(range: Range = DesktopUsageAnalytics.defaultRange, grain: Grain? = nil,
                    metric: Metric = DesktopUsageAnalytics.defaultMetric,
                    dimension: Dimension = DesktopUsageAnalytics.defaultDimension,
                    machine: String? = nil, tool: String? = nil, profile: String? = nil,
                    project: String? = nil, hidden: Set<String> = []) {
            self.range = range
            self.grain = grain
            self.metric = metric
            self.dimension = dimension
            self.machine = machine
            self.tool = tool
            self.profile = profile
            self.project = project
            self.hidden = hidden
        }

        public mutating func choose(range: Range) { self.range = range; grain = nil }
        public mutating func choose(dimension: Dimension) { self.dimension = dimension; hidden = [] }
        public mutating func toggle(series key: String) {
            if hidden.contains(key) { hidden.remove(key) } else { hidden.insert(key) }
        }
    }

    // MARK: - Document

    public struct SeriesItem: Equatable, Sendable, Identifiable {
        public let position: Int
        public let key: String
        public let label: String
        /// The Core-assigned palette slot, or -1 for the neutral "Other" color.
        public let slot: Int
        public var id: String { key }
    }

    public struct MachineOption: Equatable, Sendable, Identifiable {
        /// `nil` = all machines.
        public let key: String?
        public let label: String
        public var id: String { key ?? "*" }
        public init(key: String?, label: String) { self.key = key; self.label = label }
    }

    struct Entry: Sendable {
        let key: String
        let total: [Double]?
        let parts: [Dimension: [[Double]]]
        let approximate: [Dimension: Set<Int>]
    }

    struct Slice: Sendable {
        let days: [Entry]
        let weeks: [Entry]
        let hours: [Entry]
    }

    /// Round 3: the document's hour-by-hour section (`UsageHistoryHours`).
    struct Hours: Sendable {
        /// The accounting days it covers.
        let days: Set<String>
        /// The tools whose usage is placed by hour (key, label).
        let tools: [(key: String, label: String)]
        let entries: [Entry]
        /// Round 4: the hour recording by hour began ("2026-10-01T19").
        let recordedSince: String?
    }

    public enum Failure: Error, Equatable {
        case invalidDocument
        public var explanation: String {
            String(localized: "Usage history is unavailable because its saved format could not be read.", bundle: VisualizerLocalization.bundle)
        }
    }

    private var filterDepth = 0
    let filterDocuments: [String: [String: Data]]
    /// #170: the documents read for one Tool/Profile/Project choice after it
    /// was chosen (`attaching(_:for:)`), by that exact choice.
    private var chosenDocuments: [FilterChoice: DesktopUsageAnalytics] = [:]
    /// #170: true when the document lists its choices (`filterChoices`) and
    /// each choice's history is read on demand rather than embedded.
    public let readsChoicesOnDemand: Bool
    private var archivedProfileKeys: Set<String> = []
    let filterLabels: [String: [String: String]]
    /// #203: each menu's keys in the document's order (most usage first),
    /// when the document lists its choices.
    let filterOrder: [String: [String]]
    /// #203: per menu and key, the days before `recentTo` the choice was
    /// used (0 = that day). A key without a list is never left out.
    let filterRecent: [String: [String: [Int]]]
    let recentFrom: String?
    let recentTo: String?
    let metrics: [String]
    let series: [Dimension: [SeriesItem]]
    let days: [Entry]
    let weeks: [Entry]
    public let isStale: Bool
    public let detailNotice: String?
    public let firstDay: String?
    public let lastDay: String?
    let accountingZone: String
    let coverageReasons: [String]
    let machineSlices: [String: Slice]?
    /// The machine key the document labels "This Mac", if any.
    let localMachineKey: String?
    /// `nil` when the document predates hourly detail.
    let hours: Hours?
    /// The hour the document was written ("2026-10-01T14", accounting zone).
    let generatedHour: String?

    /// The document's own name for the Mac that wrote it.
    public static let thisMacLabel = "This Mac"

    /// Machine labels distinguish the local Mac from its peer. The other one
    /// came over the Other Mac link under its own name — so both stay, but
    /// "This Mac" names itself: `localMachineName` turns it into
    /// "This Mac (Studio Mac)" wherever a machine is listed. The key
    /// that is this Mac is decided by the document's label, never the display.
    public init(data: Data, localMachineName: String? = nil, filterDepth: Int = 0) throws {
        self.filterDepth = filterDepth
        guard data.count <= UsageHistoryDocument.maximumBytes,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dimensions = root["dimensions"] as? [String: Any],
              let dayObjects = root[String(localized: "days", bundle: VisualizerLocalization.bundle)] as? [Any] else { throw Failure.invalidDocument }
        if let generator = root["generator"] as? String, generator != UsageHistoryDocument.generator {
            throw Failure.invalidDocument
        }
        var filterDocuments: [String: [String: Data]] = [:]
        var filterLabels: [String: [String: String]] = [:]
        for (kind, raw) in (filterDepth < 2 ? root["filters"] as? [String: Any] : nil) ?? [:] {
            for (key, raw) in raw as? [String: Any] ?? [:] {
                guard let item = raw as? [String: Any], let document = item["document"] as? [String: Any],
                      let bytes = try? JSONSerialization.data(withJSONObject: document) else { continue }
                if (kind == "hermes" || kind == "profile"), item["archived"] as? Bool == true { archivedProfileKeys.insert(key) }
                filterDocuments[kind == "hermes" ? "profile" : kind, default: [:]][key] = bytes
                filterLabels[kind == "hermes" ? "profile" : kind, default: [:]][key] = item["label"] as? String ?? key
            }
        }
        // #170: the current shape lists the choices only; their histories
        // are read when chosen. Older documents embed them (`filters`).
        var onDemand = false
        var filterOrder: [String: [String]] = [:]
        var filterRecent: [String: [String: [Int]]] = [:]
        var recentFrom: String?, recentTo: String?
        if filterDepth == 0, let lists = root["filterChoices"] as? [String: Any] {
            onDemand = true
            for (field, kind) in [("tool", "tool"), ("hermes", "profile"), ("project", "project")] {
                for raw in lists[field] as? [Any] ?? [] {
                    guard let item = raw as? [String: Any], let key = item["key"] as? String, !key.isEmpty,
                          filterLabels[kind]?[key] == nil else { continue }
                    if kind == "profile", item["archived"] as? Bool == true { archivedProfileKeys.insert(key) }
                    filterLabels[kind, default: [:]][key] = item["label"] as? String ?? key
                    filterOrder[kind, default: []].append(key)
                    if let recent = item["recent"] as? [Any] {
                        filterRecent[kind, default: [:]][key] = recent.compactMap { ($0 as? NSNumber)?.intValue }
                    }
                }
            }
            if let from = lists["recentFrom"] as? String, let to = lists["recentTo"] as? String,
               Self.date(from) != nil, Self.date(to) != nil {
                recentFrom = from
                recentTo = to
            }
        }
        readsChoicesOnDemand = onDemand
        self.filterDocuments = filterDocuments
        self.filterLabels = filterLabels
        self.filterOrder = filterOrder
        self.filterRecent = filterRecent
        self.recentFrom = recentFrom
        self.recentTo = recentTo
        metrics = (root["metrics"] as? [Any])?.compactMap { $0 as? String } ?? []
        var names: [Dimension: [SeriesItem]] = [:]
        for dimension in Dimension.allCases {
            let block = dimensions[dimension.rawValue] as? [String: Any]
            let rows = block?["series"] as? [Any] ?? []
            names[dimension] = rows.enumerated().map { position, raw in
                let row = raw as? [String: Any] ?? [:]
                let key = Self.string(row[String(localized: "key", bundle: VisualizerLocalization.bundle)]) ?? String(position)
                let label = Self.string(row["label"]) ?? Self.string(row[String(localized: "key", bundle: VisualizerLocalization.bundle)]) ?? String(localized: "Series", bundle: VisualizerLocalization.bundle)
                let slot = (row["slot"] as? NSNumber).map { $0.doubleValue } ?? -1
                let index = slot == slot.rounded() && slot >= 0 && Int(slot) < Self.paletteSlots ? Int(slot) : -1
                return SeriesItem(position: position, key: key, label: label, slot: index)
            }
        }
        localMachineKey = names[.machine]?.first { $0.label == Self.thisMacLabel }?.key
        if let name = localMachineName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
           name != Self.thisMacLabel, let machines = names[.machine] {
            names[.machine] = machines.map { item in
                item.label == Self.thisMacLabel
                    ? SeriesItem(position: item.position, key: item.key, label: "\(Self.thisMacLabel) (\(name))", slot: item.slot)
                    : item
            }
        }
        series = names
        days = Self.entries(dayObjects, key: String(localized: "day", bundle: VisualizerLocalization.bundle))
        weeks = Self.entries(root[String(localized: "weeks", bundle: VisualizerLocalization.bundle)] as? [Any] ?? [], key: String(localized: "week", bundle: VisualizerLocalization.bundle))
        isStale = root["freshness"] as? String == "stale"
        detailNotice = root["detailNotice"] as? String
        firstDay = root["firstDay"] as? String
        lastDay = root["lastDay"] as? String
        accountingZone = root["accountingZone"] as? String ?? AccountingCalendar.identifier
        coverageReasons = ((root["coverage"] as? [String: Any])?["reasons"] as? [Any])?.compactMap { $0 as? String } ?? []
        if let machines = root["machines"] as? [String: Any] {
            var slices: [String: Slice] = [:]
            for (key, raw) in machines {
                guard let object = raw as? [String: Any] else { continue }
                slices[key] = Slice(days: Self.entries(object[String(localized: "days", bundle: VisualizerLocalization.bundle)] as? [Any] ?? [], key: String(localized: "day", bundle: VisualizerLocalization.bundle)),
                                    weeks: Self.entries(object[String(localized: "weeks", bundle: VisualizerLocalization.bundle)] as? [Any] ?? [], key: String(localized: "week", bundle: VisualizerLocalization.bundle)),
                                    hours: Self.entries(object["hours"] as? [Any] ?? [], key: String(localized: "hour", bundle: VisualizerLocalization.bundle)))
            }
            machineSlices = slices
        } else {
            machineSlices = nil
        }
        if let block = root["hours"] as? [String: Any] {
            let tools = (block["tools"] as? [Any] ?? []).compactMap { raw -> (key: String, label: String)? in
                guard let object = raw as? [String: Any], let key = Self.string(object[String(localized: "key", bundle: VisualizerLocalization.bundle)]) else { return nil }
                return (key, Self.string(object["label"]) ?? key)
            }
            let since = (block["recordedSince"] as? String).flatMap { $0.count == 13 ? $0 : nil }
            hours = Hours(days: Set((block[String(localized: "days", bundle: VisualizerLocalization.bundle)] as? [Any] ?? []).compactMap { $0 as? String }), tools: tools,
                          entries: Self.entries(block["entries"] as? [Any] ?? [], key: String(localized: "hour", bundle: VisualizerLocalization.bundle)), recordedSince: since)
        } else {
            hours = nil
        }
        generatedHour = Self.hourKey(isoTimestamp: root["generatedAt"] as? String, zone: accountingZone)
    }

    /// - Parameter slices: false for an empty history: its machine slices go
    ///   too, so no machine of it shows the whole document's numbers.
    private init(copying source: DesktopUsageAnalytics, days: [Entry], weeks: [Entry], hours: [Entry]?, slices: Bool = true) {
        filterDepth = source.filterDepth
        chosenDocuments = source.chosenDocuments
        readsChoicesOnDemand = source.readsChoicesOnDemand
        archivedProfileKeys = source.archivedProfileKeys
        filterDocuments = source.filterDocuments
        filterLabels = source.filterLabels
        filterOrder = source.filterOrder
        filterRecent = source.filterRecent
        recentFrom = source.recentFrom
        recentTo = source.recentTo
        metrics = source.metrics
        series = source.series
        self.days = days
        self.weeks = weeks
        firstDay = source.firstDay
        lastDay = source.lastDay
        accountingZone = source.accountingZone
        coverageReasons = source.coverageReasons
        machineSlices = slices ? source.machineSlices : source.machineSlices.map { _ in [:] }
        localMachineKey = source.localMachineKey
        self.hours = source.hours.map {
            Hours(days: $0.days, tools: $0.tools, entries: hours ?? $0.entries, recordedSince: $0.recordedSince)
        }
        generatedHour = source.generatedHour
        isStale = source.isStale
        detailNotice = source.detailNotice
    }

    /// "2026-10-01T14" for an ISO-8601 instant, in `zone`.
    static func hourKey(isoTimestamp: String?, zone: String) -> String? {
        guard let text = isoTimestamp, let timeZone = TimeZone(identifier: zone) else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fallback = ISO8601DateFormatter()
        guard let date = parser.date(from: text) ?? fallback.date(from: text) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour], from: date)
        return String(format: "%04d-%02d-%02dT%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0)
    }

    /// The web palette has seven slots; anything else is "Other".
    public static let paletteSlots = 7

    private static func string(_ value: Any?) -> String? {
        if let text = value as? String, !text.isEmpty { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func number(_ value: Any?) -> Double {
        guard let number = value as? NSNumber else { return 0 }
        let double = number.doubleValue
        return double.isFinite ? double : 0
    }

    private static func vector(_ value: Any?) -> [Double]? {
        guard let array = value as? [Any] else { return nil }
        return array.map { number($0) }
    }

    private static func entries(_ objects: [Any], key: String) -> [Entry] {
        objects.compactMap { raw in
            guard let object = raw as? [String: Any] else { return nil }
            var parts: [Dimension: [[Double]]] = [:]
            var approximate: [Dimension: Set<Int>] = [:]
            let rough = object["approximate"] as? [String: Any] ?? [:]
            for dimension in Dimension.allCases {
                parts[dimension] = (object[dimension.rawValue] as? [Any] ?? []).compactMap { vector($0) }
                if let positions = rough[dimension.rawValue] as? [Any] {
                    approximate[dimension] = Set(positions.map { Int(number($0)) })
                }
            }
            return Entry(key: string(object[key]) ?? "", total: vector(object["total"]),
                         parts: parts, approximate: approximate)
        }
    }

    // MARK: - Series and machines

    /// A dimension's series in document order (legend order, stack order).
    public func series(for dimension: Dimension) -> [SeriesItem] { series[dimension] ?? [] }

    /// "All machines", then every named machine of the document's machine
    /// dimension ("Other" is a fold, not a machine).
    public var machineOptions: [MachineOption] {
        [MachineOption(key: nil, label: String(localized: "All machines", bundle: VisualizerLocalization.bundle))]
            + series(for: .machine).filter { $0.key != UsageHistoryLabels.otherKey }
                .map { MachineOption(key: $0.key, label: $0.label) }
    }

    /// The document as one machine sees it (the web's `historyForMachine`).
    /// With no per-machine data for that Mac its history is empty — never
    /// another Mac's numbers under its name. A one-machine document has no
    /// slices; there "This Mac" is the whole document.
    public func forMachine(_ key: String?) -> DesktopUsageAnalytics {
        guard let key else { return self }
        if let slices = machineSlices {
            let slice = slices[key]
            return DesktopUsageAnalytics(copying: self, days: slice?.days ?? [], weeks: slice?.weeks ?? [],
                                         hours: slice?.hours ?? [])
        }
        if key == localMachineKey { return self }
        return DesktopUsageAnalytics(copying: self, days: [], weeks: [], hours: [])
    }

    /// The Tool, Profile or Project menu: "All …", then every choice, most
    /// usage first (by name for documents that do not rank them).
    ///
    /// #203: a label that is an internal identifier (an older document's
    /// `pu2-` pseudonym) is never listed. With `range` and `now`, choices
    /// with no usage in that range are left out; `keeping` (the current
    /// choice) always stays. Archived profiles stay out unless
    /// `includeArchived`.
    public func filterOptions(_ kind: String, includeArchived: Bool = false,
                              archivedProfiles: Set<String> = UsageProfileArchive.load(),
                              range: Range? = nil, now: Date? = nil, keeping current: String? = nil) -> [MachineOption] {
        let labels = filterLabels[kind] ?? [:]
        let hidden: Set<String> = kind == "profile" && !includeArchived
            ? Set(archivedProfiles.map { ReadOnlyPseudonym.make("scope", raw: $0) }) : []
        let active = activeChoices(kind, range: range, now: now)
        let order = filterOrder[kind] ?? labels.keys.sorted {
            (labels[$0] ?? "").localizedStandardCompare(labels[$1] ?? "") == .orderedAscending
        }
        var options = [MachineOption(key: nil, label: kind == "tool" ? "All tools" : kind == "project" ? "All projects" : "All profiles")]
        for key in order {
            guard let label = labels[key] else { continue }
            guard key == current || (!hidden.contains(key) && !PeerUsageExchange.isOpaque(label)
                                     && active?.contains(key) != false) else { continue }
            options.append(MachineOption(key: key, label: label))
        }
        return options
    }

    /// #203: the keys of `kind` with usage in `range`, or nil when every
    /// choice may have some (All time, or a range the document cannot judge).
    func activeChoices(_ kind: String, range: Range?, now: Date?) -> Set<String>? {
        guard let range, range != .all, let now, let from = recentFrom, let to = recentTo,
              let recent = filterRecent[kind] else { return nil }
        let window = window(range, today: today(now: now))
        guard let start = window.start, let end = window.end, start >= from else { return nil }
        // Recorded days count back from `to`: the window is days low...high.
        guard let high = Self.daySpan(start, to), high >= 0 else { return [] }
        let low = max(0, Self.daySpan(end, to) ?? 0)
        var keys = Set<String>()
        for key in (filterLabels[kind] ?? [:]).keys {
            guard let days = recent[key] else { keys.insert(key); continue }
            if days.contains(where: { $0 >= low && $0 <= high }) { keys.insert(key) }
        }
        return keys
    }

    /// #170: one Tool, Profile and Project choice together (nil = all).
    public struct FilterChoice: Hashable, Sendable {
        public var tool: String?
        public var profile: String?
        public var project: String?
        public init(tool: String? = nil, profile: String? = nil, project: String? = nil) {
            self.tool = tool; self.profile = profile; self.project = project
        }
        public var isEmpty: Bool { tool == nil && profile == nil && project == nil }
        /// A Profile is always Hermes: with another Tool it is empty by rule
        /// and needs no read.
        public var isEmptyByRule: Bool { profile != nil && tool != nil && tool != "hermes" }
        /// The web dashboard's read route for this choice
        /// (`/api/usage-history/filter/tool/<key>/...`).
        public var routePath: String {
            "/api/usage-history/filter" + [("tool", tool), ("profile", profile), ("project", project)]
                .compactMap { kind, key in key.map { "/\(kind)/\($0)" } }.joined()
        }
    }

    /// #170: the choice whose history must still be read before `present`
    /// can show `selection`, or nil when it can show it now. Only documents
    /// that list their choices read them on demand.
    public func pendingFilter(for selection: Selection) -> FilterChoice? {
        let choice = FilterChoice(tool: selection.tool, profile: selection.profile, project: selection.project)
        guard readsChoicesOnDemand, !choice.isEmpty, !choice.isEmptyByRule, chosenDocuments[choice] == nil else { return nil }
        return choice
    }

    /// #170: this document with `data`, the history read for `choice`,
    /// attached. Throws when `data` is not a history document.
    public func attaching(_ data: Data, for choice: FilterChoice) throws -> DesktopUsageAnalytics {
        attaching(parsed: try Self.chosenDocument(data), for: choice)
    }

    /// #170: parses one choice's history (`UsageHistoryFilterReader`), so a
    /// caller can do it off the main actor and attach it with
    /// `attaching(parsed:for:)`.
    public static func chosenDocument(_ data: Data) throws -> DesktopUsageAnalytics {
        try DesktopUsageAnalytics(data: data, filterDepth: 1)
    }

    /// #170: this document with an already parsed choice history attached.
    public func attaching(parsed document: DesktopUsageAnalytics, for choice: FilterChoice) -> DesktopUsageAnalytics {
        var copy = self
        copy.chosenDocuments[choice] = document
        return copy
    }

    /// #170: the history read for `choice`, if one is attached.
    public func chosenDocument(for choice: FilterChoice) -> DesktopUsageAnalytics? {
        chosenDocuments[choice]
    }

    /// #170: this document with the history `selection` still needs read by
    /// `read` and attached; itself when nothing is pending.
    public func resolving(_ selection: Selection, read: (FilterChoice) throws -> Data) throws -> DesktopUsageAnalytics {
        guard let pending = pendingFilter(for: selection) else { return self }
        return try attaching(read(pending), for: pending)
    }

    public func filtered(tool: String?, profile: String?, project: String? = nil) -> DesktopUsageAnalytics {
        let chosen = FilterChoice(tool: tool, profile: profile, project: project)
        if !chosen.isEmptyByRule, let document = chosenDocuments[chosen] { return document }
        let choice: (String, String)? = project.map { ("project", $0) }
            ?? profile.map { ("profile", $0) } ?? tool.map { ("tool", $0) }
        guard let (kind, key) = choice else { return self }
        guard !(profile != nil && tool != nil && tool != "hermes"),
              let data = filterDocuments[kind]?[key], let doc = try? DesktopUsageAnalytics(data: data, filterDepth: filterDepth + 1) else {
            // An empty history for every machine too: an unread or empty
            // choice never shows one machine's unfiltered numbers.
            return DesktopUsageAnalytics(copying: self, days: [], weeks: [], hours: [], slices: false)
        }
        return project == nil ? doc : doc.filtered(tool: tool, profile: profile)
    }

    // MARK: - Calendar (pure day-key math, like the web's UTC calendar)

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private static let isoUTC: Calendar = {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    static func date(_ key: String?) -> Date? {
        guard let key, key.count == 10 else { return nil }
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else { return nil }
        // Like JS Date.UTC, an out-of-range day rolls over rather than failing.
        return utc.date(from: DateComponents(year: year, month: month, day: day))
    }

    static func key(_ date: Date) -> String {
        let parts = utc.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public static func addDays(_ key: String?, _ count: Int) -> String? {
        guard let date = date(key) else { return nil }
        return Self.key(date.addingTimeInterval(Double(count) * 86_400))
    }

    static func daySpan(_ from: String?, _ to: String?) -> Int? {
        guard let start = date(from), let end = date(to) else { return nil }
        return Int((end.timeIntervalSince(start) / 86_400).rounded())
    }

    public static func weekKey(_ dayKey: String) -> String? {
        guard let date = date(dayKey) else { return nil }
        let parts = isoUTC.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        guard let year = parts.yearForWeekOfYear, let week = parts.weekOfYear else { return nil }
        return String(format: "%d-W%02d", year, week)
    }

    public static func weekStart(_ weekKey: String) -> String? {
        let parts = weekKey.split(separator: "-")
        guard parts.count == 2, parts[0].count == 4, let year = Int(parts[0]),
              parts[1].count == 3, parts[1].first == "W", let week = Int(parts[1].dropFirst()),
              let jan4 = utc.date(from: DateComponents(year: year, month: 1, day: 4)) else { return nil }
        let weekday = (utc.component(.weekday, from: jan4) + 5) % 7  // Monday = 0
        return key(jan4.addingTimeInterval(Double((week - 1) * 7 - weekday) * 86_400))
    }

    /// A week-only total belongs to the month of its Thursday (ISO rule).
    public static func weekMonth(_ weekKey: String) -> String? {
        weekStart(weekKey).flatMap { addDays($0, 3) }.map { String($0.prefix(7)) }
    }

    static func bucketKey(_ dayKey: String, grain: Grain) -> String? {
        switch grain {
        case .day: return dayKey
        case .week: return weekKey(dayKey)
        case .month: return String(dayKey.prefix(7))
        }
    }

    private static let monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
                                     "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    public static func bucketLabel(_ key: String, grain: Grain) -> String {
        if grain == .month {
            let parts = key.split(separator: "-")
            let month = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
            let name = (1...12).contains(month) ? monthNames[month - 1] : "undefined"
            return "\(name) \(parts.first.map(String.init) ?? "")"
        }
        let day = grain == .week ? (weekStart(key) ?? "") : key
        let parts = day.split(separator: "-", omittingEmptySubsequences: false)
        let month = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
        let name = (1...12).contains(month) ? monthNames[month - 1] : "undefined"
        let date = parts.count > 2 ? Int(parts[2]).map(String.init) ?? "NaN" : "NaN"
        let text = "\(name) \(date)"
        return grain == .week ? VisualizerLocalization.format("Week of %@", VisualizerLocalization.argument(text)) : text
    }

    public static func autoGrain(dayCount: Int) -> Grain {
        if dayCount <= 120 { return .day }
        if dayCount <= 900 { return .week }
        return .month
    }

    /// Today's accounting day in the document's zone; the document's last day
    /// when the zone is unknown.
    public func today(now: Date) -> String {
        guard let zone = TimeZone(identifier: accountingZone) else { return lastDay ?? "" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: now)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public struct Window: Equatable, Sendable {
        public let start: String?
        public let end: String?
        public var isSingleDay: Bool { start != nil && start == end }
    }

    public func window(_ range: Range, today: String) -> Window {
        let last = lastDay ?? ""
        let now = Self.date(today) != nil ? today : last
        var first = firstDay ?? last
        for week in weeks {
            if let start = Self.weekStart(week.key), start < first { first = start }
        }
        switch range {
        case .today: return Window(start: now, end: now)
        case .yesterday:
            let day = Self.addDays(now, -1)
            return Window(start: day, end: day)
        case .sevenDays: return Window(start: Self.addDays(now, -6), end: now)
        case .thirtyDays: return Window(start: Self.addDays(now, -29), end: now)
        case .ninetyDays: return Window(start: Self.addDays(now, -89), end: now)
        case .month: return Window(start: "\(now.prefix(7))-01", end: now)
        case .lastMonth:
            let end = Self.addDays("\(now.prefix(7))-01", -1)
            return Window(start: end.map { "\($0.prefix(7))-01" }, end: end)
        // Owner 2026-10-04: this calendar month plus the two before it.
        case .threeMonths:
            var start: String? = "\(now.prefix(7))-01"
            for _ in 0..<2 { start = start.flatMap { Self.addDays($0, -1) }.map { "\($0.prefix(7))-01" } }
            return Window(start: start, end: now)
        case .all: return Window(start: first, end: last > now ? last : now)
        }
    }

    // MARK: - Buckets and stacks

    public struct Bucket: Sendable {
        public let key: String
        public let label: String
        var total: [Double]?
        var parts: [Dimension: [String: [Double]]] = [:]
        public var weekOnly = false
        var approximate: [Dimension: Set<String>] = [:]
        public var entries = 0
        /// An hour after the document was written: not read yet, not zero.
        public var pending = false
    }

    public struct Segment: Sendable, Identifiable {
        public let key: String
        public let label: String
        public let slot: Int
        public let value: Double
        public let weekOnly: Bool
        public let approximate: Bool
        public let estimated: Double
        public var id: String { "\(key)|\(weekOnly)" }
    }

    public struct Stack: Sendable, Identifiable {
        public let bucket: Bucket
        /// Bottom-up, in legend order; a week-only part sits directly above
        /// the same series' day part.
        public let segments: [Segment]
        public let total: Double
        public let estimated: Double
        public var unpricedBySeries: [String: Int64] = [:]
        public var unpricedTokens: Int64 { unpricedBySeries.values.reduce(0, UsageHistoryMetrics.add) }
        public var id: String { bucket.key }
    }

    public struct Built: Sendable {
        public let buckets: [Bucket]
        public let excludedWeeks: Int
        public let window: Window
    }

    /// Every bucket in the range exists, so a quiet day reads as an empty
    /// column. Week-only entries fold into week/month buckets and are NEVER
    /// spread across days — a day view counts them as `excludedWeeks`.
    public func buckets(range: Range, grain: Grain, today: String) -> Built {
        let window = window(range, today: today)
        var buckets: [Bucket] = []
        var index: [String: Int] = [:]
        guard let span = Self.daySpan(window.start, window.end), span >= 0, let start = window.start else {
            return Built(buckets: [], excludedWeeks: 0, window: window)
        }
        for offset in 0...span {
            guard let day = Self.addDays(start, offset), let key = Self.bucketKey(day, grain: grain) else { continue }
            if index[key] == nil {
                index[key] = buckets.count
                buckets.append(Bucket(key: key, label: Self.bucketLabel(key, grain: grain)))
            }
        }
        func fold(_ position: Int, _ entry: Entry, weekOnly: Bool) {
            Self.fold(entry, into: &buckets[position], weekOnly: weekOnly)
        }
        let end = window.end ?? ""
        for entry in days where entry.key >= start && entry.key <= end {
            if let key = Self.bucketKey(entry.key, grain: grain), let position = index[key] {
                fold(position, entry, weekOnly: false)
            }
        }
        var excludedWeeks = 0
        for entry in weeks {
            guard let monday = Self.weekStart(entry.key), monday >= start,
                  let sunday = Self.addDays(monday, 6), sunday <= end else { continue }
            if grain == .day { excludedWeeks += 1; continue }
            let key = grain == .week ? entry.key : Self.weekMonth(entry.key)
            if let key, let position = index[key] { fold(position, entry, weekOnly: true) }
        }
        return Built(buckets: buckets, excludedWeeks: excludedWeeks, window: window)
    }

    static func fold(_ entry: Entry, into bucket: inout Bucket, weekOnly: Bool) {
        bucket.entries += 1
        bucket.weekOnly = bucket.weekOnly || weekOnly
        bucket.total = add(bucket.total, entry.total)
        for dimension in Dimension.allCases {
            if weekOnly, let rough = entry.approximate[dimension] {
                for series in rough { bucket.approximate[dimension, default: []].insert("\(series):week") }
            }
            for row in entry.parts[dimension] ?? [] where row.count >= 2 {
                let series = Int(row[0])
                let key = weekOnly ? "\(series):week" : String(series)
                bucket.parts[dimension, default: [:]][key] = add(bucket.parts[dimension]?[key], Array(row.dropFirst()))
            }
        }
    }

    // MARK: - Hours (round 3)

    /// "14:00" for "2026-10-01T14".
    public static func hourLabel(_ key: String) -> String { "\(key.suffix(2)):00" }

    /// "Oct 1 · 14:00–15:00" for "2026-10-01T14".
    public static func hourTitle(_ key: String) -> String {
        let hour = Int(key.suffix(2)) ?? 0
        return "\(bucketLabel(String(key.prefix(10)), grain: .day)) · "
            + String(format: "%02d:00–%02d:00", hour, (hour + 1) % 24)
    }

    /// "Oct 1, 19:00" for "2026-10-01T19".
    public static func sinceLabel(_ key: String) -> String {
        "\(bucketLabel(String(key.prefix(10)), grain: .day)), \(key.suffix(2)):00"
    }

    /// The 24 hours of `day` from the hour-capable sources. An hour after the
    /// document was written is `pending` (not read yet), never a zero.
    func hourBuckets(day: String) -> [Bucket] {
        var buckets = (0..<24).map { hour -> Bucket in
            let key = day + String(format: "T%02d", hour)
            return Bucket(key: key, label: Self.hourLabel(key))
        }
        for entry in hours?.entries ?? [] where entry.key.count == 13 && entry.key.hasPrefix(day + "T") {
            guard let hour = Int(entry.key.suffix(2)), buckets.indices.contains(hour) else { continue }
            Self.fold(entry, into: &buckets[hour], weekOnly: false)
        }
        if let generatedHour {
            for index in buckets.indices where buckets[index].key > generatedHour { buckets[index].pending = true }
        }
        return buckets
    }

    /// What the day holds beyond its hours: day minus the sum of its hours,
    /// per series of every dimension — the usage of the tools that keep no
    /// time of day (an hour's facts are also in its day).
    static func unplaced(day: Bucket, hours: [Bucket], label: String) -> Bucket {
        var bucket = Bucket(key: day.key + "-unplaced", label: label)
        func minus(_ left: [Double]?, _ right: [Double]?) -> [Double]? {
            guard var out = left else { return nil }
            for index in (right ?? []).indices where index < out.count { out[index] -= right![index] }
            // Exact integer columns; anything below a micro-unit is rounding.
            return out.map { $0 > 0.5 ? $0 : 0 }
        }
        var hourTotal: [Double]?
        var hourParts: [Dimension: [String: [Double]]] = [:]
        for hour in hours {
            hourTotal = add(hourTotal, hour.total)
            for (dimension, parts) in hour.parts {
                for (key, vector) in parts { hourParts[dimension, default: [:]][key] = add(hourParts[dimension]?[key], vector) }
            }
        }
        bucket.total = minus(day.total, hourTotal)
        for (dimension, parts) in day.parts {
            for (key, vector) in parts { bucket.parts[dimension, default: [:]][key] = minus(vector, hourParts[dimension]?[key]) }
        }
        return bucket
    }

    private static func add(_ left: [Double]?, _ right: [Double]?) -> [Double]? {
        guard let right else { return left }
        var out = left ?? Array(repeating: 0, count: right.count)
        if out.count < right.count { out += Array(repeating: 0, count: right.count - out.count) }
        for i in right.indices { out[i] += right[i] }
        return out
    }

    func field(_ vector: [Double]?, _ name: String) -> Double {
        guard let vector, let index = metrics.firstIndex(of: name), index < vector.count else { return 0 }
        let value = vector[index]
        return value.isFinite && value > 0 ? value : 0
    }

    public func metricValue(_ vector: [Double]?, _ metric: Metric) -> Double {
        let sum = metric.fields.reduce(0) { $0 + field(vector, $1) }
        return metric.isMoney ? sum / 1e6 : sum
    }

    func metricEstimate(_ vector: [Double]?, _ metric: Metric) -> Double {
        guard let name = metric.estimateField else { return 0 }
        let value = field(vector, name)
        return metric.isMoney ? value / 1e6 : value
    }

    /// Whether the document carries every column a metric reads.
    public func metricAvailable(_ metric: Metric) -> Bool {
        metric.fields.allSatisfy(metrics.contains)
    }

    public func stacks(_ buckets: [Bucket], dimension: Dimension, metric: Metric, hidden: Set<String>) -> [Stack] {
        let list = series(for: dimension)
        return buckets.map { bucket in
            let parts = bucket.parts[dimension] ?? [:]
            var segments: [Segment] = []
            var unpricedBySeries: [String: Int64] = [:]
            var total = 0.0
            var estimated = 0.0
            for item in list where !hidden.contains(item.key) {
                for weekOnly in [false, true] {
                    let vector = parts[weekOnly ? "\(item.position):week" : String(item.position)]
                    if metric == .total {
                        let name = metrics.contains(UsageHistoryMetrics.apiUnpricedMetric)
                            ? UsageHistoryMetrics.apiUnpricedMetric : SelfHostedModels.noPriceTokensMetric
                        let unpriced = Int64(exactly: field(vector, name)) ?? Int64.max
                        if unpriced > 0 {
                            unpricedBySeries[item.key] = UsageHistoryMetrics.add(unpricedBySeries[item.key] ?? 0, unpriced)
                        }
                    }
                    let value = vector == nil ? 0 : metricValue(vector, metric)
                    guard value > 0 else { continue }
                    let approximate = weekOnly
                        && (bucket.approximate[dimension]?.contains("\(item.position):week") ?? false)
                    let share = min(value, metricEstimate(vector, metric))
                    segments.append(Segment(key: item.key, label: item.label, slot: item.slot, value: value,
                                            weekOnly: weekOnly, approximate: approximate, estimated: share))
                    total += value
                    estimated += share
                }
            }
            return Stack(bucket: bucket, segments: segments, total: total, estimated: estimated, unpricedBySeries: unpricedBySeries)
        }
    }

    public struct BreakdownRow: Sendable, Identifiable {
        public let key: String
        public let label: String
        public let slot: Int
        public let value: Double
        public let estimated: Double
        public let share: Double
        public var id: String { key }
    }

    /// One bucket's breakdown, largest first, with each part's share.
    public static func breakdown(_ stack: Stack?) -> [BreakdownRow] {
        guard let stack else { return [] }
        var order: [String] = []
        var rows: [String: (label: String, slot: Int, value: Double, estimated: Double)] = [:]
        for segment in stack.segments {
            if rows[segment.key] == nil {
                order.append(segment.key)
                rows[segment.key] = (segment.label, segment.slot, 0, 0)
            }
            rows[segment.key]!.value += segment.value
            rows[segment.key]!.estimated += segment.estimated
        }
        let total = stack.total > 0 ? stack.total : 0
        return order.compactMap { key in
            rows[key].map { BreakdownRow(key: key, label: $0.label, slot: $0.slot, value: $0.value,
                                         estimated: $0.estimated, share: total > 0 ? $0.value / total : 0) }
        }
        .sorted { $0.value != $1.value ? $0.value > $1.value : $0.label.localizedCompare($1.label) == .orderedAscending }
    }

    // MARK: - Scale and formatting

    public struct Scale: Equatable, Sendable {
        public let max: Double
        public let ticks: [Double]
        public init(max: Double, ticks: [Double]) { self.max = max; self.ticks = ticks }
    }

    /// A "nice" axis ceiling and its four gridlines.
    public static func niceScale(_ maximum: Double) -> Scale {
        guard maximum > 0 else { return Scale(max: 1, ticks: [0, 0.25, 0.5, 0.75, 1]) }
        let raw = maximum / 4
        let power = pow(10, floor(log10(raw)))
        let step = [1, 2, 2.5, 5, 10].map { $0 * power }.first { $0 >= raw } ?? 10 * power
        return Scale(max: step * 4, ticks: [0, step, step * 2, step * 3, step * 4])
    }

    /// The web's `historyFormat`, character for character.
    public static func format(_ metric: Metric, _ amount: Double) -> String {
        guard amount.isFinite else { return "—" }
        if metric.isMoney {
            if amount > 0 && amount < 0.01 { return "<$0.01" }
            if amount >= 1000 { return "$\(fixed(amount / 1000, 1))K" }
            return amount >= 100 ? "$\(jsRound(amount))" : "$\(fixed(amount, 2))"
        }
        if amount >= 1e9 { return "\(fixed(amount / 1e9, 1))B" }
        if amount >= 1e6 { return "\(fixed(amount / 1e6, 1))M" }
        if amount >= 1e3 { return "\(fixed(amount / 1e3, amount >= 1e5 ? 0 : 1))K" }
        return jsRound(amount)
    }

    /// JS `Math.round` (half toward +∞) printed like a JS integer.
    static func jsRound(_ value: Double) -> String {
        let rounded = (value + 0.5).rounded(.down)
        if rounded == 0 { return "0" }
        return String(format: "%.0f", rounded)
    }

    /// JS `Number.prototype.toFixed`: nearest on the exact binary value, an
    /// exact tie rounding up (printf would round a tie to even).
    static func fixed(_ value: Double, _ digits: Int) -> String {
        let exact = String(format: "%.\(digits + 40)f", value)
        if let dot = exact.firstIndex(of: ".") {
            let tail = exact[exact.index(dot, offsetBy: digits + 1)...]
            if tail.first == "5" && tail.dropFirst().allSatisfy({ $0 == "0" }) {
                let scale = pow(10, Double(digits))
                return String(format: "%.\(digits)f", ((value * scale).rounded(.down) + 1) / scale)
            }
        }
        return String(format: "%.\(digits)f", value)
    }

    static let reasons: [String: String] = [
        "calls_not_recorded_by_every_source": String(localized: "Some tools do not record API calls, so call counts are a floor.", bundle: VisualizerLocalization.bundle),
        "some_measurements_are_lower_bounds": String(localized: "Some measurements are lower bounds (a source provably missed part of a period).", bundle: VisualizerLocalization.bundle),
        "some_weeks_exist_only_as_weekly_totals": String(localized: "Some older weeks exist only as weekly totals; they appear in week and month views, hatched.", bundle: VisualizerLocalization.bundle),
        "some_weekly_totals_are_approximate": String(localized: "Claude Code weeks before its transcripts are approximate — corrected from weekly summaries that over-counted.", bundle: VisualizerLocalization.bundle),
        "history_clipped_at_bound": String(localized: "History is clipped to the most recent ~3 years.", bundle: VisualizerLocalization.bundle),
        "query_window_truncated": String(localized: "Some periods hit the ledger's row bound and are incomplete.", bundle: VisualizerLocalization.bundle),
    ]

    public var coverageText: [String] { coverageReasons.compactMap { Self.reasons[$0] } }

    // MARK: - One rendered view (the web's `render()` minus the drawing)

    public struct Presentation: Sendable {
        public let scopeLabel: String
        public let window: Window
        public let isSingleDay: Bool
        public let grain: Grain
        public let stacks: [Stack]
        public let series: [SeriesItem]
        public let scale: Scale
        public let rangeTotal: Double
        public let rangeEstimated: Double
        public let activeBuckets: Int
        /// "$412.30 total at API prices · Sep 25 → Oct 1" (headline, rest).
        public let headline: String
        public let headlineDetail: String
        /// "5 of 7 days with usage" (nil for a single day).
        public let activity: String?
        /// "2026-01-12 → 2026-10-01 · 263 days of history".
        public let historySpan: String
        public let notes: [String]
        /// Today and Yesterday (round 3): the day hour by hour. `nil` for
        /// longer ranges.
        public let hourly: HourlyDetail?
        /// The collapsed row's summary ("7 days · $412.30").
        public let compactSummary: String
        /// Set when the chosen machine has no recorded usage at all: the row
        /// says so instead of drawing an empty chart that reads as zero.
        public let unavailableReason: String?
    }

    /// One day, hour by hour (round 3, owner: "why can't we keep the same view
    /// and just have a 24 hour action"). `stacks` are the 24 hourly columns;
    /// they hold only the tools that record each call's time (`tools`).
    public struct HourlyDetail: Sendable {
        /// The tools whose usage is placed by hour ("OpenCode").
        public let tools: [String]
        /// Per series of the grouped dimension, the day's usage that has no
        /// hour: the table's "Hour not recorded" row.
        public let unplaced: Stack
        /// The same, by tool, largest first: what the note names.
        public let notByHour: [BreakdownRow]
        /// Why no hourly columns are drawn (nil when they are). Never an empty
        /// chart that reads as zero.
        public let chartUnavailable: String?
        /// Round 4: when hours began to be recorded ("Oct 1, 19:00").
        public let recordedSince: String?
    }

    public static let unplacedLabel = String(localized: "Hour not recorded", bundle: VisualizerLocalization.bundle)

    func hourly(day: String, dayBucket: Bucket, selection: Selection) -> (stacks: [Stack], detail: HourlyDetail) {
        let metric = selection.metric
        let dayLabel = Self.bucketLabel(day, grain: .day)
        let toolNames = (hours?.tools ?? []).map(\.label)
        let covered = hours?.days.contains(day) ?? false
        let hourBuckets = covered ? hourBuckets(day: day) : []
        let rest = Self.unplaced(day: dayBucket, hours: hourBuckets, label: Self.unplacedLabel)
        let unplaced = stacks([rest], dimension: selection.dimension, metric: metric, hidden: selection.hidden)[0]
        let byTool = Self.breakdown(stacks([rest], dimension: .tool, metric: metric, hidden: []).first)
        let hourStacks = stacks(hourBuckets, dimension: selection.dimension, metric: metric, hidden: selection.hidden)
        let dayStack = stacks([dayBucket], dimension: selection.dimension, metric: metric, hidden: selection.hidden)[0]
        let dayTotal = dayStack.total
        let reason: String?
        if dayTotal == 0, let label = UsagePricingResolution.unpricedLabel(dayStack.unpricedTokens) {
            reason = label
        } else if hours == nil {
            reason = String(localized: "Hourly detail is unavailable: this history file predates it. It fills in after Visualizer's next history rebuild.", bundle: VisualizerLocalization.bundle)
        } else if !covered {
            let days = (hours?.days ?? []).sorted().map { Self.bucketLabel($0, grain: .day) }
            reason = VisualizerLocalization.format("Hourly detail for %@ is unavailable: the history file has hours for ", VisualizerLocalization.argument(dayLabel))
                + (days.isEmpty ? String(localized: "no day", bundle: VisualizerLocalization.bundle) : days.joined(separator: String(localized: " and ", bundle: VisualizerLocalization.bundle)))
                + String(localized: " only. It catches up at Visualizer's next history rebuild.", bundle: VisualizerLocalization.bundle)
        } else if hourStacks.allSatisfy({ $0.total <= 0 }) {
            if !(dayTotal > 0) {
                reason = VisualizerLocalization.format("No %@ recorded on this day.", VisualizerLocalization.argument(metric.inlineLabel))
            } else if let since = hours?.recordedSince {
                reason = VisualizerLocalization.format("No hourly bars for %@: hours are recorded since %@, and none of this day's %@ has one.", VisualizerLocalization.argument(dayLabel), VisualizerLocalization.argument(Self.sinceLabel(since)), VisualizerLocalization.argument(metric.inlineLabel))
            } else {
                reason = VisualizerLocalization.format("No hourly bars for %@: all of this day's %@ comes from tools that keep one total per day, not the time of each call.", VisualizerLocalization.argument(dayLabel), VisualizerLocalization.argument(metric.inlineLabel))
            }
        } else {
            reason = nil
        }
        let detail = HourlyDetail(tools: toolNames, unplaced: unplaced, notByHour: byTool, chartUnavailable: reason,
                                  recordedSince: hours?.recordedSince.map(Self.sinceLabel))
        return (reason == nil ? hourStacks : [], detail)
    }

    public func present(_ selection: Selection, now: Date) -> Presentation {
        // A machine that left the document reads as all machines, never as
        // an empty history under a stale name.
        let machine = selection.machine.flatMap { key in machineOptions.first { $0.key == key } }
        let doc = filtered(tool: selection.tool, profile: selection.profile, project: selection.project).forMachine(machine?.key)
        let today = doc.today(now: now)
        let all = doc.window(.all, today: today)
        let span = Self.daySpan(all.start, all.end)
        let rangeWindow = doc.window(selection.range, today: today)
        let single = rangeWindow.isSingleDay
        let grain: Grain = single ? .day
            : (selection.grain ?? Self.autoGrain(dayCount: (Self.daySpan(rangeWindow.start, rangeWindow.end) ?? 0) + 1))
        let built = doc.buckets(range: selection.range, grain: grain, today: today)
        let dayStacks = doc.stacks(built.buckets, dimension: selection.dimension, metric: selection.metric,
                                   hidden: selection.hidden)
        // Today and Yesterday: the SAME chart, 24 hourly columns.
        let hourly = single ? rangeWindow.start.flatMap { day in
            built.buckets.first.map { doc.hourly(day: day, dayBucket: $0, selection: selection) }
        } : nil
        let stacks = hourly?.stacks ?? dayStacks
        let scale = Self.niceScale(stacks.map(\.total).max().map { Swift.max(0, $0) } ?? 0)
        // The headline is the whole day (or range): hourly columns plus what
        // has no hour.
        let rangeTotal = dayStacks.reduce(0) { $0 + $1.total }
        let rangeEstimated = dayStacks.reduce(0) { $0 + $1.estimated }
        let active = stacks.filter { $0.total > 0 }.count
        let metric = selection.metric
        let windowText = single
            ? Self.bucketLabel(rangeWindow.start ?? "", grain: .day)
            : "\(Self.bucketLabel(rangeWindow.start ?? "", grain: .day)) → \(Self.bucketLabel(rangeWindow.end ?? "", grain: .day))"
        var notes: [String] = []
        if !doc.metricAvailable(metric) {
            notes.append(VisualizerLocalization.format("%@: this history file predates the column — it fills in after Visualizer's next history rebuild.", VisualizerLocalization.argument(metric.label)))
        } else if let note = metric.note {
            notes.append("\(metric.label): \(note).")
        }
        notes.append(CostEstimateCopy.help)
        if metric == .total {
            for bucket in built.buckets {
                for (model, values) in bucket.parts[.model] ?? [:] {
                    let position = Int(model.split(separator: ":").first ?? "")
                    let label = doc.series(for: .model).first(where: { $0.position == position })?.label ?? "Self-hosted"
                    if let i = doc.metrics.firstIndex(of: SelfHostedModels.userPriceMetric), i < values.count, values[i] > 0 {
                        let note = "\(label): your price · API equivalent / not a bill"
                        if !notes.contains(note) { notes.append(note) }
                    }
                    if let i = doc.metrics.firstIndex(of: SelfHostedModels.noPriceTokensMetric), i < values.count, values[i] > 0 {
                        notes.append("\(label): no price · \(Int64(values[i]).formatted()) tokens")
                    }
                }
            }
        }
        for gap in UsagePricingResolution.Gap.allCases {
            guard gap != .noAPIEquivalent, let index = doc.metrics.firstIndex(of: gap.metric) else { continue }
            var affected: [String: Double] = [:]
            for bucket in built.buckets {
                for (model, values) in bucket.parts[.model] ?? [:] where index < values.count && values[index] > 0 {
                    let position = Int(model.split(separator: ":").first ?? "")
                    let label = doc.series(for: .model).first(where: { $0.position == position })?.label
                        ?? String(localized: "Model name not recorded", bundle: VisualizerLocalization.bundle)
                    affected[label, default: 0] += values[index]
                }
            }
            for model in affected.keys.sorted() {
                let count = Int(affected[model] ?? 0)
                let reason = gap == .modelMissing ? gap.explanation : "\(model): \(gap.explanation(forModel: model))"
                notes.append(VisualizerLocalization.format("%@ (%@ %@); excluded from priced totals.", VisualizerLocalization.argument(reason), VisualizerLocalization.argument(count), VisualizerLocalization.argument(count == 1 ? "record" : "records")))
            }
        }
        if rangeEstimated > 0 && rangeTotal > 0 {
            let percent = (rangeEstimated / rangeTotal * 100 + 0.5).rounded(.down)
            notes.append(VisualizerLocalization.format("%@ of this figure is an estimate — the source recorded no billed amount for those calls.", VisualizerLocalization.argument(percent >= 100 ? "All" : "\(Int(Swift.max(1, percent)))%")))
        }
        if let detail = hourly?.detail {
            let parts = detail.notByHour.filter { $0.value > 0 }
                .map { "\($0.label) \($0.estimated > 0 ? "est. " : "")\(Self.format(metric, $0.value))" }
            let recorders = detail.tools.isEmpty ? String(localized: "no tool records it", bundle: VisualizerLocalization.bundle)
                : VisualizerLocalization.format("only %@ records it", VisualizerLocalization.argument(detail.tools.joined(separator: " and ")))
            if !parts.isEmpty, let since = detail.recordedSince {
                notes.append(VisualizerLocalization.format("Not by the hour: %@. Hours are recorded since %@; usage before that, and totals kept by day only, are in the day's total and the table's \"%@\" row.", VisualizerLocalization.argument(parts.joined(separator: " · ")), VisualizerLocalization.argument(since), VisualizerLocalization.argument(Self.unplacedLabel)))
            } else if !parts.isEmpty {
                notes.append(VisualizerLocalization.format("Not by the hour: %@. These tools keep one total per day, not the time of each call (%@); their usage is in the day's total and the table's \"%@\" row.", VisualizerLocalization.argument(parts.joined(separator: " · ")), VisualizerLocalization.argument(recorders), VisualizerLocalization.argument(Self.unplacedLabel)))
            }
        }
        if built.excludedWeeks > 0 {
            notes.append(VisualizerLocalization.format("%@ older week%@ in this range exist only as weekly totals and are not split into days — switch to Week or Month to include them.", VisualizerLocalization.argument(built.excludedWeeks), VisualizerLocalization.argument(built.excludedWeeks == 1 ? "" : "s")))
        }
        notes += doc.coverageText
        let unpriced = dayStacks.map(\.unpricedTokens).reduce(0, UsageHistoryMetrics.add)
        let suffix = UsagePricingResolution.unpricedLabel(unpriced).map { " · " + $0 } ?? ""
        let formatted = rangeTotal == 0 && unpriced > 0 ? "—" : Self.format(metric, rangeTotal)
        let estimatedMark = rangeEstimated > 0 ? String(localized: "est. ", bundle: VisualizerLocalization.bundle) : ""
        return Presentation(
            scopeLabel: machine?.label ?? String(localized: "all machines", bundle: VisualizerLocalization.bundle),
            window: rangeWindow,
            isSingleDay: single,
            grain: grain,
            stacks: stacks,
            series: doc.series(for: selection.dimension),
            scale: scale,
            rangeTotal: rangeTotal,
            rangeEstimated: rangeEstimated,
            activeBuckets: active,
            headline: formatted,
            headlineDetail: "\(estimatedMark)\(metric.inlineLabel)\(suffix) · \(windowText)",
            activity: single
                ? (stacks.isEmpty ? nil : VisualizerLocalization.format("%@ of %@ hours with usage", VisualizerLocalization.argument(active), VisualizerLocalization.argument(stacks.count)))
                : VisualizerLocalization.format("%@ of %@ %@%@ with usage", VisualizerLocalization.argument(active), VisualizerLocalization.argument(stacks.count), VisualizerLocalization.argument(grain.rawValue), VisualizerLocalization.argument(stacks.count == 1 ? "" : "s")),
            historySpan: "\(all.start ?? "—") → \(all.end ?? "—")\(span.map { " · \($0 + 1) days of history" } ?? "")",
            notes: notes,
            hourly: hourly?.detail,
            compactSummary: doc.days.isEmpty && doc.weeks.isEmpty
                ? String(localized: "no usage recorded", bundle: VisualizerLocalization.bundle)
                : "\(selection.range.label) · \(estimatedMark)\(formatted)\(suffix)",
            unavailableReason: doc.days.isEmpty && doc.weeks.isEmpty
                ? VisualizerLocalization.format("Usage is unavailable: the ledger has recorded no usage for %@ yet.", VisualizerLocalization.argument(machine?.label ?? "any machine"))
                : nil
        )
    }

    /// One hovered column, as the web tooltip lists it: newest layer first.
    public struct Tooltip: Sendable {
        public struct Row: Sendable, Identifiable {
            public let slot: Int
            public let label: String
            public let value: String
            public let id: Int
        }
        public let title: String
        public let rows: [Row]
        public let totalLabel: String
        public let total: String
        public let unpricedLabel: String?
        /// What an empty column says: "No usage", or "Not read yet" for an
        /// hour after the history file was written.
        public let emptyText: String
    }

    public static func tooltip(_ stack: Stack, metric: Metric) -> Tooltip {
        let rows = stack.segments.reversed().enumerated().map { index, segment in
            let mark = segment.weekOnly ? (segment.approximate ? String(localized: " · weekly total, approximate", bundle: VisualizerLocalization.bundle) : String(localized: " · weekly total", bundle: VisualizerLocalization.bundle)) : ""
            return Tooltip.Row(slot: segment.slot,
                               label: segment.label + mark + (segment.estimated > 0 ? String(localized: " · est.", bundle: VisualizerLocalization.bundle) : ""),
                               value: format(metric, segment.value), id: index)
        }
        let hour = stack.bucket.key.count == 13 && stack.bucket.key.dropFirst(10).first == "T"
        return Tooltip(title: hour ? hourTitle(stack.bucket.key) : stack.bucket.label, rows: rows,
                       totalLabel: VisualizerLocalization.format("Total%@", VisualizerLocalization.argument(stack.estimated > 0 ? " (est.)" : "")),
                       total: stack.total == 0 && stack.unpricedTokens > 0 ? "—" : format(metric, stack.total),
                       unpricedLabel: UsagePricingResolution.unpricedLabel(stack.unpricedTokens),
                       emptyText: stack.bucket.pending ? String(localized: "Not read yet", bundle: VisualizerLocalization.bundle) : String(localized: "No usage", bundle: VisualizerLocalization.bundle))
    }

    /// A desktop-only row budget for the fixed 200pt chart. The full web
    /// tooltip, source stack, legend and table retain every segment and total.
    public struct DesktopTooltipRows: Sendable {
        public let rows: [Tooltip.Row]
        public let remainder: String?
    }

    public static func desktopTooltipRows(_ stack: Stack, metric: Metric) -> DesktopTooltipRows {
        let rows = tooltip(stack, metric: metric).rows
        let limit = 6
        guard rows.count > limit else { return DesktopTooltipRows(rows: rows, remainder: nil) }
        // Rank raw values, never rounded strings. IDs preserve the web's
        // top-layer-first order for ties and each row's exact label and color.
        let ranked = zip(rows, stack.segments.reversed()).sorted {
            $0.1.value == $1.1.value ? $0.0.id < $1.0.id : $0.1.value > $1.1.value
        }
        let remainder = ranked.dropFirst(limit).reduce(0) { $0 + $1.1.value }
        return DesktopTooltipRows(rows: ranked.prefix(limit).map { $0.0 },
                                  remainder: VisualizerLocalization.format("+%@ more · %@", VisualizerLocalization.argument(rows.count - limit), VisualizerLocalization.argument(format(metric, remainder))))
    }

    /// The table view's period label: `*` marks a weekly total, `≈` an
    /// approximate one.
    public static func tableLabel(_ stack: Stack) -> String {
        guard stack.bucket.weekOnly else { return stack.bucket.label }
        return stack.bucket.label + (stack.segments.contains(where: \.approximate) ? " ≈" : " *")
    }

    /// One series' value in a stack (day + week-only parts).
    public static func value(of key: String, in stack: Stack) -> Double {
        stack.segments.filter { $0.key == key }.reduce(0) { $0 + $1.value }
    }
}
