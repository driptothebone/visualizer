import Foundation
import XCTest
@testable import ClaudeVisualizerCore

/// #107 review 1: the CLI opens a fresh read-only ledger for every request, so
/// a usage cursor must be bound to the data generation that request actually
/// read. A write between two pages (or a generation the reader cannot prove)
/// rejects the cursor instead of silently continuing at the old offset over
/// different rows. Everything here is synthetic.
final class LiveCursorGeneration107Tests: XCTestCase {
    private var root: URL!
    private let agentHarness = UsageHarness(rawValue: "hermes")!
    private let source = HermesLedgerMeasurementSource.sessionModelUsage

    override func setUpWithError() throws {
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        guard let physical = realpath(base, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(physical) }
        root = URL(fileURLWithPath: String(cString: physical))
            .appendingPathComponent("live-cursor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// 2026-11-10 12:00 UTC.
    static let instant: Int64 = 1_794_312_000_000
    private var now: Date { Date(timeIntervalSince1970: Double(Self.instant) / 1000) }
    private var day: String { AccountingCalendar.dayKey(forMs: Self.instant) }

    private func fact(_ event: String, model: String, micros: Int64) throws -> UsageLedgerFact {
        UsageLedgerFact(
            installationID: "local", measurementSource: source, sourceEventID: event, sourceRevision: 0,
            harness: agentHarness, profileID: "default", projectID: nil,
            parentSessionID: nil, childSessionID: "session-\(event)", provider: "fixture-provider", model: model,
            billingClass: .meteredAPI, quality: .exactSourceRecorded, periodGrain: .day,
            dayKey: day,
            counts: UsageLedgerCounts(totalTokens: 100, inputTokens: 50, outputTokens: 50,
                                      apiCallCount: 1, activeMilliseconds: 30_000),
            money: [UsageLedgerMoneyAmount(kind: .actualAPI, amount: try MicroUSD(micros))],
            sourceAtMs: Self.instant, observedAtMs: Self.instant)
    }

    /// A ledger written and closed by the real read-write store, the way one
    /// ingestion round leaves it.
    private func ledger(_ facts: [UsageLedgerFact]) throws -> String {
        let file = root.appendingPathComponent("usage-ledger.db").path
        let store = try UsageLedgerStore(path: file)
        try store.registerInstallation(installationID: "local", machineID: "fixture-machine", createdAtMs: 0)
        try store.writeMetadata(key: UsageLedgerStore.localInstallationKey, value: "local")
        _ = try store.apply(facts: facts, cursor: nil)
        store.close()
        return file
    }

    /// One normal ingestion write: open, apply, close.
    private func ingest(_ file: String, _ facts: [UsageLedgerFact]) throws {
        let store = try UsageLedgerStore(path: file)
        _ = try store.apply(facts: facts, cursor: nil)
        store.close()
    }

    private func usage(pageSize: Int?, cursor: String? = nil) throws -> ReadOnlyQueryRequest {
        var args: [String: Any] = ["grain": "day", "from": day, "to": day, "source": [source], "group": "model"]
        if let pageSize { args["page-size"] = String(pageSize) }
        if let cursor { args["cursor"] = cursor }
        return try AppControlQuery.request(for: "usage", args: args).get()
    }

    private struct Page {
        let status: Int
        let code: String?
        let models: [String]
        let apiMicros: Int64
        let cursor: String?
    }

    private func page(_ service: ReadOnlyQueryService, _ request: ReadOnlyQueryRequest) throws -> Page {
        let response = service.handle(request, caller: .loopback(), now: now)
        guard response.error == nil else {
            return Page(status: response.status, code: response.error?.code, models: [], apiMicros: 0, cursor: nil)
        }
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        let rows = (document["rows"] as? [[String: Any]]) ?? []
        let models = rows.compactMap { ($0["groupKey"] as? [Any])?.first as? String }
        let micros = rows.reduce(Int64(0)) { sum, row in
            let money = row["moneyMicrosByKind"] as? [String: Any]
            let amount = (money?[MoneyKind.actualAPI.rawValue] as? NSNumber)?.int64Value ?? 0
            return sum + amount
        }
        return Page(status: response.status, code: nil, models: models, apiMicros: micros,
                    cursor: document["cursor"] as? String)
    }

    private func service(_ file: String) -> ReadOnlyQueryService {
        ReadOnlyQueryService(sources: .init(seriesMeasurementSources: [source]), liveLedgerPath: file)
    }

    /// The reviewer's case: a group that sorts before page one lands between
    /// pages. Page two must refuse the old offset, never answer `beta` twice.
    func testIngestionWriteBetweenPagesRejectsTheCursor() throws {
        let file = try ledger([try fact("b1", model: "beta", micros: 100),
                               try fact("d1", model: "delta", micros: 150)])
        let cli = service(file)

        let first = try page(cli, try usage(pageSize: 1))
        XCTAssertEqual(first.models, ["beta"])
        let token = try XCTUnwrap(first.cursor)

        try ingest(file, [try fact("a1", model: "alpha", micros: 100)])

        let second = try page(cli, try usage(pageSize: 1, cursor: token))
        XCTAssertEqual(second.status, 409, "a cursor from an older generation is stale")
        XCTAssertEqual(second.code, "cursor_not_valid_for_request")
        XCTAssertTrue(second.models.isEmpty, "no row of the new generation is served at the old offset")

        // Starting over on the new generation walks every group exactly once.
        var models: [String] = []
        var micros: Int64 = 0
        var cursor: String?
        repeat {
            let next = try page(cli, try usage(pageSize: 1, cursor: cursor))
            XCTAssertEqual(next.status, 200)
            models += next.models
            micros += next.apiMicros
            cursor = next.cursor
        } while cursor != nil
        let fresh = try page(cli, try usage(pageSize: nil))
        XCTAssertEqual(models, ["alpha", "beta", "delta"])
        XCTAssertEqual(models, fresh.models)
        XCTAssertEqual(micros, 350)
        XCTAssertEqual(micros, fresh.apiMicros)
    }

    /// Without a write the cursor keeps working across fresh readers: the
    /// generation is stable, not a per-request value.
    func testUnchangedGenerationContinuesTheCursor() throws {
        let file = try ledger([try fact("b1", model: "beta", micros: 100),
                               try fact("d1", model: "delta", micros: 150)])
        let cli = service(file)
        let first = try page(cli, try usage(pageSize: 1))
        let second = try page(cli, try usage(pageSize: 1, cursor: try XCTUnwrap(first.cursor)))
        XCTAssertEqual(second.status, 200)
        XCTAssertEqual(first.models + second.models, ["beta", "delta"])
        XCTAssertNil(second.cursor)

        // A caller that keeps one reader (fixed sources) pages the same way.
        let retained = try UsageLedgerStore.openReadOnly(path: file)
        defer { retained.close() }
        let fixed = ReadOnlyQueryService(sources: .init(ledger: retained, seriesMeasurementSources: [source]))
        let one = try page(fixed, try usage(pageSize: 1))
        let two = try page(fixed, try usage(pageSize: 1, cursor: try XCTUnwrap(one.cursor)))
        XCTAssertEqual(two.status, 200)
        XCTAssertEqual(one.models + two.models, ["beta", "delta"])
    }

    /// Same root cause for a caller that keeps one reader: a write between
    /// pages never lets page two repeat or skip a group of page one.
    func testRetainedReaderNeverMixesGenerationsAcrossPages() throws {
        let file = try ledger([try fact("b1", model: "beta", micros: 100),
                               try fact("d1", model: "delta", micros: 150)])
        let retained = try UsageLedgerStore.openReadOnly(path: file)
        defer { retained.close() }
        let fixed = ReadOnlyQueryService(sources: .init(ledger: retained, seriesMeasurementSources: [source]))
        let first = try page(fixed, try usage(pageSize: 1))
        XCTAssertEqual(first.models, ["beta"])
        try ingest(file, [try fact("a1", model: "alpha", micros: 100)])
        let second = try page(fixed, try usage(pageSize: 1, cursor: try XCTUnwrap(first.cursor)))
        if second.status == 200 {
            XCTAssertEqual(first.models + second.models, ["beta", "delta"], "only the generation page one read")
        } else {
            XCTAssertEqual(second.status, 409)
            XCTAssertEqual(second.code, "cursor_not_valid_for_request")
        }
    }

    /// A reader that cannot prove which generation it read (here: no
    /// companion, so no publication revision) fails closed: its cursor never
    /// continues, because an unproven generation cannot be shown unchanged.
    func testUnprovenGenerationNeverContinuesACursor() throws {
        let file = try ledger([try fact("b1", model: "beta", micros: 100),
                               try fact("d1", model: "delta", micros: 150)])
        let companion = UsageLedgerCompanion.url(for: URL(fileURLWithPath: file)).path
        for suffix in ["", "-wal", "-shm", "-journal"] where FileManager.default.fileExists(atPath: companion + suffix) {
            try FileManager.default.removeItem(atPath: companion + suffix)
        }
        let reader = try UsageLedgerStore.openReadOnly(path: file)
        XCTAssertNil(try reader.publicationContentRevision(), "fixture: this reader has no provable generation")
        reader.close()

        let cli = service(file)
        let first = try page(cli, try usage(pageSize: 1))
        XCTAssertEqual(first.models, ["beta"])
        let second = try page(cli, try usage(pageSize: 1, cursor: try XCTUnwrap(first.cursor)))
        XCTAssertEqual(second.status, 409)
        XCTAssertEqual(second.code, "cursor_not_valid_for_request")
    }
}
