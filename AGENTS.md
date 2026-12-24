# Instructions for agents

Part 1 is for setting up visualizer for someone. Part 2 is for changing this repository. Work is tracked in GitHub issues; session logs, flag files and progress notes stay out of the repository.

## What visualizer is for

One tracker for one person's AI coding: every session, token and estimated cost, from every tool (Claude Code, Codex, Hermes, OpenCode, Antigravity, T3 Code) on every machine they own, seen the same way from any of them. These basics come before everything else, and a change is not done until they hold on real data:

- **Nothing crashes or freezes.** Every menu opens with the longest real list, in both themes. Blob World stays alive while another app is in front: sleeping blobs still breathe and drift. Measure the cost of idle motion as well as active animation.
- **Sessions have their real names**: the T3 Code thread title or the tool's own title, never a hash, a dated folder or a worktree name.
- **A project is a real project.** Worktrees, renamed or differently spelled folders and the same repository on another machine are one project. A folder that is no repository is not a project.
- **One account is one limit**, whichever machine read it.
- **"Which project, model, tool, profile and machine spent this?"** can be answered in a couple of clicks, for any period.
- **A cost never looks complete when part of the usage has no price.**

## In every session

- **Decide and carry on.** A request to fix or build something is the go-ahead. Check the code, the issues and earlier answers, then make routine decisions yourself. When a decision really belongs to the person, ask once with the host's question prompt and keep going on whatever does not depend on the answer. Their system, keys, network and anything published still need their yes.
- **Basics before edge cases.** Use the app as the person would, on real data, before chasing a rare case. Fix a rare case when it is cheap; otherwise file an issue and move on.
- **Verify the whole task** with a question a person would ask. For example: pick a month and a model with a handful of calls, find the tool, machine, project, profile and sessions behind them, and check that their tokens and estimated cost agree with the total, usage without a price included. Repeat for a project used on more than one machine.
- **Report once, at a real stopping point**, in plain words: what works now, what does not, and what they can try. No status lines, no emoji, no running list of PR numbers and checks.
- **When the person has to click something, give the whole path** from the window they are in to the control, with the names as the screen shows them, and say what they will see when it worked.
- Read the issue, its comments and any linked PR first. Separate work you find becomes its own issue.
- Check a doubt before you raise it. If CI ran the full suite on the pushed head, the suite passed.

## Interface rules

- **Controls explain themselves.** No sentence under a control that says what it does, and no page title that repeats the selected tab. Text is for something the person cannot see otherwise: an error and its fix, a consequence that cannot be undone, or a real privacy choice. Longer help goes in one collapsed guide at the bottom of the page.
- **Every click shows a result.** A button that tries something says whether it worked, where the person is looking.
- **A popover or tooltip shows facts that are not already on the row.** Otherwise it does not exist.
- **Everything about one thing lives in one place.** A provider's sign-in, key, limits, folder and visibility are on that provider's page.
- **Labels get the width they need.** A control never squeezes its label to a word per line; it moves below the label instead. Check at the narrowest window with the longest real values.
- **Long lists are searchable, scroll inside the window and leave out what has no data** in the chosen period. Internal identifiers are never shown.
- **Only what can apply is offered**, and a control does not move or vanish when another one changes.

## Part 1 — Set up visualizer for someone

Follow [docs/AGENT-SETUP.md](docs/AGENT-SETUP.md) in order; [README.md](README.md) and the [User Guide](docs/USER_GUIDE.md) explain the app. These rules hold throughout.

- **Look first, with read-only checks.** visualizer needs macOS 14 or later, on Apple silicon or Intel, and nothing else for basic monitoring: no account, provider key, model download, Services Hub or voice-hub. It reads what the coding tools already record. Do not install a coding tool, Tailscale or Xcode because an optional feature could use it, and do not read credentials, dump transcripts or probe the real Keychain.
- **Ask before changing their system.** That covers installing or replacing the app or the command-line tool, granting a permission, changing a setting (visualizer's or a coding tool's), turning on network access or pairing, creating or revoking a key, adding credentials and starting a large download. Say what you will do; one approval covers that action and nothing wider.
- **Say before first launch** that visualizer provisions a Claude status-line capture script and adds a status-line setting only when none exists. Custom status lines are preserved.
- **Install the [public release](https://github.com/driptothebone/visualizer/releases/latest).** It is Developer ID signed and notarized by Apple; source builds are ad-hoc signed. Compare the checksum when the release lists one and follow the [first-open steps](docs/USER_GUIDE.md#install-and-open). Never disable Gatekeeper or remove quarantine attributes. Keep the previous copy until the person confirms the new one works, and never discard their data. A source build follows [Build storage](docs/BUILD-STORAGE.md) and [Release process](docs/RELEASE-PROCESS.md), and building is not approval to install, launch or publish.
- **macOS approvals are the person's clicks.** Name the exact click before it appears ([list](docs/USER_GUIDE.md#approvals-macos-asks-for)): **Open** at first launch (stop if macOS rejects the signature or notarization), then **Allow** for notifications, for Local Network when the other machine has a local-network address, and for incoming connections when sharing with the firewall on. `visualizer doctor` reports each approval it can detect and the click still needed.
- **Keychain after an update.** Automatic reads never prompt. When a connection reports approval needed, the person approves only visualizer for that item in **Keychain Access**, then opens **Settings → Connections**, selects the affected machine by name under **Other machines** and clicks **Retry saved key**. When visualizer is already listed, follow [Restore access to a saved key](docs/OTHER-MACHINES.md#restore-access-to-a-saved-key). Confirm the key read and the live connection separately. DeepSeek and OpenRouter have **Retry** on their provider page; other keys need an app restart. The person can instead save the key again (**Key created on that machine** on the machine's page, **Replace key** on the provider page): a save removes the old item and adds one the running build created. Never change item permissions or replace a denied key automatically.

### Command-line tool

The app links `visualizer` into `~/.local/bin` at launch and removes its old `visualizer-api` link. **Settings → Connections → Agent access** shows the link, with **Remove** and **Reinstall**; ask before reinstalling a link the person removed. Use `~/.local/bin/visualizer` when the folder is not on `PATH`.

```sh
visualizer launch --wait
visualizer doctor
visualizer status
visualizer settings list --json
```

Commands that need the app exit 3 when it is closed. `settings list --json` names every supported setting, and the [command-line reference](docs/CLI.md) has every command, JSON shape and exit code. Destructive and access-opening commands need the person's yes and `--yes`; `--json` never prompts.

### Network and keys

This Mac needs no key, and optional connections stay off until the person asks. Local network and Tailscale have separate switches, addresses are entered by hand, and a network that requires a key stays closed ("create a key first") until a valid one with the right scope exists. The steps are in [Agent setup](docs/AGENT-SETUP.md#6-network-and-keys) and, for two Macs, [Other machines setup](docs/OTHER-MACHINES.md). The control socket is never exposed to the network.

A secret never reaches you, the chat, a log or a command line. `keys create` prints the secret, so the person creates the key themselves (**Settings → Connections → Access keys**, or `visualizer keys create phone --scope dashboard --yes` in their own Terminal) and it goes from their screen to the phone. If they ask you to run it, send the output straight into a private file in the home folder, never the current folder, which may be a git checkout:

```sh
(umask 077 && set -C && visualizer keys create phone --scope dashboard --yes > "$HOME/visualizer-phone-key.txt")
```

The secret is printed once, into that file only. Do not print or read the file yourself: the person opens it, uses the key, then deletes it. `peer key set` and `providers key set` read a secret from standard input or from a file named with `--from-file`.

### Report

State the version, how the download was verified, the checks completed, the approvals still needed, the settings changed, the networks opened and the keys created (names and scopes only), and anything still unavailable. Keep what the source says apart from what you saw the app do. Screenshots with personal session names or activity are published only after the person has reviewed them.

## Part 2 — Contributing

[CONTRIBUTING.md](CONTRIBUTING.md) covers issues, labels, pull requests and releases.

### Structure and invariants

- App sources: `visualizer/visualizer/ClaudeVisualizer/`; shared pure logic: `Sources/ClaudeVisualizerCore/`; executable regression runner: `Tests/RegressionTests/`. SwiftPM points at the canonical app sources, so there is no `Sources/ClaudeVisualizer/`.
- Four-space Swift indentation, UpperCamelCase types, lowerCamelCase members. Keep changes focused, and keep parsing incremental and polling light.
- New installations keep optional listeners, remote access and pairing off. Local network and Tailscale controls stay independent.
- Inputs are read-only. Missing data keeps its reason, money keeps its coverage label, and APIs and CLIs never return raw keys, transcripts or private paths.
- The shipping widget target stays parked. Signing, entitlements and release scope change only on purpose, never as a side effect.
- Additional Git worktrees live outside this checkout.

### Known traps

- **Standard theme stays pixel-identical.** Retro is a skin: pass theme-dependent values to unconditional modifiers or draw empty overlays; never wrap content in an `if` on the theme (it changes Standard and resets child `@State`).
- **Custom `TimelineSchedule` entries must strictly increase.** Compute them from whole frame indices (`RetroSweepTiming.nextEntry`); a repeated date pins the main thread at 100%.
- **Entitlements comments are packaged bytes.** codesign embeds `visualizer.entitlements` comments; never spell the full App Group key in them (the release privacy scan refuses it).
- **Every ad-hoc build is a new app to the Keychain.** Its saved keys (Other machines, DeepSeek, OpenRouter) report approval needed after each install, and the person has to approve them again by hand or save each key again. Say so before installing a test build, and put several fixes in one install. A maintainer who holds the Developer ID certificate builds test installs in `developer-id` mode instead ([Release process](docs/RELEASE-PROCESS.md)), so approvals carry over to later builds and to the release; codesign needs that Mac's desktop session and fails over SSH.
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

This is the one required Mac check before a merge or a release build, and what GitHub Actions runs on macOS for every push and pull request to `main` (`.github/workflows/ci.yml`). It runs every suite and prints PASS/FAIL for each: `swift build`, RegressionTests, the XCTest targets, every `scripts/tests` module, the dashboard tests that need no Playwright, and Blob World web. New test files are picked up automatically.

While working, run the tests for the area you touched:

| Area | Command |
| --- | --- |
| Command line, keys, listeners, control channel | `VISUALIZER_AGENT_CLI_FOCUSED_TESTS=1 swift run RegressionTests` |
| App views (peer disclosure, child detail, weekly scope) | `swift test --filter PeerSessionViewTests` |
| Blob World | `node --test Tests/BlobWorldWeb/*.test.js` |
| Browser page | `node --test` on the `dashboard/test_*.mjs` files (`test_web_browser.mjs` needs Playwright) and `python3 -m unittest dashboard.test_server` |
| Documentation | `python3 -m unittest scripts.tests.test_public_docs`, which also checks that every documented `visualizer` line is accepted by the command-line parser |
| Public source export | `bash scripts/verify_fresh_snapshot.sh` (`--worktree` audits uncommitted changes; the strict privacy scan needs the external private-word list in [Release process](docs/RELEASE-PROCESS.md)) |
| Web dashboard look | `bash scripts/dashboard_screenshots.sh`, with `--update` after an intended change |

- The main regression runner is an executable, not an XCTest target. `PeerSessionViewTests` compiles the real app views, but it is not installed-app acceptance.
- Add tests for new behaviour. Runtime tests use isolated state: a temporary data folder and socket (`--socket` or `VISUALIZER_CONTROL_SOCKET`) and test ports, never the person's installed app, live ports, preferences or Keychain.
- UI changes need both themes and a check of the exact approved build running. Headless render evidence does not prove an installed workflow.
- Routine builds go through [Build storage](docs/BUILD-STORAGE.md); a protected candidate or a disk-space refusal is not bypassed. Install and launch only when authorized, and say what was tested and what was not.

### Public documentation and releases

Product names are lowercase: visualizer, tic-tools and voice-hub. When behaviour changes, update the [capability matrix](docs/CAPABILITY-MATRIX.md) and the relevant guide, and say plainly what the CLI and API cover and which steps only a person can take.

Releases follow [Release process](docs/RELEASE-PROCESS.md). Only reviewed paths in `scripts/release-allowlist.txt` enter the public source export, so credentials, machine-specific paths, private working notes, app bundles and caches stay out of source. Publishing, pushing, creating releases and changing repository visibility need explicit authorization.
