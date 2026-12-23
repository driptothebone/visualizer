import Foundation
import SQLite3
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #214: a menu choice that stands for many hidden names is read in one pass
/// and equals, byte for byte, the sum of a read per name. Synthetic data.
final class AnalyticsFoldedChoice214Tests: XCTestCase {
    typealias Control = UsageLedgerRollupControl

    private static let source = HermesLedgerMeasurementSource.sessionModelUsage
    private static let cli = "f214-cli"
    private static let sources = [source, cli]
    private static let lastDay = "2026-12-18"
    private static let now = AccountingCalendar.date(fromDayKey: lastDay)!.addingTimeInterval(15 * 3600)
    private static let factCount = 1_200
    private static let hiddenProfiles = (0..<120).map { hidden("p\($0)") }
    private static let hiddenProjects = (0..<8).map { hidden("r\($0)") }
    /// A group whose own name cannot be shown, one that can, and one named
    /// like a hidden project: every kind of project value in one fold.
    private static let groups = ["~quiet": [hiddenProjects[0], hiddenProjects[1], "repo-one"], "Studio": [hiddenProjects[2], "repo-two"],
                                 hidden("group"): ["repo-two", "repo-one"]]
    private static let assignments = [hiddenProfiles[0]: "~quiet", hiddenProfiles[1]: "Studio", "alpha": "~quiet",
                                      hiddenProfiles[2]: hidden("group")]

    private static func hidden(_ name: String) -> String { "pu2-" + CLILedgerText.sha256Hex(name) }

    private var root: URL!
    private var settings: IsolatedDefaults!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vz214-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        settings = IsolatedDefaults("folded-choice-214")
        settings.defaults.set(UsageProjectAssignments.text(Self.assignments), forKey: UsageProjectAssignments.defaultsKey)
        settings.defaults.set(try JSONEncoder().encode(Self.groups), forKey: UsageProjectPreferences.groupsKey)
        try within {
            let store = try UsageLedgerStore(path: path)
            defer { store.close() }
            for machine in 0..<2 {
                try store.registerInstallation(installationID: "inst-\(machine)", machineID: "machine-\(machine)", createdAtMs: 0)
            }
            _ = try store.apply(facts: Self.facts(), cursor: nil)
            try store.inTransaction {
                for index in stride(from: 0, to: Self.factCount, by: 2) {
                    let profile = Self.profile(index)
                    let record = UsageSessionAttribution(
                        installationID: "inst-\(index % 2)", profileID: profile, sessionID: "s\(index)",
                        repositories: Array([Self.hiddenProjects[0], "repo-one", Self.hiddenProjects[1], "repo-two", Self.hiddenProjects[2]]
                            .dropFirst(index % 3).prefix(1 + index % 4)),
                        isSubagent: false, parentSessionID: nil, startedAtMs: nil)
                    try store.writeMetadata(key: "session_attribution.f214-\(index)", value: String(decoding: JSONEncoder().encode(record), as: UTF8.self))
                }
            }
        }
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
        settings?.remove()
        super.tearDown()
    }

    private var path: String { root.appendingPathComponent("usage-ledger.db").path }

    private func within<T>(days: Int = 0, _ body: () throws -> T) throws -> T {
        try Control.$settings.withValue(Control.Settings(settings.defaults)) {
            try Control.$now.withValue(Self.now) {
                try Control.$budget.withValue(.init(days: days, milliseconds: 1e9)) { try body() }
            }
        }
    }

    /// Every fifth session is the named profile's, a few belong to the three
    /// profiles with a group, the rest to one of 120 hidden ones.
    private static func profile(_ index: Int) -> String {
        if index % 5 == 0 { return "alpha" }
        return index % 7 == 0 ? hiddenProfiles[index % 3] : hiddenProfiles[index * 7 % 120]
    }

    private static func facts() throws -> [UsageLedgerFact] {
        let models = ["gpt-5", "unknown", "unspecified", "mystery-1"]
        let billing: [BillingClass] = [.meteredAPI, .subscriptionIncluded, .unknown]
        let qualities: [MeasurementQuality] = [.exactSourceRecorded, .lowerBound, .estimated]
        func fact(_ index: Int, week: String?) throws -> UsageLedgerFact {
            let tool: UsageHarness = index % 11 == 3 && week == nil ? .codexCLI : .hermes
            let day = AccountingCalendar.dayKey(lastDay, shiftedByDays: -(index * 13 % 270))!
            let start = week.flatMap { AccountingCalendar.mondayStart(forWeekKey: $0) } ?? AccountingCalendar.date(fromDayKey: day)!
            let at = Int64(start.timeIntervalSince1970 * 1000) + Int64(index % 20) * 3_600_000
            let tokens = Int64(101 + index * 37 % 5_000)
            // Some rows have no recorded total, so a group's tokens fall back
            // to its parts: only the same groups give the same figure.
            let counts = UsageLedgerCounts(totalTokens: index % 4 == 1 ? nil : tokens + Int64(index % 3) * 50, inputTokens: tokens - 40,
                                           cacheReadTokens: 10, outputTokens: 30, apiCallCount: index % 6 == 0 ? nil : 1)
            let projects: [String?] = [nil, hiddenProjects[index * 3 % 8], "repo-one", hiddenProjects[index % 4], nil, "~folder"]
            let money: [UsageLedgerMoneyAmount] = index % 3 == 0 ? [] : [.init(kind: index % 3 == 1 ? .estimatedAPI : .actualAPI, amount: try MicroUSD(tokens * 3 + 1))]
            return UsageLedgerFact(
                installationID: "inst-\(index % 2)", measurementSource: tool == .hermes ? source : cli,
                sourceEventID: "peer-\(week ?? "day")-\(index)", sourceRevision: 1, harness: tool,
                profileID: tool == .hermes ? profile(index) : nil, projectID: projects[index % 6], childSessionID: "s\(index)",
                provider: index % 9 == 0 ? "deepseek" : "openai", model: models[index % 4], billingClass: billing[index % 3],
                quality: qualities[index % 3], periodGrain: week == nil ? .day : .week, dayKey: week == nil ? day : nil, weekKey: week,
                counts: counts, money: money, sourceAtMs: at, observedAtMs: at)
        }
        let days = try (0..<factCount).map { try fact($0, week: nil) }
        // Weekly totals: some profiles have day facts in the same week, others
        // do not, and only their own days may replace a profile's total.
        let last = AccountingCalendar.weekKey(for: now)
        let weeks = try (0..<400).map { try fact($0, week: AccountingCalendar.weekKey(last, shiftedByWeeks: -1 - $0 % 18)) }
        return days + weeks
    }

    private struct Choice {
        var name: String
        var profiles: [String]?
        var projects: [String]?
        var model: String?
        var tool: String?
    }

    private func read(_ store: UsageLedgerStore, _ choice: Choice, statements: inout Int) throws -> Data {
        func key(_ kind: String, _ raw: String?, _ place: (String) -> (raw: String, label: String)) -> String? {
            raw.map { ReadOnlyPseudonym.make(kind, raw: place($0).raw) }
        }
        let counter = Counter()
        let database = try store.requireOpen()
        sqlite3_trace_v2(database, UInt32(SQLITE_TRACE_STMT), { _, context, _, _ in
            Unmanaged<Counter>.fromOpaque(context!).takeUnretainedValue().count += 1
            return 0
        }, Unmanaged.passUnretained(counter).toOpaque())
        defer { sqlite3_trace_v2(database, 0, nil, nil) }
        let built = try XCTUnwrap(try UsageHistoryDocument.buildFiltered(
            store: store, measurementSources: Self.sources, localMachineID: "machine-0", now: Self.now, tool: choice.tool,
            profile: key("scope", choice.profiles?.first, UsageHistoryDocument.profileEntry),
            project: key("project", choice.projects?.first, UsageHistoryDocument.projectEntry),
            model: choice.model, projectAssignments: Self.assignments, projectGroups: Self.groups), choice.name)
        statements = counter.count
        return built.json
    }

    private final class Counter { var count = 0 }

    /// What the app did before: one whole read per combination, added up.
    private func separateReads(_ store: UsageLedgerStore, _ choice: Choice) throws -> Data {
        let range = try UsageHistoryDocument.historyRange(store: store, measurementSources: Self.sources, now: Self.now)
        let first = try XCTUnwrap(range.first)
        let window = UsageLedgerLift.Window(dayFrom: first, dayTo: range.last)
        return try store.withLiftedWindow(window, projectAssignments: Self.assignments, projectGroups: Self.groups) {
            var collection = UsageHistoryCollection()
            let models = try choice.model.map {
                try UsageHistoryDocument.modelNames(store: store, measurementSources: Self.sources, first: first, last: range.last, key: $0)
            }
            for profile in choice.profiles?.map(Optional.some) ?? [nil] {
                for project in choice.projects?.map(Optional.some) ?? [nil] {
                    for model in models?.map(Optional.some) ?? [nil] {
                        var filter = UsageLedgerFilter(projectID: project, model: model)
                        filter.projectAssignments = Self.assignments; filter.projectGroups = Self.groups
                        collection.merge(try UsageHistoryCollector.collect(
                            store: store, measurementSources: Self.sources, fromDay: first, toDay: range.last,
                            harness: profile == nil ? nil : .hermes, profileID: profile, projectFilter: filter))
                    }
                }
            }
            if let tool = choice.tool {
                collection.dayModelCells.removeAll { $0.tool != tool }
                collection.dayClassCells.removeAll { $0.tool != tool }
                collection.weekModelCells.removeAll { $0.tool != tool }
                collection.weekClassCells.removeAll { $0.tool != tool }
            }
            var hours: UsageHistoryHourCollection?
            if choice.profiles == nil, choice.projects == nil {
                var read = try UsageHistoryCollector.collectHours(store: store, measurementSources: Self.sources, days: UsageHistoryHours.days(endingAt: Self.now))
                read.modelCells.removeAll { UsageHistoryLabels.model($0.model ?? "unknown").key != choice.model }
                read.classCells = []
                hours = read
            }
            return try UsageHistoryDocument.encode(collection: collection, firstDay: first, lastDay: range.last, clipped: range.clipped,
                                                   localMachineID: "machine-0", hours: hours, now: Self.now).json
        }
    }

    /// The hidden projects the menu folds: every repository, and the group
    /// with a hidden name (whose members with a shown name stay their own).
    private static let foldedProjects = hiddenProjects + [hidden("group")]

    private static let choices = [
        Choice(name: "hidden profiles", profiles: hiddenProfiles),
        Choice(name: "named profile", profiles: ["alpha"]),
        Choice(name: "hidden projects", projects: foldedProjects),
        Choice(name: "projects with a name not shown", projects: ["~quiet", "~folder"]),
        Choice(name: "named project", projects: ["repo-one"]),
        Choice(name: "named group", projects: ["studio"]),
        Choice(name: "model with several ledger names", model: "unspecified"),
        Choice(name: "hidden profiles, named project", profiles: hiddenProfiles, projects: ["repo-one"]),
        Choice(name: "named profile, hidden projects", profiles: ["alpha"], projects: foldedProjects),
        Choice(name: "hidden profiles, model", profiles: hiddenProfiles, model: "unspecified"),
        Choice(name: "hidden projects, model, tool", projects: foldedProjects, model: "unspecified", tool: "hermes"),
    ]

    func testAFoldedChoiceEqualsAReadPerHiddenName() throws {
        try within {
            let reference = try UsageLedgerStore.openReadOnly(path: path)
            let separate = try Self.choices.map { try separateReads(reference, $0) }
            reference.close()
            func check(_ stage: String, legacy: Bool = false) throws {
                let store = try UsageLedgerStore.openReadOnly(path: path)
                defer { store.close() }
                for (choice, separate) in zip(Self.choices, separate) {
                    // The old engine prices every fact per statement: the two folds only.
                    if legacy, !["hidden profiles", "hidden projects, model, tool"].contains(choice.name) { continue }
                    var statements = 0
                    let one = try legacy ? onLegacyEngine { try read(store, choice, statements: &statements) } : read(store, choice, statements: &statements)
                    XCTAssertEqual(one, separate, "\(stage): \(choice.name)")
                    let text = String(decoding: one, as: UTF8.self)
                    XCTAssertFalse(text.contains("pu2-"), "\(stage): \(choice.name) names a hidden identifier")
                    XCTAssertFalse(text.contains("~quiet") || text.contains("~folder"), "\(stage): \(choice.name)")
                    let analytics = try DesktopUsageAnalytics.chosenDocument(one)
                    XCTAssertGreaterThan(analytics.present(.init(range: .all, metric: .tokens), now: Self.now).rangeTotal, 0, "control: \(choice.name)")
                }
            }
            try check("live facts")
            let writer = try UsageLedgerStore(path: path)
            _ = try within(days: 10_000) { try writer.maintainRollups(now: Self.now) }
            writer.close()
            try check("day rollups")
            try check("pre-lift engine", legacy: true)
        }
    }
    /// Both folds at once are over a thousand pairs, too many to read one by one here:
    /// they must be what the hidden projects leave out of the named profile.
    func testBothFoldsTogetherLeaveOutOnlyTheNamedProfile() throws {
        try within {
            let store = try UsageLedgerStore.openReadOnly(path: path)
            defer { store.close() }
            var statements = 0
            func total(_ profiles: [String]?, tool: String? = nil) throws -> [Int64] {
                let json = try read(store, Choice(name: "both", profiles: profiles, projects: Self.foldedProjects, tool: tool), statements: &statements)
                let document = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
                let days = try XCTUnwrap(document["days"] as? [[String: Any]])
                return try days.reduce(into: [Int64](repeating: 0, count: UsageHistoryMetrics.order.count)) { sum, day in
                    for (index, value) in try XCTUnwrap(day["total"] as? [NSNumber]).enumerated() { sum[index] += value.int64Value }
                }
            }
            let facts = try XCTUnwrap(UsageHistoryMetrics.order.firstIndex(of: "facts"))
            let price = try XCTUnwrap(UsageHistoryMetrics.order.firstIndex(of: "apiPriceMicros"))
            let both = try total(Self.hiddenProfiles), named = try total(["alpha"]), all = try total(nil, tool: "hermes")
            for index in [facts, price] {
                XCTAssertGreaterThan(both[index], 0)
                XCTAssertEqual(both[index] + named[index], all[index], UsageHistoryMetrics.order[index])
            }
        }
    }

    /// The work of 120 hidden profiles is that of one: the same number of
    /// ledger statements. The time is reported, and bounded loosely against
    /// the separate reads on the same machine so that load cannot fail it.
    func testAFoldOfOneHundredAndTwentyProfilesTakesTheStatementsOfOne() throws {
        try within {
            let store = try UsageLedgerStore.openReadOnly(path: path)
            defer { store.close() }
            var one = 0, fold = 0
            _ = try read(store, Self.choices[1], statements: &one)
            _ = try read(store, Self.choices[0], statements: &fold)
            XCTAssertEqual(fold, one)

            // The history read alone, without the menu lookup every choice shares.
            let first = try XCTUnwrap(try UsageHistoryDocument.historyRange(store: store, measurementSources: Self.sources, now: Self.now).first)
            try store.withLiftedWindow(UsageLedgerLift.Window(dayFrom: first, dayTo: Self.lastDay)) {
                func milliseconds(_ choices: [[String]]) throws -> Double {
                    let start = DispatchTime.now().uptimeNanoseconds
                    for profiles in choices {
                        var choice = UsageLedgerFilter()
                        choice.profileIDs = profiles
                        _ = try UsageHistoryCollector.collect(store: store, measurementSources: Self.sources, fromDay: first,
                                                              toDay: Self.lastDay, harness: .hermes, projectFilter: choice)
                    }
                    return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                }
                let single = try milliseconds([["alpha"]]), folded = try milliseconds([Self.hiddenProfiles])
                let separate = try milliseconds(Self.hiddenProfiles.map { [$0] })
                print("#214: one profile \(Int(single)) ms, 120 folded \(Int(folded)) ms, 120 separate reads \(Int(separate)) ms; \(fold) statements each choice")
                XCTAssertLessThan(folded, separate / 2)
            }
        }
    }
}
