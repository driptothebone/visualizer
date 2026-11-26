import Foundation

/// Shared navigation state for coordinating between popover and dashboard window.
/// When a badge or overview item is clicked in the popover, this state is set
/// and the dashboard window opens, auto-expanding the target session + section.
@Observable
class NavigationState {
    var targetSessionId: String?
    var targetSection: String?  // "hooks", "agents", "turns", "cache", "tools"
    /// The popover's gear asked for Settings: the dashboard opens (or comes
    /// forward) on its Settings view and clears this.
    var settingsRequested = false

    func navigate(to sessionId: String, section: String) {
        targetSessionId = sessionId
        targetSection = section
    }

    func requestSettings() {
        settingsRequested = true
    }

    /// True once per request; the dashboard calls it when it appears and when
    /// a request arrives while it is already open.
    func takeSettingsRequest() -> Bool {
        guard settingsRequested else { return false }
        settingsRequested = false
        return true
    }

    func clear() {
        targetSessionId = nil
        targetSection = nil
    }
}
