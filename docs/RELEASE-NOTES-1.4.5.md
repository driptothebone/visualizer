# visualizer 1.4.5 — candidate

Fix for usage sharing between paired Macs. No change to tracking, totals, pricing or privacy defaults.

## Other Mac usage arrives again

- A Mac with a large usage history now serves its usage to the other Mac whole. Before, preparing the shared copy took longer than the two-second connection limit, so the other Mac received nothing and its **All machines** totals showed only itself. The shared copy is now prepared in the background whenever it changes, and each request sends the ready copy.

## Candidate and installation status

Same signing as 1.4.4: the publisher's self-signed certificate, **not notarized**. macOS 14 or later, universal. Version and build: **1.4.5**. Ledger schema stays 6.
