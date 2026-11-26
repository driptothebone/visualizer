import Foundation
import ClaudeVisualizerCore
import VisualizerTestSupport
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// #205: the peer usage file, main's full encode against the frozen days.
///
/// `peer-usage <absolute …/scratch/… copy of usage-ledger.db> [rounds]`
///
/// The given copy is never written. It is copied (with its `-wal`, if any)
/// into a new private folder under `TMPDIR` (removed at the end), and that second copy is opened
/// writable once, so the C2 companion exists as in the app. Each round then
/// appends one fact for today to it (what an ingestion round does while an
/// agent works) and publishes the file both ways from the same ledger:
///
/// - main: `PeerUsageExchange.document` + `publishedWire` + a registration
///   (the canonical decode), as `PeerUsagePublication` did before #205;
/// - frozen: `PeerUsageFrozenDays.publishedWire` + the same registration
///   (round 0 is its full build and full canonical decode).
///
/// Every round checks that both give the same bytes and prints the frozen
/// path's fallbacks (0 expected after round 0) and parts encoded again.
///
/// Peak RSS (`ru_maxrss`) only grows, so one process cannot give it per path:
/// - `--only main` or `--only frozen` (or `PEER_USAGE_PATHS=main|frozen`)
///   runs one path in this process; its `peakRSS` is that path's alone.
/// - `--split` runs `--only main` and `--only frozen` as two child processes
///   of this binary on the same copy, one after the other, and prints
///   `PEER-USAGE-SPLIT` with each path's own `peakRSS` and CPU, plus
///   `identicalEveryRound` from the two runs' per-round SHA-256.
/// - No option: both paths in one process, byte-compared every round (one
///   combined `peakRSS`).
/// The appended facts are the same in every run (event `bench-205-<round>`,
/// time `PEER_USAGE_NOW_MS` + round ms, default now), so separate runs give
/// comparable bytes.
struct PeerUsageBenchmarkOptions {
    var rounds = 10
    var only: String?
    var split = false

    init(_ arguments: [String]) {
        var rest = arguments[...]
        if let first = rest.first, let count = Int(first) { rounds = max(1, count); rest = rest.dropFirst() }
        while let option = rest.popFirst() {
            switch option {
            case "--only":
                guard let path = rest.popFirst(), ["main", "frozen"].contains(path) else { fatalError("--only takes main or frozen") }
                only = path
            case "--split": split = true
            default: fatalError("peer-usage <copy> [rounds] [--only main|frozen | --split]")
            }
        }
        if split && only != nil { fatalError("--split runs both paths; leave out --only") }
    }
}

func runPeerUsageFrozenBenchmark(path: String, rounds: Int, only: String? = nil) throws {
    guard path.hasPrefix("/"), path.contains("/scratch/"), FileManager.default.fileExists(atPath: path) else {
        fatalError("peer-usage needs an existing absolute scratch copy of the ledger")
    }
    let env = ProcessInfo.processInfo.environment
    let paths = Set((only ?? env["PEER_USAGE_PATHS"] ?? "main,frozen").split(separator: ",").map(String.init))
    guard !paths.isEmpty, paths.isSubset(of: ["main", "frozen"]) else { fatalError("PEER_USAGE_PATHS takes main, frozen or both") }
    let shareNames = env["BENCH_SHARE_NAMES"] == "1"
    let baseMs = env["PEER_USAGE_NOW_MS"].flatMap(Int64.init) ?? Int64(Date().timeIntervalSince1970 * 1000)

    let source = URL(fileURLWithPath: path)
    // The ledger opens only inside a folder chain no other user can write
    // (SecureDirectory); the private temporary folder is one on both hosts.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("peer-usage-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: folder) }
    let ledger = folder.appendingPathComponent("usage-ledger.db")
    try FileManager.default.copyItem(at: source, to: ledger)
    let wal = URL(fileURLWithPath: path + "-wal")
    if FileManager.default.fileExists(atPath: wal.path) {
        try FileManager.default.copyItem(at: wal, to: URL(fileURLWithPath: ledger.path + "-wal"))
    }
    // Self-hosted settings: an empty suite nothing else writes.
    let selfHosted = IsolatedDefaults("peer-usage-205")
    defer { selfHosted.remove() }

    // One writable open builds the companion in the copy, as the app's writer does.
    let pinned: String
    do {
        let store = try UsageLedgerStore(path: ledger.path, selfHostedDefaults: selfHosted.defaults)
        defer { store.close() }
        guard let local = try store.metadataValue(forKey: UsageLedgerStore.localInstallationKey) else {
            fatalError("the copy has no pinned installation")
        }
        pinned = local
    }

    func cpu() -> Double {
        var usage = rusage()
        #if canImport(Glibc)
        getrusage(__rusage_who_t(Glibc.RUSAGE_SELF.rawValue), &usage)
        #else
        getrusage(Darwin.RUSAGE_SELF, &usage)
        #endif
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }
    func peakRSS() -> Int {
        var usage = rusage()
        #if canImport(Glibc)
        getrusage(__rusage_who_t(Glibc.RUSAGE_SELF.rawValue), &usage)
        #else
        getrusage(Darwin.RUSAGE_SELF, &usage)
        #endif
        return Int(usage.ru_maxrss)
    }
    func timed<T>(_ body: () throws -> T) rethrows -> (T, [String: Double]) {
        let wall = Date(), start = cpu()
        let value = try body()
        return (value, ["cpuSeconds": cpu() - start, "wallSeconds": Date().timeIntervalSince(wall)])
    }
    func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    let frozen = PeerUsageFrozenDays(recheck: { .off }, log: { _ in })
    let frozenRegistry = PeerUsageVerifiedBytes()
    var roundsOut: [[String: Any]] = []
    var identical = true
    var facts = 0, wireBytes = 0
    for round in 0...rounds {
        if round > 0 {
            // One new fact today: an agent's turn in an ingestion round.
            let store = try UsageLedgerStore(path: ledger.path, selfHostedDefaults: selfHosted.defaults)
            let at = baseMs + Int64(round)
            _ = try store.apply(facts: [UsageLedgerFact(
                installationID: pinned, measurementSource: "bench-frozen-205", sourceEventID: "bench-205-\(round)",
                sourceRevision: 0, harness: UsageHarness(rawValue: "unknown")!, provider: "bench", model: "bench-model",
                billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day, dayKey: AccountingCalendar.dayKey(forMs: at),
                counts: UsageLedgerCounts(totalTokens: Int64(1_000 + round), inputTokens: 600, outputTokens: Int64(400 + round), apiCallCount: 1),
                sourceAtMs: at, observedAtMs: at)])
            store.close()
        }
        var row: [String: Any] = ["round": round]
        var mainBytes: Data?
        var frozenBytes: Data?
        if paths.contains("main") {
            let store = try UsageLedgerStore.openReadOnly(path: ledger.path, selfHostedDefaults: selfHosted.defaults)
            let (wire, cost) = try timed { () -> PeerUsageExchange.PublishedWire in
                let wire = try PeerUsageExchange.publishedWire(
                    PeerUsageExchange.document(store: store, machineName: nil, shareNames: shareNames, defaults: selfHosted.defaults))
                _ = PeerUsageVerifiedBytes().register(wire)
                return wire
            }
            store.close()
            mainBytes = wire.bytes
            facts = wire.factCount; wireBytes = wire.bytes.count
            row["main"] = cost
            row["mainSHA256"] = digest(wire.bytes)
        }
        if paths.contains("frozen") {
            let store = try UsageLedgerStore.openReadOnly(path: ledger.path, selfHostedDefaults: selfHosted.defaults)
            let before = frozen.counts
            let (pair, cost) = try timed { () -> (PeerUsageExchange.PublishedWire, PeerUsageVerifiedBytes.Registration) in
                let wire = try frozen.publishedWire(store: store, machineName: nil, shareNames: shareNames,
                                                    defaults: selfHosted.defaults, now: Date())
                return (wire, frozenRegistry.register(wire))
            }
            store.close()
            let after = frozen.counts
            frozenBytes = pair.0.bytes
            facts = pair.0.factCount; wireBytes = pair.0.bytes.count
            var detail: [String: Any] = cost
            detail["partsBuilt"] = after.partsBuilt - before.partsBuilt
            detail["partsReused"] = after.partsReused - before.partsReused
            detail["fallback"] = after.fallbacks - before.fallbacks
            detail["registration"] = "\(pair.1)"
            row["frozen"] = detail
            row["frozenSHA256"] = digest(pair.0.bytes)
        }
        if let mainBytes, let frozenBytes {
            row["identical"] = mainBytes == frozenBytes
            identical = identical && mainBytes == frozenBytes
        }
        roundsOut.append(row)
    }
    func average(_ key: String, _ field: String) -> Double? {
        let values = roundsOut.dropFirst().compactMap { ($0[key] as? [String: Any])?[field] as? Double }
        return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }
    let counts = frozen.counts
    var output: [String: Any] = [
        "mode": "peer-usage", "paths": paths.sorted(), "rounds": rounds, "facts": facts, "wireBytes": wireBytes,
        "perRound": roundsOut, "shareNames": shareNames,
        // ru_maxrss: kilobytes on Linux, bytes on macOS.
        "peakRSS": peakRSS(),
        "peakRSSUnit": {
            #if canImport(Glibc)
            return "KiB"
            #else
            return "bytes"
            #endif
        }(),
    ]
    if paths.count == 2 { output["identicalEveryRound"] = identical }
    if paths.contains("frozen") {
        output["frozenFallbacks"] = counts.fallbacks
        output["frozenFallbacksAfterFirstBuild"] = roundsOut.dropFirst().reduce(0) { $0 + ((($1["frozen"] as? [String: Any])?["fallback"] as? Int) ?? 0) }
        output["frozenFallbackReasons"] = counts.fallbackReasons
        output["frozenParts"] = counts.partsBuilt == 0 ? 0 : (roundsOut.first?["frozen"] as? [String: Any])?["partsBuilt"] ?? 0
    }
    var averages: [String: Double] = [:]
    for key in ["main", "frozen"] {
        if let value = average(key, "cpuSeconds") { averages[key + "CPUSecondsPerRound"] = value }
        if let value = average(key, "wallSeconds") { averages[key + "WallSecondsPerRound"] = value }
    }
    output["averagesAfterFirstBuild"] = averages
    print("PEER-USAGE " + String(decoding: try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]), as: UTF8.self))
    if paths.count == 2 && !identical { exit(3) }
}

/// `--split`: each path in its own child process (this binary with
/// `--only`), on the same copy and the same appended facts, so each
/// `peakRSS` is that path's alone. The bytes are compared by the per-round
/// SHA-256 both runs print.
func runPeerUsageSplitBenchmark(path: String, rounds: Int) throws {
    guard let binary = Bundle.main.executableURL else { fatalError("peer-usage --split: no executable path") }
    var environment = ProcessInfo.processInfo.environment
    environment["PEER_USAGE_PATHS"] = nil
    environment["PEER_USAGE_NOW_MS"] = environment["PEER_USAGE_NOW_MS"] ?? String(Int64(Date().timeIntervalSince1970 * 1000))
    var runs: [String: [String: Any]] = [:]
    for only in ["main", "frozen"] {
        let child = Process()
        child.executableURL = binary
        child.arguments = ["peer-usage", path, String(rounds), "--only", only]
        child.environment = environment
        let pipe = Pipe()
        child.standardOutput = pipe
        try child.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        let prefix = "PEER-USAGE "
        guard child.terminationStatus == 0,
              let line = String(decoding: data, as: UTF8.self).split(separator: "\n").last(where: { $0.hasPrefix(prefix) }),
              let report = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(prefix.count).utf8))) as? [String: Any] else {
            fatalError("peer-usage --only \(only) failed (status \(child.terminationStatus))")
        }
        runs[only] = report
    }
    func digests(_ only: String) -> [String] {
        ((runs[only]?["perRound"] as? [[String: Any]]) ?? []).compactMap { $0[only + "SHA256"] as? String }
    }
    let main = digests("main"), frozen = digests("frozen")
    let identical = main.count == rounds + 1 && main == frozen
    var output: [String: Any] = ["mode": "peer-usage-split", "rounds": rounds, "identicalEveryRound": identical]
    for (only, report) in runs {
        var summary: [String: Any] = [:]
        for key in ["peakRSS", "peakRSSUnit", "facts", "wireBytes", "averagesAfterFirstBuild", "frozenFallbacks",
                    "frozenFallbacksAfterFirstBuild", "frozenFallbackReasons", "frozenParts"] {
            if let value = report[key] { summary[key] = value }
        }
        let first = (report["perRound"] as? [[String: Any]])?.first?[only] as? [String: Any]
        summary["firstBuild"] = first
        output[only] = summary
    }
    print("PEER-USAGE-SPLIT " + String(decoding: try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]), as: UTF8.self))
    if !identical { exit(3) }
}
