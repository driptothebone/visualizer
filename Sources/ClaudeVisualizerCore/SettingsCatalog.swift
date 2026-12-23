#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Every user setting the Settings window and dashboard controls change, as
/// data (agent-cli lane). `visualizer settings list --json` prints this with
/// the current values, so an agent can learn the app without the docs. The app
/// binds each id to the object that owns the setting; nothing here stores a
/// value.
public enum SettingValue: Equatable, Sendable {
    case bool(Bool)
    case string(String)
    case list([String])

    /// JSON form: true/false, a string, or an array of strings.
    public var json: Any {
        switch self {
        case .bool(let value): return value
        case .string(let value): return value
        case .list(let value): return value
        }
    }

    /// The form a person types back into `settings set`.
    public var text: String {
        switch self {
        case .bool(let value): return value ? "on" : "off"
        case .string(let value): return value
        case .list(let value): return value.joined(separator: ",")
        }
    }
}

public struct SettingSpec: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case bool
        case enumeration([String])
        /// HH:MM, 24-hour.
        case time
        /// An ordered list drawn from these values, comma-separated when typed.
        case orderedList([String])
        case projectAssignments
        case lanAddress
        case tailscaleAddress
        /// Free text of at most `PeerMachineName.maximumLength` characters
        /// (a machine's display name). Empty clears it.
        case text
        /// A folder on this Mac: absolute, or `~/…`. Empty puts back the
        /// tool's own detection.
        case folder

        public var typeName: String {
            switch self {
            case .bool: return "bool"
            case .enumeration: return "enum"
            case .time: return "time"
            case .projectAssignments: return "project-assignments"
            case .orderedList: return "list"
            case .lanAddress: return "ip-address"
            case .tailscaleAddress: return "ip-address"
            case .text: return "text"
            case .folder: return "folder"
            }
        }

        public var allowed: [String]? {
            switch self {
            case .bool: return ["on", "off"]
            case .enumeration(let values), .orderedList(let values): return values
            default: return nil
            }
        }
    }

    public let id: String
    public let page: String
    public let title: String
    public let description: String
    public let kind: Kind
    public let defaultValue: SettingValue

    public init(_ id: String, page: String, _ title: String, _ description: String, _ kind: Kind, default value: SettingValue) {
        self.id = id
        self.page = page
        self.title = LocalMachineWording.adapt(title)
        self.description = LocalMachineWording.adapt(description)
        self.kind = kind
        self.defaultValue = value
    }
}

public enum SettingsCatalog {
    /// Ids never contain a fragment the public privacy scan treats as private
    /// (`ReadOnlyPrivacyRules.forbiddenValueFragments`: a dot before a tool's home
    /// folder name, or a key-prefix shape that also hides inside some English
    /// words), so docs, fixtures and tests can spell every id freely.
    public static let pages = ["display", "providers", "notifications", "network", "pricing", "projects", "sources"]

    public static let sections = ["overview", "claude", "codex", "otherPlans", "hermes", "opencode", "antigravity", "blobWorld", "analytics", "usageReports"]
    static let modes = ["auto", "show", "hide"]

    private static func display(_ id: String, _ title: String, _ description: String, _ kind: SettingSpec.Kind, _ value: SettingValue) -> SettingSpec {
        SettingSpec("display." + id, page: "display", title, description, kind, default: value)
    }

    private static func notification(_ id: String, _ title: String) -> SettingSpec {
        SettingSpec("notifications." + id, page: "notifications", title, "Send a macOS notification: \(title.lowercased()).", .bool, default: .bool(true))
    }

    private static func network(_ id: String, _ title: String, _ description: String, _ kind: SettingSpec.Kind = .bool, _ value: SettingValue = .bool(false)) -> SettingSpec {
        SettingSpec("network" + (id.isEmpty ? "" : "." + id), page: "network", title, description, kind, default: value)
    }

    public static let all: [SettingSpec] = {
        var specs: [SettingSpec] = [
            SettingSpec("projects.assignments", page: "projects", "Hermes project assignments",
                        "Comma-separated profile=project assignments; empty clears all. Real Git cwd wins. Applies to history and named peers.", .projectAssignments, default: .string("")),
            display("theme", "Theme", "Retro CRT or the standard macOS look, for the dashboard and the menu-bar panel.",
                    .enumeration(["standard", "retro"]), .string("retro")),
            display("accent-colour", "Accent colour", "Standard theme only: app tints switches, buttons and pickers in Visualizer's purple; system follows the accent in System Settings.",
                    .enumeration(["app", "system"]), .string("app")),
            display("crt-sweep", "CRT refresh sweep", "Retro CRT only: a slow scan band drifts down the dashboard. Always off while Reduce Motion is on.",
                    .bool, .bool(true)),
            display("menu-bar-icon-colour", "Colour menu-bar icon", "Purple menu-bar icon (on) or one the menu bar tints (off).",
                    .bool, .bool(true)),
            display("show-in-dock", "Show in Dock", "Keep visualizer in the Dock (off: only while one of its windows is open). Independent of menu-bar visibility; both may be off.",
                    .bool, .bool(false)),
            display("show-in-menu-bar", "Show in menu bar", "Show the menu-bar icon. Independent of Dock visibility; both may be off.",
                    .bool, .bool(true)),
            display("layout", "Dashboard layout", "byProvider: each provider with its own limits. limitsFirst: all limits in one block on top.",
                    .enumeration(["byProvider", "limitsFirst"]), .string("byProvider")),
            display("compact", "Compact dashboard", "The dense dashboard with one-line session rows.", .bool, .bool(false)),
            display("overview", "Dashboard overview", "follow: the one-line overview in compact mode, the full panel in detailed mode. alwaysLarge: the full panel in both; session rows still follow display.compact.",
                    .enumeration(["follow", "alwaysLarge"]), .string("follow")),
            display("blob-world-hide-idle", "Blob World: hide idle", "Show only working and available blobs.", .bool, .bool(true)),
            display("blob-world-hide-names", "Blob World: hide names", "Hide the name labels under blobs.", .bool, .bool(false)),
            display("section-order", "Section order", "Dashboard sections from top to bottom. Missing sections keep their default place after the ones listed.",
                    .orderedList(sections), .list(sections)),
        ]
        let sectionTitles = ["overview": "Overview", "claude": "Claude", "codex": "Codex", "otherPlans": "Other plans",
                             "hermes": "Hermes", "opencode": "OpenCode", "antigravity": "Antigravity", "blobWorld": "Blob World", "analytics": "Analytics",
                             "usageReports": "Usage reports"]
        for section in sections {
            specs.append(display("section-" + section, "Section: \(sectionTitles[section] ?? section)",
                                 "auto shows it when it has something to show; show keeps it visible; hide removes it.",
                                 .enumeration(modes), .string("auto")))
        }
        specs += [
            display("limit-bar-claude-five-hour", "Claude 5-hour bar", "Show Claude's 5-hour limit bar (always shown from 80%).", .bool, .bool(true)),
            display("limit-bar-claude-weekly", "Claude weekly bar", "Show Claude's weekly limit bar (always shown from 80%).", .bool, .bool(true)),
            display("limit-bar-claude-fable", "Claude Fable · weekly bar", "Show the Fable · weekly bar (always shown from 80%).", .bool, .bool(true)),
            display("limit-bar-codex-five-hour", "Codex 5-hour bar", "Show Codex's 5-hour limit bar (always shown from 80%).", .bool, .bool(false)),
            display("limit-bar-codex-weekly", "Codex weekly bar", "Show Codex's weekly limit bar (always shown from 80%).", .bool, .bool(true)),
            display("limit-bar-nous", "Nous Portal usage-window bars", "Show Nous Portal's usage-window limit bars.", .bool, .bool(true)),
            // #194: on the Display page; the id is the owner's spelling
            // (`EnergySaverRules.settingID`, a literal here for the docs test).
            SettingSpec("energy.saver", page: "display", "Energy saver",
                        "Stop live clocks and animations while no visualizer window, menu-bar panel or web dashboard is open. Data collection and notifications keep running. Always on while macOS Low Power Mode is on.",
                        .bool, default: .bool(EnergySaverRules.enabledByDefault)),
            SettingSpec("providers.glm-limits", page: "providers", "GLM Coding Plan limits",
                        "Read GLM limits with the key already in OpenCode (one request every 15 minutes). Turning it on the first time needs --accept-disclosure.",
                        .bool, default: .bool(false)),
            SettingSpec("providers.kimi-limits", page: "providers", "Kimi Code limits",
                        "Read Kimi limits with the key already in OpenCode (one request every 15 minutes). Turning it on the first time needs --accept-disclosure.",
                        .bool, default: .bool(false)),
            notification("context-milestones", "Context milestones"),
            notification("cache-high", "Large cache"),
            notification("cache-critical", "Very large cache"),
            notification("cache-velocity", "Cache growing fast"),
            notification("limit-five-hour", "5-hour limit"),
            notification("limit-weekly", "Weekly limit"),
            notification("limit-fable", "Fable · weekly"),
            notification("done-claude", "Claude task done"),
            notification("done-codex", "Codex task done"),
            notification("done-hermes", "Hermes task done"),
            notification("accomplished", "Accomplished"),
            notification("hook-blocks", "Blocked by a safety hook"),
            notification("session-closed", "Session closed"),
            network("dashboard", "Web dashboard", "Serve the dashboard to a browser on this Mac at 127.0.0.1:8077."),
            network("dashboard.lan", "Web dashboard on the local network", "Also serve read-only pages on this Mac's local-network address. No key by default on new setups; traffic is unencrypted HTTP."),
            network("dashboard.lan-require-key", "Require approved device/key on LAN", "Require a dashboard-scoped key on the local network. Existing protected setups stay protected."),
            network("other-mac.lan-require-key", "Require approved device/key on LAN", "Require a peer-scoped key on the local network. Existing protected setups stay protected."),
            network("other-mac.tailscale-require-key", "Require approved device/key on Tailscale", "Require a peer-scoped key on Tailscale. Existing protected setups stay protected."),
            network("dashboard.tailscale", "Web dashboard on Tailscale", "Also serve it on this Mac's Tailscale interface. No key needed by default; trusts devices allowed by your tailnet."),
            network("dashboard.tailscale-require-key", "Require a key on Tailscale too", "Require a dashboard key as well as Tailscale access. Turn on if you share your tailnet."),
            network("other-mac", "Other machines", "Show other machines' sessions here and share this Mac's with them."),
            network("other-mac.name", "First machine's display name",
                    "Shown on this Mac next to that machine's sessions and limits. Up to 32 characters. Empty shows the name a Linux collector reports, else Other machine.",
                    .text, .string("")),
            network("other-mac.lan-address", "First machine's local-network IP", "An IP address, not a name. Empty clears it.", .lanAddress, .string("")),
            network("other-mac.tailscale-address", "First machine's Tailscale IP", "An IP address, not a name. Empty clears it.", .tailscaleAddress, .string("")),
            network("other-mac.share-lan", "Share this Mac over the local network", "Let other machines read this Mac over the local network. Optional peer-scoped key; unencrypted HTTP."),
            network("other-mac.share-tailscale", "Share this Mac over Tailscale", "Let other machines read this Mac over Tailscale. Optional peer-scoped key."),
            SettingSpec("peer.share-names", page: "network", "Share profile and project names with other machines",
                        "Include verified project names and Hermes profile names in shared usage, including repositories used by Hermes tools. Session and event IDs stay pseudonymized. Network access is unchanged.", .bool, default: .bool(false)),
            network("other-mac.share-session-names", "Share session names", "Share privacy-filtered session labels with other machines. Off keeps generic provider labels; does not enable network access."),
            network("blob-world", "Blob World", "Run the Blob World scene on this Mac (127.0.0.1:7777, never on a network)."),
            network("blob-world.other-mac-blobs", "Other machines' blobs", "Also show other machines' sessions as blobs.", .bool, .bool(true)),
            network("require-key-on-this-mac", "Require a key from this Mac too",
                    "Ask for a key on this Mac's own loopback address too (web dashboard, Other machines). Not a wall against software running as you."),
            SettingSpec("sources.folder-claude", page: "sources", "Claude data folder",
                        "The folder visualizer reads Claude's data from (read only). Empty puts back detection: the tool's environment setting, then its usual folder. Takes effect after visualizer restarts.",
                        .folder, default: .string("")),
            SettingSpec("sources.folder-codex", page: "sources", "Codex data folder",
                        "The folder visualizer reads Codex's data from (read only). Empty puts back detection: the tool's environment setting, then its usual folder. Takes effect after visualizer restarts.",
                        .folder, default: .string("")),
            SettingSpec("sources.folder-hermes", page: "sources", "Hermes data folder",
                        "The folder visualizer reads Hermes's data from (read only). Empty puts back detection: the tool's environment setting, then its usual folder. Takes effect after visualizer restarts.",
                        .folder, default: .string("")),
            SettingSpec("sources.folder-opencode", page: "sources", "OpenCode data folder",
                        "The folder visualizer reads OpenCode's data from (read only). Empty puts back detection: the tool's environment setting, then its usual folder. Takes effect after visualizer restarts.",
                        .folder, default: .string("")),
            SettingSpec("pricing.flag-unpriced", page: "pricing", "Flag models without a verified price", "List models that have no verified price.", .bool, default: .bool(true)),
            SettingSpec("pricing.catalog-source", page: "pricing", "Compare with models.dev",
                        "off, local (OpenCode's cached copy) or download (models.dev, at most every 14 days).",
                        .enumeration(["off", "local", "download"]), default: .string("local")),
            SettingSpec("pricing.notify", page: "pricing", "Notify about new price flags", "Show a notification when a new flag appears.", .bool, default: .bool(false)),
            // #205: on the projects page (the usage-history settings); the id
            // is the owner's spelling (`PeerUsageFrozenDays.Recheck`; literals
            // here for the docs test, pinned equal to its cases).
            SettingSpec("history.recheck", page: "projects", "Usage history re-check",
                        "How often the usage shared with other machines is rebuilt from the whole history and compared, logging any difference: weekly, daily or off. Finished days are otherwise reused. visualizer history recheck runs one now. Shown under Settings → Storage.",
                        .enumeration(["weekly", "daily", "off"]), default: .string("weekly")),
        ]
        return specs
    }()

    public static func spec(_ id: String) -> SettingSpec? {
        all.first { $0.id == id }
    }

    /// Parses what a person typed for one setting. Validation lives here, in
    /// Core, so the CLI's tests and the app agree on what is accepted.
    public static func parse(_ text: String, for spec: SettingSpec) -> Result<SettingValue, ControlFailure> {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        func invalid(_ expectation: String) -> Result<SettingValue, ControlFailure> {
            .failure(.usage("invalid_value", "\(spec.id) takes \(expectation); got \"\(raw.prefix(80))\"."))
        }
        switch spec.kind {
        case .bool:
            switch raw.lowercased() {
            case "on", "true", "yes", "1": return .success(.bool(true))
            case "off", "false", "no", "0": return .success(.bool(false))
            default: return invalid("on or off")
            }
        case .enumeration(let values):
            if let match = values.first(where: { $0.lowercased() == raw.lowercased() }) { return .success(.string(match)) }
            return invalid(values.joined(separator: ", "))
        case .time:
            let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
            // Digits only: `Int` alone also takes a sign and extra zeros, so
            // "+8:00", "12:+5" and "008:00" used to pass as times.
            func digits(_ part: Substring, _ counts: ClosedRange<Int>) -> Bool {
                counts.contains(part.utf8.count) && part.utf8.allSatisfy { (0x30...0x39).contains($0) }
            }
            guard parts.count == 2, digits(parts[0], 1...2), digits(parts[1], 2...2),
                  let hour = Int(parts[0]), let minute = Int(parts[1]),
                  (0...23).contains(hour), (0...59).contains(minute) else { return invalid("a time as HH:MM") }
            return .success(.string(String(format: "%02d:%02d", hour, minute)))
        case .orderedList(let values):
            let items = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            var seen = Set<String>()
            var result: [String] = []
            for item in items {
                guard let match = values.first(where: { $0.lowercased() == item.lowercased() }) else {
                    return invalid("a comma-separated list of: \(values.joined(separator: ", "))")
                }
                guard seen.insert(match).inserted else { return invalid("each value at most once") }
                result.append(match)
            }
            guard !result.isEmpty else { return invalid("at least one value") }
            for value in values where !seen.contains(value) { result.append(value) }
            return .success(.list(result))
        case .projectAssignments:
            guard let values = UsageProjectAssignments.parse(raw) else { return invalid("comma-separated profile=project safe names (or an empty string)") }
            return .success(.string(UsageProjectAssignments.text(values)))
        case .text:
            if raw.isEmpty { return .success(.string("")) }
            guard raw.count <= PeerMachineName.maximumLength, let name = PeerMachineName.sanitized(raw), name == raw else {
                return invalid("a name of at most \(PeerMachineName.maximumLength) characters without control characters (or an empty string)")
            }
            return .success(.string(name))
        case .folder:
            if raw.isEmpty { return .success(.string("")) }
            guard SourceFolderSettings.isPlausible(raw) else {
                return invalid("a folder on this Mac as an absolute path or ~/path (or an empty string)")
            }
            return .success(.string(raw))
        case .lanAddress:
            if raw.isEmpty { return .success(.string("")) }
            let address = bracketedIfBareIPv6(raw)
            guard !PeerRules.addressCandidates(lan: address, tailscale: "").isEmpty else {
                return invalid("a local-network IP address (10.x, 172.16-31.x, 192.168.x or an fc00::/7 address)")
            }
            return .success(.string(address))
        case .tailscaleAddress:
            if raw.isEmpty { return .success(.string("")) }
            let address = bracketedIfBareIPv6(raw)
            guard !PeerRules.addressCandidates(lan: "", tailscale: address).isEmpty else {
                return invalid("a Tailscale IP address (100.64.0.0/10 or fd7a:115c:a1e0::/48)")
            }
            return .success(.string(address))
        }
    }

    /// The Other Mac's address field (`PeerRules`) reads an IPv6 address only
    /// in brackets: bare, "fd7a:115c:a1e0::1" parses as host "fd7a" plus a
    /// port. The refusals above name those very ranges, so a bare literal is
    /// bracketed here — and stored bracketed, the form the app connects with.
    static func bracketedIfBareIPv6(_ raw: String) -> String {
        guard raw.contains(":"), !raw.hasPrefix("[") else { return raw }
        var address = in6_addr()
        guard raw.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return raw }
        return "[" + raw + "]"
    }

    /// One row of `settings list` / `settings get`.
    public static func describe(_ spec: SettingSpec, value: SettingValue?) -> [String: Any] {
        var row: [String: Any] = [
            "id": spec.id, "page": spec.page, "title": spec.title, "description": spec.description,
            "type": spec.kind.typeName, "default": spec.defaultValue.json,
            "value": value?.json ?? NSNull(), "live": true,
        ]
        if let allowed = spec.kind.allowed { row["allowed"] = allowed }
        return row
    }
}
