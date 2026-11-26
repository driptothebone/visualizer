# visualizer 1.5.30

Changes since 1.5.29:
- The usage ledger keeps its SQLite locks and checks that it is still working with the file it opened. If the file changes underneath it, visualizer won't trust the old usage summary. Refs #210, #190.
- The Linux test suite passes again. Refs #210, #206.
- The release checker tests the bundled command line on a private socket without contacting a running copy of visualizer. Refs #213, #212.

Version and build: **1.5.30**. macOS 14 or later, universal. Installation and launch require separate approval.
