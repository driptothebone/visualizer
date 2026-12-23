import Foundation
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #211: opening any model, project, tool, profile, provider or machine shows
/// its breakdown by everything else and the sessions behind it, for a report
/// period, any dates or all time, and every one of those adds up.
final class UsageDrilldown211Tests: XCTestCase {
    typealias Fixture = UsageLiftFoldFixture
    typealias Filter = UsageDrilldownFilter
    typealias Step = UsageDrilldownFilter.Step

    // MARK: Equal to the ledger's own queries

    /// tokens, records, price parts, price gaps
    private struct Sum: Equatable {
        var tokens = 0, records = 0, price: Int64 = 0, unpriced = 0
        static func + (lhs: Sum, rhs: Sum) -> Sum {
            Sum(tokens: lhs.tokens + rhs.tokens, records: lhs.records + rhs.records, price: lhs.price + rhs.price, unpriced: lhs.unpriced + rhs.unpriced)
        }
    }

    private func sum(_ amount: UsageDrilldownAmount) -> Sum {
        Sum(tokens: amount.tokens, records: amount.records, price: amount.price.microUSD, unpriced: amount.unpricedRecords)
    }

    private func sum(_ aggregate: UsageLedgerAggregate) -> Sum {
        Sum(tokens: Int(aggregate.counters.totalTokens ?? 0), records: aggregate.factCount,
            price: aggregate.reportPrice?.microUSD ?? 0, unpriced: aggregate.pricingGaps.values.reduce(0, +))
    }

    private func reader(_ fixture: Fixture) -> UsageDrilldownReader {
        var reader = UsageDrilldownReader(ledgerPath: fixture.path, measurementSources: Fixture.sources)
        reader.projectAssignments = Fixture.assignments
        reader.projectGroups = Fixture.groups
        return reader
    }

    /// The pre-C1 engine's answer for the same range, by `grouping`.
    private func oracle(_ fixture: Fixture, _ parts: [UsageDrilldownReader.Part], _ grouping: [UsageLedgerGrouping]) throws -> [[String]: Sum] {
        try UsageLedgerFoldOracle.$usesLegacyEngine.withValue(true) {
            let store = try fixture.readOnlyStore()
            defer { store.close() }
            var result: [[String]: Sum] = [:]
            for part in parts {
                var filter = UsageLedgerFilter(grain: .day, periodFrom: part.from, periodTo: part.to,
                                               measurementSources: Fixture.sources, uncoveredWeeks: part.weeks)
                filter.projectAssignments = Fixture.assignments
                filter.projectGroups = Fixture.groups
                let answer = try store.query(filter, grouping: grouping, limit: UsageLedgerQueryLimits.maximumLimit)
                XCTAssertFalse(answer.truncated)
                for row in answer.aggregates { result[row.groupKey.map { $0 ?? "" }, default: Sum()] = (result[row.groupKey.map { $0 ?? "" }] ?? Sum()) + sum(row) }
            }
            return result
        }
    }

    // Four tests, so that parallel workers share the slow oracle.
    func testPeriodBreakdownsEqualTheLedgerEngine() throws { try assertBreakdowns(seed: 211, builds: false, ranges: 0..<3) }
    func testPeriodBreakdownsOnRollupsEqualTheLedgerEngine() throws { try assertBreakdowns(seed: 212, builds: true, ranges: 0..<3) }
    func testLongRangeBreakdownsEqualTheLedgerEngine() throws { try assertBreakdowns(seed: 211, builds: false, ranges: 3..<4) }
    func testLongRangeBreakdownsOnRollupsEqualTheLedgerEngine() throws { try assertBreakdowns(seed: 212, builds: true, ranges: 3..<4) }

    private func assertBreakdowns(seed: UInt64, builds: Bool, ranges selected: Range<Int>) throws {
        do {
            let fixture = try Fixture(seed: seed, bigDayFacts: 120)
            defer { fixture.remove() }
            if builds { try UsageRollupOracleTests.buildAll(fixture) }
            let today = AccountingCalendar.dayKey(for: Fixture.now)
            let week = try XCTUnwrap(UsageReportPeriod.containing(Fixture.now, grain: .week))
            let month = try XCTUnwrap(UsageReportPeriod.containing(Fixture.now, grain: .month))
            let from = AccountingCalendar.dayKey(fixture.days[0], shiftedByDays: -100)!
            let ranges: [(UsageDrilldownRange, [UsageDrilldownReader.Part])] = [
                (.period(week), [.init(from: week.dayKeys.first!, to: week.dayKeys.last!, weeks: UsageReportLedgerSource.uncoveredWeeks(for: week))]),
                (.period(month), [.init(from: month.dayKeys.first!, to: month.dayKeys.last!, weeks: UsageReportLedgerSource.uncoveredWeeks(for: month))]),
                (.days(from: fixture.bigDay, to: fixture.bigDay), [.init(from: fixture.bigDay, to: fixture.bigDay, weeks: [])]),
                (.days(from: from, to: today), try UsageDrilldownReader.parts(from: from, to: today)),
            ]
            for (range, parts) in ranges[selected] {
                var pairs: [[UsageReportDimension]: [[String]: Sum]] = [:]
                let usage = try reader(fixture).read(range, now: Fixture.now, selfHostedDefaults: fixture.defaults.defaults)
                let all = usage.breakdown()
                XCTAssertEqual(sum(all.total), try oracle(fixture, parts, [])[[]] ?? Sum(), "\(range)")
                for outer in UsageDrilldownUsage.dimensions {
                    let expected = try oracle(fixture, parts, [outer.ledgerGrouping])
                    let shown: [(String?, UsageDrilldownAmount)] = outer == .childSession
                        ? all.sessions.map { ($0.key, $0.amount) } : (all.rows[outer] ?? []).map { ($0.key, $0.amount) }
                    XCTAssertEqual(Dictionary(uniqueKeysWithValues: shown.map { ([$0.0 ?? ""], sum($0.1)) }), expected, "\(range) \(outer)")
                    // Opened: by every other dimension, and the sessions.
                    for inner in UsageDrilldownUsage.dimensions where inner != outer {
                        // One oracle query answers a pair both ways round.
                        let known = pairs[[inner, outer]].map { Dictionary(uniqueKeysWithValues: $0.map { ([$0.key[1], $0.key[0]], $0.value) }) }
                        let pair = try known ?? oracle(fixture, parts, [outer.ledgerGrouping, inner.ledgerGrouping])
                        pairs[[outer, inner]] = pair
                        for (key, amount) in shown.prefix(6) {
                            let opened = usage.breakdown(Filter([Step(outer, key)]))
                            XCTAssertEqual(opened.total, amount, "\(range) \(outer) \(key ?? "none")")
                            let rows: [(String?, UsageDrilldownAmount)] = inner == .childSession
                                ? opened.sessions.map { ($0.key, $0.amount) } : (opened.rows[inner] ?? []).map { ($0.key, $0.amount) }
                            XCTAssertEqual(Dictionary(uniqueKeysWithValues: rows.map { ($0.0 ?? "", sum($0.1)) }),
                                           Dictionary(uniqueKeysWithValues: pair.filter { $0.key[0] == key ?? "" }.map { ($0.key[1], $0.value) }),
                                           "\(range) \(outer)=\(key ?? "none") by \(inner)")
                        }
                    }
                }
            }
        }
    }

    func testBillingScopesCountTheirClassesAndSessionCountsAreDistinct() throws {
        let fixture = try Fixture(seed: 213, bigDayFacts: 120)
        defer { fixture.remove() }
        let usage = try reader(fixture).read(.allTime, now: Fixture.now, selfHostedDefaults: fixture.defaults.defaults)
        let both = usage.breakdown(), api = usage.breakdown(scope: .api), plan = usage.breakdown(scope: .subscription)
        XCTAssertEqual(Set(both.classes.keys), Set(BillingClass.allCases))
        XCTAssertEqual(api.total, both.classes[.meteredAPI])
        XCTAssertEqual(plan.total, both.classes[.subscriptionIncluded])
        XCTAssertEqual(both.classes.values.reduce(into: .zero) { $0 += $1 }, both.total)
        for dimension in UsageDrilldownUsage.dimensions where dimension != .childSession {
            for row in both.rows[dimension] ?? [] {
                let opened = usage.breakdown(Filter([Step(dimension, row.key)]))
                XCTAssertEqual(row.sessions, opened.sessions.filter { $0.key != nil }.count, "\(dimension) \(row.key ?? "none")")
            }
        }
    }

    // MARK: A ledger a person can check by hand

    /// Two machines, one shared project, an unpriced model, an Antigravity
    /// lane with no billing type, an old weekly-only week and helpers.
    private struct Hand {
        let root: URL
        let path: String
        let defaults: IsolatedDefaults
        static let now = ISO8601DateFormatter().date(from: "2026-11-12T14:00:00Z")!

        init(_ facts: [UsageLedgerFact]) throws {
            root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).resolvingSymlinksInPath()
                .appendingPathComponent("vz211-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            path = root.appendingPathComponent("usage-ledger.db").path
            defaults = IsolatedDefaults("vz211")
            let store = try UsageLedgerStore(path: path, selfHostedDefaults: defaults.defaults)
            defer { store.close() }
            _ = try store.adoptLocalInstallation(proposedInstallationID: "here", machineID: "machine-here", createdAtMs: 1)
            try store.registerInstallation(installationID: "there", machineID: "machine-there", createdAtMs: 1)
            // These fixture names stand for repositories known to the scanner.
            // Raw CLI folder names on their own do not establish a project.
            for key in Set(facts.compactMap(\.projectID).map { $0.lowercased() }) {
                try store.writeMetadata(key: "git_project." + key, value: key)
            }
            for start in stride(from: 0, to: facts.count, by: 500) { _ = try store.apply(facts: Array(facts[start..<min(facts.count, start + 500)])) }
        }

        func remove() { defaults.remove(); try? FileManager.default.removeItem(at: root) }

        func read(_ range: UsageDrilldownRange, maximumCells: Int? = nil) throws -> UsageDrilldownUsage {
            var reader = UsageDrilldownReader(ledgerPath: path, measurementSources: UsageLedgerMeasurementSources.supported)
            reader.projectAssignments = [:]
            reader.projectGroups = [:]
            if let maximumCells { reader.maximumCells = maximumCells }
            return try reader.read(range, now: Self.now, selfHostedDefaults: defaults.defaults)
        }
    }

    private static let claude = CLILedgerMeasurementSource.all.first { $0 != CLILedgerMeasurementSource.codexCLI }!

    private func fact(_ id: String, day: String, tokens: Int64, source: String = claude, harness: UsageHarness = .claudeCode,
                      on installation: String = "here", profile: String? = nil, project: String? = nil, session: String? = nil, parent: String? = nil,
                      provider: String = "anthropic", model: String = "claude-sonnet-4-5", billing: BillingClass = .subscriptionIncluded,
                      money: Int64? = 1_000_000) throws -> UsageLedgerFact {
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 43_200_000
        return UsageLedgerFact(
            installationID: installation, measurementSource: source, sourceEventID: id, sourceRevision: 0, harness: harness,
            profileID: profile, projectID: project, parentSessionID: parent, childSessionID: session, provider: provider, model: model,
            billingClass: billing, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
            counts: UsageLedgerCounts(totalTokens: tokens),
            money: try money.map { [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: try MicroUSD($0))] } ?? [],
            sourceAtMs: at, observedAtMs: at)
    }

    private func week(_ id: String, _ key: String, tokens: Int64) throws -> UsageLedgerFact {
        let lane = UsageLedgerLegacyLane.allCases.first { $0.harness == .claudeCode }!
        let at = Int64(AccountingCalendar.mondayStart(forWeekKey: key)!.timeIntervalSince1970 * 1000)
        return UsageLedgerFact(installationID: "here", measurementSource: lane.measurementSource, sourceEventID: id, sourceRevision: 0,
                               harness: lane.harness, provider: lane.providerLabel, model: "unknown", billingClass: lane.billingClass,
                               quality: .estimated, periodGrain: .week, weekKey: key, counts: UsageLedgerCounts(totalTokens: tokens),
                               money: [], sourceAtMs: at, observedAtMs: at)
    }

    private func page(_ usage: UsageDrilldownUsage, _ filter: Filter = .init(), scope: UsageBillingScope = .both,
                      directory: [UsageReportDashboard.SessionDirectoryEntry] = []) -> UsageDrilldownPage {
        let labels = UsageDrilldownLabels(usage: usage, directory: directory, machines: ["machine-here": "Studio", "machine-there": "Laptop"])
        return UsageDrilldownPage(usage: usage, labels: labels, filter: filter, scope: scope)
    }

    private func rows(_ page: UsageDrilldownPage, _ dimension: UsageReportDimension) -> [UsageDrilldownRow] {
        page.sections.first { $0.dimension == dimension }?.rows ?? []
    }

    private func chart(_ dimension: DesktopUsageAnalytics.Dimension? = nil, _ key: String? = nil,
                       machine: String? = nil, tool: String? = nil, profile: String? = nil, project: String? = nil,
                       model: String? = nil, weeks: Bool = false) -> UsageDrilldownRange {
        .analytics(.init(fromDay: "2026-11-02", toDay: "2026-11-08", accountingZone: "UTC", range: .sevenDays,
                         includesWeeklyTotals: weeks, dimension: dimension, key: key, label: "Series",
                         machine: machine, machineLabel: nil, tool: tool, profile: profile, project: project, model: model))
    }

    func testSpokenDigitsAndPunctuationFindProjectsModelsAndSessionsWithoutCombiningTotals() throws {
        let hand = try Hand([
            fact("a", day: "2026-11-04", tokens: 23, project: "three-doodle", session: "s1", model: "claude-haiku-4-5"),
            fact("b", day: "2026-11-04", tokens: 17, project: "Audio-Hub", session: "s2"),
            fact("c", day: "2026-11-04", tokens: 13, project: "AudioHub", session: "s3")
        ])
        defer { hand.remove() }
        let result = page(try hand.read(.allTime))
        let projects = try XCTUnwrap(result.sections.first { $0.dimension == .project })
        XCTAssertEqual(projects.matching("3Doodle").map(\.amount.tokens), [23])
        XCTAssertEqual(projects.matching("audiohub").map(\.amount.tokens), [17, 13])
        XCTAssertEqual(projects.matching("audio-hub").map(\.amount.tokens), [17, 13])
        let sessions = try XCTUnwrap(result.sections.first { $0.dimension == .childSession })
        XCTAssertEqual(sessions.matching("3doodle haiku4.5").map(\.amount.tokens), [23])
        XCTAssertTrue(sessions.matching("3doodle haiku5.5").isEmpty)
    }

    func testChartFollowsRowAndAllFiltersBeforeSessionCap() throws {
        let source = HermesLedgerMeasurementSource.all[0]
        let hand = try Hand([
            fact("1", day: "2026-11-01", tokens: 200, on: "there", project: "atlas", session: "early", model: "mystery-rare"),
            fact("2", day: "2026-11-03", tokens: 100, on: "there", project: "atlas", session: "common"),
            fact("3", day: "2026-11-08", tokens: 3, on: "there", project: "Atlas", session: "match", model: "mystery-rare", money: nil),
            fact("4", day: "2026-11-04", tokens: 40, project: "atlas", session: "other-device", model: "mystery-rare"),
            fact("5", day: "2026-11-04", tokens: 11, on: "there", project: "beta", session: "other-repo", model: "mystery-rare"),
            fact("6", day: "2026-11-04", tokens: 15, source: source, harness: .hermes, on: "there", profile: "demo", project: "atlas",
                 session: "other-tool", provider: "openai", model: "mystery-rare", billing: .unknown),
            fact("7", day: "2026-11-09", tokens: 500, on: "there", project: "atlas", session: "late", model: "mystery-rare"),
        ])
        defer { hand.remove() }
        let machine = ReadOnlyPseudonym.machine("machine-there")
        let tool = UsageHistoryLabels.tool(UsageHarness.claudeCode.rawValue).key
        let project = ReadOnlyPseudonym.make("project", raw: "atlas")
        let model = UsageHistoryLabels.model("mystery-rare").key
        let selected = try hand.read(chart(.model, model, machine: machine, tool: tool, project: project), maximumCells: 1)
        XCTAssertEqual(selected.breakdown().total.tokens, 3)
        XCTAssertEqual(selected.breakdown().total.unpricedRecords, 1)
        XCTAssertEqual(selected.keys(.childSession), ["match"])
        XCTAssertEqual(try hand.read(chart(.machine, machine, model: model)).breakdown().total.tokens, 29)
        XCTAssertEqual(try hand.read(chart(.tool, tool, model: model)).breakdown().total.tokens, 54)
        XCTAssertEqual(try hand.read(chart(.provider, UsageHistoryLabels.provider("openai").key)).breakdown().total.tokens, 15)
        XCTAssertEqual(try hand.read(chart(.billing, UsageHistoryLabels.billing(BillingClass.unknown.rawValue).key)).breakdown().total.tokens, 15)
        XCTAssertEqual(try hand.read(chart(profile: ReadOnlyPseudonym.make("scope", raw: "demo"))).breakdown().total.tokens, 15)
        XCTAssertTrue(try hand.read(chart(.model, "not-a-key")).breakdown().total.isEmpty)
        XCTAssertEqual(try hand.read(chart()).breakdown().total.tokens, 169)
    }

    func testChartIncludesOnlyEligibleWholeWeeksAndFoldsPrivatePeerNames() throws {
        let source = HermesLedgerMeasurementSource.all[0]
        let hand = try Hand([
            week("w", "2026-W45", tokens: 250),
            fact("a", day: "2026-11-02", tokens: 11, source: source, harness: .hermes, on: "there",
                 profile: "pu2-" + String(repeating: "a", count: 64), session: "first"),
            fact("b", day: "2026-11-02", tokens: 12, source: source, harness: .hermes, on: "there",
                 profile: "pu2-" + String(repeating: "b", count: 64), session: "second"),
            fact("c", day: "2026-11-02", tokens: 13, source: source, harness: .hermes, profile: "team", session: "third")
        ])
        defer { hand.remove() }
        XCTAssertEqual(try hand.read(chart()).breakdown().total.tokens, 36)
        XCTAssertEqual(try hand.read(chart(weeks: true)).breakdown().total.tokens, 286)
        let privateKey = ReadOnlyPseudonym.make("scope", raw: UsageHistoryDocument.otherMachineFold)
        let result = try hand.read(chart(profile: privateKey)).breakdown()
        XCTAssertEqual(result.total.tokens, 23)
        XCTAssertEqual(result.sessions.count, 2)
        var reader = UsageDrilldownReader(ledgerPath: hand.path, measurementSources: UsageLedgerMeasurementSources.supported)
        reader.combinePrivateNames = true
        let usage = try reader.read(chart(), now: Hand.now, selfHostedDefaults: hand.defaults.defaults)
        let displayed = page(usage)
        XCTAssertEqual(rows(displayed, .profile).count, 2, "one named and one private profile")
        let peer = try XCTUnwrap(rows(displayed, .profile).first { $0.title == UsageHistoryDocument.otherMachineLabel })
        let sessions = rows(page(usage, Filter().opening(peer.step)), .childSession)
        XCTAssertEqual(sessions.map(\.amount.tokens).reduce(0, +), 23)
        XCTAssertEqual(Set(sessions.map(\.title)).count, 2)
        for row in sessions {
            XCTAssertNotNil(row.dates)
            XCTAssertFalse(row.title.contains("Nov"))
            XCTAssertFalse((row.title + row.detail + row.searchText).contains("aaaa"))
        }
    }

    func testWhoUsedARareModelIsOneClickAwayWithHonestPrices() throws {
        let antigravity = AntigravityRoots.measurementSources[0]
        let hand = try Hand([
            fact("1", day: "2026-11-02", tokens: 100, project: "atlas", session: "s1"),
            fact("2", day: "2026-11-03", tokens: 40, on: "there", project: "Atlas", session: "s2", model: "claude-opus-4-1", money: nil),
            fact("3", day: "2026-11-04", tokens: 7, source: antigravity, harness: .antigravity, project: "atlas", session: "s3",
                 provider: "google", model: "mystery-rare", billing: .unknown, money: nil),
            fact("4", day: "2026-11-04", tokens: 5, session: "s1", parent: nil, model: "claude-opus-4-1"),
        ])
        defer { hand.remove() }
        let usage = try hand.read(.period(XCTUnwrap(.containing(Hand.now, grain: .month))))
        let all = page(usage)
        // Every tool with usage is listed, Antigravity included.
        XCTAssertEqual(rows(all, .harness).map(\.title), ["Claude Code", "Antigravity"])
        XCTAssertEqual(rows(all, .harness).last?.priceText, "no price")
        XCTAssertEqual(all.breakdown.classes[.unknown]?.tokens, 7)
        // One project, two machines, whatever the spelling; partly priced.
        let project = try XCTUnwrap(rows(all, .project).first)
        XCTAssertEqual(project.amount.tokens, 147)
        XCTAssertEqual(project.amount.unpricedRecords, 2)
        XCTAssertEqual(project.priceText, "$1.00+")
        XCTAssertEqual([999, 8_000, 12_300, 4_500_000].map(UsageDrilldownText.tokens), ["999", "8,000", "12K", "4.5M"])
        XCTAssertEqual([900, 10_000, 12_340_000, 1_234_567_890].map(UsageDrilldownText.usd), ["<$0.01", "$0.01", "$12.34", "$1,235"])
        XCTAssertEqual(project.detail, "3 sessions")
        XCTAssertEqual(rows(all, .project).last?.title.isEmpty, false)
        XCTAssertEqual(rows(all, .project).count, 2, "usage without a project closes the list")
        // The rare model: tool, machine, project and session in one step.
        let rare = page(usage, .init(model: "mystery-rare"))
        XCTAssertEqual(rare.breakdown.total.tokens, 7)
        XCTAssertEqual(rows(rare, .harness).map(\.title), ["Antigravity"])
        XCTAssertEqual(rows(rare, .machine).map(\.title), ["Studio"])
        XCTAssertEqual(rows(rare, .project).map(\.step.key), ["atlas"])
        XCTAssertEqual(rows(rare, .childSession).map(\.step.key), ["s3"])
        XCTAssertTrue(rows(rare, .model).isEmpty, "an opened dimension is not broken down by itself")
        XCTAssertTrue(rows(rare, .profile).isEmpty, "nothing here has a profile")
        // The project on each machine adds up to the project.
        let atlas = page(usage, .init(project: "ATLAS"))
        XCTAssertEqual(rows(atlas, .machine).map { [$0.title, $0.tokensText] }, [["Studio", "107"], ["Laptop", "40"]])
        XCTAssertEqual(atlas.breakdown.total, project.amount)
        // Subscription only: the unclassified tool is not there.
        XCTAssertEqual(rows(page(usage, scope: .subscription), .harness).map(\.title), ["Claude Code"])
        // Unset values can be opened too; a value with no usage is empty, not everything.
        XCTAssertEqual(page(usage, .init(project: "")).breakdown.total.tokens, 5)
        XCTAssertTrue(page(usage, .init(model: "never-used")).breakdown.total.isEmpty)
        XCTAssertTrue(usage.breakdown(.init(provider: "openai-codex")).total.isEmpty)
    }

    /// The headline and split of dates or all time follow the report's rules.
    func testRangeHeadlineEqualsTheReportsOwnDetails() throws {
        let fixture = try Fixture(seed: 214, bigDayFacts: 120)
        defer { fixture.remove() }
        // A day report composes no weekly totals, as its own details read.
        let day = try UsageReportPeriod.day(fixture.bigDay)
        for scope in UsageBillingScope.allCases {
            let own = try UsageLedgerRollupControl.$settings.withValue(.init(fixture.defaults.defaults)) {
                try UsageReportDetailSource(ledgerPath: fixture.path, measurementSources: Fixture.sources)
                    .read(period: day, scope: scope, includeBreakdowns: true, projectAssignments: Fixture.assignments,
                          projectGroups: Fixture.groups, selfHostedDefaults: fixture.defaults.defaults)
            }
            let mine = try reader(fixture).read(.period(day), now: Fixture.now, selfHostedDefaults: fixture.defaults.defaults).reportDetails(scope: scope)
            XCTAssertEqual(UsageReportDashboard.summary(details: mine, scope: scope), UsageReportDashboard.summary(details: own, scope: scope))
            XCTAssertEqual(UsageReportDashboard.billingSplit(classTotals: mine.classTotals, scope: scope),
                           UsageReportDashboard.billingSplit(classTotals: own.classTotals, scope: scope))
            XCTAssertEqual(mine.unknownShares.mapValues { $0.map(\.tokens).reduce(0, +) }, own.unknownShares.mapValues { $0.map(\.tokens).reduce(0, +) })
        }
    }

    func testAPathIsCountedButNeverShown() throws {
        let hand = try Hand([fact("1", day: "2026-11-02", tokens: 100, source: HermesLedgerMeasurementSource.all[0], harness: .hermes,
                                  profile: "/srv/accounts/folder", session: "s", model: "/srv/models/secret")])
        defer { hand.remove() }
        let shown = page(try hand.read(.allTime))
        XCTAssertEqual(rows(shown, .profile).first?.amount.tokens, 100)
        for row in shown.sections.flatMap(\.rows) { XCTAssertFalse((row.title + row.detail + row.searchText).contains("srv"), row.title) }
    }

    func testAllTimeCountsYearsOnceAndArbitraryDatesOnlyWholeWeeks() throws {
        // 2025-01-06 is the Monday of 2025-W02: about 22 months, two parts.
        var facts = [try week("w1", "2025-W02", tokens: 1_000), try week("w2", "2025-W03", tokens: 2_000)]
        // W03 also has a day of the same tool: its weekly total never counts.
        facts.append(try fact("d0", day: "2025-01-15", tokens: 3, project: "atlas", session: "long"))
        var day = "2025-01-20", expected: Int64 = 1_003
        while day <= "2026-11-12" {
            facts.append(try fact("d-\(day)", day: day, tokens: 10, project: "atlas", session: "long"))
            expected += 10
            day = AccountingCalendar.dayKey(day, shiftedByDays: 1)!
        }
        let hand = try Hand(facts)
        defer { hand.remove() }
        let all = try hand.read(.allTime)
        XCTAssertEqual(Int64(all.breakdown().total.tokens), expected)
        XCTAssertEqual([all.fromDay, all.toDay], ["2025-01-06", "2026-11-12"])
        let project = all.breakdown(.init(project: "atlas"))
        XCTAssertEqual(Int64(project.total.tokens), expected - 1_000)
        XCTAssertEqual(project.sessions.count, 1, "a session across both parts is one session")
        XCTAssertEqual(try XCTUnwrap(project.sessions.first).amount, project.total)
        // The old week counts when it lies whole inside the dates.
        XCTAssertEqual(try hand.read(.days(from: "2025-01-06", to: "2025-01-12")).breakdown().total.tokens, 1_000)
        XCTAssertEqual(try hand.read(.days(from: "2025-01-07", to: "2025-01-14")).breakdown().total.tokens, 0)
        XCTAssertEqual(try hand.read(.days(from: "2025-01-13", to: "2025-01-21")).breakdown().total.tokens, 23)
        // Reversed or malformed dates are refused, never an empty answer.
        XCTAssertThrowsError(try hand.read(.days(from: "2025-02-01", to: "2025-01-01")))
        XCTAssertThrowsError(try hand.read(.days(from: "yesterday", to: "2025-01-01")))
    }

    func testPartsCoverEveryDayAndWholeWeekOnce() throws {
        for (from, to) in [("2025-01-01", "2026-12-31"), ("2026-11-12", "2026-11-12"), ("2025-01-05", "2026-01-05"), ("2024-12-30", "2025-12-28")] {
            let parts = try UsageDrilldownReader.parts(from: from, to: to)
            XCTAssertEqual(parts.first?.from, from)
            XCTAssertEqual(parts.last?.to, to)
            for (previous, next) in zip(parts, parts.dropFirst()) { XCTAssertEqual(AccountingCalendar.dayKey(previous.to, shiftedByDays: 1), next.from) }
            let weeks = parts.flatMap(\.weeks)
            XCTAssertEqual(Set(weeks.map(\.weekKey)).count, weeks.count)
            XCTAssertTrue(weeks.allSatisfy { $0.firstDayKey >= from && $0.lastDayKey <= to })
            let whole = (AccountingCalendar.dayKeyDistance(from: from, to: to)! + 1) / 7
            XCTAssertTrue((whole - 1...whole).contains(weeks.count), "\(from) \(to) \(weeks.count)")
        }
    }

    func testSearchReachesEverySessionAndPagingEndsAtTheLastOne() throws {
        let facts = try (0..<130).map { index -> UsageLedgerFact in
            let day = String(format: "2026-11-%02d", 1 + index % 12)
            return try fact("e\(index)", day: day, tokens: Int64(1_000 - index),
                     project: index == 129 ? "far-away" : "atlas", session: "s\(index)", money: Int64(1_000_000 - index))
        }
        let hand = try Hand(facts)
        defer { hand.remove() }
        let usage = try hand.read(.period(XCTUnwrap(.containing(Hand.now, grain: .month))))
        let directory = [UsageReportDashboard.SessionDirectoryEntry(rawID: "s129", tool: "Claude Code", group: nil, title: "Café résumé parser", startedAt: nil, isDelegated: false)]
        let section = try XCTUnwrap(page(usage, directory: directory).sections.last)
        XCTAssertEqual(section.dimension, .childSession)
        XCTAssertEqual(section.rows.count, 130)
        XCTAssertEqual(section.matching("CAFE resume").map(\.step.key), ["s129"], "the smallest session, on the last page")
        XCTAssertEqual(section.matching("parser far-away").map(\.step.key), ["s129"], "a session is found by its project too")
        XCTAssertEqual(section.matching("laptop").count, 0)
        XCTAssertEqual(section.matching("  ").count, 130)
        XCTAssertFalse(section.rows.contains { $0.title.contains("s12") || $0.detail.contains("s12") }, "no internal ids")
        XCTAssertEqual(Set(section.rows.map(\.title)).count, 130, "same-named sessions stay apart")
        let last = UsageDrilldownPager(count: 130, pageSize: 8, page: 999)
        XCTAssertEqual([last.page, last.range.lowerBound, last.range.upperBound], [16, 128, 130])
        XCTAssertFalse(last.hasNext)
        XCTAssertFalse(UsageDrilldownPager(count: 8, pageSize: 8, page: 0).isNeeded)
        XCTAssertEqual(UsageDrilldownPager(count: 0, pageSize: 8, page: 3).range, 0..<0)
    }

    func testAnOpenedSessionNamesItsHelpersAndTheSessionThatStartedIt() throws {
        let hand = try Hand([
            fact("1", day: "2026-11-02", tokens: 100, project: "atlas", session: "lead"),
            fact("2", day: "2026-11-02", tokens: 30, project: "atlas", session: "helper-a", parent: "lead"),
            fact("3", day: "2026-11-03", tokens: 20, project: "other", session: "helper-b", parent: "lead"),
            fact("4", day: "2026-11-03", tokens: 9, session: "orphan", parent: "gone"),
        ])
        defer { hand.remove() }
        let usage = try hand.read(.allTime)
        let lead = page(usage, .init([Step(.project, "atlas"), Step(.childSession, "lead")]))
        XCTAssertEqual(lead.breakdown.total.tokens, 100, "a helper is a session of its own")
        XCTAssertEqual(lead.started.map(\.step.key), ["helper-a", "helper-b"])
        XCTAssertNil(lead.startedBy)
        XCTAssertFalse(lead.sections.contains { $0.dimension == .childSession })
        XCTAssertEqual(page(usage, .init([Step(.childSession, "helper-b")])).startedBy, Step(.childSession, "lead"))
        XCTAssertNil(page(usage, .init([Step(.childSession, "orphan")])).startedBy, "that session has no usage here")
    }

    func testBeyondTheSessionLimitUsageStillCounts() throws {
        let hand = try Hand((0..<40).map { try fact("e\($0)", day: "2026-11-02", tokens: Int64(100 - $0), project: "p\($0 % 3)", session: "s\($0)") })
        defer { hand.remove() }
        let whole = try hand.read(.allTime).breakdown(), limited = try hand.read(.allTime, maximumCells: 10).breakdown()
        XCTAssertEqual(limited.total, whole.total)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: limited.rows[.project]!.map { ($0.key, $0.amount) }),
                       Dictionary(uniqueKeysWithValues: whole.rows[.project]!.map { ($0.key, $0.amount) }))
        XCTAssertEqual(Set(limited.sessions.map(\.key)), Set((0..<10).map { "s\($0)" }), "the largest are the ones listed")
        XCTAssertEqual(limited.sessions.reduce(into: limited.unlisted) { $0 += $1.amount }, limited.total)
        XCTAssertEqual(whole.unlisted, .zero)
    }

    func testReadingNeverWritesAndStopsWhenCancelled() throws {
        let hand = try Hand([fact("1", day: "2026-11-02", tokens: 100, session: "s")])
        defer { hand.remove() }
        func files() throws -> [String: Data] {
            try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(atPath: hand.root.path).sorted()
                .map { ($0, try Data(contentsOf: hand.root.appendingPathComponent($0))) })
        }
        let before = try files()
        _ = try hand.read(.allTime)
        XCTAssertEqual(try files(), before)
        let reader = UsageDrilldownReader(ledgerPath: hand.path, measurementSources: UsageLedgerMeasurementSources.supported)
        XCTAssertThrowsError(try reader.read(.allTime, isCancelled: { true })) { XCTAssertTrue($0 is CancellationError) }
        let missing = UsageDrilldownReader(ledgerPath: hand.path + "-missing", measurementSources: reader.measurementSources)
        XCTAssertThrowsError(try missing.read(.allTime))
        XCTAssertFalse(FileManager.default.fileExists(atPath: hand.path + "-missing"))
    }
}
