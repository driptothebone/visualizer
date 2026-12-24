# Agent setup guide

This guide is for an agent (Hermes, Claude Code, Codex or another assistant) that sets up visualizer for a person on their Mac, end to end. Follow it in order. Each step says what you may do yourself and what only the person can do.

**Ground rules.**

- Ask before every change to the person's system: installing or replacing the app, installing the command-line tool, changing a setting, turning on network access, creating or revoking a key, saving a provider key. One approval covers the agreed action; do not ask again for the same thing.
- Never put a secret in the chat, a log, an issue or a command line. Keys go from the person's screen to the other device, or from a file or standard input to the tool. `visualizer` never takes a secret as a command-line word.
- Never let a new key's secret reach your own output. `visualizer keys create` prints the secret, so its output would land in your transcript. Let the person create the key (in Settings or in their own Terminal), or send the output straight into a private file in the home folder, never in the current folder (often a git checkout). Each key below shows how. [Secrets](CLI.md#secrets) explains the form.
- Never disable Gatekeeper, remove quarantine attributes, read the Keychain, or dump transcripts and private paths into a report.
- Keep network access off unless the person asks for it. A fresh install listens only on this Mac.

## 1. Download and verify

visualizer runs on macOS 14 or later, on Apple silicon and Intel. It needs no account, no provider key and no other service for basic monitoring.

1. Download **Visualizer-1.5.38-macOS-universal.dmg** from [Releases](https://github.com/driptothebone/visualizer/releases/latest). The release app and disk image are **Developer ID signed, notarized by Apple and stapled**. Builds made from source are ad-hoc signed by default.
2. If the release page lists a SHA-256 checksum, compare it, and report a mismatch instead of continuing. Use the path to the exact disk image you downloaded:

   ```sh
   shasum -a 256 "$HOME/Downloads/Visualizer-1.5.38-macOS-universal.dmg"
   ```

   If no checksum is listed, say so in your report; do not claim the checksum was verified.
3. Check the disk image with Gatekeeper before opening it:

   ```sh
   spctl -a -t open --context context:primary-signature -vv "$HOME/Downloads/Visualizer-1.5.38-macOS-universal.dmg"
   ```

   Open the disk image, then check the app before installing. Use the actual volume name if it differs:

   ```sh
   spctl -a -t exec -vv "/Volumes/Visualizer/visualizer.app"
   codesign --verify --deep --strict "/Volumes/Visualizer/visualizer.app"
   ```

   Both Gatekeeper checks should report `accepted` and `source=Notarized Developer ID`. If any check fails, stop and report it.
4. With the person's approval, keep a copy of any visualizer already installed, then let the person drag **visualizer.app** into **Applications**.

## 2. Ask for each macOS approval

macOS keeps these decisions with a person. Tell the person what will appear and the exact click, before it appears:

| Approval | When it appears | Ask the person to |
| --- | --- | --- |
| First open | macOS asks whether to open an app downloaded from the internet | Click **Open**. If macOS rejects the signature or notarization, stop; do not bypass Gatekeeper. |
| Notifications | The first time visualizer wants to send one | Click **Allow** (or later: **System Settings → Notifications → visualizer**). |
| Local Network | Other machines uses a local-network address | Click **Allow** (or **System Settings → Privacy & Security → Local Network**, turn visualizer on). |
| Incoming connections | Sharing on Local network or Tailscale while the macOS firewall is on | Click **Allow** when macOS asks whether visualizer may accept incoming network connections. |
| Keychain | A saved provider key or Other machines key reports approval needed after an update | Automatic reads never prompt. The person approves only the installed visualizer for that item in **Keychain Access**, then opens **Settings → Connections**, selects the affected machine by name and clicks **Retry saved key**. See [the steps for an app already listed](OTHER-MACHINES.md#restore-access-to-a-saved-key). Use **Retry** on the provider page for a DeepSeek or OpenRouter key. Restart the app for other keys. The person can also save the key again (**Key created on that machine** on the machine's page, **Replace key** on the provider page): that replaces the item with one the installed visualizer created. Never grant every application access or replace a denied key automatically. |

On first launch, visualizer writes a Claude status-line capture script and adds it to Claude's settings only when no custom status line exists, and never in a folder under `~/.t3`, which T3 Code manages. Tell the person before the first launch.

Once the command-line tool is installed (step 4), `visualizer doctor` lists every approval it can detect, with the click still needed.

## 3. Models

visualizer has **no models to download** and runs no AI itself. It reads the usage your coding tools already record (Claude Code, Codex CLI, Hermes, OpenCode) and shows it. Do not install a model, a coding tool or Tailscale just because visualizer can display one.

## 4. Find the command-line tool and start the app

With the person’s approval, open Visualizer from **Applications** before trying the command. On launch it normally links `visualizer` into `~/.local/bin`. If the command is missing, **Settings → Connections → Agent access** reports the link status. Ask before using **Reinstall** for a link the person removed. See [Install](CLI.md#install).

```sh
~/.local/bin/visualizer version
~/.local/bin/visualizer launch --wait
~/.local/bin/visualizer doctor
```

If `~/.local/bin` is not on `PATH`, use the full path in the examples below or ask before editing the person’s shell profile. Commands that need the app exit 3 with `not_running` if it is closed.

## 5. Settings

Learn every setting from the app, not from memory:

```sh
visualizer settings list --json
visualizer settings get display.theme
```

Each row has `id`, `title`, `type`, `allowed` values, `default`, current `value` and `description`. Propose changes to the person, then apply them; setters are safe to repeat:

```sh
visualizer settings set display.theme standard
visualizer settings set notifications.cache-velocity off
```

Turning on GLM or Kimi limits exits 4 with `disclosure_required` and the disclosure text. Show the text to the person; only after they accept, repeat with `--accept-disclosure`. The full list is in [Every setting](CLI.md#every-setting).

## 6. Network and keys

Explain the model to the person in plain words:

- **This Mac needs no key.** Programs running as the person on this Mac (you included) use the command-line tool. Without "Require a key from this Mac too", any program on this Mac, under any user account, can read the web dashboard and the Other machines listener on loopback; on a Mac shared with other user accounts, suggest turning it on.
- **Named keys are optional per network for new dashboard and Other machines setups.** Existing enabled protected networks retain their requirements on migration; existing keys are never removed or regenerated. A phone, a Raspberry Pi or another Mac gets its own key with a scope (`dashboard` or `peer`). Each key can expire and can be revoked alone. A secret is shown once.
- **The dashboard trusts Tailscale by default.** Devices allowed by the tailnet need no key; all requests are still logged as Tailscale/keyless. If the person shares their tailnet, offer **Require approved device/key on Tailscale** (default off). Enable **Require approved device/key** independently for LAN or Tailscale; protected networks without a valid scoped key stay closed with "create a key first". New installs expose neither network. Keyless reads still validate listener/peer scope and log LAN/keyless or Tailscale/keyless.
- Local-network traffic is unencrypted HTTP. Tailscale is an encrypted private network. Never forward port 8077 or 8078 through a router.

### The phone dashboard

```sh
visualizer network dashboard on --yes
visualizer network dashboard tailscale on --yes
visualizer network status
```

`network status` shows the Tailscale address when available; the person opens it without a key only if that network allows keyless access. Do not create a key unless the chosen network requires one (`network.dashboard.lan-require-key` or `network.dashboard.tailscale-require-key`). For those key-required paths: **Prefer that the person creates it**, so the secret goes from their screen straight to their phone: **Settings → Connections → Access keys → Create key…**, name `phone`, scope **Web dashboard**; or in their own Terminal:

```sh
visualizer keys create phone --scope dashboard --yes
```

If the person asks you to run it, send the answer to a private file:

```sh
(umask 077 && set -C && visualizer keys create phone --scope dashboard --yes > "$HOME/visualizer-phone-key.txt")
```

The secret is printed once, into that file only. Do not print or read the file yourself: the person opens it, uses the key, then deletes it. If the file already exists, `set -C` stops the command before a key is created; ask the person to delete the old file first. When a key is required, the person opens the printed address (for example `http://100.101.102.103:8077/`), the sign-in page asks for an **Access key**, they type it once, and the browser stays signed in. Use the Local network commands (`network dashboard lan on`) instead of Tailscale for a phone on the same trusted Wi-Fi.

### The other machine

Both Macs run visualizer. Start with one direction: Studio shares its sessions, and Laptop reads them. With approval, run on Studio:

```sh
visualizer peer on --yes
visualizer network other-machines tailscale on --yes
```

`visualizer peer on --yes` turns on the **Other machines** master switch for both receiving and serving. It also restores any earlier sharing choice. Unless the person wants Laptop to share too, turn both sharing switches off on Laptop first (they are hidden in Settings until the master is on):

```sh
visualizer network other-machines lan off
visualizer network other-machines tailscale off
```

On Laptop, set Studio’s actual Tailscale address (replace the example) and turn on **Other machines**:

```sh
visualizer peer address --tailscale 100.101.102.103
visualizer peer on --yes
```

If Studio requires a key, have the person create one on Studio: **Settings → Connections → Access keys → Create key…**, name `laptop`, scope **Other machines**, or `visualizer keys create laptop --scope peer --yes` in their own Terminal. If the person asks you to run it, send the output to a private file:

```sh
(umask 077 && set -C && visualizer keys create laptop --scope peer --yes > "$HOME/visualizer-laptop-key.txt")
```

The secret is printed once, into that file only. Do not print or read the file yourself: the person opens it, uses the key, then deletes it. On Laptop, the person copies Studio’s key, saves it from standard input and clears the clipboard:

```sh
pbpaste | visualizer peer key set --yes
pbcopy < /dev/null
```

Run `visualizer peer status` on Laptop and check for `live`, then look for tagged sessions in Laptop’s Dashboard. Laptop does not need incoming sharing enabled. Set up the reverse direction only if requested, with a separate key from Laptop if it requires one.

With an older Mac running 1.3.26, one key works both ways, and keeps working after that Mac updates (it imports the key as `legacy-shared-token`); afterwards, recommend one key per direction. See [Other machines setup](OTHER-MACHINES.md#pair-with-access-keys).

If `keys list` shows `legacy-shared-token` (a shared token imported from 1.3.26 or earlier), recommend replacing it: once both Macs run this version, pair them with generated keys as above, then revoke `legacy-shared-token` on each Mac. The Other machines listener does not slow down repeated wrong keys; a generated key's 256 random bits are what make it impossible to guess, and a token someone chose by hand for 1.3.26 may be much weaker.

### Keys you can manage

```sh
visualizer keys list
visualizer keys revoke phone --yes
```

Revoking needs the person's agreement, then `--yes`. Revoking a key that is already revoked answers ok with `"changed": false` and `"note": "already revoked"`, and changes nothing, so a retry is safe. visualizer keeps only the 64 most recently revoked keys; revoking an older, forgotten one again answers `key_not_found`, which also means it no longer works. `keys list` never shows a secret; a key imported from an older version is listed as `legacy-shared-token` or `legacy-dashboard-token`.

## 7. Same-Mac and remote integrations

**Same Mac (for example Hermes on this Mac).** Use the command-line tool. It needs no key: it talks to the app over a private socket only the person's user can open.

```sh
visualizer status --json
visualizer sessions --json
visualizer limits --json
visualizer usage --grain day --from 2026-09-01 --to 2026-09-07 --source claude-code.transcript_usage.v1 --json
```

The read-only HTTP API on `127.0.0.1:8079` that older versions offered is retired; `visualizer usage`, `series`, `pricing` and `reports` answer the same questions. If the person turns on "Require a key from this Mac too" (`visualizer network require-key on`), the `visualizer` command keeps working through the control socket. This setting is not a wall against software running as the person, which can also use the tool. Blob World is exempt: while it is on, `127.0.0.1:7777` serves the same session state as the Other machines listener to any program on this Mac, with no key, plus the other machine's sessions while Other machines' blobs is on. Turn Blob World off if Require a key from this Mac too must keep that state closed.

**Remote (for example a Raspberry Pi over Tailscale).** A Pi or another machine never reaches the control socket; it stays on this Mac. It reads the web dashboard's read-only data routes, with a `dashboard` key only when that network requires one. On the Mac:

```sh
visualizer network dashboard on --yes
visualizer network dashboard tailscale on --yes
```

If the chosen network allows keyless access, open the data route without a key. Otherwise, create the Pi’s key the same way as the phone’s: the person creates it (**Create key…**, name `raspberry-pi`, scope **Web dashboard**, expiry **90 days**), or runs `visualizer keys create raspberry-pi --scope dashboard --expires 90d --yes` in their own Terminal. If the person asks you to run it, send the answer to a private file:

```sh
(umask 077 && set -C && visualizer keys create raspberry-pi --scope dashboard --expires 90d --yes > "$HOME/visualizer-raspberry-pi-key.txt")
```

The secret is printed once, into that file only. Do not print or read the file yourself: the person opens it, uses the key, then deletes it.

On a protected network, run this in Bash on the Pi. Paste the key at the prompt and press Enter. It is not echoed or passed in `curl`’s arguments:

```sh
(umask 077; set -C; IFS= read -rs -p "Dashboard key: " dashboard_key &&
  printf 'Authorization: Bearer %s\n' "$dashboard_key" > "$HOME/.visualizer-dashboard-header") &&
  curl --fail -H @"$HOME/.visualizer-dashboard-header" http://100.101.102.103:8077/api/state
```

Replace the example address with the Mac’s Tailscale address. On a keyless network, omit `-H` and the header file. `/api/state` returns this Mac’s peer snapshot: names stay generic unless **Share session names** is on, even if the request includes a dashboard key. `/api/dashboard-state` also includes configured machines. `/api/usage` and `/api/usage-history` are usage summaries; `/api/usage-history/filter/project/<key>` (also `tool/<key>` and `profile/<key>`, combinable) returns one Analytics choice's history, by the keys `/api/usage-history` lists. It answers `GET` only. Reads of one choice take turns: this Mac's own browser has its own turn, separate from other devices. A device that asks while its turn is in use, or that has asked for many reads in a short time, gets `503` with a `Retry-After` header saying how many seconds to wait; the dashboard page waits and asks again by itself. Each device has a small budget of read time, kept in memory for at most 64 devices (an IPv6 device counts by its /64). The budget does not apply to readers that reach the dashboard through something running on this Mac in front of the loopback listener, such as a local reverse proxy or `tailscale serve`: they count as this Mac, the same exposure as "same Mac needs no key".

A wrong, expired or revoked key gets `403`. After 5 wrong keys, that address must wait 30 seconds before its next key is judged. The wait is twice as long after each further wrong key, up to 15 minutes. IPv4 and Tailscale addresses are counted only this way. Other IPv6 addresses (on the local network) are also counted together by their /64 network. When a /64 adds up to 20 wrong keys (at most 5 counted per address), its addresses must wait too (30 seconds, then twice as long each time it trips again, up to 15 minutes) before a new sign-in or Authorization header key is judged. A browser that is already signed in is not affected. A key that works clears only its own address. A request that must wait gets `429`; see [Known limits](CLI.md#known-limits).

## 8. Verify and report

```sh
visualizer doctor
visualizer status
visualizer sessions
visualizer network status
visualizer access-log --limit 10
```

Report to the person:

- the version installed and how you verified the download (checksum compared or not available, signature authority);
- each macOS approval still needed, from `doctor`, with the click;
- whether a live session from the person’s tool appeared in the desktop Dashboard;
- any alerts `status` lists (its `alerts`, as the dashboard's Overview shows them);
- every setting you changed, network you turned on, and key you created (names and scopes only, never secrets);
- anything unavailable and why (an unavailable reading is not zero);
- what you observed yourself, separately from what the source or this guide says.

Never publish screenshots or output with personal session names or activity without the person's review. For the full command reference, see [CLI](CLI.md); for what is stored and shared, see [Privacy](../PRIVACY.md).
