# visualizer 1.3.30

Changes since 1.3.29.

## Web dashboard

- **Session rows say what they are, even collapsed.** Under the session name a collapsed row now shows the model and effort (for example `opus 5.5[1m] · high`), then the cost and tokens while they fit. On a phone the name, the run timer and the WORKING / FREE badge stay on one line; a long name wraps onto a second line instead of shrinking to a few letters. Opening a row still shows everything: route, tokens, tools, cost, active tools and its agents. Both themes.
- **Claude limits say when Claude Code is signed out.** If visualizer cannot read your Claude limits because Claude Code's sign-in is missing or has expired, that Mac's limits card says **Waiting for Claude login** instead of the Claude rows disappearing.

## In the app

- **Waiting for Claude login.** The same state on the Claude limit rows in the menu-bar popover and the dashboard (full and compact), instead of empty bars and "—". When every Claude row is waiting it is said once. A row that still has a fresh reading from a running Claude session keeps showing it. Sign in again in Claude Code and the bars return on the next reading; visualizer never signs in or refreshes the sign-in itself.
- **Weekly browser bars in Retro CRT.** The context, cache reuse, cached input share, tool and model bars in the weekly browser use the same square block meters as the limit and session bars. Standard looks exactly as before.

## Signing

The release is signed by its publisher with a self-signed certificate and is not notarized, so the first open still needs **Open Anyway**. As after earlier updates, macOS may ask once whether visualizer may read a saved Keychain item: enter your login password and click **Always Allow**.
