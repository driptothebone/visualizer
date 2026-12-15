import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

/// #122: `visualizer limits` and the limits in `visualizer status` on a Linux
/// collector come from the last pass's Codex reading, judged when the command
/// runs. Synthetic windows only.
final class CollectorLimitsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let privateFingerprint = "private-account-fixture"

    private static func window(_ percent: Int, resetsIn: TimeInterval, observedAgo: TimeInterval,
                               now: Date) -> CollectorRateWindow {
        CollectorRateWindow(usagePercent: percent, reportedPercent: percent, resetsAt: now.addingTimeInterval(resetsIn),
                            observedAt: now.addingTimeInterval(-observedAgo), isStale: false,
                            source: CodexCollector.rolloutSource)
    }

    private static func limits(fiveHour: CollectorRateWindow?, weekly: CollectorRateWindow?) -> CollectorRateLimits {
        CollectorRateLimits(fiveHour: fiveHour, weekly: weekly, weeklySource: CodexCollector.rolloutSource,
                            weeklyFetchedAt: weekly?.observedAt, weeklyAccountFingerprint: privateFingerprint)
    }

    private func state(_ limits: CollectorRateLimits?, unread: [String] = []) -> CollectorState {
        CollectorState(machineName: "linux-fixture", generatedAt: now, sessions: [],
                       rateLimits: limits.map { ["codex": $0] } ?? [:], unreadProviders: unread)
    }

    private func answer(_ state: CollectorState?, providers: [String] = ["claude", "codex"],
                        writeFailed: Bool = false, at time: Date? = nil) -> CollectorLimits.Answer? {
        CollectorLimits.answer(state: state, providers: providers, writeFailed: writeFailed, now: time ?? now)
    }

    // MARK: - The rule

    func testBothWindowsCurrentKeepAGenuineZero() throws {
        let both = Self.limits(fiveHour: Self.window(42, resetsIn: 2 * 3600, observedAgo: 60, now: now),
                               weekly: Self.window(0, resetsIn: 3 * 86_400, observedAgo: 60, now: now))
        let result = try XCTUnwrap(answer(state(both)))
        XCTAssertFalse(result.partial)
        XCTAssertEqual(result.rows.map(\.window), ["five_hour", "weekly"])
        XCTAssertEqual(result.rows.map(\.provider), ["codex", "codex"])
        XCTAssertEqual(result.rows.map(\.freshness), ["fresh", "fresh"])
        XCTAssertEqual(result.rows.map(\.usedPercent), [42, 0], "a genuine 0% stays 0%, never unavailable")
        XCTAssertEqual(result.rows.map(\.observedAt), [now.addingTimeInterval(-60), now.addingTimeInterval(-60)])
        XCTAssertEqual(result.rows.first?.resetsAt, now.addingTimeInterval(2 * 3600))
    }

    func testAMissingWindowIsNotListed() throws {
        let weeklyOnly = Self.limits(fiveHour: nil, weekly: Self.window(17, resetsIn: 86_400, observedAgo: 60, now: now))
        let result = try XCTUnwrap(answer(state(weeklyOnly)))
        XCTAssertEqual(result.rows.map(\.window), ["weekly"], "no five-hour row, and never a 0% for it")
        XCTAssertEqual(result.rows.first?.usedPercent, 17)
        XCTAssertFalse(result.partial)

        let fiveHourOnly = Self.limits(fiveHour: Self.window(8, resetsIn: 3600, observedAgo: 60, now: now), weekly: nil)
        XCTAssertEqual(answer(state(fiveHourOnly))?.rows.map(\.window), ["five_hour"])
    }

    func testNoReadingIsEmptyNotZero() throws {
        let result = try XCTUnwrap(answer(state(nil)))
        XCTAssertEqual(result.rows, [])
        XCTAssertFalse(result.partial)
        // A build without the Codex reader has nothing to report.
        XCTAssertEqual(answer(state(nil), providers: ["claude"]), .init(rows: [], partial: false))
        // No pass yet: no answer at all, not an empty one.
        XCTAssertNil(answer(nil))
        XCTAssertEqual(answer(nil, providers: ["claude"]), .init(rows: [], partial: false))
    }

    func testFreshnessIsDecidedWhenTheCommandRuns() throws {
        let both = Self.limits(fiveHour: Self.window(42, resetsIn: 2 * 3600, observedAgo: 60, now: now),
                               weekly: Self.window(30, resetsIn: 3 * 86_400, observedAgo: 60, now: now))
        // Eleven minutes later the five-hour reading is past its maximum age;
        // the weekly one stays current until its reset, as on the Mac.
        let later = try XCTUnwrap(answer(state(both), at: now.addingTimeInterval(11 * 60)))
        XCTAssertEqual(later.rows.map(\.freshness), ["stale", "fresh"])
        XCTAssertEqual(later.rows.map(\.usedPercent), [nil, 30], "a stale window shows no percentage, never 0%")
        XCTAssertEqual(later.rows.first?.observedAt, now.addingTimeInterval(-60), "the original observation time stays")
        XCTAssertFalse(later.partial)
    }

    func testAWeeklyWindowPastItsResetReadsZeroAsOnTheMac() throws {
        let both = Self.limits(fiveHour: Self.window(64, resetsIn: 60, observedAgo: 60, now: now),
                               weekly: Self.window(91, resetsIn: 120, observedAgo: 60, now: now))
        let afterReset = try XCTUnwrap(answer(state(both), at: now.addingTimeInterval(5 * 60)))
        XCTAssertEqual(afterReset.rows.map(\.window), ["five_hour", "weekly"])
        XCTAssertEqual(afterReset.rows.map(\.freshness), ["stale", "fresh"])
        XCTAssertEqual(afterReset.rows.map(\.usedPercent), [nil, 0],
                       "the weekly window is at zero after its reset; the 5-hour one shows no old percentage")
        XCTAssertEqual(afterReset.rows.map(\.resetsAt), [now.addingTimeInterval(60), now.addingTimeInterval(120)],
                       "the reset that passed is still shown, as on the Mac")
        XCTAssertEqual(afterReset.rows.last?.observedAt, now.addingTimeInterval(-60))
        XCTAssertFalse(afterReset.partial)
    }

    /// The Mac builds its `limits` rows from the displayed windows
    /// (`ExternalStateExporter.displayedCapacity`, mirrored here) and the
    /// command maps them with `AppControlLiveRows.limits`. The collector's
    /// rows match them field for field before and after each reset.
    func testRowsMatchTheMacRowsAcrossResets() throws {
        // The 5-hour window resets before its reading is ten minutes old, so
        // each rule shows on its own: the reset first, then the age.
        let fiveHour = Self.window(64, resetsIn: 300, observedAgo: 0, now: now)
        let weekly = Self.window(91, resetsIn: 900, observedAgo: 0, now: now)
        let iso = ISO8601DateFormatter()
        func macRow(_ window: CollectorRateWindow, name: String, type: RateLimits.RateWindow.WindowType,
                    at time: Date) -> ReadOnlyCapacityState {
            // As the Codex reader builds the window (`CodexTokenCountReducer`).
            let core = RateLimits.RateWindow(
                usedPercentage: window.reportedPercent, resetsAt: window.resetsAt, windowType: type,
                canBeStaleImmediatelyAfterReset: type == .fiveHour && window.reportedPercent <= 1,
                observedAt: window.observedAt, maximumObservationAge: DomainTiming.Codex.rolloutQuotaMaximumAge)
            let stale = core.isStale(now: time)
            return ReadOnlyCapacityState(
                provider: "codex", window: name, freshness: stale ? "stale" : "fresh",
                observedAtMs: core.observedAt.map { Int64($0.timeIntervalSince1970 * 1000) }, expired: stale,
                usedPercent: RateLimitDisplayValue(window: core, now: time).percentage,
                resetsAt: iso.string(from: core.resetsAt))
        }
        for minutes: Double in [1, 4, 6, 9, 10.5, 14, 16, 60 * 24 * 3] {
            let time = now.addingTimeInterval(minutes * 60)
            let export = try JSONSerialization.data(withJSONObject: ["generatedAt": iso.string(from: time)])
            let snapshot = try XCTUnwrap(ReadOnlyLiveSnapshot(export: export, displayedRateLimits: [
                macRow(fiveHour, name: "five_hour", type: .fiveHour, at: time),
                macRow(weekly, name: "weekly", type: .sevenDay, at: time),
            ]))
            let linux = try XCTUnwrap(answer(state(Self.limits(fiveHour: fiveHour, weekly: weekly)), at: time))
            XCTAssertEqual(linux.rows, AppControlLiveRows.limits(snapshot), "at +\(minutes) minutes")
        }
    }

    func testAReadingDatedInTheFutureIsStale() throws {
        let skewed = Self.limits(fiveHour: Self.window(12, resetsIn: 3600, observedAgo: -120, now: now),
                                 weekly: Self.window(12, resetsIn: 86_400, observedAgo: -120, now: now))
        let result = try XCTUnwrap(answer(state(skewed)))
        XCTAssertEqual(result.rows.map(\.freshness), ["stale", "stale"])
        XCTAssertEqual(result.rows.map(\.usedPercent), [nil, nil])
    }

    func testARetainedSnapshotIsStaleAndPartial() throws {
        let both = Self.limits(fiveHour: Self.window(42, resetsIn: 2 * 3600, observedAgo: 60, now: now),
                               weekly: Self.window(30, resetsIn: 3 * 86_400, observedAgo: 60, now: now))
        let result = try XCTUnwrap(answer(state(both), writeFailed: true))
        XCTAssertTrue(result.partial)
        XCTAssertEqual(result.rows.map(\.freshness), ["stale", "stale"])
        XCTAssertEqual(result.rows.map(\.usedPercent), [nil, nil])
        XCTAssertEqual(answer(state(nil), writeFailed: true), .init(rows: [], partial: true))
    }

    func testARetainedWeeklyWindowPastItsResetStillReadsZero() throws {
        let both = Self.limits(fiveHour: Self.window(64, resetsIn: 60, observedAgo: 60, now: now),
                               weekly: Self.window(91, resetsIn: 120, observedAgo: 60, now: now))
        let result = try XCTUnwrap(answer(state(both), writeFailed: true, at: now.addingTimeInterval(5 * 60)))
        XCTAssertTrue(result.partial)
        XCTAssertEqual(result.rows.map(\.freshness), ["stale", "fresh"])
        XCTAssertEqual(result.rows.map(\.usedPercent), [nil, 0],
                       "a reset weekly window is at zero even when the newer state could not be saved, as on the Mac")
    }

    func testAnUnreadCodexIsUnavailableAndPartial() throws {
        let result = try XCTUnwrap(answer(state(nil, unread: ["codex"])))
        XCTAssertTrue(result.partial)
        XCTAssertEqual(result.rows, [LimitRow(provider: "codex", window: "account", usedPercent: nil, resetsAt: nil,
                                              freshness: "unavailable", observedAt: nil)])
        // Another tool's failure does not touch the Codex reading.
        let weekly = Self.limits(fiveHour: nil, weekly: Self.window(5, resetsIn: 86_400, observedAgo: 60, now: now))
        let other = try XCTUnwrap(answer(state(weekly, unread: ["claude"])))
        XCTAssertFalse(other.partial)
        XCTAssertEqual(other.rows.map(\.freshness), ["fresh"])
    }

    // MARK: - Over the control socket

    func testLimitsAndStatusOverTheSocket() throws {
        let start = Date()
        let both = Self.limits(fiveHour: Self.window(42, resetsIn: 2 * 3600, observedAgo: 1, now: start),
                               weekly: Self.window(0, resetsIn: 3 * 86_400, observedAgo: 1, now: start))
        let harness = try DaemonHarness(collectors: [
            FakeCollector(provider: "codex", sessions: [DaemonHarness.session], rateLimits: both)
        ])
        defer { harness.close() }

        let limits = harness.cli(["limits"])
        XCTAssertEqual(limits.exit, .ok)
        let result = try XCTUnwrap(LimitsResult(json: limits.result))
        XCTAssertEqual(result.limits.map(\.window), ["five_hour", "weekly"])
        XCTAssertEqual(result.limits.map(\.usedPercent), [42, 0])
        XCTAssertEqual(result.limits.map(\.freshness), ["fresh", "fresh"])
        XCTAssertTrue((limits.result["limits"] as? [[String: Any]])?.last?["usedPercent"] is NSNumber,
                      "the JSON carries 0, not null")

        let text = try XCTUnwrap(VisualizerCLIRender.human(commandID: "limits", result: limits.result,
                                                           style: .init(now: Date(), timeZone: TimeZone(identifier: "UTC")!)))
        XCTAssertTrue(text.contains("Codex") && text.contains("5-hour") && text.contains("42%") && text.contains("0%"), text)

        // Status carries the same rows; it stays partial for its usage.
        let status = harness.cli(["status"])
        XCTAssertEqual(status.exit, .partial)
        let overview = try XCTUnwrap(StatusResult(json: status.result))
        XCTAssertEqual(overview.limits, result.limits)
        XCTAssertNotNil(overview.usage.unavailableReason)
        XCTAssertEqual(overview.balances, [])

        // Privacy: no account fingerprint, source label or session detail.
        for answer in [limits, status] {
            let dump = String(describing: answer.object)
            for secret in [Self.privateFingerprint, CodexCollector.rolloutSource, DaemonHarness.session.id] {
                XCTAssertFalse(dump.contains(secret), "\(secret) stays out of the answer")
            }
        }
        // The command takes no options; an unknown one is refused, not ignored.
        XCTAssertEqual(harness.cli(["limits", "--provider", "codex"]).exit, .usage)
    }

    func testAWeeklyWindowPastItsResetOverTheSocket() throws {
        let start = Date()
        let reset = Self.limits(fiveHour: Self.window(42, resetsIn: -60, observedAgo: 1, now: start),
                                weekly: Self.window(77, resetsIn: -60, observedAgo: 1, now: start))
        let harness = try DaemonHarness(collectors: [
            FakeCollector(provider: "codex", sessions: [DaemonHarness.session], rateLimits: reset)
        ])
        defer { harness.close() }

        let limits = harness.cli(["limits"])
        XCTAssertEqual(limits.exit, .ok)
        let result = try XCTUnwrap(LimitsResult(json: limits.result))
        XCTAssertEqual(result.limits.map(\.window), ["five_hour", "weekly"])
        XCTAssertEqual(result.limits.map(\.freshness), ["stale", "fresh"])
        XCTAssertEqual(result.limits.map(\.usedPercent), [nil, 0])
        let weekly = try XCTUnwrap((limits.result["limits"] as? [[String: Any]])?.last)
        XCTAssertTrue(weekly["usedPercent"] is NSNumber, "the JSON carries 0, not null")
        XCTAssertEqual((weekly["usedPercent"] as? NSNumber)?.doubleValue, 0)
        XCTAssertNotNil(weekly["resetsAt"] as? String, "the reset that passed is still shown")

        let style = VisualizerCLIRender.Style(now: Date(), timeZone: TimeZone(identifier: "UTC")!)
        let text = try XCTUnwrap(VisualizerCLIRender.human(commandID: "limits", result: limits.result, style: style))
        let weeklyLine = try XCTUnwrap(text.split(separator: "\n").first { $0.contains("weekly") },
                                       text)
        XCTAssertTrue(weeklyLine.contains("0%") && weeklyLine.contains("fresh"), text)
        XCTAssertFalse(text.contains("77%") || text.contains("42%"), "no old percentage after a reset")

        let status = harness.cli(["status"])
        XCTAssertEqual(StatusResult(json: status.result)?.limits, result.limits)
        let statusText = try XCTUnwrap(VisualizerCLIRender.human(commandID: "status", result: status.result, style: style))
        XCTAssertTrue(statusText.contains("5-hour unavailable (stale)"), statusText)
        XCTAssertTrue(statusText.contains("0%") && !statusText.contains("77%"), statusText)
    }

    func testUnreadCodexAndNoPassOverTheSocket() throws {
        let unread = try DaemonHarness(collectors: [FakeCollector(provider: "codex", fails: true)])
        defer { unread.close() }
        let limits = unread.cli(["limits"])
        XCTAssertEqual(limits.exit, .partial)
        XCTAssertEqual(LimitsResult(json: limits.result)?.limits.map(\.freshness), ["unavailable"])
        let status = unread.cli(["status"])
        XCTAssertEqual(status.exit, .partial)
        XCTAssertEqual(StatusResult(json: status.result)?.limits.map(\.window), ["account"])

        // No Codex reader in this build: nothing to report, not a failure.
        let none = try DaemonHarness(collectors: [])
        defer { none.close() }
        let empty = none.cli(["limits"])
        XCTAssertEqual(empty.exit, .ok)
        XCTAssertEqual(LimitsResult(json: empty.result)?.limits, [])
        XCTAssertEqual(StatusResult(json: none.cli(["status"]).result)?.limits, [])
    }
}
