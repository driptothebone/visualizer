import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #205: finished days are frozen. The peer usage file is spliced from
/// per-day (and per-week) parts that are encoded once and reused while their
/// exact C2 revision holds. Every test compares the spliced bytes with
/// main's full path (`PeerUsageExchange.publishedWire(document(...))`) on the
/// same ledger snapshot and settings, and checks that the splice really ran
/// (no fallback) and how many parts were encoded again. A reuse that ignored
/// the input a test changes would serve the old bytes and fail the equality.
final class PeerUsageFrozenDays205Tests: XCTestCase {
    private var root: URL!
    private var settings: IsolatedDefaults!
    private var ledger: URL { root.appendingPathComponent("usage-ledger.db") }
    private var defaults: UserDefaults { settings.defaults }
    private let local = "frozen-local"
    private let source = HermesLedgerMeasurementSource.sessionModelUsage
    private let days = ["2026-11-10", "2026-11-11", "2026-11-12", "2026-11-13", "2026-11-14"]
    private let now = AccountingCalendar.date(fromDayKey: "2026-11-14")!.addingTimeInterval(15 * 3600)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vz205-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        settings = IsolatedDefaults("vz205-frozen")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        settings.remove()
        super.tearDown()
    }

    // MARK: Fixture

    private func fact(_ event: String, day: String, tokens: Int64 = 1_000, revision: Int64 = 0, profile: String = "profile-a",
                      billing: BillingClass = .subscriptionIncluded, model: String = "fixture", money: Int64? = 2_000,
                      installation: String? = nil) throws -> UsageLedgerFact {
        let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 3_600_000
        return UsageLedgerFact(
            installationID: installation ?? local, measurementSource: source, sourceEventID: event, sourceRevision: revision,
            harness: UsageHarness(rawValue: "hermes")!, profileID: profile, projectID: "project-a", childSessionID: "session-" + event,
            provider: "fixture", model: model, billingClass: billing, quality: .exactSourceRecorded, periodGrain: .day, dayKey: day,
            counts: .init(totalTokens: tokens, inputTokens: tokens / 2, outputTokens: tokens / 2),
            money: try money.map { [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: try MicroUSD($0))] } ?? [],
            sourceAtMs: ms, observedAtMs: ms)
    }

    private func weekFact(_ event: String, week: String) -> UsageLedgerFact {
        let first = UsageLedgerWeekSpan(weekKey: week)!.firstDayKey
        let ms = Int64(AccountingCalendar.date(fromDayKey: first)!.timeIntervalSince1970 * 1000) + 86_400_000
        return UsageLedgerFact(
            installationID: local, measurementSource: source, sourceEventID: event, sourceRevision: 0,
            harness: UsageHarness(rawValue: "hermes")!, profileID: "profile-a", provider: "fixture", model: "fixture",
            billingClass: .subscriptionIncluded, quality: .exactSourceRecorded, periodGrain: .week, weekKey: week,
            counts: .init(totalTokens: 5_000), sourceAtMs: ms, observedAtMs: ms)
    }

    /// Every day of `days` gets `perDay` facts; two legacy week facts.
    private func seed(perDay: Int = 3) throws {
        var facts: [UsageLedgerFact] = []
        for (index, day) in days.enumerated() {
            for n in 0..<perDay {
                facts.append(try fact("e-\(index)-\(n)", day: day, tokens: Int64(1_000 + 10 * n + index),
                                      profile: n % 2 == 0 ? "profile-a" : "profile-b"))
            }
        }
        facts += [weekFact("w-1", week: "2026-W40"), weekFact("w-2", week: "2026-W41")]
        try write(facts)
    }

    private func write(_ facts: [UsageLedgerFact], _ extra: ((UsageLedgerStore) throws -> Void)? = nil) throws {
        let store = try UsageLedgerStore(path: ledger.path, selfHostedDefaults: defaults)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: local, machineID: "frozen-machine", createdAtMs: 0)
        if !facts.isEmpty { _ = try store.apply(facts: facts) }
        try extra?(store)
    }

    private func readOnly() throws -> UsageLedgerStore {
        try UsageLedgerStore.openReadOnly(path: ledger.path, selfHostedDefaults: defaults)
    }

    /// Main's bytes for the same ledger and settings.
    private func oracle(shareNames: Bool = false) throws -> PeerUsageExchange.PublishedWire {
        let store = try readOnly()
        defer { store.close() }
        return try PeerUsageExchange.publishedWire(
            PeerUsageExchange.document(store: store, machineName: nil, shareNames: shareNames, defaults: defaults))
    }

    private func cycle(_ frozen: PeerUsageFrozenDays, shareNames: Bool = false, at: Date? = nil) throws -> PeerUsageExchange.PublishedWire {
        let store = try readOnly()
        defer { store.close() }
        return try frozen.publishedWire(store: store, machineName: nil, shareNames: shareNames, defaults: defaults, now: at ?? now)
    }

    /// One cycle: byte-identical to main, spliced (not a fallback), and
    /// `built` parts encoded again.
    @discardableResult
    private func assertSpliced(_ frozen: PeerUsageFrozenDays, shareNames: Bool = false, at: Date? = nil, built: Int?,
                               _ message: String, file: StaticString = #filePath, line: UInt = #line) throws -> PeerUsageExchange.PublishedWire {
        let before = frozen.counts
        let wire = try cycle(frozen, shareNames: shareNames, at: at)
        let after = frozen.counts
        XCTAssertEqual(wire.bytes, try oracle(shareNames: shareNames).bytes, "\(message): byte-identical to main's full path", file: file, line: line)
        XCTAssertEqual(after.fallbacks, before.fallbacks, "\(message): no fallback (\(after.fallbackReasons))", file: file, line: line)
        XCTAssertEqual(after.splices, before.splices + 1, "\(message): the splice path ran", file: file, line: line)
        if let built {
            XCTAssertEqual(after.partsBuilt - before.partsBuilt, built, "\(message): parts encoded again", file: file, line: line)
        }
        return wire
    }

    private func json(_ wire: PeerUsageExchange.PublishedWire) throws -> String {
        String(decoding: try PeerUsageExchange.inflateForTesting(wire.bytes, limit: PeerUsageExchange.maximumDocumentBytes), as: UTF8.self)
    }

    private final class Log: @unchecked Sendable {
        var lines: [String] = []
    }

    // MARK: Reuse and byte identity

    /// The receiver has no pricing snapshot and cannot tell a Hermes amount
    /// from our own estimate. Only the sender has the evidence to correct it.
    func testSharedHermesEstimatesMatchLocalFlatRatesWithoutChangingStoredMoney() throws {
        let snapshot = PricingProvenance.current
        try write([]) { try $0.recordPricingSnapshot(snapshot) }
        func sample(_ number: Int64, _ model: String = "claude-opus-5-6", metered: Bool = false,
                    ours: Bool = true, old: Int64 = 500_000) throws -> UsageLedgerFact {
            var row = try fact("sample-\(number)", day: days[0], model: model, money: nil)
            row.provider = "anthropic"
            row.billingClass = metered ? .meteredAPI : .subscriptionIncluded
            row.counts = .init(totalTokens: 1_000_000, inputTokens: 0, cacheReadTokens: 1_000_000,
                               outputTokens: 0, apiCallCount: number)
            row.money = [.init(kind: metered ? .estimatedAPI : .subscriptionAPIEquivalent, amount: try MicroUSD(old))]
            row.pricingSnapshotID = ours ? snapshot.snapshotID : nil
            return row
        }
        var mixed = try sample(6)
        mixed.money.append(.init(kind: .sourceReportedUnknown, amount: try MicroUSD(123)))
        var charge = try sample(7, metered: true)
        charge.money = [.init(kind: .actualAPI, amount: try MicroUSD(47))]
        try write([sample(1), sample(2, "claude-fable-5-2", metered: true, old: 1_000_000),
                   sample(3, "claude-mythos-5-2", old: 1_000_000), sample(4, ours: false, old: 99),
                   sample(5, old: 0), mixed, charge, sample(8, "claude-opus-5-6-custom"), sample(9, metered: true, ours: false)])
        let store = try readOnly()
        defer { store.close() }
        let saved = try store.allFacts(installationID: local, limit: 20)
        let receiver = try UsageLedgerStore(path: root.appendingPathComponent("viewer.db").path, selfHostedDefaults: defaults)
        defer { receiver.close() }
        // Before the fix these exact events arrived with their stored amounts.
        let old = try PeerUsageExchange.encode(.init(installationID: local, machineID: "frozen-machine",
            machineName: nil, ledgerSchema: try store.schemaVersion(), facts: saved, shareNames: false,
            accountingZone: try store.metadataValue(forKey: UsageLedgerSchema.accountingZoneKey)))
        func receive(_ data: Data, _ time: Int64) -> PeerUsageExchange.ImportResult {
            PeerUsageExchange.importDocument(body: data, store: receiver, localMachineID: "viewer", nowMs: time, machineLabel: "Desk")
        }
        XCTAssertEqual(receive(old, 1), .imported(factCount: saved.count, label: "Desk"))
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        for built in [1, 0] {
            let wire = try assertSpliced(frozen, built: built, "shared Hermes estimates")
            let document = try PeerUsageExchange.decode(wire.bytes)
            XCTAssertEqual(document.skippedFacts, 0)
            XCTAssertEqual(document.facts.count, saved.count)
            XCTAssertTrue(document.facts.allSatisfy { $0.pricingSnapshotID == nil })
            XCTAssertEqual(receive(wire.bytes, built == 1 ? 2 : 3),
                           built == 1 ? .imported(factCount: saved.count, label: "Desk") : .unchanged(label: "Desk"))
            let imported = try receiver.allFacts(installationID: PeerUsageExchange.pseudonym("installation", local), limit: 20)
            XCTAssertEqual(imported.count, saved.count)
            for original in saved {
                let index = try XCTUnwrap(original.counts.apiCallCount)
                let shared = try XCTUnwrap(document.facts.first { $0.counts.apiCallCount == index })
                XCTAssertEqual(shared.counts, original.counts)
                let received = try XCTUnwrap(imported.first { $0.counts.apiCallCount == index })
                XCTAssertEqual(received.counts, original.counts)
                XCTAssertEqual(received.money, shared.money)
                if index <= 3 {
                    XCTAssertEqual(shared.money, [.init(kind: original.money[0].kind, amount: try MicroUSD(200_000))])
                } else {
                    XCTAssertEqual(shared.money, original.money, "unmodified amount in sample \(index)")
                }
            }
        }
        XCTAssertEqual(try store.allFacts(installationID: local, limit: 20), saved)
    }

    func testNoChangeReusesEveryPartAndStaysByteIdentical() throws {
        try seed()
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let first = try assertSpliced(frozen, built: days.count + 2, "first build")
        XCTAssertFalse(first.prechecked, "the first splice after a full build is registered by the full canonical decode")
        XCTAssertTrue(first.requiresFullCheck, "before any fast return")
        XCTAssertEqual(first.factCount, days.count * 3 + 2)
        let second = try assertSpliced(frozen, built: 0, "no change")
        XCTAssertTrue(second.prechecked, "a reused splice registers on its parts' verdicts")
        XCTAssertFalse(second.requiresFullCheck)
        XCTAssertEqual(second.bytes, first.bytes)
        XCTAssertEqual(frozen.counts.partsReused, days.count + 2)
        XCTAssertEqual(frozen.partCount, days.count + 2)
    }

    func testTodayOnlyChangeEncodesOnlyToday() throws {
        try seed()
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        try assertSpliced(frozen, built: nil, "first build")
        try write([try fact("today-new", day: days.last!, tokens: 4_321)])
        let wire = try assertSpliced(frozen, built: 1, "a new fact today")
        XCTAssertTrue(try json(wire).contains("4321"), "today's new fact is on the wire")
        // Today's fact grows again (a later revision of the same event).
        try write([try fact("today-new", day: days.last!, tokens: 5_432, revision: 1)])
        try assertSpliced(frozen, built: 1, "today's fact grew")
    }

    func testPastDayChangesEncodeExactlyThatDay() throws {
        try seed()
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        try assertSpliced(frozen, built: nil, "first build")
        // A late fact on a finished day.
        try write([try fact("late", day: days[1], tokens: 777)])
        try assertSpliced(frozen, built: 1, "a late fact on a finished day")
        // A finished day's fact revised (counts and money).
        try write([try fact("e-2-0", day: days[2], tokens: 9_999, revision: 1, money: 7_000)])
        try assertSpliced(frozen, built: 1, "a revised fact on a finished day")
        // A fact moved out of a day is gone from it.
        try write([]) { store in
            try store.withStatement("DELETE FROM usage_fact WHERE source_event_id = ?") { statement in
                try store.bind(statement, 1, "e-3-1"); try store.stepToCompletion(statement)
            }
        }
        try assertSpliced(frozen, built: 1, "a fact deleted from a finished day")
        // A money row alone.
        try write([]) { store in
            try store.withStatement("UPDATE usage_money SET amount_micro_usd = amount_micro_usd + 1 WHERE fact_id = (SELECT fact_id FROM usage_fact WHERE source_event_id = ?)") { statement in
                try store.bind(statement, 1, "e-0-2"); try store.stepToCompletion(statement)
            }
        }
        try assertSpliced(frozen, built: 1, "a money row changed on a finished day")
    }

    func testOtherMachinesFactsNeverRebuildThisMachinesDays() throws {
        try seed()
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        try assertSpliced(frozen, built: nil, "first build")
        // Another installation's facts land on every finished day (a peer
        // import or a dropped folder): their days' `rev` moves, this
        // machine's `local_rev` does not.
        try write([]) { store in
            try store.registerInstallation(installationID: "other-install", machineID: "other-machine", createdAtMs: 0)
            _ = try store.apply(facts: try self.days.map { try self.fact("o-" + $0, day: $0, installation: "other-install") })
        }
        try assertSpliced(frozen, built: 0, "another machine's facts")
    }

    func testOnlyAProvenCLIProjectTravelsAndAChangedProofRefreshesItsDay() throws {
        var claude = try fact("claude", day: days[0])
        claude.harness = .claudeCode
        claude.measurementSource = CLILedgerMeasurementSource.claudeCode
        claude.profileID = nil
        claude.projectID = "First"
        var codex = try fact("codex", day: days[1])
        codex.harness = .codexCLI
        codex.measurementSource = CLILedgerMeasurementSource.codexCLI
        codex.profileID = nil
        codex.projectID = "Second"
        try write([claude, codex])
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        func sent(_ count: Int) throws -> [UsageHarness: String] {
            let wire = try assertSpliced(frozen, built: count, "project evidence on a finished day")
            let document = try PeerUsageExchange.decode(wire.bytes)
            XCTAssertEqual(document.skippedFacts, 0)
            XCTAssertEqual(document.facts.count, 2)
            XCTAssertTrue(document.facts.allSatisfy { $0.projectName == nil })
            return Dictionary(uniqueKeysWithValues: document.facts.compactMap { fact in
                fact.projectID.map { (fact.harness, $0) }
            })
        }

        // An opaque ID means a real but private project on the receiving machine.
        XCTAssertEqual(try sent(2), [:])
        try write([]) { try $0.writeMetadata(key: GitProjectNames.verifiedPrefix + "test", value: "first") }
        XCTAssertEqual(try sent(1), [.claudeCode: PeerUsageExchange.pseudonym("project", "First")])
        try write([]) { try $0.writeMetadata(key: GitProjectNames.verifiedPrefix + "test", value: "Second") }
        XCTAssertEqual(try sent(2), [.codexCLI: PeerUsageExchange.pseudonym("project", "Second")])
        try assertSpliced(frozen, built: 0, "no change after the replacement")
        let store = try readOnly()
        defer { store.close() }
        let raw = try store.allFacts(installationID: local, limit: 2)
        XCTAssertEqual(Set(raw.compactMap(\.projectID)), ["First", "Second"], "both repair hints stay on disk")
        let gate = try PeerUsageNameGate.confirmed(in: store, refused: [])
        let document = try PeerUsageExchange.document(store: store, machineName: nil, shareNames: true,
                                                       defaults: defaults, nameGate: gate)
        let shown = try PeerUsageExchange.decode(PeerUsageExchange.encode(document))
        XCTAssertEqual(shown.facts.compactMap(\.projectID), [PeerUsageExchange.pseudonym("project", "Second")])
        XCTAssertTrue(shown.facts.allSatisfy { $0.projectName == nil }, "a recorded Git name alone cannot publish text")
    }

    func testNewPublicationReplacesAnOldPrivateFolderWithoutRecounting() throws {
        var entry = try fact("repair", day: days[0])
        entry.harness = .claudeCode
        entry.measurementSource = CLILedgerMeasurementSource.claudeCode
        entry.projectID = "scratch"
        entry.profileID = nil
        try write([entry])
        let store = try readOnly()
        defer { store.close() }
        let current = try PeerUsageExchange.document(store: store, machineName: nil, shareNames: false, defaults: defaults)
        let old = PeerUsageExchange.Document(installationID: current.installationID, machineID: current.machineID,
            machineName: nil, ledgerSchema: current.ledgerSchema, facts: [entry], accountingZone: current.accountingZone)
        let receiver = try UsageLedgerStore(path: root.appendingPathComponent("viewer.db").path, selfHostedDefaults: defaults)
        defer { receiver.close() }
        let earlier = try PeerUsageExchange.encode(old)
        let changed = try PeerUsageExchange.encode(current)
        XCTAssertNotEqual(earlier, changed)
        for (index, bytes) in [earlier, changed, changed].enumerated() {
            let result = PeerUsageExchange.importDocument(body: bytes, store: receiver,
                                                          localMachineID: "viewer", nowMs: 1_000 + Int64(index))
            let label = UsageLedgerMachineImport.liveDefaultLabel
            XCTAssertEqual(result, index == 2 ? .unchanged(label: label) : .imported(factCount: 1, label: label))
            let rows = try receiver.query(
                UsageLedgerFilter(periodFrom: days[0], periodTo: days[0], measurementSources: [entry.measurementSource]),
                grouping: [.project], limit: 5).aggregates
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows.first?.counters.totalTokens, entry.counts.totalTokens)
            XCTAssertEqual(rows.first?.groupKey, [index == 0 ? "other mac project" : UsageProjectAssignments.noProjectPrefix])
        }
    }

    func testT3LaunchEvidenceTravelsWithoutNamesOrExtraUsage() throws {
        var entry = try fact("call", day: days[0])
        entry.harness = .claudeCode
        entry.measurementSource = CLILedgerMeasurementSource.claudeCode
        entry.profileID = nil
        entry.projectID = nil
        entry.model = "claude-haiku-4-5"
        let session = try XCTUnwrap(entry.childSessionID)
        try write([entry])
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let old = try assertSpliced(frozen, built: 1, "before reading launcher metadata")
        try write([]) { store in
            let prefix = CLISessionLauncher.prefix(self.local)
            try store.writeMetadata(key: prefix + "call", value: session)
            try store.writeMetadata(key: prefix + "unrelated", value: "not-a-published-session")
        }
        let updated = try assertSpliced(frozen, built: 0, "only the launcher header changed")
        let raw = try json(updated)
        XCTAssertFalse(raw.contains(session))
        XCTAssertFalse(raw.contains("not-a-published-session"))
        let pseudonym = PeerUsageExchange.pseudonym("session", session)
        XCTAssertEqual(try PeerUsageExchange.decode(updated.bytes, canonical: true).t3Sessions, [pseudonym])
        XCTAssertEqual(try PeerUsageExchange.projectedWire(updated.bytes), updated.bytes)
        XCTAssertNotEqual(updated.bytes, old.bytes)
        let viewer = root.appendingPathComponent("reports.db").path
        let receiver = try UsageLedgerStore(path: viewer, selfHostedDefaults: defaults)
        defer { receiver.close() }
        let reader = UsageDrilldownReader(ledgerPath: viewer, measurementSources: [entry.measurementSource])
        for (index, wire) in [old, updated, updated, old].enumerated() {
            let result = PeerUsageExchange.importDocument(body: wire.bytes, store: receiver, localMachineID: "viewer",
                                                          nowMs: 1000 + Int64(index))
            let label = UsageLedgerMachineImport.liveDefaultLabel
            XCTAssertEqual(result, index == 2 ? .unchanged(label: label) : .imported(factCount: 1, label: label))
            let usage = try reader.read(.allTime, now: now, selfHostedDefaults: defaults)
            let labels = UsageDrilldownLabels(usage: usage, directory: [], machines: [:])
            let page = UsageDrilldownPage(usage: usage, labels: labels, filter: .init([.init(.model, entry.model)]))
            let rows = page.sections.first { $0.dimension == .childSession }?.rows
            XCTAssertEqual(rows?.count, 1)
            let row = try XCTUnwrap(rows?.first)
            XCTAssertEqual(row.amount.tokens, 1000)
            XCTAssertEqual(row.detail.contains("Claude Code via T3 Code"), index == 1 || index == 2)
            XCTAssertEqual(row.searchText.contains(UsageDrilldownText.searchable("T3 Code")), index == 1 || index == 2)
            XCTAssertFalse((row.title + row.detail).contains(pseudonym))
        }
    }

    func testProjectingUntrustedLauncherLabelsCannotAddANameOrAnUnrelatedSession() throws {
        try seed(perDay: 1)
        let old = try oracle()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json(old).utf8)) as? [String: Any])
        for ids in [["private-label"], [PeerUsageExchange.pseudonym("session", "absent")], []] {
            object["t3Sessions"] = ids
            let wire = try PeerUsageExchange.compressedWire(JSONSerialization.data(withJSONObject: object, options: .sortedKeys))
            XCTAssertThrowsError(try PeerUsageExchange.decode(wire, canonical: true))
            XCTAssertEqual(try PeerUsageExchange.projectedWire(wire), old.bytes)
        }
    }

    /// #205: a weekly summary's folder is held to the same rule as a day's,
    /// whenever it was recorded.
    func testAPublishedWeekCarriesAProjectOnlyOnceGitConfirmedItsFolder() throws {
        var week = weekFact("old", week: "2026-W40")
        week.projectID = "plain-folder"
        try write([week])
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let unverified = try assertSpliced(frozen, built: 1, "a folder hint is excluded")
        let facts = try PeerUsageExchange.decode(unverified.bytes).facts
        XCTAssertEqual(facts.count, 1)
        XCTAssertNil(facts.first?.projectID)
        XCTAssertEqual(facts.first?.counts.totalTokens, 5_000)
        // A name a tool merely recorded proves nothing.
        try write([]) { try $0.writeMetadata(key: "git_project.example", value: "plain-folder") }
        XCTAssertEqual(try assertSpliced(frozen, built: 0, "a recorded name is no evidence").bytes, unverified.bytes)
        try write([]) { try $0.recordRepositoriesForTesting(["plain-folder"]) }
        let proven = try assertSpliced(frozen, built: 1, "Git evidence refreshes a finished week")
        XCTAssertEqual(try PeerUsageExchange.decode(proven.bytes).facts.first?.projectID,
                       PeerUsageExchange.pseudonym("project", "plain-folder"))
    }

    func testNameSharingChangeEncodesEveryPartAgain() throws {
        try seed()
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        try assertSpliced(frozen, shareNames: false, built: nil, "names off")
        let named = try assertSpliced(frozen, shareNames: true, built: days.count + 2, "names on")
        XCTAssertTrue(try json(named).contains("\"profileName\":\"profile-a\""), "names are on the wire")
        try assertSpliced(frozen, shareNames: true, built: 0, "names still on")
        try assertSpliced(frozen, shareNames: false, built: days.count + 2, "names off again")
    }

    func testSelfHostedPriceChangeEncodesOnlyItsDays() throws {
        try seed()
        let endpoint = "http://192.168.1.50:8000"
        try write([try fact("sh-1", day: days[1], tokens: 2_000, billing: .localSelfHosted, model: "lab-llm", money: nil)]) { store in
            try store.recordSelfHostedRoute(installation: self.local, profile: "profile-a", session: "session-sh-1", model: "lab-llm", endpoint: endpoint)
        }
        try SelfHostedModels.save(try .init(name: "lab-model", prices: ["1", "2", "", ""]), host: endpoint, detectedModel: "lab-llm", defaults: defaults)
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let first = try assertSpliced(frozen, built: nil, "first build")
        XCTAssertTrue(try json(first).contains("\"selfHostedPrice\""), "the fixture is priced on the wire")
        try assertSpliced(frozen, built: 0, "no change")
        // A settings-only price change: no ledger write at all.
        try SelfHostedModels.save(try .init(name: "lab-model", prices: ["3", "2", "", ""]), host: endpoint, detectedModel: "lab-llm", defaults: defaults)
        try assertSpliced(frozen, built: 1, "a new self-hosted price")
        try SelfHostedModels.save(nil, host: endpoint, detectedModel: "lab-llm", defaults: defaults)
        let unpriced = try assertSpliced(frozen, built: 1, "the configuration removed")
        XCTAssertFalse(try json(unpriced).contains("\"selfHostedPrice\""))
    }

    func testMidnightRolloverAddsTheNewDayOnly() throws {
        try seed()
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let beforeMidnight = AccountingCalendar.date(fromDayKey: "2026-11-15")!.addingTimeInterval(-60)
        try assertSpliced(frozen, at: beforeMidnight, built: nil, "23:59")
        // The clock passes midnight: nothing is encoded again.
        try assertSpliced(frozen, at: beforeMidnight.addingTimeInterval(120), built: 0, "00:01, nothing new")
        // The new day's first fact: one new part.
        try write([try fact("new-day", day: "2026-11-15")])
        try assertSpliced(frozen, at: beforeMidnight.addingTimeInterval(180), built: 1, "the new day's first fact")
        // A write that still lands on yesterday after midnight.
        try write([try fact("yesterday-late", day: "2026-11-14")])
        try assertSpliced(frozen, at: beforeMidnight.addingTimeInterval(240), built: 1, "yesterday written after midnight")
    }

    func testDaylightSavingDaysAreOrdinaryParts() throws {
        // New York's 25-hour and 23-hour days.
        try write([try fact("dst-end", day: "2026-11-01"), try fact("dst-start", day: "2026-03-08"),
                   try fact("plain", day: "2026-10-26")])
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        try assertSpliced(frozen, built: 3, "first build")
        try write([try fact("dst-end-2", day: "2026-11-01")])
        try assertSpliced(frozen, built: 1, "the 25-hour day changed")
    }

    func testProcessTimeZoneChangeKeepsEveryPart() throws {
        try seed()
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        // The process zone as the system sees it (TZ) and as Foundation
        // does (system and default zones), restored afterwards.
        let originalDefault = NSTimeZone.default
        let originalTZ = ProcessInfo.processInfo.environment["TZ"]
        func zone(_ identifier: String) {
            setenv("TZ", identifier, 1); tzset()
            NSTimeZone.resetSystemTimeZone()
            NSTimeZone.default = TimeZone(identifier: identifier)!
        }
        defer {
            if let originalTZ { setenv("TZ", originalTZ, 1) } else { unsetenv("TZ") }
            tzset(); NSTimeZone.resetSystemTimeZone(); NSTimeZone.default = originalDefault
        }
        zone("America/New_York")
        try assertSpliced(frozen, built: nil, "New York")
        zone("Pacific/Kiritimati")
        XCTAssertEqual(TimeZone.current.identifier, "Pacific/Kiritimati", "the process zone really moved")
        try assertSpliced(frozen, built: 0, "UTC+14: no key reads the process time zone")
        zone("America/Los_Angeles")
        try write([try fact("west", day: days[0])])
        try assertSpliced(frozen, built: 1, "a change under another zone still finds its day")
    }

    func testDroppedOrStaleCacheRebuildsFromTheLedger() throws {
        try seed()
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let first = try assertSpliced(frozen, built: nil, "first build")
        // A new process: a new instance builds everything again.
        try assertSpliced(PeerUsageFrozenDays(recheck: { .off }), built: days.count + 2, "a new instance")
        frozen.dropForTesting()
        let rebuilt = try assertSpliced(frozen, built: days.count + 2, "cache dropped")
        XCTAssertFalse(rebuilt.prechecked, "a full rebuild is registered by the full canonical decode again")
        XCTAssertEqual(rebuilt.bytes, first.bytes)
        // A corrupt part whose period then moves is replaced from the ledger.
        frozen.plantForTesting(period: days[2], Self.corrupt)
        try write([try fact("move", day: days[2])])
        try assertSpliced(frozen, built: 1, "a corrupt part under a moved revision")
        // A missing state row: that period is never reused, read every cycle.
        try write([]) { store in
            try store.withStatement("DELETE FROM usage_day_state WHERE day_key = ?") { statement in
                try store.bind(statement, 1, self.days[3]); try store.stepToCompletion(statement)
            }
        }
        try assertSpliced(frozen, built: 1, "no state row")
        try assertSpliced(frozen, built: 1, "still no state row: read again")
    }

    func testANewLedgerIncarnationDropsEveryPart() throws {
        try seed()
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        try assertSpliced(frozen, built: nil, "first build")
        // The ledger is replaced by another one with the same facts but its
        // own companion identity (a restore): nothing cached may match.
        let copy = root.appendingPathComponent("replacement")
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let saved = root
        root = copy
        defer { root = saved }
        try seed()
        try assertSpliced(frozen, built: days.count + 2, "another incarnation")
    }

    // MARK: The scheduled re-check

    /// Changes one digit inside a part's bytes (same length, still JSON).
    private static func corrupt(_ blob: Data) -> Data {
        var bytes = [UInt8](blob)
        let needle = Array("\"total_tokens\":".utf8)
        guard let start = (0...(bytes.count - needle.count)).first(where: { Array(bytes[$0..<$0 + needle.count]) == needle }) else { return blob }
        let index = start + needle.count
        bytes[index] = bytes[index] == UInt8(ascii: "9") ? UInt8(ascii: "8") : bytes[index] + 1
        return Data(bytes)
    }

    func testRecheckFindsAPlantedPartLogsItAndPublishesTheFullRebuild() throws {
        try seed()
        let log = Log()
        let frozen = PeerUsageFrozenDays(recheck: { .off }, log: { log.lines.append($0) })
        try assertSpliced(frozen, built: nil, "first build")
        try assertSpliced(frozen, built: 0, "settled")
        // A part with wrong bytes under a matching key and a passing
        // verdict: only the re-check can see it.
        frozen.plantForTesting(period: days[1], Self.corrupt)
        let leaked = try cycle(frozen)
        XCTAssertNotEqual(leaked.bytes, try oracle().bytes, "control: the planted part is really served without a re-check")
        XCTAssertTrue(leaked.prechecked, "control: it even passes registration on its stale verdict")

        frozen.requestRecheck()
        XCTAssertTrue(frozen.recheckDue(now: now))
        let checked = try cycle(frozen)
        XCTAssertEqual(checked.bytes, try oracle().bytes, "the re-check publishes main's full rebuild")
        XCTAssertFalse(checked.prechecked, "and registers it with the full canonical decode")
        let result = try XCTUnwrap(frozen.lastRecheck)
        XCTAssertEqual(result.differingParts, 1)
        XCTAssertTrue(result.documentDiffered)
        XCTAssertEqual(result.parts, days.count + 2)
        XCTAssertNil(result.fullPathReason)
        XCTAssertEqual(frozen.counts.recheckDifferences, 1)
        XCTAssertEqual(log.lines.count, 1)
        XCTAssertTrue(log.lines[0].contains("1 of \(days.count + 2) peer usage parts differed"), log.lines[0])
        XCTAssertFalse(log.lines[0].contains(days[1]), "the log names no day")
        // The planted part is gone: the next cycles splice the right bytes.
        try assertSpliced(frozen, built: 0, "after the repair")
        XCTAssertFalse(frozen.recheckDue(now: now), "a request runs once")
        XCTAssertEqual(HistoryRecheckResult(result), HistoryRecheckResult(checked: true, parts: days.count + 2, differingParts: 1, documentDiffered: true,
                                                                          published: true, reason: nil))
    }

    func testRecheckOfAnIntactCacheChangesNothing() throws {
        try seed()
        let log = Log()
        let frozen = PeerUsageFrozenDays(recheck: { .off }, log: { log.lines.append($0) })
        try assertSpliced(frozen, built: nil, "first build")
        frozen.requestRecheck()
        let checked = try assertSpliced(frozen, built: 0, "a re-check of good parts")
        XCTAssertFalse(checked.prechecked)
        XCTAssertEqual(frozen.lastRecheck?.differingParts, 0)
        XCTAssertEqual(frozen.lastRecheck?.documentDiffered, false)
        XCTAssertTrue(log.lines.isEmpty)
        XCTAssertTrue(try assertSpliced(frozen, built: 0, "after").prechecked)
    }

    func testScheduleFollowsTheSettingFromTheFirstBuild() throws {
        try seed()
        var choice = PeerUsageFrozenDays.Recheck.weekly
        let frozen = PeerUsageFrozenDays(recheck: { choice })
        try assertSpliced(frozen, built: nil, "launch: the weekly period starts here")
        XCTAssertFalse(frozen.recheckDue(now: now.addingTimeInterval(6 * 86_400)))
        XCTAssertTrue(frozen.recheckDue(now: now.addingTimeInterval(7 * 86_400)))
        try assertSpliced(frozen, at: now.addingTimeInterval(7 * 86_400), built: 0, "the weekly re-check")
        XCTAssertEqual(frozen.counts.rechecks, 1)
        choice = .daily
        XCTAssertTrue(frozen.recheckDue(now: now.addingTimeInterval(8 * 86_400)))
        choice = .off
        XCTAssertFalse(frozen.recheckDue(now: now.addingTimeInterval(30 * 86_400)))
        XCTAssertFalse(frozen.recheckDue(now: now.addingTimeInterval(-60)), "off ignores even a clock set back")
        choice = .weekly
        XCTAssertTrue(frozen.recheckDue(now: now.addingTimeInterval(-60)), "a clock set back re-checks rather than waiting")
    }

    func testTheSettingCatalogueSpellsTheOwnersValues() {
        let spec = SettingsCatalog.spec("history.recheck")
        XCTAssertEqual(spec?.kind, .enumeration(PeerUsageFrozenDays.Recheck.allCases.map(\.rawValue)))
        XCTAssertEqual(spec?.defaultValue, .string(PeerUsageFrozenDays.Recheck.standard.rawValue))
        XCTAssertEqual(PeerUsageFrozenDays.Recheck.standard, .weekly)
        XCTAssertEqual(PeerUsageFrozenDays.Recheck.current(defaults: defaults), .weekly)
        defaults.set("daily", forKey: PeerUsageFrozenDays.Recheck.defaultsKey)
        XCTAssertEqual(PeerUsageFrozenDays.Recheck.current(defaults: defaults), .daily)
        defaults.set("hourly", forKey: PeerUsageFrozenDays.Recheck.defaultsKey)
        XCTAssertEqual(PeerUsageFrozenDays.Recheck.current(defaults: defaults), .weekly, "an unknown value is the default")
        XCTAssertNotNil(VisualizerCommands.all.first { $0.id == "history.recheck" && !$0.destructive })
        XCTAssertTrue(VisualizerCLIResults.appResultType(for: "history.recheck") is HistoryRecheckResult.Type)
        XCTAssertEqual(HistoryRecheckResult(nil).reason, "history_unavailable")
        XCTAssertEqual(HistoryRecheckResult(nil).published, false)
        let row = HistoryRecheckResult(checked: true, parts: 3, differingParts: 0, documentDiffered: false, published: true, reason: nil)
        XCTAssertEqual(HistoryRecheckResult(json: row.json), row)
        let failed = HistoryRecheckResult(checked: false, parts: 0, differingParts: 0, documentDiffered: false, published: false,
                                          reason: "no_exact_revision")
        XCTAssertEqual(HistoryRecheckResult(json: failed.json), failed)
    }

    // MARK: Registration and fallbacks

    func testRegistrationRunsTheFullDecodeOnlyWhenAskedTo() throws {
        try seed()
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let registry = PeerUsageVerifiedBytes()
        let first = try cycle(frozen)
        var before = SettledWork.shared.snapshot()
        XCTAssertEqual(registry.register(first), .registered)
        XCTAssertEqual(SettledWork.shared.since(before)[.peerRegistrationChecks], 1, "the first splice: full canonical decode")
        XCTAssertEqual(try oracle().bytes, first.bytes)
        try write([try fact("next", day: days.last!)])
        let second = try cycle(frozen)
        XCTAssertTrue(second.prechecked)
        before = SettledWork.shared.snapshot()
        XCTAssertEqual(registry.register(second), .registered)
        XCTAssertNil(SettledWork.shared.since(before)[.peerRegistrationChecks], "no inflate and no full decode")
        XCTAssertEqual(SettledWork.shared.since(before)[.peerRegistrationPrechecks], 1)
        // Main's own registration accepts the very same bytes.
        XCTAssertEqual(PeerUsageVerifiedBytes().register(try oracle()), .registered)
        XCTAssertEqual(try oracle().bytes, second.bytes)
    }

    func testAFactTheDecoderRefusesIsNeverSpliced() throws {
        try seed()
        // Counts at or above 9e15 are not read back by the decoder.
        try write([try fact("huge", day: days[1], tokens: 9_100_000_000_000_000)])
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let wire = try cycle(frozen)
        XCTAssertEqual(wire.bytes, try oracle().bytes)
        XCTAssertEqual(frozen.counts.fallbacks, 1)
        XCTAssertEqual(frozen.counts.fallbackReasons["verdict_not_canonical_fact"], 1)
        XCTAssertEqual(PeerUsageVerifiedBytes().register(wire), PeerUsageVerifiedBytes().register(try oracle()),
                       "the same refusal as main")
        XCTAssertEqual(PeerUsageVerifiedBytes().register(wire), .refused("not_canonical_fact"))
        // Once the fact is fixed, the splice comes back.
        try write([try fact("huge", day: days[1], tokens: 10, revision: 1)])
        try assertSpliced(frozen, built: nil, "the refused fact revised")
    }

    func testNoPinnedInstallationThrowsAsMain() throws {
        let store = try UsageLedgerStore(path: ledger.path, selfHostedDefaults: defaults)
        store.close()
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        XCTAssertThrowsError(try cycle(frozen)) { error in
            XCTAssertEqual(error as? PeerUsageExchange.ExchangeError, .noPinnedInstallation)
        }
        XCTAssertEqual(frozen.counts.fallbacks, 1, "main's path answered: \(frozen.counts.fallbackReasons)")
    }

    func testARealShapedHistorySplicesWithoutFallback() throws {
        // 120 days, three sources' worth of profiles, some days empty.
        var facts: [UsageLedgerFact] = []
        for day in 0..<120 where day % 7 != 3 {
            let key = AccountingCalendar.dayKey("2026-11-14", shiftedByDays: -day)!
            for n in 0..<(1 + day % 4) {
                facts.append(try fact("r-\(day)-\(n)", day: key, tokens: Int64(100 * (n + 1) + day),
                                      profile: ["profile-a", "profile-b", "profile-c"][n % 3]))
            }
        }
        try write(facts)
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let parts = Set(facts.compactMap(\.dayKey)).count
        try assertSpliced(frozen, shareNames: true, built: parts, "first build")
        for round in 0..<5 {
            try write([try fact("live-\(round)", day: "2026-11-14", tokens: Int64(round + 1))])
            try assertSpliced(frozen, shareNames: true, built: 1, "round \(round)")
        }
        XCTAssertEqual(frozen.counts.fallbacks, 0)
        XCTAssertEqual(frozen.counts.splices, 6)
    }

    // MARK: The publisher

    func testMacSharesOnlyConfirmedRepositoriesAndSafeHermesNames() throws {
        let file = root.appendingPathComponent(PeerUsageExchange.fileName)
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let publication = PeerUsagePublication(verifiedBytes: PeerUsageVerifiedBytes(), settings: { Data() },
                                               frozenDays: frozen, refusedNames: ["example-home", "account"])
        let names = ["Notebook", "plain-folder", "recorded-only", "example-home", "ACCOUNT",
                     "deadbeef12345678", "sk-abcdefghijklmnopqrstuvwxyz123456"]
        let facts = try names.enumerated().map { index, name -> UsageLedgerFact in
            var entry = try fact("named-\(index)", day: days[0], profile: name)
            entry.projectID = name
            return entry
        }
        func confirm(_ store: UsageLedgerStore, _ name: String) throws {
            let record = UsageProjectResolver.RepositoryIdentity(commonDirectoryID: "common-" + name, name: name, ownCheckout: true,
                                                                 seenMs: 1, scratch: false)
            let key = ReadOnlyPseudonym.make("git-path", raw: name)
            try store.writeMetadata(key: "git_resolution." + key,
                                    value: String(decoding: try JSONEncoder().encode(record), as: UTF8.self))
            try store.reconcileProjectAliases()
        }
        try write(facts) { store in
            for name in names where name != "plain-folder" && name != "recorded-only" {
                try confirm(store, name)
            }
            try store.writeMetadata(key: "git_project.recorded-only", value: "recorded-only")
        }
        func publish(_ namesOn: Bool) throws -> PeerUsageExchange.Document {
            XCTAssertNil(publication.publish(ledgerPath: ledger.path, fileURL: file, machineName: nil,
                                             shareNames: namesOn, now: now))
            return try PeerUsageExchange.decode(Data(contentsOf: file))
        }
        let named = try publish(true)
        XCTAssertEqual(named.facts.count, facts.count)
        XCTAssertEqual(named.facts.compactMap(\.projectName), ["Notebook"])
        XCTAssertEqual(named.facts.compactMap(\.profileName).sorted(), ["Notebook", "plain-folder", "recorded-only"])
        XCTAssertEqual(try PeerUsageExchange.projectedWire(Data(contentsOf: file)), try Data(contentsOf: file))
        // A newly confirmed folder changes even a finished day's name.
        try write([]) { try confirm($0, "plain-folder") }
        let confirmed = try publish(true)
        XCTAssertEqual(confirmed.facts.compactMap(\.projectName).sorted(), ["Notebook", "plain-folder"])
        XCTAssertEqual(confirmed.facts.filter { $0.projectID != nil }.count, named.facts.filter { $0.projectID != nil }.count + 1)
        let withoutNames = try publish(false)
        XCTAssertEqual(withoutNames.facts.map(\.projectID), confirmed.facts.map(\.projectID))
        XCTAssertTrue(withoutNames.facts.allSatisfy { $0.projectName == nil && $0.profileName == nil })
        XCTAssertEqual(try Data(contentsOf: file), try oracle().bytes)
    }

    func testThePublisherGateLetsADueRecheckRun() throws {
        try seed()
        let file = root.appendingPathComponent(PeerUsageExchange.fileName)
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let publication = PeerUsagePublication(verifiedBytes: PeerUsageVerifiedBytes(), settings: { Data("fixed".utf8) },
                                               frozenDays: frozen)
        XCTAssertNil(publication.publish(ledgerPath: ledger.path, fileURL: file, machineName: nil, shareNames: false, now: now))
        XCTAssertNil(publication.publish(ledgerPath: ledger.path, fileURL: file, machineName: nil, shareNames: false, now: now))
        XCTAssertEqual(publication.encodeCount, 1)
        XCTAssertEqual(publication.skipCount, 1, "unchanged: the exact key answers")
        XCTAssertEqual(try Data(contentsOf: file), try oracle().bytes)
        let refresh = PeerUsageRefresh(publication: publication, shareNames: { false })
        let result = refresh.recheckNow(ledgerPath: ledger.path, fileURL: file, now: now)
        XCTAssertEqual(publication.encodeCount, 2, "a requested re-check passes the gate")
        XCTAssertEqual(result?.differingParts, 0)
        XCTAssertEqual(result?.parts, days.count + 2)
        XCTAssertNil(refresh.recheckNow(ledgerPath: root.appendingPathComponent("missing.db").path, fileURL: file, now: now),
                     "no ledger: nothing was compared")
    }

    // MARK: Fix round 1 (review pass 1)

    private static func replacing(_ blob: Data, _ old: String, _ new: String) -> Data {
        var bytes = [UInt8](blob)
        let needle = Array(old.utf8), replacement = Array(new.utf8)
        precondition(needle.count == replacement.count)
        guard let start = (0...(bytes.count - needle.count)).first(where: { Array(bytes[$0..<$0 + needle.count]) == needle }) else { return blob }
        bytes.replaceSubrange(start..<start + needle.count, with: replacement)
        return Data(bytes)
    }

    private func digest(_ data: Data) -> String { UsageLedgerMachineImport.dataDigest(data) }

    func testThePriceKeyIsTheEncodersOwnBytes() throws {
        let composed = SelfHostedModels.Resolution(name: "Caf\u{00e9}", micros: 5, tokens: 10, provenance: "your price")
        let decomposed = SelfHostedModels.Resolution(name: "Cafe\u{0301}", micros: 5, tokens: 10, provenance: "your price")
        XCTAssertEqual(composed, decomposed, "control: synthesized Equatable calls them equal")
        XCTAssertNotEqual(PeerUsageExchange.wirePriceBytes(composed), PeerUsageExchange.wirePriceBytes(decomposed))
        // The key is exactly the JSON the fact carries on the wire.
        let priced = try fact("sh", day: days[0], billing: .localSelfHosted, model: "lab-llm", money: nil)
        for price in [composed, decomposed] {
            let bytes = try JSONSerialization.data(withJSONObject: PeerUsageExchange.wireFact(priced, price: price, pseudonymize: true, shareNames: false),
                                                   options: [.sortedKeys])
            let key = PeerUsageExchange.wirePriceBytes(price)
            XCTAssertNotNil(bytes.range(of: Data("\"selfHostedPrice\":".utf8) + key), "the fact's JSON holds the key's bytes")
        }
        // And a part built under one spelling does not match the other.
        let entry = Entry(source: "s", grain: "day", event: "e", range: 0..<1, price: nil)
        XCTAssertNotEqual(PeerUsageFrozenDays.attachments([entry], ["s|e": .init(composed)]),
                          PeerUsageFrozenDays.attachments([entry], ["s|e": .init(decomposed)]))
    }
    private typealias Entry = PeerUsageFrozenDays.Entry

    func testAFullCheckRunsEvenForAKnownDigestAndARefusalForgetsIt() throws {
        try seed()
        let frozen = PeerUsageFrozenDays(recheck: { .off })
        let first = try cycle(frozen)
        XCTAssertTrue(first.requiresFullCheck)
        let registry = PeerUsageVerifiedBytes()
        XCTAssertEqual(registry.register(first), .registered)
        var before = SettledWork.shared.snapshot()
        XCTAssertEqual(registry.register(first), .registered, "the full check is read before the known digest")
        XCTAssertEqual(SettledWork.shared.since(before)[.peerCanonicalDecodes], 1)
        // Main's own bytes keep main's rule: a known digest is not checked again.
        before = SettledWork.shared.snapshot()
        XCTAssertEqual(registry.register(try oracle()), .alreadyRegistered)
        XCTAssertNil(SettledWork.shared.since(before)[.peerCanonicalDecodes])
    }

    func testARefusedFullCheckDropsEveryPartAndPublishesMainsBytes() throws {
        try seed()
        let log = Log()
        let frozen = PeerUsageFrozenDays(recheck: { .off }, log: { log.lines.append($0) })
        try assertSpliced(frozen, built: nil, "first build")
        try assertSpliced(frozen, built: 0, "settled")
        // A held part whose bytes the canonical decoder refuses (an unknown
        // count key) under its old passing verdict, on a splice that needs
        // the full check.
        frozen.plantForTesting(period: days[1]) { Self.replacing($0, "\"total_tokens\":", "\"total_tokenz\":") }
        frozen.requireFullCheckForTesting()
        let spliced = try cycle(frozen)
        XCTAssertTrue(spliced.requiresFullCheck)
        XCTAssertNotEqual(spliced.bytes, try oracle().bytes, "control: the planted part is in the splice")
        let registry = PeerUsageVerifiedBytes()
        let checked = try frozen.registerFullCheck(spliced, in: registry) { try self.oracle() }
        XCTAssertTrue(checked.registered)
        XCTAssertEqual(checked.wire.bytes, try oracle().bytes, "main's bytes are published instead")
        XCTAssertFalse(registry.contains(digest(spliced.bytes)), "the refused bytes are not an output hash")
        XCTAssertTrue(registry.contains(digest(try oracle().bytes)))
        XCTAssertEqual(frozen.counts.fullCheckRefusals, 1)
        XCTAssertEqual(log.lines.count, 1)
        XCTAssertFalse(log.lines[0].contains(days[1]), "the log names no day")
        // Every part is read again, and that splice is fully checked again.
        let next = try assertSpliced(frozen, built: days.count + 2, "after the refusal")
        XCTAssertTrue(next.requiresFullCheck)
        XCTAssertEqual(try frozen.registerFullCheck(next, in: registry) { try self.oracle() }.wire, next)
    }

    func testAScheduledRecheckUnderAFallbackRunsOncePerPeriod() throws {
        try seed()
        // Counts at or above 9e15 are not read back: every cycle takes main's path.
        try write([try fact("huge", day: days[1], tokens: 9_100_000_000_000_000)])
        let frozen = PeerUsageFrozenDays(recheck: { .weekly })
        let launch = try cycle(frozen)
        XCTAssertEqual(frozen.counts.fallbackReasons["verdict_not_canonical_fact"], 1)
        XCTAssertFalse(launch.requiresFullCheck, "an ordinary fallback keeps main's registration")
        let week = now.addingTimeInterval(7 * 86_400)
        XCTAssertTrue(frozen.recheckDue(now: week))
        let checked = try cycle(frozen, at: week)
        XCTAssertEqual(checked.bytes, try oracle().bytes)
        XCTAssertTrue(checked.requiresFullCheck, "main's path is the re-check, fully checked")
        XCTAssertEqual(frozen.lastRecheck?.fullPathReason, "verdict_not_canonical_fact")
        XCTAssertFalse(frozen.recheckDue(now: week.addingTimeInterval(60)), "the next re-check is a week later, not every cycle")
    }

    func testRecheckNowReportsAFailedPublicationAndNeverClaimsIt() throws {
        try seed()
        final class Switch: @unchecked Sendable { var fail = false }
        let failing = Switch()
        let publication = PeerUsagePublication(verifiedBytes: PeerUsageVerifiedBytes(), settings: { Data("fixed".utf8) },
                                               frozenDays: PeerUsageFrozenDays(recheck: { .off })) { data, url in
            if failing.fail { throw CocoaError(.fileWriteUnknown) }
            try SecureAtomicFileWriter.write(data, to: url, createPrivateParent: true)
        }
        let file = root.appendingPathComponent(PeerUsageExchange.fileName)
        let refresh = PeerUsageRefresh(publication: publication, shareNames: { false })
        XCTAssertNil(refresh.refresh(ledgerPath: ledger.path, fileURL: file, now: now))
        try FileManager.default.removeItem(at: file)
        failing.fail = true
        let failed = try XCTUnwrap(refresh.recheckNow(ledgerPath: ledger.path, fileURL: file, now: now))
        XCTAssertEqual(failed.publicationFailure, "peer_usage_write_failed")
        let row = HistoryRecheckResult(failed)
        XCTAssertTrue(row.checked)
        XCTAssertFalse(row.published)
        XCTAssertEqual(row.reason, "peer_usage_write_failed")
        let text = VisualizerCLIRender.historyRecheck(row)
        XCTAssertTrue(text.contains("could not be written (peer_usage_write_failed)"), text)
        XCTAssertFalse(text.contains("was published"), text)
        // The same re-check again once the write works: a new result (its
        // own serial), published.
        failing.fail = false
        let repaired = try XCTUnwrap(refresh.recheckNow(ledgerPath: ledger.path, fileURL: file, now: now))
        XCTAssertNil(repaired.publicationFailure)
        XCTAssertTrue(HistoryRecheckResult(repaired).published)
        XCTAssertEqual(try Data(contentsOf: file), try oracle().bytes)
    }

    func testTheRecheckWordingClaimsOnlyWhatHappened() {
        func text(_ checked: Bool, differing: Int = 0, document: Bool = false, published: Bool, reason: String?) -> String {
            VisualizerCLIRender.historyRecheck(HistoryRecheckResult(checked: checked, parts: 9, differingParts: differing,
                                                                    documentDiffered: document, published: published, reason: reason))
        }
        let unavailable = VisualizerCLIRender.historyRecheck(HistoryRecheckResult(nil))
        XCTAssertEqual(unavailable, "Nothing was compared (history_unavailable): the usage history could not be read, so nothing was rebuilt or shared.")
        XCTAssertEqual(text(false, published: true, reason: "no_exact_revision"),
                       "Nothing was compared (no_exact_revision): no finished days were reused, so the usage shared with other machines was built from the whole history.")
        let failedFullPath = text(false, published: false, reason: "no_exact_revision")
        XCTAssertEqual(failedFullPath, "Nothing was compared (no_exact_revision), and the usage shared with other machines could not be published.")
        XCTAssertEqual(text(true, published: true, reason: nil),
                       "Re-checked 9 days and weeks: the usage shared with other machines matches a full rebuild.")
        XCTAssertEqual(text(true, published: false, reason: "peer_usage_write_failed"),
                       "Re-checked 9 days and weeks: the usage shared with other machines matches a full rebuild. The shared file could not be written (peer_usage_write_failed).")
        XCTAssertEqual(text(true, differing: 2, document: true, published: true, reason: nil),
                       "Re-checked 9 days and weeks: 2 differed and the shared file differed. A full rebuild was published and the difference was logged.")
        XCTAssertEqual(text(true, differing: 2, published: false, reason: "peer_usage_write_failed"),
                       "Re-checked 9 days and weeks: 2 differed. The difference was logged, but the full rebuild could not be written (peer_usage_write_failed).")
        for claim in [unavailable, failedFullPath] {
            XCTAssertFalse(claim.contains("built from") || claim.contains("was published"), claim)
        }
    }
}
