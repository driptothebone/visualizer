import Foundation

// #194 Energy saver: no display work while nothing of visualizer is looked at.
//
// Off by default (the always-live behaviour). On by the owner's switch, or
// forced while macOS Low Power Mode is on. While it is on and no visualizer
// window, menu-bar panel, Blob World window or web-dashboard client is
// visible or connected, the app's view clocks, its view-owned refresh loops
// and Blob World's poll and frames stop. Data collection never reads this:
// scans, usage-ledger ingestion, Other machines serving, quota/limit refresh,
// exports and notifications keep their own pace. The decision lives here so
// it can be tested without a Mac; the app only reports what is visible.

/// A surface that counts as "looked at" while it is on screen.
public enum EnergySaverSurface: String, CaseIterable, Sendable {
    case menuBarPanel
    case dashboard
    case blobWorldWindow
}

/// Everything the decision reads. Value type: the app keeps one in
/// `EnergySaverGate`, tests build their own.
public struct EnergySaverState: Equatable, Sendable {
    /// Settings › Display › Energy saver (`energy.saver`).
    public var settingOn: Bool
    /// macOS Low Power Mode (`ProcessInfo.isLowPowerModeEnabled`).
    public var lowPowerMode: Bool
    /// Surfaces whose window is visible and not fully covered right now.
    public var visibleSurfaces: Set<EnergySaverSurface>
    /// The last web-dashboard request this Mac answered (any client).
    public var lastWebClientRequest: Date?

    public init(settingOn: Bool = EnergySaverRules.enabledByDefault, lowPowerMode: Bool = false,
                visibleSurfaces: Set<EnergySaverSurface> = [], lastWebClientRequest: Date? = nil) {
        self.settingOn = settingOn
        self.lowPowerMode = lowPowerMode
        self.visibleSurfaces = visibleSurfaces
        self.lastWebClientRequest = lastWebClientRequest
    }

    /// On by the switch, or forced by Low Power Mode.
    public var isOn: Bool { settingOn || lowPowerMode }

    /// Settings says why the saver works while its switch is off.
    public var isForcedByLowPowerMode: Bool { lowPowerMode && !settingOn }

    /// A web-dashboard page asks every 3 s; one that has not asked for
    /// `webClientGrace` is closed, hidden (browsers throttle hidden tabs) or gone.
    public func webClientConnected(at now: Date) -> Bool {
        guard let last = lastWebClientRequest else { return false }
        return now.timeIntervalSince(last) < EnergySaverRules.webClientGrace
    }

    public func isLookedAt(at now: Date) -> Bool {
        !visibleSurfaces.isEmpty || webClientConnected(at: now)
    }

    /// True only while the saver is on and nothing is looked at.
    public func pausesDisplay(at now: Date) -> Bool {
        isOn && !isLookedAt(at: now)
    }

    /// The one instant `pausesDisplay` can change with no new input: a web
    /// client's grace running out while nothing else is visible. Nil when no
    /// such instant is ahead, so an off saver never schedules anything.
    public func nextChange(after now: Date) -> Date? {
        guard isOn, visibleSurfaces.isEmpty, let last = lastWebClientRequest else { return nil }
        let end = last.addingTimeInterval(EnergySaverRules.webClientGrace)
        return end > now ? end : nil
    }
}

public enum EnergySaverRules {
    /// The CLI's setting id (`visualizer settings set energy.saver on|off`).
    public static let settingID = "energy.saver"
    /// UserDefaults key of the owner's switch.
    public static let defaultsKey = "energySaverEnabled"
    public static let enabledByDefault = false
    /// Five web-dashboard polls (`POLL_MS` = 3 s in dashboard/index.html).
    public static let webClientGrace: TimeInterval = 15
    /// Posted on the main actor when `pausesDisplay` flips (Blob World's host
    /// tells its page).
    public static let displayPauseChangedNotification = Notification.Name("VisualizerEnergySaverDisplayPauseChanged")
}

/// The app's one decision. Not thread-safe: the app uses it on the main actor.
public final class EnergySaverGate {
    public private(set) var state: EnergySaverState
    public private(set) var pausesDisplay: Bool

    public init(state: EnergySaverState = EnergySaverState(), now: Date) {
        self.state = state
        pausesDisplay = state.pausesDisplay(at: now)
    }

    /// Applies `change` and decides again at `now`. True when `pausesDisplay`
    /// flipped (the only change the app publishes).
    @discardableResult
    public func update(at now: Date, _ change: (inout EnergySaverState) -> Void = { _ in }) -> Bool {
        change(&state)
        let next = state.pausesDisplay(at: now)
        guard next != pausesDisplay else { return false }
        pausesDisplay = next
        return true
    }

    /// When to call `update` again with nothing else changing.
    public func nextCheck(after now: Date) -> Date? {
        state.nextChange(after: now)
    }
}

/// When the web dashboard last answered a client. Written by the listener's
/// worker threads, read on the main actor.
public final class DashboardClientActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Date?
    private let grace: TimeInterval
    private let onArrival: @Sendable () -> Void

    /// `onArrival` runs (on the listener's thread) when a request comes after
    /// `grace` without one: a client started looking.
    public init(grace: TimeInterval = EnergySaverRules.webClientGrace,
                onArrival: @escaping @Sendable () -> Void = {}) {
        self.grace = grace
        self.onArrival = onArrival
    }

    /// Only answered requests count; a refused one (no key, wrong network)
    /// shows nothing to anyone.
    public static func counts(status: Int) -> Bool {
        (200..<400).contains(status)
    }

    public func record(status: Int, at now: Date = Date()) {
        guard Self.counts(status: status) else { return }
        lock.lock()
        let previous = last
        last = now
        lock.unlock()
        if previous.map({ now.timeIntervalSince($0) >= grace }) ?? true { onArrival() }
    }

    public var lastRequest: Date? {
        lock.lock()
        defer { lock.unlock() }
        return last
    }
}

extension EnergySaverRules {
    /// Whether a surface that allows the CRT refresh sweep may admit its
    /// animation timeline right now. The sweep's own "key window" check says
    /// nothing about being seen (a key window can be fully covered), so the
    /// saver's decision gates admission too: a paused display schedules no
    /// timeline at all. Everything else about the sweep (theme, switch,
    /// Reduce Motion, key state) is unchanged.
    public static func admitsSweep(pausesDisplay: Bool) -> Bool {
        !pausesDisplay
    }
}

/// Defers a display-only refresh that a data publication triggers while the
/// saver pauses the display, and says when to catch up. Pure state: the
/// publisher and the data collection behind it never read this.
public struct PausedRefreshDeferral: Equatable, Sendable {
    public private(set) var hasPendingCatchUp = false

    public init() {}

    /// A publication arrived. True: refresh now. False: paused, remembered.
    public mutating func publication(paused: Bool) -> Bool {
        if paused {
            hasPendingCatchUp = true
            return false
        }
        // A refresh now reads the newest document, so nothing stays pending.
        hasPendingCatchUp = false
        return true
    }

    /// The display pause was re-decided. True: resumed with a missed
    /// publication, so refresh once now.
    public mutating func pauseChanged(paused: Bool) -> Bool {
        guard !paused, hasPendingCatchUp else { return false }
        hasPendingCatchUp = false
        return true
    }
}

/// Notification-driven wiring of `PausedRefreshDeferral` for a view-owned
/// refresh (the analytics chart): `publication` triggers `refresh` while the
/// display runs; while it is paused the publication is only remembered, and
/// the next `EnergySaverRules.displayPauseChangedNotification` that finds the
/// display running runs `refresh` once. Call `stop()` when the view goes away.
@MainActor
public final class PausableRefreshSubscription {
    private var deferral = PausedRefreshDeferral()
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private let isPaused: @MainActor () -> Bool
    private let refresh: @MainActor () -> Void

    public init(publication: Notification.Name,
                center: NotificationCenter = .default,
                isPaused: @escaping @MainActor () -> Bool,
                refresh: @escaping @MainActor () -> Void) {
        self.isPaused = isPaused
        self.refresh = refresh
        // Delivered where it is posted (the main thread for both names); a
        // post from another thread hops to the main actor.
        observers = [
            add(publication, on: center) { $0.handlePublication() },
            add(EnergySaverRules.displayPauseChangedNotification, on: center) { $0.handlePauseChanged() },
        ]
    }

    public var hasPendingCatchUp: Bool { deferral.hasPendingCatchUp }

    public func stop() {
        observers.forEach { $0.center.removeObserver($0.token) }
        observers = []
    }

    private func add(_ name: Notification.Name, on center: NotificationCenter,
                     _ handle: @escaping @MainActor (PausableRefreshSubscription) -> Void) -> (center: NotificationCenter, token: NSObjectProtocol) {
        let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { if let self { handle(self) } }
            } else {
                Task { @MainActor [weak self] in if let self { handle(self) } }
            }
        }
        return (center, token)
    }

    private func handlePublication() {
        if deferral.publication(paused: isPaused()) { refresh() }
    }

    private func handlePauseChanged() {
        if deferral.pauseChanged(paused: isPaused()) { refresh() }
    }
}

extension PausableRefreshSubscription {
    /// #198: the analytics wiring. A publication while the display runs and
    /// the resume catch-up both ask `reads` for a read that starts after the
    /// request, so a read already in flight (it may hold the older document)
    /// is followed by one trailing read instead of winning.
    public convenience init(publication: Notification.Name,
                            center: NotificationCenter = .default,
                            isPaused: @escaping @MainActor () -> Bool,
                            reads: CoalescedRefresh) {
        self.init(publication: publication, center: center, isPaused: isPaused,
                  refresh: { [reads] in Task { await reads.refresh() } })
    }
}

/// #198: one view-owned document read at a time, with no newer request lost.
///
/// `refresh()` asks for a read that STARTS after the call: when a read is
/// already in flight (it may have captured the older document), the request
/// is remembered and one trailing read follows it, however many requests
/// arrived meanwhile. `refreshUnlessLoading()` (the refresh loop's first
/// read) joins the read in flight, or the trailing read already asked for,
/// instead of starting another. Both return once a read covering them has
/// finished, or once the reads stopped for the display pause.
///
/// The object also watches the display pause itself (not the chart's
/// publication subscription, which only exists while the chart is expanded):
/// a read in flight when the pause begins may hold a document older than what
/// is published while paused, so it no longer counts for `refreshUnlessLoading()`.
/// After the pause, the refresh loop's first read starts one new read (or joins
/// the trailing read a request already asked for). This is bookkeeping only; it
/// starts no read and does no work while paused.
///
/// The first read of a request always runs (callers only ask while the
/// display runs). A trailing read runs only while `continues()` says yes (the
/// display is not paused); otherwise it stays pending (`hasPendingRead`) and
/// the next request covers it. Display-only: data collection and publishing
/// never use this.
@MainActor
public final class CoalescedRefresh {
    /// Bumped by every request that needs a read starting after it.
    private var requested: UInt64 = 0
    /// The request generation the newest finished read started at.
    private var covered: UInt64 = 0
    private var waiters: [(generation: UInt64, continuation: CheckedContinuation<Void, Never>)] = []
    private let continues: @MainActor () -> Bool
    private let read: @MainActor () async -> Void
    /// The request generation the read in flight started at, and whether the
    /// display paused after it started (it may hold a document older than a
    /// publication made while paused).
    private var inFlightStarted: UInt64 = 0
    private var inFlightPredatesPause = false
    nonisolated(unsafe) private var pauseObserver: (center: NotificationCenter, token: NSObjectProtocol)?

    public private(set) var isReading = false
    /// Reads started so far, and requests made (tests count them).
    public private(set) var readCount = 0
    public private(set) var requestCount = 0

    public init(center: NotificationCenter = .default,
                continues: @escaping @MainActor () -> Bool = { true },
                read: @escaping @MainActor () async -> Void) {
        self.continues = continues
        self.read = read
        let token = center.addObserver(forName: EnergySaverRules.displayPauseChangedNotification,
                                       object: nil, queue: nil) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.displayPauseChanged() }
            } else {
                Task { @MainActor [weak self] in self?.displayPauseChanged() }
            }
        }
        pauseObserver = (center, token)
    }

    deinit {
        if let pauseObserver { pauseObserver.center.removeObserver(pauseObserver.token) }
    }

    /// The display pause was re-decided. Paused: a read in flight now predates it.
    private func displayPauseChanged() {
        if isReading, !continues() { inFlightPredatesPause = true }
    }

    /// A request no finished read covers yet (paused while one was due).
    public var hasPendingRead: Bool { requested > covered }

    /// A read that starts after this call.
    public func refresh() async {
        requestCount += 1
        requested &+= 1
        await settle(requested)
    }

    /// The read in flight (or the trailing one already due) if there is one,
    /// otherwise a new read. A read in flight that started before the display
    /// paused is not joined: it may hold a document older than a publication
    /// made while paused, so this asks for one read starting after it (shared
    /// with a catch-up request that already did).
    public func refreshUnlessLoading() async {
        requestCount += 1
        if !isReading || (inFlightPredatesPause && requested == inFlightStarted) { requested &+= 1 }
        await settle(requested)
    }

    private func settle(_ generation: UInt64) async {
        guard !isReading else {
            await withCheckedContinuation { waiters.append((generation, $0)) }
            return
        }
        isReading = true
        var first = true
        while requested > covered, first || continues() {
            first = false
            let started = requested
            inFlightStarted = started
            inFlightPredatesPause = false
            readCount += 1
            await read()
            covered = started
            resumeWaiters { $0 <= started }
        }
        isReading = false
        // Paused before a trailing read: the request stays pending; nobody waits on it.
        resumeWaiters { _ in true }
    }

    private func resumeWaiters(_ covered: (UInt64) -> Bool) {
        let ready = waiters.filter { covered($0.generation) }
        waiters.removeAll { covered($0.generation) }
        ready.forEach { $0.continuation.resume() }
    }
}
