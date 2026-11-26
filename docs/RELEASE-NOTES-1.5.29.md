# visualizer 1.5.29

Changes since 1.5.28:
- Energy saver pauses display work when you aren't looking at visualizer, and Analytics catches up when you return. Refs #195, #201.
- Usage history and peer usage only republish when their content changes. Sharing reuses finished days when their inputs match exactly. Refs #193, #207.
- Hermes scanning does less repeated database work per profile. Refs #196.
- The local command line is on by default, and commands that reveal or change secrets require `--yes`. The old read-only API is retired. Refs #197, #204.
- The CLI can open the dashboard and report where model prices come from. Setting the same tool folder again is safe. Refs #202.

Version and build: **1.5.29**. macOS 14 or later, universal. Installation and launch require separate approval.
