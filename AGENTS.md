# Instructions for agents

Part 1 helps an agent set up visualizer for a user. Part 2 covers contributions to this repository.

Use GitHub issues for actionable work. Do not add session logs, flag files or progress notes to the repository.

## What visualizer is for

One tracker for one person's AI coding: every session, token and estimated cost, from every tool (Claude Code, Codex, Hermes, OpenCode, Antigravity, T3 Code) on every machine they own, seen the same way from any of them. These basics come before everything else, and a change is not done until they hold on real data:

- **Nothing crashes or freezes.** Every menu opens with the longest real list, in both themes. Leave Blob World visible while using another app. Sleeping blobs should still breathe and drift. Measure the cost of idle motion as well as active animation.
- **Sessions have their real names**: the T3 Code thread title or the tool's own title, never a hash, a dated folder or a worktree name.
- **A project is a real project.** Worktrees, renamed or differently spelled folders and the same repository on another machine are one project. A folder that is no repository is not a project.
- **One account is one limit**, whichever machine read it.
- **"Which project, model, tool, profile and machine spent this?"** can be answered in a couple of clicks, for any period.
- **A cost never looks complete when part of the usage has no price.**

## In every session

- **Decide and carry on.** A request to fix or build something is the go-ahead. Make routine decisions yourself. Check the code, issues and earlier answers first. When a decision really belongs to the person, use the host's inline question prompt once and continue independent work. The approvals in Part 1 (their system, keys, network) and for publishing still apply.
- **Basics before edge cases.** Use the app as the person would, on real data, before chasing a rare case. Fix a rare case when it is cheap; otherwise file it as an issue and move on.
- **Report once, when the work is at a real stopping point**, in plain words: what now works, what does not, and what they can try. No status lines, no emoji, no running list of PR numbers and checks.
- **Verify the whole task.** Start with a question a person would ask. For example, select a month and a model with a handful of calls. Find the tool, machine, project, profile and sessions behind them. Check that their tokens and estimated cost agree with the total, including any usage without a price. Repeat for a project used on more than one machine.
- Read the issue, its comments and any linked PR first. Separate work you find becomes its own issue.
- Check a doubt before you raise it. If CI ran the full suite on the pushed head, the suite passed.

## Interface rules

- **Controls explain themselves.** No sentence under a control that says what it does, and no page title that repeats the selected tab. Text is for something the person cannot see otherwise: an error and its fix, a consequence that cannot be undone, or a real privacy choice. Longer help goes in one collapsed guide at the bottom of the page.
- **A popover or tooltip shows facts that are not already on the row.** Otherwise it does not exist.
- **Everything about one thing lives in one place.** A provider's sign-in, key, limits, folder and visibility are on that provider's page.
- **Labels get the width they need.** A control never squeezes its label to a word per line; it moves below the label instead. Check at the narrowest window with the longest real values.
- **Long lists are searchable, scroll inside the window and leave out what has no data** in the chosen period. Internal identifiers are never shown.
- **Only what can apply is offered**, and a control does not move or vanish when another one changes.

## Part 1 — Set up visualizer safely

The full, step-by-step guide is [docs/AGENT-SETUP.md](docs/AGENT-SETUP.md). This part is the short version and its rules.

### 1. Explain the app and check the Mac

Read [README.md](README.md) and the [User Guide](docs/USER_GUIDE.md). Check macOS is 14 or later. visualizer works on Apple silicon and Intel and needs no Services Hub, voice-hub, provider key, model download or visualizer account for basic monitoring. It reads existing coding-tool activity; installing those tools is a separate choice.

Use read-only checks first. Do not read credentials, dump transcripts, probe the real Keychain, or include private paths and account details in a report.

### 2. Ask before changing the user's system

Explain the concrete action and get approval before installing or replacing an app, installing the command-line tool, granting permissions, changing a coding tool's settings, changing a visualizer setting, enabling network access or pairing, creating or revoking an access key, adding credentials, or starting a large download. Existing explicit approval covers the agreed action; do not ask again for the same scope.

Tell the user before first launch that visualizer provisions a Claude status-line capture script and adds a status-line setting only when none exists. Preserve custom status lines. Do not install another coding tool, Tailscale or Xcode just because an optional feature could use it.

### 3. Install the agreed build

Prefer the [public release](https://github.com/driptothebone/visualizer/releases/latest). Explain that the release is Developer ID signed and notarized by Apple (source builds are ad-hoc signed). Compare a published checksum when the release lists one. Follow the [first-open steps](docs/USER_GUIDE.md#install-and-open). Do not disable Gatekeeper or remove quarantine attributes as an automatic workaround.

For source builds, follow [Build storage](docs/BUILD-STORAGE.md) and [Release process](docs/RELEASE-PROCESS.md). A build is not approval to install, launch or publish. Before replacing an installed copy, keep the previous one until the user confirms the new one works. Never discard user data.

### 4. Ask the user for each macOS approval

Only a person can give these; name the exact click before it appears ([list](docs/USER_GUIDE.md#approvals-macos-asks-for)):

- first open: **Open** on macOS’s downloaded-app confirmation; stop if macOS rejects the signature or notarization;
- notifications: **Allow**;
- Local Network, when the other machine uses a local-network address: **Allow**;
- incoming connections, when sharing on Local network or Tailscale with the firewall on: **Allow**;
- Keychain after an update: automatic reads do not prompt. If a connection reports approval needed, the person approves only visualizer for that item in **Keychain Access**, then opens **Settings → Connections**, selects the affected machine by name under **Other machines** and clicks **Retry saved key**. When visualizer is already listed, follow [Restore access to a saved key](docs/OTHER-MACHINES.md#restore-access-to-a-saved-key). Confirm the key read and live connection separately. For DeepSeek or OpenRouter, use **Retry** on the provider page. For other keys, restart the app. Never change item permissions or replace a denied key automatically.

`visualizer doctor` reports each one it can detect and the click still needed.

### 5. Use the command-line tool

The app links `visualizer` into `~/.local/bin` at launch and removes its old `visualizer-api` link if present. **Settings → Connections → Agent access** shows the link, with **Remove** and **Reinstall**. Ask before reinstalling a link the user removed. Use `~/.local/bin/visualizer` if the folder is not on `PATH`.

```sh
visualizer launch --wait
visualizer doctor
visualizer status
visualizer settings list --json
```

Commands that need the app exit 3 if it is closed. Learn supported settings from `settings list --json`. Ask before destructive or access-opening commands; use `--yes` where required. `--json` never prompts. See the [command-line reference](docs/CLI.md) for commands, JSON shapes and exit codes.

### 6. Network access and keys

Keep optional connections off unless requested. This Mac needs no key by default. New dashboard and Other machines sharing setups allow read-only LAN/Tailscale access without a key only after their independent network switches are enabled. **Require approved device/key** is optional per network; existing protected installations retain their requirements without changing secrets. Protected networks need a named key with the right scope and stay closed ("create a key first") until one exists. Keyless peer reads do not depend on a readable saved Keychain item. Addresses must still be entered explicitly; the sharing switches do not discover another Mac. For phone access, prefer that the user creates the key themselves (**Settings → Connections → Access keys**, or `visualizer keys create phone --scope dashboard --yes` in their own Terminal) so the secret goes from their screen to the phone. `keys create` prints the secret, so never run it where its output reaches you; if the user asks you to run it, send the output straight into a private file in the home folder (never the current folder, which may be a git checkout): `(umask 077 && set -C && visualizer keys create phone --scope dashboard --yes > "$HOME/visualizer-phone-key.txt")`. The secret is printed once, into that file only. Do not print or read the file yourself: the person opens it, uses the key, then deletes it. Never put a secret in chat, logs or a command line; `peer key set` and `providers key set` read it from standard input or from a file named with `--from-file`, never from the command line. For two Macs, follow [Other machines setup](docs/OTHER-MACHINES.md). A Raspberry Pi can read the web dashboard over Tailscale, with a dashboard key only if required. The local control socket is not exposed to the network.

### 7. Report what happened

State the version, how the download was verified, checks completed, approvals still needed, settings deliberately changed, networks opened and keys created (names and scopes only), and anything still unavailable. Separate source checks from behaviour actually observed. Never publish screenshots containing personal session names or activity without review.

## Part 2 — Contributing

Work is tracked in GitHub issues: [CONTRIBUTING.md](CONTRIBUTING.md) covers labels, pull requests and releases.

### Structure and invariants

- App sources: `visualizer/visualizer/ClaudeVisualizer/`; shared pure logic: `Sources/ClaudeVisualizerCore/`; executable regression runner: `Tests/RegressionTests/`.
- Do not create `Sources/ClaudeVisualizer/`: SwiftPM points at the canonical app sources.
- Use four-space Swift indentation, UpperCamelCase types and lowerCamelCase members. Keep changes focused and preserve incremental parsing and lightweight polling.
- New installations keep optional listeners, remote access and pairing off. Keep Local network and Tailscale controls independent.
- Preserve read-only input handling, missing-data reasons, money/coverage labels, API redaction and credential boundaries. Do not expose raw keys, transcripts or private paths through APIs or CLIs.
- Keep the shipping widget target parked. Do not change signing, entitlements or release scope incidentally.
- Keep additional Git worktrees outside this checkout.

### Known traps

- **Standard theme stays pixel-identical.** Retro is a skin: pass theme-dependent values to unconditional modifiers or draw empty overlays; never wrap content in an `if` on the theme (it changes Standard and resets child `@State`).
- **Custom `TimelineSchedule` entries must strictly increase.** Compute them from whole frame indices (`RetroSweepTiming.nextEntry`); a repeated date pins the main thread at 100%.
- **Entitlements comments are packaged bytes.** codesign embeds `visualizer.entitlements` comments; never spell the full App Group key in them (the release privacy scan refuses it).
- The app icon, header glyph and menu-bar icon are separate: the Dock icon never appears inside the app. Mapping lives in `MenuBarIconStyle`.
- The manual dashboard-screenshot workflow stays `workflow_dispatch` only; never add push/PR/schedule triggers.

### Access keys, listeners and the control channel

- **Keys are stored as a salted HMAC only.** `AccessKeyStore` keeps a per-key random salt and an HMAC-SHA256 of the secret, compares in constant time, and shows a secret once, at creation. A secret is never written to disk, logged, put in the access log, echoed in an error, or returned by any read command.
- **Scopes never grant settings.** The supported scopes are `dashboard` and `peer`. No key, scope or HTTP route can change a setting, create a key or reach the control channel.
- **The control channel is an owner-only Unix socket.** `control.sock` lives in the app's private data folder (file `0600`, folder `0700`), checks the connecting process's user ID, and refuses browser- or HTTP-shaped input. It is never TCP and never routed by an HTTP listener.
- **Key-required networks stay closed remotely with zero keys.** Dashboard and Other machines LAN/Tailscale access each have independent exposure and optional scoped-key requirements. Fresh exposure is off; existing enabled protected networks migrate protected. Validate the actual listener interface and peer address, never forwarding headers; log keyless reads with their actual LAN/Tailscale scope and `keyless` outcome. Key-required networks report `no_key` when no valid key exists. Creating, revoking or expiring a key re-evaluates binds; revocation alone does not close a network deliberately allowing keyless reads.
- **Same Mac needs no key by default.** Loopback requests, from any program on this Mac under any user account, are served without a key unless "Require a key from this Mac too" is on. Document that option as not being a wall against software running as the user. Blob World is exempt: while it is on, `127.0.0.1:7777` serves the same session state as the Other machines listener to any program on this Mac, with no key, plus the other machine's sessions while Other machines' blobs is on. Turn Blob World off if Require a key from this Mac too must keep that state closed.
- **One writer for the key list.** A second copy cannot change `access-keys.json` and cannot serve key-required network reads from that store. Keyless reads do not depend on the key list.
- **App state uses the control socket.** Commands that need the running app exit 3 when it is closed. Help, `commands`, `version` and `launch` work offline; `doctor` and `settings list` can return partial offline information.
- **Secrets enter the CLI on standard input or `--from-file`, never argv.** Destructive commands need `--yes`; `--json` never prompts.
- **One command table.** Add a command to `VisualizerCommands.all` and a setting to `SettingsCatalog.all`; the parser, help, `commands --json`, the router check and `scripts/tests/test_public_docs.py` all read them. Document new commands and setting ids in [docs/CLI.md](docs/CLI.md).
- **New public docs must be allowlisted.** Add every new public file to `scripts/release-allowlist.txt`, and keep reviewed privacy-scan exceptions in `scripts/release-privacy-source-allowlist.json` limited to genuine false positives.

### Validate changes

```sh
bash scripts/check-all.sh
```

This is the one required Mac check before a merge or a release build. It runs every suite: `swift build`, RegressionTests, the XCTest targets, every `scripts/tests` module, the dashboard tests that need no Playwright, and Blob World web. New test files are picked up automatically. It prints PASS/FAIL per suite and exits non-zero if any fail. While working, the focused commands below are quicker.

`VISUALIZER_AGENT_CLI_FOCUSED_TESTS=1 swift run RegressionTests` runs the command-line, key, listener and control-channel checks on their own. Also run the tests for the area you touched: `node --test Tests/BlobWorldWeb/*.test.js`, the `dashboard/test_*.mjs` files with `node --test` and `python3 -m unittest dashboard.test_server` for Blob World and the browser page (`test_web_browser.mjs` also needs Playwright), and `python3 -m unittest scripts.tests.test_public_docs` for documentation (it also checks that every documented `visualizer` line would be accepted by the command-line parser: real commands, options, values and setting ids).

`bash scripts/verify_fresh_snapshot.sh` builds and tests the public source export, including its strict privacy scan; that scan needs an external private-word list (see [Release process](docs/RELEASE-PROCESS.md)). In a Git checkout it exports committed files; `--worktree` audits uncommitted changes. It also works in a source archive without Git history.

The main regression runner is an executable, not an XCTest target. The focused native `PeerSessionViewTests` XCTest target separately compiles the real app views for peer-disclosure, child-detail and weekly-scope render checks (`swift test --filter PeerSessionViewTests`); it is not installed-app acceptance. GitHub Actions runs the full test suite on macOS for every push and pull request to `main` (`.github/workflows/ci.yml`, which runs `scripts/check-all.sh`). A separate manual-only workflow compares web dashboard screenshots; run it locally with `bash scripts/dashboard_screenshots.sh`, and `--update` after an intended look change). Use focused existing tests for the affected logic; add tests for new behaviour. Runtime tests use isolated state: a temporary data folder and socket (`--socket` or `VISUALIZER_CONTROL_SOCKET`), test ports, never the user's installed app, live ports, preferences or Keychain. UI changes need both themes and real runtime verification of the exact approved build. Headless render evidence does not prove an installed workflow.

Use [Build storage](docs/BUILD-STORAGE.md) for routine build work; do not bypass a protected candidate or disk space refusal. Install and launch only when authorized. Document what was tested and any limitations.

### Public documentation and releases

Keep the product names lowercase: visualizer, tic-tools and voice-hub. Update the [capability matrix](docs/CAPABILITY-MATRIX.md) and relevant guide when behaviour changes. Explain CLI/API coverage and the steps only a person can take plainly.

Follow [Release process](docs/RELEASE-PROCESS.md). Only reviewed paths in `scripts/release-allowlist.txt` enter the public source export. Keep credentials, machine-specific paths, private working notes, app bundles and caches out of source. Publishing, pushing, creating releases or changing repository visibility needs explicit authorization.
