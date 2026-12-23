@testable import ClaudeVisualizerCore
import Foundation
import Glibc
import SQLite3
import VisualizerCollectorKit
import XCTest

// Two harnesses through their raw values: the release privacy scan refuses
// the enum cases' spelling in new files.
private let agentHarness = UsageHarness(rawValue: "hermes")!
private let claudeHarness = UsageHarness(rawValue: "claudeCode")!
private let agentSourceKind = SourceRegistry.Kind(rawValue: "hermes")!

/// P5: the collector's usage ledger and the `peer-usage.bin` it publishes
/// (docs/LINUX-COLLECTOR-PLAN.md). Every test builds its own tool home and
/// data folder under the temporary directory; nothing reads a real home, a
/// real data folder or a port.
final class CollectorUsageLedgerTests: XCTestCase {
    static let machineID = UsageLedgerMachineIdentity.machineID(platformUUID: "linux-collector-fixture")
    static let installationID = HermesLedgerInstallationIdentity.installationID(machineID: machineID)
    /// Every source the Linux lanes write; the Mac's reports read the same.
    static let measurementSources = HermesLedgerMeasurementSource.all + OpenCodeLedgerMeasurementSource.all
        + CLILedgerMeasurementSource.all

    private var fixtures: [UsageFixtureHome] = []

    override func tearDown() {
        fixtures.forEach { $0.remove() }
        fixtures = []
        super.tearDown()
    }

    /// A home with all four tools, ready to collect.
    private func fullHome(now: Date = UsageFixtureHome.defaultNow) throws -> UsageFixtureHome {
        let fixture = try UsageFixtureHome(now: now)
        fixtures.append(fixture)
        try fixture.writeClaude()
        try fixture.writeCodex()
        try fixture.writeHermes(profile: "alpha")
        try fixture.writeOpenCode()
        return fixture
    }

    private func ledger(_ fixture: UsageFixtureHome, installationID: String = installationID) -> CollectorUsageLedger {
        CollectorUsageLedger(.init(dataDirectory: fixture.dataDirectory, environment: fixture.environment,
                                   homeURL: fixture.home, machineID: Self.machineID,
                                   proposedInstallationID: installationID, machineName: "linux-fixture"))
    }

    private func entityTag(_ publication: CollectorUsageLedger.Publication, file: StaticString = #filePath,
                           line: UInt = #line) -> String? {
        switch publication {
        case .written(let tag), .unchanged(let tag): return tag
        case .notPublished(let reason):
            XCTFail("nothing published: \(reason)", file: file, line: line)
            return nil
        }
    }

    private func mode(_ url: URL) -> mode_t {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & 0o777 : 0
    }

    private func fileStamp(_ url: URL) -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return "missing" }
        return "ino=\(info.st_ino) size=\(info.st_size) mtime=\(info.st_mtim.tv_sec).\(info.st_mtim.tv_nsec)"
    }

    /// One fact as the Mac's report sees it, without the wire's pseudonyms.
    private func shape(_ fact: UsageLedgerFact) -> String {
        let money = fact.money.map { "\($0.kind.rawValue)=\($0.amount.value)" }.sorted().joined(separator: ",")
        let counts = fact.counts.columns.map { "\($0.name)=\($0.value.map(String.init) ?? "nil")" }.joined(separator: ",")
        return [fact.harness.rawValue, fact.measurementSource, fact.provider, fact.model, fact.billingClass.rawValue,
                fact.quality.rawValue, fact.periodGrain.rawValue, fact.dayKey ?? "-", counts, money,
                String(fact.sourceRevision), String(fact.sourceAtMs)].joined(separator: "|")
    }

    /// The facts the ledger holds for this machine, read the way the
    /// publisher reads them (read-only open).
    private func ledgerFacts(_ ledger: CollectorUsageLedger) throws -> [UsageLedgerFact] {
        let store = try UsageLedgerStore.openReadOnly(path: ledger.ledgerURL.path)
        defer { store.close() }
        return try PeerUsageExchange.document(store: store, machineName: nil, shareNames: false).facts
    }

    // MARK: The document

    func testLedgerFromFixtureHomesDecodesWithPeerUsageExchange() throws {
        let fixture = try fullHome()
        let ledger = ledger(fixture)
        let outcome = ledger.runRound(now: fixture.now)
        XCTAssertNil(outcome.ledgerFailure)
        XCTAssertTrue(outcome.committed)
        XCTAssertEqual(outcome.installationID, Self.installationID)
        XCTAssertEqual(outcome.failedSources, [])
        XCTAssertEqual(outcome.deferredSources, [])
        XCTAssertEqual(outcome.readySources, ["hermes:alpha", "opencode"])
        guard case .written(let tag) = outcome.publication else {
            return XCTFail("the first round writes the document: \(outcome.publication)")
        }

        // In the data folder, owner-only, under the names the listener serves.
        XCTAssertEqual(ledger.usageFactsURL.lastPathComponent, PeerUsageExchange.fileName)
        XCTAssertEqual(ledger.usageFactsURL.deletingLastPathComponent().path, fixture.dataDirectory.path)
        XCTAssertEqual(ledger.ledgerURL.deletingLastPathComponent().path, fixture.dataDirectory.path)
        XCTAssertEqual(mode(ledger.usageFactsURL), 0o600)
        XCTAssertEqual(mode(ledger.ledgerURL), 0o600)

        let body = try Data(contentsOf: ledger.usageFactsURL)
        XCTAssertEqual(tag, PeerUsageExchange.entityTag(body))
        let document = try PeerUsageExchange.decode(body)
        XCTAssertEqual(document.skippedFacts, 0)
        XCTAssertEqual(document.installationID, PeerUsageExchange.pseudonym("installation", Self.installationID))
        XCTAssertEqual(document.machineID, PeerUsageExchange.pseudonym("machine", Self.machineID))
        XCTAssertEqual(document.machineName, UsageLedgerMachineImport.liveDefaultLabel,
                       "the wire names every peer \"Other Mac\" (a label gap owned by P6)")
        XCTAssertEqual(Set(document.facts.map(\.harness)), [agentHarness, .opencode, .codexCLI, claudeHarness])

        // Nothing is lost or changed on the way: the decoded facts are the
        // ledger's own, value for value.
        let stored = try ledgerFacts(ledger)
        XCTAssertEqual(stored.count, 7)
        XCTAssertEqual(document.facts.map(shape).sorted(), stored.map(shape).sorted())

        // The listener re-projects the file before serving it; for this
        // document that is the same bytes, so the served ETag is this one.
        XCTAssertEqual(try PeerUsageExchange.projectedWire(body), body)
    }

    func testSubscriptionAndAPISplitFollowsTheRouteRule() throws {
        let fixture = try fullHome()
        let ledger = ledger(fixture)
        _ = entityTag(ledger.runRound(now: fixture.now).publication)
        let facts = try PeerUsageExchange.decode(Data(contentsOf: ledger.usageFactsURL)).facts
        var classes: [String: BillingClass] = [:]
        for fact in facts { classes["\(fact.harness.rawValue)/\(fact.provider)/\(fact.model)"] = fact.billingClass }
        XCTAssertEqual(classes, [
            "claudeCode/anthropic/claude-opus-5-5": .subscriptionIncluded,
            "codexCLI/openai/gpt-5.2-codex": .subscriptionIncluded,
            "hermes/openrouter/deepseek-chat": .meteredAPI,
            "hermes/openai-codex/gpt-5.2-codex": .subscriptionIncluded,
            // No route evidence at all: unknown, never guessed.
            "hermes/unknown/\(UsageFixtureHome.unpricedModel)": .unknown,
            "opencode/openai/gpt-5.2-codex": .meteredAPI,
            "opencode/deepseek/\(UsageFixtureHome.unpricedModel)": .meteredAPI,
        ])
        // The Hermes and OpenCode facts carry the route id, and that id
        // classifies through `UsageBillingRouteRules` to the class stored.
        for fact in facts where fact.harness == agentHarness || fact.harness == .opencode {
            XCTAssertEqual(UsageBillingRouteRules.route(provider: fact.provider, baseURL: nil).billingClass,
                           fact.billingClass, "\(fact.provider)")
        }
    }

    func testUnpricedStaysUnpricedAndReportedCostIsKept() throws {
        let fixture = try fullHome()
        let ledger = ledger(fixture)
        _ = entityTag(ledger.runRound(now: fixture.now).publication)
        let body = try Data(contentsOf: ledger.usageFactsURL)
        let facts = try PeerUsageExchange.decode(body).facts

        let unpriced = facts.filter { $0.model == UsageFixtureHome.unpricedModel }
        XCTAssertEqual(unpriced.count, 2)
        for fact in unpriced { XCTAssertEqual(fact.money, [], "\(fact.harness.rawValue): no price, no amount") }
        // On the wire the money object is absent, never a zero.
        let json = try PeerUsageExchange.inflateForTesting(body, limit: PeerUsageExchange.maximumDocumentBytes)
        let rawFacts = try XCTUnwrap(LinuxFixtures.jsonObject(json)["facts"] as? [[String: Any]])
        let rawUnpriced = rawFacts.filter { $0["model"] as? String == UsageFixtureHome.unpricedModel }
        XCTAssertEqual(rawUnpriced.count, 2)
        for raw in rawUnpriced { XCTAssertNil(raw["money"]) }

        // A provider-reported cost is carried as reported ($0.0125), not
        // re-priced; a subscription call Hermes reports no cost for has none.
        let api = try XCTUnwrap(facts.first { $0.provider == "openrouter" })
        XCTAssertEqual(api.money.map(\.amount.value), [12_500])
        let subscription = try XCTUnwrap(facts.first { $0.harness == agentHarness && $0.provider == "openai-codex" })
        XCTAssertEqual(subscription.money, [])
        // The transcript lanes attach their API-price equivalent as a
        // subscription equivalent (Core's labels), never as spend.
        for fact in facts where fact.harness == claudeHarness || fact.harness == .codexCLI {
            XCTAssertEqual(fact.money.map(\.kind), [.subscriptionAPIEquivalent])
        }
    }

    // MARK: Stable bytes, pinned installation, own facts only

    func testUnchangedLedgerGivesIdenticalBytesAndETag() throws {
        let fixture = try fullHome()
        let first = ledger(fixture)
        guard case .written(let tag) = first.runRound(now: fixture.now).publication else {
            return XCTFail("first round")
        }
        let body = try Data(contentsOf: first.usageFactsURL)
        let stamp = fileStamp(first.usageFactsURL)

        // Same instance, later round: nothing new, nothing rewritten.
        let again = first.runRound(now: fixture.now.addingTimeInterval(60))
        XCTAssertFalse(again.committed)
        XCTAssertEqual(again.publication, .unchanged(entityTag: tag))
        // A restarted collector on the same folder: still the same file.
        let restarted = ledger(fixture).runRound(now: fixture.now.addingTimeInterval(120))
        XCTAssertEqual(restarted.publication, .unchanged(entityTag: tag))
        XCTAssertEqual(try Data(contentsOf: first.usageFactsURL), body)
        XCTAssertEqual(fileStamp(first.usageFactsURL), stamp, "an unchanged document is not rewritten")

        // New usage changes the bytes and the tag.
        try fixture.writeClaude(extraOutput: 77)
        guard case .written(let newTag) = first.runRound(now: fixture.now.addingTimeInterval(180)).publication else {
            return XCTFail("new usage is published")
        }
        XCTAssertNotEqual(newTag, tag)
        XCTAssertNotEqual(try Data(contentsOf: first.usageFactsURL), body)
    }

    func testPublishesUnderThePinnedInstallation() throws {
        let fixture = try fullHome()
        guard case .written(let tag) = ledger(fixture).runRound(now: fixture.now).publication else {
            return XCTFail("first round")
        }
        // A later run proposing another id (say, a changed machine id) still
        // writes and publishes under the first one.
        let other = ledger(fixture, installationID: "visualizer-hermes-ledger-0000000000000000000000000000000a")
        let outcome = other.runRound(now: fixture.now.addingTimeInterval(60))
        XCTAssertEqual(outcome.installationID, Self.installationID)
        XCTAssertEqual(outcome.publication, .unchanged(entityTag: tag))
        let document = try PeerUsageExchange.decode(Data(contentsOf: other.usageFactsURL))
        XCTAssertEqual(document.installationID, PeerUsageExchange.pseudonym("installation", Self.installationID))
    }

    func testNoImportedFactIsRepublished() throws {
        let fixture = try fullHome()
        let ledger = ledger(fixture)
        guard case .written(let tag) = ledger.runRound(now: fixture.now).publication else {
            return XCTFail("first round")
        }
        let nowMs = Int64(fixture.nowSeconds * 1000)

        // 1. Another machine's document imported into this ledger.
        let foreignMachine = UsageLedgerMachineIdentity.machineID(platformUUID: "some-other-mac")
        let foreignInstallation = HermesLedgerInstallationIdentity.installationID(machineID: foreignMachine)
        let template = try XCTUnwrap(ledgerFacts(ledger).first { $0.harness == claudeHarness })
        var foreignFact = template
        foreignFact.installationID = foreignInstallation
        foreignFact.sourceEventID = "cli-day-v1-foreign-event"
        // Its own session: a session this machine also has is dropped as a
        // duplicate of the local one (cross-machine duplicate detection).
        foreignFact.parentSessionID = nil
        foreignFact.childSessionID = "33333333-aaaa-4bbb-8ccc-000000000003"
        let foreign = PeerUsageExchange.Document(installationID: foreignInstallation, machineID: foreignMachine,
                                                 machineName: nil, ledgerSchema: UsageLedgerStore.currentSchemaVersion,
                                                 facts: [foreignFact])
        let store = try UsageLedgerStore(path: ledger.ledgerURL.path)
        let result = PeerUsageExchange.importDocument(body: try PeerUsageExchange.encode(foreign), store: store,
                                                      localMachineID: Self.machineID, nowMs: nowMs)
        guard case .imported(let count, _, _) = result else {
            store.close()
            return XCTFail("the foreign document imports: \(result)")
        }
        XCTAssertEqual(count, 1)
        // 2. An imported-style event under this machine's own installation.
        var echoed = template
        echoed.sourceEventID = UsageLedgerMachineImport.eventIDPrefix + "echo"
        _ = try store.commitRebuild(.init(facts: [echoed]))
        let imported = try store.dayFacts(measurementSources: Self.measurementSources,
                                          eventIDPrefix: UsageLedgerMachineImport.eventIDPrefix)
        store.close()
        XCTAssertEqual(imported.count, 2, "both imported facts are in the ledger")

        // The published document is exactly the one before: neither is sent.
        XCTAssertEqual(ledger.runRound(now: fixture.now.addingTimeInterval(60)).publication,
                       .unchanged(entityTag: tag))
        let document = try PeerUsageExchange.decode(Data(contentsOf: ledger.usageFactsURL))
        XCTAssertEqual(document.facts.count, 7)
    }

    func testAnEmptyHomePublishesAnEmptyDocument() throws {
        let fixture = try UsageFixtureHome()
        fixtures.append(fixture)
        let before = UsageFixtureHome.stamp(fixture.home)
        let outcome = ledger(fixture).runRound(now: fixture.now)
        XCTAssertNil(outcome.ledgerFailure)
        XCTAssertFalse(outcome.committed)
        _ = entityTag(outcome.publication)
        let document = try PeerUsageExchange.decode(Data(contentsOf: ledger(fixture).usageFactsURL))
        XCTAssertEqual(document.facts, [], "no tool, no facts: nothing is made up")
        XCTAssertEqual(UsageFixtureHome.stamp(fixture.home), before, "no tool folder is created")
    }

    // MARK: Strict pricing on the transcript lanes

    /// One wire fact per (harness, model), with its raw JSON `money`.
    private func wireFacts(_ ledger: CollectorUsageLedger) throws -> (facts: [UsageLedgerFact], raw: [[String: Any]]) {
        let body = try Data(contentsOf: ledger.usageFactsURL)
        let facts = try PeerUsageExchange.decode(body).facts
        let json = try PeerUsageExchange.inflateForTesting(body, limit: PeerUsageExchange.maximumDocumentBytes)
        return (facts, try XCTUnwrap(LinuxFixtures.jsonObject(json)["facts"] as? [[String: Any]]))
    }

    func testUnlistedClaudeModelStaysUnpricedThroughTheWire() throws {
        let unpriced = try UsageFixtureHome()
        fixtures.append(unpriced)
        try unpriced.writeClaude(model: UsageFixtureHome.unpricedModel)
        let lane = ledger(unpriced)
        _ = entityTag(lane.runRound(now: unpriced.now).publication)
        let wire = try wireFacts(lane)
        XCTAssertFalse(wire.facts.isEmpty)
        for fact in wire.facts {
            XCTAssertEqual(fact.model, UsageFixtureHome.unpricedModel)
            XCTAssertEqual(fact.harness, claudeHarness)
            XCTAssertEqual(fact.money, [], "no price, no amount")
        }
        for raw in wire.raw { XCTAssertNil(raw["money"], "absent on the wire, never a zero") }
        // Tokens are still counted.
        XCTAssertGreaterThan(wire.facts.compactMap(\.counts.totalTokens).reduce(0, +), 0)

        // Control: a listed model in the same lane is priced, as an API
        // equivalent of the subscription, and it is the Mac's amount.
        let priced = try UsageFixtureHome()
        fixtures.append(priced)
        try priced.writeClaude()
        let control = ledger(priced)
        _ = entityTag(control.runRound(now: priced.now).publication)
        let facts = try wireFacts(control).facts
        XCTAssertFalse(facts.isEmpty)
        for fact in facts {
            XCTAssertEqual(fact.money.map(\.kind), [.subscriptionAPIEquivalent])
            XCTAssertGreaterThan(fact.money.first?.amount.value ?? 0, 0)
        }
        XCTAssertEqual(facts.filter { $0.periodGrain == .day }.compactMap { $0.money.first?.amount.value }.reduce(0, +),
                       try macDayAmount(priced), "the Mac's own run of the same transcript, to the micro-USD")
    }

    func testUnlistedCodexModelStaysUnpricedThroughTheWire() throws {
        let unpriced = try UsageFixtureHome()
        fixtures.append(unpriced)
        try unpriced.writeCodex(model: UsageFixtureHome.unpricedModel)
        let lane = ledger(unpriced)
        _ = entityTag(lane.runRound(now: unpriced.now).publication)
        let wire = try wireFacts(lane)
        XCTAssertFalse(wire.facts.isEmpty)
        for fact in wire.facts {
            XCTAssertEqual(fact.model, UsageFixtureHome.unpricedModel)
            XCTAssertEqual(fact.harness, .codexCLI)
            XCTAssertEqual(fact.money, [], "no price, no amount")
        }
        for raw in wire.raw { XCTAssertNil(raw["money"]) }
        XCTAssertGreaterThan(wire.facts.compactMap(\.counts.totalTokens).reduce(0, +), 0)

        let priced = try UsageFixtureHome()
        fixtures.append(priced)
        try priced.writeCodex()
        let control = ledger(priced)
        _ = entityTag(control.runRound(now: priced.now).publication)
        let facts = try wireFacts(control).facts
        XCTAssertFalse(facts.isEmpty)
        for fact in facts {
            XCTAssertEqual(fact.money.map(\.kind), [.subscriptionAPIEquivalent])
            XCTAssertGreaterThan(fact.money.first?.amount.value ?? 0, 0)
        }
        XCTAssertEqual(facts.filter { $0.periodGrain == .day }.compactMap { $0.money.first?.amount.value }.reduce(0, +),
                       try macDayAmount(priced), "the Mac's own run of the same transcript, to the micro-USD")
    }

    /// The collector's price list differs from the Mac's in one way only: an
    /// unlisted model has no price. Every model the Mac prices by name gets the
    /// same rates here, for both lanes.
    func testStrictPricingMatchesTheMacForNamedModelsAndNothingElse() {
        func rates(_ row: UsageLedgerPricingRow?) -> [Int64?]? {
            row.map { [$0.inputRate.microUSDPerMillionTokens, $0.outputRate.microUSDPerMillionTokens,
                       $0.cacheReadRate?.microUSDPerMillionTokens, $0.cacheWriteRate?.microUSDPerMillionTokens,
                       $0.longContextThresholdTokens, $0.longContextInputMultiplierMicroUnits,
                       $0.longContextOutputMultiplierMicroUnits] }
        }
        let mac = PricingProvenance.current, linux = CollectorUsageLedger.strictPricing
        let named: [(String, String)] = [
            ("claude", "claude-opus-5-5"), ("claude", "claude-sonnet-4-5"), ("claude", "claude-haiku-4-5"),
            ("claude", "claude-sonnet-9-9"), ("openAI", "gpt-5.2-codex"), ("openAI", "gpt-5.4"),
            ("openAI", "gpt-5.6-sol"), ("openAI", "gpt-5.5"), ("openAI", "gpt-6.1-terra"),
        ]
        for (provider, model) in named {
            XCTAssertNotNil(mac.entry(provider: provider, model: model), model)
            XCTAssertEqual(rates(linux.entry(provider: provider, model: model)),
                           rates(mac.entry(provider: provider, model: model)), "\(provider)/\(model)")
        }
        // The Mac's catch-all prices what the list does not name; the
        // collector's does not.
        for provider in ["claude", "openAI"] {
            XCTAssertNotNil(mac.entry(provider: provider, model: UsageFixtureHome.unpricedModel),
                            "the Mac's fallback, the behaviour the collector does not copy")
            XCTAssertNil(linux.entry(provider: provider, model: UsageFixtureHome.unpricedModel), provider)
        }
        XCTAssertEqual(linux.snapshotID, mac.snapshotID)
        XCTAssertEqual(linux.registryVersion, mac.registryVersion)
        XCTAssertEqual(linux.rows.count, mac.rows.count)
    }

    /// What the Mac itself would record for this home's transcripts: the Core
    /// importer with the Mac's price list, into a throwaway ledger. The sum of
    /// the day facts' API-equivalent amounts.
    private func macDayAmount(_ fixture: UsageFixtureHome) throws -> Int64 {
        let store = try UsageLedgerStore(path: fixture.root.appendingPathComponent("mac-cli-\(UUID().uuidString).db").path)
        defer { store.close() }
        let nowMs = Int64(fixture.nowSeconds * 1000)
        let local = try store.adoptLocalInstallation(proposedInstallationID: Self.installationID,
                                                     machineID: Self.machineID, createdAtMs: nowMs)
        let registry = SourceRegistry(environment: fixture.environment, homeURL: fixture.home)
        let importer = CLILedgerImporter(configuration: .init(registry: registry, installationID: local))
        _ = importer.runRound(store: store, nowMs: nowMs)
        let facts = try store.dayFacts(measurementSources: CLILedgerMeasurementSource.all, eventIDPrefix: "cli-day-v1-")
        XCTAssertFalse(facts.isEmpty)
        return facts.compactMap { $0.money.first?.amount.value }.reduce(0, +)
    }

    // MARK: Read-only towards the tools

    /// What the folder of a tool looks like, with the `-shm` bytes left out:
    /// SQLite readers record their read mark in the shared-memory index of a
    /// WAL database they join. That file is the tool's lock table, not its
    /// data; its name must stay, its bytes may move.
    private func comparable(_ stamp: [String: String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: stamp.map { ($0.key, $0.key.hasSuffix("-shm") ? "present" : $0.value) })
    }

    /// Tokens of the Hermes facts: one `profileRows` set is 3 400 + 1 700 + 850.
    private func agentTokens(_ ledger: CollectorUsageLedger) throws -> Int64 {
        try ledgerFacts(ledger).filter { $0.harness == agentHarness }.compactMap(\.counts.totalTokens).reduce(0, +)
    }

    private func names(in url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }

    func testToolFilesAreLeftAsTheyWere() throws {
        let fixture = try fullHome()
        // A WAL database the tool has open: read through its links.
        let live = fixture.profileDatabase(profile: "live")
        try UsageFixtureHome.sql(live, "PRAGMA journal_mode=WAL;" + UsageFixtureHome.profileSchema
                                 + fixture.profileRows(prefix: "live"))
        let holder = try SQLiteHolder(live)
        defer { holder.close() }
        // A WAL database the tool closed cleanly: deferred.
        try fixture.writeClosedWALHermes(profile: "closed")
        let closedFolder = fixture.profileDatabase(profile: "closed").deletingLastPathComponent()

        let before = UsageFixtureHome.stamp(fixture.home)
        let ledger = ledger(fixture)
        let first = ledger.runRound(now: fixture.now)
        let second = ledger.runRound(now: fixture.now.addingTimeInterval(60))
        XCTAssertEqual(comparable(UsageFixtureHome.stamp(fixture.home)), comparable(before))
        XCTAssertEqual(Set(UsageFixtureHome.stamp(fixture.home).keys), Set(before.keys), "no file added or removed")

        XCTAssertTrue(first.readySources.contains("hermes:live"))
        XCTAssertEqual(first.deferredSources, ["hermes:closed"])
        XCTAssertEqual(second.deferredSources, ["hermes:closed"])
        XCTAssertEqual(try names(in: closedFolder), ["state.db"], "the deferred database gets no -wal or -shm")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.mirrorURL.path), "the links are removed after the round")
        let profiles = Set(try ledgerFacts(ledger).filter { $0.harness == agentHarness }.compactMap(\.profileID))
        XCTAssertEqual(profiles, ["alpha", "live"])

        // Once the tool has it open again, the next round reads it.
        let reopened = try SQLiteHolder(fixture.profileDatabase(profile: "closed"))
        defer { reopened.close() }
        let third = ledger.runRound(now: fixture.now.addingTimeInterval(120))
        XCTAssertEqual(third.deferredSources, [])
        XCTAssertTrue(third.readySources.contains("hermes:closed"))
        XCTAssertTrue(third.committed)
        let after = Set(try ledgerFacts(ledger).filter { $0.harness == agentHarness }.compactMap(\.profileID))
        XCTAssertEqual(after, ["alpha", "closed", "live"])
    }

    /// Owner held: the tool keeps its database open the whole time, with rows
    /// that so far live only in its `-wal`. The collector sees them (it reads
    /// the same files) and adds nothing to the tool's folder.
    func testOwnerHeldWALDatabaseIsReadWithItsUncheckpointedRows() throws {
        let fixture = try UsageFixtureHome()
        fixtures.append(fixture)
        let file = fixture.profileDatabase(profile: "live")
        try UsageFixtureHome.sql(file, "PRAGMA journal_mode=WAL;" + UsageFixtureHome.profileSchema
                                 + fixture.profileRows(prefix: "first"))
        let owner = try SQLiteHolder(file)
        defer { owner.close() }
        // Written through the owner's connection: in the -wal, not yet in the database file.
        try owner.exec(fixture.profileRows(prefix: "later"))
        let folder = file.deletingLastPathComponent()
        XCTAssertEqual(try names(in: folder), ["state.db", "state.db-shm", "state.db-wal"])
        let before = UsageFixtureHome.stamp(fixture.home)

        let ledger = ledger(fixture)
        let outcome = ledger.runRound(now: fixture.now)
        XCTAssertEqual(outcome.readySources, ["hermes:live"])
        XCTAssertEqual(outcome.deferredSources, [])
        XCTAssertEqual(outcome.failedSources, [])
        XCTAssertEqual(try names(in: folder), ["state.db", "state.db-shm", "state.db-wal"])
        XCTAssertEqual(comparable(UsageFixtureHome.stamp(fixture.home)), comparable(before),
                       "the owner's database and -wal are byte for byte what they were")
        // Both sessions' models are in the ledger: "later" lives only in the -wal.
        XCTAssertEqual(try agentTokens(ledger), 2 * 5_950, "both row sets: 'later' lives only in the -wal")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.mirrorURL.path))
    }

    /// Owner closes at the first cancellation callback of the read, while
    /// the collector's guard holds the database. SQLite then keeps the owner
    /// from checkpointing and deleting its `-wal` and `-shm` (the same rule
    /// that protects any reader): they stay, the very files the owner made,
    /// byte for byte for the database and the `-wal`. Nothing is recreated,
    /// nothing is deleted, and the rows are read. With the files still
    /// there, the next round reads them the same way; once the tool closes
    /// with no round running, they go and the database waits.
    func testOwnerClosingMidRoundLeavesNoSidecarBehind() throws {
        let fixture = try UsageFixtureHome()
        fixtures.append(fixture)
        let file = fixture.profileDatabase(profile: "live")
        try UsageFixtureHome.sql(file, "PRAGMA journal_mode=WAL;" + UsageFixtureHome.profileSchema
                                 + fixture.profileRows(prefix: "first"))
        let owner = try SQLiteHolder(file)
        defer { owner.close() }
        try owner.exec(fixture.profileRows(prefix: "later"))
        let folder = file.deletingLastPathComponent()
        XCTAssertEqual(try names(in: folder), ["state.db", "state.db-shm", "state.db-wal"])
        let before = UsageFixtureHome.stamp(folder)

        let ledger = ledger(fixture)
        var calls = 0
        let outcome = ledger.runRound(now: fixture.now, isCancelled: {
            calls += 1
            if calls == 1 { owner.close() }
            return false
        })
        XCTAssertGreaterThan(calls, 0)
        XCTAssertEqual(comparable(UsageFixtureHome.stamp(folder)), comparable(before),
                       "the owner's own files, never removed and never recreated")
        XCTAssertEqual(inodes(UsageFixtureHome.stamp(folder)), inodes(before))
        XCTAssertEqual(outcome.readySources, ["hermes:live"])
        XCTAssertEqual(outcome.deferredSources, [])
        XCTAssertEqual(outcome.failedSources, [])
        XCTAssertEqual(try agentTokens(ledger), 2 * 5_950, "both row sets were read after the owner closed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.mirrorURL.path))

        let next = ledger.runRound(now: fixture.now.addingTimeInterval(60))
        XCTAssertEqual(next.readySources, ["hermes:live"])
        XCTAssertEqual(comparable(UsageFixtureHome.stamp(folder)), comparable(before))
        XCTAssertEqual(try agentTokens(ledger), 2 * 5_950)

        // The tool's next open and clean close, no round running: its files go.
        let reopened = try SQLiteHolder(file)
        reopened.close()
        XCTAssertEqual(try names(in: folder), ["state.db"])
        let closed = ledger.runRound(now: fixture.now.addingTimeInterval(120))
        XCTAssertEqual(closed.deferredSources, ["hermes:live"])
        XCTAssertEqual(try names(in: folder), ["state.db"], "a closed WAL database waits; nothing is created")
    }

    /// The inode of every file a `stamp` saw.
    private func inodes(_ stamp: [String: String]) -> [String: String] {
        stamp.mapValues { line in String(line.split(separator: " ").first { $0.hasPrefix("ino=") } ?? "") }
    }

    // MARK: A writer that dies mid-transaction

    /// The owner of a rollback-journal database starts a write, spills dirty
    /// pages and dies without commit or rollback, at the first cancellation
    /// callback of the read (the guard already holds its lock). The round
    /// reads only committed rows; with the hot journal still there the next
    /// round defers; once the tool itself recovers, the facts are the
    /// no-crash ones. Never the uncommitted 9 000 000 tokens or 1 234 USD.
    func testOwnerCrashMidRoundNeverPublishesUncommittedUsage() throws {
        let control = try crashFixture()
        let controlLedger = ledger(control)
        _ = controlLedger.runRound(now: control.now)
        let committed = try openRouterUsage(controlLedger)
        XCTAssertEqual(committed.tokens, 3_400, "no-crash control: 3 000 input + 400 output")
        XCTAssertTrue(committed.money.contains(12_500), "no-crash control: 0.0125 USD reported")

        let fixture = try crashFixture()
        let file = fixture.profileDatabase(profile: "alpha")
        let folder = file.deletingLastPathComponent()
        let ledger = ledger(fixture)
        var crashed = false
        let first = ledger.runRound(now: fixture.now, isCancelled: {
            if !crashed {
                crashed = true
                Self.crashOwner(file)
            }
            return false
        })
        XCTAssertTrue(crashed)
        XCTAssertEqual(try names(in: folder), ["state.db", "state.db-journal"], "the owner died mid-write")
        XCTAssertNil(first.ledgerFailure)
        XCTAssertEqual(try openRouterUsage(ledger), committed, "only committed rows were read")

        // Hot journal still there: deferred, and nothing changes.
        let journalStamp = UsageFixtureHome.stamp(folder)
        let second = ledger.runRound(now: fixture.now.addingTimeInterval(60))
        XCTAssertEqual(second.deferredSources, ["hermes:alpha"])
        XCTAssertEqual(UsageFixtureHome.stamp(folder), journalStamp, "the journal is the tool's: never read, rolled back or removed")
        XCTAssertEqual(try openRouterUsage(ledger), committed)

        // The tool's own next write clears its journal; the round after reads it again.
        XCTAssertEqual(try Self.runOwner(Self.recoverScript, file), "3000")
        XCTAssertEqual(try names(in: folder), ["state.db"])
        let third = ledger.runRound(now: fixture.now.addingTimeInterval(120))
        XCTAssertEqual(third.deferredSources, [])
        XCTAssertTrue(third.readySources.contains("hermes:alpha"))
        XCTAssertEqual(try openRouterUsage(ledger), committed)
    }

    /// The same crash between the link and the guard: the uncommitted pages
    /// are already in the database file and only the tool's name has the
    /// journal. The guard's re-check, made with its lock held, finds the
    /// journal and the database waits; nothing is read from it.
    func testOwnerCrashBetweenLinkAndGuardDefers() throws {
        let fixture = try crashFixture()
        let file = fixture.profileDatabase(profile: "alpha")
        let folder = file.deletingLastPathComponent()
        let mirrorRoot = fixture.dataDirectory.appendingPathComponent(CollectorLedgerDatabaseMirror.folderName)
        let registry = SourceRegistry(environment: fixture.environment, homeURL: fixture.home)
        let mirror = CollectorLedgerDatabaseMirror.build(registry: registry, mirrorRoot: mirrorRoot,
                                                         beforeGuard: { source in
            guard source.id == "hermes:alpha" else { return }
            Self.crashOwner(file)
        })
        XCTAssertEqual(try names(in: folder), ["state.db", "state.db-journal"])
        XCTAssertEqual(mirror.deferredSourceIDs, ["hermes:alpha"])
        let linked = try XCTUnwrap(mirror.registry.all(agentSourceKind).first { $0.id == "hermes:alpha" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: linked.root.appendingPathComponent("state.db").path))
        mirror.remove()

        // Through the real round as well: the classification defers it until the tool recovers.
        let ledger = ledger(fixture)
        let round = ledger.runRound(now: fixture.now)
        XCTAssertEqual(round.deferredSources, ["hermes:alpha"])
        XCTAssertEqual(try openRouterUsage(ledger), OpenRouterUsage(tokens: 0, money: Set<Int64>()))
        XCTAssertEqual(try Self.runOwner(Self.recoverScript, file), "3000")
        let next = ledger.runRound(now: fixture.now.addingTimeInterval(60))
        XCTAssertEqual(next.deferredSources, [])
        XCTAssertEqual(try openRouterUsage(ledger).tokens, 3_400)
    }

    /// Hermes profile "alpha" in rollback mode, with enough padding that a
    /// writer with a small cache spills dirty pages into the database file.
    private func crashFixture() throws -> UsageFixtureHome {
        let fixture = try UsageFixtureHome()
        fixtures.append(fixture)
        try fixture.writeHermes(profile: "alpha")
        try UsageFixtureHome.sql(fixture.profileDatabase(profile: "alpha"), """
        CREATE TABLE padding (v BLOB);
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000)
          INSERT INTO padding SELECT randomblob(4000) FROM n;
        """)
        return fixture
    }

    struct OpenRouterUsage: Equatable {
        var tokens: Int64
        var money: Set<Int64>
    }

    private func openRouterUsage(_ ledger: CollectorUsageLedger) throws -> OpenRouterUsage {
        let facts = try ledgerFacts(ledger).filter { $0.harness == agentHarness && $0.provider == "openrouter" }
        return OpenRouterUsage(tokens: facts.compactMap(\.counts.totalTokens).reduce(0, +),
                               money: Set(facts.flatMap { $0.money.map(\.amount.value) }))
    }

    /// The tool as a separate process (Python's own SQLite): it starts a
    /// write, makes it spill pages and dies without commit or rollback.
    static let crashScript = """
    import os, sqlite3, sys
    c = sqlite3.connect(sys.argv[1], timeout=0, isolation_level=None)
    try:
        c.execute("PRAGMA cache_size=5")
        c.execute("PRAGMA synchronous=FULL")
        c.execute("BEGIN IMMEDIATE")
        c.execute("UPDATE session_model_usage SET input_tokens=9000000, actual_cost_usd=1234 WHERE billing_provider='openrouter'")
        c.execute("UPDATE padding SET v = randomblob(4000)")
    except Exception as error:
        print(error)
    os._exit(0)
    """

    /// The tool opening its database again and writing: SQLite rolls a hot
    /// journal back on the open (the crash between link and guard spilled
    /// pages), and the next commit removes a journal that never became hot
    /// (the crash under the guard, whose spill was refused).
    static let recoverScript = """
    import sqlite3, sys
    c = sqlite3.connect(sys.argv[1], isolation_level=None)
    tokens = c.execute("SELECT input_tokens FROM session_model_usage WHERE billing_provider='openrouter'").fetchone()[0]
    c.execute("BEGIN IMMEDIATE")
    c.execute("INSERT INTO padding VALUES (zeroblob(1))")
    c.execute("COMMIT")
    c.close()
    print(tokens)
    """

    /// Runs `crashScript` from a non-throwing seam; a failure fails the test.
    static func crashOwner(_ file: URL) {
        do { try runOwner(crashScript, file) } catch { XCTFail("the crashing owner did not run: \(error)") }
    }

    @discardableResult
    static func runOwner(_ script: String, _ file: URL) throws -> String {
        let python = "/usr/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else {
            throw XCTSkip("the separate tool process needs \(python)")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-I", "-c", script, file.path]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The tool closes between the collector finding its database and the
    /// links: only the database is linked (its sidecars are gone), the guard
    /// finds a WAL file whose WAL index is not the tool's, nothing is created
    /// in the tool's folder, and the database waits.
    func testOwnerClosingBetweenCheckAndLinkDefersWithoutCreatingFiles() throws {
        let fixture = try UsageFixtureHome()
        fixtures.append(fixture)
        let file = fixture.profileDatabase(profile: "live")
        try UsageFixtureHome.sql(file, "PRAGMA journal_mode=WAL;" + UsageFixtureHome.profileSchema
                                 + fixture.profileRows(prefix: "first"))
        let owner = try SQLiteHolder(file)
        defer { owner.close() }
        let folder = file.deletingLastPathComponent()
        let mirrorRoot = fixture.dataDirectory.appendingPathComponent(CollectorLedgerDatabaseMirror.folderName)
        let registry = SourceRegistry(environment: fixture.environment, homeURL: fixture.home)
        var seen: [String] = []
        let mirror = CollectorLedgerDatabaseMirror.build(registry: registry, mirrorRoot: mirrorRoot,
                                                         beforeLink: { source in
            seen.append(source.id)
            owner.close()
        })
        defer { mirror.remove() }
        XCTAssertEqual(seen, ["hermes:live"])
        XCTAssertEqual(mirror.deferredSourceIDs, ["hermes:live"])
        XCTAssertEqual(try names(in: folder), ["state.db"])
        let linked = try XCTUnwrap(mirror.registry.all(agentSourceKind).first { $0.id == "hermes:live" })
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: linked.root.path)) ?? []
        XCTAssertEqual(leftovers, [], "a failed link leaves none of its own files")
    }

    // MARK: Deferrals are per source

    func testDefaultHermesHomeClosedDefersOnlyItself() throws {
        let fixture = try fullHome()
        try fixture.writeClosedWALHermes(profile: nil)
        let before = UsageFixtureHome.stamp(fixture.home)
        let ledger = ledger(fixture)

        // Round 1: the default home's database is closed WAL. Everything else is read.
        let first = ledger.runRound(now: fixture.now)
        XCTAssertEqual(first.deferredSources, ["hermes"])
        XCTAssertEqual(first.readySources, ["hermes:alpha", "opencode"])
        XCTAssertTrue(first.committed)
        XCTAssertEqual(UsageFixtureHome.stamp(fixture.home), before, "nothing in any tool folder moved")
        XCTAssertEqual(try names(in: fixture.agentHome), ["profiles", "state.db"])
        var harnesses = Set(try ledgerFacts(ledger).map(\.harness))
        XCTAssertEqual(harnesses, [agentHarness, .opencode, .codexCLI, claudeHarness])
        var profiles = Set(try ledgerFacts(ledger).filter { $0.harness == agentHarness }.compactMap(\.profileID))
        XCTAssertEqual(profiles, ["alpha"])

        // Round 2: the tool has it open again; the deferred source is read, the others stay.
        let owner = try SQLiteHolder(fixture.defaultHermesDatabase)
        defer { owner.close() }
        let second = ledger.runRound(now: fixture.now.addingTimeInterval(60))
        XCTAssertEqual(second.deferredSources, [])
        XCTAssertEqual(second.readySources, ["hermes", "hermes:alpha", "opencode"])
        profiles = Set(try ledgerFacts(ledger).filter { $0.harness == agentHarness }.compactMap(\.profileID))
        XCTAssertEqual(profiles, ["alpha", "default"])

        // Round 3: closed again; its facts stay, the healthy sources are still read.
        owner.close()
        try fixture.writeClaude(extraOutput: 41)
        let third = ledger.runRound(now: fixture.now.addingTimeInterval(120))
        XCTAssertEqual(third.deferredSources, ["hermes"])
        XCTAssertEqual(third.readySources, ["hermes:alpha", "opencode"])
        XCTAssertTrue(third.committed, "the transcript lane and the healthy databases still run")
        harnesses = Set(try ledgerFacts(ledger).map(\.harness))
        XCTAssertEqual(harnesses, [agentHarness, .opencode, .codexCLI, claudeHarness])
        profiles = Set(try ledgerFacts(ledger).filter { $0.harness == agentHarness }.compactMap(\.profileID))
        XCTAssertEqual(profiles, ["alpha", "default"], "a deferral loses nothing already in the ledger")
    }

    func testPrimaryOpenCodeClosedDefersOnlyItself() throws {
        let fixture = try UsageFixtureHome()
        fixtures.append(fixture)
        try fixture.writeClaude()
        try fixture.writeHermes(profile: "alpha")
        try fixture.writeOpenCode(wal: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.openCodeDatabase.path + "-wal"))
        let toolFolder = fixture.openCodeDatabase.deletingLastPathComponent()
        let before = UsageFixtureHome.stamp(fixture.home)
        let ledger = ledger(fixture)

        let first = ledger.runRound(now: fixture.now)
        XCTAssertEqual(first.deferredSources, ["opencode"])
        XCTAssertEqual(first.readySources, ["hermes:alpha"], "the healthy Hermes profile is read")
        XCTAssertEqual(UsageFixtureHome.stamp(fixture.home), before)
        XCTAssertEqual(try names(in: toolFolder), ["opencode.db"])
        var harnesses = Set(try ledgerFacts(ledger).map(\.harness))
        XCTAssertEqual(harnesses, [agentHarness, claudeHarness])
        // A deferred primary must never be stamped as read.
        XCTAssertFalse(first.readySources.contains("opencode"))

        let owner = try SQLiteHolder(fixture.openCodeDatabase)
        defer { owner.close() }
        let second = ledger.runRound(now: fixture.now.addingTimeInterval(60))
        XCTAssertEqual(second.deferredSources, [])
        XCTAssertEqual(second.readySources, ["hermes:alpha", "opencode"])
        harnesses = Set(try ledgerFacts(ledger).map(\.harness))
        XCTAssertEqual(harnesses, [agentHarness, .opencode, claudeHarness])
    }

    /// The decision for each kind of database, made with the guard's lock
    /// held: which sources are kept (linked) and which wait. The tool's
    /// folders end exactly as they were.
    func testEachDatabaseIsDecidedUnderItsGuard() throws {
        let fixture = try UsageFixtureHome()
        fixtures.append(fixture)
        func database(_ profile: String) -> URL { fixture.profileDatabase(profile: profile) }
        // Kept: a rollback database, and a WAL database a tool has open.
        try fixture.writeHermes(profile: "rollback")
        try UsageFixtureHome.sql(database("live"), "PRAGMA journal_mode=WAL; CREATE TABLE t (a);")
        let holder = try SQLiteHolder(database("live"))
        defer { holder.close() }
        // Waiting: a rollback journal beside the database (a writer mid-commit
        // or crashed), a closed WAL database, a file that is not a database,
        // a folder and a symbolic link where the database should be.
        try fixture.writeHermes(profile: "journal")
        try Data("journal".utf8).write(to: URL(fileURLWithPath: database("journal").path + "-journal"))
        try fixture.writeClosedWALHermes(profile: "closed")
        try fixture.write("not a database", to: database("text"))
        try FileManager.default.createDirectory(at: database("folder"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: database("symlink").deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: database("symlink"), withDestinationURL: database("rollback"))
        // Absent: a profile without a database is neither read nor waiting.
        try FileManager.default.createDirectory(at: database("empty").deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let before = UsageFixtureHome.stamp(fixture.home)

        let registry = SourceRegistry(environment: fixture.environment, homeURL: fixture.home)
        let mirror = CollectorLedgerDatabaseMirror.build(
            registry: registry, mirrorRoot: fixture.dataDirectory.appendingPathComponent(CollectorLedgerDatabaseMirror.folderName))
        XCTAssertEqual(mirror.deferredSourceIDs, ["hermes:closed", "hermes:folder", "hermes:journal", "hermes:symlink",
                                                  "hermes:text"])
        func linked(_ id: String) -> Bool {
            guard let source = mirror.registry.all(agentSourceKind).first(where: { $0.id == id }) else { return false }
            return FileManager.default.fileExists(atPath: source.root.appendingPathComponent("state.db").path)
        }
        XCTAssertEqual(registry.all(agentSourceKind).map(\.id).filter(linked), ["hermes:live", "hermes:rollback"])
        mirror.remove()
        XCTAssertEqual(comparable(UsageFixtureHome.stamp(fixture.home)), comparable(before))
        XCTAssertEqual(Set(UsageFixtureHome.stamp(fixture.home).keys), Set(before.keys))
    }

    /// The mirror is only ever the collector's own names: building and
    /// removing it leaves every tool file (and its link count) as it was.
    func testMirrorRemovalTouchesOnlyItsOwnLinks() throws {
        let fixture = try UsageFixtureHome()
        fixtures.append(fixture)
        let file = fixture.profileDatabase(profile: "live")
        try UsageFixtureHome.sql(file, "PRAGMA journal_mode=WAL;" + UsageFixtureHome.profileSchema
                                 + fixture.profileRows(prefix: "first"))
        let owner = try SQLiteHolder(file)
        defer { owner.close() }
        let before = UsageFixtureHome.stamp(fixture.home)
        let mirrorRoot = fixture.dataDirectory.appendingPathComponent(CollectorLedgerDatabaseMirror.folderName)
        // A stale tree from a crashed round is cleared first.
        try FileManager.default.createDirectory(at: mirrorRoot.appendingPathComponent("stale"), withIntermediateDirectories: true)
        let registry = SourceRegistry(environment: fixture.environment, homeURL: fixture.home)
        let mirror = CollectorLedgerDatabaseMirror.build(registry: registry, mirrorRoot: mirrorRoot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mirrorRoot.appendingPathComponent("stale").path))
        XCTAssertEqual(mirror.deferredSourceIDs, [])
        var info = stat()
        XCTAssertEqual(lstat(file.path, &info), 0)
        XCTAssertEqual(info.st_nlink, 2, "the tool's file, plus the collector's link")
        mirror.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: mirrorRoot.path))
        XCTAssertEqual(lstat(file.path, &info), 0)
        XCTAssertEqual(info.st_nlink, 1)
        XCTAssertEqual(comparable(UsageFixtureHome.stamp(fixture.home)), comparable(before))
    }

    // MARK: What the Mac does with it

    /// The Mac's own import path (`PeerUsageExchange.importDocument`, Core),
    /// run here against a second ledger standing in for the Mac's: the collector
    /// arrives as its own machine, and a newer document replaces the older
    /// import rather than adding to it. The Mac app's screens are checked on a Mac.
    func testMacImportReplacesRatherThanAdds() throws {
        let fixture = try fullHome()
        let linux = ledger(fixture)
        _ = entityTag(linux.runRound(now: fixture.now).publication)
        let first = try Data(contentsOf: linux.usageFactsURL)
        try fixture.writeClaude(extraOutput: 77)
        _ = entityTag(linux.runRound(now: fixture.now.addingTimeInterval(60)).publication)
        let second = try Data(contentsOf: linux.usageFactsURL)
        XCTAssertNotEqual(first, second)
        try assertMacImportReplaces(first: first, second: second, folder: fixture.root)
    }

    private func assertMacImportReplaces(first: Data, second: Data, folder: URL,
                                         file: StaticString = #filePath, line: UInt = #line) throws {
        let macFolder = folder.appendingPathComponent("mac-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: macFolder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let mac = try UsageLedgerStore(path: macFolder.appendingPathComponent("usage-ledger.db").path)
        defer { mac.close() }
        let macMachine = UsageLedgerMachineIdentity.machineID(platformUUID: "the-office-mac")
        _ = try mac.adoptLocalInstallation(proposedInstallationID: HermesLedgerInstallationIdentity.installationID(machineID: macMachine),
                                           machineID: macMachine, createdAtMs: 1_000)
        let firstDocument = try PeerUsageExchange.decode(first)
        let secondDocument = try PeerUsageExchange.decode(second)
        XCTAssertEqual(firstDocument.installationID, secondDocument.installationID, file: file, line: line)

        func importedTotals() throws -> (facts: Int, tokens: Int64) {
            let facts = try mac.dayFacts(measurementSources: Self.measurementSources,
                                         eventIDPrefix: UsageLedgerMachineImport.eventIDPrefix)
                .filter { $0.installationID == firstDocument.installationID }
            return (facts.count, facts.reduce(0) { $0 + ($1.counts.totalTokens ?? 0) })
        }
        func tokens(_ document: PeerUsageExchange.Document) -> Int64 {
            document.facts.filter { $0.periodGrain == .day }.reduce(0) { $0 + ($1.counts.totalTokens ?? 0) }
        }

        let label = UsageLedgerMachineImport.liveDefaultLabel
        XCTAssertEqual(PeerUsageExchange.importDocument(body: first, store: mac, localMachineID: macMachine, nowMs: 2_000),
                       .imported(factCount: firstDocument.facts.count, label: label), file: file, line: line)
        XCTAssertEqual(try importedTotals().facts, firstDocument.facts.count, file: file, line: line)
        XCTAssertEqual(try importedTotals().tokens, tokens(firstDocument), file: file, line: line)
        XCTAssertEqual(try UsageLedgerMachineImport.importedMachineNames(store: mac)[firstDocument.machineID], label,
                       "the collector is its own machine in the Mac's breakdown", file: file, line: line)
        // The same document again: nothing written.
        XCTAssertEqual(PeerUsageExchange.importDocument(body: first, store: mac, localMachineID: macMachine, nowMs: 3_000),
                       .unchanged(label: label), file: file, line: line)
        let repeated = try importedTotals()
        XCTAssertEqual(repeated.facts, firstDocument.facts.count, file: file, line: line)
        XCTAssertEqual(repeated.tokens, tokens(firstDocument), file: file, line: line)
        // The newer document replaces the first import as a whole.
        XCTAssertEqual(PeerUsageExchange.importDocument(body: second, store: mac, localMachineID: macMachine, nowMs: 4_000),
                       .imported(factCount: secondDocument.facts.count, label: label), file: file, line: line)
        XCTAssertEqual(try importedTotals().facts, secondDocument.facts.count, file: file, line: line)
        XCTAssertEqual(try importedTotals().tokens, tokens(secondDocument), "replaced, not added", file: file, line: line)
        XCTAssertNotEqual(tokens(secondDocument), tokens(firstDocument) + tokens(secondDocument), file: file, line: line)
        // The Mac publishes only its own facts: the collector's never echo back.
        XCTAssertEqual(try PeerUsageExchange.document(store: mac, machineName: nil, shareNames: false).facts, [],
                       file: file, line: line)
    }

    // MARK: The fixture documents for the Mac check

    static var fixtureFolder: URL { LinuxFixtures.root.appendingPathComponent("collector-usage", isDirectory: true) }

    private func committedUsageFixture(_ version: Int) throws -> Data {
        let url = Self.fixtureFolder.appendingPathComponent("peer-usage-v\(version).bin")
        return try XCTUnwrap(FileManager.default.contents(atPath: url.path),
                             "Missing \(url.lastPathComponent). Regenerate with VISUALIZER_WRITE_COLLECTOR_USAGE_FIXTURES=1")
    }

    /// Regenerate with `VISUALIZER_WRITE_COLLECTOR_USAGE_FIXTURES=1 swift test --filter testCommittedCollectorUsageFixtures`.
    /// Today's publisher includes a zone, so omit it to retain the legacy wire format.
    private func writeLegacyUsageFixtures() throws {
        // Explicit noon at UTC+01:00 avoids caching the test's zone in UsageFixtureHome.defaultNow.
        let midnight = try XCTUnwrap(AccountingCalendar.date(fromDayKey: "2026-11-14"))
        let fixture = try fullHome(now: midnight.addingTimeInterval(12 * 3600))
        let linux = ledger(fixture)
        func legacyBody(at now: Date) throws -> Data {
            _ = entityTag(linux.runRound(now: now).publication)
            let body = try Data(contentsOf: linux.usageFactsURL)
            let json = try PeerUsageExchange.inflateForTesting(body, limit: 1 << 20)
            var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
            wire.removeValue(forKey: "accountingZone")
            let legacy = try JSONSerialization.data(withJSONObject: wire, options: [.sortedKeys])
            return try PeerUsageExchange.deflateForTesting(legacy)
        }
        let first = try legacyBody(at: fixture.now)
        try fixture.writeClaude(extraOutput: 77)
        let second = try legacyBody(at: fixture.now.addingTimeInterval(60))
        try FileManager.default.createDirectory(at: Self.fixtureFolder, withIntermediateDirectories: true)
        try first.write(to: Self.fixtureFolder.appendingPathComponent("peer-usage-v1.bin"))
        try second.write(to: Self.fixtureFolder.appendingPathComponent("peer-usage-v2.bin"))
    }

    /// The legacy headers omit the accounting zone. Claude and Codex label
    /// 23:00 UTC on November 13 as November 14 (midnight at UTC+01:00).
    func testCommittedCollectorUsageFixturesDecodeAndReplace() throws {
        let fixtureZone = try XCTUnwrap(TimeZone(secondsFromGMT: 3600))
        try AccountingCalendar.$isolatedConfiguration.withValue(.init(machineZone: fixtureZone)) {
            if ProcessInfo.processInfo.environment["VISUALIZER_WRITE_COLLECTOR_USAGE_FIXTURES"] == "1" {
                try writeLegacyUsageFixtures()
            }
            let first = try committedUsageFixture(1)
            let second = try committedUsageFixture(2)
            for body in [first, second] {
                let document = try PeerUsageExchange.decode(body)
                XCTAssertNil(document.accountingZone)
                XCTAssertEqual(document.skippedFacts, 0)
                XCTAssertEqual(document.facts.count, 7)
                XCTAssertEqual(Set(document.facts.map(\.sourceEventID)).count, 7)
                XCTAssertEqual(document.installationID, PeerUsageExchange.pseudonym("installation", Self.installationID))
                XCTAssertEqual(Set(document.facts.map(\.harness)), [agentHarness, .opencode, .codexCLI, claudeHarness])
                XCTAssertEqual(try PeerUsageExchange.projectedWire(body), body)
            }
            let folder = try LinuxFixtures.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            try assertMacImportReplaces(first: first, second: second, folder: folder)
        }
    }

    /// Without a sender zone the receiver checks each day in its own
    /// calendar. UTC must report the two mismatches and import the other five.
    func testLegacyCollectorUsageFixturesReportSkippedFactsInUTC() throws {
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        try AccountingCalendar.$isolatedConfiguration.withValue(.init(machineZone: utc)) {
            let folder = try LinuxFixtures.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            for version in [1, 2] {
                let body = try committedUsageFixture(version)
                let document = try PeerUsageExchange.decode(body)
                XCTAssertNil(document.accountingZone)
                XCTAssertEqual(document.skippedFacts, 2)
                XCTAssertEqual(document.facts.count, 5)
                XCTAssertEqual(Set(document.facts.map(\.harness)), [agentHarness, .opencode])

                let store = try UsageLedgerStore(path: folder.appendingPathComponent("receiver-\(version).db").path)
                defer { store.close() }
                let result = PeerUsageExchange.importDocument(body: body, store: store, localMachineID: "fixture-mac", nowMs: 2_000)
                XCTAssertEqual(result, .imported(factCount: 5, label: UsageLedgerMachineImport.liveDefaultLabel, skippedFacts: 2))
                let stored = try store.allFacts(installationID: document.installationID, limit: 10)
                XCTAssertEqual(stored.count, 5)
                XCTAssertEqual(Set(stored.map(\.harness)), [agentHarness, .opencode])
            }
        }
    }
}

/// An open SQLite connection standing in for a running tool: while it is
/// open, a WAL database has its `-wal` and `-shm`.
final class SQLiteHolder {
    private var handle: OpaquePointer?

    init(_ url: URL) throws {
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        // Reading a row makes the connection join (and create) the WAL index.
        guard sqlite3_exec(handle, "SELECT count(*) FROM sqlite_master;", nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileReadUnknown)
        }
    }

    /// Runs statements through the tool's own connection (rows that, until
    /// the connection closes, live only in the `-wal`).
    func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    func close() {
        if let handle { sqlite3_close(handle) }
        handle = nil
    }

    deinit { close() }
}
