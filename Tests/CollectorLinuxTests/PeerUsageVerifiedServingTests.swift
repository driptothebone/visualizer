import Foundation
import Glibc
import XCTest
@testable import ClaudeVisualizerCore

/// #177 C5 (docs/design/incremental-usage-model.md 4.2, I6): the Other Mac
/// listener serves file bytes as they are only when their hash is a verified
/// OUTPUT hash. A repeated input gets the remembered projection output and
/// its ETag, never its own bytes. Every response body here is scanned for
/// keys outside the wire allowlist.
final class PeerUsageVerifiedServingTests: XCTestCase {
    // The privacy scan refuses the tools' dotted names in source.
    private static let agentHarness = UsageHarness(rawValue: "hermes")!
    private static let cliHarness = UsageHarness(rawValue: "codexCLI")!
    private static let baseMs: Int64 = 1_794_700_800_000
    private static let privateValue = "/srv/accounts/alpha/private-notes.txt"

    private var root: URL!
    private var servers: [PeerStateHTTPServer] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("peer-serving-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        for server in servers { server.stop() }
        servers = []
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Fixtures

    private static func fact(_ index: Int, harness: UsageHarness = agentHarness, profile: String? = "alpha",
                             project: String? = "visualizer", billing: BillingClass = .meteredAPI,
                             grain: UsageLedgerPeriodGrain = .day, event: String? = nil,
                             counts: UsageLedgerCounts? = nil, money: [UsageLedgerMoneyAmount] = []) -> UsageLedgerFact {
        let at = baseMs - Int64(index % 400) * 21_600_000
        return UsageLedgerFact(
            installationID: "fixture-installation", measurementSource: "fixture-source",
            sourceEventID: event ?? "event-\(index)", sourceRevision: Int64(index % 7), harness: harness,
            profileID: profile, projectID: project, parentSessionID: "parent-\(index % 50)", childSessionID: "child-\(index)",
            provider: "provider-a", model: "model-\(index % 5)", billingClass: billing, quality: .exactSourceRecorded,
            periodGrain: grain, dayKey: grain == .day ? AccountingCalendar.dayKey(forMs: at) : nil,
            weekKey: grain == .week ? AccountingCalendar.weekKey(forMs: at) : nil,
            counts: counts ?? UsageLedgerCounts(totalTokens: Int64(1_000 + index), inputTokens: Int64(600 + index),
                                                outputTokens: 400, apiCallCount: 3),
            money: money, sourceAtMs: at, observedAtMs: at + 1_000)
    }

    private static func document(_ facts: [UsageLedgerFact], shareNames: Bool = false,
                                 prices: [String: SelfHostedModels.Resolution] = [:]) -> PeerUsageExchange.Document {
        var document = PeerUsageExchange.Document(installationID: "fixture-installation", machineID: "fixture-machine",
                                                  machineName: "fixture", ledgerSchema: 6, facts: facts, shareNames: shareNames)
        document.selfHostedPrices = prices
        return document
    }

    private static func published(_ count: Int, offset: Int = 0, shareNames: Bool = true) throws -> PeerUsageExchange.PublishedWire {
        try PeerUsageExchange.publishedWire(document((0..<count).map { fact($0 + offset) }, shareNames: shareNames))
    }

    /// The same document with a private field on its first fact and an
    /// unknown top-level key, as another process could leave it on disk.
    private static func polluted(_ body: Data) throws -> Data {
        let json = try PeerUsageExchange.inflateForTesting(body, limit: PeerUsageExchange.maximumDocumentBytes)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: json) as? [String: Any])
        var facts = try XCTUnwrap(object["facts"] as? [[String: Any]])
        facts[0]["privatePath"] = privateValue
        object["facts"] = facts
        object["hostPath"] = privateValue
        return try PeerUsageExchange.deflateForTesting(try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
    }

    private static func digest(_ data: Data) -> String { UsageLedgerMachineImport.dataDigest(data) }

    /// Only wire-allowlisted keys, and none of the private value.
    private func assertAllowlisted(_ body: Data, file: StaticString = #filePath, line: UInt = #line) throws {
        let json = try PeerUsageExchange.inflateForTesting(body, limit: PeerUsageExchange.maximumDocumentBytes)
        XCTAssertNil(json.range(of: Data(Self.privateValue.utf8)), "the private value never leaves", file: file, line: line)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: json) as? [String: Any], file: file, line: line)
        XCTAssertTrue(Set(object.keys).isSubset(of: PeerUsageExchange.documentKeys), "\(object.keys.sorted())", file: file, line: line)
        let countNames = Set(UsageLedgerCounts().columns.map(\.name))
        let moneyKinds = Set(MoneyKind.factAttachableKinds.map(\.rawValue))
        for case let fact as [String: Any] in try XCTUnwrap(object["facts"] as? [Any], file: file, line: line) {
            XCTAssertTrue(Set(fact.keys).isSubset(of: PeerUsageExchange.factKeys), "\(fact.keys.sorted())", file: file, line: line)
            XCTAssertTrue(Set((fact["counts"] as? [String: Any] ?? [:]).keys).isSubset(of: countNames), file: file, line: line)
            XCTAssertTrue(Set((fact["money"] as? [String: Any] ?? [:]).keys).isSubset(of: moneyKinds), file: file, line: line)
            if let price = fact["selfHostedPrice"] as? [String: Any] {
                XCTAssertEqual(Set(price.keys), ["micros", "name", "provenance", "tokens"], file: file, line: line)
            }
        }
    }

    // MARK: Server

    private func usageURL(_ name: String = "peer-usage.bin") -> URL { root.appendingPathComponent(name) }

    private func makeServer(_ registry: PeerUsageVerifiedBytes) throws -> PeerStateHTTPServer {
        let state = root.appendingPathComponent("state.json")
        if !FileManager.default.fileExists(atPath: state.path) { try Data("{}".utf8).write(to: state) }
        let keys = root.appendingPathComponent("keys-\(servers.count)", isDirectory: true)
        let server = PeerStateHTTPServer(port: 0, statePath: state, usageFactsPath: usageURL(),
                                         keyStore: AccessKeyStore(directory: keys),
                                         accessLog: ServerAccessLog(url: root.appendingPathComponent("access-\(servers.count).log")),
                                         interfaceAddresses: { [] },
                                         ownerQueue: DispatchQueue(label: "c5.owner.\(servers.count)"),
                                         verifiedUsageBytes: registry)
        var started = false
        server.start(network: .init(), onReady: { started = true }, onFailure: { _ in })
        XCTAssertTrue(started)
        servers.append(server)
        XCTAssertTrue(server.waitForPreparedUsageFacts(timeout: 120), "the first document is prepared")
        return server
    }

    /// Writes `bytes` with a modification time no earlier write had, so the
    /// listener sees a stat change even for identical bytes. Renamed into
    /// place, so the listener's 2-second tick never sees a half-stamped file.
    private var stamp = 0
    private func publishFile(_ bytes: Data) throws {
        stamp += 1
        let staged = usageURL("staged-\(stamp).bin")
        try bytes.write(to: staged)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(stamp))],
                                              ofItemAtPath: staged.path)
        guard rename(staged.path, usageURL().path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private func touch() throws {
        stamp += 1
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(stamp))],
                                              ofItemAtPath: usageURL().path)
    }

    private func refresh(_ server: PeerStateHTTPServer) {
        server.prepareUsageFactsIfChanged()
        XCTAssertTrue(server.waitForPreparedUsageFacts(timeout: 120))
    }

    private func fetch(_ server: PeerStateHTTPServer, file: StaticString = #filePath, line: UInt = #line) throws -> (body: Data, tag: String) {
        let port = try XCTUnwrap(server.boundPort, file: file, line: line)
        let request = "GET \(PeerUsageExchange.route) HTTP/1.1\r\nHost: \(DashboardLocalHTTP.authority("127.0.0.1", port: port))\r\nConnection: close\r\n\r\n"
        let reply = try XCTUnwrap(DaemonHarness.http(request, host: "127.0.0.1", port: port), file: file, line: line)
        XCTAssertEqual(reply.status, 200, file: file, line: line)
        let tag = try XCTUnwrap(reply.headers["etag"], file: file, line: line)
        XCTAssertEqual(tag, PeerUsageExchange.entityTag(reply.body), "the ETag is always the served bytes' tag", file: file, line: line)
        try assertAllowlisted(reply.body, file: file, line: line)
        return (reply.body, tag)
    }

    // MARK: I6 server cases

    /// File F carries a private field. The first read projects it (B1, E1);
    /// stat-only changes with identical bytes serve B1 and E1 again with no
    /// projection, and B1's hash is a registered output hash, not F's.
    func testRepeatedInputServesTheFirstProjectionNeverTheInput() throws {
        let file = try Self.polluted(try Self.published(40).bytes)
        try publishFile(file)
        let registry = PeerUsageVerifiedBytes()
        let before = SettledWork.shared.snapshot()
        let server = try makeServer(registry)
        let first = try fetch(server)
        XCTAssertNotEqual(first.body, file)
        XCTAssertEqual(first.body, try PeerUsageExchange.projectedWire(file))
        XCTAssertEqual(server.usageServing.counts.projections, 1)
        XCTAssertEqual(SettledWork.shared.since(before)[.usageProjections], 1)
        XCTAssertTrue(registry.contains(Self.digest(first.body)))
        XCTAssertFalse(registry.contains(Self.digest(file)))

        for round in 1...2 {
            let settled = SettledWork.shared.snapshot()
            try touch()
            refresh(server)
            let again = try fetch(server)
            XCTAssertEqual(again.body, first.body, "round \(round): byte for byte")
            XCTAssertEqual(again.tag, first.tag, "round \(round): same ETag")
            XCTAssertNotEqual(Self.digest(again.body), Self.digest(file))
            XCTAssertTrue(registry.contains(Self.digest(again.body)))
            XCTAssertNil(SettledWork.shared.since(settled)[.usageProjections], "round \(round): no projection")
            XCTAssertEqual(server.usageServing.counts.rememberedInputs, round)
        }
        XCTAssertEqual(server.usageServing.counts.projections, 1)
    }

    /// Once F's entry is evicted (two other inputs since), F is projected
    /// again: B1, never F. A restarted listener (empty caches) does the same.
    func testEvictedOrRestartedInputIsProjectedAgain() throws {
        let file = try Self.polluted(try Self.published(30).bytes)
        try publishFile(file)
        let server = try makeServer(PeerUsageVerifiedBytes())
        let first = try fetch(server)
        for offset in [100, 200] {
            try publishFile(try Self.polluted(try Self.published(30, offset: offset).bytes))
            refresh(server)
            XCTAssertNotEqual(try fetch(server).body, first.body)
        }
        XCTAssertEqual(server.usageServing.counts.projections, 3)
        try publishFile(file)
        refresh(server)
        let back = try fetch(server)
        XCTAssertEqual(server.usageServing.counts.projections, 4, "evicted: projected again")
        XCTAssertEqual(back.body, first.body)
        XCTAssertEqual(back.tag, first.tag)
        XCTAssertNotEqual(back.body, file)

        server.stop()
        let restarted = try makeServer(PeerUsageVerifiedBytes())
        let afterRestart = try fetch(restarted)
        XCTAssertEqual(restarted.usageServing.counts.projections, 1)
        XCTAssertEqual(afterRestart.body, first.body)
        XCTAssertEqual(afterRestart.tag, first.tag)
    }

    /// Publisher-registered bytes are served as they are. The same file with
    /// a field added after publication, or one byte changed, is projected
    /// (or refused), never served raw.
    func testPublisherBytesAreServedRawAndTamperedCopiesAreProjected() throws {
        let registry = PeerUsageVerifiedBytes()
        let wire = try Self.published(60)
        XCTAssertEqual(registry.register(wire), .registered)
        XCTAssertEqual(registry.register(wire), .alreadyRegistered)
        try publishFile(wire.bytes)
        let server = try makeServer(registry)
        let served = try fetch(server)
        XCTAssertEqual(served.body, wire.bytes)
        XCTAssertEqual(served.tag, PeerUsageExchange.entityTag(wire.bytes))
        XCTAssertEqual(server.usageServing.counts.projections, 0)
        XCTAssertEqual(server.usageServing.counts.verifiedFiles, 1)

        // A field added after publication.
        let added = try Self.polluted(wire.bytes)
        try publishFile(added)
        refresh(server)
        let projected = try fetch(server)
        XCTAssertEqual(server.usageServing.counts.projections, 1)
        XCTAssertNotEqual(projected.body, added)
        XCTAssertEqual(projected.body, try PeerUsageExchange.projectedWire(added))

        // One byte changed.
        var flipped = wire.bytes
        let middle = flipped.startIndex + flipped.count / 2
        flipped[middle] ^= 0x5a
        try publishFile(flipped)
        refresh(server)
        let afterFlip = try fetch(server)
        XCTAssertEqual(server.usageServing.counts.projections, 2)
        XCTAssertNotEqual(afterFlip.body, flipped)
        if let output = try? PeerUsageExchange.projectedWire(flipped) {
            XCTAssertEqual(afterFlip.body, output)
        } else {
            XCTAssertEqual(afterFlip.body, projected.body, "an unprojectable file keeps the last good copy")
            // A stat-only change of the same bad bytes projects nothing.
            try touch()
            server.prepareUsageFactsIfChanged()
            _ = server.waitForPreparedUsageFacts(timeout: 30)
            XCTAssertEqual(server.usageServing.counts.projections, 2)
            XCTAssertEqual(server.usageServing.counts.rememberedFailures, 1)
            XCTAssertEqual(try fetch(server).body, projected.body)
        }
    }

    /// A file whose bytes equal an earlier projection's output is served as
    /// it is, with that output's ETag and no projection.
    func testFileEqualToProjectionOutputIsServedAsIs() throws {
        let file = try Self.polluted(try Self.published(25).bytes)
        try publishFile(file)
        let server = try makeServer(PeerUsageVerifiedBytes())
        let first = try fetch(server)
        try publishFile(first.body)
        refresh(server)
        let again = try fetch(server)
        XCTAssertEqual(again.body, first.body)
        XCTAssertEqual(again.tag, first.tag)
        XCTAssertEqual(server.usageServing.counts.projections, 1)
        XCTAssertEqual(server.usageServing.counts.verifiedFiles, 1)
    }

    /// The registry refuses encode output the decoder would not return as is,
    /// and bytes over a bound; the listener then projects them.
    func testRegistryRefusesNonCanonicalOrOversizeBytes() throws {
        var movedProfile = Self.fact(1, harness: Self.cliHarness, profile: nil)
        movedProfile.profileID = "alpha"
        let unsafePrice = SelfHostedModels.Resolution(name: "~/models/private-name", micros: 10, tokens: 1_001, provenance: "your price")
        let safePrice = SelfHostedModels.Resolution(name: "local-model", micros: 10, tokens: 1_001, provenance: "your price")
        let cases: [(String, PeerUsageExchange.Document)] = [
            ("a non-agent profile id moves to project on decode",
             Self.document([Self.fact(0), movedProfile], shareNames: true)),
            ("a price name the decoder drops",
             Self.document([Self.fact(1, billing: .localSelfHosted)], prices: ["fixture-source|event-1": unsafePrice])),
            ("a money kind a fact cannot carry",
             Self.document([Self.fact(2, money: [UsageLedgerMoneyAmount(kind: .fixedSubscriptionFee, amount: try MicroUSD(5))])])),
            ("a count past the wire's integer bound",
             Self.document([Self.fact(3, counts: UsageLedgerCounts(totalTokens: 9_100_000_000_000_000))])),
            ("a price on a fact that is not self-hosted",
             Self.document([Self.fact(1, billing: .meteredAPI)], prices: ["fixture-source|event-1": safePrice])),
        ]
        for (name, document) in cases {
            let wire = try PeerUsageExchange.publishedWire(document)
            let registry = PeerUsageVerifiedBytes()
            guard case .refused = registry.register(wire) else { XCTFail("\(name): refused"); continue }
            XCTAssertFalse(registry.contains(Self.digest(wire.bytes)), name)
            XCTAssertNotEqual(try? PeerUsageExchange.projectedWire(wire.bytes), wire.bytes, "\(name): the projection changes it")
        }
        // Controls: canonical shapes register, including a kept price that a
        // re-encode attaches to every fact sharing its (source, event).
        for document in [Self.document([Self.fact(1, billing: .localSelfHosted)], prices: ["fixture-source|event-1": safePrice]),
                         Self.document([Self.fact(1, billing: .localSelfHosted), Self.fact(1, billing: .meteredAPI, grain: .week)],
                                       prices: ["fixture-source|event-1": safePrice])] {
            let wire = try PeerUsageExchange.publishedWire(document)
            XCTAssertEqual(PeerUsageVerifiedBytes().register(wire), .registered)
            XCTAssertEqual(try PeerUsageExchange.projectedWire(wire.bytes), wire.bytes)
        }

        let wire = try Self.published(3)
        XCTAssertEqual(PeerUsageVerifiedBytes(maximumBytes: wire.bytes.count - 1, maximumFacts: 10).register(wire), .refused("too_large"))
        XCTAssertEqual(PeerUsageVerifiedBytes(maximumBytes: wire.bytes.count, maximumFacts: 2).register(wire), .refused("too_large"))
        XCTAssertEqual(PeerUsageVerifiedBytes(maximumBytes: wire.bytes.count, maximumFacts: 3).register(wire), .registered)

        // A refused publication is projected by the listener.
        let refused = try PeerUsageExchange.publishedWire(cases[0].1)
        let registry = PeerUsageVerifiedBytes()
        _ = registry.register(refused)
        try publishFile(refused.bytes)
        let server = try makeServer(registry)
        let served = try fetch(server)
        XCTAssertEqual(server.usageServing.counts.projections, 1)
        XCTAssertNotEqual(served.body, refused.bytes)
        XCTAssertEqual(served.body, try PeerUsageExchange.projectedWire(refused.bytes))
    }

    /// I6 property: over randomized documents (names on and off, self-hosted
    /// prices valid and not, odd values), registration accepts exactly the
    /// bytes `projectedWire` returns unchanged, and projection is idempotent.
    func testRegistrationAcceptsExactlyTheBytesProjectionKeeps() throws {
        var random = PeerWireRandom(seed: 0xC5_177)
        let harnesses = [Self.agentHarness, Self.cliHarness, UsageHarness(rawValue: "opencode")!, UsageHarness(rawValue: "claudeCode")!]
        let names = ["alpha", "beta team", "~/private", "with/slash", "pu2-looks-opaque", "visualizer"]
        let kinds: [MoneyKind] = MoneyKind.factAttachableKinds + [.fixedSubscriptionFee]
        var registered = 0, refused = 0
        for round in 0..<300 {
            var facts: [UsageLedgerFact] = []
            var prices: [String: SelfHostedModels.Resolution] = [:]
            for slot in 0..<(1 + random.below(8)) {
                let index = round * 16 + slot
                let harness = harnesses[random.below(harnesses.count)]
                let billing: BillingClass = random.below(3) == 0 ? .localSelfHosted : .meteredAPI
                let reuseEvent = slot > 0 && random.below(6) == 0
                var counts = UsageLedgerCounts(totalTokens: Int64(100 + index), outputTokens: Int64(random.below(500)))
                if random.below(25) == 0 { counts.inputTokens = 9_500_000_000_000_000 }
                var money: [UsageLedgerMoneyAmount] = []
                if random.below(3) == 0 { money.append(.init(kind: kinds[random.below(kinds.count)], amount: try MicroUSD(Int64(random.below(9_999))))) }
                var fact = Self.fact(index, harness: harness, profile: names[random.below(names.count)],
                                     project: random.below(2) == 0 ? names[random.below(names.count)] : nil, billing: billing,
                                     grain: reuseEvent ? .week : .day, event: reuseEvent ? facts[0].sourceEventID : nil,
                                     counts: counts, money: money)
                if harness != Self.agentHarness, random.below(8) == 0 { fact.profileID = names[random.below(names.count)] }
                if billing == .localSelfHosted || random.below(10) == 0 {
                    let name = random.below(5) == 0 ? names[random.below(names.count)] : "local-model-\(random.below(3))"
                    let tokens = random.below(10) == 0 ? 1 : SelfHostedModels.canonicalTokens(counts)
                    prices[fact.measurementSource + "|" + fact.sourceEventID] =
                        SelfHostedModels.Resolution(name: name, micros: Int64(random.below(1_000)), tokens: tokens,
                                                    provenance: ["catalogue", "your price", "no price"][random.below(3)])
                }
                facts.append(fact)
            }
            let wire = try PeerUsageExchange.publishedWire(Self.document(facts, shareNames: random.below(2) == 0, prices: prices))
            let projection = try? PeerUsageExchange.projectedWire(wire.bytes)
            switch PeerUsageVerifiedBytes().register(wire) {
            case .registered:
                registered += 1
                XCTAssertEqual(projection, wire.bytes, "round \(round): registered bytes equal their projection")
            case .refused:
                refused += 1
                XCTAssertNotEqual(projection, wire.bytes, "round \(round): refused bytes the projection keeps as they are")
            case .alreadyRegistered:
                XCTFail("a fresh registry")
            }
            if let projection {
                XCTAssertEqual(try PeerUsageExchange.projectedWire(projection), projection, "round \(round): idempotent")
                try assertAllowlisted(projection)
            }
        }
        XCTAssertGreaterThan(registered, 30, "the property is not vacuous")
        XCTAssertGreaterThan(refused, 30, "the property is not vacuous")
    }

    /// A multi-MB document (the owner's Mac publishes 2.98 MB): a launch-time
    /// or foreign file projects once; repeated stat changes project nothing;
    /// the publisher's bytes never project at all.
    func testMultiMegabyteDocumentProjectsAtMostOnce() throws {
        let wire = try Self.published(21_000)
        XCTAssertGreaterThan(wire.bytes.count, 2_980_000, "a multi-MB payload (\(wire.bytes.count) bytes)")
        try publishFile(wire.bytes)

        let launch = try makeServer(PeerUsageVerifiedBytes())
        let first = try fetch(launch)
        XCTAssertEqual(first.body, wire.bytes, "a canonical file projects to itself")
        XCTAssertEqual(launch.usageServing.counts.projections, 1)
        for _ in 0..<3 {
            try touch()
            refresh(launch)
            XCTAssertEqual(try fetch(launch).tag, first.tag)
        }
        XCTAssertEqual(launch.usageServing.counts.projections, 1)
        XCTAssertEqual(launch.usageServing.counts.verifiedFiles, 3)
        launch.stop()

        let registry = PeerUsageVerifiedBytes()
        XCTAssertEqual(registry.register(wire), .registered)
        let published = try makeServer(registry)
        XCTAssertEqual(try fetch(published).body, wire.bytes)
        XCTAssertEqual(published.usageServing.counts.projections, 0)
    }
}

/// Seeded, so a failing round can be replayed.
private struct PeerWireRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
}
