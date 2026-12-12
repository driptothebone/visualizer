# What runs where

visualizer is a macOS menu-bar app. The desktop panel, dashboard and settings run inside it. The optional browser dashboard is also built in. No Services Hub is required.

## Local inputs

| Input | Use |
| --- | --- |
| Claude Code local sessions and transcripts | Activity, context, tools, children and usage |
| Claude status-line snapshots | Local limit and context readings |
| Codex local rollouts and goal state | Activity, context and usage |
| Hermes local state | Profiles, activity and usage |
| OpenCode local database | Sessions, model/provider route and usage |
| Antigravity CLI and T3 Code Antigravity conversation metadata | Usage by call, model and hour |
| visualizer's own ledger and archives | Analytics, weekly views and reports |

The app reads tool activity incrementally. It also provisions its own Claude status-line script and adds a setting only if no custom status line exists. Account readers can contact providers; see [Privacy](../PRIVACY.md) and [Provider setup](API-KEYS.md).

App-owned files live under `~/Library/Application Support/visualizer/`. Older data can be migrated from `~/.claude/visualizer/`. Preferences and credentials have separate stores; not everything is in that folder.

## Discovery and collection

`SourceRegistry` resolves the primary Claude/Codex/Hermes/OpenCode homes from a selected folder, then an absolute environment override, then the conventional default. It discovers Hermes profiles and the conventional Claude/Codex/OpenCode homes inside them. `SourceDiagnosticsView` shows resolved paths and directory health locally; after **Choose folder…** or **Reset**, restart to reconnect readers. See [Where Visualizer looks](USER_GUIDE.md#where-visualizer-looks) for defaults and environment names.

App-owned `QuotaCoordinator` and `BalanceRefreshCoordinator` clocks start in `App.swift`, not a window or session scan. Quota sources own independent caches and failure states. `QuotaAccountProjection` selects account/window values by observation/reset/age and explicit validity; a newly polled old window cannot supersede a known newer window. Missing readings do not become 0%.

`RegistryLedgerIngestion` reads Hermes/OpenCode history independently of visible rows; CLI ingestion reads discovered Claude/Codex homes and Codex archived rollouts. `AntigravityLedgerIngestion` reads T3 and standalone CLI conversation metadata. `UsageReportLedgerSource` supplies manual reports from ledger schema 8. Profile/project assignment, groups, archives and per-session repository attribution feed report/Analytics projections without changing accounting totals. A source failure is not authority to zero another source.

Live Hermes conversation presentation is separate: empty context-free roots are excluded; unrouted available workers expire after one hour of inactivity; routed resumable chats follow their gateway. Chat reset changes the visible root immediately; proved continuations retain identity. Detail history is conversation-scoped and disclosed newest first. Recent events store twenty, display six, protect present conversations from time expiry and expire gone conversations after one hour. Source observations keep their own timestamps.

## Three optional in-process listeners

All three are off on a fresh installation. Saved choices persist.

| Listener | Address / port | What enables remote access | Key on this Mac's loopback |
| --- | --- | --- | --- |
| Browser dashboard | loopback `:8077` | Separate Local network and Tailscale switches. Both networks are keyless on new setups unless their optional **Require approved device/key** setting is on. Existing protected enabled networks stay protected. Keyed paths use `/login` or an `Authorization` header | Only with "Require a key from this Mac too" |
| Blob World desktop scene and session state | loopback `:7777` | No remote bind | Never, even with "Require a key from this Mac too" |
| Other machines state and usage | loopback `:8078` | Its own Local network and Tailscale switches, with optional `peer` key protection per network (existing protected enabled setups stay protected) | Only with "Require a key from this Mac too" |

Loopback is open to any program on this Mac, under any user account: without "Require a key from this Mac too", the dashboard and Other machines listeners answer it with no key. Blob World is exempt: while it is on, `127.0.0.1:7777` serves the same session state as the Other machines listener to any program on this Mac, with no key, plus the other machine's sessions while Other machines' blobs is on. Turn Blob World off if Require a key from this Mac too must keep that state closed. Its `/state` and `/api/state` routes carry the same privacy-reduced projection as the Other machines's `/api/state` (see [Privacy](../PRIVACY.md)), and its requests are not in the access log. The browser dashboard's `/state` on `:8077` serves that same Blob World document, other machines' sessions included, under the dashboard's own network and key rules; its `/api/state`, which other machines read, never carries them.

Local network includes private RFC1918 IPv4 and private IPv6 ULA addresses. Tailscale uses its private address ranges. Dashboard and Other machines bind selected interface addresses, not a wildcard; public addresses are refused. On a key-required network, with its switch on but no valid key for that listener, the network stays closed and reports `no_key` ("create a key first"); creating, revoking or expiring a key re-evaluates the binds at once, and the two-second address check re-checks expiry. Plain LAN HTTP is unencrypted. Neither the dashboard nor Other machines switches expose the agent API.

`ExternalServicesController` owns the optional app listeners and the access-key store. `DashboardLocalHTTPServer` serves the bundled page and bounded local exports, including usage history, and keeps per-key sign-in sessions in memory (cleared when it stops or a network setting changes). It stops on dashboard disable or app quit. `PeerStateHTTPServer` serves the other machine. `ServerAccessLog` records dashboard, peer and API request metadata, with the key name and the refusal reason. Keyless Tailscale reads are logged as Tailscale/keyless, ignore forwarding headers and are not affected by key revocation. The dashboard only binds Tailscale-range addresses on tunnel interfaces and constrains their sockets to that interface. On the dashboard's key-required network addresses, `DashboardLoginBackoff` slows down repeated wrong keys. Each address is counted on its own: after 5 wrong keys it must wait 30 seconds before its next key is judged, twice as long after each further wrong key, up to 15 minutes. IPv4 and Tailscale addresses are counted only this way. Other IPv6 addresses (on the local network) are also counted together by their /64 network: once the addresses in one /64 add up to 20 wrong keys (at most 5 counted per address), every address in it must wait too (30 seconds, then twice as long each time it trips again, up to 15 minutes) before a new sign-in or `Authorization` header key is judged. A browser that is already signed in is not affected, and a key that works clears only its own address. The Other machines listener has no such limit and relies on keys that cannot be guessed.

## Access keys and the control channel

Access keys live in `~/Library/Application Support/visualizer/access-keys.json` (owner-only): names, scopes, times and a salted HMAC-SHA256 per key, never a secret. The app is the only writer, and only one running copy of visualizer can change keys: the first copy holds the key list while it runs, and a second copy started beside it (for example a test build) changes nothing in it, reports `key_store_unavailable` and keeps its key-required network addresses closed (keyless Tailscale dashboard access does not depend on the key list). The key this Mac sends to the other machine stays in the login Keychain.

The `visualizer` command-line tool talks to the running app over `~/Library/Application Support/visualizer/control.sock`: a Unix domain socket (file `0600`, folder `0700`), never a TCP port. The app accepts only processes running as the same user, refuses HTTP- or browser-shaped requests, answers one JSON request per connection and at most four at once. Settings, keys and backups are reachable only here. Storage commands (backup, import, restore, clear) run one at a time together with **Settings → Storage**; a second one is refused with `storage_busy`. The tool never opens the app's files itself; without the app it exits 3. See [CLI](CLI.md).

`dashboard/server.py` and `scripts/setup-peer-dashboard.sh` are legacy development/service tools. They are not needed for current app setup. Do not start them alongside the built-in dashboard on the same port.

## Source map

| Area | Source |
| --- | --- |
| App and lifecycle | `visualizer/visualizer/ClaudeVisualizer/App.swift` |
| Network ownership | app `Services/ExternalServices.swift`; Core `DashboardLocalHTTPServer.swift`, `PeerStateHTTPServer.swift` |
| Access keys | Core `AccessKeys.swift`, `ListenerAccess.swift`, `DashboardAccessSessions.swift`, `ServerAccessLog.swift` |
| Control channel | Core `ControlProtocol.swift`, `ControlServer.swift`, `ControlClient.swift`; the app's router answers every command |
| User controls | app `Views/SettingsDirectoryView.swift`, `DisplaySettingsView.swift`, `ProviderSettingsView.swift` |
| CLI | `Sources/VisualizerUsageCLI/main.swift`; Core `VisualizerCommands.swift`, `SettingsCatalog.swift`, `VisualizerCLI*.swift`, and `CommandLineToolLink.swift` for the `~/.local/bin/visualizer` link; app `Services/CommandLineToolCoordinator.swift` |
| Usage | Core `UsageLedger*`, `UsageReport*`, `UsageHistory*`, `RegistryLedgerIngestion`, `UsageSessionAttribution` |
| Discovery and limits | Core `SourceRegistry`, `HermesCodexQuotaReader`, `QuotaAccountProjection`; app `Services/QuotaCoordinator.swift`, `Views/SourceDiagnosticsView.swift` |
| Browser page | `dashboard/index.html` |
| Blob World assets | `visualizer/visualizer/BlobWorldWeb/` |

Core means `Sources/ClaudeVisualizerCore/`; app means `visualizer/visualizer/ClaudeVisualizer/`.
