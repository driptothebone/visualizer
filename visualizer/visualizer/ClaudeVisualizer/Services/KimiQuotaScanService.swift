import Foundation
import ClaudeVisualizerCore

/// Plan 14 — one bounded, read-only capacity read from Kimi's fixed
/// first-party coding-plan usage endpoint.
///
/// What this type may do, and nothing else:
///   * start the pinned system interpreter as `/usr/bin/python3 -I -c <script>`
///     with exactly ONE positional argument — the canonical OpenCode data
///     directory — through the existing bounded `QuotaProcessBridge`;
///   * pass a minimal constructed environment (`HOME`, `PATH`, `LANG`,
///     `LC_ALL`) so no proxy variable, `PYTHONPATH`, provider base URL or
///     unrelated secret is inherited;
///   * receive only the child's small sanitized envelope and hand it to
///     `KimiCapacityNormalizer`, which owns every mapping and drift decision.
///
/// What it may NOT do: read, receive, hash, log, store or transmit the raw
/// Kimi Code key; receive the raw provider response; ask for a token refresh;
/// import, copy, rewrite, chmod, export or back up authentication state; use a
/// database, account table, keychain, environment variable or disk search as a
/// fallback credential source; retry, fall back to another domain, follow a
/// redirect, use a proxy or a cookie, or ask the provider to run a model.
///
/// This lane is the SECOND narrow credential exception the owner authorized
/// (2026-09-21), confined to Kimi and to the fixed first-party endpoint. It is
/// Kimi-specific on purpose: nothing here is a reusable credential-reading
/// framework, and the GLM lane's probe is untouched and unreachable from here.
actor KimiQuotaScanService {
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
            ? current.primary(.opencode).root.path : KimiQuotaProbe.canonicalDataDirectory(homeDirectory: homeDirectory))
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

        let arguments = KimiQuotaProbe.arguments(homeDirectory: homeDirectory, dataDirectory: dataDirectory)
        let environment = ["HOME": homeDirectory, "OPENCODE_DATA_HOME": dataDirectory]
        let data = await withTaskCancellationHandler {
            await Task.detached(priority: .utility) {
                QuotaProcessBridge.run(
                    executable: Self.interpreterPath,
                    arguments: arguments,
                    environment: environment,
                    timeout: DomainTiming.Kimi.quotaProcessTimeout,
                    // The lane's own declared stdout ceiling, passed explicitly:
                    // `DomainTiming.Kimi.processOutputMaxBytes` is the documented
                    // bound, and this is the call site that enforces it.
                    maximumOutputBytes: DomainTiming.Kimi.processOutputMaxBytes,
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

        guard let data, let envelope = KimiQuotaEnvelope.decode(data) else {
            // A missing, oversized, non-zero-exit or malformed child result is
            // parent-side `unavailable` — never a fabricated window.
            return failureOutcome(code: KimiQuotaErrorCode.childFailed, now: now)
        }

        let observation = KimiCapacityNormalizer.observation(envelope: envelope, now: now)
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
        let observation = KimiCapacityNormalizer.failure(state: .unavailable, code: code, now: now)
        return Outcome(
            state: observation.state,
            observation: observation,
            receipt: SubscriptionConnectorReceipt(observation: observation, binaryMatchesPin: true)
        )
    }
}
