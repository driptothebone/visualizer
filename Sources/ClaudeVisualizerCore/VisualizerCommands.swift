import Foundation

/// The `visualizer` command table (agent-cli lane): one list that the parser,
/// `--help`, the app's control router, the docs check and the tests all read,
/// so a command cannot exist in one place and be missing in another.
public struct CLIArgumentSpec: Equatable, Sendable {
    public let name: String
    public let summary: String
    public let required: Bool
    public let choices: [String]?

    public init(_ name: String, _ summary: String, required: Bool = true, choices: [String]? = nil) {
        self.name = name
        self.summary = LocalMachineWording.adapt(summary)
        self.required = required
        self.choices = choices
    }
}

public struct CLIOptionSpec: Equatable, Sendable {
    /// Without the leading `--`.
    public let name: String
    /// nil for a bare flag (`--all`).
    public let valueName: String?
    public let repeatable: Bool
    public let summary: String
    public let choices: [String]?
    /// Older spellings that still work, without the leading `--`
    /// (`other-mac` for `other-machines`, #138). The parser files them under
    /// `name`, so the app only ever sees the current one.
    public let aliases: [String]

    /// The key the app's router receives the option under: the oldest
    /// spelling when there is one (`other-mac` for `other-machines`, #138), so
    /// an app that predates the rename still reads it. The router accepts the
    /// current name too.
    public var requestName: String { aliases.first ?? name }

    public init(_ name: String, value: String? = nil, repeatable: Bool = false, _ summary: String, choices: [String]? = nil,
                aliases: [String] = []) {
        self.name = name
        self.valueName = value
        self.repeatable = repeatable
        self.summary = LocalMachineWording.adapt(summary)
        self.choices = choices
        self.aliases = aliases
    }

    /// The option's own name or one of its older spellings.
    public func answers(to name: String) -> Bool {
        self.name == name || aliases.contains(name)
    }
}

public struct CLICommandSpec: Equatable, Sendable {
    public enum Group: String, CaseIterable, Sendable {
        case read = "Read"
        case settings = "Settings"
        case network = "Network"
        // #138: any number of machines, macOS or Linux. The case keeps its
        // name; only the heading a person reads changed.
        case otherMac = "Other machines"
        case keys = "Keys"
        case providers = "Providers"
        case data = "Usage data and backups"
        case app = "App"
    }

    /// The control-channel command the app routes (`keys.create`).
    public let id: String
    /// The words a person types (`keys create`).
    public let words: [String]
    /// Other spellings of the same words (`keys` for `keys list`).
    public let aliases: [[String]]
    public let group: Group
    public let summary: String
    public let arguments: [CLIArgumentSpec]
    public let options: [CLIOptionSpec]
    /// Arguments the words imply (`network dashboard on` → id/value).
    public let fixedArgs: [String: String]
    /// Needs `--yes` (or an interactive confirmation).
    public let destructive: Bool
    /// Hands out or accepts a secret, or grants access (#192): needs `--yes`
    /// every time, never a typed confirmation, so an agent always checks with
    /// the person first. Network switches that open access are decided per
    /// value by `AppControlGate.sharesSecretOrGrantsAccess`.
    public let sharesSecret: Bool
    /// Reads a secret from standard input (or `--from-file`), never argv.
    public let secretFromStdin: Bool
    /// Runs in the CLI alone; the app need not be running.
    public let clientOnly: Bool
    public let example: String?

    public init(_ id: String, _ words: [String], aliases: [[String]] = [], group: Group, _ summary: String,
                arguments: [CLIArgumentSpec] = [], options: [CLIOptionSpec] = [], fixedArgs: [String: String] = [:],
                destructive: Bool = false, sharesSecret: Bool = false, secretFromStdin: Bool = false,
                clientOnly: Bool = false, example: String? = nil) {
        self.id = id
        self.words = words
        self.aliases = aliases
        self.group = group
        self.summary = LocalMachineWording.adapt(summary)
        self.arguments = arguments
        self.options = options
        self.fixedArgs = fixedArgs
        self.destructive = destructive
        self.sharesSecret = sharesSecret
        self.secretFromStdin = secretFromStdin
        self.clientOnly = clientOnly
        self.example = example
    }

    public var displayName: String { words.joined(separator: " ") }
}

public enum VisualizerCommands {
    public static let programName = "visualizer"
    /// The schema tag on every `--json` document.
    public static let jsonSchema = "visualizer-cli/1"
    public static let onOff = ["on", "off"]

    static let usageFilterOptions: [CLIOptionSpec] = [
        CLIOptionSpec("grain", value: "day|week", "Period size (required)", choices: ["day", "week"]),
        CLIOptionSpec("from", value: "KEY", "First period, for example 2026-09-01 (required)"),
        CLIOptionSpec("to", value: "KEY", "Last period (required)"),
        CLIOptionSpec("source", value: "S", repeatable: true, "Measurement source (required, repeatable)"),
        CLIOptionSpec("group", value: "DIM", repeatable: true, "Group by day, week, machine, harness, provider, model, billing_class, quality or session (up to 4)"),
        CLIOptionSpec("billing", value: "CLASS", "Only this billing class"),
        CLIOptionSpec("harness", value: "H", "Only this tool"),
        CLIOptionSpec("provider", value: "P", "Only this provider"),
        CLIOptionSpec("model", value: "M", "Only this model"),
        CLIOptionSpec("quality", value: "Q", "Only this measurement quality"),
        CLIOptionSpec("page-size", value: "N", "Rows per page, 1-500"),
        CLIOptionSpec("cursor", value: "TOKEN", "Next page from a previous answer"),
    ]

    static let seriesOptions: [CLIOptionSpec] = [
        CLIOptionSpec("grain", value: "day|week|month", "Point size", choices: ["day", "week", "month"]),
        CLIOptionSpec("from", value: "KEY", "First period"),
        CLIOptionSpec("to", value: "KEY", "Last period"),
        CLIOptionSpec("last", value: "N", "The last N periods instead of --from/--to"),
        CLIOptionSpec("group", value: "DIM", "One of harness, provider, model, billing_class, machine"),
        CLIOptionSpec("billing", value: "CLASS", "Only this billing class"),
        CLIOptionSpec("harness", value: "H", "Only this tool"),
        CLIOptionSpec("source", value: "S", repeatable: true, "Measurement source (repeatable)"),
    ]

    static func networkSwitch(_ id: String, _ words: [String], _ setting: String, _ summary: String,
                              aliases: [[String]] = []) -> CLICommandSpec {
        CLICommandSpec(id, words, aliases: aliases, group: .network, summary,
                       arguments: [CLIArgumentSpec("value", "on or off", choices: onOff)],
                       fixedArgs: ["id": setting], example: "\(programName) \(words.joined(separator: " ")) on")
    }

    public static let all: [CLICommandSpec] = [
        // MARK: Read
        CLICommandSpec("status", ["status"], group: .read,
                       "Overview: sessions, limits, balances, listeners, keys and recent usage",
                       example: "visualizer status"),
        CLICommandSpec("sessions.list", ["sessions"], group: .read,
                       "Live sessions: working or available, tool, project, agents running",
                       options: [CLIOptionSpec("all", "Include ended sessions"),
                                 CLIOptionSpec("other-machines", "Include the sessions of the machines this Mac views",
                                               aliases: ["other-mac"])],
                       example: "visualizer sessions --json"),
        CLICommandSpec("usage", ["usage"], group: .read, "Usage groups for an explicit period and source",
                       options: usageFilterOptions,
                       example: "visualizer usage --grain day --from 2026-09-01 --to 2026-09-07 --source claude-code.transcript_usage.v1 --group model"),
        CLICommandSpec("series", ["series"], group: .read, "Usage over time",
                       options: seriesOptions, example: "visualizer series --grain day --last 7 --group provider"),
        CLICommandSpec("limits", ["limits"], group: .read, "Plan limits and capacity readings"),
        CLICommandSpec("balances", ["balances"], group: .read, "Prepaid provider balances"),
        CLICommandSpec("pricing", ["pricing"], group: .read, "Price-list checks: models without a verified price"),
        CLICommandSpec("reports.list", ["reports", "list"], group: .read, "Saved usage reports",
                       options: [CLIOptionSpec("page-size", value: "N", "Reports per page"),
                                 CLIOptionSpec("cursor", value: "TOKEN", "Next page")]),
        CLICommandSpec("reports.show", ["reports", "show"], group: .read, "One saved report",
                       arguments: [CLIArgumentSpec("token", "The opaque token from reports list")]),
        CLICommandSpec("history", ["history"], group: .read, "Weekly history per tool",
                       options: [CLIOptionSpec("weeks", value: "N", "How many weeks (default 8)")]),
        CLICommandSpec("peer.status", ["peer", "status"], aliases: [["peers"], ["peer"]], group: .otherMac,
                       "Other machines: the first machine's connection and freshness, and this Mac's sharing"),
        CLICommandSpec("access-log.list", ["access-log"], aliases: [["access-log", "list"]], group: .read,
                       "Recent requests to the web dashboard and Other machines listeners",
                       options: [CLIOptionSpec("limit", value: "N", "How many events (default 50)"),
                                 CLIOptionSpec("listener", value: "L", "Only one listener", choices: ["dashboard", "peer"])]),
        CLICommandSpec("access-log.clear", ["access-log", "clear"], group: .read, "Clear the access log",
                       destructive: true),
        CLICommandSpec("blob-world.status", ["blob-world"], group: .read, "Blob World: on or off, and its blobs"),

        CLICommandSpec("projects.list", ["projects", "list"], group: .settings, "Hermes profiles, known projects and owner assignments"),
        CLICommandSpec("projects.assign", ["projects", "assign"], group: .settings, "Assign a Hermes profile to a project (safe to repeat)",
                       arguments: [CLIArgumentSpec("profile", "Hermes profile name"), CLIArgumentSpec("project", "Project name")]),
        CLICommandSpec("projects.unassign", ["projects", "unassign"], group: .settings, "Remove a Hermes profile assignment",
                       arguments: [CLIArgumentSpec("profile", "Hermes profile name")]),

        CLICommandSpec("projects.group.create", ["projects", "group", "create"], group: .settings, "Create a local project group", arguments: [CLIArgumentSpec("group", "Group name")]),
        CLICommandSpec("projects.group.rename", ["projects", "group", "rename"], group: .settings, "Rename a local project group", arguments: [CLIArgumentSpec("group", "Group name"), CLIArgumentSpec("name", "New name")]),
        CLICommandSpec("projects.group.add", ["projects", "group", "add"], group: .settings, "Add a local project group", arguments: [CLIArgumentSpec("group", "Group name"), CLIArgumentSpec("project", "Repository name")]),
        CLICommandSpec("projects.group.remove", ["projects", "group", "remove"], group: .settings, "Remove a local project group", arguments: [CLIArgumentSpec("group", "Group name"), CLIArgumentSpec("project", "Repository name")]),
        CLICommandSpec("projects.group.delete", ["projects", "group", "delete"], group: .settings, "Delete a local project group", arguments: [CLIArgumentSpec("group", "Group name")]),
        CLICommandSpec("projects.group.list", ["projects", "group", "list"], group: .settings, "List a local project group"),

        CLICommandSpec("profiles.list", ["profiles", "list"], group: .settings, "List profiles and their local archive/folder status"),
        CLICommandSpec("profiles.archive", ["profiles", "archive"], group: .settings, "Hide a profile from pickers; keep history and totals", arguments: [CLIArgumentSpec("profile", "Profile name")]),
        CLICommandSpec("profiles.unarchive", ["profiles", "unarchive"], group: .settings, "Show an archived profile again", arguments: [CLIArgumentSpec("profile", "Profile name")]),

        // MARK: Settings
        CLICommandSpec("settings.list", ["settings", "list"], aliases: [["settings"]], group: .settings,
                       "Every setting with its value, type, allowed values and description",
                       options: [CLIOptionSpec("page", value: "PAGE", "Only one Settings page", choices: SettingsCatalog.pages)],
                       example: "visualizer settings list --json"),
        CLICommandSpec("settings.get", ["settings", "get"], group: .settings, "One setting's value",
                       arguments: [CLIArgumentSpec("id", "Setting id, for example display.theme")]),
        CLICommandSpec("settings.set", ["settings", "set"], group: .settings, "Change a setting (safe to repeat)",
                       arguments: [CLIArgumentSpec("id", "Setting id"), CLIArgumentSpec("value", "New value")],
                       options: [CLIOptionSpec("accept-disclosure", "Accept a provider's disclosure when turning its limits on")],
                       example: "visualizer settings set display.theme standard"),
        CLICommandSpec("display.reset", ["display", "reset"], group: .settings,
                       "Appearance › Reset to defaults: limit bars, dashboard sections (order and visibility) and the provider limit switches. Theme, accent, Dock, layout and the other display settings stay; settings reset --page display resets those too",
                       options: [CLIOptionSpec("sections", "Only the Sections group's own Reset to default: the sections' order, and every section on Auto")],
                       destructive: true),
        CLICommandSpec("settings.reset", ["settings", "reset"], group: .settings,
                       "Put one setting (or one page, with --page and --yes) back to its default",
                       arguments: [CLIArgumentSpec("id", "Setting id", required: false)],
                       options: [CLIOptionSpec("page", value: "PAGE", "Reset every setting on this page", choices: SettingsCatalog.pages)]),

        // MARK: Network
        CLICommandSpec("network.status", ["network", "status"], aliases: [["network"]], group: .network,
                       "Each listener: on or off, addresses, and why a network stays closed"),
        networkSwitch("settings.set", ["network", "dashboard"], "network.dashboard", "Web dashboard on this Mac"),
        // #138: `network other-machines …`; the pre-#138 `network other-mac …`
        // spelling stays an alias. Setting ids keep `network.other-mac`
        // (stored and scripted; unchanged).
        networkSwitch("settings.set", ["network", "other-machines"], "network.other-mac", "Other machines (both directions)",
                      aliases: [["network", "other-mac"]]),
        networkSwitch("settings.set", ["network", "dashboard", "lan"], "network.dashboard.lan", "Web dashboard on the local network"),
        networkSwitch("settings.set", ["network", "dashboard", "tailscale"], "network.dashboard.tailscale", "Web dashboard on Tailscale"),
        networkSwitch("settings.set", ["network", "dashboard", "tailscale-require-key"], "network.dashboard.tailscale-require-key", "Require a key on Tailscale too"),
        networkSwitch("settings.set", ["network", "dashboard", "lan-require-key"], "network.dashboard.lan-require-key", "Require approved device/key on LAN"),
        networkSwitch("settings.set", ["network", "other-machines", "lan-require-key"], "network.other-mac.lan-require-key", "Require approved device/key on LAN",
                      aliases: [["network", "other-mac", "lan-require-key"]]),
        networkSwitch("settings.set", ["network", "other-machines", "tailscale-require-key"], "network.other-mac.tailscale-require-key", "Require approved device/key on Tailscale",
                      aliases: [["network", "other-mac", "tailscale-require-key"]]),
        networkSwitch("settings.set", ["network", "other-machines", "lan"], "network.other-mac.share-lan", "Share this Mac with other machines over the local network",
                      aliases: [["network", "other-mac", "lan"]]),
        networkSwitch("settings.set", ["network", "other-machines", "tailscale"], "network.other-mac.share-tailscale", "Share this Mac with other machines over Tailscale",
                      aliases: [["network", "other-mac", "tailscale"]]),
        networkSwitch("settings.set", ["network", "blob-world"], "network.blob-world", "Blob World on this Mac"),
        networkSwitch("settings.set", ["network", "require-key"], "network.require-key-on-this-mac", "Require a key from this Mac too"),
        // #200: Settings › Web dashboard › Open in browser. It opens nothing
        // new: the page is the one this Mac already serves to itself.
        CLICommandSpec("dashboard.open", ["dashboard", "open"], group: .network,
                       "Open the web dashboard on this Mac in the default browser (Settings › Open in browser; the dashboard must be on)",
                       example: "visualizer dashboard open"),

        // MARK: Other machines
        CLICommandSpec("settings.set", ["peer", "on"], group: .otherMac, "Turn Other machines on (both directions)",
                       fixedArgs: ["id": "network.other-mac", "value": "on"]),
        CLICommandSpec("settings.set", ["peer", "off"], group: .otherMac, "Turn Other machines off",
                       fixedArgs: ["id": "network.other-mac", "value": "off"]),
        CLICommandSpec("peer.machines.list", ["peer", "machines"], aliases: [["peer", "machines", "list"]], group: .otherMac,
                       "Every machine this Mac views: the first one and each added one, with its id"),
        CLICommandSpec("peer.machines.add", ["peer", "machines", "add"], group: .otherMac,
                       "Add one more machine to view (each call adds one; it has no address until you set one)"),
        CLICommandSpec("peer.machines.remove", ["peer", "machines", "remove"], group: .otherMac,
                       "Stop viewing an added machine and forget its addresses and saved key",
                       arguments: [CLIArgumentSpec("id", "The machine's id from peer machines")], destructive: true),
        CLICommandSpec("peer.machines.set", ["peer", "machines", "set"], group: .otherMac,
                       "Name an added machine, or turn viewing it on or off (addresses: peer address --machine ID)",
                       arguments: [CLIArgumentSpec("id", "The machine's id from peer machines")],
                       options: [CLIOptionSpec("name", value: "NAME", "The name shown for it; empty clears it"),
                                 CLIOptionSpec("view", value: "on|off", "Read this machine, or stop reading it", choices: onOff)],
                       example: "visualizer peer machines set m0123456789ab --name linux-server --view on"),
        CLICommandSpec("peer.address", ["peer", "address"], group: .otherMac, "Set a machine's addresses (IP addresses, not names; the first machine unless --machine)",
                       options: [CLIOptionSpec("lan", value: "IP", "Local-network IP; empty clears it"),
                                 CLIOptionSpec("tailscale", value: "IP", "Tailscale IP; empty clears it"),
                                 CLIOptionSpec("machine", value: "ID", "An added machine's id from peer machines (default: the first machine)")],
                       example: "visualizer peer address --tailscale 100.101.102.103"),
        CLICommandSpec("peer.key.set", ["peer", "key", "set"], group: .otherMac,
                       "Save the key a machine created for this Mac (read from standard input; the first machine unless --machine)",
                       options: [CLIOptionSpec("from-file", value: "PATH", "Read the key from a file instead"), CLIOptionSpec("machine", value: "ID", "An added machine's id from peer machines (default: the first machine)")],
                       sharesSecret: true, secretFromStdin: true, example: "pbpaste | visualizer peer key set --yes"),
        CLICommandSpec("peer.key.remove", ["peer", "key", "remove"], group: .otherMac,
                       "Forget the key this Mac sends to a machine (the first machine unless --machine)",
                       options: [CLIOptionSpec("machine", value: "ID", "An added machine's id from peer machines (default: the first machine)")], destructive: true),
        CLICommandSpec("peer.key.retry", ["peer", "key", "retry"], group: .otherMac,
                       "Read a machine's already-saved key from the Keychain again, after you approved visualizer for it in Keychain Access (the first machine unless --machine)",
                       options: [CLIOptionSpec("machine", value: "ID", "An added machine's id from peer machines (default: the first machine)")]),

        // MARK: Keys
        CLICommandSpec("keys.list", ["keys", "list"], aliases: [["keys"]], group: .keys,
                       "Access keys other devices use (never their secrets)",
                       options: [CLIOptionSpec("all", "Include revoked keys")]),
        CLICommandSpec("keys.create", ["keys", "create"], group: .keys,
                       "Create a named key; its secret is shown once",
                       arguments: [CLIArgumentSpec("name", "A name such as phone or laptop")],
                       options: [CLIOptionSpec("scope", value: "SCOPE", repeatable: true, "dashboard or peer (required, repeatable)",
                                               choices: AccessKeyScope.allCases.map(\.rawValue)),
                                 CLIOptionSpec("expires", value: "WHEN", "never (default), 30d, 12h, 2w, YYYY-MM-DD or an ISO time")],
                       sharesSecret: true, example: "visualizer keys create phone --scope dashboard --yes"),
        CLICommandSpec("keys.revoke", ["keys", "revoke"], group: .keys,
                       "Revoke one key; other keys keep working (safe to repeat)",
                       arguments: [CLIArgumentSpec("name", "The key's name")], destructive: true),
        CLICommandSpec("keys.rename", ["keys", "rename"], group: .keys, "Rename a key",
                       arguments: [CLIArgumentSpec("old", "Current name"), CLIArgumentSpec("new", "New name")]),

        // MARK: Providers
        CLICommandSpec("providers.list", ["providers", "list"], aliases: [["providers"]], group: .providers,
                       "Provider connections: DeepSeek, OpenRouter, Nous Portal, GLM and Kimi"),
        CLICommandSpec("providers.directory", ["providers", "directory"], group: .providers,
                       "Show local tool and backend activity separately from optional account readers, without refreshing"),
        CLICommandSpec("providers.key.set", ["providers", "key", "set"], group: .providers,
                       "Save a provider key (read from standard input)",
                       arguments: [CLIArgumentSpec("provider", "deepseek or openrouter", choices: ["deepseek", "openrouter"])],
                       options: [CLIOptionSpec("from-file", value: "PATH", "Read the key from a file instead")],
                       sharesSecret: true, secretFromStdin: true),
        CLICommandSpec("providers.key.remove", ["providers", "key", "remove"], group: .providers,
                       "Remove visualizer's saved copy of a provider key",
                       arguments: [CLIArgumentSpec("provider", "deepseek or openrouter", choices: ["deepseek", "openrouter"])],
                       destructive: true),
        CLICommandSpec("providers.refresh", ["providers", "refresh"], group: .providers,
                       "Read the DeepSeek, OpenRouter and Nous Portal balances again now (GLM and Kimi limits are read on their own 15-minute schedule)",
                       arguments: [CLIArgumentSpec("provider", "deepseek, openrouter, nous or all", required: false,
                                                   choices: ["deepseek", "openrouter", "nous", "all"])]),
        CLICommandSpec("budgets.list", ["budgets", "list"], aliases: [["budgets"]], group: .providers, "Monthly spending limits"),
        CLICommandSpec("budgets.set", ["budgets", "set"], group: .providers, "Set a monthly spending limit in US dollars",
                       arguments: [CLIArgumentSpec("route", "Provider route, as Usage reports shows it"),
                                   CLIArgumentSpec("usd", "Amount, for example 25 or 12.50")]),
        CLICommandSpec("budgets.remove", ["budgets", "remove"], group: .providers, "Remove a monthly spending limit",
                       arguments: [CLIArgumentSpec("route", "Provider route")]),
        CLICommandSpec("names.list", ["names", "list"], aliases: [["names"]], group: .providers, "Names for your own model servers"),
        CLICommandSpec("names.set", ["names", "set"], group: .providers, "Name one of your own model servers",
                       arguments: [CLIArgumentSpec("host", "Server address, for example http://server.local:8000"),
                                   CLIArgumentSpec("name", "Display name")]),
        CLICommandSpec("names.remove", ["names", "remove"], group: .providers, "Remove a server name",
                       arguments: [CLIArgumentSpec("host", "Server address")]),
        CLICommandSpec("names.models.list", ["names", "models"], aliases: [["names", "models", "list"]], group: .providers,
                       "Models your own servers reported, with the names and prices set for them"),
        CLICommandSpec("names.models.set", ["names", "models", "set"], group: .providers,
                       "Name one model of your own servers and set its prices in USD per million tokens (safe to repeat)",
                       arguments: [CLIArgumentSpec("host", "Server address, for example http://server.local:8000"),
                                   CLIArgumentSpec("model", "The model name the server reported"),
                                   CLIArgumentSpec("name", "The name to use for it (a published model's name uses its published price)")],
                       options: [CLIOptionSpec("input", value: "USD", "Input price; empty or absent: no price"),
                                 CLIOptionSpec("output", value: "USD", "Output price"),
                                 CLIOptionSpec("cache-read", value: "USD", "Cache read price"),
                                 CLIOptionSpec("cache-write", value: "USD", "Cache write price")],
                       example: "visualizer names models set http://server.local:8000 default my-model --input 0.5 --output 1.5"),
        CLICommandSpec("names.models.remove", ["names", "models", "remove"], group: .providers,
                       "Forget the name and prices of one model (its tokens still count)",
                       arguments: [CLIArgumentSpec("host", "Server address"), CLIArgumentSpec("model", "The model name")]),

        // MARK: Usage data and backups
        CLICommandSpec("backups.list", ["backups", "list"], aliases: [["backups"]], group: .data, "Automatic usage-history backups"),
        CLICommandSpec("backups.create", ["backups", "create"], group: .data,
                       "Save a .visualizerbackup file of your usage history",
                       options: [CLIOptionSpec("to", value: "PATH", "File or folder (default: the current folder)")]),
        CLICommandSpec("backups.import", ["backups", "import"], group: .data,
                       "Add the usage from a .visualizerbackup file (a backup is made first)",
                       arguments: [CLIArgumentSpec("file", "The .visualizerbackup file")]),
        CLICommandSpec("backups.restore", ["backups", "restore"], group: .data,
                       "Put back the newest automatic backup (replaces current history; a backup of it is made first)",
                       options: [CLIOptionSpec("id", value: "ID",
                                               "Restore only if this is still the newest backup (safe to retry)")],
                       destructive: true),
        CLICommandSpec("history.clear", ["history", "clear"], group: .data,
                       "Clear usage history (a backup is made first)", destructive: true),
        // #205: the scheduled full re-check (`history.recheck`), now.
        CLICommandSpec("history.recheck", ["history", "recheck"], group: .data,
                       "Rebuild the usage shared with other machines from the whole history now and report any difference (changes nothing else)"),

        // MARK: App
        CLICommandSpec("app.launch", ["launch"], group: .app, "Open visualizer and its dashboard (the copy this CLI belongs to)",
                       options: [CLIOptionSpec("wait", "Wait until it answers (up to 30 seconds)"),
                                 CLIOptionSpec("app", value: "PATH", "Start this visualizer.app instead")], clientOnly: true),
        CLICommandSpec("app.quit", ["quit"], group: .app, "Quit visualizer"),
        CLICommandSpec("app.doctor", ["doctor"], group: .app,
                       "Check the app, the CLI, listeners, keys, Tailscale and the macOS approvals a person must give",
                       clientOnly: true),
        CLICommandSpec("app.version", ["version"], group: .app, "CLI and app versions", clientOnly: true),
        CLICommandSpec("app.commands", ["commands"], group: .app,
                       "Every command, its arguments and exit codes, as data (use with --json)", clientOnly: true),
        // #192: the app links this tool into ~/.local/bin by itself; these
        // show, redo or undo that link (Settings › Connections › Agent access).
        CLICommandSpec("cli.status", ["cli", "status"], aliases: [["cli"]], group: .app,
                       "Where the visualizer command is linked, whether that folder is on PATH, and whether it was removed on purpose"),
        CLICommandSpec("cli.install", ["cli", "install"], group: .app,
                       "Link this app's visualizer command into ~/.local/bin again (never replaces another program's file; safe to repeat)"),
        CLICommandSpec("cli.remove", ["cli", "remove"], group: .app,
                       "Remove the ~/.local/bin/visualizer link and stop relinking it at launch (another program's file is left alone)",
                       destructive: true),
    ]

    /// Commands that never reach the app.
    public static let clientOnlyIDs: Set<String> = ["app.launch", "app.commands"]

    /// Every command id the app's router must answer. `doctor` and `version`
    /// work without the app but ask it for its own facts when it runs; only
    /// `launch` and `commands` never reach the app.
    public static var routedIDs: [String] {
        var seen = Set<String>()
        return all.filter { !clientOnlyIDs.contains($0.id) && seen.insert($0.id).inserted }.map(\.id)
    }

    /// The first word of every command, for group help.
    public static var topLevelWords: [String] {
        var seen = Set<String>()
        return (all.map { $0.words[0] } + all.flatMap { $0.aliases.map { $0[0] } }).filter { seen.insert($0).inserted }
    }

    /// How a refusal names a command the app received: its words, or the
    /// setting it changes (`settings set network.dashboard.lan`).
    public static func displayName(of commandID: String, args: [String: Any]) -> String {
        if commandID == "settings.set" || commandID == "settings.reset",
           let id = args["id"] as? String, SettingsCatalog.spec(id) != nil {
            return (commandID == "settings.set" ? "settings set " : "settings reset ") + id
        }
        return all.first { $0.id == commandID }?.displayName ?? commandID
    }

    /// The longest matching spelling wins, so `network dashboard lan on`
    /// is the LAN switch, not the dashboard switch with stray words.
    public static func match(_ words: [String]) -> (spec: CLICommandSpec, consumed: Int)? {
        var best: (CLICommandSpec, Int)?
        for spec in all {
            for spelling in [spec.words] + spec.aliases where spelling.count <= words.count {
                if Array(words.prefix(spelling.count)) == spelling, spelling.count > (best?.1 ?? 0) {
                    best = (spec, spelling.count)
                }
            }
        }
        return best
    }
}
