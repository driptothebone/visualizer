import Foundation
import XCTest
@testable import ClaudeVisualizerCore

/// #218. Real files, the shared day importer and a fresh importer after
/// each pass. Only the ledger can carry a reading across the restart.
final class CLITranscriptLayoutTests: XCTestCase {
    private typealias Fixture = UsageLiftFoldFixture
    private let time: Int64 = 1_800_000_000_000

    private func message(_ id: Int, separator: String, output: Int = 5) -> String {
        let fields = #""timestamp":"2026-11-12T14:30:00Z","message":{"id":"sample-\#(id)","model":"claude-opus-5-6","usage":{"input_tokens":12,"cache_creation_input_tokens":4,"cache_read_input_tokens":3,"output_tokens":\#(output)}}"#
        return "{\"type\"\(separator)\"assistant\",\(fields)}\n"
    }

    private func withFile(_ text: String, _ run: (UsageLedgerStore, CLILedgerImporter.Configuration, URL) throws -> Void) throws {
        let fixture = try Fixture(seed: 218, factsPerDay: 0...0, bigDayFacts: 0)
        defer { fixture.remove() }
        let projects = fixture.root.appendingPathComponent("projects")
        let project = projects.appendingPathComponent("example")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let url = project.appendingPathComponent("sample-session.jsonl")
        try Data(text.utf8).write(to: url)
        var config = CLILedgerImporter.Configuration(claudeProjectsRoot: projects, codexSessionsRoot: nil, installationID: Fixture.local)
        config.projectRepairByteBudget = 0
        config.readChunkBytes = 41
        let store = try fixture.writableStore()
        defer { store.close() }
        try store.recordPricingSnapshot(PricingProvenance.current)
        try run(store, config, url)
    }

    private func totals(_ store: UsageLedgerStore) throws -> [Int64] {
        try store.withStatement("""
            SELECT sum(api_call_count), sum(input_tokens), sum(cache_write_tokens),
                   sum(cache_read_tokens), sum(output_tokens), sum(total_tokens)
            FROM usage_fact WHERE child_session_id = 'sample-session'
            """) { statement in
            guard try store.stepRow(statement) else { return [] }
            return (0..<6).compactMap { store.columnInt64(statement, Int32($0)) }
        }
    }

    private func scan(_ store: UsageLedgerStore, _ configuration: CLILedgerImporter.Configuration) -> CLILedgerRoundOutcome {
        let outcome = CLILedgerImporter(configuration: configuration).runRound(store: store, nowMs: time)
        XCTAssertEqual(outcome.failedFiles, 0)
        return outcome
    }

    func testOnlyTheNativeSessionLaunchFieldsIdentifyT3() throws {
        let real = #"{"type":"user","entrypoint":"t3-code","sessionId":"sample-session"}"# + "\n"
        let nested = #"{"type":"user","sessionId":"sample-session","message":{"entrypoint":"t3-code"}}"# + "\n"
        let other = real.replacingOccurrences(of: "sample-session", with: "other-session")
        let id = "00000000-0000-0000-0000-000000000211"
        try withFile(nested + other + message(1, separator: ":")) { store, config, url in
            var setup = config
            let root = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let codex = root.appendingPathComponent("rollout-test-" + id + ".jsonl")
            let meta = #"{"type":"session_meta","payload":{"originator":"T3 Code","id":"\#(id)"}}"# + "\n"
            try Data(meta.utf8).write(to: codex)
            setup.codexSessionsRoot = root
            let importer = CLILedgerImporter(configuration: setup)
            XCTAssertEqual(importer.runRound(store: store, nowMs: time).failedFiles, 0)
            XCTAssertEqual(try store.localT3Sessions(Fixture.local), [id])
            try Data((nested + other + message(1, separator: ":") + real).utf8).write(to: url)
            XCTAssertEqual(importer.runRound(store: store, nowMs: time).filesCommitted, 1)
            XCTAssertEqual(try store.localT3Sessions(Fixture.local), [id, "sample-session"])
            XCTAssertEqual(try self.totals(store), [1, 12, 4, 3, 5, 24])
        }
    }

    func testUpgradeLearnsTheLauncherWithoutReplayingUsage() throws {
        let text = #"{"type":"user","sessionId":"sample-session","entrypoint":"t3-code"}"# + "\n" + message(1, separator: ":")
        try withFile(text) { store, config, _ in
            let file = try XCTUnwrap(CLILedgerImporter(configuration: config).discover().first)
            XCTAssertEqual(self.scan(store, config).factsWritten, 1)
            // An older importer saved the measurement and its cursor only.
            try store.execute("DELETE FROM ledger_metadata WHERE key LIKE 't3_launcher.%'")
            let before = try store.cursor(adapterID: file.lane.adapterID, cursorID: file.cursorID)
            XCTAssertEqual(try store.localT3Sessions(Fixture.local), [])
            let upgrade = self.scan(store, config)
            XCTAssertTrue(upgrade.launchersChanged)
            XCTAssertEqual(upgrade.factsWritten, 0)
            XCTAssertEqual(try store.cursor(adapterID: file.lane.adapterID, cursorID: file.cursorID), before)
            XCTAssertEqual(try store.localT3Sessions(Fixture.local), ["sample-session"])
            XCTAssertFalse(self.scan(store, config).committed)
            XCTAssertEqual(try self.totals(store), [1, 12, 4, 3, 5, 24])
        }
    }

    func testCompactSpacedAndTabbedMessagesKeepOneResponseAcrossAppends() throws {
        let sample = message(1, separator: ":") + message(2, separator: " : ") + message(2, separator: "\t:\t", output: 10)
        try withFile(sample) { store, config, url in
            XCTAssertEqual(self.scan(store, config).factsWritten, 1)
            XCTAssertEqual(try self.totals(store), [2, 24, 8, 6, 15, 53])
            XCTAssertEqual(self.scan(store, config).bytesConsumed, 0)
            let extra = self.message(2, separator: ": ", output: 12) + self.message(3, separator: " :")
            try Data((sample + extra).utf8).write(to: url)
            XCTAssertEqual(self.scan(store, config).bytesConsumed, Int64(extra.utf8.count))
            XCTAssertEqual(try self.totals(store), [3, 36, 12, 9, 22, 79])
            XCTAssertEqual(self.scan(store, config).bytesConsumed, 0)
        }
    }

    /// A v1 cursor advanced past complete lines but never saw a model.
    private func oldCursor(_ store: UsageLedgerStore, _ config: CLILedgerImporter.Configuration,
                           revision: Int64 = 0, oldStamp: Bool = false) throws {
        let file = try XCTUnwrap(CLILedgerImporter(configuration: config).discover().first)
        let position = UsageLedgerTranscriptPosition(byteOffset: file.sizeBytes, sourceSizeBytes: file.sizeBytes,
                                                     sourceModifiedMs: file.modifiedMs - (oldStamp ? 1 : 0))
        _ = try store.apply(facts: [], cursor: UsageLedgerCursorUpdate(adapterID: file.lane.adapterID, cursorID: file.cursorID,
            sourceRevision: revision, basis: .init(), observedAtMs: time, transcript: position))
    }

    func testOnlyAnUnchangedEmptyFirstReadingCanBeRecovered() throws {
        let text = message(1, separator: ": ")
        try withFile(text) { store, config, _ in
            try self.oldCursor(store, config)
            XCTAssertEqual(self.scan(store, config).bytesConsumed, Int64(text.utf8.count))
            XCTAssertEqual(try self.totals(store), [1, 12, 4, 3, 5, 24])
            XCTAssertEqual(self.scan(store, config).bytesConsumed, 0)
        }
        for (revision, changed) in [(1, false), (0, true)] {
            try withFile(text) { store, config, _ in
                try self.oldCursor(store, config, revision: Int64(revision), oldStamp: changed)
                XCTAssertEqual(self.scan(store, config).bytesConsumed, 0)
                XCTAssertEqual(try self.totals(store), [])
            }
        }
    }

    func testAnOccupiedSessionCannotTakeAnAdditionalReadingFromAnotherFile() throws {
        let text = message(1, separator: ": ")
        try withFile(text) { store, config, url in
            _ = self.scan(store, config)
            let directory = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("moved")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: directory.appendingPathComponent(url.lastPathComponent))
            try self.oldCursor(store, config)
            XCTAssertEqual(self.scan(store, config).bytesConsumed, 0)
            XCTAssertEqual(try self.totals(store), [1, 12, 4, 3, 5, 24])
        }
    }

    func testRecoverySharesTheReadBudgetAndContinuesAfterARestart() throws {
        let text = message(1, separator: ": ") + message(2, separator: ": ")
        try withFile(text) { store, initial, _ in
            var config = initial
            config.roundByteBudget = 100
            try self.oldCursor(store, config)
            let first = self.scan(store, config)
            XCTAssertTrue(first.hasBacklog)
            XCTAssertEqual(try self.totals(store), [1, 12, 4, 3, 5, 24])
            let second = self.scan(store, config)
            XCTAssertFalse(second.hasBacklog)
            XCTAssertEqual(first.bytesConsumed + second.bytesConsumed, Int64(text.utf8.count))
            XCTAssertEqual(try self.totals(store), [2, 24, 8, 6, 10, 48])
            XCTAssertEqual(self.scan(store, config).bytesConsumed, 0)
        }
    }

    func testAFileWithOnlyMetadataIsNotRetriedOnEachLaunch() throws {
        try withFile("{\"type\":\"user\",\"content\":\"assistant\"}\n") { store, config, _ in
            try self.oldCursor(store, config)
            XCTAssertGreaterThan(self.scan(store, config).bytesConsumed, 0)
            XCTAssertEqual(self.scan(store, config).bytesConsumed, 0)
            XCTAssertEqual(try self.totals(store), [])
        }
    }
}
