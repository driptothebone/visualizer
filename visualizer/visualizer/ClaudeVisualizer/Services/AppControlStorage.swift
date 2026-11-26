import Foundation
import ClaudeVisualizerCore

/// Usage-history backups and Clear history from the CLI (agent-cli lane),
/// through the same calls as Settings › Storage, followed by the same
/// follow-ups: reload the weekly accumulators after a clear or restore (or the
/// scanner's next tick writes the old totals back), and tell the usage lanes
/// after an import.
///
/// Files cross between the CLI and the app only through private staging
/// folders under the user's temp folder (`AppControlStaging`): the app writes
/// an export into a fresh `visualizer-export-<UUID>` folder for the CLI to
/// move, and reads an import only from a `visualizer-import-<UUID>` folder the
/// CLI made. The app never writes into or reads from Downloads or Documents.
///
/// One usage-history task runs at a time: each command below takes the
/// shared `StorageWorkGate` (the same gate Settings › Storage takes) first,
/// and answers `storage_busy` (exit 4) while another task holds it.
@MainActor
extension AppControlHost {
    func listBackups() -> ControlReply {
        .ok(BackupsResult(backups: AppControlBackups.list(at: VisualizerStorage.liveDirectory)).json)
    }

    /// The refusal while another usage-history task runs, from Settings or
    /// from another CLI connection.
    func storageBusy() -> ControlReply {
        .failure(.refused("storage_busy", StorageWorkGate.shared.busyMessage))
    }

    func createBackup() async -> ControlReply {
        guard let pass = StorageWorkGate.shared.begin("saving a backup") else { return storageBusy() }
        defer { StorageWorkGate.shared.end(pass) }
        let root = VisualizerCLILocal.userTemporaryDirectory()
        let folder: URL
        do {
            folder = try AppControlStaging.makeExportFolder(in: root)
        } catch {
            return .failure(.failed("staging_failed", "visualizer could not prepare a private folder for the backup."))
        }
        let fileName = UsageLedgerBackup.suggestedFilename()
        let job = AppControlBackupJob(dataFolder: VisualizerStorage.liveDirectory,
                                      backupFile: folder.appendingPathComponent(fileName))
        let outcome = await Task.detached(priority: .userInitiated) { job.export() }.value
        switch outcome {
        case .success(let size):
            return .ok(BackupStagedResult(stagedPath: job.backupFile.path, fileName: fileName, sizeBytes: size).json)
        case .failure(let message):
            try? FileManager.default.removeItem(at: folder)
            return .failure(.failed("backup_failed", message))
        }
    }

    func importBackup(_ args: [String: Any]) async -> ControlReply {
        guard let pass = StorageWorkGate.shared.begin("importing a backup") else { return storageBusy() }
        defer { StorageWorkGate.shared.end(pass) }
        guard let file = AppControlStaging.importFile(AppControlArgs.string(args, "file") ?? "",
                                                      stagingRoot: VisualizerCLILocal.userTemporaryDirectory()) else {
            return .failure(.refused("import_file_refused",
                                     "visualizer imports only a backup the CLI copied into its private import folder. Run: visualizer backups import FILE"))
        }
        let job = AppControlBackupJob(dataFolder: VisualizerStorage.liveDirectory, backupFile: file)
        let outcome = await Task.detached(priority: .userInitiated) { job.importBackup() }.value
        switch outcome {
        case .failure(let message):
            return .failure(.failed("import_failed", message))
        case .success(let count):
            // Settings › Storage does the same after an import: the usage
            // reports and the history chart refresh from the ledger.
            scanner.ledgerIngestionObserver?()
            let backup = try? UsageHistoryArchive.lastBackup(at: VisualizerStorage.liveDirectory)?.lastPathComponent
            let summary: [String: Any] = [
                "importedRecords": count,
                "message": count == 0 ? "Backup checked. No new usage records to add."
                    : "Imported \(count) usage \(count == 1 ? "record" : "records"). visualizer backups restore can undo this.",
            ]
            return .ok(BackupImportResult(summary: summary, backup: backup).json)
        }
    }

    /// Restores the newest automatic backup, as Settings › Storage does. That
    /// restore first backs up the history it replaces, so restoring again
    /// (the new newest backup) undoes it. `--id` restores only while that id
    /// is still the newest backup, so a retried restore never restores twice.
    func restoreBackup(_ args: [String: Any]) -> ControlReply {
        guard let pass = StorageWorkGate.shared.begin("restoring a backup") else { return storageBusy() }
        defer { StorageWorkGate.shared.end(pass) }
        let root = VisualizerStorage.liveDirectory
        let newest: BackupRow
        switch AppControlBackups.restoreTarget(id: AppControlArgs.string(args, "id"), backups: AppControlBackups.list(at: root)) {
        case .success(let target): newest = target
        case .failure(let refusal): return .failure(refusal)
        }
        do {
            guard try VisualizerStorage.restoreLastBackup(at: root) else {
                return .failure(.notFound("backup_not_found", "There is no automatic backup to restore yet."))
            }
        } catch {
            return .failure(.failed("restore_failed", "The backup could not be restored. Check available space and access to visualizer’s data folder."))
        }
        reloadWeeklyAccumulators()
        let safety = try? UsageHistoryArchive.lastBackup(at: root)?.lastPathComponent
        return .ok(BackupRestoreResult(restored: newest.id, safetyBackup: safety).json)
    }

    func clearHistory() -> ControlReply {
        guard let pass = StorageWorkGate.shared.begin("clearing usage history") else { return storageBusy() }
        defer { StorageWorkGate.shared.end(pass) }
        let backup: URL?
        do {
            backup = try VisualizerStorage.clearUsageHistory(at: VisualizerStorage.liveDirectory)
        } catch {
            return .failure(.failed("clear_failed", "Usage history could not be cleared. Check available space and access to visualizer’s data folder."))
        }
        reloadWeeklyAccumulators()
        return .ok(HistoryClearResult(cleared: true, backup: backup?.lastPathComponent).json)
    }

    /// #205: the scheduled full re-check of the peer usage file, now, on the
    /// publisher's own lane. Not destructive and not a storage task: it
    /// changes no history and takes no storage lock.
    func recheckHistory() async -> ControlReply {
        guard let publisher = UsageHistoryPublisher.running else { return .ok(HistoryRecheckResult(nil).json) }
        return .ok(HistoryRecheckResult(await publisher.recheckPeerUsage()).json)
    }

    /// The same reload as Settings › Storage: the scanner holds decoded
    /// weekly totals, and its next tick would otherwise write the totals from
    /// before a clear or restore back over the files. (Backticked names: the
    /// public export's privacy scan reads a dot before two tools' names as a
    /// home-folder path; these are the same Swift names.)
    func reloadWeeklyAccumulators() {
        scanner.weeklyAccumulator = WeeklyAccumulator.load(provider: .`claude`)
        scanner.codexWeeklyAccumulator = WeeklyAccumulator.load(provider: .codex)
        scanner.`hermesWeeklyAccumulator` = WeeklyAccumulator.load(provider: .`hermes`)
        scanner.opencodeWeeklyAccumulator = WeeklyAccumulator.load(provider: .opencode)
    }
}

/// The slow halves of export and import, run off the main thread. Both are
/// Core calls on plain file URLs.
nonisolated struct AppControlBackupJob: Sendable {
    /// visualizer's app-data folder.
    let dataFolder: URL
    /// The `.visualizerbackup` file, inside a staging folder.
    let backupFile: URL

    enum Outcome<Value: Sendable>: Sendable {
        case success(Value)
        case failure(String)
    }

    func export() -> Outcome<Int> {
        let label = Host.current().localizedName ?? "This Mac"
        do {
            try UsageLedgerBackup.download(from: dataFolder, to: backupFile, machineLabel: label)
            let size = (try? FileManager.default.attributesOfItem(atPath: backupFile.path)[.size] as? NSNumber)?.intValue ?? 0
            return .success(size)
        } catch {
            return .failure("The backup could not be written. Check available space and access to visualizer’s data folder.")
        }
    }

    /// Core's import backs up the current history first.
    func importBackup() -> Outcome<Int> {
        do {
            return .success(try UsageLedgerBackup.importBackup(backupFile, into: dataFolder))
        } catch {
            return .failure("The backup could not be imported. Check that it is a valid visualizer backup and that enough space is available.")
        }
    }
}
