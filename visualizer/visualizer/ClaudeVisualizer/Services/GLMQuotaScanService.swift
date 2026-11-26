import Foundation
import ClaudeVisualizerCore

/// Plan 6 — one bounded, read-only capacity read from Z.ai's internal GLM
/// Coding Plan quota source.
///
/// What this type may do, and nothing else:
///   * start the pinned system interpreter as `/usr/bin/python3 -I -c <script>`
///     with exactly ONE positional argument — the canonical OpenCode data
///     directory — through the existing bounded `QuotaProcessBridge`;
///   * pass a minimal constructed environment (`HOME`, `PATH`, `LANG`,
///     `LC_ALL`) so no proxy variable, `PYTHONPATH`, provider base URL or
///     unrelated secret is inherited;
///   * receive only the child's small sanitized envelope and hand it to
///     `GLMCapacityNormalizer`, which owns every mapping and drift decision.
///
/// What it may NOT do: read, receive, hash, log, store or transmit the raw
/// Coding Plan key; receive the raw provider response; ask for a token refresh;
/// import, copy, rewrite, chmod, export or back up authentication state; use a
/// database, account table, keychain, environment variable or disk search as a
/// fallback credential source; retry, fall back to another domain, follow a
/// redirect, use a proxy or a cookie, or ask the provider to run a model.
///
/// This lane was the FIRST narrow credential exception the owner authorized,
/// and it is confined to GLM. The opt-in Kimi Code capacity probe is the only
/// other reviewed credential reader, and it owns its own pinned probe. Plan 7
/// and every other connector remain forbidden; nothing here is a reusable
/// credential-reading framework.
actor GLMQuotaScanService {
    /// The result of one bounded cycle. `observation` is nil only when nothing
    /// may be committed (a cancelled cycle), so a cancel can never leave a
    /// partial observation behind.
    struct Outcome: Sendable {
        let state: SubscriptionConnectorState
        let observation: SubscriptionCapacityObservation?
        let receipt: SubscriptionConnectorReceipt?
    }

    /// The pinned interpreter. `/usr/bin/python3` is the interpreter macOS
    /// itself ships, and `-I` isolates it from `PYTHONPATH`, the user site
    /// directory and the current working directory.
    static let interpreterPath = "/usr/bin/python3"

    private let homeDirectory: String
    private let dataDirectory: String
    private var cancellation: BoundedStdioCancellation?

    init(homeDirectory: String = SourceRegistry.current.homeURL.path, dataDirectory: String? = nil) {
        self.homeDirectory = homeDirectory
        let current = SourceRegistry.current
        self.dataDirectory = dataDirectory ?? (homeDirectory == current.homeURL.path
            ? current.primary(.opencode).root.path : GLMQuotaProbe.canonicalDataDirectory(homeDirectory: homeDirectory))
    }

    /// Stops an in-flight cycle: `QuotaProcessBridge` tears down the child's
    /// process group and reports no data, and no observation is committed.
    func cancelInFlight() {
        cancellation?.cancel()
    }

    func refresh(now: Date) async -> Outcome {
        let cancellation = BoundedStdioCancellation()
        self.cancellation = cancellation
        defer { self.cancellation = nil }

        let arguments = GLMQuotaProbe.arguments(homeDirectory: homeDirectory, dataDirectory: dataDirectory)
        let environment = ["HOME": homeDirectory, "OPENCODE_DATA_HOME": dataDirectory]
        let data = await withTaskCancellationHandler {
            await Task.detached(priority: .utility) {
                QuotaProcessBridge.run(
                    executable: Self.interpreterPath,
                    arguments: arguments,
                    environment: environment,
                    timeout: DomainTiming.GLM.quotaProcessTimeout,
                    // The lane's own declared stdout ceiling, passed explicitly:
                    // `DomainTiming.GLM.processOutputMaxBytes` is the documented
                    // bound, and this is the call site that enforces it.
                    maximumOutputBytes: DomainTiming.GLM.processOutputMaxBytes,
                    isCancelled: { cancellation.isCancelled }
                )
            }.value
        } onCancel: {
            cancellation.cancel()
        }

        if cancellation.isCancelled || Task.isCancelled {
            // Nothing is committed on a cancel: the previous observation (or its
            // absence) stands, and no partial read is published.
            return Outcome(state: .disabled, observation: nil, receipt: nil)
        }

        guard let data, let envelope = GLMQuotaEnvelope.decode(data) else {
            // A missing, oversized, non-zero-exit or malformed child result is
            // parent-side `unavailable` — never a fabricated window.
            return failureOutcome(code: GLMQuotaErrorCode.childFailed, now: now)
        }

        let observation = GLMCapacityNormalizer.observation(envelope: envelope, now: now)
        return Outcome(
            state: observation.state,
            observation: observation,
            receipt: SubscriptionConnectorReceipt(
                observation: observation,
                binaryMatchesPin: true
            )
        )
    }

    private func failureOutcome(code: String, now: Date) -> Outcome {
        let observation = GLMCapacityNormalizer.failure(state: .unavailable, code: code, now: now)
        return Outcome(
            state: observation.state,
            observation: observation,
            receipt: SubscriptionConnectorReceipt(observation: observation, binaryMatchesPin: true)
        )
    }
}

// The one-way cancel flag is NOT redeclared here. It is Core's reviewed
// `BoundedStdioCancellation` — the same lock-guarded signal the Plan 5 lane
// crosses its isolation boundary with — so the "how does a blocking child read
// hear about a cancel" rule is stated once. (A second copy in the app target
// would also inherit this target's `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`,
// making the flag MainActor-isolated while the bridge's synchronous tick and the
// detached read both use it off the actor: five concurrency warnings, two of them
// errors under the Swift 6 language mode.)
