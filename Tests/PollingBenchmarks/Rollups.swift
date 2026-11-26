import Foundation
import SQLite3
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

/// #177 C2: `rollups <absolute scratch copy of usage-ledger.db> [ISO-8601 now]`.
///
/// On a SCRATCH COPY only (it is opened writable: the rollup tables are
/// created and built in it, never in the live ledger):
///
/// 1. the first build: idle-maintenance transactions (8 days or 50 ms each)
///    until nothing is pending; prints transactions, days built, CPU and the
///    ledger file growth (database plus WAL);
/// 2. the report batch (`UsageReportsPresentation.startupPeriods`) and one
///    `UsageHistoryDocument.build`, per engine: `c2` (rollups plus a live
///    lift of the rest), `c1` (one full lift per read) and `legacy` (pre-C1);
///    CPU and wall seconds, lifted facts, live fallbacks, report digests and
///    history SHA-256, and whether the engines agree.
///
/// `ROLLUP_ENGINES=c2` (or `c1`, `legacy`, comma separated, in order) picks
/// the engines. ru_maxrss only grows, so `peakRSSAfter_<engine>` is that
/// engine's own peak only when it runs first in its process: run one engine
/// per process to compare peaks (#185); run `c2` twice on the same copy to
/// see its read peak without the first build (the second run builds 0 days).
private final class RollupTransactionSamples: @unchecked Sendable {
    var samples: [[Double]] = []
    var phases: [(String, Double)] = []
}

func runRollupBenchmark(path: String, now: Date, sources: [String]) throws -> [String: Any] {
    let home = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("rollups-empty-home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: home) }
    let metadata = UsageSessionMetadata(home: home, minimumInterval: 0)
    let scratchDefaults = IsolatedDefaults("rollups")
    defer { scratchDefaults.remove() }
    let defaults = scratchDefaults.defaults
    func usage() -> rusage {
        var r = rusage()
        #if canImport(Glibc)
        getrusage(__rusage_who_t(Glibc.RUSAGE_SELF.rawValue), &r)
        #else
        getrusage(Darwin.RUSAGE_SELF, &r)
        #endif
        return r
    }
    func cpuSeconds() -> Double {
        let r = usage()
        return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1_000_000
    }
    let companion = URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("c2.db")
    func fileBytes() -> Int {
        var total = 0
        for base in [path, companion.path] {
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let attributes = try? FileManager.default.attributesOfItem(atPath: base + suffix)
                let size = attributes?[.size] as? NSNumber
                total += size?.intValue ?? 0
            }
        }
        return total
    }
    func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    func measure(_ body: () throws -> Void) rethrows -> [String: Double] {
        let wall = Date(), cpu = cpuSeconds()
        try body()
        return ["cpuSeconds": cpuSeconds() - cpu, "wallSeconds": Date().timeIntervalSince(wall)]
    }
    let engines = (ProcessInfo.processInfo.environment["ROLLUP_ENGINES"] ?? "c2,c1,legacy").split(separator: ",").map(String.init)
    var result: [String: Any] = ["engines": engines]
    // For RED sampling of an old writer only; unset for acceptance runs.
    let sampleLimit = ProcessInfo.processInfo.environment["ROLLUP_TRANSACTION_LIMIT"].flatMap(Int.init)
    result["sampleLimited"] = sampleLimit != nil

    // 1. The first build (or nothing, on a copy already built).
    if engines.contains("c2") {
        let before = fileBytes()
        var transactions = 0, built = 0
        var transactionMS: [Double] = []
        var maxWorkUnits = 0
        let exact = RollupTransactionSamples()
        func maintain(_ store: UsageLedgerStore) throws -> Int {
            let phases: (@Sendable (String, Double) -> Void)?
            if ProcessInfo.processInfo.environment["ROLLUP_DIAGNOSE"] == "1" {
                phases = { label, ms in if ms > 1 { exact.phases.append((label, ms)) } }
            } else { phases = nil }
            return try UsageLedgerRollupControl.$phaseTiming.withValue(phases) {
                try UsageLedgerRollupControl.$transactionTiming.withValue({ total, flush, commit in exact.samples.append([total, flush, commit]) }) {
                    try store.maintainRollups(now: now)
                }
            }
        }
        let timing = try UsageLedgerRollupControl.$settings.withValue(.init(defaults)) {
            try measure {
                let store = try UsageLedgerStore(path: path, selfHostedDefaults: defaults)
                defer { store.close() }
                while true {
                    let start = DispatchTime.now().uptimeNanoseconds
                    let days = try maintain(store)
                    transactionMS.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                    maxWorkUnits = max(maxWorkUnits, days)
                    if days == 0 { break }
                    transactions += 1; built += days
                    if let sampleLimit, transactions >= sampleLimit { break }
                }
            }
        }
        result["firstBuild"] = ["transactions": transactions, "unitsBuilt": built, "cpuSeconds": timing["cpuSeconds"] ?? 0,
                                "wallSeconds": timing["wallSeconds"] ?? 0, "ledgerBytesBefore": before, "ledgerBytesAfter": fileBytes(),
                                "ledgerGrowthBytes": fileBytes() - before]
        // Exercise the two expensive retained-day paths on the SAME real
        // copy. No fact values or identifiers are emitted, only timings.
        func sql(_ sql: String, collect: Bool = false) throws -> [String] {
            var db: OpaquePointer?
            guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK, let db else { throw NSError(domain: "benchmark", code: 1) }
            defer { sqlite3_close(db) }
            // This helper deliberately dirties a retained derived day. C2 no
            // longer lives in main; attach the already-created scratch cache.
            var attach: OpaquePointer?
            guard sqlite3_prepare_v2(db, "ATTACH DATABASE ? AS c2", -1, &attach, nil) == SQLITE_OK, let attach else { throw NSError(domain: "benchmark attachment", code: 1) }
            let attached: Int32 = (companion.absoluteString + "?mode=rw").withCString {
                sqlite3_bind_text(attach, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            let attachedStatus = attached == SQLITE_OK ? sqlite3_step(attach) : attached
            sqlite3_finalize(attach)
            guard attachedStatus == SQLITE_DONE else { throw NSError(domain: "benchmark attachment", code: Int(attachedStatus)) }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw NSError(domain: "benchmark", code: 2) }
            defer { sqlite3_finalize(statement) }
            var values: [String] = []
            var rc = sqlite3_step(statement)
            while rc == SQLITE_ROW {
                if collect, let text = sqlite3_column_text(statement, 0) { values.append(String(cString: text)) }
                rc = sqlite3_step(statement)
            }
            guard rc == SQLITE_DONE else { throw NSError(domain: "benchmark", code: Int(rc)) }
            return values
        }
        func replay(_ phase: String) throws {
            var samples: [Double] = []
            try UsageLedgerRollupControl.$settings.withValue(.init(defaults)) {
                let store = try UsageLedgerStore(path: path, selfHostedDefaults: defaults)
                defer { store.close() }
                while true {
                    let start = DispatchTime.now().uptimeNanoseconds
                    let work = try maintain(store)
                    let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                    samples.append(ms); transactionMS.append(ms)
                    maxWorkUnits = max(maxWorkUnits, work)
                    if work == 0 { break }
                    if let sampleLimit, samples.count >= sampleLimit { break }
                }
            }
            let ordered = samples.sorted()
            result[phase] = ["samples": ordered.count, "p50": ordered[(ordered.count-1)/2],
                             "p95": ordered[Int(Double(ordered.count-1)*0.95)], "max": ordered.last ?? 0]
        }
        let profiles = try sql("SELECT DISTINCT profile_id FROM usage_fact WHERE harness='hermes' AND profile_id IS NOT NULL", collect: true)
        let assignable = Set(profiles.filter { UsageProjectAssignments.parse($0 + "=benchmark-project") != nil }.map { $0.lowercased() }).sorted().prefix(256)
        let assignments = Dictionary(uniqueKeysWithValues: assignable.map { ($0, "benchmark-project") })
        result["settingsReplayProfileCount"] = assignments.count
        defaults.set(UsageProjectAssignments.text(assignments), forKey: UsageProjectAssignments.defaultsKey)
        guard UsageProjectAssignments.load(defaults: defaults) == assignments else { throw NSError(domain: "benchmark settings did not read back", code: 4) }
        try replay("settingsReplayMS")
        _ = try sql("UPDATE usage_day_state SET rev=rev+1 WHERE day_key=(SELECT day_key FROM usage_fact WHERE period_grain='day' AND day_key<'\(AccountingCalendar.dayKey(for: now))' GROUP BY day_key ORDER BY count(*) DESC LIMIT 1)")
        try replay("retainedDayReplacementMS")
        result["maxWorkUnitsPerTransaction"] = maxWorkUnits
        let pending = Int(try sql("SELECT count(*) FROM usage_day_state WHERE day_key<'\(AccountingCalendar.dayKey(for: now))' AND built_rev IS NOT rev", collect: true).first ?? "-1") ?? -1
        result["pendingClosedDays"] = pending
        result["acceptanceComplete"] = sampleLimit != nil || (pending == 0 && maxWorkUnits <= 8)
        let sorted = transactionMS.sorted()
        result["maintenanceMS"] = ["samples": sorted.count, "p50": sorted.isEmpty ? 0 : sorted[(sorted.count - 1) / 2],
                                   "p95": sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * 0.95)], "max": sorted.last ?? 0]
        let exactMS = exact.samples.map { $0[0] }.sorted()
        result["transactionMS"] = ["samples": exactMS.count, "p50": exactMS.isEmpty ? 0 : exactMS[(exactMS.count-1)/2],
                                   "p95": exactMS.isEmpty ? 0 : exactMS[Int(Double(exactMS.count-1)*0.95)], "max": exactMS.last ?? 0]
        result["transactionBoundSatisfied"] = (exactMS.last ?? 0) <= 50
        result["slowPhases"] = exact.phases.sorted { $0.1 > $1.1 }.prefix(20).map { ["phase": $0.0, "ms": $0.1] as [String: Any] }
        result["slowTransactionSegments_total_flush_commitMS"] = Array(exact.samples.sorted { $0[0] > $1[0] }.prefix(5))
        result["peakRSSAfter_build"] = Int(usage().ru_maxrss)
    }

    // 2. Reads per engine.
    struct Run { var parts: [String: Any] = [:]; var digests: [String] = []; var history = "" }
    func run() throws -> Run {
        var out = Run()
        var source = UsageReportLedgerSource(ledgerPath: path, measurementSources: sources,
                                             billing: .init(scope: .both, includesUnknownBucket: true))
        source.sessionMetadata = metadata
        source.selfHostedDefaults = defaults
        var models: [UsageReportReadModel] = []
        out.parts["reportBatchReads"] = try measure {
            for period in UsageReportsPresentation.startupPeriods(now: now) {
                models.append(try source.readModel(scope: .local(installation: UsageReportScopeToken.token(from: "benchmark")), period: period, now: now))
            }
        }
        out.digests = try models.map { try UsageReportBuilder.build($0, archivedProfiles: []).digest }
        let store = try UsageLedgerStore.openReadOnly(path: path, selfHostedDefaults: defaults)
        defer { store.close() }
        out.parts["historyBuild"] = try measure {
            let names = try UsageLedgerMachineImport.importedMachineNames(store: store)
            out.history = hex(try UsageHistoryDocument.build(store: store, measurementSources: sources, localMachineID: nil,
                                                             machineNames: names, now: now, archivedProfiles: []).json)
        }
        return out
    }
    var runs: [String: Run] = [:]
    for engine in engines where ["c2", "c1", "legacy"].contains(engine) {
        let before = SettledWork.shared.snapshot()
        let fallbacksBefore = UsageLedgerRollupFallbacks.shared.snapshot()
        let output = try UsageLedgerRollupControl.$settings.withValue(.init(defaults)) {
            try UsageLedgerRollupControl.$readsDisabled.withValue(engine != "c2") {
                try UsageLedgerFoldOracle.$usesLegacyEngine.withValue(engine == "legacy") { try run() }
            }
        }
        result[engine] = output.parts
        result[engine + "Work"] = Dictionary(uniqueKeysWithValues: SettledWork.shared.since(before).map { ($0.key.rawValue, $0.value) })
        var shapes: [String: Int] = [:]
        for (shape, count) in UsageLedgerRollupFallbacks.shared.snapshot() where count != fallbacksBefore[shape] {
            shapes[shape] = count - (fallbacksBefore[shape] ?? 0)
        }
        result[engine + "LiveFallbackShapes"] = shapes
        // ru_maxrss: kilobytes on Linux, bytes on macOS.
        result["peakRSSAfter_" + engine] = Int(usage().ru_maxrss)
        runs[engine] = output
    }
    if let first = engines.first(where: { runs[$0] != nil }), let reference = runs[first] {
        result["reportDigests"] = reference.digests
        result["historySHA256"] = reference.history
        result["enginesIdentical"] = runs.values.allSatisfy { $0.digests == reference.digests && $0.history == reference.history }
    }
    return result
}
