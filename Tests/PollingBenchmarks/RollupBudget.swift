import Foundation
import SQLite3
@_spi(LedgerOracle) import ClaudeVisualizerCore
import VisualizerTestSupport

/// #206: `rollup-budget <absolute scratch folder> [rounds]`.
///
/// The real-time half of the C2 production-budget tests. Those tests now run
/// the budget logic on a step clock (`UsageLiftFoldFixture.onStepClock`), so
/// they pass or fail the same way on every machine; whether THIS machine
/// fits the work into the production slice on the wall clock is measured
/// here, with `Budget.standard` (8 units or 50 ms, slice 20 %):
///
/// 1. `wide80`, `wide81`: one session attributed to an 80- and an
///    81-repository project group on the newest closed day, plus one older
///    day (RV187IndependentProbes, UsageRollupRoundTwoTests). Maintenance
///    transactions until idle (at most `rounds`): each one's wall time
///    (discovery, folds and COMMIT) must stay under 50 ms with at most 8
///    units, and no closed day may be left pending (a day that took the
///    designed fallback stays pending, read live).
/// 2. `lateWrite`: a late fact on a built closed day must be rebuilt inside
///    the writer's own transaction (UsageRollupOracleTests).
///
/// Builds its own ledgers in a new folder under `folder` and removes them.
/// Prints JSON; exits 3 when a bound is missed.
func runRollupBudgetBenchmark(folder: String, rounds: Int) throws -> [String: Any] {
    let now = ISO8601DateFormatter().date(from: "2026-11-12T14:00:00Z")!
    let today = AccountingCalendar.dayKey(for: now)
    let newest = AccountingCalendar.dayKey(today, shiftedByDays: -1)!
    let oldest = AccountingCalendar.dayKey(today, shiftedByDays: -11)!
    let installation = "benchmark-installation"
    let profileTool = UsageHarness(rawValue: "hermes")!

    func fact(day: String, event: String, tokens: Int64, profile: String, session: String) throws -> UsageLedgerFact {
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 3_600_000
        return UsageLedgerFact(installationID: installation, measurementSource: HermesLedgerMeasurementSource.all[0], sourceEventID: event,
                               sourceRevision: 0, harness: profileTool, profileID: profile, parentSessionID: session,
                               childSessionID: session, provider: "xai", model: "grok-4.3", billingClass: .meteredAPI, quality: .exactSourceRecorded,
                               periodGrain: .day, dayKey: day, counts: UsageLedgerCounts(totalTokens: tokens, inputTokens: tokens / 2),
                               money: [UsageLedgerMoneyAmount(kind: .actualAPI, amount: try MicroUSD(tokens))], sourceAtMs: at, observedAtMs: at)
    }
    /// Plain SQL on the scratch ledger or its companion (no store open).
    func sql(_ path: String, _ text: String, _ bind: [String] = []) throws -> Int {
        var opened: OpaquePointer?
        guard sqlite3_open_v2(path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK, let db = opened else {
            sqlite3_close(opened); throw NSError(domain: "rollup-budget open", code: 1)
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, text, -1, &statement, nil) == SQLITE_OK, let statement else { throw NSError(domain: "rollup-budget prepare", code: 2) }
        defer { sqlite3_finalize(statement) }
        for (index, value) in bind.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        let rc = sqlite3_step(statement)
        guard rc == SQLITE_ROW || rc == SQLITE_DONE else { throw NSError(domain: "rollup-budget step", code: Int(rc)) }
        return rc == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
    }
    let root = URL(fileURLWithPath: folder).appendingPathComponent("rollup-budget-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    var result: [String: Any] = ["rounds": rounds, "budget": ["days": UsageLedgerRollupControl.Budget.standard.days,
                                                              "milliseconds": UsageLedgerRollupControl.Budget.standard.milliseconds]]
    var satisfied = true

    for members in [80, 81] {
        let ledger = root.appendingPathComponent("wide\(members).db").path
        let isolated = IsolatedDefaults("rollup-budget-wide\(members)")
        defer { isolated.remove() }
        let defaults = isolated.defaults
        defaults.set(UsageProjectAssignments.text(["wide": "wide-group"]), forKey: UsageProjectAssignments.defaultsKey)
        defaults.set(try JSONEncoder().encode(["wide-group": (0..<members).map { "repo-\($0)" }]), forKey: UsageProjectPreferences.groupsKey)
        try UsageLedgerRollupControl.$settings.withValue(.init(defaults)) {
            try UsageLedgerRollupControl.$now.withValue(now) {
                try UsageLedgerRollupControl.$budget.withValue(.init(days: 0, milliseconds: 0)) {
                    let store = try UsageLedgerStore(path: ledger, selfHostedDefaults: defaults)
                    defer { store.close() }
                    _ = try store.adoptLocalInstallation(proposedInstallationID: installation, machineID: "benchmark-machine", createdAtMs: 1)
                    _ = try store.apply(facts: [try fact(day: newest, event: "wide", tokens: 1001, profile: "wide", session: "wide-session"),
                                                try fact(day: oldest, event: "older", tokens: 200, profile: "plain", session: "plain-session")])
                }
            }
        }
        // The attribution, written as an older writer would (plain SQL): the
        // next store resets its companion and builds every day from scratch.
        let attribution = String(decoding: try JSONSerialization.data(withJSONObject: [
            "installationID": installation, "profileID": "wide", "sessionID": "wide-session",
            "repositories": (0..<members).map { "repo-\($0)" }]), as: UTF8.self)
        _ = try sql(ledger, "INSERT INTO ledger_metadata(key,value) VALUES ('session_attribution.rollup-budget',?)", [attribution])
        var samples: [Double] = [], maximumWork = 0, transactions = 0
        try UsageLedgerRollupControl.$settings.withValue(.init(defaults)) {
            try UsageLedgerRollupControl.$budget.withValue(.standard) {
                for _ in 0..<rounds {
                    let store = try UsageLedgerStore(path: ledger, selfHostedDefaults: defaults)
                    defer { store.close() }
                    let start = DispatchTime.now().uptimeNanoseconds
                    let work = try store.maintainRollups(now: now)
                    samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                    maximumWork = max(maximumWork, work)
                    if work == 0 { break }
                    transactions += 1
                }
            }
        }
        let companion = URL(fileURLWithPath: ledger).deletingPathExtension().appendingPathExtension("c2.db").path
        let pending = try sql(companion, "SELECT count(*) FROM usage_day_state WHERE day_key < ? AND built_rev IS NOT rev", [today])
        let fallbacks = try sql(companion, "SELECT count(*) FROM rollup_state WHERE key LIKE 'fallback.%'")
        let maximum = samples.max() ?? 0
        let ok = maximum < 50 && maximumWork <= 8 && pending == 0
        satisfied = satisfied && ok
        result["wide\(members)"] = ["transactions": transactions, "maximumMS": maximum, "maximumWorkUnits": maximumWork,
                                    "pendingClosedDays": pending, "fallbackDays": fallbacks, "withinBudget": ok]
    }

    // 2. A late write on a built closed day, rebuilt in the writer's transaction.
    do {
        let ledger = root.appendingPathComponent("late.db").path
        let isolated = IsolatedDefaults("rollup-budget-late")
        defer { isolated.remove() }
        let defaults = isolated.defaults
        let days = (1...30).map { AccountingCalendar.dayKey(today, shiftedByDays: -$0)! }
        try UsageLedgerRollupControl.$settings.withValue(.init(defaults)) {
            try UsageLedgerRollupControl.$now.withValue(now) {
                try UsageLedgerRollupControl.$budget.withValue(.init(days: 10_000, milliseconds: 1e9)) {
                    let store = try UsageLedgerStore(path: ledger, selfHostedDefaults: defaults)
                    defer { store.close() }
                    _ = try store.adoptLocalInstallation(proposedInstallationID: installation, machineID: "benchmark-machine", createdAtMs: 1)
                    var facts: [UsageLedgerFact] = []
                    for (index, day) in days.enumerated() {
                        for item in 0..<10 {
                            facts.append(try fact(day: day, event: "base-\(index)-\(item)", tokens: Int64(100 + item),
                                                  profile: ["alpha", "beta", "gamma"][item % 3], session: "s-\(item % 4)"))
                        }
                    }
                    _ = try store.apply(facts: facts)
                    while try store.maintainRollups(now: now) > 0 {}
                }
            }
        }
        let late = days[3]
        var writeMS = 0.0
        try UsageLedgerRollupControl.$settings.withValue(.init(defaults)) {
            try UsageLedgerRollupControl.$now.withValue(now) {
                try UsageLedgerRollupControl.$budget.withValue(.standard) {
                    let store = try UsageLedgerStore(path: ledger, selfHostedDefaults: defaults)
                    defer { store.close() }
                    let start = DispatchTime.now().uptimeNanoseconds
                    _ = try store.apply(facts: [try fact(day: late, event: "late-1", tokens: 1_000, profile: "alpha", session: "s-late")])
                    writeMS = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                }
            }
        }
        let companion = URL(fileURLWithPath: ledger).deletingPathExtension().appendingPathExtension("c2.db").path
        let rebuilt = try sql(companion, "SELECT built_rev IS rev FROM usage_day_state WHERE day_key = ?", [late]) == 1
        satisfied = satisfied && rebuilt
        result["lateWrite"] = ["writeMS": writeMS, "rebuiltInTheWritersTransaction": rebuilt]
    }
    result["allWithinBudget"] = satisfied
    return result
}
