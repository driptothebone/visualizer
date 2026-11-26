# visualizer 1.5.27 — candidate
Changes since 1.5.26:
- **Much less processor use while agents work.** Hermes sessions are now checked with a cheap change key (the transcript revision Hermes keeps, plus message counts), so only conversations that actually changed are read again. Older Hermes databases without that key keep the previous exact check. (#150 round 5, PR #175)
- **One shared read for live sessions and weekly totals.** The session list and the weekly counts now share one prepared read per change instead of each repeating it, while each keeps its own retry if one of them fails. (#150 round 5, PR #175)
- **Linux collector fixes.** SQLite snapshots stay pinned to the held folder, and the Linux ledger tests use one fixed clock. (#168, #167)
- **Neutral machine names in examples and screenshots.** (#173)
Version and build: **1.5.27**. macOS 14 or later, universal. Installation and launch require separate approval; source checks, signing and notarization do not prove installed-app behaviour or the settled-CPU target.
