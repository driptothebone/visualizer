import XCTest
import VisualizerTestSupport
import ClaudeVisualizerCore

/// #224 safety net for the self-hosted configuration cache: a price saved
/// between two reads on ONE ledger connection is the price the second read
/// uses, and two settings suites read in turn each keep their own prices,
/// even when one of them is saved between the other's reads. Uses only API
/// that predates the cache, so it runs (and passes) on the head before it.
final class SelfHostedPriceChange224Tests: XCTestCase {
    private static let day = "2026-11-10"
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    /// A ledger with one routed self-hosted fact: 500 input + 500 output
    /// tokens on `node.local`, so a rate of R USD per million costs R * 1,000 micros.
    private func store(defaults: UserDefaults) throws -> UsageLedgerStore {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
            .resolvingSymlinksInPath().appendingPathComponent("vz224-price-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        roots.append(root)
        let store = try UsageLedgerStore(path: root.appendingPathComponent("usage-ledger.db").path, selfHostedDefaults: defaults)
        _ = try store.adoptLocalInstallation(proposedInstallationID: "local", machineID: "machine", createdAtMs: 1)
        try store.recordSelfHostedRoute(installation: "local", profile: "fixture", session: "lsession", model: "default", endpoint: "http://node.local:8000/v1")
        let at = Int64(AccountingCalendar.date(fromDayKey: Self.day)!.addingTimeInterval(43200).timeIntervalSince1970 * 1000)
        _ = try store.apply(facts: [.init(installationID: "local", measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
            sourceEventID: "local-0", sourceRevision: 1, harness: UsageHarness(rawValue: "hermes")!, profileID: "fixture", parentSessionID: nil,
            childSessionID: "lsession", provider: "self-hosted", model: "default", billingClass: .localSelfHosted,
            quality: .exactSourceRecorded, periodGrain: .day, dayKey: Self.day,
            counts: .init(totalTokens: 1000, inputTokens: 500, outputTokens: 500), money: [], sourceAtMs: at, observedAtMs: 1)])
        return store
    }

    private func save(_ defaults: UserDefaults, name: String, rate: String) throws {
        try SelfHostedModels.save(try SelfHostedModels.Configuration(name: name, prices: [rate, rate, "", ""]),
                                  host: "node.local", detectedModel: "default", defaults: defaults)
    }

    /// (model name, API-equivalent micros) of the one fact, read through the
    /// pricing SQL functions on `store`'s own connection.
    private func priced(_ store: UsageLedgerStore, file: StaticString = #filePath, line: UInt = #line) throws -> (String, Int64) {
        let filter = UsageLedgerFilter(periodFrom: Self.day, periodTo: Self.day,
                                       measurementSources: [HermesLedgerMeasurementSource.sessionModelUsage])
        let rows = try store.query(filter, grouping: [.model], limit: 100).aggregates
        XCTAssertEqual(rows.count, 1, file: file, line: line)
        return ((rows.first?.groupKey.first ?? nil) ?? "", rows.first?.money.subscriptionAPIEquivalent.value ?? -1)
    }

    func testAPriceChangeBetweenTwoReadsOnOneLedgerConnectionUsesTheNewPrice() throws {
        try IsolatedDefaults.with("vz224-one-connection") { defaults in
            let store = try store(defaults: defaults)
            defer { store.close() }
            try save(defaults, name: "Fixture local", rate: "1")
            XCTAssertEqual(try priced(store).1, 1_000)
            XCTAssertEqual(try priced(store).1, 1_000, "an unchanged setting answers the same price")
            try save(defaults, name: "Fixture local", rate: "2")
            XCTAssertEqual(try priced(store).1, 2_000, "the second read on the same connection uses the new price")
            try save(defaults, name: "Renamed local", rate: "2")
            XCTAssertEqual(try priced(store).0, "Renamed local", "a rename alone changes the stored bytes and is read")
            try save(defaults, name: "Renamed local", rate: "1")
            XCTAssertEqual(try priced(store).1, 1_000, "going back to an earlier price reads it again")
            // An outside write of the same key (as `defaults write` would make).
            let outside = try JSONEncoder().encode(["node.local": ["default": try SelfHostedModels.Configuration(name: "Outside", prices: ["3", "3", "", ""])]])
            defaults.set(outside, forKey: SelfHostedModels.defaultsKey)
            XCTAssertEqual(try priced(store).1, 3_000, "a write that bypasses save is read too")
            defaults.removeObject(forKey: SelfHostedModels.defaultsKey)
            XCTAssertEqual(try priced(store).1, 0, "removing the setting leaves the fact unpriced")
        }
    }

    func testTwoSuitesReadInTurnEachKeepTheirOwnPrices() throws {
        try IsolatedDefaults.with("vz224-suite-a") { a in
            try IsolatedDefaults.with("vz224-suite-b") { b in
                try save(a, name: "Model A", rate: "1")
                try save(b, name: "Model B", rate: "7")
                let storeA = try store(defaults: a), storeB = try store(defaults: b)
                defer { storeA.close(); storeB.close() }
                for turn in 1...4 {
                    XCTAssertEqual(SelfHostedModels.configuration(host: "node.local", model: "default", defaults: a)?.prices, ["1", "1", "", ""], "turn \(turn)")
                    XCTAssertEqual(SelfHostedModels.configuration(host: "node.local", model: "default", defaults: b)?.prices, ["7", "7", "", ""], "turn \(turn)")
                    let pricedA = try priced(storeA), pricedB = try priced(storeB)
                    XCTAssertEqual(pricedA.0, "Model A", "turn \(turn)")
                    XCTAssertEqual(pricedA.1, 1_000, "turn \(turn)")
                    XCTAssertEqual(pricedB.0, "Model B", "turn \(turn)")
                    XCTAssertEqual(pricedB.1, 7_000, "turn \(turn)")
                }
            }
        }
    }

    func testASaveInOneSuiteNeverReachesAReadInTheOther() throws {
        try IsolatedDefaults.with("vz224-save-a") { a in
            try IsolatedDefaults.with("vz224-read-b") { b in
                try save(b, name: "Model B", rate: "7")
                let storeA = try store(defaults: a), storeB = try store(defaults: b)
                defer { storeA.close(); storeB.close() }
                for turn in 1...5 {
                    try save(a, name: "Model A", rate: String(turn))
                    let pricedB = try priced(storeB)
                    XCTAssertEqual(pricedB.0, "Model B", "turn \(turn): B never shows A's name")
                    XCTAssertEqual(pricedB.1, 7_000, "turn \(turn): B never uses A's price")
                    XCTAssertEqual(SelfHostedModels.configurations(defaults: b), ["node.local": ["default": try SelfHostedModels.Configuration(name: "Model B", prices: ["7", "7", "", ""])]], "turn \(turn)")
                    let pricedA = try priced(storeA)
                    XCTAssertEqual(pricedA.1, Int64(turn) * 1_000, "turn \(turn): A uses its own new price")
                }
            }
        }
    }
}
