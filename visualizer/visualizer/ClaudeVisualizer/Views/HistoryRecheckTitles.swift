import ClaudeVisualizerCore
import Foundation

/// #205 Settings › Storage › Full re-check: the localized choice names.
extension PeerUsageFrozenDays.Recheck {
    var title: String {
        switch self {
        case .weekly: String(localized: "Weekly", bundle: VisualizerLocalization.bundle)
        case .daily: String(localized: "Daily", bundle: VisualizerLocalization.bundle)
        case .off: String(localized: "Off", bundle: VisualizerLocalization.bundle)
        }
    }
}
