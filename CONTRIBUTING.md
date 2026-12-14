# Contributing

How to build, test and change visualizer is in [AGENTS.md](AGENTS.md) (Part 2). This page covers how work is organised.

## How work happens here

- **Every change starts from an issue.** One issue is one fixable thing, written as *What's wrong / Done when / Scope* (the **Task** template).
- **Labels:** priority `P1` (broken, or blocks a release), `P2`, `P3`; who `agent-ready` (scoped so an agent can do it alone), `owner` (needs a decision from the maintainer), `owner-test` (needs the maintainer to try it); state `verify` (fixed, needs a check on a real install), `hold` (don't start or merge), `idea` (parked); scope `all-apps`, `linux`; `release` (a release checklist); `t3` (claimed: someone is already working on it).
- **One branch and one pull request per issue.** `main` is protected: a pull request and a green CI run are required, so `main` can always be released.
- **CI checks every push and pull request to `main`.** Alongside the full macOS suite, `Visualizer Linux collector` builds `VisualizerCollectorKit` and runs `CollectorLinuxTests`, skipping the two tests that list host processes.
- **Link the issue in the pull request.** Use `Refs #N` when the fix must be seen working in the installed app; the issue then gets `verify` and is closed after that check. Use `Fixes #N` only when the merged change is its own proof (tests, docs, CI).
- **Close an issue only with proof:** a merged fix with a test, or the fix seen working on a real install.
- **Releases:** each app releases on its own, as a `vX.Y.Z` tag and a GitHub Release with the signed, notarized DMG and checksums, tracked by one `release` issue. Changes labeled `all-apps` may ship as a coordinated release of all four apps.
- **This repository is public.** Keep personal paths, machine names, network addresses, account details and screenshots of real sessions out of issues, pull requests, commits and logs.
