# visualizer 1.5.28

Changes since 1.5.27:
- Less repeated work for usage reports and history: guarded pricing lookups, faster Hermes message-tail reads, shared lift/fold calculations and persistent closed-day rollups. (#177 phases A, C1 and C2; PRs #178, #184, #187)
- Peer serving reuses verified output bytes instead of projecting the same input again. (#177 C5; PR #183)
- Unchanged recent events and session data no longer trigger UI publications. (#177 D; PR #181)
- The Overview setting offers Always large, including in compact mode. (#180; PR #182)
- Web Blob World shows all connected machines, like the app's scene, with a machine count. (#188; PR #189)
- Added the incremental usage model design for the CPU work. (#177 B; PR #179)

Version and build: **1.5.28**. macOS 14 or later, universal. Installation and launch require separate approval. Source checks, signing and notarization do not prove installed-app behaviour or a settled-CPU target.
