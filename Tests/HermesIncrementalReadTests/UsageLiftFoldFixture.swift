import Foundation
import XCTest
@_spi(LedgerOracle) @testable import ClaudeVisualizerCore
import VisualizerTestSupport

/// #177 C1: a seeded random ledger for the lift/fold oracle. Everything the
/// engine prices or groups is exercised: four tools, four billing classes,
/// priced, unpriced, unknown and self-hosted models (own route and imported
/// peer prices), stored money of every kind or none, missing counters, two
/// machines, Hermes profiles with project attribution, groups and mixed
/// allocation, CLI project folders (some before the Git-only cutoff), a day
/// of ~850 facts, and legacy WEEK facts (Hermes and Claude weekly archive),
/// some of them in weeks that also have day facts.
struct UsageLiftFoldFixture {
    static let local = "local-installation"
    static let localMachine = "local-machine"
    static let peer = "peer-installation"
    static let peerMachine = "peer-machine"
    /// 2026-11-12 15:00 New York (a Thursday).
    static let now = ISO8601DateFormatter().date(from: "2026-11-12T14:00:00Z")!
    static let selfHostedHost = "node.local"
    static let profiles = ["alpha", "beta", "gamma"]
    static let assignments = ["alpha": "group-g", "beta": "repo-s", "gamma": "group-h"]
    static let groups = ["group-g": ["repo-r"], "group-h": ["repo-r", "repo-s"]]
    static let sources = UsageLedgerMeasurementSources.supported
    // Raw values: the release privacy scan reads member names too.
    static let profileTool = UsageHarness(rawValue: "hermes")!
    static let transcriptTool = UsageHarness(rawValue: "claudeCode")!
    static let rolloutTool = UsageHarness(rawValue: "codexCLI")!
    static let messageTool = UsageHarness(rawValue: "opencode")!

    let root: URL
    let path: String
    let defaults: IsolatedDefaults
    let metadataHome: URL
    var days: [String] = []
    var weeks: [String] = []
    var factCount = 0
    var bigDay = ""

    /// SplitMix64: the same seed always builds the same ledger.
    struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
        mutating func chance(_ percent: Int) -> Bool { int(0...99) < percent }
        mutating func pick<T>(_ values: [T]) -> T { values[int(0...(values.count - 1))] }
    }

    /// `dayCount` days of facts ending today (`dayCount` >= 60 keeps the
    /// legacy weeks before every report period).
    init(seed: UInt64, dayCount: Int = 75, factsPerDay: ClosedRange<Int> = 4...14, bigDayFacts: Int = 850) throws {
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        guard let physical = realpath(base, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(physical) }
        root = URL(fileURLWithPath: String(cString: physical)).appendingPathComponent("vz177c1-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        metadataHome = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: metadataHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        path = root.appendingPathComponent("usage-ledger.db").path
        defaults = IsolatedDefaults("vz177c1-\(seed)")
        try SelfHostedModels.save(try SelfHostedModels.Configuration(name: "Fixture local", prices: ["1", "2", "0.5", "0.25"]),
                                  host: Self.selfHostedHost, detectedModel: "default", defaults: defaults.defaults)
        try SelfHostedModels.save(try SelfHostedModels.Configuration(name: "Fixture blank", prices: ["", "", "", ""]),
                                  host: Self.selfHostedHost, detectedModel: "blank", defaults: defaults.defaults)
        let store = try UsageLedgerStore(path: path, selfHostedDefaults: defaults.defaults)
        defer { store.close() }
        _ = try store.adoptLocalInstallation(proposedInstallationID: Self.local, machineID: Self.localMachine, createdAtMs: 1)
        try store.registerInstallation(installationID: Self.peer, machineID: Self.peerMachine, createdAtMs: 1)
        // Facts up to this id predate Git-only project folders: a CLI fact's
        // folder then counts only if it is a known Git project.
        try store.writeMetadata(key: "git_only_project_cutoff_v1", value: "400")
        try store.writeMetadata(key: "git_project.repo-r", value: "repo-r")
        try store.recordRepositoriesForTesting(["repo-r"])

        var random = Random(state: seed)
        let today = AccountingCalendar.dayKey(for: Self.now)
        for offset in stride(from: dayCount - 1, through: 0, by: -1) {
            days.append(AccountingCalendar.dayKey(today, shiftedByDays: -offset)!)
        }
        bigDay = days[days.count - 2]
        var facts: [UsageLedgerFact] = []
        func dayMs(_ day: String, _ random: inout Random) -> Int64 {
            let start = AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970
            return Int64((start + Double(random.int(60...82_000))) * 1000)
        }
        for day in days {
            let count = day == bigDay ? bigDayFacts : random.int(factsPerDay)
            for index in 0..<count {
                facts.append(Self.randomFact(day: day, index: index, random: &random, at: dayMs(day, &random)))
            }
        }
        // Legacy weekly archive: weeks before the first day fact (weekly
        // only), and two weeks that also have day facts (never composed).
        let firstDate = AccountingCalendar.date(fromDayKey: days[0])!
        var week = AccountingCalendar.weekKey(for: firstDate)
        let overlapping = [week, AccountingCalendar.weekKey(week, shiftedByWeeks: 1)!]
        for _ in 0..<10 { week = AccountingCalendar.weekKey(week, shiftedByWeeks: -1)! }
        for step in 0..<12 {
            let key = step < 10 ? AccountingCalendar.weekKey(week, shiftedByWeeks: step)! : overlapping[step - 10]
            weeks.append(key)
            let monday = AccountingCalendar.mondayStart(forWeekKey: key)!.timeIntervalSince1970
            for lane in UsageLedgerLegacyLane.allCases where random.chance(lane.harness == Self.profileTool ? 90 : 60) {
                let at = Int64((monday + Double(random.int(3_600...500_000))) * 1000)
                var counts = UsageLedgerCounts(totalTokens: Int64(random.int(10_000...900_000)))
                if random.chance(50) { counts.inputTokens = Int64(random.int(1...500_000)); counts.outputTokens = Int64(random.int(1...90_000)) }
                if random.chance(30) { counts.activeMilliseconds = Int64(random.int(1...9_000_000)) }
                let money = random.chance(70) ? [UsageLedgerMoneyAmount(kind: lane.moneyKind, amount: try MicroUSD(Int64(random.int(0...9_000_000))))] : []
                facts.append(UsageLedgerFact(
                    installationID: random.chance(80) ? Self.local : Self.peer, measurementSource: lane.measurementSource,
                    sourceEventID: "legacy-\(lane.rawValue)-\(key)", sourceRevision: 0, harness: lane.harness,
                    profileID: lane.harness == Self.profileTool ? random.pick(Self.profiles) : nil,
                    provider: lane.providerLabel, model: random.pick(["unknown", "claude-sonnet-4-5", "grok-4.3"]),
                    billingClass: lane.billingClass, quality: random.chance(40) ? .estimated : .exactSourceRecorded,
                    periodGrain: .week, weekKey: key, counts: counts, money: money, sourceAtMs: at, observedAtMs: at))
            }
        }
        // #206: the writes' rollup flushes run on the fixture's clocks. With
        // the wall clock the fixture's own today was a closed day for these
        // flushes (and never for the tests, which use `now`), and how much
        // they built depended on the machine's speed: a slow host left that
        // day half built, with its `build.<day>` progress row, for good.
        try Self.onStepClock {
            try UsageLedgerRollupControl.$now.withValue(Self.now) {
                for chunk in stride(from: 0, to: facts.count, by: 500) {
                    _ = try store.apply(facts: Array(facts[chunk..<min(chunk + 500, facts.count)]))
                }
                // Attribution, self-hosted routes and imported peer prices, in one
                // transaction (a write per row made Mini-sized fixtures take minutes).
                try store.inTransaction { try Self.writeMetadata(store: store, facts: facts, random: &random) }
            }
        }
        factCount = facts.count
    }

    /// A rollup budget clock that only moves when a build step runs: each
    /// step costs `perStep` ms (through the build hook; an outer hook still
    /// runs after it), discovery and reads cost nothing. What a production
    /// slice (10 ms of `Budget.standard`) builds is then the same on every
    /// machine. Real-time budgets are `PollingBenchmarks rollup-budget`'s job.
    static func onStepClock<T>(perStep: Double = 2, _ body: () throws -> T) rethrows -> T {
        let clock = UsageRollupReviewTests.StepClock()
        let outer = UsageLedgerRollupControl.buildFault
        return try UsageLedgerRollupControl.$clock.withValue({ clock.now }) {
            try UsageLedgerRollupControl.$buildFault.withValue({ day in
                clock.advance(milliseconds: perStep)
                try outer?(day)
            }) { try body() }
        }
    }

    private static func writeMetadata(store: UsageLedgerStore, facts: [UsageLedgerFact], random: inout Random) throws {
        var attributed = Set<String>()
        for fact in facts where fact.harness == Self.profileTool && fact.periodGrain == .day {
            guard let session = fact.childSessionID, let profile = fact.profileID,
                  attributed.insert(fact.installationID + profile + session).inserted, random.chance(60) else { continue }
            let repositories = Array(["repo-r", "repo-s", "Repo-R", "repo-t"].shuffledDeterministically(&random).prefix(random.int(0...3)))
            let value = try String(decoding: JSONSerialization.data(withJSONObject: [
                "installationID": fact.installationID, "profileID": profile, "sessionID": session, "repositories": repositories,
            ], options: [.sortedKeys]), as: UTF8.self)
            try store.writeMetadata(key: "session_attribution.fixture-\(attributed.count)", value: value)
        }
        for fact in facts where fact.billingClass == .localSelfHosted {
            if fact.installationID == Self.local, let session = fact.childSessionID, random.chance(70) {
                try Self.recordRouteInTransaction(store: store, installation: fact.installationID, profile: fact.profileID ?? "",
                                                  session: session, model: fact.model,
                                                  endpoint: "http://\(Self.selfHostedHost):8000/v1")
            } else if fact.installationID == Self.peer, random.chance(70) {
                let key = SelfHostedModels.peerKey(installation: fact.installationID, source: fact.measurementSource, event: fact.sourceEventID)
                let value = try String(decoding: JSONSerialization.data(withJSONObject: [
                    "name": "Peer local", "micros": random.int(0...40_000), "provenance": random.pick(["your price", "no price"]),
                ], options: [.sortedKeys]), as: UTF8.self)
                try store.writeMetadata(key: key, value: value)
            }
        }
    }

    /// #224: one route written exactly as `UsageLedgerStore.recordSelfHostedRoute`
    /// writes it (same key, value, day/week marks and explained write), inside
    /// the caller's open transaction but without that function's own
    /// savepoint. Each savepoint re-prices EVERY self-hosted fact on release
    /// (any `self_hosted_*` write marks them all weekly-dirty), so a fixture
    /// recording hundreds of routes in a row spent ~30 s of CPU per build
    /// (routes x self-hosted facts) and the oracle suites ran past the Linux
    /// full-suite watchdog. Here the caller's one commit re-prices them once.
    /// Same final ledger: `UsageLiftFoldFixtureSetupTests` compares every
    /// table with the per-route savepoints. Requires an open transaction.
    static func recordRouteInTransaction(store: UsageLedgerStore, installation: String, profile: String, session: String,
                                         model: String, endpoint: String) throws {
        precondition(!store.isAutocommitting, "call inside store.inTransaction")
        guard let host = SelfHostedNameRules.host(endpoint), SelfHostedModels.safeModel(model) else { return }
        let key = SelfHostedModels.routeKey(installation: installation, profile: profile, session: session, model: model)
        let old = try store.metadataValue(forKey: key)
        let value = old.map { $0 == host ? host : "" } ?? host
        guard old != value else { return }
        try store.explainSelfHostedWrites {
            try store.writeMetadata(key: key, value: value)
            try store.markSelfHostedRoute(installation: installation, profile: profile, session: session, model: model)
        }
    }

    static func randomFact(day: String, index: Int, random: inout Random, at: Int64) -> UsageLedgerFact {
        let harness = random.pick([profileTool, profileTool, transcriptTool, rolloutTool, messageTool])
        let source: String
        switch harness {
        case profileTool: source = random.pick(HermesLedgerMeasurementSource.all)
        case transcriptTool: source = random.chance(80) ? CLILedgerMeasurementSource.all[0] : random.pick(MachineHistoryMeasurementSource.all)
        case rolloutTool: source = CLILedgerMeasurementSource.codexCLI
        default: source = OpenCodeLedgerMeasurementSource.messageUsage
        }
        let billing = random.pick([BillingClass.meteredAPI, .subscriptionIncluded, .subscriptionIncluded, .localSelfHosted, .unknown])
        let route: (provider: String, model: String)
        if billing == .localSelfHosted {
            route = random.pick([("self-hosted", "default"), ("self-hosted", "blank"), ("self-hosted", "unlisted"), ("self-hosted", "bonsai-8b")])
        } else {
            route = random.pick([("xai", "grok-4.3"), ("anthropic", "claude-sonnet-4-5"), ("openai-codex", "gpt-5.4"), ("openai", "gpt-5"),
                                 ("unknown", "unknown"), ("openrouter", "mystery-model"), ("zai", "glm-4.6"), ("anthropic", "")])
        }
        let model = route.model.isEmpty ? "unspecified" : route.model
        func counter(_ percent: Int, _ range: ClosedRange<Int>) -> Int64? { random.chance(percent) ? Int64(random.int(range)) : nil }
        var counts = UsageLedgerCounts(totalTokens: counter(85, 0...400_000), inputTokens: counter(80, 0...300_000),
                                       cacheReadTokens: counter(50, 0...200_000), cacheWriteTokens: counter(30, 0...50_000),
                                       outputTokens: counter(80, 0...40_000), reasoningTokens: counter(25, 0...9_000),
                                       apiCallCount: counter(70, 0...60), toolCallCount: counter(40, 0...30),
                                       activeMilliseconds: counter(50, 0...3_000_000))
        var money: [UsageLedgerMoneyAmount] = []
        for kind in [MoneyKind.actualAPI, .estimatedAPI, .subscriptionAPIEquivalent, .sourceReportedUnknown] where random.chance(12) {
            money.append(UsageLedgerMoneyAmount(kind: kind, amount: try! MicroUSD(Int64(random.int(0...3_000_000)))))
        }
        if !counts.hasAnyValue && money.isEmpty { counts.activeMilliseconds = 1 }
        let installation = random.chance(80) ? local : peer
        let profile = harness == profileTool ? random.pick(profiles) : random.pick(["repo-r", "repo-s", "Mixed-Case", "/srv/accounts/folder"])
        let parent = "s-\(random.int(0...40))"
        let child = random.chance(60) ? parent : "\(parent)-c\(random.int(0...3))"
        let event = (installation == peer && random.chance(50) ? "peer-" : "e-") + "\(day)-\(index)-\(random.next() % 1_000_000)"
        return UsageLedgerFact(
            installationID: installation, measurementSource: source, sourceEventID: event, sourceRevision: Int64(random.int(0...4)),
            harness: harness, profileID: random.chance(95) ? profile : nil, parentSessionID: random.chance(90) ? parent : nil,
            childSessionID: child, provider: route.provider, model: model, billingClass: billing,
            quality: random.pick([MeasurementQuality.exactSourceRecorded, .exactSourceRecorded, .reconstructed, .estimated, .lowerBound]),
            periodGrain: .day, dayKey: day, counts: counts, money: money, sourceAtMs: at, observedAtMs: at)
    }

    func remove() {
        defaults.remove()
        try? FileManager.default.removeItem(at: root)
    }

    func readOnlyStore() throws -> UsageLedgerStore {
        try UsageLedgerStore.openReadOnly(path: path, selfHostedDefaults: defaults.defaults)
    }

    func writableStore() throws -> UsageLedgerStore {
        try UsageLedgerStore(path: path, selfHostedDefaults: defaults.defaults)
    }

    func reportSource(maximumRows: Int, scope: UsageBillingScope = .both) -> UsageReportLedgerSource {
        var source = UsageReportLedgerSource(ledgerPath: path, measurementSources: Self.sources,
                                             billing: .init(scope: scope, includesUnknownBucket: true), maximumRows: maximumRows)
        source.sessionMetadata = UsageSessionMetadata(home: metadataHome, minimumInterval: 0)
        source.selfHostedDefaults = defaults.defaults
        return source
    }
}

extension Array {
    func shuffledDeterministically(_ random: inout UsageLiftFoldFixture.Random) -> [Element] {
        var out = self
        guard out.count > 1 else { return out }
        for index in stride(from: out.count - 1, to: 0, by: -1) { out.swapAt(index, random.int(0...index)) }
        return out
    }
}

/// Runs `body` on the pre-C1 engine.
func onLegacyEngine<T>(_ body: () throws -> T) rethrows -> T {
    try UsageLedgerFoldOracle.$usesLegacyEngine.withValue(true) { try body() }
}

/// A result or its error, comparable across the two engines. Two failures
/// are equal: a shape both engines refuse (validation, or SQL that names a
/// column the shape does not have) is refused by both, while SQLite's
/// message may name a different missing column.
enum OracleOutcome<T: Equatable>: Equatable {
    case value(T)
    case failure(String)

    init(_ body: () throws -> T) {
        do { self = .value(try body()) } catch { self = .failure(String(describing: error)) }
    }

    static func == (lhs: OracleOutcome, rhs: OracleOutcome) -> Bool {
        switch (lhs, rhs) {
        case (.value(let a), .value(let b)): return a == b
        case (.failure, .failure): return true
        default: return false
        }
    }
}
