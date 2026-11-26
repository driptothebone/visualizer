import AppKit
import Observation
import SwiftUI
import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

/// #127, PR #128 review 3: the dashboard's scoped clocks, mounted. Each test
/// hosts the production clock views (`CompactRosterClock`, `PeerRowClock`)
/// offscreen with a parent that is never re-evaluated and no scanner, so the
/// clock is the only thing that can invalidate them, then counts real
/// content evaluations over real time.
@MainActor
final class IdleDisplayClockMountTests: XCTestCase {
    private final class Probe: @unchecked Sendable {
        var evaluations = 0
        var orders: [[String]] = []
        func hit() { evaluations += 1 }
        func record(_ order: [String]) { evaluations += 1; orders.append(order) }
    }

    private func mount<V: View>(_ view: V, width: CGFloat = 560) -> NSWindow {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let host = NSHostingView(rootView: view.frame(width: width))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 900),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return window
    }

    /// Real time passes; the main run loop runs SwiftUI updates and the
    /// clocks' main-actor tasks.
    private func spin(_ window: NSWindow, seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: min(end, Date().addingTimeInterval(0.02)))
        }
    }

    private func session(_ name: String, working: Bool, now: Date) -> ClaudeSession {
        let started = now.addingTimeInterval(-600)
        return ClaudeSession(
            id: name, pid: 4242, cwd: "/fixture/\(name)", startedAt: started,
            usage: nil, activeTime: 0, currentTaskStart: working ? now.addingTimeInterval(-60) : nil,
            currentTaskIsActive: working, hasPendingToolCall: false,
            totalTokensConsumed: 1200, estimatedCostUSD: 0.01,
            weeklyTokensConsumed: 300, weeklyActiveTime: 0, weeklyCostUSD: 0.002,
            totalCacheCreation: 0, totalCacheRead: 0, totalInputTokens: 900, cacheVelocity: 0,
            hookBlockCount: 0, hookBlocks: [], isAlive: true, turns: [], subagents: [],
            toolCounts: [:], compactionCount: 0, contextVelocity: 0,
            longestTaskDuration: nil, jsonlLastModifiedAt: nil, jsonlFileAge: 0)
    }

    // MARK: Finding 1 — hook expiry re-sorts the compact roster

    /// The review's case: two unchanged live sessions, one available whose
    /// only risk is a hook about to expire, one working. Nothing re-evaluates
    /// the parent and no scan runs; the roster must still drop the hook row
    /// below the working row at the expiry, exactly once.
    func testMountedCompactRosterReordersWhenItsHookExpires() {
        let now = Date()
        var hooked = session("hook", working: false, now: now)
        hooked.hookBlockCount = 1
        // Three seconds of headroom: mounting the first window in a test
        // process can be slow, and the first order must be drawn before it.
        let expiry = now.addingTimeInterval(3)
        hooked.hookBlocks = [HookBlockEntry(timestamp: expiry.addingTimeInterval(-HookBlockEntry.recentThreshold),
                                            cwd: "/fixture/hook", description: "blocked")]
        let working = session("working", working: true, now: now)
        let rows = [hooked, working]
        var gate = ScanPublicationGate(ignoring: SessionScanner.scanVolatileFields)
        XCTAssertTrue(gate.admit(rows))
        XCTAssertFalse(gate.admit(rows), "an unchanged scan republishes nothing, so it cannot re-sort the roster")

        let probe = Probe()
        let window = mount(CompactRosterClock(sessions: rows) { ordered in
            let _ = probe.record(ordered.map(\.id))
            VStack(spacing: 0) {
                ForEach(ordered) { CompactSessionRowView(session: $0, concurrentSessions: rows) }
            }
        })
        defer { window.contentView = nil; window.close() }

        spin(window, seconds: 0.3)
        XCTAssertLessThan(Date(), expiry, "the roster was drawn before the hook expired")
        XCTAssertEqual(probe.orders.first, ["hook", "working"], "a recent hook puts its row first")
        XCTAssertEqual(probe.orders.last, ["hook", "working"])
        let beforeExpiry = probe.evaluations

        spin(window, seconds: expiry.timeIntervalSinceNow + 1)
        XCTAssertEqual(probe.orders.last, ["working", "hook"], "the roster re-sorts at the hook's expiry")
        XCTAssertEqual(CompactRosterOrder.order(rows.map(\.compactRosterEntry), at: Date()).map { rows[$0].id },
                       probe.orders.last, "the shown order is the fresh production order")
        let atExpiry = probe.evaluations
        XCTAssertGreaterThan(atExpiry, beforeExpiry, "the expiry deadline evaluated the roster")
        XCTAssertLessThanOrEqual(atExpiry - beforeExpiry, 2, "a one-shot deadline, not a periodic clock")

        spin(window, seconds: 1.5)
        XCTAssertEqual(probe.evaluations, atExpiry, "after its deadline the roster clock is idle")
    }

    func testRosterEntryUsesTheNewestHookAndIgnoresEndedSessions() {
        let now = Date(timeIntervalSince1970: 1_794_560_000)
        var hooked = session("hook", working: false, now: now)
        hooked.hookBlocks = [
            HookBlockEntry(timestamp: now.addingTimeInterval(-10), cwd: "/fixture/hook", description: "newest"),
            HookBlockEntry(timestamp: now.addingTimeInterval(-200), cwd: "/fixture/hook", description: "older"),
        ]
        XCTAssertEqual(hooked.compactRosterEntry.hookExpiry, now.addingTimeInterval(HookBlockEntry.recentThreshold - 10))
        XCTAssertTrue(CompactRosterOrder.isRisk(hooked.compactRosterEntry, at: now))
        var ended = hooked
        ended.isAlive = false
        XCTAssertFalse(CompactRosterOrder.isRisk(ended.compactRosterEntry, at: now))
        XCTAssertEqual(CompactRosterOrder.deadlines([ended.compactRosterEntry]), [])
    }

    // MARK: Finding 2 — idle peer rows keep no periodic clock

    private func peer(_ id: String, status: String?, state: String? = nil, at base: Date,
                      startedAgo: TimeInterval? = 3_600, runningFor: TimeInterval? = nil) -> PeerSession {
        PeerSession(id: id, provider: "claude", displayName: id, status: status, operationalState: state,
                    contextFraction: 0.2,
                    timestamps: PeerTimestamps(startedAt: startedAgo.map { base.addingTimeInterval(-$0) },
                                               lastActiveAt: base.addingTimeInterval(-60),
                                               currentTaskStartedAt: runningFor.map { base.addingTimeInterval(-$0) }))
    }

    private func compactPeerRows(_ sessions: [PeerSession], probe: Probe) -> some View {
        VStack(spacing: 0) {
            ForEach(sessions) { session in
                PeerRowClock(showsElapsedTime: PeerRowClockRules.compactRowShowsElapsedTime(session, profileExpanded: nil)) { now in
                    let _ = probe.hit()
                    CompactPeerSessionRowView(session: session, now: now, peerLabel: "Fixture")
                }
            }
        }
    }

    /// The review's case: compact mode with 16 unchanged Available peer rows
    /// re-evaluated every row every second (32 evaluations in 2.2 s). Now
    /// they are evaluated when mounted and then never; working rows beside
    /// them keep their one-second timers, and every clock stops when the rows
    /// leave the window.
    func testMountedIdlePeerRowsStayIdleWhileRunningRowsTickUntilRemoved() {
        let now = Date()
        let available = (0..<16).map { peer("available-\($0)", status: "idle", state: "free", at: now) }
        let running = (0..<2).map { peer("running-\($0)", status: "working", state: "working", at: now, runningFor: 30) }
        let idleProbe = Probe()
        let runningProbe = Probe()
        let window = mount(VStack(spacing: 0) {
            self.compactPeerRows(available, probe: idleProbe)
            self.compactPeerRows(running, probe: runningProbe)
        })

        spin(window, seconds: 0.4)
        XCTAssertGreaterThanOrEqual(idleProbe.evaluations, 16, "every idle row was drawn")
        let idleMounted = idleProbe.evaluations
        let runningMounted = runningProbe.evaluations

        spin(window, seconds: 2.2)
        XCTAssertEqual(idleProbe.evaluations - idleMounted, 0, "16 idle rows: no evaluation in a stable 2.2 s")
        XCTAssertGreaterThanOrEqual(runningProbe.evaluations - runningMounted, 2,
                                    "the running rows' elapsed timers still advance every second")

        window.contentView = nil
        window.close()
        let removed = runningProbe.evaluations
        spin(window, seconds: 1.5)
        XCTAssertEqual(runningProbe.evaluations, removed, "a removed row's clock is cancelled")
    }

    private func pixels<V: View>(_ view: V, width: CGFloat) throws -> Data {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let host = NSHostingView(rootView: view.frame(width: width).fixedSize(horizontal: false, vertical: true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return Data(bytes: try XCTUnwrap(bitmap.bitmapData), count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    }

    /// `PeerRowClockRules` must match what the rows draw: a row the rules
    /// leave without a clock renders the same pixels an hour later, and a
    /// row they give a clock does not.
    func testPeerRowClockRulesMatchWhatTheRowsDraw() throws {
        let base = Date(timeIntervalSince1970: 1_794_560_000)
        let later = base.addingTimeInterval(3_723)
        let fixtures = [
            ("available", peer("available", status: "idle", state: "free", at: base)),
            ("working", peer("working", status: "working", state: "working", at: base, runningFor: 30)),
            ("agents working", peer("agents", status: "idle", state: "agentsWorking", at: base, runningFor: 30)),
            ("ended", peer("ended", status: "dead", at: base)),
            ("status unknown", peer("unknown", status: nil, at: base)),
            ("no start time", peer("nostart", status: "idle", state: "free", at: base, startedAgo: nil)),
        ]
        for (name, session) in fixtures {
            for expanded in [nil, false, true] as [Bool?] {
                let label = "\(name), profileExpanded \(String(describing: expanded))"
                let compactTicks = PeerRowClockRules.compactRowShowsElapsedTime(session, profileExpanded: expanded)
                let compactNow = try pixels(CompactPeerSessionRowView(session: session, now: base, peerLabel: "Fixture", profileExpanded: expanded), width: 560)
                let compactLater = try pixels(CompactPeerSessionRowView(session: session, now: later, peerLabel: "Fixture", profileExpanded: expanded), width: 560)
                if compactTicks {
                    XCTAssertNotEqual(compactNow, compactLater, "compact \(label): a ticking row shows elapsed time")
                } else {
                    XCTAssertEqual(compactNow, compactLater, "compact \(label): a row without a clock draws no elapsed time")
                }
                let detailedTicks = PeerRowClockRules.detailedRowShowsElapsedTime(session, profileExpanded: expanded)
                let detailedNow = try pixels(PeerSessionRowView(session: session, now: base, peerLabel: "Fixture", profileExpanded: expanded), width: 560)
                let detailedLater = try pixels(PeerSessionRowView(session: session, now: later, peerLabel: "Fixture", profileExpanded: expanded), width: 560)
                if detailedTicks {
                    XCTAssertNotEqual(detailedNow, detailedLater, "detailed \(label): a ticking row shows elapsed time")
                } else {
                    XCTAssertEqual(detailedNow, detailedLater, "detailed \(label): a row without a clock draws no elapsed time")
                }
            }
        }
    }

    // MARK: The clock itself

    private final class Count: @unchecked Sendable { var value = 0 }
    private enum Stop: Error { case now }

    /// Starting or restarting a clock publishes nothing (the leaf reads the
    /// current time when it is evaluated anyway); only wakes publish, and a
    /// deadline crossed since the leaf's last evaluation, once
    /// (`IdleExportPublicationTests`).
    func testStartingAClockPublishesNothing() async {
        let start = Date(timeIntervalSince1970: 1_794_560_000)
        let clock = SessionDisplayClockSource(now: start)
        let publications = Count()
        withObservationTracking { _ = clock.now } onChange: { publications.value += 1 }
        await clock.run(.init(), date: { start.addingTimeInterval(42) }, sleepUntil: { _ in throw Stop.now })
        await clock.run(.init(interval: 1), date: { start.addingTimeInterval(43) }, sleepUntil: { _ in throw Stop.now })
        XCTAssertEqual(publications.value, 0)
        XCTAssertEqual(clock.now, start)
    }

    /// A wake whose wall clock reads a hair before its deadline still lands
    /// on the deadline: one publication, and the expired state is shown.
    func testAWakeNeverLandsBeforeItsDeadline() async {
        let start = Date(timeIntervalSince1970: 1_794_560_000)
        let deadline = start.addingTimeInterval(5)
        let clock = SessionDisplayClockSource(now: start)
        var wall = start
        var wakes = 0
        await clock.run(.init(deadlines: [deadline]), date: { wall }, sleepUntil: { target in
            wakes += 1
            guard wakes == 1 else { throw Stop.now }
            wall = target.addingTimeInterval(-0.002)
        })
        XCTAssertEqual(wakes, 1)
        XCTAssertEqual(clock.now, deadline)
    }
}
