# How usage history is counted

visualizer keeps a local usage ledger so reports can compare tools, providers, models and machines. Its SQLite file is `~/Library/Application Support/visualizer/usage-ledger.db`. It contains private usage data; scripts should use `visualizer usage` and `visualizer series` ([command-line reference](CLI.md#usage-series-pricing-and-reports)) instead of opening it directly.

## Sources

| Tool | Input | Measurement source |
| --- | --- | --- |
| Claude Code | Session and child-agent transcripts | `claude-code.transcript_usage.v1` |
| Codex CLI | Local rollout logs | `codex-cli.rollout_usage.v1` |
| Hermes | Per-session/model counters | `hermes.session_model_usage.v1` |
| OpenCode | Local message database | `opencode.message_usage.v1` |
| Antigravity in T3 Code | Conversation databases in T3's Antigravity profiles | `antigravity-t3-v1` |
| Antigravity CLI | Standalone conversation databases | `antigravity-cli-v1` |

Antigravity usage comes from recorded model calls. A conversation UUID and response identifier identify one call across both folders. Without a response identifier, generation and retry positions distinguish calls. A repeated step does not add another copy. Only calls with a recorded time can enter a day and hour. An unreadable or changing file leaves the last confirmed usage in place.

For Antigravity, **Google** identifies a Gemini model's provider. Billing stays **Unknown**. Where the recorded model and tokens match a verified Google rate, the ledger carries a list-price equivalent. It never counts toward pay-per-use spend or budgets. A retry with an unidentified model stays unpriced.

Hermes session totals (`hermes.sessions.v1`) are a reconciliation fallback, not another amount to add on top of its model counters. Each Hermes fact is the growth of one of Hermes's own counters since visualizer last read it, so reading the same counter again adds nothing and a profile that was not read for a while is caught up in full the next time it is read. One pass reads up to 100,000 sessions and 200,000 per-model rows of a profile. A profile that cannot be read (beyond that size, an unreadable database, a Hermes version that stores usage differently) is not skipped silently: the ledger records the reason and the time of the last successful read, `visualizer doctor` shows it (`sources.hermes`), and Usage reports, Analytics and the `usage` and `series` commands say that Hermes usage since that day is incomplete. Older weekly archives can supplement weeks without detailed transcript facts. A weekly total is not added again when the same machine/tool week has day facts.

## What the numbers mean

Cost totals are estimates from local session logs; your provider bill is authoritative. API-price totals use the published base tier for priceable aggregates without per-request sizes, including existing Hermes history. Missing prices are counted in tokens next to the comparison totals.

- **Reported API spend:** an amount supplied by the source.
- **Estimated API spend:** a calculated or tool-estimated amount, labelled as such.
- **Subscription API-price equivalent:** what recorded tokens would cost at API prices, not your subscription fee.
- **Local/self-hosted usage:** local model activity; an API equivalent, when available, is not money paid to a provider.
- **Unknown:** the source did not establish a value or billing class. Unknown is not zero.

Billing follows the recorded route. In particular, `zai-coding-plan` and `kimi-code-plan-global` are subscription routes, distinct from ordinary metered API routes. Shared model names alone do not prove which account paid.

Facts keep their measurement quality. Exact, reconstructed, estimated and lower-bound records are not interchangeable. A gap spanning midnight cannot honestly become precise daily usage. Older weekly-only figures remain labelled approximate; they cannot be split into invented days or hours.

Older Claude weekly archives were written by a parser that counted each response once per transcript line. A versioned correction divides them by fixed per-kind factors and re-prices them where the archive allows; corrected weeks are approximate (roughly ±15%). A corrected import replaces the earlier one; it is never added a second time. A week whose model cannot be identified stays unpriced.

Weeks saved from this version on are marked as counted once per response. The ledger reads those weeks’ Claude Code and Codex transcripts itself, from every supported home, so a saved week never replaces them. It is used only when the ledger has no daily records for that week, for example after its transcripts were deleted. It is not corrected and is not labelled approximate. Weeks saved by earlier versions carry no mark and are handled as above, on this Mac and in an imported folder.

A saved Claude Code week is checked once against the ledger’s own records for that week, after the ledger has read every transcript. When the ledger holds the week, the saved week’s tokens, cost and session count become the ledger’s, so weekly history agrees with Usage reports. The session count is then the number of conversations with usage that week; a sub-agent is not a session. A week the ledger’s records reach back to and hold nothing for is a real zero. A week saved as zero while sessions ran, which the ledger does not hold, is marked unknown: `visualizer history` shows it without numbers and says why, never as zero, and it is rebuilt if the ledger later holds it. Only a marked week or a week saved with zero tokens is checked; an older week with totals of its own is never changed. The saved session entries keep their values, so a rebuilt week’s project list can add up to less than its total. This also repairs the weeks earlier versions saved as zero: they saved the new week’s empty total when a week ended, and did not list sessions run from T3 Code’s own Claude folder. A week whose totals are the ledger’s is, like a marked week, only a fallback for the ledger and is not corrected.

A new ledger records the machine’s time zone. Its accounting days, ISO weeks and months continue to use that zone if the machine changes time zones. Imported peer facts keep their source machine’s period keys. A shared usage document names its sender’s recorded zone, and a dropped folder’s ledger records its own; each imported day or week label is checked against its instant in that zone and stored unchanged. The same day label can therefore cover different UTC intervals on different machines: a combined day is a sum by calendar label, not one shared UTC interval. A document from Visualizer 1.5.37 or older names no zone and is checked in this Mac’s zone, as before; an entry whose label contradicts that zone is not imported, and the import reports how many entries it left out. A document or folder naming a zone this Mac cannot use is refused whole, with the reason logged. Backups with different accounting zones cannot be merged.

Exact events use their local hour. For sources that store only UTC-hour growth, the chart labels a bucket by its start in the accounting zone. If that bucket crosses local midnight, the growth stays in the day totals as “not by the hour.” Hermes message counts exist only per UTC hour, so in a zone whose offset is not a whole hour (for example UTC+05:30) a session hour that crosses local midnight is counted on the day it starts; elapsed time with no message counts is split at midnight.

## Importing another Mac's data

Prefer **Other machines** for live sharing, or **Download backup…** / **Import backup…** in **Settings → Storage**. Use one method per Mac: a backup import is matched by its own record identities, so importing a backup from a Mac whose usage already arrives through Other machines or a folder import can count that usage twice. The older folder import remains available:

1. Quit visualizer on the source Mac before making a consistent copy of its app-data folder.
2. Copy that Mac's `~/Library/Application Support/visualizer/` into `~/Library/Application Support/visualizer/import/<name>/` on the destination. Versions before the app-data migration used `~/.claude/visualizer/`.
3. Launch visualizer on the destination and inspect the machine breakdown in reports.

The `import/<name>/` folder is read, not edited. An updated copy replaces the earlier import for that machine instead of adding to it. Live Other machines imports take precedence over an old folder import of the same machine. Each live refresh applies the sender’s complete history in one transaction. It keeps matching records, replaces corrections and removes missing records. Project labels are checked separately because they can change without a change in token counts or cost. Weekly-only records saved by earlier versions remain approximate. Treat a whole app-data folder as private: it may include more than usage history, including a separate provider sign-in.

Reports, the Analytics chart and the web usage history show the first machine under its current name on this Mac (the name given to it in **Settings → Connections → Other machines**, else a Linux collector's own hostname), or **Other machine** when it has none. Renaming it changes only the name shown: its usage stays one row, and nothing stored is rewritten. Added machines show the name their usage was shared under.

Which machine is the first one is never guessed from a name: each import records which connection delivered it. Usage imported by an earlier version carries no such record, so it shows as **Other machine** until that machine shares its usage again. When the first connection is paired with a different machine, only the machine it delivered last takes the name. Two machines with the same name stay two rows, and the web dashboard shows each machine's own history on its tab.

## Local model aliases

Some local gateways report a generic alias instead of the model they ran. On an explicit local route, grouped reads resolve a known alias to its documented model for whole days on which only that model ran, and price it through that model's API equivalent. Days on which the model was switched stay ambiguous, because daily totals cannot be split at the switch. A model with no API equivalent is labelled that way. The original model name stays in storage; only reads and model filters use the resolved name.

## Storage and migrations

The current ledger schema is **8**, as declared by `UsageLedgerSchema.version`. Version 8 adds Antigravity to the allowed tools. It rebuilds the fact table with the existing IDs, values, digests, indexes and dependent schema, preserving money and weekly state. It checks row counts, foreign keys and database integrity before committing. Project attribution is read/rebuilt by the source adapters, not fabricated by the schema migration. Each migration runs in one transaction, with its version recorded last. Failure rolls back that step. A newer, unsupported schema is refused without a downgrade attempt. Back up before an upgrade; replacing the app alone does not undo a data migration.

History clearing is an explicit Storage action with a backup. Source logs are separate and may still exist. See [Migration and rollback](MIGRATION-AND-ROLLBACK.md) and [Privacy](../PRIVACY.md) for retention and other stores.

## Contributor reference

`UsageLedgerSchema.swift` defines migrations. `UsageLedgerStore.swift` owns reads/writes, `UsageLedgerQuery.swift` bounds queries, and `PricingProvenance.swift` pins money assumptions. `CLILedgerIngestion.swift`, `HermesLedgerIngestion.swift`, `AntigravityLedgerIngestion.swift` and `OpenCodeLedgerIngestion.swift` own their source adapters. `SourceRegistry.swift` resolves tool homes; `RegistryLedgerIngestion.swift` sweeps Hermes/OpenCode stores independently of visible sessions. CLI ingestion includes Codex active and archived rollouts; histories retain their source-owned identities. `UsageLedgerMachineImport.swift` owns folder imports. These files live in `Sources/ClaudeVisualizerCore/`.

Preserve idempotent ingestion, source read positions, per-machine identity, integer micro-USD and missing-value semantics. Never add competing measurement authorities together. See [reports](USAGE-REPORTS.md) and [pricing maintenance](PRICING-MAINTENANCE.md).
