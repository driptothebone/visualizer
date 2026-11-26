import ClaudeVisualizerCore
import SwiftUI

/// Per-trigger notification toggles for the dashboard settings panel.
/// Labels are plain English; the setting keys and their behavior are unchanged.
///
/// The page keeps an editable copy of `NotificationManager.shared.settings`
/// (the manager is not observable). A change made from the CLI
/// (`visualizer settings set notifications.…`) posts
/// `SettingsChangeNotice.notificationSettings` and the copy reloads; a
/// toggle here writes only its own field onto the manager's current settings,
/// so it can never put back a value the CLI just changed.
struct NotificationSettingsView: View {
    @State private var settings = NotificationManager.shared.settings

    var body: some View {
        // #65: one collapsed row per kind of alert; the summary says how many
        // are on, so the page reads at a glance and opens where needed.
        SettingsGroup(title: String(localized: "Alerts", bundle: VisualizerLocalization.bundle), note: String(localized: "Native macOS notifications. Open a row to choose which ones you get.", bundle: VisualizerLocalization.bundle)) {
            SettingsDisclosureRow(
                title: String(localized: "Context & cache", bundle: VisualizerLocalization.bundle),
                icon: "memorychip",
                summary: onSummary([settings.contextMilestones, settings.cacheHigh, settings.cacheCritical, settings.cacheVelocity])
            ) {
                toggleRow(String(localized: "Context milestones", bundle: VisualizerLocalization.bundle), detail: String(localized: "Every 100K tokens after 200K", bundle: VisualizerLocalization.bundle), on: \.contextMilestones)
                toggleRow(String(localized: "Large cache", bundle: VisualizerLocalization.bundle), detail: String(localized: "Over 3M tokens", bundle: VisualizerLocalization.bundle), on: \.cacheHigh)
                toggleRow(String(localized: "Very large cache", bundle: VisualizerLocalization.bundle), detail: String(localized: "Over 6M tokens", bundle: VisualizerLocalization.bundle), on: \.cacheCritical)
                toggleRow(String(localized: "Cache growing fast", bundle: VisualizerLocalization.bundle), detail: String(localized: "Over 200K tokens a minute", bundle: VisualizerLocalization.bundle), on: \.cacheVelocity)
            }
            SettingsRowDivider()
            SettingsDisclosureRow(
                title: String(localized: "Usage limits", bundle: VisualizerLocalization.bundle),
                icon: "gauge.with.dots.needle.67percent",
                summary: onSummary([settings.rateLimitFiveHour, settings.rateLimitWeekly, settings.rateLimitFable])
            ) {
                toggleRow(String(localized: "5-hour limit", bundle: VisualizerLocalization.bundle), detail: String(localized: "From 80%", bundle: VisualizerLocalization.bundle), on: \.rateLimitFiveHour)
                toggleRow(String(localized: "Weekly limit", bundle: VisualizerLocalization.bundle), detail: String(localized: "From 80%", bundle: VisualizerLocalization.bundle), on: \.rateLimitWeekly)
                toggleRow(String(localized: "Fable 5 weekly limit", bundle: VisualizerLocalization.bundle), detail: String(localized: "From 80%", bundle: VisualizerLocalization.bundle), on: \.rateLimitFable)
            }
            SettingsRowDivider()
            SettingsDisclosureRow(
                title: String(localized: "When work finishes", bundle: VisualizerLocalization.bundle),
                icon: "checkmark.circle",
                summary: onSummary([settings.claudeTaskCompletion, settings.codexTaskCompletion, settings.hermesTaskCompletion,
                                    settings.accomplished, settings.hookBlocks, settings.sessionDeath])
            ) {
                toggleRow(String(localized: "Claude task done", bundle: VisualizerLocalization.bundle), detail: String(localized: "When a Claude task finishes", bundle: VisualizerLocalization.bundle), on: \.claudeTaskCompletion)
                toggleRow(String(localized: "Codex task done", bundle: VisualizerLocalization.bundle), detail: String(localized: "When a Codex task finishes", bundle: VisualizerLocalization.bundle), on: \.codexTaskCompletion)
                toggleRow(String(localized: "Hermes task done", bundle: VisualizerLocalization.bundle), detail: String(localized: "When a Hermes task finishes", bundle: VisualizerLocalization.bundle), on: \.hermesTaskCompletion)
                toggleRow(String(localized: "Accomplished", bundle: VisualizerLocalization.bundle), detail: String(localized: "A goal or task list is completed", bundle: VisualizerLocalization.bundle), on: \.accomplished)
                toggleRow(String(localized: "Blocked by a safety hook", bundle: VisualizerLocalization.bundle), detail: String(localized: "A hook stopped a command", bundle: VisualizerLocalization.bundle), on: \.hookBlocks)
                toggleRow(String(localized: "Session closed", bundle: VisualizerLocalization.bundle), detail: String(localized: "A session ends", bundle: VisualizerLocalization.bundle), on: \.sessionDeath)
            }
        }
        // The CLI changed a toggle: show it, and keep editing from it.
        .onReceive(NotificationCenter.default.publisher(for: SettingsChangeNotice.notificationSettings)) { _ in
            settings = NotificationManager.shared.settings
        }
    }

    /// "All on", "2 of 4 on", "All off".
    private func onSummary(_ flags: [Bool]) -> String {
        let on = flags.filter { $0 }.count
        if on == flags.count { return "All on" }
        if on == 0 { return "All off" }
        return "\(on) of \(flags.count) on"
    }

    /// One switch. Flipping it changes only `field`, on the manager's current
    /// settings, then saves those and shows them.
    private func toggleRow(_ label: String, detail: String, on field: WritableKeyPath<NotificationSettings, Bool>) -> some View {
        SettingsSwitchRow(title: label, detail: detail, isOn: Binding(
            get: { settings[keyPath: field] },
            set: { on in
                var current = NotificationManager.shared.settings
                current[keyPath: field] = on
                NotificationManager.shared.settings = current
                current.save()
                settings = current
            }
        ))
    }
}
