# visualizer 1.3.32

Changes since 1.3.31 (see the [1.3.31 notes](RELEASE-NOTES-1.3.31.md) for the popover that closes like a normal menu).

## Menu bar

- **A rounder blob icon.** The Retro menu-bar blob is redrawn in the same 14-point box as the suite's other icons, centred in the bar, with bigger, rounder eyes. Asleep, it closes its eyes and shows a small "z".

## Blob World

- **Smoother Blob World.** Every open Blob World asks for the session list every 1.5 seconds, and the app used to rebuild that answer from scratch each time. It now reuses the last answer until the sessions actually change, and reads dates with one shared parser. This takes most of the background load off the app while Blob World is open.

## Signing

The release is signed by its publisher with a self-signed certificate and is not notarized, so the first open still needs **Open Anyway**. As after earlier updates, macOS may ask once whether visualizer may read a saved Keychain item: enter your login password and click **Always Allow**.
