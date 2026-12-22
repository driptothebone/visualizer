# visualizer user guide

The [full user guide](docs/USER_GUIDE.md) covers visualizer 1.5.38: installation, sessions, phone access, access keys, provider setup, reports and backups.

The menu-bar popover's wide rectangular gear opens the dashboard window on Settings; its small grey **Dashboard / Quit** links are in the footer. The desktop dashboard's Settings gear is a plain icon. Settings pages are **Appearance**, **Providers**, **Usage & reports**, **Notifications**, **Connections**, **Storage**, **Diagnostics**, in that order. Only one copy of visualizer runs at a time.

## Where Visualizer looks

| Tool | Default | Override visible to visualizer |
| --- | --- | --- |
| Claude Code | `~/.claude`, identity `~/.claude.json`, plus T3 Code's own Claude folders (under `~/.t3/userdata/providers`, or named in T3 Code's settings) | `CLAUDE_CONFIG_DIR`; custom identity is `<root>/.claude.json`. One inside T3 Code's provider folders is read as a T3 Code folder, not instead of `~/.claude`; one elsewhere is the primary folder, even when T3 Code's settings also name it |
| Codex CLI | `~/.codex`, including `sessions` and `archived_sessions`, plus Codex folders T3 Code's settings name | `CODEX_HOME`. One inside T3 Code's provider folders is read as a T3 Code folder, not instead of `~/.codex`; one elsewhere is the primary folder, even when T3 Code's settings also name it |
| Hermes | Hidden, dot-prefixed `hermes` folder in your home; profiles under `<root>/profiles/<name>` | `HERMES_HOME` |
| OpenCode | `~/.local/share/opencode` | `XDG_DATA_HOME` → `<data home>/opencode` |
| GLM / Kimi limits | The primary OpenCode folder's `auth.json`, separately opted in | Same OpenCode override |

T3 Code's own Claude and Codex folders are read for usage and live sessions together with the primary ones; each call is counted once, nothing there is written to, and their sign-ins are never read. Limits come from the primary folders only: a Claude status-line capture counts only when its session ran in the primary Claude folder (or, while visualizer reads no other Claude folder, in one it does not read, as before; never under `~/.t3`). Hermes profiles also contribute `home/.claude`, `home/.codex` and `home/.local/share/opencode` under their profile folder. **Settings → Diagnostics → Tool folders** shows resolved paths and `found`, `missing`, `permissionDenied` or `unsupportedFormat`. **Choose folder…** replaces a primary tool root, not adds an arbitrary scan location; **Reset** removes that choice. Restart visualizer after changing it. A chosen folder wins over an absolute environment override, then the default. Profile rows have no separate chooser. See the [full discovery guide](docs/USER_GUIDE.md#where-visualizer-looks) for account-file and environment details.

## Quick links

- [Appearance and dashboard layout](docs/USER_GUIDE.md#find-your-way-around)
- [Blob World legend](docs/BLOB-WORLD.md)
- [Install and first open](docs/USER_GUIDE.md#install-and-open)
- [Phone over Wi-Fi or Tailscale](docs/USER_GUIDE.md#open-the-dashboard-on-your-phone): private local-network (RFC1918) access is a separate opt-in, with optional per-network read authentication (existing protected setups remain protected).
- [Access keys](docs/USER_GUIDE.md#access-keys): create, revoke, rename and expire the keys other devices use.
- [Approvals macOS asks for](docs/USER_GUIDE.md#approvals-macos-asks-for)
- [Other machines](docs/OTHER-MACHINES.md)
- [Two accounts of the same provider](docs/USER_GUIDE.md#two-accounts-of-the-same-provider)
- [Command-line tool](docs/CLI.md): `visualizer` sees and changes the running app from Terminal or an agent on this Mac. The app links it into `~/.local/bin` at launch.
- [Agent setup](docs/AGENT-SETUP.md): the guide an agent follows to set visualizer up for you.
- [Usage and backups](docs/USER_GUIDE.md#usage-reports-and-backups)

The older folder import uses `~/Library/Application Support/visualizer/import/<name>/`; see [the import guide](docs/USAGE-LEDGER.md#importing-another-macs-data) before copying private data.
