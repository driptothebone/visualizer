# visualizer 1.5.23 — candidate

Changes since 1.5.22:

- **Less processor use when nothing changes.** The session scanner and usage ledger reuse unchanged work instead of repeating it. Temporary read failures are retried with backoff, not silently skipped. (#150, PR #152)
- **Claude Code sessions in folders with dots show their model and context.** Transcript lookup now follows Claude Code's folder-naming rule, including punctuation and long paths. Missing data still stays unknown. (#151, PR #153)
- **Linux: Hermes' Claude helper runs are no longer shown as separate sessions.** Their work belongs to the Hermes session; real Claude Code sessions are kept. The Linux machine needs this version's collector. (#148, PR #149)
- **Linux quota tests no longer hang.** The test clock runs on one actor and a timeout stops a stuck test. This changes the tests, not the production quota clock. (#154, PR #155)

Version and build: **1.5.23**, following the installed 1.5.22. macOS 14 or later, universal. Source checks, signing and notarization do not prove installed-app behaviour. Installation and launch require separate approval.
