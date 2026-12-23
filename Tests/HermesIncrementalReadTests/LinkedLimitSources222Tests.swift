import ClaudeVisualizerCore
import Foundation
import XCTest

final class LinkedLimitSources222Tests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func window(_ value: Int, _ age: TimeInterval) -> PeerRateWindow {
        .init(reportedPercent: value, resetsAt: now.addingTimeInterval(1800),
              observedAt: now.addingTimeInterval(-age), isStale: false)
    }

    func testEachWindowKeepsTheReaderThatSuppliedItWithoutAnAccountBadge() {
        let a = PeerRateLimits(fiveHour: window(11, 5), weekly: window(72, 60), weeklyAccountFingerprint: "one")
        let b = PeerRateLimits(fiveHour: window(10, 30), weekly: window(75, 1))
        let c = PeerRateLimits(fableWeekly: window(41, 15), weeklyAccountFingerprint: "one")
        for links in [[("Desk", a), ("Laptop", b), ("Server", c)], [("Server", c), ("Laptop", b), ("Desk", a)]] {
            let group = PeerRules.quotaGroups(local: nil, fingerprint: "one", linked: links, now: now)
            XCTAssertNil(group.peerOnly)
            XCTAssertNil(group.peerLabel)
            XCTAssertTrue(group.others.isEmpty)
            XCTAssertEqual(group.limits?.fiveHour?.usedPercentage, 11)
            XCTAssertEqual(group.limits?.sevenDay?.usedPercentage, 75)
            XCTAssertEqual(group.limits?.fableWeekly?.usedPercentage, 41)
            XCTAssertEqual(group.primary?.fiveHourReader, "Desk")
            XCTAssertEqual(group.primary?.weeklyReader, "Laptop")
            XCTAssertEqual(group.primary?.fableReader, "Server")
        }
    }

    func testIdenticalWindowsOnTwoAccountsCannotMisattributeAnObservation() {
        let a = PeerRateLimits(weekly: window(75, 10), weeklyAccountFingerprint: "one")
        let b = PeerRateLimits(weekly: window(75, 10), weeklyAccountFingerprint: "two")
        let anonymous = PeerRateLimits(weekly: window(85, 1))
        let readings = [("Other", b), ("Same", a), ("Unknown", anonymous)]
        let group = PeerRules.quotaGroups(local: nil, fingerprint: "one", linked: readings, now: now)
        XCTAssertEqual(group.primary?.weeklyReader, "Same")
        XCTAssertEqual(group.limits?.sevenDay?.usedPercentage, 75)
        XCTAssertEqual(group.otherReadings.count, 1)
        XCTAssertEqual(group.otherReadings.first?.reading.weeklyReader, "Other")
        XCTAssertNil(group.peerLabel)
    }

    func testLocalTiesStayLocalAndStaleShortReadingsDoNotClaimTheLimit() {
        let a = PeerRateLimits(fiveHour: window(11, 10), weekly: window(81, 40), weeklyAccountFingerprint: "one")
        let b = PeerRateLimits(fiveHour: window(99, 3600), weekly: window(83, 5), weeklyAccountFingerprint: "one")
        let local = PeerRules.rateLimits(from: a, now: now)
        let group = PeerRules.quotaGroups(local: local, fingerprint: "one", linked: [("Desk", a), ("Server", b)], now: now)
        XCTAssertNil(group.primary?.fiveHourReader)
        XCTAssertEqual(group.limits?.fiveHour?.usedPercentage, 11)
        XCTAssertEqual(group.primary?.weeklyReader, "Server")
        XCTAssertNil(group.peerOnly)
        let remote = PeerRules.quotaGroups(local: nil, fingerprint: nil, linked: [("Desk", a), ("Server", b)], now: now)
        XCTAssertEqual(remote.peerOnly, remote.limits)
        XCTAssertEqual(remote.primary?.fiveHourReader, "Desk")
        XCTAssertEqual(remote.primary?.weeklyReader, "Server")
    }
}
