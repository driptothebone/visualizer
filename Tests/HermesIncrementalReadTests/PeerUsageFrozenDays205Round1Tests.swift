import XCTest
@testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #205 fix round 1 (review pass 1). Shared cause of both findings: a reuse
/// decision taken on something weaker than what the output depends on.
///
/// 1. A frozen part's self-hosted price was compared with `String` equality
///    (canonical equivalence: "Caf\u{00e9}" == "Cafe\u{0301}") while the
///    encoder writes each spelling's own UTF-8.
/// 2. The full canonical decode the first splice after a launch, a new
///    publisher and every re-check must run was skipped by the publishers'
///    equal-file return and the registry's known-digest return.
///
/// This file uses only API that ef04d9c has too, so it also runs there (RED).
final class PeerUsageFrozenDays205Round1Tests: XCTestCase {
    private var root: URL!
    private var settings: IsolatedDefaults!
    private var ledger: URL { root.appendingPathComponent("usage-ledger.db") }
    private var file: URL { root.appendingPathComponent(PeerUsageExchange.fileName) }
    private var defaults: UserDefaults { settings.defaults }
    private let local = "round1-local"
    private let source = HermesLedgerMeasurementSource.sessionModelUsage
    private let days = ["2026-11-11", "2026-11-12", "2026-11-13", "2026-11-14"]
    private let now = AccountingCalendar.date(fromDayKey: "2026-11-14")!.addingTimeInterval(15 * 3600)
    private let endpoint = "http://192.168.1.50:8000"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vz205r1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        settings = IsolatedDefaults("vz205-round1")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        settings.remove()
        super.tearDown()
    }

    // MARK: Fixture

    private func fact(_ event: String, day: String, tokens: Int64 = 1_000, revision: Int64 = 0,
                      billing: BillingClass = .subscriptionIncluded, model: String = "fixture", money: Int64? = 2_000) throws -> UsageLedgerFact {
        let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 3_600_000
        return UsageLedgerFact(
            installationID: local, measurementSource: source, sourceEventID: event, sourceRevision: revision,
            harness: UsageHarness(rawValue: "hermes")!, profileID: "profile-a", projectID: "project-a", childSessionID: "session-" + event,
            provider: "fixture", model: model, billingClass: billing, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
            counts: .init(totalTokens: tokens, inputTokens: tokens / 2, outputTokens: tokens / 2),
            money: try money.map { [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: try MicroUSD($0))] } ?? [],
            sourceAtMs: ms, observedAtMs: ms)
    }

    private func write(_ facts: [UsageLedgerFact], _ extra: ((UsageLedgerStore) throws -> Void)? = nil) throws {
        let store = try UsageLedgerStore(path: ledger.path, selfHostedDefaults: defaults)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: local, machineID: "round1-machine", createdAtMs: 0)
        if !facts.isEmpty { _ = try store.apply(facts: facts) }
        try extra?(store)
    }

    /// Two facts on each day; with `selfHosted`, one self-hosted fact on the
    /// second day with its recorded route.
    private func seed(selfHosted: Bool = false) throws {
        var facts: [UsageLedgerFact] = []
        for (index, day) in days.enumerated() {
            for n in 0..<2 { facts.append(try fact("e-\(index)-\(n)", day: day, tokens: Int64(1_000 + 10 * n + index))) }
        }
        if selfHosted {
            facts.append(try fact("sh-1", day: days[1], tokens: 2_000, billing: .localSelfHosted, model: "lab-llm", money: nil))
        }
        try write(facts) { store in
            if selfHosted {
                try store.recordSelfHostedRoute(installation: self.local, profile: "profile-a", session: "session-sh-1",
                                                model: "lab-llm", endpoint: self.endpoint)
            }
        }
    }

    private func saveName(_ name: String, prices: [String] = ["1", "2", "", ""]) throws {
        try SelfHostedModels.save(try .init(name: name, prices: prices), host: endpoint, detectedModel: "lab-llm", defaults: defaults)
    }

    private func readOnly() throws -> UsageLedgerStore {
        try UsageLedgerStore.openReadOnly(path: ledger.path, selfHostedDefaults: defaults)
    }

    /// Main's bytes for the same ledger and settings.
    private func oracle() throws -> PeerUsageExchange.PublishedWire {
        let store = try readOnly()
        defer { store.close() }
        return try PeerUsageExchange.publishedWire(
            PeerUsageExchange.document(store: store, machineName: nil, shareNames: false, defaults: defaults))
    }

    private func cycle(_ frozen: PeerUsageFrozenDays) throws -> PeerUsageExchange.PublishedWire {
        let store = try readOnly()
        defer { store.close() }
        return try frozen.publishedWire(store: store, machineName: nil, shareNames: false, defaults: defaults, now: now)
    }

    private func json(_ wire: PeerUsageExchange.PublishedWire) throws -> Data {
        try PeerUsageExchange.inflateForTesting(wire.bytes, limit: PeerUsageExchange.maximumDocumentBytes)
    }

    /// The publisher as the app builds it, over the fixture's own file. The
    /// app's publication reads self-hosted settings from `.standard`, so its
    /// fixtures have no self-hosted facts.
    private func publication(_ registry: PeerUsageVerifiedBytes, _ frozen: PeerUsageFrozenDays = PeerUsageFrozenDays(recheck: { .off })) -> PeerUsagePublication {
        PeerUsagePublication(verifiedBytes: registry, settings: { Data("round1".utf8) }, frozenDays: frozen)
    }

    private func publish(_ publication: PeerUsagePublication, at: Date? = nil) -> String? {
        publication.publish(ledgerPath: ledger.path, fileURL: file, machineName: nil, shareNames: false, now: at ?? now)
    }

    /// Whole-body canonical decodes `body` caused: `decoder` counts
    /// `PeerUsageExchange.decode(_:canonical: true)` itself (round 1's
    /// counter, 0 on a head without it); `registration` counts the decodes
    /// `PeerUsageVerifiedBytes.register` entered (both heads).
    private func decodes(_ body: () throws -> Void) rethrows -> (decoder: Int, registration: Int) {
        let before = SettledWork.shared.snapshot()
        try body()
        let delta = SettledWork.shared.since(before)
        let decoder = SettledWork.Kind(rawValue: "peerCanonicalDecodes").flatMap { delta[$0] } ?? 0
        return (decoder, delta[.peerRegistrationChecks] ?? 0)
    }

    // MARK: Finding 1: a frozen part is reused only on its exact bytes

    func testAnotherUnicodeSpellingOfTheSelfHostedNameIsEncodedAgain() throws {
        let composed = "Caf\u{00e9}", decomposed = "Cafe\u{0301}"
        XCTAssertEqual(composed, decomposed, "control: Swift String equality is canonical equivalence")
        XCTAssertNotEqual(Data(composed.utf8), Data(decomposed.utf8), "control: the two spellings are different bytes")
        try seed(selfHosted: true)
        try saveName(composed)
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let first = try cycle(frozen)
        XCTAssertEqual(first.bytes, try oracle().bytes, "first build: main's bytes")
        XCTAssertNotNil(try json(first).range(of: Data(composed.utf8)), "the composed name is on the wire")

        // The same name pasted in its decomposed spelling, same prices, and
        // no ledger write at all.
        try saveName(decomposed)
        var before = frozen.counts
        let second = try cycle(frozen)
        XCTAssertEqual(second.bytes, try oracle().bytes, "the next cycle's bytes are main's full-path bytes")
        XCTAssertNotEqual(try oracle().bytes, first.bytes, "control: main's bytes did change")
        XCTAssertNotNil(try json(second).range(of: Data(decomposed.utf8)), "the decomposed spelling is on the wire")
        XCTAssertNil(try json(second).range(of: Data(composed.utf8)), "the old spelling is gone")
        XCTAssertEqual(frozen.counts.fallbacks, before.fallbacks, "spliced, not main's fallback")
        XCTAssertEqual(frozen.counts.partsBuilt - before.partsBuilt, 1, "only the self-hosted fact's day is encoded again")

        // Back to the composed spelling, then nothing changes.
        try saveName(composed)
        before = frozen.counts
        XCTAssertEqual(try cycle(frozen).bytes, try oracle().bytes, "back to the composed spelling")
        XCTAssertEqual(frozen.counts.partsBuilt - before.partsBuilt, 1)
        before = frozen.counts
        XCTAssertEqual(try cycle(frozen).bytes, try oracle().bytes, "unchanged")
        XCTAssertEqual(frozen.counts.partsBuilt - before.partsBuilt, 0, "an unchanged spelling reuses every part")
    }

    // MARK: Finding 2: the full canonical decode runs before any fast return

    func testTheFirstPublishAfterALaunchRunsTheFullCanonicalDecode() throws {
        try seed()
        // The previous process published the file.
        let earlier = publication(PeerUsageVerifiedBytes())
        XCTAssertNil(publish(earlier))
        XCTAssertEqual(try Data(contentsOf: file), try oracle().bytes)
        // A launch: a new process (its own registry and frozen days) finds
        // the unchanged ledger and the file already holding its bytes.
        let launched = publication(PeerUsageVerifiedBytes())
        let work = try decodes { XCTAssertNil(publish(launched)) }
        XCTAssertEqual(launched.writeCount, 0, "control: the file already held these bytes (the equal-file return)")
        XCTAssertGreaterThanOrEqual(work.registration, 1, "the first splice after a launch is fully checked")
        XCTAssertGreaterThanOrEqual(work.decoder, 1, "the canonical decoder really ran")
    }

    func testARecreatedPublisherOverItsUnchangedOutputRunsTheFullCanonicalDecode() throws {
        try seed()
        // One process: the registry outlives the publisher (`.shared` in the app).
        let registry = PeerUsageVerifiedBytes()
        XCTAssertNil(publish(publication(registry)))
        let recreated = publication(registry)
        let work = try decodes { XCTAssertNil(publish(recreated)) }
        XCTAssertEqual(recreated.writeCount, 0, "control: the unchanged output was already on disk and registered")
        XCTAssertGreaterThanOrEqual(work.registration, 1, "a new publisher's first splice is fully checked")
        XCTAssertGreaterThanOrEqual(work.decoder, 1, "the canonical decoder really ran")
        XCTAssertEqual(try Data(contentsOf: file), try oracle().bytes)
    }

    func testARecheckNowRunsTheFullCanonicalDecode() throws {
        try seed()
        let registry = PeerUsageVerifiedBytes()
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let refresh = PeerUsageRefresh(publication: publication(registry, frozen), shareNames: { false })
        refresh.refresh(ledgerPath: ledger.path, fileURL: file, now: now)
        XCTAssertEqual(try Data(contentsOf: file), try oracle().bytes)
        var result: PeerUsageFrozenDays.RecheckResult?
        let work = try decodes { result = refresh.recheckNow(ledgerPath: ledger.path, fileURL: file, now: now) }
        XCTAssertEqual(result?.differingParts, 0)
        XCTAssertEqual(result?.documentDiffered, false)
        XCTAssertGreaterThanOrEqual(work.registration, 1, "a clean re-check is fully checked")
        XCTAssertGreaterThanOrEqual(work.decoder, 1, "the canonical decoder really ran")

        // The collector's direct registration of an unchanged re-check:
        // the digest is already registered.
        frozen.requestRecheck()
        let rechecked = try cycle(frozen)
        XCTAssertEqual(rechecked.bytes, try oracle().bytes)
        var registration: PeerUsageVerifiedBytes.Registration?
        let direct = decodes { registration = registry.register(rechecked) }
        XCTAssertEqual(registration, .registered, "checked again, not answered by the known digest")
        XCTAssertGreaterThanOrEqual(direct.registration, 1)
        XCTAssertGreaterThanOrEqual(direct.decoder, 1)
    }

    func testTheSteadyStateCycleStillRunsNoCanonicalDecode() throws {
        try seed()
        let registry = PeerUsageVerifiedBytes()
        let steady = publication(registry)
        XCTAssertNil(publish(steady))
        for round in 0..<3 {
            // An agent's turn: one new fact today.
            try write([try fact("live-\(round)", day: days.last!, tokens: Int64(500 + round))])
            let writes = steady.writeCount
            let work = try decodes { XCTAssertNil(publish(steady)) }
            XCTAssertEqual(steady.writeCount, writes + 1, "round \(round): the new bytes were written")
            XCTAssertEqual(try Data(contentsOf: file), try oracle().bytes, "round \(round): main's bytes")
            XCTAssertEqual(work.registration, 0, "round \(round): registered on its parts' verdicts")
            XCTAssertEqual(work.decoder, 0, "round \(round): no canonical decode")
        }
        // Nothing changed: the exact key answers.
        let work = try decodes { XCTAssertNil(publish(steady)) }
        XCTAssertEqual(work.registration + work.decoder, 0)
    }

    // MARK: Follow-up 1: no claim of a rebuild that did not happen

    func testAnUnavailableHistoryIsNeverReportedAsARebuild() throws {
        let text = VisualizerCLIRender.historyRecheck(HistoryRecheckResult(nil))
        XCTAssertTrue(text.contains("history_unavailable"), text)
        XCTAssertFalse(text.contains("built from the whole history"), text)
        XCTAssertFalse(text.contains("was published"), text)
        // The same through the publisher when the ledger is missing.
        let refresh = PeerUsageRefresh(publication: publication(PeerUsageVerifiedBytes()), shareNames: { false })
        let missing = refresh.recheckNow(ledgerPath: root.appendingPathComponent("missing.db").path, fileURL: file, now: now)
        XCTAssertNil(missing)
        XCTAssertFalse(VisualizerCLIRender.historyRecheck(HistoryRecheckResult(missing)).contains("built from"))
    }
}
