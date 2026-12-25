import Foundation
@_spi(LedgerOracle) import ClaudeVisualizerCore
import VisualizerTestSupport

// 1.5.6 CPU: the history document must still publish every project and each
// project's own Hermes profiles after the rebuild stopped reading empty
// project x profile pairs, and one awkward folder name must not refuse it.
func runCPU156HistoryTests() {
    var assertions = 0
    func check(_ value: Bool, _ message: String) {
        assertions += 1
        if !value { fputs("FAIL 1.5.6 history: \(message)\n", stderr); exit(1) }
    }
    do {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("visualizer-cpu156-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let path = root.appendingPathComponent("usage-ledger.db").path
        let writer = try UsageLedgerStore(path: path)
        try writer.registerInstallation(installationID: "local", machineID: "local-machine", createdAtMs: 0)
        let source = "hermes.session_model_usage.v1"
        let day = "2026-10-26"
        let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 12 * 3_600_000
        func fact(_ id: String, profile: String, project: String, tokens: Int64) -> UsageLedgerFact {
            .init(installationID: "local", measurementSource: source, sourceEventID: id, sourceRevision: 0,
                  harness: .hermes, profileID: profile, projectID: project, parentSessionID: nil, childSessionID: id,
                  provider: "anthropic", model: "claude-opus-5-5", billingClass: .subscriptionIncluded,
                  quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                  counts: .init(totalTokens: tokens, inputTokens: tokens, outputTokens: 0), sourceAtMs: ms, observedAtMs: ms)
        }
        _ = try writer.apply(facts: [
            fact("a1", profile: "beta", project: "alpha-app", tokens: 40),
            fact("a2", profile: "gamma", project: "alpha-app", tokens: 2),
            fact("t1", profile: "gamma", project: "task-runner", tokens: 9),
            fact("o1", profile: "delta", project: "other-repo", tokens: 5),
        ])
        try writer.recordRepositoriesForTesting(["alpha-app", "task-runner", "other-repo"])
        writer.close()
        let store = try UsageLedgerStore.openReadOnly(path: path)
        defer { store.close() }
        let now = AccountingCalendar.date(fromDayKey: "2026-10-28")!
        let built = try UsageHistoryDocument.build(store: store, measurementSources: [source], localMachineID: "local-machine",
                                                   now: now, projectAssignments: [:], projectGroups: [:], archivedProfiles: [])
        // #170: the document lists the choices; a choice's history is read
        // when it is chosen (`buildFiltered`).
        let choices = built.document["filterChoices"] as? [String: Any]
        let projects = (choices?["project"] as? [[String: Any]]) ?? []
        check(projects.count == 3, "every project with usage is published: \(projects.count)")
        let labels = Set(projects.compactMap { $0["label"] as? String })
        check(labels.contains("alpha-app") && labels.contains("other-repo"), "plain project names keep their label: \(labels)")
        check(!labels.contains("task-runner") && labels.contains(UsageHistoryDocument.unnamedLabel),
              "a name holding a privacy fragment gets a neutral label instead of refusing the document: \(labels)")
        let profiles = ((choices?["hermes"] as? [[String: Any]]) ?? []).compactMap { $0["key"] as? String }
        check(profiles.count == 3, "every Hermes profile is a choice: \(profiles.count)")
        func profileCount(_ project: [String: Any]) throws -> Int {
            try profiles.filter { profile in
                let read = try UsageHistoryDocument.buildFiltered(store: store, measurementSources: [source], localMachineID: "local-machine",
                    now: now, tool: nil, profile: profile, project: project["key"] as? String, projectAssignments: [:], projectGroups: [:])
                return !((read?.document["days"] as? [Any]) ?? []).isEmpty
            }.count
        }
        for project in projects {
            let label = project["label"] as? String ?? ""
            let expected = label == "alpha-app" ? 2 : 1
            let count = try profileCount(project)
            check(count == expected, "\(label) has exactly its own profiles: \(count)")
        }
        check(built.json.count > 0, "document encodes")

        // Step 2: unchanged inputs skip the rebuild; any new fact or a new
        // accounting hour does not.
        let scratch = IsolatedDefaults("cpu156")
        defer { scratch.remove() }
        let defaults = scratch.defaults
        func fp(_ at: Date) throws -> String {
            try UsageHistoryDocument.inputFingerprint(store: store, measurementSources: [source], localMachineID: "local-machine", now: at, defaults: defaults)
        }
        let first = try fp(now)
        check(first == (try fp(now.addingTimeInterval(120))), "same inputs within the hour give the same fingerprint")
        check(first != (try fp(now.addingTimeInterval(3_600))), "a new accounting hour changes the fingerprint")
        let again = try UsageHistoryDocument.build(store: store, measurementSources: [source], localMachineID: "local-machine",
                                                   now: now.addingTimeInterval(120), projectAssignments: [:], projectGroups: [:], archivedProfiles: [])
        // Every nested filter document carries its own `generatedAt`.
        func strip(_ value: Any) -> Any {
            if let dict = value as? [String: Any] {
                var out: [String: Any] = [:]
                for (key, inner) in dict where key != "generatedAt" { out[key] = strip(inner) }
                return out
            }
            if let array = value as? [Any] { return array.map(strip) }
            return value
        }
        func withoutTimestamp(_ doc: [String: Any]) -> Data {
            (try? JSONSerialization.data(withJSONObject: strip(doc), options: [.sortedKeys])) ?? Data()
        }
        check(withoutTimestamp(built.document) == withoutTimestamp(again.document), "equal fingerprints mean an identical document apart from its timestamp")
        let adder = try UsageLedgerStore(path: path)
        _ = try adder.apply(facts: [fact("n1", profile: "beta", project: "alpha-app", tokens: 1)])
        adder.close()
        let reopened = try UsageLedgerStore.openReadOnly(path: path)
        defer { reopened.close() }
        let changed = try UsageHistoryDocument.inputFingerprint(store: reopened, measurementSources: [source], localMachineID: "local-machine", now: now, defaults: defaults)
        check(first != changed, "a new fact changes the fingerprint")
        defaults.set("beta=alpha-app", forKey: UsageProjectAssignments.defaultsKey)
        check(changed != (try UsageHistoryDocument.inputFingerprint(store: reopened, measurementSources: [source], localMachineID: "local-machine", now: now, defaults: defaults)),
              "a project assignment change changes the fingerprint")
    } catch {
        check(false, "unexpected error \(error)")
    }
    print("1.5.6 history CPU checks: \(assertions) assertions passed; 0 failed")
}
