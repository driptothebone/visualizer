import ClaudeVisualizerCore
import Foundation

// s129 — found by the laptop-history import: the web usage chart dropped a
// Mac's weekly total for a week in which the OTHER Mac had day facts for the
// same tool, because coverage was keyed by (week, tool) alone. The desktop
// reports compose per machine and were right; the chart now does the same.

private func s129HistoryExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

func runS129UsageHistoryMachineTests() {
    let t = Date(timeIntervalSince1970: 1_790_000_000)
    var gate = UsageHistoryRefreshGate(interval: 600)
    s129HistoryExpect(gate.request(now: t, force: true) == .publish, "startup publishes")
    s129HistoryExpect(gate.request(now: t.addingTimeInterval(1)) == .inFlight, "peer import during startup is queued")
    s129HistoryExpect(gate.complete(), "completion retains the in-flight import's pending refresh")
    s129HistoryExpect(gate.request(now: t.addingTimeInterval(2)) == .wait(598), "cooldown returns a trailing wakeup, not a lost event")
    s129HistoryExpect(gate.request(now: t.addingTimeInterval(600)) == .publish, "one trailing wakeup rebuilds imported history without another ingestion")
    s129HistoryExpect(!gate.complete(), "the trailing build consumes pending work")

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("visualizer-s129-history-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("usage-ledger.db").path
    let noon = { (day: String) in Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 43_200_000 }

    func dayFact(_ event: String, day: String, installation: String, tokens: Int64) -> UsageLedgerFact {
        UsageLedgerFact(
            installationID: installation, measurementSource: "s129-claude-probe", sourceEventID: event, sourceRevision: 1,
            harness: .claudeCode, provider: "anthropic", model: "claude-opus-5-5", billingClass: .subscriptionIncluded,
            quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
            counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens / 2, outputTokens: tokens - tokens / 2),
            money: [], sourceAtMs: noon(day), observedAtMs: noon(day)
        )
    }
    func weekFact(_ event: String, week: String, installation: String, tokens: Int64) -> UsageLedgerFact {
        let ms = noon(AccountingCalendar.dayKey(for: AccountingCalendar.mondayStart(forWeekKey: week)!))
        return UsageLedgerFact(
            installationID: installation, measurementSource: "legacy-claude-weekly", sourceEventID: event,
            sourceRevision: 1, harness: .claudeCode, provider: "claude", model: "claude-opus-5",
            billingClass: .subscriptionIncluded, quality: .reconstructed, periodGrain: .week, weekKey: week,
            counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens / 2, outputTokens: tokens - tokens / 2),
            money: [], sourceAtMs: ms, observedAtMs: ms
        )
    }

    let store: UsageLedgerStore
    do {
        let writer = try UsageLedgerStore(path: path)
        try writer.registerInstallation(installationID: "inst-desk", machineID: "mac-s129desk", createdAtMs: 1_770_000_000_000)
        try writer.registerInstallation(installationID: "inst-laptop", machineID: "mac-s129laptop", createdAtMs: 1_770_000_000_000)
        _ = try writer.apply(facts: [
            // W33: one Mac has day facts AND a stale weekly total (must drop);
            // the other only has its weekly total (must stay).
            dayFact("m1", day: "2026-08-11", installation: "inst-desk", tokens: 1_000),
            weekFact("mw33", week: "2026-W33", installation: "inst-desk", tokens: 50_000),
            weekFact("lw33", week: "2026-W33", installation: "inst-laptop", tokens: 70_000),
        ], cursor: nil)
        for (event, installation, profile, tokens) in [
            ("h1", "inst-desk", "Alpha", Int64(100)),
            ("h2", "inst-laptop", "Alpha", Int64(200)),
            ("h3", "inst-laptop", "Beta", Int64(400))] {
            _ = try writer.apply(facts: [UsageLedgerFact(
                installationID: installation, measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
                sourceEventID: event, sourceRevision: 1, harness: .hermes, profileID: profile,
                provider: "openai", model: "gpt-5", billingClass: .meteredAPI, quality: .exactSourceRecorded,
                periodGrain: .day, dayKey: "2026-08-18", counts: .init(totalTokens: tokens),
                money: [.init(kind: .estimatedAPI, amount: try MicroUSD(tokens))],
                sourceAtMs: noon("2026-08-18"), observedAtMs: noon("2026-08-18"))], cursor: nil)
        }
        writer.close()
        store = try UsageLedgerStore.openReadOnly(path: path)
    } catch {
        s129HistoryExpect(false, "the s129 ledger seeds: \(error)")
        return
    }
    defer { store.close() }

    guard let built = try? UsageHistoryDocument.build(
        store: store, measurementSources: ["s129-claude-probe", "legacy-claude-weekly", HermesLedgerMeasurementSource.sessionModelUsage],
        localMachineID: "mac-s129desk", now: Date(timeIntervalSince1970: 1_790_244_000)) else {
        s129HistoryExpect(false, "the history document builds"); return
    }
    if let probe = ProcessInfo.processInfo.environment["VISUALIZER_HISTORY_PROBE"] {
        do {
            let real = try UsageLedgerStore.openReadOnly(path: probe)
            defer { real.close() }
            let sources = HermesLedgerMeasurementSource.all + OpenCodeLedgerMeasurementSource.all
                + CLILedgerMeasurementSource.all + MachineHistoryMeasurementSource.all
                + UsageLedgerLegacyLane.allCases.map(\.measurementSource)
            let names = try UsageLedgerMachineImport.importedMachineNames(store: real)
            let realBuilt = try UsageHistoryDocument.build(store: real, measurementSources: sources,
                localMachineID: nil, machineNames: names, now: Date())
            let analytics = try DesktopUsageAnalytics(data: realBuilt.json)
            print("HISTORY_PROBE bytes=\(realBuilt.json.count) machines=\(analytics.machineOptions)")
            for option in analytics.machineOptions {
                print("HISTORY_PROBE \(option.label) tokens=\(analytics.present(.init(range: .all, metric: .tokens, machine: option.key), now: Date()).rangeTotal)")
            }
        } catch { print("HISTORY_PROBE error=\(error)") }
    }
    let analytics = try! DesktopUsageAnalytics(data: built.json)
    let now = Date(timeIntervalSince1970: 1_790_244_000)
    let alpha = analytics.filterOptions("profile").first { $0.label == "Alpha" }!.key!
    let beta = analytics.filterOptions("profile").first { $0.label == "Beta" }!.key!
    // #170: a chosen Tool/Profile is read when chosen, from the same ledger.
    func chosen(_ selection: DesktopUsageAnalytics.Selection) -> DesktopUsageAnalytics {
        try! analytics.resolving(selection) { choice in
            try UsageHistoryDocument.buildFiltered(
                store: store, measurementSources: ["s129-claude-probe", "legacy-claude-weekly", HermesLedgerMeasurementSource.sessionModelUsage],
                localMachineID: "mac-s129desk", now: now, tool: choice.tool, profile: choice.profile, project: choice.project)!.json
        }
    }
    func tokens(tool: String? = nil, profile: String? = nil, machine: String? = nil) -> Double {
        let selection = DesktopUsageAnalytics.Selection(range: .all, metric: .tokens, machine: machine, tool: tool, profile: profile)
        return chosen(selection).present(selection, now: now).rangeTotal
    }
    s129HistoryExpect(tokens(profile: alpha) == 300 && tokens(profile: beta) == 400, "Hermes profile filters retain exact fact identity")
    s129HistoryExpect(tokens(tool: "hermes", profile: alpha) == 300, "Tool and Profile filters intersect")
    s129HistoryExpect(tokens(tool: "claudeCode", profile: alpha) == 0, "a Hermes profile cannot leak into another tool")
    s129HistoryExpect(tokens(tool: "hermes") == 700, "Tool filter includes all Hermes profiles")
    let local = analytics.machineOptions.first { $0.label == "This Mac" }!.key!
    s129HistoryExpect(tokens(profile: alpha, machine: local) == 100, "Profile intersects This Mac")
    let totalAlpha = DesktopUsageAnalytics.Selection(range: .all, metric: .total, profile: alpha)
    s129HistoryExpect(chosen(totalAlpha).present(totalAlpha, now: now).rangeTotal == 0.0003,
                      "Profile also filters API-price SQL, not only token counters")
    let todayAlpha = DesktopUsageAnalytics.Selection(range: .today, metric: .tokens, profile: alpha)
    s129HistoryExpect(chosen(todayAlpha).present(todayAlpha,
                                      now: AccountingCalendar.date(fromDayKey: "2026-08-18")!).hourly?.chartUnavailable != nil, "old hourly rows never invent a profile allocation")
    let doc = built.document
    let tokensIndex = (doc["metrics"] as? [String] ?? []).firstIndex(of: "tokens") ?? 0
    let weeks = doc["weeks"] as? [[String: Any]] ?? []
    let w33 = weeks.first { $0["week"] as? String == "2026-W33" }
    s129HistoryExpect(w33 != nil, "the laptop's W33 weekly total survives the other Mac's W33 day facts")
    s129HistoryExpect((w33?["total"] as? [Int64])?[tokensIndex] == 70_000,
                      "only the laptop's weekly total is kept; the other Mac's is covered by its own days (\(String(describing: w33?["total"])))")
}
