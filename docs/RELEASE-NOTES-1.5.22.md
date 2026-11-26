# visualizer 1.5.22 — candidate

Less processor use when idle, one name for other machines, steadier connections and blobs, and Hermes context from Linux machines.

## Idle use

- Uses less processor when idle. Scans no longer rebuild the list of tool folders each time, no longer start `pgrep`/`ps` helpers for Claude, Codex and Hermes, and do not save or re-announce results that did not change (#134).

## Other machines

- "Other Mac" is now "Other machines" in Settings, the command line and the guides. A machine without a name shows as "Other machine". The old `other-mac` command spellings still work (#138).
- A connection to another machine tries the local network first, then Tailscale, in the same check. It shows an error only when every path fails (#139).
- Hermes sessions on a Linux machine now show how full their context is. The Linux machine needs the collector from this version (#143).

## Blob World

- Blobs no longer disappear and come back while their Claude Code session is still running (#137).

## Candidate and installation status

Version and build: **1.5.22**, following the installed 1.5.21. macOS 14 or later, universal. Source tests do not prove an installed build; the signed build is checked on the Mac before it replaces 1.5.21.
