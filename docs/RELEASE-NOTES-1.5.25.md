# visualizer 1.5.25 — candidate
Changes since 1.5.24:
- **Usage history follows the ledger again.** Complete usage totals take priority over optional filter detail; native and web dashboard readers mark outdated history as stale rather than displaying a current-looking zero. (#161, PR #163)
- **Less repeated work while Hermes agents are working.** Bounded, read-only incremental scans update changed sessions and ledger inputs instead of rereading all settled results, with independent cache clocks and retry handling. (#150 round 3, PR #162)
Version and build: **1.5.25**. macOS 14 or later, universal. Installation and launch require separate approval; source checks, signing and notarization do not prove installed-app behaviour or the settled-CPU target.
