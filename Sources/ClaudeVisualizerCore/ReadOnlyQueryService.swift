import Foundation

/// One provider's capacity state.
///
/// Capacity answers carry provider, window, freshness, an observation instant
/// and — only where the protocol already allows it — the account correlator's
/// *status*. They never carry usage counters, so a capacity read can never be
/// mistaken for an execution-usage read.
public struct ReadOnlyCapacityState: Equatable, Sendable {
    public let provider: String
    public let window: String
    public let freshness: String
    public let observedAtMs: Int64?
    /// Exactly twenty lowercase hex characters, or nil. It is a correlator, not
    /// an identity, and any other shape is dropped rather than carried.
    public let accountCorrelator: String?
    public let accountCorrelatorStatus: String?
    public let expired: Bool
    public let usedPercent: Int?
    public let resetsAt: String?
    public let source: String?
    public let failureCode: String?

    public init(
        provider: String,
        window: String,
        freshness: String,
        observedAtMs: Int64?,
        accountCorrelator: String? = nil,
        accountCorrelatorStatus: String? = nil,
        expired: Bool = false,
        usedPercent: Int? = nil,
        resetsAt: String? = nil,
        source: String? = nil,
        failureCode: String? = nil
    ) {
        self.provider = provider
        self.window = window
        self.freshness = freshness
        self.observedAtMs = observedAtMs
        self.accountCorrelator = accountCorrelator.flatMap {
            ReadOnlyQueryPrivacy.isExactlyTwentyLowercaseHex($0) ? $0 : nil
        }
        self.accountCorrelatorStatus = accountCorrelatorStatus
        self.expired = expired
        self.usedPercent = usedPercent.flatMap { (0...100).contains($0) && !expired ? $0 : nil }
        self.resetsAt = resetsAt
        self.source = source.flatMap { ["Hermes Codex account API", "Codex CLI rollout"].contains($0) ? $0 : nil }
        self.failureCode = failureCode.flatMap { HermesCodexQuotaFailure(rawValue: $0)?.rawValue }
    }
}

/// Sanitized projection of the app's in-memory dashboard export.
public struct ReadOnlyLiveSnapshot {
    public let observedAt: String
    public let sessions: [[String: Any]]
    public let counts: [String: Int]
    public let sessionsTruncated: Bool
    public let capacity: [ReadOnlyCapacityState]
    public let balances: [[String: Any]]

    public init?(export data: Data, displayedRateLimits: [ReadOnlyCapacityState]? = nil) {
        guard let source = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let observedAt = source["generatedAt"] as? String else { return nil }
        self.observedAt = observedAt
        let rawSessions = (source["sessions"] as? [[String: Any]] ?? []).filter {
            ($0["status"] as? String) != "dead"
        }
        self.sessionsTruncated = rawSessions.count > 64
        self.sessions = Array(rawSessions.prefix(64)).compactMap { row in
            guard let provider = row["provider"] as? String,
                  let state = row["status"] as? String,
                  ["working", "available"].contains(state),
                  ReadOnlyQueryPrivacy.valueRule(provider, key: "provider", exemptIdentifiers: false) == nil else { return nil }
            let children = (row["children"] as? [[String: Any]] ?? []).filter { $0["status"] as? String == "working" }.count
            let operation = row["operationalState"] as? String ?? ExternalStateRules.operationalState(rosterStatus: state, activeChildAgentCount: children)
            var safe: [String: Any] = ["provider": provider, "state": state,
                "operationalState": ["working", "agentsWorking", "free", "unknown"].contains(operation) ? operation : "unknown",
                "availabilityLabel": ExternalStateRules.availabilityLabel(status: state, operationalState: operation, activeAgents: children)]
            if let source = row["contextCapacitySource"] as? String, ContextCapacitySource(rawValue: source) != nil {
                safe["contextCapacitySource"] = source
            }
            if let fraction = row["contextFraction"] as? Double, fraction.isFinite, (0...1).contains(fraction) {
                safe["contextPercent"] = Int((fraction * 100).rounded())
            }
            return safe
        }
        let rawCounts = source["counts"] as? [String: Int] ?? [:]
        var liveCounts = Dictionary(uniqueKeysWithValues: ["active", "available"].compactMap { key in
            rawCounts[key].map { (key, max(0, $0)) }
        })
        if let active = liveCounts["active"], let available = liveCounts["available"] {
            liveCounts["total"] = active + available
        }
        self.counts = liveCounts
        let rateLimits = source["rateLimits"] as? [String: [String: Any]] ?? [:]
        let dateParser = ISO8601DateFormatter()
        func epochMs(_ value: Any?) -> Int64? {
            guard let value = value as? String, let date = dateParser.date(from: value) else { return nil }
            return Int64(date.timeIntervalSince1970 * 1000)
        }
        var mapped: [ReadOnlyCapacityState] = []
        for (provider, windows) in rateLimits where ["claude", "codex"].contains(provider) {
            for (key, name) in [("fiveHour", "five_hour"), ("weekly", "weekly"), ("fableWeekly", "fable_weekly")] {
                guard let window = windows[key] as? [String: Any] else { continue }
                let stale = window["isStale"] as? Bool ?? true
                mapped.append(ReadOnlyCapacityState(
                    provider: provider, window: name, freshness: stale ? "stale" : "fresh",
                    observedAtMs: epochMs(window["observedAt"]), expired: stale,
                    usedPercent: stale ? nil : window["usagePercent"] as? Int,
                    resetsAt: window["resetsAt"] as? String,
                    source: windows["weeklySource"] as? String,
                    failureCode: windows["failureCode"] as? String
                ))
            }
        }
        let extra = source["capacity"] as? [String: [String: Any]] ?? [:]
        if let windows = rateLimits["codex"], windows["weekly"] == nil, windows["fiveHour"] == nil,
           let code = windows["failureCode"] as? String, HermesCodexQuotaFailure(rawValue: code) != nil {
            mapped.append(ReadOnlyCapacityState(provider: "codex", window: "account", freshness: "unavailable",
                observedAtMs: epochMs(windows["weeklyFetchedAt"]), expired: true,
                source: windows["weeklySource"] as? String, failureCode: code))
        }
        for (provider, observation) in extra where ["glm", "kimi"].contains(provider) {
            for window in (observation["windows"] as? [[String: Any]] ?? []).prefix(8) {
                guard let name = window["limitID"] as? String,
                      ReadOnlyQueryPrivacy.valueRule(name, key: "window", exemptIdentifiers: false) == nil else { continue }
                let renders = window["rendersPercent"] as? Bool ?? false
                mapped.append(ReadOnlyCapacityState(
                    provider: provider, window: name, freshness: renders ? "fresh" : "unavailable",
                    observedAtMs: epochMs(window["observedAt"] ?? observation["observedAt"]), expired: !renders,
                    usedPercent: renders ? window["usedPercent"] as? Int : nil,
                    resetsAt: window["resetsAt"] as? String
                ))
            }
        }
        if let displayedRateLimits {
            mapped.removeAll { $0.provider == "claude" || $0.provider == "codex" }
            mapped.append(contentsOf: displayedRateLimits.prefix(6))
        }
        self.capacity = Array(mapped.prefix(32))
        let rawBalances = source["balances"] as? [String: [String: Any]] ?? [:]
        self.balances = rawBalances.keys.sorted().prefix(8).compactMap { provider in
            guard ["deepseek", "openrouter", "nous"].contains(provider),
                  let reading = rawBalances[provider],
                  let amounts = reading["amounts"] as? [[String: String]] else { return nil }
            let safeAmounts = amounts.prefix(4).compactMap { amount -> [String: String]? in
                guard let currency = amount["currency"], let total = amount["total"],
                      currency == "USD", let amountValue = Double(total),
                      amountValue.isFinite, amountValue >= 0 else { return nil }
                return ["currency": currency, "total": total]
            }
            guard !safeAmounts.isEmpty else { return nil }
            return ["provider": provider, "observedAt": reading["observedAt"] as? String ?? observedAt,
                    "amounts": safeAmounts] as [String: Any]
        }
    }
}

/// The price-list health the app last published for `/v1/pricing` (s125).
///
/// The app's checker (`PricingHealthRules`) produces the flags; this value only
/// carries them to the read-only surface. It is optional on `Sources`, and
/// `nil` means the owner has not opted this answer in, which the route states as
/// `unavailable` exactly like any other absent facade.
///
/// Model ids and prices are not private, but the catalogue source is a label
/// the document prints verbatim, so a source that is not a safe token (a path,
/// a URL, prose) is dropped rather than carried — the same rule the capacity
/// state applies to its correlator.
public struct ReadOnlyPricingHealth: Equatable, Sendable {
    /// When the checker last ran, epoch milliseconds.
    public let checkedAtMs: Int64?
    /// Where the catalogue came from (`opencode-cache`, `models.dev`), or nil
    /// when no catalogue was compared.
    public let catalogSource: String?
    /// When that catalogue was fetched or written, epoch milliseconds.
    public let catalogObservedAtMs: Int64?
    /// The flags, in the order the checker reported them.
    public let flags: [PricingHealthRules.Issue]

    public init(
        checkedAtMs: Int64?,
        catalogSource: String?,
        catalogObservedAtMs: Int64?,
        flags: [PricingHealthRules.Issue]
    ) {
        self.checkedAtMs = checkedAtMs
        self.catalogSource = catalogSource.flatMap { ReadOnlySafeTokens.isSafe($0) ? $0 : nil }
        self.catalogObservedAtMs = catalogObservedAtMs
        self.flags = flags
    }

    /// A stable digest of everything the document states, so the answer's
    /// revision — and therefore its cache key — moves whenever a flag, a price,
    /// the catalogue or the check instant changes.
    public var digest: String {
        func price(_ value: PricingHealthRules.Price?) -> String {
            guard let value else { return "-" }
            return "\(value.input)|\(value.cacheRead.map { "\($0)" } ?? "-")|\(value.output)"
        }
        var lines: [String] = [
            "visualizer.read-only-query.pricing.v1",
            "checked=\(checkedAtMs.map(String.init) ?? "-")",
            "catalog=\(catalogSource ?? "-")@\(catalogObservedAtMs.map(String.init) ?? "-")",
        ]
        for flag in flags {
            lines.append([
                flag.id,
                price(flag.registryPrice),
                price(flag.catalogPrice),
                flag.releaseDate ?? "-",
            ].joined(separator: "\u{1f}"))
        }
        return ReadOnlyDigest.base64URLSHA256(Data(lines.joined(separator: "\n").utf8))
    }
}

/// One answer. The listener writes it; nothing else interprets it.
public struct ReadOnlyQueryResponse: Equatable, Sendable {
    public let status: Int
    public let contentType: String
    public let body: Data
    /// Present only when the answer is a refusal.
    public let error: ReadOnlyQueryError?
    public let cacheHit: Bool
    public let rateLimited: Bool
    /// Seconds to wait, on a `429`. Carried on the response so the listener can
    /// state it as a `retry-after` header as well as in the body — a bound the
    /// caller cannot see is not a bound.
    public let retryAfterSeconds: Int64?

    public init(
        status: Int,
        contentType: String,
        body: Data,
        error: ReadOnlyQueryError? = nil,
        cacheHit: Bool = false,
        rateLimited: Bool = false,
        retryAfterSeconds: Int64? = nil
    ) {
        self.status = status
        self.contentType = contentType
        self.body = body
        self.error = error
        self.cacheHit = cacheHit
        self.rateLimited = rateLimited
        self.retryAfterSeconds = retryAfterSeconds
    }

    public var json: [String: Any] {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    }
}

/// How a successful answer labels itself. Three tokens, and none of them is a
/// number: `empty` means "the bound held and nothing matched", never zero.
public enum ReadOnlyAnswer: String, Equatable, Sendable {
    case ok
    case empty
    case partial
}

/// The ONE bounded Core query service.
///
/// Both lanes and the CLI go through this type. It owns the bounds, the scope
/// checks, the cursor, the cache, the rate limiter and the redaction pass; it
/// owns no socket, no path resolution and no lifecycle. Everything it reads it
/// reads through a typed facade another plan already sealed:
///
/// * local usage — Plan 2's `UsageLedgerStore`, opened **read-only**;
/// * sealed reports — Plan 8's `UsageReportArchive`;
///
/// There is no archive fallback and no direct database fallback: a facade that
/// is absent is `unavailable`, never an empty answer and never a second source.
public final class ReadOnlyQueryService {

    /// The typed facades. Every one is optional, and `nil` means `unavailable`.
    public struct Sources {
        /// Must be a store created by `UsageLedgerStore.openReadOnly(path:)`.
        public var ledger: UsageLedgerStore?
        public var reports: UsageReportArchive?
        /// Local provider capacity states, when the app has them.
        public var localCapacity: [ReadOnlyCapacityState]
        public var liveSnapshot: ReadOnlyLiveSnapshot?
        /// Whether this installation currently holds the Hub role.
        /// The local ledger revision the app last published.
        public var localLedgerRevision: Int
        /// Price-list health flags for `/v1/pricing`. `nil` — the default —
        /// means the app has not opted this answer in, and the route answers
        /// `unavailable`.
        public var pricingHealth: ReadOnlyPricingHealth?
        /// The measurement-source allowlist `/v1/usage/series` reads when the
        /// caller names no `source` (s127). The app passes the SAME list its
        /// usage reports read, so the series and the reports sum the same
        /// facts. Empty — the default — answers `unavailable`, because the
        /// ledger never reads an implicit "every source".
        public var seriesMeasurementSources: [String]

        public init(
            ledger: UsageLedgerStore? = nil,
            reports: UsageReportArchive? = nil,
            localCapacity: [ReadOnlyCapacityState] = [],
            liveSnapshot: ReadOnlyLiveSnapshot? = nil,
            localLedgerRevision: Int = 0,
            pricingHealth: ReadOnlyPricingHealth? = nil,
            seriesMeasurementSources: [String] = []
        ) {
            self.ledger = ledger
            self.reports = reports
            self.localCapacity = localCapacity
            self.liveSnapshot = liveSnapshot
            self.localLedgerRevision = localLedgerRevision
            self.pricingHealth = pricingHealth
            self.seriesMeasurementSources = seriesMeasurementSources
        }
    }

    public static let generator = "visualizer.read-only-query"
    public static let schemaVersion = 1

    private var storedSources: Sources
    /// The app supplies a path instead of retaining a potentially immutable
    /// SQLite reader across writes. Fixed-source callers keep their own store.
    private let liveLedgerPath: String?
    private let cursor: ReadOnlyQueryCursor
    private let cache: ReadOnlyQueryCache
    private var rateLimiter: ReadOnlyQueryRateLimiter
    /// The wall-clock budget one request gets. Injectable so the bound can be
    /// proved with an exhausted budget rather than only with a slow query, and
    /// so the socket deadline the listener applies uses the same number.
    private let deadlineSeconds: TimeInterval
    private let lock = NSLock()

    /// Every mutable field below is written under `lock`, because ONE service
    /// instance is shared by every connection the listener serves at once.
    private var storedLastPrivacyViolations: [String] = []
    private var storedServedCount = 0
    private var storedRefusalCount = 0

    /// Why the last document was refused, as `path:rule`. Empty when the last
    /// document published — failing closed is only useful when it is observable.
    public var lastPrivacyViolations: [String] {
        lock.lock(); defer { lock.unlock() }
        return storedLastPrivacyViolations
    }

    public var servedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return storedServedCount
    }

    public var refusalCount: Int {
        lock.lock(); defer { lock.unlock() }
        return storedRefusalCount
    }

    /// The current facades, read under the lock.
    private var sources: Sources {
        lock.lock(); defer { lock.unlock() }
        return storedSources
    }

    public init(
        sources: Sources,
        liveLedgerPath: String? = nil,
        cursor: ReadOnlyQueryCursor = .random(),
        cache: ReadOnlyQueryCache = ReadOnlyQueryCache(),
        rateLimiter: ReadOnlyQueryRateLimiter = ReadOnlyQueryRateLimiter(),
        deadlineSeconds: TimeInterval = ReadOnlyQueryLimits.deadlineSeconds
    ) {
        self.storedSources = sources
        self.liveLedgerPath = liveLedgerPath
        self.cursor = cursor
        self.cache = cache
        self.rateLimiter = rateLimiter
        self.deadlineSeconds = deadlineSeconds
    }

    /// Replaces the facades. Used when the app's handles change underneath a
    /// running listener; the cache is dropped with them.
    public func update(sources: Sources) {
        lock.lock(); defer { lock.unlock() }
        self.storedSources = sources
        cache.removeAll()
    }

    private func livePath(for route: ReadOnlyRoute) -> String? {
        switch route {
        case .usage, .usageSeries, .status: return liveLedgerPath
        default: return nil
        }
    }

    private func snapshot(for route: ReadOnlyRoute) -> Sources {
        var snapshot = sources
        if let liveLedgerPath = livePath(for: route) {
            snapshot.ledger = try? UsageLedgerStore.openReadOnly(path: liveLedgerPath)
        }
        return snapshot
    }

    public func validMeasurementSources() -> [String] {
        validMeasurementSources(in: snapshot(for: .usage))
    }

    private func validMeasurementSources(in snapshot: Sources) -> [String] {
        let stored = (try? snapshot.ledger?.queryMeasurementSources()) ?? []
        return Array(Set(UsageLedgerMeasurementSources.supported + stored
            + snapshot.seriesMeasurementSources.filter(ReadOnlySafeTokens.isSafe))).sorted()
    }

    public var cacheEntryCount: Int { cache.entryCount }
    public var cacheByteCount: Int { cache.byteCount }
    public var cacheEvictionCount: Int { cache.evictionCount }

    // MARK: - The one entry point

    public func handle(
        _ request: ReadOnlyQueryRequest,
        caller: ReadOnlyQueryCaller,
        now: Date = Date(),
        connectionDeadline: ConnectionDeadline? = nil
    ) -> ReadOnlyQueryResponse {
        let epochMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let epochSeconds = Int64(now.timeIntervalSince1970)
        // One request, one budget. The listener applies the same number to the
        // socket; this one bounds the WORK, so a query that outlives it is
        // reported as `deadline_exceeded` rather than answered late.
        let deadline = ReadOnlyQueryDeadline(now: now, budget: min(deadlineSeconds, connectionDeadline?.remaining() ?? deadlineSeconds))

        lock.lock()
        let verdict = rateLimiter.record(clientKey: caller.clientKey, now: epochSeconds)
        lock.unlock()
        if case .limited(let retryAfter) = verdict {
            return refuse(
                errorResponse(
                    ReadOnlyQueryError(kind: .rateLimited, code: "rate_limited", detail: "retry_after_\(retryAfter)"),
                    now: now,
                    statusOverride: ReadOnlyQueryErrorKind.rateLimited.httpStatus,
                    retryAfterSeconds: retryAfter,
                    rateLimited: true
                )
            )
        }

        do {
            try enforceScope(request, caller: caller)
        } catch let error as ReadOnlyQueryError {
            return refuse(errorResponse(error, now: now))
        } catch {
            return refuse(errorResponse(ReadOnlyQueryError(kind: .internalError, code: "internal_error"), now: now))
        }

        // One reader for validation, revision and the answer. Never publish
        // it back to the shared service or close another request's reader.
        let snapshot = snapshot(for: request.route)
        // #107: the request's own reader holds one read snapshot from the
        // first read to the answer, so the generation in the revision is the
        // data the page was built from. Only a reader this request opened;
        // a shared fixed-source handle is never put in a transaction here.
        let pinned = livePath(for: request.route) != nil && (snapshot.ledger?.beginReadSnapshot() ?? false)
        defer { if pinned { snapshot.ledger?.endReadSnapshot() } }
        // The parser is the one place a caller's text becomes structure, so in
        // practice a request arrives here already validated. Re-validating means
        // the service is also safe on its own: a directly constructed request
        // that is incoherent with its route — a filter on a route that serves
        // none, a usage query with no period/grain/source, a fifth grouping, a
        // 65th source — is refused here rather than answered with the filter
        // silently ignored.
        do {
            try ReadOnlyQueryRequestParser.validate(request)
            if !request.measurementSources.isEmpty {
                try ReadOnlyQueryRequestParser.validateSources(request.measurementSources, validSources: validMeasurementSources(in: snapshot))
            }
        } catch let error as ReadOnlyQueryError {
            return refuse(errorResponse(error, now: now))
        } catch {
            return refuse(errorResponse(ReadOnlyQueryError(kind: .internalError, code: "internal_error"), now: now))
        }

        let revision = revisionDigest(for: request.route, sources: snapshot)

        // A page that carries a cursor is never served from the cache and never
        // stored in it: the cursor already proves the caller walked the
        // previous page, and caching a mid-sequence page only ages it out.
        // A live CLI read is never cached either: it holds its own reader and
        // its own snapshot, and an answer from an earlier one must not stand
        // in for it.
        let cacheable = request.cursorToken == nil && livePath(for: request.route) == nil
        let cacheKey = ReadOnlyQueryCacheKey.of(request: request, caller: caller, revisionDigest: revision)
        if cacheable, let hit = cache.value(for: cacheKey, now: epochSeconds) {
            return serve(
                ReadOnlyQueryResponse(
                    status: hit.status,
                    contentType: hit.contentType,
                    body: hit.body,
                    cacheHit: true
                )
            )
        }

        let response: ReadOnlyQueryResponse
        do {
            response = try build(
                request,
                sources: snapshot,
                caller: caller,
                revision: revision,
                epochMs: epochMs,
                now: now,
                deadline: deadline
            )
        } catch let error as ReadOnlyQueryError {
            response = errorResponse(error, now: now)
        } catch {
            response = errorResponse(ReadOnlyQueryError(kind: .internalError, code: "internal_error"), now: now)
        }
        let counted = response.error == nil ? serve(response) : refuse(response)
        if cacheable && response.error == nil { store(counted, key: cacheKey, now: epochSeconds) }
        return counted
    }

    /// Tallies a refusal and returns it unchanged, so every exit path records
    /// exactly one outcome.
    private func refuse(_ response: ReadOnlyQueryResponse) -> ReadOnlyQueryResponse {
        lock.lock(); storedRefusalCount += 1; lock.unlock()
        return response
    }

    private func serve(_ response: ReadOnlyQueryResponse) -> ReadOnlyQueryResponse {
        lock.lock(); storedServedCount += 1; lock.unlock()
        return response
    }

    private func store(_ response: ReadOnlyQueryResponse, key: ReadOnlyQueryCacheKey, now: Int64) {
        cache.store(status: response.status, contentType: response.contentType, body: response.body, for: key, now: now)
    }

    // MARK: - Scope and role

    private func enforceScope(_ request: ReadOnlyQueryRequest, caller: ReadOnlyQueryCaller) throws {
        guard caller.may(request.route.scope) else {
            // Lowercased on purpose: the safe-token alphabet has no uppercase, so
            // the camelCase scope name would be sanitized into a generic code and
            // the caller could not tell WHICH scope was missing.
            throw ReadOnlyQueryError(forbidden: "scope_not_granted_\(request.route.scope.rawValue.lowercased())")
        }
        for scope in request.additionalScopes.sorted(by: { $0.rawValue < $1.rawValue }) where !caller.may(scope) {
            throw ReadOnlyQueryError(forbidden: "scope_not_granted_\(scope.rawValue.lowercased())")
        }
    }

    // MARK: - Revision

    /// The revision every answer is labelled with, and that every cursor and
    /// cache entry is bound to.
    public func revisionDigest(now: Date, epochMs: Int64) -> String {
        revisionDigest(sources: snapshot(for: .status))
    }

    private func revisionDigest(sources: Sources) -> String {
        var lines: [String] = ["visualizer.read-only-query.revision.v1"]
        if let ledger = sources.ledger, ledger.isReadOnly {
            let schema = (try? ledger.schemaVersion()) ?? -1
            lines.append("ledger=\(schema):\(sources.localLedgerRevision)")
            // #107: bind every cursor and cache key to the data generation
            // this reader sees. Every tracked write moves the publication
            // revision, so a write between two pages makes the cursor stale.
            // A generation the reader cannot prove is never reused: a fresh
            // value per read fails such a cursor closed.
            let generation = (try? ledger.publicationContentRevision()) ?? nil
            lines.append("content=" + (generation ?? "unproven:" + UUID().uuidString))
        } else {
            lines.append("ledger=unavailable")
        }
        if let reports = sources.reports, let entries = try? reports.list() {
            let material = entries
                .map { "\($0.grain)|\($0.key)|\($0.digest)|\($0.revisionCount)" }
                .sorted()
                .joined(separator: "\n")
            lines.append("reports=\(entries.count):\(ReadOnlyDigest.base64URLSHA256(Data(material.utf8)))")
        } else {
            lines.append("reports=unavailable")
        }
        return ReadOnlyDigest.base64URLSHA256(Data(lines.joined(separator: "\n").utf8))
    }

    public func revisionDigest(now: Date = Date()) -> String {
        revisionDigest(now: now, epochMs: Int64(now.timeIntervalSince1970 * 1000))
    }

    /// The revision one route's answer is labelled with and cached under.
    ///
    /// additionally folds in the digest of the price-list flags, so a changed
    /// flag set moves ITS revision — and therefore its cache key — while the
    /// other routes' revisions, and the usage/report cursors bound to them, are
    /// untouched by a pricing check. (`update(sources:)` also drops the whole
    /// cache; the route-scoped revision is what keeps that from being the ONLY
    /// thing standing between a caller and a stale flag list.)
    public func revisionDigest(for route: ReadOnlyRoute, now: Date, epochMs: Int64) -> String {
        revisionDigest(for: route, sources: snapshot(for: route))
    }

    private func revisionDigest(for route: ReadOnlyRoute, sources: Sources) -> String {
        let base = revisionDigest(sources: sources)
        guard route == .pricing else { return base }
        let pricing = sources.pricingHealth?.digest ?? "unavailable"
        let material = ["visualizer.read-only-query.revision.pricing.v1", base, "pricing=\(pricing)"]
        return ReadOnlyDigest.base64URLSHA256(Data(material.joined(separator: "\n").utf8))
    }

    // MARK: - Building an answer

    private func build(
        _ request: ReadOnlyQueryRequest,
        sources: Sources,
        caller: ReadOnlyQueryCaller,
        revision: String,
        epochMs: Int64,
        now: Date,
        deadline: ReadOnlyQueryDeadline
    ) throws -> ReadOnlyQueryResponse {
        // Before any work, and again after it: an injected zero budget therefore
        // proves the bound is enforced rather than merely advertised.
        try deadline.check(now)
        let document: [String: Any]
        let answer: ReadOnlyAnswer
        switch request.route {
        case .status:
            (document, answer) = try statusDocument(sources: sources, caller: caller, revision: revision, now: now, epochMs: epochMs)
        case .usage:
            (document, answer) = try usageDocument(request, sources: sources, caller: caller, revision: revision, now: now)
        case .capacity:
            (document, answer) = try capacityDocument(sources: sources, caller: caller, revision: revision, now: now, epochMs: epochMs)
        case .reports:
            (document, answer) = try reportsDocument(request, sources: sources, caller: caller, revision: revision, now: now)
        case .reportDetail:
            (document, answer) = try reportDetailDocument(request, sources: sources, revision: revision, now: now)
        case .pricing:
            (document, answer) = try pricingDocument(sources: sources, revision: revision, now: now)
        case .usageSeries:
            (document, answer) = try usageSeriesDocument(request, sources: sources, revision: revision, now: now, deadline: deadline)
        }

        try deadline.check(now)
        var merged = document
        merged["outcome"] = answer.rawValue
        guard let body = Self.serialize(merged) else {
            throw ReadOnlyQueryError(kind: .internalError, code: "encoding_failed")
        }
        guard body.count <= ReadOnlyQueryLimits.maximumResponseBytes else {
            throw ReadOnlyQueryError(invalid: "response_over_bound")
        }
        return publish(body: body, status: 200, now: now)
    }

    /// Scans and — if the scan finds anything — replaces the answer with a safe
    /// error. This is the last step before a body leaves the service. A refused
    /// document reports BOTH the token and its kind, so a caller can see what
    /// happened without the leaked value being present to see.
    private func publish(body: Data, status: Int, now: Date) -> ReadOnlyQueryResponse {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let violations = ReadOnlyQueryPrivacy.scan(object)
        lock.lock(); storedLastPrivacyViolations = violations; lock.unlock()
        guard violations.isEmpty else {
            return errorResponse(ReadOnlyQueryError(kind: .internalError, code: "redaction_refused"), now: now)
        }
        return ReadOnlyQueryResponse(status: status, contentType: ReadOnlyAPI.contentType, body: body)
    }

    /// The error document. It carries a kind, a safe token and a bounded detail
    /// — and never a path, a host, a raw identifier or a stack.
    private func errorResponse(
        _ error: ReadOnlyQueryError,
        now: Date,
        statusOverride: Int? = nil,
        retryAfterSeconds: Int64? = nil,
        rateLimited: Bool = false
    ) -> ReadOnlyQueryResponse {
        var errorObject: [String: Any] = [
            "kind": error.kind.rawValue,
            "code": error.code,
        ]
        if let detail = error.detail { errorObject["detail"] = detail }
        if let validSources = error.validSources { errorObject["validSources"] = validSources }
        var document: [String: Any] = [
            "version": ReadOnlyAPI.version,
            "generator": Self.generator,
            "schemaVersion": Self.schemaVersion,
            "generatedAt": Self.timestamp(now),
            "accountingZone": ReadOnlyAPI.accountingZoneIdentifier,
            "outcome": error.kind.rawValue,
            "error": errorObject,
        ]
        if let retryAfterSeconds { document["retryAfterSeconds"] = retryAfterSeconds }
        let body = Self.serialize(document) ?? Data()
        return ReadOnlyQueryResponse(
            status: statusOverride ?? error.httpStatus,
            contentType: ReadOnlyAPI.errorContentType,
            body: body,
            error: error,
            rateLimited: rateLimited,
            retryAfterSeconds: retryAfterSeconds
        )
    }

    // MARK: - Status

    private func statusDocument(
        sources: Sources,
        caller: ReadOnlyQueryCaller,
        revision: String,
        now: Date,
        epochMs: Int64
    ) throws -> ([String: Any], ReadOnlyAnswer) {
        var ledgerState: [String: Any] = ["state": "unavailable"]
        if let ledger = sources.ledger, ledger.isReadOnly {
            ledgerState["state"] = "available"
            ledgerState["schemaVersion"] = (try? ledger.schemaVersion()) ?? -1
            ledgerState["localRevision"] = sources.localLedgerRevision
        } else if sources.ledger != nil {
            // A read-write handle is never served. Stated, rather than silently
            // reported as available.
            ledgerState["state"] = "unavailable"
            ledgerState["reason"] = "handle_is_not_read_only"
        }
        var reportsState: [String: Any] = ["state": "unavailable"]
        if let reports = sources.reports {
            let entries = (try? reports.list()) ?? []
            reportsState["state"] = "available"
            reportsState["sealedPeriods"] = entries.count
            reportsState["pageMaximum"] = ReadOnlyQueryLimits.reportPageMaximum
        }
        let routes = ReadOnlyRoute.allCases.map { route -> String in
            let path = route.rawValue.hasPrefix("/") ? String(route.rawValue.dropFirst()) : route.rawValue
            return route.addressesDetail ? path + "{opaque}" : path
        }.sorted()
        let document: [String: Any] = [
            "version": ReadOnlyAPI.version,
            "generator": Self.generator,
            "schemaVersion": Self.schemaVersion,
            "generatedAt": Self.timestamp(now),
            "accountingZone": ReadOnlyAPI.accountingZoneIdentifier,
            "revisionDigest": revision,
            "scopes": ReadOnlyScope.tokens(caller.scopes),
            "routes": routes,
            "ledger": ledgerState,
            "reports": reportsState,
            "sessions": (caller.isLoopback ? sources.liveSnapshot : nil).map { snapshot in
                ["observedAt": snapshot.observedAt, "counts": snapshot.counts,
                 "rows": snapshot.sessions,
                 "coverage": snapshot.counts.isEmpty ? "unavailable" : (snapshot.sessionsTruncated ? "partial" : "complete")] as [String: Any]
            } ?? ["coverage": "unavailable", "reason": "no_live_snapshot_available"],
            "quality": MeasurementQuality.allCases.map(\.rawValue).sorted(),
            "limits": Self.limitsDocument(),
        ]
        return (document, .ok)
    }

    static func limitsDocument() -> [String: Any] {
        [
            "rowsMaximum": ReadOnlyQueryLimits.maximumRows,
            "groupsMaximum": ReadOnlyQueryLimits.maximumGroups,
            "groupingsMaximum": ReadOnlyQueryLimits.maximumGroupings,
            "sourcesMaximum": ReadOnlyQueryLimits.maximumSources,
            "identifierCharactersMaximum": ReadOnlyQueryLimits.maximumIdentifierCharacters,
            "rangeDaysMaximum": ReadOnlyQueryLimits.maximumRangeDays,
            "pageSizeMaximum": ReadOnlyQueryLimits.maximumPageSize,
            "responseBytesMaximum": ReadOnlyQueryLimits.maximumResponseBytes,
            "requestHeaderBytesMaximum": ReadOnlyQueryLimits.maximumRequestHeaderBytes,
            "concurrentConnectionsMaximum": ReadOnlyQueryLimits.maximumConcurrentConnections,
            "requestsPerMinuteMaximum": ReadOnlyQueryLimits.maximumRequestsPerMinutePerClient,
            "deadlineSeconds": Int(ReadOnlyQueryLimits.deadlineSeconds),
            "cursorLifetimeSeconds": Int(ReadOnlyQueryLimits.cursorLifetimeSeconds),
            "cacheEntriesMaximum": ReadOnlyQueryLimits.cacheEntriesMaximum,
            "cacheBytesMaximum": ReadOnlyQueryLimits.cacheBytesMaximum,
            "cacheLifetimeSeconds": Int(ReadOnlyQueryLimits.cacheLifetimeSeconds),
        ]
    }

    // MARK: - Usage

    private func usageDocument(
        _ request: ReadOnlyQueryRequest,
        sources: Sources,
        caller: ReadOnlyQueryCaller,
        revision: String,
        now: Date
    ) throws -> ([String: Any], ReadOnlyAnswer) {
        guard let grain = request.grain, let from = request.periodFrom, let to = request.periodTo else {
            throw ReadOnlyQueryError(invalid: "period_grain_and_source_are_mandatory")
        }
        guard let ledger = sources.ledger, ledger.isReadOnly else {
            throw ReadOnlyQueryError(unavailable: "ledger_unavailable")
        }

        let grouping = request.groupings.map(\.ledgerGrouping)
        var filter = UsageLedgerFilter(
            grain: grain,
            periodFrom: from,
            periodTo: to,
            measurementSources: request.measurementSources,
            harness: request.harness,
            provider: request.provider,
            model: request.model,
            billingClass: request.billingClass,
            quality: request.quality
        )
        // s127: a week-grain read sums each week's DAY facts, plus a stored
        // weekly total only for an installation + harness with no day facts in
        // that week — never both. A malformed or over-long week range keeps
        // the plain week filter, so the ledger refuses it exactly as before.
        if grain == .week, let weeks = UsageLedgerWeekComposition.weeks(from: from, to: to),
           let composed = UsageLedgerWeekComposition.filter(weeks: weeks, base: filter) {
            filter = composed
        }

        let epochSeconds = Int64(now.timeIntervalSince1970)
        var offset = 0
        if let token = request.cursorToken {
            offset = try cursor.open(
                token,
                request: request,
                scopes: caller.scopes,
                revisionDigest: revision,
                now: epochSeconds
            )
        }

        // One row more than the page needs, so `hasMore` is a fact rather than a
        // guess — and never beyond the row bound.
        let want = min(ReadOnlyQueryLimits.maximumRows, offset + request.pageSize + 1)
        let result: UsageLedgerQueryResult
        do {
            result = try ledger.query(filter, grouping: grouping, limit: max(1, want))
        } catch let error as UsageLedgerError {
            throw Self.map(error)
        } catch {
            throw ReadOnlyQueryError(kind: .internalError, code: "ledger_query_failed")
        }

        let ordered = result.aggregates.sorted { lhs, rhs in
            let left = lhs.groupKey.map { $0 ?? "" }.joined(separator: "\u{1f}")
            let right = rhs.groupKey.map { $0 ?? "" }.joined(separator: "\u{1f}")
            if left != right { return left < right }
            return (lhs.earliestSourceAtMs ?? 0) < (rhs.earliestSourceAtMs ?? 0)
        }
        let page = Array(ordered.dropFirst(offset).prefix(request.pageSize))
        let rowBoundReached = offset + request.pageSize >= ReadOnlyQueryLimits.maximumRows
        let hasMore = !rowBoundReached && (offset + page.count < ordered.count || result.truncated)

        let rows = page.map { Self.rowDocument($0, groupings: request.groupings) }

        var qualities: Set<String> = []
        var sourcesSeen: Set<String> = []
        var partial = false
        for aggregate in page {
            for (quality, count) in aggregate.qualityCounts where count > 0 {
                qualities.insert(quality.rawValue)
                if quality == .unavailable || quality == .lowerBound { partial = true }
            }
            sourcesSeen.formUnion(aggregate.measurementSources)
        }
        if result.truncated { partial = true }
        // An unknown route is an attribution gap, even when its token counters
        // are complete. Do not borrow the model vendor or session's last route:
        // Hermes task rows can use a different endpoint from their parent.
        let routeEvidenceMissing = !page.isEmpty && (
            request.provider == UsageBillingRouteRules.unknownProviderID ||
            (request.provider == nil && request.groupings.contains(.provider) && page.contains { aggregate in
                guard let index = request.groupings.firstIndex(of: .provider),
                      index < aggregate.groupKey.count else { return false }
                return aggregate.groupKey[index] == UsageBillingRouteRules.unknownProviderID
            })
        )
        if routeEvidenceMissing || page.contains(where: { !$0.pricingGaps.isEmpty }) { partial = true }
        var coverageReasons: [String] = []
        if result.truncated || page.contains(where: { aggregate in
            aggregate.qualityCounts.contains { (quality, count) in
                count > 0 && (quality == .unavailable || quality == .lowerBound)
            }
        }) { coverageReasons.append("some_measurements_are_floors_or_unavailable") }
        if routeEvidenceMissing { coverageReasons.append("route_evidence_missing") }
        // #244: the period reaches past a Hermes profile's last successful
        // read, so these rows lack that profile's later usage. Stated as
        // partial coverage, never as a smaller complete total.
        if let lastDay = HermesLedgerStalls.lastDayKey(ofPeriod: to, grain: grain),
           !HermesLedgerStalls.affecting(
               HermesLedgerStalls.current(store: ledger), harness: request.harness,
               measurementSources: request.measurementSources, lastDayKey: lastDay
           ).isEmpty {
            coverageReasons.append(HermesLedgerStalls.coverageReason)
            partial = true
        }

        var document: [String: Any] = [
            "version": ReadOnlyAPI.version,
            "generator": Self.generator,
            "schemaVersion": Self.schemaVersion,
            "generatedAt": Self.timestamp(now),
            "accountingZone": ReadOnlyAPI.accountingZoneIdentifier,
            "revisionDigest": revision,
            "filters": Self.filtersDocument(request),
            "grain": grain.rawValue,
            "rows": rows,
            "page": [
                "offset": offset,
                "pageSize": request.pageSize,
                "returned": rows.count,
                "hasMore": hasMore,
                "rowBoundReached": rowBoundReached,
            ],
            "measurementSources": sourcesSeen.sorted(),
            "quality": qualities.sorted(),
            "truncated": result.truncated,
            "coverage": [
                "state": partial
                    ? ReadOnlyCoverageState.partial.rawValue
                    : ReadOnlyCoverageState.complete.rawValue,
                "reasons": coverageReasons,
            ],
        ]
        if hasMore {
            document["cursor"] = cursor.seal(
                offset: offset + page.count,
                request: request,
                scopes: caller.scopes,
                revisionDigest: revision,
                now: epochSeconds
            )
        }
        let answer: ReadOnlyAnswer = ordered.isEmpty ? .empty : (partial ? .partial : .ok)
        return (document, answer)
    }

    static func rowDocument(_ aggregate: UsageLedgerAggregate, groupings: [ReadOnlyGrouping]) -> [String: Any] {
        var tokens: [String: Any] = [:]
        for (name, value) in aggregate.counters.columns {
            // Column names are the ledger's own snake_case names; they are
            // re-spelled in the protocol's camelCase so a reader sees one
            // vocabulary across every endpoint.
            if let value { tokens[camelCase(name)] = value }
        }
        var money: [String: Any] = [:]
        for kind in MoneyKind.factAttachableKinds {
            if let amount = aggregate.money.amount(for: kind) { money[kind.rawValue] = amount.value }
        }
        var qualityCounts: [String: Any] = [:]
        for (quality, count) in aggregate.qualityCounts { qualityCounts[quality.rawValue] = count }

        // A grouping whose raw value is an identifier is pseudonymized before it
        // leaves; the rest are already labels.
        let groupKey: [Any] = aggregate.groupKey.enumerated().map { position, value in
            guard let value else { return NSNull() }
            guard position < groupings.count else { return value }
            if groupings[position] == .model { return ReadOnlyPseudonym.safeModelLabel(value) }
            return ReadOnlyPseudonym.key(for: groupings[position], raw: value) ?? NSNull()
        }

        var row: [String: Any] = [
            "groupKey": groupKey,
            "groupings": groupings.map(\.rawValue),
            "factCount": aggregate.factCount,
            "tokens": tokens,
            "moneyMicrosByKind": money,
            "pricing": ["digest": PricingProvenance.current.registryVersion],
            "pricingGapCounts": aggregate.pricingGaps,
            "selfHostedPricing": ["userPricedFacts": aggregate.userPricedFacts, "noPriceTokens": aggregate.noPriceTokens,
                "label": aggregate.userPricedFacts > 0 ? "your price · API equivalent / not a bill" : (aggregate.noPriceTokens > 0 ? "no price · \(aggregate.noPriceTokens) tokens" : "")],
            "pricingGapReasons": aggregate.pricingGaps.keys.sorted().compactMap { UsagePricingResolution.Gap(rawValue: $0)?.explanation },
            "pricingBasis": "Estimated from local logs; stored amounts first, current catalogue fills missing prices",
            "qualityCounts": qualityCounts,
            "counterCoverage": aggregate.counterCoverage,
            "measurementSources": aggregate.measurementSources.sorted(),
        ]
        if let price = aggregate.reportPrice {
            if price.isPresent {
                row["apiPriceMicroUSD"] = price.microUSD
                row["apiPriceIsEstimate"] = price.includesEstimate
            }
            row["apiUnpricedTokens"] = price.unpricedTokens
        }
        if let earliest = aggregate.earliestSourceAtMs { row["earliestSourceAtMs"] = earliest }
        if let latest = aggregate.latestSourceAtMs { row["latestSourceAtMs"] = latest }
        return row
    }

    static func camelCase(_ column: String) -> String {
        let parts = column.split(separator: "_")
        guard let first = parts.first else { return column }
        return String(first) + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }

    static func filtersDocument(_ request: ReadOnlyQueryRequest) -> [String: Any] {
        var document: [String: Any] = [
            "measurementSources": request.measurementSources.sorted(),
            "groupings": request.groupings.map(\.rawValue),
            "pageSize": request.pageSize,
        ]
        if let grain = request.grain { document["grain"] = grain.rawValue }
        if let from = request.periodFrom { document["from"] = from }
        if let to = request.periodTo { document["to"] = to }
        if let billing = request.billingClass { document["billingClass"] = billing.rawValue }
        if let harness = request.harness { document["harness"] = harness.rawValue }
        if let provider = request.provider { document["provider"] = provider }
        if let model = request.model { document["model"] = model }
        if let quality = request.quality { document["quality"] = quality.rawValue }
        return document
    }

    // MARK: - Capacity

    private func capacityDocument(
        sources: Sources,
        caller: ReadOnlyQueryCaller,
        revision: String,
        now: Date,
        epochMs: Int64
    ) throws -> ([String: Any], ReadOnlyAnswer) {
        let live = caller.isLoopback ? sources.liveSnapshot : nil
        let states: [ReadOnlyCapacityState] = sources.localCapacity + (live?.capacity ?? [])
        let rows: [[String: Any]] = states.map { state in
            // A new query/export timestamp is not a new provider observation.
            let ageExpired = state.provider == "codex" && (state.observedAtMs.map {
                let age = Double(epochMs) - Double($0)
                return age < 0 || age > DomainTiming.Codex.hermesQuotaCacheTTL * 1000
            } ?? true)
            let expired = state.expired || ageExpired
            var row: [String: Any] = [
                "provider": state.provider,
                "window": state.window,
                "freshness": expired && state.freshness == "fresh" ? "stale" : state.freshness,
                "expired": expired,
            ]
            if let observedAtMs = state.observedAtMs { row["observedAtMs"] = observedAtMs }
            if let correlator = state.accountCorrelator { row["accountCorrelator"] = correlator }
            if let status = state.accountCorrelatorStatus { row["accountCorrelatorStatus"] = status }
            if let usedPercent = state.usedPercent, !expired { row["usedPercent"] = usedPercent }
            if let resetsAt = state.resetsAt { row["resetsAt"] = resetsAt }
            if let source = state.source { row["source"] = source }
            if let code = state.failureCode { row["failureCode"] = code }
            return row
        }
        let balances = live?.balances ?? []
        let document: [String: Any] = [
            "version": ReadOnlyAPI.version,
            "generator": Self.generator,
            "schemaVersion": Self.schemaVersion,
            "generatedAt": Self.timestamp(now),
            "accountingZone": ReadOnlyAPI.accountingZoneIdentifier,
            "revisionDigest": revision,
            "states": rows,
            "balances": balances,
            "limitsCoverage": ["state": rows.isEmpty ? "unavailable" : "complete",
                               "reasons": rows.isEmpty ? ["no_capacity_observation_available"] : []] as [String: Any],
            "balanceCoverage": ["state": balances.isEmpty ? "unavailable" : "complete",
                                "reasons": balances.isEmpty ? ["no_balance_observation_available"] : []] as [String: Any],
            "coverage": [
                "state": rows.isEmpty && balances.isEmpty
                    ? ReadOnlyCoverageState.unavailable.rawValue
                    : (rows.isEmpty ? ReadOnlyCoverageState.partial.rawValue : ReadOnlyCoverageState.complete.rawValue),
                "reasons": rows.isEmpty ? ["no_capacity_observation_available"] : [],
            ],
        ]
        return (document, rows.isEmpty && balances.isEmpty ? .empty : (rows.isEmpty ? .partial : .ok))
    }

    // MARK: - Reports

    private func reportsDocument(
        _ request: ReadOnlyQueryRequest,
        sources: Sources,
        caller: ReadOnlyQueryCaller,
        revision: String,
        now: Date
    ) throws -> ([String: Any], ReadOnlyAnswer) {
        guard let reports = sources.reports else {
            throw ReadOnlyQueryError(unavailable: "report_archive_unavailable")
        }
        let entries = (try? reports.list()) ?? []
        let epochSeconds = Int64(now.timeIntervalSince1970)
        var offset = 0
        if let token = request.cursorToken {
            offset = try cursor.open(
                token,
                request: request,
                scopes: caller.scopes,
                revisionDigest: revision,
                now: epochSeconds
            )
        }
        let effectivePage = min(
            request.pageSize,
            min(ReadOnlyQueryLimits.reportPageMaximum, ReadOnlyQueryLimits.maximumGroups)
        )
        let page = Array(entries.dropFirst(offset).prefix(effectivePage))
        let hasMore = offset + page.count < entries.count

        let rows: [[String: Any]] = page.map { entry in
            var row: [String: Any] = [
                "report": ReadOnlyQueryPrivacy.opaqueReportToken(
                    grain: entry.grain,
                    key: entry.key,
                    sealKey: entry.sealKey
                ),
                "grain": entry.grain,
                "periodKey": entry.key,
                "sealDigest": entry.digest,
                "completeness": entry.completeness,
                "generatorVersion": entry.generatorVersion,
                "schemaVersion": entry.schemaVersion,
                "sealedAt": entry.sealedAt,
                "revisionCount": entry.revisionCount,
                "coverage": entry.coverage,
            ]
            if let period = entry.period { row["period"] = [period.grain.rawValue, period.key] }
            return row
        }
        var document: [String: Any] = [
            "version": ReadOnlyAPI.version,
            "generator": Self.generator,
            "schemaVersion": Self.schemaVersion,
            "generatedAt": Self.timestamp(now),
            "accountingZone": ReadOnlyAPI.accountingZoneIdentifier,
            "revisionDigest": revision,
            "rows": rows,
            "page": [
                "offset": offset,
                "pageSize": effectivePage,
                "returned": rows.count,
                "hasMore": hasMore,
            ],
            "sealedPeriods": entries.count,
        ]
        if hasMore {
            document["cursor"] = cursor.seal(
                offset: offset + page.count,
                request: request,
                scopes: caller.scopes,
                revisionDigest: revision,
                now: epochSeconds
            )
        }
        return (document, entries.isEmpty ? .empty : .ok)
    }

    private func reportDetailDocument(
        _ request: ReadOnlyQueryRequest,
        sources: Sources,
        revision: String,
        now: Date
    ) throws -> ([String: Any], ReadOnlyAnswer) {
        guard let reports = sources.reports else {
            throw ReadOnlyQueryError(unavailable: "report_archive_unavailable")
        }
        guard let token = request.detailToken else {
            throw ReadOnlyQueryError(invalid: "malformed_report_token")
        }
        let entries = (try? reports.list()) ?? []
        guard let entry = entries.first(where: {
            ReadOnlyQueryPrivacy.opaqueReportToken(grain: $0.grain, key: $0.key, sealKey: $0.sealKey) == token
        }) else {
            // An unknown opaque token and a period that was never sealed are the
            // same answer, so a caller cannot probe the archive's membership.
            throw ReadOnlyQueryError(kind: .empty, code: "report_not_sealed")
        }
        guard let period = entry.period else {
            throw ReadOnlyQueryError(kind: .empty, code: "report_period_unreadable")
        }
        guard let archived = try? reports.fetch(period) else {
            throw ReadOnlyQueryError(unavailable: "report_unreadable")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encodedDocument: [String: Any] = (try? encoder.encode(archived.document))
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        let revisions: [[String: Any]] = archived.revisions.map { receipt in
            var row: [String: Any] = [
                "revisionIndex": receipt.revisionIndex,
                "sealDigest": receipt.digest,
                "completeness": receipt.completeness,
                "label": receipt.label,
                "sealedAt": receipt.sealedAt,
            ]
            if let prior = receipt.priorDigest { row["priorDigest"] = prior }
            return row
        }
        let reportMeta: [String: Any] = [
            "grain": entry.grain,
            "periodKey": entry.key,
            "sealDigest": entry.digest,
            "completeness": entry.completeness,
            "generatorVersion": entry.generatorVersion,
            "schemaVersion": entry.schemaVersion,
            "sealedAt": entry.sealedAt,
            "revisionCount": entry.revisionCount,
        ]
        let document: [String: Any] = [
            "version": ReadOnlyAPI.version,
            "generator": Self.generator,
            "schemaVersion": Self.schemaVersion,
            "generatedAt": Self.timestamp(now),
            "accountingZone": ReadOnlyAPI.accountingZoneIdentifier,
            "revisionDigest": revision,
            "report": reportMeta,
            "document": encodedDocument,
            "revisions": revisions,
            "coverage": entry.coverage,
        ]
        return (document, .ok)
    }

    // MARK: - Usage series (s127)

    /// Usage over time: one bounded, unpaged document of day / week / month
    /// buckets, optionally split by one dimension. Every number comes from the
    /// ledger's own bounded query through `UsageSeriesQuery`, the same builder
    /// the dashboard's history file uses.
    private func usageSeriesDocument(
        _ request: ReadOnlyQueryRequest,
        sources: Sources,
        revision: String,
        now: Date,
        deadline: ReadOnlyQueryDeadline
    ) throws -> ([String: Any], ReadOnlyAnswer) {
        guard let ledger = sources.ledger, ledger.isReadOnly else {
            throw ReadOnlyQueryError(unavailable: "ledger_unavailable")
        }
        let measurementSources = request.measurementSources.isEmpty
            ? sources.seriesMeasurementSources
            : request.measurementSources
        guard !measurementSources.isEmpty else {
            throw ReadOnlyQueryError(unavailable: "series_sources_unavailable")
        }
        let grain = request.seriesGrain ?? UsageSeriesWindow.defaultGrain
        let window = try UsageSeriesWindow.resolve(
            grain: grain, from: request.periodFrom, to: request.periodTo, last: request.last, now: now
        )
        let group = request.groupings.first.flatMap(UsageHistoryDimension.init(grouping:))
        let built: (body: [String: Any], matched: Bool, partialReasons: [String])
        do {
            built = try UsageSeriesQuery.document(
                store: ledger, measurementSources: measurementSources, grain: grain,
                fromDay: window.fromDay, toDay: window.toDay, group: group,
                harness: request.harness, billing: request.billingClass
            )
        } catch let error as UsageLedgerError {
            throw Self.map(error)
        } catch let error as ReadOnlyQueryError {
            throw error
        } catch {
            throw ReadOnlyQueryError(kind: .internalError, code: "ledger_query_failed")
        }
        try deadline.check(now)

        var filters: [String: Any] = [
            "grain": grain.rawValue,
            // Which allowlist answered: the app's default set, or the caller's.
            // A source name that would not survive the redaction pass is left
            // out of the echo rather than failing the whole answer over a label.
            "sourceSet": request.measurementSources.isEmpty ? "default" : "requested",
            "measurementSources": measurementSources.sorted().filter {
                ReadOnlyQueryPrivacy.valueRule($0, key: "measurementSources", exemptIdentifiers: false) == nil
            },
        ]
        if let group { filters["group"] = UsageSeriesQuery.groupToken(group) }
        if let harness = request.harness { filters["harness"] = harness.rawValue }
        if let billing = request.billingClass { filters["billing"] = billing.rawValue }
        if let from = request.periodFrom { filters["from"] = from }
        if let to = request.periodTo { filters["to"] = to }
        if let last = request.last { filters["last"] = last }

        var document = built.body
        document["version"] = ReadOnlyAPI.version
        document["generator"] = Self.generator
        document["schemaVersion"] = Self.schemaVersion
        document["generatedAt"] = Self.timestamp(now)
        document["accountingZone"] = ReadOnlyAPI.accountingZoneIdentifier
        document["revisionDigest"] = revision
        document["filters"] = filters
        document["coverage"] = [
            "state": built.partialReasons.isEmpty
                ? ReadOnlyCoverageState.complete.rawValue
                : ReadOnlyCoverageState.partial.rawValue,
            "reasons": built.partialReasons,
        ]
        let answer: ReadOnlyAnswer = !built.matched ? .empty : (built.partialReasons.isEmpty ? .ok : .partial)
        return (document, answer)
    }

    // MARK: - Pricing

    /// The price-list health document: small, flat, unpaged.
    ///
    /// Each flag row is scanned on its own before it is added, so one odd model
    /// id (say, one that happens to contain a forbidden value fragment) withholds
    /// that ONE row and labels the answer `partial`, instead of failing the
    /// whole document's redaction pass and hiding every other flag with it. The
    /// whole document still goes through the same final pass as every answer.
    private func pricingDocument(sources: Sources, revision: String, now: Date) throws -> ([String: Any], ReadOnlyAnswer) {
        guard let health = sources.pricingHealth else {
            throw ReadOnlyQueryError(unavailable: "pricing_health_unavailable")
        }
        let bound = ReadOnlyQueryLimits.maximumPricingFlags
        var rows: [[String: Any]] = []
        var withheld = 0
        for issue in health.flags.prefix(bound) {
            let row = Self.pricingFlagRow(issue)
            if ReadOnlyQueryPrivacy.scan(["flags": [row]]).isEmpty {
                rows.append(row)
            } else {
                withheld += 1
            }
        }
        let truncated = health.flags.count > bound
        var reasons: [String] = []
        if truncated { reasons.append("flags_truncated_at_bound") }
        if withheld > 0 { reasons.append("flags_withheld_by_redaction") }

        var catalog: [String: Any] = ["state": health.catalogSource == nil ? "unavailable" : "available"]
        if let source = health.catalogSource { catalog["source"] = source }
        if let observed = health.catalogObservedAtMs { catalog["observedAtMs"] = observed }

        var document: [String: Any] = [
            "version": ReadOnlyAPI.version,
            "generator": Self.generator,
            "schemaVersion": Self.schemaVersion,
            "generatedAt": Self.timestamp(now),
            "accountingZone": ReadOnlyAPI.accountingZoneIdentifier,
            "revisionDigest": revision,
            "catalog": catalog,
            "flags": rows,
            "flagCount": health.flags.count,
            "returned": rows.count,
            "flagsMaximum": bound,
            "truncated": truncated,
            "coverage": [
                "state": reasons.isEmpty
                    ? ReadOnlyCoverageState.complete.rawValue
                    : ReadOnlyCoverageState.partial.rawValue,
                "reasons": reasons,
            ],
        ]
        if let checked = health.checkedAtMs { document["checkedAtMs"] = checked }
        let answer: ReadOnlyAnswer = health.flags.isEmpty ? .empty : (reasons.isEmpty ? .ok : .partial)
        return (document, answer)
    }

    static func pricingFlagRow(_ issue: PricingHealthRules.Issue) -> [String: Any] {
        func price(_ value: PricingHealthRules.Price) -> [String: Any] {
            var object: [String: Any] = ["input": value.input, "output": value.output]
            if let cacheRead = value.cacheRead { object["cacheRead"] = cacheRead }
            return object
        }
        var row: [String: Any] = [
            "kind": issue.kind.rawValue,
            "lane": issue.lane.rawValue,
            "model": issue.model,
            "summary": issue.summary,
        ]
        if let registry = issue.registryPrice { row["registry"] = price(registry) }
        if let catalog = issue.catalogPrice { row["catalog"] = price(catalog) }
        if let release = issue.releaseDate { row["releaseDate"] = release }
        return row
    }

    // MARK: - Helpers

    static func serialize(_ object: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func timestamp(_ date: Date) -> String {
        UsageReportBuilder.dateFormatter.string(from: date)
    }

    /// Maps a storage fault onto the read-only taxonomy. The message is never
    /// carried across: a SQLite message can name a table, a column or a path.
    static func map(_ error: UsageLedgerError) -> ReadOnlyQueryError {
        switch error {
        case .readOnlyUnavailable:
            return ReadOnlyQueryError(unavailable: "ledger_unavailable")
        case .unsupportedSchemaVersion:
            return ReadOnlyQueryError(kind: .unsupported, code: "ledger_schema_unsupported")
        case .invalidArgument, .blankIdentifier, .overlongIdentifier, .malformedIdentifier,
             .negativeCounter, .negativeRevision, .negativeTimestamp, .negativeMoney,
             .arithmeticOverflow, .invalidPeriodKey, .periodKeyMismatch,
             .grainExclusivityViolation, .duplicateMoneyKind, .unattachableMoneyKind,
             .emptyMeasurement, .missingPeriodRange, .emptyMeasurementSourceAllowlist,
             .tooManyMeasurementSources, .tooManyGroupings, .limitTooLarge,
             .dayRangeTooLong, .weekRangeTooLong, .unknownGroupingDimension,
             .incompatibleGrouping, .oversizeInput, .pathTraversalIdentifier,
             .invalidLimit, .unknownInstallation, .contradictoryFixture:
            return ReadOnlyQueryError(invalid: "ledger_query_rejected")
        case .unavailableDirectory, .insecurePermissions, .migrationFailed, .notOpen,
             .readOnlyStore, .sqlite, .revisionConflict, .staleCursorRevision,
             .cursorRevisionConflict, .unsupportedLegacyShape, .legacyWeekDisagreement,
             .nonFiniteLegacyAmount, .legacyAmountOutOfRange:
            return ReadOnlyQueryError(unavailable: "ledger_unavailable")
        }
    }
}

extension UsageLedgerStore {
    /// #107: opens one read transaction on a read-only connection that is
    /// not already in one, so every later read sees the same committed data.
    /// Writes nothing. Held only for one request (bounded by its deadline),
    /// the same window a read-only day-grain lift already holds. False when
    /// no snapshot was opened, and the caller then must not end one.
    func beginReadSnapshot() -> Bool {
        guard isReadOnly, isAutocommitting else { return false }
        return (try? withStatement("BEGIN DEFERRED") { try stepToCompletion($0) }) != nil
    }

    func endReadSnapshot() {
        guard isReadOnly, !isAutocommitting else { return }
        try? withStatement("ROLLBACK") { try stepToCompletion($0) }
    }
}
