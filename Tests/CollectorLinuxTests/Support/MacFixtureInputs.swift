import ClaudeVisualizerCore
import Foundation

/// The fixed inputs behind the Mac-made fixtures in
/// `Tests/Fixtures/linux-collector/mac-made/`.
///
/// Compiled twice, from this one file: into `CollectorLinuxTests` on Linux,
/// and on the Mac by `scripts/make-linux-collector-mac-fixtures.sh`, which
/// runs the real macOS code (CryptoKit, Compression, `PeerUsageExchange.encode`)
/// over them and commits the outputs. The Linux tests then check that Linux
/// reads and reproduces those Mac outputs. Public Core API only.
enum MacFixtureInputs {
    /// 2026-11-12T08:00:00Z and 2026-11-10T09:00:00Z.
    static let daySourceAtMs: Int64 = 1_794_470_400_000
    static let weekSourceAtMs: Int64 = 1_794_301_200_000

    /// One priced Hermes day fact and one unpriced Codex week fact.
    static func peerUsageDocument() throws -> PeerUsageExchange.Document {
        let priced = UsageLedgerFact(
            installationID: "fixture-installation",
            measurementSource: "fixture-source",
            sourceEventID: "fixture-event-1",
            sourceRevision: 1,
            harness: UsageHarness(rawValue: "hermes")!,
            profileID: "fixture-profile",
            provider: "fixture-backend-beta",
            model: "fixture-model-alpha",
            billingClass: .meteredAPI,
            quality: .exactSourceRecorded,
            periodGrain: .day,
            dayKey: AccountingCalendar.dayKey(forMs: daySourceAtMs),
            counts: UsageLedgerCounts(totalTokens: 1_200, inputTokens: 1_000, outputTokens: 200, apiCallCount: 3),
            money: [UsageLedgerMoneyAmount(kind: .actualAPI, amount: try MicroUSD(4_200))],
            sourceAtMs: daySourceAtMs,
            observedAtMs: daySourceAtMs + 1_000
        )
        let unpriced = UsageLedgerFact(
            installationID: "fixture-installation",
            measurementSource: "fixture-rollout",
            sourceEventID: "fixture-event-2",
            sourceRevision: 2,
            harness: .codexCLI,
            projectID: "fixture-project",
            provider: "fixture-backend-delta",
            model: "fixture-model-gamma",
            billingClass: .subscriptionIncluded,
            quality: .estimated,
            periodGrain: .week,
            weekKey: AccountingCalendar.weekKey(forMs: weekSourceAtMs),
            counts: UsageLedgerCounts(totalTokens: 900),
            sourceAtMs: weekSourceAtMs,
            observedAtMs: weekSourceAtMs + 2_000
        )
        return PeerUsageExchange.Document(
            installationID: "fixture-installation",
            machineID: "fixture-machine",
            machineName: "linux-fixture",
            ledgerSchema: 4,
            facts: [priced, unpriced],
            shareNames: false
        )
    }

    /// Messages (UTF-8) hashed with SHA-256 on both systems.
    static let sha256Messages: [String: String] = [
        "empty": "",
        "abc": "abc",
        "long": String(repeating: "visualizer-linux-collector|", count: 100),
    ]

    /// (key bytes, message) pairs for HMAC-SHA256 on both systems: the RFC
    /// 4231 cases 1, 2 and 6 (a key longer than the block), plus an app-shaped one.
    static let hmacCases: [String: (key: [UInt8], message: String)] = [
        "rfc4231-1": ([UInt8](repeating: 0x0b, count: 20), "Hi There"),
        "rfc4231-2": (Array("Jefe".utf8), "what do ya want for nothing?"),
        "rfc4231-6": ([UInt8](repeating: 0xaa, count: 131), "Test Using Larger Than Block-Size Key - Hash Key First"),
        "access-key-shaped": (Array(0..<16), "visualizer-access-key-v1|fixture-secret"),
    ]

    /// Core's own derivations that rest on SHA-256/HMAC-SHA256.
    static func coreDerivations() -> [String: String] {
        [
            "accountPseudonym": NetworkStateProjection.accountPseudonym("fixture-account"),
            "peerUsagePseudonym": PeerUsageExchange.pseudonym("event", "fixture-event-1"),
            "dashboardCorrelator": DashboardAccountCorrelator.correlate("fixture-account", key: Data(0..<32)) ?? "nil",
            "machineID": UsageLedgerMachineIdentity.machineID(platformUUID: "00000000-0000-4000-8000-000000000000"),
            "factContentDigest": (try? peerUsageDocument().facts.first?.contentDigest) ?? "nil",
        ]
    }
}
