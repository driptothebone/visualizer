import ClaudeVisualizerCore
import Foundation

/// The app-owned coordinator for per-API-provider monthly USD budgets.
///
/// What it is:
///  - The one app-side owner of the budget settings file
///    (`UsageProviderBudgetStoreService`), presented to Settings and to the
///    Usage reports section.
///  - An `@Observable` holder of the loaded settings so SwiftUI tracks changes
///    directly — no `@State` mirror, no polling.
///
/// What it deliberately is NOT:
///  - No network call, no provider API, no account id and no secret: a budget
///    is a local integer limit keyed by a normalized provider route.
///  - No silent recovery: an unreadable budget file is surfaced as
///    `stateNeedsAttention` and edits are refused until the owner resolves it.
///    Nothing is ever quietly reset to empty.
@Observable
@MainActor
final class UsageProviderBudgetCoordinator {
    static let shared = UsageProviderBudgetCoordinator()

    /// The loaded settings; empty defaults until a file exists.
    private(set) var settings: UsageProviderBudgetSettings?
    /// Why the settings are not usable, when they are not. Absent is NOT a
    /// failure — it is the default-off posture.
    private(set) var unreadableReason: String?
    private(set) var lastSaveFailedReason: String?
    private(set) var lastSaveReceipt: UsageProviderBudgetSaveReceipt?
    enum CurrentMonthSpendEvidence: Equatable, Sendable {
        case loading
        case matched(actualDisplay: String)
        case noMatchingActualSpend
        case unavailable
    }
    private(set) var currentMonthSpendByRoute: [String: CurrentMonthSpendEvidence] = [:]

    let store: UsageProviderBudgetStoreService

    /// Whether the file exists on disk. False is the default-off posture.
    var isConfigured: Bool { store.exists }

    /// True when a stored file exists but could not be read or validated.
    var stateNeedsAttention: Bool { unreadableReason != nil }

    /// The budgets as loaded (empty when nothing is stored).
    var budgets: [UsageProviderBudget] { settings?.budgets ?? [] }

    init(store: UsageProviderBudgetStoreService? = nil) {
        // Built here rather than as a default argument, which would run
        // outside the main actor.
        let store = store ?? UsageProviderBudgetStoreService()
        self.store = store
        reload()
        if store.isLiveURL { refreshCurrentMonthSpend() }
    }

    /// Re-reads the file from disk. Called at init and after each edit, so a
    /// surface always renders what is actually stored.
    func reload() {
        unreadableReason = nil
        switch store.load() {
        case .absent:
            settings = try? UsageProviderBudgetSettings(budgets: [])
        case .loaded(let loaded):
            settings = loaded
        case .unreadable(let reason):
            settings = nil
            unreadableReason = reason
        }
    }

    /// Adds or replaces the budget for one provider route, persists it and
    /// reloads. Returns false (with the reason surfaced) when the edit was
    /// refused: unreadable state, invalid input or an unwritable file.
    @discardableResult
    func setBudget(providerRouteID: String, monthlyLimitMicroUSD: Int64?) -> Bool {
        lastSaveFailedReason = nil
        lastSaveReceipt = nil
        guard !stateNeedsAttention else {
            lastSaveFailedReason = unreadableReason
            return false
        }
        guard let current = settings ?? (try? UsageProviderBudgetSettings(budgets: [])) else {
            lastSaveFailedReason = "budget_state_invalid"
            return false
        }
        do {
            let next = try current.replacing(providerRouteID: providerRouteID, monthlyLimitMicroUSD: monthlyLimitMicroUSD)
            try store.save(next)
            let normalized = try UsageProviderBudget(
                providerRouteID: providerRouteID,
                monthlyLimitMicroUSD: monthlyLimitMicroUSD ?? 0
            ).providerRouteID
            guard case let .loaded(readBack) = store.load() else {
                lastSaveFailedReason = "budget_readback_unavailable"
                reload()
                return false
            }
            let persisted = readBack.budget(forProviderRoute: normalized)
            let verified = monthlyLimitMicroUSD.map {
                persisted?.monthlyLimitMicroUSD == $0
            } ?? (persisted == nil)
            guard verified else {
                lastSaveFailedReason = "budget_readback_mismatch"
                reload()
                return false
            }
            settings = readBack
            unreadableReason = nil
            lastSaveReceipt = UsageProviderBudgetSaveReceipt(
                action: monthlyLimitMicroUSD == nil ? .removed : .saved,
                providerRouteID: normalized,
                monthlyLimitMicroUSD: monthlyLimitMicroUSD,
                savedAt: Date(),
                verifiedReadBack: true
            )
            if store.isLiveURL { refreshCurrentMonthSpend() }
            return true
        } catch let error as UsageProviderBudgetError {
            lastSaveFailedReason = String(describing: error)
            return false
        } catch {
            lastSaveFailedReason = "budget_state_unwritable"
            return false
        }
    }

    /// Removes the budget for one provider route. Returns true when the file
    /// no longer names that route afterwards, including when the file itself
    /// becomes empty (an emptied settings file is still written — it is the
    /// truthful record that the owner turned budgets off).
    @discardableResult
    func removeBudget(providerRouteID: String) -> Bool {
        setBudget(providerRouteID: providerRouteID, monthlyLimitMicroUSD: nil)
    }

    /// The budget for a provider route, if one is configured.
    func budget(forProviderRoute route: String) -> UsageProviderBudget? {
        settings?.budget(forProviderRoute: route)
    }

    func currentMonthSpendEvidence(forProviderRoute route: String) -> CurrentMonthSpendEvidence? {
        guard let normalized = try? UsageProviderBudget(
            providerRouteID: route,
            monthlyLimitMicroUSD: 0
        ).providerRouteID else { return nil }
        return currentMonthSpendByRoute[normalized]
    }

    /// Reads the current month from the ledger off-main and runs the same pure
    /// provider-route matcher as Usage Reports. Absence is stated as no match;
    /// an unreadable ledger is unavailable, never a fabricated $0.
    func refreshCurrentMonthSpend() {
        let configured = budgets
        guard !configured.isEmpty else {
            currentMonthSpendByRoute = [:]
            return
        }
        currentMonthSpendByRoute = Dictionary(
            uniqueKeysWithValues: configured.map { ($0.providerRouteID, .loading) }
        )
        let now = Date()
        let ledgerPath = UsageReportCoordinator.liveLedgerPath
        let measurementSources = UsageReportCoordinator.measurementSources
        let localScope = UsageReportCoordinator.localReportScope

        let work = Task.detached(priority: .utility) {
            guard let period = UsageReportPeriod.containing(now, grain: .month) else {
                return Dictionary(
                    uniqueKeysWithValues: configured.map {
                        ($0.providerRouteID, CurrentMonthSpendEvidence.unavailable)
                    }
                )
            }
            let source = UsageReportLedgerSource(
                ledgerPath: ledgerPath,
                measurementSources: measurementSources,
                billing: UsageBillingSelection(scope: .api, includesUnknownBucket: false)
            )
            do {
                let model = try source.readModel(
                    scope: localScope,
                    period: period,
                    now: now
                )
                let providerRows = model.sections.first { $0.dimension == .provider }?.rows ?? []
                let matches = UsageReportsPresentation.budgetRows(
                    budgets: configured,
                    providerRows: providerRows
                )
                var result = Dictionary(
                    uniqueKeysWithValues: configured.map {
                        ($0.providerRouteID, CurrentMonthSpendEvidence.noMatchingActualSpend)
                    }
                )
                for match in matches {
                    result[match.providerRouteID] = .matched(actualDisplay: match.actualDisplay)
                }
                return result
            } catch {
                return Dictionary(
                    uniqueKeysWithValues: configured.map {
                        ($0.providerRouteID, CurrentMonthSpendEvidence.unavailable)
                    }
                )
            }
        }

        Task { [weak self] in
            self?.currentMonthSpendByRoute = await work.value
        }
    }
}
