import ClaudeVisualizerCore
import Foundation
import VisualizerCollectorKit
import XCTest

/// #167: the ledger fixtures' clock. `UsageFixtureHome` used to default to
/// `Date()`, and its samples reach back up to an hour. A run in the first
/// half hour after New York midnight therefore put one fixture's samples on two
/// accounting days: the ledger split them (11 facts instead of 7, the
/// provider-reported $0.0125 as two day shares), and two fixtures made a few
/// seconds apart split differently, so a test and its control disagreed.
/// The default is now one fixed noon; a test that names its own clock still
/// gets exactly that clock, day boundary included.
final class LinuxFixtureClockTests: XCTestCase {
    private static let machineID = UsageLedgerMachineIdentity.machineID(platformUUID: "linux-collector-fixture")
    private static let installationID = HermesLedgerInstallationIdentity.installationID(machineID: machineID)
    private static let fixtureDay = "2026-11-14"

    private var fixtures: [UsageFixtureHome] = []

    override func tearDown() {
        fixtures.forEach { $0.remove() }
        fixtures = []
        super.tearDown()
    }

    /// All four tools, as `CollectorUsageLedgerTests.fullHome` writes them.
    private func fullHome(now: Date? = nil) throws -> UsageFixtureHome {
        let fixture = try now.map { try UsageFixtureHome(now: $0) } ?? UsageFixtureHome()
        fixtures.append(fixture)
        try fixture.writeClaude()
        try fixture.writeCodex()
        try fixture.writeHermes(profile: "alpha")
        try fixture.writeOpenCode()
        return fixture
    }

    /// One collector round at the fixture's own clock, then the facts the
    /// ledger holds, read the way the publisher reads them.
    private func facts(_ fixture: UsageFixtureHome, file: StaticString = #filePath,
                       line: UInt = #line) throws -> [UsageLedgerFact] {
        let ledger = CollectorUsageLedger(.init(dataDirectory: fixture.dataDirectory, environment: fixture.environment,
                                                homeURL: fixture.home, machineID: Self.machineID,
                                                proposedInstallationID: Self.installationID,
                                                machineName: "linux-fixture"))
        let outcome = ledger.runRound(now: fixture.now)
        XCTAssertNil(outcome.ledgerFailure, file: file, line: line)
        XCTAssertEqual(outcome.readySources, ["hermes:alpha", "opencode"], file: file, line: line)
        let store = try UsageLedgerStore.openReadOnly(path: ledger.ledgerURL.path)
        defer { store.close() }
        return try PeerUsageExchange.document(store: store, machineName: nil, shareNames: false).facts
    }

    private func reportedCost(_ facts: [UsageLedgerFact]) -> [Int64] {
        facts.filter { $0.provider == "openrouter" }.flatMap { $0.money.map(\.amount.value) }.sorted()
    }

    private func newYorkTime(_ date: Date) -> [Int] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = AccountingCalendar.timeZone
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        return [parts.hour ?? -1, parts.minute ?? -1, parts.second ?? -1]
    }

    // MARK: The default clock

    func testDefaultClockIsOneFixedAccountingNoonForEveryFixture() throws {
        let first = try UsageFixtureHome()
        fixtures.append(first)
        Thread.sleep(forTimeInterval: 0.05)
        let second = try UsageFixtureHome()
        fixtures.append(second)

        XCTAssertEqual(first.now, UsageFixtureHome.defaultNow)
        XCTAssertEqual(second.now, first.now, "fixtures made apart share one clock, whatever the wall clock says")
        XCTAssertEqual(AccountingCalendar.dayKey(for: first.now), Self.fixtureDay)
        XCTAssertEqual(newYorkTime(first.now), [12, 0, 0])

        // The furthest sample back (OpenCode's session, an hour) and the
        // furthest round on (LinuxSettledWorkTests, two hours) stay on that day.
        let offsets: [TimeInterval] = [-3_600, -1_800, -900, -300, 0, 180, 2 * 3_600]
        for offset in offsets {
            XCTAssertEqual(AccountingCalendar.dayKey(for: first.now.addingTimeInterval(offset)), Self.fixtureDay,
                           "offset \(offset) s")
        }
    }

    func testDefaultClockKeepsEveryFactOnOneDay() throws {
        let facts = try facts(try fullHome())
        XCTAssertEqual(facts.count, 7)
        XCTAssertEqual(Set(facts.compactMap(\.dayKey)), [Self.fixtureDay])
        XCTAssertEqual(reportedCost(facts), [12_500], "the provider-reported $0.0125, whole")
    }

    // MARK: A clock a test names

    func testANamedClockJustBeforeMidnightIsKeptAndStaysOnItsDay() throws {
        let midnight = try XCTUnwrap(AccountingCalendar.date(fromDayKey: "2026-11-15"))
        let preMidnight = midnight.addingTimeInterval(-30)
        let fixture = try fullHome(now: preMidnight)
        XCTAssertEqual(fixture.now, preMidnight)
        XCTAssertEqual(newYorkTime(fixture.now), [23, 59, 30])

        let facts = try facts(fixture)
        XCTAssertEqual(facts.count, 7, "every sample is before the clock, so before midnight")
        XCTAssertEqual(Set(facts.compactMap(\.dayKey)), [Self.fixtureDay])
        XCTAssertEqual(reportedCost(facts), [12_500])
    }

    /// The #167 failure, reproduced on purpose through the injection seam: a
    /// clock ten minutes after midnight puts the samples on both days, and the
    /// lanes split them there. Explicit boundary tests depend on this staying
    /// possible.
    func testANamedClockJustAfterMidnightReachesTheLanesAcrossTheBoundary() throws {
        let midnight = try XCTUnwrap(AccountingCalendar.date(fromDayKey: "2026-11-15"))
        let fixture = try fullHome(now: midnight.addingTimeInterval(600))
        XCTAssertEqual(newYorkTime(fixture.now), [0, 10, 0])

        let facts = try facts(fixture)
        XCTAssertEqual(Set(facts.compactMap(\.dayKey)), [Self.fixtureDay, "2026-11-15"])
        XCTAssertGreaterThan(facts.count, 7, "facts split by accounting day")
        let cost = reportedCost(facts)
        XCTAssertEqual(cost.count, 2, "the reported cost is shared between the two days")
        XCTAssertEqual(cost.reduce(0, +), 12_500, "and none of it is lost")
    }
}
