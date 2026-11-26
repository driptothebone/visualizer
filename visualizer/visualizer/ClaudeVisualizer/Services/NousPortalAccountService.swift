import Foundation
import Observation
import ClaudeVisualizerCore

/// Nous Portal balance + per-profile spend (s131, F-126). The balance comes
/// from Hermes' own account read, run in the Visualizer-only sign-in home
/// (`NousPortalLogin`); Visualizer never holds, reads or refreshes the token.
/// Spend comes from the usage ledger's `nous-portal` route.
@MainActor
@Observable
final class NousPortalAccountCoordinator {
    static let shared = NousPortalAccountCoordinator()

    enum SignInState: Equatable {
        /// Not checked yet this launch.
        case unknown
        case signedOut
        case signedIn
        /// Signed in once; Hermes could not renew the sign-in.
        case expired
    }

    private(set) var signInState: SignInState = .unknown
    private(set) var balance: NousPortalBalanceObservation?
    private(set) var usageWindow: NousUsageWindowObservation?
    private(set) var isRefreshing = false
    /// Plain-language reason the latest balance read failed, if it did.
    private(set) var message: String?
    private var lastAttemptAt: Date?

    /// Profiles with Nous spend this month (or week), from the ledger.
    private(set) var spends: [NousPortalProfileSpend] = []
    private(set) var spendUnavailable = false
    private var spendLastAttemptAt: Date?
    private var isRefreshingSpend = false

    private let homeDirectory: String

    private init(homeDirectory: String = SourceRegistry.current.homeURL.path) {
        self.homeDirectory = homeDirectory
        // Cheap, local: whether a sign-in exists decides whether the row
        // shows before its first read; the ledger spend decides it too.
        let hasSignIn = FileManager.default.fileExists(
            atPath: (NousPortalLogin.homeDirectory(homeDirectory: homeDirectory) as NSString)
                .appendingPathComponent("auth.json")
        )
        signInState = hasSignIn ? .unknown : .signedOut
        refreshSpend()
    }

    /// The dashboard row shows once there is a sign-in or any Nous spend.
    var hasSomethingToShow: Bool {
        signInState != .signedOut || balance != nil || usageWindow?.hasContent == true || !spends.isEmpty
    }

    var loginHome: String { NousPortalLogin.homeDirectory(homeDirectory: homeDirectory) }

    /// Reads the balance through Hermes (off the main actor; up to ~40s when
    /// Hermes has to renew the sign-in first).
    func refresh() {
        guard !isRefreshing else { return }
        guard SourceRegistry.current.hermesRuntime != nil else {
            lastAttemptAt = Date()
            usageWindow = NousUsageWindowRetention.applying(.unavailable, to: usageWindow)
            message = "Hermes runtime not found"
            return
        }
        lastAttemptAt = Date()
        isRefreshing = true
        let home = homeDirectory
        let loginHome = loginHome
        Task {
            let outcome = await Task.detached(priority: .utility) {
                Self.runProbe(homeDirectory: home, loginHome: loginHome)
            }.value
            isRefreshing = false
            usageWindow = NousUsageWindowRetention.applying(outcome, to: usageWindow)
            switch outcome {
            case .balance(let observation):
                balance = observation
                signInState = .signedIn
                message = nil
            case .usageWindow:
                balance = nil
                signInState = .signedIn
                message = nil
            case .signedOut:
                balance = nil
                signInState = .signedOut
                message = nil
            case .signInExpired:
                signInState = .expired
                message = "The Nous sign-in has expired. Sign in again (Settings › Appearance › Nous Portal)."
            case .unavailable:
                // Keep the last good reading; say why the new one is missing.
                message = "Couldn't reach Nous Portal. Trying again in 15 minutes."
            }
        }
    }

    /// Re-reads this month's Nous spend per Hermes profile from the ledger.
    func refreshSpend() {
        guard !isRefreshingSpend else { return }
        spendLastAttemptAt = Date()
        isRefreshingSpend = true
        let ledgerPath = UsageReportCoordinator.liveLedgerPath
        let sources = UsageReportCoordinator.measurementSources
        Task {
            let result = await Task.detached(priority: .utility) {
                try? NousPortalSpendRules.readSpends(ledgerPath: ledgerPath, measurementSources: sources, now: Date())
            }.value
            isRefreshingSpend = false
            if let result {
                spends = result
                spendUnavailable = false
            } else {
                spendUnavailable = true
            }
        }
    }

    /// Safe on every appearance/tick: the balance reads at most every 15
    /// minutes (while signed out, only the cheap file check runs, still
    /// throttled), the ledger spend at most every 5.
    func refreshIfStale(now: Date = Date()) {
        if !isRefreshing, OpenRouterRefreshRules.shouldRefreshAutomatically(
            credentialStored: true,
            isRefreshing: isRefreshing,
            lastAttemptAt: lastAttemptAt,
            now: now
        ) {
            refresh()
        }
        if !isRefreshingSpend, spendLastAttemptAt.map({ now.timeIntervalSince($0) >= 300 }) ?? true {
            refreshSpend()
        }
    }

    /// Runs Hermes' account read in the sign-in home with a minimal
    /// environment. Hermes missing or a timeout reads as unavailable.
    nonisolated private static func runProbe(homeDirectory: String, loginHome: String) -> NousPortalProbeOutcome {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: (loginHome as NSString).appendingPathComponent("auth.json")) else {
            return .signedOut
        }
        guard let runtime = SourceRegistry.current.hermesRuntime else { return .unavailable }
        let python = runtime.appendingPathComponent("venv/bin/python").path
        guard fileManager.isExecutableFile(atPath: python) else { return .unavailable }
        guard let data = QuotaProcessBridge.run(
            executable: python,
            arguments: NousPortalBalanceProbe.arguments,
            environment: ["HERMES_HOME": loginHome, "HOME": homeDirectory, "HERMES_RUNTIME": runtime.path],
            timeout: NousPortalBalanceProbe.timeout,
            maximumOutputBytes: NousPortalBalanceProbe.maximumOutputBytes
        ) else { return .unavailable }
        return NousPortalProbeParser.parse(data, observedAt: Date())
    }
}
