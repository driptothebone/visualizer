# visualizer 1.5.34

Changes since 1.5.33:
- Visualizer no longer rewrites its whole list of project folders every 30 seconds. A ledger with more than 1000 saved project folders was only partly read back each round, so every round rewrote all of them and made the usage reports, history and Blob World rebuild as if the data had changed. Refs #150.

Version and build: **1.5.34**. macOS 14 or later, universal. Installation and launch require separate approval.
