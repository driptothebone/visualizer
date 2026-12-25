import Foundation
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// The sender knows which repositories a session touched. Each viewer
/// chooses its own group and can change that assignment after the import.
final class PeerHermesProjects219Tests: XCTestCase {
    private let source = HermesLedgerMeasurementSource.sessionModelUsage
    private let day = "2026-11-15"
    private let gate = PeerUsageNameGate(projects: ["Compass", "Atlas", "Start", "Account"], refused: ["Account"])
    private var settings: IsolatedDefaults!
    private var defaults: UserDefaults { settings.defaults }
    private var root: URL!
    private var sender: UsageLedgerStore!
    private var viewer: UsageLedgerStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vz219-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        settings = IsolatedDefaults("peer-projects-219")
        sender = try UsageLedgerStore(path: root.appendingPathComponent("sender.db").path, selfHostedDefaults: defaults)
        viewer = try UsageLedgerStore(path: root.appendingPathComponent("viewer.db").path, selfHostedDefaults: defaults)
        _ = try sender.adoptLocalInstallation(proposedInstallationID: "source", machineID: "computer", createdAtMs: 0)
        _ = try viewer.adoptLocalInstallation(proposedInstallationID: "here", machineID: "viewer", createdAtMs: 0)
    }

    override func tearDown() {
        sender?.close()
        viewer?.close()
        if let root { try? FileManager.default.removeItem(at: root) }
        settings?.remove()
        super.tearDown()
    }

    private func add(_ session: String, profile: String = "builder", startsIn: String? = nil, tokens: Int64 = 100) throws {
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 36_000_000
        let fact = UsageLedgerFact(installationID: "source", measurementSource: source, sourceEventID: profile + "-" + session,
            sourceRevision: 0, harness: .hermes, profileID: profile, projectID: startsIn, childSessionID: session,
            provider: "fixture", model: "test", billingClass: .subscriptionIncluded, quality: .exactSourceRecorded,
            periodGrain: .day, dayKey: day, counts: .init(totalTokens: tokens), sourceAtMs: at, observedAtMs: at)
        _ = try sender.apply(facts: [fact])
    }

    private func touched(_ session: String, _ names: [String], profile: String = "builder", installation: String = "source") throws {
        let record = UsageSessionAttribution(installationID: installation, profileID: profile, sessionID: session, repositories: names,
            isSubagent: false, parentSessionID: nil, startedAtMs: nil)
        let value = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        try sender.writeMetadata(key: "session_attribution." + installation + "." + profile + "." + session, value: value)
    }

    @discardableResult
    private func send(_ frozen: PeerUsageFrozenDays, names: Bool, unchanged: Bool = false) throws -> Data {
        let wire = try frozen.publishedWire(store: sender, machineName: nil, shareNames: names, defaults: defaults, nameGate: gate)
        let full = try PeerUsageExchange.document(store: sender, machineName: nil, shareNames: names, defaults: defaults, nameGate: gate)
        XCTAssertEqual(wire.bytes, try PeerUsageExchange.encode(full))
        XCTAssertEqual(wire.bytes, try PeerUsageExchange.projectedWire(wire.bytes))
        let decoded = try PeerUsageExchange.decode(wire.bytes, canonical: true)
        let receipt = PeerUsageExchange.importReceipt(body: wire.bytes, store: viewer, localMachineID: "viewer", nowMs: 1000)
        if !decoded.hermesProjects.isEmpty { XCTAssertEqual(receipt.projectNames, .received) }
        let result = receipt.result
        let label = UsageLedgerMachineImport.liveDefaultLabel
        XCTAssertEqual(result, unchanged ? .unchanged(label: label) : .imported(factCount: decoded.facts.count, label: label))
        return wire.bytes
    }

    private func totals(_ store: UsageLedgerStore, assigned: Bool = true, members: Bool = true) throws -> [String: Int64] {
        var filter = UsageLedgerFilter(periodFrom: day, periodTo: day, measurementSources: [source])
        filter.projectAssignments = assigned ? ["builder": "Group"] : [:]
        filter.projectGroups = ["Group": ["Atlas", "Compass"]]
        filter.projectMemberBreakdown = members
        let rows = try store.query(filter, grouping: [.project], limit: 20).aggregates
        // A member split has no repository key for a session with no
        // assignment. The top-level report gives that row its own key.
        return Dictionary(uniqueKeysWithValues: rows.map {
            ($0.groupKey[0] ?? "<unallocated>", $0.counters.totalTokens ?? 0)
        })
    }

    func testSameSplitAndStartingRepoOnBothSidesAndInChartDetails() throws {
        // The folder the session started in is a repository the sender found.
        try sender.recordRepositoriesForTesting(["Start"])
        try add("mixed")
        try add("own", tokens: 18)
        try add("root", startsIn: "Start", tokens: 72)
        try touched("mixed", ["Compass", "Atlas"])
        try touched("root", ["Compass"])
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let data = try send(frozen, names: true)
        let noProject = UsageProjectAssignments.noProjectPrefix
        XCTAssertEqual(try totals(viewer), try totals(sender))
        XCTAssertEqual(try totals(viewer), ["compass": 50, "atlas": 50, "start": 72, "<unallocated>": 18])
        XCTAssertEqual(try totals(viewer, assigned: false), ["<unallocated>": 118, "start": 72])
        XCTAssertEqual(try totals(viewer, members: false), ["group": 100, "start": 72, noProject: 18])
        var reader = UsageDrilldownReader(ledgerPath: viewer.path, measurementSources: [source])
        reader.projectAssignments = ["builder": "Group"]
        reader.projectGroups = ["Group": ["Atlas", "Compass"]]
        let request = DesktopUsageAnalytics.DrilldownRequest(fromDay: day, toDay: day, accountingZone: "UTC",
            range: .all, includesWeeklyTotals: false, dimension: nil, key: nil, label: "Compass", machine: nil, machineLabel: nil,
            tool: nil, profile: nil, project: ReadOnlyPseudonym.make("project", raw: "compass"), model: nil)
        let detail = try reader.read(.analytics(request), selfHostedDefaults: defaults).breakdown()
        XCTAssertEqual(detail.total.tokens, 50)
        XCTAssertEqual(detail.sessions.count, 1)
        XCTAssertEqual(try send(frozen, names: true, unchanged: true), data)
        XCTAssertEqual(try viewer.hermesAttributionMetadata().count, 1)
    }

    func testMetadataOnlyChangeAndTurningNamesOffReplaceTheEvidence() throws {
        try add("mixed")
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let first = try send(frozen, names: true)
        XCTAssertEqual(try totals(viewer, members: false), [UsageProjectAssignments.noProjectPrefix: 100])
        let parts = frozen.counts.partsBuilt
        try touched("mixed", ["Atlas"])
        XCTAssertNotEqual(try send(frozen, names: true), first)
        XCTAssertEqual(try totals(viewer), ["atlas": 100])
        try touched("mixed", ["Compass"])
        try send(frozen, names: true)
        XCTAssertEqual(try totals(viewer), ["compass": 100])
        XCTAssertEqual(frozen.counts.partsBuilt, parts)
        XCTAssertEqual(frozen.counts.fallbacks, 0)
        let hidden = try send(frozen, names: false)
        XCTAssertTrue(try PeerUsageExchange.decode(hidden).hermesProjects.isEmpty)
        XCTAssertTrue(try viewer.hermesAttributionMetadata().isEmpty)
        XCTAssertEqual(try totals(viewer, members: false), [UsageProjectAssignments.noProjectPrefix: 100])
        try send(frozen, names: true)
        try touched("mixed", [])
        XCTAssertEqual(try send(frozen, names: true), first)
        XCTAssertTrue(try viewer.hermesAttributionMetadata().isEmpty)
    }

    func testNoPartialSplitForWithheldNamesAndNoEvidenceFromOtherInstallationsOrProfiles() throws {
        try add("private-id")
        try add("refused", profile: "Account")
        try touched("refused", ["Atlas"], profile: "Account")
        try touched("private-id", ["Compass"], profile: "other")
        try touched("private-id", ["Compass"], installation: "elsewhere")
        try touched("absent", ["Compass"])
        for refused in ["Account", "Unconfirmed", "something/path", "0123456789abcdef"] {
            try touched("private-id", ["Atlas", refused])
            let document = try PeerUsageExchange.document(store: sender, machineName: nil, shareNames: true, defaults: defaults, nameGate: gate)
            XCTAssertTrue(document.hermesProjects.isEmpty)
        }
        try touched("private-id", ["Atlas"])
        let closed = try PeerUsageExchange.document(store: sender, machineName: nil, shareNames: false, defaults: defaults, nameGate: gate)
        XCTAssertTrue(closed.hermesProjects.isEmpty)
        let wire = try send(PeerUsageFrozenDays(recheck: { .off }), names: true)
        let json = try PeerUsageExchange.inflateForTesting(wire, limit: PeerUsageExchange.maximumDocumentBytes)
        let text = String(decoding: json, as: UTF8.self)
        for secret in ["private-id", "Account", "Unconfirmed", "elsewhere", "Compass"] {
            XCTAssertFalse(text.contains(secret))
        }
        let document = try PeerUsageExchange.decode(wire)
        XCTAssertEqual(document.hermesProjects.count, 1)
        let key = try XCTUnwrap(document.hermesProjects.keys.first)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        for payload in [[key: ["Atlas", "relative/path"]], ["unknown": ["Atlas"]], [key: ["Atlas", "Atlas"]]] {
            raw["hermesProjects"] = payload
            let altered = try PeerUsageExchange.compressedWire(JSONSerialization.data(withJSONObject: raw, options: .sortedKeys))
            XCTAssertThrowsError(try PeerUsageExchange.decode(altered, canonical: true))
            let projected = try PeerUsageExchange.projectedWire(altered)
            XCTAssertTrue(try PeerUsageExchange.decode(projected).hermesProjects.isEmpty)
        }
    }
}
