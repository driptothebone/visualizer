import Foundation
import ClaudeVisualizerCore

/// One connector lane's driver: when to run, and how to run one bounded cycle.
///
/// Both lanes (Plan 5 Codex app-server, Plan 6 experimental GLM probe) are this
/// ONE type, and each holds exactly one `SubscriptionLaneBookkeeping` from Core
/// — so the attempt floor, the backoff ladder and the "never publish a partial
/// observation" rule are stated once for both lanes. The lanes differ only in
/// their connector and their `SubscriptionRefreshPolicy`.
@MainActor
private final class SubscriptionConnectorLane {
    struct CycleResult: Sendable {
        let state: SubscriptionConnectorState
        let observation: SubscriptionCapacityObservation?
        let receipt: SubscriptionConnectorReceipt?
    }

    /// The shared, Core-owned accounting. This class adds scheduling only.
    private var bookkeeping = SubscriptionLaneBookkeeping()
    private let policy: SubscriptionRefreshPolicy
    private var task: Task<CycleResult, Never>?

    // Read-only projections of the shared accounting: the lane driver exposes
    // state, it never keeps its own copy.
    var observation: SubscriptionCapacityObservation? { bookkeeping.observation }
    var receipt: SubscriptionConnectorReceipt? { bookkeeping.receipt }
    var lastAttemptAt: Date? { bookkeeping.lastAttemptAt }
    var lastFailureAt: Date? { bookkeeping.lastFailureAt }
    var consecutiveFailures: Int { bookkeeping.consecutiveFailures }
    var isInFlight: Bool { bookkeeping.isInFlight }

    init(policy: SubscriptionRefreshPolicy) {
        self.policy = policy
    }

    /// The observation the display layer should render, with freshness resolved
    /// against the caller's clock.
    func displayObservation(now: Date) -> SubscriptionCapacityObservation? {
        bookkeeping.displayObservation(now: now)
    }

    /// Runs at most one bounded read when the toggles and the cache/backoff
    /// policy allow it. Returns the decision either way.
    @discardableResult
    func refreshIfDue(
        toggles: SubscriptionConnectorToggles,
        providerVisible: Bool,
        now: Date,
        cycle: @escaping @Sendable () async -> CycleResult
    ) async -> SubscriptionConnectorToggleDecision {
        let decision = SubscriptionConnectorToggleRules.decide(
            toggles: toggles,
            providerVisible: providerVisible,
            lastObservation: bookkeeping.observation,
            lastAttemptAt: bookkeeping.lastAttemptAt,
            lastFailureAt: bookkeeping.lastFailureAt,
            now: now,
            sessionInFlight: bookkeeping.isInFlight,
            policy: policy,
            consecutiveFailures: bookkeeping.consecutiveFailures
        )
        guard decision.refreshesNow else { return decision }

        bookkeeping.beginAttempt(now: now)
        let task = Task { await cycle() }
        self.task = task
        let result = await task.value
        self.task = nil
        bookkeeping.commit(
            state: result.state,
            observation: result.observation,
            receipt: result.receipt,
            now: now
        )
        return decision
    }

    /// Stops any in-flight cycle. The child is killed and reaped inside the
    /// connector's own bounds, and no partial observation is committed.
    func cancel(_ cancelInFlight: @escaping @Sendable () async -> Void) {
        task?.cancel()
        Task { await cancelInFlight() }
        task = nil
        bookkeeping.endInFlight()
    }
}

/// Owns both capacity connectors' cycle state.
///
/// Deliberately has **no timer of its own**. Plan 5 requires SessionScanner to
/// remain the sole orchestrator, so the coordinator only answers "is a read due
/// right now?" when the scanner asks, on the cadence the scanner already runs.
/// Plan 6's 15-minute attempt floor therefore lives here rather than in a second
/// timer.
@MainActor
final class SubscriptionConnectorCoordinator {
    private let connector: CodexAppServerConnector
    private let glmConnector: GLMQuotaScanService
    private let kimiConnector: KimiQuotaScanService
    private let codexLane = SubscriptionConnectorLane(policy: .codexAppServer)
    private let glmLane = SubscriptionConnectorLane(policy: .glmExperimentalProbe)
    private let kimiLane = SubscriptionConnectorLane(policy: .kimiOptInProbe)

    init(
        connector: CodexAppServerConnector = CodexAppServerConnector(),
        glmConnector: GLMQuotaScanService = GLMQuotaScanService(),
        kimiConnector: KimiQuotaScanService = KimiQuotaScanService()
    ) {
        self.connector = connector
        self.glmConnector = glmConnector
        self.kimiConnector = kimiConnector
    }

    // MARK: Plan 5 — Codex app-server lane

    var latestObservation: SubscriptionCapacityObservation? { codexLane.observation }
    var latestReceipt: SubscriptionConnectorReceipt? { codexLane.receipt }
    var lastAttemptAt: Date? { codexLane.lastAttemptAt }
    var lastFailureAt: Date? { codexLane.lastFailureAt }
    var consecutiveFailures: Int { codexLane.consecutiveFailures }
    var isInFlight: Bool { codexLane.isInFlight }

    func displayObservation(now: Date) -> SubscriptionCapacityObservation? {
        codexLane.displayObservation(now: now)
    }

    @discardableResult
    func refreshIfDue(
        toggles: SubscriptionConnectorToggles,
        providerVisible: Bool,
        now: Date
    ) async -> SubscriptionConnectorToggleDecision {
        await codexLane.refreshIfDue(toggles: toggles, providerVisible: providerVisible, now: now) { [connector] in
            let outcome = await connector.refresh(now: now)
            return SubscriptionConnectorLane.CycleResult(
                state: outcome.state,
                observation: outcome.observation,
                receipt: outcome.receipt
            )
        }
    }

    // MARK: Plan 6 — experimental GLM quota lane

    var latestGLMObservation: SubscriptionCapacityObservation? { glmLane.observation }
    var latestGLMReceipt: SubscriptionConnectorReceipt? { glmLane.receipt }

    func displayGLMObservation(now: Date) -> SubscriptionCapacityObservation? {
        glmLane.displayObservation(now: now)
    }

    // MARK: Plan 14 — opt-in Kimi capacity lane

    var latestKimiObservation: SubscriptionCapacityObservation? { kimiLane.observation }
    var latestKimiReceipt: SubscriptionConnectorReceipt? { kimiLane.receipt }

    func displayKimiObservation(now: Date) -> SubscriptionCapacityObservation? {
        kimiLane.displayObservation(now: now)
    }

    /// ONE bounded GLM cycle. There is no provider-visibility gate here: the
    /// GLM capacity row has no provider section of its own, so the only things
    /// that can stop a read are the activity toggle, the one-time disclosure and
    /// the attempt floor.
    @discardableResult
    func refreshGLMIfDue(
        toggles: SubscriptionConnectorToggles,
        now: Date
    ) async -> SubscriptionConnectorToggleDecision {
        await glmLane.refreshIfDue(toggles: toggles, providerVisible: true, now: now) { [glmConnector] in
            let outcome = await glmConnector.refresh(now: now)
            return SubscriptionConnectorLane.CycleResult(
                state: outcome.state,
                observation: outcome.observation,
                receipt: outcome.receipt
            )
        }
    }

    /// ONE bounded Kimi cycle. There is no provider-visibility gate here: the
    /// Kimi capacity row has no provider section of its own, so the only things
    /// that can stop a read are the activity toggle, the one-time disclosure and
    /// the attempt floor.
    @discardableResult
    func refreshKimiIfDue(
        toggles: SubscriptionConnectorToggles,
        now: Date
    ) async -> SubscriptionConnectorToggleDecision {
        await kimiLane.refreshIfDue(toggles: toggles, providerVisible: true, now: now) { [kimiConnector] in
            let outcome = await kimiConnector.refresh(now: now)
            return SubscriptionConnectorLane.CycleResult(
                state: outcome.state,
                observation: outcome.observation,
                receipt: outcome.receipt
            )
        }
    }

    /// Stops any in-flight cycle (used when the scanner shuts down). All three
    /// children are killed and reaped inside their own connectors' bounds.
    func cancel() {
        codexLane.cancel { [connector] in await connector.cancelInFlight() }
        glmLane.cancel { [glmConnector] in await glmConnector.cancelInFlight() }
        kimiLane.cancel { [kimiConnector] in await kimiConnector.cancelInFlight() }
    }
}
