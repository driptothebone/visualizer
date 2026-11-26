# visualizer 1.5.20 — candidate

visualizer uses far less processor time when nothing changes (#127).

## Idle processor time

- No steady redraw at idle.
- Blob World settles, then stops.
- The scanner and the exporter skip unchanged work.
- Live timers keep counting.

## Candidate and installation status

Version and build: **1.5.20**, following the installed 1.5.19. macOS 14 or later, universal. Source tests do not prove an installed build; the signed build is checked on the Mac before it replaces 1.5.19.
