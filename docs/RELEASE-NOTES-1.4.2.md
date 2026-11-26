# visualizer 1.4.2 — candidate

Readability follow-up to 1.4.1. No change to tracking, pricing, privacy defaults or Hermes configuration.

## Readable session names, every provider

- Concurrent conversations of one Hermes profile read **Profile · title**. The opaque `#e2022ea2` code that led the label, and that Blob World truncated down to the code alone, is gone.
- Two live sessions with the same visible name (two Claude Code sessions in one folder, two Codex sessions, two same-titled conversations) read **name** and **name 2**. The earliest keeps the plain name; the numbering is stable across refreshes. Blob World's label truncation keeps the trailing number.
- With session-name sharing off, the other Mac's generic rows read **Hermes session**, **Hermes session 2**, not a hash.

## Compact last-known limits from the other Mac

- A retained reading shows as one short header per provider, **Other Mac · last known 5 min ago**, then a grey bar and percentage per window, instead of repeating "Last known · observed · Current unknown" on every row.
- Grey, never the live green/amber/red, so a retained value cannot pass for a current one. The full wording remains in the accessibility label and the web tooltip.

## Candidate and installation status

Same signing as 1.4.1: the publisher's self-signed certificate, **not notarized**. macOS 14 or later, universal. Version and build: **1.4.2**.
