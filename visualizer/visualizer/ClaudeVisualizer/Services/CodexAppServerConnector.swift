import CryptoKit
import Foundation
import ClaudeVisualizerCore

/// One bounded, read-only capacity read from the OFFICIAL Codex app-server.
///
/// What this type may do (Plan 5, Step 0 receipt of CLI 0.154.0):
///   * run the exact installed first-party binary, absolute path only, verified
///     against the pinned SHA-256 and version before anything is read;
///   * over `stdio://` (never a listener), in its own process group, with a
///     minimal constructed environment and hard frame/byte/time bounds;
///   * `initialize`, `initialized`, `account/read` (explicitly
///     `refreshToken: false`), `account/rateLimits/read` (explicitly
///     `excludeResetCreditDetails: true`).
///
/// What it may NOT do: read, copy, hash, print, log or transmit any credential
/// artifact; ask for a token refresh; log in or out; consume a reset credit;
/// read workspace messages; request provider model work. The app-server/CLI
/// owns authentication, and this connector issues no login, logout, refresh or
/// consume method at all.
///
/// Do NOT read `refreshToken: false` as "the CLI's login cannot change". In the
/// recorded Step 0 receipt the FIRST authenticated read of an ALREADY-EXPIRED
/// stored token made the app-server renew its own token and rewrite its own
/// stored login file (mode and size unchanged, bytes rotated). Starting this
/// first-party child therefore can trigger the CLI's own token maintenance; that
/// write is the CLI's, never this connector's, and the activation disclosure in
/// Settings states it before any child can start. With the connector off, no
/// Codex child runs and no such maintenance can be triggered. A signed-out login
/// reports `authenticationRequired` instead.
///
/// `account/usage/read` is deliberately NOT issued: it is account-scope context,
/// not capacity, and nothing in this plan displays or accounts for it.
actor CodexAppServerConnector {
    struct Outcome: Sendable {
        let state: SubscriptionConnectorState
        let observation: SubscriptionCapacityObservation?
        let receipt: SubscriptionConnectorReceipt?
        let binaryMatchesPin: Bool
        let cliVersion: String?
    }

    /// Documented read methods, in issue order. Ids are stable so a receipt and
    /// a failure can be attributed to exactly one method.
    private static let initializeID = 1
    private static let accountReadID = 2
    private static let rateLimitsReadID = 3

    private let homeDirectory: String
    private var cachedIdentity: (path: String, matchesPin: Bool, cliVersion: String?, hashedAt: Date)?
    /// Set when the app asks for the cycle to stop; observed by the bounded read
    /// loop, which kills and reaps the child's process group.
    private var cancellation: BoundedStdioCancellation?

    private let codexHome: String
    init(homeDirectory: String? = nil, registry: SourceRegistry = .current) {
        self.homeDirectory = homeDirectory ?? registry.homeURL.path
        self.codexHome = homeDirectory.map { SourceRegistry(environment: [:], homeURL: URL(fileURLWithPath: $0)).primary(.codex).root.path } ?? registry.primary(.codex).root.path
    }

    // MARK: Binary identity

    /// Resolves the installed first-party binary to an ABSOLUTE path through the
    /// trusted-path rules (never a PATH lookup), then verifies its digest
    /// against the Step 0 pin. The digest is cached for hours: it is a
    /// one-time-per-launch cost, not a per-cycle one.
    func verifiedBinary(now: Date) -> (path: String, matchesPin: Bool, cliVersion: String?)? {
        if let cachedIdentity,
           now.timeIntervalSince(cachedIdentity.hashedAt) < DomainTiming.Codex.appServerBinaryHashCacheTTL {
            return (cachedIdentity.path, cachedIdentity.matchesPin, cachedIdentity.cliVersion)
        }
        guard let path = Self.resolveInstalledBinary(homeDirectory: homeDirectory, codexHome: codexHome) else {
            return nil
        }
        let digest = Self.sha256(ofFileAt: path)
        let matches = digest == CodexAppServerProtocol.pinnedExecutableSHA256
        cachedIdentity = (path, matches, nil, now)
        return (path, matches, nil)
    }

    /// The trusted first-party locations, resolved to their real executable.
    static func resolveInstalledBinary(homeDirectory: String, codexHome: String? = nil) -> String? {
        let root = codexHome ?? SourceRegistry(environment: [:], homeURL: URL(fileURLWithPath: homeDirectory)).primary(.codex).root.path
        let candidates = [
            "\(homeDirectory)/.local/bin/codex",
            "\(root)/packages/standalone/current/bin/codex",
        ]
        for candidate in candidates {
            let resolved = URL(fileURLWithPath: candidate)
                .standardizedFileURL
                .resolvingSymlinksInPath()
                .path
            if FileManager.default.isExecutableFile(atPath: resolved),
               CodexProcessIdentityRules.isTrustedExecutablePath(resolved, homeDirectory: homeDirectory, codexHome: root) {
                return resolved
            }
        }
        return nil
    }

    private static func sha256(ofFileAt path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = (try? handle.read(upToCount: 4 << 20)) ?? nil
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Read cycle

    /// Cancels an in-flight cycle: the read loop stops at its next tick, kills the
    /// child's process group and reaps it.
    func cancelInFlight() {
        cancellation?.cancel()
    }

    func refresh(now: Date) async -> Outcome {
        guard let binary = verifiedBinary(now: now) else {
            return failureOutcome(state: .unavailable, code: "binaryUnavailable", matchesPin: false, now: now)
        }
        guard binary.matchesPin else {
            // Identity drift is the DESIGNED unsupported outcome: a new CLI needs
            // its own Step 0 receipt before it may be read.
            return failureOutcome(state: .unsupported, code: "binaryIdentityDrift", matchesPin: false, now: now)
        }
        guard let spec = QuotaProcessBridge.boundedStdioSpec(
            executable: binary.path,
            arguments: ["app-server", "--listen", CodexAppServerProtocol.listenerDescription],
            homeDirectory: homeDirectory, codexHome: codexHome
        ) else {
            return failureOutcome(state: .unsupported, code: "binaryNotAbsolute", matchesPin: true, now: now)
        }

        let cancellation = BoundedStdioCancellation()
        self.cancellation = cancellation
        defer { self.cancellation = nil }
        let session = await withTaskCancellationHandler {
            await Task.detached(priority: .utility) {
                Self.runReadSession(spec: spec, cancellation: cancellation)
            }.value
        } onCancel: {
            cancellation.cancel()
        }
        if cancellation.isCancelled {
            return failureOutcome(state: .unavailable, code: "cancelled", matchesPin: true, now: now)
        }

        switch session {
        case .failure(let state, let code):
            return failureOutcome(state: state, code: code, matchesPin: true, now: now)
        case .success(let initialize, let account, let limits, let version):
            let matchesVersion = version == CodexAppServerProtocol.pinnedCLIVersion
            guard matchesVersion else {
                return failureOutcome(state: .unsupported, code: "cliVersionDrift", matchesPin: true, now: now)
            }
            guard let limits else {
                return failureOutcome(state: .unavailable, code: "rateLimitsUnavailable", matchesPin: true, now: now)
            }
            if let account, account.hasAccount == false {
                let state = account.state(hasCapacityWindows: false, observedAt: now, now: now)
                return ObservationOutcome(
                    state: state,
                    observation: CodexCapacityNormalizer.failureObservation(
                        state: state,
                        errorCode: state == .authenticationRequired ? "authenticationRequired" : "accountUnavailable",
                        authority: .officialAppServer,
                        now: now
                    ),
                    matchesPin: true,
                    version: version
                ).outcome
            }
            let observation = CodexCapacityNormalizer.observation(
                rateLimits: limits,
                initialize: initialize,
                binaryMatchesPin: true,
                authority: .officialAppServer,
                now: now
            )
            return ObservationOutcome(
                state: observation.state,
                observation: observation,
                matchesPin: true,
                version: version
            ).outcome
        }
    }

    private struct ObservationOutcome {
        let state: SubscriptionConnectorState
        let observation: SubscriptionCapacityObservation
        let matchesPin: Bool
        let version: String?

        var outcome: Outcome {
            Outcome(
                state: state,
                observation: observation,
                receipt: SubscriptionConnectorReceipt(
                    observation: observation,
                    binaryMatchesPin: matchesPin,
                    initializeVersion: version
                ),
                binaryMatchesPin: matchesPin,
                cliVersion: version
            )
        }
    }

    private func failureOutcome(
        state: SubscriptionConnectorState,
        code: String,
        matchesPin: Bool,
        now: Date
    ) -> Outcome {
        let observation = CodexCapacityNormalizer.failureObservation(
            state: state,
            errorCode: code,
            authority: .officialAppServer,
            now: now
        )
        return Outcome(
            state: state,
            observation: observation,
            receipt: SubscriptionConnectorReceipt(
                observation: observation,
                binaryMatchesPin: matchesPin,
                initializeVersion: nil
            ),
            binaryMatchesPin: matchesPin,
            cliVersion: nil
        )
    }

    // MARK: Bounded session

    private enum SessionResult: Sendable {
        case success(
            initialize: CodexInitializeResult?,
            account: CodexAccountReadResult?,
            limits: CodexRateLimitsReadResult?,
            version: String?
        )
        case failure(state: SubscriptionConnectorState, code: String)
    }

    /// The whole conversation, synchronously and bounded. This runs off the actor
    /// executor: a wedged CLI can hold this thread but never the app's.
    private static func runReadSession(
        spec: BoundedStdioChildSpec,
        cancellation: BoundedStdioCancellation
    ) -> SessionResult {
        let child = BoundedStdioChild(spec: spec)
        child.start()
        if let startFailure = child.startFailure {
            return .failure(state: .failed, code: startFailure)
        }

        var sequence = CodexAppServerFrameSequence()
        var results: [Int: Data] = [:]
        var errors: [Int: Int?] = [:]
        let sessionDeadline = Date().addingTimeInterval(CodexAppServerProtocol.sessionTimeout)

        func deadline(_ bound: TimeInterval) -> Date {
            min(sessionDeadline, Date().addingTimeInterval(bound))
        }

        func pump(until stop: (() -> Bool), bound: TimeInterval) -> CodexAppServerState {
            let limit = deadline(bound)
            while Date() < limit {
                if cancellation.isCancelled || Task.isCancelled {
                    child.cancel(grace: CodexAppServerProtocol.cancellationGrace)
                    return .cancelled
                }
                let frames = sequence.append(child.readAvailable(timeout: 0.05))
                for frame in frames {
                    switch frame.kind {
                    case .response:
                        if let id = frame.id { results[id] = frame.resultJSON ?? Data() }
                    case .error:
                        if let id = frame.id { errors[id] = frame.errorCode }
                    case .notification, .serverRequest:
                        // Notifications are typed and ignored (`account/
                        // rateLimits/updated` is a sparse rolling update that
                        // this connector does not need); a server-initiated
                        // request is never answered, because issuing an approval
                        // is not something a capacity read may do.
                        break
                    }
                }
                if stop() { return .ready }
            }
            return sequence.hasRejected ? .rejected : .timedOut
        }

        // 1. initialize
        _ = child.write(CodexAppServerProtocol.initializeRequest(
            id: initializeID, clientName: "visualizer", clientVersion: "\(SubscriptionConnectorVersion.current)"
        ))
        switch pump(until: { results[initializeID] != nil || errors[initializeID] != nil },
                    bound: CodexAppServerProtocol.initializeTimeout) {
        case .ready:
            break
        case .cancelled:
            return .failure(state: .disabled, code: "cancelled")
        case .rejected:
            _ = child.finish(deadline: deadline(0.2), grace: CodexAppServerProtocol.cancellationGrace)
            return .failure(state: .failed, code: "frameRejected")
        case .timedOut:
            child.cancel(grace: CodexAppServerProtocol.cancellationGrace)
            return .failure(state: .failed, code: "initializeTimeout")
        }
        if let code = errors[initializeID] {
            child.cancel(grace: CodexAppServerProtocol.cancellationGrace)
            return .failure(
                state: CodexAppServerErrorRules.state(forErrorCode: code),
                code: CodexAppServerErrorRules.lastSafeErrorCode(forErrorCode: code)
            )
        }
        let initialize = results[initializeID].flatMap(CodexInitializeResult.decode)
        let version = initialize?.reportedVersion
        guard let initialize, initialize.matchesPinnedVersion(CodexAppServerProtocol.pinnedCLIVersion) else {
            child.cancel(grace: CodexAppServerProtocol.cancellationGrace)
            return .failure(state: .unsupported, code: "cliVersionDrift")
        }

        _ = child.write(CodexAppServerProtocol.initializedNotification())

        // 2. account/read — refreshToken explicitly false.
        _ = child.write(CodexAppServerProtocol.accountReadRequest(id: accountReadID))
        // 3. account/rateLimits/read — reset-credit details explicitly excluded.
        _ = child.write(CodexAppServerProtocol.rateLimitsReadRequest(id: rateLimitsReadID))

        let bothReadsDone: () -> Bool = {
            (results[accountReadID] != nil || errors[accountReadID] != nil)
                && (results[rateLimitsReadID] != nil || errors[rateLimitsReadID] != nil)
        }
        switch pump(until: bothReadsDone, bound: CodexAppServerProtocol.requestTimeout) {
        case .ready:
            break
        case .cancelled:
            return .failure(state: .disabled, code: "cancelled")
        case .rejected:
            _ = child.finish(deadline: deadline(0.2), grace: CodexAppServerProtocol.cancellationGrace)
            return .failure(state: .failed, code: "frameRejected")
        case .timedOut:
            child.cancel(grace: CodexAppServerProtocol.cancellationGrace)
            return .failure(state: .failed, code: "readTimeout")
        }

        if let code = errors[rateLimitsReadID] {
            _ = child.finish(deadline: deadline(0.2), grace: CodexAppServerProtocol.cancellationGrace)
            return .failure(
                state: CodexAppServerErrorRules.state(forErrorCode: code),
                code: CodexAppServerErrorRules.lastSafeErrorCode(forErrorCode: code)
            )
        }

        // A short bounded drain: if the CLI volunteers `account/rateLimits/
        // updated` for this connection, it is already in `results`; nothing here
        // waits on a stream that has nothing to say.
        _ = pump(until: { false }, bound: DomainTiming.Codex.appServerNotificationDrain)
        _ = child.finish(deadline: deadline(0.2), grace: CodexAppServerProtocol.cancellationGrace)

        let account = results[accountReadID].flatMap(CodexAccountReadResult.decode)
        let limits = results[rateLimitsReadID].flatMap(CodexRateLimitsReadResult.decode)
        return .success(initialize: initialize, account: account, limits: limits, version: version)
    }

    private enum CodexAppServerState {
        case ready
        case timedOut
        case rejected
        case cancelled
    }
}
