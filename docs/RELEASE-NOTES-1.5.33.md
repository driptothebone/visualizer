# visualizer 1.5.33

Changes since 1.5.32:
- Older dashboard names still show the right machine. Refs #220.
- When you save a machine in Settings, it refuses an address that is already in the list, or a machine it can identify as one already listed. Machines that were added twice before this version stay as they are, and a machine that can't be reached or identified at Save is still accepted. Refs #222.
- Self-hosted model settings are decoded once per change instead of on every read. Refs #224.

Version and build: **1.5.33**. macOS 14 or later, universal. Installation and launch require separate approval.
