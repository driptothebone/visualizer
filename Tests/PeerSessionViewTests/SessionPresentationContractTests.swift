import Foundation
import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

final class SessionPresentationContractTests: XCTestCase {
    func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testExporterHasNoDeadRootPipelineAndDepartureHonorsEmptyPolicy() throws {
        let text = try source("visualizer/visualizer/ClaudeVisualizer/Services/ExternalStateExporter.swift")
        XCTAssertFalse(text.contains("diedAt"))
        XCTAssertFalse(text.contains("parentDied"))
        let rules = try source("Sources/ClaudeVisualizerCore/ExternalStateRules.swift")
        XCTAssertFalse(rules.contains("dead: [Element]"))
        XCTAssertFalse(rules.contains("shouldRetainRemovedRoot"))
        var store = RecentSessionEventStore()
        store.appendDepartureEvent(for: .init(id: "empty", displayName: "Empty", isActive: false, permitsAvailabilityEvent: false))
        XCTAssertTrue(store.events.isEmpty)
    }

    func testRecentEventsRetainTwentyAndPreferLiveConversations() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func snapshot(_ id: String, age: Double) -> RecentSessionEventStore.SessionSnapshot {
            .init(id: id, displayName: id, isActive: false, availableSince: now.addingTimeInterval(-age))
        }
        var store = RecentSessionEventStore()
        let live = (1...20).map { snapshot("live-\($0)", age: Double($0) * 86400) }
        store.reconcile(previous: [:], current: live, now: now)
        XCTAssertEqual(store.events.count, 20)
        store.appendDepartureEvent(for: snapshot("gone", age: 0), timestamp: now)
        XCTAssertEqual(store.events.count, 20)
        XCTAssertFalse(store.events.contains { $0.sessionId == "gone" }, "gone events are evicted before live, even newer ones")
        store.reconcile(previous: [:], current: [], now: now.addingTimeInterval(1))
        XCTAssertEqual(store.events.count, 20, "a two-day-old finish gets a full hour from disappearance")
        store.reconcile(previous: [:], current: [], now: now.addingTimeInterval(3601))
        XCTAssertEqual(store.events.count, 20, "one hour is inclusive")
        store.reconcile(previous: [:], current: [], now: now.addingTimeInterval(3602))
        XCTAssertTrue(store.events.isEmpty)
    }

    func testRecentEventDatesAndHiddenFinishReappears() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 29, hour: 18))!
        let locale = Locale(identifier: "en_GB")
        for (day, expected) in [(29, "15:42"), (28, "Yesterday 15:42"), (27, "27 Oct 15:42")] {
            let date = calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: 15, minute: 42))!
            XCTAssertEqual(RecentEventTimestampFormatter.string(date, now: now, calendar: calendar, locale: locale), expected)
        }
        var store = RecentSessionEventStore()
        let snapshots = (0...6).map { index in
            RecentSessionEventStore.SessionSnapshot(id: "row-\(index)", displayName: "row-\(index)", isActive: false,
                availableSince: now.addingTimeInterval(Double(index-7)*86400))
        }
        store.reconcile(previous: [:], current: snapshots, now: now)
        XCTAssertEqual(store.events.count, 7)
        XCTAssertFalse(store.events.reversed().prefix(6).contains { $0.sessionId == "row-0" })
        store.reconcile(previous: [:], current: [snapshots[0]], now: now.addingTimeInterval(1))
        store.reconcile(previous: [:], current: [snapshots[0]], now: now.addingTimeInterval(3602))
        XCTAssertEqual(store.events.map(\.sessionId), ["row-0"])
    }

    func testNewLiveAccomplishmentEvictsOldestOnlyWhenAllTwentyAreLive() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var store = RecentSessionEventStore()
        let live = (1...20).map { index in
            RecentSessionEventStore.SessionSnapshot(id: "live-\(index)", displayName: "live-\(index)", isActive: false,
                availableSince: now.addingTimeInterval(Double(index-21)))
        }
        store.reconcile(previous: [:], current: live, now: now)
        store.appendAccomplishedEvent(for: .init(id: "new-live", displayName: "new-live", isActive: true), message: "accomplished", timestamp: now)
        XCTAssertEqual(store.events.count, 20)
        XCTAssertTrue(store.events.contains { $0.sessionId == "new-live" })
        XCTAssertFalse(store.events.contains { $0.sessionId == "live-1" })
    }

    func testCompactAndWideUseSameEventDateFormatter() throws {
        for path in ["DashboardOverviewView.swift", "DetailWindowView.swift"] {
            let text = try source("visualizer/visualizer/ClaudeVisualizer/Views/" + path)
            XCTAssertTrue(text.contains("RecentEventTimestampFormatter.string"))
        }
    }

    func testProfileGroupsHaveExplicitNativeBoundaries() throws {
        let text = try source("visualizer/visualizer/ClaudeVisualizer/Views/DetailWindowView.swift")
        XCTAssertTrue(text.contains("ForEach(localPlan.sections)"))
        XCTAssertTrue(text.contains("ForEach(remotePlan.sections)"))
    }

    func testInternalLineageWordsAreNotVisibleRowsOrHeadings() throws {
        for path in ["DetailSessionRowView.swift", "PeerSessionsView.swift", "HermesProfileHeading.swift"] {
            let text = try source("visualizer/visualizer/ClaudeVisualizer/Views/" + path)
            XCTAssertFalse(text.contains("Text(String(localized: \"Ancestry unavailable\""))
            XCTAssertFalse(text.contains("Text(VisualizerLocalization.format(heading.unresolvedCount"))
        }
    }

    func testAgentHistoryHasExplicitShowAllDisclosure() throws {
        let text = try source("visualizer/visualizer/ClaudeVisualizer/Views/DetailSessionRowView.swift")
        XCTAssertTrue(text.contains("Show all (%@)"))
        XCTAssertTrue(text.contains("showAllAgents"))
    }

    func testHermesSessionsDoNotIncludeWeeklyUsageDisclosure() throws {
        let text = try source("visualizer/visualizer/ClaudeVisualizer/Views/DetailWindowView.swift")
        XCTAssertFalse(text.contains("hermesWeeklyContent"))
        XCTAssertFalse(text.contains("showHermesWeeklyStats"))
    }

    func testCompactUsesAvailableLikeWide() throws {
        let local = try source("visualizer/visualizer/ClaudeVisualizer/Views/CompactSessionRowView.swift")
        let peer = try source("visualizer/visualizer/ClaudeVisualizer/Views/PeerSessionsView.swift")
        XCTAssertFalse(local.contains("Text(\"idle\")"))
        XCTAssertFalse(peer.contains("VisualizerLocalization.text(\"idle\")"))
        let wide = try source("visualizer/visualizer/ClaudeVisualizer/Views/DetailSessionRowView.swift")
        XCTAssertFalse(wide.contains("return \"Idle\""), "missing context telemetry never renames Available")
    }
}
