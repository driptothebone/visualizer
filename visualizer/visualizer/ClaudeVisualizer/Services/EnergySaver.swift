import AppKit
import Observation
import ClaudeVisualizerCore

/// #194 Energy saver: the app's one copy of Core's `EnergySaverGate`.
///
/// Inputs: the owner's switch (Settings and `energy.saver`), macOS Low Power
/// Mode, which surfaces are on screen (`EnergySaverWindowReader`, the
/// menu-bar panel's `MenuBarPanelCloser`) and web-dashboard requests
/// (`webClients`, handed to the dashboard listener).
///
/// Output: `pausesDisplay`, read only by display work: `SessionDisplayClock`
/// (every live clock, deadline clock, sort and count leaf), the dashboard's
/// analytics refresh loop, the self-hosted names refresh loop and Blob World
/// (through `displayPauseChangedNotification`). Nothing that collects data
/// reads it. With the switch off and Low Power Mode off it never turns true
/// and nothing is scheduled: today's behaviour.
@MainActor
@Observable
final class EnergySaver {
    static let shared = EnergySaver()

    /// Changes only when the decision flips, so a clock leaf re-evaluates at
    /// most once per look or pause.
    private(set) var pausesDisplay: Bool
    /// The owner's switch, for Settings and the CLI.
    private(set) var settingOn: Bool
    /// Shown in Settings: the saver works while this is on, switch or not.
    private(set) var lowPowerMode: Bool

    @ObservationIgnored private let gate: EnergySaverGate
    /// Recorded by the web-dashboard listener on its own threads.
    @ObservationIgnored let webClients: DashboardClientActivity
    @ObservationIgnored private var recheck: Task<Void, Never>?
    @ObservationIgnored private var powerObserver: NSObjectProtocol?

    private init(defaults: UserDefaults = .standard) {
        let on = defaults.object(forKey: EnergySaverRules.defaultsKey) as? Bool ?? EnergySaverRules.enabledByDefault
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let gate = EnergySaverGate(state: EnergySaverState(settingOn: on, lowPowerMode: lowPower), now: Date())
        self.gate = gate
        settingOn = on
        lowPowerMode = lowPower
        pausesDisplay = gate.pausesDisplay
        // A client that starts reading after a quiet spell: decide again now.
        webClients = DashboardClientActivity(onArrival: {
            Task { @MainActor in EnergySaver.shared.refresh() }
        })
        powerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                EnergySaver.shared.setLowPowerMode(ProcessInfo.processInfo.isLowPowerModeEnabled)
            }
        }
    }

    /// Settings › Display › Energy saver and `visualizer settings set energy.saver`.
    func setSettingOn(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: EnergySaverRules.defaultsKey)
        if settingOn != on { settingOn = on }
        apply { $0.settingOn = on }
    }

    func setVisible(_ surface: EnergySaverSurface, _ visible: Bool) {
        apply { state in
            if visible { state.visibleSurfaces.insert(surface) } else { state.visibleSurfaces.remove(surface) }
        }
    }

    /// Decide again with the latest web-client time (an arrival, a grace end).
    func refresh() {
        apply { _ in }
    }

    private func setLowPowerMode(_ on: Bool) {
        if lowPowerMode != on { lowPowerMode = on }
        apply { $0.lowPowerMode = on }
    }

    private func apply(_ change: (inout EnergySaverState) -> Void) {
        let now = Date()
        let lastRequest = webClients.lastRequest
        let flipped = gate.update(at: now) { state in
            change(&state)
            state.lastWebClientRequest = lastRequest
        }
        if flipped {
            pausesDisplay = gate.pausesDisplay
            NotificationCenter.default.post(name: EnergySaverRules.displayPauseChangedNotification, object: nil)
        }
        scheduleRecheck(after: now)
    }

    /// One sleep, only while a web client's grace can end the look.
    private func scheduleRecheck(after now: Date) {
        recheck?.cancel()
        recheck = nil
        guard let at = gate.nextCheck(after: now) else { return }
        recheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, at.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }
}
