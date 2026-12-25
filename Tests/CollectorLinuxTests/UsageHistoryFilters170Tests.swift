import XCTest
@_spi(LedgerOracle) import ClaudeVisualizerCore

/// #170: with a long history (270+ days, several machines, more than 128
/// projects) Analytics lost every Tool, Profile and Project choice, because
/// the history document carried a full copy of itself for every choice and
/// dropped all of them past a bound. The document now lists the choices only;
/// the chosen one is read when it is chosen.
final class UsageHistoryFilters170Tests: XCTestCase {
    static let lastDay = "2026-12-18"
    static let days = 274
    static let projects = 431
    static let profiles = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta"]
    static let machines = [("inst-desk", "machine-desk"), ("inst-laptop", "machine-laptop"), ("inst-server", "machine-server")]
    // By raw value: the release privacy scan reads a dotted tool name in a
    // source line as a profile folder.
    static let anthropicTool = UsageHarness(rawValue: "claudeCode")!
    static let agentTool = UsageHarness(rawValue: "hermes")!
    static let sources = [HermesLedgerMeasurementSource.sessionModelUsage, "f170-claude", "f170-codex"]
    let now = AccountingCalendar.date(fromDayKey: UsageHistoryFilters170Tests.lastDay)!.addingTimeInterval(15 * 3600)

    static func project(_ index: Int) -> String { String(format: "repo-%03d", index) }

    /// A ledger shaped like a busy real one: every day, every machine works in
    /// a few projects with two tools, and one Hermes profile runs on it.
    /// Project `i` is used on day `d` when `(d + i) % 9 == 0` (plus a small
    /// daily set), so every project has usage and most days touch many.
    static func seed(_ ledger: URL) throws {
        let store = try UsageLedgerStore(path: ledger.path)
        defer { store.close() }
        for (installation, machine) in machines {
            try store.registerInstallation(installationID: installation, machineID: machine, createdAtMs: 0)
        }
        // #205: every project of the fixture is a repository found on disk.
        try store.recordRepositoriesForTesting((0..<projects).map(project))
        var facts: [UsageLedgerFact] = []
        func flush() throws { if !facts.isEmpty { _ = try store.apply(facts: facts, cursor: nil); facts.removeAll() } }
        for back in 0..<days {
            let day = AccountingCalendar.dayKey(lastDay, shiftedByDays: -back)!
            let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 43_200_000
            for (m, (installation, _)) in machines.enumerated() {
                for index in 0..<projects where (back + index + m) % 9 == 0 {
                    let tokens = Int64(1_000 + index)
                    let anthropic = index % 2 == 0
                    facts.append(UsageLedgerFact(
                        installationID: installation, measurementSource: anthropic ? "f170-claude" : "f170-codex",
                        sourceEventID: "\(installation)-\(day)-\(index)", sourceRevision: 1,
                        harness: anthropic ? Self.anthropicTool : .codexCLI,
                        projectID: project(index),
                        provider: anthropic ? "anthropic" : "openai", model: anthropic ? "claude-opus-5-5" : "gpt-5",
                        billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                        counts: .init(totalTokens: tokens, inputTokens: tokens / 2, outputTokens: tokens - tokens / 2),
                        money: [.init(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(tokens * 10))],
                        sourceAtMs: ms, observedAtMs: ms))
                }
                let profile = profiles[(back + m) % profiles.count]
                facts.append(UsageLedgerFact(
                    installationID: installation, measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
                    sourceEventID: "h-\(installation)-\(day)", sourceRevision: 1, harness: Self.agentTool,
                    profileID: profile,
                    childSessionID: "h-\(installation)-\(day)", provider: "openai", model: "gpt-5",
                    billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                    counts: .init(totalTokens: 500, inputTokens: 400, outputTokens: 100),
                    money: [.init(kind: .estimatedAPI, amount: try MicroUSD(5_000))], sourceAtMs: ms, observedAtMs: ms))
            }
            if facts.count > 2_000 { try flush() }
        }
        try flush()
    }

    /// Expected totals straight from the fixture's rule, never from the code
    /// under test.
    static func expectedProjectTokens(_ index: Int) -> Double {
        var total = 0.0
        for back in 0..<days { for m in 0..<machines.count where (back + index + m) % 9 == 0 { total += Double(1_000 + index) } }
        return total
    }

    private func withLedger(_ body: (URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vzh170-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = root.appendingPathComponent("usage-ledger.db")
        try Self.seed(ledger)
        try body(ledger, root.appendingPathComponent(UsageHistoryDocument.fileName))
    }

    private func build(_ store: UsageLedgerStore) throws -> (document: [String: Any], json: Data) {
        try UsageHistoryDocument.build(store: store, measurementSources: Self.sources, localMachineID: "machine-desk", now: now,
                                       projectAssignments: [:], projectGroups: [:], archivedProfiles: [])
    }

    /// The reproduction: a history as large as the reported one keeps every
    /// choice, and nothing is omitted without saying so.
    func testLargeHistoryListsEveryProjectToolAndProfile() throws {
        try withLedger { ledger, _ in
            let store = try UsageLedgerStore.openReadOnly(path: ledger.path)
            defer { store.close() }
            let built = try build(store)
            let analytics = try DesktopUsageAnalytics(data: built.json)
            XCTAssertNil(analytics.detailNotice, "no choice is omitted, so there is nothing to explain")
            XCTAssertEqual(analytics.filterOptions("project", archivedProfiles: []).count, Self.projects + 1, "All projects plus every project")
            XCTAssertEqual(Set(analytics.filterOptions("tool", archivedProfiles: []).map(\.label)), ["All tools", "Claude Code", "Codex CLI", "Hermes"])
            XCTAssertEqual(analytics.filterOptions("profile", archivedProfiles: []).count, Self.profiles.count + 1)
            XCTAssertEqual(analytics.firstDay, AccountingCalendar.dayKey(Self.lastDay, shiftedByDays: -(Self.days - 1)))
            XCTAssertEqual(analytics.machineOptions.count, 4, "All machines plus three machines")
        }
    }

    private func reader(_ ledger: URL) -> UsageHistoryFilterReader {
        UsageHistoryFilterReader(ledgerURL: ledger, sources: Self.sources, localMachineID: "machine-desk",
                                 settings: { Data() }, projectAssignments: [:], projectGroups: [:])
    }

    private func route(_ path: String, _ reader: UsageHistoryFilterReader?) -> DashboardLocalHTTP.Response {
        let filter: DashboardLocalHTTP.HistoryFilterReader? = reader.map { reader in
            { choice in
                do { return .success(try reader.document(for: choice, now: self.now)) }
                catch { return .failure(error as? UsageHistoryFilterReader.Failure ?? .unavailable) }
            }
        }
        return DashboardLocalHTTP.respond(to: Data("GET \(path) HTTP/1.1\r\nHost: localhost:8077".utf8),
            peerIsLoopback: true, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil }, historyFilter: filter)
    }

    /// Any one project, tool or profile, and their combinations, read when
    /// chosen, natively and through the web route, with the right totals.
    func testAnyChoiceIsReadWhenChosenWithItsTokensAndCost() throws {
        try withLedger { ledger, _ in
            let store = try UsageLedgerStore.openReadOnly(path: ledger.path)
            let built = try build(store)
            store.close()
            let base = try DesktopUsageAnalytics(data: built.json)
            let reader = reader(ledger)
            func key(_ kind: String, _ label: String) throws -> String {
                try XCTUnwrap(base.filterOptions(kind, archivedProfiles: []).first { $0.label == label }?.key, "\(kind) \(label)")
            }
            func total(_ choice: DesktopUsageAnalytics.FilterChoice, metric: DesktopUsageAnalytics.Metric = .tokens,
                       machine: String? = nil) throws -> Double {
                var selection = DesktopUsageAnalytics.Selection(range: .all, metric: metric, machine: machine,
                                                                tool: choice.tool, profile: choice.profile, project: choice.project)
                selection.includeArchived = true
                XCTAssertEqual(base.pendingFilter(for: selection), choice, "the choice is read on demand")
                let attached = try base.attaching(try reader.document(for: choice, now: now), for: choice)
                XCTAssertNil(attached.pendingFilter(for: selection))
                return attached.present(selection, now: now).rangeTotal
            }
            // Projects past the old 128 limit, at both ends of the ranking.
            for index in [0, 200, 430] {
                let project = try key("project", Self.project(index))
                XCTAssertEqual(try total(.init(project: project)), Self.expectedProjectTokens(index), "project \(index)")
                XCTAssertEqual(try total(.init(project: project), metric: .total), Self.expectedProjectTokens(index) * 10 / 1_000_000,
                               accuracy: 1e-9, "project \(index) cost")
            }
            // The whole-history total is unchanged by the new shape.
            let all = base.present(.init(range: .all, metric: .tokens), now: now).rangeTotal
            let projects = (0..<Self.projects).reduce(0.0) { $0 + Self.expectedProjectTokens($1) }
            XCTAssertEqual(all, projects + Double(Self.days * Self.machines.count * 500))
            // A tool, a profile, and combinations.
            XCTAssertEqual(try total(.init(tool: "hermes")), Double(Self.days * Self.machines.count * 500))
            let claude = (0..<Self.projects).filter { $0 % 2 == 0 }.reduce(0.0) { $0 + Self.expectedProjectTokens($1) }
            XCTAssertEqual(try total(.init(tool: "claudeCode")), claude)
            let alpha = try key("profile", "alpha")
            var alphaTokens = 0.0
            for back in 0..<Self.days { for m in 0..<Self.machines.count where Self.profiles[(back + m) % Self.profiles.count] == "alpha" { alphaTokens += 500 } }
            XCTAssertEqual(try total(.init(profile: alpha)), alphaTokens)
            XCTAssertEqual(try total(.init(tool: "hermes", profile: alpha)), alphaTokens)
            let even = try key("project", Self.project(2))
            XCTAssertEqual(try total(.init(tool: "claudeCode", project: even)), Self.expectedProjectTokens(2))
            XCTAssertEqual(try total(.init(tool: "codexCLI", project: even)), 0)
            // A profile with another tool is empty by rule and is not read.
            let rule = DesktopUsageAnalytics.Selection(range: .all, metric: .tokens, tool: "claudeCode", profile: alpha)
            XCTAssertNil(base.pendingFilter(for: rule))
            XCTAssertEqual(base.present(rule, now: now).rangeTotal, 0)
            // One machine of a chosen project: the machine keys match.
            let desk = try XCTUnwrap(base.machineOptions.first { $0.label == "This Mac" }?.key)
            var deskTokens = 0.0
            for back in 0..<Self.days where (back + 200) % 9 == 0 { deskTokens += 1_200 }
            XCTAssertEqual(try total(.init(project: try key("project", Self.project(200))), machine: desk), deskTokens)

            // The web route: the same answer, projected; unknown keys are 404.
            // The published keys survive the dashboard projection unchanged.
            let projected = DashboardLocalHTTP.respond(to: Data("GET /api/usage-history HTTP/1.1\r\nHost: localhost:8077".utf8),
                peerIsLoopback: true, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil }, historySnapshot: { .data(built.json) })
            let web = try DesktopUsageAnalytics(data: projected.body)
            for kind in ["tool", "profile", "project"] {
                XCTAssertEqual(web.filterOptions(kind, archivedProfiles: []).map(\.key), base.filterOptions(kind, archivedProfiles: []).map(\.key), kind)
            }
            let project = try key("project", Self.project(430))
            let answer = route("/api/usage-history/filter/project/\(project)", reader)
            XCTAssertEqual(answer.status, 200)
            let webChoice = try DesktopUsageAnalytics(data: answer.body)
            XCTAssertEqual(webChoice.present(.init(range: .all, metric: .tokens), now: now).rangeTotal, Self.expectedProjectTokens(430))
            XCTAssertEqual(route("/api/usage-history/filter/tool/claudeCode/project/\(project)", reader).status, 200)
            XCTAssertEqual(route("/api/usage-history/filter/project/project-000000000000", reader).status, 404)
            XCTAssertEqual(route("/api/usage-history/filter/project/\(project)/project/\(project)", reader).status, 404)
            XCTAssertEqual(route("/api/usage-history/filter/colour/blue", reader).status, 404)
            XCTAssertEqual(route("/api/usage-history/filter/project/\(project)", nil).status, 404, "no reader, no detail")
            XCTAssertEqual(route("/api/usage-history/filter/project/a.b", reader).status, 404)
            XCTAssertEqual(route("/api/usage-history/filter/project/\(project)?x=1", reader).status, 403)
            XCTAssertThrowsError(try reader.document(for: .init(project: "project-000000000000"), now: now)) {
                XCTAssertEqual($0 as? UsageHistoryFilterReader.Failure, .unknownChoice)
            }
            // A repeated choice is answered from the cache.
            let reads = reader.buildCount
            _ = try reader.document(for: .init(project: project), now: now)
            XCTAssertEqual(reader.buildCount, reads)
            // No raw path or ledger location leaves through either document.
            for body in [built.json, answer.body] {
                XCTAssertFalse(String(decoding: body, as: UTF8.self).contains(ledger.deletingLastPathComponent().path))
            }
        }
    }

    /// More choices than one menu lists: the list keeps the busiest and the
    /// document says, in plain words, how many it leaves out and what to do.
    func testOverLongListSaysWhatIsLeftOutAndWhatToDo() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vzh170-long-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = root.appendingPathComponent("usage-ledger.db")
        let count = UsageHistoryDocument.maximumFilterChoices + 37
        do {
            let store = try UsageLedgerStore(path: ledger.path)
            defer { store.close() }
            try store.registerInstallation(installationID: "inst-desk", machineID: "machine-desk", createdAtMs: 0)
            try store.recordRepositoriesForTesting((0..<count).map { String(format: "repo-%04d", $0) })
            let day = Self.lastDay
            let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
            _ = try store.apply(facts: try (0..<count).map { index in
                UsageLedgerFact(installationID: "inst-desk", measurementSource: "f170-claude", sourceEventID: "e\(index)", sourceRevision: 1,
                    harness: Self.anthropicTool,
                    projectID: String(format: "repo-%04d", index), provider: "anthropic", model: "claude-opus-5-5",
                    billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                    counts: .init(totalTokens: Int64(10 + index)), money: [.init(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(1))],
                    sourceAtMs: ms, observedAtMs: ms)
            }, cursor: nil)
        }
        let store = try UsageLedgerStore.openReadOnly(path: ledger.path)
        defer { store.close() }
        let built = try build(store)
        let analytics = try DesktopUsageAnalytics(data: built.json)
        XCTAssertEqual(analytics.filterOptions("project", archivedProfiles: []).count, UsageHistoryDocument.maximumFilterChoices + 1)
        // The busiest are kept: the 37 smallest are the ones left out.
        XCTAssertNotNil(analytics.filterOptions("project", archivedProfiles: []).first { $0.label == String(format: "repo-%04d", count - 1) })
        XCTAssertNil(analytics.filterOptions("project", archivedProfiles: []).first { $0.label == "repo-0000" })
        let notice = try XCTUnwrap(analytics.detailNotice)
        XCTAssertTrue(notice.contains("The Project list shows the 1,000 busiest. Not listed: 37 projects; totals include them."), notice)
        XCTAssertFalse(notice.contains("Settings"), "no setting shortens the Project list, so none is named: \(notice)")
        XCTAssertEqual((built.document["filterChoicesOmitted"] as? [String: Int])?["project"], 37)
        // The dashboard projection keeps the list (its arrays stop at 1,100).
        let history = root.appendingPathComponent(UsageHistoryDocument.fileName)
        try built.json.write(to: history)
        let answer = DashboardLocalHTTP.respond(to: Data("GET /api/usage-history HTTP/1.1\r\nHost: localhost:8077".utf8),
            peerIsLoopback: true, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil },
            historySnapshot: { .data(built.json) })
        XCTAssertEqual(answer.status, 200)
        XCTAssertEqual(try DesktopUsageAnalytics(data: answer.body).filterOptions("project", archivedProfiles: []).count,
                       UsageHistoryDocument.maximumFilterChoices + 1)
        // The projection keeps every key as published: the page asks the
        // filter route for exactly these.
        func keys(_ data: Data) throws -> [String] {
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let lists = try XCTUnwrap(root["filterChoices"] as? [String: Any])
            return ["tool", "hermes", "project"].flatMap { (lists[$0] as? [[String: Any]] ?? []).compactMap { $0["key"] as? String } }
        }
        XCTAssertEqual(try keys(answer.body), try keys(built.json))
    }

    /// Prints what the PR states: publication time and bytes, one choice's
    /// read time and bytes. Run with VISUALIZER_MEASURE_170=1.
    func testMeasureLargeHistory() throws {
        guard ProcessInfo.processInfo.environment["VISUALIZER_MEASURE_170"] == "1" else { throw XCTSkip("measurement only") }
        try withLedger { ledger, history in
            let publication = UsageHistoryPublication(ledgerURL: ledger, fileURL: history, sources: Self.sources, settings: { Data() })
            var start = Date()
            XCTAssertTrue(publication.refresh(now: now))
            let publish = Date().timeIntervalSince(start)
            let bytes = try Data(contentsOf: history).count
            let base = try DesktopUsageAnalytics(data: Data(contentsOf: history))
            let reader = reader(ledger)
            var times: [String] = []
            for (label, choice) in [
                ("project-busiest", DesktopUsageAnalytics.FilterChoice(project: base.filterOptions("project", archivedProfiles: []).first { $0.label == Self.project(430) }?.key)),
                ("tool", .init(tool: "claudeCode")),
                ("profile", .init(profile: base.filterOptions("profile", archivedProfiles: []).dropFirst().first?.key)),
            ] {
                start = Date()
                let data = try reader.document(for: choice, now: now)
                times.append("\(label)=\(String(format: "%.2f", Date().timeIntervalSince(start)))s/\(data.count)B")
                start = Date()
                _ = try reader.document(for: choice, now: now)
                times.append("\(label)-cached=\(String(format: "%.4f", Date().timeIntervalSince(start)))s")
            }
            print("MEASURE_170 publish=\(String(format: "%.2f", publish))s bytes=\(bytes) \(times.joined(separator: " "))")
        }
    }
}
