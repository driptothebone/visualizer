import Foundation

// MARK: - s127 readable usage-reports surface

/// The pure mapping behind the redesigned "Usage reports" dashboard section:
/// the headline summary, the billing-class split, the merged breakdown tables,
/// per-row money at API prices, cost severity, deltas against the previous
/// period, machine names and human session labels.
///
/// It reads only the typed read model (`UsageReportReadModel`) and the optional
/// `UsageReportDetails` below, so the whole contract is executable in the
/// regression suite and the view only chooses fonts and colors.
public enum UsageReportDashboard {

    // MARK: Billing classes

    /// Split order, left to right: what the owner pays a flat fee for, what is
    /// metered, what runs locally, and what nothing has classified yet.
    public static let splitOrder: [BillingClass] = [
        .subscriptionIncluded, .meteredAPI, .localSelfHosted, .unknown,
    ]

    /// Plain words for a billing class. The ledger's own class name stays in
    /// the surface's tooltip.
    public static func billingClassTitle(_ billingClass: BillingClass) -> String {
        switch billingClass {
        case .subscriptionIncluded: return "Subscription"
        case .meteredAPI: return "API (pay-per-use)"
        case .localSelfHosted: return "Local models"
        case .unknown: return "Not classified"
        }
    }

    // MARK: Money at API prices

    /// What a block of usage would cost at list API prices, kept by basis so a
    /// surface can say when an estimate is part of the number.
    ///
    /// Each fact contributes its charge or list-price equivalent, otherwise
    /// its estimate, otherwise a reported amount of unknown billing meaning.
    public struct APIPrice: Equatable, Sendable {
        public var recordedMicroUSD: Int64
        public var estimatedMicroUSD: Int64
        public var reportedMicroUSD: Int64
        public var unpricedTokens: Int64

        public init(recordedMicroUSD: Int64 = 0, estimatedMicroUSD: Int64 = 0, reportedMicroUSD: Int64 = 0, unpricedTokens: Int64 = 0) {
            self.recordedMicroUSD = recordedMicroUSD
            self.estimatedMicroUSD = estimatedMicroUSD
            self.reportedMicroUSD = reportedMicroUSD
            self.unpricedTokens = unpricedTokens
        }

        public static let zero = APIPrice()

        public var microUSD: Int64 {
            Self.add(Self.add(recordedMicroUSD, estimatedMicroUSD), reportedMicroUSD)
        }

        public var isPresent: Bool { microUSD > 0 }
        /// True when any part of the amount is an estimate.
        public var includesEstimate: Bool { estimatedMicroUSD > 0 }
        /// True when any part is a source amount of unknown billing meaning.
        public var includesReported: Bool { reportedMicroUSD > 0 }

        public var usd: Double { Double(microUSD) / 1_000_000 }

        public func adding(_ other: APIPrice) -> APIPrice {
            APIPrice(
                recordedMicroUSD: Self.add(recordedMicroUSD, other.recordedMicroUSD),
                estimatedMicroUSD: Self.add(estimatedMicroUSD, other.estimatedMicroUSD),
                reportedMicroUSD: Self.add(reportedMicroUSD, other.reportedMicroUSD),
                unpricedTokens: Self.add(unpricedTokens, other.unpricedTokens)
            )
        }

        static func add(_ lhs: Int64, _ rhs: Int64) -> Int64 {
            let (sum, overflow) = lhs.addingReportingOverflow(rhs)
            return overflow ? Int64.max : sum
        }
    }

    /// The API-price value of one totals block (see `APIPrice`).
    public static func apiPrice(_ totals: UsageReportTotals) -> APIPrice {
        if let price = totals.reportPrice { return price }
        // Totals supplied without ledger evidence cannot distinguish overlapping
        // money kinds. Keep the conservative fallback for those callers.
        if totals.moneyByKind[.actualAPI] != nil || totals.moneyByKind[.subscriptionAPIEquivalent] != nil {
            let actual = totals.amount(.actualAPI).value
            let equivalent = totals.amount(.subscriptionAPIEquivalent).value
            return APIPrice(recordedMicroUSD: APIPrice.add(actual, equivalent))
        }
        if let estimated = totals.moneyByKind[.estimatedAPI] {
            return APIPrice(estimatedMicroUSD: estimated.value)
        }
        return APIPrice(reportedMicroUSD: totals.amount(.sourceReportedUnknown).value)
    }

    /// Each metered fact contributes its charge or, if absent, its estimate.
    /// Any estimated portion makes the whole spend an estimate.
    public struct Spend: Equatable, Sendable {
        public let microUSD: Int64
        public let isEstimate: Bool
        public var usd: Double { Double(microUSD) / 1_000_000 }

        public init(microUSD: Int64, isEstimate: Bool) {
            self.microUSD = microUSD
            self.isEstimate = isEstimate
        }
    }

    private static func payPerUseSpend(_ details: UsageReportDetails?, scope: UsageBillingScope) -> Spend? {
        scope.includedBillingClasses.contains(.meteredAPI) ? details?.payPerUse : nil
    }

    // MARK: Summary

    public struct Summary: Equatable, Sendable {
        public let totalTokens: Int
        public let apiPrice: APIPrice
        /// nil when the scope holds no metered usage with money.
        public let payPerUse: Spend?
        public let calls: Int
        public let toolCalls: Int
        /// nil when the ledger carries no session identity for the period.
        public let sessions: Int?
        /// True when the session list was cut at the query bound.
        public let sessionsIsLowerBound: Bool
        /// Zero means "not recorded" (Hermes and OpenCode record none), never
        /// a measured zero — a surface omits it.
        public let activeMilliseconds: Int
        public let factCount: Int

        public init(
            totalTokens: Int,
            apiPrice: APIPrice,
            payPerUse: Spend?,
            calls: Int,
            toolCalls: Int,
            sessions: Int?,
            sessionsIsLowerBound: Bool,
            activeMilliseconds: Int,
            factCount: Int
        ) {
            self.totalTokens = totalTokens
            self.apiPrice = apiPrice
            self.payPerUse = payPerUse
            self.calls = calls
            self.toolCalls = toolCalls
            self.sessions = sessions
            self.sessionsIsLowerBound = sessionsIsLowerBound
            self.activeMilliseconds = activeMilliseconds
            self.factCount = factCount
        }
    }

    /// One class's headline API price: the per-fact pick the ledger summed
    /// (#30) when the details carry it, else the pick over the class totals.
    static func classAPIPrice(_ details: UsageReportDetails, _ billingClass: BillingClass) -> APIPrice {
        if !details.classAPIPrice.isEmpty { return details.classAPIPrice[billingClass] ?? .zero }
        return apiPrice(details.classTotals[billingClass] ?? .zero)
    }

    /// The headline for a scope. Money is picked PER FACT and summed per
    /// billing class when the details carry it, so an estimate on one fact
    /// never hides behind a recorded amount on another.
    public static func summary(model: UsageReportReadModel, details: UsageReportDetails?) -> Summary {
        let scopeClasses = model.billing.scope.includedBillingClasses
        let price: APIPrice
        if let details, !details.classTotals.isEmpty {
            price = scopeClasses.reduce(APIPrice.zero) { sum, billingClass in
                sum.adding(classAPIPrice(details, billingClass))
            }
        } else {
            price = apiPrice(model.overall)
        }
        let sessionSection = model.sections.first { $0.dimension == .childSession }
        let sessionKeys = Set((sessionSection?.rows ?? []).compactMap(\.key))
        return Summary(
            totalTokens: model.overall.totalTokens,
            apiPrice: price,
            payPerUse: payPerUseSpend(details, scope: model.billing.scope),
            calls: model.overall.apiCalls,
            toolCalls: model.overall.toolCalls,
            // #241: a section lists its largest rows and counts the rest,
            // so the number is every session of the period; it is a lower
            // bound only when the ledger's own row bound was reached.
            sessions: sessionSection == nil ? nil : sessionKeys.count + (sessionSection?.omitted?.keyedRowCount ?? 0),
            sessionsIsLowerBound: (sessionSection?.truncated ?? false) && sessionSection?.omitted?.isComplete != true,
            activeMilliseconds: model.overall.activeMilliseconds,
            factCount: model.overall.factCount
        )
    }

    /// A previous period's summary, from a summary-only details read.
    public static func summary(details: UsageReportDetails, scope: UsageBillingScope) -> Summary {
        var totals = UsageReportTotals.zero
        var price = APIPrice.zero
        for billingClass in scope.includedBillingClasses {
            let classTotals = details.classTotals[billingClass] ?? .zero
            totals = totals.adding(classTotals)
            price = price.adding(classAPIPrice(details, billingClass))
        }
        return Summary(
            totalTokens: totals.totalTokens,
            apiPrice: price,
            payPerUse: payPerUseSpend(details, scope: scope),
            calls: totals.apiCalls,
            toolCalls: totals.toolCalls,
            sessions: details.sessionCount,
            sessionsIsLowerBound: details.sessionCountIsLowerBound,
            activeMilliseconds: totals.activeMilliseconds,
            factCount: totals.factCount
        )
    }

    public struct Delta: Equatable, Sendable {
        /// nil when neither period carries money.
        public let apiPriceMicroUSD: Int64?
        public let tokens: Int
        public let calls: Int
        /// nil unless BOTH periods recorded active time.
        public let activeMilliseconds: Int?
    }

    /// The change against the previous period, or nil when the previous
    /// period has nothing to compare against (a delta against "no data" would
    /// read as growth that never happened).
    public static func delta(current: Summary, previous: Summary?) -> Delta? {
        guard let previous, previous.factCount > 0 else { return nil }
        let hasMoney = current.apiPrice.isPresent || previous.apiPrice.isPresent
        let bothActive = current.activeMilliseconds > 0 && previous.activeMilliseconds > 0
        return Delta(
            apiPriceMicroUSD: hasMoney ? current.apiPrice.microUSD - previous.apiPrice.microUSD : nil,
            tokens: current.totalTokens - previous.totalTokens,
            calls: current.calls - previous.calls,
            activeMilliseconds: bothActive ? current.activeMilliseconds - previous.activeMilliseconds : nil
        )
    }

    /// "vs yesterday", "vs last week", "vs last month".
    public static func comparisonLabel(_ grain: UsageReportGrain) -> String {
        switch grain {
        case .day: return "vs yesterday"
        case .week: return "vs last week"
        case .month: return "vs last month"
        }
    }

    // MARK: Billing split

    public struct SplitSegment: Equatable, Sendable {
        public let billingClass: BillingClass
        public let title: String
        public let tokens: Int
        public let factCount: Int
        public let apiPrice: APIPrice
        /// Share of every classified-or-not token in the period (0...1).
        public let fraction: Double
        /// False when the billing filter leaves this class out of the headline
        /// (and always false for `unknown`, which never enters a total).
        public let isCounted: Bool
    }

    /// The period's usage by billing class, in `splitOrder`. Classes with no
    /// facts are left out; the unknown class is always its own segment.
    public static func billingSplit(
        classTotals: [BillingClass: UsageReportTotals],
        scope: UsageBillingScope
    ) -> [SplitSegment] {
        let present = splitOrder.compactMap { billingClass -> (BillingClass, UsageReportTotals)? in
            guard let totals = classTotals[billingClass], totals.factCount > 0 || totals.totalTokens > 0 else {
                return nil
            }
            return (billingClass, totals)
        }
        let allTokens = present.reduce(0) { $0 + max(0, $1.1.totalTokens) }
        let counted = Set(scope.includedBillingClasses)
        return present.map { billingClass, totals in
            SplitSegment(
                billingClass: billingClass,
                title: billingClassTitle(billingClass),
                tokens: totals.totalTokens,
                factCount: totals.factCount,
                apiPrice: apiPrice(totals),
                fraction: allTokens > 0 ? Double(max(0, totals.totalTokens)) / Double(allTokens) : 0,
                isCounted: counted.contains(billingClass)
            )
        }
    }

    // MARK: Breakdown tables

    public struct TableRow: Equatable, Sendable {
        /// Stable across renders: dimension + key, so single-open expansion
        /// survives a reload of the same period.
        public let id: String
        public let dimension: UsageReportDimension
        /// The row's key (pseudonym for a session dimension), nil when the
        /// source reported no value.
        public let key: String?
        /// Core's safe label (tooltip material).
        public let coreLabel: String
        public let totals: UsageReportTotals
        public let apiPrice: APIPrice
        /// Share of the section's tokens (0...1).
        public let share: Double
        /// Bar length relative to the largest row (0...1).
        public let barFraction: Double

        /// Only the model key can identify a catalogue exception. A missing
        /// price cell alone could mean missing tokens, a reported zero, etc.
        public func modelPricingNote(bundle: Bundle = VisualizerLocalization.bundle) -> String? {
            let count = totals.rateMissingFacts
            guard dimension == .model, count > 0, let key,
                  let reason = ModelPricingRegistry.googleUnpricedReason(forModel: key) else { return nil }
            let format = count == 1
                ? "%@ — %@. %@ record excluded from priced totals."
                : "%@ — %@. %@ records excluded from priced totals."
            return String(format: VisualizerLocalization.text(format, bundle: bundle), locale: Locale.current,
                          VisualizerLocalization.text(UsagePricingResolution.Gap.rateMissing.explanation, bundle: bundle),
                          VisualizerLocalization.text(reason, bundle: bundle), VisualizerLocalization.argument(count))
        }
    }

    public static func rowID(dimension: UsageReportDimension, key: String?) -> String {
        "\(dimension.rawValue)|\(key ?? "")"
    }

    /// One row per key. The assembler appends one row per billing class, so a
    /// profile used under two classes arrives twice; the table shows it once.
    /// Ordered by API-price value, then tokens, then key — deterministic, so
    /// expanding one row never reshuffles its neighbours.
    public static func tableRows(_ section: UsageReportSection) -> [TableRow] {
        var order: [String] = []
        var merged: [String: (key: String?, label: String, totals: UsageReportTotals)] = [:]
        for row in section.rows {
            let id = rowID(dimension: section.dimension, key: row.key)
            if let existing = merged[id] {
                merged[id] = (existing.key, existing.label, existing.totals.adding(row.totals))
            } else {
                merged[id] = (row.key, row.label, row.totals)
                order.append(id)
            }
        }
        let sectionTokens = merged.values.reduce(0) { $0 + max(0, $1.totals.totalTokens) }
        let entries = order.compactMap { id -> (String, String?, String, UsageReportTotals, APIPrice)? in
            guard let entry = merged[id] else { return nil }
            return (id, entry.key, entry.label, entry.totals, apiPrice(entry.totals))
        }
        let sorted = entries.sorted { lhs, rhs in
            if lhs.4.microUSD != rhs.4.microUSD { return lhs.4.microUSD > rhs.4.microUSD }
            if lhs.3.totalTokens != rhs.3.totalTokens { return lhs.3.totalTokens > rhs.3.totalTokens }
            // A keyed row sorts before the unattributed one on a full tie.
            switch (lhs.1, rhs.1) {
            case let (l?, r?): return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return false
            }
        }
        let largestTokens = sorted.map { max(0, $0.3.totalTokens) }.max() ?? 0
        let largestPrice = sorted.map(\.4.microUSD).max() ?? 0
        return sorted.map { id, key, label, totals, price in
            // Bars follow the table's ordering metric: money when the section
            // carries any, tokens otherwise.
            let barFraction: Double
            if largestPrice > 0 {
                barFraction = Double(price.microUSD) / Double(largestPrice)
            } else {
                barFraction = largestTokens > 0 ? Double(max(0, totals.totalTokens)) / Double(largestTokens) : 0
            }
            return TableRow(
                id: id,
                dimension: section.dimension,
                key: key,
                coreLabel: label,
                totals: totals,
                apiPrice: price,
                share: sectionTokens > 0 ? Double(max(0, totals.totalTokens)) / Double(sectionTokens) : 0,
                barFraction: barFraction
            )
        }
    }

    /// Table titles in plain words.
    public static func tableTitle(_ dimension: UsageReportDimension) -> String {
        switch dimension {
        case .profile: return "Profiles"
        case .project: return "Projects"
        case .parentSession: return "Parent sessions"
        case .childSession: return "Sessions"
        case .provider: return "Providers"
        case .model: return "Models"
        case .harness: return "Tools"
        case .machine: return "Machines"
        case .billingClass: return "Billing"
        case .quality: return "Accuracy"
        }
    }

    /// The label for the row whose key the source never set.
    public static func unattributedRowLabel(_ dimension: UsageReportDimension) -> String {
        switch dimension {
        case .parentSession: return "No parent recorded"
        case .childSession: return "No session recorded"
        case .profile: return "No profile"
        case .project: return "Unknown project"
        case .machine: return "Unknown Mac"
        default: return "Other"
        }
    }

    // MARK: Cost severity

    public enum CostSeverity: Equatable, Sendable {
        case normal
        case elevated
        case high
    }

    /// Per-row cost bands, scaled to the period. The week bands are the
    /// weekly browser's own per-project bands (> $50 orange, > $100 red); a
    /// day is a seventh-ish of that and a month about four weeks.
    public static func costBandsUSD(_ grain: UsageReportGrain) -> (elevated: Double, high: Double) {
        switch grain {
        case .day: return (10, 20)
        case .week: return (50, 100)
        case .month: return (200, 400)
        }
    }

    public static func costSeverity(_ price: APIPrice, grain: UsageReportGrain) -> CostSeverity {
        let bands = costBandsUSD(grain)
        let usd = price.usd
        if usd > bands.high { return .high }
        if usd > bands.elevated { return .elevated }
        return .normal
    }

    // MARK: Names

    public static func harnessTitle(_ key: String) -> String {
        switch UsageHarness(rawValue: key) {
        case .hermes: return "Hermes"
        case .opencode: return "OpenCode"
        case .codexCLI: return "Codex CLI"
        case .claudeCode: return "Claude Code"
        case .antigravity: return "Antigravity"
        case .unknown: return "Unknown tool"
        case nil: return key
        }
    }

    /// Machine names for the ledger's machine keys. The ledger stores a
    /// DIGEST of the host name (`HermesLedgerInstallationIdentity.machineID`),
    /// never the name, so only THIS Mac can be named: its own digest is
    /// recomputed and matched. Every other key is "Other machine" (#138; numbered when
    /// there are several, in key order so the numbering is stable). The hash
    /// itself is never the label. A machine whose data was IMPORTED from its
    /// dropped folder (s127, `UsageLedgerMachineImport`) carries the name it
    /// was imported under ("Laptop"). `importedNames` are display names: the
    /// first machine's rows, stored under the wire's fixed "Other Mac", show
    /// its current name on this Mac when the app passes
    /// `UsageReportMachineNames.displayNames` (`PeerMachineNaming.importedNames`,
    /// decided at display time by the machine's recorded connection, so a
    /// rename re-labels a report already read and the rows stay keyed by the
    /// stored machine id; #138, PR #219).
    public static func machineLabels(
        keys: [String],
        localMachineID: String,
        localName: String?,
        importedNames: [String: String] = [:]
    ) -> [String: String] {
        let localLabel = localName.flatMap { name -> String? in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(64))
        } ?? "This Mac"
        var labels: [String: String] = [:]
        for key in Set(keys) where key != localMachineID {
            // #138: a live import with no name given on this Mac stored the
            // Mac's fixed wire label "Other Mac"; that is no name, so the row
            // is numbered as an unnamed machine like any other.
            // The first machine's name follows the Settings display-name
            // policy ("Studio / Lab"), not the stored-label one.
            if let name = importedNames[key].flatMap(PeerMachineNaming.importedDisplayName),
               name != PeerMachineNaming.wireLabel { labels[key] = name }
        }
        let others = Array(Set(keys)).filter { $0 != localMachineID && labels[$0] == nil }.sorted()
        for key in Set(keys) where key == localMachineID {
            labels[key] = localLabel
        }
        for (index, key) in others.enumerated() {
            labels[key] = others.count == 1 ? PeerMachineNaming.fallbackLabel : "\(PeerMachineNaming.fallbackLabel) \(index + 1)"
        }
        return labels
    }

    // MARK: Session labels

    /// What the app knows about one live session, gathered from the provider
    /// scans. The raw id stays in memory only; a surface sees the label
    /// through the session's published pseudonym.
    public struct SessionDirectoryEntry: Equatable, Sendable {
        public let rawID: String
        /// "Hermes" / "OpenCode".
        public let tool: String
        /// The profile (Hermes) or nil.
        public let group: String?
        public let title: String?
        public let startedAt: Date?
        public let isDelegated: Bool
        public let project: String?

        public init(rawID: String, tool: String, group: String?, title: String?, startedAt: Date?, isDelegated: Bool, project: String? = nil) {
            self.rawID = rawID
            self.tool = tool
            self.group = group
            self.title = title
            self.startedAt = startedAt
            self.isDelegated = isDelegated
            self.project = project
        }
    }

    public struct SessionLabel: Equatable, Sendable {
        public let title: String
        /// "P01 · Tue 14:05" — who and when; nil when neither is known.
        public let subtitle: String?

        public init(title: String, subtitle: String?) {
            self.title = title
            self.subtitle = subtitle
        }
    }

    public static let maximumSessionTitleLength = 80

    /// Human labels for the session pseudonyms a report carries. Only
    /// pseudonyms in `wanted` are resolved, so the digest work is bounded by
    /// the report, not by the directory.
    public static func sessionLabels(
        directory: [SessionDirectoryEntry],
        wanted: Set<String>,
        timeZone: TimeZone = .current
    ) -> [String: SessionLabel] {
        guard !wanted.isEmpty else { return [:] }
        var labels: [String: SessionLabel] = [:]
        for entry in directory {
            let pseudonym = UsageReportPseudonym.make(entry.rawID)
            guard wanted.contains(pseudonym), labels[pseudonym] == nil else { continue }
            labels[pseudonym] = sessionLabel(entry, timeZone: timeZone)
        }
        let disambiguated = SessionLabelDisambiguator.labels(labels.map { .init(key: $0.key, label: $0.value.title) })
        return labels.mapValues { $0 }.map { key, value in (key, SessionLabel(title: disambiguated[key] ?? value.title, subtitle: value.subtitle)) }.reduce(into: [:]) { $0[$1.0] = $1.1 }
    }

    public static func sessionLabel(_ entry: SessionDirectoryEntry, timeZone: TimeZone = .current) -> SessionLabel {
        let owner = entry.group.map(profileDisplayName) ?? entry.tool
        let cleanedTitle = entry.title?
            .components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title: String
        if let cleanedTitle, !cleanedTitle.isEmpty {
            title = cleanedTitle.count > maximumSessionTitleLength
                ? String(cleanedTitle.prefix(maximumSessionTitleLength - 1)) + "…"
                : cleanedTitle
        } else {
            // Untitled: project, else the known owner, else the tool; plus the
            // start time when known. Never a code.
            let base = entry.project.map(UsageProjectAssignments.projectLabel)
                ?? (entry.group != nil ? "\(owner) \(entry.isDelegated ? "delegated task" : "session")" : "\(entry.tool) session")
            title = entry.startedAt.map { base + " · " + startLabel($0, timeZone: timeZone) } ?? base
        }
        var parts: [String] = []
        if cleanedTitle?.isEmpty == false { parts.append(owner) }
        if entry.isDelegated, cleanedTitle?.isEmpty == false { parts.append("delegated") }
        if cleanedTitle?.isEmpty == false, let startedAt = entry.startedAt, startedAt.timeIntervalSince1970 > 0 {
            parts.append(startLabel(startedAt, timeZone: timeZone))
        }
        return SessionLabel(title: title, subtitle: parts.isEmpty ? nil : parts.joined(separator: " · "))
    }

    public static func sessionDateLabel(label: SessionLabel?, sourceAtMs: Int64?, timeZone: TimeZone = .current) -> String {
        let text = [label?.title, label?.subtitle].compactMap { $0 }.joined(separator: " · ")
        if let range = text.range(of: "\\b(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) [0-9]{1,2} [A-Za-z]{3} [0-9]{2}:[0-9]{2}\\b", options: .regularExpression) { return String(text[range]) }
        return sourceAtMs.map { startLabel(Date(timeIntervalSince1970: Double($0) / 1000), timeZone: timeZone) } ?? "Date unavailable"
    }
    public static func datedSessionLabel(_ label: SessionLabel, sourceAtMs: Int64?, timeZone: TimeZone = .current) -> SessionLabel {
        let date = sessionDateLabel(label: label, sourceAtMs: sourceAtMs, timeZone: timeZone)
        if label.title.contains(date) || label.subtitle?.contains(date) == true { return label }
        return .init(title: label.title, subtitle: [label.subtitle, date].compactMap { $0 }.joined(separator: " · "))
    }
    public static func earlierPartLabel(label: SessionLabel?, sourceAtMs: Int64?, timeZone: TimeZone = .current) -> String {
        "Earlier part · " + sessionDateLabel(label: label, sourceAtMs: sourceAtMs, timeZone: timeZone)
    }

    /// Full session start date, shared by all report periods.
    public static func startLabel(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEE d MMM HH:mm"
        return formatter.string(from: date)
    }

    /// The label for a session this app has no directory entry for (an older
    /// or already-pruned session): project or tool plus its day, never a code.
    /// Same-name rows are numbered by SessionLabelDisambiguator.
    public static func fallbackSessionLabel(pseudonym: String, profile: String?, harness: String?, startedAt: Date? = nil, project: String? = nil, timeZone: TimeZone = .current) -> SessionLabel {
        let tool = harness.map(harnessTitle) ?? "Tool"
        let peer = peerPseudonymCode(pseudonym) != nil
        let owner = profile.flatMap { peerPseudonymCode($0) == nil && !$0.isEmpty ? profileDisplayName($0) : nil }
        let base = peer ? "\(PeerMachineNaming.fallbackLabel) · \(tool) session \(peerPseudonymCode(pseudonym)!)"
            : (project.map(UsageProjectAssignments.projectLabel) ?? owner.map { "\($0) session" } ?? "\(tool) session")
        // Ledger day facts carry the accounting day, not the session's start
        // time, so the fallback names the day only.
        return SessionLabel(title: startedAt.map { base + " · " + dayLabel($0, timeZone: timeZone) } ?? base, subtitle: nil)
    }

    public static func dayLabel(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEE d MMM"
        return formatter.string(from: date)
    }

    public static func profileDisplayName(_ key: String) -> String {
        if key == UsageHistoryDocument.otherMachineFold { return VisualizerLocalization.text("Other machine") }
        if let code = peerPseudonymCode(key) { return "\(PeerMachineNaming.fallbackLabel) · profile \(code)" }
        guard let first = key.first else { return key }
        return first.uppercased() + key.dropFirst()
    }

    /// Disambiguate the rare short-code collision without changing keys or row order.
    public static func profileDisplayNames(_ keys: [String]) -> [String: String] {
        let identities = Set(keys)
        let groups = Dictionary(grouping: identities.filter { peerPseudonymCode($0) != nil }, by: profileDisplayName)
        var result = Dictionary(uniqueKeysWithValues: identities.map { ($0, profileDisplayName($0)) })
        for (label, members) in groups {
            for (index, key) in members.sorted().enumerated() {
                result[key] = members.count > 1 ? label + " · \(index + 1)" : label
            }
        }
        return result
    }

    /// Peer exchange identities remain opaque; only their presentation changes.
    /// Validate the exact wire format so ordinary/malformed names are not reclassified.
    private static func peerPseudonymCode(_ key: String) -> String? {
        guard key.hasPrefix("pu2-"), key.count == 68 else { return nil }
        let digest = key.dropFirst(4)
        guard digest.allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        return String(digest.prefix(8))
    }
}

// MARK: - Details read model

/// Cross-dimension detail the flat report sections cannot carry: per-billing-
/// class totals (for the split and for honest per-class money), the models
/// inside each breakdown row, a session's profile and tool, and what the
/// unclassified bucket contains. Session keys are published ONLY as their
/// pseudonyms, exactly like the report sections.
public struct UsageReportDetails: Equatable, Sendable {
    public struct Share: Equatable, Sendable {
        public let key: String?
        public let totals: UsageReportTotals

        public init(key: String?, totals: UsageReportTotals) {
            self.key = key
            self.totals = totals
        }

        public var tokens: Int { totals.totalTokens }
    }

    /// Every billing class, queried regardless of the filter, so the split can
    /// show what the filter leaves out.
    public struct Subagent: Equatable, Sendable, Identifiable {
        public let id: String
        public let startedAtMs: Int64?
        public let totals: UsageReportTotals
        public let models: [Share]
        public init(id: String, startedAtMs: Int64?, totals: UsageReportTotals, models: [Share]) {
            self.id = id; self.startedAtMs = startedAtMs; self.totals = totals; self.models = models
        }
    }
    public var subagentsByProfile: [String: [Subagent]] = [:]
    /// Profiles whose sub-agent list hit the read limit: its count is a
    /// lower bound (shown as "N+"), never presented as complete.
    public var subagentHistoryIncompleteProfiles: Set<String> = []
    public var sessionDates: [String: Int64] = [:]
    public var projectMembers: [String: [Share]] = [:]
    public var projectMixedTokenShare: [String: Double] = [:]
    public var ownWorkByProfile: [String: UsageReportTotals] = [:]
    public var classTotals: [BillingClass: UsageReportTotals]
    /// Each class's API price, picked PER FACT before summing (#30), so one
    /// fact's recorded amount never hides another fact's estimate. Empty when
    /// the details were built without a ledger read; the headline then falls
    /// back to `classTotals`.
    public var classAPIPrice: [BillingClass: UsageReportDashboard.APIPrice] = [:]
    /// The ledger picks once per metered fact. Class totals lose the overlap
    /// between charges and estimates, so cannot reconstruct this amount.
    public var payPerUse: UsageReportDashboard.Spend?
    /// Distinct sessions in the scope (nil when no session identity exists).
    public var sessionCount: Int?
    public var sessionCountIsLowerBound: Bool
    /// dimension → row key ("" for a row with no key) → the models inside it,
    /// largest first. For the model dimension it holds providers instead.
    public var innerShares: [UsageReportDimension: [String: [Share]]]
    /// Session pseudonym → its (dominant) profile / tool key.
    public var parentBySession: [String: String] = [:]
    public var profileBySession: [String: String]
    public var harnessBySession: [String: String]
    /// What the unclassified bucket holds, by tool, profile and model.
    public var unknownShares: [UsageReportDimension: [Share]]

    public init(
        classTotals: [BillingClass: UsageReportTotals] = [:],
        payPerUse: UsageReportDashboard.Spend? = nil,
        sessionCount: Int? = nil,
        sessionCountIsLowerBound: Bool = false,
        innerShares: [UsageReportDimension: [String: [Share]]] = [:],
        profileBySession: [String: String] = [:],
        harnessBySession: [String: String] = [:],
        unknownShares: [UsageReportDimension: [Share]] = [:]
    ) {
        self.classTotals = classTotals
        self.payPerUse = payPerUse
        self.sessionCount = sessionCount
        self.sessionCountIsLowerBound = sessionCountIsLowerBound
        self.innerShares = innerShares
        self.profileBySession = profileBySession
        self.harnessBySession = harnessBySession
        self.unknownShares = unknownShares
    }

    /// The inner-dimension shown inside an expanded row of `dimension`.
    public static func innerDimension(for dimension: UsageReportDimension) -> UsageReportDimension {
        dimension == .model ? .provider : .model
    }

    /// The table dimensions whose rows get an inner breakdown.
    public static let breakdownDimensions: [UsageReportDimension] = [
        .profile, .project, .childSession, .provider, .model, .harness, .machine,
    ]

    /// Row key exactly as `UsageReportReadModelAssembler.section` publishes
    /// it: a pseudonym for a session dimension, the safe raw value otherwise,
    /// nil for a missing or refused value.
    public static func publishedKey(dimension: UsageReportDimension, raw: String?) -> String? {
        if dimension.isIdentifierDimension { return raw.map(UsageReportPseudonym.make) }
        guard let raw, UsageReportLabel.safe(raw) != UsageReportLabel.unavailable else { return nil }
        return raw
    }
}

/// Reads `UsageReportDetails` from the ledger, READ-ONLY, over the same window
/// and measurement sources the report itself uses, so every number here
/// reconciles with the report sections.
public struct UsageReportDetailSource: Sendable {
    public let ledgerPath: String
    public let measurementSources: [String]
    public let maximumRows: Int
    /// Groups per profile for the sub-agent history (#231): the engine's
    /// maximum, independent of the report's row limit.
    public let subagentGroupLimit: Int

    public init(ledgerPath: String, measurementSources: [String], maximumRows: Int = 2_000,
                subagentGroupLimit: Int = UsageLedgerQueryLimits.maximumLimit) {
        self.ledgerPath = ledgerPath
        self.measurementSources = measurementSources
        self.maximumRows = min(max(1, maximumRows), UsageLedgerQueryLimits.maximumLimit)
        self.subagentGroupLimit = min(max(1, subagentGroupLimit), UsageLedgerQueryLimits.maximumLimit)
    }

    /// - Parameter includeBreakdowns: false for a previous-period read, which
    ///   only needs the per-class totals and the session count.
    public func read(
        period: UsageReportPeriod,
        scope: UsageBillingScope,
        includeBreakdowns: Bool,
        projectAssignments: [String: String]? = nil,
        projectGroups: [String: [String]]? = nil,
        selfHostedDefaults: UserDefaults = .standard
    ) throws -> UsageReportDetails {
        guard !measurementSources.isEmpty else {
            throw UsageReportSourceError.reportSourceUnavailable("no_measurement_sources_named")
        }
        guard FileManager.default.fileExists(atPath: ledgerPath) else {
            throw UsageReportSourceError.reportSourceUnavailable("ledger_unavailable")
        }
        let store: UsageLedgerStore
        do {
            store = try UsageLedgerStore.openReadOnly(path: ledgerPath, selfHostedDefaults: selfHostedDefaults)
        } catch {
            throw UsageReportSourceError.reportSourceUnavailable("ledger_unavailable")
        }
        defer { store.close() }
        let window = UsageReportLedgerSource.queryWindow(for: period)

        let assignments = projectAssignments ?? UsageProjectAssignments.load()
        let groups = projectGroups ?? UsageProjectPreferences().groups
        func filter(_ billingClass: BillingClass?) -> UsageLedgerFilter {
            var result = UsageLedgerFilter(
                grain: window.grain,
                periodFrom: window.from,
                periodTo: window.to,
                measurementSources: measurementSources,
                billingClass: billingClass
            )
            result.projectAssignments = assignments; result.projectGroups = groups
            return result
        }

        var details = UsageReportDetails()
        for billingClass in BillingClass.allCases {
            let result = try store.query(filter(billingClass), grouping: [], limit: 1)
            if let aggregate = result.aggregates.first, aggregate.factCount > 0 {
                details.classTotals[billingClass] = UsageReportReadModelAssembler.totals(aggregate)
            }
        }
        let prices = try store.measureSums(
            filter(nil), grouping: .billingClass,
            measures: [.payPerUse, .payPerUseEstimated]
        )
        for (billingClass, totals) in details.classTotals {
            details.classAPIPrice[billingClass] = UsageReportDashboard.apiPrice(totals)
        }
        if let sums = prices[BillingClass.meteredAPI.rawValue], sums[0] > 0 {
            details.payPerUse = .init(microUSD: sums[0], isEstimate: sums[1] > 0)
        }

        let scopeClasses = scope.includedBillingClasses.filter { details.classTotals[$0] != nil }

        // Distinct sessions across the scope's classes.
        var sessionKeys: Set<String> = []
        var sawSessionDimension = false
        var sessionsTruncated = false
        for billingClass in scopeClasses {
            let result = try store.query(filter(billingClass), grouping: [.childSession], limit: maximumRows)
            sawSessionDimension = true
            sessionsTruncated = sessionsTruncated || result.truncated
            for aggregate in result.aggregates {
                if let key = UsageReportDetails.publishedKey(dimension: .childSession, raw: aggregate.groupKey.first ?? nil) {
                    sessionKeys.insert(key)
                    if let date = aggregate.earliestSourceAtMs { details.sessionDates[key] = min(details.sessionDates[key] ?? date, date) }
                }
            }
        }
        details.sessionCount = sawSessionDimension ? sessionKeys.count : nil
        details.sessionCountIsLowerBound = sessionsTruncated

        guard includeBreakdowns else { return details }

        // Inner shares: every table dimension crossed with its inner dimension.
        for dimension in UsageReportDetails.breakdownDimensions {
            let inner = UsageReportDetails.innerDimension(for: dimension)
            var byRow: [String: [String: UsageReportTotals]] = [:]
            var innerKeyNil: [String: UsageReportTotals] = [:]
            for billingClass in scopeClasses {
                let result = try store.query(
                    filter(billingClass),
                    grouping: [dimension.ledgerGrouping, inner.ledgerGrouping],
                    limit: maximumRows
                )
                for aggregate in result.aggregates {
                    let rowKey = UsageReportDetails.publishedKey(
                        dimension: dimension, raw: aggregate.groupKey.first ?? nil
                    ) ?? ""
                    let innerKey = UsageReportDetails.publishedKey(
                        dimension: inner, raw: aggregate.groupKey.count > 1 ? aggregate.groupKey[1] : nil
                    )
                    let totals = UsageReportReadModelAssembler.totals(aggregate)
                    if let innerKey {
                        byRow[rowKey, default: [:]][innerKey] =
                            (byRow[rowKey]?[innerKey] ?? .zero).adding(totals)
                    } else {
                        innerKeyNil[rowKey] = (innerKeyNil[rowKey] ?? .zero).adding(totals)
                    }
                }
            }
            var shares: [String: [UsageReportDetails.Share]] = [:]
            for rowKey in Set(byRow.keys).union(innerKeyNil.keys) {
                var list = (byRow[rowKey] ?? [:]).map { UsageReportDetails.Share(key: $0.key, totals: $0.value) }
                if let unattributed = innerKeyNil[rowKey] {
                    list.append(UsageReportDetails.Share(key: nil, totals: unattributed))
                }
                shares[rowKey] = Self.ordered(list)
            }
            details.innerShares[dimension] = shares
        }

        for billingClass in scopeClasses {
            var own = filter(billingClass); own.projectID = UsageProjectAssignments.noProjectPrefix
            for row in try store.query(own, grouping: [.profile], limit: maximumRows).aggregates {
                guard let profile = row.groupKey[0] else { continue }
                details.ownWorkByProfile[profile] = (details.ownWorkByProfile[profile] ?? .zero).adding(UsageReportReadModelAssembler.totals(row))
            }
        }
        for group in groups.keys.sorted() {
            var members: [String: UsageReportTotals] = [:], totalTokens = 0, mixedTokens = 0
            for billingClass in scopeClasses {
                var selected = filter(billingClass); selected.projectID = group
                totalTokens += Int(try store.query(selected, grouping: [], limit: 1).aggregates.first?.counters.totalTokens ?? 0)
                selected.projectMixedOnly = true
                mixedTokens += Int(try store.query(selected, grouping: [], limit: 1).aggregates.first?.counters.totalTokens ?? 0)
                selected.projectMixedOnly = false; selected.projectMemberBreakdown = true
                for row in try store.query(selected, grouping: [.project], limit: maximumRows).aggregates {
                    guard let name = row.groupKey[0] else { continue }
                    members[name] = (members[name] ?? .zero).adding(UsageReportReadModelAssembler.totals(row))
                }
            }
            details.projectMembers[group.lowercased()] = Self.ordered(members.map { .init(key: $0.key, totals: $0.value) })
            details.projectMixedTokenShare[group.lowercased()] = totalTokens > 0 ? Double(mixedTokens) / Double(totalTokens) : 0
        }

        let subagents = try store.subagentHistory(filters: scopeClasses.map(filter), groupLimit: subagentGroupLimit)
        details.subagentsByProfile = subagents.byProfile
        details.subagentHistoryIncompleteProfiles = subagents.incompleteProfiles

        // Parent links are identity pseudonyms on every published surface.
        // Dominant link wins deterministically when historical rows disagree.
        var parentTokens: [String: [String: Int]] = [:]
        for billingClass in scopeClasses {
            let result = try store.query(filter(billingClass), grouping: [.childSession, .parentSession], limit: maximumRows)
            details.sessionCountIsLowerBound = details.sessionCountIsLowerBound || result.truncated
            for aggregate in result.aggregates {
                guard let child = UsageReportDetails.publishedKey(dimension: .childSession, raw: aggregate.groupKey[0]),
                      let parent = UsageReportDetails.publishedKey(dimension: .parentSession, raw: aggregate.groupKey[1]), child != parent else { continue }
                parentTokens[child, default: [:]][parent, default: 0] += Int(aggregate.counters.totalTokens ?? 0)
            }
        }
        details.parentBySession = parentTokens.compactMapValues { candidates in
            candidates.keys.sorted { candidates[$0] == candidates[$1] ? $0 < $1 : candidates[$0]! > candidates[$1]! }.first
        }

        // A session's profile and tool: the one carrying most of its tokens.
        for (target, dimension) in [(\UsageReportDetails.profileBySession, UsageReportDimension.profile),
                                    (\UsageReportDetails.harnessBySession, UsageReportDimension.harness)] {
            var best: [String: (key: String, tokens: Int)] = [:]
            for billingClass in scopeClasses {
                let result = try store.query(
                    filter(billingClass),
                    grouping: [.childSession, dimension.ledgerGrouping],
                    limit: maximumRows
                )
                for aggregate in result.aggregates {
                    guard let session = UsageReportDetails.publishedKey(
                        dimension: .childSession, raw: aggregate.groupKey.first ?? nil
                    ), let value = UsageReportDetails.publishedKey(
                        dimension: dimension, raw: aggregate.groupKey.count > 1 ? aggregate.groupKey[1] : nil
                    ) else { continue }
                    let tokens = Int(aggregate.counters.totalTokens ?? 0)
                    if let current = best[session], current.tokens > tokens
                        || (current.tokens == tokens && current.key <= value) {
                        continue
                    }
                    best[session] = (value, tokens)
                }
            }
            details[keyPath: target] = best.mapValues(\.key)
        }

        // What the unclassified bucket contains.
        if details.classTotals[.unknown] != nil {
            for dimension in [UsageReportDimension.harness, .profile, .model] {
                let result = try store.query(filter(.unknown), grouping: [dimension.ledgerGrouping], limit: maximumRows)
                let list = result.aggregates.map { aggregate in
                    UsageReportDetails.Share(
                        key: UsageReportDetails.publishedKey(dimension: dimension, raw: aggregate.groupKey.first ?? nil),
                        totals: UsageReportReadModelAssembler.totals(aggregate)
                    )
                }
                details.unknownShares[dimension] = Self.ordered(list)
            }
        }
        return details
    }

    static func ordered(_ shares: [UsageReportDetails.Share]) -> [UsageReportDetails.Share] {
        shares.sorted { lhs, rhs in
            if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
            return (lhs.key ?? "\u{10FFFF}") < (rhs.key ?? "\u{10FFFF}")
        }
    }
}
