# Usage reports and analytics

Open the desktop **Dashboard** for Analytics, weekly views and Usage reports. The browser dashboard also shows usage history. These views use local recorded data; they are not provider invoices.

## Peer profile labels

Private peer profiles use compact labels such as **Other machine · profile 1a2b3c4d** in native and browser reports. The full `pu2-` identity remains the grouping/drill-down key and is only shown in technical help/tooltips. Rare short-code collisions receive deterministic numbered suffixes; totals and source row order do not change. Existing consented profile names remain readable. This does not enable name sharing or try to reverse hashes by matching current session names.

Private imports retain each profile's original pseudonym instead of merging all profiles into one generic “Other Mac profile” bucket. Previously imported generic buckets cannot be split without another publication from the other machine; no historical names are invented.

## Explore history

Choose a range, day/week/month buckets, a metric and a grouping such as provider, tool, model, billing class or machine. Hover a bar for its breakdown. Grouped by model, every model keeps its own series, including models with no price; colours repeat after seven, and models are not folded into Other. The browser view also offers a table. Selecting a machine uses its own slice when available.

For a single day, hourly columns use recorded hours. Data without an hour remains labelled **Hour not recorded**; weekly-only history stays weekly and approximate. The app does not spread it evenly to make a complete-looking chart. Estimates filled in from the current price list are day/week figures, so they can appear under **Hour not recorded**.

The app publishes `usage-history.json` for these views. `visualizer series` answers with the same series rules; see [Usage, series, pricing and reports](CLI.md#usage-series-pricing-and-reports).

The history is a projection, not another source of usage: Mac, Linux collector and control host all read the ledger through the same publisher. A cheap file-revision check skips unchanged inputs without SQL, rebuilds or writes. Changed inputs are coalesced to five minutes; the trailing timer also retries failed reads/writes with 5-second exponential backoff capped at five minutes, even without another ingestion event. Settings changes invalidate the Mac projection. Publication reads one consistent ledger snapshot and only settles the input revision after a successful private atomic write.

The complete aggregate takes priority over optional nested filter copies. If the aggregate already exceeds the 512 KiB optional-fan-out work budget, or those copies exceed the 4 MiB document budget (or the filter-count bound), the publisher keeps all aggregate days and machine totals, omits the filter detail and displays a notice. It never truncates totals to fit. Readers compare the document's input revision with the ledger and mark superseded/legacy copies **stale**; a stale zero is not presented as current usage. Unreadable history shows totals as unknown instead of retaining a current-looking cached zero.

The usage history publisher does not write `widget-snapshot.json`. The desktop widget is not included in this release.

## Find who used what

Choose **Day**, **Week**, **Month**, **Dates** or **All time** in Usage reports. **Dates** takes any first and last day, both included. **All time** covers everything the ledger holds and shows its first and last day. To see what a project cost in total, choose **All time** and read its row under **Projects**.

Below the totals are lists of the projects, models, tools, profiles, providers, machines and sessions with usage in those dates. No list stops at its largest entries: each has pages, and the search field looks through all of them. A session is also found by its project, tool, model, profile, provider or machine.

Click a row to open it. The lists then show only its usage, by everything else, and the sessions behind it. Click another row to narrow further, for example a project and then a model. Each opened row appears above the lists; click it there to take it off again. An opened session also names the session that started it and the sessions it started; those are counted on their own.

How the lists count:

- Sorted by **API price** or **Tokens**, largest first. Usage with no recorded project, model or other value stays in a row of its own at the end of the list.
- **$12.34+** means that part of the usage has no price, and **no price** that none of it has. Open the row for the reason and the number of records.
- With **Both**, the lists include usage that is not marked as subscription or pay-per-use, and say how much. The headline total leaves it out.
- An older total recorded only for a whole week counts in **Dates** when all seven days are chosen, and in **All time**. Calendar periods show it as before, with a note.
- Comparisons with the period before, budgets and saved reports belong to a day, week or month.

## Choose the right money total

| Label | Meaning |
| --- | --- |
| Total at API prices | Per fact, reported cost where available, otherwise an estimate or API-price equivalent |
| API spend (pay-per-use) | Each metered call counts once, using its recorded charge or, if missing, its estimate. The label changes to **est. API spend** if any part is estimated. API-price equivalents are excluded. |
| Actual API spend | Source-reported charge amount |
| Estimated API spend | Estimate, not a confirmed charge |
| Subscription API-price equivalent | Comparison with API prices, not a subscription bill |
| Unknown billing | Source did not establish how it was paid; kept separate |
| Reported by the tool (its own rates) | The estimate the tool logged for metered usage |
| Estimated by visualizer | A metered API estimate calculated by visualizer |
| API-price equivalent (visualizer list price) | A metered call valued at list price for comparison only |

**Who priced a Gemini API-key call.** Two calls to the same Gemini model can show different prices. The tool may have logged its own cost at older rates. For a call the tool did not price, visualizer can supply a list-price equivalent. The same model can also have estimates from visualizer through another metered provider.

For **Total at API prices**, an aggregate with unknown per-request context tiers can still have a nominal comparison value at published base rates. Included estimates carry a separate context-tier-unknown count; they are **not a bill** and do not change Actual API spend or API spend (pay-per-use). Known single-request tiers and source-recorded amounts, including zero, retain precedence. In the browser history, **est.** identifies included tier estimates; **partial** or **Not priced** means some recorded usage is genuinely excluded from dollar valuation. Tokens/calls remain counted in either case. The hourly view does not invent request times for a day-only price correction.

The API billing filter selects metered use; subscription selects included usage. Both also includes local/self-hosted usage, with unknown kept in its own bucket. A parent and its delegated children must not be counted twice.

### Price sources on mixed rows

Open a model, profile, tool, session or provider to see the amounts by price source. **About these numbers** shows the same breakdown for the period. Each part is already included in its money kind. The dashboard and newly generated reports show the same split.

A provider name alone cannot identify the endpoint. Where evidence is missing, as can happen with imported usage, the report keeps the general label or shows **price source unknown** within a split. A price source does not establish whether you were billed. Stored history, spending totals and budgets stay unchanged.

## Periods and coverage

Reports use calendar days, ISO weeks and calendar months in the accounting time zone recorded by the ledger. An open period is live; a completed period can be saved as a report. Exact, reconstructed, estimated, lower-bound and unavailable quality labels tell you how much to trust a total.

The desktop's per-tool weekly detail is labelled **This Mac only**: its metrics come from this Mac's local weekly records, not a combined total for linked Macs. A zero here does not establish zero use on another Mac. For recorded usage across linked Macs, open **Usage reports**, check the date range, filters, coverage and machine breakdown. Remote live sessions do not feed local weekly counters; report imports use their separate ledger path.

In the Mac app, open **Usage reports → Models** to see why Gemini 3.8 Flash, Gemini 3.6 Flash or an Antigravity routing model has no verified rate. Open the model: the note counts only the records excluded for that reason in the selected period and billing filter. The same row can still show amounts the tool reported for other records.

Analytics and report costs are **estimated from local session logs; your provider bill is authoritative**. A cost the source recorded wins; otherwise the current price list fills the estimate without rewriting stored history. Unpriced usage still counts toward token totals. Local model aliases are resolved only where the [ledger rules](USAGE-LEDGER.md#local-model-aliases) allow. Provider billing exports remain the only proof of what DeepSeek, Nous Portal or other providers charged; usage outside the recorded tools is absent from these logs. See [Pricing maintenance](PRICING-MAINTENANCE.md#how-missing-prices-are-filled).

The report shows breakdowns by the dimensions available in the source. Missing attribution remains visible. An empty or incomplete period is not presented as a complete zero-spend report. Historical weekly corrections remain approximate.

**Profiles** lists Hermes profiles only. **Projects** applies to every tool: local Git resolves the starting directory to its common repository, including worktrees. Non-Git folders are not projects. Missing attribution remains unassigned unless a recorded opaque Git identity or explicit repository-root source proves it; schema migration does not guess Git provenance. Profile assignments and group splits are explained under [Projects](#projects).

**Sessions** is one expandable list, with delegated/helper children under the session that started them. Previous/Next page through 50 root sessions at a time; expanded children remain attached to their root. There is no separate Parent sessions table or Not delegated bucket. Missing ancestry does not discard measured sessions.

Profile, project, session, provider and model are independent breakdowns of the same period; never add the tables together. **Not shown** is the scoped period total minus that list's published rows, not merely its current page. OpenAI combines the `openai` and `openai-codex` vendor IDs for display/grouping; Tool still distinguishes Codex CLI and Hermes. Stored provider IDs and billing/quota routes do not change.

## Private profile and session labels

Paired usage uses **Other machine · profile …** and **Other machine project** (stored as `Other Mac profile` and `Other Mac project`) unless the publishing machine shares names. On a Mac, use **Share profile and project names with other machines** in Settings → Connections → Other machines. On a Linux collector, run `visualizer settings set peer.share-names on` there. The default is off on both.

Both share only Git repository names confirmed on disk and Hermes profile names. Worktrees use the main repository’s name. A plain folder or a repository path recorded by a tool without confirmation stays private. The home folder's name, account name, paths, key-shaped labels and hashes are excluded. Shared project names compare case-insensitively across machines. Label changes replace the previous import at the next successful usage refresh (roughly 15 minutes).

Session and event identities remain pseudonymized regardless of that setting. Session rows use the tool's own title when it recorded one (Hermes's session title, Claude Code's custom or generated title, Codex's thread name); otherwise they read the project, the Hermes profile or the tool, and the day, for example `visualizer · Mon 26 Oct` or `Other machine · Codex CLI session · Mon 26 Oct`, numbered `2`, `3` when names repeat. Labels never display a digest suffix or short code, and prompt text is never used as a title. The browser does not invent missing ownership.

## Projects

A project is a **Git repository**, identified locally by its Git common directory. Linked and agent worktrees fold into the repository of the main worktree; its basename supplies the name, merged case-insensitively. Non-Git folders never become projects. Opaque recorded common-directory identities keep deleted worktrees attributable. Without one, a source explicitly recorded as a repository root may retain that root's basename; an arbitrary missing working folder is **Unknown project**, not a guessed repository.

**A home folder under Git.** If your home folder is itself a Git repository (for example, to track dotfiles), it is not a project. The search for a repository stops at the home folder: a folder under it belongs to a project only when it has a repository of its own, or is inside one, below the home folder. A session started in the home folder itself has no project either. A linked worktree of the home folder's repository still belongs to that repository, wherever it is, also after it is removed. One case has no answer left on disk: a worktree inside the home folder that was removed before you updated from 1.5.38 or earlier, on a machine where that version had also filed a plain folder under the home repository. Usage read later from it has no project, unless T3 Code created the worktree and still has it on record. Usage that an earlier version already filed under the home folder's name stays there.

The Linux collector resolves folders the same way, including those in home folders under `/home` (`/net` and `/Network` are never walked, on any system). Usage recorded earlier under a worktree folder's name, or with no project, is repaired once, a little each round once new usage is caught up, on every machine: it moves to the repository that the session's own record (its whole transcript, or its Hermes session's working folder) leads to **today** through Git. So old usage in a folder that has since become part of a repository moves into that repository. A transcript or folder that is gone, a folder outside Git, two repositories behind one folder name, or a transcript that could not be read whole leaves the usage as it was. While it runs, one project can show under both its old folder name and its repository name; on a large history this can last hours, and usage shared with other machines updates gradually over the same time. The repair logs only counts, including a line at most once an hour while it waits for new usage to be read. Saved reports are not rewritten; saving a period again records the change as a new revision.

**A folder another repository used later.** A worktree folder can be removed and the same path used again by another repository. Usage moves to a repository by its folder only when the folder was already that repository's when the session first ran there. For a linked worktree, visualizer takes that time from when Git wrote the worktree's files; a worktree that was moved, repaired or copied counts only from then, or not at all. To move usage already saved, a record of a folder that is gone only covers sessions up to when visualizer last found the folder (the time is saved again at most once a day, with other usage), and a record saved by 1.5.38 or earlier carries no time and moves nothing on its own. A folder in a repository's own checkout counts by its path, unless visualizer has seen another repository at that path. A session with no time on its lines, or that started before the folder joined the repository, keeps its folder name; T3 Code's checkpoints (below) can still show the folder. The repair's log counts these as `worktreeNewer` (the folder joined the repository after the session) and `worktreeUnproven` (nothing shows when). New usage read from a transcript line, or a Hermes or OpenCode session, from before the folder joined its repository is not filed under that repository either. New usage from a removed worktree read after visualizer last found it (for example the last lines of a session, read after a restart) keeps the saved repository, so one session keeps one name, unless visualizer saw another repository at that path; then only what the record shows gets it.

**Deleted T3 Code worktrees.** When a Claude Code or Codex session's folder no longer exists, visualizer checks T3 Code's own records on the same machine. If T3 Code recorded that exact folder as a worktree of one of its projects, and that project's folder still exists and is a Git repository, the usage is filed under that repository, provided that repository itself shows the folder was one of its worktrees. T3 Code's records describe today, and a project can be pointed at another folder later, or another repository can be put at the project's folder, so only T3 Code's own checkpoints inside the repository show it. The folder's name must have the shape of the fingerprint T3 Code gives a worktree it creates (including the numbered form T3 Code uses when that name is taken); the shape alone proves nothing. At least one thread T3 Code records in that folder must have a run, and every such thread must pass: T3 Code records exactly that folder as the thread's working folder and holds the ready checkpoint of the run it records there, and the repository holds T3 Code's checkpoint of every run of the thread and of the state before its first run (checkpoints stay when the worktree is removed, and move with the repository). A thread that ran in two repositories proves neither, because T3 Code starts its checkpoints again in the second one. Threads T3 Code records without any run are left out. Folder names never count, and neither does a fingerprint computed from the repository's folder or Git's list of worktrees: both name a path, and another repository can be put at that path. If T3 Code removed a thread's checkpoints, for example in its storage cleanup or when a turn is edited, the folder is not shown. If visualizer itself recorded the folder's repository while the folder existed, that record decides first. This applies to new usage and, through the same one-time repair, to usage already recorded under the folder's name; the repair looks at the project's folder on disk when it decides, never at an answer kept from an earlier lookup. Nothing is guessed from folder names or places: a folder T3 Code does not record, a project folder that is gone or no longer in Git, a folder T3 Code records for two different projects, or a folder nothing above shows belongs to that repository (for example after the project was pointed at another repository, even one with the same name) keeps its usage as it was. T3 Code's records are only read, at most once every ten minutes and only while a missing folder needs them; nothing from them except the repository name is kept. If T3 Code's records cannot be read, nothing changes and visualizer tries again later; if there are none at all, the catch-up of older usage looks again at the next two app starts, then stops. Usage imported from other machines is never changed.

**Deleted T3 Code worktrees whose transcript is gone too.** When a Claude Code or Codex session's transcript no longer exists, the one-time repair can still move its usage through T3 Code's own link from that exact session to the thread that ran it. Usage moves only when all of these hold: T3 Code links the session's id, for the same tool (Claude Code or Codex), to exactly one thread (an archived or deleted thread still counts); that thread's worktree folder has the very name the usage is recorded under; the session ran in that folder, shown by the shape of T3 Code's fingerprint in the folder's name and by that thread being one of the threads whose checkpoints show the folder (a thread without a run there shows nothing); T3 Code records that folder for one project only; that project's folder still exists and is a Git repository; and the folder is shown to belong to that repository by T3 Code's checkpoints, as above. Here visualizer's own record of the folder never decides alone, because it names a path and another repository can later be put at the project's old path and get the same folder: it can only stop a move, when it names another repository. A session with usage under several folder names is decided name by name. A sub-agent session that T3 Code does not link itself is decided by its parent session's link instead, with the same rules (the parent's own link only, one level); if the sub-agent has a link of its own, that link decides even when it fails a rule. No link, a link to two threads, a folder with another name, a folder nothing shows the session ran in, a folder recorded for two projects, a project folder that is gone or no longer in Git, a folder nothing shows belongs to that repository, or a folder visualizer recorded in another repository leaves the usage as it was; the repair's log counts each reason. Nothing is guessed from a folder's name alone, and T3 Code's records are only read, never changed. A repair that already finished on an earlier version gets one more short pass over usage with no transcript, once; a repair that starts, or is still running, on this version checks these links as it goes. While T3 Code's records cannot be read, the pass waits and tries again later; with no T3 Code database, it looks again at the next two app starts, then stops, as the catch-up above does. This also holds for a repair that starts on this version without a T3 Code database: its walk finishes as usual, and the links are checked at the next two starts if T3 Code appears. A T3 Code database without run or checkpoint records shows nothing, and that usage stays as it was. Only day totals are covered: older weekly totals carry no session id and stay as they are.

In **Settings → Usage & reports → Projects**, assign a Hermes profile to one repository or to a named **project group**. The searchable assignment chooser lists known repositories and groups, not arbitrary folders. Create, rename or delete groups and add or remove repositories there, or use `visualizer projects group create|rename|add|remove|delete|list` (see [CLI](CLI.md#settings)). Preferences are local and apply to all history without changing accounting totals. A session that started inside a real Git repository always goes to that repository. A profile assigned a single repository attributes everything else to its assigned project, including its own maintenance work. With no assignment and no repository evidence, it has no project.

For a profile assigned a **group**, Hermes sessions without a Git starting folder use an **estimated split**. At ingestion/rebuild, visualizer reads only session identity/ancestry and tool-call JSON from the read-only Hermes store. Terminal workdirs and file-tool paths resolve through Git, restricted to the group's repositories. One matching repository receives 100%; several receive equal shares; no matching repository leaves that session as the profile's own work. Each sub-agent is evaluated independently. Only repository identities are retained, never tool arguments or message content. The group row expands into repositories labelled **estimated split** and **mixed sessions: N% of tokens**. Peer sessions without attribution metadata are never split by inference.

The Projects list has one **No project** row, not one per profile. Each profile's detail shows **Profile own work** (using that profile's display name). **Analytics → Project** filters by repository or group using the same allocation as Usage reports; machine, tool and profile selections remain scoped to that project. The web dashboard has the same Project menu. Every project with usage is listed, however long the history (up to 1,000 per list; a longer list says how many it leaves out, and their usage still counts in every total; archived profiles come last in the Profile list), and a project's history is read when you pick it.

### Archive profiles and review sub-agents

Archive/unarchive from the profile row in Settings → Usage & reports → Projects, or with `visualizer profiles archive|unarchive|list`. Archived profiles leave assignment lists and default profile pickers/lists; **Include archived** in Analytics and Usage reports reveals them. History, totals, assignments and project attribution stay unchanged. Profiles whose folders are gone are offered under **Not found on this Mac — archive?**, never archived automatically.

Open a profile in Usage reports for its selected day, week or month's **Sub-agents**: count, tokens, API price, models and newest-first entries, ten initially with **Show all (N)**. Hermes requires both `source='subagent'` and parent ancestry; continuation parents alone do not count. Existing Claude Code/Codex sub-agent markers retain their source-home profile provenance where available. Every Sessions row shows its date; a continuation's missing earlier segment reads **Earlier part · <date>**, or **Date unavailable** when the source supplies none.

These are display labels, not new identities: stored pseudonyms, grouping, filtering, ordering and totals stay unchanged, even if two compact codes coincide. They do not reveal the original private profile/session names or paths, and do not enable name sharing. Ordinary names and malformed tokens keep their existing presentation. The browser retains the full published label in the tooltip and escapes both tooltip and visible text.

## Provider API budgets

Optional monthly USD budgets track a metered provider route. **Actual spend drives progress; estimates are not added** to it and are shown separately. Subscription equivalents and local model equivalents do not consume an API budget. Set budgets in the usage/report settings. They are local guideposts, not provider-enforced spending caps.

## Capacity is separate

**Kimi subscription limits** are an optional account reading, separate from execution. The not-connected explanation is: “Kimi execution is tracked through OpenCode/Hermes. Subscription limits are not connected until you enable Kimi subscription limits.” Hermes execution comes from `hermes.session_model_usage.v1`; it is not added again as capacity. Connector states such as `unsupported` or unavailable carry a reason instead of a made-up percentage.

## Save reports manually

Save or export a report manually from Usage reports or with the CLI report commands. There is no automatic report generation or report notification service.

A saved report is sealed in the local `usage-reports/` archive with its schema version and digest. It preserves its original document; a later revision records changed inputs rather than silently rewriting history.

## Backups and other machines

Use **Download backup…** and **Import backup…** in **Settings → Storage** for portable usage backups. Importing adds missing usage and keeps newer records. Clearing history and importing each save a dated backup first; **Restore last backup** undoes the last clear or import. See [the User Guide](USER_GUIDE.md#usage-reports-and-backups).

Other machines sharing and folder imports keep per-machine identity. Repeated imports replace previous facts for that machine, avoiding duplicate totals. See [the ledger guide](USAGE-LEDGER.md#importing-another-macs-data).

## Contributor reference

Core files in `Sources/ClaudeVisualizerCore/` define the shared rules: `AccountingCalendar`, `UsageReportBuilder`, `UsageReportArchive`, `UsageHistoryDocument`, `DesktopUsageAnalytics`, `UsageProviderBudgetEvaluator`, `UsageReportLedgerSource`.

`Services/UsageReportExportService.swift` (app) is the only place the live report archive is resolved. The archive is separate from the peer state export. Pseudonyms replace raw session identities in report documents; privacy validation rejects unapproved fields. Check [Privacy](../PRIVACY.md) before adding fields or exports.

The weekly block of the state export carries `weekId` (`YYYY-Www`, accounting calendar) and `weekStart` from each tool's own weekly accumulator. The browser dashboard combines machines' weekly totals only when every visible machine is live, reports a weekly record and shares one `weekId|weekStart`; otherwise it shows `—` with the reason (`calendar windows differ — not combined` or `partial coverage — not combined`).
