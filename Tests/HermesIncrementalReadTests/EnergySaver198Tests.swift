import Foundation
import XCTest
import ClaudeVisualizerCore

/// #198: the Analytics chart's resume catch-up must not be lost while an older
/// history read is still loading. The chart here is the app's wiring with the
/// real Core pieces: `EnergySaverGate` decides, real notifications carry the
/// publication and the pause change, `PausableRefreshSubscription(reads:)`
/// starts its real async callback, and `CoalescedRefresh` runs the reads. The
/// read is a real async function that captures the published document's
/// version first and can be held there, like the detached file read that has
/// already loaded the older `usage-history.json` but not returned yet.
final class EnergySaver198Tests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @MainActor
    private final class Chart {
        let center = NotificationCenter()
        let gate: EnergySaverGate
        let now: Date
        /// The published document's version (the publisher writes, then posts).
        private(set) var disk = 1
        /// What the chart shows.
        private(set) var displayed = 0
        /// The next read waits after capturing the document.
        var holdNextRead = false
        private var held: [CheckedContinuation<Void, Never>] = []
        private(set) var reads: CoalescedRefresh!
        private(set) var subscription: PausableRefreshSubscription!

        /// `expanded: false` is the default window: the model, its reads and the
        /// refresh loop exist, but the chart (and its publication subscription)
        /// does not until `expand()`.
        init(settingOn: Bool, visible: Set<EnergySaverSurface>, now: Date, expanded: Bool = true) {
            self.now = now
            gate = EnergySaverGate(state: EnergySaverState(settingOn: settingOn, visibleSurfaces: visible), now: now)
            reads = CoalescedRefresh(center: center,
                                     continues: { [unowned self] in !gate.pausesDisplay },
                                     read: { [unowned self] in await readHistory() })
            if expanded { expand() }
        }

        /// The chart appears (`UsageAnalyticsView.onAppear`).
        func expand() {
            guard subscription == nil else { return }
            subscription = PausableRefreshSubscription(
                publication: UsageHistoryDocument.didPublish, center: center,
                isPaused: { [unowned self] in gate.pausesDisplay },
                reads: reads)
        }

        private func readHistory() async {
            let captured = disk
            if holdNextRead {
                holdNextRead = false
                await withCheckedContinuation { held.append($0) }
            }
            displayed = captured
        }

        var isHoldingARead: Bool { !held.isEmpty }

        func releaseRead() {
            let waiting = held
            held = []
            waiting.forEach { $0.resume() }
        }

        func publish() {
            disk += 1
            center.post(name: UsageHistoryDocument.didPublish, object: nil)
        }

        func change(_ change: (inout EnergySaverState) -> Void) {
            if gate.update(at: now, change) {
                center.post(name: EnergySaverRules.displayPauseChangedNotification, object: nil)
            }
        }

        /// `keepFresh()`'s first iteration, restarted by `.task(id: pausesDisplay)`.
        func loopFirstRead() -> Task<Void, Never> {
            Task { await reads.refreshUnlessLoading() }
        }
    }

    /// Notifications and their `Task` callbacks are delivered asynchronously
    /// here; wait for the effect instead of assuming an order.
    @MainActor
    private func until(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<3000 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

    @MainActor
    private func startHeldRead(_ chart: Chart) async -> Task<Void, Never> {
        chart.holdNextRead = true
        let loop = chart.loopFirstRead()
        await until("the first read to capture the document") { chart.isHoldingARead }
        return loop
    }

    // MARK: The review case

    @MainActor
    func testResumeDuringAnOlderReadShowsTheNewestHistory() async {
        let chart = Chart(settingOn: true, visible: [.dashboard], now: start)
        let first = await startHeldRead(chart)          // captured version 1
        chart.change { $0.visibleSurfaces = [] }         // nothing looked at
        XCTAssertTrue(chart.gate.pausesDisplay)
        chart.publish()                                  // version 2, deferred
        await until("the paused publication to be remembered") { chart.subscription.hasPendingCatchUp }
        XCTAssertEqual(chart.reads.requestCount, 1, "paused: the publication asks for no read")

        chart.change { $0.visibleSurfaces = [.dashboard] }   // looked at again
        await until("the resume catch-up request") { chart.reads.requestCount == 2 }
        XCTAssertFalse(chart.subscription.hasPendingCatchUp)
        let loop = chart.loopFirstRead()                 // the restarted refresh loop
        await until("the loop's first read request") { chart.reads.requestCount == 3 }

        chart.releaseRead()                              // the older read returns version 1
        await first.value
        await loop.value
        await until("the reads to settle") { !chart.reads.isReading }
        XCTAssertEqual(chart.displayed, 2, "the newest published history wins, not the older read")
        XCTAssertEqual(chart.reads.readCount, 2, "one trailing read for the catch-up and the loop together")
        XCTAssertFalse(chart.reads.hasPendingRead)
    }

    // MARK: The default collapsed Analytics row (no chart, no subscription)

    @MainActor
    func testCollapsedResumeDuringAnOlderReadShowsTheNewestHistoryOnceExpanded() async {
        let chart = Chart(settingOn: true, visible: [.dashboard], now: start, expanded: false)
        XCTAssertNil(chart.subscription, "collapsed: no chart, no publication subscription")
        let old = await startHeldRead(chart)             // the loop's read captured version 1
        chart.change { $0.visibleSurfaces = [] }         // nothing looked at: the loop is cancelled
        old.cancel()                                     // (a read already in flight is not interrupted)
        chart.publish()                                  // version 2, nobody subscribed
        XCTAssertEqual(chart.reads.requestCount, 1, "paused and collapsed: no request, no read")
        chart.change { $0.visibleSurfaces = [.dashboard] }   // looked at again: the loop restarts
        let loop = chart.loopFirstRead()
        await until("the restarted loop's request") { chart.reads.requestCount == 2 }

        chart.releaseRead()                              // the pre-pause read returns version 1
        await old.value
        await loop.value
        await until("the reads to settle") { !chart.reads.isReading }
        XCTAssertEqual(chart.displayed, 2, "the restarted loop's catch-up is a read after the pause")
        XCTAssertEqual(chart.reads.readCount, 2)
        XCTAssertFalse(chart.reads.hasPendingRead)

        chart.expand()                                   // the chart appears later
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(chart.reads.readCount, 2, "expanding adds no duplicate catch-up read")
        XCTAssertEqual(chart.reads.requestCount, 2)
        XCTAssertFalse(chart.subscription.hasPendingCatchUp)
        XCTAssertEqual(chart.displayed, 2)
    }

    @MainActor
    func testCollapsedOrdinaryResumeWithNoReadInFlightReadsOnce() async {
        let chart = Chart(settingOn: true, visible: [.dashboard], now: start, expanded: false)
        await chart.loopFirstRead().value                // version 1 shown
        chart.change { $0.visibleSurfaces = [] }
        chart.publish()                                  // version 2 while paused
        XCTAssertEqual(chart.reads.readCount, 1, "paused: no read")
        chart.change { $0.visibleSurfaces = [.dashboard] }
        await chart.loopFirstRead().value
        XCTAssertEqual(chart.displayed, 2)
        XCTAssertEqual(chart.reads.readCount, 2, "one read on resume")
    }

    @MainActor
    func testAReadFinishingWhilePausedStartsNoReadAndResumeReadsOnce() async {
        let chart = Chart(settingOn: true, visible: [.dashboard], now: start, expanded: false)
        let old = await startHeldRead(chart)
        chart.change { $0.visibleSurfaces = [] }
        chart.releaseRead()                              // returns while nothing is looked at
        await old.value
        await until("the reads to stop") { !chart.reads.isReading }
        XCTAssertEqual(chart.reads.readCount, 1, "paused: no further read")
        XCTAssertFalse(chart.reads.hasPendingRead)
        chart.publish()
        chart.change { $0.visibleSurfaces = [.dashboard] }
        await chart.loopFirstRead().value                // nothing in flight: a fresh read
        XCTAssertEqual(chart.displayed, 2)
        XCTAssertEqual(chart.reads.readCount, 2, "one read on resume")
    }

    @MainActor
    func testExpandedResumeDuringAnOlderReadWithNoPublicationReadsOnceMore() async {
        let chart = Chart(settingOn: true, visible: [.dashboard], now: start)
        let old = await startHeldRead(chart)
        chart.change { $0.visibleSurfaces = [] }
        chart.change { $0.visibleSurfaces = [.dashboard] }   // nothing was published: no catch-up request
        XCTAssertEqual(chart.reads.requestCount, 1)
        let loop = chart.loopFirstRead()
        await until("the loop's request") { chart.reads.requestCount == 2 }
        chart.releaseRead()
        await old.value
        await loop.value
        await until("the reads to settle") { !chart.reads.isReading }
        XCTAssertEqual(chart.reads.readCount, 2, "the pre-pause read is followed by one read, not joined")
        XCTAssertFalse(chart.reads.hasPendingRead)
    }

    @MainActor
    func testAReadStartedAfterTheResumeIsStillJoined() async {
        let chart = Chart(settingOn: true, visible: [.dashboard], now: start, expanded: false)
        chart.change { $0.visibleSurfaces = [] }         // paused with nothing in flight
        chart.change { $0.visibleSurfaces = [.dashboard] }
        let first = await startHeldRead(chart)           // started after the resume
        let second = chart.loopFirstRead()               // joins it
        await until("the second request") { chart.reads.requestCount == 2 }
        chart.releaseRead()
        await first.value
        await second.value
        XCTAssertEqual(chart.reads.readCount, 1, "ordinary coalescing is unchanged")
    }

    // MARK: Publications during a read while the display runs

    @MainActor
    func testPublicationsDuringAReadWhileVisibleGetOneTrailingRead() async {
        for (settingOn, visible) in [(true, Set([EnergySaverSurface.dashboard])), (false, [])] {
            let chart = Chart(settingOn: settingOn, visible: visible, now: start)
            XCTAssertFalse(chart.gate.pausesDisplay)
            let first = await startHeldRead(chart)
            for _ in 0..<3 { chart.publish() }
            await until("three publication requests") { chart.reads.requestCount == 4 }
            chart.releaseRead()
            await first.value
            await until("the reads to settle") { !chart.reads.isReading }
            XCTAssertEqual(chart.displayed, 4, "saver \(settingOn ? "on, visible" : "off"): newest history shown")
            XCTAssertEqual(chart.reads.readCount, 2, "three publications during a read: one trailing read")
            XCTAssertFalse(chart.reads.hasPendingRead)
        }
    }

    // MARK: The saver still holds

    @MainActor
    func testATrailingReadWaitsWhileNothingIsLookedAt() async {
        let chart = Chart(settingOn: true, visible: [.dashboard], now: start)
        let first = await startHeldRead(chart)
        chart.publish()                                  // visible: asks for a newer read
        await until("the publication request") { chart.reads.requestCount == 2 }
        chart.change { $0.visibleSurfaces = [] }         // hidden before the old read returns
        chart.releaseRead()
        await first.value
        await until("the reads to stop") { !chart.reads.isReading }
        XCTAssertEqual(chart.reads.readCount, 1, "paused: no trailing read while nothing is looked at")
        XCTAssertEqual(chart.displayed, 1)
        XCTAssertTrue(chart.reads.hasPendingRead, "the newer request stays pending")

        chart.change { $0.visibleSurfaces = [.menuBarPanel] }
        await chart.loopFirstRead().value                // the restarted loop's first read covers it
        XCTAssertEqual(chart.displayed, 2)
        XCTAssertEqual(chart.reads.readCount, 2)
        XCTAssertFalse(chart.reads.hasPendingRead)
    }

    @MainActor
    func testResumeCatchUpAndTheLoopsFirstReadShareOneRead() async {
        let chart = Chart(settingOn: true, visible: [], now: start)
        chart.publish(); chart.publish()                 // paused: deferred
        await until("the paused publications to be remembered") { chart.subscription.hasPendingCatchUp }
        XCTAssertEqual(chart.reads.readCount, 0, "paused: nothing read")
        chart.holdNextRead = true
        chart.change { $0.visibleSurfaces = [.dashboard] }
        await until("the catch-up read") { chart.isHoldingARead }
        let loop = chart.loopFirstRead()                 // joins the catch-up read: it started after the publications
        await until("the loop's request") { chart.reads.requestCount == 2 }
        chart.releaseRead()
        await loop.value
        await until("the reads to settle") { !chart.reads.isReading }
        XCTAssertEqual(chart.displayed, 3)
        XCTAssertEqual(chart.reads.readCount, 1, "one read on resume, as before")
    }

    @MainActor
    func testSequentialRefreshesReadEachTime() async {
        let chart = Chart(settingOn: false, visible: [], now: start)
        await chart.reads.refresh()
        XCTAssertEqual(chart.displayed, 1)
        chart.publish()
        await until("the publication's read") { chart.reads.readCount == 2 && !chart.reads.isReading }
        XCTAssertEqual(chart.displayed, 2)
        await chart.reads.refresh()                      // the button or the five-minute poll
        await chart.reads.refreshUnlessLoading()         // nothing in flight: reads
        XCTAssertEqual(chart.reads.readCount, 4)
        XCTAssertFalse(chart.reads.hasPendingRead)
    }

    // MARK: Source wiring (the app does not build on Linux)

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testTheChartRoutesEveryReadThroughTheCoalescedReads() throws {
        let view = try source("visualizer/visualizer/ClaudeVisualizer/Views/UsageAnalyticsView.swift")
        XCTAssertTrue(view.contains("reads = CoalescedRefresh(continues: { !EnergySaver.shared.pausesDisplay },"))
        XCTAssertTrue(view.contains("read: { [weak self] in await self?.readHistory() })"))
        XCTAssertTrue(view.contains("private func readHistory() async {"), "only the coalesced reads read the file")
        XCTAssertTrue(view.contains("func refresh() async {\n        await reads.refresh()\n    }"))
        XCTAssertTrue(view.contains("func refreshUnlessLoading() async {\n        await reads.refreshUnlessLoading()\n    }"))
        XCTAssertTrue(view.contains("if first { await refreshUnlessLoading() } else { await refresh() }"))
        XCTAssertTrue(view.contains("reads: model.reads)"), "publications and the catch-up ask for a newer read")
        XCTAssertFalse(view.contains("guard !isLoading else { return }"), "no request is skipped because a read is loading")
        XCTAssertFalse(view.contains("refresh: { [model] in Task { await model.refreshUnlessLoading() } }"))
    }
}
