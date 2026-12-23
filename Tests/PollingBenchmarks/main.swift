import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
// Glibc imports RUSAGE_SELF as an enum case; getrusage takes its Int32 value.
let RUSAGE_SELF = __rusage_who_t(Glibc.RUSAGE_SELF.rawValue)
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import ClaudeVisualizerCore

// Explicit copies only. Never start the application or open its live ledger.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "cursor-routing" {
    try runCursorRoutingBenchmark(folder: CommandLine.arguments[2])
    exit(0)
}
// #150 round 5: `hermes-change-key <scratch folder>` builds its own fixture.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "hermes-change-key" {
    try runHermesChangeKeyBenchmark(folder: CommandLine.arguments[2])
    exit(0)
}
// #150 round 6: `hermes-scope <absolute scratch folder of <name>/state.db copies> [rounds]`
// (HermesConnectionScope.swift). Copies only, never a live profile folder.
if (3...4).contains(CommandLine.arguments.count), CommandLine.arguments[1] == "hermes-scope" {
    let folder = CommandLine.arguments[2]
    guard folder.hasPrefix("/"), folder.contains("/scratch/") else {
        fatalError("hermes-scope needs an absolute scratch folder of database copies")
    }
    try runHermesConnectionScopeBenchmark(folder: folder,
                                          rounds: CommandLine.arguments.count == 4 ? Int(CommandLine.arguments[3]) ?? 40 : 40)
    exit(0)
}
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "weekly-publication" {
    try runWeeklyPublicationBenchmark(folder: CommandLine.arguments[2])
    exit(0)
}
// #177 C5: `peer-serving <scratch folder> [<scratch ledger copy>]` (PeerServing.swift).
if (3...4).contains(CommandLine.arguments.count), CommandLine.arguments[1] == "peer-serving" {
    try runPeerServingBenchmark(folder: CommandLine.arguments[2],
                                ledgerCopy: CommandLine.arguments.count == 4 ? CommandLine.arguments[3] : nil)
    exit(0)
}
// #205: `peer-usage <absolute …/scratch/… ledger copy> [rounds] [--only main|frozen | --split]`
// times main's full peer usage encode against the frozen days (PeerUsageFrozen.swift).
if (3...6).contains(CommandLine.arguments.count), CommandLine.arguments[1] == "peer-usage" {
    let options = PeerUsageBenchmarkOptions(Array(CommandLine.arguments.dropFirst(3)))
    if options.split {
        try runPeerUsageSplitBenchmark(path: CommandLine.arguments[2], rounds: options.rounds)
    } else {
        try runPeerUsageFrozenBenchmark(path: CommandLine.arguments[2], rounds: options.rounds, only: options.only)
    }
    exit(0)
}
// #134: `idle-sources <scratch folder>` opens no database (IdleSources.swift).
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "idle-sources" {
    runIdleSourcesBenchmark(folder: CommandLine.arguments[2])
    exit(0)
}
// #177 C1: `lift-fold <absolute scratch copy.db> [ISO-8601 now]` compares the
// report batch and the history build on both engines (LiftFold.swift).
if CommandLine.arguments.count >= 3, CommandLine.arguments.count <= 4, CommandLine.arguments[1] == "lift-fold" {
    let path = CommandLine.arguments[2]
    guard path.hasPrefix("/"), path.contains("/scratch/"), FileManager.default.fileExists(atPath: path) else {
        fatalError("Benchmark requires an existing scratch database copy")
    }
    let now = CommandLine.arguments.count == 4 ? ISO8601DateFormatter().date(from: CommandLine.arguments[3]) : Date()
    guard let now else { fatalError("now must be ISO-8601, for example 2026-11-15T15:00:00Z") }
    let sources = HermesLedgerMeasurementSource.all + OpenCodeLedgerMeasurementSource.all + CLILedgerMeasurementSource.all + MachineHistoryMeasurementSource.all + UsageLedgerLegacyLane.allCases.map(\.measurementSource)
    var result = try runLiftFoldBenchmark(path: path, now: now, sources: sources)
    result["mode"] = "lift-fold"
    result["now"] = ISO8601DateFormatter().string(from: now)
    print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted]), as: UTF8.self))
    exit(0)
}
// #177 C2: `rollups <absolute scratch copy.db> [ISO-8601 now]` builds the day
// rollups IN THE COPY, then compares the report batch and the history build
// on the c2, c1 and legacy engines (Rollups.swift).
if CommandLine.arguments.count >= 3, CommandLine.arguments.count <= 4, CommandLine.arguments[1] == "rollups" {
    let path = CommandLine.arguments[2]
    guard path.hasPrefix("/"), path.contains("/scratch/"), FileManager.default.fileExists(atPath: path) else {
        fatalError("Benchmark requires an existing scratch database copy")
    }
    let now = CommandLine.arguments.count == 4 ? ISO8601DateFormatter().date(from: CommandLine.arguments[3]) : Date()
    guard let now else { fatalError("now must be ISO-8601, for example 2026-11-15T15:00:00Z") }
    let sources = HermesLedgerMeasurementSource.all + OpenCodeLedgerMeasurementSource.all + CLILedgerMeasurementSource.all + MachineHistoryMeasurementSource.all + UsageLedgerLegacyLane.allCases.map(\.measurementSource)
    var result = try runRollupBenchmark(path: path, now: now, sources: sources)
    result["mode"] = "rollups"
    result["now"] = ISO8601DateFormatter().string(from: now)
    print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted]), as: UTF8.self))
    if result["sampleLimited"] as? Bool != true,
       (result["acceptanceComplete"] as? Bool == false || result["transactionBoundSatisfied"] as? Bool == false || result["enginesIdentical"] as? Bool == false) { exit(3) }
    exit(0)
}
// #206: `rollup-budget <absolute scratch folder> [rounds]`: the real-time
// half of the C2 production-budget tests (RollupBudget.swift).
if (3...4).contains(CommandLine.arguments.count), CommandLine.arguments[1] == "rollup-budget" {
    let folder = CommandLine.arguments[2]
    guard folder.hasPrefix("/"), folder.contains("/scratch/") else {
        fatalError("rollup-budget needs an absolute scratch folder")
    }
    var result = try runRollupBudgetBenchmark(folder: folder,
                                              rounds: CommandLine.arguments.count == 4 ? Int(CommandLine.arguments[3]) ?? 30 : 30)
    result["mode"] = "rollup-budget"
    print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted]), as: UTF8.self))
    exit(result["allWithinBudget"] as? Bool == true ? 0 : 3)
}
// #211: `drilldown <absolute scratch folder>` times Usage reports' breakdown
// reads on a synthetic ledger it builds and removes; `drilldown-copy <absolute
// copy>` reads a private copy of a real one and prints counts and times only.
if CommandLine.arguments.count == 3, ["drilldown", "drilldown-copy"].contains(CommandLine.arguments[1]) {
    let target = CommandLine.arguments[2]
    guard target.hasPrefix("/") else { fatalError("drilldown needs an absolute path") }
    let result = try CommandLine.arguments[1] == "drilldown" ? runDrilldownBenchmark(folder: target) : runDrilldownCopyBenchmark(path: target)
    let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted])
    print(String(decoding: data, as: UTF8.self))
    exit(0)
}
guard CommandLine.arguments.count == 3 else {
    fatalError("Usage: PollingBenchmarks query|report|history|slices|attribution|lift-fold|rollups /absolute/scratch/copy.db")
}
let mode = CommandLine.arguments[1]
let path = CommandLine.arguments[2]
guard path.hasPrefix("/"), path.contains("/scratch/"), FileManager.default.fileExists(atPath: path) else {
    fatalError("Benchmark requires an existing scratch database copy")
}
func cpu() -> Double {
    var r = rusage(); getrusage(RUSAGE_SELF, &r)
    return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1_000_000
}
let start = Date(), initialCPU = cpu()
let sources = HermesLedgerMeasurementSource.all + OpenCodeLedgerMeasurementSource.all + CLILedgerMeasurementSource.all + MachineHistoryMeasurementSource.all + UsageLedgerLegacyLane.allCases.map(\.measurementSource)
let now = ISO8601DateFormatter().date(from: "2026-11-06T15:00:00Z")!
var output: [String: Any] = [:]
do {
    switch mode {
    case "attribution":
        let records = UsageSessionAttributionReader.read(databasePath: path, profileID: "fixture", installationID: "fixture")
        output["records"] = records?.count ?? -1
    case "query":
        let store = try UsageLedgerStore.openReadOnly(path: path); defer { store.close() }
        let result = try store.query(.init(periodFrom: "2026-11-01", periodTo: "2026-11-30", measurementSources: sources), grouping: [.model], limit: 500)
        output["groups"] = result.aggregates.count
        output["facts"] = result.aggregates.reduce(0) { $0 + $1.factCount }
        output["tokens"] = result.aggregates.reduce(Int64(0)) { $0 + ($1.counters.totalTokens ?? 0) }
        output["money"] = result.aggregates.reduce(Int64(0)) { $0 + $1.money.subscriptionAPIEquivalent.value + $1.money.actualAPI.value + $1.money.estimatedAPI.value }
    case "report":
        let source = UsageReportLedgerSource(ledgerPath: path, measurementSources: sources, billing: .init(scope: .both, includesUnknownBucket: true), maximumRows: 3)
        let result = try source.readModel(scope: .local(installation: UsageReportScopeToken.token(from: "benchmark")), period: .init(grain: .month, key: "2026-11"), now: now)
        output["facts"] = result.overall.factCount
    case "slices":
        let store = try UsageLedgerStore.openReadOnly(path: path); defer { store.close() }
        func time(_ label: String, _ body: () throws -> Void) rethrows {
            let t = Date(), c = cpu(); try body(); output[label] = String(format: "%.2fs cpu=%.2fs", Date().timeIntervalSince(t), cpu() - c)
        }
        let first = ProcessInfo.processInfo.environment["BENCH_FROM"] ?? "2026-02-26", last = "2026-11-08"
        try time("base") { _ = try UsageHistoryCollector.collect(store: store, measurementSources: sources, fromDay: first, toDay: last) }
        let profile = ProcessInfo.processInfo.environment["BENCH_PROFILE"] ?? "alpha"
        try time("profile") { _ = try UsageHistoryCollector.collect(store: store, measurementSources: sources, fromDay: first, toDay: last, harness: .hermes, profileID: profile) }
        var selected = UsageLedgerFilter(projectID: ProcessInfo.processInfo.environment["BENCH_PROJECT"] ?? "visualizer")
        selected.projectAssignments = [:]; selected.projectGroups = [:]
        try time("project") { _ = try UsageHistoryCollector.collect(store: store, measurementSources: sources, fromDay: first, toDay: last, projectFilter: selected) }
        try time("projectProfile") { _ = try UsageHistoryCollector.collect(store: store, measurementSources: sources, fromDay: first, toDay: last, harness: .hermes, profileID: profile, projectFilter: selected) }
    case "fingerprint":
        let store = try UsageLedgerStore.openReadOnly(path: path); defer { store.close() }
        let t = Date()
        let a = try UsageHistoryDocument.inputFingerprint(store: store, measurementSources: sources, localMachineID: nil, now: now)
        let b = try UsageHistoryDocument.inputFingerprint(store: store, measurementSources: sources, localMachineID: nil, now: now.addingTimeInterval(60))
        let c = try UsageHistoryDocument.inputFingerprint(store: store, measurementSources: sources, localMachineID: nil, now: now.addingTimeInterval(3600))
        output["fingerprintMs"] = Date().timeIntervalSince(t) * 1000 / 3
        output["sameWithinHour"] = a == b
        output["changesNextHour"] = a != c
    case "attribution-repeat":
        // The live loop: refresh the same over-budget database three rounds in a row.
        let ledger = (ProcessInfo.processInfo.environment["BENCH_LEDGER"] ?? "")
        let store = try UsageLedgerStore(path: ledger); defer { store.close() }
        try store.registerInstallation(installationID: "bench", machineID: "bench", createdAtMs: 0)
        var rounds: [String] = []
        for _ in 0..<3 {
            let t = Date(), c = cpu()
            try store.refreshHermesAttribution(databasePath: path, profileID: "bench", installationID: "bench")
            rounds.append(String(format: "%.2fs cpu=%.2fs", Date().timeIntervalSince(t), cpu() - c))
        }
        output["rounds"] = rounds
    case "history":
        let store = try UsageLedgerStore.openReadOnly(path: path); defer { store.close() }
        let result = try UsageHistoryDocument.build(store: store, measurementSources: sources, localMachineID: nil, now: now)
        output["jsonBytes"] = result.json.count
        output["jsonSHA256"] = SHA256.hash(data: result.json).map { String(format: "%02x", $0) }.joined()
        if let out = ProcessInfo.processInfo.environment["BENCH_OUT"] { try result.json.write(to: URL(fileURLWithPath: out)) }
    default: fatalError("Unknown mode")
    }
} catch { output["error"] = String(describing: error) }
var r = rusage(); getrusage(RUSAGE_SELF, &r)
output["mode"] = mode; output["wallSeconds"] = Date().timeIntervalSince(start)
output["cpuSeconds"] = cpu() - initialCPU; output["peakRSSBytes"] = r.ru_maxrss
print(String(decoding: try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]), as: UTF8.self))
