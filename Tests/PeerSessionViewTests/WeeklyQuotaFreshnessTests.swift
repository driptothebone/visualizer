import XCTest
@testable import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// Provider probes are fixtures only: no credential reads, installed app or network.
final class WeeklyQuotaFreshnessTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/synthetic-unused-weekly")
    private let account = "aaaaaaaaaaaaaaaaaaaa"

    private func payload(at observed: Date, reset: Date? = nil) -> Data {
        let weeklyReset = ISO8601DateFormatter().string(from: reset ?? observed.addingTimeInterval(604800))
        let fiveReset = ISO8601DateFormatter().string(from: observed.addingTimeInterval(18000))
        return Data("""
        {"ok":true,"five_hour":{"utilization":7,"resets_at":"\(fiveReset)"},
        "seven_day":{"utilization":23,"resets_at":"\(weeklyReset)"}}
        """.utf8)
    }

    func testHealthySixMinuteWeeklyIsCurrentEvenNearResetStart() throws {
        let observed = Date(timeIntervalSince1970: 1_800_000_000)
        let limits = try XCTUnwrap(ClaudeUsageRules.decodeRateLimits(payload(at: observed), observedAt: observed))
        let now = observed.addingTimeInterval(360)
        XCTAssertFalse(try XCTUnwrap(limits.sevenDay).canBeStaleImmediatelyAfterReset,
                       "the API does not use the statusline carryover heuristic")
        XCTAssertEqual(RateLimitDisplayValue(window: limits.sevenDay, now: now).percentage, 23)
        XCTAssertTrue(QuotaWindowValidity(window: limits.sevenDay!, source: "claude-local", now: now).isCurrent,
                      "a healthy same-state native/export mismatch is not reproduced by TTL or carryover")
    }

    func testFableAndSameAccountPeerNeverAgeOutAndResetToZero() throws {
        let observed = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = observed.addingTimeInterval(604800)
        let window = RateLimits.RateWindow(usedPercentage: 23, resetsAt: reset, windowType: .sevenDay,
            canBeStaleImmediatelyAfterReset: true, observedAt: observed, maximumObservationAge: 600)
        XCTAssertNil(window.maximumObservationAge)
        let peerWindow = PeerRateWindow(usagePercent: nil, reportedPercent: 23, resetsAt: reset, observedAt: observed, isStale: true)
        let peer = PeerRateLimits(weekly: peerWindow, fableWeekly: peerWindow, weeklyAccountFingerprint: account)
        let row = QuotaHistoryPresentation(.init(record: .init(scope: .init(provider: "claude", source: "usage-api", profile: "local"),
            account: account, windowID: "fableWeekly", durationMinutes: 10080, percentage: 23,
            observedAt: observed, resetsAt: reset), ownershipVerified: true, currentUnknown: true))
        XCTAssertFalse(row.currentUnknown)
        for age in [1140.0, 36000, 604801] {
            let now = observed.addingTimeInterval(age)
            let expected = age >= 604800 ? 0 : 23
            XCTAssertFalse(window.isSuspectedCarryover(now: now))
            XCTAssertEqual(RateLimitDisplayValue(window: window, now: now).percentage, expected)
            XCTAssertEqual(row.weeklyPercentage(now: now), expected)
            let selected = PeerRules.sharedQuotaSelection(local: nil, localAccountFingerprint: account,
                peer: peer, peerFreshness: .stale, now: now).rateLimits
            XCTAssertEqual(RateLimitDisplayValue(window: selected?.sevenDay, now: now).percentage, expected)
            XCTAssertEqual(RateLimitDisplayValue(window: selected?.fableWeekly, now: now).percentage, expected)
            XCTAssertNil(PeerRules.sharedRateLimits(local: nil, localAccountFingerprint: "other", peer: peer, peerFreshness: .stale, now: now))
        }
    }

    func testMissedPollDoesNotGreySixOrNineteenMinuteWeekly() async throws {
        let observed = Date(timeIntervalSince1970: 1_800_000_000)
        let success = payload(at: observed)
        let reader = ClaudeQuotaScanService(probe: { _ in success })
        _ = await reader.scanIfNeeded(claudeHome: home, scope: account, now: observed)
        // A fixture that succeeds once then fails, including the throttled failure path.
        let probe = WeeklyProbe(success)
        let failing = ClaudeQuotaScanService(probe: { _ in probe.read() })
        _ = await failing.scanIfNeeded(claudeHome: home, scope: account, now: observed)
        for age in [360.0, 370, 1140, 36000] {
            let now = observed.addingTimeInterval(age)
            guard case .unavailable(let health, let retained) = await failing.scanIfNeeded(claudeHome: home, scope: account, now: now) else {
                return XCTFail("a failed attempt remains a failed attempt, not a fresh observation")
            }
            XCTAssertNotNil(health.failureCode)
            XCTAssertEqual(retained?.sevenDay?.observedAt, observed, "never redate a cached success")
            XCTAssertEqual(RateLimitDisplayValue(window: retained?.sevenDay, now: now).percentage, 23,
                           "Weekly must stay coloured after a missed poll at age \(age)")
            XCTAssertNil(RateLimitDisplayValue(window: retained?.fiveHour, now: now).percentage,
                         "short-window failure policy is unchanged")
        }
    }

    func testWeeklyNeverAgesOutAndCannotCrossAccountScope() async throws {
        let observed = Date(timeIntervalSince1970: 1_800_000_000)
        let probe = WeeklyProbe(payload(at: observed))
        let reader = ClaudeQuotaScanService(probe: { _ in probe.read() })
        _ = await reader.scanIfNeeded(claudeHome: home, scope: account, now: observed)
        guard case .unavailable(_, let retained) = await reader.scanIfNeeded(claudeHome: home, scope: account, now: observed.addingTimeInterval(14400)) else {
            return XCTFail("fixture failure")
        }
        XCTAssertEqual(RateLimitDisplayValue(window: retained?.sevenDay, now: observed.addingTimeInterval(14400)).percentage, 23)
        guard case .unavailable(_, let other) = await reader.scanIfNeeded(claudeHome: home, scope: "bbbbbbbbbbbbbbbbbbbb", now: observed.addingTimeInterval(14401)) else {
            return XCTFail("account B must not inherit A")
        }
        XCTAssertNil(other)
        let reset = observed.addingTimeInterval(360)
        let limits = try XCTUnwrap(ClaudeUsageRules.decodeRateLimits(payload(at: observed, reset: reset), observedAt: observed))
        XCTAssertEqual(RateLimitDisplayValue(window: limits.sevenDay, now: reset).percentage, 0, "reset boundary starts at zero")
        XCTAssertEqual(RateLimitDisplayValue(window: limits.sevenDay, now: reset.addingTimeInterval(1)).percentage, 0)
        XCTAssertNil(RateLimitDisplayValue(window: nil, now: observed).percentage)
    }

    func testClaudeAndCodexWeeklyHaveResetOnlyLifetime() throws {
        let observed = Date(timeIntervalSince1970: 1_800_000_000)
        let claude = try XCTUnwrap(ClaudeUsageRules.decodeRateLimits(payload(at: observed), observedAt: observed))
        let codex = try XCTUnwrap(HermesCodexUsageRules.decodeRateLimits(Data("""
        {"ok":true,"rate_limit":{"secondary_window":{"used_percent":15,"limit_window_seconds":604800,"reset_at":1800604800}}}
        """.utf8), observedAt: observed))
        for age in [360.0, 1140, 36000, 500000] {
            let now = observed.addingTimeInterval(age)
            XCTAssertEqual(RateLimitDisplayValue(window: claude.sevenDay, now: now).percentage, 23)
            XCTAssertEqual(RateLimitDisplayValue(window: codex.sevenDay, now: now).percentage, 15)
        }
        for limits in [claude, codex] {
            XCTAssertEqual(RateLimitDisplayValue(window: limits.sevenDay, now: observed.addingTimeInterval(604801)).percentage, 0)
        }
    }

    @MainActor
    func testRetainedWeeklyAgreesAcrossNativeHistoryExporterAndPhoneWire() async throws {
        for age in [1140.0, 36000, 604801] { try await assertWeeklyWire(age: age) }
    }

    @MainActor
    private func assertWeeklyWire(age: TimeInterval) async throws {
        // Exporter owns a real-time clock; keep the synthetic read nineteen minutes old.
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let observed = now.addingTimeInterval(-age)
        let expected = age >= 604800 ? 0 : 23
        let probe = WeeklyProbe(payload(at: observed))
        let reader = ClaudeQuotaScanService(probe: { _ in probe.read() })
        _ = await reader.scanIfNeeded(claudeHome: home, scope: account, now: observed)
        guard case .unavailable(let health, let retained) = await reader.scanIfNeeded(claudeHome: home, scope: account, now: now) else {
            return XCTFail("fixture failure")
        }
        let selected = PeerRules.sharedQuotaSelection(local: retained, localAccountFingerprint: account,
            peer: nil, peerFreshness: .live, now: now).rateLimits
        let percentage = RateLimitDisplayValue(window: selected?.sevenDay, now: now).percentage
        XCTAssertEqual(percentage, expected, "both native layouts use this display value")
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!).appendingPathComponent("weekly-freshness-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = QuotaHistoryStore(url: root.appendingPathComponent("history.json"), now: now)
        let scope = QuotaHistoryScope(provider: "claude", source: "usage-api", profile: "local")
        try store.record([.init(scope: scope, account: account, windowID: "weekly", durationMinutes: 10080,
            percentage: 23, observedAt: observed, resetsAt: retained?.sevenDay?.resetsAt)], now: now)
        let current: Set<QuotaHistoryWindowIdentity> = percentage == nil ? [] : [.init(provider: "claude", windowID: "weekly", durationMinutes: 10080)]
        let history = QuotaHistoryPolicy.select(store.read(scope: scope, account: account, since: nil, now: now), current: current)
        XCTAssertTrue(history.isEmpty, "native history rows must not duplicate a current weekly bar")
        let output = root.appendingPathComponent("state.json")
        ExternalStateExporter(outputURL: output).export(claudeSessions: [], codexSessions: [], quotaHistory: history,
            claudeRateLimits: selected, claudeAccountFingerprint: account, claudeQuotaReadHealth: health,
            codexRateLimits: nil, claudeWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0),
            codexWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0))
        let bytes = try Data(contentsOf: output)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        for data in [bytes, try NetworkStateProjection.encode(bytes), try JSONEncoder().encode(DashboardStateDTO(legacyExport: bytes))] {
            let state = try decoder.decode(PeerState.self, from: data)
            let weekly = state.rateLimits?["claude"]?.weekly
            XCTAssertEqual(weekly?.usagePercent, expected)
            XCTAssertEqual(weekly?.isStale, false)
            XCTAssertEqual(weekly?.observedAt, observed)
            XCTAssertEqual(RateLimitDisplayValue(window: PeerRules.rateLimits(from: state.rateLimits?["claude"], now: now)?.sevenDay, now: now).percentage, expected,
                           "receiving Mac must accept the same weekly lifetime")
        }
    }
}

private final class WeeklyProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let success: Data
    private var calls = 0
    init(_ success: Data) { self.success = success }
    func read() -> Data? {
        lock.lock(); defer { lock.unlock() }
        calls += 1
        return calls == 1 ? success : nil
    }
}
