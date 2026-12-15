import ClaudeVisualizerCore
import Foundation
import VisualizerCollectorKit
import XCTest

/// The collector document (`CollectorState`) through today's Mac code path:
/// encode → `NetworkStateProjection` (what the peer listener serves) →
/// `PeerState.decode` (what the Mac's Other Mac client reads).
///
/// The golden fixture `Tests/Fixtures/linux-collector/collector-state.json`
/// is shared: P4 builds its Hermes/OpenCode rows in this shape and P6 runs it
/// end to end on the Mac.
final class CollectorContractTests: XCTestCase {
    private static func date(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    /// The fixture as the contract builds it: one Linux session whose
    /// machine, tool, model and backend are four distinct values, and one row
    /// whose backend was not read.
    static let golden = CollectorState(
        machineName: "linux-fixture",
        generatedAt: date("2026-11-12T08:00:00Z"),
        sessions: [
            CollectorSession(
                id: "fixture-hermes-1", provider: "hermes", role: "session", status: "working",
                operationalState: "working", model: "fixture-model-alpha",
                backendProvider: "fixture-backend-beta", route: "Fixture Route",
                contextUsed: 50_000, contextLimit: 200_000, tokens: CollectorTokens(total: 1_200),
                timestamps: CollectorTimestamps(startedAt: date("2026-11-12T07:30:00Z"),
                                                lastActiveAt: date("2026-11-12T07:59:00Z"))
            ),
            CollectorSession(id: "fixture-opencode-1", provider: "opencode", role: "session",
                             status: "available", model: "fixture-model-gamma"),
        ]
    )

    func testGoldenFixtureIsTheContractsEncoding() throws {
        let encoded = try LinuxFixtures.jsonObject(try Self.golden.encoded())
        let committed = try LinuxFixtures.jsonObject(try Data(contentsOf: LinuxFixtures.collectorState))
        XCTAssertEqual(encoded, committed)
    }

    func testUnknownStaysAbsent() throws {
        let document = try LinuxFixtures.jsonObject(try Self.golden.encoded())
        let rows = try XCTUnwrap(document["sessions"] as? [[String: Any]])
        let unknown = try XCTUnwrap(rows.first { $0["id"] as? String == "fixture-opencode-1" })
        for key in ["backendProvider", "route", "operationalState", "tokens", "costs", "timestamps",
                    "contextUsed", "contextLimit", "contextFraction", "displayName"] {
            XCTAssertNil(unknown[key], "\(key) was not read, so it is absent")
        }
        XCTAssertEqual(unknown["model"] as? String, "fixture-model-gamma")
        XCTAssertEqual(unknown["provider"] as? String, "opencode")
        // No tool's limits were read: no rateLimits block at all (Claude's
        // stay unknown on Linux; nothing is zero-filled).
        XCTAssertNil(document["rateLimits"])
        // Four separate values on the known row.
        let known = try XCTUnwrap(rows.first { $0["id"] as? String == "fixture-hermes-1" })
        let values = [document["machineName"], known["provider"], known["model"], known["backendProvider"]]
            .compactMap { $0 as? String }
        XCTAssertEqual(values.count, 4)
        XCTAssertEqual(Set(values).count, 4)
    }

    func testCountsFollowTheMacRule() throws {
        let document = try LinuxFixtures.jsonObject(try Self.golden.encoded())
        XCTAssertEqual(document["counts"] as? [String: Int], ["total": 2, "active": 1, "available": 1, "dead": 0])
        let byTool = try XCTUnwrap(document["providerCounts"] as? [String: [String: Int]])
        XCTAssertEqual(byTool["hermes"], ["total": 1, "active": 1, "available": 0, "dead": 0])
        XCTAssertEqual(byTool["opencode"], ["total": 1, "active": 0, "available": 1, "dead": 0])
    }

    /// Today's behaviour through the projection and the Mac's decoder.
    func testRoundTripThroughProjectionAndPeerDecode() throws {
        let projected = try NetworkStateProjection.encode(try Self.golden.encoded())
        let state = try PeerState.decode(projected)
        XCTAssertEqual(state.sessions.count, 2)
        let known = try XCTUnwrap(state.sessions.first { $0.provider == "hermes" })
        let unknown = try XCTUnwrap(state.sessions.first { $0.provider == "opencode" })
        // Tool and model arrive as they were read, separately.
        XCTAssertEqual(known.model, "fixture-model-alpha")
        XCTAssertEqual(known.status, "working")
        XCTAssertEqual(known.contextUsed, 50_000)
        XCTAssertEqual(known.contextLimit, 200_000)
        XCTAssertEqual(known.tokens?.total, 1_200)
        XCTAssertEqual(unknown.model, "fixture-model-gamma")
        XCTAssertEqual(unknown.status, "available")
        // Unknown stays unknown through the wire: no tokens, no costs, no
        // context, no route.
        XCTAssertNil(unknown.tokens?.total)
        XCTAssertNil(unknown.costs?.totalUSD)
        XCTAssertNil(unknown.contextUsed)
        XCTAssertNil(unknown.route)
        // The projection keeps a row's backend and never invents one.
        let rows = try XCTUnwrap(try LinuxFixtures.jsonObject(projected)["sessions"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["backendProvider"] as? String }, ["fixture-backend-beta"])
        XCTAssertFalse(rows.contains { ($0["backendProvider"] as? String).map { ["opencode", "fixture-model-gamma"].contains($0) } ?? false })
    }

    /// Was the named expected failure P1 left for P6
    /// (docs/LINUX-COLLECTOR-PLAN.md): the Mac lost a Linux row's backend and
    /// route, and the peer listener labelled every peer "Other Mac". P6 added
    /// them additively; each assertion below is the flipped one.
    func testBackendRouteAndMachineNameSurviveSinceP6() throws {
        let projected = try NetworkStateProjection.encode(try Self.golden.encoded())
        let document = try LinuxFixtures.jsonObject(projected)
        let rows = try XCTUnwrap(document["sessions"] as? [[String: Any]])
        let known = try XCTUnwrap(rows.first { $0["provider"] as? String == "hermes" })
        XCTAssertEqual(known["route"] as? String, "Fixture Route", "route is in the projection's row allowlist")
        XCTAssertEqual(document["machineName"] as? String, "linux-fixture",
                       "the Linux collector sends its own hostname")
        XCTAssertEqual(document["platform"] as? String, "linux")

        let state = try PeerState.decode(projected)
        let session = try XCTUnwrap(state.sessions.first { $0.provider == "hermes" })
        XCTAssertEqual(session.route, "Fixture Route")
        XCTAssertEqual(session.backendProvider, "fixture-backend-beta")
        XCTAssertEqual(state.machineName, "linux-fixture")
        XCTAssertEqual(state.platform, "linux")
        XCTAssertEqual(state.reportedMachineLabel, "linux-fixture")
    }

    func testSeamsCollectReadOnlyAndKeepAFailingToolUnknown() throws {
        struct Reader: SessionCollector {
            let provider: String
            let rows: [CollectorSession]
            let fails: Bool
            func collect(processes: ProcessTable, now: Date) throws -> CollectorReading {
                if fails { throw CocoaError(.fileReadNoPermission) }
                return CollectorReading(sessions: rows.filter { _ in processes.process(pid: 42) != nil })
            }
        }
        let processes = FixedProcessTable([CollectorProcess(pid: 42, startedAt: Self.date("2026-11-12T07:30:00Z"))],
                                          openFiles: [42: ["rollout-fixture.jsonl"]])
        XCTAssertEqual(processes.openFilePaths(pid: 42), ["rollout-fixture.jsonl"])
        XCTAssertNil(processes.openFilePaths(pid: 7), "a missing process is unknown, not empty")
        let state = CollectorState.collect(
            machineName: "linux-fixture", now: Self.date("2026-11-12T08:00:00Z"),
            collectors: [Reader(provider: "hermes", rows: [Self.golden.sessions[0]], fails: false),
                         Reader(provider: "codex", rows: [], fails: true)],
            processes: processes)
        XCTAssertEqual(state.sessions.map(\.id), ["fixture-hermes-1"])
        XCTAssertTrue(state.rateLimits.isEmpty)
        XCTAssertEqual(state.unreadProviders, ["codex"])
    }

    // MARK: - Roster bound (the peer reader rejects more than 64 rows whole)

    private static func roots(_ count: Int, deadEvery: Int? = nil) -> [CollectorSession] {
        (0..<count).map { index in
            let dead = deadEvery.map { index % $0 == 0 } ?? false
            return CollectorSession(
                id: "fixture-root-\(index)", provider: index % 2 == 0 ? "hermes" : "opencode", role: "session",
                status: dead ? "dead" : (index % 3 == 0 ? "working" : "available"), model: "fixture-model-alpha")
        }
    }

    func testOverLimitRosterIsCappedOnTheWireButCountedInFull() throws {
        let budget = DomainTiming.Peer.publishedSessionBudget
        XCTAssertLessThanOrEqual(budget, DomainTiming.Peer.maxDecodedSessions)
        // 65 and 100 are the sizes that made the peer reader reject the whole
        // snapshot before the cap existed.
        for count in [1, budget, budget + 1, 64, 65, 100] {
            let rows = Self.roots(count)
            let state = CollectorState(machineName: "linux-fixture", generatedAt: Self.date("2026-11-12T08:00:00Z"),
                                       sessions: rows)
            let encoded = try state.encoded()
            // The whole path the Mac's Other Mac client takes must succeed.
            let projected = try NetworkStateProjection.encode(encoded)
            let decoded = try PeerState.decode(projected)
            XCTAssertEqual(decoded.sessions.count, min(count, budget), "\(count) roots")
            // The wire rows are the first ones, in order (the projection
            // pseudonymizes ids, so check the encoded document itself).
            let wire = try XCTUnwrap(try LinuxFixtures.jsonObject(encoded)["sessions"] as? [[String: Any]])
            XCTAssertEqual(wire.compactMap { $0["id"] as? String }, rows.prefix(budget).map(\.id))
            // Counts and per-tool counts describe the whole roster, pre-cap.
            let document = try LinuxFixtures.jsonObject(projected)
            let working = rows.filter { $0.status == "working" }.count
            XCTAssertEqual(document["counts"] as? [String: Int],
                           ["total": count, "active": working, "available": count - working, "dead": 0])
            let byTool = try XCTUnwrap(document["providerCounts"] as? [String: [String: Int]])
            for tool in ["hermes", "opencode"] {
                let own = rows.filter { $0.provider == tool }
                if own.isEmpty { XCTAssertNil(byTool[tool]); continue }
                XCTAssertEqual(byTool[tool]?["total"], own.count, "\(tool) at \(count) roots")
                XCTAssertEqual(byTool[tool]?["active"], own.filter { $0.status == "working" }.count)
            }
        }
    }

    func testDeadRootsAreNotPublishedOrCounted() throws {
        let rows = Self.roots(10, deadEvery: 2)
        let state = CollectorState(machineName: nil, generatedAt: Self.date("2026-11-12T08:00:00Z"), sessions: rows)
        let document = try LinuxFixtures.jsonObject(try state.encoded())
        let wire = try XCTUnwrap(document["sessions"] as? [[String: Any]])
        XCTAssertEqual(wire.count, 5)
        XCTAssertFalse(wire.contains { $0["status"] as? String == "dead" })
        XCTAssertEqual((document["counts"] as? [String: Int])?["total"], 5)
    }

    // MARK: - Collection failure is kept, never a known zero

    private struct Reader: SessionCollector {
        let provider: String
        let rows: [CollectorSession]
        let fails: Bool
        func collect(processes: ProcessTable, now: Date) throws -> CollectorReading {
            if fails { throw CocoaError(.fileReadNoPermission) }
            return CollectorReading(sessions: rows)
        }
    }

    private func collected(_ readers: [Reader]) throws -> (state: CollectorState, document: NSDictionary, peer: PeerState) {
        let state = CollectorState.collect(machineName: "linux-fixture", now: Self.date("2026-11-12T08:00:00Z"),
                                           collectors: readers, processes: FixedProcessTable([]))
        let encoded = try state.encoded()
        let projected = try NetworkStateProjection.encode(encoded)
        let wire = try LinuxFixtures.jsonObject(projected)
        XCTAssertEqual(wire["unreadProviders"] as? [String], state.unreadProviders.isEmpty ? nil : state.unreadProviders)
        if !state.unreadProviders.isEmpty {
            XCTAssertNil((wire["counts"] as? [String: Int])?["total"])
        }
        return (state, try LinuxFixtures.jsonObject(encoded), try PeerState.decode(projected))
    }

    func testFailedReadAndEmptyRecoveryDifferEvenAtTheSameTimestamp() throws {
        let failed = try collected([Reader(provider: "codex", rows: [], fails: true)]).peer
        let recovered = try collected([Reader(provider: "codex", rows: [], fails: false)]).peer
        XCTAssertEqual(failed.generatedAt, recovered.generatedAt)
        XCTAssertEqual(failed.sessions, recovered.sessions)
        XCTAssertNotEqual(failed, recovered)
        XCTAssertEqual(failed.unreadProviders, ["codex"])
        XCTAssertTrue(recovered.unreadProviders.isEmpty)
        XCTAssertEqual(failed.sessionCoverageWarning(freshness: .live),
                       VisualizerLocalization.format("Session data unavailable for %@.", "Codex"))
        XCTAssertNil(failed.sessionCoverageWarning(freshness: .stale))
        XCTAssertNil(failed.sessionCoverageWarning(freshness: .unreachable))
        XCTAssertNil(recovered.sessionCoverageWarning(freshness: .live))
    }

    func testAllRegisteredReadersCanReportFailure() throws {
        let readers = CollectorReaders.providers.map { Reader(provider: $0, rows: [], fails: true) }
        let peer = try collected(readers).peer
        XCTAssertEqual(peer.unreadProviders, CollectorReaders.providers.sorted())
        XCTAssertEqual(peer.sessionCoverageWarning(freshness: .live),
                       VisualizerLocalization.format("Session data unavailable for %@.", "Claude, Codex, Hermes, OpenCode, Antigravity"))
    }

    func testAllReadersFailingPublishesNoCountsAndNamesWhoFailed() throws {
        let (state, document, peer) = try collected([
            Reader(provider: "claude", rows: [], fails: true),
            Reader(provider: "codex", rows: [], fails: true),
        ])
        XCTAssertEqual(state.unreadProviders, ["claude", "codex"])
        XCTAssertEqual(peer.unreadProviders, ["claude", "codex"])
        XCTAssertTrue(peer.sessions.isEmpty)
        XCTAssertNil(document["counts"], "unknown is absent, not 0")
        XCTAssertEqual((document["providerCounts"] as? [String: Any])?.count, 0)
        XCTAssertEqual(document["unreadProviders"] as? [String], ["claude", "codex"])
        XCTAssertEqual((document["sessions"] as? [Any])?.count, 0)
        // The error text (which can carry a path) is never in the document.
        let text = String(decoding: try state.encoded(), as: UTF8.self)
        XCTAssertFalse(text.contains("NoPermission"))
    }

    func testPartialFailureWithholdsTotalsButKeepsWhatWasRead() throws {
        let (state, document, peer) = try collected([
            Reader(provider: "hermes", rows: [Self.golden.sessions[0]], fails: false),
            Reader(provider: "codex", rows: [], fails: true),
        ])
        XCTAssertEqual(state.unreadProviders, ["codex"])
        XCTAssertEqual(peer.unreadProviders, ["codex"])
        XCTAssertEqual(peer.sessions.map(\.provider), ["hermes"])
        XCTAssertNil(document["counts"], "a total missing a tool's rows is not published as a total")
        XCTAssertEqual(document["unreadProviders"] as? [String], ["codex"])
        let byTool = try XCTUnwrap(document["providerCounts"] as? [String: [String: Int]])
        XCTAssertEqual(byTool["hermes"], ["total": 1, "active": 1, "available": 0, "dead": 0])
        XCTAssertNil(byTool["codex"], "the unread tool has no counts at all")
        XCTAssertEqual((document["sessions"] as? [[String: Any]])?.map { $0["id"] as? String }, ["fixture-hermes-1"])
    }

    /// Control: a reader that succeeds and finds nothing IS a known zero.
    func testSuccessfulEmptyReadingIsAKnownZero() throws {
        let (state, document, peer) = try collected([Reader(provider: "hermes", rows: [], fails: false)])
        XCTAssertEqual(state.unreadProviders, [])
        XCTAssertTrue(peer.unreadProviders.isEmpty)
        XCTAssertNil(document["unreadProviders"])
        XCTAssertEqual(document["counts"] as? [String: Int], ["total": 0, "active": 0, "available": 0, "dead": 0])
    }

    /// Control: a fully successful non-empty pass publishes counts, no failure.
    func testSuccessfulNonEmptyReadingPublishesCounts() throws {
        let (state, document, peer) = try collected([
            Reader(provider: "hermes", rows: [Self.golden.sessions[0]], fails: false),
            Reader(provider: "opencode", rows: [Self.golden.sessions[1]], fails: false),
        ])
        XCTAssertEqual(state.unreadProviders, [])
        XCTAssertTrue(peer.unreadProviders.isEmpty)
        XCTAssertNil(document["unreadProviders"])
        XCTAssertEqual(document["counts"] as? [String: Int], ["total": 2, "active": 1, "available": 1, "dead": 0])
    }
}
