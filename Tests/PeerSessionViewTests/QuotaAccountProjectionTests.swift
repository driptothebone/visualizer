import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

final class QuotaAccountProjectionTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var account: String { AccountFingerprintRules.fingerprint(forStableIdentity: "synthetic-account-a")! }
    func candidate(peer: Bool, age: TimeInterval, reset: TimeInterval = 86400, current: Bool = true, identity: String? = nil) -> QuotaAccountProjection.Candidate {
        .init(account: identity ?? (peer ? NetworkStateProjection.accountPseudonym(account) : account), label: peer ? "Other Mac" : "Codex", source: peer ? "peer" : "account-api", percentage: peer ? 21 : 10, observedAt: now.addingTimeInterval(-age), resetsAt: now.addingTimeInterval(reset), windowID: "weekly", duration: 604800, currentReadSucceeded: current, maximumAge: 600)
    }
    func testSharedQuotaValidityGolden() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Fixtures/golden/quota-validity.json"))) as? [String: Any])
        let formatter = ISO8601DateFormatter()
        let now = try XCTUnwrap(formatter.date(from: json["now"] as! String))
        for row in json["cases"] as! [[String: Any]] {
            let wire = row["window"] as! [String: Any]
            let window = RateLimits.RateWindow(usedPercentage: wire["reportedPercent"] as! Int, resetsAt: formatter.date(from: wire["resetsAt"] as! String)!, windowType: .sevenDay, observedAt: formatter.date(from: wire["observedAt"] as! String), maximumObservationAge: row["maximumAge"] as? Double)
            let validity = QuotaWindowValidity(window: window, source: wire["source"] as! String, now: now)
            XCTAssertEqual(validity.isCurrent, !(wire["isStale"] as! Bool), row["name"] as! String)
            XCTAssertEqual(validity.reason.rawValue, wire["reasonCode"] as? String)
            XCTAssertEqual(validity.validUntil, formatter.date(from: wire["validUntil"] as! String))
            XCTAssertEqual(RateLimitDisplayValue(window: window, now: now).percentage, wire["usagePercent"] as? Int)
        }
    }

    func testRawWindowExportValidityIsComputedInCore() {
        let window = RateLimits.RateWindow(usedPercentage: 10, resetsAt: now.addingTimeInterval(86400), windowType: .sevenDay, observedAt: now.addingTimeInterval(-60), maximumObservationAge: 600)
        let validity = QuotaWindowValidity(window: window, source: "usage-api", now: now)
        XCTAssertTrue(validity.isCurrent)
        XCTAssertEqual(validity.validUntil, now.addingTimeInterval(86400))
        XCTAssertEqual(validity.source, "usage-api")
        let failed = QuotaWindowValidity(window: window, source: "usage-api", currentReadSucceeded: false, now: now)
        XCTAssertTrue(failed.isCurrent)
        XCTAssertEqual(failed.reason, .current)
    }

    @MainActor
    func testStateAndNetworkExportCarryValidityWithoutClientRecomputation() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? ".build/test-scratch", isDirectory: true).appendingPathComponent("quota-export-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("state.json")
        let now = Date()
        let limits = RateLimits(fiveHour: nil, sevenDay: .init(usedPercentage: 10, resetsAt: now.addingTimeInterval(86400), windowType: .sevenDay, observedAt: now.addingTimeInterval(-60), maximumObservationAge: 600))
        let exporter = ExternalStateExporter(outputURL: output)
        exporter.export(claudeSessions: [], codexSessions: [], claudeRateLimits: limits, codexRateLimits: limits,
            claudeWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0), codexWeekly: .init(tokens: 0, costUSD: 0, activeSeconds: 0))
        let bytes = try Data(contentsOf: output)
        for data in [bytes, try NetworkStateProjection.encode(bytes)] {
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let providers = try XCTUnwrap(json["rateLimits"] as? [String: [String: Any]])
            let weekly = try XCTUnwrap(providers["claude"]?["weekly"] as? [String: Any])
            XCTAssertNotNil(weekly["validUntil"])
            XCTAssertEqual(weekly["reasonCode"] as? String, "current")
            XCTAssertNotNil(weekly["source"])
            XCTAssertEqual(weekly["usagePercent"] as? Int, 10)
        }
    }

    func testOneLocalAndStalePeerSameAccountMeansOneBar() {
        let values = QuotaAccountProjection.select([candidate(peer: false, age: 5), candidate(peer: true, age: 172800, reset: 43200)], now: now)
        XCTAssertEqual(values.count, 1)
        XCTAssertEqual(values.first?.percentage, 10)
        XCTAssertEqual(values.first?.label, "Codex")
        XCTAssertEqual(values.first?.reason, .current)
    }
    func testLocalFailureWithFreshPeerMeansOnePeerReading() {
        let values = QuotaAccountProjection.select([candidate(peer: false, age: 1000, current: false), candidate(peer: true, age: 5)], now: now)
        XCTAssertEqual(values.count, 1)
        XCTAssertEqual(values.first?.percentage, 21)
        XCTAssertEqual(values.first?.source, "peer")
        XCTAssertEqual(values.first?.reason, .current)
    }
    func testActuallyDifferentPeerAccountMeansTwoBars() {
        let other = AccountFingerprintRules.fingerprint(forStableIdentity: "synthetic-account-b")!
        let values = QuotaAccountProjection.select([candidate(peer: false, age: 5), candidate(peer: true, age: 10, identity: NetworkStateProjection.accountPseudonym(other))], now: now)
        XCTAssertEqual(values.count, 2)
    }
    func testFailureKeepsLastKnownValueWithValidityAndReason() throws {
        let value = try XCTUnwrap(QuotaAccountProjection.select([candidate(peer: false, age: 1000, current: false)], now: now).first)
        XCTAssertEqual(value.percentage, 10)
        XCTAssertEqual(value.reason, .current)
        XCTAssertTrue(value.isCurrent)
        XCTAssertEqual(value.observedAt, now.addingTimeInterval(-1000))
        XCTAssertEqual(value.validUntil, now.addingTimeInterval(86400))
        let data = try JSONEncoder().encode(value)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains("validUntil"))
        XCTAssertTrue(json.contains("current"))
        XCTAssertFalse(json.contains("synthetic-account"))
    }
    func testNewerObservationFromOlderStillOpenWindowCannotSupersedeCurrentWindow() throws {
        let values = QuotaAccountProjection.select([
            candidate(peer: false, age: 10, reset: 604800),
            candidate(peer: true, age: 1, reset: 43200)
        ], now: now)
        XCTAssertEqual(values.count, 1)
        XCTAssertEqual(values.first?.percentage, 10)
        XCTAssertEqual(values.first?.source, "account-api")
        XCTAssertEqual(values.first?.resetsAt, now.addingTimeInterval(604800))
    }

    func testExpiredOrSupersededWindowsNeverBecomeCurrent() throws {
        let expired = try XCTUnwrap(QuotaAccountProjection.select([candidate(peer: true, age: 1, reset: -1)], now: now).first)
        XCTAssertTrue(expired.isCurrent)
        XCTAssertEqual(expired.reason, .current)
        XCTAssertEqual(expired.percentage, 0)
        let values = QuotaAccountProjection.select([candidate(peer: false, age: 10, reset: 604800), candidate(peer: true, age: 5, reset: -86400)], now: now)
        XCTAssertEqual(values.count, 1)
        XCTAssertEqual(values.first?.percentage, 10)
    }
}
