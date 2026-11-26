# visualizer 1.5.24 — candidate
Changes since 1.5.23:
- **Less processor use when sessions are unchanged.** Mac session scans now reuse settled results instead of redoing the same work each round. (#150 round 2, PR #159)
- **Empty Hermes routing tables no longer keep scans busy.** A Mac-specific read fix lets those scans settle too; failed reads still retry. (#150, PR #159)
- **Hermes helper runs no longer appear as Claude Code sessions.** Recent Events and session counts keep the real sessions without adding their helper runs. (#157, PR #158)
Version and build: **1.5.24**. macOS 14 or later, universal. Installation and launch require separate approval; source checks, signing and notarization do not prove installed-app behaviour.
