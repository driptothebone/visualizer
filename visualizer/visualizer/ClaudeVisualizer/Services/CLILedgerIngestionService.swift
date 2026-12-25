import Foundation
import ClaudeVisualizerCore

/// s127 — the Claude Code / Codex CLI usage-ledger lane.
///
/// Reads the transcripts (`~/.claude/projects/**`, `~/.codex/sessions/**`)
/// READ-ONLY into day facts, and once per launch imports the weekly JSON
/// archives as week facts for the weeks whose transcripts are gone
/// (`CLILedgerImporter`, `CLILedgerLegacyWeeks`).
///
/// It runs on its OWN actor and its own clock, never on the scanner's 1-second
/// or 3-second paths: a round is bounded by `CLILedgerTiming.roundByteBudget`,
/// a backlog (the first launch reads every transcript still on disk) is worked
/// off one bounded round per `backlogPause`, and a caught-up lane looks again
/// every `idleInterval`. The first round waits `startDelay` so it never stacks
/// on the launch bootstrap's own transcript parse.
///
/// After its first round it also imports, once per launch, every other Mac's
/// data folder the owner dropped under `~/Library/Application Support/visualizer/import/<name>/`
/// (`UsageLedgerMachineImport`, s127): read only, never modified, a no-op when
/// unchanged, and superseding that machine's previous import when updated.
/// The same pass imports each folder's `history/` supplement
/// (`UsageLedgerMachineHistory`, s128) in its own namespace and receipt.
///
/// Once caught up, a round also checks the saved Claude Code weeks against the
/// ledger (`SavedWeekLedgerCheck`, #234): each week file once.
actor CLILedgerIngestionService {
    private var loop: Task<Void, Never>?
    private var importer: CLILedgerImporter?
    private let antigravityImporter = AntigravityLedgerIngestion()
    private var registered = false
    private var legacyWeeksImported = false
    private var machineImportsDone = false
    /// #234: the saved Claude Code weeks that need no further look this launch.
    private var settledSavedWeeks = Set<String>()

    /// Starts the loop once; later calls are no-ops.
    func start(
        ledgerPath: String,
        installationID: String,
        machineID: String,
        onCommit: @escaping @MainActor @Sendable () -> Void
    ) {
        guard loop == nil else { return }
        importer = CLILedgerImporter(configuration: .init(registry: SourceRegistry.current, installationID: installationID))
        let archiveRoot = VisualizerPaths.liveDirectory
        loop = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: CLILedgerTiming.startDelayNanoseconds)
            while !Task.isCancelled {
                guard let self else { return }
                let outcome = await self.round(
                    ledgerPath: ledgerPath,
                    installationID: installationID,
                    machineID: machineID,
                    archiveRoot: archiveRoot
                )
                if outcome.committed { await onCommit() }
                let pause = outcome.hasBacklog
                    ? CLILedgerTiming.backlogPauseNanoseconds
                    : CLILedgerTiming.idleIntervalNanoseconds
                try? await Task.sleep(nanoseconds: pause)
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    /// s128 (F-121): imports the other Mac's shared-usage document on this
    /// actor, so it serialises with this lane's own rounds.
    func importPeerUsage(
        _ body: Data,
        ledgerPath: String,
        machineID: String,
        machineLabel: String? = nil,
        source: UsageLedgerMachineImport.Source?
    ) -> PeerUsageExchange.ImportReceipt {
        autoreleasepool {
            guard let store = try? UsageLedgerStore(path: ledgerPath) else { return .refused("ledger_unavailable") }
            defer { store.close() }
            return PeerUsageExchange.importReceipt(
                body: body,
                store: store,
                localMachineID: machineID,
                nowMs: Int64((Date().timeIntervalSince1970 * 1000).rounded()),
                machineLabel: machineLabel,
                source: source
            )
        }
    }

    /// One bounded round: open the ledger, (once) register the installation
    /// and import the weekly archives, then read the changed transcripts.
    private func round(
        ledgerPath: String,
        installationID: String,
        machineID: String,
        archiveRoot: URL
    ) -> (committed: Bool, hasBacklog: Bool) {
        guard let importer, !Task.isCancelled else { return (false, false) }
        return autoreleasepool {
            do {
                let store = try UsageLedgerStore(path: ledgerPath)
                defer { store.close() }
                let nowMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
                let registry = SourceRegistry.current
                let local = try store.adoptLocalInstallation(proposedInstallationID: installationID, machineID: machineID, createdAtMs: nowMs)
                importer.configuration = .init(registry: registry, installationID: local)
                let databaseOutcome = try RegistryLedgerIngestion.run(registry: registry, store: store,
                    proposedInstallationID: local, machineID: machineID, nowMs: nowMs, isCancelled: { Task.isCancelled })
                var committed = databaseOutcome.committed
                if !registered {
                    try store.registerInstallation(
                        installationID: local,
                        machineID: machineID,
                        createdAtMs: nowMs
                    )
                    registered = true
                }
                if !legacyWeeksImported {
                    for lane in CLILedgerLane.allCases {
                        let directory = archiveRoot.appendingPathComponent(
                            lane == .claudeCode ? "weekly-reports" : "codex-weekly-reports",
                            isDirectory: true
                        )
                        let outcome = CLILedgerLegacyWeeks.importArchive(
                            directory: directory,
                            lane: lane,
                            installationID: local,
                            store: store,
                            importedAtMs: nowMs
                        )
                        importer.legacyWeekKeys[lane] = outcome.weeksStandingInForTranscripts
                        committed = committed || outcome.imported > 0
                    }
                    legacyWeeksImported = true
                }
                let outcome = importer.runRound(store: store, nowMs: nowMs) { Task.isCancelled }
                // Read this Mac's Antigravity conversations before comparing
                // incoming calls from other machines against the local ledger.
                if !Task.isCancelled,
                   let antigravity = try? antigravityImporter.run(
                       home: registry.homeURL, store: store, installationID: local, isCancelled: { Task.isCancelled }
                   ) {
                    committed = committed || antigravity.committed
                }
                if !machineImportsDone {
                    // Once per launch, after this lane's first round. A folder
                    // that fails is retried on the next launch, not every round.
                    machineImportsDone = true
                    let imports = UsageLedgerMachineImport.importDroppedFolders(
                        importRoot: archiveRoot.appendingPathComponent(
                            UsageLedgerMachineImport.importDirectoryName, isDirectory: true
                        ),
                        store: store,
                        localArchiveRoot: archiveRoot,
                        localMachineID: machineID,
                        nowMs: nowMs
                    ) { Task.isCancelled }
                    committed = committed || imports.contains {
                        if case .imported = $0.result { return true }
                        return false
                    }
                }
                if !outcome.hasBacklog, !outcome.cancelled, !Task.isCancelled {
                    // #234: with every transcript read, each saved Claude Code
                    // week is checked once against the ledger's own total for
                    // that week (a week that just ended, on the next round).
                    SavedWeekLedgerCheck.checkClaudeWeeks(
                        directory: archiveRoot.appendingPathComponent("weekly-reports", isDirectory: true),
                        store: store,
                        installationID: local,
                        settled: &settledSavedWeeks
                    )
                }
                return (committed || outcome.committed, outcome.hasBacklog)
            } catch {
                // An unavailable ledger publishes nothing and is retried on the
                // next interval; transcripts are never touched either way.
                return (false, false)
            }
        }
    }
}
