# Command-line reference

`visualizer` lets you, a script or an agent on this Mac read sessions, the Overview's alerts and recent events, limits and usage, and manage supported settings, network sharing, keys, budgets and backups. It talks to the running app over a private local socket.

- Run `visualizer --help`, `visualizer <group> --help` or `visualizer <command> --help` at any time. Help works without the app.
- Add `--json` to any command for one stable JSON document on standard output.
- `visualizer commands --json` prints the whole command table as data, so an agent can learn it without this page.
- `visualizer settings list --json` prints every CLI setting with its current value, type, allowed values and description.

For a guided setup, see [Agent setup](AGENT-SETUP.md).

## Install

**On by default.** The app links its `visualizer` command into `~/.local/bin` by itself: at its first launch, and at every later launch while the link is missing. Nobody has to click anything. It creates `~/.local/bin` if needed, and links only where the name is free or is already a link to visualizer:

- A file or link there that belongs to another program is never replaced, removed or followed. The app leaves it alone and says so in **Settings → Connections → Agent access**.
- A link counts as visualizer's only when it points at this app's own tool, or into an app whose `Info.plist` names visualizer's bundle identifier. A link into any other app, or one whose app is gone and cannot be checked, is another program's and is left alone.
- A link to another copy of visualizer (for example a test build in Downloads) is kept while that copy's tool exists; one whose tool is gone, in an app that still names visualizer, is relinked to this copy.
- Linking never stops the app from starting. When it cannot link, it says why in Settings and in `visualizer doctor`.
- Linking changes no setting and turns nothing on.

**Remove and Reinstall.** **Settings → Connections → Agent access** shows the location (`~/.local/bin/visualizer`), whether `~/.local/bin` is on your `PATH`, and two buttons:

- **Remove** deletes the link (only a link to visualizer; never another program's file) and remembers that you removed it: later launches do not bring it back.
- **Reinstall** links it again, replacing a link to another copy of visualizer, and forgets the removal.

The same from the tool: `visualizer cli status`, `visualizer cli install` and `visualizer cli remove --yes` (see [App](#app)).

If `~/.local/bin` is not on your `PATH`, add it in your shell profile, or call the tool by its full path:

```sh
~/.local/bin/visualizer version
```

**By hand.** The link is all the app makes. If the app lives in `/Applications`:

```sh
mkdir -p ~/.local/bin
ln -s /Applications/visualizer.app/Contents/Resources/visualizer-api ~/.local/bin/visualizer
```

The program inside the app keeps its old file name, `visualizer-api`; whatever name starts it, it is the full `visualizer` tool. The app also removes an old `~/.local/bin/visualizer-api` link that points at visualizer (another program's file of that name is left alone).

**From a source checkout.** Build the product and link it:

```sh
swift build --product visualizer-api
ln -s "$PWD/.build/debug/visualizer-api" ~/.local/bin/visualizer
```

A source build reports its version as `dev (source checkout)`, and `visualizer doctor` warns that it may not match the installed app.

Updating the app replaces the program the link points at, so it keeps working. The release installer quits the running app by its process name; a `visualizer` command that is running at that moment can stop too. Run it again.

## When the app is not running

The command-line tool changes nothing by itself. Every command that reads or changes app state is one request to the running app over a private control socket, and the app does the work exactly as if you had clicked it in Settings. The tool never opens the app's files, preferences, Keychain items or usage ledger, and never edits them.

So when visualizer is not running, a command that needs it exits **3** with code `not_running`:

```text
visualizer is not running. Start it with: visualizer launch
```

These work without the app:

| Command | Without the app |
| --- | --- |
| `--help`, `help`, `commands` | Work fully. |
| `visualizer version` | Prints the tool's version; `app` is `null`. Exit 0. |
| `visualizer launch` | Starts the app. |
| `visualizer doctor` | Runs its own checks (tool, Tailscale, firewall, first-open approval) and lists the app's checks as `not_running`. Exit 3. |
| `visualizer settings list` | Prints the full settings catalogue with every `value` set to `null` and `"appRunning": false`. Exit 3. |

Settings changes take effect at once in the running app, and show at once in a Settings page that is already open (notifications and server names included). There is no "next launch" mode and no offline edit.

`usage`, `series`, `pricing` and `reports` are answered by the app over the control socket, like every other command.

## Global flags

Global flags work anywhere on the line, before or after the command.

| Flag | Meaning |
| --- | --- |
| `--json` | Print one JSON document on standard output and nothing on standard error. Never asks a question. |
| `--yes` | Confirm a destructive command without a prompt. Required, never asked for, by every command that shares a secret or grants access (see [Secrets and access need `--yes`](#secrets-and-access-need---yes)). |
| `--socket PATH` | Talk to the visualizer listening on `PATH` instead of the default. |
| `-h`, `--help` | Help for any command or group. A lone `--version` is the `version` command. |

`VISUALIZER_CONTROL_SOCKET=PATH` in the environment does the same as `--socket PATH`; the flag wins. Both are meant for tests and isolated copies of the app. The default socket is `~/Library/Application Support/visualizer/control.sock`.

## Output

**Human output** is readable text on standard output. An error is one line on standard error, starting `visualizer:`, sometimes followed by the commands you might have meant. A partially answered command adds `visualizer: some of this answer is unavailable (partial coverage).` on standard error.

**JSON output** (`--json`) is exactly one document on standard output, for success and failure alike:

```json
{"schema":"visualizer-cli/1","command":"keys list","ok":true,"result":{"keys":[],"recoveryNote":null,"requireKeyOnThisMac":false}}
```

```json
{"schema":"visualizer-cli/1","command":"status","ok":false,"error":{"code":"not_running","exit":3,"message":"visualizer is not running. Start it with: visualizer launch"}}
```

| Field | Meaning |
| --- | --- |
| `schema` | Always `visualizer-cli/1`. A breaking change gets a new schema name. |
| `command` | The command's words (`keys create`), or `null` when the words were not recognised. |
| `ok` | `true` or `false`. |
| `result` | The answer. Present on success; also present on some failures where the tool could still answer part of the question (`settings list` and `doctor` without the app, `launch --wait` that timed out). |
| `partial` | `true` when the answer has partial coverage (exit 5). |
| `error` | On failure: `code` (stable), `message` (plain English, never a secret), `exit`, and sometimes `detail` (for example a provider's disclosure text) or `commands` (suggested spellings). |

Rules for the tool's own results (every command's `result`, except the `document` described next): dates are ISO-8601 UTC strings or `null`; money is a decimal string such as `"12.50"`, never a float; missing data is `null` with a reason, never `0`.

`usage`, `series`, `pricing`, `reports list` and `reports show` answer with `result.document`: the read-only query service's own answer document, passed through unchanged, so it follows that document's formats instead:

- Fields whose names end in `Ms` (for example `checkedAtMs`, or `observedAtMs` inside `catalog`) are epoch milliseconds. `generatedAt` is an ISO-8601 string.
- Money is in integer `…Micros` fields (millionths of a US dollar), or in `…USD` fields as JSON numbers (for example a series point's `apiPriceTotalUSD`).
- In `pricing`, each flag's `registry` and `catalog` prices (`input`, `output`, `cacheRead`) are US dollars per million tokens, as JSON numbers.

See [Usage, series, pricing and reports](#usage-series-pricing-and-reports).

No answer carries a secret except `keys create`, once.

## Exit codes

| Exit | Name | Meaning |
| --- | --- | --- |
| 0 | ok | Done. A read may still be empty. |
| 1 | failed | The app tried and failed, for example a file or Keychain write. |
| 2 | usage | Unknown command, option or value. Nothing was sent to the app. |
| 3 | unavailable | visualizer is not running, or the data is not available. |
| 4 | refused | Needs `--yes`, conflicts with existing state, or is not allowed. |
| 5 | partial | Answered with partial coverage; the answer is still printed. |
| 6 | not found | No such key, setting, report, backup or file. |

In earlier versions the bundled program also had a second, HTTP-only mode under the name `visualizer-api`, where "not found" exited 4. That mode is retired with the read-only HTTP API: under every name the tool exits 6 for "not found".

## Error codes

Branch on the exit code first; the `code` says why. These are all the codes the tool, the control socket and the app answer with, each with its exit code. Every failure also has a plain-English `message`. The only other codes are the read-only query service's own, passed through by `usage`, `series`, `pricing` and `reports` (see [Answers to usage, series, pricing and reports](#answers-to-usage-series-pricing-and-reports)).

**From the command-line tool, before anything is sent:**

| Code | Exit | Meaning |
| --- | --- | --- |
| `unknown_command` | 2 | No such command. Lists the group's commands, or the top-level words. |
| `missing_command` | 2 | Options but no command. |
| `unknown_option` | 2 | The command has no such option. |
| `missing_option` | 2 | A required option is missing, for example `--scope` on `keys create`. |
| `missing_argument` | 2 | A required argument is missing. |
| `missing_value` | 2 | An option that takes a value has none. |
| `unexpected_argument` | 2 | An extra word. A word shaped like an access key is never echoed back. |
| `repeated_option` | 2 | An option that may appear once appeared twice. |
| `invalid_value` | 2 | A value the command or setting does not accept. |
| `unknown_setting` | 6 | No setting with that id. |
| `invalid_name` | 2 | Not a valid key name, or a name shaped like a secret: an access key, or a provider key such as a DeepSeek or OpenAI key. |
| `secret_required` | 2 | No key arrived on standard input (or `--json` with a terminal as standard input). |
| `secret_invalid` | 2 | The key is not one line of UTF-8 text, or `--from-file` is not a regular file. |
| `secret_too_large` | 2 | The key is longer than 4096 bytes. |
| `file_not_found` | 6 | `--from-file` names no file. |
| `file_unreadable` | 1 | `--from-file` could not be read. |
| `confirmation_required` | 4 | A destructive command without `--yes`, and no terminal to ask on (or `--json`); or a command that shares a secret or grants access without `--yes`, terminal or not. |
| `launch_app_invalid` | 2 | `--app` is not a visualizer app. |
| `launch_socket_override` | 2 | `--socket` or `VISUALIZER_CONTROL_SOCKET` points elsewhere and `--app` was not given. |
| `launch_failed` | 1 | macOS could not start the app. |
| `invalid_arguments` | 2 | The command's arguments could not be encoded. |
| `unencodable_result` | 1 | An answer could not be written as JSON. This is a bug; please report it. (The app uses the same code for its own answers.) |

**From the control socket:**

| Code | Exit | Meaning |
| --- | --- | --- |
| `not_running` | 3 | Nothing is listening: visualizer is not running. |
| `socket_denied` | 3 | The socket belongs to another user, or this process may not use it. |
| `socket_path_invalid` | 2 | The socket path is too long or is not a socket. |
| `timeout` | 3 | No answer in time (up to 180 seconds), or `launch --wait` waited 30 seconds. |
| `connection_closed` | 1 | The app closed the connection before answering. |
| `malformed_reply` | 1 | The app's answer could not be read. |
| `busy` | 3 | The app is already answering four commands. Try again. |
| `app_not_responding` | 3 | The queued command was cancelled before dispatch (no changes), or work started and its outcome is unknown. The message distinguishes these cases; do not blindly retry. |
| `browser_request_refused` | 4 | The request looked like HTTP or came from a browser. The socket refuses it. |
| `request_too_large` | 2 | The request is over 256 KiB. |
| `request_timeout` | 2 | The request did not arrive within 5 seconds. |
| `malformed_request` | 2 | The request is not one line of JSON, or names no command. |
| `unsupported_version` | 2 | The tool and the app speak different control-protocol versions. Use the tool that came with the app. |

**From the app:**

| Code | Exit | Meaning |
| --- | --- | --- |
| `confirmation_required` | 4 | A destructive command, or one that shares a secret or grants access, reached the app without confirmation. |
| `disclosure_required` | 4 | Turning on GLM or Kimi limits needs `--accept-disclosure`; `detail` holds the disclosure to read first. |
| `unknown_command` | 2 | The app does not know the command: the tool and the app are different versions. Use the tool that came with the app. |
| `invalid_value` | 2 | The app refused a value, for example `providers refresh` with a provider it does not know, or a `budgets set` route it cannot read. |
| `missing_argument` | 2 | The app checks again what the tool checks: a required argument is missing. |
| `missing_option` | 2 | A required option is missing, for example `peer address` without `--lan` or `--tailscale`. |
| `secret_required` | 2 | `peer key set` or `providers key set` reached the app without a key. |
| `unknown_setting` | 6 | No setting with that id. |
| `invalid_name` | 2 | Not a valid key name, or a name shaped like a secret (an access key, or a provider key such as a DeepSeek or OpenAI key). A secret must never become a name that is listed and logged. |
| `scope_required` | 2 | A key needs at least one scope. |
| `expiry_in_past` | 2 | A key's expiry must be in the future. |
| `name_taken` | 4 | A key with that name already exists. |
| `too_many_keys` | 4 | 32 keys that are not revoked already exist (expired keys count). Revoke one first. |
| `key_not_found` | 6 | No key has that name. For `keys revoke`, a name that is left only on revoked keys is not an error: it answers ok with `changed: false` and `note: "already revoked"`, and changes nothing; a revoked key that visualizer has already forgotten (see `keys revoke`) answers `key_not_found`. `keys rename` needs a key with that name that is not revoked (active or expired). |
| `key_store_unavailable` | 1 | The key list cannot be used: its folder or file is not private to your user, another copy of visualizer owns it, or it could not be saved. Nothing was changed. Fix the folder's or file's permissions, or quit the other copy, then quit and reopen visualizer; `keys list` shows the recovery note. |
| `store_unavailable` | 1 | `keys create`, `keys revoke` or `keys rename` failed with an unexpected error while saving the key list. |
| `random_unavailable` | 1 | macOS could not produce random bytes for a new key. |
| `state_unavailable` | 3 | The Mac has no scan for `limits` or `balances` yet, the Linux collector has no current snapshot for `limits`, or `sessions` cannot read the Mac's session export because it is malformed or larger than visualizer ever writes. The message says which. `status` answers partial (exit 5) with the reason in `sessionsUnavailableReason`. A long session or agent list is shortened and `note` says so. See `visualizer sessions`. |
| `key_not_saved` | 1 | `peer key set` or `providers key set` could not save the key in the Keychain (for example after **Deny** in the macOS prompt). The message says why. A save removes the old item before it adds the new one: when the removal fails the old item is kept, and when the add fails afterwards no key is stored. |
| `unknown_machine` | 2 | `--machine` or a `peer machines` id names no machine this Mac views. `peer machines` lists them. |
| `machine_not_added` | 1 | `peer machines add` could not add a machine. |
| `machine_already_listed` | 2 | `peer address` or `settings set network.other-mac.lan-address`/`tailscale-address` named a machine that is already in the list: another machine has that address, or the new address answers as the same machine (the identity in its shared usage). The message names that machine. Nothing was saved. |
| `machine_changed` | 4 | `peer address` or `settings set` of an address: that machine's addresses were saved again (in Settings or by another command) while this one was checking them. Nothing was saved by this command; run it again. |
| `machine_not_removed` | 1 | `peer machines remove` kept the machine because its saved key could not be deleted from the Keychain. Nothing was forgotten; run it again to retry. |
| `dashboard_off` | 4 | `dashboard open`: the web dashboard is off, so there is nothing to open. Turn it on with `visualizer network dashboard on --yes` (after checking with the person). |
| `dashboard_not_ready` | 3 | `dashboard open`: the web dashboard is on but not answering yet. `visualizer network status` says why. |
| `browser_not_opened` | 1 | `dashboard open`: macOS did not hand the address to a browser. |
| `folder_not_found` | 2 | A tool-folder setting (`sources.folder-…`) names something that is not a folder on this Mac. Nothing was changed. |
| `model_not_saved` | 1 | `names models set` or `remove` could not save the change. |
| `key_not_removed` | 1 | `peer key remove` or `providers key remove` could not remove the saved key from the Keychain. |
| `budgets_unreadable` | 3 | `budgets list` could not read the spending-limits file. Fix it in **Settings → Providers**. |
| `budget_not_saved` | 4 | `budgets set` or `budgets remove` could not save the change. The message says why. |
| `storage_busy` | 4 | Another backup, import, restore or history clear is running, from the tool or from **Settings → Storage**. Nothing was changed; try again when it has finished. |
| `staging_failed` | 1 | `backups create`: the app could not prepare its private folder for the backup file. |
| `backup_failed` | 1 | `backups create`: the backup file could not be written. The message says why. |
| `import_file_refused` | 4 | `backups import`: the app imports only a file that the tool copied into its private import folder. Run `visualizer backups import FILE`. |
| `import_failed` | 1 | `backups import`: the file could not be imported, for example because it is not a visualizer backup. The message says why. |
| `backup_not_newest` | 4 | `backups restore --id ID` named a backup that is not the newest one; only the newest can be restored. The message names the newest backup's id. Nothing was restored. |
| `backup_not_found` | 6 | `backups restore` found no automatic backup, or no backup with that id. |
| `restore_failed` | 1 | `backups restore`: the backup could not be restored. The message says why. |
| `clear_failed` | 1 | `history clear`: usage history could not be cleared. The message says why. |
| `malformed_answer` | 1 | `usage`, `series`, `pricing` or `reports`: the app's own answer to the question could not be read. |
| `query_failed` | 3 | `usage`, `series`, `pricing` or `reports`: the question failed without a reason from the read-only query service. The exit follows the answer's status, as below; 3 is the usual one. |
| `cli_path_taken` | 4 | `cli install`: another program's file or link already uses `~/.local/bin/visualizer`. It is left alone. |
| `cli_unavailable` | 3 | `cli install`: this copy of the app has no bundled tool to link (for example a build run from Xcode). |
| `cli_link_failed` | 1 | `cli install`: the link could not be made. The message says why. |
| `cli_remove_failed` | 1 | `cli remove`: the link could not be removed. The message says why. |

**From backups (in the tool):**

| Code | Exit | Meaning |
| --- | --- | --- |
| `backup_not_found` | 6 | `backups import` names no file. (The app uses the same code for `backups restore`, above.) |
| `destination_not_found` | 6 | `--to` names a folder that does not exist. |
| `destination_exists` | 4 | The backup file already exists there. Nothing is overwritten. |
| `staged_file_refused` | 4 | The app's backup file was not where the tool expected it. Nothing was moved. |
| `staging_failed` | 1 | A private folder for the import could not be prepared. |
| `move_failed` | 1 | The backup could not be saved where you asked. |

#### Answers to usage, series, pricing and reports

`usage`, `series`, `pricing`, `reports list` and `reports show` ask the app's read-only query service in-app. When it refuses, the `code` is that service's own error code (for example `unknown_source`, `cursor_expired` or `series_sources_unavailable`), and the exit follows its status: 400 exits 2, 404 exits 6, 403, 405, 409 and 429 exit 4, and anything else exits 3. An unknown `--source` also lists the valid sources in `error.detail.validSources`.

## Confirmation for destructive commands

These commands change or delete data: `access-log clear`, `peer key remove`, `peer machines remove`, `display reset`, `keys revoke`, `providers key remove`, `backups restore`, `history clear`, and `settings reset --page`.

- With `--yes`, they run.
- Without `--yes`, in a terminal (standard input and output both terminals) and without `--json`, the tool asks `Type yes to continue`.
- Otherwise, including every `--json` run, they exit **4** with `confirmation_required` and change nothing. An agent reruns with `--yes` once the person has agreed.

`settings reset <id>` resets one setting and does not need `--yes`, unless that setting is a key requirement (see below).

## Secrets and access need `--yes`

A command that hands out or accepts a secret, or grants access to this Mac, runs only with `--yes`, and the tool never asks for it, not even in a terminal:

- `keys create` (prints a new access key)
- `peer key set` (saves the key for another machine; `--machine ID` names an added machine)
- `providers key set` (saves a provider key)
- turning a network on: `network dashboard on`, `network dashboard lan|tailscale on`, `network other-machines on`, `network other-machines lan|tailscale on`, `peer on`, or `settings set` of one of those settings to `on`
- opening Blob World: `network blob-world on` or `settings set network.blob-world on`. Blob World serves this Mac's session state on `127.0.0.1:7777` to any program on this Mac, with no key. `settings set network.blob-world.other-mac-blobs on` needs `--yes` too: it adds the other machines' sessions to what Blob World serves. Turning either `off` needs no `--yes`.
- dropping a key requirement: `network require-key off`, any `…-require-key off`, or `settings reset` of one of those settings or of `--page network`. Resetting `network.blob-world.other-mac-blobs` also needs `--yes`: its default is on

Without `--yes` they exit **4** with `confirmation_required` and change nothing, and the message says: `this shares a secret / grants access: check with the user first`. The app refuses the same commands when they reach it without the confirmation. **Agents:** ask the person first, in words they can check (which key, which network, what it opens), and add `--yes` only after they agree. The direction that closes access (`network dashboard lan off`, `network require-key on`, `keys revoke`) needs no `--yes` beyond what a destructive command needs.

Secrets travel on standard input or with `--from-file`, never as a command-line word, so they can be piped from another machine without passing through a chat or a transcript:

```sh
ssh studio.local 'cat ~/visualizer-laptop-key.txt' | visualizer peer key set --yes
```

## Secrets

- `keys create` is the only command that prints a secret, once. It cannot be shown again; create a new key if it is lost.
- `peer key set` and `providers key set` read the key from standard input, or from a file with `--from-file PATH`. They never take a key as a command-line word, and they never print it. With `--yes` in a terminal they ask with hidden typing. With `--json` and a terminal they refuse (`secret_required`) instead of asking.
- A key-shaped word typed in the wrong place is reported as "(an access key)", never echoed.
- Never paste a key into a chat, an issue or a command line. Pipe it from the clipboard (`pbpaste`) or from a file only you can read.
- **Agents:** never run `keys create` where its output reaches you, because it prints the secret into your transcript. Let the person create the key (in **Settings → Connections → Access keys**, or in their own Terminal), or send the output straight into a private file in the home folder:

  ```sh
  (umask 077 && set -C && visualizer keys create phone --scope dashboard --yes > "$HOME/visualizer-phone-key.txt")
  ```

  The secret is printed once, into that file only. Do not print or read the file yourself: the person opens it, uses the key, then deletes it.

  `umask 077` makes the new file readable by your user only. `set -C` refuses to write over a file that already exists, so an old key file is never reused or emptied, and no key is created then. The file goes in the home folder, not the current folder, which may be a git checkout where the secret could be committed.

  The tool's own hints show the same private-file form wherever they suggest `keys create` (in `keys create --help`, in an empty `keys list`, in the next steps that `status`, `network status` and `doctor` print, and in the warnings of a network setting when a key is missing), with `NAME` and `SCOPE` to fill in, and they say the secret is printed once:

  ```text
  (umask 077 && set -C && visualizer keys create NAME --scope SCOPE --yes > "$HOME/visualizer-NAME-key.txt")
  ```

  See [Agent setup](AGENT-SETUP.md#6-network-and-keys).

## Commands

### Read

```sh
visualizer status
visualizer sessions --json
visualizer limits
visualizer balances
visualizer pricing
visualizer history --weeks 4
visualizer blob-world
```

| Command | What it answers |
| --- | --- |
| `visualizer status` | App version, session counts, the Overview's alerts (`alerts`) and recent events (`recentEvents`), built from the same data as the dashboard's Alerts and Recent events panels with privacy-safe project labels (a message that fails the same privacy check as other values, such as one naming an absolute or home path, a tool's own folder or a key prefix, reads "Details hidden: they may name a private file or command."; plain words and relative names pass, as in the dashboard's own panel), limits, balances, each listener and why a network is closed, key counts by scope, today's and the last 7 days' usage. Exit 5 (partial) when part is unavailable (sessions: `sessionsUnavailableReason`; usage: `usage.unavailableReason`), or when today's or the last 7 days' usage has partial coverage (`usage.today.partial` or `usage.last7Days.partial`, for example a model without a verified price). When the app's session list is cut short (see `sessions`), `sessionsNote` carries the same note as `sessions`; the counts still cover every session, so the note alone does not make `status` partial. |
| `visualizer sessions [--all] [--other-machines]` | Live sessions: working or available, tool, privacy-safe project label, number of agents running, context use and model. `--all` adds ended sessions; `--other-machines` (also `--other-mac`) adds the sessions of the machines this Mac views. A large fan-out of agents is counted in full in `agents`, never refused. When there are more sessions than one answer lists, the list is cut short: this Mac's dashboard export carries at most 56 sessions (live ones first, in the dashboard's order, then recently ended), and one answer prints at most 200 rows. `note` then says so, for example "Only 56 of 70 sessions are listed (this Mac's dashboard export carries at most 56 of its sessions); the counts cover all 70.", `counts` still cover every session, and the exit is 5 (partial). With `--other-machines`, every live session the other machine shares is listed and counted; the other machine's own export carries at most 56 of its sessions and 100 running agents per session, so when its list reaches either limit `note` adds that its numbers may be higher (also exit 5). `unavailableReason` is only for a part that could not be answered: before the app's first scan, or the other machine's sessions when Other machines is off or not answering. |
| `visualizer usage …` | Usage groups for an explicit period and source: `--grain day\|week`, `--from`, `--to`, one or more `--source`, up to four `--group`, filters `--billing`, `--harness`, `--provider`, `--model`, `--quality`, and paging `--page-size N`, `--cursor TOKEN`. |
| `visualizer series …` | Usage over time: `--grain day\|week\|month`, `--from`/`--to` or `--last N`, one `--group`, `--billing`, `--harness`, `--source`. |
| `visualizer limits` | Plan limits and capacity readings, with freshness. |
| `visualizer balances` | Prepaid provider balances. |
| `visualizer pricing` | Price-list checks: models without a verified price. |
| `visualizer reports list [--page-size N] [--cursor TOKEN]` | Saved usage reports. |
| `visualizer reports show <token>` | One saved report; `<token>` comes from `reports list`. |
| `visualizer history [--weeks N]` | Archived weekly totals per tool (default 8 weeks). A saved Claude Code week is checked once against the usage history (see [Usage ledger](USAGE-LEDGER.md)): its tokens, cost and sessions are then the usage history's for that week. A week whose usage was not saved and that the usage history does not hold has `null` numbers and an `unavailableReason` in its tool row, never zero. In a week rebuilt this way, `activeSeconds` is `null` when no active time was saved. |
| `visualizer access-log [--limit N] [--listener dashboard\|peer]` | Recent requests to the web dashboard and Other machines listeners, with the key name and the reason for a refusal (default 50 events). Also spelled `access-log list`. |
| `visualizer access-log clear --yes` | Clear the access log. |
| `visualizer blob-world` | Blob World: on or off, running, its address, display options and blob counts. |

Examples:

```sh
visualizer usage --grain day --from 2026-09-01 --to 2026-09-07 --source claude-code.transcript_usage.v1 --group model
visualizer series --grain day --last 7 --group provider
visualizer series --grain day --last 7 --harness antigravity --group model
visualizer reports list --page-size 20
visualizer access-log --listener dashboard --limit 20
```

Use `--source antigravity-t3-v1` for T3 Code calls or `--source antigravity-cli-v1` for standalone calls. Both use `--harness antigravity` and `--billing unknown`. Any Gemini list-price amount is an API-price equivalent only.

**Linux collector startup.** `visualizer status` and `visualizer doctor` answer during the first scan. Both name the tools still being read and any that failed. Until all tools have reported, `status` returns partial (exit 5) with `sessions` set to `null` and an explanation in `sessionsUnavailableReason`. Completed tools can already show sessions on the Mac.

**Limits on a Linux collector.** On a Linux machine running the [collector](OTHER-MACHINES.md#a-linux-machine-as-the-other-machine), `visualizer limits` and the limits in `visualizer status` show the collector’s latest Codex rollout readings and any Claude readings from existing status-line captures, in the same format as on a Mac. The command checks freshness locally without a sign-in, login file, extra scan or network request.

- Once a weekly window's reset time has passed, it reads `fresh` at 0%, with the reset time that passed, as on a Mac. A 5-hour window whose reset time has passed, a 5-hour reading older than 10 minutes and a reading dated in the future read `stale` with no percentage (`usedPercent` is `null`). A real 0% reading stays 0%.
- A window appears when the tool has reported a reading on disk. Codex rollouts are checked for readings from the last day.
- While the collector is reading Codex or if that read fails, Codex shows one `account` row with freshness `unavailable`. If the last pass could not save its state, the older snapshot's windows read `stale`, except a weekly window past its reset, which still reads 0%. Both answers exit 5 (partial).
- If the whole snapshot expires after two polling intervals (at most three minutes), `limits` exits 3 with `state_unavailable` until the next publication.

**Settings on a Linux collector.** The collector holds the Other machines network switches, `network.require-key-on-this-mac`, `network.other-mac.share-session-names` and `peer.share-names`; `settings list --json` lists them with their values. `visualizer settings set peer.share-names on` on the Linux machine adds names to the usage it publishes, from its next publication, without a restart: the names of Git repositories whose `.git` it found on disk only (never another folder's name, a merely recorded root, the home folder's or account's name, or a key-shaped or hash-like name), and Hermes profile names. Usage in any other folder stays **Other machine project** on the Mac. Off (the default) publishes exactly what it did before. It opens no network and changes no key requirement. Every other setting exits 3 with `unavailable_on_linux_collector`.

The collector has no balances or local CLI usage totals: `status` lists no balances and its usage stays unavailable (exit 5), and `balances` exits 3 with `unavailable_on_linux_collector`. `limits` takes no options.

### Settings

```sh
visualizer settings list --json
visualizer settings list --page network
visualizer settings get display.theme
visualizer settings set display.theme standard
visualizer settings set display.section-order claude,codex,overview
visualizer settings set peer.share-names on
visualizer settings set providers.glm-limits on --accept-disclosure
visualizer settings reset display.theme
visualizer settings reset --page notifications --yes
```

| Command | What it does |
| --- | --- |
| `visualizer profiles list` | Lists profile names, archived state, and whether the folder is found on this Mac. Missing folders are an offer to archive, never an automatic action. |
| `visualizer profiles archive <profile>` | Hides a profile from pickers and default profile lists. Keeps history, totals, assignments and project attribution. |
| `visualizer profiles unarchive <profile>` | Shows the profile again. Usage Reports and Analytics also offer **Include archived**. |
| `visualizer projects list` | Hermes profiles seen in usage history, Git repository names confirmed on disk (each once) and your profile → repository/group assignments. |
| `visualizer projects group create <group>` | Creates a locally stored named group of Git repositories. |
| `visualizer projects group rename <group> <name>` | Renames a group and updates its profile assignments. |
| `visualizer projects group add <group> <project>` | Adds a known Git repository (basename, not a path). |
| `visualizer projects group remove <group> <project>` | Removes a repository from a group. |
| `visualizer projects group delete <group>` | Deletes a group and clears assignments to it; history and totals are unchanged. |
| `visualizer projects group list` | Lists groups and their repository members. |
| `visualizer projects assign <profile> <project-or-group>` | Assigns all history to a known repository or local group. A session's real Git starting folder wins. Group sessions otherwise use the labelled per-session estimated split: one member match gets all, several equal shares, none stays own work. Children are evaluated independently. Safe to repeat; names, not paths. See [Projects](USAGE-REPORTS.md#projects). |
| `visualizer projects unassign <profile>` | Removes the assignment; its unassigned usage then appears in one "No project" row and "<Profile> own work" in its detail. |
| `visualizer settings list [--page PAGE]` | Every CLI setting (or one page's) with `id`, `page`, `title`, `type`, `default`, current `value` and `description`. The `allowed` field is included only when the setting defines a list of allowed values. Also spelled `settings`. |
| `visualizer settings get <id>` | One setting. |
| `visualizer settings set <id> <value> [--accept-disclosure]` | Change one setting. Safe to repeat: setting the current value answers `"changed": false` and does nothing. |
| `visualizer settings reset <id>` | Put one setting back to its default. |
| `visualizer settings reset --page PAGE --yes` | Put every setting on one page back to its default. |
| `visualizer display reset [--sections] --yes` | What **Appearance › Reset to defaults** does: the limit bars, the dashboard sections' order and visibility, and the GLM and Kimi limit switches (a disclosure you accepted has to be accepted again). Theme, accent, Dock, menu bar, layout and the other `display.*` settings stay; `settings reset --page display` resets those too. With `--sections`, only the Sections group's own **Reset to default**: the order, and every section on Auto. Answers `changed: false` when everything it covers was already at its default. |

Pages: `display`, `providers`, `notifications`, `reports`, `network`, `pricing`.

Values: switches accept `on`/`off`, `true`/`false`, `yes`/`no` and `1`/`0`. Choices are matched without regard to case. `display.section-order` takes a comma-separated list; sections you leave out keep their default place after the ones you list. Addresses take an IP address, not a name; an empty value (`""`) clears one; a bare IPv6 address is stored in brackets.

Turning on `providers.glm-limits` or `providers.kimi-limits` the first time shows the provider's disclosure and exits 4 with `disclosure_required`. Read it, then repeat with `--accept-disclosure`.

`display.show-in-dock` and `display.show-in-menu-bar` are independent, as in Settings; both may be off for CLI/macros-only use. Neither setter changes the other switch. Open visualizer from Finder or Spotlight, use macOS `open`, or run `visualizer launch` to bring the dashboard back, even when the app is already running.

Turning on a network setting answers with the listener's new state and warnings, for example "create a key first" when a network is on but no key with the matching scope exists.

#### Every setting

The `settings` group reads and writes these ids. `settings list --json` prints the same catalogue with current values.

##### `--page display`

| Setting id | Values | Default | What it does |
| --- | --- | --- | --- |
| `display.theme` | standard / retro | retro | Retro CRT or the standard macOS look, for the dashboard and the menu-bar panel. |
| `display.accent-colour` | app / system | app | Standard theme only: app tints switches, buttons and pickers in Visualizer's purple; system follows the accent in System Settings. |
| `display.crt-sweep` | on / off | on | Retro CRT only: a slow scan band drifts down the dashboard. Always off while Reduce Motion is on. |
| `display.menu-bar-icon-colour` | on / off | on | Purple menu-bar icon (on) or one the menu bar tints (off). |
| `display.show-in-dock` | on / off | off | Keep visualizer in the Dock (off: only while one of its windows is open). Independent of menu-bar visibility; both may be off. |
| `display.show-in-menu-bar` | on / off | on | Show the menu-bar icon. Independent of Dock visibility; both may be off. |
| `display.layout` | byProvider / limitsFirst | byProvider | byProvider: each provider with its own limits. limitsFirst: all limits in one block on top. |
| `display.compact` | on / off | off | The dense dashboard with one-line session rows. |
| `display.overview` | follow / alwaysLarge | follow | follow: the one-line overview in compact mode, the full panel in detailed mode. alwaysLarge: the full panel in both; session rows still follow `display.compact`. |
| `display.blob-world-hide-idle` | on / off | on | Blob World shows only working and available blobs. |
| `display.blob-world-hide-names` | on / off | off | Hide the name labels under blobs. |
| `display.section-order` | list of overview, claude, codex, otherPlans, hermes, opencode, antigravity, blobWorld, analytics, usageReports | that order | Dashboard sections from top to bottom. |
| `display.section-overview` | auto / show / hide | auto | Overview section. auto shows it when it has something to show; show keeps it visible; hide removes it. |
| `display.section-claude` | auto / show / hide | auto | Claude section. |
| `display.section-codex` | auto / show / hide | auto | Codex section. |
| `display.section-otherPlans` | auto / show / hide | auto | Other plans section. |
| `display.section-hermes` | auto / show / hide | auto | Hermes section. |
| `display.section-opencode` | auto / show / hide | auto | OpenCode section. |
| `display.section-antigravity` | auto / show / hide | auto | Antigravity section. |
| `display.section-blobWorld` | auto / show / hide | auto | Blob World section. |
| `display.section-analytics` | auto / show / hide | auto | Analytics section. |
| `display.section-usageReports` | auto / show / hide | auto | Usage reports section. |
| `display.limit-bar-claude-five-hour` | on / off | on | Claude's 5-hour limit bar (always shown from 80%). |
| `display.limit-bar-claude-weekly` | on / off | on | Claude's weekly limit bar (always shown from 80%). |
| `display.limit-bar-claude-fable` | on / off | on | The Fable weekly limit bar (always shown from 80%). |
| `display.limit-bar-codex-five-hour` | on / off | off | Codex's 5-hour limit bar (always shown from 80%). |
| `display.limit-bar-codex-weekly` | on / off | on | Codex's weekly limit bar (always shown from 80%). |
| `display.limit-bar-nous` | on / off | on | Nous Portal's usage-window limit bars (**Providers → Nous Portal → Limit bars**). |
| `energy.saver` | on / off | off | Energy saver: stop live clocks and animations (Blob World included) while no visualizer window, menu-bar panel or web dashboard is open. Data collection and notifications keep running. Always on while macOS Low Power Mode is on; this switch stays as you set it. Shown under Settings → Appearance → Energy. |

`visualizer settings set energy.saver on` turns the energy saver on. The id has no `display.` prefix, but `settings list --page display` and `settings reset --page display --yes` include it.

##### `--page providers`

| Setting id | Values | Default | What it does |
| --- | --- | --- | --- |
| `providers.glm-limits` | on / off | off | Read GLM Coding Plan limits with the key already in OpenCode (one request every 15 minutes). The first time needs `--accept-disclosure`. |
| `providers.kimi-limits` | on / off | off | Read Kimi Code limits with the key already in OpenCode (one request every 15 minutes). The first time needs `--accept-disclosure`. |

##### `--page notifications`

Each is a macOS notification, on or off, default on.

| Setting id | Notifies about |
| --- | --- |
| `notifications.context-milestones` | Context milestones |
| `notifications.cache-high` | Large cache |
| `notifications.cache-critical` | Very large cache |
| `notifications.cache-velocity` | Cache growing fast |
| `notifications.limit-five-hour` | 5-hour limit |
| `notifications.limit-weekly` | Weekly limit |
| `notifications.limit-fable` | Fable · weekly |
| `notifications.done-claude` | Claude task done |
| `notifications.done-codex` | Codex task done |
| `notifications.done-hermes` | Hermes task done |
| `notifications.accomplished` | Accomplished |
| `notifications.hook-blocks` | Blocked by a safety hook |
| `notifications.session-closed` | Session closed |


| Setting id | Values | Default | What it does |
| --- | --- | --- | --- |

##### `--page network`

| Setting id | Values | Default | What it does |
| --- | --- | --- | --- |
| `network.dashboard` | on / off | off | Serve the web dashboard on this Mac at `127.0.0.1:8077`. |
| `network.dashboard.lan` | on / off | off | Also serve read-only pages on this Mac's local-network address. Optional dashboard-scoped key; unencrypted HTTP. |
| `network.dashboard.tailscale` | on / off | off | Serve it on this Mac's Tailscale interface. Trusts the tailnet without a key by default. |
| `network.dashboard.tailscale-require-key` | on / off | off | Require approved device/key on Tailscale. Turn on if you share your tailnet. |
| `network.dashboard.lan-require-key` | on / off | off (new setups) | Require an approved device/key for LAN dashboard reads. Existing enabled LAN setups remain protected. |
| `network.other-mac.lan-require-key` | on / off | off (new setups) | Require a peer-scoped key for LAN session/usage reads. Existing enabled protected setups remain protected. |
| `network.other-mac.tailscale-require-key` | on / off | off (new setups) | Require a peer-scoped key for Tailscale session/usage reads. Existing enabled protected setups remain protected. |
| `network.other-mac` | on / off | off | Show other machines' sessions here and share this Mac's with them. |
| `network.other-mac.name` | text up to 32 characters, or empty | empty | The name shown on this Mac for the first machine (Settings › Other machines › Name for this machine). Empty shows the name a Linux collector reports, else Other machine. Added machines are named with `peer machines set`. |
| `network.other-mac.lan-address` | IP address or empty | empty | The first machine's local-network IP. |
| `network.other-mac.tailscale-address` | IP address or empty | empty | The first machine's Tailscale IP. |
| `network.other-mac.share-lan` | on / off | off | Let other machines read this Mac over the local network. Optional peer-scoped key; unencrypted HTTP. |
| `network.other-mac.share-tailscale` | on / off | off | Let other machines read this Mac over Tailscale, with optional peer-scoped key protection. |
| `peer.share-names` | on / off | off | On Mac and Linux, include validated Hermes profiles and confirmed Git repository names in paired usage, including repositories used by Hermes tools for group estimates. Session, event and machine identities stay pseudonymized. No network or key settings change. |
| `network.other-mac.share-session-names` | on / off | off | Share privacy-filtered session labels with other machines. Off keeps generic provider labels. Does not enable sharing or change key requirements. |
| `network.blob-world` | on / off | off | Run Blob World on this Mac (`127.0.0.1:7777`, never on a network). |
| `network.blob-world.other-mac-blobs` | on / off | on | Also show other machines' sessions as blobs. |
| `network.require-key-on-this-mac` | on / off | off | Require a key from this Mac too (see [Keys and scopes](#keys-and-scopes)). |

##### `--page projects`

| Setting id | Values | Default | What it does |
| --- | --- | --- | --- |
| `projects.assignments` | `profile=project,…` | empty | Hermes profile → repository or group assignments used by Projects in Usage reports and Analytics. Only known Git repositories/groups are accepted. A real Git working folder wins. Empty clears all. `visualizer projects assign` / `unassign` change one at a time. |
| `history.recheck` | weekly / daily / off | weekly | How often the usage shared with other machines is rebuilt from the whole usage history and compared with what was reused. Finished days are otherwise encoded once and reused; a difference is logged (counts only) and the full rebuild is published. Off never re-checks on a schedule; every start of the app builds everything once anyway. Shown under Settings → Storage → Full re-check. |

`visualizer settings set history.recheck daily` re-checks every day. The id has no `projects.` prefix, but `settings list --page projects` and `settings reset --page projects --yes` include it. `visualizer history recheck` runs one re-check now.

##### `--page pricing`

| Setting id | Values | Default | What it does |
| --- | --- | --- | --- |
| `pricing.flag-unpriced` | on / off | on | List models that have no verified price. |
| `pricing.catalog-source` | off / local / download | local | Compare with models.dev: off, local (OpenCode's cached copy) or download (at most every 14 days). |
| `pricing.notify` | on / off | off | A notification when a new price flag appears. |

##### `--page sources`

| Setting id | Values | Default | What it does |
| --- | --- | --- | --- |
| `sources.folder-claude` | folder or empty | empty | The folder visualizer reads Claude's data from, read only (Settings › Providers › Claude › Choose folder). An absolute path or `~/path` that exists now. Empty (or `settings reset <id>`) puts back detection: the tool's environment setting, then its usual folder. Takes effect after visualizer restarts. T3 Code's own Claude folders are read as well, whatever this is. |
| `sources.folder-codex` | folder or empty | empty | The same for Codex. T3 Code's own Codex folders are read as well, whatever this is. |
| `sources.folder-hermes` | folder or empty | empty | The same for Hermes. |
| `sources.folder-opencode` | folder or empty | empty | The same for OpenCode. |

The value is shown home-relative (`~/…`), or by its last folder name outside the home folder; the full path is never printed. `settings set` answers `changed: false` when the folder named (full path or `~/path`) is the one already set; the restart warning comes only with a real change. A tool's Hermes profile folders are found from its own folder and have no setting.

### Network

The network commands are shortcuts for the `network.*` settings, plus one status command and `dashboard open`.

```sh
visualizer network status
visualizer dashboard open
visualizer network dashboard on --yes
visualizer network dashboard tailscale on --yes
visualizer network dashboard tailscale-require-key off --yes
visualizer network require-key off --yes
```

| Command | Same as |
| --- | --- |
| `visualizer network status` (also `network`) | Each listener: on or off, port, loopback and network addresses, accepted keys, and why a wanted network stays closed. |
| `visualizer network dashboard on\|off` | `settings set network.dashboard` |
| `visualizer network dashboard lan on\|off` | `settings set network.dashboard.lan` |
| `visualizer network dashboard tailscale on\|off` | `settings set network.dashboard.tailscale` |
| `visualizer network dashboard tailscale-require-key on\|off` | `settings set network.dashboard.tailscale-require-key` |
| `visualizer network dashboard lan-require-key on\|off` | `settings set network.dashboard.lan-require-key` |
| `visualizer network other-machines lan-require-key on\|off` | `settings set network.other-mac.lan-require-key` |
| `visualizer network other-machines tailscale-require-key on\|off` | `settings set network.other-mac.tailscale-require-key` |
| `visualizer network other-machines on\|off` | `settings set network.other-mac` |
| `visualizer network other-machines lan on\|off` | `settings set network.other-mac.share-lan` |
| `visualizer network other-machines tailscale on\|off` | `settings set network.other-mac.share-tailscale` |
| `visualizer network blob-world on\|off` | `settings set network.blob-world` |
| `visualizer network require-key on\|off` | `settings set network.require-key-on-this-mac` |
| `visualizer dashboard open` | What **Open in browser** does (Settings → Connections → Web dashboard): opens this Mac's own web dashboard (`http://127.0.0.1:8077/`) in the default browser. It changes no setting and opens no network, so it needs no `--yes`. While the web dashboard is off it opens nothing and answers `dashboard_off`; while it is on but not answering yet, `dashboard_not_ready`. |

A network that is wanted but closed carries a `closedReason`:

| Reason | Plain words | What to do |
| --- | --- | --- |
| `no_key` | create a key first | Create a key with the matching scope: the person runs `visualizer keys create NAME --scope dashboard --yes` (or `--scope peer`) in their own Terminal, or an agent uses the private-file form in [Secrets](#secrets). |
| `no_address` | this Mac has no address on that network | Join the Wi-Fi or wired network, or sign in to Tailscale. |
| `switch_off` | switched off | Turn the network on. |
| `listener_off` | the listener is off | Turn the web dashboard or Other machines on. |
| `bind_failed` | the port could not be opened | Another program may use the port; check `visualizer doctor`. |
| `key_store_unavailable` | the key list cannot be used here (not private, or another copy of visualizer owns it) | The key list's folder or file is not private to your user, or another copy of visualizer owns the key list. No key is accepted and none can be created until that is fixed: make `~/Library/Application Support/visualizer` and its `access-keys.json` owned by you and not writable by other users (the file a plain file, not a link), or quit the other copy, then quit and reopen visualizer. `keys list` shows the recovery note. (A key file that only could not be read is set aside instead; the network then says `no_key`.) |

Ports are fixed: web dashboard 8077, Other machines 8078, Blob World 7777 (`127.0.0.1` only). Nothing listens on 8079 any more: the read-only HTTP agent API is retired; its questions are `visualizer usage`, `series`, `pricing` and `reports`.

### Other machines

```sh
visualizer peer status
visualizer peer address --tailscale 100.101.102.103
pbpaste | visualizer peer key set --yes
visualizer peer on --yes
visualizer peer machines add
visualizer peer machines set m0123456789ab --name "Linux server"
visualizer peer address --machine m0123456789ab --tailscale 100.101.102.104
visualizer peer key retry
```

| Command | What it does |
| --- | --- |
| `visualizer peer status` (also `peer`, `peers`) | Connection (`off`, `invalid`, `live`, `stale`, `unreachable`, `auth_refused`, `missing_key`, `key_approval_needed`, `key_unavailable`), addresses, the other machine's name, usage sharing, saved-key presence and read status, and this Mac's sharing listener. Unknown status values are additive. A saved key is not necessarily readable. |
| `visualizer peer on --yes` / `visualizer peer off` | Turn Other machines on or off (both directions). Same as `network other-machines on\|off`. Turning it on needs `--yes`. |
| `visualizer peer address [--machine ID] [--lan IP] [--tailscale IP]` | Set a machine's addresses. IP addresses, not names; `""` clears one. Without `--machine`, the first machine's. A machine that is already in the list is refused (`machine_already_listed`) and nothing is saved, like **Save** in Settings: another machine has that address, or the new address answers as the same machine. A new address that can't be reached, or shares no usage yet, is saved, since nothing says it is the same machine. |
| `visualizer peer key set [--machine ID] [--from-file PATH] --yes` | Save the key the **other machine** created for this Mac. Read from standard input. Needs `--yes`. Without `--machine`, the first machine's. A save removes the old Keychain item and adds a new one, so it also clears `approval_needed`. |
| `visualizer peer key remove [--machine ID] --yes` | Forget the key this Mac sends to a machine. Reads from a protected peer stop until a valid key is saved; keyless reads continue. **Remove key** in Settings asks first. |
| `visualizer peer key retry [--machine ID]` | The same read as **Settings → Connections → machine name → Retry saved key**, after [approving that item](OTHER-MACHINES.md#restore-access-to-a-saved-key) in Keychain Access. A successful read starts a connection check. Use `visualizer peer machines` to confirm the connection. Answers `ready`, the read status (`ready`, `missing`, `approval_needed`, `unavailable`) and, when it cannot be read, why. Never prints the key. No `--yes`: it saves and shares nothing. |
| `visualizer peer machines` (also `peer machines list`) | Every machine this Mac views: the first one (id `first`) and each added one (an id of `m` and 12 hex digits), with its name, whether it is being read, its addresses, whether a key is saved and its connection. |
| `visualizer peer machines add` | **Add machine**: one more machine to view. It has no address and no key until you set them with `peer address --machine ID` and `peer key set --machine ID`. Each call adds one. |
| `visualizer peer machines set <id> [--name NAME] [--view on\|off]` | The name shown for an added machine (empty clears it; the first machine takes `--name` too, its reading switch is `peer on` / `peer off`), and **View this machine**. Setting the current value changes nothing. |
| `visualizer peer machines remove <id> --yes` | **Remove machine**: stop viewing it and forget its addresses and saved key. Usage already imported from it stays in reports. If its saved key cannot be deleted, nothing is forgotten (`machine_not_removed`) and running it again retries. |

When the chosen network requires a key, pairing two Macs works as follows: each protected Mac creates a key with the `peer` scope for the other (`keys create`), and each saves the other's key with `peer key set`. With an older Mac running 1.3.26, one key works both ways, and keeps working after that Mac updates; see [Other machines setup](OTHER-MACHINES.md#pair-with-access-keys).

### Keys and scopes

An access key is how **another device** proves it may use one of this Mac's listeners. Programs on this Mac, under any user account, need no key unless you turn on "Require a key from this Mac too".

```sh
visualizer keys create phone --scope dashboard --yes
visualizer keys create studio --scope peer --expires 90d --yes
visualizer keys list
visualizer keys rename phone phone-old
visualizer keys revoke phone-old --yes
```

`keys create` prints the secret, so run it in your own Terminal, not through an agent, which would see the secret in its output (see [Secrets](#secrets)).

| Command | What it does |
| --- | --- |
| `visualizer keys list [--all]` (also `keys`) | Name, scopes, state (`active`, `expired`, `revoked`), created, expires, last used and from which network and listener, and whether it was imported from an older version. Never the secret. `--all` includes the revoked keys visualizer still keeps (the 64 most recently revoked). |
| `visualizer keys create <name> --scope SCOPE [--scope SCOPE] [--expires WHEN] --yes` | Create a key and print its secret once. Needs `--yes`. For a dashboard key it also prints the addresses to open on the other device, and why a network is not reachable yet. |
| `visualizer keys revoke <name> --yes` | Revoke one key. Other keys keep working. A revoked key stays listed (with `--all`) so later attempts are logged as "revoked key". visualizer keeps the 64 most recently revoked keys; an older one is forgotten, so its later use is logged as a wrong key and revoking it again answers `key_not_found`. Safe to repeat: revoking a key that is already revoked answers ok with `changed: false` and `note: "already revoked"`, and changes nothing. |
| `visualizer keys rename <old> <new>` | Rename a key. The secret stays the same. |

| Scope | Lets the holder |
| --- | --- |
| `dashboard` | Sign in to the web dashboard at `/login`, or read its data routes with the key in an `Authorization` header. |
| `peer` | Read this Mac as the other machine (sessions and shared usage on port 8078). |

No scope grants settings, keys or any other admin control. Those exist only on the control socket. A key saved by an earlier version with the retired `api-read` scope keeps its other scopes; a key that had only `api-read` is dropped when the key list is read.

**One copy changes keys.** Only one running copy of visualizer can change keys: the first copy holds the key list while it runs. A second copy started beside it (for example a test build) cannot create, revoke or rename keys (it answers `key_store_unavailable`) and keeps its key-required network addresses closed (keyless Tailscale dashboard access does not depend on the key list). Quit it and use the first. A copy that found the list held when it started (say, opened again while the previous copy was still quitting) keeps trying and takes the list over within a few seconds of the other copy quitting. On a volume without file locks (some network home folders) the rule cannot be enforced, and each copy changes keys as before.

Names: 1–40 characters from a–z, 0–9, dots, dashes and underscores, starting with a letter or digit. A name shaped like a secret is refused, so a secret pasted in the wrong place never becomes a name that is listed and logged: an access key's secret (`vz-…`, however it is spelled), or a provider key such as a DeepSeek or OpenAI key (a long unbroken run of letters mixed with digits). Ordinary names with digits, such as `iphone15promax2024` or `laptop-2026`, are accepted. `--expires` takes `never` (the default), a duration such as `12h`, `30d` or `2w`, a date `YYYY-MM-DD` (valid through the end of that day on this Mac), or a full ISO-8601 time. A Mac holds at most 32 keys that are not revoked.

A secret looks like `vz-k7mq2x-9tdr4h-a3wn8e-p5vc6j`. When typing it, case, spaces and dashes do not matter, and `i`/`l` and `o` read as `1` and `0`.

Example (human output; addresses and steps depend on your Mac):

```text
Created key "phone" for Web dashboard, never expires.

Secret (shown once; it cannot be shown again):
vz-k7mq2x-9tdr4h-a3wn8e-p5vc6j

Open the dashboard on the other device and enter the secret:
  Tailscale      http://100.101.102.103:8077/login

Not reachable yet:
  - The local network: This Mac has no address on that network right now.

Next steps:
  - Join the local network on this Mac; the address appears within a few seconds.
  - On the phone, open one of the addresses above and enter the secret once; the browser stays signed in.
```

Here Tailscale and Local network are both switched on, and this Mac has no local-network address yet. A network whose switch is off is not listed under "Not reachable yet".

**Keys imported from an older version.** An Other machines shared token saved in 1.3.26 or earlier is imported once as a key named `legacy-shared-token` (scope `peer`), and a dashboard access token as `legacy-dashboard-token` (scope `dashboard`). They keep existing phones and Macs working. This includes a 1.3.26 Mac paired with a newer Mac through one key used both ways: when it updates, the key saved as its shared token is imported as `legacy-shared-token` like any other token. `keys list` marks them `legacy`. The imported dashboard token works at the `/login` page only, not in an `Authorization` header. Revoke them once every device uses a new key.

**Require a key from this Mac too.** It is off by default: any program on this Mac, under any user account, reads the web dashboard and the Other machines listener on loopback without a key. `visualizer network require-key on` makes those loopback requests need a key as well; on a Mac shared with other user accounts, turn it on. Blob World is exempt: while it is on, `127.0.0.1:7777` serves the same session state as the Other machines listener to any program on this Mac, with no key, plus the other machine's sessions while Other machines' blobs is on. Turn Blob World off if Require a key from this Mac too must keep that state closed. This is not a wall against software running as you: such software can read your files and can use this command-line tool to create a key or turn the setting off.

### Providers

```sh
visualizer providers directory --json
visualizer providers list
pbpaste | visualizer providers key set deepseek --yes
visualizer providers key set openrouter --from-file ./openrouter-management-key.txt --yes
visualizer providers refresh all
visualizer providers key remove deepseek --yes
```

| Command | What it does |
| --- | --- |
| `visualizer providers directory` | On a Mac or Linux collector, group local sessions by tool and recorded backend and list optional account readers separately. No refresh, credential access or changes. |
| `visualizer providers list` (also `providers`) | DeepSeek, OpenRouter, Nous Portal, GLM and Kimi: connected or not, balance or limits, when last checked, and any error. Nous Portal's status matches **Settings → Providers**: `connected` once a reading confirmed the sign-in, `checking` or `signed in, not checked yet` before that (also when Nous Portal could not be reached), `not connected` or `sign-in expired`. Only the last two show the sign-in command a person runs in Terminal. |
| `visualizer providers key set deepseek\|openrouter [--from-file PATH] --yes` | Save a provider key in this Mac's login Keychain. Read from standard input. Needs `--yes`. A save removes the old Keychain item and adds a new one, so it also clears a key that needs approval. |
| `visualizer providers key remove deepseek\|openrouter --yes` | Remove visualizer's saved copy. Revoke the key at the provider separately. |
| `visualizer providers refresh [deepseek\|openrouter\|nous\|all]` | Read the DeepSeek, OpenRouter and Nous Portal balances again now (default `all`). GLM and Kimi limits are not refreshed by this command: visualizer reads them on their own 15-minute schedule (quota polling, not automatic report generation). Any other provider name, `glm` and `kimi` included, is refused with `invalid_value`. |

**Reading the directory.** `activity` counts top-level sessions in the local snapshot, excluding ended sessions and empty Hermes placeholders. A tool can have several backends. Missing, custom and unrecognized backend identifiers appear together as `unknown`. The directory never guesses from a model name or prints a route, profile, account ID or session name. It does not query other machines or usage history.

`coverage` describes the activity snapshot. An `available` snapshot can be empty. An incomplete or retained Linux snapshot is `partial`. Without a snapshot, coverage is `unavailable`. Both of the latter cases return exit 5. Optional reader states alone do not change the exit code.

On a Mac, Claude and Codex limits use tool-managed sign-ins. The directory shows the selected Claude reader and reports `unknown` when Codex readers disagree. GLM and Kimi use separate opt-in OpenCode keys. Nous Portal uses its dedicated Hermes sign-in. DeepSeek and OpenRouter use separately saved API and management keys, respectively. Linux can report a Codex limit recorded in a local log. The other account features are `unsupported` there.

`observed` means a reader reported data. `stored` means a balance key was saved. Neither proves a current sign-in. Other states include `unknown`, `missing`, `disabled`, `unavailable`, `stale`, `authenticationRequired`, `signedIn`, `signedOut` and `expired`. Manage tool sign-ins in the tool itself.

Provider keys are different from access keys: they let visualizer read your account at a provider. See [Provider setup](API-KEYS.md).

### Budgets and server names

```sh
visualizer budgets list
visualizer budgets set openrouter 25
visualizer budgets remove openrouter
visualizer names set http://192.168.1.50:8000 studio-gpu
visualizer names list
visualizer names remove http://192.168.1.50:8000
visualizer names models
visualizer names models set http://192.168.1.50:8000 default "My model" --input 0.5 --output 1.5
visualizer names models remove http://192.168.1.50:8000 default
```

| Command | What it does |
| --- | --- |
| `visualizer budgets list` (also `budgets`) | Monthly spending limits and this month's spend. |
| `visualizer budgets set <route> <usd>` | Set a monthly limit in US dollars, for example `25` or `12.50`. `<route>` is the provider route as Usage reports shows it. |
| `visualizer budgets remove <route>` | Remove a limit. |
| `visualizer names list` (also `names`) | Names for your own model servers. |
| `visualizer names set <host> <name>` | Name a model server on a private address. |
| `visualizer names remove <host>` | Remove a name. |
| `visualizer names models` (also `names models list`) | The models your own servers reported, each with the name and prices set for it, its price source (`catalogue`, `user` or `none`) and the tokens seen. The price source is the one Usage reports prices by: the saved name, or the model's own name when nobody named it, is looked up in the published price list first (`catalogue`), then your own prices (`user`); a model neither covers is `none` and stays unpriced. A model with a saved name is listed even when none is seen now. |
| `visualizer names models set <host> <model> <name> [--input USD] [--output USD] [--cache-read USD] [--cache-write USD]` | Name one model and set its prices in US dollars per million tokens (0 to 1,000,000, up to 6 decimal places; an absent price is no price, and its tokens still count). A name that is a published model's keeps that model's published price, and typed prices are dropped, as in Settings. Safe to repeat. |
| `visualizer names models remove <host> <model>` | Forget the name and prices of one model. |

### Usage data and backups

Cost totals are estimates from local session logs; your provider bill is authoritative.

```sh
visualizer backups list
visualizer backups create --to ~/Documents
visualizer backups import ~/Downloads/my-usage.visualizerbackup
visualizer backups restore --yes
visualizer history clear --yes
visualizer history recheck
```

| Command | What it does |
| --- | --- |
| `visualizer backups list` (also `backups`) | The automatic usage-history backups, each with its `id`. `backups restore --id` takes the newest one's id. |
| `visualizer backups create [--to PATH]` | Save a `.visualizerbackup` file of your usage history in the current folder, or in `--to` (a folder, or a file name). It never overwrites a file. |
| `visualizer backups import <file>` | Add the usage from a backup file. The app makes a backup of your current history first. Importing the same file again adds nothing. |
| `visualizer backups restore [--id ID] --yes` | Put back the newest automatic backup, replacing current history (the default when `--id` is left out). `--id ID` does not pick an older backup: it restores only if `ID` is still the newest backup, and otherwise refuses with `backup_not_newest` (exit 4) and changes nothing. With an explicit `--id`, a completed restore changes the newest id and a later retry is refused. A timeout alone does not prove completion: do not blindly retry, especially without `--id`. The app backs up the current history first, so running `backups restore --yes` again restores what you had before. |
| `visualizer history clear --yes` | Clear usage history. The app makes a dated backup first. Source logs of your coding tools are not touched. |
| `visualizer history recheck` | Rebuild the usage this Mac shares with other machines from the whole usage history now, compare it with the finished days it reused, and publish the full rebuild if anything differs (the difference is logged as counts only). The scheduled re-check (`history.recheck`, weekly by default) does the same. It changes no history and no setting, so it needs no `--yes` and is not a storage command. `checked: false` with a `reason` means nothing was reused to compare: either the usage history could not be read (`history_unavailable`; nothing was rebuilt or shared), or the app built the file from the whole history anyway. `published` says whether the shared file now holds the result; when it is `false`, nothing new was shared and the text says so instead of claiming a rebuild. |

A control timeout cancels work still queued for dispatch, so releasing a blocked app cannot apply that cancelled command later. Once dispatch starts, the reply says **outcome unknown**: work may still finish. Check `visualizer status`, `visualizer backups list` and the affected state before deciding what to do. Outstanding work still counts toward the control channel’s concurrency limit until it finishes, even after the timeout reply.

Storage commands (`backups create`, `backups import`, `backups restore`, `history clear`) run one at a time, together with the same actions in **Settings → Storage**: while one runs, another is refused with `storage_busy` (exit 4).

How files move: for `backups create`, the app writes the file into a new private folder in your user's temporary folder and answers with its location; the tool moves it to where you asked and deletes the private folder. For `backups import`, the tool copies your file into its own private folder, the app imports from there, and the tool deletes the folder. The app never needs access to your Documents or Downloads folders.

### App

```sh
visualizer launch --wait
visualizer version
visualizer doctor
visualizer quit
visualizer commands --json
visualizer cli status
```

| Command | What it does |
| --- | --- |
| `visualizer launch [--wait] [--app PATH]` | Opens the dashboard, including when visualizer already answers (then exits 0). Starts or reopens the app this tool belongs to (it follows the `~/.local/bin` link to the app), or, for a source-built tool, the copy macOS knows by its bundle id. `--app PATH` starts that `visualizer.app`. `--wait` waits up to 30 seconds for it to answer. With `--socket` or `VISUALIZER_CONTROL_SOCKET` set, `--app` is required. |
| `visualizer quit` | Quit the app. It answers first, then quits. |
| `visualizer doctor` | Checks the app, the tool, listeners, keys, Tailscale, the firewall, first-open approval, notifications, Local Network access, the Keychain, which Claude Code and Codex folders are read (a count of T3 Code's own folders, never their paths) and whether every Hermes profile's usage reaches the usage history (`sources.hermes`), and names the exact click a person must make where only a person can fix it. |
| `visualizer version` | The tool's version and, if it runs, the app's version, build and bundle identifier (not its installation path). |
| `visualizer cli status` (also `cli`) | Where the `visualizer` command is linked (`linked`, `other_copy`, `missing`, `foreign`), whether `~/.local/bin` is on this shell's `PATH`, and whether it was removed on purpose. |
| `visualizer cli install` | What **Reinstall** does: link `~/.local/bin/visualizer` to this app again (replacing a link into another copy of visualizer, one whose app names visualizer, never another program's file or link) and forget an earlier removal. Safe to repeat. |
| `visualizer cli remove --yes` | What **Remove** does: delete the link (only a link to visualizer) and remember the removal, so launch does not bring it back. |
| `visualizer commands --json` | Every command with its words, aliases, arguments, options, whether it is destructive, reads a secret, shares a secret (`sharesSecret`), grants access for one value (`grantsAccessWhen`), or works without the app, plus the exit codes. `keys create` also carries `printsSecret: true` and `secretHandling`, the private-file form agents should use. |

On the Mac, the Keychain check uses the last read results for every configured machine and any saved balance keys. It reports problems together without reading the Keychain again. Use `visualizer peer machines` to identify the affected machine.

`doctor` statuses are `ok`, `warning`, `action_needed`, `unknown` and `not_running`; areas are `app`, `cli`, `listeners`, `keys`, `tailscale`, `firewall`, `gatekeeper`, `notifications`, `local_network`, `keychain` and `sources`. Each check has an `id`, a `summary` and, where a person must act, a `humanStep`. Example without the app:

```text
visualizer is not running; checks that need it are marked not running.
[not running]    app            visualizer is not running.
                                → Start it with: visualizer launch
[ok]             tailscale      This Mac has a Tailscale address (100.101.102.103).
[warning]        firewall       The macOS firewall is on; other devices reach visualizer only if it is allowed.
                                → If macOS asks whether visualizer may accept incoming network connections, click Allow.
[unknown]        local_network  macOS asks once before visualizer may reach another machine on your local network.
                                → If macOS asks whether visualizer may find devices on your local network, click Allow (System Settings › Privacy & Security › Local Network).
```

## What only a person can do

macOS keeps these decisions with a person. The tool cannot click them; `visualizer doctor` reports each one it can detect and names the click.

| Approval | When | The click |
| --- | --- | --- |
| First open | macOS asks whether to open a downloaded copy | Click **Open**. If macOS still blocks it, see [Install and open](USER_GUIDE.md#install-and-open). |
| Notifications | The first time visualizer wants to notify | **Allow** in the macOS prompt, or **System Settings → Notifications → visualizer**. |
| Local Network | Other machines on a local-network address | **Allow** in the prompt, or **System Settings → Privacy & Security → Local Network → visualizer**. |
| Incoming connections | Sharing on Local network or Tailscale while the macOS firewall is on | **Allow** when macOS asks whether visualizer may accept incoming network connections. |
| Keychain | A saved key reports approval needed after an update; automatic reads do not prompt | In **Keychain Access**, approve only the installed visualizer for that item. Open **Settings → Connections**, select the machine by name and choose **Retry saved key**. For a DeepSeek or OpenRouter key, choose **Retry** on that provider’s page. Or save the key again (`peer key set`, `providers key set`): the new item is created by the installed visualizer. |

Typing a key on a phone, signing in to Tailscale and the Nous Portal browser sign-in are also a person's steps.

## Result shapes

Each command's `result` has a fixed shape. Rows are listed once and reused. App identity uses `bundleIdentifier`, never an installation path. `doctor` identifies the CLI by app name, version and bundle identifier, without its executable folder. Backup errors use stable messages without raw filesystem errors or resolved paths. `launch.opened` is a home-relative label or app filename (null when opening by bundle id); it is not an absolute filesystem location.

| Command | `result` |
| --- | --- |
| `status` | `app` {`version`, `build`, `bundleIdentifier`}, `sessions` {`working`, `available`, `total`} or `null`, `sessionsUnavailableReason`, `sessionsNote`, `alerts` [{`severity` (`critical`, `warning`), `project` (privacy-safe label, or `null` for an alert about an account, such as a limit), `provider` or `null`, `message`}], `recentEvents` [{`time`, `kind` (`finished`, `accomplished`, or `event` for any other feed row), `provider` (`unknown` when the row names none), `project` (privacy-safe label), `message`}] (newest first; both lists are empty, never missing, when there is nothing to show), `limits` [limit], `balances` [balance], `listeners` [listener], `keys` {`dashboard`, `peer`, `requireKeyOnThisMac`}, `usage` {`today`, `last7Days`, `unavailableReason`} where each period is {`totalTokens`, `moneyUSDByKind`, `partial`} or `null` |
| `sessions` | `observedAt`, `counts` {`working`, `available`, `total`}, `sessions` [session], `note` (when the list is cut short, else `null`), `unavailableReason` |
| `usage`, `series`, `pricing`, `reports list`, `reports show` | `document`: the read-only query service's answer document, in its own formats (see [Output](#output) and [Usage, series, pricing and reports](#usage-series-pricing-and-reports)). Partial coverage exits 5. |
| `limits` | `limits` [limit] |
| `balances` | `balances` [balance] |
| `history` | `weeks` [{`weekId`, `weekStart`, `tools` [{`tool`, `tokens`, `costUSD`, `sessions`, `activeSeconds`, `unavailableReason`}]}], `unavailableReason` |
| `peer status` | `enabled`, `lanAddress`, `tailscaleAddress`, `activeAddress`, `connection`, `machineName`, `lastError`, `usageSharing`, `outboundKeyStored`, `outboundKeyReadStatus` (`missing`, `ready`, `approval_needed`, `unavailable`), `outboundKeyProblem`, `sharing` (one listener object, this Mac's Other machines listener), `acceptedKeys` |
| `peer address` | `lanAddress`, `tailscaleAddress`, `changed`, and `machine` (the added machine's id; absent for the first machine) |
| `peer key set`, `peer key remove` | `stored`, `changed`, and `machine` (the added machine's id; absent for the first machine) |
| `peer key retry` | `machine` (or `null` for the first machine), `stored`, `readStatus` (`missing`, `ready`, `approval_needed`, `unavailable`), `ready`, `problem` |
| `peer machines`, `peer machines add`, `peer machines set`, `peer machines remove` | `machines` [{`id` (`first` or `m` and 12 hex digits), `name`, `localName`, `enabled`, `lanAddress`, `tailscaleAddress`, `keyStored`, `keyStatus`, `connection` (`live`, `stale`, `unreachable`, `invalid`, `auth_refused`, `missing_key`, `key_approval_needed`, `key_unavailable`, or `null` while off)}], `changed`, `machine` (the machine the command was about, `null` for a list) |
| `display reset` | `changed` |
| `dashboard open` | `opened`, `url` (this Mac's own loopback address of the web dashboard, never a network address) |
| `access-log` | `events` [{`time`, `listener` (`dashboard`, `peer`, `api`), `network` (`loopback`, `lan`, `tailscale`), `client` (IP address), `route`, `status` (HTTP status), `count`, `key` (key name or `null`), `auth`}] |
| `access-log clear` | `cleared` |
| `blob-world` | `enabled`, `running`, `port`, `url`, `otherMacBlobs`, `hideIdle`, `hideNames`, `blobs` {`working`, `available`, `idle`, `total`} or `null`, `failure` |
| `settings list` | `settings` [setting], and `appRunning` (`false`, present only when printed without the app) |
| `settings get` | `setting` (one setting row) |
| `settings set` and every network shortcut | `setting` (one setting row), `changed`, `warnings` [text], `listeners` [listener] for network settings, else `null` |
| `settings reset` | `settings` [setting], `changed` [ids] |
| `network status` | `requireKeyOnThisMac`, `listeners` [listener], `warnings` |
| `keys list` | `keys` [key], `requireKeyOnThisMac`, `recoveryNote` |
| `keys create` | `key` (one key row), `secret` (shown once), `dashboard` {`enabled`, `urls` [{`network`, `url`}], `closedReasons`, `nextSteps`} or `null`, `peer` {`nextSteps`} or `null` |
| `keys revoke`, `keys rename` | `key` (one key row, as it is now), `changed` (`false` when `keys revoke` found the key already revoked), `note` (`"already revoked"` or `null`) |
| `providers directory` | `coverage`, `activity` [{`tool`, `backend`, `sessions`}], `accounts` [{`feature`, `source`, `state`}] |
| `providers list`, `providers refresh` | `providers` [{`id`, `name`, `connected` (a key or sign-in is saved, or for GLM and Kimi the limits connector is on, and it is not known to be expired or signed out; it does not mean a reading confirmed it), `kind` (`balance`, `limits`), `balance` [{`currency`, `total`}] or `null`, `limitsSummary`, `lastCheckedAt`, `error`, `signInCommand`, `signIn` (`null` for key-based providers; for Nous Portal `signed_in` when a reading confirmed the sign-in, `checking`, `not_checked` when it is saved but not confirmed yet, `signed_out` or `expired`)}] |
| `providers key set`, `providers key remove` | `provider` (one provider row, as in `providers list`), `changed` |
| `budgets list` | `budgets` [{`route`, `monthlyLimitUSD`, `spentThisMonthUSD`}] |
| `budgets set`, `budgets remove` | `route`, `budget` ({`route`, `monthlyLimitUSD`, `spentThisMonthUSD`} or `null`), `changed` |
| `names list` | `names` [{`host`, `name`}] |
| `names set`, `names remove` | `host`, `name` ({`host`, `name`} or `null`), `changed` |
| `names models` | `models` [{`host`, `model`, `name` or `null`, `prices` [input, output, cache read, cache write; empty is no price], `priceSource` (`catalogue`, `user`, `none`), `tokens` or `null`}] |
| `names models set`, `names models remove` | `host`, `modelID`, `model` (one row as in `names models`, or `null` once removed), `changed` |
| `backups list` | `backups` [{`id`, `createdAt`, `sizeBytes`}] |
| `backups create` | `path` (display label: home-relative `~/...`, current-folder-relative, or the destination filename outside those folders; never an absolute path), `sizeBytes` |
| `backups import` | `summary` {`importedRecords`, `message`}, `backup` (the safety backup's id) |
| `backups restore` | `restored`, `safetyBackup` |
| `history clear` | `cleared`, `backup` |
| `history recheck` | `checked`, `parts` (days and weeks compared), `differingParts`, `documentDiffered`, `published` (the shared file holds the result), `reason` (why nothing was compared, or why the file could not be published; otherwise `null`) |
| `launch` | `alreadyRunning`, `opened`, `method` (`none`, `bundle`, `app`, `bundle-id`), `running`, `waited`, `app` {`version`, `build`, `bundleIdentifier`} or `null` |
| `quit` | `quitting` |
| `doctor` | `checks` [{`id`, `area`, `status`, `summary`, `humanStep`}], `appRunning` |
| `version` | `cli`, `app` {`version`, `build`, `bundleIdentifier`} or `null`, `appRunning` |

Rows:

| Row | Fields |
| --- | --- |
| session | `id` (opaque), `machine` (`this-mac` or the other machine's name), `harness` (`claude`, `codex`, `hermes`, `opencode`), `project` (privacy-safe label), `state` (`working`, `available`, `idle`, `dead`), `agents` (every running agent of the session), `contextPercent`, `model`, `startedAt`, `lastActiveAt` |
| limit | `provider`, `window` (for example `five_hour`, `weekly`), `usedPercent` or `null`, `resetsAt`, `freshness` (`fresh`, `stale`, `unavailable`), `observedAt` |
| balance | `provider`, `amounts` [{`currency`, `total`}], `observedAt` |
| listener | `name` (`dashboard`, `otherMac`, `blobWorld`), `enabled`, `port`, `running`, `loopbackAddresses`, `networks` [{`network` (`lan`, `tailscale`), `wanted`, `open`, `addresses`, `closedReason`}], `acceptedKeys`, `failure` |
| key | `name`, `scopes`, `state`, `createdAt`, `expiresAt`, `revokedAt`, `lastUsedAt`, `lastNetwork`, `lastListener`, `origin` (`generated`, `legacy`) |
| setting | `id`, `page`, `title`, `description`, `type` (`bool`, `enum`, `time`, `list`, `ip-address`, `text`, `folder`, `project-assignments`), `allowed`, `default`, `value`, `live` |

The access log's `auth` is one of `same_mac` (this Mac, no key needed), `keyless` (dashboard on Tailscale, logged with `networkKind: tailscale`), `key`, `session` (signed in with a key), `missing`, `wrong`, `expired`, `revoked` and `wrong_scope` (a valid key for another listener). The log never holds a secret.

## Usage, series, pricing and reports

`visualizer usage`, `visualizer series`, `visualizer pricing`, `visualizer reports list` and `visualizer reports show` ask the app's read-only query service and print its answer document. (In earlier versions the same service also answered HTTP on `127.0.0.1:8079`; that duplicate is retired, and a stored "on" for it is ignored and removed.)

**Filters and limits.** `usage` requires `--grain day|week`, `--from`, `--to` and one or more `--source` values. Up to four `--group` values are accepted: `day`, `week`, `machine`, `harness`, `provider`, `model`, `billing_class`, `quality`, `session`. Optional filters include `--billing`, `--harness`, `--provider`, `--model` and `--quality`.

`series` takes `--grain day|week|month` and either a date range or `--last N`. It supports one grouping: harness, provider, model, billing_class or machine. Bounds are 400 days, 57 weeks or 13 months. Grouped by model, every model ID is its own series (`modelSeriesFolded: false`); other groupings keep at most 24 named series plus `other`. An answer over the response size limit is refused, not truncated or folded. Missing source configuration returns `series_sources_unavailable`.

Queries are bounded to 400 days, 64 sources, 5,000 groups and 4 MiB per answer. Pages use `--page-size` from 1 to 500 and an opaque `--cursor`; cursors expire after ten minutes. Use the same filters when following a cursor. An unknown `--source` (including one mixed with valid sources) is refused with `unknown_source` and the list of valid sources; a known source with no facts in the selected period is still a valid empty answer.

Answers describe local read scopes as `queryRollup`, `sessionDetail` and `reportRead`; these are metadata about allowed reads, not remote pairing grants.

**Interpret the answer.** Read `outcome`, `coverage`, quality labels and observation times. `empty` means nothing matched; `partial` means some coverage is missing (exit 5). `unavailable` is not zero. Accounting dates use the time zone recorded by the ledger when it was created.

**A Hermes profile that is not being read.** When visualizer cannot read a Hermes profile's usage (for example the profile holds more sessions than one pass reads, or its database cannot be opened), the usage it has not read is missing from the totals. `usage` and `series` then answer `partial` with the coverage reason `hermes_profile_usage_not_read` for any period that reaches past the profile's last successful read; periods that end before it are unaffected. `visualizer doctor` shows the line `sources.hermes` with the number of profiles, the reason and the day of the last successful read (never a profile name), and a `warning` status until the profile is read again. The missing usage is added then, once: nothing has to be re-imported by hand. On a Linux collector the same sentence is part of the `collector.usage-ledger` line.

Series money fields include `apiPriceTotalMicros`/`apiPriceTotalUSD` for the chosen API-price total, `payPerUseMicros` for metered API spend (reported amount where available, otherwise estimated), and `payPerUseEstimatedMicros` for its estimated share. Subscription equivalents are not cash charges. Day queries do not invent daily detail from weekly-only history.

Costs are estimates from local session logs; your provider bill is authoritative. A stored source amount always wins, including a recorded zero; when none exists, the current price list fills the estimate, identified by `pricing.digest`, and `pricingBasis` says so. Usage rows and series points include `pricingGapCounts`, plain-English `pricingGapReasons` and `apiUnpricedTokens`. A priced usage row includes `apiPriceMicroUSD` and `apiPriceIsEstimate`; this comparison can include Standard base rates when the request tier is unknown. Model filters use canonical, dated model names. See [Pricing maintenance](PRICING-MAINTENANCE.md#how-missing-prices-are-filled).

Safe session identities are pseudonyms, including 20-hex digests where the contract uses them. Do not join them to private storage identifiers or decode opaque tokens.

**Contributor reference.** `ReadOnlyQueryRequestParser` and `ReadOnlyQueryContract` define accepted questions and bounds; `AppControlQuery` turns the tool's options into a request. `ReadOnlyQueryService` uses `UsageLedgerStore.openReadOnly(path:)` and `UsageReportArchive`. Missing stores stay unavailable; reads do not create, migrate or repair them.

## How the control channel is protected

- It is a Unix domain socket in visualizer's private data folder (`~/Library/Application Support/visualizer/control.sock`), mode `0600` inside a `0700` folder. It is never a TCP port, so nothing on the local network, the tailnet or a web page can reach it, whatever keys exist.
- The app checks that every connecting process runs as the same user, and refuses anything that looks like HTTP or a browser request (`browser_request_refused`).
- One request is one line of JSON (at most 256 KiB), read within 5 seconds. The app answers at most four commands at once.
- Settings, keys and other admin commands exist only here. No HTTP listener routes them.

New dashboard and Other machines sharing setups allow read-only LAN/Tailscale access without keys after their independent exposure switches are enabled. Each network has its own **Require approved device/key** switch. Existing enabled protected networks retain their requirements on migration; no existing key is deleted or regenerated. Protected networks stay closed without a valid scoped key, and refuse missing, wrong-scope, expired or revoked credentials. Keyless networks ignore stale credentials and log the actual LAN/Tailscale scope with `auth: keyless`. A denied saved outbound key does not block keyless reads and is not sent. HTTP 401/403 from the peer clears published state and never falls back to the permissive dashboard. Socket listener/peer scope checks remain mandatory; forwarding headers grant nothing. Revoking a key does not revoke keyless access: disable that network or require a key. The control socket remains local/private, with no new remote mutations; explicit local key protection is unchanged.

## Known limits

- **Wrong keys slow down the web dashboard, not the Other machines listener.** On the web dashboard's local-network and key-required Tailscale addresses, a wrong key (also an expired or revoked one, or one for another listener; a missing key does not count) at `/login` or in an `Authorization` header is counted against the device's address:
  - Each address is counted on its own. After 5 wrong keys, that address must wait 30 seconds before its next key is judged, and twice as long after each further wrong key, up to 15 minutes. IPv4 and Tailscale addresses are counted only this way.
  - Other IPv6 addresses (on the local network) are also counted together by their `/64` network, because a device can give itself new addresses there. Each address adds at most 5 wrong keys to its `/64`. Once a `/64` adds up to 20 wrong keys, every address in it must wait too (30 seconds, then twice as long each time it trips again, up to 15 minutes) before a new sign-in or `Authorization` header key is judged. After that the `/64` gets one guess at a time, and it forgets the count after 30 quiet minutes. So several devices with old keys on one IPv6 network can hold off each other's sign-ins: revoke or replace old keys.
  - A browser that is already signed in is not affected. A key that works clears only its own address's count; it never ends a `/64` wait or clears other addresses' counts.
  - A request that must wait gets `429` ("Too many sign-in attempts").

  The Other machines listener on port 8078 has no such limit. A generated key has 256 random bits, so guessing one is not practical, but a `legacy-shared-token` imported from a token chosen by hand may be weaker: once both Macs run this version, pair them with generated keys and revoke `legacy-shared-token`.
- **"Require a key from this Mac too" is not a wall against software running as you.** Such software can read your files and can use this tool to create a key or turn the setting off. It helps only against programs that can reach this Mac's loopback addresses but cannot use the tool, such as software running under another user account. While it is off, those programs read the web dashboard and the Other machines listener without a key. Blob World is exempt: while it is on, `127.0.0.1:7777` serves the same session state as the Other machines listener to any program on this Mac, with no key, plus the other machine's sessions while Other machines' blobs is on. Turn Blob World off if Require a key from this Mac too must keep that state closed. Blob World's requests are not in the access log.
- **The tool cannot click macOS approvals.** First open, notifications, Local Network, incoming connections and Keychain prompts need a person. `visualizer doctor` names each one it can detect and the click it needs; see [What only a person can do](#what-only-a-person-can-do).
- **The app must be running.** Every command that reads or changes app state exits 3 with `not_running` when it is not. `visualizer launch` starts it.

See [Privacy](../PRIVACY.md) for what is stored, and the [runtime map](current-runtime-map.md) for every listener.
