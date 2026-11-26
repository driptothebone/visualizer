import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

final class CurrentClaudeLimitsTests: XCTestCase {
    @MainActor
    func testSuccessfulSparseReadSupersedesOldFiveHourInBothWireChannels() throws {
        let now = Date()
        let old = now.addingTimeInterval(-259200)
        let account = AccountFingerprintRules.fingerprint(forStableIdentity: "synthetic-current-account")!
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!)
            .appendingPathComponent("current-claude-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = QuotaHistoryStore(url: root.appendingPathComponent("history.json"), now: now)
        let scope = QuotaHistoryScope(provider: "claude", source: "usage-api", profile: "local")
        try store.record([.init(scope: scope, account: account, windowID: "fiveHour", durationMinutes: 300,
            percentage: 3, observedAt: old, resetsAt: old.addingTimeInterval(3600))], now: now)
        let history = QuotaHistoryPolicy.select(store.read(scope: scope, account: account, since: nil, now: now), current: [])
        let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(3600))
        // Null, absent, idle (zero without a reset) and reset-past are not proof of a current zero.
        for fiveHour in ["omitted", "null", "{}", "{\"utilization\":0,\"resets_at\":null}",
                         "{\"utilization\":3,\"resets_at\":\"2000-01-01T00:00:00Z\"}",
                         "{\"utilization\":0,\"resets_at\":\"\(reset)\"}"] {
            let member = fiveHour == "omitted" ? "" : "\"five_hour\":\(fiveHour),"
            let payload = Data("{\"ok\":true,\(member)\"seven_day\":{\"utilization\":78,\"resets_at\":\"\(reset)\"}}".utf8)
            let limits = try XCTUnwrap(ClaudeUsageRules.decodeRateLimits(payload, observedAt: now))
            for failure in [ClaudeQuotaReadFailure?.none, .some(.timeout)] {
                let output = root.appendingPathComponent("state.json")
                ExternalStateExporter(outputURL: output).export(claudeSessions: [], codexSessions: [], quotaHistory: history,
                    claudeRateLimits: failure == nil ? limits : nil, claudeAccountFingerprint: account,
                    claudeQuotaReadHealth: .init(failureCode: failure, attemptedAt: now), codexRateLimits: nil,
                    claudeWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0),
                    codexWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0))
                let bytes = try Data(contentsOf: output)
                for data in [bytes, try NetworkStateProjection.encode(bytes)] {
                    let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    let claude = (raw["rateLimits"] as? [String: [String: Any]])?["claude"]
                    let window = claude?["fiveHour"] as? [String: Any]
                    let rows = raw["quotaHistory"] as? [Any] ?? []
                    if failure != nil {
                        XCTAssertEqual(window?["reportedPercent"] as? Int, 3, "failed read still retains genuine history")
                        XCTAssertEqual(rows.count, 1)
                    } else {
                        XCTAssertNotEqual(window?["reportedPercent"] as? Int, 3, "successful current read must never resurrect a superseded/reset-past 3%")
                        XCTAssertTrue(rows.isEmpty, "the separate history channel must also stop displaying the superseded window")
                        if fiveHour.contains(reset) { XCTAssertEqual(window?["usagePercent"] as? Int, 0) }
                    }
                }
            }
        }
    }

    func testSparseSuccessRemainsSupersededAfterRestartAndLaterFailure() throws {
        let now = Date()
        let old = now.addingTimeInterval(-259200)
        let account = AccountFingerprintRules.fingerprint(forStableIdentity: "synthetic-current-account")!
        let other = AccountFingerprintRules.fingerprint(forStableIdentity: "synthetic-other-account")!
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!)
            .appendingPathComponent("superseded-history-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("history.json")
        let scope = QuotaHistoryScope(provider: "claude", source: "usage-api", profile: "local")
        let store = QuotaHistoryStore(url: file, now: now)
        try store.record([.init(scope: scope, account: account, windowID: "fiveHour", durationMinutes: 300,
            percentage: 3, observedAt: old, resetsAt: old.addingTimeInterval(3600))], now: now)
        let weekly = QuotaHistoryRecord(scope: scope, account: account, windowID: "weekly", durationMinutes: 10080,
            percentage: 78, observedAt: now, resetsAt: now.addingTimeInterval(3600))
        let read = { (store: QuotaHistoryStore, owner: String, at: Date) in
            QuotaHistoryPolicy.select(store.read(scope: scope, account: owner, since: nil, now: at), current: [])
        }
        XCTAssertEqual(read(store, account, now).first?.percentage, 3, "without a newer success, genuine failed-read history survives")
        try store.record([.init(scope: scope, account: other, windowID: "weekly", durationMinutes: 10080,
            percentage: 22, observedAt: now, resetsAt: now.addingTimeInterval(3600))], now: now)
        XCTAssertEqual(read(store, account, now).first?.percentage, 3, "another account cannot supersede this account")
        try store.record([weekly], now: now)
        XCTAssertFalse(read(store, account, now).contains { $0.windowID == "fiveHour" })
        let later = now.addingTimeInterval(172800)
        let restarted = QuotaHistoryStore(url: file, now: later)
        try restarted.record([], now: later) // subsequent failure writes no success
        let rows = read(restarted, account, later)
        XCTAssertEqual(rows.map(\.windowID), ["weekly"], "old 5h must not resurrect after restart, TTL or failed refresh")
        XCTAssertEqual(rows.first?.percentage, 78)
    }

    func testRowSelectionWireRejectsUnknownAndMalformedMetadata() throws {
        for value in ["not-a-bool", 1, ["private": "never-export"]] as [Any] {
            let bytes = try JSONSerialization.data(withJSONObject: ["rateLimitRows": ["claudeFiveHour": value,
                "unreviewed": "never-export"]])
            let dto = try JSONEncoder().encode(DashboardStateDTO(legacyExport: bytes))
            XCTAssertFalse(String(decoding: dto, as: UTF8.self).contains("never-export"))
            let projected = try NetworkStateProjection.encode(bytes)
            XCTAssertFalse(String(decoding: projected, as: UTF8.self).contains("never-export"))
        }
    }

    @MainActor
    func testRowPreferencesReachLocalPeerAndDashboardWire() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!)
            .appendingPathComponent("row-selection-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("state.json")
        ExternalStateExporter(outputURL: output).export(claudeSessions: [], codexSessions: [],
            rateLimitRows: .init(claudeFiveHour: false, claudeFable: false),
            claudeRateLimits: nil, codexRateLimits: nil,
            claudeWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0),
            codexWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0))
        let bytes = try Data(contentsOf: output)
        for data in [bytes, try NetworkStateProjection.encode(bytes),
                     try JSONEncoder().encode(DashboardStateDTO(legacyExport: bytes))] {
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rows = try XCTUnwrap(raw["rateLimitRows"] as? [String: Bool], "row choices must cross the real publication chain")
            XCTAssertEqual(rows["claudeFable"], false)
            XCTAssertEqual(rows["claudeWeekly"], true)
        }
    }
}
