import Foundation
import ClaudeVisualizerCore

/// Mac lifetime adapter for the shared ledger projection. Timer-driven so a
/// failed startup/write is retried even if no further ingestion hook arrives.
@MainActor
final class UsageHistoryPublisher {
    nonisolated static let fileName = UsageHistoryDocument.fileName
    static let refreshInterval = UsageHistoryPublication.interval
    nonisolated static var liveFileURL: URL { VisualizerPaths.liveDirectory.appendingPathComponent(fileName) }
    /// #170: reads one Analytics Tool/Profile/Project choice's history when
    /// it is chosen, for the native Analytics section and the web dashboard's
    /// filter route. One instance, so both share its cache and its
    /// one-read-at-a-time gate. Same ledger, sources and machine names as the
    /// publication.
    nonisolated static let filterReader = UsageHistoryFilterReader(
        ledgerURL: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(String(UsageLedgerStore.reservedLivePath.dropFirst(2))),
        sources: UsageHistoryPublication.sources,
        localMachineID: UsageReportCoordinator.localLedgerMachineID,
        firstMachineName: { FirstMachineName.shared.current })
    nonisolated static var peerUsageFileURL: URL {
        liveFileURL.deletingLastPathComponent().appendingPathComponent(PeerUsageExchange.fileName)
    }
    private let lane = DispatchQueue(label: "visualizer.history-publication", qos: .utility)
    private let publication: UsageHistoryPublication
    private let ledgerPath: String
    private let publishesPeerUsage: Bool
    private var timer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    /// #138: the one pending rebuild after a rename of the first machine.
    private var renameRefresh: DispatchWorkItem?
    static let renameSettle: TimeInterval = 2
    private(set) var lastFailure: String?
    /// #205: the timer's peer usage refresh (finished days reused), kept so
    /// `visualizer history recheck` re-checks the very parts it holds.
    private var peerRefresh: PeerUsageRefresh?
    /// The app's publisher of the peer usage file, once it started.
    private(set) static weak var running: UsageHistoryPublisher?

    init() {
        ledgerPath = UsageReportCoordinator.liveLedgerPath
        // #138: the first machine's current name labels its stored rows; it
        // is part of the document's keys, and a rename rebuilds (below).
        publication = UsageHistoryPublication(ledgerURL: URL(fileURLWithPath: ledgerPath), fileURL: Self.liveFileURL,
            sources: UsageReportCoordinator.measurementSources, localMachineID: UsageReportCoordinator.localLedgerMachineID,
            firstMachineName: { FirstMachineName.shared.current })
        publishesPeerUsage = true
        observeSettings()
    }
    init(ledgerPath: String, fileURL: URL, measurementSources: [String]) {
        self.ledgerPath = ledgerPath
        publication = UsageHistoryPublication(ledgerURL: URL(fileURLWithPath: ledgerPath), fileURL: fileURL,
                                               sources: measurementSources)
        publishesPeerUsage = false
        observeSettings()
    }
    private func observeSettings() {
        // #138: a rename of the first machine rebuilds the document once it
        // settles. The Settings field commits every keystroke, so the forced
        // rebuild waits `renameSettle` after the last change; the 5-second
        // timer also sees the changed key on its own (quiet ledger). A
        // document already written with the current name (the name is set
        // at launch, before the first build) is not rebuilt.
        observers.append(NotificationCenter.default.addObserver(forName: FirstMachineName.didChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.renameRefresh?.cancel()
                let item = DispatchWorkItem { [publication = self.publication] in
                    publication.invalidateIfFirstMachineNameChanged()
                    if publication.refresh() {
                        Task { @MainActor in NotificationCenter.default.post(name: UsageHistoryDocument.didPublish, object: nil) }
                    }
                }
                self.renameRefresh = item
                self.lane.asyncAfter(deadline: .now() + Self.renameSettle, execute: item)
            }
        })
        for name in [SelfHostedModels.didChange, UsageProjectAssignments.didChange, UsageHistoryPublication.refreshRequested] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lane.async { [publication = self.publication] in
                        publication.invalidate()
                        if publication.refresh() {
                            Task { @MainActor in NotificationCenter.default.post(name: UsageHistoryDocument.didPublish, object: nil) }
                        }
                    }
                    self.noteLedgerIngested()
                }
            })
        }
    }
    deinit {
        timer?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }
    func publishAtStartup() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: lane)
        let publication = publication
        let peerURL = publishesPeerUsage ? Self.peerUsageFileURL : nil
        let ledgerPath = ledgerPath
        let peerRefresh = PeerUsageRefresh(machineName: { UsageReportCoordinator.localMachineName })
        self.peerRefresh = peerRefresh
        if publishesPeerUsage { Self.running = self }
        timer.setEventHandler { [weak self] in
            let written = publication.refresh()
            if let peerURL { peerRefresh.refresh(ledgerPath: ledgerPath, fileURL: peerURL) }
            let failure = publication.lastFailure
            Task { @MainActor [weak self] in
                if let failure, self?.lastFailure != failure { NSLog("Usage history: %@", failure) }
                self?.lastFailure = failure
                if written { NotificationCenter.default.post(name: UsageHistoryDocument.didPublish, object: nil) }
            }
        }
        timer.schedule(deadline: .now(), repeating: 5, leeway: .seconds(1))
        self.timer = timer
        timer.resume()
    }
    func noteLedgerIngested(now: Date = Date()) {
        // The timer is the trailing edge, independent of future commit hooks.
        publishAtStartup()
    }
    /// #205 `visualizer history recheck`: one full re-check of the peer usage
    /// file now, on the publication lane (never beside a timer cycle). Nil
    /// when this publisher does not publish it or could not reach the ledger.
    func recheckPeerUsage() async -> PeerUsageFrozenDays.RecheckResult? {
        guard publishesPeerUsage else { return nil }
        publishAtStartup()
        guard let peerRefresh else { return nil }
        let lane = lane
        let ledgerPath = ledgerPath
        let fileURL = Self.peerUsageFileURL
        return await withCheckedContinuation { continuation in
            lane.async {
                continuation.resume(returning: peerRefresh.recheckNow(ledgerPath: ledgerPath, fileURL: fileURL))
            }
        }
    }

    /// One ungated publication. The timer uses `PeerUsageRefresh`, which keeps
    /// the exact content key between rounds (#150).
    nonisolated static func publishPeerUsage(ledgerPath: String, fileURL: URL, machineName: String?) -> String? {
        PeerUsagePublication().publish(ledgerPath: ledgerPath, fileURL: fileURL, machineName: machineName)
    }
}
