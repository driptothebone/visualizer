import Foundation
import ClaudeVisualizerCore
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// #177 C5: Other Mac listener CPU per published change of `peer-usage.bin`.
///
/// `peer-serving <abs scratch folder> [<abs scratch copy of usage-ledger.db>]`
///
/// The document is the ledger copy's own facts, built as the publisher builds
/// it (`BENCH_SHARE_NAMES=1` for names on), or without a copy a synthetic one
/// of `BENCH_FACTS` facts (default 21,000, about 3.1 MB on the wire, the size
/// of the owner's 2.98 MB `peer-usage.bin`). Only the scratch folder is
/// written; nothing of the installed app is read.
///
/// - before: what main does on every stat change: read + `projectedWire`.
/// - after.register: the publisher's one-off registration check per new body.
/// - after.publishedChange: read + `PeerUsageServing.prepare` of registered bytes.
/// - after.launchFile: a file this process did not publish: the first change
///   projects once, later stat-only changes do not.
/// - after.foreignInput: a file with an extra private field: projected once,
///   then answered from the remembered output (never its own bytes).
func runPeerServingBenchmark(folder: String, ledgerCopy: String?) throws {
    guard folder.hasPrefix("/"), (folder + "/").contains("/scratch/") else {
        fatalError("peer-serving needs an absolute scratch folder")
    }
    let env = ProcessInfo.processInfo.environment
    let rounds = max(1, Int(env["BENCH_ROUNDS"] ?? "") ?? 5)
    let root = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent("peer-serving-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent(PeerUsageExchange.fileName)

    var output: [String: Any] = ["mode": "peer-serving", "rounds": rounds]
    func measure<T>(_ label: String, _ body: () throws -> T) rethrows -> T {
        let wall = Date(), cpu = peerServingCPUSeconds()
        let value = try body()
        output[label] = ["cpuSeconds": peerServingCPUSeconds() - cpu, "wallSeconds": Date().timeIntervalSince(wall)]
        return value
    }
    /// Average over `rounds` stat changes: each one reads the file again.
    func perChange(_ label: String, _ body: (Data) -> PeerUsageServing.Prepared?) throws -> [PeerUsageServing.Prepared?] {
        var answers: [PeerUsageServing.Prepared?] = []
        let wall = Date(), cpu = peerServingCPUSeconds()
        for _ in 0..<rounds { answers.append(body(try Data(contentsOf: file))) }
        output[label] = ["cpuSecondsPerChange": (peerServingCPUSeconds() - cpu) / Double(rounds),
                         "wallSecondsPerChange": Date().timeIntervalSince(wall) / Double(rounds)]
        return answers
    }

    let document: PeerUsageExchange.Document = try measure("publish.document") {
        if let ledgerCopy {
            guard ledgerCopy.hasPrefix("/"), ledgerCopy.contains("/scratch/"), FileManager.default.fileExists(atPath: ledgerCopy) else {
                fatalError("peer-serving reads only an existing scratch copy of the ledger")
            }
            let store = try UsageLedgerStore.openReadOnly(path: ledgerCopy)
            defer { store.close() }
            return try PeerUsageExchange.document(store: store, machineName: nil, shareNames: env["BENCH_SHARE_NAMES"] == "1")
        }
        return peerServingSyntheticDocument(facts: max(1, Int(env["BENCH_FACTS"] ?? "") ?? 21_000))
    }
    output["source"] = ledgerCopy == nil ? "synthetic" : "ledger copy"
    let published = try measure("publish.encode") { try PeerUsageExchange.publishedWire(document) }
    output["facts"] = published.factCount
    output["wireBytes"] = published.bytes.count
    try published.bytes.write(to: file)

    // Before: every stat change is a full projection.
    var beforeOutput: Data?
    _ = try perChange("before") { raw in
        beforeOutput = try? PeerUsageExchange.projectedWire(raw)
        return nil
    }
    output["projectionIsIdentity"] = beforeOutput == published.bytes

    // After, publisher lane: once per new body.
    let registry = PeerUsageVerifiedBytes()
    let registration = measure("after.register") { registry.register(published) }
    output["registration"] = "\(registration)"

    // After, listener: a published change.
    let serving = PeerUsageServing(verifiedBytes: registry)
    let publishedAnswers = try perChange("after.publishedChange") { serving.prepare($0) }

    // After, a launch-time file: first change projects, then none.
    let launch = PeerUsageServing(verifiedBytes: PeerUsageVerifiedBytes())
    let launchFirst = try measure("after.launchFile.first") { launch.prepare(try Data(contentsOf: file)) }
    let launchRepeats = try perChange("after.launchFile.repeat") { launch.prepare($0) }

    // After, a foreign input with an extra private field.
    let json = try PeerUsageExchange.inflateForTesting(published.bytes, limit: PeerUsageExchange.maximumDocumentBytes)
    var object = try JSONSerialization.jsonObject(with: json) as? [String: Any] ?? [:]
    var facts = object["facts"] as? [[String: Any]] ?? []
    if !facts.isEmpty { facts[0]["benchExtraField"] = "dropped by the projection" }
    object["facts"] = facts
    let foreign = try PeerUsageExchange.deflateForTesting(try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
    try foreign.write(to: file)
    let foreignServing = PeerUsageServing(verifiedBytes: PeerUsageVerifiedBytes())
    let foreignFirst = try measure("after.foreignInput.first") { foreignServing.prepare(try Data(contentsOf: file)) }
    let foreignRepeats = try perChange("after.foreignInput.repeat") { foreignServing.prepare($0) }

    // The served bytes and ETags never move across repeats, and a foreign
    // input's own bytes are never served.
    let launchTags = Set(([launchFirst] + launchRepeats).map { $0?.tag ?? "none" })
    let foreignWires = Set(([foreignFirst] + foreignRepeats).map { $0?.wire ?? Data() })
    output["checks"] = [
        "publishedServedAsIs": publishedAnswers.allSatisfy { $0?.wire == published.bytes && $0?.source == .verifiedFile },
        "launchFileOneTag": launchTags.count == 1 && !launchTags.contains("none"),
        "foreignNeverServedRaw": foreignWires.count == 1 && !foreignWires.contains(foreign) && !foreignWires.contains(Data()),
    ]
    output["projections"] = [
        "publishedChange": serving.counts.projections,
        "launchFile": launch.counts.projections,
        "foreignInput": foreignServing.counts.projections,
    ]
    print("PEER-SERVING " + String(decoding: try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]), as: UTF8.self))
}

private func peerServingCPUSeconds() -> Double {
    var usage = rusage()
    #if canImport(Glibc)
    getrusage(__rusage_who_t(Glibc.RUSAGE_SELF.rawValue), &usage)
    #else
    getrusage(Darwin.RUSAGE_SELF, &usage)
    #endif
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
        + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
}

/// Day facts over 100 days, agent profile and project names, unique events
/// and sessions (they become 64-hex pseudonyms, which barely compress).
private func peerServingSyntheticDocument(facts count: Int) -> PeerUsageExchange.Document {
    let agent = UsageHarness(rawValue: "hermes")!
    let now: Int64 = 1_794_700_800_000
    let facts = (0..<count).map { index -> UsageLedgerFact in
        let at = now - Int64(index % 400) * 21_600_000
        return UsageLedgerFact(
            installationID: "bench-installation", measurementSource: "bench-source", sourceEventID: "event-\(index)",
            sourceRevision: Int64(index % 7), harness: agent, profileID: "profile-\(index % 4)", projectID: "project-\(index % 9)",
            parentSessionID: "parent-\(index % 50)", childSessionID: "child-\(index)", provider: "provider-a",
            model: "model-\(index % 5)", billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day,
            dayKey: AccountingCalendar.dayKey(forMs: at),
            counts: UsageLedgerCounts(totalTokens: Int64(1_000 + index), inputTokens: Int64(600 + index), outputTokens: 400, apiCallCount: 3),
            sourceAtMs: at, observedAtMs: at + 1_000)
    }
    return PeerUsageExchange.Document(installationID: "bench-installation", machineID: "bench-machine", machineName: nil,
                                      ledgerSchema: 6, facts: facts, shareNames: true)
}
