import Foundation

/// One grouping a read-only query may ask for.
///
/// Deliberately a SMALLER vocabulary than `UsageLedgerGrouping`: the ledger can
/// group by an installation or a profile identifier, and neither of those may
/// ever appear in a bounded answer. `session` is allowed, but only under the
/// `sessionDetail` scope, and its row key is a pair pseudonym rather than the
/// session's own identifier.
public enum ReadOnlyGrouping: String, CaseIterable, Sendable, Equatable {
    case day
    case week
    case machine
    case harness
    case provider
    case model
    case billingClass = "billing_class"
    case quality
    case session

    /// The ledger projection this grouping reads.
    public var ledgerGrouping: UsageLedgerGrouping {
        switch self {
        case .day: return .day
        case .week: return .week
        case .machine: return .machine
        case .harness: return .harness
        case .provider: return .provider
        case .model: return .model
        case .billingClass: return .billingClass
        case .quality: return .quality
        case .session: return .parentSession
        }
    }

    /// A grouping whose values are raw identifiers, and which therefore needs
    /// the narrower scope and a pseudonymizing projection.
    public var exposesRawIdentifiers: Bool { self == .session }

    /// The scope a query naming this grouping additionally requires.
    public var requiredScope: ReadOnlyScope? {
        exposesRawIdentifiers ? .sessionDetail : nil
    }
}

/// One parsed read-only request. Pure data: it holds no path, no socket and no
/// storage handle, so it can be built and asserted on anywhere.
public struct ReadOnlyQueryRequest: Equatable, Sendable {
    public let route: ReadOnlyRoute
    /// The opaque token a detail route was addressed with, when it takes one.
    public let detailToken: String?
    public let grain: UsageLedgerPeriodGrain?
    public let periodFrom: String?
    public let periodTo: String?
    public let measurementSources: [String]
    public let groupings: [ReadOnlyGrouping]
    public let billingClass: BillingClass?
    public let harness: UsageHarness?
    public let provider: String?
    public let model: String?
    public let quality: MeasurementQuality?
    public let pageSize: Int
    public let cursorToken: String?
    /// `/v1/usage/series` only (s127): its bucket grain, which — unlike the
    /// ledger grain `grain` carries — may be `month`.
    public let seriesGrain: UsageSeriesGrain?
    /// `/v1/usage/series` only: the number of whole periods ending with the
    /// current one, instead of an explicit `from`/`to`.
    public let last: Int?

    public init(
        route: ReadOnlyRoute,
        detailToken: String? = nil,
        grain: UsageLedgerPeriodGrain? = nil,
        periodFrom: String? = nil,
        periodTo: String? = nil,
        measurementSources: [String] = [],
        groupings: [ReadOnlyGrouping] = [],
        billingClass: BillingClass? = nil,
        harness: UsageHarness? = nil,
        provider: String? = nil,
        model: String? = nil,
        quality: MeasurementQuality? = nil,
        pageSize: Int = ReadOnlyQueryLimits.maximumPageSize,
        cursorToken: String? = nil,
        seriesGrain: UsageSeriesGrain? = nil,
        last: Int? = nil
    ) {
        self.route = route
        self.detailToken = detailToken
        self.grain = grain
        self.periodFrom = periodFrom
        self.periodTo = periodTo
        self.measurementSources = measurementSources
        self.groupings = groupings
        self.billingClass = billingClass
        self.harness = harness
        self.provider = provider
        self.model = model
        self.quality = quality
        self.pageSize = pageSize
        self.cursorToken = cursorToken
        self.seriesGrain = seriesGrain
        self.last = last
    }

    /// Every scope the request needs, beyond the route's own scope.
    public var additionalScopes: Set<ReadOnlyScope> {
        Set(groupings.compactMap(\.requiredScope))
    }

    /// The deterministic filter document this request stands for. Used for the
    /// cursor binding, the cache key and the response's echoed `filters`.
    ///
    /// Sorted and joined, so two requests that mean the same thing bind the
    /// same cursor even when their query strings ordered the parameters
    /// differently.
    public var canonicalFilter: String {
        var lines: [String] = ["route=\(route.rawValue)"]
        lines.append("grain=\(grain?.rawValue ?? "-")")
        lines.append("from=\(periodFrom ?? "-")")
        lines.append("to=\(periodTo ?? "-")")
        lines.append("sources=\(measurementSources.sorted().joined(separator: ","))")
        lines.append("groupings=\(groupings.map(\.rawValue).sorted().joined(separator: ","))")
        lines.append("billing=\(billingClass?.rawValue ?? "-")")
        lines.append("harness=\(harness?.rawValue ?? "-")")
        lines.append("provider=\(provider ?? "-")")
        lines.append("model=\(model ?? "-")")
        lines.append("quality=\(quality?.rawValue ?? "-")")
        lines.append("pageSize=\(pageSize)")
        // Appended only for the series route, so every other route's canonical
        // filter — and the cursors and cache keys bound to it — is unchanged.
        if route == .usageSeries {
            lines.append("seriesGrain=\(seriesGrain?.rawValue ?? "-")")
            lines.append("last=\(last.map(String.init) ?? "-")")
        }
        return lines.joined(separator: "\n")
    }

    public var canonicalFilterDigest: String {
        ReadOnlyDigest.base64URLSHA256(Data(canonicalFilter.utf8))
    }
}

// MARK: - Parsing

/// Parses a request target into a `ReadOnlyQueryRequest`, or refuses with a
/// bounded token.
///
/// The parser is the ONLY place a caller's text becomes structure, and it
/// validates every value against the plan's bounds before a service sees it:
/// unknown parameters, unknown enumerations, over-long identifiers, too many
/// groupings, too many sources, an unbounded page and a missing mandatory
/// filter all refuse here.
public enum ReadOnlyQueryRequestParser {

    public static let mandatoryIdentifierCharactersMaximum = ReadOnlyQueryLimits.maximumIdentifierCharacters

    /// Vocabulary is supplied by the serving ledger, not inferred from a
    /// period's rows. A mixed list fails as a whole rather than dropping typos.
    public static func validateSources(_ sources: [String], validSources: [String]) throws {
        guard sources.allSatisfy(validSources.contains) else {
            throw ReadOnlyQueryError(kind: .invalid, code: "unknown_source", validSources: validSources)
        }
    }

    /// Parses a local `/v1/*` target. The query string is expected to be
    /// already percent-decoded into pairs by the listener's framing step.
    public static func local(path: String, parameters: [(String, String)]) throws -> ReadOnlyQueryRequest {
        guard let resolved = ReadOnlyRoute.resolve(localPath: path) else {
            throw ReadOnlyQueryError(unsupported: "unknown_target")
        }
        return try build(route: resolved.route, detailToken: resolved.detailToken, parameters: parameters)
    }

    /// Splits a raw target into its path and its ordered parameter pairs,
    /// percent-decoding both halves and refusing anything malformed. A target
    /// with a fragment, a repeated key for a single-valued parameter, or a
    /// brace is refused rather than interpreted.
    public static func split(target: String) throws -> (path: String, parameters: [(String, String)]) {
        guard !target.isEmpty, !target.contains("#"), !target.contains("{"), !target.contains("}") else {
            throw ReadOnlyQueryError(invalid: "malformed_target")
        }
        let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let rawPath = String(parts[0])
        guard rawPath.hasPrefix("/"), rawPath.utf8.count <= mandatoryIdentifierCharactersMaximum else {
            throw ReadOnlyQueryError(invalid: "malformed_target")
        }
        let decodedPath = rawPath.removingPercentEncoding
        guard let path = decodedPath, !path.contains("%"), !path.contains("?") else {
            throw ReadOnlyQueryError(invalid: "malformed_target")
        }
        var parameters: [(String, String)] = []
        if parts.count == 2 {
            let query = String(parts[1])
            // Bounded by the TARGET bound, not by one identifier: the plan
            // allows 64 sources of 200 characters each, which is a legal
            // ~13 KiB target and is inside the 16 KiB header block the listener
            // reads. The per-value bound above is what keeps one value short.
            guard query.utf8.count <= ReadOnlyQueryLimits.maximumTargetBytes else {
                throw ReadOnlyQueryError(invalid: "query_over_bound")
            }
            if !query.isEmpty {
                for pair in query.split(separator: "&", omittingEmptySubsequences: false) {
                    let halves = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    guard let rawName = halves.first.map(String.init), !rawName.isEmpty else {
                        throw ReadOnlyQueryError(invalid: "malformed_parameter")
                    }
                    guard let name = rawName.removingPercentEncoding, isParameterName(name) else {
                        throw ReadOnlyQueryError(invalid: "malformed_parameter")
                    }
                    let rawValue = halves.count == 2 ? String(halves[1]) : ""
                    guard let value = rawValue.removingPercentEncoding else {
                        throw ReadOnlyQueryError(invalid: "malformed_parameter")
                    }
                    parameters.append((name, value))
                }
            }
        }
        return (path, parameters)
    }

    /// Parameter names are a closed vocabulary of short lowercase tokens.
    static func isParameterName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 32 else { return false }
        return name.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "-" || $0 == "." }
    }

    // MARK: The one builder

    static func build(
        route: ReadOnlyRoute,
        detailToken: String?,
        parameters: [(String, String)]
    ) throws -> ReadOnlyQueryRequest {
        var grain: UsageLedgerPeriodGrain?
        var from: String?
        var to: String?
        var sources: [String] = []
        var groupings: [ReadOnlyGrouping] = []
        var billing: BillingClass?
        var harness: UsageHarness?
        var provider: String?
        var model: String?
        var quality: MeasurementQuality?
        var pageSize = ReadOnlyQueryLimits.maximumPageSize
        var cursor: String?
        var sawPageSize = false
        var sawGrain = false
        var seriesGrain: UsageSeriesGrain?
        var last: Int?

        func single(_ name: String, _ seen: inout Bool) throws {
            guard !seen else { throw ReadOnlyQueryError(invalid: "duplicate_parameter_\(name)") }
            seen = true
        }

        for (name, rawValue) in parameters {
            let value = rawValue.trimmingCharacters(in: .whitespaces)
            guard value.utf8.count <= mandatoryIdentifierCharactersMaximum else {
                throw ReadOnlyQueryError(invalid: "value_over_identifier_bound_\(name)")
            }
            switch name {
            case "grain":
                try single("grain", &sawGrain)
                if route == .usageSeries {
                    guard let parsed = UsageSeriesGrain(rawValue: value) else {
                        throw ReadOnlyQueryError(unsupported: "unknown_grain")
                    }
                    seriesGrain = parsed
                    continue
                }
                guard let parsed = UsageLedgerPeriodGrain(rawValue: value) else {
                    throw ReadOnlyQueryError(unsupported: "unknown_grain")
                }
                grain = parsed
            case "last":
                // Only the series route takes a relative period; anywhere else
                // it is an unknown parameter, exactly as before it existed.
                guard route == .usageSeries else { throw ReadOnlyQueryError(unsupported: "unknown_parameter_last") }
                guard last == nil else { throw ReadOnlyQueryError(invalid: "duplicate_parameter_last") }
                guard let parsed = Int(value), parsed >= 1 else { throw ReadOnlyQueryError(invalid: "malformed_last") }
                last = parsed
            case "from":
                guard from == nil else { throw ReadOnlyQueryError(invalid: "duplicate_parameter_from") }
                guard isBoundedIdentifier(value) else { throw ReadOnlyQueryError(invalid: "malformed_from") }
                from = value
            case "to":
                guard to == nil else { throw ReadOnlyQueryError(invalid: "duplicate_parameter_to") }
                guard isBoundedIdentifier(value) else { throw ReadOnlyQueryError(invalid: "malformed_to") }
                to = value
            case "source":
                guard isBoundedIdentifier(value) else { throw ReadOnlyQueryError(invalid: "malformed_source") }
                guard !sources.contains(value) else { throw ReadOnlyQueryError(invalid: "duplicate_source") }
                sources.append(value)
            case "group":
                guard let parsed = ReadOnlyGrouping(rawValue: value) else {
                    throw ReadOnlyQueryError(unsupported: "unknown_grouping")
                }
                guard !groupings.contains(parsed) else { throw ReadOnlyQueryError(invalid: "duplicate_grouping") }
                groupings.append(parsed)
            case "billing":
                guard billing == nil else { throw ReadOnlyQueryError(invalid: "duplicate_parameter_billing") }
                guard let parsed = BillingClass(rawValue: value) else {
                    throw ReadOnlyQueryError(unsupported: "unknown_billing_class")
                }
                billing = parsed
            case "harness":
                guard harness == nil else { throw ReadOnlyQueryError(invalid: "duplicate_parameter_harness") }
                guard let parsed = UsageHarness(rawValue: value) else {
                    throw ReadOnlyQueryError(unsupported: "unknown_harness")
                }
                harness = parsed
            case "provider":
                guard provider == nil else { throw ReadOnlyQueryError(invalid: "duplicate_parameter_provider") }
                guard isBoundedIdentifier(value) else { throw ReadOnlyQueryError(invalid: "malformed_provider") }
                provider = value
            case "model":
                guard model == nil else { throw ReadOnlyQueryError(invalid: "duplicate_parameter_model") }
                guard isBoundedIdentifier(value) else { throw ReadOnlyQueryError(invalid: "malformed_model") }
                model = value
            case "quality":
                guard quality == nil else { throw ReadOnlyQueryError(invalid: "duplicate_parameter_quality") }
                guard let parsed = MeasurementQuality(rawValue: value) else {
                    throw ReadOnlyQueryError(unsupported: "unknown_quality")
                }
                quality = parsed
            case "page-size":
                try single("page-size", &sawPageSize)
                guard let parsed = Int(value), parsed >= 1 else {
                    throw ReadOnlyQueryError(invalid: "malformed_page_size")
                }
                guard parsed <= ReadOnlyQueryLimits.maximumPageSize else {
                    throw ReadOnlyQueryError(invalid: "page_size_over_bound")
                }
                pageSize = parsed
            case "cursor":
                guard cursor == nil else { throw ReadOnlyQueryError(invalid: "duplicate_parameter_cursor") }
                guard isCursorShaped(value) else { throw ReadOnlyQueryError(invalid: "malformed_cursor") }
                cursor = value
            default:
                throw ReadOnlyQueryError(unsupported: "unknown_parameter_\(name)")
            }
        }

        let request = ReadOnlyQueryRequest(
            route: route,
            detailToken: detailToken,
            grain: grain,
            periodFrom: from,
            periodTo: to,
            measurementSources: sources,
            groupings: groupings,
            billingClass: billing,
            harness: harness,
            provider: provider,
            model: model,
            quality: quality,
            pageSize: pageSize,
            cursorToken: cursor,
            seriesGrain: seriesGrain,
            last: last
        )
        try validate(request)
        return request
    }

    static func validate(_ request: ReadOnlyQueryRequest) throws {
        guard request.groupings.count <= ReadOnlyQueryLimits.maximumGroupings else {
            throw ReadOnlyQueryError(invalid: "too_many_groupings")
        }
        guard request.measurementSources.count <= ReadOnlyQueryLimits.maximumSources else {
            throw ReadOnlyQueryError(invalid: "too_many_sources")
        }
        if request.route != .usageSeries {
            guard request.seriesGrain == nil, request.last == nil else {
                throw ReadOnlyQueryError(unsupported: "filters_not_served_on_\(request.route.token)")
            }
        }
        switch request.route {
        case .usageSeries:
            try validateSeries(request)
        case .status, .capacity, .reports, .reportDetail, .pricing:
            // These routes take no period and no source; naming one is a
            // request this surface does not serve, not a silently ignored hint.
            guard request.grain == nil, request.periodFrom == nil, request.periodTo == nil,
                  request.measurementSources.isEmpty, request.groupings.isEmpty else {
                throw ReadOnlyQueryError(unsupported: "filters_not_served_on_\(request.route.token)")
            }
            // The price-list document takes no parameter at all: it is one small
            // unpaged answer, so a filter, a page size or a cursor is refused the
            // same way a period is rather than silently ignored.
            if request.route == .pricing {
                guard request.billingClass == nil, request.harness == nil, request.provider == nil,
                      request.model == nil, request.quality == nil, request.cursorToken == nil,
                      request.pageSize == ReadOnlyQueryLimits.maximumPageSize else {
                    throw ReadOnlyQueryError(unsupported: "filters_not_served_on_\(request.route.token)")
                }
            }
        case .usage:
            guard let grain = request.grain, let from = request.periodFrom, let to = request.periodTo else {
                throw ReadOnlyQueryError(invalid: "period_grain_and_source_are_mandatory")
            }
            guard !request.measurementSources.isEmpty else {
                throw ReadOnlyQueryError(invalid: "period_grain_and_source_are_mandatory")
            }
            try validatePeriod(grain: grain, from: from, to: to)
            for grouping in request.groupings where grouping.ledgerGrouping.requiredGrain != nil {
                guard grouping.ledgerGrouping.requiredGrain == grain else {
                    throw ReadOnlyQueryError(invalid: "grouping_grain_mismatch")
                }
            }
        }
        if request.route == .reportDetail {
            guard let token = request.detailToken, isCursorShaped(token) else {
                throw ReadOnlyQueryError(invalid: "malformed_report_token")
            }
        } else if request.detailToken != nil {
            throw ReadOnlyQueryError(invalid: "detail_token_not_served")
        }
    }

    /// `/v1/usage/series` (s127): one optional grouping from the five label
    /// dimensions, optional `harness` / `billing` filters, and a period given
    /// either as `from`+`to` or as `last`. It is one bounded, unpaged document,
    /// so a page size, a cursor, a ledger grain or a provider/model/quality
    /// filter is refused rather than silently ignored.
    static func validateSeries(_ request: ReadOnlyQueryRequest) throws {
        guard request.grain == nil, request.provider == nil, request.model == nil, request.quality == nil,
              request.cursorToken == nil, request.pageSize == ReadOnlyQueryLimits.maximumPageSize else {
            throw ReadOnlyQueryError(unsupported: "filters_not_served_on_\(request.route.token)")
        }
        guard request.groupings.count <= 1 else { throw ReadOnlyQueryError(invalid: "too_many_groupings") }
        if let grouping = request.groupings.first, UsageHistoryDimension(grouping: grouping) == nil {
            throw ReadOnlyQueryError(unsupported: "series_grouping_not_served")
        }
        let grain = request.seriesGrain ?? UsageSeriesWindow.defaultGrain
        if request.periodFrom != nil || request.periodTo != nil {
            guard let from = request.periodFrom, let to = request.periodTo else {
                throw ReadOnlyQueryError(invalid: "period_needs_from_and_to")
            }
            guard request.last == nil else { throw ReadOnlyQueryError(invalid: "period_and_last_are_exclusive") }
            guard UsageSeriesWindow.isLegalKey(from, grain: grain), UsageSeriesWindow.isLegalKey(to, grain: grain) else {
                throw ReadOnlyQueryError(invalid: "malformed_period_key")
            }
            // An explicit range never depends on the clock, so resolving it
            // against a fixed instant checks order and span only.
            _ = try UsageSeriesWindow.resolve(grain: grain, from: from, to: to, last: nil,
                                              now: Date(timeIntervalSince1970: 0))
        }
        if let last = request.last, last > grain.maximumLast {
            throw ReadOnlyQueryError(invalid: "last_over_bound")
        }
    }

    static func validatePeriod(grain: UsageLedgerPeriodGrain, from: String, to: String) throws {
        let valid: Bool
        switch grain {
        case .day: valid = AccountingCalendar.isValidDayKey(from) && AccountingCalendar.isValidDayKey(to)
        case .week: valid = AccountingCalendar.isValidWeekKey(from) && AccountingCalendar.isValidWeekKey(to)
        }
        guard valid else { throw ReadOnlyQueryError(invalid: "malformed_period_key") }
        switch grain {
        case .day:
            guard let span = AccountingCalendar.dayKeyDistance(from: from, to: to) else {
                throw ReadOnlyQueryError(invalid: "period_keys_out_of_order")
            }
            guard span <= ReadOnlyQueryLimits.maximumRangeDays else {
                throw ReadOnlyQueryError(invalid: "period_range_over_bound")
            }
        case .week:
            // The span is measured in ACCOUNTING day keys, not in raw seconds:
            // a week that contains a DST transition is still seven days, and
            // dividing an interval by 86 400 would disagree with the calendar
            // the period keys come from.
            guard let start = AccountingCalendar.mondayStart(forWeekKey: from),
                  let end = AccountingCalendar.mondayStart(forWeekKey: to) else {
                throw ReadOnlyQueryError(invalid: "malformed_period_key")
            }
            guard let span = AccountingCalendar.dayKeyDistance(
                from: AccountingCalendar.dayKey(for: start),
                to: AccountingCalendar.dayKey(for: end)
            ) else {
                throw ReadOnlyQueryError(invalid: "period_keys_out_of_order")
            }
            guard span <= ReadOnlyQueryLimits.maximumRangeDays else {
                throw ReadOnlyQueryError(invalid: "period_range_over_bound")
            }
        }
    }

    /// A bounded identifier: non-empty, at most 200 characters, and free of the
    /// shapes that could carry a path, a credential or a raw correlator.
    public static func isBoundedIdentifier(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= mandatoryIdentifierCharactersMaximum else { return false }
        for fragment in ReadOnlyPrivacyRules.forbiddenValueFragments where text.contains(fragment) { return false }
        guard !text.contains("/"), !text.contains("\\"), !text.contains("..") else { return false }
        return true
    }

    /// An opaque token's shape: base64url, unpadded. It is never decoded here —
    /// its integrity is proven by the cursor seal, not by its shape.
    public static func isCursorShaped(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= 512 else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        return text.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}
