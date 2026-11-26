# visualizer 1.3.31

Changes since 1.3.30 (see the [1.3.30 notes](RELEASE-NOTES-1.3.30.md) for the session rows, weekly bars and "Waiting for Claude login").

## Menu bar

- **The popover closes like a normal menu.** Clicking another menu-bar item — another app's, including the other apps of the suite — or anywhere outside visualizer now closes visualizer's popover, so two panels no longer stay open at once. Clicks inside the popover, its menus and fields work as before, and the next click on the icon opens it again. The suite's apps also tell each other when one opens its panel, so the others close theirs.

## Signing

The release is signed by its publisher with a self-signed certificate and is not notarized, so the first open still needs **Open Anyway**. As after earlier updates, macOS may ask once whether visualizer may read a saved Keychain item: enter your login password and click **Always Allow**.
