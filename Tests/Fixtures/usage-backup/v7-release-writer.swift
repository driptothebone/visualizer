// Writes a usage backup with a release tree's OWN Download code, from
// synthetic usage only. make-v7-release-backup.sh copies this file into a
// `git archive` of the release as a throwaway executable target; it is never
// part of this package. Only API the v1.5.38 release has is used.
import Foundation
import ClaudeVisualizerCore

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: V7BackupFixtureWriter <new ledger folder> <backup file>\n".utf8))
    exit(2)
}
let folder = URL(fileURLWithPath: arguments[1], isDirectory: true)
let backup = URL(fileURLWithPath: arguments[2])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])

/// 2026-11-10 12:00 UTC. The script runs this with TZ=UTC, so the ledger's
/// accounting zone is UTC and every fact lands on 2026-11-10.
let instant: Int64 = 1_794_312_000_000
// Kept short: SQLite stores a record's text fields back to back, and a long
// id glued to a dotted source name looks like a token to the privacy scan.
let installation = "fx7"

func fact(_ event: String, harness: String, source: String, billing: BillingClass,
          money: [(MoneyKind, Int64)], tokens: Int64, minutes: Int64,
          profile: String? = nil, project: String? = nil) throws -> UsageLedgerFact {
    let at = instant + minutes * 60_000
    return UsageLedgerFact(
        installationID: installation, measurementSource: source, sourceEventID: "fixture-\(event)", sourceRevision: 0,
        harness: UsageHarness(rawValue: harness)!, profileID: profile, projectID: project,
        parentSessionID: nil, childSessionID: "fixture-session-\(event)",
        provider: "fixture-provider", model: "fixture-model-\(event)",
        billingClass: billing, quality: .exactSourceRecorded, periodGrain: .day, dayKey: "2026-11-10",
        counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens / 2, outputTokens: tokens - tokens / 2,
                                  apiCallCount: 1, activeMilliseconds: 30_000),
        money: try money.map { UsageLedgerMoneyAmount(kind: $0.0, amount: try MicroUSD($0.1)) },
        sourceAtMs: at, observedAtMs: at)
}

let facts = [
    try fact("h1", harness: "hermes", source: HermesLedgerMeasurementSource.sessionModelUsage, billing: .meteredAPI,
             money: [(.actualAPI, 1_250_000)], tokens: 12_000, minutes: 0, profile: "default"),
    try fact("h2", harness: "hermes", source: HermesLedgerMeasurementSource.sessionModelUsage, billing: .meteredAPI,
             money: [(.actualAPI, 40_000), (.estimatedAPI, 41_000)], tokens: 900, minutes: 5, profile: "default"),
    try fact("c1", harness: "claudeCode", source: "claude-code.transcript_usage.v1", billing: .subscriptionIncluded,
             money: [(.subscriptionAPIEquivalent, 2_000_000)], tokens: 30_000, minutes: 10, project: "fixture-project"),
    try fact("x1", harness: "codexCLI", source: CLILedgerMeasurementSource.codexCLI, billing: .meteredAPI,
             money: [(.estimatedAPI, 333_000)], tokens: 7_000, minutes: 15, project: "fixture-project"),
    try fact("o1", harness: "opencode", source: OpenCodeLedgerMeasurementSource.messageUsage, billing: .unknown,
             money: [(.sourceReportedUnknown, 77_000)], tokens: 4_400, minutes: 20, project: "fixture-project"),
]

let store = try UsageLedgerStore(path: folder.appendingPathComponent("usage-ledger.db").path)
_ = try store.adoptLocalInstallation(proposedInstallationID: installation, machineID: "fx7-machine",
                                     createdAtMs: instant)
_ = try store.apply(facts: facts, cursors: [], coverageEvents: [], hours: .atSourceInstant)
store.close()

// The release's Download: snapshot, strip, stamp, validate, save.
try UsageLedgerBackup.download(from: folder, to: backup, machineLabel: "Fixture v7 machine",
                               now: Date(timeIntervalSince1970: 1_794_315_600))
print("wrote \(facts.count) synthetic facts")
