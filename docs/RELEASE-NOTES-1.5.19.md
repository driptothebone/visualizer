# visualizer 1.5.19 — candidate

Several other machines at once, including a Linux machine, plus small fixes to limits and the Retro look.

## Other machines

- The Mac can read several other machines at once, for example a laptop over Tailscale and a Linux machine. Each one shows under its own name. The first one is the existing Other Mac with its settings unchanged; added machines are read-only.
- A Linux machine running the visualizer collector shows its sessions, and the Mac imports its API-spend facts into Usage. Unknown values stay unknown.

## Limits

- A subscription limit read for the same account on both machines no longer carries the other machine's badge, whichever machine read it last (#115). A limit for an account only the other machine has keeps the badge.

## Retro look

- The browser dashboard's Retro background now uses the same recipe as the app (#116).
- On the small menu-bar popover the Retro background reaches the same dark edges as the dashboard: on surfaces smaller than 660×330 the washes and vignette shrink with the surface (#118). Larger windows and Standard are unchanged, pixel for pixel.

## Candidate and installation status

Version and build: **1.5.19**, following the installed 1.5.18. macOS 14 or later, universal. Source tests do not prove an installed build; the signed build is checked on the Mac before it replaces 1.5.18.
