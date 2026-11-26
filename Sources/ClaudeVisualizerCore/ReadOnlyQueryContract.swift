import Foundation

/// The read-only usage queries' frozen vocabulary (Plan 12).
///
/// `visualizer usage`, `series`, `pricing` and `reports` ask the app's
/// `ReadOnlyQueryService` these bounded, versioned questions over the control
/// socket. The loopback HTTP API that first served them is retired (#192); the
/// documents, the scope tokens, the route table (the questions' internal
/// names), every bound and the error taxonomy are unchanged.
public enum ReadOnlyAPI {

    /// Version of the query documents.
    public static let version = "v1"

    /// Every instant, period key and cursor expiry is stated in the accounting
    /// zone, never in the host's local zone.
    public static var accountingZoneIdentifier: String { AccountingCalendar.identifier }

    /// The answer's media type, kept in each document's response.
    public static let contentType = "application/v1-readonly+json"
    /// Errors share one media type, so a client never guesses from the code.
    public static let errorContentType = "application/v1-error+json"
}

// MARK: - Limits

/// Every bound the plan states, in one place, so a listener and a CLI cannot
/// disagree about what "bounded" means.
public enum ReadOnlyQueryLimits {

    /// Rows or groups returned by one query.
    public static let maximumRows = 5_000
    /// Total groups the service will consider before it truncates a page.
    public static let maximumGroups = 5_000
    /// Grouping dimensions in one query.
    public static let maximumGroupings = UsageLedgerQueryLimits.maximumGroupings
    /// Measurement sources named by one query.
    public static let maximumSources = UsageLedgerQueryLimits.maximumMeasurementSources
    /// Characters in any identifier, filter value or reason token.
    public static let maximumIdentifierCharacters = 200
    /// Inclusive span of a period filter, in days.
    public static let maximumRangeDays = UsageLedgerQueryLimits.maximumDayRange
    /// Rows in one page. Smaller than the row bound on purpose: paging is the
    /// only way a caller walks a large result.
    public static let maximumPageSize = 500
    /// Price-list health flags in one `/v1/pricing` answer. More than this is
    /// truncated and labelled `partial`, never silently dropped.
    public static let maximumPricingFlags = 200
    /// Serialized response body.
    public static let maximumResponseBytes = 4 * 1024 * 1024
    /// One request's header block.
    public static let maximumRequestHeaderBytes = 16 * 1024
    /// Concurrent connections this listener answers.
    public static let maximumConcurrentConnections = 16
    /// Requests per minute, per client key.
    public static let maximumRequestsPerMinutePerClient = 60
    /// The window the rate above is measured over.
    public static let requestWindowSeconds = 60
    /// Wall-clock budget for one request, after which the deadline is stated
    /// rather than an unbounded wait.
    public static let deadlineSeconds: TimeInterval = 5
    /// A pagination cursor is valid for at most this long.
    public static let cursorLifetimeSeconds: TimeInterval = 600
    /// In-memory response cache: entries, bytes, and age.
    public static let cacheEntriesMaximum = 128
    public static let cacheBytesMaximum = 32 * 1024 * 1024
    public static let cacheLifetimeSeconds: TimeInterval = 60
    /// One sealed report's serialized document.
    public static let reportBytesMaximum = 4 * 1024 * 1024
    /// Entries in one report-metadata page.
    public static let reportPageMaximum = 500
    /// One request target, its query string included. The target rides inside
    /// the header block above, so no legal target can push the header block
    /// over its own bound — and the per-value bound below, not this one, is
    /// what makes a long list of sources impossible.
    public static let maximumTargetBytes = 16 * 1024
}

// MARK: - Scopes

/// The three scopes this surface knows. Deliberately its own vocabulary rather
/// than a reuse of Plan 9's two-token set: `queryRollup` is the read-only
/// surface's name for Plan 9's `rollup`, and `reportRead` has no Plan 9
public enum ReadOnlyScope: String, CaseIterable, Sendable, Equatable, Codable {
    /// Bounded rollup answers. Always required.
    case queryRollup
    /// Per-session groupings on top of a rollup. Never implied by `queryRollup`.
    case sessionDetail
    /// Reading the sealed report archive.
    case reportRead

    /// Default grant for a fresh installation: rollup only.
    public static func ownerDefaults() -> Set<ReadOnlyScope> { [.queryRollup] }

    /// What a loopback caller holds. Same user, same machine, same session —
    /// the loopback boundary IS the authentication, exactly as it is for the
    /// app's other local surfaces.
    public static func loopbackGrant() -> Set<ReadOnlyScope> { Set(allCases) }

    public static func tokens(_ scopes: Set<ReadOnlyScope>) -> [String] {
        scopes.map(\.rawValue).sorted()
    }

    /// Stable digest of a granted set, so a cursor and a cache entry bind the
    /// scope they were produced under.
    public static func digest(_ scopes: Set<ReadOnlyScope>) -> String {
        ReadOnlyDigest.base64URLSHA256(Data(tokens(scopes).joined(separator: "\n").utf8))
    }
}

// MARK: - Routes

/// The eight bounded answers, on both lanes.
public enum ReadOnlyRoute: String, CaseIterable, Sendable, Equatable {
    /// Metadata only: schema, availability, coverage summary, limits.
    case status = "/v1/status"
    /// Bounded usage rollup, optionally session-grouped.
    case usage = "/v1/usage"
    /// Provider capacity states only — never execution usage.
    case capacity = "/v1/capacity"
    /// Sealed report metadata page.
    case reports = "/v1/reports"
    /// One sealed report, addressed by an opaque token.
    case reportDetail = "/v1/reports/"
    /// Price-list health flags (s125): models in use without a verified price,
    /// and models.dev catalogue drift. Its own small document, never folded into
    /// `/v1/status`, and `unavailable` until the app opts in by publishing one.
    case pricing = "/v1/pricing"
    /// Usage over time (s127): day / week / month buckets over a bounded range,
    /// optionally grouped by one dimension, read from the ledger's day facts
    /// (plus week-only facts, labelled) through `UsageSeriesQuery`.
    case usageSeries = "/v1/usage/series"

    /// The scope this route demands. `sessionDetail` is demanded *additionally*
    /// when a query asks for a session grouping — see `requiredScopes(for:)`.
    public var scope: ReadOnlyScope {
        switch self {
        case .status, .usage, .capacity, .pricing, .usageSeries: return .queryRollup
        case .reports, .reportDetail: return .reportRead
        }
    }

    /// The route's path without its leading slash.
    ///
    /// Deliberately never an ABSOLUTE path: a leading `/` is the shape the
    /// redaction pass refuses. It is not itself a safe token, though —
    /// `ReadOnlySafeTokens.isSafe` admits no `/` anywhere — so an error code
    /// that names a route this way is sanitized to its kind's own token
    /// (`unsupported_request`) rather than served. That is the intended,
    /// observable behaviour, and the frozen contract test asserts both halves:
    /// the token's spelling, and the collapse of a code that uses it.
    public var token: String {
        rawValue.hasPrefix("/") ? String(rawValue.dropFirst()) : rawValue
    }

    /// Only a Hub can state approved-node coverage.

    /// True when the route addresses one item by an opaque path segment.
    public var addressesDetail: Bool { self == .reportDetail }

    /// Resolves a local `/v1/*` request path (query string already stripped) to
    /// a route plus the opaque detail token, when the route takes one.
    ///
    /// Exact match first, then the single templated detail prefix. Anything else
    /// is unknown and is refused rather than guessed at.
    public static func resolve(localPath path: String) -> (route: ReadOnlyRoute, detailToken: String?)? {
        if let exact = ReadOnlyRoute(rawValue: path), !exact.addressesDetail {
            return (exact, nil)
        }
        guard path.hasPrefix(ReadOnlyRoute.reportDetail.rawValue) else { return nil }
        let token = String(path.dropFirst(ReadOnlyRoute.reportDetail.rawValue.count))
        guard !token.isEmpty, !token.contains("/") else { return nil }
        return (.reportDetail, token)
    }

}

// MARK: - Errors

/// The distinct error kinds. Each has one stable token and one status; a caller
/// can branch on the kind without parsing prose.
public enum ReadOnlyQueryErrorKind: String, CaseIterable, Sendable, Equatable {
    /// The query was valid and bounded, and matched nothing. Never a zero.
    case empty
    /// Well formed, but this instance does not serve it.
    case unsupported
    /// The cursor expired, or the revision moved under it.
    case stale
    /// Coverage is incomplete. The answer is served and labelled.
    case partial
    /// The caller's scope or role does not reach this route.
    case forbidden
    /// Malformed, or outside a bound.
    case invalid
    /// The backing storage or service is absent.
    case unavailable
    /// The client spent its request budget for the current window.
    case rateLimited = "rate_limited"
    /// Anything else, stated as one generic token.
    case internalError = "internal"

    public var httpStatus: Int {
        switch self {
        case .empty, .partial: return 200
        case .invalid, .unsupported: return 400
        case .forbidden: return 403
        case .stale: return 409
        case .rateLimited: return 429
        case .unavailable: return 503
        case .internalError: return 500
        }
    }

    /// The status a response carries when this kind is present.
    public var isSuccess: Bool {
        switch self {
        case .empty, .partial: return true
        case .invalid, .forbidden, .stale, .unavailable, .rateLimited,
             .internalError, .unsupported:
            return false
        }
    }
}

/// A refusal as a value: a kind and a bounded token. It never carries a SQL
/// string, a filesystem path, a host, a raw identifier or a stack trace.
public struct ReadOnlyQueryError: Error, Equatable, Sendable {
    public let kind: ReadOnlyQueryErrorKind
    /// A short, boring token from a closed vocabulary (or a sanitized one).
    public let code: String
    /// Optional bounded detail. Sanitized on construction.
    public let detail: String?
    /// Only a bounded source vocabulary, never the caller's rejected value.
    public let validSources: [String]?

    public init(kind: ReadOnlyQueryErrorKind, code: String, detail: String? = nil, validSources: [String]? = nil) {
        self.kind = kind
        self.code = ReadOnlySafeTokens.sanitize(code, fallback: ReadOnlySafeTokens.fallback(for: kind))
        self.detail = detail.map { ReadOnlySafeTokens.sanitize($0, fallback: "detail") }
        self.validSources = validSources.map {
            Array(Set($0.filter(ReadOnlySafeTokens.isSafe)).sorted().prefix(ReadOnlyQueryLimits.maximumSources))
        }
    }

    public var httpStatus: Int { kind.httpStatus }

    public init(invalid code: String, detail: String? = nil) {
        self.init(kind: .invalid, code: code, detail: detail)
    }

    public init(unavailable code: String) {
        self.init(kind: .unavailable, code: code)
    }

    public init(forbidden code: String) {
        self.init(kind: .forbidden, code: code)
    }

    public init(unsupported code: String) {
        self.init(kind: .unsupported, code: code)
    }

    public init(stale code: String) {
        self.init(kind: .stale, code: code)
    }
}

/// The sanitizer behind every safe code and detail token.
///
/// The rule is a closed vocabulary: a token survives only when it looks like a
/// token. Anything path-shaped, SQL-shaped, host-shaped, credential-shaped,
/// digest-shaped, identifier-shaped or over-long collapses to a fallback. That
/// is what keeps a refusal from becoming a disclosure.
public enum ReadOnlySafeTokens {

    public static let codeCharactersMaximum = 64

    public static func sanitize(_ text: String, fallback: String) -> String {
        guard isSafe(text) else { return fallback }
        return text
    }

    public static func isSafe(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= codeCharactersMaximum else { return false }
        for fragment in ReadOnlyPrivacyRules.forbiddenValueFragments where text.contains(fragment) {
            return false
        }
        // A path, a SQL fragment or a shell metacharacter never appears in a
        // token. Only lowercase letters, digits and the three separators do.
        for character in text where !(character.isLowercase || character.isNumber
            || character == "_" || character == "-" || character == ".") {
            return false
        }
        guard !text.contains("..") else { return false }
        // Digest-shaped and identifier-shaped values are raw correlators.
        if text.count >= 32, text.allSatisfy({ $0.isHexDigit }) { return false }
        if ReadOnlyPrivacyRules.isUuidShaped(text) { return false }
        if ReadOnlyBase64URL.isCanonical(text, expectedBytes: 32) { return false }
        return true
    }

    /// The forced fallback for a kind with no better token.
    public static func fallback(for kind: ReadOnlyQueryErrorKind) -> String {
        switch kind {
        case .empty: return "empty"
        case .unsupported: return "unsupported_request"
        case .stale: return "stale_cursor"
        case .partial: return "partial_coverage"
        case .forbidden: return "forbidden"
        case .invalid: return "invalid_request"
        case .unavailable: return "unavailable"
        case .rateLimited: return "rate_limited"
        case .internalError: return "internal_error"
        }
    }
}

// MARK: - Request context

/// Who is asking, and what they may see. Produced by the listener's admission
/// step; the service reads it and holds no policy of its own about it.
public struct ReadOnlyQueryCaller: Equatable, Sendable {
    /// `loopback` or a pair pseudonym. Never a node id, never a host.
    public let clientKey: String
    public let isLoopback: Bool
    /// Whether the local installation currently holds the Hub role.
    public let scopes: Set<ReadOnlyScope>

    public init(
        clientKey: String,
        isLoopback: Bool,
        scopes: Set<ReadOnlyScope>
    ) {
        self.clientKey = ReadOnlySafeTokens.sanitize(clientKey, fallback: "client")
        self.isLoopback = isLoopback
        self.scopes = scopes
    }

    /// The loopback caller: the app's own user, holding every scope.
    public static func loopback() -> ReadOnlyQueryCaller {
        ReadOnlyQueryCaller(
            clientKey: "loopback",
            isLoopback: true,
            scopes: ReadOnlyScope.loopbackGrant()
        )
    }

    public func may(_ scope: ReadOnlyScope) -> Bool { scopes.contains(scope) }
}
