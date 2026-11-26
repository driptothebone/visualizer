# visualizer 1.3.58 — candidate

- Distinguish unavailable, expired, access-blocked, timed-out and refused Claude usage reads instead of treating every failure as signed out.
- Keep last-good readings with their original observation age while showing current source health independently; retry failed reads automatically.
- Prefer an eligible fresh same-account peer reading over a withheld local reading, on native and web surfaces, without merging unrelated accounts.
- Preserve actual successful zero readings and separate attempt timestamps from observation timestamps. New notices are localized in English and French.

This update changes no credentials, permissions or network settings. It does not repair Claude-owned expiry or establish the cause of a previous outage. Full live UI recovery and actual two-Mac reconnection remain owner acceptance checks. Existing 1.3.57 history retention and preferred-peer retry corrections are included.

Self-signed by the existing publisher; not notarized. macOS 14 or later; universal Apple silicon and Intel application. Version and build: 1.3.58.
