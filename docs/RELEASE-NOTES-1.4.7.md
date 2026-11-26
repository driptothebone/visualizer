# visualizer 1.4.7 — candidate

Session counts now mean conversations, Hide sleepers matches the blobs you see, and the dashboard is clearer while it wraps or loads. No change to usage tracking, pricing or privacy defaults.

## Conversation counts

- Working and available totals count root conversations only, on this Mac and the other Mac. Running child agents keep their own separate counts.
- Two working conversations and four available conversations show six sessions, even when they have running children.

## Hide sleepers

- Blob World's Hide sleepers switch now hides every blob drawn asleep, including idle conversations that still hold context and idle background processes.
- Working blobs and working children stay visible, even when their parent is hidden. Unreported activity is not treated as asleep.

## Narrow dashboard summaries

- Token values stay with their units, durations stay together, and separators stay with the preceding item as the provider usage summary wraps.
- The usage-history cost summary wraps between items rather than starting a line with a separator.

## Loading Blob World

- The native embed and web dashboard show a small Loading Blob World… indicator while the view loads. The scene also shows it until its first render.

## Codex limits

- Codex weekly limits read again when no Codex profile has a live conversation. 1.4.6 stopped passing sessionless profiles to the Codex reader, so it reported "Codex account source unavailable".

## Candidate and installation status

Same signing as 1.4.5: the publisher's self-signed certificate, **not notarized**. macOS 14 or later, universal. Version and build: **1.4.7**. Ledger schema stays 6.
