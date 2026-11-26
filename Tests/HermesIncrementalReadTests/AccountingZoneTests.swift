import Foundation
import XCTest
import SQLite3
@testable import ClaudeVisualizerCore

final class AccountingZoneTests: XCTestCase {
    private func withLedgerPath(_ test: (String) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("visualizer-accounting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        try test(directory.appendingPathComponent("usage-ledger.db").path)
    }

    private func inZone(_ zone: TimeZone, _ test: () throws -> Void) rethrows {
        try AccountingCalendar.$isolatedConfiguration.withValue(.init(machineZone: zone), operation: test)
    }

    func testNewLedgerRecordsTheMachineZone() throws {
        try withLedgerPath { path in
            let machine = TimeZone.current
            try AccountingCalendar.$isolatedConfiguration.withValue(.init()) {
                XCTAssertEqual(AccountingCalendar.identifier, machine.identifier)
                let store = try UsageLedgerStore(path: path)
                defer { store.close() }
                XCTAssertEqual(try store.metadataValue(forKey: "accounting_zone"), machine.identifier)
            }
        }
    }

    func testReadOnlyAndWritableOpenKeepTheRecordedZoneAfterAMove() throws {
        try withLedgerPath { path in
            let recorded = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
            let newMachine = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
            let midnightProbe = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-01T02:30:00Z"))
            let mondayProbe = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-02T02:30:00Z"))
            try inZone(recorded) {
                // Leave a pre-current schema: upgrading also must not replace its zone.
                XCTAssertThrowsError(try UsageLedgerStore(path: path, migrationFaultInjection: .fail(version: 2)))
            }
            try inZone(newMachine) {
                let writable = try UsageLedgerStore(path: path)
                defer { writable.close() }
                XCTAssertEqual(try writable.metadataValue(forKey: "accounting_zone"), recorded.identifier)
                XCTAssertEqual(AccountingCalendar.dayKey(for: midnightProbe), "2026-10-31")
            }
            try inZone(newMachine) {
                XCTAssertEqual(AccountingCalendar.dayKey(for: midnightProbe), "2026-11-01")
                XCTAssertEqual(LedgerWeeklyTotals.refreshWeek(publishedWeek: nil, now: mondayProbe), "2026-W45")
                let readOnly = try UsageLedgerStore.openReadOnly(path: path)
                defer { readOnly.close() }
                XCTAssertEqual(try readOnly.metadataValue(forKey: "accounting_zone"), recorded.identifier)
                XCTAssertEqual(ReadOnlyAPI.accountingZoneIdentifier, recorded.identifier)
                XCTAssertEqual(UsageReportGenerator.accountingZone, recorded.identifier)
                XCTAssertEqual(AccountingCalendar.dayKey(for: midnightProbe), "2026-10-31")
                XCTAssertEqual(LedgerWeeklyTotals.refreshWeek(publishedWeek: nil, now: mondayProbe), "2026-W44")
                XCTAssertNil(LedgerWeeklyTotals.refreshWeek(publishedWeek: "2026-W44", now: mondayProbe))
            }
        }
    }

    func testCopiedSourceLedgerDoesNotChangeTheLocalCalendar() throws {
        try withLedgerPath { localPath in
            try withLedgerPath { remotePath in
                let remoteZone = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
                try inZone(remoteZone) {
                    let remote = try UsageLedgerStore(path: remotePath)
                    defer { remote.close() }
                    _ = try remote.adoptLocalInstallation(proposedInstallationID: "fixture-other", machineID: "fixture-peer", createdAtMs: 0)
                }
                let localZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
                try inZone(localZone) {
                    let local = try UsageLedgerStore(path: localPath)
                    defer { local.close() }
                    let folder = URL(fileURLWithPath: remotePath).deletingLastPathComponent()
                    let imported = try UsageLedgerMachineImport.readDroppedLedger(folder: folder)
                    XCTAssertEqual(imported?.localInstallationID, "fixture-other")
                    XCTAssertEqual(AccountingCalendar.identifier, localZone.identifier)
                }
            }
        }
    }

    func testUnmarkedExistingLedgerIsRefusedWithoutInventingAZone() throws {
        try withLedgerPath { path in
            try inZone(.current) { try UsageLedgerStore(path: path).close() }
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(db, "DELETE FROM ledger_metadata WHERE key='accounting_zone'", nil, nil, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
            try inZone(.current) {
                XCTAssertThrowsError(try UsageLedgerStore(path: path))
                XCTAssertThrowsError(try UsageLedgerStore.openReadOnly(path: path))
            }
        }
    }

    func testHalfHourZoneKeepsExactEventsOnTheirOwnDaysAndDoesNotGuessGrowth() throws {
        try withLedgerPath { path in
            try inZone(try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))) {
                let store = try UsageLedgerStore(path: path)
                defer { store.close() }
                func ms(_ time: String) throws -> Int64 {
                    Int64(try XCTUnwrap(ISO8601DateFormatter().date(from: time)).timeIntervalSince1970 * 1000)
                }
                // One UTC hour, two accounting days. OpenCode knows the exact
                // instant; growth-only UTC buckets cannot be put in either day.
                let before = try ms("2026-09-24T18:15:00Z")
                let after = try ms("2026-09-24T18:45:00Z")
                let midnight = try ms("2026-09-24T18:30:00Z")
                XCTAssertEqual(UsageLedgerHourly.utcHour(ms: before), UsageLedgerHourly.utcHour(ms: after))
                XCTAssertNil(UsageHistoryHours.hourKey(utcHour: UsageLedgerHourly.utcHour(ms: before)))
                let weights = HermesLedgerHistorySpread.dayWeights(startMs: before, endMs: after, activity: nil)
                XCTAssertEqual(weights.map(\.dayKey), ["2026-09-24", "2026-09-25"])
                XCTAssertEqual(weights.map(\.instantMs), [before, midnight])
                XCTAssertEqual(weights.first?.weight, weights.last?.weight)
                // Hermes message counts exist per UTC hour only: a bucket that
                // straddles local midnight goes wholly to the day its overlap
                // starts on (no finer timestamp to split it by).
                let hour = UsageLedgerHourly.utcHour(ms: before)
                let counted = HermesLedgerHistorySpread.dayWeights(startMs: before, endMs: after, activity: [hour: 6])
                XCTAssertEqual(counted, [.init(dayKey: "2026-09-24", weight: 6, instantMs: before)])
                let wholeBucket = HermesLedgerHistorySpread.dayWeights(startMs: try ms("2026-09-24T18:00:00Z"),
                                                                       endMs: try ms("2026-09-24T19:00:00Z"), activity: [hour: 6])
                XCTAssertEqual(wholeBucket.map(\.dayKey), ["2026-09-24"], "23:30 local start day, not split at midnight")
                let days = ["2026-09-24", "2026-09-25"]
                let source = OpenCodeLedgerMeasurementSource.messageUsage
                try store.registerInstallation(installationID: "fixture-installation", machineID: "fixture-machine", createdAtMs: before)
                _ = try store.apply(facts: [before, after].enumerated().map { index, instant in
                    UsageLedgerFact(installationID: "fixture-installation", measurementSource: source,
                        sourceEventID: "fixture-event-\(index)", sourceRevision: 0, harness: .opencode,
                        provider: "deepseek", model: "fixture-model", billingClass: .meteredAPI,
                        quality: .exactSourceRecorded, periodGrain: .day, dayKey: days[index],
                        counts: .init(totalTokens: Int64(index + 1)), money: [], sourceAtMs: instant, observedAtMs: instant)
                }, cursor: nil)
                let hours = try UsageHistoryCollector.collectHours(store: store, measurementSources: [source], days: days)
                XCTAssertEqual(hours.modelCells.map(\.period).sorted(), ["2026-09-24T23", "2026-09-25T00"])
            }
        }
    }
}
