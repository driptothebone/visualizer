import XCTest
@testable import ClaudeVisualizerCore
@testable import VisualizerCollectorKit

/// #205 fix round 1, finding 2 on the collector's publisher: the full
/// canonical decode of the first splice after a launch and of every re-check
/// runs before `CollectorUsageLedger.publish`'s equal-file return, while the
/// steady-state cycle still runs none.
final class PeerUsageFullCheck205Tests: XCTestCase {
    private var root: URL!
    /// Read only, never written: the fixture has no self-hosted fact, so no
    /// self-hosted setting is consulted (as `UsageHistory150GateTests`).
    private let defaults = UserDefaults.standard
    private var ledger: URL { root.appendingPathComponent("usage-ledger.db") }
    private var file: URL { root.appendingPathComponent(PeerUsageExchange.fileName) }
    private let local = "collector205-local"
    private let now = AccountingCalendar.date(fromDayKey: "2026-11-14")!.addingTimeInterval(15 * 3600)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vz205c-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func write(_ events: [String], day: String) throws {
        let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 3_600_000
        let store = try UsageLedgerStore(path: ledger.path, selfHostedDefaults: defaults)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: local, machineID: "collector205-machine", createdAtMs: 0)
        _ = try store.apply(facts: events.map { event in
            UsageLedgerFact(installationID: local, measurementSource: HermesLedgerMeasurementSource.sessionModelUsage,
                            sourceEventID: event, sourceRevision: 0, harness: UsageHarness(rawValue: "hermes")!,
                            profileID: "profile-a", childSessionID: "session-" + event, provider: "fixture", model: "fixture",
                            billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                            counts: .init(totalTokens: 1_000), sourceAtMs: ms, observedAtMs: ms)
        })
    }

    private func oracle() throws -> Data {
        let store = try UsageLedgerStore.openReadOnly(path: ledger.path, selfHostedDefaults: defaults)
        defer { store.close() }
        return try PeerUsageExchange.publishedWire(
            PeerUsageExchange.document(store: store, machineName: nil, shareNames: false, defaults: defaults)).bytes
    }

    private func publish(_ frozen: PeerUsageFrozenDays, _ registry: PeerUsageVerifiedBytes) -> CollectorUsageLedger.Publication {
        CollectorUsageLedger.publish(ledgerURL: ledger, fileURL: file, machineName: nil, shareNames: false,
                                     selfHostedDefaults: defaults, verifiedBytes: registry, frozenDays: frozen, now: now)
    }

    /// Whole-body canonical decodes `body` caused: the decoder's own count
    /// (`peerCanonicalDecodes`, round 1; looked up by name so this file also
    /// builds on ef04d9c, where it reads 0) and the decodes the registration
    /// entered (both heads).
    private func decodes(_ body: () throws -> Void) rethrows -> (decoder: Int, registration: Int) {
        let before = SettledWork.shared.snapshot()
        try body()
        let delta = SettledWork.shared.since(before)
        let decoder = SettledWork.Kind(rawValue: "peerCanonicalDecodes").flatMap { delta[$0] } ?? 0
        return (decoder, delta[.peerRegistrationChecks] ?? 0)
    }

    private func assertFullyChecked(_ work: (decoder: Int, registration: Int), _ message: String, line: UInt = #line) {
        XCTAssertGreaterThanOrEqual(work.registration, 1, message, line: line)
        XCTAssertGreaterThanOrEqual(work.decoder, 1, message + ": the canonical decoder really ran", line: line)
    }

    private func assertNoDecode(_ work: (decoder: Int, registration: Int), _ message: String, line: UInt = #line) {
        XCTAssertEqual(work.registration + work.decoder, 0, message, line: line)
    }

    private func isUnchanged(_ publication: CollectorUsageLedger.Publication) -> Bool {
        if case .unchanged = publication { return true }
        return false
    }

    func testTheCollectorFullyChecksALaunchAndARecheckButNotASteadyCycle() throws {
        for (index, day) in ["2026-11-12", "2026-11-13", "2026-11-14"].enumerated() {
            try write(["c-\(index)-0", "c-\(index)-1"], day: day)
        }
        // A previous daemon wrote the file.
        if case .notPublished(let reason) = publish(PeerUsageFrozenDays(recheck: { .off }), PeerUsageVerifiedBytes()) {
            XCTFail("not published: \(reason)")
        }
        XCTAssertEqual(try Data(contentsOf: file), try oracle())

        // A new daemon over the unchanged ledger and file.
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let registry = PeerUsageVerifiedBytes()
        var launch: CollectorUsageLedger.Publication?
        assertFullyChecked(decodes { launch = publish(frozen, registry) }, "the launch's first splice is fully checked")
        XCTAssertTrue(launch.map(isUnchanged) ?? false, "control: the equal-file return")
        XCTAssertTrue(registry.contains(UsageLedgerMachineImport.dataDigest(try oracle())))

        // Steady state: a new fact, spliced and written, no canonical decode.
        try write(["c-live"], day: "2026-11-14")
        assertNoDecode(decodes { _ = publish(frozen, registry) }, "the steady cycle registers on its parts' verdicts")
        XCTAssertEqual(try Data(contentsOf: file), try oracle())
        assertNoDecode(decodes { XCTAssertTrue(isUnchanged(publish(frozen, registry))) }, "unchanged and steady")

        // A re-check over the unchanged file whose digest is registered.
        frozen.requestRecheck()
        var recheck: CollectorUsageLedger.Publication?
        assertFullyChecked(decodes { recheck = publish(frozen, registry) }, "every re-check is fully checked")
        XCTAssertTrue(recheck.map(isUnchanged) ?? false)
        XCTAssertEqual(frozen.lastRecheck?.differingParts, 0)
    }
}
