import Foundation
@_spi(LedgerOracle) import ClaudeVisualizerCore
import VisualizerTestSupport

/// #211: `drilldown <absolute scratch folder>`: what opening Usage reports'
/// breakdown costs on a synthetic ledger of `BENCH_DAYS` days (default 600)
/// with `BENCH_FACTS` facts a day (default 120). Per range it times the ledger
/// read, the names, and one opened selection, first without and then with the
/// finished days' rollups. Builds its own ledger and removes it.
func runDrilldownBenchmark(folder: String) throws -> [String: Any] {
    // Never the person's own project assignments and prices.
    let scratch = IsolatedDefaults("drilldown")
    defer { scratch.remove() }
    return try UsageLedgerRollupControl.$settings.withValue(.init(scratch.defaults)) { try measureDrilldown(folder: folder) }
}

private func measureDrilldown(folder: String) throws -> [String: Any] {
    let environment = ProcessInfo.processInfo.environment
    let dayCount = Int(environment["BENCH_DAYS"] ?? "") ?? 600, perDay = Int(environment["BENCH_FACTS"] ?? "") ?? 120
    let now = ISO8601DateFormatter().date(from: "2026-11-12T14:00:00Z")!
    let today = AccountingCalendar.dayKey(for: now)
    let root = URL(fileURLWithPath: folder).appendingPathComponent("drilldown-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("usage-ledger.db").path
    let tools: [(UsageHarness, String, String, String)] = [
        (.claudeCode, CLILedgerMeasurementSource.all.first { $0 != CLILedgerMeasurementSource.codexCLI }!, "anthropic", "claude-sonnet-4-5"),
        (.codexCLI, CLILedgerMeasurementSource.codexCLI, "openai-codex", "gpt-5.4"),
        (.hermes, HermesLedgerMeasurementSource.all[0], "xai", "grok-4.3"),
        (.opencode, OpenCodeLedgerMeasurementSource.messageUsage, "zai", "glm-4.6"),
    ]
    func store() throws -> UsageLedgerStore { try UsageLedgerStore(path: path) }
    var facts: [UsageLedgerFact] = []
    for offset in 0..<dayCount {
        let day = AccountingCalendar.dayKey(today, shiftedByDays: offset - dayCount + 1)!
        let start = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
        for index in 0..<perDay {
            // About eight facts a session, a session lasting one or two days.
            let session = "session-\((offset + index % 2) / 2)-\(index / 4)", tool = tools[(index / 4) % tools.count]
            let tokens = Int64(1_000 + (offset * 7919 + index * 104_729) % 90_000)
            facts.append(UsageLedgerFact(
                installationID: index % 5 == 0 ? "there" : "here", measurementSource: tool.1, sourceEventID: "\(day)-\(index)", sourceRevision: 0,
                harness: tool.0, profileID: tool.0 == .hermes ? "p\(index % 6)" : nil, projectID: "project-\((offset / 5 + index / 4) % 60)",
                parentSessionID: session, childSessionID: session, provider: tool.2, model: index % 11 == 0 ? "unlisted-\(index % 3)" : tool.3,
                billingClass: index % 3 == 0 ? .meteredAPI : .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens / 2, outputTokens: tokens / 2),
                money: [], sourceAtMs: start + Int64(index) * 60_000, observedAtMs: start))
        }
    }
    do {
        let ledger = try store()
        defer { ledger.close() }
        _ = try ledger.adoptLocalInstallation(proposedInstallationID: "here", machineID: "machine-here", createdAtMs: 1)
        try ledger.registerInstallation(installationID: "there", machineID: "machine-there", createdAtMs: 1)
        try UsageLedgerRollupControl.$budget.withValue(.init(days: 0, milliseconds: 0)) {
            for first in stride(from: 0, to: facts.count, by: 2_000) { _ = try ledger.apply(facts: Array(facts[first..<min(facts.count, first + 2_000)])) }
        }
    }
    var result: [String: Any] = ["mode": "drilldown", "facts": facts.count, "days": dayCount]
    func measure(_ label: String) throws {
        result.merge(try timeDrilldown(path: path, now: now, project: "project-7", label: label)) { _, new in new }
    }
    try measure("live")
    do {
        let ledger = try store()
        defer { ledger.close() }
        let (_, built) = try milliseconds {
            try UsageLedgerRollupControl.$budget.withValue(.init(days: 10_000, milliseconds: 1e9)) { _ = try ledger.maintainRollups(now: now) }
        }
        result["rollupBuildMs"] = built
    }
    try measure("rollups")
    return result
}

private func milliseconds<T>(_ body: () throws -> T) rethrows -> (T, Double) {
    let start = DispatchTime.now().uptimeNanoseconds
    let value = try body()
    return (value, (Double(DispatchTime.now().uptimeNanoseconds - start) / 1e5).rounded() / 10)
}

/// Best of three. Counts, times and whether everything adds up; never a name.
private func timeDrilldown(path: String, now: Date, project: String?, label: String) throws -> [String: Any] {
    let reader = UsageDrilldownReader(ledgerPath: path, measurementSources: UsageLedgerMeasurementSources.supported)
    let month = UsageReportPeriod.containing(now, grain: .month)!
    var result: [String: Any] = [:]
    for (name, range) in [("month", UsageDrilldownRange.period(month)), ("allTime", .allTime)] {
        var best: [String: Double] = [:], counts: [String: Int] = [:], addsUp = true
        for _ in 0..<3 {
            let (usage, read) = try milliseconds { try reader.read(range, now: now) }
            let (labels, naming) = milliseconds { UsageDrilldownLabels(usage: usage, directory: [], machines: [:]) }
            let (page, first) = milliseconds { UsageDrilldownPage(usage: usage, labels: labels) }
            let largest = project ?? page.sections.first { $0.dimension == .project }?.rows.first?.step.key
            let (opened, open) = milliseconds { UsageDrilldownPage(usage: usage, labels: labels, filter: .init(project: largest)) }
            let (_, search) = milliseconds { page.sections.map { $0.matching("7 claude").count } }
            for (key, value) in [("readMs", read), ("namesMs", naming), ("pageMs", first), ("openMs", open), ("searchMs", search)] {
                best[key] = min(best[key] ?? value, value)
            }
            for shown in [page, opened] {
                for section in shown.sections {
                    let unlisted = section.dimension == .childSession ? shown.breakdown.unlisted.tokens : 0
                    addsUp = addsUp && section.rows.reduce(0) { $0 + $1.amount.tokens } + unlisted == shown.breakdown.total.tokens
                }
            }
            for section in page.sections { counts[section.dimension.rawValue] = section.rows.count }
            counts["records"] = page.breakdown.total.records
            counts["recordsWithoutPrice"] = page.breakdown.total.unpricedRecords
        }
        result["\(label).\(name)"] = ["times": best, "counts": counts, "addsUp": addsUp] as [String: Any]
    }
    return result
}

/// `drilldown-copy <absolute copy>`: the same on a private copy of a real
/// ledger, which is only read.
func runDrilldownCopyBenchmark(path: String) throws -> [String: Any] {
    try timeDrilldown(path: path, now: Date(), project: nil, label: "copy")
}
