import Foundation
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #207: a price on part of a day cannot stand for the whole day.
final class PartialCLIPriceTests: XCTestCase {
    typealias Fixture = UsageLiftFoldFixture
    typealias Oracle = UsageRollupOracleTests

    func testPriceCoverageSurvivesAnIncrementalRateChange() throws {
        let current = PricingProvenance.current
        let unknown = PricingProvenance.makeSnapshot(rows: [])
        for (lane, model) in [(CLILedgerLane.codexCLI, "gpt-6.3-astra"), (.claudeCode, "claude-opus-5-6")] {
            let file = CLILedgerSourceFile(lane: lane, path: "sample", cursorID: "cli", sessionID: "test",
                                           parentSessionID: nil, sizeBytes: 100, modifiedMs: 1)
            let key = CLILedgerBucketKey(dayKey: "2026-12-20", model: model, label: nil)
            func append(_ tokens: Int64, pricing: UsageLedgerPricingSnapshot, after old: UsageLedgerFact? = nil) throws -> UsageLedgerFact {
                var delta = CLILedgerBucketDelta()
                delta.input = tokens
                delta.apiCalls = tokens > 0 ? 1 : 0
                delta.toolCalls = 1
                let read = CLILedgerFileRead(buckets: [key: delta],
                    position: .init(byteOffset: 100, sourceSizeBytes: 100, sourceModifiedMs: 1),
                    basis: .init(), bytesConsumed: 100, reachedEnd: true, malformedLines: 0, eventsCoveredByWeeklyTotal: 0)
                let facts = try CLILedgerPlanner.facts(file: file, read: read, installationID: Fixture.local, pricing: pricing) { event in
                    guard let old else { return nil }
                    XCTAssertEqual(event, old.sourceEventID)
                    return UsageLedgerStoredFactState(revision: old.sourceRevision, contentDigest: "sample",
                        counts: old.counts, money: old.money, pricingSnapshotID: old.pricingSnapshotID)
                }
                return try XCTUnwrap(facts.first)
            }
            let early = try append(1_000, pricing: unknown)
            let late = try append(2_000, pricing: current)
            XCTAssertTrue(early.money.isEmpty)
            XCTAssertEqual(late.money.count, 1)
            for day in [try append(2_000, pricing: current, after: early),
                        try append(1_000, pricing: unknown, after: late)] {
                XCTAssertTrue(day.money.isEmpty)
                XCTAssertNil(day.pricingSnapshotID)
                XCTAssertEqual(day.counts.totalTokens, 3_000)
                XCTAssertTrue(try append(3_000, pricing: current, after: day).money.isEmpty)
            }
            XCTAssertEqual(try append(0, pricing: unknown, after: late).money, late.money)
            XCTAssertEqual(try append(2_000, pricing: current, after: append(0, pricing: unknown)).money, late.money)
            XCTAssertEqual(try append(2_000, pricing: current, after: late).money, try append(4_000, pricing: current).money)
        }
    }

    func testFlatRateCorrectionsReachTheViewerWithoutRepricingToolReadings() throws {
        let fixture = try Fixture(seed: 0x207D, factsPerDay: 0...0, bigDayFacts: 0)
        defer { fixture.remove() }
        let day = fixture.bigDay
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
        let fable = "claude-fable-5-2"
        func fact(_ id: String, _ model: String, local: Bool = false, toolReport: Bool = false,
                  recorded: Int64 = 1_000_000) throws -> UsageLedgerFact {
            // One million cache reads. Old Fable/Mythos charged $1,
            // old Opus charged $0.50. Each named model here is $0.20.
            let source = toolReport ? HermesLedgerMeasurementSource.sessionModelUsage : CLILedgerLane.claudeCode.measurementSource
            let event = local ? "cli-day-v1-" + id : UsageLedgerMachineImport.eventIDPrefix + "sample:" + id
            return UsageLedgerFact(installationID: local ? Fixture.local : Fixture.peer,
                measurementSource: source, sourceEventID: event, sourceRevision: 0,
                harness: toolReport ? Fixture.profileTool : Fixture.transcriptTool, profileID: toolReport ? "primary" : nil,
                childSessionID: id, provider: "anthropic", model: model, billingClass: .subscriptionIncluded,
                quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                counts: .init(totalTokens: 1_000_000, inputTokens: 0, cacheReadTokens: 1_000_000, outputTokens: 0, apiCallCount: 12),
                money: [.init(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(recorded))],
                pricingSnapshotID: local && !toolReport ? PricingProvenance.current.snapshotID : nil,
                sourceAtMs: at, observedAtMs: at)
        }
        try Oracle.within(fixture, budget: .init(days: 0, milliseconds: 0)) {
            let store = try fixture.writableStore()
            defer { store.close() }
            try store.recordPricingSnapshot(PricingProvenance.current)
            _ = try store.apply(facts: [
                fact("local", fable, local: true), fact("remote", fable),
                fact("opus", "claude-opus-5-6", recorded: 500_000), fact("mythos", "claude-mythos-5-2"),
                fact("source", fable, local: true, toolReport: true, recorded: 30),
                fact("peer-tool", fable, toolReport: true, recorded: 70), fact("zero", fable, recorded: 0),
                fact("near", fable + "-unknown"), fact("sibling", "claude-fable-5"),
            ])
        }
        func verify() throws {
            try Oracle.within(fixture) {
                let store = try fixture.readOnlyStore()
                defer { store.close() }
                let filter = UsageLedgerFilter(grain: .day, periodFrom: day, periodTo: day, measurementSources: Fixture.sources)
                func prices() throws -> [String?: [Int64]] {
                    try store.measureSums(filter, grouping: .childSession, measures: [.apiPrice, .reportRecorded])
                }
                let result = try prices()
                XCTAssertEqual(result, try onLegacyEngine { try prices() })
                XCTAssertEqual(result.count, 9)
                for id in ["local", "remote", "opus", "mythos"] { XCTAssertEqual(result[id], [200_000, 200_000], id) }
                XCTAssertEqual(result["source"], [30, 30])
                XCTAssertEqual(result["peer-tool"], [70, 70])
                XCTAssertEqual(result["zero"], [0, 0])
                for id in ["near", "sibling"] { XCTAssertEqual(result[id], [1_000_000, 1_000_000], id) }
            }
        }
        try verify()
        try Oracle.buildAll(fixture)
        try verify()
    }

    func testUnderpricedEarlyCodexFactsUseFullCountersBeforeAndAfterRollup() throws {
        let fixture = try Fixture(seed: 0x207C, factsPerDay: 0...0, bigDayFacts: 0)
        defer { fixture.remove() }
        let day = fixture.bigDay
        let at = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000)
        // At base rates, 400k × $8 + 600k × $0.40 + 20k × $40 per million.
        let full: Int64 = 4_240_000
        func fact(_ id: String, _ price: Int64, snapshot: Bool = true, peer: Bool = false,
                  calls: Int64 = 10, actual: Bool = false) throws -> UsageLedgerFact {
            let event = peer ? UsageLedgerMachineImport.eventIDPrefix + "sample:" + id : "cli-day-v1-" + id
            var money = [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: try MicroUSD(price))]
            if actual { money.append(.init(kind: .actualAPI, amount: try MicroUSD(230))) }
            return UsageLedgerFact(installationID: peer ? Fixture.peer : Fixture.local,
                measurementSource: CLILedgerLane.codexCLI.measurementSource, sourceEventID: event, sourceRevision: 1,
                harness: Fixture.rolloutTool, childSessionID: id, provider: "openai", model: "gpt-6.3-astra",
                billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
                counts: .init(totalTokens: 1_020_000, inputTokens: 400_000, cacheReadTokens: 600_000, outputTokens: 20_000,
                              apiCallCount: calls), money: money,
                pricingSnapshotID: snapshot && !peer ? PricingProvenance.current.snapshotID : nil, sourceAtMs: at, observedAtMs: at)
        }
        try Oracle.within(fixture, budget: .init(days: 0, milliseconds: 0)) {
            let store = try fixture.writableStore()
            defer { store.close() }
            try store.recordPricingSnapshot(PricingProvenance.current)
            _ = try store.apply(facts: [
                fact("partial", 1_000_000), fact("remote", 2_000_000, peer: true),
                fact("accurate", full), fact("rounded", full - 3), fact("long", full + 1_200_000),
                fact("free", 0), fact("unattributed", 100, snapshot: false),
                fact("mixed", 200, actual: true), fact("single", 400, calls: 1),
            ])
        }
        func verify() throws {
            try Oracle.within(fixture) {
                let store = try fixture.readOnlyStore()
                defer { store.close() }
                let filter = UsageLedgerFilter(grain: .day, periodFrom: day, periodTo: day, measurementSources: Fixture.sources)
                func read() throws -> [String?: [Int64]] {
                    try store.measureSums(filter, grouping: .childSession,
                        measures: [.apiPrice, .reportRecorded, .reportEstimated, .contextTier, .apiUnpriced])
                }
                let result = try read()
                XCTAssertEqual(result, try onLegacyEngine { try read() })
                XCTAssertEqual(result.count, 9)
                for id in ["partial", "remote"] { XCTAssertEqual(result[id], [full, 0, full, 1, 0], id) }
                let preserved: [String: Int64] = ["accurate": full, "rounded": full - 3, "long": full + 1_200_000,
                                    "free": 0, "unattributed": 100, "mixed": 230, "single": 400]
                for (id, price) in preserved {
                    XCTAssertEqual(result[id], [price, price, 0, 0, 0], id)
                }
                let original = try store.factState(installationID: Fixture.local,
                    measurementSource: CLILedgerLane.codexCLI.measurementSource, sourceEventID: "cli-day-v1-partial", grain: .day)
                XCTAssertEqual(original?.money.first?.amount.value, 1_000_000, "No destructive rewrite of source history")
            }
        }
        try verify()
        try Oracle.buildAll(fixture)
        try verify()
    }
}
