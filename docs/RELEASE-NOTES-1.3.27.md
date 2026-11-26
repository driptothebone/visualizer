# visualizer 1.3.27

Changes since 1.3.26.

## Use visualizer from the command line or with an agent

- **One command for everything.** The new `visualizer` command sees and changes everything the app shows or lets you change: sessions, the Overview's alerts and recent events, limits, usage and reports, every setting, network sharing, access keys, provider keys, budgets, server names, backups, and starting, checking or quitting the app. Install it from **Settings → Connections → Agent access → Install**; it links `visualizer` and `visualizer-api` into `~/.local/bin`.
- **Made for agents too.** Every command has `--help` and `--json`, documented exit codes, safe-to-repeat setters, and `--yes` for anything that deletes or replaces data. `visualizer settings list --json` lists every setting with its value, type, allowed values and description, and `visualizer commands --json` lists every command.
- **This Mac only.** The command talks to the running app over a private socket that only your own user's programs can open. It is never on a network, and no browser page can reach it. When the app is not running, the command says so (exit 3) and changes nothing; `visualizer launch` starts it.
- **`visualizer doctor`** checks the app, its listeners and keys, Tailscale, and the approvals only you can give in macOS (Open Anyway, notifications, Local Network, incoming connections, Keychain), and names the click each one needs.
- **Older scripts keep working.** Under its old name, `visualizer-api` answers its nine read commands exactly as before, with the same exit codes (4 also covers "not found" there; the new `visualizer` uses 6 for not found).
- **Install links each name on its own.** **Install** links `visualizer` and `visualizer-api` separately and says which it linked; a file another program already has under one of the names is left alone.
- **Safe to repeat.** Setters, `keys revoke` (an already revoked key answers ok) and `backups restore --id` (restores only while that backup is still the newest) can be retried after a timeout without doing anything twice. Storage commands run one at a time, together with **Settings → Storage**. A change made from the command line shows at once in an open Settings page.

## Tailscale dashboard access

- Tailscale devices need no dashboard key by default. LAN/Wi-Fi still requires one.
- **Require a key on Tailscale too**, in Web dashboard Settings (Standard and Retro), defaults off. Enable it for a shared tailnet, or use `visualizer network dashboard tailscale-require-key on`.
- Every request is logged, including **Tailscale/keyless**. Key revocation does not remove keyless access; turn off Tailscale or enable its key requirement. Other Mac pairing and loopback behaviour are unchanged.

## Named access keys

- **One key per device.** The single dashboard access token and the single Other Mac shared token are replaced by named access keys. Create one for each phone, Raspberry Pi or Mac in **Settings → Connections → Access keys** (or `visualizer keys create phone --scope dashboard`), with an optional expiry. The secret is shown once; visualizer keeps only a salted hash.
- **Revoke one, keep the rest.** Revoking a key affects only that device. Keys can be renamed, and expired keys stop working on their own.
- **Scopes.** A key opens only what its scope names: the web dashboard, Other Mac sharing, or (optionally) the agent API. No key can change a setting.
- **Safe by default.** A new installation still exposes nothing beyond this Mac. LAN dashboard access, key-required Tailscale dashboard access and Other Mac sharing with no matching key keep that network closed, and the app says **Create a key first**. Creating the key opens it at once.
- **The phone sign-in page** now asks for an **Access key**. Once signed in, the phone stays signed in until visualizer restarts, a network setting changes, or the key is revoked or expires.
- **Access log** now shows which key made each request and why a request was refused: no key, wrong key, expired key, revoked key, or a key meant for another listener.
- **Wrong keys are slowed down.** On the web dashboard's network addresses, each address is counted on its own: after 5 wrong keys it must wait 30 seconds before its next key is judged, twice as long after each further wrong key, up to 15 minutes. IPv4 and Tailscale addresses are counted only this way, so one device with an old key there no longer locks out the others. Other IPv6 addresses (on the local network) are also counted together by their /64 network, because a device can give itself new ones: once the addresses in one /64 add up to 20 wrong keys (at most 5 counted per address), every address in it must wait too (30 seconds, then twice as long each time it trips again, up to 15 minutes) before a new sign-in or `Authorization` header key is judged. A browser that is already signed in is not affected, and a key that works clears only its own address. The Other Mac listener does not slow down wrong keys; it relies on keys that cannot be guessed (a generated key has 120 random bits).
- **This Mac needs no key unless you ask for one.** With the new **Require a key from this Mac too** switch off (the default), any program on this Mac, under any user account, reads the web dashboard, the Other Mac listener and the agent API on loopback without a key, so local scripts keep working. This changes the Other Mac listener: 1.3.26 asked this Mac's own programs for the shared token too, once one was saved. On a Mac shared with other user accounts, turn on **Require a key from this Mac too**. It is not a wall against software running as you. Blob World is exempt: while it is on, `127.0.0.1:7777` serves the same session state as the Other Mac listener to any program on this Mac, with no key, plus the other Mac's sessions while Other Mac's blobs is on. Turn Blob World off if Require a key from this Mac too must keep that state closed.
- **One copy changes keys.** Only one running copy of visualizer can change keys; a second copy started beside it (for example a test build) cannot create, revoke or rename keys and keeps its key-required network addresses closed (keyless Tailscale dashboard access does not depend on the key list); a copy opened while the previous one was still quitting takes the list over within a few seconds.

## Updating from 1.3.26 or earlier

- **Your existing tokens keep working.** If you saved an Other Mac shared token, it was imported once as an access key named `legacy-shared-token`; a saved dashboard access token was imported as `legacy-dashboard-token`. Your other Mac keeps working without changes. Your phone signs in once more after the update (sign-ins are kept in memory and end when visualizer quits), with its old token, which still works. When convenient, give each device its own key and revoke the legacy ones; for `legacy-shared-token` this is recommended once both Macs run this version, because a token chosen by hand may be easier to guess than a generated key.
- The old dashboard token stays in your Keychain, unused, so going back to 1.3.26 still works. Keys you create in this version do not exist in 1.3.26.
- Pairing with a Mac that still runs 1.3.26: create a key with the Other Mac scope on the new Mac and save that same key on both Macs (as the old Mac's Shared access token, and as the new Mac's Key from the other Mac). It keeps working after the old Mac updates: the old Mac imports that key once as `legacy-shared-token`. Then move to one key per direction: on the updated Mac, create an Other Mac key for the newer Mac and save it there, then revoke `legacy-shared-token` on the updated Mac. See [Other Mac setup](OTHER-MAC.md#pair-with-access-keys).
- As after earlier updates, macOS may ask once whether visualizer may read a saved Keychain item. Enter your login password and click **Always Allow**.

## Dashboard and reliability fixes

- Phone drill-down layouts and independent breakdown remainders are fixed (#75).
- Desktop analytics tooltips stay inside the chart with many model series.
- The web dashboard fills empty blocks, folds providers, and improves phone tabs.
- Interrupted key recovery fails closed, queued control requests expire safely, and secret-shaped metadata and private paths stay out of default output.

## Signing and appearance

Retro CRT remains the default, with Standard available in Settings. The release is signed by its publisher with a self-signed certificate and is not notarized, so the first open still needs **Open Anyway**.
