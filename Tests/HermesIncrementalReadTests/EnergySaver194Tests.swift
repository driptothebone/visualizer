import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import ClaudeVisualizerCore

/// #194 Energy saver: no display work while nothing of visualizer is looked
/// at. The decision (`EnergySaverGate`) runs here with an injected clock and
/// injected visibility; the app only reports what is on screen. The view
/// clocks are replayed with the Core deadline rules they use (interval ticks,
/// quota labels, day labels), so "no UI timer fires" is counted, not assumed.
final class EnergySaver194Tests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: The decision

    func testOffByDefaultIsTodaysAlwaysLiveBehaviour() {
        let state = EnergySaverState()
        XCTAssertFalse(EnergySaverRules.enabledByDefault)
        XCTAssertFalse(state.isOn)
        XCTAssertFalse(state.pausesDisplay(at: start), "nothing visible, saver off: nothing pauses")
        XCTAssertNil(state.nextChange(after: start), "an off saver schedules nothing")
        let gate = EnergySaverGate(now: start)
        XCTAssertFalse(gate.pausesDisplay)
        for surface in EnergySaverSurface.allCases {
            XCTAssertFalse(gate.update(at: start) { $0.visibleSurfaces = [surface] })
            XCTAssertFalse(gate.update(at: start) { $0.visibleSurfaces = [] })
        }
        XCTAssertFalse(gate.pausesDisplay)
    }

    func testOnPausesOnlyWhileNothingIsLookedAt() {
        let gate = EnergySaverGate(state: EnergySaverState(settingOn: true), now: start)
        XCTAssertTrue(gate.pausesDisplay, "on, nothing visible: paused")
        for surface in EnergySaverSurface.allCases {
            XCTAssertTrue(gate.update(at: start) { $0.visibleSurfaces.insert(surface) }, "\(surface) visible resumes")
            XCTAssertFalse(gate.pausesDisplay)
            XCTAssertTrue(gate.update(at: start) { $0.visibleSurfaces.remove(surface) }, "\(surface) hidden pauses")
            XCTAssertTrue(gate.pausesDisplay)
        }
        // Two surfaces: hiding one keeps the other's look.
        gate.update(at: start) { $0.visibleSurfaces = [.dashboard, .blobWorldWindow] }
        XCTAssertFalse(gate.update(at: start) { $0.visibleSurfaces.remove(.dashboard) })
        XCTAssertFalse(gate.pausesDisplay)
        XCTAssertTrue(gate.update(at: start) { $0.visibleSurfaces = [] }, "the last window hidden pauses")
        XCTAssertTrue(gate.update(at: start) { $0.settingOn = false }, "switching the saver off resumes")
        XCTAssertFalse(gate.update(at: start) { $0.visibleSurfaces = [.dashboard] })
        XCTAssertFalse(gate.update(at: start) { $0.visibleSurfaces = [] }, "and nothing pauses once it is off")
    }

    func testLowPowerModeForcesTheSaverWithoutChangingTheSwitch() {
        let gate = EnergySaverGate(state: EnergySaverState(settingOn: false), now: start)
        XCTAssertFalse(gate.pausesDisplay)
        XCTAssertTrue(gate.update(at: start) { $0.lowPowerMode = true }, "Low Power Mode on forces the pause")
        XCTAssertTrue(gate.pausesDisplay)
        XCTAssertTrue(gate.state.isOn)
        XCTAssertTrue(gate.state.isForcedByLowPowerMode, "Settings can say why")
        XCTAssertFalse(gate.state.settingOn, "the owner's switch is untouched")
        XCTAssertTrue(gate.update(at: start) { $0.visibleSurfaces = [.menuBarPanel] }, "a look still resumes")
        XCTAssertTrue(gate.update(at: start) { $0.visibleSurfaces = [] })
        XCTAssertTrue(gate.update(at: start) { $0.lowPowerMode = false }, "Low Power Mode off: back to the switch (off)")
        XCTAssertFalse(gate.pausesDisplay)
        gate.update(at: start) { $0.settingOn = true; $0.lowPowerMode = true }
        XCTAssertFalse(gate.state.isForcedByLowPowerMode, "with the switch on, Low Power Mode adds nothing to say")
    }

    func testAWebDashboardClientCountsAsLookingUntilItsGraceRunsOut() throws {
        let gate = EnergySaverGate(state: EnergySaverState(settingOn: true), now: start)
        XCTAssertTrue(gate.pausesDisplay)
        XCTAssertTrue(gate.update(at: start) { $0.lastWebClientRequest = self.start }, "a request resumes")
        // Polling every 3 s keeps it connected.
        for second in stride(from: 3.0, through: 60, by: 3) {
            let now = start.addingTimeInterval(second)
            XCTAssertFalse(gate.update(at: now) { $0.lastWebClientRequest = now })
        }
        let last = start.addingTimeInterval(60)
        let end = try XCTUnwrap(gate.nextCheck(after: last))
        XCTAssertEqual(end, last.addingTimeInterval(EnergySaverRules.webClientGrace), "one check, at the grace's end")
        XCTAssertFalse(gate.update(at: end.addingTimeInterval(-0.001)), "still connected just before")
        XCTAssertTrue(gate.update(at: end), "the page stopped asking: paused")
        XCTAssertNil(gate.nextCheck(after: end), "nothing left to check")
        // A visible window needs no web check.
        gate.update(at: end) { $0.visibleSurfaces = [.dashboard]; $0.lastWebClientRequest = end }
        XCTAssertNil(gate.nextCheck(after: end))
    }

    func testDashboardClientActivityCountsAnsweredRequestsAndAnnouncesArrivalsOnly() {
        final class Count: @unchecked Sendable { var value = 0 }
        let arrivals = Count()
        let activity = DashboardClientActivity(grace: 15) { arrivals.value += 1 }
        XCTAssertNil(activity.lastRequest)
        activity.record(status: 403, at: start)
        activity.record(status: 404, at: start)
        XCTAssertNil(activity.lastRequest, "a refused or missing page shows nothing to anyone")
        XCTAssertEqual(arrivals.value, 0)
        activity.record(status: 200, at: start)
        XCTAssertEqual(activity.lastRequest, start)
        XCTAssertEqual(arrivals.value, 1, "the first answered request is an arrival")
        for second in stride(from: 3.0, through: 30, by: 3) { activity.record(status: 200, at: start.addingTimeInterval(second)) }
        XCTAssertEqual(arrivals.value, 1, "steady polling is not an arrival each time")
        activity.record(status: 304, at: start.addingTimeInterval(30 + 15))
        XCTAssertEqual(arrivals.value, 2, "a request after a quiet grace is")
    }

    /// The real listener: an answered loopback request is recorded; the
    /// listener without an activity object (the Linux control host) is unchanged.
    func testTheDashboardListenerRecordsAnsweredRequests() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vz194-listener-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let statePath = folder.appendingPathComponent("state.json")
        try Data(#"{"schemaVersion":1,"machineName":"This Mac","sessions":[]}"#.utf8).write(to: statePath)
        final class Count: @unchecked Sendable { var value = 0 }
        let arrivals = Count()
        let activity = DashboardClientActivity { arrivals.value += 1 }
        let owner = DispatchQueue(label: "visualizer.tests.energy-saver-194")
        let server = DashboardLocalHTTPServer(port: 0, keyStore: AccessKeyStore(directory: folder), statePath: statePath,
                                              accessLog: ServerAccessLog(url: folder.appendingPathComponent("events.json")),
                                              interfaceAddresses: { [] }, ownerQueue: owner, clientActivity: activity)
        defer { owner.sync { server.stop() } }
        guard owner.sync(execute: { server.start() }) == .ready, let port = owner.sync(execute: { server.boundPort }) else {
            return XCTFail("the dashboard listener starts on loopback")
        }
        let before = Date()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/state"))
        final class Answer: @unchecked Sendable { var status: Int? }
        let done = DispatchSemaphore(value: 0)
        let answer = Answer()
        URLSession(configuration: .ephemeral).dataTask(with: url) { _, response, _ in
            answer.status = (response as? HTTPURLResponse)?.statusCode
            done.signal()
        }.resume()
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(answer.status, 200)
        let recorded = try XCTUnwrap(activity.lastRequest, "the answered request is recorded")
        XCTAssertGreaterThanOrEqual(recorded, before.addingTimeInterval(-1))
        XCTAssertEqual(arrivals.value, 1)
    }

    // MARK: View clocks over a test window

    private struct Clock {
        var interval: TimeInterval?
        var quota = QuotaLabelClockPlan()
        var dayLabels: [Date] = []

        func nextWake(after now: Date, calendar: Calendar) -> Date? {
            let deadline = [quota.nextWake(after: now),
                            RecentEventTimestampFormatter.nextTextChange(of: dayLabels, after: now, calendar: calendar)]
                .compactMap { $0 }.min()
            guard let interval else { return deadline }
            let tick = now.addingTimeInterval(interval)
            return deadline.map { min($0, tick) } ?? tick
        }
    }

    /// Replays the app's leaves (1-second elapsed timers, 3-second row
    /// timers, quota labels, recent-event day labels) for `seconds` of fake
    /// time. A leaf asks for its next wake only while the gate does not pause
    /// display work, as `SessionDisplayClockPlan.nextWake` does.
    private func wakes(_ gate: EnergySaverGate, from: Date, seconds: TimeInterval,
                       visibility: (Date) -> Set<EnergySaverSurface>? = { _ in nil }) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let clocks = [
            Clock(interval: 1), Clock(interval: 3),
            Clock(quota: QuotaLabelClockPlan(resets: [from.addingTimeInterval(7_200)], relativeAgeStarts: [from.addingTimeInterval(-90)])),
            Clock(dayLabels: [from.addingTimeInterval(-3_600)]),
        ]
        // Each leaf's task sleeps to its own next wake. A pause cancels every
        // task (the plan changed); a resume starts them again from "now".
        var due: [Date?] = clocks.map { _ in nil }
        var running = false
        var fired = 0
        var now = from
        let end = from.addingTimeInterval(seconds)
        while now < end {
            if let visible = visibility(now) { gate.update(at: now) { $0.visibleSurfaces = visible } }
            if gate.pausesDisplay {
                running = false
                due = clocks.map { _ in nil }
            } else if !running {
                running = true
                due = clocks.map { $0.nextWake(after: now, calendar: calendar) }
            }
            // The next thing that happens: a wake, or (to replay visibility)
            // the next whole second.
            let step = now.addingTimeInterval(1)
            let next = min(due.compactMap { $0 }.min() ?? step, step)
            for index in clocks.indices where due[index] == next {
                fired += 1
                due[index] = clocks[index].nextWake(after: next, calendar: calendar)
            }
            now = next
        }
        return fired
    }

    func testSaverOnAndNothingVisibleNoViewClockFiresOverTenMinutes() {
        let gate = EnergySaverGate(state: EnergySaverState(settingOn: true), now: start)
        XCTAssertEqual(wakes(gate, from: start, seconds: 600), 0, "no UI timer fires while nothing is looked at")
    }

    func testTheSameClocksTickWhileLookedAtAndWithTheSaverOff() {
        let off = EnergySaverGate(state: EnergySaverState(settingOn: false), now: start)
        XCTAssertGreaterThanOrEqual(wakes(off, from: start, seconds: 600), 600 + 200, "saver off: today's ticks")
        let looked = EnergySaverGate(state: EnergySaverState(settingOn: true, visibleSurfaces: [.dashboard]), now: start)
        XCTAssertGreaterThanOrEqual(wakes(looked, from: start, seconds: 600), 600 + 200, "a visible window keeps them")
    }

    func testAVisibleWindowResumesTheClocksAndHidingItStopsThemAgain() {
        let gate = EnergySaverGate(state: EnergySaverState(settingOn: true), now: start)
        // Hidden for the first 5 minutes, visible for 1 minute, hidden again.
        let fired = wakes(gate, from: start, seconds: 600) { now in
            let t = now.timeIntervalSince(self.start)
            return (300..<360).contains(t) ? [.dashboard] : []
        }
        XCTAssertGreaterThanOrEqual(fired, 60, "the 1-second timer runs while the window is visible")
        XCTAssertLessThanOrEqual(fired, 60 + 20 + 10, "and only then")
    }

    func testLowPowerModeAloneStopsTheClocks() {
        let gate = EnergySaverGate(state: EnergySaverState(settingOn: false, lowPowerMode: true), now: start)
        XCTAssertEqual(wakes(gate, from: start, seconds: 600), 0)
    }

    // MARK: CRT sweep admission (review pass 1, finding 1)

    /// The dashboard's sweep admission is `allowsSweep` = `admitsSweep(pausesDisplay:)` of the
    /// saver's decision, fed by `EnergySaverWindowReader`'s visible-and-not-occluded report.
    /// A key window that is fully covered reports "not visible" (the reader), so its surface is
    /// absent from `visibleSurfaces` whatever its key state; the sweep's own key check cannot
    /// make it visible.
    func testSweepIsNotAdmittedForAKeyButFullyCoveredWindow() {
        let gate = EnergySaverGate(state: EnergySaverState(settingOn: true), now: start)
        // Key but occluded: the reader reports the dashboard hidden, nothing else is visible.
        XCTAssertTrue(gate.pausesDisplay)
        XCTAssertFalse(EnergySaverRules.admitsSweep(pausesDisplay: gate.pausesDisplay), "no timeline is scheduled")
        // Inactive but visible (not key): the saver admits; the sweep's own key check still refuses it.
        gate.update(at: start) { $0.visibleSurfaces = [.dashboard] }
        XCTAssertTrue(EnergySaverRules.admitsSweep(pausesDisplay: gate.pausesDisplay), "a visible window admits")
        // Covered again: refused again.
        gate.update(at: start) { $0.visibleSurfaces = [] }
        XCTAssertFalse(EnergySaverRules.admitsSweep(pausesDisplay: gate.pausesDisplay))
        // Another visible surface (the menu-bar panel) keeps looking: the display runs.
        gate.update(at: start) { $0.visibleSurfaces = [.menuBarPanel] }
        XCTAssertTrue(EnergySaverRules.admitsSweep(pausesDisplay: gate.pausesDisplay))
    }

    func testSweepIsAdmittedWithTheSaverOffWhateverIsVisible() {
        let off = EnergySaverGate(state: EnergySaverState(settingOn: false), now: start)
        XCTAssertFalse(off.pausesDisplay)
        XCTAssertTrue(EnergySaverRules.admitsSweep(pausesDisplay: off.pausesDisplay), "saver off: today's sweep")
        off.update(at: start) { $0.visibleSurfaces = [.dashboard] }
        XCTAssertTrue(EnergySaverRules.admitsSweep(pausesDisplay: off.pausesDisplay))
        off.update(at: start) { $0.visibleSurfaces = [] }
        XCTAssertTrue(EnergySaverRules.admitsSweep(pausesDisplay: off.pausesDisplay), "an off saver never withholds it")
        // Low Power Mode forces the saver on even with the switch off.
        off.update(at: start) { $0.lowPowerMode = true }
        XCTAssertFalse(EnergySaverRules.admitsSweep(pausesDisplay: off.pausesDisplay))
    }

    func testSweepWiringKeepsStandardAndTheOtherSurfacesAsTheyWere() throws {
        let detail = try source(app + "Views/DetailWindowView.swift")
        XCTAssertTrue(detail.contains(
            ".themeRoot(brand: .visualizer, allowsSweep: EnergySaverRules.admitsSweep(pausesDisplay: EnergySaver.shared.pausesDisplay))"),
            "the dashboard's sweep admission reads the saver")
        // The theme kit is untouched: the key-window check stays, admission comes from allowsSweep.
        let theme = try source("Sources/TicToolsTheme/ThemeRoot.swift")
        XCTAssertTrue(theme.contains("let sweeps = allowsSweep && ThemePreferences.effectiveSweep("))
        XCTAssertTrue(theme.contains("} else if controlActiveState == .key {"))
        XCTAssertTrue(theme.contains("CRTGlass(sweeps: sweeps, exclusions: anchors.map { proxy[$0] })"))
        // Every other surface already stays still.
        for path in ["Views/SessionListView.swift", "Views/BlobWorldWindowView.swift",
                     "Views/ConnectionsSettingsView.swift", "Views/AccessKeysSettingsView.swift"] {
            XCTAssertTrue(try source(app + path).contains(".themeRoot(brand: .visualizer, allowsSweep: false)"), path)
        }
    }

    // MARK: Hidden analytics refresh (review pass 1, finding 2)

    func testDeferralRemembersPublicationsWhilePausedAndCatchesUpOnce() {
        var deferral = PausedRefreshDeferral()
        XCTAssertTrue(deferral.publication(paused: false), "a running display refreshes")
        XCTAssertFalse(deferral.hasPendingCatchUp)
        for _ in 0..<10 { XCTAssertFalse(deferral.publication(paused: true)) }
        XCTAssertTrue(deferral.hasPendingCatchUp)
        XCTAssertFalse(deferral.pauseChanged(paused: true), "still paused: nothing yet")
        XCTAssertTrue(deferral.pauseChanged(paused: false), "resumed: one catch-up")
        XCTAssertFalse(deferral.pauseChanged(paused: false), "and only one")
        XCTAssertFalse(deferral.hasPendingCatchUp)
        XCTAssertFalse(deferral.pauseChanged(paused: false), "resuming with nothing missed reads nothing")
    }

    /// Posting is what the app does: `EnergySaver.apply` sets `pausesDisplay` and then posts
    /// `displayPauseChangedNotification` when the decision flips; the history publisher posts
    /// `UsageHistoryDocument.didPublish` from its collection timer.
    @MainActor
    private final class Harness {
        let center = NotificationCenter()
        let gate: EnergySaverGate
        let now: Date
        var refreshes = 0
        var subscription: PausableRefreshSubscription!

        init(settingOn: Bool, visible: Set<EnergySaverSurface> = [], now: Date) {
            self.now = now
            gate = EnergySaverGate(state: EnergySaverState(settingOn: settingOn, visibleSurfaces: visible), now: now)
            subscription = PausableRefreshSubscription(
                publication: UsageHistoryDocument.didPublish, center: center,
                isPaused: { [unowned self] in gate.pausesDisplay },
                refresh: { [unowned self] in refreshes += 1 })
        }

        func publish() { center.post(name: UsageHistoryDocument.didPublish, object: nil) }

        func change(_ change: (inout EnergySaverState) -> Void) {
            if gate.update(at: now, change) {
                center.post(name: EnergySaverRules.displayPauseChangedNotification, object: nil)
            }
        }
    }

    @MainActor
    func testTenPublicationsWhilePausedRefreshNothingAndResumeCatchesUpOnce() {
        let h = Harness(settingOn: true, now: start)
        XCTAssertTrue(h.gate.pausesDisplay)
        for _ in 0..<10 { h.publish() }
        XCTAssertEqual(h.refreshes, 0, "paused: 10 publications, 0 chart refreshes (was 10)")
        XCTAssertTrue(h.subscription.hasPendingCatchUp)
        h.change { $0.visibleSurfaces = [.dashboard] }
        XCTAssertEqual(h.refreshes, 1, "resume: one immediate catch-up")
        XCTAssertFalse(h.subscription.hasPendingCatchUp)
        // Visible: each publication refreshes, as before.
        for expected in 2...4 {
            h.publish()
            XCTAssertEqual(h.refreshes, expected)
        }
        // Hidden again: deferred again, one catch-up again.
        h.change { $0.visibleSurfaces = [] }
        XCTAssertEqual(h.refreshes, 4, "pausing itself reads nothing")
        h.publish(); h.publish()
        XCTAssertEqual(h.refreshes, 4)
        h.change { $0.visibleSurfaces = [.menuBarPanel] }
        XCTAssertEqual(h.refreshes, 5)
    }

    @MainActor
    func testResumeWithNoMissedPublicationAndAVisibleOrOffSaverBehaveAsToday() {
        let quiet = Harness(settingOn: true, now: start)
        quiet.change { $0.visibleSurfaces = [.dashboard] }
        XCTAssertEqual(quiet.refreshes, 0, "nothing was missed: resuming reads nothing here (the loop's own first read does)")

        let visible = Harness(settingOn: true, visible: [.dashboard], now: start)
        for _ in 0..<10 { visible.publish() }
        XCTAssertEqual(visible.refreshes, 10, "a visible window refreshes on every publication")

        let off = Harness(settingOn: false, now: start)
        for _ in 0..<10 { off.publish() }
        XCTAssertEqual(off.refreshes, 10, "saver off: every publication, even with nothing visible")
        XCTAssertFalse(off.subscription.hasPendingCatchUp)
    }

    @MainActor
    func testLowPowerModeAndAWebClientPauseAndResumeTheSameWay() {
        let h = Harness(settingOn: false, now: start)
        h.change { $0.lowPowerMode = true }
        h.publish(); h.publish()
        XCTAssertEqual(h.refreshes, 0, "Low Power Mode forces the deferral")
        h.change { $0.lastWebClientRequest = self.start }
        XCTAssertEqual(h.refreshes, 1, "a web-dashboard client looking resumes with one catch-up")
        h.change { $0.lowPowerMode = false }
        h.publish()
        XCTAssertEqual(h.refreshes, 2)
    }

    @MainActor
    func testAStoppedSubscriptionHearsNothing() {
        let h = Harness(settingOn: true, now: start)
        h.publish()
        h.subscription.stop()
        h.change { $0.visibleSurfaces = [.dashboard] }
        h.publish()
        XCTAssertEqual(h.refreshes, 0)
    }

    func testTheChartUsesTheDeferredSubscriptionNotAnUnconditionalOnReceive() throws {
        let view = try source(app + "Views/UsageAnalyticsView.swift")
        XCTAssertFalse(view.contains("publisher(for: UsageHistoryDocument.didPublish)"),
                       "no unconditional history subscriber is left")
        XCTAssertTrue(view.contains("PausableRefreshSubscription("))
        XCTAssertTrue(view.contains("publication: UsageHistoryDocument.didPublish,"))
        XCTAssertTrue(view.contains("isPaused: { EnergySaver.shared.pausesDisplay }"))
        XCTAssertTrue(view.contains("historySubscription?.stop()"))
        // The publisher keeps collecting and publishing; the saver never reaches it.
        let publisher = try source(app + "Services/UsageHistoryPublisher.swift")
        XCTAssertTrue(publisher.contains("NotificationCenter.default.post(name: UsageHistoryDocument.didPublish"))
        XCTAssertFalse(publisher.contains("EnergySaver") || publisher.contains("pausesDisplay"))
    }

    // MARK: Source wiring (the app does not build on Linux)

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private let app = "visualizer/visualizer/ClaudeVisualizer/"

    func testCollectionNeverReadsTheSaver() throws {
        // Data collection keeps its pace: scans, ledger ingestion, quota and
        // balance refresh, peer polling and serving, usage sync and history,
        // exports and notifications.
        for path in [app + "Services/SessionScanner.swift", app + "Services/QuotaCoordinator.swift",
                     app + "Services/CLILedgerIngestionService.swift", app + "Services/PeerStateClient.swift",
                     app + "Services/PeerUsageSync.swift", "Sources/ClaudeVisualizerCore/PeerUsagePublication.swift",
                     app + "Services/UsageHistoryPublisher.swift", app + "Services/UsageReportCoordinator.swift",
                     app + "Services/NotificationManager.swift", app + "Services/ExternalStateExporter.swift",
                     app + "Services/BlobWorldHTTPServer.swift",
                     "Sources/ClaudeVisualizerCore/PeerStateHTTPServer.swift"] {
            let text = try source(path)
            XCTAssertFalse(text.contains("EnergySaver") || text.contains("pausesDisplay"), "\(path) must not read the energy saver")
        }
    }

    func testEveryGatedDisplayReaderGoesThroughTheSaver() throws {
        let clock = try source(app + "Views/DashboardAlerts.swift")
        XCTAssertTrue(clock.contains("paused: EnergySaver.shared.pausesDisplay)"), "every SessionDisplayClock leaf reads the saver")
        XCTAssertTrue(clock.contains("guard !paused else { return nil }"), "a paused leaf has no wake")
        XCTAssertTrue(clock.contains("guard !paused else { return false }"), "and no catch-up publication")
        let overview = try source(app + "Views/DashboardOverviewView.swift")
        XCTAssertFalse(overview.contains("TimelineView("), "the overview's 1-second timers are pausable view clocks")
        XCTAssertEqual(overview.components(separatedBy: "SessionDisplayClock(interval: 1) { now in").count - 1, 3)
        for path in [app + "Views/DetailWindowView.swift", app + "Views/SelfHostedNamesSettingsView.swift"] {
            XCTAssertTrue(try source(path).contains(".task(id: EnergySaver.shared.pausesDisplay) {"), "\(path) refresh loop pauses")
        }
        let shell = try source(app + "App.swift")
        XCTAssertTrue(shell.contains(".background(EnergySaverWindowReader(surface: .dashboard))"))
        XCTAssertTrue(shell.contains(".background(EnergySaverWindowReader(surface: .blobWorldWindow))"))
        XCTAssertTrue(try source(app + "Views/MenuBarPanelCloser.swift").contains("EnergySaver.shared.setVisible(.menuBarPanel, true)"))
        XCTAssertTrue(try source(app + "Services/ExternalServices.swift").contains("clientActivity: EnergySaver.shared.webClients)"))
    }

    func testTheSettingIsInTheCatalogueOffByDefault() throws {
        let spec = try XCTUnwrap(SettingsCatalog.spec(EnergySaverRules.settingID))
        XCTAssertEqual(spec.id, "energy.saver")
        XCTAssertEqual(spec.page, "display")
        XCTAssertEqual(spec.kind, .bool)
        XCTAssertEqual(spec.defaultValue, .bool(false))
        XCTAssertEqual(try SettingsCatalog.parse("on", for: spec).get(), .bool(true))
        XCTAssertEqual(try SettingsCatalog.parse("off", for: spec).get(), .bool(false))
    }
}
