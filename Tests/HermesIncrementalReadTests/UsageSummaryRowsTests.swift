import Foundation
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #241: the usage report summary (the browser page's Usage reports). A
/// section lists its LARGEST rows and adds up the rest, every tool with
/// usage is named, a period with usage outside its total is not complete,
/// and a machine goes out under a name, never its ledger key.
final class UsageSummaryRowsTests: XCTestCase {
    typealias Fixture = UsageLiftFoldFixture
    typealias Review = UsageRollupReviewTests

    private func tokens(_ rows: [UsageReportRow]) -> Int { rows.reduce(0) { $0 + $1.totals.totalTokens } }

    // MARK: Largest rows first, the rest in one sum

    func testASectionListsItsLargestRowsAndAddsUpTheRest() throws {
        let fixture = try Fixture(seed: 0x241A, dayCount: 14, bigDayFacts: 300)
        defer { fixture.remove() }
        let period = try UsageReportPeriod.day(fixture.bigDay)
        let all = try Review.model(fixture, period, maximumRows: UsageLedgerQueryLimits.maximumLimit)
        let cut = try Review.model(fixture, period, maximumRows: 3)
        XCTAssertEqual(cut.overall, all.overall, "a shorter list changes no total")
        XCTAssertEqual(cut.unknownBucket, all.unknownBucket)

        var cutSections = 0
        for whole in all.sections where whole.dimension != .billingClass {
            let listed = try XCTUnwrap(cut.sections.first { $0.dimension == whole.dimension })
            XCTAssertNil(whole.omitted, "\(whole.dimension): the whole read lists every row")
            guard whole.rows.count > 3 else {
                XCTAssertEqual(listed.rows.count, whole.rows.count)
                XCTAssertNil(listed.omitted)
                continue
            }
            cutSections += 1
            let ranked = whole.sortedRows
            XCTAssertEqual(listed.sortedRows.map(\.totals.totalTokens), ranked.prefix(3).map(\.totals.totalTokens),
                           "\(whole.dimension): the three largest rows are the ones listed")
            XCTAssertEqual(Set(listed.rows.map(\.key)), Set(ranked.prefix(3).map(\.key)), "\(whole.dimension)")
            let omitted = try XCTUnwrap(listed.omitted, "\(whole.dimension): what is not listed is added up")
            XCTAssertTrue(listed.truncated)
            XCTAssertTrue(omitted.isComplete)
            XCTAssertEqual(omitted.rowCount, whole.rows.count - 3, "\(whole.dimension)")
            XCTAssertEqual(omitted.totals.totalTokens, tokens(Array(ranked.dropFirst(3))), "\(whole.dimension)")
            XCTAssertEqual(tokens(listed.rows) + omitted.totals.totalTokens, tokens(whole.rows),
                           "\(whole.dimension): listed rows and the rest are the whole dimension")
            XCTAssertEqual(listed.rows.reduce(omitted.totals.factCount) { $0 + $1.totals.factCount },
                           whole.rows.reduce(0) { $0 + $1.totals.factCount }, "\(whole.dimension)")
        }
        XCTAssertGreaterThanOrEqual(cutSections, 3, "control: the fixture has sections longer than the list")

        // Sessions are the long list: a row of the cut read is a row of the
        // whole read, the count covers every session, and nothing is a lower bound.
        let sessions = try XCTUnwrap(cut.sections.first { $0.dimension == .childSession })
        let wholeSessions = try XCTUnwrap(all.sections.first { $0.dimension == .childSession })
        XCTAssertGreaterThan(wholeSessions.rows.count, 20, "control")
        let summary = UsageReportDashboard.summary(model: cut, details: nil)
        XCTAssertEqual(summary.sessions, UsageReportDashboard.summary(model: all, details: nil).sessions)
        XCTAssertEqual(summary.sessions, wholeSessions.rows.filter { $0.key != nil }.count)
        XCTAssertFalse(summary.sessionsIsLowerBound)

        // What is read ABOUT a session is read for the listed ones: a parent
        // link never points from a session with no row, and every listed
        // session has the ledger's own title to fall back on.
        let listedKeys = Set(sessions.rows.compactMap(\.key))
        XCTAssertTrue(Set(cut.sessionParents.keys).isSubset(of: listedKeys))
        for key in listedKeys {
            XCTAssertEqual(cut.sessionParents[key], all.sessionParents[key], "a listed session keeps its parent")
            XCTAssertNotNil(cut.sessionLabelFallbacks[key], "a listed session has a ledger title")
            XCTAssertEqual(cut.sessionLabelFallbacks[key], all.sessionLabelFallbacks[key])
        }
    }

    func testTheRestIsPublishedAndPrintedAsOneRow() throws {
        let fixture = try Fixture(seed: 0x241B, dayCount: 14, bigDayFacts: 300)
        defer { fixture.remove() }
        let cut = try Review.model(fixture, try UsageReportPeriod.day(fixture.bigDay), maximumRows: 3)
        let document = UsageReportBuilder.periodDocument(cut, archivedProfiles: [])
        let sessions = try XCTUnwrap(document.sections.first { $0.dimension == UsageReportDimension.childSession.rawValue })
        let omitted = try XCTUnwrap(sessions.omitted)
        XCTAssertEqual(sessions.rows.count, 3)
        XCTAssertEqual(sessions.rows.map(\.totals.totalTokens), sessions.rows.map(\.totals.totalTokens).sorted(by: >), "largest first")
        XCTAssertEqual(sessions.rows.reduce(omitted.totals.totalTokens) { $0 + $1.totals.totalTokens }, document.totals.totalTokens,
                       "every record of the day has a session, so the list and the rest are the day's total")
        let report = try UsageReportBuilder.build(cut, archivedProfiles: [])
        XCTAssertTrue(report.markdown.contains("| Not listed (\(omitted.rowCount) smaller rows) | \(omitted.totals.totalTokens) |"))
        XCTAssertTrue(report.html.contains("<tr class=\"omitted\"><td>Not listed (\(omitted.rowCount) smaller rows)</td><td>\(omitted.totals.totalTokens)</td>"))
        XCTAssertFalse(report.markdown.contains("truncated at the bounded group limit"), "the rest row replaces the note")
    }

    func testCuttingAnAlreadyCutSectionKeepsOneRunningSum() {
        func row(_ key: String?, _ tokens: Int) -> UsageReportRow {
            UsageReportRow(dimension: .project, key: key, label: key ?? "none",
                           totals: UsageReportTotals(totalTokens: tokens, factCount: 1), measurementSources: ["fixture.source.v1"])
        }
        // Key order is the reverse of size order: a cut in key order keeps the smallest.
        let section = UsageReportSection(dimension: .project, rows: [row("a", 1), row("b", 20), row(nil, 7), row("c", 300), row("d", 4000)], truncated: false)
        let three = section.keepingLargest(3)
        XCTAssertEqual(three.rows.map(\.key), ["d", "c", "b"])
        XCTAssertEqual(three.omitted?.rowCount, 2)
        XCTAssertEqual(three.omitted?.keyedRowCount, 1, "one of the two has no key")
        XCTAssertEqual(three.omitted?.totals.totalTokens, 8)
        XCTAssertEqual(three.omitted?.totals.factCount, 2)
        XCTAssertEqual(three.omitted?.measurementSources, ["fixture.source.v1"])
        XCTAssertEqual(three.omitted?.isComplete, true)
        XCTAssertTrue(three.truncated)
        let one = three.keepingLargest(1)
        XCTAssertEqual(one.rows.map(\.key), ["d"])
        XCTAssertEqual(one.omitted?.rowCount, 4)
        XCTAssertEqual(one.omitted?.keyedRowCount, 3)
        XCTAssertEqual(one.omitted?.totals.totalTokens, 328)
        XCTAssertEqual(section.keepingLargest(5), section, "nothing to leave out, nothing changed")
        // A section the ledger itself bounded: its rest is a lower bound.
        let bounded = UsageReportSection(dimension: .project, rows: section.rows, truncated: true).keepingLargest(2)
        XCTAssertEqual(bounded.omitted?.isComplete, false)
    }

    // MARK: Every tool with usage is listed

    func testEveryToolWithUsageIsListedAlsoWhenItIsOutsideTheTotal() throws {
        let fixture = try Fixture(seed: 0x241C, dayCount: 14, bigDayFacts: 300)
        defer { fixture.remove() }
        let period = try UsageReportPeriod.day(fixture.bigDay)
        let model = try Review.model(fixture, period, maximumRows: 3)
        XCTAssertGreaterThan(model.unknownBucket.factCount, 0, "control: the day has usage with no billing type")
        let store = try fixture.readOnlyStore()
        defer { store.close() }
        let expected = try UsageRollupOracleTests.within(fixture) {
            try store.query(UsageLedgerFilter(grain: .day, periodFrom: fixture.bigDay, periodTo: fixture.bigDay,
                                              measurementSources: Fixture.sources, billingClass: .unknown),
                            grouping: [.harness], limit: 32)
        }
        XCTAssertFalse(expected.aggregates.isEmpty)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: model.unknownBucketTools.map { ($0.key, $0.totals.totalTokens) }),
                       Dictionary(uniqueKeysWithValues: expected.aggregates.map { ($0.groupKey[0], Int($0.counters.totalTokens ?? 0)) }))
        XCTAssertEqual(tokens(model.unknownBucketTools), model.unknownBucket.totalTokens, "the tools are the whole bucket")
        XCTAssertEqual(model.unknownBucketTools.reduce(0) { $0 + $1.totals.factCount }, model.unknownBucket.factCount)
        // Nothing of the bucket enters a section or a total.
        let harness = try XCTUnwrap(model.sections.first { $0.dimension == .harness })
        XCTAssertEqual(tokens(harness.rows) + (harness.omitted?.totals.totalTokens ?? 0), model.overall.totalTokens)
        let document = UsageReportBuilder.periodDocument(model, archivedProfiles: [])
        XCTAssertEqual(document.unknownBucketTools?.map(\.key), model.unknownBucketTools.map(\.key))
        XCTAssertEqual(document.unknownBucketTools?.map(\.totals.totalTokens), model.unknownBucketTools.map(\.totals.totalTokens))
    }

    // MARK: A period with usage outside its total is not complete

    private func period(overall: UsageReportTotals, outside: UsageReportTotals = .zero,
                        downgrade: UsageReportCompleteness? = nil) throws -> UsageReportReadModel {
        UsageReportReadModel(period: try .month("2026-10"), periodStatus: .completed, billing: .init(scope: .both, includesUnknownBucket: true),
                             authority: .additive, measurementSources: ["fixture.source.v1"], overall: overall, unknownBucket: outside,
                             generatedAt: Fixture.now, coverageDowngrade: downgrade)
    }

    func testAPeriodWithUsageOutsideItsTotalIsNeverComplete() throws {
        let counted = UsageReportTotals(totalTokens: 900, factCount: 3, counterCoverage: ["total_tokens": 3])
        let outside = UsageReportTotals(totalTokens: 80, factCount: 2, counterCoverage: ["total_tokens": 2])

        let whole = try period(overall: counted)
        XCTAssertEqual(whole.completeness, .complete)
        XCTAssertEqual(whole.incompleteReasons, [])
        XCTAssertNil(UsageReportBuilder.periodDocument(whole, archivedProfiles: []).coverage.reasons)

        let split = try period(overall: counted, outside: outside)
        XCTAssertEqual(split.completeness, .partial, "usage outside the total: the total is not all of the period")
        XCTAssertEqual(split.incompleteReasons, [UsageReportReadModel.reasonUsageOutsideTotal])
        let document = UsageReportBuilder.periodDocument(split, archivedProfiles: [])
        XCTAssertEqual(document.completeness, "partial")
        XCTAssertEqual(document.coverage.completenessLabel, UsageReportCompleteness.partial.displayName)
        XCTAssertEqual(document.coverage.reasons, [UsageReportReadModel.reasonUsageOutsideTotal])
        XCTAssertEqual(document.totals.totalTokens, 900, "the total itself is unchanged")
        XCTAssertEqual(document.unknownBucket?.totalTokens, 80)
        let report = try UsageReportBuilder.build(split, archivedProfiles: [])
        XCTAssertEqual(report.completeness, .partial)
        XCTAssertTrue(report.markdown.contains("- Completeness: Partial\n  - Some usage has no billing type yet and is outside this total; it is listed separately."))
        XCTAssertTrue(report.markdown.contains("- Tokens outside the totals: 80 in 2 records"))

        // Only usage outside the total: still not an empty period.
        XCTAssertEqual(try period(overall: .zero, outside: outside).completeness, .partial)
        XCTAssertEqual(try period(overall: .zero).completeness, .empty)
        // The other reasons keep their own words, and a downgrade still wins.
        let uncounted = UsageReportTotals(totalTokens: 900, factCount: 3, counterCoverage: ["total_tokens": 2])
        XCTAssertEqual(try period(overall: uncounted, outside: outside).incompleteReasons,
                       [UsageReportReadModel.reasonUncountedTokens, UsageReportReadModel.reasonUsageOutsideTotal])
        XCTAssertEqual(try period(overall: counted, downgrade: .partial).incompleteReasons, [UsageReportReadModel.reasonCoverage])
    }

    // MARK: Machines go out under a name

    func testTheSummaryNamesItsMachinesNeverTheirLedgerKeys() throws {
        let local = "mac-" + String(repeating: "1", count: 32)
        let named = "mac-" + String(repeating: "2", count: 32)
        let unnamedA = "pu2-" + String(repeating: "a", count: 64)
        let unnamedB = "pu2-" + String(repeating: "b", count: 64)
        func machines(_ keys: [(String, Int)]) -> UsageReportSection {
            UsageReportSection(dimension: .machine, rows: keys.map { key, tokens in
                UsageReportRow(dimension: .machine, key: key, label: key, totals: UsageReportTotals(totalTokens: tokens, factCount: 1),
                               measurementSources: ["fixture.source.v1"])
            }, truncated: false)
        }
        var month = try period(overall: UsageReportTotals(totalTokens: 1000, factCount: 4, counterCoverage: ["total_tokens": 4]))
        month.sections = [machines([(local, 400), (named, 300), (unnamedA, 200), (unnamedB, 100)])]
        var day = month
        day.period = try .day("2026-10-31")
        day.sections = [machines([(unnamedB, 60), (local, 40)])]
        var imported = UsageLedgerMachineImport.ImportedMachines()
        imported.labels = [named: "Fixture Studio"]

        let periods = UsageReportMachineNames.namingSummaryPeriods([month, day], imported: imported, localMachineID: local, firstMachineName: nil)
        let monthRows = try XCTUnwrap(periods[0].sections.first).rows
        XCTAssertEqual(monthRows.map(\.label), ["This Mac", "Fixture Studio", "Other machine 1", "Other machine 2"])
        XCTAssertEqual(monthRows.map(\.key), [local, named, unnamedA, unnamedB], "the rows keep their keys")
        XCTAssertEqual(monthRows.map(\.totals), month.sections[0].rows.map(\.totals), "and their numbers")
        // One set of names for every period: a machine is not renumbered in a period that has fewer.
        XCTAssertEqual(try XCTUnwrap(periods[1].sections.first).rows.map(\.label), ["Other machine 2", "This Mac"])

        let built = try UsageSummaryPayloadBuilder.build(periods: periods, generatedAt: Fixture.now)
        for document in built.document.periods {
            for row in document.sections.first(where: { $0.dimension == UsageReportDimension.machine.rawValue })?.rows ?? [] {
                XCTAssertNil(row.label.range(of: "^(mac|pu2)-[0-9a-f]+$", options: .regularExpression), "a machine's ledger key is never its name")
            }
        }
        XCTAssertEqual(built.document.periods.map(\.totals.totalTokens), [1000, 1000])
    }
}
