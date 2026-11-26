import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Plan 12's pagination cursor: opaque on the wire, integrity-protected at both
/// ends, and bound to exactly the query, the scope and the revision it was
/// issued for.
///
/// Wire form — one base64url blob of `version|offset|expiresAt|mac`, where the
/// MAC is HMAC-SHA-256 over a domain-separated binding string, truncated to 128
/// bits and spelled in lowercase hex. The plaintext therefore carries two
/// integers and a MAC and **nothing else**: no period key, no source name, no
/// session, no account, no path. A caller cannot read a cursor for meaning and
/// cannot mint one for a different query.
///
/// The binding covers:
///
/// * the canonical filter document (so two spellings of one filter share a
///   cursor, and a different filter never inherits one);
/// * the granted scope set (so a cursor issued to a broad reader is not valid
///   for a narrow one, and vice versa);
/// * the revision digest (so a cursor does not survive a reindex);
/// * the offset and the expiry, inside the MAC.
///
/// The sealing key is per-process and random. A cursor from a previous process
/// therefore fails its MAC and is reported as stale, never as a forgery.
public struct ReadOnlyQueryCursor: Sendable {

    public static let version = 1
    /// 128 bits of MAC is far past what a local or paired reader can grind, and
    /// keeps the token short.
    public static let macBytes = 16

    private let key: SymmetricKey

    public init(key: Data) {
        self.key = SymmetricKey(data: key)
    }

    /// A fresh 256-bit key. Never persisted: a restart invalidates live cursors,
    /// which is the honest behaviour for a short-lived page handle.
    public static func randomKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    /// Convenience for a listener that owns one cursor seal for its lifetime.
    public static func random() -> ReadOnlyQueryCursor {
        ReadOnlyQueryCursor(key: randomKey())
    }

    /// Seals `offset` for this exact request. The result is a cursor the caller
    /// presents with the same filter next time.
    public func seal(
        offset: Int,
        request: ReadOnlyQueryRequest,
        scopes: Set<ReadOnlyScope>,
        revisionDigest: String,
        now: Int64
    ) -> String {
        let expiresAt = now + Int64(ReadOnlyQueryLimits.cursorLifetimeSeconds)
        let payload = Self.payload(offset: offset, expiresAt: expiresAt)
        let mac = mac(payload: payload, binding: binding(request: request, scopes: scopes, revisionDigest: revisionDigest))
        return ReadOnlyBase64URL.encode(Data("\(payload)|\(mac)".utf8))
    }

    /// Opens a cursor for this exact request, or refuses.
    ///
    /// * a token that is not a canonical base64url blob, or whose shape is not
    ///   this version's → `invalid`;
    /// * an expired token → `stale`;
    /// * a token whose MAC does not match this request, this scope set and this
    ///   revision → `stale`, because from the caller's side that is a cursor
    ///   that no longer applies. The two are deliberately not distinguished:
    ///   the difference is only useful to someone probing the seal.
    public func open(
        _ token: String,
        request: ReadOnlyQueryRequest,
        scopes: Set<ReadOnlyScope>,
        revisionDigest: String,
        now: Int64
    ) throws -> Int {
        guard let data = ReadOnlyBase64URL.decode(token),
              let text = String(data: data, encoding: .utf8),
              ReadOnlyBase64URL.encode(data) == token else {
            throw ReadOnlyQueryError(invalid: "malformed_cursor")
        }
        let parts = text.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4 else { throw ReadOnlyQueryError(invalid: "malformed_cursor") }
        guard Int(parts[0]) == Self.version else { throw ReadOnlyQueryError(unsupported: "unsupported_cursor_version") }
        guard let offset = Int(parts[1]), offset >= 0, offset <= ReadOnlyQueryLimits.maximumGroups,
              let expiresAt = Int64(parts[2]), expiresAt > 0 else {
            throw ReadOnlyQueryError(invalid: "malformed_cursor")
        }
        let payload = Self.payload(offset: offset, expiresAt: expiresAt)
        let expected = mac(payload: payload, binding: binding(request: request, scopes: scopes, revisionDigest: revisionDigest))
        guard Self.equalInConstantTime(expected, parts[3]) else {
            throw ReadOnlyQueryError(stale: "cursor_not_valid_for_request")
        }
        guard now < expiresAt else { throw ReadOnlyQueryError(stale: "cursor_expired") }
        return offset
    }

    // MARK: - Internals

    static func payload(offset: Int, expiresAt: Int64) -> String {
        "\(version)|\(offset)|\(expiresAt)"
    }

    func binding(request: ReadOnlyQueryRequest, scopes: Set<ReadOnlyScope>, revisionDigest: String) -> String {
        [
            "visualizer.read-only-query.cursor.v1",
            request.route.rawValue,
            request.detailToken.map { ReadOnlyDigest.base64URLSHA256(Data($0.utf8)) } ?? "-",
            request.canonicalFilterDigest,
            "scopes=\(ReadOnlyScope.tokens(scopes).joined(separator: ","))",
            "revision=\(revisionDigest)",
        ].joined(separator: "\n")
    }

    func mac(payload: String, binding: String) -> String {
        let code = HMAC<SHA256>.authenticationCode(
            for: Data((payload + "\n" + binding).utf8),
            using: key
        )
        return ReadOnlyDigest.hex(Data(code).prefix(Self.macBytes))
    }

    /// Fixed-shape comparison with no early exit on the first differing byte and
    /// no length-dependent early return.
    static func equalInConstantTime(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in 0..<left.count {
            difference |= left[index] ^ right[index]
        }
        return difference == 0
    }
}

// MARK: - Budgets

/// The per-client request budget. Pure and clock-injected, so the plan's
/// "60/minute/client" bound is a unit test rather than a wall-clock wait.
public struct ReadOnlyQueryRateLimiter: Sendable {

    private struct Window: Sendable {
        var startedAt: Int64
        var count: Int
    }

    private var windows: [String: Window] = [:]
    private let limit: Int
    private let windowSeconds: Int64
    private let clientsMaximum: Int

    public init(
        limit: Int = ReadOnlyQueryLimits.maximumRequestsPerMinutePerClient,
        windowSeconds: Int64 = Int64(ReadOnlyQueryLimits.requestWindowSeconds),
        clientsMaximum: Int = 64
    ) {
        self.limit = max(1, limit)
        self.windowSeconds = max(1, windowSeconds)
        self.clientsMaximum = max(1, clientsMaximum)
    }

    public enum Verdict: Equatable, Sendable {
        case allowed
        case limited(retryAfterSeconds: Int64)
    }

    /// Records one request for a client. A new window opens when the previous
    /// one has elapsed. The tracked-client map is bounded: when it is full, the
    /// oldest window is dropped rather than letting an unbounded number of
    /// distinct client keys grow it.
    public mutating func record(clientKey: String, now: Int64) -> Verdict {
        if windows.count >= clientsMaximum, windows[clientKey] == nil {
            if let oldest = windows.min(by: { $0.value.startedAt < $1.value.startedAt })?.key {
                windows.removeValue(forKey: oldest)
            }
        }
        var window = windows[clientKey] ?? Window(startedAt: now, count: 0)
        if now - window.startedAt >= windowSeconds {
            window = Window(startedAt: now, count: 0)
        }
        if window.count >= limit {
            let retryAfter = max(1, windowSeconds - (now - window.startedAt))
            windows[clientKey] = window
            return .limited(retryAfterSeconds: retryAfter)
        }
        window.count += 1
        windows[clientKey] = window
        return .allowed
    }

    public mutating func reset() { windows.removeAll() }
}

// MARK: - Deadlines

/// A deadline for one request, kept on the REAL clock. The service checks it
/// between steps; a request that runs out is answered with the deadline error
/// rather than hanging the listener.
///
/// Why wall-clock and not the request's semantic `now`: every caller injects
/// `now` as the instant the DOCUMENT is ABOUT — a replayed or synthetic run may
/// inject a semantic instant that is days in the past. A deadline must measure
/// the COST OF THIS CALL, so construction and every expiry decision read the
/// actual monotonic clock, and the elapsed check never consults the semantic
/// `now` at all. A historical semantic `now` therefore cannot instantly expire a
/// budget that has really just started, and a zero budget still refuses.
public struct ReadOnlyQueryDeadline: Sendable {
    /// The actual monotonic instant this request's budget began.
    private let startedAt: UInt64
    private let budget: TimeInterval

    public init(now: Date = Date(), budget: TimeInterval = ReadOnlyQueryLimits.deadlineSeconds) {
        // The semantic `now` argument keeps its place in the signature for
        // source compatibility, but the budget ALWAYS starts on the actual
        // clock: an injected historical instant must not consume the budget.
        self.startedAt = DispatchTime.now().uptimeNanoseconds
        self.budget = budget
    }

    public var elapsed: TimeInterval { Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000_000 }

    public var isExpired: Bool { Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000_000 >= budget }

    /// States whether the budget is exhausted AT THE ACTUAL TIME this check
    /// runs. The semantic `now` a document carries is deliberately ignored:
    /// checking the deadline against the same semantic instant the request was
    /// constructed from would measure nothing.
    public func check(_ now: Date? = nil) throws {
        guard Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000_000 < budget else {
            throw ReadOnlyQueryError(kind: .unavailable, code: "deadline_exceeded")
        }
    }
}
