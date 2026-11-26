import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

private final class RetentionProbe: @unchecked Sendable {
    var succeeds = true
    let data: Data
    init(now: Date) {
        let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(3600))
        data = Data("{\"ok\":true,\"five_hour\":{\"utilization\":30,\"resets_at\":\"\(reset)\"}}".utf8)
    }
    func read() -> Data? { succeeds ? data : nil }
}

final class ProviderLimitRetentionTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var account: String { AccountFingerprintRules.fingerprint(forStableIdentity: "retention-account-a")! }

    func testClaudeFailureAfterOvernightKeepsOriginalObservationButSwitchDoesNot() async throws {
        let probe = RetentionProbe(now: now)
        let reader = ClaudeQuotaScanService(probe: { _ in probe.read() })
        let home = URL(fileURLWithPath: "/synthetic-unused")
        _ = await reader.scanIfNeeded(claudeHome: home, scope: account, now: now)
        probe.succeeds = false
        let later = now.addingTimeInterval(172800)
        guard case .unavailable(_, let retained) = await reader.scanIfNeeded(claudeHome: home, scope: account, now: later) else {
            return XCTFail("failed refresh is never a current observation")
        }
        XCTAssertEqual(retained?.fiveHour?.usedPercentage, 30)
        XCTAssertEqual(retained?.fiveHour?.observedAt, now)
        XCTAssertNil(RateLimitDisplayValue(window: retained?.fiveHour, now: later).percentage)
        guard case .unavailable(_, let switched) = await reader.scanIfNeeded(claudeHome: home, scope: "different-account", now: later) else {
            return XCTFail("account B has no successful reading")
        }
        XCTAssertNil(switched, "never relabel account A's reading as account B")
    }

    func testRestartRetainsAllWindowsAndAccountSeparation() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!).appendingPathComponent("limit-retention-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("history.json")
        let scope = QuotaHistoryScope(provider: "claude", source: "usage-api", profile: "local")
        let store = QuotaHistoryStore(url: url, now: now)
        let records = ["fiveHour", "weekly", "fableWeekly"].map {
            QuotaHistoryRecord(scope: scope, account: account, windowID: $0, durationMinutes: $0 == "fiveHour" ? 300 : 10080,
                percentage: 30, observedAt: now, resetsAt: now.addingTimeInterval(3600))
        }
        try store.record(records, now: now)
        let later = now.addingTimeInterval(172800)
        let restarted = QuotaHistoryStore(url: url, now: later)
        try restarted.record([], now: later) // failed/sparse refresh
        let values = restarted.read(scope: scope, account: account, since: nil, now: later)
        XCTAssertEqual(values.count, 3)
        XCTAssertTrue(values.allSatisfy { $0.record.percentage == 30 && $0.record.observedAt == now && $0.currentUnknown })
        XCTAssertTrue(restarted.read(scope: scope, account: "bbbbbbbbbbbbbbbbbbbb", since: nil, now: later).isEmpty)
        let rows = QuotaHistoryPolicy.select(values, current: [])
        XCTAssertTrue(QuotaHistoryRowsView.headerText(.init(source: "usage-api", rows: rows), now: later).contains("reset passed"))
    }

    func testFirstStalePeerSnapshotIsHistoricalNotDiscardedOrMadeFresh() {
        let window = PeerRateWindow(usagePercent: nil, reportedPercent: 30, resetsAt: now.addingTimeInterval(3600), observedAt: now, isStale: true)
        let peer = PeerRateLimits(fiveHour: window, weekly: window, fableWeekly: window, weeklyAccountFingerprint: account)
        let later = now.addingTimeInterval(172800)
        let captured = QuotaHistoryCapture.peer(peer, provider: "claude", peerID: "aaaaaaaaaaaaaaaaaaaa", localAccount: account, local: nil, now: later)
        XCTAssertEqual(captured.count, 3)
        XCTAssertTrue(captured.allSatisfy { $0.percentage == 30 && $0.observedAt == now })
        XCTAssertEqual(RateLimitDisplayValue(window: PeerRules.rateLimits(from: peer, now: later)?.sevenDay, now: later).percentage, 0, "weekly resets to zero while five-hour history stays unavailable")
        XCTAssertTrue(QuotaHistoryCapture.peer(peer, provider: "claude", peerID: "aaaaaaaaaaaaaaaaaaaa", localAccount: "different", local: nil, now: later).isEmpty)
    }

    @MainActor
    func testRestartedLocalHistoryReachesPeerWireWithoutEchoOrCurrentAuthority() throws {
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) - 172800)
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!).appendingPathComponent("limit-wire-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = QuotaHistoryStore(url: root.appendingPathComponent("history.json"), now: now)
        let record = QuotaHistoryRecord(scope: .init(provider: "claude", source: "usage-api", profile: "local"), account: account,
            windowID: "weekly", durationMinutes: 10080, percentage: 30, observedAt: now, resetsAt: now.addingTimeInterval(3600))
        try store.record([record], now: now)
        let rows = QuotaHistoryPolicy.select(store.read(scope: record.scope, account: account, since: nil, now: now), current: [])
        let output = root.appendingPathComponent("state.json")
        ExternalStateExporter(outputURL: output).export(claudeSessions: [], codexSessions: [], quotaHistory: rows,
            claudeRateLimits: nil, claudeAccountFingerprint: account, codexRateLimits: nil,
            claudeWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0), codexWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0))
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let bytes = try Data(contentsOf: output)
        for data in [bytes, try NetworkStateProjection.encode(bytes)] {
            let state = try decoder.decode(PeerState.self, from: data)
            let window = state.rateLimits?["claude"]?.weekly
            XCTAssertEqual(window?.reportedPercent, 30)
            XCTAssertEqual(window?.observedAt, now)
            XCTAssertEqual(window?.isStale, false)
            XCTAssertEqual(window?.usagePercent, 0)
            XCTAssertEqual(QuotaHistoryCapture.peer(state.rateLimits?["claude"], provider: "claude", peerID: "bbbbbbbbbbbbbbbbbbbb",
                localAccount: account, local: nil, now: Date()).first?.observedAt, now)
        }

        // Received history is not this Mac's observation, even if its account matches.
        let remoteRecord = QuotaHistoryRecord(scope: .init(provider: "claude", source: "peer", profile: "aaaaaaaaaaaaaaaaaaaa"),
            account: account, windowID: "weekly", durationMinutes: 10080, percentage: 55, observedAt: now, resetsAt: now.addingTimeInterval(3600))
        try store.record([remoteRecord], now: Date())
        let remoteRows = QuotaHistoryPolicy.select(store.read(scope: remoteRecord.scope, account: account, since: nil, now: Date()), current: [])
        ExternalStateExporter(outputURL: output).export(claudeSessions: [], codexSessions: [], quotaHistory: remoteRows,
            claudeRateLimits: nil, claudeAccountFingerprint: account, codexRateLimits: nil,
            claudeWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0), codexWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0))
        let localBytes = try Data(contentsOf: output)
        let localJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: localBytes) as? [String: Any])
        XCTAssertEqual((localJSON["quotaHistory"] as? [Any])?.count, 1, "local web dashboard keeps Other Mac history")
        let networkBytes = try NetworkStateProjection.encode(localBytes)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: networkBytes) as? [String: Any])
        XCTAssertTrue((raw["quotaHistory"] as? [Any])?.isEmpty == true)
        let peer = try decoder.decode(PeerState.self, from: networkBytes)
        XCTAssertNil(peer.rateLimits?["claude"]?.weekly, "no peer quota echo")
    }

    @MainActor
    func testCodexRestartHistoryNeedsMatchingLocalAccountAndKeepsObservationAge() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!).appendingPathComponent("codex-wire-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("state.json")
        let observed = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) - 172800)
        let candidate = QuotaAccountProjection.Candidate(account: account, label: "Codex", source: "account-api", percentage: 30,
            observedAt: observed, resetsAt: observed.addingTimeInterval(3600), windowID: "weekly", duration: 604800,
            currentReadSucceeded: false, maximumAge: 600)
        let values = QuotaAccountProjection.select([candidate], now: Date())
        XCTAssertTrue(values[0].isCurrent)
        XCTAssertEqual(values[0].percentage, 0)
        for proof in [account, "different-account"] {
            ExternalStateExporter(outputURL: output).export(claudeSessions: [], codexSessions: [], codexAccounts: values,
                claudeRateLimits: nil, codexRateLimits: nil, codexWeeklyQuotaAccountFingerprint: proof,
                claudeWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0), codexWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0))
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            let state = try decoder.decode(PeerState.self, from: Data(contentsOf: output))
            if proof == account {
                XCTAssertEqual(state.rateLimits?["codex"]?.weekly?.reportedPercent, 0)
                XCTAssertEqual(state.rateLimits?["codex"]?.weekly?.observedAt, observed)
                XCTAssertEqual(state.rateLimits?["codex"]?.weekly?.isStale, false)
                XCTAssertEqual(state.rateLimits?["codex"]?.weekly?.usagePercent, 0)
            } else {
                XCTAssertNil(state.rateLimits?["codex"]?.weekly)
            }
        }
    }
}
