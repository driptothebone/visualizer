import Foundation

/// Plan 5 — the Codex app-server wire contract, transcribed from the OFFICIAL
/// schema the installed CLI generates locally
/// (`codex app-server generate-json-schema`), not from guesswork.
///
/// Step 0 (2026-09-19, CLI 0.154.0) proved, over a bounded `stdio://` child:
/// `initialize`, `account/read`, `account/rateLimits/read` and
/// `account/usage/read` all answer as documented; transport framing is
/// newline-delimited JSON-RPC with no `Content-Length` headers; `account/
/// rateLimits/read` returns `accountId` (a stable, non-secret account id whose
/// truncated digest is byte-identical to the accepted CLI-login-artifact
/// fingerprint); and `account/rateLimits/updated` is NOT emitted without a
/// trigger, so it is decode-only support here.
public enum CodexAppServerProtocol {
    // MARK: Pinned identity (Step 0 receipt)

    /// Installed first-party CLI version at the time of the receipt.
    public static let pinnedCLIVersion = "0.154.0"
    /// SHA-256 of the exact installed binary. Drift maps to `unsupported`, which
    /// is the designed outcome: a new CLI needs its own Step 0 receipt.
    public static let pinnedExecutableSHA256 = "4f85982624b3898c8991cb80c0981b2aa71070e3537046c9a95950318a95afcc"
    /// The only transport this connector opens. Never a listener, never `ws://`.
    public static let listenerDescription = "stdio://"

    // MARK: Methods

    public static let methodInitialize = "initialize"
    public static let methodInitialized = "initialized"
    public static let methodAccountRead = "account/read"
    public static let methodRateLimitsRead = "account/rateLimits/read"
    public static let methodRateLimitsUpdated = "account/rateLimits/updated"
    public static let methodUsageRead = "account/usage/read"

    /// The complete permitted surface, sorted. Anything not in this list is
    /// refused before it reaches the child.
    public static let permittedMethods: [String] = [
        "account/rateLimits/read",
        "account/read",
        "account/usage/read",
        "initialize",
        "initialized",
    ]

    /// Named explicitly so a reviewer can see the boundary, and so a future
    /// method name cannot be added by accident. These are never issued: the
    /// app-server/CLI owns authentication, and this connector never mutates or
    /// consumes account state.
    public static let forbiddenMethods: [String] = [
        "account/login/start",
        "account/login/cancel",
        "account/login/completed",
        "account/logout",
        "account/chatgptAuthTokens/refresh",
        "account/rateLimitResetCredit/consume",
        "account/workspaceMessages/read",
        "account/sendAddCreditsNudgeEmail",
        "account/updated",
        "thread/start",
        "turn/start",
        "exec/start",
        "attestation/generate",
    ]

    public static func isPermitted(_ method: String) -> Bool {
        permittedMethods.contains(method)
    }

    // MARK: Bounds

    public static let maximumFrameBytes = 1 << 20
    public static let maximumFramesPerSession = 256
    public static let maximumStderrBytes = 64 << 10
    public static let maximumInitializeBytes = 64 << 10
    public static let maximumRateLimitsBytes = 4 << 20
    public static let maximumUsageBytes = 4 << 20

    public static var initializeTimeout: TimeInterval { DomainTiming.Codex.appServerInitializeTimeout }
    public static var requestTimeout: TimeInterval { DomainTiming.Codex.appServerRequestTimeout }
    public static var sessionTimeout: TimeInterval { DomainTiming.Codex.appServerSessionTimeout }
    public static var cancellationGrace: TimeInterval { DomainTiming.Codex.appServerCancellationGrace }

    // MARK: Request encoding

    /// Deterministic encoding (sorted keys) so a receipt, a fixture and a test
    /// all compare byte-for-byte.
    ///
    /// The transport is newline-delimited JSON-RPC (proved in Step 0: the live
    /// app-server answers frames terminated by `\n` and knows nothing about
    /// `Content-Length` headers), so every outbound message carries its own
    /// terminator. Without it the CLI buffers the request and the read simply
    /// times out — which is exactly how this was caught, against the real binary.
    static func encode(_ object: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        data.append(0x0A)
        return data
    }

    public static func initializeRequest(id: Int, clientName: String, clientVersion: String) -> Data {
        encode([
            "jsonrpc": "2.0",
            "id": id,
            "method": methodInitialize,
            "params": ["clientInfo": ["name": clientName, "version": clientVersion]],
        ])
    }

    public static func initializedNotification() -> Data {
        encode(["jsonrpc": "2.0", "method": methodInitialized])
    }

    /// `refreshToken` is sent EXPLICITLY as false, and no login, logout, refresh
    /// or consume method is ever issued: this connector never asks the CLI to
    /// renew a credential, and it never reads, copies, hashes or logs one.
    ///
    /// That flag is NOT a promise that the CLI's own login is left untouched.
    /// The CLI owns its authentication, and the Step 0 receipt recorded the
    /// opposite of "an expired token simply fails": the FIRST authenticated read
    /// with an ALREADY-EXPIRED stored login made the app-server renew its own
    /// token and rewrite its own stored login file (mode and size unchanged,
    /// bytes rotated). Launching the first-party child is what can trigger that
    /// maintenance, so the activation disclosure says so before the child can
    /// start. A login that is signed OUT still maps to `authenticationRequired`,
    /// because the connector has no login path of its own.
    public static func accountReadRequest(id: Int) -> Data {
        encode([
            "jsonrpc": "2.0",
            "id": id,
            "method": methodAccountRead,
            "params": ["refreshToken": false],
        ])
    }

    /// `excludeResetCreditDetails` is sent explicitly true: this connector has no
    /// use for reset-credit detail rows and may never consume one.
    public static func rateLimitsReadRequest(id: Int) -> Data {
        encode([
            "jsonrpc": "2.0",
            "id": id,
            "method": methodRateLimitsRead,
            "params": ["excludeResetCreditDetails": true],
        ])
    }

    /// Account-scope usage CONTEXT. Not capacity, not a ledger fact, never summed
    /// with harness totals; decoded for fixtures and diagnostics only.
    public static func usageReadRequest(id: Int) -> Data {
        encode([
            "jsonrpc": "2.0",
            "id": id,
            "method": methodUsageRead,
            "params": [String: Any](),
        ])
    }
}

// MARK: - Framing

public enum CodexAppServerFrameRejection: Sendable, Equatable {
    case oversizedFrame(bytes: Int)
    case malformedFrame
    case tooManyFrames
    case duplicateResponseID(Int)
}

public struct CodexAppServerFrame: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case response
        case error
        case notification
        case serverRequest
    }

    public let kind: Kind
    public let id: Int?
    public let method: String?
    public let resultJSON: Data?
    public let errorCode: Int?
    /// Only the LENGTH of an error message is retained: a provider error string
    /// is never stored verbatim, so no unexpected payload can ride out in it.
    public let errorMessageByteCount: Int?
    public let byteCount: Int
}

/// Incremental newline-delimited JSON-RPC reader with hard bounds.
///
/// Rejects (never buffers, never decodes) an oversized frame, malformed bytes, a
/// duplicate response id, and anything past the session's frame cap. Unknown
/// notifications are tolerated and typed; a server-initiated request is typed
/// apart and can never be answered, because the connector issues no approvals.
public struct CodexAppServerFrameSequence {
    private let maximumFrameBytes: Int
    private let maximumFrames: Int
    private var buffer = Data()
    private var responseIDs: Set<Int> = []
    private var delivered = 0

    public private(set) var rejections: [CodexAppServerFrameRejection] = []

    public init(
        maximumFrameBytes: Int = CodexAppServerProtocol.maximumFrameBytes,
        maximumFrames: Int = CodexAppServerProtocol.maximumFramesPerSession
    ) {
        self.maximumFrameBytes = maximumFrameBytes
        self.maximumFrames = maximumFrames
    }

    public var hasRejected: Bool { !rejections.isEmpty }
    public var deliveredFrameCount: Int { delivered }

    public mutating func append(_ data: Data) -> [CodexAppServerFrame] {
        buffer.append(data)
        var frames: [CodexAppServerFrame] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            guard !line.isEmpty else { continue }
            // An oversized line is dropped whole: it is never parsed, and the
            // bytes are not retained beyond the rejection's byte count.
            if line.count > maximumFrameBytes {
                rejections.append(.oversizedFrame(bytes: line.count))
                continue
            }
            guard delivered < maximumFrames else {
                if !rejections.contains(.tooManyFrames) { rejections.append(.tooManyFrames) }
                continue
            }
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                rejections.append(.malformedFrame)
                continue
            }
            guard let frame = Self.frame(from: object, byteCount: line.count) else {
                rejections.append(.malformedFrame)
                continue
            }
            if frame.kind == .response, let id = frame.id {
                guard !responseIDs.contains(id) else {
                    rejections.append(.duplicateResponseID(id))
                    continue
                }
                responseIDs.insert(id)
            }
            delivered += 1
            frames.append(frame)
        }
        // A partial final line stays buffered for the next append; if it has
        // already exceeded the cap there is nothing to wait for.
        if buffer.count > maximumFrameBytes {
            rejections.append(.oversizedFrame(bytes: buffer.count))
            buffer.removeAll(keepingCapacity: false)
        }
        return frames
    }

    private static func frame(from object: [String: Any], byteCount: Int) -> CodexAppServerFrame? {
        let id = intValue(object["id"])
        let method = object["method"] as? String
        if let method {
            if id != nil {
                return CodexAppServerFrame(
                    kind: .serverRequest, id: id, method: method, resultJSON: nil,
                    errorCode: nil, errorMessageByteCount: nil, byteCount: byteCount
                )
            }
            return CodexAppServerFrame(
                kind: .notification, id: nil, method: method, resultJSON: nil,
                errorCode: nil, errorMessageByteCount: nil, byteCount: byteCount
            )
        }
        guard let id else { return nil }
        if let error = object["error"] as? [String: Any] {
            let message = error["message"] as? String ?? ""
            return CodexAppServerFrame(
                kind: .error, id: id, method: nil, resultJSON: nil,
                errorCode: intValue(error["code"]),
                errorMessageByteCount: message.utf8.count,
                byteCount: byteCount
            )
        }
        guard let result = object["result"] else {
            return CodexAppServerFrame(
                kind: .response, id: id, method: nil, resultJSON: Data(),
                errorCode: nil, errorMessageByteCount: nil, byteCount: byteCount
            )
        }
        let resultJSON = (try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])) ?? Data()
        return CodexAppServerFrame(
            kind: .response, id: id, method: nil, resultJSON: resultJSON,
            errorCode: nil, errorMessageByteCount: nil, byteCount: byteCount
        )
    }
}

/// JSON-RPC error codes → typed connector states. A method the pinned CLI does
/// not know degrades to `unsupported` (the documented, expected drift outcome);
/// everything else is `failed`, and the error MESSAGE never leaves the decoder.
public enum CodexAppServerErrorRules {
    public static func state(forErrorCode code: Int?) -> SubscriptionConnectorState {
        switch code {
        case -32601: return .unsupported
        case -32001, -32000: return .authenticationRequired
        default: return .failed
        }
    }

    public static func lastSafeErrorCode(forErrorCode code: Int?) -> String {
        switch code {
        case -32700: return "parseError"
        case -32600: return "invalidRequest"
        case -32601: return "methodNotFound"
        case -32602: return "invalidParams"
        case -32603: return "internalError"
        case -32000, -32001: return "authenticationRequired"
        case nil: return "unknownError"
        default: return "providerError"
        }
    }
}

// MARK: - Result decoding

public struct CodexInitializeResult: Sendable, Equatable {
    public let codexHomeIsAbsolute: Bool
    public let platformFamily: String
    public let platformOS: String
    public let userAgent: String
    public let reportedVersion: String?

    public static func decode(_ data: Data) -> CodexInitializeResult? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return decode(object)
    }

    public static func decode(_ object: [String: Any]) -> CodexInitializeResult? {
        guard let codexHome = object["codexHome"] as? String,
              let platformFamily = object["platformFamily"] as? String,
              let platformOS = object["platformOS"] as? String ?? object["platformOs"] as? String,
              let userAgent = object["userAgent"] as? String else { return nil }
        return CodexInitializeResult(
            codexHomeIsAbsolute: codexHome.hasPrefix("/"),
            platformFamily: platformFamily,
            platformOS: platformOS,
            userAgent: userAgent,
            reportedVersion: version(fromUserAgent: userAgent)
        )
    }

    /// The CLI's own version is in-band: the user agent's first product token is
    /// `<client>/<clientVersion>`, so the version can be verified without a
    /// second child process or a filesystem read.
    public static func version(fromUserAgent userAgent: String) -> String? {
        guard let product = userAgent.split(separator: " ").first else { return nil }
        let parts = product.split(separator: "/")
        guard parts.count >= 2 else { return nil }
        let version = String(parts[1])
        return version.isEmpty ? nil : version
    }

    public func matchesPinnedVersion(_ pinned: String) -> Bool {
        reportedVersion == pinned
    }
}

public struct CodexAccountReadResult: Sendable, Equatable {
    public enum AccountKind: String, Sendable, Equatable {
        case chatgpt
        case apiKey
        case amazonBedrock
        case unknown
    }

    public let requiresOpenaiAuth: Bool
    public let hasAccount: Bool
    public let kind: AccountKind
    public let planType: String?
    /// Only the PRESENCE of an email claim is retained. The address itself is
    /// personal information the connector has no use for.
    public let hasEmail: Bool

    public static func decode(_ object: [String: Any]) -> CodexAccountReadResult? {
        let requiresOpenaiAuth = object["requiresOpenaiAuth"] as? Bool ?? false
        guard let account = object["account"] as? [String: Any] else {
            return CodexAccountReadResult(
                requiresOpenaiAuth: requiresOpenaiAuth, hasAccount: false,
                kind: .unknown, planType: nil, hasEmail: false
            )
        }
        let kind = AccountKind(rawValue: account["type"] as? String ?? "") ?? .unknown
        return CodexAccountReadResult(
            requiresOpenaiAuth: requiresOpenaiAuth,
            hasAccount: true,
            kind: kind,
            planType: account["planType"] as? String,
            hasEmail: (account["email"] as? String)?.isEmpty == false
        )
    }

    public static func decode(_ data: Data) -> CodexAccountReadResult? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return decode(object)
    }

    /// A signed-out CLI maps to `authenticationRequired`. The connector has no
    /// login path: it reports and stops, then retries on its next cycle in case
    /// the owner signs in through the CLI's own surface.
    public func state(
        hasCapacityWindows: Bool,
        observedAt: Date,
        now: Date,
        policy: SubscriptionRefreshPolicy = .codexAppServer
    ) -> SubscriptionConnectorState {
        guard hasAccount else {
            return requiresOpenaiAuth ? .authenticationRequired : .unavailable
        }
        return SubscriptionCapacityRules.state(
            hasWindows: hasCapacityWindows, observedAt: observedAt, now: now, policy: policy
        )
    }
}

public struct CodexRateWindow: Sendable, Equatable {
    public let usedPercent: Int
    public let windowDurationMinutes: Int?
    public let resetsAtEpochSeconds: Int?

    public init(usedPercent: Int, windowDurationMinutes: Int?, resetsAtEpochSeconds: Int?) {
        self.usedPercent = usedPercent
        self.windowDurationMinutes = windowDurationMinutes
        self.resetsAtEpochSeconds = resetsAtEpochSeconds
    }

    public var resetsAt: Date? {
        guard let resetsAtEpochSeconds else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(resetsAtEpochSeconds))
    }

    /// Range-guarded: a nonsense percentage degrades to "no window", never a
    /// clamp, never a crash. The same policy the rollout decoder already uses.
    public static func decode(_ object: [String: Any]) -> CodexRateWindow? {
        guard let used = numberValue(object["usedPercent"]),
              used.isFinite, (0...100).contains(used) else { return nil }
        let duration = numberValue(object["windowDurationMins"])
        let resets = numberValue(object["resetsAt"])
        return CodexRateWindow(
            usedPercent: Int(used.rounded()),
            windowDurationMinutes: duration.flatMap { value in
                guard value.isFinite, value >= 0, value <= 1_000_000 else { return nil }
                return Int(value)
            },
            resetsAtEpochSeconds: resets.flatMap { value in
                guard value.isFinite, abs(value) < 1e11 else { return nil }
                return Int(value)
            }
        )
    }
}

public struct CodexRateLimitSnapshot: Sendable, Equatable {
    public let limitID: String?
    public let limitName: String?
    public let planType: String?
    public let normalModelSlug: String?
    public let primary: CodexRateWindow?
    public let secondary: CodexRateWindow?
    public let spendControlReached: Bool?
    public let credits: SubscriptionCreditsSnapshot?

    public static func decode(_ object: [String: Any]) -> CodexRateLimitSnapshot {
        let credits = object["credits"] as? [String: Any]
        return CodexRateLimitSnapshot(
            limitID: normalizedID(object["limitId"] as? String),
            limitName: (object["limitName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            planType: object["planType"] as? String,
            normalModelSlug: (object["normalModelSlug"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            primary: (object["primary"] as? [String: Any]).flatMap(CodexRateWindow.decode),
            secondary: (object["secondary"] as? [String: Any]).flatMap(CodexRateWindow.decode),
            spendControlReached: object["spendControlReached"] as? Bool,
            credits: credits.map {
                SubscriptionCreditsSnapshot(
                    hasCredits: $0["hasCredits"] as? Bool ?? false,
                    unlimited: $0["unlimited"] as? Bool ?? false,
                    balance: $0["balance"] as? String
                )
            }
        )
    }

    /// Limit ids are bounded and lowercased: a provider may not turn the id into
    /// arbitrary or unbounded text, and id casing must not fork a lane.
    static func normalizedID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed.count <= 64,
              trimmed.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." })
        else { return nil }
        return trimmed
    }
}

public struct CodexRateLimitsReadResult: Sendable, Equatable {
    /// Digest of the documented `accountId`. The raw id is not retained.
    public let accountFingerprint: SubscriptionAccountFingerprint?
    public let planType: String?
    public let snapshot: CodexRateLimitSnapshot
    public let byLimitID: [String: CodexRateLimitSnapshot]
    public let credits: SubscriptionCreditsSnapshot?
    public let ordinaryUsageAllowed: Bool?

    public static func decode(_ data: Data) -> CodexRateLimitsReadResult? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return decode(object)
    }

    public static func decode(_ object: [String: Any]) -> CodexRateLimitsReadResult? {
        guard let rawSnapshot = object["rateLimits"] as? [String: Any] else { return nil }
        let snapshot = CodexRateLimitSnapshot.decode(rawSnapshot)
        var byLimitID: [String: CodexRateLimitSnapshot] = [:]
        if let raw = object["rateLimitsByLimitId"] as? [String: Any] {
            for (key, value) in raw {
                guard let id = CodexRateLimitSnapshot.normalizedID(key),
                      let entry = value as? [String: Any] else { continue }
                byLimitID[id] = CodexRateLimitSnapshot.decode(entry)
            }
        }
        return CodexRateLimitsReadResult(
            accountFingerprint: SubscriptionAccountFingerprint(
                appServerAccountID: object["accountId"] as? String
            ),
            planType: snapshot.planType ?? byLimitID["codex"]?.planType,
            snapshot: snapshot,
            byLimitID: byLimitID,
            credits: snapshot.credits,
            ordinaryUsageAllowed: object["ordinaryUsageAllowed"] as? Bool
        )
    }

    /// Every distinct snapshot: the main one plus the per-limit-id map, with the
    /// main snapshot's id as the fallback for the main entry.
    public var snapshots: [CodexRateLimitSnapshot] {
        var result = [snapshot]
        for (id, entry) in byLimitID.sorted(by: { $0.key < $1.key }) {
            if let mainID = snapshot.limitID, mainID == id, entry == snapshot { continue }
            result.append(entry)
        }
        return result
    }
}

/// `account/usage/read` — CONTEXT ONLY.
///
/// This is provider-recorded account-scope usage. It is not capacity, not a Plan
/// 2 fact, never summed with harness totals, and (absent a later owner decision)
/// never displayed. It exists here so the wire contract is fully decoded and
/// testable — and so the "never capacity" rule has a place to be enforced.
public struct CodexUsageReadResult: Sendable, Equatable {
    public static let isCapacityEvidence = false
    public var isCapacity: Bool { false }
    public var isLedgerFact: Bool { false }

    public let lifetimeTokens: Int64?
    public let peakDailyTokens: Int64?
    public let longestRunningTurnSeconds: Int64?
    public let currentStreakDays: Int64?
    public let longestStreakDays: Int64?
    public let dailyBucketCount: Int

    public static func decode(_ object: [String: Any]) -> CodexUsageReadResult? {
        guard let summary = object["summary"] as? [String: Any] else { return nil }
        let buckets = object["dailyUsageBuckets"] as? [Any]
        return CodexUsageReadResult(
            lifetimeTokens: int64Value(summary["lifetimeTokens"]),
            peakDailyTokens: int64Value(summary["peakDailyTokens"]),
            longestRunningTurnSeconds: int64Value(summary["longestRunningTurnSec"]),
            currentStreakDays: int64Value(summary["currentStreakDays"]),
            longestStreakDays: int64Value(summary["longestStreakDays"]),
            dailyBucketCount: buckets?.count ?? 0
        )
    }

    public static func decode(_ data: Data) -> CodexUsageReadResult? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return decode(object)
    }
}

// MARK: - Normalization

public enum CodexCapacityNormalizer {
    /// Normalizes one `account/rateLimits/read` result into the provider-defined,
    /// duration-keyed window collection. Every window keeps its own limit id and
    /// explicit duration; a window with no explicit duration is typed
    /// `providerDefined` rather than guessed into a positional slot.
    public static func windows(
        from result: CodexRateLimitsReadResult,
        observedAt: Date
    ) -> [SubscriptionCapacityWindow] {
        var windows: [SubscriptionCapacityWindow] = []
        for snapshot in result.snapshots {
            windows.append(contentsOf: Self.windows(from: snapshot, observedAt: observedAt))
        }
        return SubscriptionCapacityRules.mergeWindows(windows, [])
    }

    public static func windows(
        from snapshot: CodexRateLimitSnapshot,
        observedAt: Date
    ) -> [SubscriptionCapacityWindow] {
        let limitID = snapshot.limitID ?? ""
        var result: [SubscriptionCapacityWindow] = []
        for window in [snapshot.primary, snapshot.secondary] {
            guard let window else { continue }
            result.append(SubscriptionCapacityWindow(
                limitID: limitID,
                limitName: snapshot.limitName,
                durationMinutes: window.windowDurationMinutes,
                usedPercent: window.usedPercent,
                units: .percent,
                resetsAt: window.resetsAt,
                observedAt: observedAt
            ))
        }
        return result
    }

    /// `account/usage/read` can never produce capacity windows. This overload
    /// exists so the rule is executable rather than a comment.
    public static func windows(
        fromUsage usage: CodexUsageReadResult,
        observedAt: Date,
        authority: SubscriptionSourceAuthority
    ) -> [SubscriptionCapacityWindow] {
        _ = (usage, observedAt, authority)
        return []
    }

    public static func observation(
        rateLimits: CodexRateLimitsReadResult,
        initialize: CodexInitializeResult?,
        binaryMatchesPin: Bool,
        authority: SubscriptionSourceAuthority,
        now: Date,
        usage: CodexUsageReadResult? = nil
    ) -> SubscriptionCapacityObservation {
        _ = (initialize, usage)
        let windows = Self.windows(from: rateLimits, observedAt: now)
        let fingerprint = rateLimits.accountFingerprint
        let confidence: SubscriptionAccountConfidence = fingerprint == nil ? .unidentified : .identified
        let state: SubscriptionConnectorState
        if !binaryMatchesPin {
            state = .unsupported
        } else {
            state = SubscriptionCapacityRules.state(
                hasWindows: !windows.isEmpty,
                observedAt: now,
                now: now,
                policy: .codexAppServer
            )
        }
        return SubscriptionCapacityObservation(
            providerID: .codex,
            state: state,
            accountFingerprint: fingerprint,
            accountConfidence: confidence,
            planType: rateLimits.planType,
            windows: windows,
            credits: rateLimits.credits,
            sourceAuthority: authority,
            observedAt: now,
            refreshPolicy: .codexAppServer
        )
    }

    /// Maps a transport-level failure (child spawn failure, timeout, frame
    /// rejection, JSON-RPC error) to a typed state plus a bounded error code.
    public static func failureObservation(
        state: SubscriptionConnectorState,
        errorCode: String,
        authority: SubscriptionSourceAuthority,
        accountFingerprint: SubscriptionAccountFingerprint? = nil,
        now: Date
    ) -> SubscriptionCapacityObservation {
        SubscriptionCapacityObservation(
            providerID: .codex,
            state: state,
            accountFingerprint: accountFingerprint,
            accountConfidence: accountFingerprint == nil ? .unidentified : .identified,
            windows: [],
            sourceAuthority: authority,
            observedAt: now,
            lastSafeErrorCode: errorCode,
            refreshPolicy: .codexAppServer
        )
    }
}

// MARK: - Value helpers

func intValue(_ value: Any?) -> Int? {
    if let value = value as? Int { return value }
    if let value = value as? NSNumber { return value.intValue }
    if let value = value as? Double, value.isFinite, abs(value) < Double(Int.max) { return Int(value) }
    return nil
}

func int64Value(_ value: Any?) -> Int64? {
    if let value = value as? Int64 { return value }
    if let value = value as? NSNumber { return value.int64Value }
    if let value = value as? Double, value.isFinite, abs(value) < 9e18 { return Int64(value) }
    return nil
}

func numberValue(_ value: Any?) -> Double? {
    if let value = value as? Double { return value }
    if let value = value as? NSNumber { return value.doubleValue }
    if let value = value as? Int { return Double(value) }
    return nil
}
