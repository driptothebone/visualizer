import Foundation

/// A tool's OWN lifecycle for a session, where its source records one (issue
/// #11: T3 Code's Antigravity threads). It rides beside the roster `status`
/// (working / available / dead / unknown), which every older consumer keeps
/// reading unchanged: a thread waiting on an approval, one whose run
/// completed, one that failed and an idle one are all `available`, and only
/// this value tells them apart.
///
/// On the wire it is the optional `lifecycle` key of a session row: the
/// collector writes it, `NetworkStateProjection` passes only these raw values,
/// and `PeerSession` decodes anything else as absent.
public enum SessionLifecycle: String, CaseIterable, Equatable, Sendable {
    case working, waiting, finished, failed, ended, idle

    /// The English label (also its localization key).
    public var label: String {
        switch self {
        case .working: return "Working"
        case .waiting: return "Waiting for you"
        case .finished: return "Completed"
        case .failed: return "Failed"
        case .ended: return "Ended"
        case .idle: return "Idle"
        }
    }

    /// The label that replaces a row's plain "Available", or nil when the
    /// lifecycle adds nothing the status does not already say. Only a row
    /// the status calls available with no agents of its own at work is
    /// refined: dead stays "Ended", working stays "Working", and an unknown
    /// status is never turned into a lifecycle claim.
    public static func availabilityLabel(status: String?, operationalState: String?, lifecycle: SessionLifecycle?) -> String? {
        guard let lifecycle,
              status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "available" else { return nil }
        if let operational = operationalState?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !operational.isEmpty, operational != "free" { return nil }
        switch lifecycle {
        case .waiting, .finished, .failed, .idle: return lifecycle.label
        case .working, .ended: return nil
        }
    }

    /// True for a row its own tool reported as ended (T3 writes `stopped`
    /// when a session is released normally): roster status exactly `dead`
    /// AND lifecycle exactly `ended`. Such a row is LISTED as Ended, but it is
    /// never live: its status stays `dead`, so every count, total and live
    /// consumer that reads the status (or `ExternalStateRules.liveRows`)
    /// leaves it out, on this build and on older ones. A dead row without that
    /// claim (any other tool's tombstone) is still dropped as before.
    public static func reportsEnded(status: String?, lifecycle: String?) -> Bool {
        status == "dead" && lifecycle == SessionLifecycle.ended.rawValue
    }
}
