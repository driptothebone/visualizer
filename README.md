<div align="center">
  <img src="assets/readme/visualizer-header.png" width="468" alt="visualizer" />
  <p>See your AI coding sessions, limits and costs from the Mac menu bar.</p>
  <a href="https://github.com/driptothebone/visualizer/releases/latest">Download for macOS</a> · <a href="docs/CLI.md">Command line</a> · <a href="LICENSE">License</a>
  <p><sub>Part of the <strong>tic-tools</strong> suite: visualizer · voice-hub · snippet-bar · services-hub</sub></p>
</div>

**No account, provider key or companion app is needed for local monitoring.**

- Shows live Claude Code, Codex CLI, Hermes and OpenCode sessions, context use and activity.
- Brings subscription limits and reset times together when a reading is available.
- Shows usage history, weekly summaries and reports, with estimates labelled.
- Offers local notifications for events such as task completion and high usage.
- Shows sessions and usage from your other Macs and Linux machines.

It reads the local files your tools already create. Keep working as usual, click the menu-bar icon for a quick view, or open **Dashboard** for details. You do not need a visualizer account. Subscription API-price equivalents show what tokens would cost at API prices; they are not your subscription bill. Analytics costs are **estimated from local logs**: every model stays listed, and a model without a verified price is shown as unpriced with the reason, never as an invented amount. Provider invoices remain the record of what you paid.

There is no Linux desktop app yet. See [Linux](#linux) for what runs there.

## Two looks

**Retro CRT** is the default. **Standard** is one switch away in **Settings → Appearance → Theme** for a native macOS look. Both show the same information. In Standard, **Accent colour** picks visualizer's purple (the default) or your System Settings accent for switches, buttons and menus. In Retro, **CRT refresh sweep** turns the slow scan band on or off; it is on by default and always off while Reduce Motion is on. In the web dashboard, use its **Theme** menu; that choice stays in your browser.

Web dashboard previews with synthetic data (not private sessions):

| Retro CRT — default | Standard — opt-in |
| --- | --- |
| ![Retro CRT web dashboard](Tests/Fixtures/dashboard-screenshots/retro-desktop.png) | ![Standard web dashboard](Tests/Fixtures/dashboard-screenshots/standard-dark-desktop.png) |

Choose **By provider** or **Limits on top** in **Settings → Appearance → Dashboard layout**; the dashboard's compact-mode button switches to denser session rows.

**Settings → Appearance → Sections** is one list of the dashboard's sections — Overview, Claude, Codex, Other plans, Hermes, OpenCode, Antigravity, Blob World, Analytics and Usage reports. Drag each into place and set it to **Show**, **Auto** or **Hide**, so you can arrange the dashboard around the tools you use.

### Analytics in the desktop app

These headless previews render the app's Analytics view with **synthetic fixture data only**: a sample month of daily tokens across five models. The usage is invented, not real sessions or costs.

| Retro CRT — default | Standard — dark |
| --- | --- |
| ![Retro CRT Analytics: one sample month of daily tokens by model, synthetic data](assets/readme/visualizer-analytics-retro.png) | ![Standard Analytics: one sample month of daily tokens by model, synthetic data](assets/readme/visualizer-analytics-standard.png) |

## Install

**Version 1.5.38 · macOS 14 or later · Apple silicon and Intel.**

See [what visualizer supports](docs/CAPABILITY-MATRIX.md) and the [1.5.38 release notes](docs/RELEASE-NOTES-1.5.38.md).

1. Download **Visualizer-1.5.38-macOS-universal.dmg** from [Releases](https://github.com/driptothebone/visualizer/releases/latest). Compare its [SHA-256 checksum](docs/AGENT-SETUP.md#1-download-and-verify) if one is published.
2. Open the disk image and drag **visualizer.app** to **Applications**.
3. Open the app. The release app and disk image are **Developer ID signed, notarized by Apple and stapled**. When macOS asks whether to open an app downloaded from the internet, click **Open**.
4. If macOS rejects the signature or notarization, stop and re-download from Releases; do not bypass Gatekeeper.
5. Start or continue a session in Claude Code, Codex CLI, Hermes or OpenCode. Click the visualizer menu-bar icon, then **Dashboard** in the footer to see sessions from all four tools. For Claude Code or Codex, you can also expand its header in the menu-bar panel.

**Updating from an earlier version?** A saved Keychain item can require approval again after an update. An earlier **Always Allow** does not guarantee access. See the [update steps](docs/USER_GUIDE.md#updating-from-an-earlier-version) for item-specific approval and [Migration and rollback](docs/MIGRATION-AND-ROLLBACK.md#access-tokens-become-named-keys) for legacy tokens.

On launch, visualizer writes its Claude status-line capture script and adds it to Claude's settings only when no custom status line is present. Existing custom status lines are left alone. See the [User Guide](docs/USER_GUIDE.md#limits-and-missing-readings).

Apple explains this approval in [Safely open apps on your Mac](https://support.apple.com/en-us/102445).

### Approvals macOS asks you for

visualizer, its command-line tool and any agent you use cannot click these for you. Prompts depend on macOS and your existing permissions. Notifications can be requested at launch, before you open a window.

| When | What macOS asks | Your click |
| --- | --- | --- |
| First open of a downloaded copy | Confirm that you want to open an app downloaded from the internet | **Open**. If macOS still blocks it, see [Install](#install) |
| First launch with notification permission undecided | Allow alerts, sounds and badges for completion and usage notifications | **Allow**, or manage it later in **System Settings → Notifications → visualizer** |
| Reading Other machines or sharing with devices on your LAN | Local Network access, if macOS requests it | **Allow** only for intended LAN use; review **System Settings → Privacy & Security → Local Network**. Addresses are entered explicitly; visualizer does not browse Bonjour devices |
| Sharing on Local network or Tailscale with the macOS firewall on | Accept incoming network connections | **Allow** |
| Saving, replacing or removing a provider/Other machines key | The login Keychain may ask for authorization or unlocking during your explicit change | Approve only the intended item and installed app; never allow every application |
| A saved key needs approval after an update | Connection or balance reports Keychain approval needed; automatic reads do not prompt | Approve only visualizer for that item in **Keychain Access**. Open **Settings → Connections**, click the machine name and choose [Retry saved key](docs/OTHER-MACHINES.md#restore-access-to-a-saved-key). For a DeepSeek or OpenRouter key, choose **Retry** on that provider’s page. Restart for other keys. Or save the key again on the machine’s page (**Key created on that machine**) or the provider’s page (**Replace key**). |
| Reading Claude's existing sign-in | Claude's separate account helper may access Claude Code's login Keychain item if no usable file credential exists; macOS may request access | Review that specific Claude item/helper request; denial or timeout leaves the reading unavailable. This is separate from visualizer's non-interactive saved-key store |
| Starting at login (optional, manual) | This build does not register a login item or request one with `SMAppService` | Add visualizer yourself in **System Settings → General → Login Items** only if wanted; no in-app login-item switch |
| Selecting a relocated tool folder or importing/exporting a backup | A folder/file chooser; macOS can additionally restrict a protected location | Select only the intended folder/file. If access is denied, inspect its permissions; basic monitoring does not request blanket Full Disk Access |

`visualizer doctor` lists the approvals it can detect and the click each one still needs; it does not certify all macOS permissions. This build does not request microphone, camera, screen recording, Accessibility or Automation access. The app links its command-line tool into `~/.local/bin` (a user-owned link, not an administrator helper). Optional account readers can use external Python or Hermes tools; any developer-tools installation or provider/browser sign-in approval belongs to that tool and is not required for basic monitoring.

## How to use it

- **Menu-bar popover:** check subscription limits and reset times, then click a Claude or Codex header to show its sessions. Hermes and OpenCode sessions are in the desktop dashboard. The small grey **Dashboard / Quit** links are in the footer. The wide rectangular **gear** at the top opens the dashboard window on **Settings**.
- **Desktop dashboard:** expand a section for details. In **Settings → Appearance → Sections**, drag sections into order and choose **Show**, **Auto** (show when there is data) or **Hide**. Overview, Analytics and Usage reports stay visible on Auto. Use **compact mode** for denser rows, and choose **By provider** or **Limits on top** under **Dashboard layout**. **Overview → Always large** keeps the full overview panel in compact mode too. The dashboard's Settings gear is a plain icon.
- **Analytics:** choose a date range, day/week/month buckets and a grouping. Click a provider in the chart legend to hide it; click again to bring it back. Amounts at API prices are estimates or comparisons, **not your bill**; missing prices stay labelled.
- **Usage reports:** choose a day, week, month, any dates or all time, then open a project, model, tool, profile, provider or machine for its breakdown and sessions. See [Usage reports](docs/USAGE-REPORTS.md) for money labels and saved reports.
- **Connections:** enable the web dashboard for a browser on this Mac, or use **Tailscale** or **Local network (Wi-Fi/LAN)** for another device. **Other machines** brings in the sessions and usage of other Macs or Linux machines, each under its own name. Keys are optional per network for new dashboard and Other machines sharing setups; enable **Require approved device/key** for protection. Existing protected setups remain protected. All these connections start off.

Settings pages, in order: **Appearance**, **Providers**, **Projects**, **Notifications**, **Connections**, **Storage**, **Diagnostics**. Only one copy of visualizer runs at a time; opening it again brings the existing copy forward.

### Conversations and history

Hermes **Working** includes a running gateway turn or an active turn lease. Older versions without these signals can report work through recent activity. A Telegram command approval doesn't finish the turn, but visualizer's read-only sources don't show whether an approval is currently pending. **Available** means a resumable conversation with real messages or token/context evidence. Empty sessions are not shown or counted. Unrouted worker/CLI conversations remain Available for one hour after last activity; routed chats with context remain while their gateway runs. A chat reset replaces the old conversation immediately. Root counts do not include delegated agents a second time.

Details belong to that conversation and its proved continuations/children, not the profile's entire history. Agents are newest first, ten initially with **Show all (N)**. Recent events keep up to twenty finishes and show the newest six: a still-present conversation's event has no time expiry; after it disappears the event lasts one hour. Gone conversations are evicted first at the cap. Both layouts show dates for older events.

**Settings → Projects** assigns a profile to a repository or group. A Git starting folder wins; group sessions use a labelled **estimated split** (one touched member: all; several: equal shares; none: profile own work). Sub-agents are attributed independently. Projects has one **No project** row, and Analytics has a **Project** filter. Archiving hides old profile choices, not usage or totals; **Include archived** reveals them. Usage Reports has period-scoped sub-agent history and dated session rows. See [Projects](docs/USAGE-REPORTS.md#projects).

## Where visualizer looks

visualizer checks known tool folders, not the whole disk. A folder chosen on the tool's page in **Settings → Providers** wins over an absolute environment override visible to the visualizer process; otherwise the default below is used. A Finder-launched app may not inherit variables set only in your shell.

| Tool | Default location | Override |
| --- | --- | --- |
| Claude Code | `~/.claude` (account identity in `~/.claude.json`), plus T3 Code's own Claude folders (see below) | `CLAUDE_CONFIG_DIR`; with a custom root, identity is `<root>/.claude.json`. One that points inside `~/.t3/userdata/providers` is read as a T3 Code folder, not instead of `~/.claude` |
| Codex CLI | `~/.codex` (`sessions`, `archived_sessions`, `auth.json`, goals), plus T3 Code's own Codex folders (see below) | `CODEX_HOME`. One that points inside `~/.t3/userdata/providers` is read as a T3 Code folder, not instead of `~/.codex` |
| Hermes | The hidden, dot-prefixed `hermes` folder in your home; each profile is `<Hermes root>/profiles/<name>` | `HERMES_HOME`; profile directory names keep their case |
| OpenCode | `~/.local/share/opencode` (`opencode.db` and `auth.json`) | `XDG_DATA_HOME` selects `<data home>/opencode` |
| GLM / Kimi via OpenCode | The selected primary OpenCode folder's `auth.json`, records `zai-coding-plan` / `kimi-code-plan-global` | Same OpenCode folder selection / `XDG_DATA_HOME`; each reader must be enabled separately |

For each Hermes profile, visualizer also checks these paths relative to that profile folder: `home/.claude`, `home/.codex` and `home/.local/share/opencode`, with Claude identity at `home/.claude.json`. These are conventional tool homes inside that profile, not extra per-profile environment overrides. OpenCode's model catalogue uses `XDG_CACHE_HOME` (default `~/.cache`); the registry also resolves `XDG_CONFIG_HOME` (default `~/.config`).

**T3 Code's own Claude and Codex folders.** T3 Code can run Claude Code and Codex with folders of their own. visualizer reads those together with the primary folder, never instead of it. It finds them in two ways: Claude folders under `~/.t3/userdata/providers` that hold a `projects` folder (directly under `providers` or one level down; links are not followed), and the folder an instance names in T3 Code, either with its own folder setting (**CLAUDE_CONFIG_DIR path** or **CODEX_HOME path**) or with a `CLAUDE_CONFIG_DIR` or `CODEX_HOME` entry in its environment variables; as in T3 Code, the folder setting wins. For the second, visualizer reads T3 Code's settings file, `~/.t3/userdata/settings.json`, as a plain file (no link, at most 4 MiB) and takes only each instance's tool, folder setting and the value of that one variable from it; an entry marked sensitive, or kept as a secret, is skipped, and no other variable's value is read. The folder must exist and hold a `projects` folder (Claude) or a `sessions` folder (Codex). These folders count for usage and live sessions, on the Mac and in the Linux collector. A new folder, or one that goes away, is seen within seconds, without a restart. A folder reached twice (a link, a setting, the environment) is read once, and a transcript or rollout found in two folders counts once. A folder chosen in Settings and your own `CLAUDE_CONFIG_DIR` or `CODEX_HOME` keep their meaning. A `CLAUDE_CONFIG_DIR` or `CODEX_HOME` inside T3 Code's provider folders, which visualizer inherits when it is started from a T3 Code terminal, is read as one of T3 Code's folders, so `~/.claude` and `~/.codex` stay the primary folders and a launch from Finder and one from T3 Code read the same folders. A `CLAUDE_CONFIG_DIR` or `CODEX_HOME` naming a folder anywhere else selects the primary folder, as in earlier releases, even when a T3 Code instance also uses that folder: visualizer cannot tell a variable T3 Code passed on from one you exported. So for an instance folder outside `~/.t3`, starting visualizer from that instance's terminal makes its folder primary, with its sign-in, limits and status line, and starting it from Finder makes `~/.claude` or `~/.codex` primary and reads that folder as T3 Code's. Limits and accounts come from the primary folders only: a T3 Code folder's sign-in is never read, and a Codex rollout in a T3 Code folder never feeds Codex limits or goals, and a Claude status-line capture counts only when its session ran in the primary Claude folder (or, while visualizer reads no other Claude folder, in one it does not read, as before; never under `~/.t3`). Only the usual Codex install locations are trusted as the running `codex` program; a T3 Code folder never is. visualizer never writes to these folders: the status line goes only into the primary Claude folder, when it has none, never into a folder under `~/.t3`, and one that is already there is left as it is. A folder outside `~/.t3` that you made primary, in Settings or with `CLAUDE_CONFIG_DIR`, is your own Claude folder and gets the status line as before, even when a T3 Code instance also uses it. The tool's page and **Detected folders** list each one as `Claude · T3 Code · <name>` or `Codex · T3 Code · <name>`, without a folder chooser; `visualizer doctor` says how many are read.

Each tool's page in **Settings → Providers** shows its folders with their directory health, and **Settings → Diagnostics → Detected folders** lists every folder read-only: `found`, `missing`, `permissionDenied` or `unsupportedFormat`. These are folder checks, not a guarantee that every file format inside is supported. Use **Choose folder…** on the tool's page, select that tool's data folder (for OpenCode, the `opencode` folder itself), then **restart visualizer** to reconnect all readers. **Reset** removes that chosen root and returns to environment/default detection. Profile rows are discovered under the selected Hermes root and have no separate folder chooser. Paths stay in this local Settings view, not network source diagnostics.

## Self-hosted models

Detection uses the model name Hermes or OpenCode records, not a probe of your inference server. A recorded private endpoint identifies the machine; if the tool records no host, visualizer does not guess one. If a server reports one generic name such as `default`, all its usage is one bucket.

For per-model tracking, configure your inference server to report each model's real name.

Open **Settings → Connections → Self-hosted** to see detected machines and each machine's model names with token totals. Edit a machine's display name and choose **Save name**. Under a detected model, type part of a name (for example, `qwen`) to search the tracked pricing catalogue, then pick a result, or type your own display name and choose **Save model**.

A catalogue match uses its published price. For a name with no catalogue price, optionally enter USD per million tokens for **input**, **output**, **cache read** and **cache write**. Prices must be non-negative decimals up to 1,000,000, with at most six decimal places. Empty fields add no money; leave all four empty for local inference. Usage still counts tokens and shows **no price · N tokens**, not an unavailable valuation. User-entered rates are labelled **your price**, distinct from published catalogue rates. These amounts are **API equivalent / not a bill**.

Names and rate settings are local to this Mac, keyed by private host and the model name the tool recorded. Saving changes the query-time display and estimates without rewriting ledger facts or stored money, and without re-ingestion. Analytics and report publications refresh from the existing ledger. When Other machines sharing is enabled, projected estimates carry their pricing label, not the private host or your rate settings.

## Blob World

An animated view of sessions and their background tasks. Turn it on in **Settings → Connections → Blob World**, then expand **Blob World** in the dashboard or choose **Open larger**.

![Blob World window with sample sessions, two sub-agents and one available session](assets/readme/visualizer-blob-world.png)

| What you see | What it means |
| --- | --- |
| Round / square / triangle | Tool family: round = Claude Code or OpenCode; square = Codex CLI; triangle = Hermes Agent. |
| Robot | A background shell or monitor task belonging to a session, **not an agent**. |
| Bright body colour | An individual session, **not a provider**. A parent and its sub-agents share the colour; its robots usually borrow it too. |
| Grey body / grey name | Grey body = status unknown. Grey name = a session from the other machine. |
| Coloured fill | Reported context use; the dark portion is unfilled. Missing context stays unknown, not a full body. A robot's fill shows measured CPU use instead. |
| Little screen | The agent is working. Tool colours: green = shell, blue = reading, amber = writing, purple = web, pink = agent tasks. |
| z-z-Z | Available: slower, dimmer characters. Unknown status is not treated as Available. |
| Large / medium / small | Parent session / helper with children of its own / worker sub-agent. Sizes follow real ancestry. |

**Show idle / Hide idle** switches the shared filter for the desktop scene and larger view; the browser scene calls it **Hide sleepers**. It hides Available/asleep characters, including those still holding context, not Working or unknown-status characters. Working children remain visible when their parent is hidden. The web session-list **Hide idle** hides Available rows only. These filters never stop reading limits or counting usage. See the [Blob World guide](docs/BLOB-WORLD.md).

## Optional extras

These connections start **off** on a new installation. Turn on only what you want in **Settings → Connections** (or with the command-line tool).

| Extra | What it adds |
| --- | --- |
| Web dashboard | A browser view served by the app itself. Open it on this Mac, or enable **Local network (Wi-Fi/LAN)** or **Tailscale** for your phone. LAN and Tailscale reads need no key on new setups unless their optional protection is enabled. An access log records every request. |
| Other machines | Sessions and usage from other Macs or Linux machines, each under its own name, using separate Local network and Tailscale switches, with optional scoped keys per network. |
| Blob World | An animated view of your sessions, served by the app on this Mac only, with no key. |
| Agent access | The `visualizer` command-line tool: where it is linked, Remove and Reinstall. |

### Network access and keys

- **A fresh install exposes nothing beyond this Mac.** The web dashboard, Other machines and Blob World all start off. Turned on, each answers on this Mac's loopback address (`127.0.0.1`); only the web dashboard and Other machines can also reach other devices, and only after you turn on Local network or Tailscale for them.
- **Protected dashboard access and Other machines sharing use named access keys.** Create one key per device in **Settings → Connections → Access keys** (or `visualizer keys create phone --scope dashboard --yes`), give it a name and an optional expiry, and type it once on that device. The secret is shown only once; visualizer stores only a salted hash. Revoke one key and the others keep working. A key opens only the listener its scope names, never settings.
- **Tailscale dashboard access trusts your tailnet.** No key is needed by default. Turn on **Require approved device/key on Tailscale** in **Settings → Connections → Web dashboard** if you share your tailnet. Every request is logged as **Tailscale/keyless** when no key is required.
- **Keys are optional on each network for new setups.** Enable **Require approved device/key** for LAN or Tailscale protection. Previously protected enabled networks stay protected on upgrade; no keys are deleted or replaced. Protected networks without a valid scoped key stay closed with **Create a key first**.
- **This Mac needs no key.** Any program on this Mac, under any user account, reaches the web dashboard and Other machines listener on loopback without a key, so existing local scripts keep working. The optional **Require a key from this Mac too** setting changes that; on a Mac shared with other user accounts, turn it on. It is not a wall against software running as you, which can read your files and use the command-line tool too. Blob World is exempt: while it is on, `127.0.0.1:7777` serves the same session state as the Other machines listener to any program on this Mac, with no key, plus the other machine's sessions while Other machines' blobs is on. Turn Blob World off if **Require a key from this Mac too** must keep that state closed.
- **Settings are never on the network.** The command-line tool talks to the app over a private Unix socket only your user can open. No key, browser or other device can change a setting.

Local network means private Wi-Fi/wired addresses (RFC1918), not public internet access. Ordinary LAN traffic is unencrypted HTTP; a key controls access but does not encrypt it. Tailscale is an encrypted private network. See [phone setup](docs/USER_GUIDE.md#open-the-dashboard-on-your-phone) and [Other machines setup](docs/OTHER-MACHINES.md).

**Provider connections are optional too.** You do not need to enter keys for basic monitoring. DeepSeek and OpenRouter balance keys, a separate Nous Portal sign-in, and opt-in coding-plan readings are described in [Provider setup](docs/API-KEYS.md). Existing tool credentials can supply some account readings; see [Privacy](PRIVACY.md) for the exact contacts.

**Settings → Storage** lets you download a usage backup and import one on another Mac, clear history (a dated backup is saved first) and restore the last backup to undo a clear or an import.

## Privacy

visualizer reads local activity and keeps its usage history on your Mac. It has no analytics or telemetry. Account-limit and balance readers can contact providers. Optional sharing exposes selected activity and usage to the devices you allow; leave it off if you do not need it. Read [PRIVACY.md](PRIVACY.md) for data sources, outgoing requests, storage and deletion.

## Use it from the command line or with an agent

Use `visualizer` in Terminal or with an agent on this Mac to read status and usage and change supported settings. The app links the command into `~/.local/bin` at launch. **Settings → Connections → Agent access** shows where, with **Remove** and **Reinstall**; the app remembers a removal.

```sh
visualizer status
visualizer sessions
visualizer settings list --json
```

The commands above do not enable sharing. For optional phone access, follow the [phone setup](docs/USER_GUIDE.md#open-the-dashboard-on-your-phone). If your network requires a dashboard key, create it in Settings or in your own Terminal.

Commands that share a secret or open access (`keys create`, `peer key set`, `providers key set`, turning a network on, dropping a key requirement) run only with `--yes` and never ask: an agent checks with you first.

**Agents:** never run `keys create` where its output reaches you, because the secret would land in your transcript. Let the person create the key (in **Settings → Connections → Access keys**, or in their own Terminal), or send the output straight into a private file in the home folder:

```sh
(umask 077 && set -C && visualizer keys create phone --scope dashboard --yes > "$HOME/visualizer-phone-key.txt")
```

The secret is printed once, into that file only. Do not print or read the file yourself: the person opens it, uses the key, then deletes it. See [Agent setup](docs/AGENT-SETUP.md#6-network-and-keys).

The CLI covers status, sessions, limits, usage, reports and pricing, and can change settings such as the theme, layout and Blob World switches. The rendered dashboards and Blob World scene stay in the UI. The optional web dashboard and Other machines have read-only HTTP routes; the old standalone HTTP agent API is retired.

Every command has `--help` and `--json`. Destructive or access-opening commands use `--yes`; see the [command-line reference](docs/CLI.md#global-flags) for confirmation rules. Commands that need the running app exit 3 if it is closed. Commands that save a secret read it from standard input or a file named with `--from-file`, not from a command-line value.

- [Command-line reference](docs/CLI.md): every command, option, JSON shape and exit code.
- [Agent setup](docs/AGENT-SETUP.md): the end-to-end guide an agent follows, including which approvals only you can give.
- [AGENTS.md](AGENTS.md): safe setup and contributor rules.

## Linux

There is no Linux desktop app yet. On Linux you build a command-line collector from source. It shares that machine's sessions and usage with your Mac, where they show up under **Other machines**. On the Linux machine itself the collector only has a few commands (status, doctor, keys and sharing). Setup is in [A Linux machine as the other machine](docs/OTHER-MACHINES.md#a-linux-machine-as-the-other-machine).

## Build from source

On a Mac with Xcode and its command-line tools selected, clone this repository and run the following from its root. SwiftPM provides the shared core, CLI, regression runner and a compile check; these commands do not make an installable app bundle.

```sh
swift build
swift run --disable-sandbox RegressionTests
```

To produce a local app bundle, use [Build storage](docs/BUILD-STORAGE.md); use the [Release process](docs/RELEASE-PROCESS.md) for packaging and distribution. Both build the shipping Xcode project in `visualizer/visualizer.xcodeproj`. GitHub Actions runs the full test suite on macOS for every push and pull request to `main` ([ci.yml](.github/workflows/ci.yml)). The web dashboard screenshot comparison is a separate, manually triggered workflow (locally: `bash scripts/dashboard_screenshots.sh`).

Code lives in `visualizer/visualizer/ClaudeVisualizer/`, shared logic in `Sources/ClaudeVisualizerCore/`, and tests in `Tests/RegressionTests/`. `dashboard/` supplies the built-in browser page; its Python server is a legacy developer tool. The widget target is parked and is not shipped.

See [capabilities](docs/CAPABILITY-MATRIX.md), [runtime map](docs/current-runtime-map.md), [pricing maintenance](docs/PRICING-MAINTENANCE.md) and [contributor rules](AGENTS.md#part-2--contributing).

## License

Released under the [MIT license](LICENSE), copyright © 2026 driptothebone. See [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) for bundled components.
