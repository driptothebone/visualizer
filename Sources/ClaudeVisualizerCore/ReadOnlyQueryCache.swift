import Foundation

/// What identifies one cached answer.
///
/// Every component is a digest or an already-opaque token — never a period key,
/// a source name, a session or an account. Two readers with different scopes
/// therefore cannot share an entry even when they ask the same question, and a
/// reindex invalidates rather than serves a stale revision.
public struct ReadOnlyQueryCacheKey: Hashable, Sendable {
    public let route: ReadOnlyRoute
    public let filterDigest: String
    public let scopeDigest: String
    public let revisionDigest: String
    /// The opaque detail token, already bounded and shape-checked by the parser.
    public let detailToken: String?
    /// A paired reader must never be served a loopback reader's entry, even at
    /// identical scope: "local" is part of what was asked.
    public let isLoopback: Bool
    /// The page handle, when the caller presented one. Two different pages of
    /// one query must never share an entry.
    public let pageToken: String?

    public init(
        route: ReadOnlyRoute,
        filterDigest: String,
        scopeDigest: String,
        revisionDigest: String,
        detailToken: String?,
        isLoopback: Bool,
        pageToken: String?
    ) {
        self.route = route
        self.filterDigest = filterDigest
        self.scopeDigest = scopeDigest
        self.revisionDigest = revisionDigest
        self.detailToken = detailToken
        self.isLoopback = isLoopback
        self.pageToken = pageToken
    }

    public static func of(request: ReadOnlyQueryRequest, caller: ReadOnlyQueryCaller, revisionDigest: String) -> ReadOnlyQueryCacheKey {
        ReadOnlyQueryCacheKey(
            route: request.route,
            filterDigest: request.canonicalFilterDigest,
            scopeDigest: ReadOnlyScope.digest(caller.scopes),
            revisionDigest: revisionDigest,
            detailToken: request.detailToken,
            isLoopback: caller.isLoopback,
            pageToken: request.cursorToken
        )
    }
}

/// The bounded, in-memory answer cache.
///
/// Bounded three ways at once, because any one of them alone leaks: at most
/// `cacheEntriesMaximum` entries, at most `cacheBytesMaximum` of serialized
/// body, and nothing older than `cacheLifetimeSeconds`. Eviction is
/// least-recently-used, and the byte bound is enforced by evicting until the
/// incoming body fits — a single oversized body is refused rather than cached,
/// so the cache can never exceed its own bound.
///
/// Nothing here is durable. A restart starts empty, which is also why the cursor
/// key is per-process.
public final class ReadOnlyQueryCache {

    private struct Entry {
        var body: Data
        var contentType: String
        var status: Int
        var storedAt: Int64
        var lastUsedAt: Int64
    }

    private var entries: [ReadOnlyQueryCacheKey: Entry] = [:]
    private let lock = NSLock()
    private let entriesMaximum: Int
    private let bytesMaximum: Int
    private let lifetimeSeconds: Int64

    public private(set) var evictionCount = 0
    public private(set) var refusalCount = 0

    public init(
        entriesMaximum: Int = ReadOnlyQueryLimits.cacheEntriesMaximum,
        bytesMaximum: Int = ReadOnlyQueryLimits.cacheBytesMaximum,
        lifetimeSeconds: Int64 = Int64(ReadOnlyQueryLimits.cacheLifetimeSeconds)
    ) {
        self.entriesMaximum = max(1, entriesMaximum)
        self.bytesMaximum = max(1, bytesMaximum)
        self.lifetimeSeconds = max(1, lifetimeSeconds)
    }

    public var entryCount: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.count
    }

    public var byteCount: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.values.reduce(0) { $0 + $1.body.count }
    }

    /// A cached answer, or nil when there is none, it has aged out, or it is
    /// larger than the cache could ever hold.
    public func value(for key: ReadOnlyQueryCacheKey, now: Int64) -> (status: Int, contentType: String, body: Data)? {
        lock.lock(); defer { lock.unlock() }
        guard var entry = entries[key] else { return nil }
        guard now - entry.storedAt < lifetimeSeconds else {
            entries.removeValue(forKey: key)
            return nil
        }
        entry.lastUsedAt = now
        entries[key] = entry
        return (entry.status, entry.contentType, entry.body)
    }

    @discardableResult
    public func store(
        status: Int,
        contentType: String,
        body: Data,
        for key: ReadOnlyQueryCacheKey,
        now: Int64
    ) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard body.count <= bytesMaximum else {
            refusalCount += 1
            return false
        }
        entries.removeValue(forKey: key)
        evict(untilByteBudgetAllows: body.count, now: now)
        entries[key] = Entry(
            body: body,
            contentType: contentType,
            status: status,
            storedAt: now,
            lastUsedAt: now
        )
        while entries.count > entriesMaximum {
            guard let victim = entries.min(by: { $0.value.lastUsedAt < $1.value.lastUsedAt })?.key else { break }
            entries.removeValue(forKey: victim)
            evictionCount += 1
        }
        return true
    }

    public func evictExpired(now: Int64) {
        lock.lock(); defer { lock.unlock() }
        for (key, entry) in entries where now - entry.storedAt >= lifetimeSeconds {
            entries.removeValue(forKey: key)
        }
    }

    public func removeAll() {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll()
    }

    private func evict(untilByteBudgetAllows incoming: Int, now: Int64) {
        func total() -> Int { entries.values.reduce(0) { $0 + $1.body.count } }
        while total() + incoming > bytesMaximum, !entries.isEmpty {
            guard let victim = entries.min(by: { $0.value.lastUsedAt < $1.value.lastUsedAt })?.key else { break }
            entries.removeValue(forKey: victim)
            evictionCount += 1
        }
    }
}
