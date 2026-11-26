@testable import ClaudeVisualizerCore
import Foundation
import XCTest

// #127 review pass 1. Named to sort after LinuxCompatTests.swift (see
// LinuxIdleWorkRulesTests.swift for the batch-order note).
//
// The row type below has the SHAPE of the app's `ClaudeSession` (identifiers,
// optionals, dates, floats, nested arrays and dictionaries, an enum with
// payloads, a per-instance UUID, and the three stamps the app leaves out of its
// fingerprint). The app wires the same Core types in; the Mac regression runner
// (Tests/RegressionTests/IdleCPU127Tests.swift) and PeerSessionViewTests run the
// real `ClaudeSession` and exporter, which cannot build here.

private struct HookBlock: Equatable {
    let id = UUID()            // minted per instance, as in HookBlockEntry
    var cwd: String
    var text: String
}

private struct ChildRow {
    var id: String
    var isActive: Bool
    var tokens: Int
    var activeTools: [String]
}

private enum RouteVerdict {
    case unknown
    case primary(String)
    case fallback(model: String, position: Int)
}

private struct SessionRow {
    var id = "s1"
    var provider = "hermes"
    var pid = 4242
    var status = "available"
    var model: String? = "model-a"
    var providerName: String? = "route-a"
    var route: RouteVerdict? = .primary("primary-a")
    var tokens = 1_200
    var weeklyTokens = 300
    var costUSD = 0.0125
    var startedAt = Date(timeIntervalSince1970: 1_794_550_000)
    var endedAt: Date?
    var currentTaskStart: Date?
    var children = [ChildRow(id: "c1", isActive: true, tokens: 10, activeTools: ["bash"])]
    var turns = [TurnInfo(startDate: Date(timeIntervalSince1970: 1_794_550_100), durationMs: 2_000)]
    var toolCounts = ["bash": 3, "read": 9]
    var hookBlocks = [HookBlock(cwd: "/p", text: "blocked")]
    var contextFraction: Double? = 0.25
    // Stamps the app leaves out of the fingerprint.
    var sourceObservedAt: Date?
    var jsonlFileAge = 0.0
    var labelOrdinal: Int?
}

private struct Encodable_: Encodable {
    var id: String
    var status: String
    var tokens: Int
}

private let volatile: Set<String> = ["sourceObservedAt", "jsonlFileAge", "labelOrdinal"]

final class LinuxPublicationGateTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_794_560_000)

    // MARK: Export pipeline — admission runs before projection and encoding

    /// What the exporter does per call: the fingerprint of the inputs, then (only
    /// when admitted) projection and JSON encoding. `encodes` counts the real
    /// `JSONEncoder` work.
    private final class Exporter {
        var pipeline = ExternalStatePublicationPipeline()
        var projections = 0
        var encodes = 0
        var published: [Int] = []
        var clockDerived = false

        func export(second: Int, rows: [SessionRow], extras: [Any] = [], now: Date) {
            let inputs: [Any] = [rows as Any, extras as Any]
            let data = pipeline.produce(
                now: now,
                inputKey: { self.clockDerived ? nil : SemanticDigest.canonical(inputs, ignoring: volatile) },
                build: {
                    self.projections += 1
                    let projected = rows.map { Encodable_(id: $0.id, status: $0.status, tokens: $0.tokens) }
                    self.encodes += 1
                    return try? JSONEncoder().encode(projected)
                }
            )
            if data != nil { published.append(second) }
        }
    }

    private func idleRow(at second: Int) -> SessionRow {
        // Hermes re-stamps every read; jsonlFileAge is now - mtime; the hook
        // block is rebuilt (new UUID) every scan.
        var row = SessionRow()
        row.sourceObservedAt = start.addingTimeInterval(TimeInterval(second))
        row.jsonlFileAge = Double(second) + 0.37
        row.hookBlocks = [HookBlock(cwd: "/p", text: "blocked")]
        return row
    }

    func testUnchangedInputsAreNeitherProjectedNorEncodedOverOneMinute() {
        let exporter = Exporter()
        for second in 0..<60 {
            exporter.export(second: second, rows: [idleRow(at: second)], now: start.addingTimeInterval(TimeInterval(second)))
        }
        // Before: 60 projections + 60 encodes (and a decode and re-encode per
        // call inside the old gate). Now the fingerprint is the only per-call
        // work; projection and encoding run for the heartbeat only.
        XCTAssertEqual(exporter.pipeline.keyedCount, 60)
        XCTAssertEqual(exporter.projections, 6)
        XCTAssertEqual(exporter.encodes, 6, "JSON encoding ran six times in a minute, not sixty")
        XCTAssertEqual(exporter.pipeline.builtCount, 6)
        XCTAssertEqual(exporter.published, [0, 10, 20, 30, 40, 50], "the 10 s heartbeat keeps generatedAt moving")
        XCTAssertEqual(exporter.pipeline.gate.skippedCount, 54)
    }

    func testEveryKindOfRealChangeIsBuiltOnTheSamePass() {
        let changes: [(String, (inout SessionRow) -> Void)] = [
            ("status", { $0.status = "working" }),
            ("process id", { $0.pid = 4243 }),
            ("model", { $0.model = "model-b" }),
            ("provider", { $0.providerName = "route-b" }),
            ("routing", { $0.route = .fallback(model: "m", position: 1) }),
            ("tokens", { $0.tokens += 1 }),
            ("weekly tokens", { $0.weeklyTokens += 1 }),
            ("cost", { $0.costUSD += 0.0001 }),
            ("a child's state", { $0.children[0].isActive = false }),
            ("a child's tools", { $0.children[0].activeTools = [] }),
            ("a new child", { $0.children.append(ChildRow(id: "c2", isActive: true, tokens: 0, activeTools: [])) }),
            ("session end", { $0.endedAt = Date(timeIntervalSince1970: 1_794_559_000) }),
            ("a completed turn", { $0.turns.append(TurnInfo(startDate: Date(timeIntervalSince1970: 1_794_559_500), durationMs: 5)) }),
            ("tool counts", { $0.toolCounts["bash"] = 4 }),
            ("context", { $0.contextFraction = 0.26 }),
            ("hook block text", { $0.hookBlocks[0].text = "blocked again" }),
        ]
        for (name, change) in changes {
            let exporter = Exporter()
            exporter.export(second: 0, rows: [idleRow(at: 0)], now: start)
            exporter.export(second: 1, rows: [idleRow(at: 1)], now: start.addingTimeInterval(1))
            XCTAssertEqual(exporter.projections, 1, "setup for \(name): the unchanged second pass built nothing")
            var changed = idleRow(at: 2)
            change(&changed)
            exporter.export(second: 2, rows: [changed], now: start.addingTimeInterval(2))
            XCTAssertEqual(exporter.projections, 2, "a change in \(name) is projected and encoded on the same pass")
            XCTAssertEqual(exporter.published, [0, 2], "\(name)")
        }
        // A session joining or leaving, and a quota/limit input beside the rows.
        let exporter = Exporter()
        exporter.export(second: 0, rows: [idleRow(at: 0)], extras: ["limit:40"], now: start)
        exporter.export(second: 1, rows: [idleRow(at: 1)], extras: ["limit:40"], now: start.addingTimeInterval(1))
        exporter.export(second: 2, rows: [idleRow(at: 2)], extras: ["limit:41"], now: start.addingTimeInterval(2))
        var other = SessionRow(); other.id = "s2"
        exporter.export(second: 3, rows: [idleRow(at: 3), other], extras: ["limit:41"], now: start.addingTimeInterval(3))
        exporter.export(second: 4, rows: [other], extras: ["limit:41"], now: start.addingTimeInterval(4))
        XCTAssertEqual(exporter.published, [0, 2, 3, 4])
    }

    func testAClockDerivedExportIsBuiltEveryPassSoATimerKeepsAdvancing() {
        let exporter = Exporter()
        exporter.clockDerived = true   // a session is running a timer
        for second in 0..<5 {
            exporter.export(second: second, rows: [idleRow(at: second)], now: start.addingTimeInterval(TimeInterval(second)))
        }
        XCTAssertEqual(exporter.projections, 5)
        XCTAssertEqual(exporter.published, [0, 1, 2, 3, 4])
        // The timer stops: gated again, fingerprint taken once and remembered.
        exporter.clockDerived = false
        exporter.export(second: 5, rows: [idleRow(at: 5)], now: start.addingTimeInterval(5))
        exporter.export(second: 6, rows: [idleRow(at: 6)], now: start.addingTimeInterval(6))
        XCTAssertEqual(exporter.published, [0, 1, 2, 3, 4, 5])
    }

    func testUnfingerprintableInputsAreAlwaysBuilt() {
        struct WithClosure { var run: () -> Int }
        let exporter = Exporter()
        for second in 0..<3 {
            exporter.export(second: second, rows: [idleRow(at: second)], extras: [WithClosure(run: { 1 })],
                            now: start.addingTimeInterval(TimeInterval(second)))
        }
        XCTAssertEqual(exporter.published, [0, 1, 2], "fail open: an input that cannot be fingerprinted is never deduplicated")
    }

    func testAFailedBuildIsNotRememberedAndABackwardsClockPublishes() {
        var pipeline = ExternalStatePublicationPipeline()
        let key: [UInt8] = [1, 2, 3]
        XCTAssertNil(pipeline.produce(now: start, inputKey: { key }, build: { nil }))
        let data = pipeline.produce(now: start.addingTimeInterval(1), inputKey: { key }, build: { Data("ok".utf8) })
        XCTAssertNotNil(data, "the failed build left nothing admitted")
        XCTAssertNil(pipeline.produce(now: start.addingTimeInterval(2), inputKey: { key }, build: { Data("again".utf8) }))
        XCTAssertNotNil(pipeline.produce(now: start.addingTimeInterval(-5), inputKey: { key }, build: { Data("back".utf8) }),
                        "a clock that moved backwards builds rather than going quiet")
        XCTAssertEqual(pipeline.builtCount, 3)
    }

    // MARK: Scan publication — the observed arrays

    func testUnchangedFullScansPublishOnceOverOneMinuteOfScans() {
        var gate = ScanPublicationGate(ignoring: volatile)
        var assigned = 0
        // 20 full scans: one minute at the three-second cadence. Each scan
        // rebuilds the rows from scratch (new UUIDs, fresh stamps, a different
        // roster ordinal assigned later) and found nothing new. Before: 20
        // assignments, each re-evaluating every view that reads the array.
        for scan in 0..<20 {
            var row = idleRow(at: scan * 3)
            row.labelOrdinal = scan % 2 == 0 ? nil : 2
            if gate.admit([row]) { assigned += 1 }
        }
        XCTAssertEqual(assigned, 1)
        XCTAssertEqual(gate.publishedCount, 1)
        XCTAssertEqual(gate.skippedCount, 19)
    }

    func testEveryTransitionPublishesOnTheScanThatSeesIt() {
        let transitions: [(String, (inout SessionRow) -> Void)] = [
            ("status", { $0.status = "working" }),
            ("process liveness", { $0.pid = 0 }),
            ("model", { $0.model = "model-b" }),
            ("provider", { $0.providerName = "route-b" }),
            ("tokens", { $0.tokens += 1 }),
            ("cost", { $0.costUSD += 0.0001 }),
            ("a child", { $0.children[0].isActive = false }),
            ("a run timer", { $0.currentTaskStart = Date(timeIntervalSince1970: 1_794_559_900) }),
            ("an end time", { $0.endedAt = Date(timeIntervalSince1970: 1_794_559_000) }),
            ("a turn", { $0.turns.append(TurnInfo(startDate: Date(timeIntervalSince1970: 1_794_559_500), durationMs: 5)) }),
        ]
        for (name, change) in transitions {
            var gate = ScanPublicationGate(ignoring: volatile)
            XCTAssertTrue(gate.admit([idleRow(at: 0)]))
            XCTAssertFalse(gate.admit([idleRow(at: 3)]))
            var changed = idleRow(at: 6)
            change(&changed)
            XCTAssertTrue(gate.admit([changed]), "\(name) publishes on the scan that sees it")
            XCTAssertFalse(gate.admit([changed]), "\(name): and the next unchanged scan does not")
        }
        // The roster itself: a session appearing, disappearing, or reordering.
        var gate = ScanPublicationGate(ignoring: volatile)
        var second = SessionRow(); second.id = "s2"
        XCTAssertTrue(gate.admit([idleRow(at: 0)]))
        XCTAssertTrue(gate.admit([idleRow(at: 1), second]))
        XCTAssertTrue(gate.admit([second, idleRow(at: 2)]), "the order the UI draws is content")
        XCTAssertTrue(gate.admit([second]))
        XCTAssertTrue(gate.admit([]))
    }

    func testAFastScanMutationMakesTheNextFullScanPublish() {
        // The fast scan edits the observed rows in place between full scans. The
        // next full scan's rows equal the LAST FULL scan's, but not what the
        // observed array holds now, so the gate must be invalidated by the fast
        // scan or the stale edit would survive.
        var gate = ScanPublicationGate(ignoring: volatile)
        XCTAssertTrue(gate.admit([idleRow(at: 0)]))
        XCTAssertFalse(gate.admit([idleRow(at: 3)]))
        gate.invalidate()                      // fast scan flipped a row to working
        XCTAssertTrue(gate.admit([idleRow(at: 6)]), "the full scan restores the authoritative rows")
        XCTAssertFalse(gate.admit([idleRow(at: 9)]))
    }

    func testIgnoredFieldsAreTheOnlyOnesThatCanMoveWithoutPublishing() {
        var gate = ScanPublicationGate(ignoring: volatile)
        var base = idleRow(at: 0)
        XCTAssertTrue(gate.admit([base]))
        base.sourceObservedAt = Date(timeIntervalSince1970: 1)
        base.jsonlFileAge = 99
        base.labelOrdinal = 3
        XCTAssertFalse(gate.admit([base]))
        // The same gate with nothing ignored sees those stamps.
        var strict = ScanPublicationGate()
        XCTAssertTrue(strict.admit([idleRow(at: 0)]))
        XCTAssertTrue(strict.admit([idleRow(at: 1)]))
    }

    // MARK: SemanticDigest

    func testDigestIsCompleteAndCanonical() throws {
        let a = SessionRow()
        XCTAssertEqual(SemanticDigest.canonical(a), SemanticDigest.canonical(SessionRow()))
        // Dictionary and Set order is not content, however they were built.
        var forward: [String: Int] = [:]
        var backward: [String: Int] = [:]
        for i in 0..<64 { forward["k\(i)"] = i }
        for i in (0..<64).reversed() { backward["k\(i)"] = i }
        struct Bag { var counts: [String: Int]; var labels: Set<String>; var nested: [String: [String]] }
        let f = Bag(counts: forward, labels: Set((0..<20).map(String.init)), nested: ["x": ["a"], "y": ["b"]])
        let b = Bag(counts: backward, labels: Set((0..<20).reversed().map(String.init)), nested: ["y": ["b"], "x": ["a"]])
        XCTAssertEqual(SemanticDigest.canonical(f), SemanticDigest.canonical(b))
        var g = f; g.counts["k5"] = 6
        XCTAssertNotEqual(SemanticDigest.canonical(f), SemanticDigest.canonical(g))
        g = f; g.nested["x"] = ["a", "a"]
        XCTAssertNotEqual(SemanticDigest.canonical(f), SemanticDigest.canonical(g))

        // Optionals, enum payloads and array order all matter.
        var s = SessionRow(); s.model = nil
        XCTAssertNotEqual(SemanticDigest.canonical(SessionRow()), SemanticDigest.canonical(s))
        s = SessionRow(); s.route = .fallback(model: "m", position: 1)
        var t = SessionRow(); t.route = .fallback(model: "m", position: 2)
        XCTAssertNotEqual(SemanticDigest.canonical(s), SemanticDigest.canonical(t))
        t.route = .unknown
        XCTAssertNotEqual(SemanticDigest.canonical(SessionRow()), SemanticDigest.canonical(t))
        let c1 = ChildRow(id: "1", isActive: true, tokens: 1, activeTools: [])
        let c2 = ChildRow(id: "2", isActive: true, tokens: 1, activeTools: [])
        XCTAssertNotEqual(SemanticDigest.canonical([c1, c2]), SemanticDigest.canonical([c2, c1]))
        // Shapes cannot collide: ["ab"] vs ["a", "b"], 1 vs 1.0 vs true.
        XCTAssertNotEqual(SemanticDigest.canonical(["ab"]), SemanticDigest.canonical(["a", "b"]))
        XCTAssertNotEqual(SemanticDigest.canonical(1 as Int), SemanticDigest.canonical(1.0 as Double))
        XCTAssertNotEqual(SemanticDigest.canonical(1 as Int), SemanticDigest.canonical(true))
    }

    func testDigestComparesFloatsByBitsAndIgnoresPerInstanceIdentity() {
        XCTAssertEqual(SemanticDigest.canonical(Double.nan), SemanticDigest.canonical(Double.nan), "NaN does not defeat the gate")
        XCTAssertNotEqual(SemanticDigest.canonical(0.0), SemanticDigest.canonical(-0.0))
        XCTAssertEqual(SemanticDigest.canonical(HookBlock(cwd: "/p", text: "t")), SemanticDigest.canonical(HookBlock(cwd: "/p", text: "t")),
                       "a UUID minted per instance is not content")
        XCTAssertNotEqual(SemanticDigest.canonical(HookBlock(cwd: "/p", text: "t")), SemanticDigest.canonical(HookBlock(cwd: "/q", text: "t")))
    }

    func testIgnoringIsByFieldNameAtAnyDepthAndNothingElse() {
        struct Inner { var stamp: Int; var value: Int }
        struct Outer { var stamp: Int; var inner: [Inner] }
        let one = Outer(stamp: 1, inner: [Inner(stamp: 1, value: 7)])
        let two = Outer(stamp: 2, inner: [Inner(stamp: 9, value: 7)])
        let three = Outer(stamp: 2, inner: [Inner(stamp: 9, value: 8)])
        XCTAssertEqual(SemanticDigest.canonical(one, ignoring: ["stamp"]), SemanticDigest.canonical(two, ignoring: ["stamp"]))
        XCTAssertNotEqual(SemanticDigest.canonical(one, ignoring: ["stamp"]), SemanticDigest.canonical(three, ignoring: ["stamp"]))
        XCTAssertNotEqual(SemanticDigest.canonical(one), SemanticDigest.canonical(two))
    }

    func testDigestFailsOpenOnWhatItCannotRead() {
        struct WithClosure { var run: () -> Int }
        XCTAssertNil(SemanticDigest.canonical(WithClosure(run: { 1 })))
        XCTAssertNil(SemanticDigest.canonical([Int.self]))
        // A self-referencing object terminates, and a very deep value fails open.
        final class Node { var next: Node?; var value = 1 }
        let a = Node(); let b = Node(); a.next = b; b.next = a
        XCTAssertNotNil(SemanticDigest.canonical(a))
        var deep: Any = 0
        for _ in 0..<(SemanticDigest.maximumDepth + 5) { deep = [deep] }
        XCTAssertNil(SemanticDigest.canonical(deep))
    }

    func testDigestOfAClassCoversItsSuperclassFields() {
        class Base { var base = 1 }
        final class Derived: Base { var derived = 1 }
        let one = Derived(); let two = Derived()
        XCTAssertEqual(SemanticDigest.canonical(one), SemanticDigest.canonical(two))
        two.base = 2
        XCTAssertNotEqual(SemanticDigest.canonical(one), SemanticDigest.canonical(two))
        two.base = 1; two.derived = 2
        XCTAssertNotEqual(SemanticDigest.canonical(one), SemanticDigest.canonical(two))
    }
}
