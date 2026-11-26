import ClaudeVisualizerCore
import Foundation
import VisualizerCollectorKit

/// This machine's ledger identity: digests only, never the raw machine id
/// (`CollectorUsageLedger.defaultIdentity`).
let ledgerIdentity = CollectorUsageLedger.defaultIdentity()

/// The session readers this build runs, one per tool (P7): P3's Claude Code
/// and Codex readers and P4's Hermes and OpenCode readers.
func sessionCollectors(dataDirectory: URL) -> [SessionCollector] {
    CollectorReaders.standard(machineID: ledgerIdentity.machineID, provenanceDirectory: dataDirectory)
}

/// The usage ledger (P5), filled from the same tools. The daemon keeps it in
/// its own data folder.
func usageLedgerConfiguration(dataDirectory: URL, machineName: String?) -> CollectorUsageLedger.Configuration {
    CollectorUsageLedger.Configuration(dataDirectory: dataDirectory, machineID: ledgerIdentity.machineID,
                                       proposedInstallationID: ledgerIdentity.installationID,
                                       machineName: machineName)
}
