import ClaudeVisualizerCore
import Foundation

// s128 — F-121: both Macs' usage in each Mac's reports, live over the Other
// Mac link. Each Mac publishes its OWN ledger facts (`PeerUsageExchange`), the
// other imports them as a separate machine through the same replace-never-add
// machine import as a dropped folder. Everything here is synthetic.

private func s128UsageExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func s128UsageTempDir(_ name: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("s128-peer-usage-\(name)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func s128UsageSource(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let text = try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8) else {
        fputs("FAIL: could not read source \(relative)\n", stderr)
        exit(1)
    }
    return text
}

private let s128LocalInstallation = "visualizer-test-s128-local"
private let s128LocalMachine = "mac-test-s128-local"
private let s128RemoteInstallation = "visualizer-test-s128-remote"
private let s128RemoteMachine = "mac-test-s128-remote"
private let s128Sources: [String] = HermesLedgerMeasurementSource.all + OpenCodeLedgerMeasurementSource.all
    + CLILedgerMeasurementSource.all + UsageLedgerLegacyLane.allCases.map(\.measurementSource)

private func s128Fact(
    installation: String,
    source: String = CLILedgerMeasurementSource.claudeCode,
    harness: UsageHarness = .claudeCode,
    event: String,
    day: String,
    tokens: Int64,
    session: String,
    money: Int64 = 0
) -> UsageLedgerFact {
    let start = AccountingCalendar.date(fromDayKey: day)!
    return UsageLedgerFact(
        installationID: installation,
        measurementSource: source,
        sourceEventID: event,
        sourceRevision: 0,
        harness: harness,
        profileID: "demo-project",
        childSessionID: session,
        provider: harness == .codexCLI ? "openai" : "anthropic",
        model: "test-model",
        billingClass: .subscriptionIncluded,
        quality: .exactSourceRecorded,
        periodGrain: .day,
        dayKey: day,
        counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens, apiCallCount: 1),
        money: money > 0 ? [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: try! MicroUSD(money))] : [],
        sourceAtMs: Int64(start.timeIntervalSince1970 * 1000),
        observedAtMs: Int64(start.timeIntervalSince1970 * 1000) + 1000
    )
}

private func s128Store(_ root: URL, installation: String, machine: String, facts: [UsageLedgerFact]) -> UsageLedgerStore {
    let store = try! UsageLedgerStore(path: root.appendingPathComponent("usage-ledger.db").path)
    _ = try! store.adoptLocalInstallation(proposedInstallationID: installation, machineID: machine, createdAtMs: 1)
    if !facts.isEmpty { _ = try! store.apply(facts: facts, cursors: []) }
    return store
}

private func s128Tokens(_ store: UsageLedgerStore, installation: String) -> Int64 {
    let filter = UsageLedgerFilter(grain: .day, periodFrom: "2026-07-01", periodTo: "2026-12-31",
                                   measurementSources: s128Sources, installationID: installation)
    return (try? store.query(filter, grouping: [], limit: 1))?.aggregates.first?.counters.totalTokens ?? 0
}

private func s128RemoteFacts(extra: Bool = false) -> [UsageLedgerFact] {
    var facts = [
        s128Fact(installation: s128RemoteInstallation, event: "cli-day-v1-a", day: "2026-09-21",
                 tokens: 2_000, session: "remote-claude-1", money: 3_000_000),
        s128Fact(installation: s128RemoteInstallation, source: CLILedgerMeasurementSource.codexCLI, harness: .codexCLI,
                 event: "cli-day-v1-b", day: "2026-09-22", tokens: 300, session: "remote-codex-1"),
        // A session the receiving Mac already holds: never counted twice.
        s128Fact(installation: s128RemoteInstallation, event: "cli-day-v1-shared", day: "2026-09-22",
                 tokens: 777, session: "shared-session"),
        // Something that Mac imported itself: never published (no echo).
        s128Fact(installation: s128RemoteInstallation, event: UsageLedgerMachineImport.eventIDPrefix + "echo",
                 day: "2026-09-23", tokens: 55_555, session: "echoed-session"),
    ]
    if extra {
        facts.append(s128Fact(installation: s128RemoteInstallation, event: "cli-day-v1-c", day: "2026-09-24",
                              tokens: 40, session: "remote-claude-2"))
    }
    return facts
}

func runS128PeerUsageTests() {
    testS128UsageDocumentCarriesOnlyThatMacsOwnFacts()
    testS128LiveImportReplacesNeverAddsAndSupersedesTheDroppedFolder()
    testS128LiveImportRefusesOwnDataAndHostileBodies()
    testS128UsageIsServedOnlyByTheAppListener()
}

private func testS128UsageDocumentCarriesOnlyThatMacsOwnFacts() {
    let root = s128UsageTempDir("document")
    defer { try? FileManager.default.removeItem(at: root) }
    let remote = s128Store(root, installation: s128RemoteInstallation, machine: s128RemoteMachine, facts: s128RemoteFacts())
    defer { remote.close() }

    let document = try! PeerUsageExchange.document(store: remote, machineName: "Travel Mac")
    s128UsageExpect(document.installationID == s128RemoteInstallation && document.machineID == s128RemoteMachine,
                    "the document names that Mac's pinned installation and machine")
    s128UsageExpect(document.facts.count == 3, "its own facts only, never one it imported (\(document.facts.count))")
    s128UsageExpect(!document.facts.contains { $0.sourceEventID.hasPrefix(UsageLedgerMachineImport.eventIDPrefix) },
                    "an imported fact is never published back")
    s128UsageExpect(document.machineName == "Travel Mac", "the machine name travels")

    let body = try! PeerUsageExchange.encode(document)
    let again = try! PeerUsageExchange.encode(try! PeerUsageExchange.document(store: remote, machineName: "Travel Mac"))
    s128UsageExpect(body == again && PeerUsageExchange.entityTag(body) == PeerUsageExchange.entityTag(again),
                    "an unchanged ledger encodes to identical bytes, so its entity tag stays put")
    let wire = try! PeerUsageExchange.inflateForTesting(body, limit: PeerUsageExchange.maximumDocumentBytes)
    let text = String(decoding: wire, as: UTF8.self)
    for privateValue in [s128RemoteInstallation, s128RemoteMachine, "Travel Mac", "demo-project", "remote-claude-1", "cli-day-v1-a"] {
        s128UsageExpect(!text.contains(privateValue), "wire removes raw identity: \(privateValue)")
    }
    var polluted = try! JSONSerialization.jsonObject(with: wire) as! [String: Any]
    polluted["privateFutureField"] = "synthetic-private-marker"
    let pollutedBody = try! (JSONSerialization.data(withJSONObject: polluted) as NSData).compressed(using: .zlib) as Data
    let safeBody = try! PeerUsageExchange.projectedWire(pollutedBody)
    s128UsageExpect(safeBody == body, "network serving projects unknown disk fields and preserves IDs")
    polluted["format"] = "visualizer-peer-usage-v1"
    let oldBody = try! (JSONSerialization.data(withJSONObject: polluted) as NSData).compressed(using: .zlib) as Data
    do { _ = try PeerUsageExchange.decode(oldBody); s128UsageExpect(false, "old wire format must fail clearly") }
    catch { s128UsageExpect(error as? PeerUsageExchange.ExchangeError == .malformed("format"), "format mismatch is explicit") }
    let decoded = try! PeerUsageExchange.decode(body)
    s128UsageExpect(decoded.facts.map(\.counts) == document.facts.map(\.counts) && decoded.skippedFacts == 0,
                    "every fact survives the wire exactly, money included")
    s128UsageExpect(decoded.machineName == "Other Mac" && decoded.ledgerSchema == min(document.ledgerSchema, 4),
                    "the header survives the wire")
}

private func testS128LiveImportReplacesNeverAddsAndSupersedesTheDroppedFolder() {
    let root = s128UsageTempDir("import")
    defer { try? FileManager.default.removeItem(at: root) }
    let remoteRoot = root.appendingPathComponent("remote")
    let localRoot = root.appendingPathComponent("local")
    try! FileManager.default.createDirectory(at: remoteRoot, withIntermediateDirectories: true)
    try! FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
    let local = s128Store(localRoot, installation: s128LocalInstallation, machine: s128LocalMachine, facts: [
        s128Fact(installation: s128LocalInstallation, event: "cli-day-v1-local", day: "2026-09-22",
                 tokens: 10_000, session: "shared-session"),
    ])
    defer { local.close() }

    // The owner had dropped the other Mac's folder before (s127): the same
    // machine, imported from a folder copy of its ledger.
    let importRoot = localRoot.appendingPathComponent(UsageLedgerMachineImport.importDirectoryName)
    let folder = importRoot.appendingPathComponent("travel")
    try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    do {
        let dropped = s128Store(folder, installation: s128RemoteInstallation, machine: s128RemoteMachine,
                                facts: Array(s128RemoteFacts().prefix(1)))
        dropped.close()
    }
    let first = UsageLedgerMachineImport.importDroppedFolders(
        importRoot: importRoot, store: local, localArchiveRoot: localRoot, localMachineID: s128LocalMachine, nowMs: 1_000
    )
    guard case .imported? = first.first?.result else {
        s128UsageExpect(false, "precondition: the dropped folder imports (\(first))")
        return
    }
    s128UsageExpect(s128Tokens(local, installation: s128RemoteInstallation) == 2_000, "precondition: the folder's 2,000 tokens")

    // Now the other Mac shares live.
    let remote = s128Store(remoteRoot, installation: s128RemoteInstallation, machine: s128RemoteMachine,
                           facts: s128RemoteFacts())
    let body = try! PeerUsageExchange.encode(try! PeerUsageExchange.document(store: remote, machineName: "Travel Mac"))
    remote.close()
    let live = PeerUsageExchange.importDocument(body: body, store: local, localMachineID: s128LocalMachine, nowMs: 2_000)
    s128UsageExpect(live == .imported(factCount: 2, label: "Other Mac"),
                    "the live document replaces the folder import, minus the session this Mac holds (\(live))")
    s128UsageExpect(s128Tokens(local, installation: s128RemoteInstallation) == 2_300,
                    "that Mac reads 2,000 + 300, not the folder's copy on top (\(s128Tokens(local, installation: s128RemoteInstallation)))")
    s128UsageExpect(s128Tokens(local, installation: s128LocalInstallation) == 10_000, "this Mac's own usage is untouched")
    s128UsageExpect((try? UsageLedgerMachineImport.importedMachineNames(store: local))?[s128RemoteMachine] == "Other Mac",
                    "reports and the chart name the machine")

    // Analytics consumes a history document, not the report read model. Prove
    // that the peer-import namespace survives that entire second path.
    let now = AccountingCalendar.date(fromDayKey: "2026-09-23")!
    let history = try! UsageHistoryDocument.build(store: local, measurementSources: s128Sources,
        localMachineID: s128LocalMachine,
        machineNames: try! UsageLedgerMachineImport.importedMachineNames(store: local), now: now)
    let analytics = try! DesktopUsageAnalytics(data: history.json)
    let thisMac = analytics.machineOptions.first { $0.label == "This Mac" }!
    let otherMac = analytics.machineOptions.first { $0.label == "Other machine" }!  // #138: the stored "Other Mac" shows neutral
    // #170: a Tool choice is read when chosen (the reader's path), so it is
    // resolved here exactly as Analytics resolves it.
    let names = try! UsageLedgerMachineImport.importedMachineNames(store: local)
    for (tool, expected) in [(nil, 12_300), ("claudeCode", 12_000), ("codexCLI", 300)] as [(String?, Double)] {
        func total(_ machine: String?) -> Double {
            let selection = DesktopUsageAnalytics.Selection(range: .all, metric: .tokens, machine: machine, tool: tool)
            // Unread, a choice is an empty history on every machine, never
            // one machine's unfiltered numbers.
            if analytics.pendingFilter(for: selection) != nil {
                s128UsageExpect(analytics.present(selection, now: now).rangeTotal == 0,
                                "an unread Tool choice shows nothing, on any machine (tool=\(tool ?? "all"))")
            }
            let resolved = try! analytics.resolving(selection) { choice in
                try UsageHistoryDocument.buildFiltered(store: local, measurementSources: s128Sources,
                    localMachineID: s128LocalMachine, machineNames: names, now: now,
                    tool: choice.tool, profile: choice.profile, project: choice.project)!.json
            }
            return resolved.present(selection, now: now).rangeTotal
        }
        s128UsageExpect(total(nil) == total(thisMac.key) + total(otherMac.key),
                        "All machines = This Mac + Other Mac after a real peer import (tool=\(tool ?? "all"))")
        s128UsageExpect(total(nil) == expected, "the Tool's total counts imported peer usage (tool=\(tool ?? "all"), \(total(nil)))")
    }
    s128UsageExpect(analytics.present(.init(range: .all, metric: .tokens), now: now).rangeTotal == 12_300,
                    "Analytics includes 10,000 local plus 2,300 imported peer tokens")

    let unchanged = PeerUsageExchange.importDocument(body: body, store: local, localMachineID: s128LocalMachine, nowMs: 3_000)
    s128UsageExpect(unchanged == .unchanged(label: "Other Mac"), "the same document again writes nothing (\(unchanged))")

    // The dropped folder is still there: from now on it is skipped, so the two
    // sources never supersede each other on every launch.
    let later = UsageLedgerMachineImport.importDroppedFolders(
        importRoot: importRoot, store: local, localArchiveRoot: localRoot, localMachineID: s128LocalMachine, nowMs: 4_000
    )
    s128UsageExpect(later.first?.result == .skipped("live_peer_sync"),
                    "a machine that shares live skips its dropped folder (\(later))")
    s128UsageExpect(s128Tokens(local, installation: s128RemoteInstallation) == 2_300, "and its totals stay the live ones")

    // That Mac worked more: the next document supersedes, never adds.
    let grownRoot = root.appendingPathComponent("grown")
    try! FileManager.default.createDirectory(at: grownRoot, withIntermediateDirectories: true)
    let grown = s128Store(grownRoot, installation: s128RemoteInstallation, machine: s128RemoteMachine,
                          facts: s128RemoteFacts(extra: true))
    let grownBody = try! PeerUsageExchange.encode(try! PeerUsageExchange.document(store: grown, machineName: "Travel Mac"))
    grown.close()
    s128UsageExpect(PeerUsageExchange.entityTag(grownBody) != PeerUsageExchange.entityTag(body), "new usage, new entity tag")
    let next = PeerUsageExchange.importDocument(body: grownBody, store: local, localMachineID: s128LocalMachine, nowMs: 5_000)
    s128UsageExpect(next == .imported(factCount: 3, label: "Other Mac"), "the grown document imports (\(next))")
    s128UsageExpect(s128Tokens(local, installation: s128RemoteInstallation) == 2_340,
                    "2,000 + 300 + 40: the whole set replaced, not summed with the last one")
}

private func testS128LiveImportRefusesOwnDataAndHostileBodies() {
    let root = s128UsageTempDir("refuse")
    defer { try? FileManager.default.removeItem(at: root) }
    let local = s128Store(root, installation: s128LocalInstallation, machine: s128LocalMachine, facts: [
        s128Fact(installation: s128LocalInstallation, event: "cli-day-v1-local", day: "2026-09-22",
                 tokens: 10_000, session: "local-session"),
    ])
    defer { local.close() }

    let own = try! PeerUsageExchange.encode(try! PeerUsageExchange.document(store: local, machineName: "Desk"))
    s128UsageExpect(PeerUsageExchange.importDocument(body: own, store: local, localMachineID: s128LocalMachine, nowMs: 1)
                        == .refused("own_data"),
                    "this Mac's own document (a mis-set address pointing at itself) is refused")

    s128UsageExpect(PeerUsageExchange.importDocument(body: Data("not zlib".utf8), store: local,
                                                     localMachineID: s128LocalMachine, nowMs: 1) == .refused("unreadable"),
                    "garbage is refused, not imported")

    // A small body that inflates past the bound is stopped while inflating.
    let bomb = try! (Data(count: 4 * 1024 * 1024) as NSData).compressed(using: .zlib) as Data
    do {
        _ = try PeerUsageExchange.inflateForTesting(bomb, limit: 1024 * 1024)
        s128UsageExpect(false, "an over-bound inflate must throw")
    } catch {
        s128UsageExpect(error as? PeerUsageExchange.ExchangeError == .tooLarge, "the inflate bound holds (\(error))")
    }

    // One unreadable fact costs that fact, not the document.
    let document = PeerUsageExchange.Document(
        installationID: s128RemoteInstallation, machineID: s128RemoteMachine, machineName: nil,
        ledgerSchema: UsageLedgerStore.currentSchemaVersion,
        facts: [s128Fact(installation: s128RemoteInstallation, event: "cli-day-v1-a", day: "2026-09-21",
                         tokens: 5, session: "remote-1")]
    )
    let json = try! PeerUsageExchange.inflateForTesting(try! PeerUsageExchange.encode(document), limit: 1 << 20)
    var object = try! JSONSerialization.jsonObject(with: json) as! [String: Any]
    object["facts"] = (object["facts"] as! [Any]) + [["source": "x"], "not an object"]
    let tampered = try! (JSONSerialization.data(withJSONObject: object) as NSData).compressed(using: .zlib) as Data
    let decoded = try! PeerUsageExchange.decode(tampered)
    s128UsageExpect(decoded.facts.count == 1 && decoded.skippedFacts == 2, "drift degrades a fact, never the document")
    s128UsageExpect(PeerUsageExchange.importDocument(body: tampered, store: local, localMachineID: s128LocalMachine, nowMs: 2)
                        == .imported(factCount: 1, label: UsageLedgerMachineImport.liveDefaultLabel, skippedFacts: 2),
                    "an unnamed peer is labelled Other Mac, and the entries left out are reported (#257)")
}

private func testS128UsageIsServedOnlyByTheAppListener() {
    let peer = "100.101.102.103"
    s128UsageExpect(PeerServingRules.decision(method: "GET", path: PeerUsageExchange.route, remoteHost: peer) == .usageFacts,
                    "the peer listener serves the usage document to a tailnet peer")
    s128UsageExpect(PeerServingRules.decision(method: "HEAD", path: PeerUsageExchange.route, remoteHost: peer)
                        == .usageFactsHeadersOnly, "HEAD answers headers only")
    s128UsageExpect(PeerServingRules.decision(method: "GET", path: PeerUsageExchange.route, remoteHost: "192.168.1.20")
                        == .forbidden, "a LAN neighbour gets 403, as for the state")
    s128UsageExpect(PeerServingRules.decision(method: "POST", path: PeerUsageExchange.route, remoteHost: peer)
                        == .methodNotAllowed, "read-only")
    s128UsageExpect(PeerRules.usageFactsURL(forPeerAddress: "100.101.102.103")?.absoluteString
                        == "http://100.101.102.103:8078/api/usage-facts", "a bare address dials the app listener")
    s128UsageExpect(PeerRules.usageFactsURL(forPeerAddress: "100.101.102.103:8077")?.port == PeerRules.appStatePort,
                    "the legacy dashboard port never serves usage, so the app port is dialled")
    s128UsageExpect(PeerRules.usageFactsURL(forPeerAddress: "evil.example.com") == nil, "the host allowlist holds")

    let server = s128UsageSource("Sources/ClaudeVisualizerCore/PeerStateHTTPServer.swift")
    // #150: the published file is built in Core by `PeerUsagePublication`
    // (the Mac's `UsageHistoryPublisher` only drives it).
    let publisher = s128UsageSource("Sources/ClaudeVisualizerCore/PeerUsagePublication.swift")
    let sync = s128UsageSource("visualizer/visualizer/ClaudeVisualizer/Services/PeerUsageSync.swift")
    s128UsageExpect(server.contains("If-None-Match".lowercased()) && server.contains("status: 304"),
                    "an unchanged document is answered 304 with no body")
    // #205: through the frozen days, whose fallback and re-check oracle is
    // main's own document of this Mac's facts.
    let frozen = s128UsageSource("Sources/ClaudeVisualizerCore/PeerUsageFrozenDays.swift")
    s128UsageExpect(publisher.contains("frozenDays.publishedWire(store: store")
                        && frozen.contains("PeerUsageExchange.document(store: store")
                        && frozen.contains(".filter { !UsageLedgerMachineImport.isImportedEventID($0.sourceEventID) }"),
                    "the published file is built from this Mac's own facts")
    s128UsageExpect(sync.contains("peer.freshness == .live") && sync.contains("completionHandler(nil)"),
                    "the fetch runs only against a live peer and refuses redirects")
}
