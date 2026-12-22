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

    /// #194: never a folder T3 Code manages (anything under `~/.t3`, also
    /// through a link): T3 Code owns those settings. An entry already there
    /// is left as it is.
    public static func mayWriteSettings(claudeFolder: URL, home: URL) -> Bool {
        !T3ProviderFolders.isManagedByT3(claudeFolder, home: home)
    }

    /// #194: the one Claude folder whose `settings.json` may get the status
    /// line (only when it has none), or nil for none at all.
    /// - It is the primary Claude folder, never another one this registry
    ///   reads: a folder T3 Code's settings give an instance is never
    ///   written to while it is not the primary one.
    /// - A primary folder outside `~/.t3`, chosen in Settings or through
    ///   `CLAUDE_CONFIG_DIR`, is the person's own Claude folder, as in
    ///   1.5.38, even when a T3 Code instance also uses it.
    /// - A primary folder under `~/.t3` is never written to.
    public static func statusLineFolder(in registry: SourceRegistry) -> URL? {
        let primary = registry.primary(.claude).root
        return mayWriteSettings(claudeFolder: primary, home: registry.homeURL) ? primary : nil
    }

    /// Decide what to do given the current `statusLine` value from settings.json
    /// (pass `nil` when the key is absent).
    public static func decide(existingStatusLine: [String: Any]?) -> StatusLineDecision {
        guard let existing = existingStatusLine else { return .add }
        let command = (existing["command"] as? String) ?? ""
        return command.contains(hookCommandMarker) ? .alreadyOurs : .keepCustom
    }
}
