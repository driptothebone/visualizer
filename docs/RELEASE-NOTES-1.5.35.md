# visualizer 1.5.35

Changes since 1.5.34:
- Finished days are calculated once and kept. Visualizer already stores each finished day's totals, but it filled that store a few records every 30 seconds, so on a large history almost no day was ever stored and the history chart and reports recalculated every past day each time. It now fills the store within minutes of first launch, after midnight or when a new source adds old usage; after that only today is calculated live. Refs #233.

Version and build: **1.5.35**. macOS 14 or later, universal. Installation and launch require separate approval.
