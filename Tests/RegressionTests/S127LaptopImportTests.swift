import ClaudeVisualizerCore
import CryptoKit
import Foundation

// s127 — importing ANOTHER Mac's dropped Visualizer data folder
// (`~/.claude/visualizer/import/<name>/`) into this Mac's ledger as a separate
// machine (`UsageLedgerMachineImport`). Everything here is synthetic: small
// ledgers and weekly archives built in temporary directories.

private func s127ImportExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func s127ImportTempDir(_ name: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("s127-machine-import-\(name)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func s127ImportSource(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let text = try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8) else {
        fputs("FAIL: could not read source \(relative)\n", stderr)
        exit(1)
    }
    return text
}

private let s127LocalInstallation = "visualizer-test-local-installation"
private let s127LocalMachine = "mac-test-local-machine"
private let s127RemoteInstallation = "visualizer-test-remote-installation"
private let s127RemoteMachine = "mac-test-remote-machine"
private let s127ImportSources: [String] =
    HermesLedgerMeasurementSource.all + OpenCodeLedgerMeasurementSource.all
    + CLILedgerMeasurementSource.all + UsageLedgerLegacyLane.allCases.map(\.measurementSource)

private func s127DayFact(
    installation: String,
    source: String,
    harness: UsageHarness,
    event: String,
    day: String,
    tokens: Int64,
    session: String,
    money: Int64 = 0,
    quality: MeasurementQuality = .exactSourceRecorded,
    billing: BillingClass = .subscriptionIncluded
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
        billingClass: billing,
        quality: quality,
        periodGrain: .day,
        dayKey: day,
        counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens, apiCallCount: 1),
        money: money > 0 ? [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: try! MicroUSD(money))] : [],
        sourceAtMs: Int64(start.timeIntervalSince1970 * 1000),
        observedAtMs: Int64(start.timeIntervalSince1970 * 1000) + 1000
    )
}

private func s127WeekArchive(week: String, sessionID: String, tokens: Int, cost: Double) -> Data {
    let monday = AccountingCalendar.mondayStart(forWeekKey: week)!
    let start = monday.addingTimeInterval(3600)
    let object: [String: Any] = [
        "weekId": week, "weekStart": monday.timeIntervalSinceReferenceDate,
        "totalTokens": tokens, "totalCost": cost, "totalActiveTime": 60.0,
        "totalCacheRead": 0, "totalCacheCreation": 0,
        "sessionSummaries": [[
            "id": sessionID, "displayName": "demo-project",
            "startedAt": start.timeIntervalSinceReferenceDate,
            "finishedAt": start.addingTimeInterval(600).timeIntervalSinceReferenceDate,
            "tokens": tokens, "cost": cost, "activeTime": 60.0, "cacheCreation": 0, "cacheRead": 0,
            "inputTokens": 10, "hookBlocks": 0, "compactions": 0, "toolCounts": ["Bash": 1], "turnCount": 1,
        ]],
    ]
    return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

/// A dropped folder like the one the owner copies from the other Mac.
private func s127MakeRemoteFolder(_ folder: URL, machineName: String? = "Travel Mac", pinnedInstallation: String = s127RemoteInstallation,
                                  pinnedMachine: String = s127RemoteMachine) {
    let fm = FileManager.default
    try! fm.createDirectory(at: folder.appendingPathComponent("weekly-reports"), withIntermediateDirectories: true)
    try! fm.createDirectory(at: folder.appendingPathComponent("codex-weekly-reports"), withIntermediateDirectories: true)
    try! fm.createDirectory(at: folder.appendingPathComponent("hermes-weekly-reports"), withIntermediateDirectories: true)
    if let machineName {
        try! JSONSerialization.data(withJSONObject: ["machineName": machineName, "schemaVersion": 1, "sessions": []])
            .write(to: folder.appendingPathComponent("state.json"))
    }
    // Claude Code: W28 archived (no transcript days); W32 archived AND days.
    try! s127WeekArchive(week: "2026-W28", sessionID: "remote-claude-w28", tokens: 1_000, cost: 1.0)
        .write(to: folder.appendingPathComponent("weekly-reports/2026-W28.json"))
    try! s127WeekArchive(week: "2026-W32", sessionID: "remote-claude-w32", tokens: 5_000, cost: 5.0)
        .write(to: folder.appendingPathComponent("weekly-reports/2026-W32.json"))
    try! s127WeekArchive(week: "2026-W28", sessionID: "remote-codex-w28", tokens: 700, cost: 0.7)
        .write(to: folder.appendingPathComponent("codex-weekly-reports/2026-W28.json"))
    // A Hermes weekly archive is never imported.
    try! s127WeekArchive(week: "2026-W28", sessionID: "remote-hermes-w28", tokens: 9_999, cost: 9.0)
        .write(to: folder.appendingPathComponent("hermes-weekly-reports/2026-W28.json"))
    // A rate-limit snapshot and other files are ignored.
    try! Data("{}".utf8).write(to: folder.appendingPathComponent("rate-limits-demo.json"))

    let ledger = try! UsageLedgerStore(path: folder.appendingPathComponent("usage-ledger.db").path)
    defer { ledger.close() }
    _ = try! ledger.adoptLocalInstallation(
        proposedInstallationID: pinnedInstallation, machineID: pinnedMachine, createdAtMs: 1
    )
    let facts = [
        s127DayFact(installation: pinnedInstallation, source: CLILedgerMeasurementSource.claudeCode, harness: .claudeCode,
                    event: "cli-day-v1-a", day: "2026-08-04", tokens: 2_000, session: "remote-claude-1", money: 3_000_000),
        s127DayFact(installation: pinnedInstallation, source: CLILedgerMeasurementSource.codexCLI, harness: .codexCLI,
                    event: "cli-day-v1-b", day: "2026-08-05", tokens: 300, session: "remote-codex-1"),
        s127DayFact(installation: pinnedInstallation, source: OpenCodeLedgerMeasurementSource.messageUsage, harness: .opencode,
                    event: "ocmsg-remote-1", day: "2026-08-06", tokens: 40, session: "remote-opencode-1",
                    quality: .lowerBound, billing: .meteredAPI),
        // A session this Mac's own ledger already holds: never counted twice.
        s127DayFact(installation: pinnedInstallation, source: CLILedgerMeasurementSource.claudeCode, harness: .claudeCode,
                    event: "cli-day-v1-shared", day: "2026-08-07", tokens: 777, session: "shared-session"),
        // Something that Mac imported itself: never re-imported (no echo).
        s127DayFact(installation: pinnedInstallation, source: CLILedgerMeasurementSource.claudeCode, harness: .claudeCode,
                    event: UsageLedgerMachineImport.eventIDPrefix + "echo", day: "2026-08-08", tokens: 55_555,
                    session: "echoed-session"),
    ]
    _ = try! ledger.apply(facts: facts, cursors: [])
    // A legacy week of a lane whose archive file is NOT in the folder: the
    // ledger's own copy stands in for it.
    let monday = AccountingCalendar.mondayStart(forWeekKey: "2026-W20")!
    _ = try! ledger.apply(facts: [UsageLedgerFact(
        installationID: pinnedInstallation,
        measurementSource: UsageLedgerLegacyLane.codex.measurementSource,
        sourceEventID: "legacy-v1:ns:w20", sourceRevision: 0, harness: .codexCLI,
        provider: "openai", model: "unspecified", billingClass: .subscriptionIncluded, quality: .reconstructed,
        periodGrain: .week, weekKey: "2026-W20",
        counts: UsageLedgerCounts(totalTokens: 123),
        sourceAtMs: Int64(monday.timeIntervalSince1970 * 1000), observedAtMs: 5
    )], cursors: [])
}

private func s127LocalStore(_ root: URL) -> UsageLedgerStore {
    let store = try! UsageLedgerStore(path: root.appendingPathComponent("usage-ledger.db").path)
    _ = try! store.adoptLocalInstallation(
        proposedInstallationID: s127LocalInstallation, machineID: s127LocalMachine, createdAtMs: 1
    )
    _ = try! store.apply(facts: [
        s127DayFact(installation: s127LocalInstallation, source: CLILedgerMeasurementSource.claudeCode, harness: .claudeCode,
                    event: "cli-day-v1-local", day: "2026-08-07", tokens: 10_000, session: "shared-session"),
    ], cursors: [])
    return store
}

private func s127FolderDigest(_ folder: URL) -> String {
    let fm = FileManager.default
    var lines: [String] = []
    let enumerator = fm.enumerator(at: folder, includingPropertiesForKeys: nil)
    while let url = enumerator?.nextObject() as? URL {
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
        let data = (try? Data(contentsOf: url)) ?? Data()
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        lines.append("\(url.path.dropFirst(folder.path.count)):\(digest)")
    }
    return lines.sorted().joined(separator: "\n")
}

private func s127Tokens(_ store: UsageLedgerStore, installation: String? = nil, grain: UsageLedgerPeriodGrain,
                        from: String, to: String, sources: [String] = s127ImportSources) -> Int64 {
    let filter = UsageLedgerFilter(grain: grain, periodFrom: from, periodTo: to, measurementSources: sources,
                                   installationID: installation)
    return (try? store.query(filter, grouping: [], limit: 1))?.aggregates.first?.counters.totalTokens ?? 0
}

private func s127Dump(_ store: UsageLedgerStore, installation: String) -> [String] {
    var rows: [String] = []
    for grain in [UsageLedgerPeriodGrain.day, .week] {
        let from = grain == .day ? "2026-01-01" : "2026-W01"
        let to = grain == .day ? "2026-12-31" : "2026-W52"
        // The query's range caps are per grain; walk in bounded windows.
        var windows: [(String, String)] = []
        if grain == .day {
            windows = [("2026-01-01", "2026-06-30"), ("2026-07-01", "2026-12-31")]
        } else {
            windows = [(from, to)]
        }
        for (start, end) in windows {
            let filter = UsageLedgerFilter(grain: grain, periodFrom: start, periodTo: end,
                                           measurementSources: s127ImportSources, installationID: installation)
            let result = try! store.query(filter, grouping: [.harness, .quality], limit: 100)
            for aggregate in result.aggregates {
                rows.append("\(grain.rawValue)/\(start)/\(aggregate.groupKey.map { $0 ?? "-" })/\(aggregate.counters.totalTokens ?? -1)/\(aggregate.factCount)")
            }
        }
    }
    return rows.sorted()
}

// MARK: - Tests

private func testS127MachineImportCopiesTheOtherLedgerAndReDerivesItsArchives() {
    let root = s127ImportTempDir("basic")
    let local = root.appendingPathComponent("local")
    try! FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    let importRoot = local.appendingPathComponent(UsageLedgerMachineImport.importDirectoryName)
    let folder = importRoot.appendingPathComponent("travel")
    s127MakeRemoteFolder(folder)
    let before = s127FolderDigest(folder)

    let store = s127LocalStore(local)
    defer { store.close() }
    let localBefore = s127Dump(store, installation: s127LocalInstallation)

    let outcomes = UsageLedgerMachineImport.importDroppedFolders(
        importRoot: importRoot, store: store, localArchiveRoot: local, localMachineID: s127LocalMachine, nowMs: 1_000
    )
    s127ImportExpect(outcomes.count == 1, "one dropped folder, one outcome (\(outcomes))")
    guard case .imported(let sequence, let factCount)? = outcomes.first?.result else {
        s127ImportExpect(false, "the folder imports (\(outcomes))")
        return
    }
    s127ImportExpect(sequence == 1, "a first import is sequence 1")
    s127ImportExpect(outcomes[0].label == "Travel Mac", "the machine is named from its state.json machineName")
    s127ImportExpect(outcomes[0].installationID == s127RemoteInstallation,
                     "the facts land under that Mac's own pinned installation")
    let summary = outcomes[0].summary!
    s127ImportExpect(summary.copiedDayFacts == [
        CLILedgerMeasurementSource.claudeCode: 1, CLILedgerMeasurementSource.codexCLI: 1,
        OpenCodeLedgerMeasurementSource.messageUsage: 1,
    ], "day facts copied per lane (\(summary.copiedDayFacts))")
    s127ImportExpect(summary.skippedFacts["session_known_to_this_mac"] == 1,
                     "a session this Mac already holds is not copied")
    s127ImportExpect(summary.skippedFacts["imported_by_that_mac"] == 1,
                     "what that Mac imported itself is never re-imported")
    s127ImportExpect(summary.archiveFilesPlanned == 3, "Claude + Codex archives only; Hermes is not read (\(summary))")
    s127ImportExpect(factCount == 3 + 2 + 1 + 1, "3 day facts + 2 Claude weeks + 1 Codex week + 1 archive-less week (\(factCount))")

    // Every imported fact is in the import namespace of the other installation.
    let remote = s127Dump(store, installation: s127RemoteInstallation)
    s127ImportExpect(!remote.contains { $0.contains("hermes") }, "no Hermes weekly archive becomes a fact")
    s127ImportExpect(remote.contains { $0.contains("claudeCode") && $0.contains("reconstructed") && $0.hasPrefix("day/") },
                     "copied exact day facts are relabelled reconstructed (\(remote))")
    s127ImportExpect(remote.contains { $0.contains("opencode") && $0.contains("lowerBound") },
                     "a weaker label is kept")
    s127ImportExpect(remote.contains { $0.hasPrefix("week/") && $0.contains("claudeCode") && $0.contains("estimated") },
                     "Claude weekly totals are re-derived, corrected and estimated")
    s127ImportExpect(remote.contains { $0.hasPrefix("week/") && $0.contains("codexCLI") && $0.contains("reconstructed") },
                     "Codex weekly totals are reconstructed")
    // Corrected W28 Claude archive: far below the archived 1 000 tokens.
    let w28 = s127Tokens(store, installation: s127RemoteInstallation, grain: .week, from: "2026-W28", to: "2026-W28",
                         sources: [UsageLedgerLegacyLane.claude.measurementSource])
    s127ImportExpect(w28 > 0 && w28 < 1_000, "the Claude archive is corrected for the per-line overcount (\(w28))")
    s127ImportExpect(s127Tokens(store, installation: s127RemoteInstallation, grain: .week, from: "2026-W20", to: "2026-W20") == 123,
                     "an archive-less legacy week keeps the ledger's own copy")

    // This Mac's facts are untouched, and the local lanes never see imports.
    s127ImportExpect(s127Dump(store, installation: s127LocalInstallation) == localBefore, "this Mac's own facts are untouched")
    let openCodeLive = try! store.dayFacts(measurementSources: OpenCodeLedgerMeasurementSource.all, eventIDPrefix: "ocmsg-")
    s127ImportExpect(openCodeLive.allSatisfy { $0.installationID != s127RemoteInstallation },
                     "the OpenCode rebuild's range scan cannot select an imported fact")
    s127ImportExpect(s127FolderDigest(folder) == before, "the dropped folder is never modified")

    // A second launch is a no-op: same receipt, same facts.
    let again = UsageLedgerMachineImport.importDroppedFolders(
        importRoot: importRoot, store: store, localArchiveRoot: local, localMachineID: s127LocalMachine, nowMs: 2_000
    )
    s127ImportExpect(again.first?.result == .unchanged, "an unchanged folder is a no-op (\(again))")
    s127ImportExpect(s127Dump(store, installation: s127RemoteInstallation) == remote, "and writes nothing")
    let receipts = try! store.importReceipts(
        sourceKind: UsageLedgerMachineImport.receiptSourceKind,
        sourceIdentity: "\(UsageLedgerMachineImport.receiptSourceKind):\(s127RemoteInstallation)"
    )
    s127ImportExpect(receipts.count == 1, "no second receipt for an unchanged folder")

    // An updated drop SUPERSEDES: a week file removed from the folder is gone.
    try! FileManager.default.removeItem(at: folder.appendingPathComponent("weekly-reports/2026-W28.json"))
    try! s127WeekArchive(week: "2026-W29", sessionID: "remote-claude-w29", tokens: 2_000, cost: 2.0)
        .write(to: folder.appendingPathComponent("weekly-reports/2026-W29.json"))
    let updated = UsageLedgerMachineImport.importDroppedFolders(
        importRoot: importRoot, store: store, localArchiveRoot: local, localMachineID: s127LocalMachine, nowMs: 3_000
    )
    guard case .imported(let second, let secondCount)? = updated.first?.result else {
        s127ImportExpect(false, "an updated folder re-imports (\(updated))")
        return
    }
    s127ImportExpect(second == 2 && secondCount == factCount, "sequence 2, same number of facts (\(secondCount))")
    s127ImportExpect(s127Tokens(store, installation: s127RemoteInstallation, grain: .week, from: "2026-W28", to: "2026-W28",
                                sources: [UsageLedgerLegacyLane.claude.measurementSource]) == 0,
                     "the removed week's facts are replaced, never kept as a union")
    s127ImportExpect(s127Tokens(store, installation: s127RemoteInstallation, grain: .week, from: "2026-W29", to: "2026-W29") > 0,
                     "the new week is in")
    let history = try! store.importReceipts(
        sourceKind: UsageLedgerMachineImport.receiptSourceKind,
        sourceIdentity: "\(UsageLedgerMachineImport.receiptSourceKind):\(s127RemoteInstallation)"
    )
    s127ImportExpect(history.count == 2 && history.last?.result == .superseded && history.first?.supersedesDigest != nil,
                     "the previous receipt is superseded, the new one names it")
}

private func testS127MachineImportRefusesThisMacsOwnDataAndNamesAnUnlabelledFolder() {
    let root = s127ImportTempDir("own")
    let local = root.appendingPathComponent("local")
    try! FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    let importRoot = local.appendingPathComponent(UsageLedgerMachineImport.importDirectoryName)
    // This Mac's own folder, copied back in (same pinned installation).
    s127MakeRemoteFolder(importRoot.appendingPathComponent("mine"), pinnedInstallation: s127LocalInstallation,
                         pinnedMachine: s127LocalMachine)
    // A folder with archives only, no ledger, no state.json, left named
    // "visualizer" as copied: named "Laptop", installation derived from it.
    let bare = importRoot.appendingPathComponent("visualizer")
    try! FileManager.default.createDirectory(at: bare.appendingPathComponent("weekly-reports"), withIntermediateDirectories: true)
    try! s127WeekArchive(week: "2026-W30", sessionID: "bare-w30", tokens: 800, cost: 0.8)
        .write(to: bare.appendingPathComponent("weekly-reports/2026-W30.json"))
    // A week this Mac archived too (a shared session) is this Mac's own week.
    try! s127WeekArchive(week: "2026-W31", sessionID: "local-w31", tokens: 900, cost: 0.9)
        .write(to: bare.appendingPathComponent("weekly-reports/2026-W31.json"))
    try! FileManager.default.createDirectory(at: local.appendingPathComponent("weekly-reports"), withIntermediateDirectories: true)
    try! s127WeekArchive(week: "2026-W31", sessionID: "local-w31", tokens: 900, cost: 0.9)
        .write(to: local.appendingPathComponent("weekly-reports/2026-W31.json"))

    let store = s127LocalStore(local)
    defer { store.close() }
    let outcomes = UsageLedgerMachineImport.importDroppedFolders(
        importRoot: importRoot, store: store, localArchiveRoot: local, localMachineID: s127LocalMachine, nowMs: 1_000
    )
    let byFolder = Dictionary(uniqueKeysWithValues: outcomes.map { ($0.folderName, $0) })
    s127ImportExpect(byFolder["mine"]?.result == .skipped("own_data"), "this Mac's own data is refused (\(outcomes))")
    guard let imported = byFolder["visualizer"], case .imported = imported.result else {
        s127ImportExpect(false, "an archive-only folder still imports (\(outcomes))")
        return
    }
    s127ImportExpect(imported.label == UsageLedgerMachineImport.defaultLabel, "an unnamed folder is the Laptop")
    s127ImportExpect(imported.installationID?.hasPrefix("visualizer-import-") == true,
                     "its installation is derived from its name, never this Mac's")
    s127ImportExpect(imported.summary?.archiveFilesSkipped == ["weekly-reports/2026-W31.json:shares_sessions_with_this_mac"],
                     "a week this Mac archived too is not imported (\(imported.summary!))")
    s127ImportExpect(s127Tokens(store, grain: .week, from: "2026-W31", to: "2026-W31") == 0, "so nothing lands for it")

    // A plan can never be committed onto this Mac's own installation.
    let hostile = UsageLedgerMachineImport.Plan(
        installationID: s127LocalInstallation, machineID: s127LocalMachine, label: "Laptop", contentDigest: "x",
        facts: [], summary: .init()
    )
    var refused = false
    do { _ = try store.importMachinePlan(hostile, importedAtMs: 1) } catch { refused = true }
    s127ImportExpect(refused, "an import plan for this Mac's installation is refused")
}

private func testS127ImportedMachineIsNamedInReportsAndTheHistoryChart() {
    let root = s127ImportTempDir("names")
    let local = root.appendingPathComponent("local")
    try! FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    let importRoot = local.appendingPathComponent(UsageLedgerMachineImport.importDirectoryName)
    s127MakeRemoteFolder(importRoot.appendingPathComponent("travel"))
    let ledgerPath = local.appendingPathComponent("usage-ledger.db").path
    do {
        let store = s127LocalStore(local)
        defer { store.close() }
        _ = UsageLedgerMachineImport.importDroppedFolders(
            importRoot: importRoot, store: store, localArchiveRoot: local, localMachineID: s127LocalMachine, nowMs: 1_000
        )
    }
    let names = UsageLedgerMachineImport.importedMachineNames(ledgerPath: ledgerPath)
    s127ImportExpect(names == [s127RemoteMachine: "Travel Mac"], "the imported machine's name is kept (\(names))")
    let labels = UsageReportDashboard.machineLabels(
        keys: [s127LocalMachine, s127RemoteMachine, "mac-unknown"], localMachineID: s127LocalMachine,
        localName: nil, importedNames: names
    )
    s127ImportExpect(labels == [s127LocalMachine: "This Mac", s127RemoteMachine: "Travel Mac", "mac-unknown": "Other machine"],
                     "reports name the imported machine, never 'Other machine' (\(labels))")

    // The August report: both machines, totals include both, and the note.
    let source = UsageReportLedgerSource(ledgerPath: ledgerPath, measurementSources: s127ImportSources)
    let model = try! source.readModel(
        scope: .local(installation: "test"), period: try! UsageReportPeriod(grain: .month, key: "2026-08"), now: Date()
    )
    let machineRows = model.sections.filter { $0.dimension == .machine }.flatMap(\.rows)
    let byMachine = machineRows.reduce(into: [String: Int]()) { $0[$1.key ?? "-", default: 0] += $1.totals.totalTokens }
    // Local: 10 000 (the shared session is counted once, here). Remote: its
    // August days (2 000 + 300 + 40); W32 has days, so its weekly total is
    // not added on top.
    s127ImportExpect(byMachine[s127LocalMachine] == 10_000, "this Mac's August (\(byMachine))")
    s127ImportExpect(byMachine[s127RemoteMachine] == 2_340,
                     "the other Mac's August comes from its days, never days + weekly total (\(byMachine))")
    let notes = UsageReportsPresentation.coverageNotes(for: model, importedMachineNames: names)
    s127ImportExpect(notes.filter { $0.hasPrefix("Travel Mac:") }.count == 1,
                     "one note names the imported machine (\(notes))")
    let july = try! source.readModel(
        scope: .local(installation: "test"), period: try! UsageReportPeriod(grain: .month, key: "2026-07"), now: Date()
    )
    s127ImportExpect(UsageReportsPresentation.importedMachineNotes(for: july, importedMachineNames: names)
                        .contains { $0.hasPrefix("Travel Mac: imported from its weekly summaries, approximate") },
                     "a month taken from its weekly summaries says approximate")

    // The web history chart: the imported machine is a named series.
    let store = try! UsageLedgerStore.openReadOnly(path: ledgerPath)
    defer { store.close() }
    let (document, _) = try! UsageHistoryDocument.build(
        store: store, measurementSources: s127ImportSources, localMachineID: s127LocalMachine,
        machineNames: names, now: AccountingCalendar.date(fromDayKey: "2026-09-01")!
    )
    let machine = ((document["dimensions"] as? [String: Any])?["machine"] as? [String: Any])?["series"] as? [[String: Any]]
    let seriesLabels = Set((machine ?? []).compactMap { $0["label"] as? String })
    s127ImportExpect(seriesLabels == ["This Mac", "Travel Mac"], "the history chart names both machines (\(seriesLabels))")
}

private func testS127MachineImportIsWiredDocumentedAndLocalOnly() {
    let service = s127ImportSource("visualizer/visualizer/ClaudeVisualizer/Services/CLILedgerIngestionService.swift")
    s127ImportExpect(service.contains("UsageLedgerMachineImport.importDroppedFolders"),
                     "the CLI lane runs the import after its first round")
    s127ImportExpect(service.contains("machineImportsDone = true"), "once per launch")
    let publisher = s127ImportSource("visualizer/visualizer/ClaudeVisualizer/Services/UsageHistoryPublisher.swift")
    s127ImportExpect(publisher.contains("UsageHistoryPublication("), "the history chart names imported machines")
    let coordinator = s127ImportSource("visualizer/visualizer/ClaudeVisualizer/Services/UsageReportCoordinator.swift")
    // #138 (PR #219 round 2): the stored labels travel with their connection markers.
    s127ImportExpect(coordinator.contains("imported: importedMachines"), "the reports name imported machines")
    let core = s127ImportSource("Sources/ClaudeVisualizerCore/UsageLedgerMachineImport.swift")
    s127ImportExpect(!core.contains("removeItem(at: folder") && !core.contains("write(to: folder"),
                     "the importer never writes into or removes the dropped folder")
    let doc = s127ImportSource("docs/USAGE-LEDGER.md")
    s127ImportExpect(doc.contains("Importing another Mac's data") && doc.contains("import/<name>/"),
                     "the ledger doc describes the import")
    let guide = s127ImportSource("USER_GUIDE.md")
    s127ImportExpect(guide.contains("Application Support/visualizer/import/"), "the user guide says where to drop the folder")
}

/// v2 of the Claude archive correction: the $15 level names the newest Opus
/// the registry had not listed yet, and $3 is Sonnet only where neither a
/// mis-priced Fable 5 nor Haiku 4.5 could have produced it.
private func testS127CorrectionV2MapsTheUnlistedOpusAndTheSonnetFallbackTraps() {
    let c = UsageLedgerLegacyCorrection.claudeArchiveOvercountV2
    s127ImportExpect(c.version == "claude-archive-overcount-v2", "the correction version moved to v2")
    func model(level: Double, readShare: Double = 0.1, week: String) -> String? {
        // One session: 1 000 input, 100 000 cache write, 1 000 000 cache read, 20 000 output.
        let weight = 1_000 + 1.25 * 100_000 + readShare * 1_000_000 + 5 * 20_000
        return UsageLedgerLegacyCorrection.impliedModel(
            input: 1_000, cacheWrite: 100_000, cacheRead: 1_000_000, output: 20_000,
            costMicro: Int64((level * weight).rounded()), weekKey: week
        )
    }
    s127ImportExpect(model(level: 15, readShare: 0.125, week: "2026-W13") == "claude-opus-4-6",
                     "legacy-shape $15 before 2026-04-12 is Opus 4.6")
    s127ImportExpect(model(level: 15, readShare: 0.125, week: "2026-W17") == "claude-opus-4-7",
                     "legacy-shape $15 before 2026-05-02 with Opus 4.7 in use is Opus 4.7")
    s127ImportExpect(model(level: 15, week: "2026-W22") == "claude-opus-4-8",
                     "$15 in the week Opus 4.8 appeared, before its 2026-06-10 listing, is Opus 4.8")
    s127ImportExpect(model(level: 15, week: "2026-W24") == "claude-opus-4-8",
                     "the week of the 2026-06-10 fix still is")
    s127ImportExpect(model(level: 15, week: "2026-W26") == "claude-opus-4-1",
                     "with every Opus in use listed, $15 is Opus 4/4.1's own rate")
    s127ImportExpect(model(level: 15, week: "2026-W30") == "claude-opus-5",
                     "from Opus 5's first sighting (2026-07-26) $15 is Opus 5")
    s127ImportExpect(model(level: 15, week: "2026-W20") == "claude-opus-4-1",
                     "between the Opus 4.7 listing and Opus 4.8's appearance nothing Opus was unlisted")
    s127ImportExpect(model(level: 3, week: "2026-W14") == nil, "$3 before Haiku 4.5 was listed is ambiguous")
    s127ImportExpect(model(level: 3, week: "2026-W17") == "claude-sonnet-4-6", "$3 in spring is Sonnet 4.6")
    s127ImportExpect(model(level: 3, week: "2026-W24") == nil, "$3 in Fable 5's first week is ambiguous")
    s127ImportExpect(model(level: 3, week: "2026-W26") == "claude-sonnet-4-6", "$3 after the Fable fix is Sonnet 4.6")

    // Re-pricing follows: a $15 W22 session costs Opus 4.8's $5 today, not $15.
    let corrected = c.correct(input: 1_000, cacheWrite: 100_000, cacheRead: 1_000_000, total: 1_121_000,
                              costMicro: Int64((15 * (1_000 + 125_000 + 100_000 + 100_000.0)).rounded()),
                              weekKey: "2026-W22")
    s127ImportExpect(corrected.method == .repriced(model: "claude-opus-4-8"), "W22 $15 re-prices as Opus 4.8")
    let asOpus41 = c.correct(input: 1_000, cacheWrite: 100_000, cacheRead: 1_000_000, total: 1_121_000,
                             costMicro: Int64((15 * (1_000 + 125_000 + 100_000 + 100_000.0)).rounded()),
                             weekKey: "2026-W26")
    // The oldest archives record no input split: the level is read with input
    // 0 and the unsplit rest priced as output.
    let unsplit = c.correct(input: nil, cacheWrite: 100_000, cacheRead: 1_000_000, total: 1_120_000,
                            costMicro: Int64((15 * (125_000 + 125_000 + 100_000.0)).rounded()), weekKey: "2026-W13")
    s127ImportExpect(unsplit.method == .repriced(model: "claude-opus-4-6"),
                     "an archive with no input split still re-prices its legacy $15 as Opus 4.6 (\(unsplit.method))")
    s127ImportExpect(corrected.costMicro * 3 == asOpus41.costMicro
                        || abs(corrected.costMicro * 3 - asOpus41.costMicro) <= 3,
                     "at a third of the Opus 4/4.1 price (\(corrected.costMicro) vs \(asOpus41.costMicro))")
}

/// An old archive whose session parts exceed its weekly cache totals stays one
/// unsplit week fact, but its cost follows its own sessions' re-pricing.
private func testS127UnsplitOldWeekCostFollowsItsSessionsRepricing() {
    let week = "2026-W13"
    let monday = AccountingCalendar.mondayStart(forWeekKey: week)!
    let start = monday.addingTimeInterval(3600)
    // One legacy-shape $15 session with no input split (the oldest archives).
    let sessionCost = 15 * (1.25 * 100_000 + 0.125 * 1_000_000 + 5 * 20_000) / 1e6
    let object: [String: Any] = [
        "weekId": week, "weekStart": monday.timeIntervalSinceReferenceDate,
        "totalTokens": 2_000_000, "totalCost": sessionCost * 2, "totalActiveTime": 60.0,
        // Smaller than the session's own cache counts: parts exceed the whole.
        "totalCacheRead": 10, "totalCacheCreation": 10,
        "sessionSummaries": [[
            "id": "old-session", "displayName": "demo-project",
            "startedAt": start.timeIntervalSinceReferenceDate,
            "finishedAt": start.addingTimeInterval(600).timeIntervalSinceReferenceDate,
            "tokens": 1_120_000, "cost": sessionCost, "activeTime": 60.0,
            "cacheCreation": 100_000, "cacheRead": 1_000_000,
            "hookBlocks": 0, "compactions": 0, "toolCounts": ["Bash": 1], "turnCount": 1,
        ]],
    ]
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    let plan = try! UsageLedgerLegacyImport.plan(
        data: data,
        identity: UsageLedgerLegacySourceIdentity(shape: .weeklySnapshot, lane: .claude, sourceName: "\(week).json"),
        installationID: "test-installation", importedAtMs: 1,
        options: CLILedgerLegacyWeeks.options(for: .claudeCode)
    )
    s127ImportExpect(plan.facts.count == 1 && plan.facts[0].profileID == nil, "the week stays one unsplit fact")
    let c = UsageLedgerLegacyCorrection.claudeArchiveOvercountV2
    let session = c.correct(input: nil, cacheWrite: 100_000, cacheRead: 1_000_000, total: 1_120_000,
                            costMicro: Int64((sessionCost * 1e6).rounded()), weekKey: week)
    let expected = Int64((sessionCost * 2 * 1e6 * Double(session.costMicro) / (sessionCost * 1e6)).rounded())
    let actual = plan.facts[0].money.first?.amount.value ?? 0
    s127ImportExpect(abs(actual - expected) <= 2,
                     "the unsplit week's cost follows its sessions' Opus 4.6 re-pricing (\(actual) vs \(expected))")
    let generic = Int64((sessionCost * 2 * 1e6 / c.cost).rounded())
    s127ImportExpect(actual < generic, "which is below the generic measured cost ratio (\(actual) vs \(generic))")
}

func runS127LaptopImportTests() {
    testS127UnsplitOldWeekCostFollowsItsSessionsRepricing()
    testS127CorrectionV2MapsTheUnlistedOpusAndTheSonnetFallbackTraps()
    testS127MachineImportCopiesTheOtherLedgerAndReDerivesItsArchives()
    testS127MachineImportRefusesThisMacsOwnDataAndNamesAnUnlabelledFolder()
    testS127ImportedMachineIsNamedInReportsAndTheHistoryChart()
    testS127MachineImportIsWiredDocumentedAndLocalOnly()
}
