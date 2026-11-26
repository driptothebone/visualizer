# visualizer 1.3.35

Changes since 1.3.34 (see the [1.3.34 notes](RELEASE-NOTES-1.3.34.md) for names that no longer collide).

## Blob World

- **Blob World is a picture only.** The status strip at the bottom (for example "Fleet unavailable" on a phone) is gone. Nothing (no strip, banner or error) is drawn over the world any more; Blob World only asks the Mac for your sessions. The Mac's own dashboard is unchanged.

## Signing

The release is signed by its publisher with a self-signed certificate and is not notarized, so the first open still needs **Open Anyway**. As after earlier updates, macOS may ask once whether visualizer may read a saved Keychain item: enter your login password and click **Always Allow**.
