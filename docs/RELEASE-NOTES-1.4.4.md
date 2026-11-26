# visualizer 1.4.4 — candidate

Projects and session names follow-up to 1.4.3. No change to tracking, totals, pricing or privacy defaults.

## Projects you can trust

- A Hermes session counts for a project only when it ran inside a Git repository. Hermes usually starts in the profile's own home, so the rest counts for the project you assign to that profile in **Settings → Reports → Projects** (or `visualizer projects assign example demo-project`). Assignments apply to all history at once and never change totals.
- A profile without an assignment reads **Example — no project** instead of one large Unknown project. Rows for the same profile or project from different billing classes are now one row.
- Your home folder, Hermes and tool configuration folders, profile homes and temporary folders are no longer listed as projects (for example the `profiles` and `tmp` rows). Visualizer never guesses a project from folders a session touched.

## Readable session names

- Session rows use the tool's own title: Hermes's session title, Claude Code's custom or generated title, Codex's thread name. Untitled Hermes sessions read by profile, e.g. **Example session · Mon 26 Oct**. Untitled sessions read the project or tool and the day, for example **visualizer · Mon 26 Oct**. No short codes such as `#048c69`.

## Candidate and installation status

Same signing as 1.4.3: the publisher's self-signed certificate, **not notarized**. macOS 14 or later, universal. Version and build: **1.4.4**. The ledger upgrades once to schema 6 on first launch.
