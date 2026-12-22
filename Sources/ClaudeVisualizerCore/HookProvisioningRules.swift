import Foundation

/// Pure decision for whether/how to wire the rate-limit statusLine hook into
/// the user's `~/.claude/settings.json`. Kept separate from the app's
/// filesystem-touching `HookProvisioner` so the non-destructive policy can be
/// regression-tested without writing to disk.
///
/// `statusLine` allows only one command, so the policy is strict:
/// - no statusLine configured  → add ours,
/// - statusLine already ours    → no-op,
/// - a different statusLine set  → keep the user's; never overwrite it.
public enum HookProvisioningRules {
    /// Substring that identifies our capture hook in a statusLine command.
    public static let hookCommandMarker = "capture-rates.sh"

    public enum StatusLineDecision: Equatable {
        case add          // no statusLine present → add ours
        case alreadyOurs  // statusLine already points at the capture hook
        case keepCustom   // a different statusLine is configured → leave it
    }

    /// #194: the status line goes only into the primary Claude folder, and
    /// never into a folder T3 Code manages (anything under `~/.t3`), even
    /// when that is the primary folder: T3 Code owns those settings. An
    /// entry already there is left as it is.
    public static func mayWriteSettings(claudeFolder: URL, home: URL) -> Bool {
        !T3ProviderFolders.isManagedByT3(claudeFolder, home: home)
    }

    /// Decide what to do given the current `statusLine` value from settings.json
    /// (pass `nil` when the key is absent).
    public static func decide(existingStatusLine: [String: Any]?) -> StatusLineDecision {
        guard let existing = existingStatusLine else { return .add }
        let command = (existing["command"] as? String) ?? ""
        return command.contains(hookCommandMarker) ? .alreadyOurs : .keepCustom
    }
}
