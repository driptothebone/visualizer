# visualizer user guide

Visualizer 1.5.38 runs on macOS 14 or later, on Apple silicon and Intel. It monitors Claude Code, Codex CLI, Hermes and OpenCode. It does not require a companion app.

## Install and open

1. Download **Visualizer-1.5.38-macOS-universal.dmg** from [Releases](https://github.com/driptothebone/visualizer/releases/latest). Compare its [SHA-256 checksum](AGENT-SETUP.md#1-download-and-verify) if one is published.
2. Open the disk image and drag **visualizer.app** into **Applications**.
3. Open it. The release app and DMG are **Developer ID signed, notarized by Apple and stapled**. Click **Open** if macOS asks you to confirm opening a downloaded app. If macOS rejects the signature or notarization, stop and re-download from Releases; do not bypass Gatekeeper.
4. Start or continue a session in a supported coding tool. Click the Visualizer menu-bar icon, then **Dashboard** in the footer to see sessions from all four tools. To see Claude Code or Codex in the menu-bar panel, expand its header.

You do not need a visualizer account, provider key or separate dashboard service to monitor local sessions. On launch, visualizer writes its Claude capture script and adds a status-line setting only if there is none; it preserves custom status lines. For a local source build, see [Build storage](BUILD-STORAGE.md).

Apple explains this approval in [Safely open apps on your Mac](https://support.apple.com/en-us/102445).

### Updating from an earlier version

A saved Keychain item can trust a specific app build. An earlier **Always Allow** does not guarantee access after an update. Automatic reads of visualizer’s saved items do not prompt or block startup; the affected connection or balance stays unavailable until approved. In **Keychain Access**, approve only the installed visualizer for the indicated item. For a machine key, open **Settings → Connections**, click the machine name under **Other machines**, then choose **Retry saved key** below its status. If visualizer is already listed in Keychain Access, follow [Restore access to a saved key](OTHER-MACHINES.md#restore-access-to-a-saved-key). For a DeepSeek or OpenRouter balance key, use **Retry** in **Settings → Providers** (see [Provider balance keys after an update](#provider-balance-keys-after-an-update)). Do not grant access to all applications.

Saving the key again is the other way out, with no Keychain Access step: visualizer removes the old item and saves the key as a new one created by the installed copy. For a machine key, open **Settings → Connections**, click the machine name under **Other machines**, expand **Key created on that machine**, paste the key and click **Save key**. For a DeepSeek or OpenRouter key, open **Settings → Providers**, open the provider, expand **Replace key**, paste the key and click **Save key**. You need the key itself; a saved key cannot be shown again.

**Access tokens become access keys.** Versions up to 1.3.26 used one **Access token** for the web dashboard and one **Shared access token** for Other machines. The first time the new version reads them, it imports each once as a named access key: `legacy-dashboard-token` for the dashboard and `legacy-shared-token` for Other machines. Another Mac that was paired keeps working. A phone that was signed in has to sign in once more after the update, because sign-ins are kept in memory and end when visualizer quits; its old token still works on the sign-in page. Replace them with one key per device when convenient, then revoke the legacy ones. See [Migration and rollback](MIGRATION-AND-ROLLBACK.md#access-tokens-become-named-keys).

## Approvals macOS asks for

macOS keeps some decisions with you. Neither visualizer, its command-line tool nor an agent can click these for you. Notifications can be requested at first launch; other prompts depend on the feature, macOS and existing permissions. See also the [complete approval list](../README.md#approvals-macos-asks-you-for).

| Approval | When it appears | What to click |
| --- | --- | --- |
| First open | macOS asks whether to open a downloaded copy | **Open**. If macOS still blocks it, see [Install and open](#install-and-open). |
| Notifications | First launch while notification permission is undecided | **Allow**. Change it later in **System Settings → Notifications → visualizer**. |
| Local Network | Reading Other machines or sharing with devices on your LAN, if macOS requests it | **Allow**. Change it later in **System Settings → Privacy & Security → Local Network**. |
| Incoming connections | You share the dashboard or this Mac on Local network or Tailscale while the macOS firewall is on | **Allow**, so other devices can connect. |
| Keychain | A saved connection or balance reports approval needed | Approve only visualizer for that item in **Keychain Access**, then open **Settings → Connections**, click the machine name and choose **Retry saved key**. Use **Retry** on the provider page for a balance key. Or save the key again: **Key created on that machine** on the machine's page, **Replace key** on the provider page. Automatic reads do not present a password dialog. |

Saving, replacing or removing a Keychain key may separately require macOS authorization or unlocking. Claude's bounded account helper can access Claude Code's own Keychain item when no file credential is usable; review any request for that item separately from visualizer's saved provider/peer keys.

Starting at login is optional and manual: add visualizer in **System Settings → General → Login Items**. This build does not use `SMAppService` or register a login item itself. **Choose folder…**, backup download and import use system folder/file choosers; protected locations may need file-access approval. Basic monitoring does not request blanket Full Disk Access, microphone, camera, screen recording, Accessibility or Automation permissions. Optional external account tools can require their own sign-in or developer-tools setup; those are not needed for basic monitoring.

Run `visualizer doctor` in Terminal to see which approvals it can detect and what is still needed; it is not a complete macOS permissions audit.

## Where Visualizer looks

visualizer checks known tool folders, not the whole disk. A folder chosen on the tool's page in **Settings → Providers** (**Choose folder…**) wins over an absolute environment override visible to the visualizer process; otherwise the default below is used. A Finder-launched app may not inherit variables set only in your shell.

| Tool | Default location | Override |
| --- | --- | --- |
| Claude Code | `~/.claude` (account identity in `~/.claude.json`), plus T3 Code's own Claude folders (see below) | `CLAUDE_CONFIG_DIR`; with a custom root, identity is `<root>/.claude.json`. One that points inside `~/.t3/userdata/providers` is read as a T3 Code folder, not instead of `~/.claude` |
| Codex CLI | `~/.codex` (`sessions`, `archived_sessions`, `auth.json`, goals), plus T3 Code's own Codex folders (see below) | `CODEX_HOME`. One that points inside `~/.t3/userdata/providers` is read as a T3 Code folder, not instead of `~/.codex` |
| Hermes | The hidden, dot-prefixed `hermes` folder in your home; each profile is `<Hermes root>/profiles/<name>` | `HERMES_HOME`; profile directory names keep their case |
| OpenCode | `~/.local/share/opencode` (`opencode.db` and `auth.json`) | `XDG_DATA_HOME` selects `<data home>/opencode` |
| GLM / Kimi via OpenCode | The selected primary OpenCode folder's `auth.json`, records `zai-coding-plan` / `kimi-code-plan-global` | Same OpenCode folder selection / `XDG_DATA_HOME`; each reader must be enabled separately |

For each Hermes profile, visualizer also checks these paths relative to that profile folder: `home/.claude`, `home/.codex` and `home/.local/share/opencode`, with Claude identity at `home/.claude.json`. These are conventional tool homes inside that profile, not extra per-profile environment overrides. OpenCode's model catalogue uses `XDG_CACHE_HOME` (default `~/.cache`); the registry also resolves `XDG_CONFIG_HOME` (default `~/.config`).

**T3 Code's own Claude and Codex folders.** T3 Code can run Claude Code and Codex with folders of their own. visualizer reads those together with the primary folder, never instead of it. It finds them in two ways: Claude folders under `~/.t3/userdata/providers` that hold a `projects` folder (directly under `providers` or one level down; links are not followed), and the folder an instance names in T3 Code, either with its own folder setting (**CLAUDE_CONFIG_DIR path** or **CODEX_HOME path**) or with a `CLAUDE_CONFIG_DIR` or `CODEX_HOME` entry in its environment variables; as in T3 Code, the folder setting wins. For the second, visualizer reads T3 Code's settings file, `~/.t3/userdata/settings.json`, as a plain file (no link, at most 4 MiB) and takes only each instance's tool, folder setting and the value of that one variable from it; an entry marked sensitive, or kept as a secret, is skipped, and no other variable's value is read. The folder must exist and hold a `projects` folder (Claude) or a `sessions` folder (Codex). These folders count for usage and live sessions, on the Mac and in the Linux collector. A new folder, or one that goes away, is seen within seconds, without a restart. A folder reached twice (a link, a setting, the environment) is read once, and a transcript or rollout found in two folders counts once. A folder chosen in Settings and your own `CLAUDE_CONFIG_DIR` or `CODEX_HOME` keep their meaning. A `CLAUDE_CONFIG_DIR` or `CODEX_HOME` inside T3 Code's provider folders, which visualizer inherits when it is started from a T3 Code terminal, is read as one of T3 Code's folders, so `~/.claude` and `~/.codex` stay the primary folders and a launch from Finder and one from T3 Code read the same folders. A `CLAUDE_CONFIG_DIR` or `CODEX_HOME` naming a folder anywhere else selects the primary folder, as in earlier releases, even when a T3 Code instance also uses that folder: visualizer cannot tell a variable T3 Code passed on from one you exported. So for an instance folder outside `~/.t3`, starting visualizer from that instance's terminal makes its folder primary, with its sign-in, limits and status line, and starting it from Finder makes `~/.claude` or `~/.codex` primary and reads that folder as T3 Code's. Limits and accounts come from the primary folders only: a T3 Code folder's sign-in is never read, and a Codex rollout in a T3 Code folder never feeds Codex limits or goals, and a Claude status-line capture counts only when its session ran in the primary Claude folder (or, while visualizer reads no other Claude folder, in one it does not read, as before; never under `~/.t3`). Only the usual Codex install locations are trusted as the running `codex` program; a T3 Code folder never is. visualizer never writes to these folders: the status line goes only into the primary Claude folder, when it has none, never into a folder under `~/.t3`, and one that is already there is left as it is. A folder outside `~/.t3` that you made primary, in Settings or with `CLAUDE_CONFIG_DIR`, is your own Claude folder and gets the status line as before, even when a T3 Code instance also uses it. The tool's page and **Detected folders** list each one as `Claude · T3 Code · <name>` or `Codex · T3 Code · <name>`, without a folder chooser; `visualizer doctor` says how many are read.

Each tool's page in **Settings → Providers** shows its folders with their directory health, and **Settings → Diagnostics → Detected folders** lists every folder read-only: `found`, `missing`, `permissionDenied` or `unsupportedFormat`. These are folder checks, not a guarantee that every file format inside is supported. Use **Choose folder…** on the tool's page, select that tool's data folder (for OpenCode, the `opencode` folder itself), then **restart visualizer** to reconnect all readers. **Reset** removes that chosen root and returns to environment/default detection. Profile rows are discovered under the selected Hermes root and have no separate folder chooser. Paths stay in this local Settings view, not network source diagnostics. The command-line equivalent of **Choose folder…** and **Reset** is `visualizer settings set sources.folder-claude PATH` (also `-codex`, `-hermes`, `-opencode`); an empty value puts detection back. It prints the folder home-relative, never the full path.

## Self-hosted models

Detection uses the model name Hermes or OpenCode records, not a probe of your inference server. A recorded private endpoint identifies the machine; if the tool records no host, Visualizer does not guess one. If a server reports one generic name such as `default`, all its usage is one bucket.

For per-model tracking, configure your inference server to report each model's real name.

Open **Settings → Connections → Self-hosted** to see detected machines and each machine's model names with token totals. Edit a machine's display name and choose **Save name**. Under a detected model, type part of a name (for example, `qwen`) to search the tracked pricing catalogue, then pick a result, or type your own display name and choose **Save model**. The command line does the same for a model's name and prices: `visualizer names models`, `names models set HOST MODEL NAME --input USD …` and `names models remove HOST MODEL`.

A catalogue match uses its published price. For a name with no catalogue price, optionally enter USD per million tokens for **input**, **output**, **cache read** and **cache write**. Prices must be non-negative decimals up to 1,000,000, with at most six decimal places. Empty fields add no money; leave all four empty for local inference. Usage still counts tokens and shows **no price · N tokens**, not an unavailable valuation. User-entered rates are labelled **your price**, distinct from published catalogue rates. These amounts are **API equivalent / not a bill**.

Names and rate settings are local to this Mac, keyed by private host and the model name the tool recorded. Saving changes the query-time display and estimates without rewriting ledger facts or stored money, and without re-ingestion. Analytics and report publications refresh from the existing ledger. When Other machines sharing is enabled, projected estimates carry their pricing label, not the private host or your rate settings.

## Find your way around

- **Menu-bar panel:** a quick view of limits; click a Claude or Codex header to show its sessions. The wide rectangular gear at its top right opens the dashboard window on Settings. The footer has small grey **Dashboard / Quit** links.
- **Dashboard:** session details, analytics, weekly views and usage reports, including Hermes and OpenCode sessions. Its Settings gear is a plain icon.

Settings pages appear in this order: **Appearance**, **Providers**, **Projects**, **Notifications**, **Connections**, **Storage**, **Diagnostics**. Only one copy of visualizer runs at a time; opening it again brings the existing copy forward.

- **Settings → Appearance:** Retro CRT (default), Standard, accent colour (Standard only: visualizer's purple or your system accent), the CRT refresh sweep (Retro only, on by default, off while Reduce Motion is on), menu-bar appearance and layout.
- **Settings → Appearance → Show in Dock / Show in menu bar:** where visualizer shows itself. A new installation shows in the menu bar only (and in the Dock while one of its windows is open). The two switches are independent; both may be off for CLI/macros-only use. Open visualizer from Finder or Spotlight, use macOS `open`, or run `visualizer launch` to bring the dashboard back, without changing either switch.
- **Settings → Appearance → Sections:** one list of the dashboard's sections (Overview, Claude, Codex, Other plans, Hermes, OpenCode, Antigravity, Blob World, Analytics, Usage reports). Drag a row, or use its arrows, to change the order, and set each to **Show / Auto / Hide**. Show keeps a section visible, Auto shows it once there is something to show (for example, a tool you have used on this Mac), and Hide removes it. Overview, Analytics and Usage reports always appear on Auto. Hiding Claude, Codex or Other plans also hides them in the menu-bar panel. **Reset to default** restores the original order. In compact mode, the Overview section holds the one-line task, agent and alert summary.
- **Settings → Appearance → Dashboard → Overview:** **Follow dashboard mode** (the default) keeps that one-line summary in compact mode and the full overview panel in detailed mode. **Always large** shows the full panel in both modes; session rows still follow the compact-mode button, and in compact mode the Active tasks and Active agents chips and their popovers stay. Only the one-line alert chip is not shown next to the panel's own Alerts list.
- **Settings → Appearance → Energy → Energy saver:** off by default. When on, visualizer does no display work while nobody is looking: with no visualizer window, menu-bar panel or Blob World window on screen and no web-dashboard page open, live clocks, timers and animations stop and Blob World freezes. Data collection keeps its normal pace: sessions, the usage ledger, limits, sharing with other machines and notifications. The next look shows the last picture at once and catches up within a second. While macOS Low Power Mode is on, the energy saver is on whatever the switch says, and Settings says so. The command line uses `visualizer settings set energy.saver on`.
- **Settings → Notifications:** choose which events should notify you.
- **Settings → Providers:** one row per tool and account with its state and main reading; unused ones sit under **Not in use**. A provider's page holds everything about it: its account state and what to do about it, its key (save, retry, remove), which limit bars show, its monthly spending limit, its folders (**Choose folder…**) and its profiles. Monthly spending limits for other pay-as-you-go accounts are at the bottom of the list.
- **Settings → Projects:** profiles grouped by project, one collapsible row per project. Select profiles in any group and **Move to…** another project or **Archive** them together; archived profiles are collapsed at the bottom, with project groups below.
- **Settings → Connections:** Other machines (each machine one row with its state; click it for its addresses and key), **Share this Mac**, Web dashboard, Blob World, Access keys, Agent access, Self-hosted and the Access log. The connections start off on a new installation.
- **Settings → Diagnostics:** where each limit reading comes from, the price list checks and every folder visualizer reads (read-only).

### Overview activity

The Overview combines this Mac’s live sessions with fresh sessions from configured Other machines. Remote rows keep their machine tag.

When a Linux collector starts or a tool takes longer to read, **Settings → Connections → Other machines** lists the tools still being read. Sessions from other tools keep updating. An **Out of date** machine still answers, but its old sessions disappear until fresh data arrives.

**Active tasks** counts branches doing work, including delegated work while the main turn waits. **Active agents** counts working child agents, not profiles or conversation roots. These are different from the header's main-turn Working count and Hermes's open/in-use conversation count. Identical conversation titles retain their separate short identifiers.

Other machines child lists can be missing or limited, so a reported agent count is marked **known** and **Agent activity may be incomplete** is shown rather than claiming a complete cross-machine zero. Local rows without authoritative operational status also disclose incomplete coverage. Old timers, context readings, completed children and unavailable operational states do not establish active work. Alerts and recent events remain explicitly **this Mac**; they are not imported from the other machine.

## Read a session

A session row identifies the tool, model and activity. Expand it for the details that tool supplies. Working means activity is in progress; Available means the conversation is waiting and can be resumed. Tool-specific evidence determines whether it is still live. Child agents can keep working while their parent waits for input.

Context use describes how much of the model's working window is occupied. It is different from a subscription limit. The browser dashboard shows the percentage with the tokens used and the window size, for example **39% · 390k / 1M**, even on a collapsed row; when the window size is unknown it shows only the percentage. Click or tap a session row to open or close its details. An unavailable reading means there is no usable measurement; it is not zero.

Tool support differs: Claude has cache-write/cache-read detail, while Codex reports cached input without a separate cache-write count. Source-reported costs and estimates stay labelled. Cost totals are estimates from local session logs; your provider bill is authoritative. A row tagged with another machine is read-only.

A session is named by the first of these that exists: its T3 Code thread title, the title the tool itself recorded (Claude Code's custom or generated title, Codex's thread name), then the repository or folder it works in. Dated folders (such as `2026-12-21` or `2026.12.21`), hashes in either case, session IDs and worktree names are never shown as names, and a title that is nothing but one of those is skipped for the next name; a title with words, such as **2026-12-21 notes**, is shown as written. A session with nothing better reads, for example, **Codex session**. When two live sessions on one machine would show the same name, in any tool, the one that started later reads **name 2**; T3 Code thread titles are never changed. The Mac and the Linux collector name sessions the same way. An agent that Codex started shows no token count when Codex recorded none for it (**—** in the agents table); **0** means a recorded zero.

Rest the pointer on a live row to see what the row itself does not show: a long title in full, and the project, machine, branch, start time, tokens and cost where they are known. The branch and project appear only on the machine running the session. **Not fully priced** means that a price is missing for some of the usage. A row with nothing to add has no popover.

A session leaves the live list when it ends. A thread you settle or archive in T3 Code leaves as soon as it is idle; while it still works, waits for you or has agents running, it stays. This is the same for every tool, on the Mac and on Linux. Usage reports keep its history.

For a detected Claude Code, Codex, or OpenCode session, visualizer can show its T3 Code V2 thread title when an exact match is available on the machine running the session, regardless of where the T3 window is open. Earlier runs of the thread, runs handed to another tool and threads without a T3 project count too. A title that contains a private path is cut before the path. A failed refresh keeps the last titles visualizer could read. When no exact title is available, known T3-linked OpenCode sessions use a generic label so they don’t show an old copy of the T3 title. To send approved titles to another Visualizer, enable **Share session names** on the session’s machine. When it’s off, the Other machines peer connection (8078 by default) and its legacy fallback (`/api/state` on 8077) show generic session names, including for standalone OpenCode sessions. The native app still shows local names. The built-in Web dashboard uses its own network and key settings.

### Claude Code sessions started by another session

A Claude Code session can start Claude Code again as a subprocess, for example from a script run in its shell. When the session that started it is listed, the subprocess appears under that session's row as one of its agents, named **Headless agent N** and numbered after any headless agents started in the parent's own folder. Its usage counts in the parent's totals. It is no longer a top-level row: it adds no Claude Code row or count, no recent event and no notification of its own. If the parent is itself listed under another row, the subprocess goes under that same row.

When the parent is not listed (for example it has ended), the subprocess stays a normal session row. visualizer recognises a subprocess only from the record Claude Code writes in its transcript naming the session that started it; the folder it runs in never decides. A subprocess leaves the list when its process exits, like any session. A Linux machine read through Other machines lists its subprocesses the same way.

The Claude Code **This week** detail on the Mac keeps this after the subprocess exits. Its usage stays in the entry of the session that started it, whether that session is still running or ended earlier in the week, and it adds nothing to the week's session count. A subprocess whose parent is not in this week's history keeps an entry of its own and counts once. If the parent ended while visualizer was closed, its entry has no name and is not listed, so the subprocess keeps its own entry. Past weeks are shown the same way. The saved weekly file still holds each session's own record, so imports keep every project and amount; weeks saved by earlier versions name no parents and stay as they were. Sessions that only share a folder are separate sessions there: each counts once.

### Claude Code sessions in the same folder

When several Claude Code sessions share a working folder, the oldest holds the row. Newer sessions appear under it as **Headless agent N**. Each T3 Code thread has its own row, including Codex threads. When a Claude process exits, an idle T3 thread in the same folder keeps its own name and activity. Sessions unknown to T3 Code stay under the oldest. This grouping is separate from how visualizer recognises a subprocess.

On the Mac and in the Linux collector, an open background shell or monitor in a grouped session keeps a background-work badge on the row until the task finishes, expires or its session exits. The row can still say **Available**. Background work alone starts no timer and adds no **Active Tasks** entry, on this Mac or for a row read from another machine. If a child is working, the session still appears in **Active Tasks**. The Mac and Linux collector share up to 100 live children per session, giving working children priority over idle ones.

A Linux collector sends its rows' open shell and monitor counts, so its rows show the same counts as a Mac's. An older Linux collector sends no counts, so its row with background work can still appear under **Active Tasks**.

On the Mac, **Turns** shows only the oldest session’s own turns, so **Last**, **Best** and **Avg** describe that session. Grouped turns still count toward the weekly turn count and tokens per turn along with their usage.

### Concurrent Hermes conversations


Independent conversations in one Hermes profile have separate rows under an explicit profile group. Provider headers count the top-level rows, using the same Working/Available state as each row: a grouped profile counts once even when its conversation details are expanded. An available root inside a working profile does not add another ready row. Global activity totals and exported counts still describe individual conversations. One live conversation reads **Example**; several read **Example 1**, **Example 2**, and so on, ordered by the conversation's original start. The sending Mac assigns these names once, so compact and detailed rows, the other machine, Blob World and the web dashboard agree even when some rows are hidden. The session title is in the hover tooltip, not the row name. A proved compression continuation keeps its original conversation identity; a chat reset starts a new conversation and immediately hides its predecessor, without a duplicate-row grace period. The gateway route identifies the current chat even while reset metadata is arriving. Delegated agents remain under their owning conversation. Missing or cyclic ancestry stays diagnostic-only; it does not add internal warnings to rows or headings or authorize profile-wide history.

A conversation must have at least one message or nonzero token/context telemetry to appear anywhere: empty routed sessions do not create rows, Blob World characters, counts, exports or recent events. Hermes shows **Working** for a turn owned by the live gateway or covered by a live turn lease. When the gateway's ownership cannot be verified, Visualizer uses the turn lease, or the existing recent-activity fallback on older databases. Approving a command does not make a running turn **Available**. Pending approvals are not exposed to Visualizer's passive readers, so a blocked turn with a verified admission is shown as **Working**, not **Waiting for approval**. **Available** means a resumable conversation with real context. An open, unrouted CLI/worker conversation stays available for one hour after its last activity; an attached routed chat with context remains available while its gateway runs. Other ended conversations retain the existing two-minute grace; reset predecessors have no grace. **Hide idle** and **Hide sleepers** hide Available conversations, not empty sessions (which never appear). Local and receiving-Mac counts exclude dead history. Unknown context is never drawn as a full Blob World body.

Context and activity belong to the individual conversation. Expanded runtime, cache and tool totals include only its proved root/continuation chain and delegated descendants. Agents are newest first: the newest ten are shown initially, with **Show all (N)** for the complete proved local history. Network decoding retains its independent safety limits. Subscription limits, weekly usage and cost accounting remain profile-level; extra rows do not multiply them or invent per-root weekly totals. Retained observations preserve their source time and cannot by themselves keep a conversation working or in use. Other machines name sharing still defaults off: rows use an anonymous profile label with the same sender-assigned number, with no title in tooltips or payloads. Older peers without the optional grouping block remain supported and are not grouped by guessed name prefixes.

Recent events retain up to twenty finishes, displaying the newest six in either native layout. A live conversation keeps its finish regardless of age; once it disappears, its event remains for one hour. There is one latest finish per conversation. At the storage cap, gone conversations are evicted first, oldest first, then the oldest live event only if all twenty retained events belong to live conversations. Older live finishes can therefore reappear as newer closed events expire. Both native layouts use the same timestamp: **15:42**, **Yesterday 15:42**, or **27 Oct 15:42**.

Visualizer reads stock Hermes metadata; no modified Hermes is required. A profile grouping key is presentation data, not proof of who launched another profile or terminal process. Missing optional process relationships remain unknown rather than being guessed.

## Limits and missing readings

The web dashboard follows the **serving Mac’s** Claude/Codex row choices, including on an Other machines tab. As in the native app, a hidden **current** row returns at **80% or above** for safety. Stale/last-known rows never override a hidden row. Display choices do not stop collection or change the quota observations shared with a peer.

Open **Settings → Providers** to see two independent views of this Mac. **Local activity** counts sessions by tool and recorded backend. Unknown includes custom or missing backends. The overview omits names, paths and session details. An empty list means no sessions were observed. Unavailable means there is no local snapshot yet.

**Account readings** shows the source and last known state for each feature. Opening the page uses the same local snapshot as [`visualizer providers directory`](CLI.md#providers) without starting a scan, checking credentials or contacting providers. The command also works on the Linux collector.

- **Claude and Codex** use existing sign-ins. If asked to sign in again, use Claude Code or the tool managing your Codex account (Codex, Hermes or OpenCode). **Unknown** can mean the checks disagree. **Diagnostics** has more detail.
- **GLM and Kimi** use OpenCode’s plan keys only after you opt in. Open the row to review **Details**. An enabled reader can still be waiting for limits.
- **Nous Portal** uses a separate Hermes sign-in. For **Not checked yet**, choose **Check now** first. For an expired sign-in, open **Sign in** and follow the Terminal and browser steps.
- **DeepSeek and OpenRouter** have optional balance keys. **Key saved** confirms storage only. If the key cannot be read, follow [Provider balance keys after an update](#provider-balance-keys-after-an-update). **Refresh** does not request Keychain approval. See [Provider setup](API-KEYS.md).

Limit and balance collection starts with the app, without opening a window or starting a session. Hiding sections/providers, collapsing rows or using Hide idle / Hide sleepers changes display only. Claude account reads do not require a sessions folder; Codex does not require Hermes. Registry-discovered Hermes/OpenCode usage and CLI history (including Codex `archived_sessions`) are collected independently of live rows. A failed source does not make another source's usage disappear.

**Codex context:** a positive session-reported window takes precedence and survives omitted fields for the same model. Without it, an exact registered model can supply a maximum marked **Est.**; it is not a measured runtime limit. Unknown models stay unavailable while genuine input tokens remain visible. Model changes, replay/truncation and explicit invalid limits clear the previous observation, not lifetime token/cost totals. Estimates do not produce exact-capacity notifications. Native rows, the browser, Other machines and Blob World carry the same provenance (`contextCapacitySource`: `observed`, `estimated` or `unavailable`); older payloads remain supported.

**Hermes context:** Visualizer uses the configured context limit that applies to the session or the matching window Hermes recorded for the model and route, falling back to a built-in route-aware limit for certain GPT models. If capacity is still unknown, measured tokens can appear, but not a percentage, capacity bar or capacity alert.

Claude's status-line capture supplies local rate-limit readings. On launch, visualizer writes `~/Library/Application Support/visualizer/capture-rates.sh` and adds a `statusLine` entry to `settings.json` in the selected (primary) Claude folder only if one is absent, never in another Claude folder it reads, and never in a folder under `~/.t3`, which T3 Code manages. It preserves custom status lines. Each capture holds Claude Code's own status-line data, including the path of the session's transcript; a capture counts toward the Claude bars, and their saved history, only when that transcript's own Claude folder (the one holding its `projects` folder) is the primary Claude folder, by its path or where a linked folder leads. Claude folders can sit inside one another: a transcript of a T3 Code folder inside the primary one never counts, and one of a primary folder inside a T3 Code folder always does. A capture from a session in another Claude folder, such as one of T3 Code's, which can be signed in to another account, never counts. That includes a status line an earlier visualizer release added in a T3 Code folder; visualizer leaves that entry in place. A capture without that path, or from a Claude folder visualizer does not read (nested in the primary one or beside it), counts only while visualizer reads no other Claude folder, as in earlier releases; `~/.claude` counts as one it reads when another folder is primary. Once a T3 Code or profile folder is read, such a capture no longer counts, on purpose: a separate Claude config folder can be signed in to another account, and earlier releases mixed them. A capture from a folder under `~/.t3` never counts. Account-usage readings can supplement this, including the Fable window.

If Claude bars are unavailable:

1. Start or continue a Claude Code session and let it produce a new status update.
2. Open **Settings → Diagnostics** to check where the readings come from.
3. If you use a custom status line, have its script forward the same input JSON to the capture script before drawing its own output. Back up your settings before editing them. The capture command is:

   ```sh
   bash "$HOME/Library/Application Support/visualizer/capture-rates.sh"
   ```

Do not overwrite a custom status line merely to fix a bar. Other tools and optional [capacity readers](CAPACITY-CONNECTOR.md) have their own sources. A stale reading is not a fresh zero.

If Claude Code is signed out or its sign-in has expired, Claude’s limit rows can say **Waiting for Claude login**. Sign in again in Claude Code (`/login`); visualizer does not sign in or renew credentials for you. A timeout or access refusal does not establish that you are signed out. Check **Settings → Diagnostics** for the source’s last attempt. Last-known values retain their original observation time; a fresh, proven same-account reading can still supply the current window. If a successful read omits the five-hour window, the old reading is superseded, not replaced by a guessed zero.

### Provider balance keys after an update

After an update, macOS can stop visualizer from reading a saved DeepSeek or OpenRouter balance key. In **Settings → Providers**, open the affected provider. Under **Key**, find the Keychain item next to **Saved key** (`com.driptothebone.visualizer.deepseek` or `com.driptothebone.visualizer.openrouter`).

1. Open **Keychain Access** and search for the item name shown.
2. Open the item and choose **Access Control**. Add only visualizer. Do not choose to allow all applications.
3. Save the change. macOS may ask for your login password; only you can give it.
4. Back on that provider’s page, click **Retry** next to **Saved key**. Repeat for the other provider if needed.

**Or save the key again.** In **Settings → Providers**, open the affected provider. Under **Key**, expand **Replace key**, paste the key and click **Save key**. visualizer removes the old Keychain item and saves the key as a new item created by the running copy, which can read it now and after a restart. You need the key itself; a saved key cannot be shown again. If the save fails, the page says why, and shows no saved key when the old item is already gone.

**Retry** does not grant access, ask macOS for permission, or change the key. It reads the saved key once more, without a prompt, and then reads the balance. Each key then shows one result: **Checking…**, **Key read again** (the key and balance were read), **Still can't read key** (check step 2 and retry), **No key saved** (add the key in that provider's details), or **Read failed** (the key was read but the balance request failed). Retry is offered only for a balance key that cannot be read and is not already being checked. It does not touch Claude, Codex, GLM, Kimi or Nous sign-ins, or the per-key spend read from Hermes profiles. Restarting visualizer also works. **Add key**, **Replace key**, **Refresh** and **Remove key** stay in each provider's details.

### Two accounts of the same provider

Each Claude or Codex limit belongs to an account. The Mac app and browser dashboard use the newest usable reading for each window.

- **Linked machines.** One account has one set of limits. The five-hour and weekly readings can come from different machines. **Settings → Diagnostics** lists the reader and observation time for each available window.
- **Two different accounts.** Two verified account identities get separate rows. An unidentified reading can join the sole known account. When there are several verified accounts, visualizer leaves unidentified readings out.
- **Last-known limits.** Readings older than 15 minutes show their age. The browser shows saved readings only when the provider has no current reading. On Mac, a saved reading fills its window’s existing row. Removing a connection or refusing its access hides that connection’s saved history.
- **Switching accounts on one Mac.** Readers recheck account identity before publishing; an old observation does not become the new account's reading. Until a new read succeeds, the current value may be unknown. Cached historical values keep their original account and timestamp; a reset never supplies an invented 0%.
- **Several Codex sign-ins on one Mac.** Standalone Codex, Hermes global/profile credentials (including rotation pools), profile-local Codex homes and OpenCode's `openai` OAuth sign-in are checked independently of live conversations or profile model selection. The same proven account is read once; distinct accounts get labelled limit rows. No token refresh or auth-store write is requested. Claude's collector also checks discovered Claude homes (not T3 Code's own Claude folders) and deduplicates proven account IDs, but the current main Claude bars select the first result; separate simultaneous Claude account cards are not supplied.
- **Usage and cost** are counted per Mac and per tool, not per account. Every request is counted once, whichever account made it, but reports cannot split one Mac's usage between two accounts.
- **GLM and Kimi** readings carry no account proof, so they are never combined across Macs. Each Mac shows its own reading, or the other machine's when it has none.

## Open the dashboard on your phone

The web dashboard runs **inside visualizer**. Leave the app running on the Mac. No Python setup or Services Hub is needed. Fresh installs expose neither LAN nor Tailscale. After enabling a network, new sharing setups allow read-only access without a key. Enable **Require approved device/key** independently on LAN or Tailscale to require an **access key**. Existing enabled protected setups retain protection on upgrade; no keys are removed or replaced.

### First, turn on the dashboard

1. On the Mac, open **Dashboard → Settings → Connections → Web dashboard**.
2. Turn on **Web dashboard**. Wait for **Running**.
3. Click **Open in browser** (or run `visualizer dashboard open`) to check it on the Mac (`http://127.0.0.1:8077/`). This Mac needs no key.

### Create a key for the phone (when network protection is enabled)

Skip this step if the chosen network does not require a key (the default on new setups).

1. Open **Settings → Connections → Access keys** and click **Create key…**.
2. Name it after the device, for example `phone`. Tick the **Web dashboard** scope. Choose an expiry (**Never**, **30 days**, **90 days** or **1 year**).
3. The secret is shown **once**, with the addresses to open on the phone. Keep it on screen until you have typed it on the phone. Visualizer stores only a salted hash of it; if you lose it, revoke it and create a new key.

The same step in Terminal prints the secret and the addresses:

```sh
visualizer keys create phone --scope dashboard --yes
```

Run it in your own Terminal, not through an agent, which would see the secret in its output; an agent follows [Agent setup](AGENT-SETUP.md#6-network-and-keys) instead.

### Option A: Tailscale

1. Set up Tailscale on the Mac and phone using your own account, and connect both to the same private Tailscale network.
2. Turn on **Tailscale** on visualizer's Web dashboard page (or `visualizer network dashboard tailscale on --yes`). Local network can remain off.
3. On the phone, open the Tailscale address shown under **Open on another device**, including `http://` and port `8077`, for example `http://100.101.102.103:8077/`.
4. If **Require approved device/key on Tailscale** is off, the dashboard opens without a key. If it is on, sign in with the dashboard key at `/login`. Your tailnet access rules must allow the phone to reach this Mac.

If you share your tailnet, turn on **Require approved device/key on Tailscale** on the same Settings page (Standard and Retro), or run `visualizer network dashboard tailscale-require-key on`. It defaults off and persists. When on, create a dashboard key and sign in at `/login`, just as on LAN.

### Option B: the same Wi-Fi

1. Connect the phone and Mac to the same trusted Wi-Fi network (a Mac on the same wired network also works).
2. Turn on **Local network (Wi-Fi/LAN)** on the Web dashboard page (or `visualizer network dashboard lan on --yes`).
3. Open the **Open on another device** address shown there, the exact `http://…:8077/` address, in the phone's browser. Do not use `127.0.0.1` on the phone: that means the phone itself.
4. If **Require approved device/key on LAN** is on, type the key at `/login`, not in the URL. Otherwise there is no sign-in.

Local-network HTTP is unencrypted, even with a key. Use a trusted network; do not forward port 8077 through your router.

### No key yet?

With a network's key requirement on but no valid Web dashboard scoped key, that network stays closed and the page says **Create a key first**. `visualizer network status` reports `closedReason: "no_key"`. Create the key; the network opens at once, without restarting anything. With protection off, no key or sign-in is required; the request log still records LAN/keyless or Tailscale/keyless. Neither mode permits remote settings changes.

Default Tailscale access does not need a key and is not affected by revoking or expiring keys.

### Staying signed in

After you sign in, the browser keeps a sign-in cookie, so you do not type the key again while visualizer keeps running. You sign in again after visualizer restarts, after a network switch changes, or when the key expires or is revoked: a revoked or expired key is refused at the phone's next request.

### Check access or turn it off

Keyless Tailscale requests appear as **Tailscale/keyless**, with the caller address and result. No forwarding header can grant this access: it requires the actual Tailscale interface and a Tailscale peer address. To remove keyless access, turn off Tailscale or turn on its key requirement; revoking keys alone does not remove it.

Open **Settings → Connections → Access log**. It lists recent dashboard and Other machines requests with the network, the device's address, the **key name** and the result, for example **Allowed · phone**, **Refused · wrong key**, **Refused · no key**, **Refused · expired key**, **Refused · revoked key (old-laptop)** or **Refused · key not allowed here** (a real key without the needed scope). Repeated wrong keys are slowed down on the web dashboard's network addresses. Each address is counted on its own: after 5 wrong keys it must wait 30 seconds before its next key is judged, twice as long after each further wrong key, up to 15 minutes. IPv4 and Tailscale addresses are counted only this way, so one device with an old key there does not lock out the others. Other IPv6 addresses (on the local network) are also counted together by their /64 network, because a device can give itself new ones: once the addresses in one /64 add up to 20 wrong keys (at most 5 counted per address), every address in it must wait too (30 seconds, then twice as long each time it trips again, up to 15 minutes) before a new sign-in or `Authorization` header key is judged. So several devices with old keys on one IPv6 network can hold off each other's sign-ins; revoke or replace old keys. A browser that is already signed in is not affected, and a key that works clears only its own address. (The Other machines listener does not slow down wrong keys; a generated key cannot be guessed.) **Show more** expands the list and **Clear** asks before clearing it. The log never records a key's secret, cookies, request bodies or response contents. In Terminal: `visualizer access-log`.

Turning off **Local network** or **Tailscale** closes that route. Turning off **Web dashboard**, or quitting visualizer, stops its dashboard listener. Revoking the phone's key signs that phone out at its next request.

### Choose how it looks

The dashboard has two looks. Pick one from **Theme** at the top of the page:

- **Retro CRT** (the default): the dark neon look with the pixel font, like the app's Retro theme.
- **Standard**: the plain Mac look of the app's Standard theme, with the system font, rounded cards and a purple accent. It follows the device's light or dark mode.

The colours that tell you something mean the same in both looks: blue is working, cyan is agents working, green is free, yellow to red is how close a limit is, and gold is something finished. Each browser remembers its own choice, so the phone and the Mac can use different looks.

Tap a provider's header (Claude, Codex, Hermes and so on) to fold its sessions away, like the provider sections in the app's dashboard; the header keeps its session count. Each browser remembers which providers are folded, for every Mac. On a phone the machine tabs scroll sideways in one row; an arrow at the edge shows that more tabs are hidden that way.

If the phone cannot connect, check the app is running, the correct switch is on, and the address is still current. Guest Wi-Fi may isolate devices. If the Mac reports **Couldn't start**, check the stated error; an older dashboard server may already occupy port 8077. Stop that service through its own controls if you still use it.

## Access keys

Access keys are how other devices prove they may use this Mac's listeners: a phone or a Raspberry Pi reading the web dashboard, or your other machines reading this one. Manage them in **Settings → Connections → Access keys**, or with `visualizer keys` in Terminal.

- **Create.** Give each device its own key with a name (`phone`, `laptop`, `raspberry-pi`), one or more scopes, and an optional expiry. The secret is shown once: copy it exactly. **Create key…** on the Other machines page defaults to **Other machines** only; on Web dashboard it defaults to **Web dashboard** only. Generic Access keys also defaults to Web dashboard. Selected capabilities stay visible; expand **Key capabilities (advanced)** to change them. A key grants access but does not enable a feature or network.
- **Scopes.** **Web dashboard** (`dashboard`) lets a device sign in to the dashboard. **Other machines** (`peer`) lets your other machines read this one. No key can change a setting or create another key.
- **List.** Each key shows its scopes, when it was created, when it expires, when it was last used and over which network. A **legacy** badge marks a key imported from an older version's access token.
- **Rename.** Renaming keeps the secret; the device keeps working.
- **Revoke.** Revoking one key leaves the others working. The device using it is refused at its next request, and the access log shows **revoked key** with its name. Revoking a key that is already revoked changes nothing.
- **Expiry.** An expired key stops working on its own; the access log shows **expired key**. Create a new key to continue.
- **Imported keys.** `legacy-dashboard-token` works at the sign-in page as the old token did. `legacy-shared-token` keeps an existing Other machines pairing working, including one made while this Mac ran 1.3.26 with a key created on a newer Mac. Revoke them once each device uses its own key. Replacing `legacy-shared-token` is recommended once both Macs run this version: the Other machines listener does not slow down repeated wrong keys, so it relies on keys that cannot be guessed. A generated key (256 random bits) cannot be; a token chosen by hand might be.
- **One running copy.** Only one running copy of visualizer can change keys. Opening visualizer again brings the existing copy forward rather than starting a second app. Manage keys in that copy. The key list also has a separate writer lock: an isolated test host or a process still quitting can temporarily hold it, so wait for that process to finish if the list is unavailable.

**Require a key from this Mac too.** Off by default: any program on this Mac, under any user account, reaches the web dashboard and the Other machines listener on loopback without a key. Turning it on asks them for a key too; on a Mac shared with other user accounts, turn it on. Blob World is exempt: while it is on, `127.0.0.1:7777` serves the same session state as the Other machines listener to any program on this Mac, with no key, plus the other machine's sessions while Other machines' blobs is on. Turn Blob World off if Require a key from this Mac too must keep that state closed. This is not a wall against software running as you: such software can read your files and can use the command-line tool to create a key or turn the setting off.

## Other machines and Blob World

**Other machines** shares sessions and usage with other machines, Macs or Linux collectors, each listed under its own name with its platform. Each machine is one row with its state. Start with one direction: a machine's page holds its LAN/Tailscale destination IPs and **Key created on that machine**. Both IPs are alternative routes to the same computer. **Share this Mac** holds this Mac's independent **Allow LAN** / **Allow Tailscale** incoming switches, listening addresses and key creation. Those switches do not fill in the other machine's IP. Create the key on the Mac being read, then save it on the Mac doing the reading; repeat in reverse only if wanted. **Connected** on a machine's row means a fresh snapshot arrived here; **Ready** on **Share this Mac** only means this Mac accepts reads. **Guided setup**, **Connection details** and **Older-version compatibility** are in the collapsed guide at the bottom of the page. **Remove key** asks first. See [two-Mac setup](OTHER-MACHINES.md).

**Share session names** is off by default. Enable it only to share approved display labels with the other machine; off keeps names generic, including OpenCode, on the Other machines peer listener (8078) and the legacy `/api/state` fallback (8077). It does not enable networking or change key requirements. If you separately installed an older Python dashboard, it keeps showing generic names even with sharing on. To enable names there, rerun `setup-peer-dashboard.sh` from the updated dashboard package. **Require a key from this Mac too** is not pairing.

The built-in Web dashboard is separate: its `/api/dashboard-state` and `/state` routes show local session names to anyone allowed by its own network and key settings, even with **Share session names** off. Turn on **Require approved device/key** for each enabled dashboard network if you do not want people without a dashboard key to see those names. Another Mac viewing this Mac's dashboard can leave its own Web dashboard off.

**Blob World** shows sessions as animated blobs in the desktop dashboard. Turn it on in **Settings → Connections → Blob World**. It runs on this Mac only, on port 7777, and needs no key. Besides its bundled scene, it serves the live session state (the same fields the Other machines link shares; see [Privacy](../PRIVACY.md)) to any program on this Mac while it is on, even with **Require a key from this Mac too** on. The browser dashboard also has bundled scene assets; it does not need a separate Blob World process.

Turning local Blob World off does not stop Other machines sharing or the browser dashboard. Stop sharing with the Other machines controls instead.

Use [Self-hosted models](#self-hosted-models) to name a detected model server or set a model name and price. These settings do not start a server or set up Other machines.

## Usage, reports and backups

The per-tool **This week** detail is **This Mac only**, including Hermes. It shows recorded local usage, not a fleet-wide total or proof of complete collection. **No local sessions recorded** does not mean no Other machines activity; collection coverage and remote totals are unknown on that page. Use **Usage reports** for linked-Mac usage. Remote receipts never enter local weekly accumulators or get re-exported as local usage.

Use **Analytics** for history by hour, day, week or month, and **Usage reports** for totals by day, week, month, a custom range or all time. Open a project, model, tool, profile, provider or machine to see its breakdown by the others and its sessions. Search finds any of them by name. A Claude Code or Codex CLI session shows **via T3 Code** when its launch record confirms it, including on paired machines running this version. Costs distinguish recorded charges, estimates and API-price equivalents. Open a model or profile to see which estimates came from the tool and which came from visualizer. Older weekly-only records cannot supply exact daily or hourly detail. See [Usage reports](USAGE-REPORTS.md).

In the app's Analytics, the grouping control offers only what suits the range: **Hour** for Today and Yesterday, **Day** for 7 days, **Day** or **Week** for 30 days and the calendar months, and **Month** as well for longer ranges. The legend and the table list only what has usage in the period, largest first, and the first twelve are followed by one entry that says how many more there are and what they add up to. Click a legend key to see that series alone; click it again to see them all. Right-click a key to hide or show it without the others. The **Model** filter, with a search field when the list is long, shows one model's usage under any grouping. **Table view** has one row per provider, tool, model, billing class or machine with its tokens, cost and share of the period; rows you have hidden are summed in one **Hidden** row, so the rows always add up to the total. A cost shown as "≥ $12.30" has usage without a price behind it, and "no price" has none; its tooltip says how much.

For **Hermes** sessions using Claude Opus 5.6, Fable 5.2 or Mythos 5.2, an updated sender shares the corrected API estimate with linked machines on the next sync. Values reported by Hermes stay unchanged.

For **GPT-6.3 Astra**, visualizer uses [OpenAI Standard rates](PRICING-MAINTENANCE.md#14-december-2026-gpt-63-astra). A single request above 272,000 input tokens uses the higher rate for the whole request. On a Codex subscription, the estimate shows what the tokens would cost at API prices. If an early rollout priced only part of a day, Analytics and Usage reports estimate the full day from the recorded tokens. They use the base rate when individual request sizes are unknown.

For **Antigravity** usage, open **Analytics** and group by **Tool** or **Model**. **Today** and **Yesterday** use the time on each call. visualizer reads conversation databases under `~/.gemini/antigravity-cli/conversations` and T3 Code’s `~/.t3/userdata/providers/antigravity` profiles on the Mac or Linux collector. It skips undated calls. A verified Gemini price shows what those tokens would cost at list rates. Billing stays unknown, and the amount never enters API spend. The separate live T3 session rows have no token totals. Google limits are unavailable because these records contain no quota readings and visualizer does not run a signed-in usage probe.

In **Settings → Projects**, assign each Hermes profile to a Git repository or a named group of repositories. Group sessions use a labelled per-session estimated split from tool workdirs/file paths; no matching repository remains the profile's own work. A Git starting folder always wins. Non-Git folders are not projects. Analytics has **Tool**, **Profile** and **Project** filters, in the app and the web dashboard; each lists every choice with usage, however long the history, and shows a choice's history a moment after you pick it. Usage whose name the other machine does not share is one **Other machine** choice, and a name that cannot be shown is one **Name not shown** choice; a menu never lists an internal code. In the app the menus list only choices with usage in the chosen range, busiest first (your current choice stays); a long list scrolls inside the window and has a search field at the top. A list longer than 1,000 keeps the busiest and says how many it leaves out; their usage still counts in every total. Archived profiles come last in the Profile list, so archiving profiles you no longer use makes room in a long one. Archive old profiles from the same Settings page or the CLI; **Include archived** reveals them in Analytics and Usage reports without changing totals. Expanded report profiles show period-scoped **Sub-agents**, ten newest first with **Show all (N)**. See [Projects and profile history](USAGE-REPORTS.md#projects).

In **Settings → Storage**, use **Download backup…** to save your usage history as a `.visualizerbackup` file, for example to move it to another Mac. On the other Mac, use **Import backup…** or drop the file on that row. Importing checks the file first, adds missing usage, keeps newer records and saves a backup of your current history before it changes anything; importing the same file again adds nothing. Backups up to 256 MB from the current version, or from the previous usage-history version (such as 1.5.38), are accepted. **Clear history…** asks first and saves a dated backup. **Restore last backup** undoes the last clear or import. One storage action runs at a time: while a backup, import, restore or clear runs, Settings and the command-line tool refuse to start another, so try again when it has finished. Backups contain usage history only, not provider keys, source logs or display settings. Use one way to bring in another Mac's usage: importing a backup of a Mac that already shares through Other machines or a folder import can count its usage twice.

The usage this Mac shares with other machines encodes each finished day once; each minute only today, and any older day whose own records really changed (for example a late write or a changed model price), is encoded again. **Full re-check** in **Settings → Storage** (weekly by default; daily or off) rebuilds it from the whole usage history and compares; a difference is logged and the full rebuild is shared instead. `visualizer history recheck` runs one now.

For the older folder-import method, see [Importing another Mac's data](USAGE-LEDGER.md#importing-another-macs-data). Do not send an entire app-data folder to a public issue: it can contain private data.

## Agents and scripts

Use `visualizer` in Terminal or with a local agent to read sessions, limits, usage and the Overview's alerts and recent events (`visualizer status`), and to manage supported settings, keys, budgets and backups. The app links it into `~/.local/bin` at launch. **Settings → Connections → Agent access** shows where and whether `~/.local/bin` is on your `PATH`, with **Remove** (remembered) and **Reinstall**. Commands that share a secret or open access require `--yes`; an agent asks you first. The tool talks to the app over a private socket only your user can open, not over the network. Start with `visualizer --help`, see the [command-line reference](CLI.md), or give an agent the [agent setup guide](AGENT-SETUP.md).

## Troubleshooting

| Problem | Try this |
| --- | --- |
| A session is missing | Start or continue the session, then open the desktop **Dashboard**. Check that the tool’s section is not hidden and that its folder is found on its page in **Settings → Providers**. The menu-bar panel lists Claude Code and Codex sessions only. |
| A provider balance is unavailable | Open that provider in Settings and read its connection status. Follow [Provider setup](API-KEYS.md). |
| New app version still looks old | Quit the running app and open the replacement from Applications. |
| A connection or balance needs Keychain approval after an update | Local monitoring still works. Follow [Restore access to a saved key](OTHER-MACHINES.md#restore-access-to-a-saved-key) for a machine or [Provider balance keys after an update](#provider-balance-keys-after-an-update) for a balance. |
| macOS asks about the local network or incoming connections | Expected the first time you turn on Local network or Tailscale access. Allow it only if you want other devices to reach Visualizer; with both switches off nothing listens beyond this Mac. |
| The page says **Create a key first** | A network switch is on but no key has the matching scope. Create one in **Settings → Connections → Access keys**. |
| The phone shows the sign-in page again | visualizer restarted, a network switch changed, or the key expired or was revoked. Sign in again, or create a new key. |
| Keys cannot be created (`key_store_unavailable`) | An isolated test host or a process still quitting may hold the key list's writer lock, or the app's data folder or key list may not be private to your user. Wait for that process to finish, or fix the permissions, then quit and reopen visualizer. `visualizer keys list` shows the reason. |
| The access log says **Refused · wrong key** | The key was mistyped, or it belongs to another machine. Check it, or create a new one. |
| An amount looks wrong | Check its period, machine, billing class and quality label before comparing it with a provider bill. |
| Where a Claude usage reading comes from | Check **Settings → Diagnostics** for the machine and time of each reading. A computer badge identifies an account this Mac does not have. A shared account keeps one set of bars whichever machine last read the limit. |
| `visualizer` says it is not running | Start the app (`visualizer launch`). The tool never changes settings while the app is closed. |
| `visualizer` command not found | Open **Settings → Connections → Agent access**: Reinstall, and add `~/.local/bin` to your `PATH` if it says so. |

For what is read, stored and shared, see [Privacy](../PRIVACY.md). For upgrades and rollback, see [Migration and rollback](MIGRATION-AND-ROLLBACK.md).
