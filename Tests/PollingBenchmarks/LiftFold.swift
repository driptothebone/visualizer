import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@_spi(LedgerOracle) import ClaudeVisualizerCore
import VisualizerTestSupport

/// #177 C1: `lift-fold <absolute scratch copy of usage-ledger.db> [ISO-8601 now]`.
///
/// Times the two reads C1 lifts once, on the pre-C1 engine and on the
/// lift/fold engine, over the SAME ledger copy and clock:
///
/// - the report batch: `UsageReportsPresentation.startupPeriods` (live and
///   previous week, month and day), one `readModel` each, rendered;
/// - one `UsageHistoryDocument.build` on a read-only store, as
///   `UsageHistoryPublication` builds it.
///
/// Prints CPU and wall seconds per engine and per part (ledger reads and
/// report rendering apart), the work counters, peak RSS after each engine,
/// the report digests and history SHA-256, and whether both engines'
/// are identical. `LIFT_FOLD_ENGINES=liftFold` or `=legacy` runs one. Session
/// titles come from an empty fixture home (no tool home is read), and the
/// app's own preferences are not read for self-hosted names or prices.
func runLiftFoldBenchmark(path: String, now: Date, sources: [String]) throws -> [String: Any] {
    let home = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("lift-fold-empty-home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let metadata = UsageSessionMetadata(home: home, minimumInterval: 0)
    // The one way tests open a UserDefaults suite (#93): its own temp folder,
    // deleted when the benchmark returns or throws.
    let scratchDefaults = IsolatedDefaults("lift-fold")
    defer { scratchDefaults.remove() }
    let defaults = scratchDefaults.defaults
    func cpuSeconds() -> Double {
        var r = rusage()
        #if canImport(Glibc)
        getrusage(__rusage_who_t(Glibc.RUSAGE_SELF.rawValue), &r)
        #else
        getrusage(Darwin.RUSAGE_SELF, &r)
        #endif
        return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1_000_000
    }
    func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    func measure(_ body: () throws -> Void) rethrows -> [String: Double] {
        let wall = Date(), cpu = cpuSeconds()
        try body()
        return ["cpuSeconds": cpuSeconds() - cpu, "wallSeconds": Date().timeIntervalSince(wall)]
    }
    struct Run { var parts: [String: Any] = [:]; var digests: [String] = []; var history = "" }
    func run() throws -> Run {
        var out = Run()
        var source = UsageReportLedgerSource(ledgerPath: path, measurementSources: sources,
                                             billing: .init(scope: .both, includesUnknownBucket: true))
        source.sessionMetadata = metadata
        source.selfHostedDefaults = defaults
        var periods: [String: Any] = [:]
        var models: [UsageReportReadModel] = []
        // The ledger reads (what C1 changes), then the rendering of the same
        // models (unchanged by C1, the same on both engines).
        out.parts["reportBatchReads"] = try measure {
            for period in UsageReportsPresentation.startupPeriods(now: now) {
                periods["\(period.grain.rawValue) \(period.key)"] = try measure {
                    models.append(try source.readModel(scope: .local(installation: UsageReportScopeToken.token(from: "benchmark")), period: period, now: now))
                }
            }
        }
        out.parts["reportBatchRender"] = try measure {
            out.digests = try models.map { try UsageReportBuilder.build($0, archivedProfiles: []).digest }
        }
        out.parts["reportPeriodReads"] = periods
        let store = try UsageLedgerStore.openReadOnly(path: path, selfHostedDefaults: defaults)
        defer { store.close() }
        out.parts["historyBuild"] = try measure {
            let names = try UsageLedgerMachineImport.importedMachineNames(store: store)
            out.history = hex(try UsageHistoryDocument.build(store: store, measurementSources: sources, localMachineID: nil,
                                                             machineNames: names, now: now, archivedProfiles: []).json)
        }
        return out
    }
    func peakRSS() -> Int {
        var r = rusage()
        #if canImport(Glibc)
        getrusage(__rusage_who_t(Glibc.RUSAGE_SELF.rawValue), &r)
        #else
        getrusage(Darwin.RUSAGE_SELF, &r)
        #endif
        return r.ru_maxrss
    }
    // `LIFT_FOLD_ENGINES` picks the engines and their order (default
    // "liftFold,legacy"). The peak RSS after the first engine is its own; run
    // one engine per process to compare peaks.
    let engines = (ProcessInfo.processInfo.environment["LIFT_FOLD_ENGINES"] ?? "liftFold,legacy").split(separator: ",").map(String.init)
    var result: [String: Any] = [:]
    var runs: [String: Run] = [:]
    for engine in engines where engine == "liftFold" || engine == "legacy" {
        let before = SettledWork.shared.snapshot()
        let output = try UsageLedgerFoldOracle.$usesLegacyEngine.withValue(engine == "legacy") { try run() }
        result[engine] = output.parts
        result[engine + "Work"] = Dictionary(uniqueKeysWithValues: SettledWork.shared.since(before).map { ($0.key.rawValue, $0.value) })
        // ru_maxrss: kilobytes on Linux, bytes on macOS.
        result["peakRSSAfter_" + engine] = peakRSS()
        runs[engine] = output
    }
    try? FileManager.default.removeItem(at: home)
    if let lifted = runs["liftFold"] { result["reportDigests"] = lifted.digests; result["historySHA256"] = lifted.history }
    if let lifted = runs["liftFold"], let legacy = runs["legacy"] {
        result["reportDigestsIdentical"] = lifted.digests == legacy.digests
        result["historyIdentical"] = lifted.history == legacy.history
    }
    return result
}
