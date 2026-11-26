# visualizer 1.5.0

Limits and usage collection no longer depend on a live conversation or an open dashboard. Tool-folder diagnostics explain what is being read, conversation details stay with their own history, and Projects adds groups, estimated splits and profile archiving.

## Tool folders and account limits

- Settings → Diagnostics → Tool folders lists resolved Claude, Codex, Hermes and OpenCode folders, including Hermes profiles and their embedded tool homes. Choose folder… overrides a primary root; Reset returns to environment/default discovery. Restart after a folder change. This is known-folder discovery, not a whole-disk scan.
- Absolute tool-home environment settings are honored: CLAUDE_CONFIG_DIR, CODEX_HOME, HERMES_HOME and XDG_DATA_HOME. Local paths stay in Settings, not network diagnostics.
- Quota and configured balance collection starts at launch. No session, visible provider card, expanded section or open window is required. Display filters do not stop collection; optional readers keep their consent requirements.
- Codex checks standalone sign-ins, Hermes global/profile stores and rotation pools, profile-local Codex homes and OpenCode OAuth. The same proven account is read once; distinct accounts get labelled limit rows. Claude checks discovered account homes independently of sessions, while its main bars still select the first result.
- A newer account window supersedes an older one. Failed reads keep the original observation age; expired, stale or unavailable readings say Last known / Current unknown, never a made-up 0%. No credential refresh or auth-store write is requested by the native account reader.
- Hermes/OpenCode history and Claude/Codex transcript ingestion run independently of visible sessions. Codex includes archived rollouts. A source failure does not erase another source's usage.

## Working and Available conversations

- Empty Hermes conversations without messages or token/context evidence are not shown or counted. Working still means activity within three minutes. Available means a resumable conversation with context, not a placeholder for an offline profile.
- Unrouted CLI/worker conversations stay Available for one hour after last activity. Routed chats with context remain while their gateway runs. Other ended conversations keep their two-minute grace; a chat reset replaces its predecessor immediately, with no duplicate-row grace.
- Profile sections have explicit boundaries in compact, detailed and browser views. Concurrent conversations retain the sender-assigned profile name and number across Other Mac, the web dashboard and Blob World. Proved continuations keep their identity; unresolved ancestry does not become warning prose on a row.
- Session details include only that conversation's proved continuations and delegated descendants, not the profile's whole history. Agents are newest first, ten initially, with Show all (N). The Hermes Sessions section no longer repeats weekly usage; Analytics and Usage Reports remain separate.
- Compact status says Available. Unknown context is not drawn as a full Blob World body. Hide idle / Hide sleepers hide Available only, including idle conversations holding context; Working and unknown-status rows stay visible, and working children survive a hidden parent.

## Recent events

- Keep one latest finish per conversation, up to twenty stored and six shown in either native layout.
- A conversation that still exists keeps its finish regardless of age. After it disappears, the event lasts one hour. At the cap, gone events are evicted first, oldest first; live events are only evicted when necessary.
- Both native layouts show the same timestamp: time today, Yesterday plus time, or a date and time for older finishes.

## Projects, groups and history

- Projects are Git repositories, not arbitrary folders. Worktrees fold into their Git common repository; recorded opaque identities preserve attribution after a worktree is deleted. Unproved missing paths are not guessed into projects.
- Settings → Usage & reports → Projects has a searchable repository/group assignment chooser. Create, rename and delete local groups and add/remove repositories there or with the CLI. A real Git starting folder wins over a profile assignment; assigning one repository sends the remaining work to that repository.
- A group assignment gives Hermes sessions without a Git start an estimated split from tool-call workdirs and file paths inside member repositories: one match gets all, several get equal shares, no match stays the profile's own work. Sub-agents are evaluated independently. Only repository identities are retained, not tool arguments or message text; peer attribution is never guessed.
- Projects has one No project row. Profile detail shows its own work; group detail labels estimated split and mixed-session token share. Analytics → Project uses the same allocations, including joint machine/tool/profile filters.
- Archive/unarchive hides old profiles from assignment lists and default profile choices without changing history, totals or project attribution. Include archived reveals them in Analytics and Usage Reports. Missing profile folders are offered for archiving, never archived automatically.
- Profile detail in Usage Reports includes period-scoped Sub-agents: counts, tokens, API price, models and newest-first entries, ten initially with Show all (N). Every session row has a date; missing continuation segments read Earlier part with a date, or Date unavailable.

## Smaller changes and removals

- Codex account limits now use the same thin meters, inline window labels, severity colours and reset-time formatting as Claude in both native themes; last-known readings remain grey and source/age information stays in the tooltip.
- An idle conversation with working delegated agents stays Available with an agent-working label and no root run timer. Only its own running turn shows Working and a run timer; child activity and counts remain independent across native, web, peer and command-line snapshots.

- Settings → Connections → Self-hosted lists detected models per machine, with local display names, tracked-catalogue search and optional per-million input/output/cache prices; query-time estimates distinguish published prices, your price and no price while retaining tokens and stored ledger facts.

- Other Mac is the only Mac-to-Mac connection: LAN and/or Tailscale, with optional pairing keys per network. The separate signed Hub/Node sharing path is removed. No network or name-sharing default is enabled by this update.
- Reports are saved/exported manually. Automatic report generation and report notifications are removed; existing saved reports remain readable.
- The local read-only API remains on loopback, with its own bounded socket, privacy, coverage and digest helpers; removal of the old sharing path does not turn it into remote control.
- Exact GPT-6.1 Terra pricing is registered. Unknown model IDs do not receive generic OpenAI dollar estimates; tokens stay counted when a price is unavailable.
- Updated the source-location guides, ledger schema documentation and macOS approvals. Saved-key reads remain non-interactive; earlier Always Allow approval does not guarantee every later build. Explicit key changes and external account helpers can require separate authorization.

## Accounting, consistency and cleanup

- Native weekly headlines read the durable usage ledger, independently of visible rows, and roll over at the calendar week without waiting for new usage. Earlier weekly state is kept for migration and archives.
- A Hermes profile with several conversations is one normal row with an arrow ("Profile · 3"): it opens to show each conversation and closes again, and remembers your choice. Profiles keep a fixed alphabetical order within Working and Available, so rows no longer move when activity changes.
- The app, web dashboard, Blob World, CLI and Other Mac read one shared live-session snapshot. Shared test fixtures check that native and web give the same counts, states, freshness and limit values.
- Deployment-specific model aliases and route labels are no longer built in; they can be supplied as an optional local mapping file. A new install behaves generically for self-hosted models.
- Model names without an official price, such as codex-auto-review, show tokens with an unpriced reason instead of an estimated dollar amount.
- Removed placeholder and unresolved session rows, the old dead-session export path and the unused widget export.

## Candidate and installation status

Same signing as 1.4.7: the publisher's self-signed certificate, **not notarized**. macOS 14 or later, universal. Candidate version and build: **1.5.0**. Ledger schema stays **6**, verified in UsageLedgerSchema.swift; this update does not claim a new schema migration. Signed-build, installed and receiving-Mac acceptance remain separate release checks.
