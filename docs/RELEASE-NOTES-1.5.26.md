# visualizer 1.5.26 — candidate
Changes since 1.5.25:
- **Less repeated work on weekly totals.** Weekly totals are updated with each usage change instead of recounting the whole week. (#150 round 4, #161, PR #169)
- **Usage history keeps up without constant refreshes.** While agents work, history is refreshed at most about once a minute, then promptly once they go quiet. (#150 round 4, #161, PR #169)
- **A stale label only when history is really behind.** History is marked stale only when it is genuinely behind or its update is failing. (#161, PR #169)
- **Prices stay honest and totals follow your changes.** Prices that become unavailable show as unknown rather than an old number, and changing self-hosted prices updates weekly totals right away. (#150 round 4, #161, PR #169)
Version and build: **1.5.26**. macOS 14 or later, universal. Installation and launch require separate approval; source checks, signing and notarization do not prove installed-app behaviour or the settled-CPU target.
