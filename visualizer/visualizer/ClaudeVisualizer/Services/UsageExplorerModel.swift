import Foundation
import ClaudeVisualizerCore

/// #211: what the Usage reports breakdown shows: one range of the ledger held
/// in memory, the rows opened so far, and the search.
///
/// The ledger is read once per range, read-only and off the main thread.
/// Opening a row, searching and sorting add up what was read; they also run
/// off the main thread, and only the newest request may publish.
@Observable @MainActor
final class UsageExplorerModel {
    /// The rows on screen for the current selection and search.
    private(set) var page: UsageDrilldownPage?
    private(set) var rows: [UsageReportDimension: [UsageDrilldownRow]] = [:]
    private(set) var labels: UsageDrilldownLabels?
    /// The range `page` belongs to; an older one stays while the next loads.
    private(set) var range: UsageDrilldownRange?
    private(set) var days: (from: String, to: String)?
    var period: UsageReportPeriod? { if case .period(let period) = range { return period } else { return nil } }
    /// Headline and billing split of the whole range (dates and all time).
    private(set) var details: UsageReportDetails?
    private(set) var isLoading = false
    /// What is being read, or was read last.
    private(set) var requested: UsageDrilldownRange?
    /// The rows on screen belong to another range than the one asked for.
    var isStale: Bool { range != nil && range != requested }
    private(set) var failure: String?
    /// The page number per list.
    private(set) var pageNumbers: [UsageReportDimension: Int] = [:]

    private(set) var filter: UsageDrilldownFilter
    var query = "" { didSet { if query != oldValue { pageNumbers = [:]; refresh() } } }
    var order = UsageDrilldownOrder.price { didSet { if order != oldValue { pageNumbers = [:]; refresh() } } }
    var scope: UsageBillingScope { didSet { if scope != oldValue { pageNumbers = [:]; refresh() } } }
    var hiddenProfiles: Set<String> = [] { didSet { if hiddenProfiles != oldValue { refresh() } } }

    @ObservationIgnored private var usage: UsageDrilldownUsage?
    @ObservationIgnored private var machines: UsageReportMachineNames?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var arranging: Task<Void, Never>?
    @ObservationIgnored private var arrangement: Arrangement?
    @ObservationIgnored private var renames: Observer?
    /// The billing scope `details` was added up for.
    @ObservationIgnored private var detailsScope: UsageBillingScope?
    @ObservationIgnored private let ledgerPath: String
    @ObservationIgnored private let metadata: UsageSessionMetadata

    /// `ledgerPath`: a test's own ledger; session names then come from the
    /// folder beside it, never from the installed tools.
    init(filter: UsageDrilldownFilter = .init(), scope: UsageBillingScope = .both, ledgerPath: String? = nil) {
        self.filter = filter
        self.scope = scope
        self.ledgerPath = ledgerPath ?? UsageReportCoordinator.liveLedgerPath
        metadata = ledgerPath.map {
            UsageSessionMetadata(home: URL(fileURLWithPath: $0).deletingLastPathComponent(), minimumInterval: 0)
        } ?? .shared
        renames = Observer(NotificationCenter.default.addObserver(forName: FirstMachineName.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.machineWasRenamed() }
        })
    }

    /// Ends the observation with the model.
    private final class Observer {
        let token: NSObjectProtocol
        init(_ token: NSObjectProtocol) { self.token = token }
        deinit { NotificationCenter.default.removeObserver(token) }
    }

    // MARK: Opening

    func open(_ step: UsageDrilldownFilter.Step) { select(filter.opening(step)) }
    func close(_ dimension: UsageReportDimension) { select(filter.removing(dimension)) }

    func select(_ new: UsageDrilldownFilter) {
        guard new != filter else { return }
        filter = new
        pageNumbers = [:]
        // The words that found a row rarely fit what is inside it.
        if query.isEmpty { refresh() } else { query = "" }
    }

    func turnPage(_ dimension: UsageReportDimension, to page: Int) { pageNumbers[dimension] = page }

    // MARK: Reading

    /// Reads `range` again, whatever was shown before. Returns when it is on
    /// screen, failed, or was replaced by a newer request.
    func load(_ range: UsageDrilldownRange, sessionDirectory: [UsageReportDashboard.SessionDirectoryEntry] = []) async {
        reading?.cancel()
        isLoading = true
        requested = range
        failure = nil
        let path = ledgerPath, metadata = metadata, scope = scope
        let local = UsageReportCoordinator.localLedgerMachineID, localName = UsageReportCoordinator.localMachineName
        let firstMachine = FirstMachineName.shared.current
        let sources = UsageReportCoordinator.measurementSources
        let work = Task.detached(priority: .userInitiated) { () throws -> Loaded in
            var reader = UsageDrilldownReader(ledgerPath: path, measurementSources: sources)
            reader.combinePrivateNames = true
            let usage = try reader.read(range, isCancelled: { Task.isCancelled })
            let machines = UsageReportMachineNames(machineKeys: usage.keys(.machine), imported: usage.importedMachines, localMachineID: local,
                                                   localName: localName, firstMachineName: firstMachine)
            // What the app sees live names a session before its files do.
            let labels = UsageDrilldownLabels(usage: usage, directory: sessionDirectory + metadata.directory(), machines: machines.labels)
            try Task.checkCancellation()
            return Loaded(usage: usage, machines: machines, labels: labels, details: usage.reportDetails(scope: scope))
        }
        let publishing = Task { [weak self] in
            let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled else { return }
            switch result {
            case .success(let loaded):
                self.usage = loaded.usage
                self.machines = loaded.machines
                self.labels = loaded.labels
                self.arrangement = nil
                self.range = range
                self.days = (loaded.usage.fromDay, loaded.usage.toDay)
                self.details = loaded.details
                self.detailsScope = scope
                self.machineWasRenamed()
                self.refresh()
                await self.arranging?.value
            case .failure(let error):
                self.clear()
                self.failure = error as? UsageReportSourceError == nil
                    ? String(localized: "Couldn't load this breakdown.", bundle: VisualizerLocalization.bundle)
                    : String(localized: "Usage data isn't available yet.", bundle: VisualizerLocalization.bundle)
            }
            guard !Task.isCancelled else { return }
            self.isLoading = false
        }
        reading = publishing
        // A view that goes away stops its read.
        await withTaskCancellationHandler { await publishing.value } onCancel: { publishing.cancel() }
    }

    /// Lets go of what was read when the section closes. The opened rows, the
    /// search and the order stay for the next `load`.
    func release() {
        reading?.cancel()
        clear()
        isLoading = false
        failure = nil
    }

    private func clear() {
        arranging?.cancel()
        usage = nil
        machines = nil
        labels = nil
        page = nil
        arrangement = nil
        rows = [:]
        details = nil
        range = nil
        days = nil
    }

    private struct Loaded: Sendable {
        let usage: UsageDrilldownUsage
        let machines: UsageReportMachineNames
        let labels: UsageDrilldownLabels
        let details: UsageReportDetails
    }

    // MARK: Arranging

    /// Everything `page` depends on besides the names and the ledger read.
    private struct Arrangement: Equatable {
        let filter: UsageDrilldownFilter
        let scope: UsageBillingScope
        let order: UsageDrilldownOrder
        let hidden: Set<String>
    }

    private func refresh() {
        guard let usage, let labels else { return }
        arranging?.cancel()
        let wanted = Arrangement(filter: filter, scope: scope, order: order, hidden: hiddenProfiles)
        let scope = scope, query = query
        // Typing only searches the rows that are there.
        let current = arrangement == wanted ? page : nil
        let needsDetails = detailsScope != scope
        arranging = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) {
                let page = current ?? UsageDrilldownPage(usage: usage, labels: labels, filter: wanted.filter, scope: scope, order: wanted.order,
                                                         hiddenProfiles: wanted.hidden)
                let rows = Dictionary(uniqueKeysWithValues: page.sections.map { ($0.dimension, $0.matching(query)) })
                return (page, rows, needsDetails ? usage.reportDetails(scope: scope) : nil)
            }
            let (page, rows, details) = await work.value
            guard let self, !Task.isCancelled else { return }
            self.page = page
            self.arrangement = wanted
            self.rows = rows
            if let details {
                self.details = details
                self.detailsScope = scope
            }
        }
    }

    /// A rename changes names only: nothing is read again.
    private func machineWasRenamed() {
        guard let current = machines, !current.isNamed(for: FirstMachineName.shared.current) else { return }
        let renamed = current.renamed(FirstMachineName.shared.current)
        machines = renamed
        labels = labels?.renamed(machines: renamed.labels)
        arrangement = nil
        refresh()
    }
}
