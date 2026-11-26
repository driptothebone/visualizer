import ClaudeVisualizerCore
import Foundation

// s128 — F-123: the Hermes weekly "agents" count counted every session with a
// parent, including Telegram follow-ups — a session reset (`_reset_from`) or a
// context-compression continuation is the same conversation carrying on. Row
// shapes below copy the owner's real `sessions` rows (ids made up).

private func s128DelegationExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

func runS128HermesDelegationTests() {
    let rows: [[String: Any]] = [
        ["id": "root", "source": "telegram", "startedAt": 1_790_000_000.0],
        // Telegram follow-up after a session reset: a continuation.
        ["id": "reset", "source": "telegram", "startedAt": 1_790_000_100.0, "parentSessionID": "root",
         "modelConfig": #"{"_reset_from": "root"}"#],
        // Compression continuation: a parent and no marker at all.
        ["id": "compressed", "source": "telegram", "startedAt": 1_790_000_200.0, "parentSessionID": "reset"],
        // Delegated subagent.
        ["id": "sub", "source": "subagent", "startedAt": 1_790_000_300.0, "parentSessionID": "root",
         "modelConfig": #"{"reasoning_config": {"effort": "high"}}"#],
        // Kanban worker delegated from the root.
        ["id": "kanban", "source": "kanban", "startedAt": 1_790_000_400.0, "parentSessionID": "root",
         "modelConfig": #"{"max_iterations": 50, "_delegate_from": "root"}"#],
        // `/branch` fork: the parent's source, marked `_branched_from`.
        ["id": "branch", "source": "cli", "startedAt": 1_790_000_500.0, "parentSessionID": "root",
         "modelConfig": #"{"max_iterations": 90, "_branched_from": "root"}"#],
        // A subagent-sourced root without a parent is not a delegation either.
        ["id": "orphan-sub", "source": "subagent", "startedAt": 1_790_000_600.0],
    ]
    let data = try! JSONSerialization.data(withJSONObject: rows)
    guard let records = HermesSessionRules.decodeSQLiteSessionRows(data, fallbackProfileName: "c001") else {
        s128DelegationExpect(false, "the fixture rows decode")
        return
    }
    let delegated = Set(records.filter(\.countsAsDelegation).map(\.id))
    s128DelegationExpect(delegated == ["sub", "kanban", "branch"],
                         "only subagents, delegated kanban workers and branches are agents (\(delegated.sorted()))")
    s128DelegationExpect(records.first { $0.id == "sub" }?.effort == "high",
                         "reading the markers leaves the rest of model_config intact")

    // A ledger saved under the old rule (no `delegationRule`) is recounted
    // once, then stays monotonic again.
    let weekStart = Date(timeIntervalSince1970: 1_789_948_800)
    var legacy = HermesWeeklyLedger(weekStart: weekStart, delegationRule: nil)
    legacy.profiles["c001"] = HermesWeeklyLedger.ProfileWeek(displayName: "C001", delegations: 76)
    let decoded = try! JSONDecoder().decode(HermesWeeklyLedger.self, from: JSONEncoder().encode(legacy))
    s128DelegationExpect(decoded.delegationRule == nil, "precondition: an older saved ledger carries no rule")
    var ledger = decoded
    func observation(_ id: String, delegation: Bool) -> HermesWeeklyLedger.RecordObservation {
        HermesWeeklyLedger.RecordObservation(
            profileName: "c001", profileDisplayName: "C001", sessionID: id, model: nil,
            startedAt: weekStart.addingTimeInterval(3600), isDelegation: delegation,
            counters: HermesWeeklyLedger.Counters()
        )
    }
    let now = weekStart.addingTimeInterval(7200)
    ledger.fold(observations: [], activeProfiles: [], now: now)
    s128DelegationExpect(ledger.profiles["c001"]?.delegations == 76, "an empty scan never zeroes the count")
    ledger.fold(observations: records.map { observation($0.id, delegation: $0.countsAsDelegation) },
                activeProfiles: [], now: now.addingTimeInterval(3))
    s128DelegationExpect(ledger.profiles["c001"]?.delegations == 3 && ledger.delegationRule == 2,
                         "the week is recounted once under the new rule (\(ledger.profiles["c001"]?.delegations ?? -1))")
    ledger.fold(observations: [observation("sub", delegation: true)], activeProfiles: [], now: now.addingTimeInterval(6))
    s128DelegationExpect(ledger.profiles["c001"]?.delegations == 3, "then it stays monotonic as before")

    let scan = s128DelegationSource("visualizer/visualizer/ClaudeVisualizer/Services/HermesProviderScanService.swift")
    let scanner = s128DelegationSource("visualizer/visualizer/ClaudeVisualizer/Services/SessionScanner.swift")
    s128DelegationExpect(scan.contains("isDelegation: record.countsAsDelegation")
                         && !scan.contains("isDelegation: record.parentSessionID != nil"),
                         "the weekly agents count uses the delegation rule")
    s128DelegationExpect(scanner.contains("isDelegated: record.countsAsDelegation"),
                         "the usage reports' session list uses the same rule")
}

private func s128DelegationSource(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let text = try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8) else {
        fputs("FAIL: could not read source \(relative)\n", stderr)
        exit(1)
    }
    return text
}
