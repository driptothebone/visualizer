# visualizer 1.4.3 — candidate

Usage structure follow-up to 1.4.2. Each Mac still tracks itself in its own ledger and imports the other Mac's facts; every screen reads the local ledger.

## Profiles, projects and sessions

- **Profiles** are Hermes profiles only. Claude Code, Codex CLI and OpenCode no longer store their folder name as a profile; existing records move to projects when the ledger upgrades (no token totals change).
- **Projects** for every tool: the Git repository of the working folder, read from local Git only. Worktrees fold into their repository; folders outside Git keep their name; records with no folder show as **Unknown project**.
- **Sessions** is one list, 50 per page. Delegated and helper sessions sit under the session that started them. The separate Parent sessions table and the Not delegated bucket are gone.
- **OpenAI** is one provider: Codex CLI and Hermes `openai-codex` usage both count under OpenAI; the Tool column still tells them apart.

## Both Macs

- Analytics refreshes reliably after the other Mac's usage arrives, so **All machines** includes it. This Mac / Other Mac filters stay; new **Tool** and **Profile** filters.
- New setting **Share profile and project names with the other Mac** (off by default). With it on, paired Macs show each other's real profile and project names; with it off, they read Other Mac profile / Other Mac project — never a hash code. Session, event and machine identities stay pseudonymous; no new network access or key change.

## Compact Hermes rows

- The compact row shows the profile name only; **Example 2** appears only when two Example conversations run at once. The status now sits next to the percentage.

## Candidate and installation status

Same signing as 1.4.2: the publisher's self-signed certificate, **not notarized**. macOS 14 or later, universal. Version and build: **1.4.3**. The ledger upgrades once to schema 5 on first launch.
